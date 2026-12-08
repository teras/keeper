# `engine = "disk"` — free space and disk health

Watches one filesystem or one ZFS pool: how full it is, how fast it is filling up, whether the
devices report errors, and whether a scrub has run recently and found nothing. Backups fail in
boring ways — a full disk is the most common — and this is the job that sees it coming.

## What it checks

| | Any filesystem (`path`) | btrfs (`path` on btrfs) | ZFS (`pool`) |
|---|---|---|---|
| Used space vs. `warn`/`crit` (percent) | ✓ | ✓ | ✓ |
| Free space vs. `warn_free`/`crit_free` | ✓ | ✓ | ✓ |
| Growth trend | ✓ | ✓ | ✓ |
| Device error counters | | `btrfs device stats` | pool health (`ONLINE` or not) |
| Last scrub: when, and errors found | | `btrfs scrub status` | `zpool status` |

The result is **red** for a crossed `crit` threshold, device errors, a pool that is not `ONLINE`,
or a scrub that found errors; **yellow** for a crossed `warn` threshold, a scrub older than
`scrub_max_age`, or no scrub found at all.

**keeper does not run the scrub** — that is the system's job — it checks that it happened. Enable
it once:

```sh
# btrfs (the instance is the escaped mountpoint: "-" for /, "home" for /home)
sudo systemctl enable --now btrfs-scrub@home.timer
# ZFS: most distributions ship a monthly scrub timer or cron job; e.g.
sudo systemctl enable --now zfs-scrub-monthly@tank.timer
```

## Setting it up

```toml
[[job]]
name          = "disk-home"
engine        = "disk"
path          = "/home"
every         = "15m"
warn          = "80%"
crit          = "90%"
scrub_max_age = "45d"

[[job]]
name      = "disk-root"
engine    = "disk"
path      = "/"
every     = "15m"
warn_free = "40G"                   # on a small disk, absolute limits say more than percentages
crit_free = "15G"

[[job]]
name          = "disk-tank"
engine        = "disk"
pool          = "tank"              # a ZFS pool: size and health from zpool
every         = "15m"
warn          = "80%"
crit          = "90%"
scrub_max_age = "45d"
```

```sh
sudo keeper validate
sudo keeper run disk-home
keeper status
```

## Fields

| Field | Required | Meaning |
|---|---|---|
| `path` | one of | Absolute path on the filesystem to watch. |
| `pool` | one of | Name of a ZFS pool. |
| `warn`, `crit` | * | Used space as a percentage, e.g. `"80%"`. `warn` must be below `crit`. |
| `warn_free`, `crit_free` | * | Free space, e.g. `"40G"`, `"500M"`, `"2T"` (binary units). `warn_free` must be above `crit_free`. |
| `scrub_max_age` | no | Warn when the last scrub is older than this (`45d`). btrfs and ZFS only. |

\* At least one threshold is required.

Plus the common job fields, see the [README](../../README.md#jobs). The default `timeout` is 2
minutes. A disk job is never held back by a running backup.

"Free" is what a normal user can still write, like `df` shows it: blocks reserved for root do not
count as free.

## The growth trend

Every run stores at most one usage sample per hour, for 30 days. From these keeper computes the
growth per day as the **median** of the day-to-day changes over the last week (once at least three
days are known). A one-off jump — a first backup, a big download, a cleanup — moves a single day
and is ignored; a steady growth, even one that happens all at once every night, is not.

The trend is part of the job's status. The [watch](watch.md) turns it into a warning when the disk
is predicted to be full **within 30 days**.

## A useful side effect

A disk job every 15 minutes is also the host's heartbeat: every run updates the status and pushes
it to the watch. A host whose only jobs run once a day would otherwise look silent to the watch for
most of the day.
