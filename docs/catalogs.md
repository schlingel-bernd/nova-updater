# Catalogs

A catalog is a git repository with an `apps.list` file: one app repository
per line. The [Nova Network catalog](https://github.com/schlingel-bernd/nova-catalog)
is registered when you install nova.

## Managing catalogs

```bash
nova catalog add https://github.com/you/your-catalog.git
nova catalog list
nova catalog remove https://github.com/you/your-catalog.git
```

Adding a catalog means trusting it: installing one of its apps runs that app's
`install.sh`, and as root if the app has a root part. Catalogs are curated by
whoever maintains them; they are not audited. Add catalogs the way you would
add a package repository.

`nova catalog add --system <url>` registers a catalog for root as well (with
your password). Root installs only apps from its own lists and catalogs; see
[Security](security.md).

## Signed catalogs

Since nova 2.11, nova checks who made a catalog's newest commit before it
uses it, the same way it checks app releases. A catalog decides which names
mean which repositories, so a changed catalog can change what you install
next.

- nova pins one SSH signing key per catalog, in
  `~/.config/nova-updater/signers/catalogs/<name>` (root's in
  `/etc/nova-updater/signers/catalogs/`). The installer pins the Nova key for
  the Nova Network catalog. Any other catalog's key is pinned at its first
  signed commit.
- Once nova has seen one commit signed by the pinned key, a new commit is
  used only if it is signed by that key and comes after the commit in use. A
  commit that fails either check is ignored: nova keeps the copy it has and
  says why.
- A commit signed by another key is ignored from the start.
- A catalog that has never signed a commit is followed as before, and
  `nova doctor` notes that nova cannot verify it.

If a catalog really changed its key:

```bash
nova catalog trust <name>       # forget the pinned key; --system for root's
```

Its next signed commit then pins the key that signed it.

## `apps.list`

One git URL per line, optionally followed by options. Lines starting with `#`
are comments.

```
https://github.com/schlingel-bernd/nova-killswitch.git
https://github.com/schlingel-bernd/syncman.git ref=v0.4.0
https://github.com/you/tool.git branch=main
https://github.com/you/dual-app.git scope=user
```

| Option | Effect |
|---|---|
| `ref=<tag>` | Pin to this tag (or branch name). `nova pin` writes this. |
| `branch=<name>` | Follow a branch instead of release tags. |
| `was=<url>` | In a catalog: this app used to be at that address (several: separate them with commas). See [Moving your app](app-authors.md#moving-your-app-to-another-address). |
| `scope=user` / `scope=system` | Install only that part of an app on this machine. This is a filter: the app's manifest still decides which parts exist. |

Only `https://` URLs and local paths are accepted; `http://` is refused. The
repository name (the last part of the URL, without `.git`) must look like a
name: letters, digits, `.`, `_`, `-`, not starting with `.`, `_` or `-`.

### Which entry wins

nova reads, in this order:

1. your own list, `~/.config/nova-updater/apps.list` (`nova add <url>`);
2. root's list, `/etc/nova-updater/apps.list` (`nova add --system <url>`);
3. the catalogs.

The first entry for an app wins, so your own list can pin or replace any
catalog entry. Two different repositories with the same name: the first one
is used, and nova warns about the other.

For root apps, two extra rules apply:

- root ignores `ref=` and `branch=` on **catalog** lines — a catalog chooses
  which repository, never which version. Root's own list can still pin.
- root follows a local path only if it and every directory above it are owned
  by root and not writable by others.

## `catalog.manifest`

A catalog can describe itself in a `catalog.manifest`:

```ini
NAME=nova-catalog
DESCRIPTION=The Nova Network app catalog — open source, no accounts, no lock-in
```

nova shows `NAME` and `DESCRIPTION` in `nova catalog list` and in Nova Apps.

A signed catalog can move to another address: add `MOVED_TO=<new url>` to the
`catalog.manifest` at the old address, in a signed commit. nova follows if the
newest commit at the new address is signed by the same key, and changes the
address in your list of catalogs. Otherwise it stays where it is and says so,
also when the new repository has the name of another catalog you use.
Root's list is changed by root's part of nova, by the same rule.

## Running your own catalog

1. Create a git repository with an `apps.list` (and a `catalog.manifest`).
2. Add one line per app. Each app needs a `nova.manifest` and an
   `install.sh` — see [Writing an app](app-authors.md).
3. Push it, and tell people to run `nova catalog add <url>`.
4. Sign every commit with an SSH key, and push the commits as you made them.
   A pull request merged on GitHub's website gets a commit signed by GitHub,
   not by you, so nova would ignore it: merge locally and push instead.

   ```bash
   git config gpg.format ssh
   git config user.signingkey ~/.ssh/catalog-key
   git config commit.gpgSign true
   ```

   Your users' nova pins your key at the first signed commit it sees. From
   then on, an unsigned commit is ignored, so sign every one.

List one line per app, even if the app has a user part and a root part: the
app's manifest declares its parts.
