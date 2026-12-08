# `engine = "zfs"` — snapshots of a ZFS dataset

Takes a ZFS snapshot of one dataset on a schedule and destroys the old ones according to a
retention policy. Same idea as the [btrfs](btrfs.md) engine, for ZFS.

## When to use it

- Your data lives on a ZFS dataset and you want point-in-time copies of it.
- A classic use: protect the directory that **holds your backup repositories**. If something
  (a bug, a mistaken `prune`, ransomware on a client) damages a restic repo, a snapshot of the
  dataset from yesterday still has it as it was. Keep these few and short-lived: after a `prune`
  the snapshots hold on to the deleted data until they expire.

## Requirements

- The `zfs` command (OpenZFS).
- The dataset must exist (`zfs list <dataset>`).

## Setting it up

```toml
[[job]]
name    = "snap-backup"
engine  = "zfs"
dataset = "tank/backup"            # the dataset, not its mountpoint
prefix  = "keeper"                 # snapshots: tank/backup@keeper-YYYYMMDD-HHMM (local time)
every   = "1d"
at      = "03:00"
keep    = { daily = 7, weekly = 4 }
```

```sh
sudo keeper validate
sudo keeper run snap-backup --dry-run
sudo keeper install
```

## Fields

| Field | Required | Meaning |
|---|---|---|
| `dataset` | yes | The dataset to snapshot, e.g. `tank/home`. Only this dataset, not its children. |
| `prefix` | yes | Snapshots are named `<dataset>@<prefix>-YYYYMMDD-HHMM`. |
| `keep` | yes | A retention policy (counts only: `last`, `hourly`, `daily`, `weekly`, `monthly`, `yearly`). |

Plus the common job fields, see the [README](../../README.md#jobs). The default `timeout` is 5
minutes.

## What it deletes

Only snapshots **of this dataset** (not of its children) whose name is exactly
`<prefix>-YYYYMMDD-HHMM`. Age comes from the snapshot's `creation` property, never from its name.
Retention follows the same rules as `restic forget` (newest first, one per hour/day/ISO
week/month/year bucket, newest always kept). Snapshots you make by hand with another name are never
touched.

## Restoring

Every ZFS snapshot is visible read-only under `<mountpoint>/.zfs/snapshot/<name>/`:

```sh
ls /tank/backup/.zfs/snapshot/
cp -a /tank/backup/.zfs/snapshot/keeper-20260925-0300/some/file /tank/backup/some/file
```

or roll the whole dataset back with `zfs rollback` (destroys everything newer — read its manual
first).

## Limits

- A restic job cannot read from a ZFS snapshot with `from` (only `btrfs` and `command` jobs can be
  used there).
- Recursive snapshots (`zfs snapshot -r`) are not supported; make one job per dataset.
