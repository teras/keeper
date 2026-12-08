# keeper

Snapshots, backups, verification and monitoring for Linux machines, driven by **one config file
per host**.

keeper does not replace restic, btrfs or zfs — it drives them. What it adds is everything around
the backup that decides whether you can trust it:

- **It never waits for anyone.** No password prompts, no keyring, no ssh-agent, a timeout on every
  command. A job either finishes or fails; it never hangs at 3 a.m. waiting for input.
- **Silence is an alarm.** Every job has a `max_age`: if it has not *succeeded* for that long, it is
  red — whether it failed, hung, or its timer quietly stopped firing.
- **Backups read frozen data.** A backup can read the latest btrfs snapshot, or a consistent copy
  made by your own command (a database dump, a stopped service), instead of files that change while
  they are being read.
- **Restores are tested.** A small canary file goes into every backup and is regularly restored
  from the repository — `restic check` alone does not prove you can get your files back.
- **It only deletes what it made.** Snapshots with its own names, restic snapshots with its own
  host and tag. Everything that deletes has a `--dry-run` that prints the exact commands.
- **A typo is an error.** An unknown key, a missing file, a contradiction: `keeper validate` refuses
  the config. A backup tool that silently ignores a typo is a backup tool that silently does not
  back up.
- **Someone is watching.** One host (a small VPS is ideal) collects the status of all the others
  and mails you — only when something changes — plus a daily report whose absence is itself a
  signal.

keeper is **not a daemon**: `keeper install` turns the config into one systemd timer per job, and
each timer runs `keeper run <job>`, which does its work, records the result and exits.

## Is it for you?

It is, if you:

- run Linux with **systemd**, as root on each machine you want to protect;
- use (or want to use) **restic** for backups — to a disk, a NAS, a server over sftp, or any cloud
  rclone supports;
- have btrfs or ZFS and want scheduled snapshots with a retention policy (optional);
- look after a few machines — a workstation, a NAS, a server or two — and want one place that tells
  you when any of them stops backing up.

It is probably not for you if you need Windows or macOS, a GUI to configure backups, or backups
without root access.

## The pieces (engines)

Every job in the config has an `engine`. Each engine has its own guide, written for someone who
has never used it:

| Engine | What it does | Guide |
|---|---|---|
| `btrfs` | Read-only snapshots of a btrfs subvolume, with retention. | [docs/engines/btrfs.md](docs/engines/btrfs.md) |
| `zfs` | Snapshots of a ZFS dataset, with retention. | [docs/engines/zfs.md](docs/engines/zfs.md) |
| `command` | A consistent copy of something that cannot be read while it runs (a database, a mail store), made by a command of yours and kept like a snapshot. | [docs/engines/command.md](docs/engines/command.md) |
| `restic` | Encrypted, deduplicated backups to a local disk, a rest-server, sftp or rclone (OneDrive, B2, …), optionally from a frozen snapshot. | [docs/engines/restic.md](docs/engines/restic.md) |
| `maintain` | `forget` / `prune` / `check` and a restore test of one repository, run where the repository lives. | [docs/engines/maintain.md](docs/engines/maintain.md) |
| `disk` | Free space (thresholds and growth trend) and health (device errors, scrubs). | [docs/engines/disk.md](docs/engines/disk.md) |
| `smart` | SMART health of every disk of the host: failing verdicts, bad sectors, new reallocations, failed self-tests. | [docs/engines/smart.md](docs/engines/smart.md) |
| `check` | Are the services up: systemd units, web pages, ports and certificates, commands of your own, the kernel's errors; critical ones go to Pushover. | [docs/engines/check.md](docs/engines/check.md) |
| `watch` | The guardian: collects every host's status, mails / Pushover on change, writes a status page. | [docs/engines/watch.md](docs/engines/watch.md) |

There is also a KDE Plasma widget that shows the state of the local host and of the watch:
[plasmoid/README.md](plasmoid/README.md).

A typical setup of three machines:

```
 workstation                     NAS                              VPS
 ───────────                     ───                              ───
 btrfs  snap-home   (hourly)     maintain  (forget/prune/check/   watch  (every 15')
 restic → NAS       (hourly)               restore test of the    maintain of its own repo
 restic → cloud     (daily)                workstation's repo)    command: database dump
 disk               (15')        zfs snapshots of the repos       restic → cloud
                                 restic → cloud                   disk
                                 disk
        └────────────── status pushed over sftp ──────────────►  mails you
```

Complete configurations for these three roles are in [examples/](examples/):
[`workstation.toml`](examples/workstation.toml), [`nas.toml`](examples/nas.toml),
[`vps.toml`](examples/vps.toml) (with the watch).

## Requirements

- Linux with systemd; root on every host.
- `restic` ≥ 0.17 for the restic and maintain engines.
- `rclone` (≥ 1.70 recommended) for `rclone:` repositories.
- `btrfs-progs` / `zfs` as needed.
- `openssh` (sftp) for pushing the status and for `sftp:` repositories.
- `curl` for SMTP and Pushover (watch host only), and for `http` checks.
- `openssl` and `bash` for `tls` and `tcp` checks.
- `findmnt` (util-linux).
- A persistent systemd journal (`/var/log/journal`), only for the check engine's `kernel_errors`.
- polkit, only if you want the widget's "run now" buttons.

To build: [Nim](https://nim-lang.org) 2.x and the `cligen` and `parsetoml` packages, and a C
compiler for the static libsodium that `scripts/sodium.sh` builds (kits, see
[docs/recovery.md](docs/recovery.md)).


## Building and installing

```sh
nimble install cligen parsetoml
scripts/sodium.sh             # once: target/sodium/lib/libsodium.a (sha256-pinned tarball)
make local                    # → target/keeper, a static binary
```

(Without `make`: `nim c -d:release --opt:size --passL:-static -o:target/keeper keeper.nim`.)

The binary is static and has no run-time dependencies of its own: copy it to every host. Then, on
each host:

```sh
sudo install -d -m 0700 /etc/keeper
sudoedit /etc/keeper/keeper.toml     # see "Quick start" below
sudo chmod 600 /etc/keeper/keeper.toml

sudo ./keeper validate                         # check the config first
sudo ./keeper install --dry-run                # show the units it would write, change nothing
sudo ./keeper install
```

`install` copies the binary to `/usr/local/bin/keeper` (root 0755 — root must never run a binary a
normal user can replace), writes one `keeper@<job>.service` and one `keeper@<job>.timer` per job
into `/etc/systemd/system`, writes the polkit rule `/etc/polkit-1/rules.d/50-keeper.rules` (so
that `user` can start jobs from the widget), and enables the timers. Run it again after every
change to the config: units that no longer match a job are removed; files keeper did not generate
are never touched.

## Quick start: one machine

The smallest useful setup: hourly snapshots of `/home` on btrfs, a daily encrypted backup of the
home directory to the cloud, and a disk check. Each step is explained in the engine guides.

```sh
# the repository password — keep a copy in your password manager!
sudo sh -c 'umask 077; openssl rand -base64 32 > /etc/keeper/restic.pass'
# a cloud remote in keeper's own rclone config
sudo rclone config --config /etc/keeper/rclone.conf
# the repository, once
sudo RESTIC_PASSWORD_FILE=/etc/keeper/restic.pass RCLONE_CONFIG=/etc/keeper/rclone.conf \
     restic -r rclone:mycloud:backups/myhost init
# a place for the snapshots, on the same btrfs filesystem as /home; as a subvolume of its
# own it stays out of the snapshots of /home
sudo btrfs subvolume create /home/.snapshots
```

`/etc/keeper/keeper.toml`:

```toml
host = "myhost"                  # recorded with every backup
user = "alice"                   # `~` means /home/alice; may start jobs from the widget

[keep.snap]
hourly = 48
daily  = 7

[keep.cloud]
within_daily   = "30d"
within_monthly = "1y"

[excludes.home]
caches   = true
paths    = [ "~/.cache", "~/Downloads", "~/.local/share/Trash" ]
patterns = [ "node_modules", "__pycache__" ]

[[job]]
name   = "snap-home"
engine = "btrfs"
source = "/home"
prefix = "home"
dest   = "/home/.snapshots"
every  = "1h"
keep   = "snap"

[[job]]
name     = "home-cloud"
engine   = "restic"
source   = ["~"]
from     = "snap-home"           # read the latest snapshot, not the live files
excludes = "home"
repo     = "rclone:mycloud:backups/myhost"
password = "/etc/keeper/restic.pass"
every    = "1d"
at       = "13:00"
retry    = "1h"
keep     = "cloud"
prune    = true

[[job]]
name   = "check-cloud"
engine = "maintain"
repo   = "rclone:mycloud:backups/myhost"
password     = "/etc/keeper/restic.pass"
check        = "1/15"
restore_test = "1w"
restore      = [ { host = "myhost", tag = "home-cloud" } ]
every  = "1d"
at     = "15:00"

[[job]]
name  = "disk-home"
engine = "disk"
path  = "/home"
every = "15m"
warn  = "80%"
crit  = "90%"
```

```sh
sudo keeper validate
sudo keeper run snap-home home-cloud     # the first backup, by hand
sudo keeper install
keeper status
```

To be told when something goes wrong, add a watch host: [docs/engines/watch.md](docs/engines/watch.md).

## Commands

```
keeper run <job…> [-c FILE] [-d]    run jobs now (what the timers do)
keeper status      [-c FILE] [--json]
keeper list        [-c FILE]
keeper validate    [-c FILE]
keeper install     [-c FILE] [-d]
keeper uninstall   [-c FILE] [-d]
keeper kit         [-c FILE]          write this host's kit
keeper kit-key     [--verify]         make (or check) the identity that opens the kits
keeper recover     <URL> [--rehearsal] [--system-tools]
```

Everywhere: `-c/--config` (default `/etc/keeper/keeper.toml`), `-d/--dry-run`. Full help with
`keeper --help`, `keeper run --help`, `keeper help` (comprehensive), `keeper --version`.

**`run`** — needs root (except with `--dry-run`). Takes several job names. With `--dry-run` it
prints the exact commands, and what would be deleted, without changing anything. One run at a time
per job (flock): if it is already running the result is `busy`. The jobs of a `queue` also run one
at a time: one that finds its queue taken waits for it (up to a day), shown as `waiting for <job>`;
the wait is not part of its duration or timeout. By default `restic` and `maintain` jobs share the
queue `backup`, and snapshots, `command`, `disk`, `smart`, `check` and `watch` are in none: they
never wait. Exits 1 if a job ended as anything other than `ok`, `warning` or `busy`.

**`status`** — the state of every job on this host, coloured on a terminal (piped, a `COLOR`
column is added instead). `status.json` is world-readable, so this works as a normal user too.
Exits 1 if anything is red.

**`list`** — which jobs exist, with which engine, when they run, plus `max_age`, `timeout`, `retry`.

**`validate`** — checks the config and that the files it refers to exist (sources, destinations,
repos, passwords, keys), and that the passwords are not readable by others. Exits 1 on any problem.

**`uninstall`** — disables and removes only the units keeper generated, plus the polkit rule.
State, logs, snapshots and repos are left alone.

**`kit`**, **`kit-key`**, **`recover`** — disaster recovery: [docs/recovery.md](docs/recovery.md).

### Colours

`grey` has not run yet (still inside its grace period), `green` fine, `yellow` a warning or a job
running for longer than its `max_age`, `red` a failure or no success for longer than `max_age`. A
job that runs long is never killed before its `timeout` — it turns yellow.

## Configuration

Location: `/etc/keeper/keeper.toml` (TOML). The secrets live next to it: `*.pass`, `rclone.conf`,
`ssh/{id_ed25519,known_hosts}` — **all `root 0600`** (`validate` checks the ones the config uses).
keeper has its own identity there and never uses anything from a user's session.

### Top level

```toml
host      = "myhost"          # also passed as `restic --host`
user      = "alice"           # for expanding `~`, and for the polkit rule
state_dir = "/var/lib/keeper" # default
cache_dir = "/var/cache/keeper"
```

**Durations**: `90s`, `15m`, `3h`, `45d`, `1w`, or combinations (`1d12h`). Here `m` means minutes.
In the `within*` policies restic's own grammar applies (`7d`, `4m` = months, `2y`).
**Sizes**: `40G`, `500M`, `2T` (binary units).

### Retention policies

Named, so they are not written twice:

```toml
[keep.snap]
hourly = 48
daily  = 14

[keep.cloud]
within_hourly  = "7d"
within_daily   = "30d"
within_monthly = "2y"
```

Fields: `last`, `hourly`, `daily`, `weekly`, `monthly`, `yearly` (counts, used both for snapshot
retention and for `restic forget`) and `within`, `within_hourly`, `within_daily`, `within_weekly`,
`within_monthly`, `within_yearly` (restic only). Use them with `keep = "snap"`, or as a short
inline `keep = { daily = 7, weekly = 4 }` on a single line (TOML 1.0 does not allow a multi-line
inline table). An empty policy is an error — it would keep nothing.

The semantics are restic's: snapshots are sorted newest first, and each rule keeps the newest
snapshot of each of its N most recent hours / days / ISO weeks / months / years. The newest
snapshot is always kept.

### Excludes

```toml
[excludes.home]
caches   = true                       # --exclude-caches (CACHEDIR.TAG)
paths    = [ "~/.cache", "~/Downloads" ]
patterns = [ "*.pyc", "node_modules" ]
```

`paths` takes absolute paths or paths starting with `~`, `patterns` takes bare names or patterns
that match at any depth — the other way round is an error. Braces (`{a,b}`) are expanded here,
since restic does not understand them. restic jobs ask for the lists by name: `excludes = "home"`
(or a list of names). See [restic.md](docs/engines/restic.md#excludes).

### Pushing the status

```toml
[push]
target = "sftp://sftp-nas@watch.example.org:22//var/lib/keeper/inbox"   # this host's own account there
probe  = { laptop = "192.0.2.20" }  # optional
```

After every state change `status.json` is uploaded to the watch host with keeper's own key, and the
watch's heartbeat is fetched back. `probe` lets the watch tell a machine that is asleep from one
that is stuck. Details, and the `[watch]` section of the watch host:
[docs/engines/watch.md](docs/engines/watch.md).

### Jobs

Every job is a `[[job]]`. Fields common to all engines:

| Field | Meaning |
|---|---|
| `name` | required, `a-z 0-9 - _`; becomes the unit name and the log directory |
| `engine` | `btrfs`, `zfs`, `command`, `restic`, `maintain`, `disk`, `smart`, `check`, `watch` |
| `every` | required, one of `5m 10m 15m 30m 1h 2h 3h 4h 6h 12h 1d 1w` |
| `at` | required for `1d` (`"10:00"`) and `1w` (`"Mon 10:00"`), rejected otherwise |
| `max_age` | when it turns red; defaults to `3 × every`, and `1.5 × every` for daily and weekly jobs. A run stopped by a shutdown (`interrupted`) is not a failure: only this age counts |
| `timeout` | defaults: btrfs/zfs 5m, disk/watch/check 2m, smart 5m, command 1h, restic/maintain 12h |
| `queue` | jobs with the same queue run one at a time, jobs of different queues side by side; a name of your choice, nothing to declare. Default: `backup` for restic and maintain, none for the rest |
| `retry` | retry this often after a failure (must be shorter than `every`); the page shows a pending retry as "next". The watch reports a failure only if the retry fails too |
| `needs` | other hosts (as the watch knows them) the job cannot work without, e.g. the host of its repository: while one of them is down, the watch reports that host, not the job's failures. See [docs/engines/watch.md](docs/engines/watch.md#jobs-that-need-another-host) |

The engine-specific fields are in each engine's guide.

The allowed `every` values are the ones that translate cleanly into `OnCalendar`. The timers are
`Persistent=true`: a job missed because the machine was off runs at boot. Daily and weekly timers
get up to 10 minutes of random delay. A timer that fires while its job is still running, or still
waiting for its queue, does not queue another run: a job held back for hours runs once when the
queue is free, not once per missed tick. restic and maintain jobs run with `Nice=10` and idle I/O
priority.

## What it writes where

| Path | What |
|---|---|
| `/var/lib/keeper/state/<job>.json` | one job's state (written only by that job) |
| `/var/lib/keeper/status.json` | the whole picture, world-readable — read by `status`, the widget and the push |
| `/var/lib/keeper/logs/<job>/YYYYMMDD-HHMMSS.log` | one log per run, kept 30 days (always the newest 20) |
| `/var/lib/keeper/locks/` | one flock per job, one per pinned snapshot, and `queue-<name>.lock` per queue (holds the name of the job running) |
| `/var/lib/keeper/repair/` | repair scripts written when `check` finds damage |
| `/var/cache/keeper` | restic's cache, outside the snapshots |
| `/var/lib/keeper/kit/<host>.age`, `.fp` | the kit and its fingerprint (with a `[kit]`) |
| `/etc/keeper/sysinfo/` | packages, pools, disks: written before every backup of `/etc`, for a rebuild |

When a job fails, its newest log is the first place to look: it has every command keeper ran and
everything the tool printed.

## Restoring

You never need keeper to restore — only restic (or btrfs/zfs), the repository password and, for
clouds, the rclone config. Keep those somewhere **outside** the machines you back up, with a
written-down restore plan. See each engine's guide.

For the day every disk is gone: kits (everything one host needs, encrypted, kept off-site) and
`keeper recover`, which restores from them on any live Linux or rebuilds a fresh machine as the
host — [docs/recovery.md](docs/recovery.md).

## Development

```sh
make local                 # build
scripts/test.sh            # all tests (needs restic; the mount namespace test uses `unshare -r`, no root)
```

Layout: `keeper.nim` the commands (cligen), `src/config.nim` loading and full validation of the
config, `src/jobs.nim` the life of one run (lock, log, state), `src/runner.nim` running external
commands, `src/engines/` one module per engine, `src/systemd.nim` the units and the polkit rule,
`src/state.nim` and `src/health.nim` state and colours, `src/engines/watch.nim`, `src/page.nim`
and `src/push.nim` the guardian, the page and the push.

## License

Copyright 2026 Panayotis Katsaloulis. Licensed under the [Apache License, Version 2.0](LICENSE).
