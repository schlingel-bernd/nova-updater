# Security

Installing an app runs that app's `install.sh` — as root, if the app has a
root part. nova cannot make that safe; nothing can. What it does is make sure
the code that runs is the code you chose, from the source you chose, and that
you can read it first.

## When you type a password

| | Needs root | Asks for your password | What nova checks before it runs |
|---|---|---|---|
| Anything in the user part | no | no | a signed release, by the key nova pinned for the app (see [Signed releases](#signed-releases)) |
| **Installing** an app with a root part | yes | yes | a signed release, by the key root pins now |
| **Uninstalling** it | yes | yes | — |
| **Updating** it | yes | **no**, if the release is signed by the key root pinned for the app (auto mode); otherwise yes | a signed release, by the key root pinned |

Before any password prompt, nova shows, for each root app:

- why it needs root (the manifest's `ROOT_REASON`);
- its repository URL and where that entry came from (your list, root's list,
  or which catalog);
- which other apps it would install as root as dependencies.

Nova Apps shows the same in its confirmation dialog. In manual mode
(`--with-system=manual`), every change to a root app asks for your password.

## What root will install

Root installs and updates an app only from a source **it lists itself**:
`/etc/nova-updater/apps.list` and the catalogs registered for root. The Nova
Network catalog is registered for root during the install.

An app with a root part from anywhere else — your own list, or a catalog only
you added — installs its user part and tells you the command that registers
the source for root:

```bash
nova add --system https://github.com/you/app.git
```

That asks for your password and names the URL. Nova Apps offers it as
**Register and Install**.

Root also refuses:

- `http://` URLs (only `https://` and local paths);
- a local repository that is not owned by root all the way up — whoever can
  write it would decide what root runs;
- `ref=` and `branch=` on catalog lines (a catalog cannot move root to an old
  release or a branch);
- a release **older** than the one installed, unless root's own list pins it
  (`nova pin --system <app> <tag>`);
- an installer outside the app's clone (`INSTALLER=../…`, or a symlink);
- any `NOVA_*` setting from its environment, except `NOVA_UNATTENDED`.

Root's git checks every object it downloads and runs no git hooks.

## Signed releases

Updates run new code that nobody looked at: as root for a root part, as you
for everything else. So nova checks who signed a release before it runs it.
An app's maintainer signs each release tag with an SSH key, and nova *pins*
that key: it remembers it, and from then on accepts releases signed by it.

### The root part

- **Pinning.** Root keeps one SSH signing key per app, in
  `/etc/nova-updater/signers/<app>`. It is pinned when you install the app
  with your password, from the key that signed that release. (On machines from
  before nova 2.4, it is pinned from the release already installed.)
- **Signed by that key:** updates without a password.
- **Unsigned, a branch, or no release tags:** updates only with your password,
  and nova says it could not verify the release.
- **Signed by another key, or unsigned after earlier releases were signed:**
  refused, with or without a password.
- **An older release under a new name:** a tag `v9.0.0` that is really the
  signed tag of `v1.0.0`. Its signature is good, but the tag itself says it
  is `v1.0.0`. nova counts a tag only as the release it names, so this is
  refused, with or without a password, when the app's key is pinned, and is
  treated like an unsigned release otherwise. Since nova 2.9.1.

If an app's maintainer really changed their key:

```bash
nova trust --system <app>     # forget the pinned key
nova update <app>             # with your password: pins the key of the new release
```

### The user part

Since nova 2.10 the user part is checked the same way. That is where most
apps run, nova itself included, and code that runs as you can read your
files and SSH keys.

- **Pinning.** nova keeps your pins in `~/.config/nova-updater/signers/<app>`.
  A key is pinned when you install a signed app, or at its next update if it
  was installed before 2.10. For nova-updater itself, the installer pins the
  key it carries.
- **Signed by that key:** updates, by the timer too.
- **Signed by another key, unsigned after earlier releases were signed, or an
  older release than the installed one:** refused, by the timer and when you
  run `nova update`.
- **An app that has never signed a release:** still updates, the timer
  included, and `nova doctor` notes that nova cannot verify it. From its first
  signed release on, only signed releases install.
- **A ref or branch your own list pins** (`nova pin`): followed as you chose,
  with a note that it is not verified.
- If an app's maintainer really changed their key: `nova trust <app>`, then
  `nova update <app>`.

Your pins live in your own folder, so they protect you against a taken-over
app repository, not against something that already runs as you: that could
change them.

Catalogs are checked too, since nova 2.11: a catalog's new commit is used only
if it is signed by the key nova pinned for that catalog. See
[Signed catalogs](catalogs.md#signed-catalogs).

`nova info <app>` says who signed the release it would install, and Nova Apps
shows it in the app's details.

### Both parts of an app

When an app has a root part and a user part, nova updates the root part
first. If the root part does not move to the new release, because it was
refused, failed, or waits for your password, the user part waits too, so the
two parts always run the same version. nova says which app waits, and
`nova update` ends with an error; the timer's run shows as failed. Run
`nova update <app>` yourself to update both.

nova-updater itself is checked the same way, and more: `get-nova.sh` and the
root setup refuse a nova-updater release that is not signed by its release
key, before they install anything. Then root pins that key, and the
installer pins it for your user part too.

Checking signatures needs `ssh-keygen`; `nova doctor` tells you when it is
missing. `get-nova.sh` and the root setup stop when it is missing: a
signature that cannot be checked does not count as checked. The key for the
Nova catalog is enforced from the first fetch of a new installation. How app
authors sign their releases is in
[Signed releases](signing.md).

What a signature does **not** do: it proves a release was made by someone
holding the key. It does not prove the release is harmless — a maintainer can
sign something bad, and a stolen key signs as well as the real one. Reading the
installer and the diff is what lets you see a change:

```bash
nova info --installer <app>
nova diff <app>
nova pin <app> <tag>
```

`nova info --installer` prints the script of the release that would be
installed, read from that release's commit. When the user part and the root
part of an app would be installed at different releases, it prints both
scripts and says which one runs as root. That happens when a catalog pins an
app to a release: root does not follow a catalog's pin.

What you looked at is what runs, if you say so: `--expect` names the commit
you were shown, and nova runs the installer only if the release it checks out
is that commit. Root makes the same comparison for its part.

```bash
nova info --porcelain <app>          # target_user=, target_system=: the commits
nova install <app> --expect <app>:system=<commit>
```

Nova Apps does this for every install that needs root: the dialog names the
release and its commit, and the install carries that commit. If a new release
appears between the dialog and the install, nothing runs and nova says so.

## The passwordless helper

In auto mode, updates of root apps go through one program,
`/usr/local/libexec/nova-system-update`. A polkit rule lets members of the
admin group run exactly that program without a password: `wheel` on Fedora,
Arch, openSUSE and Alpine; `sudo` on Debian and Ubuntu. The rule needs an
**active** session; a VM or remote desktop session can report as inactive.

The helper takes app names, never options or paths. Every name must already be
an app root knows. Names are passed after `--`, and the helper asks nova for
signed releases only. The worst a caller can ask for is an update of an app
the administrator already chose, to a release signed by its pinned key.

Where polkit is missing, or older than 0.106 (Ubuntu 22.04), nova sets up
manual mode and says why.

## Timer mode

On a machine where no admin is logged in, the helper above never runs, so
root parts would only update when someone types a password. Timer mode
(`--with-system=timer`) replaces the helper with a timer that root runs
itself: `nova update --all --system --signed-only`, every six hours. It does
exactly what the helper does and no more, which is update the apps root
already lists, to releases signed by their pinned keys. There is no helper and
no polkit rule in this mode, so no user process can start it.

## Why nova has two parts

**Root must never run a file you can write.** Otherwise anything running as
you could change it and become root on the next update. nova lives in
`~/.local/bin`, which you own — so the root part needs a program of its own
that root owns, with its own clones in `/var/lib/nova-updater/repos`.

Since nova 3.0 that program is `/usr/local/libexec/nova-system`. Until then
root ran a full copy of nova; now it runs only what the root part needs:
reading root's lists, fetching, checking signatures, running an app's
installer, and editing root's own lists. It has no search, no notifications,
no desktop integration, and it does not start Python. `/usr/local/bin/nova`
still exists as a path that hands over to it.

The two parts talk in two ways, and neither lets your side tell root what to
run:

- **Your nova asks root's program** to install, update or remove an app by
  name, through `sudo`, `pkexec` or the passwordless helper. Root resolves
  the name from its own lists.
- **Root's program writes a state file**, `/var/lib/nova-updater/state`:
  which apps the root part has, from where, at which version, and who signed
  them. Your nova reads that file to show you the root part. It no longer
  reads root's git data.

nova is a tool for a user, and root's part is its helper. That holds for
root too: when root installs nova for itself (see
[Install](install.md#install-nova)), root's nova is the same tool in
`/root/.local`, and it asks the same helper for anything in the root part,
without a password. What nova refuses is somebody else's nova run as root,
`sudo ~/.local/bin/nova`: that file and its lists belong to a user, and root
would run what they name.

Each part says which *protocol* it speaks, a number that changes only when
one side has to know about a change in the other. Two different versions
with the same protocol work together, and nova says nothing. nova warns only
when the root part has to be updated.

Other tools solve the same problem the same way:

| | Install without root | Install as root | What runs as root |
|---|---|---|---|
| dnf, apt | — | always | `/usr/bin/dnf`, installed by the distribution |
| flatpak | `--user`, in `~/.local/share/flatpak` | `--system`, in `/var/lib/flatpak` | `flatpak-system-helper`, authorised by polkit |
| brew | in a directory you own | — (refuses to run as root) | nothing |
| nova | user part, in `~/.local` | root part, in `/var/lib` and `/usr/local` | `nova-system`, through the polkit helper or `sudo` |

nova's shape is flatpak's. `nova-system` is nova's `flatpak-system-helper`.

`nova version` shows both parts, `nova doctor` checks that they work
together, and the background updates keep the root part current.

### Setting up the root part

The first install of the root part is the one time a script from your home
directory runs as root, because no root-owned copy exists yet to do it. Even
then, that script only:

1. clones nova-updater as root into `/var/lib/nova-updater/repos/nova-updater`,
2. checks out the newest release and checks its signature,
3. hands over to the `install.sh` in that clone.

The root-owned nova, the helper and the polkit rule come from root's own
clone. Root updates itself from
`https://github.com/schlingel-bernd/nova-updater.git`, never from your copy or its
`origin`.

A fork can be used instead: put its `https://` URL in a root-owned
`/etc/nova-updater/self-url`, and its release keys in a root-owned
`/etc/nova-updater/self-signers`, before setting up the root part.

## Reporting a problem

Open an issue on
[schlingel-bernd/nova-updater](https://github.com/schlingel-bernd/nova-updater/issues).
The audits behind the current design are
[FIXPLAN.md](https://github.com/schlingel-bernd/nova-updater/blob/main/FIXPLAN.md)
(1.3) and
[FIXPLAN-2.4.md](https://github.com/schlingel-bernd/nova-updater/blob/main/FIXPLAN-2.4.md).
