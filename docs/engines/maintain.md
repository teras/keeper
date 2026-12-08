# `engine = "maintain"` — forget, prune, check and restore-test a repository

A backup you have never restored is a hope, not a backup. The maintain engine looks after one
restic repository: it deletes old snapshots (`forget`), reclaims their space (`prune`), reads the
data back to find corruption (`check`), and regularly **restores a real file** from the latest
snapshots to prove that restoring works.

## Where to run it

On the machine **where the repository lives**, reading it as a local path:

- it does not go through the network, so `check` reading gigabytes costs nothing;
- it lets the clients write through an **append-only** rest-server: they can add backups but never
  delete them, and only the server — which a compromised client cannot reach — cleans up.

For repositories that have no "home" of their own (a cloud bucket), run it on whichever host has
the credentials, with an `rclone:` repo.

```
laptop ──restic (append-only)──► NAS: /srv/restic/laptop ◄── maintain on the NAS
laptop ──restic──► cloud ◄── maintain (check + restore test) on any host with the rclone config
```

## Requirements

- `restic` ≥ 0.17, and `rclone` for `rclone:` repos.
- The repository password file (the same one the clients use).

## Setting it up

```toml
[keep.lan]
hourly  = 48
daily   = 14
weekly  = 4
monthly = 12

[[job]]
name         = "maintain-laptop"
engine       = "maintain"
repo         = "/srv/restic/laptop"                 # local path on this machine
password     = "/etc/keeper/restic.pass"
user         = "restic"                            # run restic as the owner of the repo files
forget       = [ { host = "laptop", tag = "home-nas", keep = "lan" } ]
prune        = true
check        = "1/15"                              # read 1/15 of the data per run, in turn
restore_test = "1w"                                # restore the canary once a week
every        = "1d"
at           = "04:00"
```

```sh
sudo keeper validate
sudo keeper run maintain-laptop --dry-run
sudo keeper install
```

A check-only job for a cloud repository (the clients forget and prune their own there):

```toml
[[job]]
name         = "check-cloud"
engine       = "maintain"
repo         = "rclone:cloud:restic/myhost"
password     = "/etc/keeper/restic.pass"
check        = "1/15"
restore_test = "1w"
restore      = [ { host = "laptop", tag = "home-cloud" }, { host = "server", tag = "db-offsite" } ]
every        = "1d"
at           = "05:00"
retry        = "1h"
```

## Fields

| Field | Required | Meaning |
|---|---|---|
| `repo` | yes | The repository: a local path (preferred), or `sftp:`/`rclone:`/`rest:` like the [restic](restic.md) engine. |
| `password` | yes | Absolute path of the repository password file. |
| `user` | no | Run restic as this user instead of root. Use it for a local repository owned by a normal user (for example the one a rest-server writes as), so that files restic creates stay owned by that user. Not for `rclone:`/`sftp:` repos: the user could not read keeper's root-only config and key. |
| `forget` | * | A list of `{ host = "…", tag = "…", keep = … }`: for each (host, job name) pair, forget with that policy. |
| `prune` | * | `true`: `restic prune` after the forgets (only if they all succeeded). **Exactly one job per repository** may prune. |
| `check` | * | `"1/N"`: every run does a full structure check plus reads one of N data subsets, the next one each run — the whole repository is read every N runs. |
| `restore_test` | * | How often to run the restore test (`1w`, `3d`…). |
| `restore` | no | Which snapshots to restore-test: a list of `{ host, tag }`. Defaults to the groups of `forget`. |

\* At least one of `forget`, `prune`, `check`, `restore_test` is required.

Plus the common job fields, see the [README](../../README.md#jobs). The default `timeout` is 12
hours. Maintain jobs are in the queue `backup` by default: they wait for any running backup on the
same host to finish (see `queue` in the [README](../../README.md#jobs)).

## The restore test

Every restic job made by keeper writes a small `.keeper-canary` file (a time stamp, random bytes
and a checksum) into its first source right before the backup. The restore test takes the
**latest snapshot of each `restore` group**, restores that file with `restic dump`, and checks that:

- its checksum is intact;
- it is not newer than the snapshot (that would mean something is badly wrong);
- it was written no more than two days before the snapshot (a stale canary means the backup is
  reading something that no longer changes — a stale snapshot, a wrong mount).

If any group fails, the job fails. `check` alone cannot prove this: it verifies that the data is
intact, not that the snapshot you would restore contains what you think it does.

The test needs snapshots made by keeper (because of the canary). For groups of snapshots made by
other tools it fails with "no .keeper-canary in snapshot".

## When `check` finds damage

If `restic check` reports damaged or missing packs, keeper writes a ready-made repair script to
`/var/lib/keeper/repair/<job>-YYYYMMDD-HHMM.sh` and mentions it in the job's message. Run it as
root: it shows which files are affected and **asks before changing anything**; then it runs
`restic repair packs`, `restic repair snapshots --forget` and `prune`. The next backups add back
what was lost.

## Troubleshooting

- **"restore test …: no snapshots"** — the host/tag pair is wrong, or that job has never backed up
  to this repository. `restic snapshots` shows what is there.
- **"canary is stale"** — the backup reads a snapshot that is not being refreshed, or the canary
  directory is not what restic backs up. Look at the backup job's log.
- **Repository locked** — keeper runs `restic unlock` first (it removes only locks whose process
  is gone; this needs roughly synchronised clocks) and waits up to an hour for live locks.
