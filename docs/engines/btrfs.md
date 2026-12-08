# `engine = "btrfs"` — read-only snapshots of a btrfs subvolume

Takes a read-only snapshot of one btrfs subvolume on a schedule and deletes the old ones according
to a retention policy. It is the cheapest safety net there is: a snapshot takes a fraction of a
second, costs no space until files change, and lets you copy back a file you deleted or broke an
hour ago.

It also serves a second purpose: a [restic](restic.md) job can read its **latest snapshot** instead
of the live files (`from = "<this job>"`), so the backup sees a frozen, consistent tree instead of
files changing under it.

## When to use it

- Your `/home` (or `/`, or any data) lives on a btrfs subvolume and you want hourly/daily
  point-in-time copies on the same disk.
- You back up a btrfs subvolume with restic and want the backup to be consistent.

A snapshot is **not a backup**: it lives on the same disk. Pair it with a restic job.

## Requirements

- `btrfs-progs` (the `btrfs` command).
- `source` must be the mountpoint of a btrfs **subvolume** (check with
  `btrfs subvolume show /home`).
- `dest` must be a directory on the **same btrfs filesystem** (a snapshot cannot cross
  filesystems) and must already exist (`keeper validate` checks it).

## Setting it up

1. Pick a place for the snapshots on the same filesystem, for example a dedicated subvolume:

   ```sh
   sudo btrfs subvolume create /snapshots        # or any directory on the same filesystem
   sudo mkdir -p /snapshots/auto
   ```

   A snapshot does **not** include nested subvolumes. That is useful: make things you never want
   in a snapshot (`~/.cache`, VM images, container storage) subvolumes of their own and they stay
   out automatically.

2. Add a retention policy and the job to `/etc/keeper/keeper.toml`:

   ```toml
   [keep.snap]
   hourly = 48          # one per hour for the last 48 hours
   daily  = 14          # one per day for the last 14 days

   [[job]]
   name   = "snap-home"
   engine = "btrfs"
   source = "/home"                 # mountpoint of the subvolume
   prefix = "@home"                 # snapshots are called @home-YYYYMMDD-HHMM (local time)
   dest   = "/snapshots/auto"
   every  = "1h"
   keep   = "snap"
   ```

3. Check it, preview it, install it:

   ```sh
   sudo keeper validate
   sudo keeper run snap-home --dry-run     # prints the exact btrfs commands and what it would delete
   sudo keeper install                     # writes and enables keeper@snap-home.timer
   ```

## Fields

| Field | Required | Meaning |
|---|---|---|
| `source` | yes | Absolute path: the mountpoint of the subvolume to snapshot. |
| `prefix` | yes | Snapshot name prefix. Snapshots are named `<prefix>-YYYYMMDD-HHMM`. |
| `dest` | yes | Absolute path of the directory that holds the snapshots. |
| `keep` | yes | A retention policy: the name of a `[keep.<name>]` section or an inline table. Only the counts (`last`, `hourly`, `daily`, `weekly`, `monthly`, `yearly`) are allowed; `within*` is restic-only. |

Plus the common job fields (`name`, `engine`, `every`, `at`, `max_age`, `timeout`, `retry`), see
the [README](../../README.md#jobs). The default `timeout` is 5 minutes.

## What it deletes — and what it never touches

Retention works like `restic forget`: snapshots are sorted newest first, and each rule keeps the
newest snapshot of each of its N most recent hours/days/ISO weeks/months/years (local time). The
newest snapshot is always kept. Age comes from the snapshot's btrfs creation time, never from its
name.

A snapshot is deleted **only** if all of these hold:

- it is inside `dest` and its name is exactly `<prefix>-YYYYMMDD-HHMM`;
- it is a read-only btrfs snapshot (it has a parent UUID and the `readonly` flag);
- no backup is reading it at that moment (every restic job pins the snapshot it reads with a lock
  in `dest/.pins/`; a pinned snapshot is kept and deleted on a later run).

Anything else in `dest` — your own manual snapshots, other files, a writable subvolume that happens
to have a matching name — is left alone and mentioned in the log as "not touching". Keep manual
snapshots in a different directory, or give them a different prefix, and keeper will never delete
them.

## Using it with restic (`from`)

```toml
[[job]]
name   = "home-offsite"
engine = "restic"
source = ["~"]              # must be inside the source of snap-home (/home)
from   = "snap-home"
# …repo, password, every…
```

The restic job binds its sources from the newest snapshot read-only over the live ones in a private
mount namespace (only restic sees them; the rest of the system keeps seeing the live `/home`). restic therefore records the
same paths as always, but reads a frozen tree. If the latest snapshot is missing or older than the
snapshot job's `every`, the restic job takes a fresh snapshot itself first, so the order in which
the timers fire does not matter. See [restic.md](restic.md).

A snapshot whose `source` holds keeper's config (a snapshot of `/`) is also where the description
of the machine for a rebuild goes: keeper writes `<config dir>/sysinfo/` right before taking it,
so a backup of `/etc` that reads the snapshot carries it ([recovery](../recovery.md)).

Right before each snapshot, keeper writes a small `.keeper-canary` file into the first `source` of
every restic job that reads from this job. The [maintain](maintain.md) job later restores it from
the repo to prove that restoring works.

## Restoring from a snapshot

Snapshots are plain read-only directories: copy the file back.

```sh
ls /snapshots/auto/
cp -a /snapshots/auto/@home-20260926-1400/alice/Documents/report.odt ~/Documents/
```

To roll back a whole subvolume, boot from a live system and replace the subvolume with a writable
snapshot of the one you want (`btrfs subvolume snapshot <ro-snapshot> <new>`) — keeper does not do
this for you.

## Troubleshooting

- **`ERROR: not a subvolume`** — `source` is a plain directory, not the mountpoint of a subvolume.
- **`Invalid cross-device link`** — `dest` is on another filesystem.
- **"snapshot … already exists, skipping"** — normal once a year, when the clock goes back at the
  end of daylight saving time and the same local minute happens twice.
- **"in use, kept for now"** — a backup was reading that snapshot; it will be deleted next time.
