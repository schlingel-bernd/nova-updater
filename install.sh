#!/usr/bin/env bash
# installer for nova-updater itself — follows its own convention:
#   ./install.sh install|update|uninstall [--purge] [--with-system]
#
# Default install is 100% user-level (~/.local) — NO root needed:
#   nova + nova-gui   -> ~/.local/bin
#   desktop entry     -> ~/.local/share/applications
#   user timer        -> ~/.config/systemd/user   (auto-updates user apps + nova)
#
# --with-system additionally sets up the OPTIONAL system scope (root once):
#   root-owned nova   -> /usr/local/bin/nova   (root never executes a file the
#                        user can write; this copy does the system-scope work)
#   update wrapper    -> /usr/local/libexec + a polkit rule: wheel users' updates
#                        reach the system halves without a password. The USER
#                        timer drives both scopes; there is no root timer.
#   config / repos    -> /etc/nova-updater, /var/lib/nova-updater
#
# When executed as root (e.g. by nova's system update service) only the
# system-level parts are (re)installed.
set -euo pipefail

# Files are created 0644/0755 whatever umask the caller had. Ubuntu
# gives users umask 002, and Ubuntu 26.04's sudo (sudo-rs) passes it on to
# root where classic sudo forced 022: root's own clone came out group-writable,
# and the bootstrap then refused it as "not root-owned all the way up".
# The same for the user part: with umask 002 the lists came out 664, and
# `nova doctor` rightly flagged them as writable by others.
umask 022

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$SRC/install.sh"

ACTION="${1:-install}"
PURGE=0
WITH_SYSTEM=0
CLI_ONLY=0
FOR_ROOT=0
# How the system scope behaves, recorded in /etc/nova-updater/mode:
#   auto    your own timer updates the system halves too, without a password,
#           through the wrapper the polkit rule grants to active wheel sessions
#   manual  root-owned nova and lists only — no wrapper, no polkit rule. Every
#           change to the system scope asks for a password, and your timer
#           leaves system halves for your next interactive `nova update`.
#   timer   manual plus one root timer (FIXPLAN-2.10 R3, decision D9), for
#           machines where no admin is logged in: nova-updater-root.timer runs
#           `nova update --all --system --signed-only` as root. No wrapper, no
#           polkit rule: nothing a user process can trigger.
# Empty means "keep what the machine has" (auto on a fresh install).
SYSTEM_MODE=""
FROM_COPY=0
for arg in "${@:2}"; do
    case "$arg" in
        --purge)              PURGE=1 ;;
        --with-system)        WITH_SYSTEM=1 ;;
        --with-system=auto)   WITH_SYSTEM=1; SYSTEM_MODE=auto ;;
        --with-system=manual) WITH_SYSTEM=1; SYSTEM_MODE=manual ;;
        --with-system=timer)  WITH_SYSTEM=1; SYSTEM_MODE=timer ;;
        --cli-only)           CLI_ONLY=1 ;;
        # nova for root as a user (get-nova.sh run by root passes it): root's
        # helper, and the same tool anybody gets, in /root/.local
        --for-root)           FOR_ROOT=1 ;;
        # install from the repository this script lies in, and ask no network
        # (docs/install.md: "From a copy, without a network")
        --from-copy)          FROM_COPY=1 ;;
        *) echo "unknown option: $arg" >&2; exit 1 ;;
    esac
done

# the official catalog, preregistered on every install
NOVA_ORG="schlingel-bernd"      # where nova lives on GitHub; tools/set-org.sh changes it everywhere
DEFAULT_CATALOG="https://github.com/$NOVA_ORG/nova-catalog.git"
# where root's nova comes from and updates itself from (FIXPLAN-2.4 M5) —
# decided here, never read out of the checkout this script happens to run from.
# A root-owned /etc/nova-updater/self-url can name another source (a fork, or
# the test suite's fixture); nothing in the environment can.
CANONICAL_URL="https://github.com/$NOVA_ORG/nova-updater.git"
# nova-updater's release key (docs/signing.md). Same line as .github/allowed_signers
# and get-nova.sh's; tests/check-version.sh keeps them equal.
NOVA_SIGNER='schlingel-bernd namespaces="git" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOgQc/J6GUopStnNbqhY0QM/k5krVteKyWj4e6qyZX+r'

# GUI parts are skipped on headless machines (no GTK4 stack), with
# --cli-only / NOVA_GUI=0 as explicit overrides. Not based on $DISPLAY —
# ssh sessions to desktop machines have none.
want_gui() {
    (( CLI_ONLY )) && return 1
    [[ ${NOVA_GUI:-} == 0 ]] && return 1
    [[ -n ${NOVA_GUI:-} ]] && return 0
    # python3 itself, not typelib paths (Debian/Ubuntu use a multiarch dir),
    # and libadwaita >= 1.5, which nova-gui needs (PORTPLAN K1)
    command -v python3 >/dev/null 2>&1 || return 1
    python3 -c 'import sys, gi
gi.require_version("Gtk", "4.0"); gi.require_version("Adw", "1")
from gi.repository import Adw
sys.exit(0 if (Adw.get_major_version(), Adw.get_minor_version()) >= (1, 5) else 1)' 2>/dev/null
}

# As root (nova for root), the environment does not say where root's files go:
# under `sudo -E` the caller's HOME and XDG_* would name folders of the caller.
if [[ $EUID -eq 0 ]]; then
    HOME="$(getent passwd 0 2>/dev/null | cut -d: -f6)"; HOME="${HOME:-/root}"; export HOME
    unset XDG_CONFIG_HOME XDG_DATA_HOME
fi
USER_BIN="$HOME/.local/bin"
USER_APPS="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
USER_UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
USER_CONF="${XDG_CONFIG_HOME:-$HOME/.config}/nova-updater"
USER_DATA="${XDG_DATA_HOME:-$HOME/.local/share}/nova-updater"

SYS_BIN="/usr/local/bin"
SYS_UNIT_DIR="/etc/systemd/system"
SYS_CONF="/etc/nova-updater"
SYS_DATA="/var/lib/nova-updater"

say() { printf ':: %s\n' "$*"; }

# A terminal to ask in. Not stdin: `curl … | bash` makes stdin the script
# itself, and sudo asks on /dev/tty anyway.
have_tty() { [[ -t 0 ]] || { : </dev/tty; } 2>/dev/null; }

as_root() {
    if [[ $EUID -eq 0 ]]; then "$@"
    elif have_tty && command -v sudo >/dev/null 2>&1; then sudo "$@"
    elif command -v pkexec >/dev/null 2>&1; then pkexec "$@"
    else echo "error: need sudo or pkexec" >&2; exit 1
    fi
}

# -c safe.directory: the bootstrap runs this as root inside the USER's
# checkout. Under sudo git treats a directory owned by SUDO_UID as safe; under
# pkexec — the path `curl … | bash -s -- --with-system` takes on a desktop,
# since stdin is a pipe — there is no SUDO_UID, git refused the repo as
# "dubious ownership", this returned empty, and register_self printed
# "no git origin found". The root clone was never created, so the root-owned
# nova had nothing to self-update from: F4 all over again, silently, on every
# desktop bootstrap. Reading one URL out of a config file is not executing it.
origin_url() {
    git -c safe.directory="$SRC" -C "$SRC" remote get-url origin 2>/dev/null || true
}

seed_list() { # file header-comment
    [[ -f $1 ]] || printf '# %s\n' "$2" > "$1"
}

# Same exact-first-field match nova uses. `grep -qF` matches a substring, so a
# list already holding .../nova-catalog-extra counted as holding
# .../nova-catalog and the real entry was never added.
list_has() { # file url
    [[ -r $1 ]] || return 1
    local u want="${2%/}"; want="${want%.git}"
    while read -r u _; do
        [[ -z ${u:-} || $u == \#* ]] && continue
        u="${u%/}"; [[ "${u%.git}" == "$want" ]] && return 0
    done < "$1"
    return 1
}

# --- root's own source (M5) ---------------------------------------------------
# a local path root may follow: it and every parent root-owned, nobody else can write
root_owned_chain() { # path or file:// url
    local p st owner mode
    p="$(realpath -e -- "${1#file://}" 2>/dev/null)" || return 1
    while :; do
        st="$(stat -c '%u %a' -- "$p" 2>/dev/null)" || return 1
        read -r owner mode <<<"$st"
        [[ $owner == 0 ]] && (( (8#$mode & 8#022) == 0 )) || return 1
        [[ $p == / ]] && return 0
        p="$(dirname -- "$p")"
    done
}

self_url() {
    local f="$SYS_CONF/self-url" u=""
    if [[ -f $f ]] && root_owned_chain "$f"; then
        u="$(grep -Ev '^[[:space:]]*(#|$)' "$f" | head -1 || true)"; u="${u%%[[:space:]]*}"
    fi
    [[ -n $u ]] || u="$CANONICAL_URL"
    if [[ $u != https://* ]] && ! root_owned_chain "$u"; then
        echo "error: $f names '$u' — neither https:// nor a local repo root owns all the way up" >&2
        exit 1
    fi
    echo "$u"
}

# git as root against remote data, as nova does it: no credentials, https or
# local only, no hooks, every received object checked
rgit() {
    GIT_TERMINAL_PROMPT=0 GIT_ALLOW_PROTOCOL=https:file \
        git -c credential.helper= -c core.hooksPath=/dev/null -c transfer.fsckObjects=true "$@"
}

# version tags by their numbers, oldest first (the same lines as bin/nova's
# by_version): v2.0 and 3.0 are both tags a project may use, and a sort on the
# names puts every v-tag after every bare one
by_version() {
    awk '{ k = $0; sub(/^v/, "", k); split(k, a, "."); printf "%d.%d.%d.%d %s\n", a[1], a[2], a[3], a[4], $0 }' |
        LC_ALL=C sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | cut -d' ' -f2
}
latest_release() { # clone -> its newest version tag (same rule as nova), or nothing
    git -C "$1" tag -l | grep -E '^v?[0-9]+(\.[0-9]+){0,3}$' | by_version | tail -1 || true
}

ROOT_CLONE="$SYS_DATA/repos/nova-updater"

# Is this script root's own clone, which only root can write?
running_from_root_clone() {
    [[ "$(realpath "$SRC")" == "$(realpath -m "$ROOT_CLONE")" ]] && root_owned_chain "$SRC" &&
        [[ -z "$(find "$SRC" \( ! -uid 0 -o ! -type l -perm /022 \) -print -quit 2>/dev/null)" ]]
}

# The bootstrap runs THIS file as root from the user's checkout — the one
# documented exception, because no root-owned copy exists yet. It used to
# install bin/nova, the wrapper and the polkit rule from that checkout, and
# register the checkout's origin as root's self-update source: whatever
# controlled the account at that moment decided, permanently, what root runs
# and where it updates from. Now this copy only fetches nova's own source as
# root, checks out its latest release, and hands over to the install.sh in it.
root_from_own_clone() {
    local url tag fresh=0
    [[ -d $ROOT_CLONE/.git ]] || fresh=1
    mkdir -p "$SYS_DATA/repos"; chmod 755 "$SYS_DATA" "$SYS_DATA/repos"
    if [[ -d $ROOT_CLONE/.git ]]; then
        # A clone made by an earlier bootstrap under umask 002 (see the top):
        # everything in it is root's, only the mode bits are loose. Tighten
        # them; anything owned by someone else is still refused below.
        if [[ -z "$(find "$ROOT_CLONE" ! -uid 0 -print -quit 2>/dev/null)" ]] &&
           [[ -n "$(find "$ROOT_CLONE" -perm /022 -print -quit 2>/dev/null)" ]]; then
            say "tightening permissions of $ROOT_CLONE (it was made group-writable)"
            chmod -R go-w "$ROOT_CLONE"
        fi
        root_owned_chain "$ROOT_CLONE" ||
            { echo "error: $ROOT_CLONE is not root-owned all the way up — refusing to use it" >&2; exit 1; }
        url="$(git -C "$ROOT_CLONE" remote get-url origin 2>/dev/null || true)"
        # locks of a git that was killed, as in get-nova.sh
        find "$ROOT_CLONE/.git" -path "$ROOT_CLONE/.git/objects" -prune -o -type f -name '*.lock' -mmin +2 -exec rm -f {} + || true
        (( FROM_COPY )) || rgit -C "$ROOT_CLONE" fetch --quiet --tags origin
    elif (( FROM_COPY )); then
        # The release comes from a copy on this machine that only root can
        # write, and is checked against the key like one from the network;
        # updates come from nova's own address.
        root_owned_chain "$SRC" && [[ -d $SRC/.git ]] ||
            { echo "error: --from-copy needs a git clone of nova-updater that root owns all the way up; $SRC is not" >&2; exit 1; }
        url="$(self_url)"
        rm -rf "$ROOT_CLONE"
        rgit clone --quiet -- "$SRC" "$ROOT_CLONE"
        rgit -C "$ROOT_CLONE" remote set-url origin -- "$url"
    else
        url="$(self_url)"
        rm -rf "$ROOT_CLONE"
        rgit clone --quiet -- "$url" "$ROOT_CLONE"
    fi
    tag="$(latest_release "$ROOT_CLONE")"
    # Checked before it is checked out, and a clone made for a release that
    # fails is not kept: a refused tree lay in root's folder, ready to run.
    ( verify_own_release "$tag" ) || { (( ! fresh )) || rm -rf "$ROOT_CLONE"; exit 1; }
    [[ -z $tag ]] || rgit -C "$ROOT_CLONE" -c advice.detachedHead=false checkout --quiet "$tag"
    chmod -R a+rX "$ROOT_CLONE"
    say "installing the system scope from $url${tag:+ ($tag)} — not from $SRC"
    local pass=(); (( FOR_ROOT )) && pass+=(--for-root); (( CLI_ONLY )) && pass+=(--cli-only)
    (( FROM_COPY )) && pass+=(--from-copy)
    exec bash "$ROOT_CLONE/install.sh" "$ACTION" ${SYSTEM_MODE:+--with-system=$SYSTEM_MODE} ${pass[@]+"${pass[@]}"}
}

# A signed tag counts only as the release its own header names (FIXPLAN-2.10
# V1): git verify-tag checks the tag object, not the name it was fetched under.
tag_names_itself() { # dir tag
    local hdr
    hdr="$(git -C "$1" cat-file tag "refs/tags/$2" 2>/dev/null | sed -n '1,/^$/p')"
    [[ "$(sed -n 's/^tag //p' <<<"$hdr")" == "$2" ]] &&
        [[ "$(sed -n 's/^type //p' <<<"$hdr")" == commit ]]
}

write_pin() { # file      (the line on stdin): all of it, or the file as it was
    if cat > "$1.tmp" && [[ -s $1.tmp ]] && chmod 644 "$1.tmp" && durable "$1.tmp" && mv -f "$1.tmp" "$1"; then return 0; fi
    rm -f "$1.tmp"; echo "error: could not write $1 (is the disk full?)" >&2; return 1
}

# Before root runs anything from its own clone, the release must be signed by
# nova-updater's key — the one this script carries, or for a fork named in
# self-url, the keys in a root-owned /etc/nova-updater/self-signers. Then root
# pins that key for nova-updater (signers/nova-updater), so its updates are
# checked against the key that was verified here, not trusted on first use.
verify_own_release() { # tag
    local tag="$1" f="" pin="$SYS_CONF/signers/nova-updater"
    if [[ -f $SYS_CONF/self-url ]]; then
        if [[ -f $SYS_CONF/self-signers ]] && root_owned_chain "$SYS_CONF/self-signers"; then
            f="$SYS_CONF/self-signers"
        else
            say "note: self-url without a root-owned $SYS_CONF/self-signers — the release is not signature-checked"
            return 0
        fi
    fi
    # A check that cannot be made is not a check that passed (scan finding 2):
    # without ssh-keygen this went on and installed the release as root.
    if ! command -v ssh-keygen >/dev/null 2>&1; then
        echo "error: ssh-keygen is not installed, so the release's signature cannot be checked — not installing it as root." >&2
        echo "  It is part of OpenSSH's client tools: install openssh-clients (Fedora, openSUSE)," >&2
        echo "  openssh-client (Debian, Ubuntu), openssh (Arch) or openssh-keygen (Alpine), then run this again." >&2
        exit 1
    fi
    [[ -n $tag ]] || { echo "error: $ROOT_CLONE has no release tag to verify — refusing" >&2; exit 1; }
    tag_names_itself "$ROOT_CLONE" "$tag" ||
        { echo "error: $tag is the tag of another release, published under a new name — refusing to install it as root" >&2; exit 1; }
    local tmp; tmp="$(mktemp /tmp/nova-signers.XXXXXX)"
    if [[ -n $f ]]; then grep -Ev '^[[:space:]]*(#|$)' "$f" > "$tmp" || true
    else printf '%s\n' "$NOVA_SIGNER" > "$tmp"; fi
    if ! git -C "$ROOT_CLONE" -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$tmp" \
             verify-tag -- "$tag" >/dev/null 2>&1; then
        rm -f "$tmp"
        echo "error: $tag is not signed by nova-updater's release key — refusing to install it as root" >&2
        exit 1
    fi
    if [[ ! -s $pin ]]; then
        mkdir -p "$SYS_CONF/signers"; chmod 755 "$SYS_CONF/signers"
        awk '{ $1 = "nova-updater"; print }' "$tmp" | write_pin "$pin"
    fi
    rm -f "$tmp"
    say "$tag is signed by nova-updater's release key"
}

has_self_entry() { # list-file -> is any entry a repo called nova-updater?
    local u
    [[ -r $1 ]] || return 1
    while read -r u _; do
        [[ -z ${u:-} || $u == \#* ]] && continue
        u="${u%/}"; u="${u%.git}"; [[ ${u##*/} == nova-updater ]] && return 0
    done < "$1"
    return 1
}

# nova's own marker: the commit, and whether the desktop parts were installed.
# It used to be the commit alone, so a --cli-only nova lost that choice here:
# the marker nova writes after this script then came from detection, and the
# next self-update on a desktop installed Nova Apps (fixplan N14). An explicit
# choice is recorded; without one, the line that is there stays.
#
# The marker says "this release is installed", so it is written when that is
# true and not before (review F-21). It used to be written here, in the middle
# of the install: when a later step failed during a self-update, nova put its
# checkout back on the old release, the marker already named the new one, and
# the next update said "up to date" over an install that had never finished.
#   - run by nova (NOVA_SCOPE is set): nova records what it installed, after
#     this script has succeeded. Nothing is written here;
#   - run by hand or by get-nova.sh: the marker is prepared here and put in
#     place when the script ends with success (self_markers_commit).
durable() { # file...: on the disk before the rename that makes them count (as in bin/nova)
    sync -- "$@" 2>/dev/null || true
}
SELF_PENDING=()
self_marker() { # clone
    [[ -z ${NOVA_SCOPE:-} ]] || return 0
    local g=""
    if (( CLI_ONLY )) || [[ ${NOVA_GUI:-} == 0 ]]; then g=0
    elif [[ ${NOVA_GUI:-} == 1 ]]; then g=1
    # (|| true: no marker yet is the first install, not an error; pipefail is on)
    else g="$(sed -n 's/^gui=//p' "$1/.nova-installed" 2>/dev/null | head -1 || true)"; fi
    local h; h="$(git -C "$1" rev-parse HEAD)"
    [[ $g != 0 && $g != 1 ]] || h+=$'\n'"gui=$g"
    # one that could not be written (a full disk) does not replace the one that is there
    if printf '%s\n' "$h" > "$1/.nova-installed.new" && durable "$1/.nova-installed.new"; then SELF_PENDING+=("$1")
    else rm -f "$1/.nova-installed.new"; echo "error: could not write in $1 (is the disk full?)" >&2; return 1; fi
}
self_markers_commit() { # exit status of the script
    local d
    for d in ${SELF_PENDING[@]+"${SELF_PENDING[@]}"}; do
        if [[ $1 -eq 0 ]]; then mv -f "$d/.nova-installed.new" "$d/.nova-installed"
        else rm -f "$d/.nova-installed.new"; fi
    done
    # root's state file lists what is installed by its marker: write it again,
    # now that nova's own is there
    if [[ $1 -eq 0 && $EUID -eq 0 && ${#SELF_PENDING[@]} -gt 0 && -x /usr/local/libexec/nova-system ]]; then
        /usr/local/libexec/nova-system state 2>/dev/null || true
    fi
    return 0
}

# --- putting files in place (R2 of the review of 2026-12-20) -------------------
# This script used to write each file straight over the old one, and to delete
# the Nova Apps folder before copying the new one. A full disk or a kill in
# between left half a nova, and nova is what would have repaired it. Now:
#   put, put_text, put_dir  write a copy next to the target and compare it;
#   activate                moves all copies into place, one rename each, and
#                           keeps what was there;
#   installed_ok            drops what was kept, once the new files have run;
#   on_exit                 puts it all back when the script fails before that.
STAGED=(); ACTIVE=()
put() { # mode source target
    mkdir -p "$(dirname "$3")"
    rm -rf "$3.nova-new"
    install -m "$1" "$2" "$3.nova-new"
    [[ "$(sha256sum < "$2")" == "$(sha256sum < "$3.nova-new")" ]] ||
        { echo "error: the copy of $2 is not complete (is the disk full?)" >&2; return 1; }
    STAGED+=("$3")
}
put_text() { # mode target      (the contents on stdin; not from a pipe, which would be a subshell)
    mkdir -p "$(dirname "$2")"
    rm -rf "$2.nova-new"
    cat > "$2.nova-new"; chmod "$1" "$2.nova-new"
    [[ -s $2.nova-new ]] || { echo "error: could not write $2 (is the disk full?)" >&2; return 1; }
    STAGED+=("$2")
}
put_dir() { # source target
    # stopped between the two renames of an earlier run: the old one is still there
    [[ -e $2 || ! -d $2.nova-old ]] || mv -T "$2.nova-old" "$2"
    mkdir -p "$(dirname "$2")"
    rm -rf "$2.nova-new"
    cp -r "$1" "$2.nova-new"
    find "$2.nova-new" -name __pycache__ -type d -prune -exec rm -rf {} +
    STAGED+=("$2")
}
activate() {
    local t f new=()
    # After a power cut a renamed file that had not reached the disk can be
    # empty, and an empty nova runs, does nothing and reports success.
    for t in ${STAGED[@]+"${STAGED[@]}"}; do
        while IFS= read -r -d '' f; do new+=("$f"); done < <(find "$t.nova-new" -type f -print0)
    done
    (( ! ${#new[@]} )) || durable "${new[@]}"
    for t in ${STAGED[@]+"${STAGED[@]}"}; do
        rm -rf "$t.nova-old"
        if [[ -d $t.nova-new ]]; then
            [[ ! -e $t ]] || mv -T "$t" "$t.nova-old"
            ACTIVE+=("$t")
            mv -T "$t.nova-new" "$t"
        else
            # a second name for the old file, so it is never away
            [[ ! -e $t ]] || ln -PT "$t" "$t.nova-old" 2>/dev/null || cp -aT "$t" "$t.nova-old"
            ACTIVE+=("$t")
            mv -fT "$t.nova-new" "$t"
        fi
    done
    STAGED=()
}
installed_ok() {
    local t
    for t in ${ACTIVE[@]+"${ACTIVE[@]}"}; do rm -rf "$t.nova-old"; done
    ACTIVE=()
    self_markers_commit 0; SELF_PENDING=()
}
on_exit() { # exit status of the script
    local t
    for t in ${STAGED[@]+"${STAGED[@]}"}; do rm -rf "$t.nova-new"; done
    if [[ $1 -ne 0 && ${#ACTIVE[@]} -gt 0 ]]; then
        echo "error: the installation did not finish — putting the previous files back" >&2
        for t in "${ACTIVE[@]}"; do
            rm -rf "$t.nova-new"
            if [[ -e $t.nova-old ]]; then rm -rf "$t"; mv -T "$t.nova-old" "$t"; else rm -rf "$t"; fi
        done
    fi
    self_markers_commit "$1"
}
trap 'on_exit $?' EXIT
trap 'exit 130' INT TERM HUP      # stopped is not finished: on_exit must see a failure

# Is this the first installation here, or an update? A default is a starting
# point, not a setting nova enforces: a catalog somebody removed and a timer
# somebody switched off came back with every update (R3 of the same review).
seed_catalogs() { # file header-comment
    [[ ! -e $1 ]] || return 0
    printf '# %s\n%s\n' "$2" "$DEFAULT_CATALOG" > "$1.nova-new" && mv -fT "$1.nova-new" "$1"
    say "registered default catalog ($DEFAULT_CATALOG)"
}
# enable_timer was_there wanted-file systemctl-args...: switch a timer on with
# the first installation, or when an earlier one could not (no systemd session
# then: the wanted-file says so). Otherwise it stays as it is.
enable_timer() { # was_there(0|1) wanted-file unit [--user]
    local was="$1" wanted="$2" unit="$3" u=() st; [[ ${4:-} == --user ]] && u=(--user)
    systemctl ${u[@]+"${u[@]}"} daemon-reload 2>/dev/null || true
    if (( was )) && [[ ! -e $wanted ]]; then
        st="$(systemctl ${u[@]+"${u[@]}"} is-enabled "$unit" 2>/dev/null || true)"
        case "$st" in
            enabled*)
                systemctl ${u[@]+"${u[@]}"} start "$unit" 2>/dev/null || true
                # one that stands still without a next run (nova before 3.6.4)
                # counts as started, and a new unit file alone does not wake it
                if [[ "$(systemctl ${u[@]+"${u[@]}"} show "$unit" -p SubState --value 2>/dev/null || true)" == elapsed ]]; then
                    systemctl ${u[@]+"${u[@]}"} restart "$unit" 2>/dev/null || true
                fi ;;
            disabled|masked*)
                say "$unit is switched off and stays off (on again: systemctl ${u[*]:+${u[*]} }enable --now $unit)" ;;
        esac
        return 0
    fi
    if systemctl ${u[@]+"${u[@]}"} enable --now "$unit" 2>/dev/null; then rm -f "$wanted"; return 0; fi
    : > "$wanted" 2>/dev/null || true
    return 1
}

register_self() { # list-file repos-dir
    local url
    if [[ $EUID -eq 0 ]]; then
        # Root's self-update source is root's decision (M5): kept if root's
        # list already names one, otherwise the canonical URL (or self-url).
        if has_self_entry "$1"; then
            [[ -d "$2/nova-updater/.git" ]] && self_marker "$2/nova-updater"
            say "self-update source kept (root's list already names it)"
            return 0
        fi
        url="$(self_url)"
    else
        url="$(origin_url)"
        (( FROM_COPY )) && url="$CANONICAL_URL"
    fi
    if [[ -z $url ]]; then
        say "note: no git origin found — self-update not registered"
        return 0
    fi
    list_has "$1" "$url" || echo "$url" >> "$1"
    local d="$2/nova-updater"
    if [[ "$(realpath "$SRC")" != "$(realpath -m "$d")" && ! -d "$d/.git" ]]; then
        if (( FROM_COPY )); then
            git -c safe.directory='*' clone --quiet -- "$SRC" "$d"; git -C "$d" remote set-url origin -- "$url"
        elif [[ $EUID -eq 0 ]]; then rgit clone --quiet -- "$url" "$d"
        else git clone --quiet "$url" "$d"; fi
    fi
    [[ -d "$d/.git" ]] && self_marker "$d"
    say "self-update registered ($url)"
}

system_present() {
    [[ -x "$SYS_BIN/nova" || -f "$SYS_UNIT_DIR/nova-updater-system.timer" || -f "$SYS_UNIT_DIR/nova-updater-root.timer" ]]
}

# ---------------------------------------------------------------------------
# The system half, done WITHOUT running this script as root.
#
# This file lives under ~/.local/share. Running it as root is exactly what the
# split layout exists to prevent: anything running as the user could edit it
# and own root on the next update — and with a cached sudo timestamp that
# happens without even a prompt. The root-owned copy at $SYS_BIN/nova updates
# itself from the root-owned clone in /var/lib instead.
#
# Bootstrap (--with-system) is the one documented exception: there is no
# root-owned copy yet, so nothing else can create one, and it is password-gated.
# ---------------------------------------------------------------------------
system_update() {
    if [[ -x /usr/local/libexec/nova-system-update ]] && command -v pkexec >/dev/null 2>&1; then
        # the fixed-purpose wrapper — passwordless for active wheel sessions
        pkexec /usr/local/libexec/nova-system-update nova-updater && return 0
    fi
    [[ -x "$SYS_BIN/nova" ]] && as_root "$SYS_BIN/nova" update --system nova-updater && return 0
    say "could not update the root-owned copy of nova."
    say "  a copy from 1.2.1 or older cannot update itself; re-run the bootstrap once:"
    say "  curl -fsSL https://raw.githubusercontent.com/$NOVA_ORG/nova-updater/main/get-nova.sh | bash -s -- --with-system"
    return 1
}

system_uninstall() {
    if [[ -x "$SYS_BIN/nova" ]]; then
        local args=(uninstall --system)
        (( PURGE )) && args+=(--purge)
        as_root "$SYS_BIN/nova" "${args[@]}" nova-updater
        return
    fi
    # No root-owned nova left to ask, so the units and the polkit rule can only
    # be removed by this script. One-shot, explicitly requested, and the
    # recurring-update risk above does not apply.
    say "no root-owned nova found — removing the remaining system files directly"
    local root_args=(); (( PURGE )) && root_args+=(--purge)
    as_root bash "$SELF" uninstall ${root_args[@]+"${root_args[@]}"}
}

# ---------------- user phase (default, no root) -------------------------------
# The Nova catalog's commits are signed with the same key (FIXPLAN-2.10 V3):
# pin it here rather than at the first signed commit nova happens to see.
pin_default_catalog() { # signers dir
    local f; f="$1/catalogs/$(basename "${DEFAULT_CATALOG%.git}")"
    if [[ ! -s $f ]]; then
        mkdir -p "$1/catalogs"; chmod 755 "$1" "$1/catalogs"
        awk '{ $1 = "catalog-nova-catalog"; print }' <<<"$NOVA_SIGNER" | write_pin "$f"
    fi
    # The key holds from the first fetch (scan finding 5). nova enforces a
    # catalog's key once <pin>.signed is there, and wrote that file when it
    # first saw a commit signed by the key: the key was pinned here before
    # the Nova catalog had one. It has been signed since 8 December 2026, so
    # a fresh install no longer starts with a window in which an unsigned
    # catalog commit is followed. Only for the key this script pinned: a key
    # somebody else put there keeps its own state.
    if [[ ! -e $f.signed ]] && grep -qF -- "${NOVA_SIGNER##* }" "$f" 2>/dev/null; then
        : > "$f.signed"; chmod 644 "$f.signed"
    fi
}

user_install() {
    say "installing nova to $USER_BIN"
    bash -n "$SRC/bin/nova"
    put 755 "$SRC/bin/nova" "$USER_BIN/nova"
    # nova checks your apps' releases since 2.10 (FIXPLAN-2.10 V2). Its own key
    # is known, so for a checkout of nova-updater's own repository it is pinned
    # here rather than trusted on first use — as root's bootstrap does.
    local own_pin="${XDG_CONFIG_HOME:-$HOME/.config}/nova-updater/signers/nova-updater" origin
    origin="$(git -C "$SRC" remote get-url origin 2>/dev/null || true)"
    if { [[ ${origin%.git} == "${CANONICAL_URL%.git}" ]] || (( FROM_COPY )); } && [[ ! -s $own_pin ]]; then
        mkdir -p "$(dirname "$own_pin")"
        awk '{ $1 = "nova-updater"; print }' <<<"$NOVA_SIGNER" | write_pin "$own_pin"
    fi
    pin_default_catalog "${XDG_CONFIG_HOME:-$HOME/.config}/nova-updater/signers"
    # for app authors: signed releases in two commands (docs/signing.md)
    put 755 "$SRC/bin/nova-release" "$USER_BIN/nova-release"
    # bash completion is a plain file; no service, nothing to enable
    put 644 "$SRC/data/bash-completion/nova" \
        "${XDG_DATA_HOME:-$HOME/.local/share}/bash-completion/completions/nova"
    # the timer's units; it is switched on last, below
    local had_timer=0 gui=0
    [[ -e $USER_UNIT_DIR/nova-updater.timer ]] && had_timer=1
    put 644 "$SRC/data/systemd/nova-updater.service" "$USER_UNIT_DIR/nova-updater.service"
    put 644 "$SRC/data/systemd/nova-updater.timer"   "$USER_UNIT_DIR/nova-updater.timer"

    if want_gui; then
        gui=1
        say "installing nova-gui + desktop entry + icon"
        put 755 "$SRC/gui/nova-gui" "$USER_BIN/nova-gui"
        # file name must match the GTK application id for GNOME Shell association
        put_text 644 "$USER_APPS/eu.novanetwork.NovaUpdater.desktop" \
            < <(sed "s|^Exec=.*|Exec=$USER_BIN/nova-gui|" "$SRC/data/nova.desktop")
        # Nova Apps is the Python package nova_apps; nova-gui above only
        # finds and starts it. With it: the stock icon, which Preferences →
        # App Icon goes back to.
        put_dir "$SRC/src/nova_apps" "$USER_DATA/lib/nova_apps"
        python3 - "$USER_DATA/lib/nova_apps.nova-new" <<'PY'
import ast, pathlib, sys
for f in pathlib.Path(sys.argv[1]).rglob("*.py"):
    ast.parse(f.read_text(encoding="utf-8"), str(f))
PY
        put 644 "$SRC/data/icons/eu.novanetwork.NovaUpdater.svg" \
            "$USER_DATA/lib/data/eu.novanetwork.NovaUpdater.svg"
        put 644 "$SRC/data/icons/eu.novanetwork.NovaUpdater.svg" \
            "${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/scalable/apps/eu.novanetwork.NovaUpdater.svg"
    fi

    activate
    # the new nova has to run before the old one is given up
    [[ "$(bash "$USER_BIN/nova" version 2>/dev/null | head -1)" == "nova "* ]] ||
        { echo "error: the new nova does not start" >&2; return 1; }

    if (( gui )); then
        rm -f "$USER_APPS/nova-gui.desktop"   # pre-1.0 name
        # until 2.8.1 the icon kit and the stock icon lay here loose
        rm -f "$USER_DATA/lib/nova_icon.py" "$USER_DATA/lib/eu.novanetwork.NovaUpdater.svg"
        # An icon chosen in Preferences is drawn over the stock one again, so
        # an update does not undo it; the same step moves a gui.conf from
        # before 2.9.0 to settings.json.
        "$USER_BIN/nova-gui" --apply-icon 2>/dev/null || true
        command -v gtk-update-icon-cache >/dev/null 2>&1 && \
            gtk-update-icon-cache -qtf "${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor" 2>/dev/null || true
        command -v update-desktop-database >/dev/null 2>&1 && \
            update-desktop-database -q "$USER_APPS" 2>/dev/null || true
    else
        say "no GTK4 stack (or --cli-only) — skipping GUI"
        if (( ! CLI_ONLY )) && [[ ${NOVA_GUI:-} != 0 ]]; then
            local adw
            adw="$(python3 -c 'import gi; gi.require_version("Adw", "1")
from gi.repository import Adw; print("%d.%d" % (Adw.get_major_version(), Adw.get_minor_version()))' 2>/dev/null || true)"
            if [[ -n $adw ]]; then
                # installed, just too old: no package hint would help (Debian 12, Ubuntu 22.04)
                say "  this system's libadwaita is $adw; the GUI needs 1.5 or newer — nova works from the terminal"
            else
                say "  for the GUI: $(bash "$SRC/bin/nova" pkg-hint gui), then run this again"
            fi
        fi
    fi

    mkdir -p "$USER_CONF" "$USER_DATA/repos"
    seed_list "$USER_CONF/apps.list"     "nova user apps — one git URL per line; options: branch=<b> ref=<tag>"
    seed_catalogs "$USER_CONF/catalogs.list" "nova catalogs — git URLs of catalog repos (shared app lists)"
    register_self "$USER_CONF/apps.list" "$USER_DATA/repos"
    # lists an older nova wrote under umask 002 (Ubuntu) are group-writable,
    # which nova doctor rightly flags; they are only ever the user's own
    chmod go-w "$USER_CONF"/*.list "$USER_CONF"/settings 2>/dev/null || true

    # The timer goes LAST. `enable --now` starts it, and in a session older
    # than OnStartupSec it fires at once — so it used to
    # run `nova update --all` while this script was still writing the lists
    # it would read. Everything it needs exists by this point.
    # The timer is optional, and this script runs under set -e. `systemctl
    # --user` fails over ssh without lingering, in containers and under `su -`,
    # and that used to abort the install part way through.
    if ! enable_timer "$had_timer" "$USER_DATA/timer-wanted" nova-updater.timer --user; then
        say "no systemd user session here — background updates are NOT enabled"
        say "  enable them later with: systemctl --user enable --now nova-updater.timer"
    fi

    say "done — try: nova list  |  nova add <git-url>  |  nova-gui"
    # Arch's and Alpine's default profiles never put ~/.local/bin on PATH;
    # Debian's ~/.profile does only from the next login (PORTPLAN K8).
    case ":$PATH:" in
        *":$USER_BIN:"*) ;;
        *) say "note: $USER_BIN is not on your PATH yet. Open a new login shell, or add it:"
           say "  echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.bashrc" ;;
    esac
    # Report what is actually on the machine, not which flag this run was given.
    # `nova update nova-updater` re-runs this installer without --with-system,
    # so testing the flag announced "not set up" on every single update — even
    # on a machine where the system scope had been installed as root.
    if (( ! WITH_SYSTEM )) && ! system_present; then
        say "system scope not set up: apps with a root half (nova-killswitch) cannot install"
        say "  that half until it is. Add it any time:  get-nova.sh --with-system"
        say "  (or --with-system=manual: no passwordless updates; every system change asks for a password)"
    fi
}

user_update() { user_install; }

# Before a purge: apps that stay installed, but whose record goes with it.
left_behind() { # repos-dir
    local d any=0
    for d in "$1"/*/; do
        [[ -f $d/.nova-installed && "$(basename "$d")" != nova-updater ]] || continue
        (( any++ )) || say "WARNING: these apps stay installed, and nothing updates or removes them any more:"
        say "  $(basename "$d")   $(git -c safe.directory='*' -C "$d" remote get-url origin 2>/dev/null || true)"
    done
    (( ! any )) || say "  (to have nova manage one again: install nova, 'nova add' its address, 'nova install' it)"
}

user_uninstall() {
    say "removing user service, binaries, desktop entry"
    systemctl --user disable --now nova-updater.timer 2>/dev/null || true
    rm -f "$USER_UNIT_DIR/nova-updater.service" "$USER_UNIT_DIR/nova-updater.timer"
    # no user session (ssh, a container): still remove the files below
    systemctl --user daemon-reload 2>/dev/null || true
    rm -f "$USER_BIN/nova" "$USER_BIN/nova-gui" "$USER_BIN/nova-release" \
          "${XDG_DATA_HOME:-$HOME/.local/share}/bash-completion/completions/nova" \
          "$USER_APPS/eu.novanetwork.NovaUpdater.desktop" "$USER_APPS/nova-gui.desktop" \
          "${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/256x256/apps/eu.novanetwork.NovaUpdater.png" \
          "${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/scalable/apps/eu.novanetwork.NovaUpdater.svg"
    rm -rf "${USER_DATA:?}/lib"
    if (( PURGE )); then
        left_behind "$USER_DATA/repos"
        say "purging $USER_CONF and $USER_DATA"
        rm -rf "$USER_CONF" "$USER_DATA"
    else
        say "kept: $USER_CONF and $USER_DATA — use 'install.sh uninstall --purge' to remove"
    fi
}

# ---------------- system phase (opt-in, runs as root) --------------------------
# Auto mode is one polkit rule (PORTPLAN K2). It needs pkexec, a polkit that
# reads .rules files — 0.106 or newer; Ubuntu 22.04 ships 0.105 — and the
# group this distro's admins are in: wheel on Fedora, Arch, openSUSE, Alpine;
# sudo on Debian and Ubuntu, where a rule naming wheel matched nobody.
admin_group() {
    local g
    # one that somebody is in: Debian and Ubuntu use sudo, and an empty wheel
    # beside it got the rule, which then applied to nobody
    for g in wheel sudo admin; do
        awk -F: -v g="$g" '$1 == g { n = split($4, m, ","); for (i = 1; i <= n; i++) if (m[i] != "" && m[i] != "root") f = 1 }
                           END { exit !f }' /etc/group 2>/dev/null && { echo "$g"; return 0; }
    done
    for g in wheel sudo admin; do
        grep -q "^$g:" /etc/group 2>/dev/null && { echo "$g"; return 0; }
    done
    return 1
}
polkit_rules_ok() {
    command -v pkexec >/dev/null 2>&1 || return 1
    local v; v="$(pkaction --version 2>/dev/null | awk '{print $NF}' || true)"
    [[ -n $v && $v == 0.* ]] || return 0      # 1xx, or not reported: reads .rules
    [[ "$(printf '%s\n0.106\n' "$v" | sort -V | head -1)" == 0.106 ]]
}

# How root's part was set up. From a file that was cut off an empty mode was
# read, and that ended as auto: the passwordless helper on a machine that had
# asked for manual. Then what is installed says it (bin/nova: system_mode).
mode_now() {
    local m=""
    [[ -e $SYS_CONF/mode ]] || { echo auto; return 0; }
    read -r m 2>/dev/null < "$SYS_CONF/mode" || true
    case "$m" in
        auto|manual|timer) echo "$m" ;;
        *) if [[ -e /usr/local/libexec/nova-system-update ]]; then echo auto
           elif [[ -e $SYS_UNIT_DIR/nova-updater-root.timer ]]; then echo timer
           else echo manual; fi ;;
    esac
}

root_install() {
    local mode grp=""; mode="${SYSTEM_MODE:-$(mode_now)}"
    if [[ $mode == auto ]] && ! command -v pkexec >/dev/null 2>&1; then
        # openSUSE ships pkexec as its own package, not installed by default;
        # offer it where someone can answer, as nova does for app packages
        local hint; hint="$(bash "$SRC/bin/nova" pkg-hint pkexec 2>/dev/null || echo 'install pkexec')"
        say "passwordless updates need pkexec, which is not installed: $hint"
        if have_tty; then
            local answer=""
            printf ':: install it now? [y/N] ' >&2; read -r answer </dev/tty || answer=""
            if [[ $answer == [yY]* ]]; then
                case "$hint" in
                    *transactional-update*) transactional-update -n pkg install pkexec ;;
                    *zypper*) zypper -n install pkexec ;;
                    *apt*)    { apt-get update -qq && apt-get install -y pkexec; } ;;
                    *dnf*)    dnf install -y polkit ;;
                    *pacman*) pacman -S --needed --noconfirm polkit ;;
                    *apk*)    apk add polkit ;;
                esac || true
            fi
        fi
    fi
    if [[ $mode == auto ]]; then
        if ! command -v pkexec >/dev/null 2>&1; then
            say "no pkexec — using manual mode (every system change asks for a password)"
            mode=manual
        elif ! polkit_rules_ok; then
            say "passwordless updates need polkit 0.106 or newer; this system has" \
                "$(pkaction --version 2>/dev/null || echo 'an unknown version') — using manual mode"
            mode=manual
        elif ! grp="$(admin_group)"; then
            say "no wheel, sudo or admin group to grant passwordless updates to — using manual mode"
            mode=manual
        fi
    fi
    say "installing root's part of nova to /usr/local/libexec/nova-system ($mode mode)"
    # H4: root checks release signatures with ssh-keygen; without it every
    # system update needs a password
    command -v ssh-keygen >/dev/null 2>&1 ||
        say "note: no ssh-keygen, so release signatures cannot be checked and system updates will ask for a password: $(bash "$SRC/bin/nova" pkg-hint ssh-keygen 2>/dev/null)"
    # Root's own program: the system scope and nothing else, generated from
    # bin/nova (tools/build-system.sh). $SYS_BIN/nova stays as a path that
    # hands over to it (FIXPLAN-2.10 R2); until 3.0 it was a full copy of nova.
    bash -n "$SRC/libexec/nova-system"
    put 755 "$SRC/libexec/nova-system" /usr/local/libexec/nova-system
    local sv sp had_timer=0
    sv="$(sed -n 's/^NOVA_VERSION=//p' "$SRC/libexec/nova-system" | head -1)"
    sp="$(sed -n 's/^NOVA_PROTOCOL=//p' "$SRC/libexec/nova-system" | head -1)"
    put_text 755 "$SYS_BIN/nova" < <(sed "s/@VERSION@/$sv/; s/@PROTOCOL@/$sp/" "$SRC/data/nova-shim")
    # /usr/local: writable everywhere, including Fedora Atomic's immutable /usr
    put 644 "$SRC/data/bash-completion/nova" \
        /usr/local/share/bash-completion/completions/nova
    activate
    # root's new program has to run before the old one is given up
    /usr/local/libexec/nova-system help >/dev/null 2>&1 ||
        { echo "error: the new nova-system does not start" >&2; return 1; }

    mkdir -p "$SYS_CONF" "$SYS_DATA/repos"
    chmod 755 "$SYS_DATA" "$SYS_DATA/repos"
    printf '%s\n' "$mode" > "$SYS_CONF/mode.nova-new" && chmod 644 "$SYS_CONF/mode.nova-new" &&
        durable "$SYS_CONF/mode.nova-new" && mv -fT "$SYS_CONF/mode.nova-new" "$SYS_CONF/mode" ||
        { rm -f "$SYS_CONF/mode.nova-new"; echo "error: could not write $SYS_CONF/mode (is the disk full?)" >&2; return 1; }
    seed_list "$SYS_CONF/apps.list"     "nova system apps — installed as root; options: branch=<b> ref=<tag>"
    seed_catalogs "$SYS_CONF/catalogs.list" "nova system catalogs — git URLs of catalog repos"
    pin_default_catalog "$SYS_CONF/signers"
    register_self "$SYS_CONF/apps.list" "$SYS_DATA/repos"
    # what your own nova reads about the system scope; a root part from before
    # 3.0 wrote none, so write it now for the apps that are installed already
    /usr/local/libexec/nova-system state 2>/dev/null || true
    chmod go-w "$SYS_CONF"/*.list "$SYS_CONF"/settings 2>/dev/null || true   # see the user part

    # nova <= 1.8 ran a root timer. System halves are updated from the USER
    # timer through the wrapper now, so remove it wherever it is still around.
    systemctl disable --now nova-updater-system.timer 2>/dev/null || true
    rm -f "$SYS_UNIT_DIR/nova-updater-system.service" "$SYS_UNIT_DIR/nova-updater-system.timer"
    systemctl daemon-reload 2>/dev/null || true

    # The root timer belongs to timer mode only (R3); any other mode removes it,
    # so switching modes is one command in every direction.
    if [[ $mode != timer && -e "$SYS_UNIT_DIR/nova-updater-root.timer" ]]; then
        systemctl disable --now nova-updater-root.timer 2>/dev/null || true
        rm -f "$SYS_UNIT_DIR/nova-updater-root.service" "$SYS_UNIT_DIR/nova-updater-root.timer"
        systemctl daemon-reload 2>/dev/null || true
    fi

    if [[ $mode == manual || $mode == timer ]]; then
        # Nothing of nova's runs as root unless an admin types a password, or
        # root's own timer starts it: no wrapper, no polkit rule. Remove them
        # if a previous auto install left them.
        rm -f /usr/local/libexec/nova-system-update /etc/polkit-1/rules.d/50-nova-updater.rules
        systemctl reload polkit 2>/dev/null || true
        if [[ $mode == manual ]]; then
            say "manual mode: every system change asks for a password; the timer leaves system halves for your next 'nova update'"
            return 0
        fi
        # Timer mode: one root unit, signed releases only — never more than the
        # passwordless helper would do. Shorter boot delay than the user timer,
        # so the root halves move first and the user halves follow (R1).
        # asking for timer mode switches the timer on; an update leaves it as it is
        [[ -e $SYS_UNIT_DIR/nova-updater-root.timer && $SYSTEM_MODE != timer ]] && had_timer=1
        put 644 "$SRC/data/systemd/nova-updater-root.service" "$SYS_UNIT_DIR/nova-updater-root.service"
        put 644 "$SRC/data/systemd/nova-updater-root.timer" "$SYS_UNIT_DIR/nova-updater-root.timer"
        activate
        enable_timer "$had_timer" "$SYS_DATA/timer-wanted" nova-updater-root.timer ||
            say "note: could not enable nova-updater-root.timer (no systemd here?)"
        say "timer mode: root's own timer updates system halves to signed releases; anything else asks for a password"
        return 0
    fi

    # The fixed-purpose wrapper plus the polkit rule that lets active and
    # background wheel sessions run it without a password. That is the whole
    # auto-update path for system halves. (/etc/polkit-1/rules.d is writable
    # on ostree systems.)
    put 755 "$SRC/data/nova-system-update" /usr/local/libexec/nova-system-update
    put_text 644 /etc/polkit-1/rules.d/50-nova-updater.rules \
        < <(sed "s/isInGroup(\"wheel\")/isInGroup(\"$grp\")/" "$SRC/data/polkit/50-nova-updater.rules")
    activate
    systemctl reload polkit 2>/dev/null || systemctl restart polkit 2>/dev/null || true
    say "system halves update from your own timer, without a password (members of '$grp')"
}

root_update() { root_install; }

root_uninstall() {
    say "removing system service and root-owned nova"
    systemctl disable --now nova-updater-system.timer nova-updater-root.timer 2>/dev/null || true
    rm -f "$SYS_UNIT_DIR/nova-updater-system.service" "$SYS_UNIT_DIR/nova-updater-system.timer" \
          "$SYS_UNIT_DIR/nova-updater-root.service" "$SYS_UNIT_DIR/nova-updater-root.timer" \
          /etc/polkit-1/rules.d/50-nova-updater.rules
    systemctl daemon-reload 2>/dev/null || true
    rm -f "$SYS_BIN/nova" /usr/local/libexec/nova-system /usr/local/libexec/nova-system-update \
          /usr/local/share/bash-completion/completions/nova

    if (( PURGE )); then
        left_behind "$SYS_DATA/repos"
        say "purging $SYS_CONF and $SYS_DATA"
        rm -rf "$SYS_CONF" "$SYS_DATA"
    else
        say "kept: $SYS_CONF and $SYS_DATA — use 'install.sh uninstall --purge' to remove"
    fi
}

# ---------------- dispatch ------------------------------------------------------
# GNU tools first (PORTPLAN K5/P2): the root phase relies on realpath -e/-m and
# find -uid, which BusyBox (Alpine's default) does not have.
if ! { realpath -e / >/dev/null 2>&1 && realpath -m /nope >/dev/null 2>&1 &&
       find / -maxdepth 0 -uid 0 >/dev/null 2>&1 && { flock -s -E 99 -w 0 / true 2>/dev/null || (( $? == 99 )); }; }; then
    echo "error: nova needs the GNU versions of realpath, flock and find (BusyBox has too few options):" >&2
    echo "  $(bash "$SRC/bin/nova" pkg-hint gnu-tools 2>/dev/null || echo 'install coreutils util-linux findutils')" >&2
    exit 1
fi

case "$ACTION" in install|update|uninstall) ;; *)
    echo "usage: $0 install|update|uninstall [--purge] [--with-system[=auto|manual|timer]] [--cli-only]" >&2; exit 1 ;;
esac

if [[ $EUID -eq 0 && ${NOVA_SCOPE:-} == user ]]; then
    # root's own nova (installed for root) updating or removing itself: the
    # user part, in root's home, like anybody's
    "user_$ACTION"; installed_ok
elif [[ $EUID -eq 0 ]]; then
    # invoked as root (the system service, or the bootstrap below). Root
    # installs nova only from its own clone (M5); from anywhere else this
    # script just fetches that and hands over.
    if [[ $ACTION != uninstall ]] && ! running_from_root_clone; then
        root_from_own_clone
    fi
    "root_$ACTION"; installed_ok
    # nova for root as a user: after root's helper, the tool itself, from the
    # same root-owned clone. No polkit helper is needed for it (manual mode is
    # enough): root runs its program without being asked.
    if (( FOR_ROOT )) && [[ $ACTION == install ]]; then
        say "installing nova for root, in $HOME/.local"
        user_install; installed_ok
        say "root uses nova like any user: nova list, nova install <app>"
        case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *)
            say "  /usr/local/bin/nova starts it, so it works without ~/.local/bin on root's PATH" ;;
        esac
    fi
elif (( WITH_SYSTEM )) && [[ $ACTION == install ]]; then
    user_install; installed_ok      # done, whatever becomes of the root part below
    # Bootstrap: the ONLY path that runs this script as root, because no
    # root-owned copy exists yet that could do it instead. Password-gated, and
    # documented as the exception in the README.
    say "setting up the system scope (root)"
    copy=(); (( FROM_COPY )) && copy=(--from-copy)
    as_root bash "$SELF" install ${SYSTEM_MODE:+--with-system=$SYSTEM_MODE} ${copy[@]+"${copy[@]}"}
else
    "user_$ACTION"; installed_ok
    # Update and uninstall of the system half go through the root-owned copy —
    # never this file. Only when a person runs this script directly, though:
    # under nova (NOVA_SCOPE is set) nova-updater is a dual-scope app like any
    # other and nova handles its system half itself. Doing it here as well ran
    # the root update twice for every `nova update nova-updater` typed in a
    # terminal — and in manual mode asked for the password twice.
    if [[ -z ${NOVA_SCOPE:-} && $ACTION != install ]] &&
       { (( WITH_SYSTEM )) || { [[ -t 0 ]] && system_present; }; }; then
        say "handling the system scope (root)"
        "system_$ACTION" || {
            echo "error: your part is done, the root part is not: its $ACTION failed or was cancelled (see above)" >&2
            exit 1
        }
    fi
fi
