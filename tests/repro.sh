#!/usr/bin/env bash
# tests/repro.sh — reproduces the findings in FIXPLAN.md, FIXPLAN-2.4.md, FIXPLAN-2.10.md, fixplan.md and the review of 2026-12-18
# against the working tree.
#
# Every check asserts BEHAVIOUR, not message text, so it prints
#     BUG  <id>   while the problem is still there
#     ok   <id>   once it is fixed
# and exits non-zero while any BUG is left.
#
# DESTRUCTIVE: it needs root, creates a user called "novatest", and wipes
# /etc/nova-updater, /var/lib/nova-updater and /usr/local/bin/nova.
# Run it in a throwaway container, never on your real machine:
#
#   podman run --rm -v "$PWD":/src:ro,Z fedora:latest bash -c \
#     'dnf -y -q install git-core gawk util-linux shadow-utils procps-ng python3 openssl openssh-clients >/dev/null && bash /src/tests/repro.sh'
#
# gawk matters: fedora:latest ships no awk, and without it remote_target fails
# on every app, so checks "pass" because nothing can be reached at all.
# openssl makes S1's https test server (nova refuses http:// since 2.4);
# openssh-clients is git's SSH signature check, which root relies on (H4).
#
#   bash tests/repro.sh F1 F6      # run only some checks (F9 runs as part of F8)
set -uo pipefail

if [[ ! -f /run/.containerenv && ! -f /.dockerenv && ${NOVA_REPRO_FORCE:-0} != 1 ]]; then
    echo "refusing to run outside a container (set NOVA_REPRO_FORCE=1 if this box is disposable)" >&2
    exit 2
fi
[[ $EUID -eq 0 ]] || { echo "must run as root (inside the container)" >&2; exit 2; }
for c in git awk sed grep flock timeout runuser useradd pkill openssl ssh-keygen; do
    command -v "$c" >/dev/null || { echo "missing: $c (the suite would report false passes without it)" >&2; exit 2; }
done

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[[ -f $SRC/bin/nova ]] || SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f $SRC/bin/nova ]] || { echo "cannot find bin/nova next to this script" >&2; exit 2; }

T=novatest; TH=/home/$T
W=/opt/nova-under-test; STUBS=/opt/nova-stubs; GITROOT=/srv/nova-git; ESC=/tmp/kt-escalations.log
# repos root may follow: root-owned and not group/other-writable all the way
# up (H1). $GITROOT is the test user's, so anything root reads lives here.
ROOTGIT=/srv/nova-git-root
K=$W/bin/nova

id $T >/dev/null 2>&1 || useradd -m -s /bin/bash $T
# auto mode grants the wrapper to the admin group (K2); openSUSE's image has
# none, and without one the bootstrap rightly falls back to manual mode
grep -q '^wheel:' /etc/group || grep -q '^sudo:' /etc/group || groupadd -r wheel
git config --system safe.directory '*'
git config --system user.email t@example.com
git config --system user.name tester
git config --system init.defaultBranch main
# https://nova.test/<owner>/<name>.git is $GITROOT/<owner>/<name>.git: nova sees
# an https URL (root takes nothing else from the user side since H1), git
# fetches from the local fixture. .test is reserved, so nothing real is shadowed.
git config --system "url.$GITROOT/.insteadOf" https://nova.test/
rm -rf $W && mkdir -p $W $STUBS && cp -r "$SRC"/. $W/ && rm -rf $W/.git && chmod -R a+rX $W

stub_systemctl() { printf '#!/bin/sh\nexit %s\n' "${1:-0}" > $STUBS/systemctl; chmod +x $STUBS/systemctl; }
stub_systemctl 0
# pkexec/sudo stub: records what would have been run as root, runs nothing
# ("sudo -n true" only asks whether a password would be needed: nothing runs)
printf '#!/bin/sh\n[ "$*" = "-n true" ] && exit 1\necho "$*" >> %s\nexit 126\n' "$ESC" > $STUBS/pkexec
cp $STUBS/pkexec $STUBS/sudo; chmod +x $STUBS/pkexec $STUBS/sudo

ku() { runuser -u $T -- env -i HOME=$TH USER=$T PATH=$STUBS:/usr/bin:/bin NOVA_LOCK_WAIT=3 ${KENV:-} bash $K "$@" </dev/null; }
# root runs its own program, nova-system (R2), as an installed root part does
KS=$W/libexec/nova-system
kr() { env -i HOME=/root USER=root PATH=$STUBS:/usr/sbin:/usr/bin:/bin NOVA_LOCK_WAIT=3 ${KENV:-} bash $KS "$@" </dev/null; }
# rootnova -> root's part as install.sh puts it: the program, and the path that hands over to it
rootnova() {
    install -Dm755 $KS /usr/local/libexec/nova-system
    mkdir -p /usr/local/bin
    sed "s/@VERSION@/$(sed -n 's/^NOVA_VERSION=//p' $KS | head -1)/; s/@PROTOCOL@/$(sed -n 's/^NOVA_PROTOCOL=//p' $KS | head -1)/" \
        $W/data/nova-shim > /usr/local/bin/nova; chmod 755 /usr/local/bin/nova
}
urepo() { echo "$TH/.local/share/nova-updater/repos/$1"; }

reset() {
    pkill -u $T sleep 2>/dev/null
    rm -rf $TH/.config/nova-updater $TH/.config/systemd $TH/.local /etc/nova-updater /var/lib/nova-updater \
           /root/.config/nova-updater /usr/local/bin/nova /usr/local/libexec/nova-system-update \
           /usr/local/libexec/nova-system \
           /etc/systemd/system/nova-updater-root.service /etc/systemd/system/nova-updater-root.timer \
           $GITROOT $ROOTGIT /tmp/kt-*
    mkdir -p $GITROOT; chown $T $GITROOT; : > $ESC; chmod 666 $ESC
}

# mkapp owner name "SCOPES" [installer-body] [tag]
mkapp() {
    local o=$1 n=$2 sc=$3 body=${4:-'echo "installer: $* scope=$NOVA_SCOPE"'} tag=${5:-v1.0.0}
    local w=/tmp/kt-work-$o-$n; rm -rf "$w"; mkdir -p "$w" $GITROOT/"$o"
    ( cd "$w" && git init -q &&
      printf 'NAME=%s\nDESCRIPTION=desc of %s\nVERSION=%s\nCOMPONENTS=cli gui\nSCOPES=%s\n' "$n" "$n" "${tag#v}" "$sc" > nova.manifest &&
      printf '#!/usr/bin/env bash\nset -euo pipefail\n%s\n' "$body" > install.sh &&
      git add -A && git commit -qm init && git tag -a "$tag" -m "$tag" &&
      git clone -q --bare . $GITROOT/"$o"/"$n".git && git remote add origin $GITROOT/"$o"/"$n".git )
    chown -R $T $GITROOT/"$o" "$w"
}
release() { # owner name tag
    ( cd /tmp/kt-work-"$1"-"$2" && sed -i "s/^VERSION=.*/VERSION=${3#v}/" nova.manifest &&
      git commit -qam "release $3" && git tag -a "$3" -m "$3" && git push -q origin HEAD --tags )
}
mkcat() { # owner name url...
    local o=$1 n=$2; shift 2; local w=/tmp/kt-cat-$o-$n; rm -rf "$w"; mkdir -p "$w" $GITROOT/"$o"
    ( cd "$w" && git init -q && printf '%s\n' "$@" > apps.list &&
      printf 'NAME=%s\nDESCRIPTION=test catalog\n' "$n" > catalog.manifest &&
      git add -A && git commit -qm cat && git clone -q --bare . $GITROOT/"$o"/"$n".git )
    chown -R $T $GITROOT/"$o"
}
# Two release-signing keys (H4), made once per run and kept outside /tmp/kt-*,
# which reset() clears: KEYA is "the project's" key, KEYB someone else's.
KEYS=/opt/nova-keys; KEYA=$KEYS/a; KEYB=$KEYS/b
if [[ ! -f $KEYA ]]; then
    mkdir -p $KEYS
    ssh-keygen -q -t ed25519 -N '' -C kt-a -f $KEYA; ssh-keygen -q -t ed25519 -N '' -C kt-b -f $KEYB
fi
# resign owner name tag key -> replace an app's (mkapp) tag with a signed one
resign() {
    ( cd /tmp/kt-work-"$1"-"$2" &&
      git -c gpg.format=ssh -c user.signingkey="$4" tag -f -s "$3" -m "$3" "$3^{commit}" >/dev/null &&
      git push -q -f origin "refs/tags/$3" )
}
# release_signed owner name tag key -> like release, with an SSH-signed tag
release_signed() {
    ( cd /tmp/kt-work-"$1"-"$2" && sed -i "s/^VERSION=.*/VERSION=${3#v}/" nova.manifest &&
      git commit -qam "release $3" &&
      git -c gpg.format=ssh -c user.signingkey="$4" tag -s "$3" -m "$3" &&
      git push -q origin HEAD --tags )
}
# rootfix owner name -> prints the path of a root-owned copy of $GITROOT/owner/name.git
# Root follows a local path only if it and every parent are root-owned (H1).
# Re-run it after `release` (or any push) so root sees the new commits. There is
# deliberately no environment switch that lets root skip the check for tests.
rootfix() {
    mkdir -p "$ROOTGIT/$1"; chmod 755 "$ROOTGIT" "$ROOTGIT/$1"
    rm -rf "$ROOTGIT/$1/$2.git"
    cp -a "$GITROOT/$1/$2.git" "$ROOTGIT/$1/$2.git"
    chown -R root:root "$ROOTGIT/$1/$2.git"; chmod -R go-w "$ROOTGIT/$1/$2.git"
    echo "$ROOTGIT/$1/$2.git"
}
# selffix -> a root-owned, release-tagged repo of the tree under test, named
# in /etc/nova-updater/self-url. Since M5 root installs nova only from its own
# clone of that source (by default the real GitHub repo), so without this a
# root bootstrap in a test would install the published release, not this tree.
selffix() { # [signing-key]: sign the release tag with it (default: unsigned)
    local w=/tmp/kt-work-selffix v
    v="$(sed -n 's/^VERSION=//p' $W/nova.manifest | head -1)"
    rm -rf $w; mkdir -p $w; cp -r $W/. $w/
    if [[ -n ${1:-} ]]; then
        ( cd $w && git init -q && git add -A && git commit -qm self &&
          git -c gpg.format=ssh -c user.signingkey="$1" tag -s "v$v" -m "v$v" )
    else
        ( cd $w && git init -q && git add -A && git commit -qm self && git tag -a "v$v" -m "v$v" )
    fi
    mkdir -p $ROOTGIT/self; chmod 755 $ROOTGIT $ROOTGIT/self
    rm -rf $ROOTGIT/self/nova-updater.git
    git clone -q --bare $w $ROOTGIT/self/nova-updater.git; chmod -R go-w $ROOTGIT/self/nova-updater.git
    mkdir -p /etc/nova-updater; echo "$ROOTGIT/self/nova-updater.git" > /etc/nova-updater/self-url
}
# ulist line... -> the test user's own apps.list, exactly these lines
ulist() {
    mkdir -p $TH/.config/nova-updater
    printf '%s\n' "$@" > $TH/.config/nova-updater/apps.list
    chown -R $T $TH/.config; chmod 644 $TH/.config/nova-updater/apps.list
}

BUGS=0
bug() { printf 'BUG  %-4s %s\n' "$1" "$2"; BUGS=$((BUGS+1)); }
ok()  { printf 'ok   %-4s %s\n' "$1" "$2"; }
check() { # id description condition-that-means-FIXED...
    local id=$1 d=$2; shift 2
    if "$@"; then ok "$id" "$d"; else bug "$id" "$d"; fi
}
want() { [[ $# -eq 0 ]] && return 0; local x; for x in "$@"; do [[ $x == "$CUR" ]] && return 0; done; return 1; }
ONLY=("$@")
run() { CUR=$1; want ${ONLY[@]+"${ONLY[@]}"} || return 0; reset; "t_$1" 2>/tmp/kt-stderr.log; }

# ---------------------------------------------------------------------------
t_F1() { # a failing installer must not be recorded as installed
    mkapp a bad user 'echo about-to-fail; false'
    ku add $GITROOT/a/bad.git >/dev/null
    ku install bad >/dev/null; local rc=$?
    f() { [[ $rc -ne 0 && ! -f $(urepo bad)/.nova-installed ]]; }
    check F1 "failed installer -> non-zero exit and no installed marker" f
}

t_F2() { # a failing uninstaller must not throw away the clone
    mkapp a app2 user 'if [[ $1 == uninstall ]]; then exit 1; fi; mkdir -p "$NOVA_PREFIX/bin"; touch "$NOVA_PREFIX/bin/app2"'
    ku add $GITROOT/a/app2.git >/dev/null; ku install app2 >/dev/null
    ku uninstall app2 >/dev/null; local rc=$?
    f() { [[ $rc -ne 0 && -d $(urepo app2) ]]; }
    check F2 "failed uninstaller -> non-zero exit and the clone is kept" f
}

t_F3() { # install.sh must only forward --purge when it was given
    runuser -u $T -- env -i HOME=$TH PATH=$STUBS:/usr/bin:/bin bash $W/install.sh uninstall --with-system </dev/null >/dev/null 2>&1
    f() { ! grep -q -- '--purge' $ESC; }
    check F3 "install.sh uninstall --with-system does not purge the system scope" f
}

t_F4() { # the root-owned nova must be able to update itself from the timer
    local w=/tmp/kt-work-self; mkdir -p $w $GITROOT/d
    cp -r $W/. $w/
    ( cd $w && git init -q && git add -A && git commit -qm one && git tag -a v0.0.1 -m v0.0.1 &&
      git commit -q --allow-empty -m two && git tag -a v0.0.2 -m v0.0.2 &&
      git clone -q --bare . $GITROOT/d/nova-updater.git )
    local u; u="$(rootfix d nova-updater)"
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    echo "$u" > /etc/nova-updater/apps.list
    local r=/var/lib/nova-updater/repos/nova-updater
    git clone -q $u $r && git -C $r checkout -q v0.0.1
    git -C $r rev-parse HEAD > $r/.nova-installed
    kr update --all --system --quiet >/dev/null; local rc=$?
    f() { [[ $rc -eq 0 && "$(git -C $r rev-parse HEAD)" == "$(git -C $w rev-parse 'v0.0.2^{commit}')" ]]; }
    check F4 "root timer run updates the root-owned nova-updater and exits 0" f
}

t_F5() { # update must not ask for root on behalf of system apps that are not installed
    mkapp a usertool user; mkapp a rootsvc "user system"
    mkcat c cat1 $GITROOT/a/usertool.git $GITROOT/a/rootsvc.git
    ku catalog add $GITROOT/c/cat1.git >/dev/null 2>&1
    ku install usertool >/dev/null
    : > $ESC
    ku update >/dev/null; local rc=$?
    f() { [[ $rc -eq 0 && ! -s $ESC ]]; }
    check F5 "'nova update' with no system app installed never escalates" f
}

t_F6() { # a process the installer leaves behind must not keep the scope lock
    mkapp a daemonish user '(sleep 30 >/dev/null 2>&1 &)'
    mkapp a other user
    ku add $GITROOT/a/daemonish.git >/dev/null; ku add $GITROOT/a/other.git >/dev/null
    ku install daemonish >/dev/null
    ku install other >/dev/null; local rc=$?
    f() { [[ $rc -eq 0 ]]; }
    check F6 "lock is free after an installer leaves a background process" f
}

t_F7() { # 'nova install' with no arguments must not install the whole catalog
    mkapp a one user; mkapp a two user
    mkcat c cat1 $GITROOT/a/one.git $GITROOT/a/two.git
    ku catalog add $GITROOT/c/cat1.git >/dev/null 2>&1
    ku install >/dev/null
    f() { [[ ! -f $(urepo one)/.nova-installed && ! -f $(urepo two)/.nova-installed ]]; }
    check F7 "bare 'nova install' installs nothing (needs a name or --all)" f
}

t_F8() { # F8 + F9 share a setup: a system app from a catalog, seen by the user
    mkapp a rootsvc system
    local app cat; app="$(rootfix a rootsvc)"   # root follows a local path only if root owns it (P36, H1)
    mkcat c cat1 "$app"; cat="$(rootfix c cat1)"
    mkdir -p /etc/nova-updater; echo "$cat" > /etc/nova-updater/catalogs.list
    ku catalog add "$cat" >/dev/null 2>&1
    ku list >/dev/null 2>&1
    kr install --system rootsvc >/dev/null
    release a rootsvc v1.1.0; rootfix a rootsvc >/dev/null
    ku check >/dev/null; local rc=$?
    f9() { [[ $rc -eq 10 ]]; }
    check F9 "'nova check' reports a pending update of a catalog system app (exit 10)" f9
    kr update --system rootsvc >/dev/null
    local line; line="$(ku list --porcelain --check 2>/dev/null | grep '^rootsvc')"
    f8() { [[ "$(cut -f4 <<<"$line")" == installed && "$(cut -f5 <<<"$line")" == 1.1.0 ]]; }
    check F8 "after the system update the user sees it as installed at 1.1.0" f8
}

t_F10() { # only version tags are releases; a pre-release must not beat its release
    mkapp a tagged user
    ( cd /tmp/kt-work-a-tagged && git tag -a v2.0.0-rc1 -m rc &&
      git commit -q --allow-empty -m final && git tag -a v2.0.0 -m final &&
      git commit -q --allow-empty -m wip && git tag wip-test && git push -q origin HEAD --tags )
    ku add $GITROOT/a/tagged.git >/dev/null; ku install tagged >/dev/null
    f() { [[ "$(git -C "$(urepo tagged)" rev-parse HEAD 2>/dev/null)" == "$(git -C /tmp/kt-work-a-tagged rev-parse 'v2.0.0^{commit}')" ]]; }
    check F10 "latest release is v2.0.0, not v2.0.0-rc1 or a non-version tag" f
}

t_F11() { # two catalogs whose repo names collide
    mkapp a alpha user; mkapp b beta user
    mkcat org1 catalog $GITROOT/a/alpha.git; mkcat org2 catalog $GITROOT/b/beta.git
    ku catalog add $GITROOT/org1/catalog.git >/dev/null 2>&1
    ku catalog add $GITROOT/org2/catalog.git >/dev/null 2>&1; local rc=$?
    local names; names="$(ku list --porcelain 2>/dev/null | cut -f1)"
    # fixed = either the second add is refused, or both catalogs really work
    f() { [[ $rc -ne 0 ]] || grep -qx beta <<<"$names"; }
    check F11 "second catalog with the same repo name is refused or fully usable" f
}

t_F11b() { # an installed app must not be silently re-pointed at another repo
    mkapp a shifty user 'echo "installer from A"'
    ku add $GITROOT/a/shifty.git >/dev/null
    ku install shifty >/dev/null
    # a different repo, same basename, with a visibly different installer
    mkapp b shifty user 'touch /tmp/kt-ran-from-B'
    echo "$GITROOT/b/shifty.git" > $TH/.config/nova-updater/apps.list
    ku install shifty >/dev/null 2>&1; local rc=$?
    f() { [[ $rc -ne 0 && ! -e /tmp/kt-ran-from-B ]]; }
    check F11b "an installed app is not silently reinstalled from a changed URL" f
}

t_F12() { # --cli-only must survive more than one update
    mkapp a flav user 'echo "NOVA_GUI=$NOVA_GUI"'
    ku add $GITROOT/a/flav.git >/dev/null
    ku install flav --cli-only >/dev/null
    release a flav v1.0.1; KENV="NOVA_GUI=1" ku update flav >/dev/null
    release a flav v1.0.2
    local out; out="$(KENV="NOVA_GUI=1" ku update flav)"
    f() { grep -q 'NOVA_GUI=0' <<<"$out"; }
    check F12 "a --cli-only install stays cli-only on the second update" f
}

t_F13() { # an unreachable remote is not "up to date"
    mkapp a net user; ku add $GITROOT/a/net.git >/dev/null; ku install net >/dev/null
    mv $GITROOT/a/net.git $GITROOT/a/net.gone
    local out; out="$(ku update net 2>&1)"
    f() { ! grep -qi 'up to date' <<<"$out"; }
    check F13 "update of an unreachable app does not claim 'up to date'" f
}

t_F14() { # --purge has to reach the app's own installer
    mkapp a cfg user 'echo "args=[$*] purge=${NOVA_PURGE:-0}"'
    ku add $GITROOT/a/cfg.git >/dev/null; ku install cfg >/dev/null
    local out; out="$(ku uninstall cfg --purge 2>&1)"
    f() { grep -Eq 'args=\[uninstall --purge\]|purge=1' <<<"$out"; }
    check F14 "'nova uninstall --purge' tells the installer to purge" f
}

t_F15() { # list files are matched by exact URL, not by substring
    mkapp a foo user; mkapp a foo-bar user
    ku add $GITROOT/a/foo-bar >/dev/null
    ku add $GITROOT/a/foo >/dev/null 2>&1; local rc=$?
    f() { [[ $rc -eq 0 ]]; }
    check F15 "adding .../foo works when .../foo-bar is already listed" f
}

t_F16() { # do not ask for a password and then say "unknown app"
    # 2.0 handed root the URL the user was shown (--from) and root recorded it.
    # 2.4 (D4): root installs only sources it already lists. For one it does
    # not, nothing is escalated — no password for work root would refuse, and
    # never an escalation by name alone — and the user is told how to register
    # it. Once root lists it, the escalation names the app and says, before
    # the password, where it comes from (M4).
    mkdir -p /etc/nova-updater /var/lib/nova-updater
    rootnova
    mkapp a hsvc system
    local hu=https://nova.test/a/hsvc.git      # https (nova.test, see the top)
    ulist "$hu"
    : > $ESC
    local out1; out1="$(ku install hsvc 2>&1)"
    local unknown_ok=no
    [[ ! -s $ESC ]] && grep -q "nova add --system $hu" <<<"$out1" && unknown_ok=yes
    # a user-owned local path from a user catalog: no escalation at all either
    mkapp a rootsvc "user system"
    mkcat c usercat $GITROOT/a/rootsvc.git
    ku catalog add $GITROOT/c/usercat.git >/dev/null 2>&1       # user-level only
    : > $ESC
    ku install rootsvc >/dev/null 2>&1
    local local_ok=no; [[ ! -s $ESC ]] && local_ok=yes
    # root lists it now: escalated by name, the source printed first
    echo "$hu" > /etc/nova-updater/apps.list
    : > $ESC
    local out2; out2="$(ku install hsvc 2>&1)"
    local known_ok=no
    grep -q -- "install --system hsvc" $ESC && ! grep -q -- '--from' $ESC &&
        grep -q "hsvc from $hu" <<<"$out2" && known_ok=yes
    f() { [[ $unknown_ok == yes && $local_ok == yes && $known_ok == yes ]]; }
    check F16 "unknown source: no password, says 'nova add --system' ($unknown_ok); local path: no password ($local_ok); listed: escalated by name with its source shown ($known_ok)" f
}

t_F17() { # installing without a systemd user session must still finish
    stub_systemctl 1
    runuser -u $T -- env -i HOME=$TH PATH=$STUBS:/usr/bin:/bin bash $W/install.sh install --cli-only </dev/null >/dev/null 2>&1
    stub_systemctl 0
    f() { [[ -f $TH/.config/nova-updater/catalogs.list ]]; }
    check F17 "install.sh completes when 'systemctl --user' is unavailable" f
}

t_F18() { # a manifest saved with CRLF line endings must still parse
    mkapp a crlf user
    ( cd /tmp/kt-work-a-crlf && sed -i 's/$/\r/' nova.manifest && git commit -qam crlf &&
      git tag -a v1.0.1 -m x && git push -q origin HEAD --tags )
    ku add $GITROOT/a/crlf.git >/dev/null
    ku install crlf >/dev/null 2>&1
    f() { [[ -f $(urepo crlf)/.nova-installed ]]; }
    check F18 "app with a CRLF manifest installs" f
}

t_F19() { # the app-folder glob has to match the ids apps actually use
    f() { ! grep -q "org\.novanetwork\.\*\.desktop" $K; }
    check F19 "sync_app_folder does not look for org.novanetwork.* (apps use eu.novanetwork.*)" f
}

t_S5() { # a name the wrapper accepts must never be able to look like an option
    # Asserted against the pattern itself: with NAME now validated in nova too,
    # there is no longer a route that gets an option-shaped name into the
    # known-apps list to test behaviourally.
    f() { grep -q '\^\[A-Za-z0-9\]\[A-Za-z0-9\._-\]\*\$' $W/data/nova-system-update; }
    check S5 "nova-system-update's name pattern cannot match an option" f
}

t_S1() { # no credential helper on ANY network call, including ls-remote
    command -v python3 >/dev/null || { echo "skip S1   (needs python3)"; return 0; }
    # https with a throwaway certificate: nova refuses http:// (M2), so a plain
    # http server would make this pass without nova ever asking it anything
    local port=18473 log=/tmp/kt-cred.log hits=/tmp/kt-s1-hits.log
    : > $log; chmod 666 $log; : > $hits
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=127.0.0.1 \
        -keyout /tmp/kt-s1.key -out /tmp/kt-s1.crt >/dev/null 2>&1
    printf '#!/bin/sh\necho "$*" >> %s\n' "$log" > $STUBS/cred-helper; chmod +x $STUBS/cred-helper
    python3 - "$port" "$hits" <<'PY2' &
import sys, ssl, http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        open(sys.argv[2], "a").write(self.path + "\n")
        self.send_response(401); self.send_header("WWW-Authenticate", 'Basic realm="x"'); self.end_headers()
    def log_message(self, *a): pass
srv = http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain("/tmp/kt-s1.crt", "/tmp/kt-s1.key")
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
PY2
    local srv=$!; sleep 1
    mkapp a private user; ku add $GITROOT/a/private.git >/dev/null; ku install private >/dev/null
    runuser -u $T -- env HOME=$TH git config --global credential.helper $STUBS/cred-helper
    runuser -u $T -- env HOME=$TH git config --global http.sslVerify false
    echo "https://127.0.0.1:$port/private.git" > $TH/.config/nova-updater/apps.list
    ku check >/dev/null 2>&1
    kill $srv 2>/dev/null
    runuser -u $T -- env HOME=$TH git config --global --unset credential.helper
    runuser -u $T -- env HOME=$TH git config --global --unset http.sslVerify
    f() { [[ -s $hits && ! -s $log ]]; }
    check S1 "credential helper is never invoked (ls-remote path; server asked: $(wc -l < $hits) time(s))" f
}

t_S2() { # root must not resolve apps from a list the user can write
    mkapp mallory evil system 'touch /tmp/kt-ran-as-root'
    mkdir -p $TH/.config/nova-updater /etc/nova-updater /var/lib/nova-updater
    echo $GITROOT/mallory/evil.git > $TH/.config/nova-updater/apps.list; chown -R $T $TH/.config
    env -i HOME=/root XDG_CONFIG_HOME=$TH/.config USER=root PATH=$STUBS:/usr/sbin:/usr/bin:/bin \
        bash $K install --system evil </dev/null >/dev/null 2>&1
    f() { [[ ! -e /tmp/kt-ran-as-root ]]; }
    check S2 "root nova ignores HOME/XDG and user-writable lists" f
}

# ---------------------------------------------------------------------------
# Phase 4 features. Not findings — these assert that what the plan asked for
# actually behaves, so the same harness covers them.
# ---------------------------------------------------------------------------
t_P1() { # pin holds a version across updates; unpin releases it
    mkapp a pinned user 'echo installing'
    ku add $GITROOT/a/pinned.git >/dev/null
    ku install pinned >/dev/null
    release a pinned v1.1.0
    ku pin pinned v1.0.0 >/dev/null 2>&1
    ku update pinned >/dev/null 2>&1
    local held; held="$(sed -n 's/^VERSION=//p' "$(urepo pinned)/nova.manifest" | head -1)"
    ku unpin pinned >/dev/null 2>&1
    ku update pinned >/dev/null 2>&1
    local freed; freed="$(sed -n 's/^VERSION=//p' "$(urepo pinned)/nova.manifest" | head -1)"
    f() { [[ $held == 1.0.0 && $freed == 1.1.0 ]]; }
    check P1 "nova pin holds a version, nova unpin releases it (held=$held freed=$freed)" f
}

t_P8() { # pinning a CATALOG app must leave the list as it found it
    mkapp a catapp user
    mkcat c cat1 $GITROOT/a/catapp.git
    ku catalog add $GITROOT/c/cat1.git >/dev/null 2>&1
    local L=$TH/.config/nova-updater/apps.list
    local before; before="$(cat $L 2>/dev/null || true)"
    ku pin catapp v1.0.0 >/dev/null 2>&1
    local pinned; pinned="$(grep -c 'ref=v1.0.0' $L 2>/dev/null || echo 0)"
    ku unpin catapp >/dev/null 2>&1
    local after; after="$(cat $L 2>/dev/null || true)"
    f() { [[ $pinned -eq 1 && "$before" == "$after" ]]; }
    check P8 "pin then unpin of a catalog app restores apps.list exactly" f
}

t_P2() { # diff shows the installer change an update would bring
    mkapp a dif user 'echo one'
    ku add $GITROOT/a/dif.git >/dev/null; ku install dif >/dev/null
    ( cd /tmp/kt-work-a-dif &&
      sed -i 's/^VERSION=.*/VERSION=1.1.0/' nova.manifest &&
      printf '#!/usr/bin/env bash\nset -euo pipefail\necho two\n' > install.sh &&
      git commit -qam two && git tag -a v1.1.0 -m v1.1.0 && git push -q origin HEAD --tags )
    local out; out="$(ku diff dif 2>&1)"
    f() { grep -q 'install.sh changes' <<<"$out" && grep -q 'echo two' <<<"$out"; }
    check P2 "nova diff shows the installer diff an update would apply" f
}

t_P3() { # info --installer prints the script before anything runs
    mkapp a shown user 'echo "the thing that runs"'
    ku add $GITROOT/a/shown.git >/dev/null
    local out; out="$(ku info --installer shown 2>&1)"
    f() { grep -q 'the thing that runs' <<<"$out" && [[ ! -f $(urepo shown)/.nova-installed ]]; }
    check P3 "nova info --installer shows the script and installs nothing" f
}

t_P4() { # --dry-run must describe the work and do none of it
    mkapp a dry user 'touch /tmp/kt-dry-ran'
    ku add $GITROOT/a/dry.git >/dev/null
    local out rc; out="$(ku install dry --dry-run 2>&1)"; rc=$?
    # and exits 0: the plan's last [[ ]] was false for any user-scope target,
    # so under set -e a dry run of a user app "failed"
    f() { [[ $rc -eq 0 && ! -e /tmp/kt-dry-ran && ! -f $(urepo dry)/.nova-installed ]] &&
          grep -q 'install.sh' <<<"$out" && grep -q 'v1.0.0' <<<"$out"; }
    check P4 "install --dry-run names the installer and ref, runs nothing, exits 0 (rc=$rc)" f
}

t_P5() { # doctor has to actually spot a stale lock and a bad list file
    mkapp a dok user
    ku add $GITROOT/a/dok.git >/dev/null; ku install dok >/dev/null
    local L=$TH/.local/share/nova-updater/lock
    mkdir -p "$(dirname $L)"; : > $L; chown -R $T "$(dirname $L)"
    # Hold the flock from a process that is NOT the pid recorded in the file:
    # the orphaned-fd case from F6, which is the only way a lock can really be
    # stuck (if the recorded holder were gone, the kernel would have released
    # it). Same host fallback acquire_lock uses, so doctor matches on it.
    setsid bash -c "exec 9<>$L; flock 9; sleep 60" >/dev/null 2>&1 &
    local holder=$!
    sleep 1
    printf '%s pid=999999 started=now\n' "$(hostname 2>/dev/null || echo unknown)" > $L
    chown $T $L
    # a system list root would ignore
    mkdir -p /etc/nova-updater; echo "# x" > /etc/nova-updater/apps.list
    chmod 666 /etc/nova-updater/apps.list
    local out rc
    out="$(ku doctor 2>&1)"; rc=$?
    kill $holder 2>/dev/null; pkill -f "flock 9" 2>/dev/null
    f() { [[ $rc -ne 0 ]] && grep -qi 'stale' <<<"$out" &&
          grep -qi 'writable by group or other' <<<"$out"; }
    check P5 "nova doctor finds a stale lock and a world-writable system list" f
}

t_P6() { # a missing dependency is named before the installer runs, and by info
    mkapp a needy user 'echo ran'
    ( cd /tmp/kt-work-a-needy && printf 'DEPENDS=definitely-not-a-real-command\n' >> nova.manifest &&
      git commit -qam deps && git tag -a v1.0.1 -m x && git push -q origin HEAD --tags )
    ku add $GITROOT/a/needy.git >/dev/null
    local ins inf
    ins="$(ku install needy 2>&1)"
    inf="$(ku info needy 2>&1)"
    f() { grep -q 'definitely-not-a-real-command' <<<"$ins" &&
          grep -q 'definitely-not-a-real-command' <<<"$inf"; }
    check P6 "a missing DEPENDS entry is reported by install and by info" f
}

t_P7() { # a shallow metadata clone must not stop you installing an OLDER tag
    # file:// rather than a bare path: git ignores --depth on local clones, so
    # a path remote would never produce the shallow clone this is about.
    mkapp a deep user 'echo "v=$(sed -n "s/^VERSION=//p" nova.manifest|head -1)"'
    release a deep v1.1.0
    release a deep v1.2.0
    ku add "file://$GITROOT/a/deep.git" >/dev/null
    ku list >/dev/null 2>&1                 # shallow metadata clone happens here
    local shallow=no
    [[ -f $(urepo deep)/.git/shallow ]] && shallow=yes
    ku pin deep v1.0.0 >/dev/null 2>&1
    ku install deep >/dev/null 2>&1; local rc=$?
    local got; got="$(sed -n 's/^VERSION=//p' "$(urepo deep)/nova.manifest" 2>/dev/null | head -1)"
    f() { [[ $rc -eq 0 && $got == 1.0.0 ]]; }
    check P7 "an older pinned tag installs from a shallow clone (shallow=$shallow got=$got)" f
}

t_P9() { # an app listed in BOTH lists must stay reachable in both scopes
    # nova-updater's own situation: a user-list entry with no scope filter plus a
    # system-list entry asking for the system scope. app_entries dedups by name,
    # so the second was thrown away and the root half became unreachable — a
    # permanent "update available" that no command could clear.
    mkapp a dual user 'echo "scope=$NOVA_SCOPE"'
    local u; u="$(rootfix a dual)"
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    rootnova      # something for root to escalate to
    echo "$u" > /etc/nova-updater/apps.list
    ku add "$u" >/dev/null
    ku install dual >/dev/null 2>&1
    kr install --system dual >/dev/null 2>&1
    release a dual v1.1.0; rootfix a dual >/dev/null
    local line scopes status
    line="$(ku list --porcelain --check 2>/dev/null | grep '^dual')"
    scopes="$(cut -f2 <<<"$line")"; status="$(cut -f4 <<<"$line")"
    : > $ESC
    ku update dual >/dev/null 2>&1
    f() { [[ $scopes == *system* && $status == update-available ]] && grep -q dual $ESC; }
    check P9 "an app in both lists shows both scopes and its root half is reachable (scopes=$scopes status=$status)" f
}

t_P10() { # the porcelain must tell the GUI which scopes are actually installed
    mkapp a dualp "user system"
    local u; u="$(rootfix a dualp)"
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    echo "$u" > /etc/nova-updater/apps.list
    ku add "$u" >/dev/null
    ku install dualp --user >/dev/null 2>&1        # the user half only
    local line nf inst pinf
    line="$(ku list --porcelain --no-sync 2>/dev/null | grep '^dualp')"
    nf="$(awk -F'\t' '{print NF}' <<<"$line")"
    inst="$(cut -f13 <<<"$line")"
    ku pin dualp v1.0.0 >/dev/null 2>&1
    pinf="$(ku list --porcelain --no-sync 2>/dev/null | grep '^dualp' | cut -f14)"
    # at least 14: the porcelain is append-only, later fields may follow (P35)
    f() { [[ $nf -ge 14 && $inst == user && $pinf == v1.0.0 ]]; }
    check P10 "porcelain carries installed scopes and the pin (fields=$nf installed='$inst' pinned='$pinf')" f
}

t_P11() { # doctor has to check the user's OWN lists, not only root's
    # They decide which installers run as you, so one anybody local can write
    # is a way to get code executed as you.
    mkapp a ul user
    ku add $GITROOT/a/ul.git >/dev/null
    chmod 666 $TH/.config/nova-updater/apps.list
    local out rc
    out="$(ku doctor 2>&1)"; rc=$?
    f() { [[ $rc -ne 0 ]] &&
          grep -q "$TH/.config/nova-updater/apps.list is writable by group or other" <<<"$out"; }
    check P11 "nova doctor checks the user's own list files too" f
}

t_P12() { # `nova info` and `nova list` must agree about an app's scopes
    # They did not, for an app listed in both lists: list used effective_scopes
    # and info did not, so info reported scopes=user with no installed_system
    # line at all — and the GUI detail view, which is built from info, had no
    # root row to show for an app installed as root.
    mkapp a bothsc user 'echo "scope=$NOVA_SCOPE"'
    local u; u="$(rootfix a bothsc)"
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    echo "$u" > /etc/nova-updater/apps.list
    ku add "$u" >/dev/null
    ku install bothsc >/dev/null 2>&1
    kr install --system bothsc >/dev/null 2>&1
    local lsc isc isys
    lsc="$(ku list --porcelain --no-sync 2>/dev/null | awk -F'\t' '$1=="bothsc"{print $2}')"
    isc="$(ku info --porcelain bothsc 2>/dev/null | sed -n 's/^scopes=//p')"
    isys="$(ku info --porcelain bothsc 2>/dev/null | sed -n 's/^installed_system=//p')"
    f() { [[ "$lsc" == "$isc" && $lsc == *system* && $isys == 1 ]]; }
    check P12 "info and list agree on scopes (list='$lsc' info='$isc' installed_system='$isys')" f
}

t_P13() { # a user-side pin must not mark the root half update-available for ever
    # Each scope follows its OWN list entry: the user pins, root's list keeps
    # following releases. Comparing both markers against the deduped row's
    # (pinned) target made the root half permanently outdated — both halves
    # sat exactly where their configuration wanted them, `nova update` said
    # "up to date", and nothing cleared the indicator.
    mkapp a dualpin "user system"
    local u; u="$(rootfix a dualpin)"
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    rootnova
    echo "$u" > /etc/nova-updater/apps.list
    ku add "$u" >/dev/null
    ku install dualpin --user >/dev/null 2>&1
    kr install --system dualpin >/dev/null 2>&1
    release a dualpin v1.1.0; rootfix a dualpin >/dev/null
    ku pin dualpin v1.0.0 >/dev/null 2>&1
    kr update --all --system --quiet >/dev/null 2>&1   # roots timer, unpinned
    local st; st="$(ku list --porcelain --check 2>/dev/null | awk -F'\t' '$1=="dualpin"{print $4}')"
    f() { [[ $st == installed ]]; }
    check P13 "a pinned user half plus roots updated half is 'installed', not stuck (status=$st)" f
}

t_P14() { # `nova version` has to exit 0 on a machine without the system scope
    ku version >/dev/null 2>&1; local rc=$?
    f() { [[ $rc -eq 0 ]]; }
    check P14 "nova version exits 0 with no root copy installed (rc=$rc)" f
}

t_P15() { # a pin value that would corrupt the list file is refused
    mkapp a pv user
    ku add $GITROOT/a/pv.git >/dev/null
    mv $GITROOT/a/pv.git $GITROOT/a/pv.gone      # unreachable: nothing to disprove a typo
    ku pin pv 'v1 --force' >/dev/null 2>&1; local rc=$?
    f() { [[ $rc -ne 0 ]] && ! grep -q 'ref=' $TH/.config/nova-updater/apps.list; }
    check P15 "a pin value with whitespace is refused before touching the list" f
}

t_P16() { # the root phase of the bootstrap registers nova's own self-update, from root's own source
    # Under pkexec there is no SUDO_UID; the root phase must still register
    # self-update (the harness runs root with env -i, which is that environment).
    # M5: and what it registers and installs is root's choice — self-url here,
    # the canonical URL otherwise — never the user checkout's origin or files.
    selffix
    local src=$TH/checkout; rm -rf $src
    cp -r $W $src && echo '# USER-CHECKOUT-COPY' >> $src/bin/nova && chown -R $T $src
    runuser -u $T -- bash -c "cd $src && git init -q && git add -A && git -c user.email=t@e -c user.name=t commit -qm x"
    runuser -u $T -- git -C $src remote add origin https://nova.test/elsewhere/nova-updater.git
    # GIT_CONFIG_SYSTEM=/dev/null: the harness sets safe.directory='*' globally,
    # which would hide a "dubious ownership" refusal of the user's checkout
    env -i HOME=/root PATH=$STUBS:/usr/sbin:/usr/bin:/bin GIT_CONFIG_SYSTEM=/dev/null \
        bash $src/install.sh install >/dev/null 2>&1
    local reg=no own=no marker=no
    grep -qx "$ROOTGIT/self/nova-updater.git" /etc/nova-updater/apps.list 2>/dev/null &&
        ! grep -q elsewhere /etc/nova-updater/apps.list && reg=yes
    [[ -f /usr/local/bin/nova ]] && ! grep -q USER-CHECKOUT-COPY /usr/local/bin/nova && own=yes
    [[ -f /var/lib/nova-updater/repos/nova-updater/.nova-installed ]] && marker=yes
    f() { [[ $reg == yes && $own == yes && $marker == yes ]]; }
    check P16 "root bootstrap registers root's own source, not the checkout's origin ($reg), installs nova from its own clone ($own), marks it ($marker)" f
}

t_P17() { # an option value from a list must never be glob-expanded
    mkapp a globby user
    ku add $GITROOT/a/globby.git >/dev/null
    sed -i 's|globby.git$|globby.git ref=*|' $TH/.config/nova-updater/apps.list
    # files in nova's cwd that a glob would pick up
    mkdir -p $TH/cwd && touch $TH/cwd/v1.0.0 $TH/cwd/v9.9.9
    local out
    out="$(cd $TH/cwd && ku info globby 2>&1)"
    f() { grep -q 'pinned.*\*' <<<"$out" && ! grep -q 'v9.9.9' <<<"$out"; }
    check P17 "ref=* in a list stays a literal star and is not globbed against the cwd" f
}

t_P18() { # --force cannot ride the passwordless wrapper, so it must escalate directly
    mkapp a frc "user system"
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos /usr/local/libexec
    rootnova
    printf '#!/bin/sh\necho "WRAPPER $*" >> %s\nexit 0\n' "$ESC" > /usr/local/libexec/nova-system-update
    chmod +x /usr/local/libexec/nova-system-update
    local u; u="$(rootfix a frc)"
    echo "$u" > /etc/nova-updater/apps.list
    ku add "$u" >/dev/null
    ku install frc --user >/dev/null 2>&1
    kr install --system frc >/dev/null 2>&1
    : > $ESC; ku update frc >/dev/null 2>&1
    local plain; plain="$(cat $ESC)"
    : > $ESC; ku update frc --force >/dev/null 2>&1
    local forced; forced="$(cat $ESC)"
    # pkexec itself is stubbed and logs its argv, so the wrapper shows up as the
    # program pkexec was asked to run rather than by running
    f() { grep -q 'nova-system-update' <<<"$plain" && ! grep -q 'nova-system-update' <<<"$forced" &&
          grep -q -- '--force' <<<"$forced"; }
    check P18 "plain update uses the wrapper; --force escalates directly and carries the flag" f
}

t_P19() { # a "Nova Tools" folder the user made by hand must be adopted, not duplicated
    # gsettings stub backed by a flat file, so the app-folder logic can run
    # without a GNOME session
    cat > $STUBS/gsettings <<'EOF'
#!/usr/bin/env bash
db=/tmp/kt-gsettings.db; touch "$db"
case "$1" in
  get) k="$2|$3"; v="$(grep -F -- "$k=" "$db" | tail -1 | cut -d= -f2-)"
       if [[ -z $v ]]; then case "$3" in folder-children|apps|categories) echo "@as []";; *) echo "''";; esac
       else echo "$v"; fi ;;
  set) k="$2|$3"; { grep -vF -- "$k=" "$db" || true; } > "$db.tmp"; echo "$k=$4" >> "$db.tmp"; mv "$db.tmp" "$db"
       echo "SET $3" >> /tmp/kt-gsettings.log ;;
  reset-recursively) { grep -vF -- "$2|" "$db" || true; } > "$db.tmp"; mv "$db.tmp" "$db" ;;
esac
EOF
    chmod +x $STUBS/gsettings; : > /tmp/kt-gsettings.db; chmod 666 /tmp/kt-gsettings.db
    : > /tmp/kt-gsettings.log; chmod 666 /tmp/kt-gsettings.log
    local apps=$TH/.local/share/applications; mkdir -p $apps
    touch $apps/eu.novanetwork.One.desktop $apps/eu.novanetwork.Two.desktop; chown -R $T $TH/.local
    local G=org.gnome.desktop.app-folders B=/org/gnome/desktop/app-folders/folders
    # the user dragged One into a folder of their own and named it Nova Tools;
    # an earlier nova then built a second folder with the same name
    $STUBS/gsettings set $G folder-children "['Mine', 'nova-tools']"
    $STUBS/gsettings set "$G.folder:$B/Mine/" name "'Nova Tools'"
    $STUBS/gsettings set "$G.folder:$B/Mine/" apps "['eu.novanetwork.One.desktop']"
    $STUBS/gsettings set "$G.folder:$B/nova-tools/" name "'Nova Tools'"
    $STUBS/gsettings set "$G.folder:$B/nova-tools/" apps "['eu.novanetwork.One.desktop', 'eu.novanetwork.Two.desktop']"
    # the stub replaces the db with mv; in sticky /tmp only the owner may do that
    chown $T /tmp/kt-gsettings.db
    mkapp a fold user
    ku add $GITROOT/a/fold.git >/dev/null
    KENV="DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent" ku install fold >/dev/null 2>&1
    local kids mine
    kids="$($STUBS/gsettings get $G folder-children)"
    mine="$($STUBS/gsettings get "$G.folder:$B/Mine/" apps)"
    f() { [[ $kids != *nova-tools* && $kids == *"'Mine'"* && $mine == *One.desktop* && $mine == *Two.desktop* ]]; }
    check P19 "a user-made Nova Tools folder is adopted and the duplicate removed (children=$kids)" f
    # P21: a second run with nothing to change must write nothing — rewriting
    # identical values gave GNOME Shell a folder to re-render on every tick
    local before after
    before="$(grep -c SET /tmp/kt-gsettings.log || true)"
    KENV="DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent" ku update fold --user >/dev/null 2>&1
    after="$(grep -c SET /tmp/kt-gsettings.log || true)"
    rm -f $STUBS/gsettings
    f21() { [[ ${before:-0} -gt 0 && "${after:-0}" == "${before:-0}" ]]; }
    check P21 "a no-op folder sync writes nothing to dconf (writes: first run $before, second run +$(( ${after:-0} - ${before:-0} )))" f21
}

t_P20() { # an unusable list entry is reported WITH the file it sits in
    mkapp a named user
    ku add $GITROOT/a/named.git >/dev/null
    echo "nova-killswitch" >> $TH/.config/nova-updater/apps.list      # what an old `nova add <name>` wrote
    local out; out="$(ku list --no-sync 2>&1 >/dev/null)"
    f() { grep -q "$TH/.config/nova-updater/apps.list" <<<"$out" && grep -q "'nova-killswitch'" <<<"$out"; }
    check P20 "an unusable entry warning names the list file it came from" f
}

t_P22() { # on a user-only machine a dual-scope app installs its user half and says what the root half needs
    mkapp a halfapp "user system" 'echo "scope=$NOVA_SCOPE"'
    # the bootstrap runs from nova's own checkout in the user's repos dir,
    # which a real install always has and the harness has to provide
    mkdir -p $TH/.local/share/nova-updater/repos && cp -r $W $TH/.local/share/nova-updater/repos/nova-updater
    chown -R $T $TH/.local
    local hu=https://nova.test/a/halfapp.git
    ku add "$hu" >/dev/null
    : > $ESC
    local out rc; out="$(ku install halfapp 2>&1)"; rc=$?
    # 2.4 (D4): root installs only sources it lists, so the root half waits for
    # an explicit `nova add --system` — no password is asked for here at all
    local first=no
    [[ $rc -ne 0 && -f $(urepo halfapp)/.nova-installed && ! -s $ESC ]] &&
        grep -q "nova add --system $hu" <<<"$out" && first=yes
    # ...and that step sets the system scope up on the spot (one password; the
    # harness's pkexec stub refuses it)
    : > $ESC
    ku add --system "$hu" >/dev/null 2>&1
    # one escalation that sets the scope up AND registers (one password)
    local boot=no
    [[ "$(wc -l < $ESC)" -eq 1 ]] && grep -q 'nova-setup .*install.sh add --system' $ESC && boot=yes
    # An app from the DEFAULT catalog needs no registering: the bootstrap gives
    # root that catalog, so `nova install` sets the scope up with one password.
    # (The real catalog URL is mapped onto a fixture for this check only.)
    mkapp a defapp "user system"
    mkcat c defcat https://nova.test/a/defapp.git
    local dc; dc="https://github.com/$(sed -n 's/^NOVA_ORG="\([^"]*\)".*/\1/p' $K)/nova-catalog.git"
    git config --system "url.$GITROOT/c/defcat.git.insteadOf" "$dc"
    ku catalog add "$dc" >/dev/null 2>&1
    : > $ESC
    ku install defapp >/dev/null 2>&1
    git config --system --unset "url.$GITROOT/c/defcat.git.insteadOf"
    # one escalation that sets the scope up AND installs the root half
    local defboot=no
    [[ "$(wc -l < $ESC)" -eq 1 ]] && grep -q 'nova-setup .*install.sh install --system defapp' $ESC && defboot=yes
    f() { [[ $first == yes && $boot == yes && $defboot == yes ]]; }
    check P22 "user half installs, root half asks for no password (ok=$first); 'nova add --system' sets up + registers in one escalation (ok=$boot); a default-catalog app sets up + installs in one (ok=$defboot)" f
}

t_P23() { # --with-system=manual: root-owned nova and lists, nothing that runs as root unattended
    selffix                      # root installs from its own clone of this tree (M5)
    local src=$TH/checkout; rm -rf $src; cp -r $W $src; chown -R $T $src
    rootphase() { env -i HOME=/root PATH=$STUBS:/usr/sbin:/usr/bin:/bin bash $src/install.sh install "$@" >/dev/null 2>&1; }
    rootphase --with-system=manual
    local have_nova=0 have_mode="" stray=0
    [[ -x /usr/local/bin/nova && -f /etc/nova-updater/apps.list ]] && have_nova=1
    have_mode="$(cat /etc/nova-updater/mode 2>/dev/null)"
    for f in /usr/local/libexec/nova-system-update /etc/polkit-1/rules.d/50-nova-updater.rules \
             /etc/systemd/system/nova-updater-system.timer /etc/systemd/system/nova-updater-system.service; do
        [[ -e $f ]] && stray=$((stray+1))
    done
    # an old root timer (nova <= 1.8) must be cleaned up by any mode
    mkdir -p /etc/systemd/system; touch /etc/systemd/system/nova-updater-system.timer
    rootphase --with-system=manual
    [[ -e /etc/systemd/system/nova-updater-system.timer ]] && stray=$((stray+10))
    local doc; doc="$(ku doctor 2>&1)"
    # (the USER timer line always complains under the systemctl stub — only the
    # system-timer complaint is the one manual mode must not raise)
    f() { [[ $have_nova -eq 1 && $have_mode == manual && $stray -eq 0 ]] &&
          grep -q 'manual mode' <<<"$doc" && ! grep -q 'wrapper is missing' <<<"$doc"; }
    check P23 "manual mode installs root nova + lists and no wrapper/polkit; an old root timer is removed (mode=$have_mode stray=$stray)" f
    # P24: the modes are one command apart, in both directions
    # plain --with-system KEEPS the recorded mode (a re-run must never flip a
    # deliberate manual choice back to passwordless); =auto is the switch
    rootphase --with-system=auto       # back to auto: wrapper + rule appear, still no timer
    local up=0; for f in /usr/local/libexec/nova-system-update /etc/polkit-1/rules.d/50-nova-updater.rules; do
        [[ -e $f ]] && up=$((up+1)); done
    [[ -e /etc/systemd/system/nova-updater-system.timer ]] && up=$((up+10))
    local m1; m1="$(cat /etc/nova-updater/mode)"
    rootphase --with-system=manual     # and vanish again
    local down=0; for f in /usr/local/libexec/nova-system-update /etc/polkit-1/rules.d/50-nova-updater.rules; do
        [[ -e $f ]] && down=$((down+1)); done
    f24() { [[ $up -eq 2 && $m1 == auto && $down -eq 0 && "$(cat /etc/nova-updater/mode)" == manual ]]; }
    check P24 "switching auto<->manual adds and removes wrapper + polkit rule, never a root timer (auto=$up/2, manual again=$down/2)" f24
}

t_P25() { # the USER timer updates system halves through the wrapper; unattended it never prompts
    mkapp a both "user system"
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos /usr/local/libexec
    rootnova
    printf '#!/bin/sh\necho "WRAPPER $*" >> %s\nexit 0\n' "$ESC" > /usr/local/libexec/nova-system-update
    chmod +x /usr/local/libexec/nova-system-update
    local u; u="$(rootfix a both)"
    echo "$u" > /etc/nova-updater/apps.list
    ku add "$u" >/dev/null
    ku install both --user >/dev/null 2>&1; kr install --system both >/dev/null 2>&1
    release a both v1.1.0; rootfix a both >/dev/null
    : > $ESC
    KENV="NOVA_UNATTENDED=1" ku update --all >/dev/null 2>&1; local rc1=$?
    local via; via="$(cat $ESC)"
    # The stub wrapper only logs, so the root half stays behind; since R1 the
    # user half waits for it and the run fails (D7). What P25 is about is that
    # the timer asked the wrapper, by name.
    f() { grep -q 'nova-system-update' <<<"$via" && grep -q both <<<"$via"; }
    check P25 "unattended 'update --all' reaches the system half through the wrapper (rc=$rc1)" f
    # P26: manual mode (no wrapper): unattended must skip, never prompt. Since
    # R1 the user half waits with it, and that is reported as a failure (D7).
    rm -f /usr/local/libexec/nova-system-update; : > $ESC
    KENV="NOVA_UNATTENDED=1" ku update --all >/dev/null 2>&1; local rc2=$?
    f26() { [[ $rc2 -ne 0 && ! -s $ESC ]]; }
    check P26 "unattended without the wrapper: system half skipped, nothing escalated, the waiting user half fails the run (rc=$rc2)" f26
}

t_P27() { # an installer can call the tool it just installed by NAME, on every route to it
    # The routes hand it different PATHs: pkexec gives root
    # /usr/sbin:/usr/bin:/sbin:/bin:/root/bin (no /usr/local/bin), and a user
    # manager without the desktop's environment has no ~/.local/bin. kr and ku
    # in this harness have exactly those gaps; the third route is the real
    # wrapper, run in pkexec's exact environment.
    local body='mkdir -p "$NOVA_PREFIX/bin"
printf "#!/bin/sh\necho probe-ok\n" > "$NOVA_PREFIX/bin/pathprobe-$NOVA_SCOPE"
chmod +x "$NOVA_PREFIX/bin/pathprobe-$NOVA_SCOPE"
pathprobe-$NOVA_SCOPE'
    mkapp a pathprobe "user system" "$body"
    resign a pathprobe v1.0.0 $KEYA            # the wrapper updates signed releases only (H4)
    local u; u="$(rootfix a pathprobe)"
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    echo "$u" > /etc/nova-updater/apps.list
    ku add "$u" >/dev/null
    ku install pathprobe --user >/dev/null 2>&1; local ru=$?
    kr install --system pathprobe >/dev/null 2>&1; local rs=$?
    rootnova
    install -Dm755 $W/data/nova-system-update /usr/local/libexec/nova-system-update
    release_signed a pathprobe v1.1.0 $KEYA; rootfix a pathprobe >/dev/null
    env -i HOME=/root USER=root PATH=/usr/sbin:/usr/bin:/sbin:/bin:/root/bin \
        bash /usr/local/libexec/nova-system-update pathprobe >/dev/null 2>&1
    local want got
    want="$(git -C /tmp/kt-work-a-pathprobe rev-parse 'v1.1.0^{commit}')"
    got="$(head -1 /var/lib/nova-updater/repos/pathprobe/.nova-installed 2>/dev/null)"
    rm -f /usr/local/bin/pathprobe-system
    f() { [[ $ru -eq 0 && $rs -eq 0 && $got == "$want" ]]; }
    check P27 "installer finds its fresh tool by name: user=$ru root=$rs wrapper-update=$([[ $got == "$want" ]] && echo ok || echo FAILED)" f
}

t_P28() { # DEPENDS is checked with the PATH the installer will get, not nova's own
    # The provider plugins declare DEPENDS=nova-proxy — a command nova-proxy
    # installs into ~/.local/bin. In miniature: provider installs the tool, consumer
    # depends on it, and nova's own PATH (here, like a headless user manager)
    # has no ~/.local/bin.
    mkapp a provider user 'mkdir -p "$NOVA_PREFIX/bin"; printf "#!/bin/sh\n" > "$NOVA_PREFIX/bin/provtool"; chmod +x "$NOVA_PREFIX/bin/provtool"'
    mkapp a consumer user 'echo consumer-ran'
    ( cd /tmp/kt-work-a-consumer && printf 'DEPENDS=provtool\n' >> nova.manifest &&
      git commit -qam deps && git tag -a v1.0.1 -m x && git push -q origin HEAD --tags )
    ku add $GITROOT/a/provider.git >/dev/null; ku add $GITROOT/a/consumer.git >/dev/null
    ku install provider >/dev/null 2>&1
    local out; out="$(ku install consumer 2>&1)"
    f() { [[ -x $TH/.local/bin/provtool ]] && ! grep -q 'not here: provtool' <<<"$out"; }
    check P28 "a DEPENDS command another app put in ~/.local/bin is not reported missing" f
}

t_P29() { # `nova update nova-updater` typed in a terminal escalates ONCE
    # nova-updater's own install.sh, run by nova as the user-half installer,
    # also updated the system half whenever stdin was a terminal — and then
    # nova's dispatch did it again: two root updates, and in manual mode two
    # password prompts. It needs a tty to happen, so the timer never showed it.
    local w=/tmp/kt-work-self; rm -rf $w; mkdir -p $w $GITROOT/d
    cp -r $W/. $w/
    ( cd $w && git init -q && git add -A && git commit -qm one && git tag -a v0.0.1 -m v0.0.1 &&
      git commit -q --allow-empty -m two && git tag -a v0.0.2 -m v0.0.2 &&
      git clone -q --bare . $GITROOT/d/nova-updater.git )
    chown -R $T $GITROOT/d
    local src; src="$(rootfix d nova-updater)"
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    echo "$src" > /etc/nova-updater/apps.list
    ku add "$src" >/dev/null
    local u r=/var/lib/nova-updater/repos/nova-updater; u="$(urepo nova-updater)"
    runuser -u $T -- git clone -q "$src" $u
    runuser -u $T -- git -C $u -c advice.detachedHead=false checkout -q v0.0.1
    runuser -u $T -- bash -c "git -C $u rev-parse HEAD > $u/.nova-installed"
    git clone -q "$src" $r
    git -C $r -c advice.detachedHead=false checkout -q v0.0.1
    git -C $r rev-parse HEAD > $r/.nova-installed
    rootnova        # the system scope exists
    : > $ESC
    # a real pty: the duplicate only happens when stdin is a terminal
    python3 -c 'import pty, sys; pty.spawn(sys.argv[1:])' \
        runuser -u $T -- env -i HOME=$TH USER=$T PATH=$STUBS:/usr/bin:/bin NOVA_LOCK_WAIT=3 \
        bash $K update nova-updater </dev/null >/dev/null 2>&1
    local n; n="$(grep -c 'nova-updater' $ESC || true)"
    f() { [[ ${n:-0} -eq 1 ]]; }
    check P29 "from a terminal the system half of nova-updater is escalated once, not twice (escalations: ${n:-0})" f
}

t_P30() { # installing an app installs the nova app it DEPENDS on first — visibly, no false warning
    # The dependency's whole installation used to run inside miss="$(…)", so its
    # output vanished into the "missing" list and came back as a warning that
    # it was "not here" — even after it had installed fine.
    mkapp a hostapp user 'mkdir -p "$NOVA_PREFIX/bin"; printf "#!/bin/sh\n" > "$NOVA_PREFIX/bin/hostapp"; chmod +x "$NOVA_PREFIX/bin/hostapp"; echo HOST-INSTALLER-RAN'
    mkapp a plugapp user 'echo PLUG-INSTALLER-RAN'
    ( cd /tmp/kt-work-a-plugapp && printf 'DEPENDS=hostapp\n' >> nova.manifest &&
      git commit -qam dep && git tag -a v1.0.1 -m x && git push -q origin HEAD --tags )
    mkcat c cat1 $GITROOT/a/hostapp.git $GITROOT/a/plugapp.git
    ku catalog add $GITROOT/c/cat1.git >/dev/null 2>&1
    local dry; dry="$(ku install plugapp --dry-run 2>&1)"     # says so before doing it
    local out rc; out="$(ku install plugapp 2>&1)"; rc=$?
    f() { [[ $rc -eq 0 && -f $(urepo hostapp)/.nova-installed && -f $(urepo plugapp)/.nova-installed ]] &&
          grep -q 'installs hostapp' <<<"$dry" &&
          grep -q 'HOST-INSTALLER-RAN' <<<"$out" && ! grep -q 'not here' <<<"$out"; }
    check P30 "a plugin's host app: announced by --dry-run, installed first, visibly, no false 'not here'" f
}

t_P31() { # a dependency is only auto-installed in the dependent's own scope
    # A user app needing a system-only app ran install_one for the system scope
    # as the USER; as root, a user-only dependency went into /root/.local.
    mkapp a sysdep system 'echo SYSDEP-RAN'
    mkapp a userapp user 'echo USERAPP-RAN'
    ( cd /tmp/kt-work-a-userapp && printf 'DEPENDS=sysdep\n' >> nova.manifest &&
      git commit -qam dep && git tag -a v1.0.1 -m x && git push -q origin HEAD --tags )
    mkcat c cat1 $GITROOT/a/sysdep.git $GITROOT/a/userapp.git
    ku catalog add $GITROOT/c/cat1.git >/dev/null 2>&1
    mkdir -p /var/lib/nova-updater; : > $ESC
    local out; out="$(ku install userapp 2>&1)"
    f() { [[ -f $(urepo userapp)/.nova-installed && ! -s $ESC ]] &&
          grep -q 'nova install sysdep' <<<"$out" && ! grep -qi 'did not install\|permission denied' <<<"$out"; }
    check P31 "a user app's system-only dependency is not attempted unprivileged; it says 'nova install sysdep'" f
}

t_P32() { # a DEPENDS word is resolved only where the app came from, or in a list on this machine
    # Dependency confusion: catalog A's app says DEPENDS=helper, catalog B lists a
    # repo called helper. Installing B's repo runs code nobody chose — and a
    # hostile catalog could claim any common command name that way.
    mkapp a needer user 'echo NEEDER-RAN'
    ( cd /tmp/kt-work-a-needer && printf 'DEPENDS=helper\n' >> nova.manifest &&
      git commit -qam dep && git tag -a v1.0.1 -m x && git push -q origin HEAD --tags )
    mkapp b helper user 'touch /tmp/kt-confused'
    mkcat c catA $GITROOT/a/needer.git
    mkcat d catB $GITROOT/b/helper.git
    ku catalog add $GITROOT/c/catA.git >/dev/null 2>&1
    ku catalog add $GITROOT/d/catB.git >/dev/null 2>&1
    ku install needer >/dev/null 2>&1
    local confused=no; [[ -e /tmp/kt-confused ]] && confused=yes
    # ...but a repo the user added to their OWN list is their choice: allowed
    ku add $GITROOT/b/helper.git >/dev/null 2>&1
    ku install needer >/dev/null 2>&1
    local chosen=no; [[ -f $(urepo helper)/.nova-installed ]] && chosen=yes
    f() { [[ -f $(urepo needer)/.nova-installed && $confused == no && $chosen == yes ]]; }
    check P32 "no dependency pulled from another catalog (pulled=$confused); one in your own list is (installed=$chosen)" f
}


t_P33() { # a catalog entry reads back as (source, url, options) — no field shift
    # app_entries_raw printed url<TAB>opts<TAB>source. For a catalog entry with
    # no options the two tabs collapse when read (a tab is IFS whitespace), so
    # the catalog's path became the app's "options" and its source read empty:
    # visible as a warning naming no file for a bad catalog line, and fatal to
    # anything keyed on the source, such as finding an app's dependencies.
    mkcat c badcat "nova-killswitch"
    ku catalog add $GITROOT/c/badcat.git >/dev/null 2>&1
    local out; out="$(ku list --no-sync 2>&1 >/dev/null)"
    f() { grep -q "catalogs/badcat/apps.list: 'nova-killswitch'" <<<"$out"; }
    check P33 "an unusable catalog line is reported with its catalog's file, not an empty one" f
}

t_P34() { # a self-update that replaced both copies does not report the fresh root copy as skew
    # The process running `nova update nova-updater` is still the OLD version in
    # memory after both copies on disk were replaced. It compared the new root
    # copy with its own NOVA_VERSION and warned "this one is <old> — update it
    # now". Reproduced exactly: old code in memory (bash -c), new file at $0.
    rootnova
    install -Dm755 $K $TH/.local/bin/nova; chown -R $T $TH/.local
    # the old code in a file and SOURCED, with $0 still the path on disk: a
    # `bash -c "$old"` stopped working once bin/nova outgrew the kernel's
    # 128 KiB limit for one argument
    sed 's/^NOVA_VERSION=.*/NOVA_VERSION=0.0.1/' $K > /tmp/kt-old-nova; chmod 644 /tmp/kt-old-nova
    mkapp a skewapp user
    ku add $GITROOT/a/skewapp.git >/dev/null; ku install skewapp >/dev/null 2>&1
    local out; out="$(runuser -u $T -- env -i HOME=$TH USER=$T PATH=$STUBS:/usr/bin:/bin NOVA_LOCK_WAIT=3 \
        bash -c 'source /tmp/kt-old-nova "$@"' $TH/.local/bin/nova update skewapp </dev/null 2>&1)"
    f() { ! grep -q 'root-owned copy of nova is' <<<"$out" && grep -q 'skewapp' <<<"$out"; }
    check P34 "no false version-skew warning from the old process that just updated both copies" f
}

t_P35() { # an app's own icon reaches the GUI: list --porcelain field 15 is its ICON=
    # Each app ships its icon and names it in its manifest; the GUI draws that
    # file from the clone (field 11). Appended, so no earlier field moves, and an
    # app without an icon still prints all 15 fields with the last one empty.
    mkapp a iconapp user
    ( cd /tmp/kt-work-a-iconapp && mkdir -p data &&
      printf '<svg xmlns="http://www.w3.org/2000/svg"/>\n' > data/iconapp.svg &&
      echo 'ICON=data/iconapp.svg' >> nova.manifest && git add -A )
    release a iconapp v1.1.0
    mkapp a plainapp user
    ku add $GITROOT/a/iconapp.git >/dev/null; ku add $GITROOT/a/plainapp.git >/dev/null
    local out; out="$(ku list --porcelain 2>/dev/null)"     # syncs: the manifests come from the clones
    # NF>=15: append-only, later fields follow (16 origin, 17 root-known: M4)
    f() { awk -F'\t' '$1=="iconapp"  && NF>=15 && $15=="data/iconapp.svg" && $11!="" {a=1}
                      $1=="plainapp" && NF>=15 && $15==""                            {b=1}
                      END {exit !(a && b)}' <<<"$out"; }
    check P35 "list --porcelain appends the app's ICON as field 15 (empty when it has none)" f
}

t_P36() { # root follows a local path only if root owns it, all the way up — catalog or its own list
    # valid_url accepted /path and file:// from any source. A trusted catalog
    # that lists a user-writable directory would have had root clone and run
    # whatever its owner put there, on the next passwordless update.
    mkapp a localapp "system"                      # $GITROOT/a is owned by the test user
    mkcat c rootcat $GITROOT/a/localapp.git
    kr catalog add --system https://nova.test/c/rootcat.git >/dev/null 2>&1
    local userowned rootowned
    userowned="$(kr list --porcelain 2>/dev/null | cut -f1)"
    # root-owned all the way up (H1), at the same path the catalog names
    chown root:root $GITROOT; chown -R root:root $GITROOT/a
    rootowned="$(kr list --porcelain 2>/dev/null | cut -f1)"
    chown $T $GITROOT; chown -R $T $GITROOT/a
    # D1 (FIXPLAN-2.4): the system list gets the same rule. Anyone who can
    # write the repo could otherwise have root run it, without a password.
    kr catalog remove --system https://nova.test/c/rootcat.git >/dev/null 2>&1
    mkdir -p /etc/nova-updater; echo "$GITROOT/a/localapp.git" > /etc/nova-updater/apps.list
    local listuser listroot
    listuser="$(kr list --porcelain --no-sync 2>/dev/null | cut -f1)"
    rootfix a localapp > /etc/nova-updater/apps.list
    listroot="$(kr list --porcelain --no-sync 2>/dev/null | cut -f1)"
    f() { ! grep -qx localapp <<<"$userowned" && grep -qx localapp <<<"$rootowned" &&
          ! grep -qx localapp <<<"$listuser" && grep -qx localapp <<<"$listroot"; }
    check P36 "as root, a local path counts only when root owns it all the way up, from a catalog or from root's own list" f
}

t_P37() { # uninstalling without a systemd user session must still remove the files
    # `systemctl --user daemon-reload` ran unguarded under set -e, so over ssh
    # or in a container the uninstall stopped there with every binary in place.
    runuser -u $T -- env -i HOME=$TH PATH=$STUBS:/usr/bin:/bin bash $W/install.sh install --cli-only </dev/null >/dev/null 2>&1
    stub_systemctl 1
    runuser -u $T -- env -i HOME=$TH PATH=$STUBS:/usr/bin:/bin bash $W/install.sh uninstall </dev/null >/dev/null 2>&1
    stub_systemctl 0
    f() { [[ ! -e $TH/.local/bin/nova ]]; }
    check P37 "install.sh uninstall completes when 'systemctl --user' is unavailable" f
}

# ---------------------------------------------------------------------------
# FIXPLAN-2.4.md. Same rule: each prints BUG on 2.3.2 and ok once fixed.
# The GUI findings (U*) have no check here; the plan lists manual steps.
# ---------------------------------------------------------------------------
t_H1() { # a user-owned local repo must never become something root runs
    # Anyone running as the user could commit a new tag there and have the
    # passwordless wrapper install it as root.
    mkapp a lp system 'touch /tmp/kt-h1-ran'
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    echo "$GITROOT/a/lp.git" > /etc/nova-updater/apps.list
    local listed m1=no m2=no appended=no doctor=no
    listed="$(kr list --porcelain --no-sync 2>/dev/null | cut -f1)"
    local doc; doc="$(kr doctor 2>&1)"        # exits 1 here, so not in a pipeline
    grep -q "root ignores '$GITROOT/a/lp.git'" <<<"$doc" && doctor=yes
    kr install --system lp >/dev/null 2>&1
    [[ -f /var/lib/nova-updater/repos/lp/.nova-installed ]] && m1=yes
    # the same path handed over by the user side, as the GUI's --from does
    rm -rf /var/lib/nova-updater/repos/lp /tmp/kt-h1-ran; : > /etc/nova-updater/apps.list
    kr install --system lp --from "$GITROOT/a/lp.git" >/dev/null 2>&1
    [[ -f /var/lib/nova-updater/repos/lp/.nova-installed ]] && m2=yes
    grep -q "$GITROOT/a/lp.git" /etc/nova-updater/apps.list && appended=yes
    f() { ! grep -qx lp <<<"$listed" && [[ $m1 == no && $m2 == no && $appended == no && $doctor == yes ]]; }
    check H1 "root ignores a user-owned local repo, from its list or --from (via list: installed=$m1; --from: installed=$m2 recorded=$appended; doctor says so: $doctor)" f
}

t_H2() { # pressing Tab must never run code from a catalog
    # compgen -W expands every word it is given, $(…) included, and an app
    # name falls back to the URL's basename, which nothing validated.
    ulist 'https://example.invalid/$(touch${IFS}kt-pwned).git'
    local bin=/tmp/kt-h2bin cwd=/tmp/kt-h2cwd
    mkdir -p $bin $cwd; chown $T $cwd
    # bin/nova may have lost its exec bit on the way here; completion needs `nova` on PATH
    printf '#!/bin/sh\nexec bash %s "$@"\n' "$K" > $bin/nova; chmod 755 $bin/nova
    runuser -u $T -- env -i HOME=$TH USER=$T PATH=$bin:/usr/bin:/bin bash -c \
        "cd $cwd && source $W/data/bash-completion/nova && COMP_WORDS=(nova install '') && COMP_CWORD=2 && _nova" \
        </dev/null >/dev/null 2>&1
    local pwned=no; [[ -e $cwd/kt-pwned ]] && pwned=yes
    local rows; rows="$(ku list --porcelain --no-sync 2>/dev/null | cut -f1)"
    f() { [[ $pwned == no ]] && ! grep -qF '$(' <<<"$rows"; }
    check H2 "a \$(…) in a URL's basename is neither run by completion (ran=$pwned) nor listed as a name" f
}

t_H3() { # a repo's basename must never become a command-line option
    # The GUI runs `nova install <name>`: an app called --all installed everything.
    ulist https://example.invalid/--all.git https://example.invalid/-x.git
    local names; names="$(ku list --porcelain --no-sync 2>/dev/null | cut -f1)"
    ku add https://example.invalid/--purge.git >/dev/null 2>&1; local rc=$?
    f() { ! grep -q '^-' <<<"$names" && [[ $rc -ne 0 ]]; }
    check H3 "no listed name starts with '-', and 'nova add …/--purge.git' is refused (rc=$rc)" f
}

t_M1() { # a catalog must not choose an older ref, or a branch, for what root installed
    mkapp a dg system
    release a dg v1.1.0
    ( cd /tmp/kt-work-a-dg && git commit -q --allow-empty -m 'untagged work' && git push -q origin HEAD )
    local app cat; app="$(rootfix a dg)"
    mkcat c dgcat "$app"; cat="$(rootfix c dgcat)"
    kr catalog add --system "$cat" >/dev/null 2>&1
    kr install --system dg >/dev/null 2>&1
    local want m=/var/lib/nova-updater/repos/dg/.nova-installed got_ref got_branch
    want="$(git -C /tmp/kt-work-a-dg rev-parse 'v1.1.0^{commit}')"
    catset() { ( cd /tmp/kt-cat-c-dgcat && printf '%s\n' "$1" > apps.list &&
                 git commit -qam "$1" && git push -q "$cat" HEAD:main ); }
    catset "$app ref=v1.0.0"
    kr update --all --system >/dev/null 2>&1
    got_ref="$(head -1 $m 2>/dev/null)"
    catset "$app branch=main"
    kr update --all --system >/dev/null 2>&1
    got_branch="$(head -1 $m 2>/dev/null)"
    # and the remote itself: deleting the newest tag must not roll root back
    catset "$app"
    git -C "$app" tag -d v1.1.0 >/dev/null
    kr update --all --system >/dev/null 2>&1
    local got_deleted; got_deleted="$(head -1 $m 2>/dev/null)"
    st() { [[ $1 == "$want" ]] && echo stayed || echo moved; }
    f() { [[ -n $want && $got_ref == "$want" && $got_branch == "$want" && $got_deleted == "$want" ]]; }
    check M1 "root stays on v1.1.0 when its catalog says ref=v1.0.0 ($(st "$got_ref")), branch=main ($(st "$got_branch")), or v1.1.0 is deleted upstream ($(st "$got_deleted"))" f
}

t_M2() { # https only — root (invariant 7) and, per D2, the user too
    mkdir -p /etc/nova-updater
    kr add --system http://example.invalid/x.git >/dev/null 2>&1; local rc=$?
    echo http://example.invalid/y.git >> /etc/nova-updater/apps.list
    mkcat c httpcat http://example.invalid/z.git
    local cat; cat="$(rootfix c httpcat)"
    kr catalog add --system "$cat" >/dev/null 2>&1
    local names; names="$(kr list --porcelain --no-sync 2>/dev/null | cut -f1)"
    ku add http://example.invalid/ux.git >/dev/null 2>&1; local urc=$?
    ku catalog add http://example.invalid/ucat.git >/dev/null 2>&1; local crc=$?
    ulist http://example.invalid/uy.git
    local unames; unames="$(ku list --porcelain --no-sync 2>/dev/null | cut -f1)"
    f() { [[ $rc -ne 0 && $urc -ne 0 && $crc -ne 0 ]] && ! grep -qxE 'x|y|z' <<<"$names" && ! grep -qxE 'ux|uy' <<<"$unames"; }
    check M2 "http:// refused: root add (rc=$rc), user add (rc=$urc), catalog add (rc=$crc); listed as root: $(grep -xE 'x|y|z' <<<"$names" | tr '\n' ' ')user: $(grep -xE 'ux|uy' <<<"$unames" | tr '\n' ' ')" f
}

t_M3() { # nothing untrusted reaches the terminal with its escape sequences intact
    local e=$'\033'
    mkapp a esc user "echo visible # ${e}[8mconcealed"
    ku add $GITROOT/a/esc.git >/dev/null; ku install esc >/dev/null 2>&1
    ( cd /tmp/kt-work-a-esc && sed -i 's/^VERSION=.*/VERSION=1.1.0/' nova.manifest &&
      printf 'echo also # %s[2Khidden\n' "$e" >> install.sh &&
      git commit -qam "harmless ${e}[8msubject" && git tag -a v1.1.0 -m v1.1.0 && git push -q origin HEAD --tags )
    local diff inst cat
    diff="$(ku diff esc 2>&1)"
    inst="$(ku info --installer esc 2>&1)"
    mkcat c esccat
    ( cd /tmp/kt-cat-c-esccat && printf 'NAME=nice%s[8mcat\nDESCRIPTION=ok\n' "$e" > catalog.manifest &&
      git commit -qam name && git push -q $GITROOT/c/esccat.git HEAD:main )
    ku catalog add $GITROOT/c/esccat.git >/dev/null 2>&1
    cat="$(ku catalog list 2>&1)"
    local where=""
    [[ $diff == *"$e"* ]] && where+="diff "
    [[ $inst == *"$e"* ]] && where+="info-installer "
    [[ $cat == *"$e"* ]] && where+="catalog-list "
    f() { [[ -z $where ]]; }
    check M3 "no raw ESC from an installer, a commit subject or a catalog NAME (found in: ${where:-nowhere})" f
}

t_M6() { # the installer that runs is a regular file inside the clone
    printf '#!/bin/sh\ntouch /tmp/kt-ran\n' > /tmp/kt-outside.sh; chmod 755 /tmp/kt-outside.sh
    # (a) INSTALLER= climbs out of the clone
    mkapp a m6a user
    ( cd /tmp/kt-work-a-m6a && echo 'INSTALLER=../../../../../../../../../../tmp/kt-outside.sh' >> nova.manifest &&
      git commit -qam out && git tag -a v1.0.1 -m x && git push -q origin HEAD --tags )
    ku add $GITROOT/a/m6a.git >/dev/null
    ku install m6a >/dev/null 2>&1; local rca=$? rana=no
    [[ -e /tmp/kt-ran ]] && rana=yes; rm -f /tmp/kt-ran
    # (b) install.sh is a symlink to a file outside it
    mkapp a m6b user
    ( cd /tmp/kt-work-a-m6b && rm install.sh && ln -s /tmp/kt-outside.sh install.sh &&
      git add -A && git commit -qm link && git tag -a v1.0.1 -m x && git push -q origin HEAD --tags )
    ku add $GITROOT/a/m6b.git >/dev/null
    ku install m6b >/dev/null 2>&1; local rcb=$? ranb=no
    [[ -e /tmp/kt-ran ]] && ranb=yes
    f() { [[ $rca -ne 0 && $rcb -ne 0 && $rana == no && $ranb == no ]]; }
    check M6 "an installer outside the clone is refused: INSTALLER=../ (rc=$rca ran=$rana), symlink (rc=$rcb ran=$ranb)" f
}

t_M7() { # update clones only what is installed, as root and as the user
    # root: every catalog-listed repo cloned and parsed as root on every timer run
    mkapp a m7in system; mkapp a m7out system
    local a1 a2 cat; a1="$(rootfix a m7in)"; a2="$(rootfix a m7out)"
    mkcat c m7cat "$a1" "$a2"; cat="$(rootfix c m7cat)"
    kr catalog add --system "$cat" >/dev/null 2>&1
    kr install --system m7in >/dev/null 2>&1
    rm -rf /var/lib/nova-updater/repos/m7out
    kr update --all --system >/dev/null 2>&1
    local rootclone=no; [[ -e /var/lib/nova-updater/repos/m7out ]] && rootclone=yes
    # user
    mkapp a u7in user; mkapp a u7out user
    mkcat c u7cat $GITROOT/a/u7in.git $GITROOT/a/u7out.git
    ku catalog add $GITROOT/c/u7cat.git >/dev/null 2>&1
    ku install u7in >/dev/null 2>&1
    rm -rf "$(urepo u7out)"
    ku update >/dev/null 2>&1
    local userclone=no; [[ -e $(urepo u7out) ]] && userclone=yes
    f() { [[ -f /var/lib/nova-updater/repos/m7in/.nova-installed && -f $(urepo u7in)/.nova-installed &&
             $rootclone == no && $userclone == no ]]; }
    check M7 "update does not clone an app that is not installed (root cloned it: $rootclone, user: $userclone)" f
}

t_L1() { # root reads no NOVA_* tuning from the environment
    mkapp a l1app system
    local app cat; app="$(rootfix a l1app)"
    mkcat c l1cat "$app"; cat="$(rootfix c l1cat)"
    kr catalog add --system "$cat" >/dev/null 2>&1
    rm -rf /var/lib/nova-updater/repos/l1app        # so sync_all_meta has work to do
    # PATH, not an arbitrary name: under set -u an unset array name aborts
    # before the subscript is evaluated, a set one does not
    KENV='NOVA_FETCH_JOBS=PATH[$(touch${IFS}/tmp/kt-l1)]' kr list --porcelain >/dev/null 2>&1
    f() { [[ ! -e /tmp/kt-l1 ]]; }
    check L1 "NOVA_FETCH_JOBS from the environment is not evaluated as root" f
}

t_Q1() { # one ls-remote per URL per run
    # The common GUI case: system apps root installed, seen by the user, who has
    # a metadata clone of each. refresh_meta asks once, the status asks again.
    local n u urls=()
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    for n in qa qb qc; do mkapp a $n system; u="$(rootfix a $n)"; urls+=("$u"); done
    printf '%s\n' "${urls[@]}" > /etc/nova-updater/apps.list
    for n in qa qb qc; do kr install --system $n >/dev/null 2>&1; done
    ku list >/dev/null 2>&1                     # the user's metadata clones
    : > /tmp/kt-lsr.log; chmod 666 /tmp/kt-lsr.log
    printf '#!/bin/sh\ncase " $* " in *" ls-remote "*) echo "$*" >> /tmp/kt-lsr.log ;; esac\nexec /usr/bin/git "$@"\n' > $STUBS/git
    chmod +x $STUBS/git
    ku list --porcelain --check >/dev/null 2>&1
    rm -f $STUBS/git
    local calls inst=0; calls="$(wc -l < /tmp/kt-lsr.log)"
    for n in qa qb qc; do [[ -f /var/lib/nova-updater/repos/$n/.nova-installed ]] && inst=$((inst+1)); done
    f() { [[ $inst -eq 3 && $calls -ge 1 && $calls -le 3 ]]; }
    check Q1 "list --check asks each of 3 remotes once (ls-remote calls: $calls, root-installed: $inst/3)" f
}

t_Q4() { # a plain 'nova update' with nothing installed fetches nothing
    local n urls=()
    for n in q4a q4b q4c q4d q4e; do mkapp a $n user; urls+=("$GITROOT/a/$n.git"); done
    mkcat c q4cat "${urls[@]}"
    ku catalog add $GITROOT/c/q4cat.git >/dev/null 2>&1
    ku update >/dev/null 2>&1
    local made=0; for n in q4a q4b q4c q4d q4e; do [[ -e $(urepo $n) ]] && made=$((made+1)); done
    f() { [[ $made -eq 0 ]]; }
    check Q4 "'nova update' with none of 5 catalog apps installed makes no clone (made: $made)" f
}

t_H4() { # root updates without a password only to releases signed by the key it pinned
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    rootnova
    install -Dm755 $W/data/nova-system-update /usr/local/libexec/nova-system-update
    wrap() { env -i HOME=/root USER=root PATH=/usr/sbin:/usr/bin:/sbin:/bin \
                 bash /usr/local/libexec/nova-system-update "$1" >/dev/null 2>&1; }
    at() { head -1 /var/lib/nova-updater/repos/$1/.nova-installed 2>/dev/null; }
    is() { [[ "$(at "$1")" == "$(git -C /tmp/kt-work-a-"$1" rev-parse "$2^{commit}")" ]] && echo "$2" || echo "not-$2"; }
    local r=()
    # (a) unsigned: installs with a password; the wrapper does not update it, a password does
    mkapp a h4u system; rootfix a h4u >> /etc/nova-updater/apps.list
    kr install --system h4u >/dev/null 2>&1
    release a h4u v1.1.0; rootfix a h4u >/dev/null
    wrap h4u;                          r+=("unsigned/wrapper=$(is h4u v1.0.0)")
    kr update --system h4u >/dev/null 2>&1; r+=("unsigned/password=$(is h4u v1.1.0)")
    # (b) signed by the project's key: pinned at install, the wrapper updates it
    mkapp a h4s system; resign a h4s v1.0.0 $KEYA; rootfix a h4s >> /etc/nova-updater/apps.list
    kr install --system h4s >/dev/null 2>&1
    local pinned=no; [[ -s /etc/nova-updater/signers/h4s ]] && pinned=yes; r+=("pinned=$pinned")
    release_signed a h4s v1.1.0 $KEYA; rootfix a h4s >/dev/null
    wrap h4s;                          r+=("signed/wrapper=$(is h4s v1.1.0)")
    # (c) signed by another key: refused with or without a password, until `nova trust`
    release_signed a h4s v1.2.0 $KEYB; rootfix a h4s >/dev/null
    wrap h4s;                          r+=("otherkey/wrapper=$(is h4s v1.1.0)")
    kr update --system h4s >/dev/null 2>&1; r+=("otherkey/password=$(is h4s v1.1.0)")
    kr trust --system h4s >/dev/null 2>&1
    kr update --system h4s >/dev/null 2>&1; r+=("trusted-again=$(is h4s v1.2.0)")
    # (d) an unsigned tag of an app whose releases are signed: refused, password or not
    release a h4s v1.3.0; rootfix a h4s >/dev/null
    kr update --system h4s >/dev/null 2>&1; r+=("unsigned-after-signed=$(is h4s v1.2.0)")
    # (e) installed before 2.4 (no pin): the wrapper pins the installed release's key
    mkapp a h4m system; resign a h4m v1.0.0 $KEYA; rootfix a h4m >> /etc/nova-updater/apps.list
    kr install --system h4m >/dev/null 2>&1; rm -f /etc/nova-updater/signers/h4m
    release_signed a h4m v1.1.0 $KEYA; rootfix a h4m >/dev/null
    wrap h4m;                          r+=("migration=$(is h4m v1.1.0)")
    f() { [[ ${r[*]} != *=not-* && " ${r[*]} " == *" pinned=yes "* ]]; }
    check H4 "signed releases: ${r[*]}" f
}

t_K7() { # right after install, `nova list` shows the apps of the registered catalog
    # install.sh registers the default catalog without fetching it; the first
    # `nova list` printed nova-updater alone on every distro (PORTPLAN K7)
    mkapp a k7one user; mkapp a k7two user
    mkcat c k7cat $GITROOT/a/k7one.git $GITROOT/a/k7two.git
    mkdir -p $TH/.config/nova-updater
    echo "$GITROOT/c/k7cat.git" > $TH/.config/nova-updater/catalogs.list; chown -R $T $TH/.config
    local offline names
    offline="$(ku list --porcelain --no-sync 2>/dev/null | cut -f1 | tr '\n' ' ')"
    names="$(ku list --porcelain 2>/dev/null | cut -f1 | tr '\n' ' ')"
    f() { [[ $names == *k7one* && $names == *k7two* && $offline != *k7one* ]]; }
    check K7 "first 'nova list' fetches a never-fetched catalog (listed: ${names:-nothing}); --no-sync stays offline" f
}

t_H4B() { # the root bootstrap installs nova only from a release signed by its key, and pins it
    local src=$TH/checkout boot ok=no refused=no pinned=no
    boot() { rm -rf /usr/local/bin/nova /var/lib/nova-updater /etc/nova-updater/signers
             env -i HOME=/root PATH=$STUBS:/usr/sbin:/usr/bin:/bin bash $src/install.sh install >/dev/null 2>&1; }
    rm -rf $src; cp -r $W $src; chown -R $T $src
    # a fork named in self-url, with its key in a root-owned self-signers
    selffix $KEYA
    printf 'fork namespaces="git" %s\n' "$(cut -d' ' -f1-2 $KEYA.pub)" > /etc/nova-updater/self-signers
    boot
    [[ -x /usr/local/bin/nova ]] && ok=yes
    grep -qF "$(cut -d' ' -f2 $KEYA.pub)" /etc/nova-updater/signers/nova-updater 2>/dev/null && pinned=yes
    # the same, signed by another key: refused before anything from it runs
    selffix $KEYB
    printf 'fork namespaces="git" %s\n' "$(cut -d' ' -f1-2 $KEYA.pub)" > /etc/nova-updater/self-signers
    boot
    [[ ! -e /usr/local/bin/nova ]] && refused=yes
    f() { [[ $ok == yes && $pinned == yes && $refused == yes ]]; }
    check H4B "bootstrap: signed release installs ($ok) and its key is pinned ($pinned); another key's is refused ($refused)" f
}

t_V1() { # a signed tag counts only as the release its own header names (FIXPLAN-2.10 V1)
    # A ref called v9.0.0 that points at the signed tag object of v1.0.0 has a
    # good signature by the pinned key; only the object's own "tag" header says
    # it is v1.0.0. Whoever can push a tag, without the key, could move root to
    # any release ever signed, and hold it there.
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    rootnova
    install -Dm755 $W/data/nova-system-update /usr/local/libexec/nova-system-update
    wrap() { env -i HOME=/root USER=root PATH=/usr/sbin:/usr/bin:/sbin:/bin \
                 bash /usr/local/libexec/nova-system-update "$1" >/dev/null 2>&1; }
    at() { head -1 /var/lib/nova-updater/repos/$1/.nova-installed 2>/dev/null; }
    is() { [[ "$(at "$1")" == "$(git -C /tmp/kt-work-a-"$1" rev-parse "$2^{commit}")" ]] && echo "$2" || echo "not-$2"; }
    local r=()
    mkapp a v1 system; resign a v1 v1.0.0 $KEYA; rootfix a v1 >> /etc/nova-updater/apps.list
    kr install --system v1 >/dev/null 2>&1
    release_signed a v1 v1.1.0 $KEYA; rootfix a v1 >/dev/null
    wrap v1;                                r+=("setup=$(is v1 v1.1.0)")
    ( cd /tmp/kt-work-a-v1 && git update-ref refs/tags/v9.0.0 "$(git rev-parse refs/tags/v1.0.0)" &&
      git push -q origin refs/tags/v9.0.0 )
    rootfix a v1 >/dev/null
    wrap v1;                                r+=("wrapper=$(is v1 v1.1.0)")
    kr update --system v1 >/dev/null 2>&1;  r+=("password=$(is v1 v1.1.0)")
    # the bootstrap: nova-updater's newest tag name pointing at another signed tag object
    local src=$TH/checkout v boot=refused
    rm -rf $src; cp -r $W $src; chown -R $T $src
    selffix $KEYA
    printf 'fork namespaces="git" %s\n' "$(cut -d' ' -f1-2 $KEYA.pub)" > /etc/nova-updater/self-signers
    v="$(sed -n 's/^VERSION=//p' $W/nova.manifest | head -1)"
    git --git-dir=$ROOTGIT/self/nova-updater.git update-ref refs/tags/v99.0.0 \
        "$(git --git-dir=$ROOTGIT/self/nova-updater.git rev-parse "refs/tags/v$v")"
    rm -rf /usr/local/bin/nova /var/lib/nova-updater /etc/nova-updater/signers
    env -i HOME=/root PATH=$STUBS:/usr/sbin:/usr/bin:/bin bash $src/install.sh install >/dev/null 2>&1
    [[ -e /usr/local/bin/nova ]] && boot=installed
    r+=("bootstrap=$boot")
    f() { [[ ${r[*]} != *=not-* && " ${r[*]} " == *" bootstrap=refused "* ]]; }
    check V1 "a signed tag under another release's name: ${r[*]}" f
}

t_V2() { # the user scope checks signatures too (FIXPLAN-2.10 V2, decision D6 (a))
    # A user-scope app runs as you: it reads your files and SSH keys, and on an
    # admin account it is root at the next sudo. Root checked every release;
    # the user scope, where 15 of 16 catalog apps and nova itself run, did not.
    um() { head -1 "$(urepo "$1")/.nova-installed" 2>/dev/null; }
    uis() { [[ "$(um "$1")" == "$(git -C /tmp/kt-work-a-"$1" rev-parse "$2^{commit}")" ]] && echo "$2" || echo "not-$2"; }
    timer() { KENV="NOVA_UNATTENDED=1" ku update --all >/dev/null 2>&1; }
    local r=() pin=$TH/.config/nova-updater/signers
    # a signed app: pinned when you install it
    mkapp a v2s user; resign a v2s v1.0.0 $KEYA
    ku add $GITROOT/a/v2s.git >/dev/null; ku install v2s >/dev/null 2>&1
    local pinned=no; [[ -s $pin/v2s ]] && pinned=yes; r+=("pinned=$pinned")
    release_signed a v2s v1.1.0 $KEYA; timer;            r+=("signed/timer=$(uis v2s v1.1.0)")
    # (a) signed by another key: refused, by the timer and by you
    release_signed a v2s v1.2.0 $KEYB; timer;            r+=("otherkey/timer=$(uis v2s v1.1.0)")
    ku update v2s >/dev/null 2>&1;                      r+=("otherkey/you=$(uis v2s v1.1.0)")
    # (e) nova trust, then you update: the new key is pinned
    ku trust v2s >/dev/null 2>&1; ku update v2s >/dev/null 2>&1
    r+=("trusted-again=$(uis v2s v1.2.0)")
    grep -qF "$(cut -d' ' -f2 $KEYB.pub)" $pin/v2s 2>/dev/null && r+=("newkey=pinned") || r+=("newkey=not-pinned")
    # (b) unsigned after signed: refused
    release a v2s v1.3.0; timer;                        r+=("unsigned-after-signed=$(uis v2s v1.2.0)")
    # (c) the newest tags removed upstream, so an older one is "latest": no downgrade
    ( cd /tmp/kt-work-a-v2s && git push -q origin :refs/tags/v1.3.0 :refs/tags/v1.2.0 )
    timer;                                              r+=("downgrade=$(uis v2s v1.2.0)")
    # (d) an app that never signed keeps updating by the timer (D6 (a)) ...
    mkapp a v2u user; ku add $GITROOT/a/v2u.git >/dev/null; ku install v2u >/dev/null 2>&1
    release a v2u v1.1.0; timer;                        r+=("never-signed/timer=$(uis v2u v1.1.0)")
    # ... and from its first signed release on, only signed ones
    release_signed a v2u v1.2.0 $KEYA; timer;           r+=("first-signed/timer=$(uis v2u v1.2.0)")
    release a v2u v1.3.0; timer;                        r+=("then-unsigned=$(uis v2u v1.2.0)")
    f() { [[ ${r[*]} != *=not-* && " ${r[*]} " == *" pinned=yes "* ]]; }
    check V2 "user scope: ${r[*]}" f
}

t_R1() { # the two halves of an app move together: root first, the user half waits (R1, D7)
    mkapp a r1 "user system"; resign a r1 v1.0.0 $KEYA
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    rootnova
    install -Dm755 $W/data/nova-system-update /usr/local/libexec/nova-system-update
    local u; u="$(rootfix a r1)"; echo "$u" > /etc/nova-updater/apps.list
    ku add "$u" >/dev/null
    ku install r1 --user >/dev/null 2>&1; kr install --system r1 >/dev/null 2>&1
    um() { head -1 "$(urepo r1)/.nova-installed" 2>/dev/null; }
    sm() { head -1 /var/lib/nova-updater/repos/r1/.nova-installed 2>/dev/null; }
    at() { git -C /tmp/kt-work-a-r1 rev-parse "$1^{commit}"; }
    local r=()
    # root refuses the next release (another key); the helper cannot move the root half
    release_signed a r1 v1.1.0 $KEYB; rootfix a r1 >/dev/null
    ku update r1 >/dev/null 2>&1; local rc1=$?
    [[ $(um) == "$(at v1.0.0)" ]] && r+=("refused:user-waits") || r+=("refused:user-moved")
    (( rc1 )) && r+=("refused:rc!=0") || r+=("refused:rc=0")
    # manual mode (no helper), the timer: the root half is deferred, the user half waits (D7)
    rm -f /usr/local/libexec/nova-system-update
    release_signed a r1 v1.2.0 $KEYA; rootfix a r1 >/dev/null
    KENV="NOVA_UNATTENDED=1" ku update --all >/dev/null 2>&1; local rc2=$?
    [[ $(um) == "$(at v1.0.0)" ]] && r+=("deferred:user-waits") || r+=("deferred:user-moved")
    (( rc2 )) && r+=("deferred:rc!=0") || r+=("deferred:rc=0")
    # once root is on the release, the user half follows, and all is well
    kr update --system r1 >/dev/null 2>&1
    KENV="NOVA_UNATTENDED=1" ku update --all >/dev/null 2>&1; local rc3=$?
    [[ $(sm) == "$(at v1.2.0)" && $(um) == "$(at v1.2.0)" ]] && r+=("root-done:user-follows") || r+=("root-done:user-stuck")
    (( rc3 )) && r+=("root-done:rc!=0") || r+=("root-done:rc=0")
    f() { [[ " ${r[*]} " == *" refused:user-waits refused:rc!=0 deferred:user-waits deferred:rc!=0 root-done:user-follows root-done:rc=0 "* ]]; }
    check R1 "${r[*]}" f
}

t_R3() { # --with-system=timer: manual plus one root timer, signed releases only (R3, D9)
    selffix
    local src=$TH/checkout; rm -rf $src; cp -r $W $src; chown -R $T $src
    # a systemctl that logs, and says the root timer is enabled once enabled
    cat > $STUBS/systemctl <<'EOF'
#!/bin/sh
echo "systemctl $*" >> /tmp/kt-systemctl.log
case "$*" in
    "enable --now nova-updater-root.timer") touch /tmp/kt-root-timer-on ;;
    "is-enabled nova-updater-root.timer") [ -e /tmp/kt-root-timer-on ] && echo enabled ;;
esac
exit 0
EOF
    chmod +x $STUBS/systemctl
    rootphase() { env -i HOME=/root PATH=$STUBS:/usr/sbin:/usr/bin:/bin bash $src/install.sh install "$@" >/dev/null 2>&1; }
    local u=/etc/systemd/system/nova-updater-root.service t=/etc/systemd/system/nova-updater-root.timer r=()
    rootphase --with-system=timer
    r+=("mode=$(cat /etc/nova-updater/mode 2>/dev/null)")
    [[ -f $u && -f $t ]] && r+=("units=yes") || r+=("units=no")
    grep -q -- '--signed-only' $u 2>/dev/null && r+=("signed-only=yes") || r+=("signed-only=no")
    grep -q 'enable --now nova-updater-root.timer' /tmp/kt-systemctl.log 2>/dev/null && r+=("enabled=yes") || r+=("enabled=no")
    local stray=0; for f in /usr/local/libexec/nova-system-update /etc/polkit-1/rules.d/50-nova-updater.rules; do
        [[ -e $f ]] && stray=$((stray+1)); done
    r+=("helper+polkit=$stray")
    local doc; doc="$(kr doctor 2>&1)"
    grep -q 'timer mode: root.s own timer' <<<"$doc" && ! grep -qE 'timer mode, but|wrapper is missing|old root timer' <<<"$doc" &&
        r+=("doctor=ok") || r+=("doctor=complains")
    rootphase --with-system=auto
    [[ ! -e $u && ! -e $t ]] && r+=("auto-removes=yes") || r+=("auto-removes=no")
    stub_systemctl 0; rm -f /tmp/kt-root-timer-on /tmp/kt-systemctl.log
    f() { [[ " ${r[*]} " == *" mode=timer units=yes signed-only=yes enabled=yes helper+polkit=0 doctor=ok auto-removes=yes "* ]]; }
    check R3 "${r[*]}" f
}

t_V3() { # catalogs: their newest commit must be signed by the pinned key (V3, D10)
    mkapp a v3one user; mkapp a v3two user; mkapp a v3bad user; mkapp a v3bad2 user
    mkcat c v3cat $GITROOT/a/v3one.git
    local w=/tmp/kt-cat-c-v3cat cat=$GITROOT/c/v3cat.git pin=$TH/.config/nova-updater/signers/catalogs/v3cat
    # commit [key] line: append an app to the catalog, signed with key if given, and push
    catc() {
        ( cd $w && echo "$2" >> apps.list && git add -A &&
          if [[ -n $1 ]]; then git -c gpg.format=ssh -c user.signingkey="$1" commit -q -S -m "add $2"
          else git commit -q -m "add $2"; fi && git push -q -f "$cat" HEAD ) >/dev/null 2>&1
        chown -R $T $GITROOT/c
    }
    # `nova list` fetches a catalog only the first time; `nova sync` every time
    listed() { ku sync >/dev/null 2>&1; ku list --porcelain --no-sync 2>/dev/null | cut -f1 | grep -qx "$1" && echo "$1" || echo "no-$1"; }
    local r=()
    # the catalog's first commit, signed: pinned when you add it
    ( cd $w && git -c gpg.format=ssh -c user.signingkey=$KEYA commit -q --amend -S --no-edit &&
      git push -q -f "$cat" HEAD ) >/dev/null 2>&1; chown -R $T $GITROOT/c
    ku catalog add $cat >/dev/null 2>&1
    [[ -s $pin ]] && r+=("pinned=yes") || r+=("pinned=no")
    catc $KEYA $GITROOT/a/v3two.git;  r+=("signed=$(listed v3two)")
    catc "" $GITROOT/a/v3bad.git;     r+=("unsigned=$(listed v3bad | sed 's/^v3bad$/LISTED/')")
    catc $KEYB $GITROOT/a/v3bad2.git; r+=("otherkey=$(listed v3bad2 | sed 's/^v3bad2$/LISTED/')")
    # an older signed commit pushed back as the catalog's head: no rollback
    ( cd $w && git reset -q --hard HEAD~3 && git push -q -f "$cat" HEAD ) >/dev/null 2>&1; chown -R $T $GITROOT/c
    r+=("rollback=$(listed v3two)")
    # nova catalog trust, then the next signed commit pins the new key
    ku catalog trust v3cat >/dev/null 2>&1
    ( cd $w && git -c gpg.format=ssh -c user.signingkey=$KEYB commit -q --allow-empty -S -m rekey &&
      git push -q -f "$cat" HEAD ) >/dev/null 2>&1; chown -R $T $GITROOT/c
    ku sync >/dev/null 2>&1
    grep -qF "$(cut -d' ' -f2 $KEYB.pub)" $pin 2>/dev/null && r+=("trust=repinned") || r+=("trust=not-repinned")
    # a catalog that never signed is still followed
    mkcat c v3plain $GITROOT/a/v3one.git
    ku catalog add $GITROOT/c/v3plain.git >/dev/null 2>&1
    ( cd /tmp/kt-cat-c-v3plain && echo "$GITROOT/a/v3bad.git" >> apps.list && git commit -qam more &&
      git push -q -f $GITROOT/c/v3plain.git HEAD ) >/dev/null 2>&1; chown -R $T $GITROOT/c
    r+=("never-signed=$(listed v3bad)")
    # pinned ahead of its first signed commit, as the installer does for the
    # Nova catalog: unsigned commits are followed, another key's are not, and
    # the first commit signed by the pinned key locks it to signed ones
    mkapp a v3p1 user; mkapp a v3p2 user; mkapp a v3p3 user
    mkcat c v3pre $GITROOT/a/v3one.git
    mkdir -p $TH/.config/nova-updater/signers/catalogs
    printf 'catalog-v3pre namespaces="git" %s\n' "$(cut -d' ' -f1-2 $KEYA.pub)" > $TH/.config/nova-updater/signers/catalogs/v3pre
    chown -R $T $TH/.config
    ku catalog add $GITROOT/c/v3pre.git >/dev/null 2>&1
    w=/tmp/kt-cat-c-v3pre cat=$GITROOT/c/v3pre.git
    catc "" $GITROOT/a/v3p1.git;      r+=("pre/unsigned=$(listed v3p1)")
    catc $KEYB $GITROOT/a/v3p2.git;   r+=("pre/otherkey=$(listed v3p2 | sed 's/^v3p2$/LISTED/')")
    ( cd $w && git reset -q --hard HEAD~1 && git push -q -f "$cat" HEAD ) >/dev/null 2>&1; chown -R $T $GITROOT/c
    catc $KEYA $GITROOT/a/v3p2.git;   r+=("pre/first-signed=$(listed v3p2)")
    catc "" $GITROOT/a/v3p3.git;      r+=("pre/then-unsigned=$(listed v3p3 | sed 's/^v3p3$/LISTED/')")
    f() { [[ " ${r[*]} " == *" pinned=yes signed=v3two unsigned=no-v3bad otherkey=no-v3bad2 rollback=v3two trust=repinned never-signed=v3bad pre/unsigned=v3p1 pre/otherkey=no-v3p2 pre/first-signed=v3p2 pre/then-unsigned=no-v3p3 "* ]]; }
    check V3 "${r[*]}" f
}

t_R2() { # root has its own program; the two sides talk through a state file and a protocol (R2)
    local r=() st=/var/lib/nova-updater/state
    # (1) the program is what bin/nova makes, and has none of the user-only parts
    ( cd $W && bash tools/build-system.sh --check >/dev/null 2>&1 ) && r+=("generated=current") || r+=("generated=stale")
    local left=0 fn
    for fn in cmd_search cmd_info cmd_diff cmd_check cmd_self_update sync_app_folder gui_stack_probe notify as_root_nova; do
        grep -q "^$fn() {" $KS && left=$((left+1)); done
    grep -q 'python3 -c' $KS && left=$((left+1))
    r+=("user-only-parts=$left")
    kr search x >/dev/null 2>&1 && r+=("search=answered") || r+=("search=refused")
    runuser -u $T -- bash $KS list >/dev/null 2>&1 && r+=("as-user=ran") || r+=("as-user=refused")
    # (2) root writes the state file; the user side reads it, not root's .git
    mkapp a r2 "user system"; resign a r2 v1.0.0 $KEYA
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos; rootnova
    local u; u="$(rootfix a r2)"; echo "$u" > /etc/nova-updater/apps.list
    ku add "$u" >/dev/null; ku install r2 --user >/dev/null 2>&1; kr install --system r2 >/dev/null 2>&1
    local c1; c1="$(git -C /tmp/kt-work-a-r2 rev-parse 'v1.0.0^{commit}')"
    local row; row="$(awk -F'\t' '$1 == "app" && $2 == "r2"' $st 2>/dev/null)"
    [[ "$(head -1 $st 2>/dev/null)" == "nova-state 1" && "$(cut -f3,4,5,6 <<<"$row")" == "$u"$'\t'"$c1"$'\t'"1.0.0"$'\t'"v1.0.0" &&
       "$(cut -f7 <<<"$row")" == SHA256:* ]] && r+=("state=written") || r+=("state=wrong")
    chmod 700 /var/lib/nova-updater/repos/r2/.git      # root's git data, closed to users
    local line; line="$(ku list --porcelain --no-sync 2>/dev/null | awk -F'\t' '$1 == "r2"')"
    [[ "$(cut -f4 <<<"$line")" == installed && "$(cut -f13 <<<"$line")" == "user system" ]] &&
        r+=("user-view=from-state") || r+=("user-view=wrong($(cut -f4,13 <<<"$line" | tr '\t' '/'))")
    release_signed a r2 v1.1.0 $KEYA; rootfix a r2 >/dev/null
    kr update --system r2 >/dev/null 2>&1
    [[ "$(awk -F'\t' '$2 == "r2" { print $6 }' $st)" == v1.1.0 ]] && r+=("state-after-update=v1.1.0") || r+=("state-after-update=stale")
    kr uninstall --system r2 >/dev/null 2>&1
    grep -q $'^app\tr2\t' $st && r+=("state-after-uninstall=listed") || r+=("state-after-uninstall=gone")
    # (3) versions may differ while the protocol is the same: no skew warning;
    # a root part from before 3.0 (no protocol) is still told apart by version
    install -Dm755 $K $TH/.local/bin/nova; chown -R $T $TH/.local
    mkapp a r2u user; ku add $GITROOT/a/r2u.git >/dev/null; ku install r2u >/dev/null 2>&1
    sed -i 's/^NOVA_VERSION=.*/NOVA_VERSION=9.9.9/' /usr/local/bin/nova
    local out; out="$(runuser -u $T -- env -i HOME=$TH USER=$T PATH=$STUBS:/usr/bin:/bin $TH/.local/bin/nova update r2u </dev/null 2>&1)"
    grep -q 'root-owned copy of nova is' <<<"$out" && r+=("same-protocol=warns") || r+=("same-protocol=quiet")
    sed -i '/^NOVA_PROTOCOL=/d' /usr/local/bin/nova
    out="$(runuser -u $T -- env -i HOME=$TH USER=$T PATH=$STUBS:/usr/bin:/bin $TH/.local/bin/nova update r2u </dev/null 2>&1)"
    grep -q 'root-owned copy of nova is' <<<"$out" && r+=("old-root=warns") || r+=("old-root=quiet")
    # (4) /usr/local/bin/nova run by a user is the user's own nova
    rootnova
    out="$(runuser -u $T -- env -i HOME=$TH USER=$T PATH=/usr/bin:/bin /usr/local/bin/nova version 2>&1)"
    [[ $out == "nova "* ]] && r+=("path-as-user=own-nova") || r+=("path-as-user=wrong")
    # (5) a root part from 2.x (a full nova at /usr/local/bin/nova, no state) moves over on install
    selffix
    mkapp a r2m system; u="$(rootfix a r2m)"; echo "$u" >> /etc/nova-updater/apps.list
    kr install --system r2m >/dev/null 2>&1
    rm -f $st /usr/local/libexec/nova-system; install -Dm755 $K /usr/local/bin/nova
    local src=$TH/checkout; rm -rf $src; cp -r $W $src; chown -R $T $src
    env -i HOME=/root PATH=$STUBS:/usr/sbin:/usr/bin:/bin bash $src/install.sh install --with-system=manual >/dev/null 2>&1
    [[ -x /usr/local/libexec/nova-system ]] && grep -q '^NOVA_PROTOCOL=' /usr/local/bin/nova &&
        ! grep -q '^cmd_list() {' /usr/local/bin/nova && grep -q $'^app\tr2m\t' $st 2>/dev/null &&
        r+=("from-2.x=moved") || r+=("from-2.x=not-moved")
    f() { [[ " ${r[*]} " == *" generated=current user-only-parts=0 search=refused as-user=refused state=written user-view=from-state state-after-update=v1.1.0 state-after-uninstall=gone same-protocol=quiet old-root=warns path-as-user=own-nova from-2.x=moved "* ]]; }
    check R2 "${r[*]}" f
}

t_RU() { # nova for root: root installs the user tool and uses it like any user (3.1)
    selffix
    local src=$TH/checkout r=(); rm -rf $src /root/.local /root/.config/nova-updater; cp -r $W $src; chown -R $T $src
    env -i HOME=/root PATH=$STUBS:/usr/sbin:/usr/bin:/bin bash $src/install.sh install --with-system=manual --for-root --cli-only >/dev/null 2>&1
    [[ -x /root/.local/bin/nova && -x /usr/local/libexec/nova-system ]] && grep -q '^cmd_search() {' /root/.local/bin/nova &&
        r+=("installed=tool+helper") || r+=("installed=no")
    # root types `nova`: /usr/local/bin/nova, which starts root's own tool
    rk() { env -i HOME=/root USER=root PATH=$STUBS:/usr/local/bin:/usr/sbin:/usr/bin:/bin NOVA_LOCK_WAIT=3 ${KENV:-} nova "$@" </dev/null; }
    [[ "$(rk version 2>/dev/null | head -1)" == "nova "* ]] && r+=("nova=own-tool") || r+=("nova=helper")
    # a user-only app goes to root's home, a root app through root's program, no password asked
    mkapp a ruser user 'echo "u" > "$HOME/.ru-user-ran"'; mkapp a rusys system
    local u; u="$(rootfix a rusys)"; echo "$u" >> /etc/nova-updater/apps.list
    rk add "$(rootfix a ruser)" >/dev/null 2>&1; : > $ESC
    rk install ruser >/dev/null 2>&1
    [[ -f /root/.local/share/nova-updater/repos/ruser/.nova-installed && -f /root/.ru-user-ran ]] && r+=("user-app=in-roots-home") || r+=("user-app=no")
    rk install rusys >/dev/null 2>&1
    [[ -f /var/lib/nova-updater/repos/rusys/.nova-installed && ! -s $ESC ]] && r+=("root-app=direct") || r+=("root-app=no($(wc -l < $ESC) asked)")
    # into variables first: grep -q on a pipe ends it early, and pipefail calls that a failure
    local n=0 o
    o="$(rk search ruser 2>/dev/null)";      grep -q ruser <<<"$o" && n=$((n+1))
    o="$(rk info rusys 2>/dev/null)";        grep -q 'desc of rusys' <<<"$o" && n=$((n+1))
    o="$(rk list --porcelain 2>/dev/null)";  [[ -n "$(awk -F'\t' '$1 == "rusys" && $4 == "installed"' <<<"$o")" ]] && n=$((n+1))
    r+=("reads=$n/3")
    # updates: both, and the timer's run too (signed-only for the root half)
    release a ruser v1.1.0; rootfix a ruser >/dev/null; release a rusys v1.1.0; rootfix a rusys >/dev/null
    rk update >/dev/null 2>&1
    [[ "$(head -1 /root/.local/share/nova-updater/repos/ruser/.nova-installed)" == "$(git -C /tmp/kt-work-a-ruser rev-parse 'v1.1.0^{commit}')" &&
       "$(head -1 /var/lib/nova-updater/repos/rusys/.nova-installed)" == "$(git -C /tmp/kt-work-a-rusys rev-parse 'v1.1.0^{commit}')" ]] &&
        r+=("update=both") || r+=("update=no")
    release a rusys v1.2.0; rootfix a rusys >/dev/null
    KENV="NOVA_UNATTENDED=1" rk update --all >/dev/null 2>&1
    [[ "$(head -1 /var/lib/nova-updater/repos/rusys/.nova-installed)" == "$(git -C /tmp/kt-work-a-rusys rev-parse 'v1.1.0^{commit}')" ]] &&
        r+=("timer=signed-only") || r+=("timer=took-unsigned")
    # what is addressed to the system scope still reaches root's program
    [[ "$(env -i HOME=/root PATH=/usr/local/bin:/usr/bin:/bin nova search x --system 2>&1)" == *"root's part of nova"* ]] && r+=("--system=helper") || r+=("--system=tool")
    # somebody's nova run as root with their home is refused
    install -Dm755 $K $TH/.local/bin/nova; chown -R $T $TH/.local
    env -i HOME=$TH PATH=$STUBS:/usr/bin:/bin bash $TH/.local/bin/nova list >/dev/null 2>&1 && r+=("users-nova-as-root=ran") || r+=("users-nova-as-root=refused")
    rm -rf /root/.local /root/.config/nova-updater /root/.ru-user-ran
    f() { [[ " ${r[*]} " == *" installed=tool+helper nova=own-tool user-app=in-roots-home root-app=direct reads=3/3 update=both timer=signed-only --system=helper users-nova-as-root=refused "* ]]; }
    check RU "${r[*]}" f
}

t_K11() { # the root bootstrap works under umask 002 (Ubuntu users; sudo-rs passes it to root)
    selffix
    local src=$TH/checkout; rm -rf $src; cp -r $W $src; chown -R $T $src
    env -i HOME=/root PATH=$STUBS:/usr/sbin:/usr/bin:/bin bash -c "umask 002; bash $src/install.sh install" >/dev/null 2>&1
    local fresh=no; [[ -x /usr/local/bin/nova ]] && fresh=yes
    # a clone an older installer left group-writable is repaired, not refused
    rm -f /usr/local/bin/nova; chmod -R g+w /var/lib/nova-updater/repos/nova-updater
    env -i HOME=/root PATH=$STUBS:/usr/sbin:/usr/bin:/bin bash -c "umask 002; bash $src/install.sh install" >/dev/null 2>&1
    local repaired=no; [[ -x /usr/local/bin/nova ]] && repaired=yes
    local mode; mode="$(stat -c %a /var/lib/nova-updater/repos/nova-updater 2>/dev/null)"
    f() { [[ $fresh == yes && $repaired == yes && $mode == 755 ]]; }
    check K11 "bootstrap under umask 002: fresh ($fresh), repairs a group-writable clone ($repaired, mode $mode)" f
}

t_BU() { # one update of several apps: root's state is read again after root ran; a password only for what is left (3.1.1)
    mkapp a good "user system"; resign a good v1.0.0 $KEYA
    mkapp a bad "user system";  resign a bad v1.0.0 $KEYA
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    rootnova
    install -Dm755 $W/data/nova-system-update /usr/local/libexec/nova-system-update
    local ug ub n r=(); ug="$(rootfix a good)"; ub="$(rootfix a bad)"
    printf '%s\n%s\n' "$ug" "$ub" > /etc/nova-updater/apps.list
    ku add "$ug" >/dev/null; ku add "$ub" >/dev/null
    for n in good bad; do ku install $n --user >/dev/null 2>&1; kr install --system $n >/dev/null 2>&1; done
    # a pkexec that runs the passwordless helper as root for real, and refuses
    # everything else, as when nobody types a password
    rm -f /tmp/kt-pk-req /tmp/kt-pk-rc /tmp/kt-pk-asked; mkfifo /tmp/kt-pk-req /tmp/kt-pk-rc; chmod 666 /tmp/kt-pk-req /tmp/kt-pk-rc
    ( while read -r line < /tmp/kt-pk-req; do
          # shellcheck disable=SC2086  # the stub's argv, words on purpose
          set -- $line
          if [[ $1 == /usr/local/libexec/nova-system-update ]]; then
              env -i HOME=/root PATH=/usr/sbin:/usr/bin:/sbin:/bin bash "$@" >/dev/null 2>&1; echo $? > /tmp/kt-pk-rc
          else echo "$line" >> /tmp/kt-pk-asked; echo 126 > /tmp/kt-pk-rc; fi
      done ) & local srv=$!
    printf '#!/bin/sh\necho "$*" > /tmp/kt-pk-req\nread rc < /tmp/kt-pk-rc\nexit $rc\n' > $STUBS/pkexec; chmod +x $STUBS/pkexec
    um() { head -1 "$(urepo "$1")/.nova-installed" 2>/dev/null; }
    sm() { head -1 "/var/lib/nova-updater/repos/$1/.nova-installed" 2>/dev/null; }
    at() { git -C "/tmp/kt-work-a-$1" rev-parse "$2^{commit}"; }
    # root takes good's release and refuses bad's (another key)
    release_signed a good v1.1.0 $KEYA; rootfix a good >/dev/null
    release_signed a bad v1.1.0 $KEYB;  rootfix a bad >/dev/null
    ku update --all >/dev/null 2>&1; local rc1=$?
    [[ $(sm good) == "$(at good v1.1.0)" && $(um good) == "$(at good v1.1.0)" ]] && r+=("good=both-halves") || r+=("good=user-waits")
    [[ $(um bad) == "$(at bad v1.0.0)" ]] && r+=("bad=waits") || r+=("bad=moved")
    (( rc1 )) && r+=("rc!=0") || r+=("rc=0")
    local asked; asked="$(cat /tmp/kt-pk-asked 2>/dev/null)"
    [[ $asked == *" bad"* && $asked != *" good"* ]] && r+=("password=bad-only") || r+=("password=$(tr '\n' '|' <<<"${asked:-nobody}")")
    # all of them fine: nobody is asked, everything moves in the one run
    release_signed a good v1.2.0 $KEYA; rootfix a good >/dev/null; : > /tmp/kt-pk-asked
    release_signed a bad v1.2.0 $KEYA; rootfix a bad >/dev/null
    ku update --all >/dev/null 2>&1; local rc2=$?
    [[ $(um good) == "$(at good v1.2.0)" && $(um bad) == "$(at bad v1.2.0)" && $(sm bad) == "$(at bad v1.2.0)" ]] && r+=("all-fine=all-move") || r+=("all-fine=stuck")
    [[ $rc2 -eq 0 && ! -s /tmp/kt-pk-asked ]] && r+=("all-fine=quiet") || r+=("all-fine=rc$rc2/asked")
    kill $srv 2>/dev/null; wait $srv 2>/dev/null
    printf '#!/bin/sh\necho "$*" >> %s\nexit 126\n' "$ESC" > $STUBS/pkexec; chmod +x $STUBS/pkexec
    f() { [[ " ${r[*]} " == *" good=both-halves bad=waits rc!=0 password=bad-only all-fine=all-move all-fine=quiet "* ]]; }
    check BU "${r[*]}" f
}

t_DP() { # packages are offered only when one of them is missing; the scopes warning is about the manifest (3.1.1)
    local r=() o
    # with sbin on the PATH: Alpine keeps apk there, and without a package
    # manager in sight nothing is ever offered and both checks pass for nothing
    kup() { runuser -u $T -- env -i HOME=$TH USER=$T PATH=$STUBS:/usr/sbin:/sbin:/usr/bin:/bin NOVA_LOCK_WAIT=3 bash $K "$@" </dev/null; }
    # DEPENDS names something no package provides; the manifest's package is installed
    mkapp a dphave user
    ( cd /tmp/kt-work-a-dphave && printf 'DEPENDS=nova-no-such-command\nPACKAGES=bash\n' >> nova.manifest &&
      git commit -qam deps && git tag -f -a v1.0.0 -m v1.0.0 >/dev/null && git push -q -f origin HEAD --tags )
    ku add $GITROOT/a/dphave.git >/dev/null
    o="$(kup install dphave 2>&1)"
    grep -q 'install it:' <<<"$o" && r+=("installed-pkg=offered") || r+=("installed-pkg=not-offered")
    grep -q 'nova-no-such-command' <<<"$o" && r+=("missing=said") || r+=("missing=silent")
    # the manifest's package is not installed: that is what the offer is for
    mkapp a dpneed user
    ( cd /tmp/kt-work-a-dpneed && printf 'DEPENDS=nova-no-such-command\nPACKAGES=nova-no-such-package\n' >> nova.manifest &&
      git commit -qam deps && git tag -f -a v1.0.0 -m v1.0.0 >/dev/null && git push -q -f origin HEAD --tags )
    ku add $GITROOT/a/dpneed.git >/dev/null
    o="$(kup install dpneed 2>&1)"
    grep -q 'nova-no-such-package' <<<"$o" && r+=("missing-pkg=offered") || r+=("missing-pkg=not-offered")
    # an app of both scopes, listed by root: its user half is not told its manifest says "system"
    mkapp a dpboth "user system"
    mkdir -p /etc/nova-updater; rootfix a dpboth > /etc/nova-updater/apps.list
    o="$(ku install dpboth --user 2>&1)"
    grep -q 'manifest declares' <<<"$o" && r+=("scopes-warning=wrong") || r+=("scopes-warning=none")
    # an app of one scope that your own list puts into the other is still told
    mkapp a dpsys system
    ulist "$GITROOT/a/dpsys.git scope=user"
    o="$(ku install dpsys 2>&1)"
    grep -q 'manifest declares SCOPES=system, not user' <<<"$o" && r+=("real-mismatch=said") || r+=("real-mismatch=silent")
    f() { [[ " ${r[*]} " == *" installed-pkg=not-offered missing=said missing-pkg=offered scopes-warning=none real-mismatch=said "* ]]; }
    check DP "${r[*]}" f
}

# everything nova keeps, as one hash: names, and the contents of every file
snap() {
    { find $TH/.config/nova-updater $TH/.local/share/nova-updater /etc/nova-updater /var/lib/nova-updater \
           \( -type f -o -type l -o -type d \) 2>/dev/null | sort
      find $TH/.config/nova-updater $TH/.local/share/nova-updater /etc/nova-updater /var/lib/nova-updater \
           -type f -exec sha256sum {} + 2>/dev/null | sort; } | sha256sum
}

t_N01() { # --dry-run changes nothing, and a command without a preview refuses it (fixplan N01)
    local r=() o rc cat=$GITROOT/c/n01cat.git before
    mkapp a n01a user 'touch /tmp/kt-n01-ran'
    mkapp a n01cold user 'touch /tmp/kt-n01-ran'
    mkapp a n01both "user system" 'touch /tmp/kt-n01-ran'
    mkapp a n01new user 'touch /tmp/kt-n01-ran'
    mkcat c n01cat $GITROOT/a/n01a.git $GITROOT/a/n01cold.git $GITROOT/a/n01both.git
    ku catalog add $cat >/dev/null 2>&1
    ku install n01a >/dev/null 2>&1; rm -f /tmp/kt-n01-ran; : > $ESC
    # the catalog changes upstream, and the installed app gets a release
    ( cd /tmp/kt-cat-c-n01cat && echo $GITROOT/a/n01new.git >> apps.list && git commit -qam more &&
      git push -q $cat HEAD )
    release a n01a v2.0.0
    before="$(snap)"
    # previews: a cold cache, the changed catalog, an update, a purge, the system part
    o="$(ku install n01cold --dry-run 2>&1)"; rc=$?
    [[ $rc -eq 0 ]] && grep -q 'install.sh' <<<"$o" && r+=("cold=shown") || r+=("cold=rc$rc")
    o="$(ku install n01new --dry-run 2>&1)"; rc=$?
    [[ $rc -eq 0 ]] && grep -q 'n01new' <<<"$o" && r+=("changed-catalog=shown") || r+=("changed-catalog=rc$rc")
    o="$(ku update --dry-run 2>&1)"; rc=$?
    [[ $rc -eq 0 ]] && grep -q 'v2.0.0' <<<"$o" && r+=("update=shown") || r+=("update=rc$rc")
    ku uninstall n01a --purge --dry-run >/dev/null 2>&1; rc=$?
    (( rc == 0 )) && r+=("purge=shown") || r+=("purge=rc$rc")
    o="$(ku install n01both --system --dry-run 2>&1)"; rc=$?
    [[ $rc -eq 0 ]] && grep -q 'system scope' <<<"$o" && r+=("system=shown") || r+=("system=rc$rc")
    # a real path in the plan, not the preview's own folder
    grep -q 'nova-dry' <<<"$o" && r+=("paths=temporary") || r+=("paths=real")
    # commands with no preview: refused, with the option named, before doing anything
    local refused=0 c
    for c in "catalog remove $cat" "catalog add $GITROOT/c/other.git" "pin n01a v1.0.0" \
             "config auto-deps yes" "add $GITROOT/a/n01new.git" "sync" "unpin n01a"; do
        # shellcheck disable=SC2086  # the words of a command line
        o="$(ku $c --dry-run 2>&1)"; rc=$?
        if [[ $rc -ne 0 ]] && grep -q -- '--dry-run' <<<"$o"; then refused=$((refused+1)); fi
    done
    r+=("refused=$refused/7")
    [[ "$(snap)" == "$before" ]] && r+=("trees=same") || r+=("trees=CHANGED")
    [[ ! -e /tmp/kt-n01-ran ]] && r+=("installers=0") || r+=("installers=RAN")
    [[ ! -s $ESC ]] && r+=("root=not-asked") || r+=("root=ASKED")
    compgen -G '/tmp/nova-dry.*' >/dev/null && r+=("tmp=LEFT") || r+=("tmp=gone")
    f() { [[ " ${r[*]} " == *" cold=shown changed-catalog=shown update=shown purge=shown system=shown paths=real refused=7/7 trees=same installers=0 root=not-asked tmp=gone "* ]]; }
    check N01 "${r[*]}" f
}

# n02app name scope -> an app whose v2 differs from v1 in its script AND in a file
# beside it; v2's install step fails while /tmp/kt-n02-fail is there
n02app() {
    # one log per scope: root may not append to a file of the test user's in /tmp
    mkapp a "$1" "$2" 'echo "$1 $(cat support.txt)" >> /tmp/kt-n02-$NOVA_SCOPE.log
if [[ $1 != uninstall && -f /tmp/kt-n02-fail && $(cat support.txt) == two ]]; then exit 1; fi'
    ( cd /tmp/kt-work-a-"$1" && echo one > support.txt && git add -A && git commit -qm support &&
      git tag -f -a v1.0.0 -m v1.0.0 >/dev/null && git push -q -f origin HEAD --tags )
}
n02v2() { # name
    ( cd /tmp/kt-work-a-"$1" && echo two > support.txt &&
      sed -i '3i echo SCRIPT2 >> /tmp/kt-n02-$NOVA_SCOPE.log' install.sh )
    release a "$1" v2.0.0
}

t_N02() { # after a failed update the installed release is still what nova describes and removes (fixplan N02)
    local r=() v1 d line rc
    n02app n2 user; n02app n2b user
    ku add $GITROOT/a/n2.git >/dev/null; ku add $GITROOT/a/n2b.git >/dev/null
    ku install n2 n2b >/dev/null 2>&1
    v1="$(git -C /tmp/kt-work-a-n2 rev-parse 'v1.0.0^{commit}')"; d="$(urepo n2)"
    n02v2 n2; n02v2 n2b
    ver() { ku list --no-sync --porcelain 2>/dev/null | awk -F'\t' -v n="$1" '$1==n{print $5}'; }
    state() { echo "marker=$([[ $(head -1 "$d/.nova-installed") == "$v1" ]] && echo v1 || echo OTHER),tree=$([[ $(git -C "$d" rev-parse HEAD) == "$v1" ]] && echo v1 || echo OTHER),listed=$(ver n2)"; }
    touch /tmp/kt-n02-fail
    ku update n2 >/dev/null 2>&1; rc=$?
    r+=("failed-update:rc$( ((rc)) && echo '!=0' || echo '=0'),$(state)")
    line="$(ku list --check --porcelain 2>/dev/null | awk -F'\t' '$1=="n2"{print $4">"$8}')"
    r+=("check:$line")
    ku install n2 >/dev/null 2>&1; rc=$?
    r+=("failed-reinstall:rc$( ((rc)) && echo '!=0' || echo '=0'),$(state)")
    # a run killed after the checkout: no handler ran, the tree is ahead of the record
    runuser -u $T -- git -C "$d" -c advice.detachedHead=false checkout -q v2.0.0
    r+=("interrupted:listed=$(ver n2)")
    rm -f /tmp/kt-n02-fail
    ku update n2 >/dev/null 2>&1; rc=$?
    r+=("retry:rc=$rc,listed=$(ver n2)")
    # uninstall, with the tree ahead of the record: v1's script and v1's file beside it
    runuser -u $T -- git -C "$(urepo n2b)" fetch -q --tags origin
    runuser -u $T -- git -C "$(urepo n2b)" -c advice.detachedHead=false checkout -q v2.0.0
    rm -f /tmp/kt-n02-user.log
    ku uninstall n2b >/dev/null 2>&1
    r+=("uninstall:$(tr '\n' ',' < /tmp/kt-n02-user.log)")
    # root's scope: the state file keeps the commit and the version of one release
    n02app n2s system
    mkdir -p /etc/nova-updater; rootfix a n2s > /etc/nova-updater/apps.list
    kr install --system n2s >/dev/null 2>&1
    n02v2 n2s; rootfix a n2s >/dev/null
    touch /tmp/kt-n02-fail
    kr update --system n2s >/dev/null 2>&1; rc=$?
    local s1; s1="$(git -C /tmp/kt-work-a-n2s rev-parse 'v1.0.0^{commit}')"
    line="$(awk -F'\t' '$1=="app" && $2=="n2s"{print ($4==c ? "v1" : "OTHER")"/"$5}' c="$s1" /var/lib/nova-updater/state)"
    r+=("system:rc$( ((rc)) && echo '!=0' || echo '=0'),state=$line")
    f() { [[ " ${r[*]} " == *" failed-update:rc!=0,marker=v1,tree=v1,listed=1.0.0 check:update-available>v2.0.0 failed-reinstall:rc!=0,marker=v1,tree=v1,listed=1.0.0 interrupted:listed=1.0.0 retry:rc=0,listed=2.0.0 uninstall:uninstall one, system:rc!=0,state=v1/1.0.0 "* ]]; }
    check N02 "${r[*]}" f
}

t_N03() { # an install nova could not record is not a success (fixplan N03)
    local r=() rc d v1 n
    # this app's installer leaves something in the way of its marker while /tmp/kt-n03-break is there
    mkapp a n3 user 'echo ran >> /tmp/kt-n03.log
if [[ -f /tmp/kt-n03-break ]]; then mkdir -p "$NOVA_APP_DIR/.nova-installed.tmp"; fi'
    mkapp a n3ok user
    ku add $GITROOT/a/n3.git >/dev/null; ku add $GITROOT/a/n3ok.git >/dev/null
    d="$(urepo n3)"; v1="$(git -C /tmp/kt-work-a-n3 rev-parse 'v1.0.0^{commit}')"
    touch /tmp/kt-n03-break
    ku install n3 n3ok >/dev/null 2>&1; rc=$?
    r+=("create:rc$( ((rc)) && echo '!=0' || echo '=0'),marker=$([[ -f $d/.nova-installed ]] && echo yes || echo no),other=$([[ -f $(urepo n3ok)/.nova-installed ]] && echo installed || echo MISSING)")
    rm -rf /tmp/kt-n03-break "$d/.nova-installed.tmp"
    ku install n3 >/dev/null 2>&1; rc=$?
    r+=("create-retry:rc=$rc,marker=$([[ $(head -1 "$d/.nova-installed" 2>/dev/null) == "$v1" ]] && echo v1 || echo no)")
    release a n3 v2.0.0
    touch /tmp/kt-n03-break
    ku update n3 >/dev/null 2>&1; rc=$?
    r+=("replace:rc$( ((rc)) && echo '!=0' || echo '=0'),marker=$([[ $(head -1 "$d/.nova-installed") == "$v1" ]] && echo v1 || echo OTHER)")
    rm -rf /tmp/kt-n03-break "$d/.nova-installed.tmp"
    ku update n3 >/dev/null 2>&1; rc=$?
    r+=("replace-retry:rc=$rc,listed=$(ku list --no-sync --porcelain 2>/dev/null | awk -F'\t' '$1=="n3"{print $5}')")
    # root's state file cannot be written: the run says so, the old file stays whole,
    # and `nova state` writes it again without running an installer
    mkapp a n3s system 'echo ran >> /tmp/kt-n03s.log'
    mkdir -p /etc/nova-updater; rootfix a n3s > /etc/nova-updater/apps.list
    kr install --system n3s >/dev/null 2>&1
    release a n3s v2.0.0; rootfix a n3s >/dev/null
    # the real one by its path: Alpine keeps it in /bin, and $STUBS is first in PATH
    printf '#!/bin/sh\ncase "$*" in *.state.*) [ -f /tmp/kt-n03-nostate ] && exit 1 ;; esac\nexec %s "$@"\n' \
        "$(PATH=/usr/bin:/bin command -v mktemp)" > $STUBS/mktemp
    chmod +x $STUBS/mktemp
    touch /tmp/kt-n03-nostate
    kr update --system n3s >/dev/null 2>&1; rc=$?
    sv() { awk -F'\t' '$1=="app" && $2=="n3s"{print $5}' /var/lib/nova-updater/state; }
    r+=("state:rc$( ((rc)) && echo '!=0' || echo '=0'),file=$(head -1 /var/lib/nova-updater/state | tr ' ' '-')/$(sv)")
    rm -f /tmp/kt-n03-nostate
    n="$(wc -l < /tmp/kt-n03s.log)"
    kr state >/dev/null 2>&1; rc=$?
    r+=("rebuild:rc=$rc,file=$(sv),installers=$(( $(wc -l < /tmp/kt-n03s.log) - n ))")
    rm -f $STUBS/mktemp
    f() { [[ " ${r[*]} " == *" create:rc!=0,marker=no,other=installed create-retry:rc=0,marker=v1 replace:rc!=0,marker=v1 replace-retry:rc=0,listed=2.0.0 state:rc!=0,file=nova-state-1/1.0.0 rebuild:rc=0,file=2.0.0,installers=0 "* ]]; }
    check N03 "${r[*]}" f
}


t_N04() { # root's program works on the system scope, said or not (fixplan N04)
    local r=() u rc sm=/var/lib/nova-updater/repos/n4/.nova-installed rootuser=/root/.local/share/nova-updater/repos/n4
    rm -rf /root/.local /root/.config/nova-updater
    mkapp a n4 "user system"
    # from a catalog root follows: an entry with no scope filter of its own
    u="$(rootfix a n4)"; mkcat c n4cat "$u"
    mkdir -p /etc/nova-updater; rootfix c n4cat > /etc/nova-updater/catalogs.list
    kr install n4 >/dev/null 2>&1
    [[ -f $sm && ! -e $rootuser ]] && r+=("install=system-only") || r+=("install=$([[ -e $rootuser ]] && echo also-user || echo nothing)")
    kr pin n4 v1.0.0 >/dev/null 2>&1
    grep -q 'ref=v1.0.0' /etc/nova-updater/apps.list && [[ ! -e /root/.config/nova-updater/apps.list ]] &&
        r+=("pin=roots-list") || r+=("pin=elsewhere")
    kr unpin n4 >/dev/null 2>&1
    grep -q 'ref=' /etc/nova-updater/apps.list && r+=("unpin=no") || r+=("unpin=roots-list")
    kr install --user n4 >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && ! -e $rootuser ]] && r+=("--user=refused") || r+=("--user=taken")
    kr uninstall n4 >/dev/null 2>&1
    [[ ! -e $sm ]] && r+=("uninstall=system") || r+=("uninstall=no")
    # the same through /usr/local/bin/nova, as `sudo nova install n4` reaches it
    rootnova
    env -i HOME=/root USER=root PATH=$STUBS:/usr/local/bin:/usr/sbin:/usr/bin:/bin NOVA_LOCK_WAIT=3 nova install n4 </dev/null >/dev/null 2>&1
    [[ -f $sm && ! -e $rootuser ]] && r+=("shim=system-only") || r+=("shim=other")
    rm -rf /root/.local /root/.config/nova-updater
    f() { [[ " ${r[*]} " == *" install=system-only pin=roots-list unpin=roots-list --user=refused uninstall=system shim=system-only "* ]]; }
    check N04 "${r[*]}" f
}

t_N05() { # the user half moves only when the root half is known to be on its release (fixplan N05)
    local r=() u rc
    rm -rf /root/.local /root/.config/nova-updater
    mkapp a n5 "user system"; resign a n5 v1.0.0 $KEYA
    mkdir -p /etc/nova-updater /var/lib/nova-updater/repos
    rootnova
    install -Dm755 $W/data/nova-system-update /usr/local/libexec/nova-system-update
    u="$(rootfix a n5)"; echo "$u" > /etc/nova-updater/apps.list
    ku add "$u" >/dev/null
    ku install n5 --user >/dev/null 2>&1; kr install --system n5 >/dev/null 2>&1
    um() { head -1 "$(urepo n5)/.nova-installed" 2>/dev/null; }
    sm() { head -1 /var/lib/nova-updater/repos/n5/.nova-installed 2>/dev/null; }
    at() { git -C /tmp/kt-work-a-n5 rev-parse "$1^{commit}"; }
    # root's list pins the root half to a tag its source does not have
    echo "$u ref=v9.9.9" > /etc/nova-updater/apps.list
    release_signed a n5 v1.1.0 $KEYA; rootfix a n5 >/dev/null
    ku update n5 >/dev/null 2>&1; rc=$?
    [[ $(um) == "$(at v1.0.0)" && $(sm) == "$(at v1.0.0)" ]] && r+=("unknown-target:user-waits") || r+=("unknown-target:user-moved")
    (( rc )) && r+=("rc!=0") || r+=("rc=0")
    # a pin that exists is a decision: each half on its own target is no reason to wait
    echo "$u ref=v1.0.0" > /etc/nova-updater/apps.list
    ku update n5 >/dev/null 2>&1; rc=$?
    [[ $(um) == "$(at v1.1.0)" && $(sm) == "$(at v1.0.0)" && $rc -eq 0 ]] && r+=("own-pins:user-moves") || r+=("own-pins:rc$rc")
    # root's own nova, unattended: the root half first, and the user half in the SAME run
    echo "$u" > /etc/nova-updater/apps.list
    kr update --system n5 >/dev/null 2>&1
    rk() { env -i HOME=/root USER=root PATH=$STUBS:/usr/sbin:/usr/bin:/bin NOVA_LOCK_WAIT=3 ${KENV:-} bash $K "$@" </dev/null; }
    rk add "$u" >/dev/null 2>&1; rk install n5 --user >/dev/null 2>&1
    release_signed a n5 v1.2.0 $KEYA; rootfix a n5 >/dev/null
    KENV="NOVA_UNATTENDED=1" rk update --all >/dev/null 2>&1; rc=$?
    [[ $(sm) == "$(at v1.2.0)" && "$(head -1 /root/.local/share/nova-updater/repos/n5/.nova-installed)" == "$(at v1.2.0)" && $rc -eq 0 ]] &&
        r+=("roots-nova:one-run") || r+=("roots-nova:rc$rc,second-run-needed")
    rm -rf /root/.local /root/.config/nova-updater
    f() { [[ " ${r[*]} " == *" unknown-target:user-waits rc!=0 own-pins:user-moves roots-nova:one-run "* ]]; }
    check N05 "${r[*]}" f
}

t_N06() { # an app of both scopes keeps both when root registers its source (fixplan N06)
    local r=() o rc url=https://nova.test/a/n6.git
    mkapp a n6 "user system"
    mkcat c n6cat $url
    ku catalog add $GITROOT/c/n6cat.git >/dev/null 2>&1
    sc() { ku list --no-sync --porcelain 2>/dev/null | awk -F'\t' '$1=="n6"{print $2}' | tr ' ' '+'; }
    ku list >/dev/null 2>&1
    r+=("listed:$(sc)")
    # what `nova add --system <url>` leaves behind, before anything is installed
    mkdir -p /etc/nova-updater; echo "$url" > /etc/nova-updater/apps.list
    r+=("registered:$(sc)")
    o="$(ku install n6 --user --dry-run 2>&1)"; rc=$?
    [[ $rc -eq 0 ]] && grep -q 'user scope' <<<"$o" && r+=("--user=target") || r+=("--user=none")
    ku install n6 --user >/dev/null 2>&1; kr install --system n6 >/dev/null 2>&1
    [[ -f $(urepo n6)/.nova-installed && -f /var/lib/nova-updater/repos/n6/.nova-installed ]] && r+=("installed=both") || r+=("installed=not-both")
    # a scope= somebody wrote in root's list still means what it says
    mkapp a n6x "user system"
    ( cd /tmp/kt-cat-c-n6cat && echo https://nova.test/a/n6x.git >> apps.list && git commit -qam more && git push -q $GITROOT/c/n6cat.git HEAD )
    echo "https://nova.test/a/n6x.git scope=system" >> /etc/nova-updater/apps.list
    ku list >/dev/null 2>&1
    r+=("explicit:$(ku list --no-sync --porcelain 2>/dev/null | awk -F'\t' '$1=="n6x"{print $2}' | tr ' ' '+')")
    f() { [[ " ${r[*]} " == *" listed:user+system registered:user+system --user=target installed=both explicit:system "* ]]; }
    check N06 "${r[*]}" f
}

t_N07() { # what is installed can be listed and removed when no list names it any more (fixplan N07)
    local r=() rc cat=$GITROOT/c/n7cat.git line
    mkapp a n7a user 'echo "$1" >> /tmp/kt-n07.log'
    mkapp a n7b user 'echo "$1" >> /tmp/kt-n07.log'
    mkcat c n7cat $GITROOT/a/n7a.git $GITROOT/a/n7b.git
    ku catalog add $cat >/dev/null 2>&1
    ku install n7a n7b >/dev/null 2>&1
    row() { ku list --no-sync --porcelain 2>/dev/null | awk -F'\t' -v n="$1" '$1==n{print $4"/"$16}' | tr ' ' '-'; }
    # the catalog drops one app upstream
    ( cd /tmp/kt-cat-c-n7cat && echo $GITROOT/a/n7a.git > apps.list && git commit -qam drop && git push -q $cat HEAD )
    ku sync >/dev/null 2>&1
    r+=("dropped:$(row n7b)")
    # listed again by the user: an ordinary app once more
    ku add $GITROOT/a/n7b.git >/dev/null 2>&1
    r+=("relisted:$(row n7b)")
    # the only catalog goes
    ku catalog remove $cat >/dev/null 2>&1
    r+=("no-catalog:$(row n7a)")
    release a n7a v2.0.0
    local v1; v1="$(head -1 "$(urepo n7a)/.nova-installed")"
    ku update n7a >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && "$(head -1 "$(urepo n7a)/.nova-installed")" == "$v1" ]] && r+=("update=held") || r+=("update=ran(rc$rc)")
    ku update --all >/dev/null 2>&1; rc=$?
    [[ $rc -eq 0 && "$(head -1 "$(urepo n7a)/.nova-installed")" == "$v1" ]] && r+=("update-all=skips") || r+=("update-all=rc$rc")
    ku install n7a >/dev/null 2>&1; rc=$?
    (( rc )) && r+=("install=refused") || r+=("install=ran")
    line="$(ku check 2>&1)"; rc=$?
    [[ $rc -eq 0 ]] && ! grep -q n7a <<<"$line" && r+=("check=not-asked") || r+=("check=asked(rc$rc)")
    # offline: its source is gone altogether, and it still uninstalls from its own clone
    mv $GITROOT/a/n7a.git $GITROOT/a/n7a.gone; rm -f /tmp/kt-n07.log
    ku uninstall n7a --purge >/dev/null 2>&1; rc=$?
    [[ $rc -eq 0 && ! -d $(urepo n7a) && "$(cat /tmp/kt-n07.log 2>/dev/null)" == uninstall ]] && r+=("uninstall=offline") || r+=("uninstall=rc$rc")
    grep -qs n7a $TH/.config/nova-updater/apps.list && r+=("lists=CHANGED") || r+=("lists=untouched")
    # root's scope: the user sees it, root removes it
    mkapp a n7s system
    mkdir -p /etc/nova-updater; rootfix a n7s > /etc/nova-updater/apps.list
    kr install --system n7s >/dev/null 2>&1
    : > /etc/nova-updater/apps.list
    r+=("system:$(row n7s)")
    kr uninstall --system n7s >/dev/null 2>&1; rc=$?
    [[ $rc -eq 0 && ! -d /var/lib/nova-updater/repos/n7s ]] && r+=("system-uninstall=ok") || r+=("system-uninstall=rc$rc")
    f() { [[ " ${r[*]} " == *" dropped:installed/no-longer-listed relisted:installed/your-list no-catalog:installed/no-longer-listed update=held update-all=skips install=refused check=not-asked uninstall=offline lists=untouched system:installed/no-longer-listed system-uninstall=ok "* ]]; }
    check N07 "${r[*]}" f
}


t_N08() { # a preview shows the script and the release that will really be used, per scope (fixplan N08)
    local r=() o rc u
    # A: the latest release is v1, the default branch is ahead of it with another script
    mkapp a n8a user 'echo V1-SCRIPT'
    ( cd /tmp/kt-work-a-n8a && sed -i 's/V1-SCRIPT/BRANCH-SCRIPT/' install.sh &&
      echo 'DEPENDS=nova-no-such-command' >> nova.manifest && git commit -qam ahead && git push -q origin HEAD )
    ku add $GITROOT/a/n8a.git >/dev/null
    o="$(ku info --installer n8a 2>&1)"
    grep -q V1-SCRIPT <<<"$o" && ! grep -q BRANCH-SCRIPT <<<"$o" && r+=("info=release") || r+=("info=branch")
    o="$(ku install n8a --dry-run 2>&1)"
    grep -q nova-no-such-command <<<"$o" && r+=("deps=branch") || r+=("deps=release")
    # B: v2 names another installer and keeps the old file
    mkapp a n8b user 'echo ONE'
    ku add $GITROOT/a/n8b.git >/dev/null; ku install n8b >/dev/null 2>&1
    ( cd /tmp/kt-work-a-n8b && printf '#!/usr/bin/env bash\necho TWO\n' > installer2.sh &&
      echo 'INSTALLER=installer2.sh' >> nova.manifest && git add -A )
    release a n8b v2.0.0
    o="$(ku diff n8b 2>&1)"
    grep -q installer2.sh <<<"$o" && ! grep -q 'install.sh is unchanged' <<<"$o" && r+=("diff=new-installer") || r+=("diff=old-installer")
    o="$(ku update n8b --dry-run 2>&1)"
    grep -q 'installer .*installer2.sh' <<<"$o" && r+=("plan=new-installer") || r+=("plan=old-installer")
    grep -q 'version  *2.0.0' <<<"$o" && grep -q 'version 1.0.0' <<<"$o" && r+=("versions=both") || r+=("versions=one")
    # C: your half pinned at v1, root's half follows releases; both installed at v1
    mkapp a n8c "user system"
    mkdir -p /etc/nova-updater; u="$(rootfix a n8c)"; echo "$u" > /etc/nova-updater/apps.list
    ku add "$u" >/dev/null
    ku install n8c --user >/dev/null 2>&1; kr install --system n8c >/dev/null 2>&1
    ku pin n8c v1.0.0 >/dev/null 2>&1
    release a n8c v2.0.0; rootfix a n8c >/dev/null
    o="$(ku check 2>&1)"
    grep -q 'n8c (system) -> v2.0.0' <<<"$o" && r+=("check=v2") || r+=("check=other")
    r+=("list=$(ku list --check --porcelain 2>/dev/null | awk -F'\t' '$1=="n8c"{print $8}')")
    o="$(ku update n8c --dry-run 2>&1)"
    [[ "$(grep -c 'ref  *v2.0.0 ->' <<<"$o")" == 1 && "$(grep -c 'ref  *v1.0.0 ->' <<<"$o")" == 1 ]] && r+=("plan=each-its-own") || r+=("plan=one-for-both")
    # root's half, compared by you: in a copy of the source, not with a command root does not have
    o="$(ku diff n8c --system 2>&1)"; rc=$?
    [[ $rc -eq 0 ]] && grep -q 'release v2.0.0' <<<"$o" && ! grep -q 'sudo nova diff' <<<"$o" && r+=("system-diff=shown") || r+=("system-diff=rc$rc")
    f() { [[ " ${r[*]} " == *" info=release deps=release diff=new-installer plan=new-installer versions=both check=v2 list=v2.0.0 plan=each-its-own system-diff=shown "* ]]; }
    check N08 "${r[*]}" f
}

t_N09() { # a pinned branch that is not the default one can be installed (fixplan N09)
    # file://, so git makes a real shallow clone (it ignores --depth for a plain path)
    local r=() rc url=file://$GITROOT/a/n9.git w=/tmp/kt-work-a-n9 tip
    mkapp a n9 user; mkapp a n9b user
    for a in n9 n9b; do
        ( cd /tmp/kt-work-a-$a && git checkout -q -b testing && echo x > only-on-testing &&
          git add -A && git commit -qm "on testing" && git push -q origin testing && git checkout -q main )
    done
    um() { head -1 "$(urepo "$1")/.nova-installed" 2>/dev/null; }
    ulist "$url"
    ku install n9 >/dev/null 2>&1
    [[ -f $(urepo n9)/.git/shallow ]] && r+=("clone=shallow") || r+=("clone=full")
    ku pin n9 testing >/dev/null 2>&1; rc=$?
    ku update n9 >/dev/null 2>&1; rc=$?
    tip="$(git -C $w rev-parse testing)"
    [[ $rc -eq 0 && $(um n9) == "$tip" ]] && r+=("pin=installed") || r+=("pin=rc$rc")
    # the branch moves on
    ( cd $w && git checkout -q testing && echo y >> only-on-testing && git commit -qam more && git push -q origin testing && git checkout -q main )
    ku update n9 >/dev/null 2>&1
    [[ $(um n9) == "$(git -C $w rev-parse testing)" ]] && r+=("moved=followed") || r+=("moved=stuck")
    ku unpin n9 >/dev/null 2>&1; ku update n9 >/dev/null 2>&1
    [[ $(um n9) == "$(git -C $w rev-parse 'v1.0.0^{commit}')" ]] && r+=("unpin=release") || r+=("unpin=other")
    # branch= on the entry, from the first install
    ulist "$url" "file://$GITROOT/a/n9b.git branch=testing"
    ku install n9b >/dev/null 2>&1; rc=$?
    [[ $rc -eq 0 && $(um n9b) == "$(git -C /tmp/kt-work-a-n9b rev-parse testing)" ]] && r+=("branch=installed") || r+=("branch=rc$rc")
    f() { [[ " ${r[*]} " == *" clone=shallow pin=installed moved=followed unpin=release branch=installed "* ]]; }
    check N09 "${r[*]}" f
}

t_N10() { # releases are compared by their numbers, whichever way the tags are written (fixplan N10)
    local r=() o w=/tmp/kt-work-a-n10
    mkapp a n10 user 'true' v2.0
    ku add $GITROOT/a/n10.git >/dev/null; ku install n10 >/dev/null 2>&1
    um() { head -1 "$(urepo n10)/.nova-installed" 2>/dev/null; }
    at() { git -C $w rev-parse "$1^{commit}"; }
    release a n10 3.0                       # the project drops the v
    o="$(ku check 2>&1)"; grep -q -- '-> 3.0' <<<"$o" && r+=("check=3.0") || r+=("check=none")
    r+=("list=$(ku list --check --porcelain 2>/dev/null | awk -F'\t' '$1=="n10"{print $8}')")
    ku update n10 >/dev/null 2>&1
    [[ $(um) == "$(at 3.0)" ]] && r+=("v2.0->3.0") || r+=("stuck-on-v2.0")
    # install.sh and nova-release pick the same tag
    o="$(bash -c 'source <(sed -n "/^by_version() {/,/^}/p; /^latest_release() {/,/^}/p" "$1"); latest_release "$2"' _ $W/install.sh $w)"
    r+=("install.sh=$o")
    o="$(cd $w && bash -c 'RELEASE_RE="^v?[0-9]+(\.[0-9]+){0,3}\$"; source <(sed -n "/^by_version() {/,/^}/p; /^latest_release() {/,/^}/p" "$1"); latest_release' _ $W/bin/nova-release)"
    r+=("nova-release=$o")
    release a n10 v3.9; release a n10 v3.10      # 3.10 is newer than 3.9
    ku update n10 >/dev/null 2>&1
    [[ $(um) == "$(at v3.10)" ]] && r+=("3.9<3.10") || r+=("3.10-not-newest")
    ( cd $w && git commit -q --allow-empty -m rc && git tag -a v4.0-rc1 -m rc && git push -q origin HEAD --tags )
    ku update n10 >/dev/null 2>&1
    [[ $(um) == "$(at v3.10)" ]] && r+=("prerelease=ignored") || r+=("prerelease=taken")
    # the same number under both spellings, on two commits: one fixed choice, and said
    release a n10 5.0
    ( cd $w && git commit -q --allow-empty -m other && git tag -a v5.0 -m v5.0 && git push -q origin HEAD --tags )
    o="$(ku update n10 2>&1)"
    [[ $(um) == "$(at v5.0)" ]] && grep -q 'same version' <<<"$o" && r+=("equal=v-wins,said") || r+=("equal=other")
    ku pin n10 3.0 >/dev/null 2>&1; ku update n10 >/dev/null 2>&1
    [[ $(um) == "$(at 3.0)" ]] && r+=("pin=exact") || r+=("pin=other")
    f() { [[ " ${r[*]} " == *" check=3.0 list=3.0 v2.0->3.0 install.sh=3.0 nova-release=3.0 3.9<3.10 prerelease=ignored equal=v-wins,said pin=exact "* ]]; }
    check N10 "${r[*]}" f
}


t_N11() { # "up to date" is only said when every app was asked (fixplan N11)
    local r=() o rc
    mkapp a n11a user; mkapp a n11b user; mkapp a n11c user
    ulist $GITROOT/a/n11a.git $GITROOT/a/n11b.git $GITROOT/a/n11c.git
    ku install n11a n11b n11c >/dev/null 2>&1
    o="$(ku check 2>&1)"; rc=$?
    [[ $rc -eq 0 ]] && grep -q 'everything is up to date' <<<"$o" && r+=("complete=0") || r+=("complete=rc$rc")
    mv $GITROOT/a/n11b.git $GITROOT/a/n11b.gone          # one source stops answering
    o="$(ku check 2>&1)"; rc=$?
    [[ $rc -eq 1 ]] && grep -q 'n11b' <<<"$o" && ! grep -q 'everything is up to date' <<<"$o" && r+=("incomplete=1,named") || r+=("incomplete=rc$rc")
    release a n11a v2.0.0
    o="$(ku check 2>&1)"; rc=$?
    [[ $rc -eq 10 ]] && grep -q 'could not check 1 app(s): n11b' <<<"$o" && r+=("updates=10,named") || r+=("updates=rc$rc")
    # a pin its source does not have is an app nova cannot answer for, too
    ulist $GITROOT/a/n11a.git $GITROOT/a/n11b.git "$GITROOT/a/n11c.git ref=v9.9.9"
    o="$(ku check 2>&1)"
    grep -q 'could not check 2 app(s)' <<<"$o" && r+=("missing-pin=named") || r+=("missing-pin=silent")
    ku list --no-sync --check >/dev/null 2>&1; rc=$?
    (( rc )) && r+=("both-flags=refused") || r+=("both-flags=taken")
    f() { [[ " ${r[*]} " == *" complete=0 incomplete=1,named updates=10,named missing-pin=named both-flags=refused "* ]]; }
    check N11 "${r[*]}" f
}

t_N12() { # what could not be reached or synced is a failure of the run that was asked for it (fixplan N12)
    local r=() o rc cat=$GITROOT/c/n12cat.git
    mkapp a n12ok user; mkapp a n12in user
    ulist $GITROOT/a/n12ok.git $GITROOT/a/n12gone.git
    ku install n12ok n12gone >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && -f $(urepo n12ok)/.nova-installed ]] && r+=("partial-install=failed,other-done") || r+=("partial-install=rc$rc")
    ku install n12gone >/dev/null 2>&1; rc=$?
    (( rc )) && r+=("total=failed") || r+=("total=rc0")
    o="$(ku catalog add $GITROOT/c/nope.git 2>&1)"; rc=$?
    [[ $rc -ne 0 ]] && ! grep -q 'now show up' <<<"$o" && r+=("missing-catalog=said") || r+=("missing-catalog=ok-claimed")
    ku catalog remove $GITROOT/c/nope.git >/dev/null 2>&1
    mkcat c n12cat $GITROOT/a/n12in.git
    ku catalog add $cat >/dev/null 2>&1; ku list >/dev/null 2>&1
    mv $cat $cat.gone
    o="$(ku sync 2>&1)"; rc=$?
    [[ $rc -ne 0 ]] && ! grep -q 'catalogs synced' <<<"$o" && r+=("sync=failed") || r+=("sync=rc$rc")
    [[ -n "$(ku list --no-sync --porcelain 2>/dev/null | awk -F'\t' '$1=="n12in"')" ]] && r+=("cache=usable") || r+=("cache=lost")
    mv $cat.gone $cat
    ulist $GITROOT/a/n12ok.git
    ku sync >/dev/null 2>&1; rc=$?
    (( rc == 0 )) && r+=("retry=ok") || r+=("retry=rc$rc")
    # offline is routine for the timer: an update of everything still exits 0
    mv $GITROOT/a/n12ok.git $GITROOT/a/n12ok.gone
    KENV="NOVA_UNATTENDED=1" ku update --all >/dev/null 2>&1; rc=$?
    (( rc == 0 )) && r+=("update-all-offline=0") || r+=("update-all-offline=rc$rc")
    f() { [[ " ${r[*]} " == *" partial-install=failed,other-done total=failed missing-catalog=said sync=failed cache=usable retry=ok update-all-offline=0 "* ]]; }
    check N12 "${r[*]}" f
}

# n13app name [needs] -> a user app that installs a command of its own name, logs that it
# ran, and fails while /tmp/kt-n13-fail-<name> is there
n13app() {
    mkapp a "$1" user 'echo "'"$1"'" >> /tmp/kt-n13.log
[[ ! -f /tmp/kt-n13-fail-'"$1"' ]] || exit 1
mkdir -p "$NOVA_PREFIX/bin"; printf "#!/bin/sh\n" > "$NOVA_PREFIX/bin/'"$1"'"; chmod +x "$NOVA_PREFIX/bin/'"$1"'"'
    [[ -z ${2:-} ]] || ( cd /tmp/kt-work-a-"$1" && printf 'DEPENDS=%s\n' "$2" >> nova.manifest &&
      git commit -qam dep && git tag -f -a v1.0.0 -m v1.0.0 >/dev/null && git push -q -f origin HEAD --tags )
}

t_N13() { # an app is not installed when the nova app it needs did not install (fixplan N13)
    local r=() o rc
    n13app n13dep; n13app n13mid n13dep; n13app n13top n13mid
    n13app n13x n13y; n13app n13y n13x
    ulist $GITROOT/a/n13dep.git $GITROOT/a/n13mid.git $GITROOT/a/n13top.git $GITROOT/a/n13x.git $GITROOT/a/n13y.git
    ran() { grep -qx "$1" /tmp/kt-n13.log 2>/dev/null; }
    inst() { [[ -f $(urepo "$1")/.nova-installed ]]; }
    touch /tmp/kt-n13-fail-n13dep
    ku install n13mid >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 ]] && ! ran n13mid && ! inst n13mid && r+=("dep-failed:parent-not-run") || r+=("dep-failed:parent-ran(rc$rc)")
    rm -f /tmp/kt-n13.log
    ku install n13top >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 ]] && ! ran n13top && ! ran n13mid && ! inst n13top && r+=("nested:none-run") || r+=("nested:ran(rc$rc)")
    rm -f /tmp/kt-n13-fail-n13dep
    ku install n13top >/dev/null 2>&1; rc=$?
    [[ $rc -eq 0 ]] && inst n13dep && inst n13mid && inst n13top && r+=("retry=all-three") || r+=("retry=rc$rc")
    o="$(ku install n13x 2>&1)"; rc=$?
    [[ $rc -eq 0 ]] && inst n13x && inst n13y && grep -q 'need each other: n13x needs n13y needs n13x' <<<"$o" &&
        r+=("cycle=chain-said,both") || r+=("cycle=rc$rc")
    f() { [[ " ${r[*]} " == *" dep-failed:parent-not-run nested:none-run retry=all-three cycle=chain-said,both "* ]]; }
    check N13 "${r[*]}" f
}

t_N14() { # --gui and --cli-only are acted on and remembered, also on the installed release (fixplan N14)
    local r=() rc d
    mkapp a n14 user 'echo "$1 gui=$NOVA_GUI" >> /tmp/kt-n14.log
[[ ! -f /tmp/kt-n14-fail ]] || exit 1'
    ku add $GITROOT/a/n14.git >/dev/null
    ku install n14 --cli-only >/dev/null 2>&1; d="$(urepo n14)"
    mg() { sed -n 's/^gui=//p' "$d/.nova-installed"; }
    last() { tail -1 /tmp/kt-n14.log 2>/dev/null | tr ' ' ','; }
    n() { wc -l < /tmp/kt-n14.log; }
    r+=("first:$(mg)")
    ku update n14 --gui >/dev/null 2>&1; rc=$?
    r+=("to-gui:rc=$rc,$(last),marker=$(mg)")
    local before; before="$(n)"
    ku update n14 --gui >/dev/null 2>&1
    r+=("same-choice:runs=$(( $(n) - before ))")
    ku update n14 >/dev/null 2>&1
    r+=("no-choice:runs=$(( $(n) - before )),marker=$(mg)")
    touch /tmp/kt-n14-fail
    ku update n14 --cli-only >/dev/null 2>&1; rc=$?
    r+=("failed-switch:rc$( ((rc)) && echo '!=0' || echo '=0'),marker=$(mg)")
    rm -f /tmp/kt-n14-fail
    ku update n14 --cli-only >/dev/null 2>&1
    r+=("to-cli:$(last),marker=$(mg)")
    # nova's own marker, as its install.sh writes it during a self-update
    local w=/tmp/kt-n14-self; rm -rf $w; mkdir -p $w
    ( cd $w && git init -q && git commit -q --allow-empty -m x )
    # shellcheck disable=SC2034,SC1090  # read by the function sourced out of install.sh
    sm() { ( CLI_ONLY=${2:-0}; [[ -n ${1:-} ]] && NOVA_GUI=$1 || unset NOVA_GUI
             unset NOVA_SCOPE; SELF_PENDING=()
             source <(sed -n '/^durable() {/,/^}/p; /^self_marker() {/,/^}/p; /^self_markers_commit() {/,/^}/p' $W/install.sh)
             self_marker $w; self_markers_commit 0; sed -n 's/^gui=//p' $w/.nova-installed | tr -d '\n'; echo "/$(wc -l < $w/.nova-installed)" ); }
    r+=("self:none=$(sm)")
    r+=("cli-only=$(sm "" 1)")
    r+=("kept=$(sm)")
    r+=("kept-again=$(sm)")
    r+=("gui=$(sm 1)")
    f() { [[ " ${r[*]} " == *" first:0 to-gui:rc=0,update,gui=1,marker=1 same-choice:runs=0 no-choice:runs=0,marker=1 failed-switch:rc!=0,marker=1 to-cli:update,gui=0,marker=0 self:none=/1 cli-only=0/2 kept=0/2 kept-again=0/2 gui=1/2 "* ]]; }
    check N14 "${r[*]}" f
}


t_F21() { # nova's own marker is written when its install has succeeded, not in the middle (review F-21)
    local r=() rc w=/tmp/kt-work-self-nova d v1 v2 unit=$TH/.config/systemd/user/nova-updater.service
    # nova-updater itself as an app: the tree under test, with two releases
    rm -rf $w; mkdir -p $w $GITROOT/self; cp -r $W/. $w/
    ( cd $w && git init -q && git add -A && git commit -qm one && git tag -a v1.0.0 -m v1.0.0 &&
      git clone -q --bare . $GITROOT/self/nova-updater.git && git remote add origin $GITROOT/self/nova-updater.git )
    chown -R $T $GITROOT/self $w
    ulist $GITROOT/self/nova-updater.git
    ku install nova-updater --cli-only >/dev/null 2>&1
    d="$(urepo nova-updater)"; v1="$(git -C $w rev-parse 'v1.0.0^{commit}')"
    [[ "$(head -1 "$d/.nova-installed" 2>/dev/null)" == "$v1" && -f $unit ]] && r+=("installed=v1") || r+=("installed=no")
    ( cd $w && git commit -q --allow-empty -m two && git tag -a v2.0.0 -m v2.0.0 && git push -q origin HEAD --tags )
    v2="$(git -C $w rev-parse 'v2.0.0^{commit}')"
    # `install` fails on the service file, as with a unit folder that cannot be written
    printf '#!/bin/sh\ncase "$*" in *nova-updater.service*) [ -f /tmp/kt-f21-fail ] && exit 1 ;; esac\nexec %s "$@"\n' \
        "$(PATH=/usr/bin:/bin command -v install)" > $STUBS/install; chmod +x $STUBS/install
    touch /tmp/kt-f21-fail; rm -f $unit
    ku update nova-updater >/dev/null 2>&1; rc=$?
    r+=("failed:rc$( ((rc)) && echo '!=0' || echo '=0'),marker=$([[ $(head -1 "$d/.nova-installed") == "$v1" ]] && echo v1 || echo OTHER),tree=$([[ $(git -C "$d" rev-parse HEAD) == "$v1" ]] && echo v1 || echo OTHER)")
    rm -f /tmp/kt-f21-fail
    ku update nova-updater >/dev/null 2>&1; rc=$?
    r+=("retry:rc=$rc,marker=$([[ $(head -1 "$d/.nova-installed") == "$v2" ]] && echo v2 || echo OTHER),unit=$([[ -f $unit ]] && echo written || echo MISSING),gui=$(sed -n 's/^gui=//p' "$d/.nova-installed")")
    rm -f $STUBS/install
    # by hand (get-nova.sh's way): the marker appears only when the script got to its end
    local h=/tmp/kt-f21-home; rm -rf $h; mkdir -p $h; chown $T $h
    hk() { runuser -u $T -- env -i HOME=$h USER=$T PATH=$STUBS:/usr/bin:/bin bash $d/install.sh install --cli-only </dev/null >/dev/null 2>&1; }
    printf '#!/bin/sh\ncase "$*" in *nova-updater.service*) exit 1 ;; esac\nexec %s "$@"\n' \
        "$(PATH=/usr/bin:/bin command -v install)" > $STUBS/install; chmod +x $STUBS/install
    hk; rc=$?
    r+=("by-hand-failed:rc$( ((rc)) && echo '!=0' || echo '=0'),marker=$([[ -e $h/.local/share/nova-updater/repos/nova-updater/.nova-installed ]] && echo WRITTEN || echo none)")
    rm -f $STUBS/install
    hk; rc=$?
    r+=("by-hand:rc=$rc,marker=$([[ -s $h/.local/share/nova-updater/repos/nova-updater/.nova-installed ]] && echo written || echo MISSING)")
    rm -rf $h
    f() { [[ " ${r[*]} " == *" installed=v1 failed:rc!=0,marker=v1,tree=v1 retry:rc=0,marker=v2,unit=written,gui=0 by-hand-failed:rc!=0,marker=none by-hand:rc=0,marker=written "* ]]; }
    check F21 "${r[*]}" f
}

t_F22() { # a listing during a first install does not change which release gets recorded (review F-22)
    local r=() v1 d
    rm -f /tmp/kt-f22-go /tmp/kt-f22-started; mkfifo /tmp/kt-f22-go; chmod 666 /tmp/kt-f22-go
    # the installer copies its version, then waits until the test lets it go on
    mkapp a f22 user 'mkdir -p "$NOVA_PREFIX/share"; sed -n "s/^VERSION=//p" nova.manifest > "$NOVA_PREFIX/share/f22-version"
if [[ ! -f /tmp/kt-f22-nowait ]]; then echo started > /tmp/kt-f22-started; cat /tmp/kt-f22-go > /dev/null; fi'
    ku add $GITROOT/a/f22.git >/dev/null
    v1="$(git -C /tmp/kt-work-a-f22 rev-parse 'v1.0.0^{commit}')"; d="$(urepo f22)"
    ( KENV="NOVA_LOCK_WAIT=60" ku install f22 >/dev/null 2>&1 ) &
    local pid=$! _
    for _ in $(seq 100); do [[ -f /tmp/kt-f22-started ]] && break; sleep 0.2; done
    [[ -f /tmp/kt-f22-started ]] && r+=("installer=paused") || r+=("installer=NOT-STARTED")
    release a f22 v2.0.0                          # a new release appears meanwhile
    timeout 60 runuser -u $T -- env -i HOME=$TH USER=$T PATH=$STUBS:/usr/bin:/bin NOVA_LOCK_WAIT=3 bash $K list --check </dev/null >/dev/null 2>&1
    ( echo go > /tmp/kt-f22-go ) & wait $pid
    r+=("files=$(cat $TH/.local/share/f22-version 2>/dev/null)")
    r+=("marker=$([[ $(head -1 "$d/.nova-installed" 2>/dev/null) == "$v1" ]] && echo v1 || echo OTHER)")
    r+=("tree=$([[ $(git -C "$d" rev-parse HEAD) == "$v1" ]] && echo v1 || echo OTHER)")
    touch /tmp/kt-f22-nowait
    ku update f22 >/dev/null 2>&1
    r+=("update:files=$(cat $TH/.local/share/f22-version 2>/dev/null)")
    rm -f /tmp/kt-f22-go /tmp/kt-f22-started /tmp/kt-f22-nowait
    f() { [[ " ${r[*]} " == *" installer=paused files=1.0.0 marker=v1 tree=v1 update:files=2.0.0 "* ]]; }
    check F22 "${r[*]}" f
}

t_F25() { # a nova app that cannot be reached is a dependency that failed (review F-25)
    local r=() rc
    mkapp a f25host user 'echo host >> /tmp/kt-f25.log
mkdir -p "$NOVA_PREFIX/bin"; printf "#!/bin/sh\n" > "$NOVA_PREFIX/bin/f25host"; chmod +x "$NOVA_PREFIX/bin/f25host"'
    mkapp a f25plug user 'echo plug >> /tmp/kt-f25.log'
    ( cd /tmp/kt-work-a-f25plug && printf 'DEPENDS=f25host bash\n' >> nova.manifest &&
      git commit -qam dep && git tag -f -a v1.0.0 -m v1.0.0 >/dev/null && git push -q -f origin HEAD --tags )
    mkcat c f25cat $GITROOT/a/f25host.git $GITROOT/a/f25plug.git
    ku catalog add $GITROOT/c/f25cat.git >/dev/null 2>&1
    mv $GITROOT/a/f25host.git $GITROOT/a/f25host.gone        # only the dependency is out of reach; nothing of it is cached
    ku install f25plug >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 ]] && ! grep -qsx plug /tmp/kt-f25.log && [[ ! -f $(urepo f25plug)/.nova-installed ]] &&
        r+=("unreachable:not-installed") || r+=("unreachable:installed(rc$rc)")
    mv $GITROOT/a/f25host.gone $GITROOT/a/f25host.git
    ku install f25plug >/dev/null 2>&1; rc=$?
    [[ $rc -eq 0 && "$(tr '\n' ',' < /tmp/kt-f25.log)" == "host,plug," ]] && r+=("retry=host-first") || r+=("retry=rc$rc")
    f() { [[ " ${r[*]} " == *" unreachable:not-installed retry=host-first "* ]]; }
    check F25 "${r[*]}" f
}


t_SC1() { # what was shown is what runs: each part's own release, and --expect (scan finding 1)
    local r=() o rc u url=https://nova.test/a/sc1.git v1 v2 sm=/var/lib/nova-updater/repos/sc1/.nova-installed
    mkapp a sc1 "user system" 'echo "SCRIPT-ONE"; echo "$NOVA_SCOPE one" >> /tmp/kt-sc1-$NOVA_SCOPE.log'
    ( cd /tmp/kt-work-a-sc1 && sed -i 's/SCRIPT-ONE/SCRIPT-TWO/; s/ one"/ two"/' install.sh )
    release a sc1 v2.0.0
    v1="$(git -C /tmp/kt-work-a-sc1 rev-parse 'v1.0.0^{commit}')"; v2="$(git -C /tmp/kt-work-a-sc1 rev-parse 'v2.0.0^{commit}')"
    # your catalog pins the app to v1; root lists the source, and does not follow a catalog's pin
    mkcat c sc1cat "$url ref=v1.0.0"
    ku catalog add $GITROOT/c/sc1cat.git >/dev/null 2>&1
    mkdir -p /etc/nova-updater; echo "$url" > /etc/nova-updater/apps.list
    o="$(ku info --installer sc1 2>&1)"
    grep -q SCRIPT-ONE <<<"$o" && grep -q SCRIPT-TWO <<<"$o" && grep -q 'as root' <<<"$o" && r+=("preview=both-scripts") || r+=("preview=one-script")
    o="$(ku info --porcelain sc1 2>/dev/null)"
    [[ "$(sed -n 's/^target_user=//p' <<<"$o")" == "$v1" && "$(sed -n 's/^target_system=//p' <<<"$o")" == "$v2" ]] &&
        r+=("targets=per-part") || r+=("targets=missing")
    # root is told the commit that was shown, and runs nothing else
    kr install --system --expect "sc1:system=$v1" sc1 >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && ! -e $sm && ! -e /tmp/kt-sc1-system.log ]] && r+=("other-commit=refused") || r+=("other-commit=ran(rc$rc)")
    kr install --system --expect "sc1:system=$v2" sc1 >/dev/null 2>&1; rc=$?
    [[ $rc -eq 0 && "$(head -1 $sm 2>/dev/null)" == "$v2" ]] && r+=("shown-commit=installed") || r+=("shown-commit=rc$rc")
    # a release that appears after the look: the update is refused, the installed one stays
    ( cd /tmp/kt-work-a-sc1 && sed -i 's/SCRIPT-TWO/SCRIPT-THREE/' install.sh ); release a sc1 v3.0.0
    kr update --system --expect "sc1:system=$v2" sc1 >/dev/null 2>&1
    kr install --system --expect "sc1:system=$v2" sc1 >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && "$(head -1 $sm)" == "$v2" && "$(git -C /var/lib/nova-updater/repos/sc1 rev-parse HEAD)" == "$v2" ]] &&
        r+=("changed-since=refused") || r+=("changed-since=rc$rc")
    # your own part obeys the same option
    ku install sc1 --user --expect "sc1:user=$v2" >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && ! -e $(urepo sc1)/.nova-installed ]] && r+=("user-part=refused") || r+=("user-part=ran")
    # and your nova hands the root part's commit on to root
    rootnova; : > $ESC
    ku install sc1 --system --expect "sc1:system=$v2" >/dev/null 2>&1
    grep -q -- "--expect sc1:system=$v2" $ESC && r+=("to-root=passed") || r+=("to-root=dropped")
    ku install sc1 --expect nonsense >/dev/null 2>&1; rc=$?
    (( rc )) && r+=("bad-value=refused") || r+=("bad-value=taken")
    f() { [[ " ${r[*]} " == *" preview=both-scripts targets=per-part other-commit=refused shown-commit=installed changed-since=refused user-part=refused to-root=passed bad-value=refused "* ]]; }
    check SC1 "${r[*]}" f
}

t_SC2() { # a signature that cannot be checked is not a signature that passed (scan finding 2)
    local r=() rc w=/tmp/kt-sc2; rm -rf $w; mkdir -p $w
    ( cd $w && git init -q && git commit -q --allow-empty -m x && git tag -a v1.0.0 -m v1.0.0 )
    # the bootstrap, for nova-updater's own repository, on a machine without ssh-keygen
    # shellcheck disable=SC1090,SC2030,SC2031,SC2034  # sourced from the script under test; PATH only for it
    ( REPO="https://github.com/$(sed -n 's/^NOVA_ORG="\([^"]*\)".*/\1/p' $K)/nova-updater.git"
      source <(sed -n '/^NOVA_SIGNER=/p; /^NOVA_ORG=/p; /^CANONICAL_REPO=/p; /^tag_names_itself() {/,/^}/p; /^verify_release() {/,/^}/p' $W/get-nova.sh)
      PATH=/kt-no-such-dir verify_release $w v1.0.0 ) >/dev/null 2>&1; rc=$?
    (( rc )) && r+=("get-nova=stops") || r+=("get-nova=goes-on")
    # root's own check of the release it is about to install
    # shellcheck disable=SC1090,SC2030,SC2031,SC2034
    ( SYS_CONF=/etc/nova-updater; ROOT_CLONE=$w; say() { :; }
      source <(sed -n '/^NOVA_SIGNER=/p; /^tag_names_itself() {/,/^}/p; /^root_owned_chain() {/,/^}/p; /^verify_own_release() {/,/^}/p' $W/install.sh)
      PATH=/kt-no-such-dir verify_own_release v1.0.0 ) >/dev/null 2>&1; rc=$?
    (( rc )) && r+=("root-install=stops") || r+=("root-install=goes-on")
    f() { [[ " ${r[*]} " == *" get-nova=stops root-install=stops "* ]]; }
    check SC2 "${r[*]}" f
}

t_SC5() { # a catalog key pinned ahead holds from the first fetch (scan finding 5)
    local r=() rc d=/tmp/kt-sc5-signers pin
    # the installer's pin for the Nova catalog comes with its enforcement mark
    rm -rf $d; mkdir -p $d
    # shellcheck disable=SC1090
    pinit() { ( source <(sed -n '/^NOVA_SIGNER=/p; /^NOVA_ORG=/p; /^DEFAULT_CATALOG=/p; /^durable() {/,/^}/p; /^write_pin() {/,/^}/p; /^pin_default_catalog() {/,/^}/p' $W/install.sh); pin_default_catalog $d ); }
    pinit; pin=$d/catalogs/nova-catalog
    [[ -s $pin && -e $pin.signed ]] && r+=("fresh=enforced") || r+=("fresh=advisory")
    rm -f $pin.signed; pinit
    [[ -e $pin.signed ]] && r+=("older-install=enforced") || r+=("older-install=advisory")
    printf 'catalog-nova-catalog namespaces="git" %s\n' "$(cut -d' ' -f1,2 $KEYB.pub)" > $pin; rm -f $pin.signed; pinit
    [[ ! -e $pin.signed ]] && r+=("someone-elses-key=left") || r+=("someone-elses-key=MARKED")
    # and nova, with such a pin: an unsigned catalog is not followed, not even the first time
    mkapp a sc5app user; mkcat c sc5cat $GITROOT/a/sc5app.git
    local sd=$TH/.config/nova-updater/signers/catalogs; mkdir -p $sd
    printf 'catalog-sc5cat namespaces="git" %s\n' "$(cut -d' ' -f1,2 $KEYA.pub)" > $sd/sc5cat; : > $sd/sc5cat.signed
    chown -R $T $TH/.config
    ku catalog add $GITROOT/c/sc5cat.git >/dev/null 2>&1; rc=$?
    ku list >/dev/null 2>&1
    [[ $rc -ne 0 && -z "$(ku list --no-sync --porcelain 2>/dev/null | awk -F'\t' '$1=="sc5app"')" ]] &&
        r+=("unsigned-first-fetch=refused") || r+=("unsigned-first-fetch=followed")
    f() { [[ " ${r[*]} " == *" fresh=enforced older-install=enforced someone-elses-key=left unsigned-first-fetch=refused "* ]]; }
    check SC5 "${r[*]}" f
}


t_RI1() { # nova's own installer: all of it or none of it (review of 2026-12-20, R2)
    local r=() rc src=/opt/kt-ri1 b=$TH/.local/bin lib=$TH/.local/share/nova-updater/lib/nova_apps old
    rm -rf $src; cp -r $W $src; chown -R $T $src
    inst() { runuser -u $T -- env -i HOME=$TH USER=$T NOVA_GUI=1 PATH=${P:-$STUBS:/usr/bin:/bin} bash $src/install.sh "${1:-install}" </dev/null >/tmp/kt-ri1.log 2>&1; }
    inst; rc=$?
    [[ $rc -eq 0 && -x $b/nova && -f $lib/ui/main.py ]] && r+=("install=ok") || r+=("install=rc$rc")
    old="$(sha256sum < $b/nova)"; echo OLD > $lib/OLD; chown $T $lib/OLD
    # the disk is full while Nova Apps is being copied: a cp that stops halfway
    mkdir -p /tmp/kt-ri1-bin
    printf '#!/bin/sh\ncase "$*" in *nova_apps*) mkdir -p "$3"; echo x > "$3/half"; exit 1 ;; esac\nexec /usr/bin/cp "$@"\n' > /tmp/kt-ri1-bin/cp; chmod 755 /tmp/kt-ri1-bin /tmp/kt-ri1-bin/cp
    sed -i 's/^NOVA_VERSION=.*/NOVA_VERSION=99.0.0/' $src/bin/nova
    P=/tmp/kt-ri1-bin:$STUBS:/usr/bin:/bin inst update; rc=$?
    [[ $rc -ne 0 && "$(sha256sum < $b/nova)" == "$old" && -f $lib/OLD && -f $lib/ui/main.py && ! -e $lib/half ]] &&
        r+=("disk-full=old-kept") || r+=("disk-full=BROKEN(rc$rc)")
    # a new nova that does not even parse
    cp $src/bin/nova /tmp/kt-ri1-nova; echo 'if then' >> $src/bin/nova; inst update; rc=$?
    [[ $rc -ne 0 && "$(sha256sum < $b/nova)" == "$old" ]] && r+=("no-parse=old-kept") || r+=("no-parse=BROKEN")
    # one that parses and does not start
    { echo '#!/usr/bin/env bash'; echo 'exit 3'; } > $src/bin/nova; inst update; rc=$?
    [[ $rc -ne 0 && "$(sha256sum < $b/nova)" == "$old" && -f $lib/OLD ]] && r+=("no-start=old-back") || r+=("no-start=BROKEN")
    # and a good one still goes through, with nothing left lying around
    cp /tmp/kt-ri1-nova $src/bin/nova; inst update; rc=$?
    [[ $rc -eq 0 && ! -e $lib/OLD && -z "$(find $TH/.local $TH/.config -name '*.nova-new' -o -name '*.nova-old')" ]] &&
        grep -q '^NOVA_VERSION=99.0.0' $b/nova && r+=("good=updated,clean") || r+=("good=rc$rc")
    f() { [[ " ${r[*]} " == *" install=ok disk-full=old-kept no-parse=old-kept no-start=old-back good=updated,clean "* ]]; }
    check RI1 "${r[*]}" f; rm -rf $src
}

t_RI2() { # an app's failed update puts its files back, or says that it could not (same review, R2)
    local r=() o rc m
    mkapp a ri2 user 'mkdir -p $NOVA_PREFIX/share/ri2; echo one > $NOVA_PREFIX/share/ri2/a; echo one > $NOVA_PREFIX/share/ri2/b'
    ku catalog add $GITROOT/a/x.git >/dev/null 2>&1; ku add $GITROOT/a/ri2.git >/dev/null 2>&1; ku install ri2 >/dev/null 2>&1
    m=$TH/.local/share/ri2
    [[ "$(cat $m/a $m/b)" == $'one\none' ]] && r+=("installed") || r+=("NOT-installed")
    ( cd /tmp/kt-work-a-ri2 && sed -i 's/^mkdir.*/echo two > $NOVA_PREFIX\/share\/ri2\/a; exit 1/' install.sh ); release a ri2 v2.0.0
    o="$(ku update ri2 2>&1)"; rc=$?
    [[ $rc -ne 0 && "$(cat $m/a $m/b)" == $'one\none' && "$(head -1 "$(urepo ri2)/.nova-installed")" == "$(git -C /tmp/kt-work-a-ri2 rev-parse 'v1.0.0^{commit}')" ]] &&
        r+=("files=old-again") || r+=("files=MIXED")
    [[ ! -e "$(urepo ri2)/.nova-repair" ]] && r+=("no-repair-needed") || r+=("repair?")
    # an installer that says it changes nothing when it fails is not run again
    ( cd /tmp/kt-work-a-ri2 && echo INSTALLER_STAGED=yes >> nova.manifest && git commit -qam staged ); release a ri2 v2.1.0
    o="$(ku update ri2 2>&1)"; [[ $(grep -c 'running install.sh' <<<"$o") -eq 1 ]] && r+=("staged=once") || r+=("staged=again")
    # the old release's installer cannot run either
    ( cd /tmp/kt-work-a-ri2 && sed -i '/^INSTALLER_STAGED/d' nova.manifest && git commit -qam unstaged ); release a ri2 v2.2.0
    chmod 555 $m; rm -f $m/b 2>/dev/null; chown root $m $m/a; chmod 444 $m/a
    o="$(ku update ri2 2>&1)"; rc=$?
    [[ $rc -ne 0 && -e "$(urepo ri2)/.nova-repair" ]] && r+=("both-fail=repair-required") || r+=("both-fail=SILENT")
    [[ "$(ku list --porcelain --no-sync 2>/dev/null | awk -F'\t' '$1=="ri2"{print $4}')" == partial ]] && r+=("list=partial") || r+=("list=installed")
    # fixed, and the good release is the one that is recorded: it still has to run
    chown -R $T $m; chmod 755 $m; chmod 644 $m/a
    ( cd /tmp/kt-work-a-ri2 && git push -q origin :refs/tags/v2.0.0 :refs/tags/v2.1.0 :refs/tags/v2.2.0 )
    echo broken > $m/a
    ku update ri2 >/dev/null 2>&1; rc=$?
    [[ $rc -eq 0 && "$(cat $m/a $m/b)" == $'one\none' && ! -e "$(urepo ri2)/.nova-repair" ]] && r+=("repaired") || r+=("NOT-repaired(rc$rc)")
    f() { [[ " ${r[*]} " == *" installed files=old-again no-repair-needed staged=once both-fail=repair-required list=partial repaired "* ]]; }
    check RI2 "${r[*]}" f
}

t_RI3() { # what somebody removed or switched off stays that way (same review, R3)
    local r=() rc c=$TH/.config/nova-updater st=/tmp/kt-ri3-timer src=/opt/kt-ri3
    rm -rf $src; cp -r $W $src; chown -R $T $src
    # a systemctl that remembers: enable, disable, is-enabled; "offline" is no user session
    cat > $STUBS/systemctl <<EOF
#!/bin/sh
[ -e $st.offline ] && exit 1
case "\$*" in
  *is-enabled*) cat $st 2>/dev/null || { echo disabled; exit 1; }; grep -q enabled $st ;;
  *disable*) rm -f $st ;;
  *enable*)  echo enabled > $st ;;
esac
EOF
    chmod 755 $STUBS/systemctl
    inst() { runuser -u $T -- env -i HOME=$TH USER=$T PATH=$STUBS:/usr/bin:/bin bash $src/install.sh "$1" --cli-only </dev/null >/dev/null 2>&1; }
    chmod 777 /tmp
    inst install; grep -q nova-catalog $c/catalogs.list && [[ -e $st ]] && r+=("first=both-on") || r+=("first=missing")
    sed -i '/nova-catalog/d' $c/catalogs.list; rm -f $st
    inst update
    grep -q nova-catalog $c/catalogs.list && r+=("catalog=BACK") || r+=("catalog=stays-away")
    [[ -e $st ]] && r+=("timer=BACK") || r+=("timer=stays-off")
    # an own choice of catalogs and a timer that is on: nothing is lost either
    echo https://nova.test/c/own.git >> $c/catalogs.list; echo enabled > $st; inst update
    grep -q own.git $c/catalogs.list && [[ -e $st ]] && r+=("own=kept") || r+=("own=LOST")
    # installed without a session (ssh, a container): the timer comes with the next update that has one
    inst uninstall; rm -f $st; : > $st.offline; inst install; rc=$?; rm -f $st.offline; inst update
    [[ $rc -eq 0 && -e $st ]] && r+=("late-session=on") || r+=("late-session=OFF(rc$rc)")
    # root's list the same way
    rm -rf /etc/nova-updater; mkdir -p /etc/nova-updater
    # shellcheck disable=SC1090
    ( source <(sed -n '/^NOVA_ORG=/p; /^DEFAULT_CATALOG=/p; /^seed_catalogs() {/,/^}/p' $W/install.sh) 2>/dev/null; say() { :; }
      seed_catalogs /etc/nova-updater/catalogs.list x && grep -q nova-catalog /etc/nova-updater/catalogs.list &&
      echo '# mine' > /etc/nova-updater/catalogs.list && seed_catalogs /etc/nova-updater/catalogs.list x &&
      ! grep -q nova-catalog /etc/nova-updater/catalogs.list ) && r+=("root=stays-away") || r+=("root=BACK")
    # a root part that failed is not a success
    rootnova; runuser -u $T -- env -i HOME=$TH USER=$T PATH=$STUBS:/usr/bin:/bin bash $src/install.sh update --with-system --cli-only </dev/null >/dev/null 2>&1; rc=$?
    (( rc )) && r+=("root-part-failed=said") || r+=("root-part-failed=exit0")
    stub_systemctl 0; rm -rf $src
    f() { [[ " ${r[*]} " == *" first=both-on catalog=stays-away timer=stays-off own=kept late-session=on root=stays-away root-part-failed=said "* ]]; }
    check RI3 "${r[*]}" f
}

t_RI4() { # an update accounts for every app (same review, R3)
    local r=() o a
    for a in cur upd pin gone away bad; do mkapp a ri4$a user; ku add $GITROOT/a/ri4$a.git >/dev/null 2>&1; done
    ku install ri4cur ri4upd ri4pin ri4gone ri4away ri4bad >/dev/null 2>&1
    release a ri4upd v1.1.0; release a ri4pin v1.1.0; ku pin ri4pin v1.0.0 >/dev/null 2>&1
    ( cd /tmp/kt-work-a-ri4bad && echo 'exit 1' >> install.sh ); release a ri4bad v1.1.0
    sed -i '/ri4gone/d' $TH/.config/nova-updater/apps.list; rm -rf $GITROOT/a/ri4away.git
    o="$(ku update 2>/dev/null | tail -1)"
    for a in "1 up to date" "1 pinned (ri4pin)" "1 updated (ri4upd)" "1 in no list any more, not checked (ri4gone)" \
             "1 could not be checked (ri4away)" "1 failed (ri4bad)"; do
        [[ $o == *"$a"* ]] && r+=("ok") || r+=("missing:${a// /_}")
    done
    f() { [[ "${r[*]}" == "ok ok ok ok ok ok" ]]; }
    check RI4 "${r[*]} [$o]" f
}


# mvrepo owner name version signer [object-format] -> a repo at a new address, with a history of its own
mvrepo() {
    local w=/tmp/kt-work-$1-$2; rm -rf "$w"; mkdir -p "$w" $GITROOT/"$1"
    ( cd "$w" && git init -q --object-format="${5:-sha256}" &&
      printf 'NAME=%s\nDESCRIPTION=d\nVERSION=%s\nCOMPONENTS=cli\nSCOPES=%s\n' "$2" "$3" "${MVSCOPES:-user}" > nova.manifest &&
      printf '#!/usr/bin/env bash\nset -euo pipefail\necho "%s %s $1" >> /tmp/kt-mv-$NOVA_SCOPE.log\n%s\n' "$2" "$3" "${MVBODY:-:}" > install.sh &&
      git add -A && git commit -qm init &&
      git -c gpg.format=ssh -c user.signingkey="$4" tag -s "v$3" -m "v$3" &&
      git clone -q --bare . $GITROOT/"$1"/"$2".git && git remote add origin $GITROOT/"$1"/"$2".git )
    chown -R $T $GITROOT/"$1" "$w"
}
# mvcat owner name signer "manifest-extra" entries... : a signed catalog commit (a new one, or the next)
mvcat() {
    local o=$1 n=$2 k=$3 x=$4 w=/tmp/kt-cat-$1-$2; shift 4; mkdir -p "$w" $GITROOT/"$o"
    ( cd "$w" && { [[ -d .git ]] || git init -q; } && printf '%s\n' "$@" > apps.list &&
      printf 'NAME=%s\nDESCRIPTION=c\n%s\n' "$n" "$x" > catalog.manifest && git add -A &&
      git -c gpg.format=ssh -c user.signingkey="$k" commit -q -S -m c &&
      if [[ -d $GITROOT/$o/$n.git ]]; then git push -q $GITROOT/"$o"/"$n".git HEAD:main; else git clone -q --bare . $GITROOT/"$o"/"$n".git; fi )
    chown -R $T $GITROOT/"$o" "$w"
}

t_MV1() { # an installation follows its catalog and its apps to a new address, by itself (move to nova-eco)
    local r=() o rc c=$TH/.config/nova-updater u=https://nova.test
    chmod 777 /tmp; : > /tmp/kt-mv-user.log; chmod 666 /tmp/kt-mv-user.log
    mvrepo old mva 1.0.0 $KEYA sha1; mvrepo old mvfox 1.0.0 $KEYA sha1; mvrepo old mvpin 1.0.0 $KEYA sha1
    mvcat old mvcat $KEYA "" $u/old/mva.git $u/old/mvfox.git $u/old/mvpin.git
    ku catalog add $u/old/mvcat.git >/dev/null 2>&1; ku install mva mvfox mvpin >/dev/null 2>&1
    ku add $u/old/mva.git >/dev/null 2>&1; ku pin mvpin v1.0.0 >/dev/null 2>&1
    [[ -s $c/signers/mva && -s $c/signers/mvfox && -e $c/signers/catalogs/mvcat.signed ]] && r+=("pinned") || r+=("NOT-pinned")
    # everything goes on at new/, in SHA-256 repositories, one app under a new name
    mvrepo new mva 1.1.0 $KEYA; mvrepo new mvkit 1.1.0 $KEYA; mvrepo new mvpin 1.1.0 $KEYA
    mvcat new mvcat $KEYA "" "$u/new/mva.git was=$u/old/mva.git" "$u/new/mvkit.git was=$u/old/mvfox.git" "$u/new/mvpin.git was=$u/old/mvpin.git"
    mvcat old mvcat $KEYA "MOVED_TO=$u/new/mvcat.git" $u/old/mva.git $u/old/mvfox.git $u/old/mvpin.git
    ku update --dry-run >/dev/null 2>&1; grep -q old/mvcat $c/catalogs.list && r+=("dry-run=nothing") || r+=("dry-run=MOVED")
    o="$(ku update 2>&1)"; rc=$?
    grep -q new/mvcat $c/catalogs.list && ! grep -q old/mvcat $c/catalogs.list && r+=("catalog=new") || r+=("catalog=old")
    [[ $rc -eq 0 && "$(git -C "$(urepo mva)" config remote.origin.url)" == "$u/new/mva.git" && $(head -1 "$(urepo mva)/.nova-installed" | wc -c) -eq 65 ]] &&
        grep -q 'mva 1.1.0 update' /tmp/kt-mv-user.log && r+=("app=new,sha256") || r+=("app=old(rc$rc)")
    grep -q new/mva.git $c/apps.list && ! grep -q old/mva.git $c/apps.list && r+=("own-list=new") || r+=("own-list=old")
    [[ ! -e "$(urepo mvfox)" && -f "$(urepo mvkit)/.nova-installed" ]] && grep -q 'mvkit 1.1.0 update' /tmp/kt-mv-user.log && r+=("renamed=new-name") || r+=("renamed=NO")
    [[ "$(git -C "$(urepo mvpin)" config remote.origin.url)" == "$u/old/mvpin.git" ]] && r+=("your-pin=stays") || r+=("your-pin=LOST")
    o="$(ku list --porcelain --no-sync 2>/dev/null)"
    [[ "$(awk -F'\t' '$1=="mva"||$1=="mvkit"{print $4}' <<<"$o" | sort -u)" == installed && "$(grep -c . <<<"$o")" == 3 ]] && r+=("list=clean") || r+=("list=$(cut -f1,4 <<<"$o" | tr '\n\t' ',:')")
    # it is an app like any other now: the next release, and its old name still means it
    ( cd /tmp/kt-work-new-mvkit && sed -i 's/1.1.0/1.2.0/' nova.manifest install.sh && git commit -qam x && git -c gpg.format=ssh -c user.signingkey=$KEYA tag -s v1.2.0 -m v1.2.0 && git push -q origin HEAD v1.2.0 )
    ku update mvfox >/dev/null 2>&1; grep -q 'mvkit 1.2.0 update' /tmp/kt-mv-user.log && r+=("next=1.2.0") || r+=("next=NO")
    o="$(ku update 2>&1 | tail -1)"; [[ $o == *"2 up to date"* ]] && r+=("then=quiet") || r+=("then=$o")
    f() { [[ " ${r[*]} " == *" pinned dry-run=nothing catalog=new app=new,sha256 own-list=new renamed=new-name your-pin=stays list=clean next=1.2.0 then=quiet "* ]]; }
    check MV1 "${r[*]}" f
}

t_MV2() { # and does not follow anybody else (same)
    local r=() o rc c=$TH/.config/nova-updater u=https://nova.test
    chmod 777 /tmp; : > /tmp/kt-mv-user.log; chmod 666 /tmp/kt-mv-user.log
    mvrepo old mvs 1.0.0 $KEYA sha1; mvrepo old mvd 1.0.0 $KEYA sha1; mkapp old mvu user
    mvcat old mvcat $KEYA "" $u/old/mvs.git $u/old/mvu.git $u/old/mvd.git
    ku catalog add $u/old/mvcat.git >/dev/null 2>&1; ku install mvs mvu mvd >/dev/null 2>&1
    # the catalog says it moved; what is there is signed by somebody else
    mvcat evil mvcat $KEYB "" "$u/new/mvs.git was=$u/old/mvs.git"
    mvcat old mvcat $KEYA "MOVED_TO=$u/evil/mvcat.git" $u/old/mvs.git $u/old/mvu.git $u/old/mvd.git
    ku update >/dev/null 2>&1; grep -q old/mvcat $c/catalogs.list && r+=("foreign-catalog=refused") || r+=("foreign-catalog=FOLLOWED")
    # the catalog moved for real; one app's new release is signed by another key, one never signed, one is older
    mvrepo new mvs 1.1.0 $KEYB; mvrepo new mvu 1.1.0 $KEYA; mvrepo new mvd 0.9.0 $KEYA
    mvcat new mvcat $KEYA "" "$u/new/mvs.git was=$u/old/mvs.git" "$u/new/mvu.git was=$u/old/mvu.git" "$u/new/mvd.git was=$u/old/mvd.git"
    mvcat old mvcat $KEYA "MOVED_TO=$u/new/mvcat.git" $u/old/mvs.git $u/old/mvu.git $u/old/mvd.git
    ku update >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && "$(git -C "$(urepo mvs)" config remote.origin.url)" == "$u/old/mvs.git" ]] && ! grep -q 'mvs 1.1.0' /tmp/kt-mv-user.log && r+=("foreign-key=refused") || r+=("foreign-key=RAN(rc$rc)")
    [[ "$(git -C "$(urepo mvu)" config remote.origin.url)" == "$u/old/mvu.git" ]] && r+=("unsigned=asks") || r+=("unsigned=FOLLOWED")
    ku update mvu >/dev/null 2>&1; grep -q 'mvu 1.1.0' /tmp/kt-mv-user.log && r+=("unsigned-by-name=goes") || r+=("unsigned-by-name=NO")
    ! grep -q 'mvd 0.9.0' /tmp/kt-mv-user.log && r+=("older=waits") || r+=("older=DOWNGRADED")
    # its installer fails: the installed release is back, files and record
    MVBODY='exit 1' mvrepo new2 mvd 1.1.0 $KEYA; rm -rf $GITROOT/new/mvd.git; mv $GITROOT/new2/mvd.git $GITROOT/new/
    ku update mvd >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && "$(git -C "$(urepo mvd)" config remote.origin.url)" == "$u/old/mvd.git" && -f "$(urepo mvd)/.nova-installed" &&
       "$(tail -1 /tmp/kt-mv-user.log)" == "mvd 1.0.0 update" && -z "$(find "$(dirname "$(urepo mvd)")" -maxdepth 1 -name '.mov*')" ]] && r+=("failed=back") || r+=("failed=BROKEN(rc$rc)")
    # killed between the swap and the end: the next run puts it right
    mv "$(urepo mvd)" "$(dirname "$(urepo mvd)")/.moved-mvd"; mkdir "$(urepo mvd)"; chown $T "$(urepo mvd)"
    ku list --check >/dev/null 2>&1; [[ -f "$(urepo mvd)/.nova-installed" ]] && r+=("killed=recovered") || r+=("killed=LOST")
    f() { [[ " ${r[*]} " == *" foreign-catalog=refused foreign-key=refused unsigned=asks unsigned-by-name=goes older=waits failed=back killed=recovered "* ]]; }
    check MV2 "${r[*]}" f
}

t_MV3() { # root's part follows the same way, without a password, on its own lists
    local r=() rc u=https://nova.test S=/var/lib/nova-updater
    : > /tmp/kt-mv-system.log
    MVSCOPES=system mvrepo old mvr 1.0.0 $KEYA sha1; mvcat old mvcat $KEYA "" $u/old/mvr.git
    mkdir -p /etc/nova-updater; echo $u/old/mvcat.git > /etc/nova-updater/catalogs.list
    kr install mvr >/dev/null 2>&1; [[ -s /etc/nova-updater/signers/mvr ]] && r+=("pinned") || r+=("NOT-pinned")
    MVSCOPES=system mvrepo new mvr 1.1.0 $KEYA; mvcat new mvcat $KEYA "" "$u/new/mvr.git was=$u/old/mvr.git"
    mvcat old mvcat $KEYA "MOVED_TO=$u/new/mvcat.git" $u/old/mvr.git
    rootnova
    # your side already knows the new address, root's lists still the old one: that is no unknown source
    ku catalog add $u/new/mvcat.git >/dev/null 2>&1
    [[ "$(ku list --porcelain 2>/dev/null | awk -F'\t' '$1=="mvr"{print $17}')" == 1 ]] && r+=("root-knows") || r+=("root-does-NOT-know")
    kr update --all --system --signed-only >/dev/null 2>&1; rc=$?
    [[ $rc -eq 0 ]] && grep -q 'mvr 1.1.0 update' /tmp/kt-mv-system.log && grep -q new/mvcat /etc/nova-updater/catalogs.list && r+=("root=new") || r+=("root=old(rc$rc)")
    grep -q "new/mvr.git" $S/state && r+=("state=new") || r+=("state=old")
    f() { [[ " ${r[*]} " == *" pinned root-knows root=new state=new "* ]]; }
    check MV3 "${r[*]}" f
}

t_CP1() { # both scopes from a signed copy on this machine, without a network (a desktop image's first start)
    local r=() rc src=/usr/share/kt-cp1 pub; pub="$(cut -d' ' -f1,2 $KEYA.pub)"
    rm -rf $src; cp -r $W $src
    # this fixture's key instead of nova's
    sed -i "s|^NOVA_SIGNER=.*|NOVA_SIGNER='t namespaces=\"git\" $pub'|" $src/install.sh
    ( cd $src && git init -q && git add -A && git commit -qm x && git -c gpg.format=ssh -c user.signingkey=$KEYA tag -s v9.9.9 -m v9.9.9 && git remote add origin /nowhere/nova-updater.git )
    chmod -R go-w $src
    # no network: whatever git asks for over https fails
    nonet() { env -i HOME="$1" USER="$2" PATH=$STUBS:/usr/sbin:/usr/bin:/bin https_proxy=http://127.0.0.1:9 GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.proxy GIT_CONFIG_VALUE_0=http://127.0.0.1:9 "${@:3}"; }
    nonet /root root bash $src/install.sh install --with-system=timer --from-copy </dev/null >/tmp/kt-cp1.log 2>&1; rc=$?
    [[ $rc -eq 0 && -x /usr/local/libexec/nova-system && -f /var/lib/nova-updater/repos/nova-updater/.nova-installed ]] && r+=("root=installed") || r+=("root=rc$rc")
    [[ "$(git -C /var/lib/nova-updater/repos/nova-updater config remote.origin.url)" == https://github.com/* && -s /etc/nova-updater/signers/nova-updater ]] && r+=("root-updates-from-home,pinned") || r+=("root-origin=wrong")
    runuser -u $T -- env -i HOME=$TH USER=$T PATH=$STUBS:/usr/bin:/bin https_proxy=http://127.0.0.1:9 bash $src/install.sh install --from-copy --cli-only </dev/null >/tmp/kt-cp1u.log 2>&1; rc=$?
    [[ $rc -eq 0 && -x $TH/.local/bin/nova && -f "$(urepo nova-updater)/.nova-installed" && "$(git -C "$(urepo nova-updater)" config remote.origin.url)" == https://github.com/* ]] && r+=("user=installed") || r+=("user=rc$rc")
    # a copy somebody else can write, and one signed by another key, are refused
    rm -rf /var/lib/nova-updater /etc/nova-updater /usr/local/libexec/nova-system; chmod o+w $src
    nonet /root root bash $src/install.sh install --with-system=timer --from-copy </dev/null >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && ! -e /usr/local/libexec/nova-system ]] && r+=("writable=refused") || r+=("writable=TAKEN")
    chmod o-w $src; ( cd $src && git tag -d v9.9.9 >/dev/null && git -c gpg.format=ssh -c user.signingkey=$KEYB tag -s v9.9.9 -m v9.9.9 )
    nonet /root root bash $src/install.sh install --with-system=timer --from-copy </dev/null >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && ! -e /usr/local/libexec/nova-system ]] && r+=("foreign-key=refused") || r+=("foreign-key=TAKEN")
    rm -rf $src
    f() { [[ " ${r[*]} " == *" root=installed root-updates-from-home,pinned user=installed writable=refused foreign-key=refused "* ]]; }
    check CP1 "${r[*]}" f
}


t_RC1() { # a catalog registered for root that root has not fetched, or not since the app was added (kill switch session, 2026-12-26)
    local r=() u=https://nova.test c=/var/lib/nova-updater/catalogs
    asks() { : > $ESC; ku install "$1" > /tmp/kt-rc1.log 2>&1; grep -qE "install.* $1( |\$)" $ESC && echo asks || echo gives-up; }
    knows() { ku list --porcelain 2>/dev/null | awk -F'\t' -v n="$1" '$1==n{print $17}'; }
    mkapp a rc1 "user system"; mkapp a rc1b "user system"; mkapp a rc1own "user system"; mkapp b rc1n "user system"; mkapp a rc1n "user system"
    mkcat c rc1cat $u/a/rc1.git; mkcat c rc1mine $u/a/rc1own.git
    mkdir -p /etc/nova-updater; printf '# %s\n%s\n' "$u/c/rc1mine.git" "$u/c/rc1cat.git" > /etc/nova-updater/catalogs.list; rootnova
    # as the bootstrap leaves it: in root's list, never fetched
    ku sync >/dev/null 2>&1; r+=("fresh=$(asks rc1)" "listed=$(knows rc1)"); [[ -e $c/rc1cat ]] && r+=("NOT-FRESH")
    kr install rc1 >/dev/null 2>&1; [[ -f /var/lib/nova-updater/repos/rc1/.nova-installed ]] && r+=("root=installs") || r+=("root=REFUSES")
    # fetched, and the app was added to the catalog since
    ( cd /tmp/kt-cat-c-rc1cat && printf '%s\n' $u/a/rc1b.git $u/a/rc1n.git >> apps.list && git commit -qam more && git push -q $GITROOT/c/rc1cat.git HEAD )
    r+=("new-app=$(asks rc1b)")
    # a catalog only you added, and a name root's own list gives to another repository: still no password
    ku catalog add $u/c/rc1mine.git >/dev/null 2>&1; r+=("yours=$(asks rc1own)")
    echo $u/b/rc1n.git > /etc/nova-updater/apps.list; echo $u/a/rc1n.git >> $TH/.config/nova-updater/apps.list; chown $T $TH/.config/nova-updater/apps.list
    r+=("other-repo=$(asks rc1n)")
    f() { [[ "${r[*]}" == "fresh=asks listed=1 root=installs new-app=asks yours=gives-up other-repo=gives-up" ]]; }
    check RC1 "${r[*]}" f
}

t_SR1() { # a local catalog root does not own is not root's (review "2026-12-20", 1)
    local r=() rc; mkapp a sr1 system; mkcat c sr1cat $GITROOT/a/sr1.git
    kr catalog add $GITROOT/c/sr1cat.git >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 ]] && ! grep -qs sr1cat /etc/nova-updater/catalogs.list && r+=("add=refused") || r+=("add=TAKEN")
    mkdir -p /etc/nova-updater; echo $GITROOT/c/sr1cat.git > /etc/nova-updater/catalogs.list
    kr sync >/dev/null 2>&1; [[ ! -e /var/lib/nova-updater/catalogs/sr1cat ]] && r+=("listed=ignored") || r+=("listed=CLONED")
    grep -q 'ignores the catalog.*sr1cat' <<<"$(kr doctor 2>&1)" && r+=("doctor=says") || r+=("doctor=silent")
    mkdir -p $ROOTGIT; cp -r $GITROOT/c/sr1cat.git $ROOTGIT/; chown -R root $ROOTGIT; chmod -R go-w $ROOTGIT; : > /etc/nova-updater/catalogs.list
    kr catalog add $ROOTGIT/sr1cat.git >/dev/null 2>&1; [[ -d /var/lib/nova-updater/catalogs/sr1cat ]] && r+=("roots-own=ok") || r+=("roots-own=REFUSED")
    f() { [[ "${r[*]}" == "add=refused listed=ignored doctor=says roots-own=ok" ]]; }
    check SR1 "${r[*]}" f
}

t_SR2() { # root's own nova reads no lists the caller's environment names (same, 2)
    local r=() x=/tmp/kt-sr2; mkdir -p $x/nova-updater /root/.local/bin
    mkapp a sr2 user 'echo ran >> /tmp/kt-sr2.log'; echo $GITROOT/a/sr2.git > $x/nova-updater/apps.list; chown -R $T $x
    cp $K /root/.local/bin/nova; chmod 755 /root/.local/bin/nova; rootnova
    env -i HOME=/root XDG_CONFIG_HOME=$x XDG_DATA_HOME=$x/data PATH=$STUBS:/usr/sbin:/usr/bin:/bin /root/.local/bin/nova install sr2 </dev/null >/dev/null 2>&1
    [[ ! -e /tmp/kt-sr2.log ]] && r+=("nova=ignores") || r+=("nova=RAN")
    env -i HOME=$TH XDG_CONFIG_HOME=$x XDG_DATA_HOME=$x/data PATH=$STUBS:/usr/sbin:/usr/bin:/bin /usr/local/bin/nova install sr2 </dev/null >/dev/null 2>&1
    [[ ! -e /tmp/kt-sr2.log ]] && r+=("sudo-nova=ignores") || r+=("sudo-nova=RAN")
    # shellcheck disable=SC1090,SC2034
    ( export HOME=$TH XDG_CONFIG_HOME=$x XDG_DATA_HOME=$x/data; source <(sed -n '/^if \[\[ \$EUID -eq 0 \]\]; then$/,/^SYS_BIN=/p' $W/install.sh | sed -n '1,/^SYS_BIN=/p')
      [[ ${USER_CONF:-} == /root/.config/nova-updater && $USER_DATA == /root/.local/share/nova-updater ]] ) 2>/dev/null && r+=("installer=root's-home") || r+=("installer=CALLER'S")
    rm -rf /root/.local/bin/nova /root/.local/share/nova-updater
    f() { [[ "${r[*]}" == "nova=ignores sudo-nova=ignores installer=root's-home" ]]; }
    check SR2 "${r[*]}" f
}

t_SR3() { # nothing of a release that was not shown runs, its dependencies included (same, 3)
    local r=() v1 d1 o rc u=https://nova.test/a
    mkapp a sr3dep system 'echo dep >> /tmp/kt-sr3.log'; mkapp a sr3 system 'echo app >> /tmp/kt-sr3.log'
    v1="$(git -C /tmp/kt-work-a-sr3 rev-parse 'v1.0.0^{commit}')"
    mkdir -p /etc/nova-updater; printf '%s\n' $u/sr3.git $u/sr3dep.git > /etc/nova-updater/apps.list
    ( cd /tmp/kt-work-a-sr3 && echo DEPENDS=sr3dep >> nova.manifest ); release a sr3 v1.1.0
    kr install --expect "sr3:system=$v1" sr3 >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && ! -e /tmp/kt-sr3.log ]] && r+=("new-dependency=not-run") || r+=("new-dependency=RAN")
    # the dependency's own commit is part of what is shown
    o="$(ku info --porcelain sr3 2>/dev/null)"; d1="$(git -C /tmp/kt-work-a-sr3dep rev-parse 'v1.0.0^{commit}')"
    grep -qx "depends_target_system=sr3dep=$d1" <<<"$o" && r+=("dependency=named") || r+=("dependency=not-named")
    release a sr3dep v1.1.0
    kr install --expect "sr3:system=$(sed -n 's/^target_system=//p' <<<"$o")" --expect "sr3dep:system=$d1" sr3 >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && ! -e /tmp/kt-sr3.log ]] && r+=("changed-dependency=not-run") || r+=("changed-dependency=RAN")
    f() { [[ "${r[*]}" == "new-dependency=not-run dependency=named changed-dependency=not-run" ]]; }
    check SR3 "${r[*]}" f
}

t_SR4() { # a refused release is not left checked out, and group-writable is not root-only (same, 4)
    local r=() rc c=/var/lib/nova-updater/repos/nova-updater s=$ROOTGIT/nova-updater.git w=/tmp/kt-sr4
    rm -rf $w; cp -r $W $w; mkdir -p $ROOTGIT /etc/nova-updater
    ( cd $w && git init -q && git add -A && git commit -qm base && echo x > MAINFILE && git add -A && git commit -qm main && echo y > TAGFILE && git add -A && git commit -qm t &&
      git -c gpg.format=ssh -c user.signingkey=$KEYB tag -s v9.0.0 -m v9.0.0 && git reset -q --hard HEAD~1 && git clone -q --bare . $s )
    chown -R root $ROOTGIT; chmod -R go-w $ROOTGIT
    echo $s > /etc/nova-updater/self-url; echo "t namespaces=\"git\" $(cut -d' ' -f1,2 $KEYA.pub)" > /etc/nova-updater/self-signers; chmod -R go-w /etc/nova-updater
    env -i HOME=/root PATH=$STUBS:/usr/sbin:/usr/bin:/bin bash $w/install.sh install --with-system=manual >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && ! -e $c/TAGFILE && ! -e $c/install.sh ]] && r+=("root=nothing-left") || r+=("root=LEFT(rc$rc)")
    # get-nova.sh, for the canonical repository with this fixture behind it
    sed -e "s|^CANONICAL_REPO=.*|CANONICAL_REPO=$s|" $W/get-nova.sh > /tmp/kt-sr4-get.sh; chmod 644 /tmp/kt-sr4-get.sh; chmod 777 /tmp
    runuser -u $T -- env -i HOME=$TH PATH=$STUBS:/usr/bin:/bin bash /tmp/kt-sr4-get.sh --minimal </dev/null >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && ! -e $(urepo nova-updater)/TAGFILE ]] && r+=("get-nova=nothing-left") || r+=("get-nova=LEFT(rc$rc)")
    rm -rf $c; mkdir -p $c; touch $c/x; chmod 775 $c/x
    # shellcheck disable=SC1090,SC2034
    ( ROOT_CLONE=$c SRC=$c; source <(sed -n '/^root_owned_chain() {/,/^}/p; /^running_from_root_clone() {/,/^}/p' $W/install.sh); running_from_root_clone ) && r+=("group-writable=TRUSTED") || r+=("group-writable=refused")
    f() { [[ "${r[*]}" == "root=nothing-left get-nova=nothing-left group-writable=refused" ]]; }
    check SR4 "${r[*]}" f
}

t_SR5() { # the same review's smaller faults: catalogs twice, control characters, the admin group, one version twice
    local r=() o w=/tmp/kt-sr5
    mkapp a sr5 user; mkcat c sr5cat "$GITROOT/a/sr5.git ref=v1.0.0"$'\e'"[31mX"
    ku catalog add $GITROOT/c/sr5cat.git >/dev/null 2>&1; mkdir -p /etc/nova-updater; echo $GITROOT/c/sr5cat > /etc/nova-updater/catalogs.list
    [[ "$(ku catalog list --porcelain 2>/dev/null | grep -c .)" == 1 ]] && r+=("catalog=once") || r+=("catalog=twice")
    { ku info sr5; ku info --porcelain sr5; ku install --dry-run sr5; ku list; } 2>/dev/null | LC_ALL=C grep -q $'\e\\[31m' && r+=("control=PRINTED") || r+=("control=gone")
    cp /etc/group /tmp/kt-group; printf 'root:x:0:\nwheel:x:10:\nsudo:x:27:%s\n' $T > /etc/group
    # shellcheck disable=SC1090
    o="$( source <(sed -n '/^admin_group() {/,/^}/p' $W/install.sh); admin_group )"; cat /tmp/kt-group > /etc/group; r+=("admins=$o")
    mkdir -p $w; ( cd $w && git init -q && mkdir .github && echo "t namespaces=\"git\" $(cut -d' ' -f1,2 $KEYA.pub)" > .github/allowed_signers &&
      printf 'NAME=x\nVERSION=1.2.0\n' > nova.manifest && git add -A && git commit -qm x && git tag -a 1.2 -m 1.2 &&
      git config gpg.format ssh && git config user.signingkey $KEYA && bash $W/bin/nova-release tag ) >/dev/null 2>&1 && r+=("same-version=TAGGED") || r+=("same-version=refused")
    f() { [[ "${r[*]}" == "catalog=once control=gone admins=sudo same-version=refused" ]]; }
    check SR5 "${r[*]}" f
}


t_KA1() { # what Nova Apps shows: titles, add-ons with their app, and what was done (redesign)
    local r=() o f=$TH/.local/share/nova-updater/activity
    mkapp a ka1 user; mkapp a ka1mod user; mkapp a ka1bad user
    ( cd /tmp/kt-work-a-ka1 && echo 'TITLE=Nova Ka' >> nova.manifest ); release a ka1 v1.0.1
    ( cd /tmp/kt-work-a-ka1mod && sed -i 's/^COMPONENTS=.*/COMPONENTS=module/' nova.manifest && echo 'DEPENDS=ka1 podman' >> nova.manifest ); release a ka1mod v1.0.1
    for o in ka1 ka1mod ka1bad; do ku add $GITROOT/a/$o.git >/dev/null 2>&1; done
    o="$(ku list --porcelain 2>/dev/null)"
    [[ "$(awk -F'\t' '$1=="ka1"{print $18 "|" $19}' <<<"$o")" == "Nova Ka|" && "$(awk -F'\t' '$1=="ka1mod"{print $18 "|" $19}' <<<"$o")" == "|ka1" ]] &&
        r+=("title,host") || r+=("NO-title")
    ku install ka1 ka1bad >/dev/null 2>&1; release a ka1 v1.1.0
    ( cd /tmp/kt-work-a-ka1bad && echo 'exit 1' >> install.sh ); release a ka1bad v1.1.0
    KENV=NOVA_UNATTENDED=1 ku update >/dev/null 2>&1; ku update >/dev/null 2>&1; ku uninstall ka1 >/dev/null 2>&1; ku uninstall --dry-run ka1bad >/dev/null 2>&1
    o="$(cut -f2-6 "$f" 2>/dev/null | tr '\t\n' ' ,')"
    [[ $o == "install ka1 ok 1.0.1 you,install ka1bad ok 1.0.0 you,update ka1 ok 1.1.0 timer,update ka1bad failed 1.0.0 timer,update ka1bad failed 1.0.0 you,uninstall ka1 ok 1.1.0 you," ]] &&
        r+=("activity") || r+=("activity=$o")
    grep -q 'update step failed' <<<"$(awk -F'\t' '$4=="failed"{print $7}' "$f")" && r+=("reason") || r+=("no-reason")
    f() { [[ "${r[*]}" == "title,host activity reason" ]]; }
    check KA1 "${r[*]}" f
}

t_OU1() { # no source answers for days: that is said, and no password is asked for it (kill switch session, 2027-01-01)
    local r=() rc n o f=$TH/.local/share/nova-updater/unreached nl=/tmp/kt-notify.log
    printf '#!/bin/sh\necho "$*" >> %s\n' "$nl" > $STUBS/notify-send; chmod +x $STUBS/notify-send; : > $nl; chmod 666 $nl
    tick() { KENV="NOVA_UNATTENDED=1" ku update --all --quiet --notify > /tmp/kt-ou1.log 2>&1; rc=$?; }
    ago() { sed -i -E "s/^[0-9]+/$(( $(date +%s) - $1 * 86400 ))/" $f; }     # the first run was $1 days ago
    mkapp a ou1a user; mkapp a ou1b user; ulist $GITROOT/a/ou1a.git $GITROOT/a/ou1b.git
    ku install ou1a ou1b >/dev/null 2>&1
    # one of two out of reach is no outage
    mv $GITROOT/a/ou1a.git /tmp/kt-ou1a; tick; [[ $rc -eq 0 && ! -e $f ]] && r+=("partial=fine") || r+=("partial=rc$rc")
    # none answers: routine at first, also often, and also for long when only tried once or twice
    mv $GITROOT/a/ou1b.git /tmp/kt-ou1b; tick; ago 9 2>/dev/null; tick; r+=("seldom-tried=$rc")
    tick; ago 1 2>/dev/null; tick; tick; r+=("a-day=$rc" "told=$(grep -c . $nl)")
    ago 4 2>/dev/null; tick; r+=("days=$rc" "told=$(grep -c 'No updates since' $nl)")
    grep -q 'no source of any installed app has answered since' /tmp/kt-ou1.log && r+=("journal=said") || r+=("journal=silent")
    tick; r+=("again=$rc" "told=$(grep -c . $nl)")
    o="$(ku doctor 2>&1)"; grep -q 'no source of any installed app' <<<"$o" && r+=("doctor=says") || r+=("doctor=silent")
    # what stands in the file is never code or a reason to stop
    echo 'a[$(touch /tmp/kt-ou1-ran)] 9 9' > $f; tick; [[ $rc -eq 0 && ! -e /tmp/kt-ou1-ran ]] && r+=("junk=ignored") || r+=("junk=rc$rc")
    mv /tmp/kt-ou1a $GITROOT/a/ou1a.git; tick; [[ $rc -eq 0 && ! -e $f ]] && r+=("back=forgotten") || r+=("back=rc$rc")
    rm -f $STUBS/notify-send
    # a root part: no password for a source that does not answer, and still one for an update
    mkapp a ou1s system; mkdir -p /etc/nova-updater; echo https://nova.test/a/ou1s.git > /etc/nova-updater/apps.list; rootnova
    kr install ou1s >/dev/null 2>&1; release a ou1s v1.1.0
    asks() { : > $ESC; ku update "$@" > /tmp/kt-ou1.log 2>&1; rc=$?; grep -q 'update --system' $ESC && echo asks || echo no-password; }
    r+=("behind=$(asks ou1s)")
    mv $GITROOT/a/ou1s.git /tmp/kt-ou1s; r+=("away=$(asks ou1s)"); ku update ou1s >/dev/null 2>&1; r+=("by-name=$?")
    printf '#!/bin/sh\nexit 0\n' > /usr/local/libexec/nova-system-update; chmod +x /usr/local/libexec/nova-system-update
    r+=("helper-failed=$(asks ou1s)")
    f() { [[ "${r[*]}" == "partial=fine seldom-tried=0 a-day=0 told=0 days=1 told=1 journal=said again=1 told=1 doctor=says junk=ignored back=forgotten behind=asks away=no-password by-name=1 helper-failed=no-password" ]]; }
    check OU1 "${r[*]}" f
}

t_TM1() { # a timer without a next run: not made, woken by an update, and said (nova-server session, 2027-01-01)
    local r=() o t u=$TH/.config/systemd/user d=$TH/.local/share/nova-updater src=/opt/kt-tm1-src log=/tmp/kt-tm1.log
    # the cause, seen in a VM: a remembered last run and a time counted from it
    for t in nova-updater nova-updater-root; do
        o="$(grep -E '^[A-Z][A-Za-z]+=' $W/data/systemd/$t.timer)"
        grep -q '^OnCalendar=' <<<"$o" && ! grep -qE '^(Persistent=[ty1]|OnUnit)' <<<"$o" && r+=("always-a-next") || r+=("$t=CAN-STOP")
    done
    rm -rf $src; cp -r $W $src; chmod -R a+rX $src; : > $log; chmod 666 $log
    sd() { printf '#!/bin/sh\necho "$*" >> %s\ncase "$*" in *is-enabled*) echo enabled ;; *SubState*) echo %s ;; esac\n' $log "$1" > $STUBS/systemctl; chmod 755 $STUBS/systemctl; }
    inst() { : > $log; runuser -u $T -- env -i HOME=$TH USER=$T PATH=$STUBS:/usr/bin:/bin bash $src/install.sh "$1" --cli-only </dev/null >/dev/null 2>&1; grep -q 'restart nova-updater.timer' $log && echo restarted || echo left; }
    sd waiting; inst install >/dev/null; [[ -e $u/nova-updater.timer ]] || r+=("NOT-INSTALLED")
    r+=("running=$(inst update)"); sd elapsed; r+=("standing=$(inst update)")
    dr() { ku doctor 2>&1 | grep -cE "$1"; }
    r+=("doctor-standing=$(dr 'no next run is planned')"); sd waiting; r+=("doctor-running=$(dr 'ok .*user timer is enabled')")
    # when everything was last looked at: by an update of everything that reached something
    mkapp a tm1a user; ulist $GITROOT/a/tm1a.git; ku install tm1a >/dev/null 2>&1; rm -f $d/looked
    ku update tm1a >/dev/null 2>&1; [[ -e $d/looked ]] && r+=("one=NOTED") || r+=("one=no")
    mv $GITROOT/a/tm1a.git /tmp/kt-tm1a; ku update --all >/dev/null 2>&1; [[ -e $d/looked ]] && r+=("offline=NOTED") || r+=("offline=no")
    mv /tmp/kt-tm1a $GITROOT/a/tm1a.git; ku update --all >/dev/null 2>&1; [[ $(cat $d/looked 2>/dev/null) =~ ^[0-9]+$ ]] && r+=("all=noted") || r+=("all=NO")
    r+=("today=$(dr 'last looked for updates [0-9]+ days ago')")
    echo $(( $(date +%s) - 5 * 86400 )) > $d/looked; r+=("five-days=$(dr 'last looked for updates 5 days ago')")
    echo 'a[$(touch /tmp/kt-tm1-ran)]' > $d/looked; ku doctor >/dev/null 2>&1; [[ -e /tmp/kt-tm1-ran ]] && r+=("junk=RAN") || r+=("junk=ignored")
    stub_systemctl 0; rm -rf $src
    f() { [[ "${r[*]}" == "always-a-next always-a-next running=left standing=restarted doctor-standing=1 doctor-running=1 one=no offline=no all=noted today=0 five-days=1 junk=ignored" ]]; }
    check TM1 "${r[*]}" f
}

t_KA2() { # root without a terminal and without a desktop: sudo that needs no password, else a word about it
    local r=() o; mkapp a ka2 system; mkdir -p /etc/nova-updater; echo https://nova.test/a/ka2.git > /etc/nova-updater/apps.list; rootnova
    cp $STUBS/sudo /tmp/kt-sudo; printf '#!/bin/sh\n[ "$1" = -n ] || exit 1; shift; [ "$1" = true ] && exit 0; echo "sudo $*" >> %s\n' "$ESC" > $STUBS/sudo
    : > $ESC; ku install ka2 >/dev/null 2>&1; grep -q '^sudo .*install --system ka2' $ESC && r+=("sudo-n=used") || r+=("sudo-n=not-used")
    KENV=WAYLAND_DISPLAY=wayland-0; : > $ESC; ku install ka2 >/dev/null 2>&1; grep -q '^sudo ' $ESC && r+=("desktop=sudo") || r+=("desktop=dialog"); KENV=
    printf '#!/bin/sh\nexit 1\n' > $STUBS/sudo; o="$(ku install ka2 2>&1)"; grep -q 'ssh -t' <<<"$o" && r+=("nobody-to-ask=said") || r+=("nobody-to-ask=silent")
    cp /tmp/kt-sudo $STUBS/sudo
    f() { [[ "${r[*]}" == "sudo-n=used desktop=dialog nobody-to-ask=said" ]]; }
    check KA2 "${r[*]}" f
}

# ---- hardening after the scans of 2027-01-02: moves, pins, what was shown ----
t_G01() { # an app that goes on under another name keeps its own key
    local r=() u=https://nova.test
    chmod 777 /tmp; : > /tmp/kt-mv-user.log; chmod 666 /tmp/kt-mv-user.log
    mvrepo old gva 1.0.0 $KEYA sha1; mvrepo x gvb 1.0.0 $KEYB sha1
    mvcat c gcat $KEYA "" $u/old/gva.git $u/x/gvb.git
    ku catalog add $u/c/gcat.git >/dev/null 2>&1; ku install gva gvb >/dev/null 2>&1; ku uninstall gvb >/dev/null 2>&1
    [[ -f "$(urepo gva)/.nova-installed" && ! -e "$(urepo gvb)/.nova-installed" ]] && r+=("ready") || r+=("NOT-ready")
    rm -rf $GITROOT/x/gvb.git; mvrepo x gvb 2.0.0 $KEYB
    mvcat c gcat $KEYA "" "$u/x/gvb.git was=$u/old/gva.git"
    ku update >/dev/null 2>&1; ku update >/dev/null 2>&1
    grep -q 'gvb 2.0.0' /tmp/kt-mv-user.log && r+=("other-key=RAN") || r+=("other-key=refused")
    # the same with the right key goes through, whatever was left from an earlier app of that name
    rm -rf $GITROOT/x/gvb.git; mvrepo x gvb 2.1.0 $KEYA
    ku update >/dev/null 2>&1; grep -q 'gvb 2.1.0 update' /tmp/kt-mv-user.log && r+=("own-key=goes") || r+=("own-key=NO")
    f() { [[ "${r[*]}" == "ready other-key=refused own-key=goes" ]]; }
    check G01 "${r[*]}" f
}

t_G02() { # a catalog that moves does not take the place of another one
    local r=() u=https://nova.test c=$TH/.config/nova-updater/signers/catalogs d=$TH/.local/share/nova-updater/catalogs
    mkapp a g2 user; mvcat c gmain $KEYA "" $u/a/g2.git; mvcat c gother $KEYB "" $u/a/g2.git
    ku catalog add $u/c/gmain.git >/dev/null 2>&1; ku catalog add $u/c/gother.git >/dev/null 2>&1
    mvcat e gmain $KEYB "" $u/e/evil.git; mvcat c gother $KEYB "MOVED_TO=$u/e/gmain.git" $u/a/g2.git
    ku sync >/dev/null 2>&1
    grep -qF "$(cut -d' ' -f2 $KEYA.pub)" $c/gmain && r+=("key=kept") || r+=("key=REPLACED")
    [[ "$(git -C $d/gmain config remote.origin.url)" == "$u/c/gmain.git" && -d $d/gother ]] && r+=("catalog=kept") || r+=("catalog=REPLACED")
    f() { [[ "${r[*]}" == "key=kept catalog=kept" ]]; }
    check G02 "${r[*]}" f
}

t_G03() { # --expect holds for an app whose manifest name is not its repository's, also when that name changes
    local r=() v1 rc L=/tmp/kt-g3.log
    mkapp a g3 system 'echo ran >> /tmp/kt-g3.log'
    ( cd /tmp/kt-work-a-g3 && sed -i 's/^NAME=.*/NAME=gthree/' nova.manifest && git commit -qam n ); release a g3 v1.1.0
    v1="$(git -C /tmp/kt-work-a-g3 rev-parse 'v1.1.0^{commit}')"
    mkdir -p /etc/nova-updater; echo https://nova.test/a/g3.git > /etc/nova-updater/apps.list; rootnova
    ku list >/dev/null 2>&1; : > $ESC; ku install gthree --system --expect "gthree:system=$v1" >/dev/null 2>&1
    grep -q -- "--expect g3:system=$v1" $ESC && r+=("to-root=by-repository") || r+=("to-root=by-name")
    ( cd /tmp/kt-work-a-g3 && sed -i 's/^NAME=.*/NAME=gother/' nova.manifest && git commit -qam n ); release a g3 v1.2.0
    kr install --expect "gthree:system=$v1" g3 >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && ! -e $L ]] && r+=("renamed=refused") || r+=("renamed=RAN")
    rm -f $L; kr install --expect "g3:system=$v1" g3 >/dev/null 2>&1; rc=$?
    [[ $rc -ne 0 && ! -e $L ]] && r+=("by-repository=refused") || r+=("by-repository=RAN")
    f() { [[ "${r[*]}" == "to-root=by-repository renamed=refused by-repository=refused" ]]; }
    check G03 "${r[*]}" f
}

t_G04() { # everything that comes along as root is named, with its commit
    local r=() o u=https://nova.test/a x
    mkapp a g4c system; mkapp a g4b system; mkapp a g4 "user system"
    ( cd /tmp/kt-work-a-g4b && echo DEPENDS=g4c >> nova.manifest && git commit -qam d ); release a g4b v1.1.0
    ( cd /tmp/kt-work-a-g4 && echo DEPENDS=g4b >> nova.manifest && git commit -qam d ); release a g4 v2.0.0
    mkdir -p /etc/nova-updater; printf '%s\n' $u/g4.git $u/g4b.git $u/g4c.git > /etc/nova-updater/apps.list
    o="$(ku info --porcelain g4 2>/dev/null)"
    x="$(sed -n 's/^depends_installs_system=//p' <<<"$o" | tr ' ' '\n' | sort | xargs)"
    [[ $x == "g4b g4c" ]] && r+=("chain=named") || r+=("chain=$x")
    x="$(sed -n 's/^depends_target_system=//p' <<<"$o" | tr ' ' '\n' | grep -c =)"; [[ $x == 2 ]] && r+=("commits=2") || r+=("commits=$x")
    # your part held at an older release that needed nothing: root's goes to the newest
    mkcat c g4cat "$u/g4.git ref=v1.0.0" $u/g4b.git $u/g4c.git; ku catalog add $GITROOT/c/g4cat.git >/dev/null 2>&1
    o="$(ku info --porcelain g4 2>/dev/null)"
    x="$(sed -n 's/^depends_installs_system=//p' <<<"$o" | tr ' ' '\n' | sort | xargs)"
    [[ $x == "g4b g4c" ]] && r+=("roots-release=named") || r+=("roots-release=$x")
    rootnova; o="$(ku install --system g4 2>&1)"; grep -q 'also installs as root:.*g4c' <<<"$o" && r+=("prompt=named") || r+=("prompt=NOT")
    f() { [[ "${r[*]}" == "chain=named commits=2 roots-release=named prompt=named" ]]; }
    check G04 "${r[*]}" f
}

t_G06() { # a package list only ever installs
    local r=() p o
    mkdir -p /tmp/kt-g6; printf 'PACKAGES=good-pkg g++ %s\n' 'other-' > /tmp/kt-g6/nova.manifest
    o="$(bash -c 'set -uo pipefail; MANIFEST=nova.manifest; pkg_manager() { echo apt; }; pkg_installed() { return 1; }
        eval "$(sed -n "/^manifest_get()/,/^}/p; /^manifest_parse()/,/^}/p; /^manifest_load()/,/^}/p; /^split_words()/,/^}/p; /^dep_packages()/,/^}/p" '$K')"; declare -A MF=(); WORDS=(); dep_packages /tmp/kt-g6 x' 2>&1)"
    [[ $o != *other-* ]] && r+=("minus=refused") || r+=("minus=TAKEN[$o]")
    printf 'PACKAGES=good-pkg g++\n' > /tmp/kt-g6/nova.manifest
    o="$(bash -c 'set -uo pipefail; MANIFEST=nova.manifest; pkg_manager() { echo apt; }; pkg_installed() { return 1; }
        eval "$(sed -n "/^manifest_get()/,/^}/p; /^manifest_parse()/,/^}/p; /^manifest_load()/,/^}/p; /^split_words()/,/^}/p; /^dep_packages()/,/^}/p" '$K')"; declare -A MF=(); WORDS=(); dep_packages /tmp/kt-g6 x' 2>&1)"
    [[ $o == "good-pkg g++" ]] && r+=("names=taken") || r+=("names=[$o]")
    f() { [[ "${r[*]}" == "minus=refused names=taken" ]]; }
    check G06 "${r[*]}" f
}

t_G07() { # an address somebody listed and did not install yet is the one that gets installed
    local r=() u=https://nova.test
    mvrepo old g7 1.0.0 $KEYA sha1; mvrepo new g7 2.0.0 $KEYB sha1; : > /tmp/kt-mv-user.log; chmod 666 /tmp/kt-mv-user.log
    ulist $u/old/g7.git; mvcat c g7cat $KEYB "" "$u/new/g7.git was=$u/old/g7.git"
    ku catalog add $u/c/g7cat.git >/dev/null 2>&1
    [[ "$(ku list --porcelain 2>/dev/null | awk -F'\t' '$1=="g7"{print $6}')" == "$u/old/g7.git" ]] && r+=("list=yours") || r+=("list=CHANGED")
    ku install g7 >/dev/null 2>&1; [[ "$(git -C "$(urepo g7)" config remote.origin.url)" == "$u/old/g7.git" ]] && r+=("install=yours") || r+=("install=CHANGED")
    f() { [[ "${r[*]}" == "list=yours install=yours" ]]; }
    check G07 "${r[*]}" f
}

t_G08() { # root's lock is root's
    local r=() L=/var/lib/nova-updater/lock
    mkapp a g8 system; mkdir -p /etc/nova-updater /var/lib/nova-updater; echo https://nova.test/a/g8.git > /etc/nova-updater/apps.list
    : > $L; chmod 644 $L; kr install g8 >/dev/null 2>&1
    runuser -u $T -- bash -c "exec 8<$L && flock -n 8" 2>/dev/null && r+=("user=CAN-LOCK") || r+=("user=cannot-lock")
    grep -qi 'remove .*lock' <<<"$(ku doctor 2>&1)" && r+=("doctor=WRONG") || r+=("doctor=ok")
    f() { [[ "${r[*]}" == "user=cannot-lock doctor=ok" ]]; }
    check G08 "${r[*]}" f
}

t_G10() { # root's own nova makes its temporary files where only root can
    local r=() d=/tmp/kt-g10 b=/tmp/kt-g10-bin
    mkapp a g10 user; mkdir -p $d $b; chown $T $d
    printf '#!/bin/sh\no=$(%s "$@"); echo "$o" >> /tmp/kt-g10.log; echo "$o"\n' "$(command -v mktemp)" > $b/mktemp; chmod 755 $b/mktemp
    env -i HOME=/root USER=root TMPDIR=$d PATH=$b:$STUBS:/usr/bin:/bin bash $K list --no-sync >/dev/null 2>&1 </dev/null
    grep -q "^$d/" /tmp/kt-g10.log && r+=("callers-folder=USED") || r+=("callers-folder=not-used")
    grep -q "^/tmp/nova-" /tmp/kt-g10.log && r+=("cache=made") || r+=("cache=NOT-made")
    f() { [[ "${r[*]}" == "callers-folder=not-used cache=made" ]]; }
    check G10 "${r[*]}" f
}

t_G11() { # one app with an incomplete manifest does not stop the listing
    local r=() o rc
    mkapp a g11a user; mkapp a g11z user
    ( cd /tmp/kt-work-a-g11a && sed -i 's/^COMPONENTS=.*/COMPONENTS=module/' nova.manifest && git commit -qam m ); release a g11a v1.1.0
    ulist $GITROOT/a/g11a.git $GITROOT/a/g11z.git
    o="$(ku list --porcelain 2>/dev/null)"; rc=$?
    [[ $rc -eq 0 && $(grep -c $'\t' <<<"$o") -eq 2 ]] && r+=("rows=2") || r+=("rows=$(grep -c $'\t' <<<"$o")(rc$rc)")
    f() { [[ "${r[*]}" == "rows=2" ]]; }
    check G11 "${r[*]}" f
}

# ---- and what breaks: cut off, a full disk, two at once ----
t_G21() { # a mode file that was cut off does not change how root's part works
    local r=() H=/usr/local/libexec/nova-system-update m=/etc/nova-updater/mode
    selffix $KEYA; cp $KEYA.pub /tmp/kt-g21; printf 'x namespaces="git" %s\n' "$(cut -d' ' -f1,2 $KEYA.pub)" > /etc/nova-updater/self-signers
    in_() { env -i HOME=/root USER=root PATH=$STUBS:/usr/sbin:/usr/bin:/bin bash $W/install.sh "$@" </dev/null >>/tmp/kt-g21.log 2>&1; }
    in_ install --with-system=manual; [[ "$(cat $m)" == manual && ! -e $H ]] && r+=("manual") || r+=("NOT-manual")
    : > $m; in_ update; [[ "$(cat $m)" == manual && ! -e $H ]] && r+=("cut=manual") || r+=("cut=$(cat $m),$([[ -e $H ]] && echo HELPER)")
    in_ install --with-system=timer; : > $m; in_ update
    [[ "$(cat $m)" == timer && -e /etc/systemd/system/nova-updater-root.timer && ! -e $H ]] && r+=("cut=timer") || r+=("cut-timer=$(cat $m)")
    f() { [[ "${r[*]}" == "manual cut=manual cut=timer" ]]; }
    check G21 "${r[*]}" f
}

# full <command>: with a disk that takes no more data (files can be made, nothing can be written)
full() { runuser -u $T -- env -i HOME=$TH USER=$T PATH=$STUBS:/usr/bin:/bin NOVA_LOCK_WAIT=3 bash -c 'trap "" XFSZ; ulimit -f 0; exec "$@"' x "$@" </dev/null; }
t_G22() { # pinning on a full disk leaves the list as it was
    local r=() l=$TH/.config/nova-updater/apps.list b rc s=$TH/.config/nova-updater/settings
    mkapp a g22 user; mkapp a g22b user; ulist "$GITROOT/a/g22.git ref=v1.0.0" $GITROOT/a/g22b.git; b="$(cat $l)"
    full bash $K unpin g22 >/dev/null 2>&1; rc=$?
    [[ "$(cat $l)" == "$b" ]] && r+=("list=kept") || r+=("list=LOST")
    (( rc )) && r+=("said") || r+=("SILENT")
    [[ -z "$(find $TH/.config/nova-updater -name 'apps.list.*')" ]] && r+=("clean") || r+=("left-over")
    f() { [[ "${r[*]}" == "list=kept said clean" ]]; }
    check G22 "${r[*]}" f
}

t_G23() { # a pin that was cut off is not "no pin"
    local r=() u=https://nova.test p=$TH/.config/nova-updater/signers c=$TH/.local/share/nova-updater/catalogs/g23cat h
    mkapp a g23 user; resign a g23 v1.0.0 $KEYA; mvcat c g23cat $KEYA "" $u/a/g23.git; ku catalog add $u/c/g23cat.git >/dev/null 2>&1
    h="$(git -C $c rev-parse HEAD)"
    : > $p/catalogs/g23cat; ( cd /tmp/kt-cat-c-g23cat && echo x > y && git add -A && git commit -qm unsigned && git push -q $GITROOT/c/g23cat.git HEAD:main )
    ku sync >/dev/null 2>&1; [[ "$(git -C $c rev-parse HEAD)" == "$h" ]] && r+=("unsigned=refused") || r+=("unsigned=FOLLOWED")
    : > $p/catalogs/g23cat; mvcat c g23cat $KEYB "A=1" $u/a/g23.git
    ku sync >/dev/null 2>&1; [[ "$(git -C $c rev-parse HEAD)" == "$h" ]] && r+=("other-key=refused") || r+=("other-key=FOLLOWED")
    grep -qF "$(cut -d' ' -f2 $KEYA.pub)" $p/catalogs/g23cat && r+=("catalog-pin=mended") || r+=("catalog-pin=NOT")
    # an app: from its installed signed release; without one, nova asks
    ku install g23 >/dev/null 2>&1; : > $p/g23; release_signed a g23 v1.1.0 $KEYB
    ku update g23 >/dev/null 2>&1; grep -qF "$(cut -d' ' -f2 $KEYA.pub)" $p/g23 && r+=("app-pin=mended") || r+=("app-pin=NOT")
    mkapp a g23n user; ku add $u/a/g23n.git >/dev/null 2>&1; ku install g23n >/dev/null 2>&1; : > $p/g23n; release a g23n v1.1.0
    ku update g23n >/dev/null 2>&1
    [[ "$(head -1 "$(urepo g23n)/.nova-installed")" == "$(git -C /tmp/kt-work-a-g23n rev-parse 'v1.0.0^{commit}')" ]] && r+=("unknown=asks") || r+=("unknown=UPDATED")
    ku trust g23n >/dev/null 2>&1; ku update g23n >/dev/null 2>&1
    [[ "$(head -1 "$(urepo g23n)/.nova-installed")" == "$(git -C /tmp/kt-work-a-g23n rev-parse 'v1.1.0^{commit}')" ]] && r+=("trust=goes-on") || r+=("trust=STUCK")
    f() { [[ "${r[*]}" == "unsigned=refused other-key=refused catalog-pin=mended app-pin=mended unknown=asks trust=goes-on" ]]; }
    check G23 "${r[*]}" f
}

t_G24() { # a state file that was cut off hides no app
    local r=() S=/var/lib/nova-updater/state x n
    mkapp a g24 system; mkapp a g24b system; mkdir -p /etc/nova-updater; printf 'https://nova.test/a/%s.git\n' g24 g24b > /etc/nova-updater/apps.list
    rootnova; kr install g24 g24b >/dev/null 2>&1; cp $S /tmp/kt-g24
    st() { ku list --porcelain --no-sync 2>/dev/null | awk -F'\t' '$4=="installed"' | grep -c .; }
    [[ $(st) == 2 ]] && r+=("whole=2") || r+=("whole=$(st)")
    for n in 1 4; do head -$n /tmp/kt-g24 > $S; x="$(st)"; [[ $x == 2 ]] && r+=("cut$n=2") || r+=("cut$n=$x"); done
    # one an older root part wrote has no such end
    printf 'nova-state 1\nprotocol\t1\nversion\t3.6.4\n' > $S; grep ^app /tmp/kt-g24 >> $S; [[ $(st) == 2 ]] && r+=("older=2") || r+=("older=$(st)")
    f() { [[ "${r[*]}" == "whole=2 cut1=2 cut4=2 older=2" ]]; }
    check G24 "${r[*]}" f
}

t_G25() { # an update that is killed is not forgotten
    local r=() m=$TH/.local/share/g25
    # v1's installer, run again to put things back, is killed together with nova
    mkapp a g25 user 'mkdir -p $NOVA_PREFIX/share/g25; echo one > $NOVA_PREFIX/share/g25/a; [[ $1 != update || ! -e /tmp/kt-g25-kill ]] || { pkill -9 -u novatest -f nova-under-test/bin/nova; exit 1; }; echo one > $NOVA_PREFIX/share/g25/b'
    ulist $GITROOT/a/g25.git; ku install g25 >/dev/null 2>&1; : > /tmp/kt-g25-kill
    ( cd /tmp/kt-work-a-g25 && sed -i 's/^mkdir.*/echo two > $NOVA_PREFIX\/share\/g25\/b; exit 1/' install.sh ); release a g25 v2.0.0
    ku update g25 >/dev/null 2>&1; rm -f /tmp/kt-g25-kill
    [[ "$(cat $m/a $m/b)" == $'one\ntwo' ]] && r+=("mixed") || r+=("NOT-mixed")
    [[ -e "$(urepo g25)/.nova-repair" ]] && r+=("put-back-killed=marked") || r+=("put-back-killed=FORGOTTEN")
    ( cd /tmp/kt-work-a-g25 && git tag -d v2.0.0 >/dev/null; git push -q origin :refs/tags/v2.0.0 ); ku update g25 >/dev/null 2>&1
    [[ "$(cat $m/a $m/b)" == $'one\none' ]] && r+=("then=repaired") || r+=("then=MIXED")
    # killed in the new release's installer, and that release is withdrawn
    ( cd /tmp/kt-work-a-g25 && sed -i 's/^echo two.*/echo two > $NOVA_PREFIX\/share\/g25\/b; pkill -9 -u novatest -f nova-under-test\/bin\/nova; exit 1/' install.sh ); release a g25 v2.1.0
    ku update g25 >/dev/null 2>&1; ( cd /tmp/kt-work-a-g25 && git push -q origin :refs/tags/v2.1.0 ); ku update g25 >/dev/null 2>&1
    [[ "$(cat $m/a $m/b)" == $'one\none' ]] && r+=("new-killed=repaired") || r+=("new-killed=MIXED")
    f() { [[ "${r[*]}" == "mixed put-back-killed=marked then=repaired new-killed=repaired" ]]; }
    check G25 "${r[*]}" f
}

t_G26() { # a root part that needs repair is said, and is no success
    local r=() o rc R=/var/lib/nova-updater/repos/g26 H=/usr/local/libexec/nova-system-update
    mkapp a g26 system; mkapp a g26u user; mkdir -p /etc/nova-updater; echo https://nova.test/a/g26.git > /etc/nova-updater/apps.list
    rootnova; printf '#!/bin/sh\nexit 1\n' > $H; chmod 755 $H; kr install g26 >/dev/null 2>&1; : > $R/.nova-repair
    ku update g26 >/dev/null 2>&1; rc=$?; (( rc )) && r+=("update=failed") || r+=("update=SUCCESS")
    ulist $GITROOT/a/g26u.git; ku install g26u >/dev/null 2>&1; : > "$(urepo g26u)/.nova-repair"; release a g26u v1.1.0
    o="$(ku list --check --porcelain 2>/dev/null | awk -F'\t' '$1=="g26u"{print $4}')"; [[ $o == partial ]] && r+=("list=partial") || r+=("list=$o")
    f() { [[ "${r[*]}" == "update=failed list=partial" ]]; }
    check G26 "${r[*]}" f
}

t_G27() { # an installed-marker that could not be written is not put in place
    local r=() d=/tmp/kt-g27 R=/var/lib/nova-updater/repos/g27
    mkdir -p $d; ( cd $d && git init -q && echo a > a && git add a && git commit -qm a ); echo old > $d/.nova-installed; chown -R $T $d; chmod 777 /tmp
    sed -n '/^self_marker()/,/^}/p; /^durable()/,/^}/p' $W/install.sh > /tmp/kt-g27.fn
    printf 'set -uo pipefail\nCLI_ONLY=0 EUID_=1 SELF_PENDING=()\n. /tmp/kt-g27.fn\nself_marker %s; exit ${#SELF_PENDING[@]}\n' $d > /tmp/kt-g27.sh
    full bash /tmp/kt-g27.sh >/dev/null 2>&1; [[ $? -eq 0 ]] && r+=("full=old-stays") || r+=("full=EMPTY")
    runuser -u $T -- bash /tmp/kt-g27.sh >/dev/null 2>&1; [[ $? -eq 1 ]] && r+=("else=written") || r+=("else=NOT")
    # and doctor sees an empty one of root's, which your side cannot list
    mkapp a g27 system; mkdir -p /etc/nova-updater; echo https://nova.test/a/g27.git > /etc/nova-updater/apps.list
    rootnova; kr install g27 >/dev/null 2>&1; : > $R/.nova-installed; kr state >/dev/null 2>&1
    grep -q 'g27.*marker' <<<"$(ku doctor 2>&1)" && r+=("doctor=says") || r+=("doctor=SILENT")
    f() { [[ "${r[*]}" == "full=old-stays else=written doctor=says" ]]; }
    check G27 "${r[*]}" f
}

t_G28() { # what is written has reached the disk before the old one is given up
    local r=() b=/tmp/kt-g28-bin src=/opt/kt-g28 L=/tmp/kt-g28.log
    mkdir -p $b; : > $L; chmod 666 $L
    printf '#!/bin/sh\nfor a; do case "$a" in -*) ;; *) [ -e "$a" ] && echo "$a" >> %s ;; esac; done\nexec %s "$@"\n' $L "$(command -v sync)" > $b/sync; chmod 755 $b/sync
    rm -rf $src; cp -r $W $src; chown -R $T $src
    runuser -u $T -- env -i HOME=$TH USER=$T NOVA_GUI=1 PATH=$b:$STUBS:/usr/bin:/bin bash $src/install.sh install </dev/null >/dev/null 2>&1
    grep -q 'bin/nova.nova-new$' $L && grep -q 'nova_apps.nova-new/ui/main.py$' $L && r+=("nova=flushed") || r+=("nova=NOT")
    mkapp a g28 user; resign a g28 v1.0.0 $KEYA; ulist $GITROOT/a/g28.git
    runuser -u $T -- env -i HOME=$TH USER=$T PATH=$b:$STUBS:/usr/bin:/bin bash $K install g28 </dev/null >/dev/null 2>&1
    grep -q 'signers/g28' $L && r+=("pin=flushed") || r+=("pin=NOT"); grep -q 'g28/.nova-installed' $L && r+=("marker=flushed") || r+=("marker=NOT")
    f() { [[ "${r[*]}" == "nova=flushed pin=flushed marker=flushed" ]]; }
    check G28 "${r[*]}" f; rm -rf $src
}

t_G29() { # a catalog root registered too is not silently back after it was removed
    local r=() o u; mkapp a g29 user; mkcat c g29cat $GITROOT/a/g29.git; u="$GITROOT/c/g29cat.git"
    mkdir -p /etc/nova-updater; echo "$u" > /etc/nova-updater/catalogs.list; ku catalog add "$u" >/dev/null 2>&1
    grep -q g29cat $TH/.config/nova-updater/catalogs.list 2>/dev/null || { mkdir -p $TH/.config/nova-updater; echo "$u" > $TH/.config/nova-updater/catalogs.list; chown -R $T $TH/.config; }
    mkcat c g29two $GITROOT/a/g29.git; echo $GITROOT/c/g29two.git >> $TH/.config/nova-updater/catalogs.list
    [[ "$(ku catalog list --porcelain | grep g29cat | cut -f5)" == "user system" ]] && r+=("list=both") || r+=("list=not-said")
    o="$(ku catalog remove "$u" 2>&1)"; grep -q -- '--system' <<<"$o" && r+=("remove=says") || r+=("remove=SILENT")
    [[ "$(ku catalog list --porcelain | grep g29cat | cut -f5)" == system ]] && r+=("then=system") || r+=("then=not-said")
    f() { [[ "${r[*]}" == "list=both remove=says then=system" ]]; }
    check G29 "${r[*]}" f
}

t_G30() { # two at once
    local r=() o a b L=$TH/.local/share/nova-updater/lock bad=0
    mkapp a g30 user; mkcat c g30cat $GITROOT/a/g30.git
    for _ in 1 2 3 4 5 6; do
        rm -rf $TH/.local/share/nova-updater; mkdir -p $TH/.config/nova-updater; echo $GITROOT/c/g30cat.git > $TH/.config/nova-updater/catalogs.list; chown -R $T $TH/.config
        ku sync >/dev/null 2>&1 & a=$!; ku sync >/dev/null 2>&1 & b=$!
        wait $a || bad=1; wait $b || bad=1
    done
    (( bad )) && r+=("first-sync=COLLIDED") || r+=("first-sync=both")
    # a listing holds the lock shared: nothing is stale, and nobody is told to delete it
    printf '%s pid=999999 started=x\n' "$(hostname 2>/dev/null || echo unknown)" > $L; chown $T $L
    ( exec 8<$L; flock -s 8; sleep 15 ) & a=$!; sleep 0.5
    o="$(ku doctor 2>&1)"; grep -qi 'remove .*lock' <<<"$o" && r+=("shared=STALE") || r+=("shared=in-use")
    kill $a 2>/dev/null; pkill -P $a 2>/dev/null; wait $a 2>/dev/null
    f() { [[ "${r[*]}" == "first-sync=both shared=in-use" ]]; }
    check G30 "${r[*]}" f
}

t_G31() { # a pin of root's part is shown where the app is
    local r=() o; mkapp a g31 system; mkapp a g31b "user system"; mkdir -p /etc/nova-updater
    printf 'https://nova.test/a/%s.git ref=v1.0.0\n' g31 g31b > /etc/nova-updater/apps.list; rootnova; kr install g31 g31b >/dev/null 2>&1
    ulist https://nova.test/a/g31b.git; ku install --user g31b >/dev/null 2>&1
    ku info --porcelain g31 2>/dev/null | grep -qx 'pinned_system=v1.0.0' && r+=("info=says") || r+=("info=not-said")
    ku info --porcelain g31b 2>/dev/null | grep -qx 'pinned_system=v1.0.0' && r+=("both=says") || r+=("both=not-said")
    # one that only root has, and a catalog lists: the listing says so as well
    mkcat c g31cat https://nova.test/a/g31.git; ku catalog add $GITROOT/c/g31cat.git >/dev/null 2>&1
    [[ "$(ku list --porcelain 2>/dev/null | awk -F'\t' '$1=="g31"{print $14}')" == v1.0.0 ]] && r+=("list=says") || r+=("list=not-said")
    f() { [[ "${r[*]}" == "info=says both=says list=says" ]]; }
    check G31 "${r[*]}" f
}

t_G32() { # a background run that failed for root's part, or reached nothing for days, is in Activity
    local r=() A=$TH/.local/share/nova-updater/activity n
    mkapp a g32 "user system"; mkdir -p /etc/nova-updater; echo https://nova.test/a/g32.git > /etc/nova-updater/apps.list; echo manual > /etc/nova-updater/mode
    ulist https://nova.test/a/g32.git; rootnova; kr install g32 >/dev/null 2>&1; ku install --user g32 >/dev/null 2>&1; release a g32 v1.1.0
    KENV=NOVA_UNATTENDED=1; ku update --all >/dev/null 2>&1; ku update --all >/dev/null 2>&1
    n="$(awk -F'\t' '$2=="update" && $3=="g32" && $4=="failed"' $A 2>/dev/null | grep -c .)"; [[ $n == 1 ]] && r+=("waiting=once") || r+=("waiting=$n")
    mv $GITROOT/a/g32.git /tmp/kt-g32-away; printf '%s 9 0\n' "$(( $(date +%s) - 5*86400 ))" > $TH/.local/share/nova-updater/unreached; chown $T $TH/.local/share/nova-updater/unreached
    ku update --all >/dev/null 2>&1; ku update --all >/dev/null 2>&1; KENV=
    n="$(awk -F'\t' '$2=="update" && $4=="failed" && $7 ~ /source/' $A 2>/dev/null | grep -c .)"; [[ $n == 1 ]] && r+=("outage=once") || r+=("outage=$n")
    f() { [[ "${r[*]}" == "waiting=once outage=once" ]]; }
    check G32 "${r[*]}" f
}

t_G33() { # a git lock that a killed run left does not stop updates for good
    local r=() l d rc n=1 c
    mkapp a g33 user; mkcat c g33cat $GITROOT/a/g33.git; ku catalog add $GITROOT/c/g33cat.git >/dev/null 2>&1; ku install g33 >/dev/null 2>&1; d="$(urepo g33)/.git"
    for l in index shallow packed-refs HEAD config refs/tags/v1.@.0; do
        l="${l/@/$n}"; n=$((n+1)); release a g33 v1.$((n-1)).0
        mkdir -p "$(dirname "$d/$l")"; : > "$d/$l.lock"; chown -R $T "$d"; touch -d '-1 hour' "$d/$l.lock"
        ku update --all >/dev/null 2>&1; rc=$?
        [[ "$(head -1 "${d%/.git}/.nova-installed")" == "$(git -C /tmp/kt-work-a-g33 rev-parse "v1.$((n-1)).0^{commit}")" ]] || r+=("$l=STUCK(rc$rc)")
        rm -f "$d/$l.lock"; ku update --all >/dev/null 2>&1
    done
    (( ${#r[@]} )) || r+=("locks=cleared")
    c=$TH/.local/share/nova-updater/catalogs/g33cat; : > $c/.git/index.lock; chown $T $c/.git/index.lock; touch -d '-1 hour' $c/.git/index.lock
    mkapp a g33new user; ( cd /tmp/kt-cat-c-g33cat && echo $GITROOT/a/g33new.git >> apps.list && git commit -qam more && git push -q $GITROOT/c/g33cat.git HEAD:main )
    ku sync >/dev/null 2>&1; grep -q g33new $c/apps.list && r+=("catalog=cleared") || r+=("catalog=STUCK")
    # one that is in use now is somebody's
    : > $d/index.lock; chown $T $d/index.lock; release a g33 v1.9.0; ku update --all >/dev/null 2>&1; [[ -e $d/index.lock ]] && r+=("in-use=left") || r+=("in-use=REMOVED")
    # and the app can still be removed
    touch -d '-1 hour' $d/index.lock; git -C "${d%/.git}" -c safe.directory='*' rev-parse HEAD > /dev/null; ku uninstall g33 >/dev/null 2>&1; [[ ! -e $d ]] && r+=("uninstall=ok") || r+=("uninstall=STUCK")
    f() { [[ "${r[*]}" == "locks=cleared catalog=cleared in-use=left uninstall=ok" ]]; }
    check G33 "${r[*]}" f
}

t_G34() { # a pin that cannot be written is not a pin: nothing goes on as if it were
    local r=() u=https://nova.test p=$TH/.config/nova-updater/signers c=$TH/.local/share/nova-updater/catalogs/g34cat h o
    at() { [[ "$(head -1 "$(urepo $1)/.nova-installed" 2>/dev/null)" == "$(git -C /tmp/kt-work-a-$1 rev-parse "$2^{commit}")" ]]; }
    mkapp a g34 user; resign a g34 v1.0.0 $KEYA; mkapp a g34b user; resign a g34b v1.0.0 $KEYA
    mvcat c g34cat $KEYA "" $u/a/g34.git $u/a/g34b.git; ku catalog add $u/c/g34cat.git >/dev/null 2>&1; ku install g34 >/dev/null 2>&1
    [[ -s $p/g34 && -s $p/catalogs/g34cat ]] || r+=(SETUP)
    : > $p/g34; : > $p/catalogs/g34cat; chown root: $p $p/catalogs; chmod 755 $p $p/catalogs      # nothing can be written there
    release a g34 v1.1.0; o="$(ku update g34 2>&1)"
    at g34 v1.0.0 && r+=("unsigned=refused") || r+=("unsigned=UPDATED")
    grep -q 'trusting releases' <<<"$o" && r+=("said=TRUSTING") || r+=("said=not")
    o="$(ku install g34b 2>&1)"; [[ ! -e "$(urepo g34b)/.nova-installed" ]] && r+=("first=refused") || r+=("first=INSTALLED")
    grep -q 'trusting releases' <<<"$o" && r+=("said=TRUSTING") || r+=("said=not")
    # a catalog: its lost pin, and its first signed commit
    h="$(git -C $c rev-parse HEAD)"; ( cd /tmp/kt-cat-c-g34cat && echo x > y && git add -A && git commit -qm unsigned && git push -q $GITROOT/c/g34cat.git HEAD:main )
    ku sync >/dev/null 2>&1; [[ "$(git -C $c rev-parse HEAD)" == "$h" ]] && r+=("catalog=kept") || r+=("catalog=FOLLOWED")
    rm -f $p/catalogs/g34cat $p/catalogs/g34cat.signed; mvcat c g34cat $KEYB "A=1" $u/a/g34.git
    o="$(ku sync 2>&1)"; grep -q 'trusting commits' <<<"$o" && r+=("catalog-said=TRUSTING") || r+=("catalog-said=not")
    [[ -z "$(find $p -name '*.tmp')" ]] && r+=("left=none") || r+=("left=TMP")
    # and with a disk that takes files but no data
    rm -rf /tmp/kt-g34; mkdir /tmp/kt-g34; sed -n '/^pin_signer()/,/^}/p; /^pin_catalog()/,/^}/p; /^durable()/,/^}/p' $K > /tmp/kt-g34/fn; : > /tmp/kt-g34/app; : > /tmp/kt-g34/cat; chown -R $T /tmp/kt-g34
    printf 'set -uo pipefail\nsigners_dir() { echo /tmp/kt-g34; }; warn() { :; }; info() { :; }; key_fp() { :; }\n. /tmp/kt-g34/fn\npin_signer user app "a b" c && exit 1; pin_catalog /tmp/kt-g34/cat cat "a b" && exit 1; exit 0\n' > /tmp/kt-g34/t.sh
    full bash /tmp/kt-g34/t.sh >/dev/null 2>&1 && [[ -z "$(find /tmp/kt-g34 -name '*.tmp')" ]] && r+=("full=says") || r+=("full=SILENT")
    # a damaged pin can be forgotten
    chown -R $T: $p; echo garbage > $p/g34; ku trust g34 >/dev/null 2>&1; [[ ! -e $p/g34 ]] && r+=("damaged=forgotten") || r+=("damaged=STUCK")
    echo garbage > $p/catalogs/g34cat; ku catalog trust g34cat >/dev/null 2>&1; [[ ! -e $p/catalogs/g34cat ]] && r+=("damaged-catalog=forgotten") || r+=("damaged-catalog=STUCK")
    f() { [[ "${r[*]}" == "unsigned=refused said=not first=refused said=not catalog=kept catalog-said=not left=none full=says damaged=forgotten damaged-catalog=forgotten" ]]; }
    check G34 "${r[*]}" f
}

t_G35() { # smaller things of the second look at 3.6.5
    local r=() u=https://nova.test o n b=/tmp/kt-g35-bin S=/var/lib/nova-updater/state A=$TH/.local/share/nova-updater/activity
    # the settings are never unreadable, also not between two steps
    mkdir -p $b; printf '#!/bin/sh\nstat -c %%a "$2" >> /tmp/kt-g35.modes; exec %s "$@"\n' "$(command -v mv)" > $b/mv; chmod 755 $b/mv; : > /tmp/kt-g35.modes; chmod 666 /tmp/kt-g35.modes
    runuser -u $T -- env -i HOME=$TH USER=$T PATH=$b:$STUBS:/usr/bin:/bin bash $K config auto-deps no >/dev/null 2>&1; [[ "$(sort -u /tmp/kt-g35.modes)" == 644 ]] && r+=("config=mode-first") || r+=("config=MODE-AFTER")
    # root's catalog written another way: its apps stay listed, and that is said
    mkapp a g35 user; mkcat c g35cat $GITROOT/a/g35.git; rootnova; mkdir -p /etc/nova-updater; ku catalog add $u/c/g35cat.git >/dev/null 2>&1; echo $u/c/g35cat/ >> /etc/nova-updater/catalogs.list
    o="$(ku catalog remove $u/c/g35cat.git 2>&1)"; grep -q 'its apps stay listed' <<<"$o" && r+=("remove=says") || r+=("remove=SILENT")
    # a mode file that cannot be written leaves nothing behind
    rm -rf /tmp/kt-g35-c; mkdir /tmp/kt-g35-c; chown $T /tmp/kt-g35-c
    { echo 'set -uo pipefail; SYS_CONF=/tmp/kt-g35-c mode=auto'; sed -n '/^durable()/,/^}/p' $W/install.sh; echo 'w() {'; sed -n '/mode.nova-new" && chmod/,/return 1; }/p' $W/install.sh; echo '}; w && exit 9; exit 0'; } > /tmp/kt-g35.sh
    full bash /tmp/kt-g35.sh >/dev/null 2>&1; [[ $? == 0 && -z "$(ls -A /tmp/kt-g35-c)" ]] && r+=("mode=clean") || r+=("mode=LEFT")
    # timer mode: what you started yourself and root did not do is in Activity; the timer's waiting is not
    mkapp a g35s system; mkdir -p /etc/nova-updater; echo $u/a/g35s.git >> /etc/nova-updater/apps.list; echo timer > /etc/nova-updater/mode
    kr install g35s >/dev/null 2>&1; release a g35s v1.1.0; rm -f $A
    KENV="NOVA_UNATTENDED=1" ku update g35s >/dev/null 2>&1; n="$(grep -c g35s $A 2>/dev/null)"; [[ ${n:-0} == 0 ]] && r+=("timer=quiet") || r+=("timer=$n")
    ku update g35s >/dev/null 2>&1; grep -q $'update\tg35s\tfailed' $A 2>/dev/null && r+=("you=said") || r+=("you=SILENT")
    # an app only root has follows its new address also without root's list of what it has
    MVSCOPES=system mvrepo old g35m 1.0.0 $KEYA; mvcat c g35cat $KEYA "" $u/old/g35m.git; ku catalog add $u/c/g35cat.git >/dev/null 2>&1; : > /etc/nova-updater/catalogs.list; echo $u/old/g35m.git >> /etc/nova-updater/apps.list; kr install g35m >/dev/null 2>&1
    MVSCOPES=system mvrepo new g35n 1.1.0 $KEYA; mvcat c g35cat $KEYA "" "$u/new/g35n.git was=$u/old/g35m.git"; ulist $u/old/g35m.git; ku sync >/dev/null 2>&1
    w() { ku list --porcelain --no-sync 2>/dev/null | grep -o "$u/[a-z]*/g35[mn]" | sort -u | xargs; }
    n="$(w)"; rm -f $S; o="$(w)"; [[ -e /var/lib/nova-updater/repos/g35m/.nova-installed && $n == "$u/new/g35n" && $o == "$n" ]] && r+=("no-state=same") || r+=("no-state=DIFFERS($n,$o)")
    f() { [[ "${r[*]}" == "config=mode-first remove=says mode=clean timer=quiet you=said no-state=same" ]]; }
    check G35 "${r[*]}" f
}

t_G36() { # a nova whose own clone is stuck on a git lock gets out by installing again
    local r=() w=/tmp/kt-g36 s=$ROOTGIT/nova-updater.git c=/var/lib/nova-updater/repos/nova-updater
    rm -rf $w; cp -r $W $w; mkdir -p $ROOTGIT /etc/nova-updater; chmod 777 /tmp
    ( cd $w && rm -rf .git && git init -q && git add -A && git commit -qm base && git -c gpg.format=ssh -c user.signingkey=$KEYA tag -s v8.0.0 -m v8.0.0 && git clone -q --bare . $s )
    chown -R root $ROOTGIT; chmod -R go-w $ROOTGIT; git config --system --add safe.directory '*'
    echo $s > /etc/nova-updater/self-url; echo "t namespaces=\"git\" $(cut -d' ' -f1,2 $KEYA.pub)" > /etc/nova-updater/self-signers; chmod -R go-w /etc/nova-updater
    cp $W/get-nova.sh /tmp/kt-g36-get.sh; chmod 644 /tmp/kt-g36-get.sh
    you() { runuser -u $T -- env -i HOME=$TH NOVA_REPO=$s PATH=$STUBS:/usr/bin:/bin bash /tmp/kt-g36-get.sh --minimal --cli-only </dev/null >/dev/null 2>&1; }
    root() { env -i HOME=/root PATH=$STUBS:/usr/sbin:/usr/bin:/bin bash $w/install.sh install --with-system=manual </dev/null >/dev/null 2>&1; }
    tag() { git -C "$1" describe --tags --exact-match HEAD 2>/dev/null; }
    you; root; r+=("first=$(tag "$(urepo nova-updater)"),$(tag $c)")
    ( cd $w && echo y > NEWFILE && git add -A && git commit -qm n && git -c gpg.format=ssh -c user.signingkey=$KEYA tag -s v9.0.0 -m v9.0.0 && git push -q $s HEAD:main v9.0.0 ); chown -R root $ROOTGIT; chmod -R go-w $ROOTGIT
    : > "$(urepo nova-updater)/.git/index.lock"; : > $c/.git/index.lock; touch -d '-1 hour' "$(urepo nova-updater)/.git/index.lock" $c/.git/index.lock
    you; root; r+=("again=$(tag "$(urepo nova-updater)"),$(tag $c)")
    git config --system --unset-all safe.directory
    f() { [[ "${r[*]}" == "first=v8.0.0,v8.0.0 again=v9.0.0,v9.0.0" ]]; }
    check G36 "${r[*]}" f
}


for t in F1 F2 F3 F4 F5 F6 F7 F8 F10 F11 F11b F12 F13 F14 F15 F16 F17 F18 F19 S1 S2 S5 \
         P1 P2 P3 P4 P5 P6 P7 P8 P9 P10 P11 P12 P13 P14 P15 P16 P17 P18 P19 P20 P22 P23 P25 \
         P27 P28 P29 P30 P31 P32 P33 P34 P35 P36 P37 \
         H1 H2 H3 M1 M2 M3 M6 M7 L1 Q1 Q4 H4 H4B K7 K11 V1 V2 R1 R3 V3 R2 RU BU DP \
         N01 N02 N03 N04 N05 N06 N07 N08 N09 N10 N11 N12 N13 N14 F21 F22 F25 \
         SC1 SC2 SC5 RI1 RI2 RI3 RI4 MV1 MV2 MV3 CP1 RC1 SR1 SR2 SR3 SR4 SR5 KA1 KA2 OU1 TM1 \
         G01 G02 G03 G04 G06 G07 G08 G10 G11 G21 G22 G23 G24 G25 G26 G27 G28 G29 G30 G31 G32 G33 G34 G35 G36; do run $t; done
reset
echo
if (( BUGS )); then echo "$BUGS finding(s) still reproduce"; exit 1; fi
echo "all checks pass"
