#!/usr/bin/env bash
# tests/check-version.sh — the release gate, run before every tag and in CI.
#
# 1. The version lives in three places; keep them equal.
# bin/nova's NOVA_VERSION is what `nova version` prints, nova.manifest's VERSION
# is what every other machine sees in `nova list`, and the git tag is what an
# update actually checks out. A release where they disagree tells users they are
# on a version they are not.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

bin="$(sed -n 's/^NOVA_VERSION=//p' bin/nova | head -1)"
man="$(sed -n 's/^VERSION=//p' nova.manifest | head -1)"
rc=0

say_bad() { printf 'check-version: %s\n' "$*" >&2; rc=1; }

[[ -n $bin ]] || say_bad "no NOVA_VERSION in bin/nova"
[[ -n $man ]] || say_bad "no VERSION in nova.manifest"
[[ $bin == "$man" ]] || say_bad "bin/nova says $bin, nova.manifest says $man"
# Nova Apps shows its own copy in About
gui="$(sed -n 's/^__version__ = "\(.*\)"/\1/p' src/nova_apps/__init__.py | head -1)"
[[ $gui == "$bin" ]] || say_bad "src/nova_apps/__init__.py says ${gui:-nothing}, bin/nova says $bin"

# root's program is generated from bin/nova; a stale one would ship old code to root
bash tools/build-system.sh --check >/dev/null 2>&1 ||
    say_bad "libexec/nova-system is not what bin/nova makes — run tools/build-system.sh"

# Only when HEAD itself is tagged: on a normal commit the next tag does not
# exist yet, and demanding one would fail every ordinary push.
if tag="$(git describe --exact-match --tags HEAD 2>/dev/null)"; then
    [[ ${tag#v} == "$bin" ]] || say_bad "tag $tag does not match version $bin"
fi

# One home on GitHub, said the same everywhere (tools/set-org.sh): a script that
# still names the old one would fetch nova from there.
org="$(sed -n 's/^NOVA_ORG="\([^"]*\)".*/\1/p' bin/nova)"
for f in install.sh get-nova.sh; do
    [[ "$(sed -n 's/^NOVA_ORG="\([^"]*\)".*/\1/p' "$f")" == "$org" ]] || say_bad "$f names another NOVA_ORG than bin/nova ($org)"
done
[[ "$(sed -n 's/^ORG = "\([^"]*\)".*/\1/p' src/nova_apps/__init__.py)" == "$org" ]] || say_bad "src/nova_apps/__init__.py names another ORG than bin/nova ($org)"
other="$(git grep -hoE '(github\.com|githubusercontent\.com)/[A-Za-z0-9-]+/nova-(updater|catalog)\b' -- README.md docs nova.manifest data get-nova.sh install.sh bin src |
         grep -v "/$org/" | sort -u || true)"
[[ -z $other ]] || say_bad "links to another home than $org: $(tr '\n' ' ' <<<"$other")"

# 2. The scripts are executable IN GIT, which is what a clone gets. Something on
# a development machine reset these files to 0644 between 1.6.1 and 1.7.0, a
# `git add -A` recorded it, and five releases shipped with `./install.sh` and
# `./bin/nova` answering "Permission denied" from a fresh clone. Nothing in
# nova's own paths noticed — it runs everything through `bash` or reinstalls
# with `install -m755` — which is exactly why it needs checking here.
for f in bin/nova bin/nova-release install.sh get-nova.sh gui/nova-gui templates/install.sh \
         tests/check-version.sh tests/repro.sh tools/kit-check.sh tools/kit-update.sh; do
    mode="$(git ls-files -s -- "$f" | awk '{print $1}')"
    [[ $mode == 100755 ]] || say_bad "$f is tracked as ${mode:-<untracked>}, not 100755 — chmod 755 it and re-add"
done

# 4. nova-updater's release key is carried three times: .github/allowed_signers
# (the release workflow), get-nova.sh and install.sh (they verify the release
# they install). A copy that drifted would refuse every release.
key_repo="$(grep -Ev '^[[:space:]]*(#|$)' .github/allowed_signers 2>/dev/null | head -1)"
for f in get-nova.sh install.sh; do
    k="$(sed -n "s/^NOVA_SIGNER='\(.*\)'$/\1/p" "$f" | head -1)"
    [[ -n $key_repo && $k == "$key_repo" ]] ||
        say_bad "$f's NOVA_SIGNER differs from .github/allowed_signers"
done

# 3. The default catalog is named twice: install.sh registers it, and bin/nova
# lets an app from it bootstrap the system scope with one password (D4).
cat_inst="$(sed -n 's/^DEFAULT_CATALOG="\(.*\)"$/\1/p' install.sh | head -1)"
cat_bin="$(sed -n 's/^DEFAULT_CATALOG="\(.*\)"$/\1/p' bin/nova | head -1)"
[[ -n $cat_inst && $cat_inst == "$cat_bin" ]] ||
    say_bad "DEFAULT_CATALOG differs: install.sh '$cat_inst', bin/nova '$cat_bin'"

(( rc )) || printf 'check-version: ok (%s, scripts executable)\n' "$bin"
exit $rc
