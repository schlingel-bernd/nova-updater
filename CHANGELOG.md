# Changelog

Earlier entries are the release commit subjects, which is where this project's
history actually lives.

## 3.6.5 — 2027-01-02

Hardening after a review of the whole program: what was found is checked with
a test each.

**When something is cut off**

- `nova pin` and `nova unpin` on a full disk emptied the list of apps. The
  list now stays as it was, and nova says so.
- Lists, pinned keys, records of what is installed and nova's own files are on
  the disk before they replace the old ones. After a power cut one of them
  could be empty. An empty one is noticed now: nova restores it from what is
  installed, or says what to do.
- An update that was killed while the old files were being put back is
  repaired by the next update. `nova list --check` no longer hides that an app
  needs repair, and `nova update` no longer calls its root part up to date.
- An update that was killed while git was writing could stop all later updates
  of that app or catalog, while every background run ended as a success. nova
  now removes the lock git left behind: an app that has not been updated since
  is put right by itself. If nova itself is stuck at an older version, run the
  [install line](https://github.com/schlingel-bernd/nova-updater/blob/main/docs/install.md) once more; your apps and lists stay.
- When a signing key cannot be written (a full disk, for example), nova now
  says so and stops, for apps and for catalogs.
- In timer mode, a root update that you started yourself and that failed is now
  listed in Activity.
- Nova Apps no longer asks about an app that comes along as root when its
  release could not be looked up, and pins an app with only a root part in
  root's list.
- A cut-off `/etc/nova-updater/mode` no longer changes how root's part works.

**Two at once**

- Two novas started at the same moment could stop with "nova needs the GNU
  versions of realpath, flock and find", or fail to fetch a catalog.
- `nova doctor` called the lock stale while a listing used it, and said to
  delete it.

**Trust**

- Stricter checks when a catalog or an app moves to another address, when a
  release is compared with the one that was shown, and for package names.
  `nova info` and the password prompt name everything that installs as root,
  also what its dependencies need.
- An address in your own list that is not installed yet stays as you wrote it,
  also when a catalog says that the app has moved. What is installed follows a
  move as before.

**Nova Apps**

- Pin holds the root part of an app too, and the page shows a pin that only
  root's part has.
- Without an answer about the release there is no root install to confirm, but
  "Try Again".
- Removing a catalog that root registered too says so, and can remove it there.
- Activity shows when a background update could not update a root part, or has
  reached no source for days.
- One app with an incomplete manifest could stop the whole list.

## 3.6.4 — 2027-01-01

- The timer for background updates could stand still until the next boot. When
  your session's systemd was started again long after the boot, for example
  by logging out and in, the timer was "active" but had no next run. It now
  runs some minutes after each login and at fixed hours, every six hours, and
  always has a next run. Root's timer (timer mode) is made the same way.
  Installing this update wakes a timer that stands still.
- `nova doctor` says when nova last looked for updates, and reports a problem
  when that was 3 days ago or more, or when the timer has no next run. Nova
  Apps says it on the Updates page and in Preferences.

## 3.6.3 — 2027-01-01

- When a firewall, a VPN or a kill switch kept nova from every app's source,
  no updates arrived, security fixes included, and each background run still
  ended as a success. A single offline run is still no failure. But when no
  source has answered for 3 days, the background run now fails, a notification
  says so once a day, and `nova doctor` reports it.
- `nova update` asked for your password for an app's root part even when its
  source did not answer, although root could not update it either. It no longer
  asks, and says that the source does not answer.

## 3.6.2 — 2026-12-26

- On a new machine, the first `nova install` of an app with a root part
  installed only your half and said "root does not list this source". The Nova
  catalog was registered for root, but root had not fetched it yet, and nova
  took that for "not listed". The same happened with an app added to a catalog
  after root's last sync. nova now asks for the password, and root fetches the
  catalog and installs. What root accepts has not changed.

## 3.6.1 — 2026-12-23

- Nova Apps: a page with few apps stretched their cards over the height of the
  window. Every card now has the same size and place on every page, however
  many there are.

## 3.6.0 — 2026-12-23

**Nova Apps: the apps are cards again.** 3.5.0's one long list was not good to
look at, and would not have been good to use with many apps.

- All Apps, Installed, the categories and the search show the apps as cards,
  one to four beside each other, with a larger icon, two lines of description,
  whether the app is installed, and its buttons.
- With more than 24 apps, All Apps is grouped by category: the first six of
  each, and a click on a category's heading shows the rest. The menu next to
  the search chooses this, or another order, at any time.
- Install on a card asks in a dialog; on an app's page it asks in place as
  before.
- On Ubuntu 24.04 an app's page showed no installer and no README. Fixed.
- The packages for Debian and Ubuntu in the install guide now include
  `python3-gi-cairo`; without it the progress nova stayed empty.
- Many apps no longer make the window slow: 300 apps are shown in about half a
  second.

## 3.5.0 — 2026-12-22

**Nova Apps: made for managing several apps.** 3.4.0's list on the left with
one app on the right looked good and was slow to use.

- All apps are in one wide list, each with its buttons in its row: Open,
  Update, Install, and a menu with Reinstall, Uninstall and Details. Update All
  is above the list.
- The categories are always visible on the left, with the number of their
  apps, next to All Apps, Installed, Updates and Activity. The button with the
  category menu is gone.
- A click on an app opens its page over the whole width. Back (the arrow,
  Alt+Left or the mouse's back button) returns to where you were: the same
  category, search and place in the list, or the app an add-on belongs to.
- An app's details are always open.
- Pictures have buttons for the previous and the next one.
- Preferences shows whether apps are updated in the background, when that last
  ran and whether it worked, and when it runs next, with a switch. Before, it
  said "checks every 6 hours either way", also when the timer was off.
- Updates says when it last checked. "Complete" is now "Finish Install".
- Activity also shows when the apps were last changed that nova has no record
  of yet. nova writes the record since 3.4.0, so after the update to it the
  page was empty.

**nova**

- `nova list --porcelain` has a 20th field: the desktop entry that opens the
  app (`DESKTOP_ID=` in the manifest).

## 3.4.0 — 2026-12-22

**Nova Apps has a new window.**

- The list of apps is on the left, with the search above it; the app you
  choose is on the right. Before, apps were cards, and everything about one
  was in a dialog.
- The button next to the search picks a category and the order.
- Add-ons are on the page of the app they belong to: Tor, VPN, Mysterium and
  9Proxy under Nova Proxy. The search finds them and leads there.
- An app's pictures are on its page, not folded away.
- Install asks in place: what, from whom, which version, for whom.
- **Updates** is a page. Tick what to update; what could not be checked, is
  not complete or is pinned is listed below.
- **Activity** is new: what was installed, updated and removed, also by the
  background updates, and why something failed. A background update that failed
  could only be found in the system's journal.
- Catalogs moved into Preferences, as Sources.
- Apps have titles: "Nova Kill Switch" instead of `nova-killswitch`
  (`TITLE=` in the manifest; made from the name without it).
- In a narrow window the list and the app take turns.

**nova**

- `nova install` over ssh without a terminal uses `sudo` when it needs no
  password there. Otherwise it says that it needs a terminal (`ssh -t`),
  instead of failing in a dialog nobody sees.
- `nova list --porcelain` has two new fields at the end: the title, and the
  app this one is an add-on of (`HOST=`).

## 3.3.0 — 2026-12-22

**An update that fails leaves the old version working.**

- **nova's own installer is all or nothing.** It wrote each file straight over
  the old one and deleted Nova Apps before copying the new one; a full disk or
  a kill in between left half a nova. It now prepares everything beside the
  installed files, checks it, switches by renaming, and starts the new nova
  once. If any step fails, the previous files are back.
- **An app's failed update puts the app's files back.** nova only moved its
  own checkout back, so an app could be left with files of two releases while
  nova showed the old one. The installed release's installer runs again now.
  If that fails too, nova says REPAIR REQUIRED, in the list and in
  `nova doctor`. Installers that replace files in one step can say so
  (`INSTALLER_STAGED=yes`); the template shows how.
- **What you removed stays removed.** Every update of nova added the Nova
  catalog again and switched the update timer on again. Both happen with the
  first installation only.
- **`nova update` accounts for every app** in its last line: up to date,
  pinned, updated, in no list any more, waiting for root, could not be
  checked, failed.
- **`install.sh update` or `uninstall` fails when the root part failed**
  instead of ending with success. `uninstall --purge` names the apps that stay
  installed without an updater, with their addresses.

**Security: a second review of nova-updater** (four findings, all reproduced).

- Root follows a local catalog only if root owns it and every folder above it,
  as it already did for apps. `nova doctor` names one that is ignored.
- Nova installed for root takes the place of root's lists from nobody's
  environment. Under `sudo -E`, the caller's `XDG_CONFIG_HOME` pointed it at
  lists the caller can write, and root ran the installers they name.
- `--expect` is checked before anything of the new release is used. Its
  dependencies and packages were installed first. The root dialog in Nova Apps
  also binds the apps that come along as root to their commits
  (`depends_target_system=` in `nova info --porcelain`).
- `get-nova.sh` and the root setup check a release before they check it out,
  and do not keep a clone they made for a refused one.
- Smaller faults: one catalog listed in two spellings was synced twice; two
  listings at once ran into each other's git lock; the passwordless rule went
  to an empty `wheel` group on machines whose admins are in `sudo`; the
  release tools accept `1.2`, `v1.2` and `1.2.0` as one version, once; in Nova
  Apps, messages with an `&` were empty, some README paragraphs too, and a
  double click asked for root twice.

**Moving to another address.**

- An app or a catalog can move, also to a repository with SHA-256 commits and
  under another name. Installations follow by themselves when the same key
  signed both ends (`was=` in a catalog's `apps.list`, `MOVED_TO=` in its
  `catalog.manifest`).
- `install.sh --from-copy` sets up both parts from a signed copy on the
  machine, without a network.
- nova compares the address an app was cloned from as it was recorded. With a
  git `insteadOf` rule, an installed app looked like another repository.

**Nova Apps**

- Search finds an app by its title, its command name and written as one word:
  "Nova Fox", "nova-fox", "novafox"; also by publisher, and without accents.
- "Update All" updates what the search and filters show, and says so ("Update
  1 Shown"). It also updated the apps they hid.
- Preferences shows what nova confirmed. A setting that could not be read
  showed as "Ask first", and one that was not saved could say "Saved".
- The Catalogs dialog no longer stops the window while nova answers, and keeps
  the last list when reading it fails.
- Categories that differ only in case or spaces are one.

**Releases**

- **The release workflow takes its keys from the default branch.**
  `templates/release.yml`, which `nova-release init` copies into every app,
  verified a tag against the `.github/allowed_signers` in that same tag. It
  now reads the list from the default branch and refuses a tag whose commit
  is not on that branch. The check that a tag's header names the tag stays.
  [Signed releases](docs/signing.md) explains the tag ruleset that keeps
  strangers out. Taken from nova-agent's copy.

## 3.2.2 — 2026-12-20

Three findings from a security scan of 3.2.1.

- **What Nova Apps shows before a root install is what root runs.** The
  dialog was about an app's name; the release was resolved again afterwards,
  twice. A release published in between, or a catalog that pins a release
  (root does not follow a catalog's pin), and root ran another script than
  the one shown. `nova info --installer` now prints the script of the release
  each part would be installed at, both when they differ.
  `nova info --porcelain` adds `target_user=`, `target_system=`,
  `target_ref_user=` and `target_ref_system=`. The new option
  `--expect <app>:<user|system>=<commit>` for `install` and `update` runs the
  installer only at that commit. Nova Apps names the release in the dialog and
  passes its commit; root compares it with what it checked out. A root part
  older than 3.2.2 cannot compare, and nova says so.
- **No install without the signature check.** Without `ssh-keygen`,
  `get-nova.sh` and the root setup printed a note and installed the release
  unchecked. They stop now and name the package. `get-nova.sh` also stops
  when nova-updater's repository shows no release tag.
- **The Nova catalog's key holds from the first fetch.** The installer pinned
  the key, but nova enforced it only after it had seen one signed commit.
  The catalog has been signed since 8 December 2026, so the installer now
  switches the enforcement on at once, also on an existing installation whose
  pin is still the one the installer wrote.
- **Docs: an install route that checks a release before anything runs**
  ([Install from a checked release](docs/install.md#install-from-a-checked-release)),
  and a plain statement of what the `curl … | bash` line trusts.

## 3.2.1 — 2026-12-18

Three faults from an outside review of 3.2.0. All three could leave nova's
record of what is installed ahead of what was installed.

- **A failed update of nova itself is tried again.** nova's own installer
  wrote nova's marker in the middle of its run. When a later step failed,
  the marker already named the new release, and the next `nova update` said
  "up to date" over an install that had not finished. Run by nova, the
  installer now leaves the marker to nova, which writes it after success.
  Run by hand or by `get-nova.sh`, it writes the marker when it has reached
  its end.
- **A listing during a first install no longer changes what gets recorded.**
  Until an app's marker is written, its clone looked like a plain cache, so
  a `nova list --check` at that moment moved it to a newer release, and
  that release was recorded for an installer that had run the older one.
  The marker now records the commit nova checked out before the installer
  started, and a listing leaves clones alone while an install is running.
- **An app is not installed when a nova app it needs cannot be reached.**
  3.2.0 stopped the install when a needed nova app failed to install, but
  not when its source did not answer: that was a warning, and the dependent
  was installed and recorded. A missing plain command is still a warning.

## 3.2.0 — 2026-12-18

Fourteen faults from a review of 3.1.1, in four parts. Three things behave
differently for scripts: `--dry-run` is refused by commands that have no
preview, `nova check` exits 1 when it could not check every app, and
`nova sync` exits 1 when something could not be fetched.

Previews and recovery.

- **`--dry-run` changes nothing, for every command.** The option was read in
  one place, late. `nova catalog remove --dry-run` removed the catalog, `pin`
  wrote the pin, `config auto-deps yes` changed the setting, and
  `install --dry-run` left clones behind and moved the cached catalogs. Now
  `install`, `update`, `uninstall` and `self-update` are previewed in a
  temporary folder that is removed afterwards: your catalogs, clones, lists
  and pinned keys stay as they were, no lock is taken and root is not asked.
  Every other command refuses `--dry-run` and does nothing.
- **After a failed update, nova still describes and removes the release that
  is installed.** nova checks the new release out before its installer runs.
  When that installer failed, the listing showed the new version as
  installed, `list --check` offered it over itself, root's state file paired
  the old commit with the new version, and `nova uninstall` ran the new
  release's script against the old release's files. The checkout now goes
  back to the installed release when an install or update fails. A run that
  was killed in between is put right by the next install, update or
  uninstall of that app, and until then the listing reads the installed
  release. If that release is no longer in the clone, `uninstall` says so
  and keeps the clone; `--force` runs the script that is there.
  What a half-run installer already changed on the machine is not undone.
- **An install nova could not record is a failure.** When the marker file
  could not be written, nova printed "installed" and exited 0. It now says
  that the installer ran and the record failed, and exits 1. The same holds
  for root's state file: the run fails, the old file stays whole, and
  `sudo nova state` writes it again without running an installer.

The second part: your part and root's part of an app.

- **Root's program works on the system scope, with or without `--system`.**
  `sudo nova install <app>` reaches root's program. For an app with two
  parts from a catalog it installed the root part and also a "user" part
  into `/root/.local`, and `sudo nova pin` wrote a list in `/root/.config`
  that nothing reads. Now it always means the system scope, and `--user`
  is refused there. A nova installed for root is unchanged.
- **The user part waits when nova cannot tell where the root part should
  be.** With root's list pinned to a tag its source does not have, the root
  part stayed and the user part moved to the new release. It now waits, and
  the message names the pin. Two parts that are each on their own pin still
  do not wait for each other.
- **Root's own nova updates both parts in one unattended run.** It judged
  the user part by root's record from before the root part was updated, so
  the user part followed only on the next run.
- **Registering an app for root no longer hides its user part.** When root
  lists a source that a catalog of yours also lists, the app keeps both
  parts. Before, `nova add --system <url>` ahead of the first install left
  `nova install` with the root part only, and `nova install --user` with
  "no apps matched". A `scope=` written in root's list still decides.
- **Nova Apps: "Register and Install" installs only after registering
  worked.** Both were queued at once, so a cancelled password prompt still
  ran the install for the part that needs no root.
- **An installed app stays listed and removable when no list names it any
  more.** After `nova catalog remove` of the only catalog, or when a
  catalog dropped an app, the app was gone from `nova list` and
  `nova uninstall` answered "unknown app", with its files still there. It
  is now listed as "no longer in any list" and uninstalls from its own
  clone, also offline. It is not checked, updated or installed again until
  its source is listed again (`nova add <url>`, or its catalog).

The third part: which release nova picks, and what it shows before.

- **A preview shows the release that will be used.** For an app that is not
  installed, nova keeps its cached copy on the release an install would
  take. When the default branch was ahead of the latest release,
  `nova info --installer` printed the branch's script and a dry run listed
  the branch's dependencies, for an install that then ran the release.
- **A dry run and `nova diff` read the new release itself.** When a release
  names another installer file, both now show that file; `diff` said
  "install.sh is unchanged" and the update ran the other script. A dry run
  shows the installed version and the new one, and `uninstall --dry-run`
  shows the installed release's script.
- **Each part of an app is shown with its own target.** With your part
  pinned and root's part following releases, `nova check` named your pin as
  where root's part was going, and a dry run showed your pin for both.
- **`nova diff <app> --system` works.** It compares in a temporary copy of
  the source, with the commit root recorded. It used to point to
  `sudo nova diff --system`, which root's program does not have. When a
  comparison cannot be made, `nova diff` says so and exits 1.
- **A pinned branch that is not the default branch installs.** nova's
  clones follow the default branch only, so `nova pin <app> <branch>`
  succeeded and every install after it failed with "cannot check out". The
  branch is now fetched by name. The same holds for `branch=` in a list.
- **Releases are compared by their numbers.** With tags `v2.0` and `3.0`
  nova stayed on v2.0 and called it current, because it sorted the names.
  `2.9` is older than `2.10`, with or without the `v`. For the same number
  under two names, `v1.0` wins over `1.0` and `1.0.0` over `1.0`; if they
  are on different commits, nova says which one it takes. `install.sh`,
  `get-nova.sh` and `nova-release` use the same order.

The fourth part: saying what happened.

- **`nova check` says "up to date" only when it asked every app.** With a
  source out of reach it printed "everything is up to date" and exited 0.
  It now names the apps it could not check and exits 1; with updates it
  exits 10 as before and names them too. An app pinned to a tag or branch
  its source does not have counts as not checked. The notification counts
  apps, not their parts. `nova list --no-sync --check` is refused; it went
  to the network anyway.
- **Nova Apps keeps the last list when a refresh fails.** A failed or
  timed-out check emptied the window and showed "Everything is up to date".
  The list now stays, the error is shown, and what was queued runs. The
  banner says how many apps could not be checked, and an installed app
  whose source does not answer offers "Check Again", not "Install".
- **An app that could not be reached makes the run fail.** `nova install a
  b` with `b` out of reach installed `a` and exited 0. `nova sync` printed
  "catalogs synced" when a catalog had failed, and counted the details it
  tried to fetch, not the ones it got. `nova catalog add` of an address
  that could not be fetched said its apps were available. All three now
  say what was left out and exit 1. `nova update` without names still
  exits 0 when offline.
- **An app is not installed when the nova app it needs did not install.**
  The dependent got a warning, its own installer, a marker and exit 0. It
  is now left alone, also through a chain of dependencies, and installs on
  the retry. Apps that need each other are both installed, and nova names
  the chain. A missing plain command is still a warning.
- **`--gui` and `--cli-only` are acted on for the installed release.**
  `nova update --gui <app>` on a cli-only install said "up to date" and
  kept the old choice. It now runs the installer with the new choice and
  remembers it. nova's own installer no longer drops a `--cli-only` choice
  from its marker, which made a later self-update install Nova Apps.
- A README's note box (GitHub's `> [!NOTE]`) is one quote without its marker.

## 3.1.1 — 2026-12-09

Three faults seen while installing an app with a root part.

- **An update of several apps no longer holds back the ones that went
  through.** nova read root's record of what is installed once, before the
  passwordless helper ran, and judged by that copy afterwards. If the helper
  refused one app (an unsigned release, another key), the user halves of all
  the others waited too, with "its root half is not on the new release",
  although root had just updated them. Running `nova update <app>` again
  fixed it. nova now reads root's record again after root ran.
- **A password is asked only for the apps that still need one.** The helper
  answers for all the apps with one exit code, so one refused app sent every
  app to the password prompt, the updated ones included. nova now names the
  apps that are left and asks for those.
- **Packages are offered only when one of them is missing.** With a package
  list in the manifest, one missing `DEPENDS` word offered the whole list,
  also when every package in it was installed and the missing word was
  something no package provides. On Fedora Atomic that was an offer to layer
  installed packages and reboot. nova now leaves out what is installed, and
  if nothing is left it only names the missing command.
- **The scopes warning is about the manifest.** For an app that root's list
  names, installing its user half said "manifest declares SCOPES=system, not
  user", although the manifest declares both. The warning now compares with
  what the manifest declares, and stays for a real mismatch.

## 3.1.0 — 2026-12-09

- **nova for root.** nova is a tool for a user, with root's part as its
  helper, and root is a user too. Run `get-nova.sh` as root (logged in as
  root, not through `sudo`) and root gets the same nova as anyone: the tool
  in `/root/.local/bin`, root's own apps in `/root/.local`, and every command,
  `search`, `info`, `diff` and `check` included. Apps with a root part go
  through root's part, without a prompt. This is for machines where you only
  work as root; on a desktop nothing changes.
  - 3.0.0 had left someone who works as root with root's part alone, which
    does not search or show app details. `sudo nova` from your own account is
    still root's part alone, and now says how to get all of nova as root.
  - `nova` on root's command line starts root's own nova when root has one.
    Calls meant for the root part (`--system`, the update helper) still go to
    root's part.
  - Somebody else's nova run as root (`sudo ~/.local/bin/nova`) is refused:
    root would run what that user's lists name. Before, it quietly acted as
    the root part.
  - A timer run as root updates root parts to signed releases only, like the
    helper does for everyone else.

## 3.0.0 — 2026-12-09

- **Root has its own program.** Until now the root part ran
  `/usr/local/bin/nova`, a full copy of nova: more than 3,600 lines as root,
  with search, notifications, the GNOME app folder and a Python start that
  imported GTK on every install and update. Root now runs
  `/usr/local/libexec/nova-system`, which has only what the root part needs:
  it reads root's lists, fetches, checks signatures, runs an app's installer
  and edits root's own lists. It is generated from the same source as your
  nova, so both parse lists, manifests and signatures the same way.
  - `/usr/local/bin/nova` stays as a path and hands over to it, so
    `sudo nova …`, older versions of your own nova and apps' installers keep
    working. Run by you instead of root, it starts your own nova.
  - `sudo nova search`, `info`, `diff`, `check` and `self-update` now say to
    run them as yourself.
  - Root's program checks for the GUI libraries by looking for their files.
    It no longer starts Python.
- **The two parts talk through a state file.** Root's program writes
  `/var/lib/nova-updater/state` after every change: which apps the root part
  has, from where, at which version and release, and who signed them. Your
  nova reads that file. It used to read root's git data by hand, because git
  refuses another user's repository.
- **A protocol number replaces the version comparison.** Your nova and root's
  program may now be different versions without a warning, as long as they
  speak the same protocol. nova warns only when the root part has to be
  updated.
- **Nothing to do when you update.** The update replaces the root part's
  full copy by the new program and writes the state file for the apps that
  are installed. Your lists, pinned keys, clones and mode stay as they are.

## 2.11.0 — 2026-12-09

- **Timer mode, for machines nobody logs in to.** In auto mode, root parts
  update from your own timer through a helper that polkit lets an admin run
  only from an active session. On a box you reach over SSH, or that nobody
  logs in to, they never updated by themselves. `--with-system=timer` is
  manual mode plus one timer that root runs itself, `nova-updater-root.timer`:
  every six hours, `nova update --all --system --signed-only`. It updates the
  apps root already lists to releases signed by their pinned keys, and
  nothing else. There is no helper and no polkit rule in this mode, so no
  user process can start it; your own `nova update` asks for your password.
  Switch with `get-nova.sh --with-system=timer`, and back with `=auto` or
  `=manual`.
- **Signed catalogs.** A catalog decides which name means which repository,
  and nova followed its newest commit as it was. Now nova pins one signing
  key per catalog and checks each new commit:
  - Once nova has seen a commit signed by the pinned key, a new commit is
    used only if it is signed by that key and comes after the one in use.
    Anything else is ignored, nova keeps the copy it has, and says why.
  - A commit signed by another key is ignored from the start.
  - A catalog that has never signed is followed as before, and its first
    signed commit pins the key. The installer pins the Nova key for the Nova
    Network catalog; until that catalog has a signed commit, it keeps
    updating as before.
  - `nova catalog trust <name>` forgets a catalog's key; `nova doctor` lists
    which catalogs nova can verify.
  - If you run a catalog: sign every commit, and merge pull requests locally.
    A merge made on GitHub's website is signed by GitHub, not by you. See
    [Catalogs](docs/catalogs.md#signed-catalogs).

## 2.10.0 — 2026-12-08

**Read this if you update apps with the timer:** a release that nova now
refuses for your user part stops that app's updates until you look at it.
`nova update` says which app and why; `nova trust <app>` is the way out when
the app's maintainer really changed their signing key.

- **Your apps' releases are checked, not only root's.** Until now only an
  app's root part was held to releases signed by the key nova pinned for it.
  The user part — where almost every app and nova itself run, and where code
  reads your files and SSH keys — ran whatever the repository called its
  newest release. Now:
  - nova pins each app's signing key for your user part too, in
    `~/.config/nova-updater/signers/`: when you install a signed app, or at
    its next update for apps installed before 2.10. The installer pins
    nova-updater's own key.
  - A release signed by another key, an unsigned release of an app that
    signed before, and a release older than the installed one are refused,
    by the timer and when you run `nova update`.
  - An app that has never signed a release still updates, the timer
    included, with a note. From its first signed release on, only signed
    releases install. Today that is ensconce, nova-cli-tools-desktop,
    nova-server, gnome-monitor and nova-agent.
  - A ref or branch your own list pins (`nova pin`) is followed as before,
    with a note that it is not verified.
  - `nova trust <app>` forgets the key for your user part (`--system` for
    the root part, as before).
  - `nova info` says who signed the release it would install, and
    `nova doctor` lists which installed apps nova can verify. Nova Apps shows
    the signer in an app's details. `nova info --porcelain` has two new
    fields at the end: `signer` and `signer_pinned`.
  - Your pins sit in your own folder, so they protect against a taken-over
    app repository, not against something already running as you.
- **The two parts of an app move together.** For an app with a root part
  and a user part (nova-killswitch), an update now does the root part first.
  If it does not move to the new release — refused, failed, or waiting for
  your password in manual mode or without an active session — the user part
  waits too, nova says so, and the run ends with an error. Before, the user
  part updated anyway, and a new settings app or extension talked to an old
  daemon until the next update you ran with a password.
  - In manual mode the timer's run therefore shows as failed while an app's
    root part waits for your password. Run `nova update` to update both.

## 2.9.1 — 2026-12-08

- **Security: a signed tag counts only as the release it names.** git checks
  the signature on a tag object, not the name the tag was fetched under. So a
  new tag `v9.0.0` that points at the signed tag of an older release, say
  `v1.0.0`, passed as a signed `v9.0.0`. Whoever could push a tag to an app
  with a root part could, without the signing key, move that root part back
  to any release ever signed, without a password, and keep it there. That is
  someone with a taken-over account, a leaked token, or a CI job that may
  write tags: the attacker signed releases are there for. Of the catalog's
  apps, the root part of nova-killswitch and nova's own root copy were
  exposed.
  - nova now checks the tag's own header. When an app's key is pinned, such
    a tag is refused, with or without a password; otherwise it is treated
    like an unsigned release.
  - The same check is in the root setup in `install.sh`, in `get-nova.sh`,
    in `nova-release`, and in the release workflow that apps copy
    (`templates/release.yml`), so such a tag never becomes a GitHub release.
  - While such a tag is the newest in an app's repository, nova refuses to
    update that app's root part and says why. Delete the tag, and updates
    continue; a machine that was already moved back then updates normally,
    because the tag no longer makes its old release look like the newest.
  - Root copies of nova get this through the password-free update, because
    2.9.1 is itself a correctly signed release.

## 2.9.0 — 2026-11-19

- **Nova Apps is built on the kit** from
  [nova-template](https://github.com/schlingel-bernd/nova-template), like
  syncman 0.6: the same header bar, menu, About, Preferences and job strip
  in every Nova app.
  - The header is ordered as in the other apps: Catalogs at the left; at
    the right the menu (☰), Preferences, Refresh, the output button and
    Update All. Refresh moved from the left to the right.
  - New menu (☰): "Check This Install" (it was a button at the left), Help
    and About. Nova Apps had no About before.
  - Choosing an app icon no longer shows a message for every change.
  - The window opens at 1040 × 840 the first time, as the other apps do
    (it was 980 × 800). A size you set is kept.
- Nova Apps' choices moved from `~/.config/nova-updater/gui.conf` to
  `settings.json` in the same folder. They are moved by the update; your
  icon, the check interval and the output switch are kept.
- Nova Apps is the Python package `nova_apps` in
  `~/.local/share/nova-updater/lib/`; `nova-gui` starts it.
- `nova` itself is unchanged apart from the version.

## 2.8.1 — 2026-11-18

- **Nova Apps: the output can stay closed.** Preferences → Window → "Show
  output while working", on by default. Switched off, an install or update
  shows only the strip with the nova; the output opens by itself when a job
  fails, and the header's output button opens it at any time.

## 2.8.0 — 2026-11-18

- **Nova Apps: a nova that fills while a job runs.** Above the terminal
  output, a strip names the running install, update or uninstall and counts
  "2 of 5 apps done"; the nova slice next to it fills clockwise as the apps
  finish, and goes round when there is nothing to count. The output itself
  is unchanged. Refreshing keeps the thin bar at the top.

## 2.7.0 — 2026-11-18

- **Nova Apps checks for updates by itself**, if you want it to:
  Preferences → Updates → "Check while open", every minute to every hour.
  Off by default. It is the Refresh button on a timer: it shows new
  releases, and you still press Update. It skips a turn while something is
  running.
- **Open**: an installed app with a desktop window (`gui` in its manifest's
  `COMPONENTS`) gets an Open button in its details. The desktop entry is the
  manifest's new `DESKTOP_ID`, or for Nova Network apps the
  `eu.novanetwork.*` entry named after the app. Only entries in
  `~/.local/share/applications` and `/usr/local/share/applications` are
  opened. `nova info --porcelain` prints `desktop_id=`.

## 2.6.1 — 2026-11-18

- **Screenshots** of Nova Apps on a real desktop: the app list, an app's
  details, Preferences and Catalogs. They are in `docs/images/`, shown in the
  README and in "Using nova", and in Nova Apps' own details page for
  nova-updater (`SCREENSHOTS=` in `nova.manifest`).

## 2.6.0 — 2026-11-18

- **Nova Apps: Preferences, behind a gear**, as in nova-fox, nova-proxy and
  nova-custodia.
  - *Packages*: the `auto-deps` setting as a choice of three (ask first,
    install them, only show the command). It used to be a switch at the
    bottom of the Doctor window, which could only set "yes" or "ask".
  - *Appearance*: syncman's icon chooser. The updater nova in any nova-icons
    colourway and style, or an icon of your own from
    `~/.config/nova-updater/icons/`. `nova_icon.py` is nova-icons' kit,
    copied unchanged. An update of nova no longer puts the stock icon back
    over the one you chose.
  - *Window*: Nova Apps keeps its size and maximized state when closed;
    Reset goes back to 980 × 800.

## 2.5.4 — 2026-11-16

- **`curl … | bash` asks with sudo again.** The installer took "stdin is not
  a terminal" to mean nobody can type a password, but with `curl | bash`
  stdin is the script and the terminal is right there. It fell back to
  pkexec, and where there is none (openSUSE by default) it stopped with
  "need sudo or pkexec". It now asks on the terminal (`/dev/tty`), and so
  does the new question whether to install pkexec, which could otherwise
  have read the script as its answer. Tested on openSUSE Tumbleweed: pkexec
  is offered, installed, and passwordless updates are set up.

## 2.5.3 — 2026-11-16

Tested on desktop VMs (GNOME or KDE): Ubuntu 24.04 and 26.04, Debian 12 and
13, Fedora 45, Arch, openSUSE Tumbleweed and openSUSE Leap 16.1 Immutable —
installing nova, setting up the root part, an app with a root part
(nova-killswitch) and an app that needs a package (syncman needs rsync).

- **Ubuntu 26.04: setting up the root part works.** Ubuntu gives users umask
  002, and Ubuntu 26.04's sudo (sudo-rs) passes it on to root, so the root
  clone of nova came out group-writable and nova refused it as "not
  root-owned all the way up". nova and its installer now create their files
  0644/0755 whatever the umask, and repair a clone an earlier run left
  group-writable. Lists an older nova left group-writable are tightened on
  the next install, so `nova doctor` stops warning about them.
- **One password, not two.** An install that needed the root part first
  (`nova install nova-killswitch` on a fresh machine) asked once to set it up
  and once more to install. Both now run in one `sudo`.
- **Missing packages: nova offers to install them.** When an app needs a
  command that is not installed, nova shows the install command for this
  distribution and asks. `nova config auto-deps yes` (or the switch in Nova
  Apps → Doctor) installs without asking; `no` only shows the command. Never
  during background updates, and on Fedora Atomic always with a question,
  since `rpm-ostree` needs a reboot. Apps can name their packages per package
  manager (`PACKAGES_DNF=`, `PACKAGES_APT=`, …); nova knows the common ones.
- **openSUSE Leap Immutable (and Aeon, Kalpa):** the root file system is
  read-only, so nova installs packages with `transactional-update pkg install`
  and always asks first, as on Fedora Atomic.
- **openSUSE: commands in `/usr/sbin` count as installed.** `nft`, `ip` & co.
  live there, off a user's `PATH`, so nova went on calling a freshly
  installed `nft` missing.
- **openSUSE: pkexec.** It is a package of its own there and not installed by
  default. The installer said the polkit version was too old; it now says
  pkexec is missing and offers to install it.
- **Nova Apps: every row of cards lines up.** Rows with a long description
  had their buttons at a different height than the rest, and cards in the
  same row had different widths of buttons. Buttons now sit at the bottom of
  each card and have one width.
- **Install lines per distribution** in [docs/install.md](docs/install.md):
  one command each that installs everything nova and Nova Apps need.

## 2.5.2 — 2026-11-13

Documentation only; nova itself behaves as in 2.5.1.

- **A short README, and the details in `docs/`.** The README had grown to 446
  lines and drifted from the code; it is now about 70 lines, and seven pages
  in [`docs/`](docs/README.md) cover installing, using nova, catalogs,
  security, writing an app, signed releases and development. Every claim was
  checked against the code. Corrected on the way: signature checks were still
  listed as "planned", `wheel` was named as the only admin group, and
  `COMPONENTS=gui` was said to make nova skip desktop parts (nova passes
  `NOVA_GUI=0`; the app's installer decides). Debian 12 and Ubuntu 22.04 are
  now verified: nova's suite and a real install pass on both.
- **Ready for nova-network.eu.** `docs/nova-docs.yml` lists the pages in menu
  order with their titles, for the site's docs puller, which reads each
  tool's `docs/` at its latest release.
- **The nova-docs guide** for writing these docs is part of the repository
  (`.claude/skills/nova-docs/`), with its checker.

## 2.5.1 — 2026-11-13

- **`nova-release`: signed releases for any nova app in two commands.**
  `nova-release setup --key <key>` once per repo (writes
  `.github/allowed_signers`, copies nova's release workflow, configures git to
  sign tags); `nova-release tag --push` per release (signs `v<VERSION>`,
  refuses a dirty tree, an existing or older version or a failing
  `tests/check-version.sh`, verifies the signature before pushing).
  `nova-release check` verifies any tag. Installed next to `nova`.
- **nova's installers check nova's signature.** `get-nova.sh` refuses a
  release not signed by nova-updater's release key before installing
  anything, and the root bootstrap refuses one before root runs it — then
  pins that key as root's signer for nova-updater, instead of trusting the
  first tag it sees. A fork named in `self-url` is checked against a
  root-owned `/etc/nova-updater/self-signers`.
- **[SIGNING.md](SIGNING.md)**: what users see, how app authors sign
  (`nova-release`, by hand, changing keys), and nova-updater's own release
  checklist. `tests/check-version.sh` keeps the three copies of nova's key
  equal.

## 2.5.0 — 2026-11-11

Beyond Fedora Atomic (`PORTPLAN.md`). nova's own suite already passed on
Debian 13, Ubuntu 24.04, Arch and openSUSE Tumbleweed; this release fixes what
the audit found on top of that.

- **Hints name your distro's packages** (K6). Instead of `rpm-ostree install
  git` everywhere, nova, `install.sh` and `get-nova.sh` detect rpm-ostree, dnf,
  apt, pacman, zypper or apk and print the command and package names that
  install what is missing (git, ssh-keygen, the GUI's GTK/libadwaita bindings).
  Apps' installers can ask too: `nova pkg-hint <git|ssh-keygen|gui|gnu-tools>`.
- **Alpine: a clear message instead of a half-done install** (K5, P2). BusyBox
  lacks options nova relies on (`realpath -e`, `flock -w`, `find -uid`); nova
  and `install.sh` now stop at once and print the one `apk add` line that
  provides the GNU tools, with which every check passes. Network timeouts use
  `timeout -k`, which every `timeout` understands.
- **The GUI installs on Debian and Ubuntu** (K1). nova looked for GTK's
  typelibs in `/usr/lib{,64}`; Debian and Ubuntu keep them under
  `/usr/lib/<arch>/`, so they never got nova-gui, and every app was installed
  CLI-only there. nova now asks python3 whether GTK 4 and libadwaita 1.5 or
  newer import. On a system whose libadwaita is too old (Debian 12, Ubuntu
  22.04) the install says so instead of offering packages that are already
  there, and `nova-gui` itself explains instead of crashing.
- **Passwordless system updates work on Debian and Ubuntu** (K2). The polkit
  rule granted them to `wheel`, a group Debian and Ubuntu don't have — their
  admins are in `sudo` — so every system update there asked for a password,
  or was skipped by the timer. The bootstrap now writes this machine's admin
  group into the rule (wheel, else sudo, else admin). Where polkit is missing
  or too old to read rule files (Ubuntu 22.04 ships 0.105), it sets up manual
  mode and says why, instead of installing a rule that never matches.
- **The first `nova list` shows the catalog** (K7). Right after install it
  listed nova-updater alone — on every distro — because the default catalog is
  registered but not fetched until something synced. `nova list` now fetches
  any registered catalog that was never fetched; `--no-sync` (Tab completion)
  stays offline.
- **`~/.local/bin` on PATH** (K8). Arch's and Alpine's default shell profiles
  don't include it, and Debian's only from the next login; the installer now
  says so, with the line that adds it.
- **Missing `awk`, `find` or `ssh-keygen` are named up front.** Minimal
  Fedora images have no awk (every release lookup uses it) and openSUSE's no
  `find`; nova now stops with the package to install instead of failing later.
  The root bootstrap warns when `ssh-keygen` is missing, since without it
  every system update needs a password (H4).
- **Tested on every supported distro in CI** (T1–T3). The full suite and a
  new `tests/smoke.sh` — a real install over the network: user install, the
  first `nova list`, the root bootstrap of the tree under test, `nova doctor`,
  installing a real app — run on Fedora, Debian 13, Ubuntu 24.04, Arch,
  openSUSE Tumbleweed and Alpine; a separate job checks that stock BusyBox
  Alpine gets the one-line answer.

## 2.4.0 — 2026-11-08

Security release from the 2.3.2 audit (`FIXPLAN-2.4.md`). Some entries change
behaviour someone may rely on; those say so.

- **Root updates without a password only to signed releases** (H4).
  Whoever could push a tag to an app with a system half — or take over its
  account, or a CI token — had root on every machine with the system scope
  within hours. Root now pins one SSH signing key per system app (trust on
  first use: at your authenticated install, or from the release already
  installed on machines from before 2.4) and checks every release before it is
  checked out. Passwordless updates need a version tag signed by that key; an
  unsigned release, a branch or `HEAD` waits for your password and says it
  could not be verified; a release signed by another key is refused either
  way until `nova trust --system <app>`. Needs `ssh-keygen` (openssh-clients,
  in the Fedora Atomic images). *Changes behaviour:* system apps whose
  releases are not signed no longer update in the background — nova-updater's
  own releases are signed from 2.4.0 on.
- **Releases are signed tags; CI no longer makes them** (H4).
  `release.yml` used to turn any push to `main` that bumped `VERSION` into a
  tag, with a write token and actions pinned by tag — so a push to `main`, or a
  compromised action, was a release root would install. Now a maintainer signs
  and pushes the tag (`git tag -s`); the workflow runs for pushed `v*` tags
  only, checks the signature against `.github/allowed_signers`, the version
  and the ordering, and publishes the notes. Every action is pinned to a
  commit SHA (`templates/release.yml` the same, for every nova app).
- **Root no longer follows a local repo it does not own** (H1). *Migration:*
  if you ran `nova add --system /home/…/repo` (or root ever recorded a local
  path for you), root now skips that entry — `nova doctor` lists it. Use the
  repo's `https://` URL instead, or `git clone` it into a root-owned directory
  (for example under `/var/lib`) and `nova add --system` that path.
  Why: once a path like `/home/you/dev/app` was in root's list, any process
  running as you could commit a new tag there and call the passwordless
  wrapper — root fetched it and ran the installer, no password, forever.
  Root now takes a local path, from its own list or a catalog, only if the path
  and every directory above it are root-owned and not writable by others.
  `nova install --system --from` accepts only `https://` URLs, and the user
  side no longer asks for a password to hand root a local path it would refuse;
  it says why instead.
- **A catalog can no longer pick an old version, or a branch, for root** (M1).
  For a system app root installed from a catalog, the catalog's `ref=` or
  `branch=` decided what root's next passwordless update checked out — a
  compromised catalog could "update" it to an old, vulnerable release or to
  any branch. As root, catalog entries now say only *which* repo; they always
  follow its latest release. Root also refuses to move an app to an older
  release than the one installed (as when the newest tag is deleted upstream)
  unless root's own list pins it (`nova pin --system <app> <tag>`). *Changes
  behaviour:* `ref=`/`branch=` in a catalog now only apply to user-scope
  installs.
- **The installer that runs is the one inside the clone** (M6).
  `INSTALLER=../../../tmp/x.sh`, or an `install.sh` committed as a symlink,
  made nova run a file outside the root-owned clone — one whoever owns it can
  change at any time — and made `nova diff` review a different file from the
  one that ran. The installer must now be a regular file inside the clone;
  otherwise install, update, `info --installer` and `diff` refuse it.
- **`nova update` only touches what is installed** (M7, Q4). It cloned every
  repo every catalog listed before checking whether any of it was installed —
  as root on every background run (git network and pack parsing as root
  against any host a catalog names), and as a slow first `nova update` on a new
  machine. Not-installed apps are now skipped before anything is fetched.
- **Root reads no `NOVA_*` tuning from its environment** (L1). Under
  `sudo -E` or an `env_keep` rule, `NOVA_FETCH_JOBS='PATH[$(cmd)]'` was
  command execution: bash evaluates array subscripts in arithmetic. Root now
  unsets `NOVA_NET_TIMEOUT`, `NOVA_FETCH_JOBS`, `NOVA_LOCK_WAIT`, `NOVA_GUI` and
  `NOVA_DEP_STACK` (only `NOVA_UNATTENDED`, which can only suppress prompts,
  is kept), and every numeric setting is checked to be a plain number before
  use, as any user too.
- **Root's git is stricter** (L2). Root checks every object a remote sends
  (`transfer.fsckObjects`) and never runs git hooks (`core.hooksPath=/dev/null`);
  app installers do not inherit either. Root runs with `umask 022`, so its
  clones stay readable to the user-side view after every fetch, not only after
  the first clone.
- **Root installs only sources it lists, and you see the source before the
  password** (M4). The URL root recorded and then updated without a password
  came from the user side — files the user can write — and neither it nor the
  apps root would also install as dependencies appeared in the GUI's dialog or
  the password prompt. Now the CLI and the GUI show, per root app, its URL, the
  list or catalog it came from, and "also installs as root: …" before asking.
  *Changes behaviour (D4):* root no longer records a URL handed over by the
  user side (`--from`). An app whose source root does not list yet installs its
  user half and says how to register the source: `nova add --system <url>`
  (https only), or "Register and Install" in the GUI. Apps from the default
  catalog are unaffected, including on a `--minimal` install, where the first
  one still sets up the system scope with one password. `list --porcelain`
  gains field 16 (where the entry comes from) and 17 (root lists it: 1/0).
- **Setting up the system scope no longer trusts your checkout** (M5). The
  bootstrap ran your copy of `install.sh` as root (still the one documented
  exception), installed root's `bin/nova`, wrapper and polkit rule from your
  checkout, and registered your checkout's `origin` as root's self-update
  source — so whatever controlled your account at that moment decided,
  permanently, what root runs. Now that script only clones nova as root into
  `/var/lib/nova-updater/repos/nova-updater`, checks out the latest release,
  and hands over to the clone's `install.sh`; root registers the canonical URL
  (or the one in a root-owned `/etc/nova-updater/self-url`). *Changes
  behaviour:* running `install.sh --with-system` from a development checkout
  installs the latest *release* as root, not your working tree.
- **Checking for updates asks each remote once, in parallel** (Q1).
  `nova list --check`, `nova check` and `nova update` asked the same remote
  two or three times per app, strictly one after another — the wait behind
  the GUI's refresh. Each run now asks every remote once, a few at a time
  (`NOVA_FETCH_JOBS`, default 4), and remembers the answer for the rest of
  the run; an unreachable remote costs one timeout instead of three.
- **`nova list` is about 2.7× faster** (Q3): with 15 installed apps,
  `nova list --porcelain --no-sync` (Tab completion, and the GUI's first
  view) went from ~940 ms to ~350 ms, `--check` against local remotes from
  ~1.5 s to ~0.8 s. Fewer processes: no `basename` per entry, each manifest
  read once per app instead of a dozen times, and where an entry comes from
  worked out once per listing instead of once per row. The output is
  byte-for-byte the same.
- **Tab completion no longer runs code from a catalog** (H2). `compgen -W`
  expands its word list, so an entry like `https://…/$(cmd).git` — whose
  basename becomes the app's name when the repo has no usable `NAME` — ran
  `cmd` the moment you pressed Tab after `nova install `, as root in a root
  shell. Completion now matches names as plain text, and a URL whose basename
  does not look like a name (`^[A-Za-z0-9][A-Za-z0-9._-]*$`) is refused
  everywhere: `nova add`, `catalog add`, lists and catalogs (reported with the
  file it is in), and the root wrapper. *Changes behaviour:* a repo whose name
  starts with `.`/`_`/`-` or contains other characters can no longer be listed.
- **The GUI can no longer be made to run `nova install --all`** (H3). A repo
  called `--all.git` was listed as an app named `--all`; clicking Install ran
  `nova install --all` — every app in every catalog, root halves included — and
  because the decoy declared `SCOPES=user`, without the root confirmation.
  `--purge`, `--force` and `--system` worked the same way. Such URLs are now
  refused (above), and every GUI call puts `--` before the names and URLs it
  passes, so nothing from a catalog can be read as an option.
- **`http://` is refused, everywhere** (M2). Root cloned and ran installers
  fetched in plain text when a catalog or list named an `http://` URL — and git
  followed an `https` → `http` redirect because `http` was an allowed protocol.
  Anyone on the network path got root. nova now allows only `https` and local
  paths (`GIT_ALLOW_PROTOCOL=https:file`), in both scopes; `nova add` and
  `nova catalog add` refuse `http://` instead of warning, and such entries in a
  list or catalog are reported and skipped. *Changes behaviour:* an `http://`
  entry stops working — switch it to `https://`.
- **What you read before installing is what runs** (M3). `nova info
  --installer` and `nova diff` printed the app's bytes raw, so an installer
  with `ESC[8m` (concealed text), cursor movement or a carriage return could
  show something other than the code that runs; commit subjects and catalog
  names reached the terminal raw too. Untrusted text is now shown with ESC as
  a visible `^[` and other control characters as `?`; catalog names and
  descriptions are cleaned like manifest values.

### GUI

- **You can install several apps in a row** (U1). While anything ran, every
  other Install/Update/Uninstall click was silently dropped — from the detail
  view the dialog even closed first — and after each action a full
  `list --check` blocked the next click for 10–20 s. Clicks are now queued:
  the button says "Queued", then "Running…"; queued jobs of the same kind run
  as one `nova install -- a b c` (one lock, one password prompt); pin, unpin
  and catalog changes wait their turn instead of colliding with the lock; and
  the listing refreshes once, after the whole batch.
- **The detail view handles an app's files more carefully** (M8).
  Screenshots must be PNG, JPEG or WebP, at most 4 MiB, and at most
  4096 px a side according to their header — checked before anything is
  decoded, and decoded off the main thread, so a hostile or merely huge image
  no longer freezes the window. A README is read up to 64 KiB. The homepage
  row opens only `https://` links; anything else (`file:///…`, other schemes)
  is shown as text.
- **Icons no longer blink, and the list no longer jumps** (U2). Every
  refresh — at startup and after every install, update, pin or catalog
  change — threw away every card and row and rebuilt them, decoding each icon
  again on the main thread, twice (the hidden view was built as well), and
  lost the scroll position. Now icons are decoded in the background and kept;
  a refresh changes only the cards whose app changed; only the visible view
  is built; and an app's own icon sits in the same rounded tile as the
  fallback glyph, so every icon has the same shape and place.
- **The window shows your apps at once** (Q2). It waited for
  `nova list --check` — a round trip to every remote — before showing
  anything. It now shows the local state first (`list --no-sync`, well under a
  second) and fills in update status when the check returns; offline, the list
  still appears immediately. The Refresh button only re-runs the check.

## 2.3.2 — 2026-10-29

- **DEPENDS examples follow the nova-proxy split.** The provider plugins now
  declare `DEPENDS=nova-proxy podman`, so `nova install nova-plugin-tor` brings
  nova-proxy, not nova-fox. The README, the manifest template and the comments
  that used nova-fox as the example say so.

## 2.3.1 — 2026-10-28

- **The grid is a grid again.** It showed one card per line at any window
  size: a homogeneous FlowBox fits children by their *natural* width, and a
  card's natural width was whatever its longest description or its row of
  pills wanted. Each card now reports its minimum as its natural width (a thin
  wrapper widget — a Box's own `do_measure` is never called, it measures
  through its layout manager), the footer pills wrap, and labels cap their
  width. Measured: 2 cards across at 700 px, 3 at 1000, 4 at 1700, cells
  stretching to share the width.
- **The output pane is a terminal again.** 2.3.0's styled "activity" pane
  was worse to read than the plain monospace output; reverted.

## 2.3.0 — 2026-10-28

### GUI

- **Uninstall asks about the app's data**, the way Flatpak does: a checkbox
  "Also delete its data and settings" in the confirmation, which passes
  `--purge` to the app's uninstaller. Off by default — reinstalling later picks
  up where you left off.
- **The output pane reads as activity, not a terminal.** nova's steps in bold,
  warnings and errors in colour, the command small and dim, on the window's own
  background instead of a black monospace box. It opens while something runs
  and folds away again when that went well; after a failure it stays open.

### Install

- **The one-line install is the recommended one.** `get-nova.sh | bash` now
  sets up the user scope *and* the root-owned system scope (one password);
  `--minimal` gives the user-only install that used to be the default.
  `install.sh` run from a clone keeps its user-only default, so nothing run
  by hand or by the tests asks for a password unless told to.
- README: the Nova Network catalog has been preregistered by the install
  since 1.x, but the README still told you to add it; the "root timer" from
  before 2.0.0 was still mentioned; porcelain field 15 was missing.

### CLI

- **`nova doctor` tests root's lock from a user account.** It said "not
  writable by this user, cannot test it"; `flock` works on a read-only
  descriptor, and the lock file is readable, so it now reports `system: free`
  (or who holds it) like the user lock.
- **"(auto mode)" is gone from `nova version` and `nova doctor`.** The mode is
  still there (`--with-system=manual` exists), but the label read like a
  leftover. It now says what it means: "system halves update without a
  password", or "manual mode: system halves ask for your password".

## 2.2.1 — 2026-10-28

Two small fixes from an outside review.

- **Root no longer follows a local path that a catalog names.** `valid_url`
  accepted `/path` and `file://` from any source, so a trusted catalog listing
  a local directory would have had root clone it and run its installer on the
  next passwordless update — code that whoever can write that directory
  controls, which the admin never named. From a catalog, root now follows a
  local path only if root owns it and nobody else can write it (the test the
  lists already get); a path in `/etc/nova-updater/apps.list` was put there by
  the admin and is taken as it is. Users are unaffected. P36.
- **`install.sh uninstall` finished halfway without a systemd user session.**
  `systemctl --user daemon-reload` ran unguarded under `set -e`, so over ssh or
  in a container the uninstall stopped there with every binary still in place.
  P37.
- **As root, `nova catalog add|remove` without `--system` wrote to
  `/root/.config`, which root never reads.** Found by P36's first draft, which
  passed for that reason. Root now writes the system file either way.

## 2.2.0 — 2026-10-06

### Added — every app shows its own icon

Each app owns its icon: the file lives in the app's repo and its manifest
names it (`ICON=data/my-tool.svg`). The GUI now draws it in the list, on the
cards and in the detail view — before, only the detail view used it, and
only after `nova info` had loaded; rows and cards always showed a themed glyph.
SVGs go through GTK's icon loader, so they are drawn at the size they are
shown at instead of being scaled down from a bitmap. Only `.svg` and `.png`
files up to 1 MiB inside the app's clone are used: catalogs other people
publish feed this list, for apps nobody has installed yet. Apps without an
icon keep the themed one for their category.

- `nova list --porcelain` appends field 15, the manifest's `ICON` (empty when
  there is none). Fields are append-only, so nothing that reads the earlier 14
  changes.
- nova-updater's own icon now comes from
  [nova-icons](https://github.com/schlingel-bernd/nova-icons) and is named by
  `ICON=`; the desktop entry and the GUI show the same file. The README and the
  manifest template describe how an app ships its icon — nova network apps copy
  theirs from nova-icons `svg/classic/<app-id>.svg`.

### Fixed

- **Installed user apps did not say where they were installed.** The scope
  pills (green USER, yellow ROOT; dimmed where an app is not installed) were
  shown only for apps with a root half, on the theory that a USER pill on every
  row was noise — so nova-fox and the CLI tools showed nothing at all. Every
  app now gets one pill per scope it uses.
- **An installed app whose repo could not be reached looked uninstalled.** The
  GUI offered *Install* for it (which cannot reach the repo either), hid
  *Uninstall* in its detail view and left it out of the Installed filter —
  offline, that was every app. Whether an app is installed now comes from its
  installed scopes, not from its status.
- **"Apps updated" notifications name the version** ("nova-cli-tools-desktop
  1.0.1"). With the name alone, the same release announced on two machines, or
  a banner GNOME kept up while nobody was at the screen, read like an update
  that ran twice.

P35 checks the new porcelain field; P10 no longer pins the field count to 14.

## 2.1.1 — 2026-10-06

One fix, seen on the first real update to 2.1.0.

- **Every self-update ended with a false version-skew warning.**
  `nova update nova-updater` replaces both copies of nova in one run, but the
  process doing it is still the *old* version in memory. It compared the fresh
  root-owned copy with itself and finished with "the root-owned copy of nova
  is 2.1.0; this one is 2.0.0 — to do it now: nova update --system
  nova-updater", advising you to redo what it had just done. The comparison now
  reads this copy's version from the file on disk. P34 reproduces it exactly:
  the old code in memory, the new file at `$0`.

## 2.1.0 — 2026-10-06

### Added — nova apps as dependencies

A `DEPENDS` word that names a nova app is installed first: nova-fox's provider
plugins say `DEPENDS=nova-fox podman`, so `nova install nova-plugin-tor` brings
nova-fox along. This arrived as PR #1 from a cloud session and was merged
untagged; it was reviewed before release, and as merged it

- ran the dependency's installation inside `miss="$(…)"`, so its output
  vanished into the "missing" list: every *successful* dependency install
  ended in a warning that the app was "not here", followed by its own log;
- installed a dependency in whatever scope it declared, so a user app needing
  a system-only app ran a system install unprivileged, and root installed
  user-only dependencies into `/root/.local`;
- resolved the word against **every** registered catalog — dependency
  confusion: if one catalog's app needs `secret-tool` and the binary is not
  there, another catalog listing a repo called `secret-tool` got its installer
  run, without anyone having chosen that app;
- and installed the first app of a dependency cycle twice.

As released it installs in-process, only in the dependent's own scope (and
otherwise names the `nova install` command to run), only from a list that also
names the dependent or from a list on this machine, and keys the cycle check
on the dependent. One planning step answers for `install`, `--dry-run`,
`nova info` and the GUI (`depends_installs=` in the porcelain), so an app nova
is about to install is no longer shown as "missing — the installer may fail".

### Fixed

- **An installer could not call the tool it had just installed — on the
  passwordless route.** pkexec gives root `/usr/sbin:/usr/bin:/sbin:/bin:/root/bin`
  (compiled into polkit), which has no `/usr/local/bin`; Fedora's sudo
  `secure_path` does have it. So nova-killswitch 0.2.0's installer worked from
  a terminal and, on a passwordless update, waited ten seconds and reported
  "the daemon is not answering" while the daemon was up the whole time. Every
  installer now runs with its own prefix first on `PATH` — `~/.local/bin` for
  the user scope, a fixed `/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:
  /sbin:/bin` for the system scope — and the wrapper sets the same for itself.
  Fixing only the wrapper would have left the GUI's pkexec installs and
  user-scope installers under a headless session uncovered.
- **`DEPENDS` is checked in that same `PATH`**, not nova's own, which in a
  user manager without the desktop's environment reported `nova-fox` missing
  for every plugin.
- **`nova update nova-updater` from a terminal updated the root half twice.**
  nova-updater's own `install.sh`, run by nova as the user-half installer, also
  handled the system half whenever stdin was a terminal, and then nova's
  dispatch did it again — two root updates, and in manual mode two password
  prompts. Under nova the script now leaves the system half to nova.
- **`nova install <user app> --dry-run` exited 1** (since 1.3.0): the plan's
  last test was false for any user-scope target, and `set -e` took it as a
  failure. P4 had checked the output but never the exit code.
- **The scripts are executable in git again.** Something reset them to 0644 on
  a development machine before 1.7.0 and a `git add -A` recorded it, so
  1.7.0–2.0.0 shipped `bin/nova`, `install.sh`, `get-nova.sh`, `gui/nova-gui`,
  `templates/install.sh` and the tests non-executable: `./install.sh` from a
  fresh clone said "Permission denied". nova's own paths never noticed — they
  run everything through `bash` or reinstall with `install -m755` — so the
  release gate (`tests/check-version.sh`, also in CI) now checks the modes.
- **Since 1.7.1 every catalog app carried its catalog's file path as its
  "options".** The internal entry list was `url⇥opts⇥source`; for an entry
  without options the two tabs collapse when read (a tab is IFS whitespace),
  so the source landed in `opts` and read back empty. Harmless only by luck —
  a path contains no `key=` — but the 1.7.1 warning for a bad catalog line
  named no file, and anything keyed on the source saw nothing. The empty-able
  field is last now.
- Stale 2.0.0 wording: install.sh still described auto mode as a "root timer",
  manual mode as "no root timer", and the wrapper's no-names path as "what the
  background timer wants".

### Also

- README and the installer template document `PATH` and app dependencies; the
  GUI has an icon for `COMPONENTS=module` and the manifest template lists it.
- `tests/repro.sh` gains P27–P33, each failing on the code it fixes; P4 now
  checks the exit code.

## 2.0.0 — 2026-10-05

Simpler, by removing things. The goal restated: a userspace app manager that
installs root parts with a password, auto-updates them securely from
userspace, and can run password-only if you prefer.

### Removed — the root timer

System halves are now updated by **your** timer: `nova update --all` updates
user halves directly and system halves through the passwordless wrapper —
which polkit grants to wheel users from a user service too, verified on
Bluefin — and nova's own root-owned copy is just another system half. That
removes the root timer, its units, the whole class of "the root copy never
updated itself / drifted / showed a stuck update" bugs that came from two
updaters, and most of what `manual` mode had to switch off. Existing installs
lose the old root timer on their next self-update; `nova doctor` flags one
that is still enabled.

### Changed — installing a root part asks for one password and nothing else

- `nova install nova-killswitch` on a machine without the system scope sets it
  up on the spot (one password) and installs. It no longer refuses.
- If root does not know the app's URL yet, the authenticated install hands it
  over (`--from`) and root records it in its list — an admin typing a password
  for "install this repo as root" is exactly the decision that list exists to
  record. No more "register it for root first". Passwordless updates still
  touch only what the root list names.
- `--with-system=manual` now means one thing: no polkit rule. Every system
  change asks for a password — sudo in a terminal, a dialog in the GUI — and
  the timer leaves system halves for your next interactive update instead of
  prompting at 3am (`NOVA_UNATTENDED=1` in the unit; never prompt from there).

### Why 2.0

The user unit's `ExecStart` changed (`--all` without `--user`), the root units
are gone, and the install refusal that scripts might have relied on is gone.

## 1.8.0 — 2026-10-05

### Added — a system scope without the auto-updater

`--with-system=manual`. The same root-owned copy of nova and the same root
lists, but **no root timer, no polkit rule and no passwordless wrapper**.
Every change to the system scope asks for a password and nothing of nova's
runs as root unattended; the price is that root halves update only when you
ask. For anyone who wants system apps but not a root timer.

- `install.sh install --with-system=manual`, or `=auto` (the default on a
  fresh install). The mode is recorded in `/etc/nova-updater/mode`, so root's
  own self-update keeps it and a plain `--with-system` re-run never flips a
  deliberate choice; the two modes are one explicit command apart in either
  direction, and switching to manual removes the wrapper, rule and timer that
  auto had installed.
- Everything that already fell back to "ask for root" when the wrapper is
  missing — `nova update` of a system app, nova's own system half, the GUI's
  Update button via a polkit dialog — is exactly how manual mode works, so
  there is no second code path to go wrong.
- `nova doctor` and `nova version` say which mode a machine is in, and doctor
  no longer reports a missing system timer as a problem when it is missing on
  purpose — but does report a timer that is *running* in manual mode.
- The version-skew advice and the "no system scope yet" message name the
  manual variant too.

One thing cannot be removed in any mode: the root-owned copy itself. Root
has to execute *something*, and the only alternatives are a user-writable
file (the exact thing the split exists to prevent) or nothing at all (brew's
answer, which cannot install a kill switch). Without timer and rule that copy
is inert until an admin types a password.

The README presents the three tiers — auto (recommended on a desktop),
manual, minimal — and what each can and cannot install.

P23 and P24 cover install, doctor, and switching in both directions.

## 1.7.2 — 2026-10-04

Documentation, and one message.

- **The README now recommends `--with-system` on a desktop**, and says plainly
  which apps need it: anything with a root half — nova-killswitch — installs
  only its desktop part on a user-only install, and only the system scope's
  own timer keeps a root half updated. The minimal install stays documented as
  complete for user-only apps.
- A new section lines nova up against rpm/apt, flatpak and brew. The shape is
  flatpak's — a user installation that needs no root plus an optional system
  installation guarded by polkit and a root-owned helper — and the second copy
  of nova *is* that helper. It looks odd only because nova installs itself
  from git into `~/.local` rather than arriving as a root-owned package.
- When a dual-scope app is installed on a machine with no system scope at all,
  nova now says exactly that — the user half installs, the root half cannot
  until the scope exists, here is the command — instead of "no root-owned list
  names it". P22 covers it.
- `install.sh` and `get-nova.sh` say the same thing in their closing hint and
  header.

## 1.7.1 — 2026-10-04

Two things found on a real machine right after 1.7.0.

- **"ignoring an unusable entry" now names the file.** The warning fired on
  every command for a line that said just `nova-killswitch` — written years
  ago by a `nova add <name>` from before URLs were validated — and gave no
  hint which of four list files held it. It names the file and says what a
  list line is supposed to be.
- **The app-folder sync writes to dconf only when something changes.** It used
  to rewrite name, apps and translate with identical values on every update,
  handing GNOME Shell a folder to re-render for nothing on every timer tick.
  It also collapses a folder id listed twice, which two nova runs appending at
  the same moment could produce. P20 and P21 cover both.

The duplicate "Nova Tools" folder fixed in 1.7.0 only disappears on the next
user-scope install or update after upgrading — the run that installs 1.7.x is
still executing the old code.

## 1.7.0 — 2026-10-04

A third full audit, this time concentrating on the bootstrap, the root
wrapper boundary, the systemd units and untrusted data. Seven findings, all
reproduced before being fixed; `tests/repro.sh` gains P16–P19 (42 checks).

### Fixed

- **The desktop bootstrap never registered root's self-update.** `curl … |
  bash -s -- --with-system` runs the root phase under `pkexec` (stdin is a
  pipe, so there is no tty for sudo). Under sudo, git treats a directory owned
  by `SUDO_UID` as safe; under pkexec there is no `SUDO_UID`, git refused the
  user's checkout as "dubious ownership", `origin_url` came back empty, and
  `register_self` printed "no git origin found". The root clone was never
  created, so the root-owned nova had nothing to self-update from — the F4
  symptom again, silently, on every desktop bootstrap. The sudo path masked it
  in every test until now. One URL is now read with `-c safe.directory`.
- **The "Nova Tools" app folder appeared twice.** If you had moved the apps
  into a folder of your own in the app grid, GNOME gave it its own id and the
  name you typed; nova then built *its* folder (`nova-tools`) with the same
  name and the same apps, and rebuilt it after every update. It now adopts an
  existing folder that already holds any of the apps, then one carrying the
  name, and only otherwise creates its own — and removes a stray `nova-tools`
  next to the adopted one.
- **Timers were enabled before the lists existed.** `enable --now` can fire a
  `Persistent` timer immediately on a machine that has been up longer than
  `OnBootSec`, so `nova update --all` could run while the installer was still
  writing the lists it reads. Both timers are now enabled last.
- **`--force`, `--cli-only` and `--gui` were dropped for the system half.** The
  passwordless wrapper carries names and nothing else — that is what makes it
  safe — so `nova update --force app` forced the user half and quietly did a
  plain update as root. With any such flag nova now asks for root directly and
  says why.
- **List and manifest values were glob-expanded.** `for kv in $opts` also
  globs, so a catalog line carrying `ref=*` was replaced by the names of
  whatever files sat in nova's current directory. Values from other people
  are now split on whitespace and nothing else.
- The version-skew notice sent every mismatch to the password-gated bootstrap.
  A root copy from 1.3.0 on picks a new version up from its own timer, or
  right now with `nova update --system nova-updater` (no password); only a
  copy older than that needs the bootstrap. The advice now depends on which.
- The user-side view of a system app is read out of `/var/lib`, so a root
  umask of 077 made every system app look not-installed from the user side
  with nothing saying why. System clones and markers are made world-readable
  on creation, and `nova doctor` reports ones that are not.

## 1.6.1 — 2026-10-03

The pin warning added in 1.6.0 printed "not this pinv0.1.0" — a bad parameter
expansion glued the word to the value. Seen the first time the warning fired
on a real machine.

## 1.6.0 — 2026-10-03

A fresh full pass over the CLI and GUI.

### Fixed

- **A user-side pin no longer marks the root half update-available for ever.**
  Each scope follows its own list entry — you pin your half, root's list keeps
  following releases — but "is there an update?" was answered against the one
  deduped entry's target. Pin a dual-scope app and the system half became
  permanently "update-available" while `nova update` said "up to date": both
  halves sat exactly where their own configuration wanted them. Outdatedness
  is now computed per scope against that scope's own entry (both list files
  are world-readable, so either side can read the other's pins). Third member
  of the stuck-indicator family, after F8 and the 1.3.1 dedup bug.
- **`nova version` exited 1** on every machine without the system scope — the
  trailing `[[ -n $root_v ]] &&` was the script's last command. Anything
  scripted as `nova version && …` broke.
- **`nova catalog list --porcelain` emitted a two-line app count** for a
  catalog whose apps.list holds only comments: `$(grep -c … || echo 0)`
  captures grep's own `0` *and* the fallback. Found because a new test made
  the identical mistake.
- `nova pin` refused nothing: a value with whitespace — possible whenever the
  remote is unreachable, since "pinning anyway" skips the existence check —
  was written into the space-separated list file and corrupted the entry. The
  shape is validated before anything touches the file.

### Added

- `nova pin`/`unpin` on a dual-scope app now says plainly that the system
  half follows root's own list and names the `nova pin --system` command that
  holds it too.
- **The GUI confirms uninstalls.** Removing a catalog asked first; removing an
  actual app ran its uninstaller on one click.
- README: a section on why the split layout and the two binaries exist at
  all, with the costs and what mitigates them.

## 1.5.2 — 2026-10-03

`nova info` and `nova list` disagreed about an app's scopes, so the GUI detail
view was missing the root half of a dual-scope app.

1.3.1 taught `nova list` to report the scopes an app is actually installed in
as well as the ones it declares. `nova info` was not given the same treatment,
so for nova-updater — listed in both apps.list files by design — `info` reported
`scopes=user` and printed no `installed_system` line at all, while `list` said
`user system`. The detail dialog is built from `info`, so its "What it installs"
section showed only "Into your home directory" even on a machine where the root
half was installed. Plain `nova info` was wrong in the same way.

All three scope computations in `cmd_info` now use the same helper `cmd_list`
does. `tests/repro.sh` gains P12, which asserts the two commands agree.

## 1.5.1 — 2026-10-03

The screenshot viewer added in 1.5.0 had a zoom control it did not need. These
are screenshots of desktop apps, so at that window size they are already at or
near 1:1, and the zoom buttons mostly put chrome in front of the picture.

It is gone, and the viewer is a proper scroller instead:

- a carousel, so shots slide and can be swiped
- the scroll wheel moves between shots now that it is not spent on zooming
- arrow keys, Page Up/Down, space, Home and End
- indicator dots, and a thumbnail strip showing the whole set with the current
  one outlined — so what else there is no longer has to be discovered by
  swiping
- opening a shot from the detail view starts on the one you clicked

Also: the viewer no longer raises on an empty list. Not reachable from the GUI,
which only offers the button when there are screenshots, but it should say "no
screenshots" rather than throw.

## 1.5.0 — 2026-10-03

### Fixed

- **`nova doctor` never checked your own list files.** It only looked at
  `/etc/nova-updater/`, because the root-ownership rule applies there — but
  `~/.config/nova-updater/apps.list` and `catalogs.list` decide which
  installers run as *you*, so one that anybody local can write is a way to get
  code executed as you. Both are checked now, for ownership and for group and
  other write, and it says when they do not exist yet.
- nova-updater's own manifest had no `CATEGORY`, so the GUI fell back to
  showing `COMPONENTS` — the card read "cli gui". It declares `CATEGORY=System`
  now, which is one of the documented categories and already has an icon.

### Added

- **Component chips.** "daemon cli gui gnome-extension" was a line of words;
  each component is now a labelled chip with the icon it already maps to.
- **Screenshots can be read.** The carousel had no spacing between images and
  no way to enlarge one. Images are spaced, each opens a viewer with zoom
  (buttons or the scroll wheel, 25%–400%, or fit), and the viewer steps through
  the whole set.
- **The README is rendered.** It used to be stripped of its code blocks and
  tables and flattened into one dim 4000-character paragraph. Headings,
  emphasis, inline and fenced code, lists, block quotes, rules and tables now
  render as a document, with theme-aware colours; it sits behind an expander
  like the installer, with an "Open" button for a full-window view. Markup is
  escaped before any markdown is interpreted, so a README cannot inject Pango
  tags.

## 1.4.0 — 2026-10-03

The GUI catches up with the CLI, and finally shows which scopes an app is
installed in.

### Added

- **Installed scopes are visible.** For an app that uses both scopes, the list
  rows, the cards and the detail header show a `USER` and a `ROOT` pill, filled
  where that half is installed and dimmed where it is not — so a half-installed
  app says which half, and "partly installed" means something specific. Only
  for apps that use the system scope: a `USER` pill on every row would be
  noise, and for a user-only app the status already says everything.
- The detail view's "What it installs" rows now say **INSTALLED / NOT
  INSTALLED** per scope. `nova info --porcelain` had reported
  `installed_<scope>` all along; nothing in the GUI ever showed it.
- **Before you run it**: the app's installer, and — when an update is waiting —
  what that update changes, both as expanders carrying the CLI's own
  `info --installer` and `diff` output. Loaded only if you open them.
- **Pin and unpin from the GUI**, in an "Updates" group, with a `PINNED` badge
  in the lists.
- **`nova doctor` in a window** you can read, behind a header button, rather
  than buried in the log pane.

### Changed

- `nova list --porcelain` gains two appended fields: 13 is the scopes the app
  is actually installed in, 14 is its `ref=` pin. Existing field positions are
  unchanged.
- `nova info --porcelain` gains `pinned=` and `installer=`; plain `nova info`
  shows `depends` and a pin when there is one.
- The GUI's three near-identical subprocess blocks are one helper. They had
  already drifted — only one closed stdin, so depending on which button you
  pressed, nova could pick `sudo` and prompt in whatever terminal the GUI was
  launched from while the window sat there looking hung.

## 1.3.1 — 2026-10-03

Fixes a bug introduced in 1.3.0.

An app listed in **both** `apps.list` files — which nova-updater itself is, by
design — was shown as belonging only to the scope of whichever entry survived
the dedup. `nova list` labelled nova-updater `scopes=user` while it was
installed in both, so:

- the marker comparison correctly saw that the root half was behind and
  reported `update-available`,
- but `nova update nova-updater` only ever acted on the user half and answered
  "is up to date",
- so the GUI showed an update that nothing the user could do would clear.

The scopes to act on are now the ones the entry and manifest declare *plus any
scope the app is actually installed in*. Something already installed is a fact,
and it outranks what one list entry happened to say. `nova update
<app>` now reaches the root half of such an app, passwordlessly through the
usual wrapper.

## 1.3.0 — 2026-10-03

A full audit of 1.2.1 (see `FIXPLAN.md`), worked through one finding per
commit. `tests/repro.sh` reproduces every finding and now passes.

> **Upgrade note — only if you have the system scope.** The root-owned copy of
> nova could never update itself (see below), so it cannot pick this release up
> on its own. Re-run the bootstrap once:
> ```bash
> curl -fsSL https://raw.githubusercontent.com/schlingel-bernd/nova-updater/main/get-nova.sh | bash -s -- --with-system
> ```
> `nova version` shows both copies and `nova doctor` checks them. Installs
> without the system scope need nothing.

### Fixed — wrong state, data loss, unwanted root prompts

- A failed installer was recorded as installed: the marker was written, nova
  printed "installed" and exited 0, so the next `nova update` saw nothing to
  do. Updates did the same and sent the "Apps updated" notification.
- A failed uninstaller still deleted the clone, leaving the app's files on disk
  with nothing left that knew how to remove them.
- `install.sh uninstall --with-system` passed `--purge` to the root half
  whether or not you asked, deleting `/etc/nova-updater` and
  `/var/lib/nova-updater` including the clones of system apps still installed.
- The root-owned nova never updated itself. Its system-list entry asked for the
  system scope, its manifest declared `SCOPES=user`, the intersection was
  empty — so the timer failed every six hours with "no apps matched" and the
  copy running as root never received a fix.
- A plain `nova update` asked for a password on behalf of system apps that
  were not installed, which on a default install meant every run.
- A background process left behind by an installer kept the scope lock, so
  every later nova command failed with "another nova is already running",
  naming a pid that was gone. Only a reboot cleared it.
- `nova install` with no arguments installed every app in every catalog.

### Fixed — correctness

- System apps showed "update available" for ever: the comparison was against
  the metadata clone in the user's home rather than the installed commit. The
  GUI showed an update count nothing could clear.
- `nova check` missed system apps that came from a catalog, reporting
  "everything is up to date" with exit 0 while an update was pending.
- "Latest release" was whatever sorted last, so a release candidate
  permanently shadowed its own release and a tag like `wip-test` beat every
  version tag.
- Two catalogs whose repos share a name shared one clone directory; removing
  one deleted the other's. An app whose URL changed was reinstalled from the
  old origin, running the old installer and reporting success.
- `--cli-only` was forgotten after one update, so a cli-only app grew a GUI.
- "Up to date" was reported when the remote could not be reached at all.
- `--purge` never reached the app's own installer.
- List files were matched by substring, so `.../foo` counted as present when
  `.../foo-bar` was listed, and purging one dropped the other.
- Installing without a systemd user session aborted half way, after the
  binaries and before the lists and the default catalog.
- A manifest saved with CRLF made the app vanish behind "no apps matched".
- The "Nova Tools" app folder globbed for `org.novanetwork.*` while every app
  uses `eu.novanetwork.*`, so it was always empty.

### Fixed — hardening

- The credential helper was still invoked by `git ls-remote`, which execs git
  directly and bypassed the wrapper meant to prevent exactly that.
- As root, app names were resolved through `HOME` and `XDG_CONFIG_HOME`, so
  with `sudo -E` or a preserved `HOME` root took its instructions from a list
  the calling user can write. Root now reads only root-owned files, and
  refuses one that is group- or world-writable.
- Updating nova ran `sudo bash ~/.local/share/.../install.sh`, a user-writable
  script, as root — with a cached sudo timestamp, without a prompt.
- Catalog URLs were used unvalidated and without `--`; transports are now
  allowlisted.
- The root wrapper's name pattern also matched `--all`, `--force` and
  `--user`, and the polkit rule's stated rationale described a program that
  takes no arguments. It has taken names since 1.1.0.
- The GUI did not escape manifest-derived strings in its detail view, so a
  description containing `&` rendered empty and a manifest could inject markup
  into the row explaining why an app wants root. `ICON`, `SCREENSHOTS` and
  `ABOUT` were joined to the repo path unchecked, so `../` read any file the
  user could read. Installing an app that needs root now asks first.

### Added

- `nova pin <app> <tag>` / `nova unpin <app>` — stay on a tag until you say
  otherwise.
- `nova diff <app>` — the commits, the file stat and the installer's own diff
  that an update would apply.
- `nova info --installer <app>` — print the script before the first install.
- `nova doctor` — stale locks, version skew, list-file ownership, origin
  mismatch, missing timers.
- `--dry-run` for install, update and uninstall.
- Missing `DEPENDS` are named by `nova info` and before an install, which the
  manifest template already promised.
- bash completion for commands, options and app names.
- `tests/repro.sh`, `tests/check-version.sh`, a CI workflow, and a `LICENSE`
  file — the README said GPL-3.0-or-later while the repo shipped no licence.

### Changed

These alter behaviour an app author or a script could rely on:

- `nova install` requires an app name or an explicit `--all`.
- Only tags matching `^v?[0-9]+(\.[0-9]+){0,3}$` count as releases. A repo
  whose tags are not version-shaped now follows HEAD.
- A purging uninstall calls `./install.sh uninstall --purge` and exports
  `NOVA_PURGE=1`.
- Unknown options are an error instead of being treated as app names, and
  options may appear anywhere, including before the command.
- Metadata clones are shallow and fetched in parallel (`NOVA_FETCH_JOBS`).

## 1.2.1 — 2026-10-01

Stop claiming the system scope is missing when it is installed.

## 1.2.0 — 2026-10-01

A stalled fetch could wedge every later command until reboot.

## 1.1.3 — 2026-10-01

The desktop app is Nova Apps, the project stays nova-updater.

## 1.1.2 — 2026-10-01

Ship a real icon instead of borrowing a themed one.

## 1.1.1 — 2026-10-01

The root wrapper only knew about locally-added apps.

## 1.1.0 — 2026-10-01

Updating one system app no longer updates all of them.

## 1.0.2 — 2026-10-01

Only footnote the root marker when something uses it.

## 1.0.1 — 2026-10-01

Installer referenced a desktop file and icon that no longer exist.

## 1.0.0 — 2026-10-01

App explorer, installer and updater for git catalogs.
