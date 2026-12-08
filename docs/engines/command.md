# `engine = "command"` — a consistent copy made by your own command

Some data cannot be backed up by simply reading its files while the program that owns them is
running: a database, a mail store, anything that keeps half-written state in several files. And on
ext4, xfs and friends there is no filesystem snapshot to freeze it.

The command engine runs **a command of yours** that makes a consistent copy (stop the service and
copy, `mysqldump`, `pg_dumpall`, an application's own export…) into an empty directory. keeper
keeps these copies like snapshots — with a retention policy — and [restic](restic.md) jobs read the
latest one with `from`, exactly as they would read a btrfs snapshot.

keeper knows nothing about the service. Your command does.

## When to use it

- A MySQL/MariaDB/PostgreSQL database: dump it, back up the dump.
- A mail server, a wiki, a chat server with an embedded database (RocksDB, SQLite, LMDB…): stop,
  copy, start.
- Anything else where "read the live files" would produce an inconsistent backup.

## How it works

On every run:

1. keeper creates an empty, root-only directory `dest/.<prefix>-YYYYMMDD-HHMM.partial`.
2. It runs `run` with `/bin/sh -c`, as root, passing that directory as `$1`. Your command puts the
   copy inside it.
3. **Only if the command exits 0** keeper writes the canary (see below) and renames the directory to
   `dest/<prefix>-YYYYMMDD-HHMM`. A command that fails or times out leaves nothing usable behind:
   the half-made directory is deleted and is never read by a backup.
4. Old copies are deleted according to `keep`.

A restic job with `from = "<this job>"` then binds the latest copy read-only **over `source`**, in a
private mount namespace. restic sees the path `source` with the copy's contents — the same path on
every run, whatever the copy is called.

So: **the command must reproduce, inside `$1`, the layout that restic expects to find at
`source`.** If `source = "/srv/db"` and the command writes `$1/all.sql`, restic backs up
`/srv/db/all.sql`.

## Setting it up

### Example 1: a MySQL/MariaDB dump (no downtime)

```toml
[[job]]
name   = "db-export"
engine = "command"
source = "/srv/db"                  # must exist; can be an empty directory used only as a mount point
prefix = "db"
dest   = "/srv/.db-copies"          # where the copies are kept (not inside source)
run    = "umask 077 && runuser -u postgres -- pg_dumpall > \"$1/all.sql\""
keep   = { last = 1 }               # the backups keep the history; one local copy is enough
every  = "1d"
at     = "03:20"

[[job]]
name     = "db-offsite"
engine   = "restic"
source   = ["/srv/db"]
from     = "db-export"
repo     = "rclone:remote:backups/db"
password = "/etc/keeper/restic.pass"
keep     = "cloud"
every    = "1d"
at       = "03:30"
```

```sh
sudo mkdir -p /srv/db /srv/.db-copies
sudo keeper validate
sudo keeper run db-export --dry-run
sudo keeper run db-export            # try it once by hand, then look inside /srv/.db-copies
sudo keeper install
```

### Example 2: stop a service, hardlink its files, start it again

For a store that is consistent only while stopped. With hardlinks (`cp -al`) the service is down
for a fraction of a second, whatever the size of the data. Put the logic in a script:

```bash
#!/bin/bash
# /usr/local/bin/freeze-myservice (root 0755)
set -eu
DATA=/var/lib/myservice
SVC=myservice
dest=${1:?usage: freeze-myservice <empty directory>}

systemctl is-active --quiet "$SVC" || { echo "$SVC is not running; not touching it" >&2; exit 1; }
trap 'systemctl start "$SVC"' EXIT      # start it again whatever happens
systemctl stop "$SVC"
cp -al "$DATA"/. "$dest"/
systemctl start "$SVC"
trap - EXIT
systemctl is-active --quiet "$SVC" || { echo "$SVC did not start again" >&2; exit 1; }
```

```toml
[[job]]
name   = "myservice-freeze"
engine = "command"
source = "/var/lib/myservice"
prefix = "myservice"
dest   = "/var/lib/.myservice-frozen"   # same filesystem as the data: hardlinks
run    = "/usr/local/bin/freeze-myservice \"$1\""
keep   = { last = 1 }
every  = "1d"
at     = "04:00"
```

A complete script of this kind is in [examples/freeze-service](../../examples/freeze-service).

Two rules for this pattern:

- **Restarting the service is the command's job**, with its own `trap`. keeper cannot promise to
  run anything afterwards if it is itself killed.
- **A hardlink is a copy only for files the service never rewrites in place.** Databases that only
  ever write new files and delete old ones (RocksDB, LevelDB, most LSM stores, maildir) are fine;
  SQLite, InnoDB, PostgreSQL and anything that updates files in place are **not** — the "copy"
  would change under the backup. Use a real copy (`cp -a`) or a dump for those. Hardlinks also need
  `dest` on the same filesystem as the data. Whatever you choose, test that a restore actually works
  (see [maintain](maintain.md) and the restore test of your application).

## Fields

| Field | Required | Meaning |
|---|---|---|
| `source` | yes | Absolute path where the restic jobs will see the copy. It must exist. |
| `prefix` | yes | Copies are named `<prefix>-YYYYMMDD-HHMM`. |
| `dest` | yes | Absolute path of the directory that keeps the copies. Must not be inside `source`. |
| `run` | yes | Shell command (`/bin/sh -c`, as root). `$1` is the empty directory to fill. |
| `keep` | yes | Retention policy (counts only). `{ last = 1 }` is usually enough. |

Plus the common job fields, see the [README](../../README.md#jobs). The default `timeout` is 1 hour;
a command that runs longer is killed (its whole process group) and the copy discarded.

The command runs with a clean environment (`PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin`,
`LC_ALL=C`), from `/`, with no terminal and stdin at `/dev/null`: it must never ask anything. Its
output goes to the job's log in `/var/lib/keeper/logs/<job>/`.

## What it deletes

Only directories in `dest` named exactly `<prefix>-YYYYMMDD-HHMM`, and never the one a backup is
reading at that moment (pinned). Leftover `.…partial` directories of a run that died are removed on
the next run. The age of a copy is the moment it was completed (the directory's modification time,
set by keeper), never its name.

## The canary

Before the copy is published, keeper writes `.keeper-canary` into it, at the place that corresponds
to the first `source` of every restic job reading it. If that fails, the copy is discarded and the
job fails with "does the command put the data where `source` expects it?". The canary is what the
[maintain](maintain.md) restore test later restores to prove the backup is readable.

## Troubleshooting

- **"command: exit N"** — look at the job's newest log in `/var/lib/keeper/logs/<job>/`: your
  command's output is there.
- **"'dest' must not be inside 'source'"** — the copy would end up inside the data it copies.
- **`keeper validate` says source does not exist** — create it; an empty directory is fine.
