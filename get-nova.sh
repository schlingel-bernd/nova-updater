#!/usr/bin/env bash
# nova-updater bootstrap — install with one line.
#
# Recommended, and what you get with no options: the user scope plus the
# root-owned system scope, one password prompt. Apps with a root half —
# nova-killswitch — need it:
#
#   curl -fsSL https://raw.githubusercontent.com/schlingel-bernd/nova-updater/main/get-nova.sh | bash
#
# The same without any passwordless action — every system change asks for
# your password:
#
#   curl -fsSL https://raw.githubusercontent.com/schlingel-bernd/nova-updater/main/get-nova.sh | bash -s -- --with-system=manual
#   (or --with-system=timer: manual plus a root timer, for machines nobody logs in to)
#
# Minimal, 100% user-level, no root ever (complete for user-only apps):
#
#   curl -fsSL https://raw.githubusercontent.com/schlingel-bernd/nova-updater/main/get-nova.sh | bash -s -- --minimal
#
# Clones straight into nova's own repo cache (so self-update just works),
# checks out the latest release tag, and runs the normal installer.
set -euo pipefail

# Everything is inside main(), which is called on the very last line. Piping a
# script into bash executes whatever has arrived so far, so a download cut off
# part way through would otherwise run a prefix of this — a half-finished
# clone, or a checkout with no install after it. Nothing happens until the
# whole file is here.
# nova-updater's release key (docs/signing.md): every release tag is signed with it.
# The same line as .github/allowed_signers and install.sh's — tests/check-version.sh
# keeps the three equal.
NOVA_SIGNER='schlingel-bernd namespaces="git" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOgQc/J6GUopStnNbqhY0QM/k5krVteKyWj4e6qyZX+r'
NOVA_ORG="schlingel-bernd"      # where nova lives on GitHub; tools/set-org.sh changes it everywhere
CANONICAL_REPO="https://github.com/$NOVA_ORG/nova-updater.git"

# A signed tag counts only as the release its own header names (FIXPLAN-2.10
# V1): git verify-tag checks the tag object, not the name it was fetched under.
tag_names_itself() { # dir tag
    local hdr
    hdr="$(git -C "$1" cat-file tag "refs/tags/$2" 2>/dev/null | sed -n '1,/^$/p')"
    [[ "$(sed -n 's/^tag //p' <<<"$hdr")" == "$2" ]] &&
        [[ "$(sed -n 's/^type //p' <<<"$hdr")" == commit ]]
}

# Refuse a release that is not signed by that key: this script is often the
# first nova code on a machine, and the tag it checks out is what then runs.
verify_release() { # dir tag
    if [[ $REPO != "$CANONICAL_REPO" ]]; then
        echo ":: $REPO is not nova-updater's own repo — its signature is not checked"
        return 0
    fi
    # A check that cannot be made is not a check that passed: without
    # ssh-keygen this went on and installed the release unchecked.
    if ! command -v ssh-keygen >/dev/null 2>&1; then
        echo "error: ssh-keygen is not installed, so the release's signature cannot be checked — not installing." >&2
        echo "  It is part of OpenSSH's client tools: install openssh-clients (Fedora, openSUSE)," >&2
        echo "  openssh-client (Debian, Ubuntu), openssh (Arch) or openssh-keygen (Alpine), then run this again." >&2
        return 1
    fi
    if ! tag_names_itself "$1" "$2"; then
        echo "error: $2 is the tag of another release, published under a new name — refusing to install it" >&2
        return 1
    fi
    local f rc=0; f="$(mktemp)"
    printf '%s\n' "$NOVA_SIGNER" > "$f"
    git -C "$1" -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$f" verify-tag -- "$2" >/dev/null 2>&1 || rc=$?
    rm -f "$f"
    if (( rc )); then
        echo "error: $2 is not signed by nova-updater's release key — refusing to install it" >&2
        return 1
    fi
    echo ":: $2 is signed by nova-updater's release key"
}

# version tags by their numbers, oldest first (the same lines as nova's
# by_version): a sort on the names puts every v-tag after every bare one
by_version() {
    awk '{ k = $0; sub(/^v/, "", k); split(k, a, "."); printf "%d.%d.%d.%d %s\n", a[1], a[2], a[3], a[4], $0 }' |
        LC_ALL=C sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | cut -d' ' -f2
}

main() {
    local REPO DIR tag fresh=0
    REPO="${NOVA_REPO:-$CANONICAL_REPO}"
    DIR="${XDG_DATA_HOME:-$HOME/.local/share}/nova-updater/repos/nova-updater"

    command -v git >/dev/null 2>&1 || {
        # this script runs before nova is here to ask, so the hint is inline
        local how="your package manager"
        if command -v dnf >/dev/null; then how="sudo dnf install git"
        elif command -v apt-get >/dev/null; then how="sudo apt install git"
        elif command -v pacman >/dev/null; then how="sudo pacman -S git"
        elif command -v zypper >/dev/null; then how="sudo zypper install git-core"
        elif command -v apk >/dev/null; then how="doas apk add bash git coreutils util-linux findutils sed grep"
        fi
        echo "error: git is required — $how" >&2
        exit 1
    }

    if [[ -d "$DIR/.git" ]]; then
        echo ":: refreshing existing clone in $DIR"
        # A git that was killed leaves its lock file, and every later fetch or
        # checkout fails on it. Before 3.6.5 nova did not remove it, so a nova
        # stuck that way never got the release that does: this is its way out.
        find "$DIR/.git" -path "$DIR/.git/objects" -prune -o -type f -name '*.lock' -mmin +2 -exec rm -f {} + || true
        git -C "$DIR" fetch --quiet --tags origin
    else
        fresh=1
        echo ":: cloning $REPO"
        mkdir -p "$(dirname "$DIR")"
        git clone --quiet -- "$REPO" "$DIR"
    fi

    # Same release rule nova itself uses: the latest VERSION tag, HEAD if there
    # is none. Only tags shaped like v1.2.3 count — version:refname sorts
    # v2.0.0-rc1 after v2.0.0, and a stray tag like wip-test after everything.
    tag="$(git -C "$DIR" tag -l \
           | grep -E '^v?[0-9]+(\.[0-9]+){0,3}$' | by_version | tail -1 || true)"
    if [[ -n $tag ]]; then
        # checked first; a clone made for a release that fails is not kept
        verify_release "$DIR" "$tag" || { (( ! fresh )) || rm -rf "${DIR:?}"; exit 1; }
        echo ":: checking out release $tag"
        git -C "$DIR" -c advice.detachedHead=false checkout --quiet --force "$tag"
    elif [[ $REPO == "$CANONICAL_REPO" ]]; then
        # nova-updater's own repository always has signed releases: none here
        # means this is not what it claims to be, or the tags did not arrive
        echo "error: no release tag found in $REPO — there is nothing signed to install" >&2
        exit 1
    else
        git -C "$DIR" reset --hard --quiet origin/HEAD
    fi

    # The recommended install is the default here, so the one line people copy
    # stays short. install.sh itself keeps the user scope as its default: a
    # script run from a clone, or by the tests, must not ask for a password
    # unless told to. --minimal is this bootstrap's way of saying "user only".
    local args=() a want_system=1
    for a in "$@"; do
        case "$a" in
            --minimal|--user-only) want_system=0 ;;
            --with-system|--with-system=*) want_system=0; args+=("$a") ;;
            *) args+=("$a") ;;
        esac
    done
    (( want_system )) && args=(--with-system "${args[@]}")
    # Run by root itself, not through sudo or pkexec for somebody: nova for
    # root as a user. Root's helper comes with it (root needs no password, so
    # manual mode unless a mode was asked for), then the same tool in /root/.local.
    if [[ $EUID -eq 0 && -z ${SUDO_UID:-} && -z ${PKEXEC_UID:-} ]]; then
        [[ " ${args[*]} " == *" --with-system="* ]] || args=(--with-system=manual "${args[@]}")
        args+=(--for-root)
        echo ":: installing nova for root: root's helper, and nova itself in $HOME/.local"
    fi
    exec bash "$DIR/install.sh" install "${args[@]}"
}

main "$@"
