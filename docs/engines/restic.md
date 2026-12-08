# `engine = "restic"` — encrypted, deduplicated backups

Runs `restic backup` of one or more paths into a restic repository: a local disk, a
[rest-server](https://github.com/restic/rest-server) on your LAN, any machine you can reach over
sftp, or any cloud [rclone](https://rclone.org) supports (OneDrive, Backblaze B2, Google Drive, S3,
…). Optionally it also runs `forget`/`prune` on its own snapshots.

keeper does not reimplement anything: restic does the backup. keeper adds what a scheduled backup
needs to be trustworthy — it never waits for a password, reads from a frozen snapshot if you want,
only ever forgets its own snapshots, keeps backups from running at the same time, and turns red
when a backup has not succeeded for too long.

## When to use it

Every copy of your data that should survive the loss of the disk or the machine. The usual layout
is one restic job per destination, all reading the same source:

```
~ ──► home-nas      rest-server on the NAS, every hour
  └─► home-cloud    OneDrive via rclone, every day
```

## Requirements

- `restic` ≥ 0.17 on the host.
- `rclone` for `rclone:` repos (≥ 1.70 recommended; keeper warns with anything older, because old
  rclone versions produce misleading errors on some backends).
- `openssh` for `sftp:` repos.
- An existing, initialised repository (keeper never creates one — see below).

## Setting it up, step by step

### 1. The repository password

All secrets live in `/etc/keeper`, owned by root, mode 0600. keeper runs as root and never uses a
keyring, an agent or your personal `~/.config`.

```sh
sudo install -d -m 0700 /etc/keeper
sudo sh -c 'umask 077; openssl rand -base64 32 > /etc/keeper/restic.pass'
```

**Store a copy of this password somewhere safe outside the machine** (a password manager). Without
it the backups are unreadable — that is the point of the encryption.

### 2. Reaching the repository

Pick one of the four kinds of `repo`:

**A local path** (a second disk, a USB disk, a NAS share mounted locally):

```toml
repo = "/mnt/backup/restic"
```

**sftp** — any machine with an SSH account. keeper uses its own key, never yours:

```sh
sudo install -d -m 0700 /etc/keeper/ssh
sudo ssh-keygen -t ed25519 -N "" -C "keeper@$(hostname)" -f /etc/keeper/ssh/id_ed25519
# record the server's host key (use -p for a non-standard port)
sudo sh -c 'ssh-keyscan -p 22 backup.example.org > /etc/keeper/ssh/known_hosts'
sudo cat /etc/keeper/ssh/id_ed25519.pub     # the server lets this key in, see below
```

On the server, let the key in as an account that can only do sftp, closed in a directory of its
own, as for the [watch's inbox](watch.md#1-on-the-watch-host-the-inbox-and-the-page): a key
merely restricted to sftp in a normal account can still rewrite that account's `authorized_keys`
and get a shell, and delete anything the account owns. The repo then lives inside the chroot,
open only to the accounts of the hosts that write to it, through a group:

```sh
sudo useradd --system --user-group --home-dir / --shell /usr/sbin/nologin restic   # owns the repo
sudo usermod -aG restic sftp-myhost
sudo install -d -m 0755 /srv/sftp/backups
sudo install -d -m 2770 -o restic -g restic /srv/sftp/backups/myhost   # setgid: new files stay in the group
```

The client names it as sftp sees it:

```toml
repo = "sftp://sftp-myhost@backup.example.org:22//backups/myhost"   # // = absolute path, in the chroot
```

A `maintain` job on the server itself names the real path and runs as the owner
(`user = "restic"`).

ssh runs with `BatchMode=yes`: if the key or host key is wrong, the job fails at once instead of
waiting for a password.

**rest-server** — the fastest option on a LAN, and the safest: run it with `--append-only` and the
client can add backups but **cannot delete anything**, not even if it is compromised. Maintenance
(`forget`, `prune`, `check`) then runs on the server itself with a [maintain](maintain.md) job.

```sh
# on the server
htpasswd -B -c /etc/keeper/htpasswd keeper        # the user/password the clients will use
rest-server --path /srv/restic --append-only --listen 192.0.2.10:8000 \
            --htpasswd-file /etc/keeper/htpasswd
```

A hardened systemd unit for it is in [examples/keeper-rest-server.service](../../examples/keeper-rest-server.service).
On the client:

```sh
sudo sh -c 'umask 077; echo "the-htpasswd-password" > /etc/keeper/rest.pass'
```

```toml
repo          = "rest:http://keeper@192.0.2.10:8000/myhost"   # user in the URL, never the password
rest_password = "/etc/keeper/rest.pass"
```

**rclone** — any cloud rclone supports. Configure the remote into keeper's own rclone config:

```sh
sudo rclone config --config /etc/keeper/rclone.conf     # create a remote, e.g. "onedrive"
sudo chmod 600 /etc/keeper/rclone.conf
```

```toml
repo = "rclone:cloud:restic/myhost"
```

Other restic backends (`s3:`, `b2:`, `azure:`, `gs:`) are not supported directly: keeper runs
restic with a clean environment and does not pass cloud credentials. Use them through rclone.

### 3. Initialise the repository (once)

keeper never runs `restic init`: creating a repository is a deliberate act.

```sh
# local / rest / rclone
sudo RESTIC_PASSWORD_FILE=/etc/keeper/restic.pass RCLONE_CONFIG=/etc/keeper/rclone.conf \
     restic -r rclone:cloud:restic/myhost init
# rest-server (append-only still allows creating a repository)
sudo sh -c 'RESTIC_PASSWORD_FILE=/etc/keeper/restic.pass RESTIC_REST_USERNAME=keeper \
     RESTIC_REST_PASSWORD="$(cat /etc/keeper/rest.pass)" restic -r rest:http://192.0.2.10:8000/myhost init'
# sftp, with keeper's key
sudo RESTIC_PASSWORD_FILE=/etc/keeper/restic.pass restic -r sftp://backup@backup.example.org:22//srv/restic/myhost \
     -o sftp.command="ssh -i /etc/keeper/ssh/id_ed25519 -o UserKnownHostsFile=/etc/keeper/ssh/known_hosts -p 22 backup@backup.example.org -s sftp" init
```

### 4. The job

```toml
[excludes.home]
caches   = true                             # skip directories tagged with CACHEDIR.TAG
paths    = [ "~/.cache", "~/Downloads" ]
patterns = [ "node_modules", "*.pyc" ]

[keep.cloud]
within_daily   = "30d"
within_monthly = "2y"

[[job]]
name     = "home-cloud"
engine   = "restic"
source   = ["~"]                            # `~` is the home of the top-level `user`
from     = "snap-home"                      # optional: read a btrfs snapshot (see below)
excludes = "home"
repo     = "rclone:cloud:restic/myhost"
password = "/etc/keeper/restic.pass"
compression = "max"                         # less to upload
every    = "1d"
at       = "13:00"
retry    = "1h"                             # clouds fail sometimes: try again in an hour
keep     = "cloud"
prune    = true
```

```sh
sudo keeper validate
sudo keeper run home-cloud --dry-run    # the exact restic command line
sudo keeper run home-cloud              # the first backup, by hand (it can take long)
sudo keeper install
```

The first backup uploads everything and can take hours or days. Running it by hand lets you watch
it; the log is in `/var/lib/keeper/logs/home-cloud/`.

## Fields

| Field | Required | Meaning |
|---|---|---|
| `source` | yes | A path or a list of paths: absolute, or starting with `~`. The first one must be a directory (it gets the canary). |
| `repo` | yes | Local absolute path, `rest:http(s)://user@host:port/path`, `sftp://user@host:port/path` (`//abs` for an absolute path), or `rclone:remote:path`. |
| `password` | yes | Absolute path of the file that holds the repository password. |
| `rest_password` | rest only | File with the rest-server password (the user goes in the URL). |
| `from` | no | Name of a [btrfs](btrfs.md) or [command](command.md) job: read its latest snapshot instead of the live files. Every `source` must be inside that job's `source`. |
| `excludes` | no | Name, or list of names, of `[excludes.<name>]` sections. |
| `compression` | no | `auto` (restic's default), `off` or `max`. Needs a repository in format version 2 (the default since restic 0.14). |
| `keep` | no | Retention policy: after each backup, `forget` this job's own snapshots. Counts and `within*` rules are allowed. |
| `prune` | no | `true`: run `restic prune` after the forget. **Exactly one job per repository** may prune. |
| `warn_added` | no | A size (`"1G"`, binary units): a backup that adds more to the repository is a **warning**, and the message names the five biggest files (over 50 MB, outside the excludes) that changed since the last good run read its source. For paid storage: a stray download is seen the same day, not on the bill. |
| `source_max_age` | no | A duration (`36h`): the newest file under the sources must be younger, else the job is red even though the backup worked. For sources that something else fills, such as another system's backup files: a backup of files that stopped coming is a success of no use. The canary does not count. |

Plus the common job fields, see the [README](../../README.md#jobs). The default `timeout` is 12
hours. Every restic job is in the queue `backup` by default: on one host only one job of that
queue runs at a time, the others wait their turn (up to a day). A job given a `queue` of its own —
say, an upload to another cloud — runs alongside it.

## What the job does, exactly

1. With `from`: finds the latest snapshot of that job, pins it (so it is not deleted while being
   read) and binds each of this job's sources read-only from the snapshot over its live path, in a
   private mount namespace (only the sources: the rest stays live, keeper's own state included, so
   a job may read `/etc` from a snapshot of `/`). What restic itself needs to reach the repo stays
   live even under such a source: `/etc/resolv.conf`, `hosts`, `host.conf`, `nsswitch.conf`,
   `gai.conf`, `ssl`, `ca-certificates`, `pki` (a snapshot's copy may name a DNS server that is
   gone); the backup holds the live ones.
   If the snapshot is missing or older than that job's `every`, it takes one first. Without `from`:
   writes the canary into the first `source`.
2. `restic unlock` (removes only stale locks).
3. `restic backup --host <host> --tag <job name> --one-file-system [--compression …]
   [--exclude …] <sources>`. The password goes to restic through stdin.
   With `warn_added`, if it added more than that: `find` lists the biggest changed files.
4. With `keep`: `restic forget --group-by host,tags --host <host> --tag <job name> <policy>`.
5. With `prune` (and only if everything before succeeded): `restic prune`.

Note `--one-file-system`: restic does not descend into other filesystems mounted below a source.
List them as separate sources if you want them.

Exit code 3 from restic ("some files could not be read") turns into a **warning** (yellow), not a
failure: the backup exists, but look at the log to see what was skipped.

## Why forget is safe

Every snapshot is tagged with the host name and the job name, and `forget` always filters on both.
A job can never forget another job's snapshots, nor another host's — even when many jobs and many
hosts share one repository (which is good: restic deduplicates across all of them).

`--group-by host,tags` makes the whole history of a job one group. restic's default (host + paths)
would leave the snapshots taken before you changed `source` in a group of their own, which the
policy would then keep forever.

On `rest:` repositories `keep` and `prune` are rejected by `keeper validate`: the server is
append-only, so maintenance belongs to a [maintain](maintain.md) job on the server.

## Excludes

```toml
[excludes.home]
caches   = true
paths    = [ "~/.cache", "~/.local/share/Trash", "~/.config/**/{Cache,GPUCache}" ]
patterns = [ "node_modules", ".venv", "__pycache__" ]
keep     = [ "~/src/tool/build" ]   # a script called build, not a build directory
if_present = ".nobackup"
```

- `paths`: absolute paths or paths starting with `~`. Globs (`*`, `**`, `?`) work.
- `patterns`: bare names or patterns without a leading `/`; they match at any depth.
- Putting a path in `patterns` (or a bare name in `paths`) is an error, so a typo cannot silently
  exclude the wrong thing or nothing.
- Braces `{a,b}` are expanded by keeper (restic itself does not understand them).
- `keep`: paths that are backed up even though a path or a pattern excludes them (passed last, as
  restic's `!path`). For something big that you do want: a directory kept this way is kept whole.
- `if_present`: a marker file name (`--exclude-if-present`): a directory that holds it is not
  backed up — `touch models/.nobackup`, no config change. `keep` does not override it; remove the
  marker instead.
- A job can use several lists: `excludes = ["home", "dev"]`.

## Restoring

You do not need keeper to restore — only restic, the password and (for clouds) the rclone config:

```sh
export RESTIC_PASSWORD_FILE=/etc/keeper/restic.pass RCLONE_CONFIG=/etc/keeper/rclone.conf
restic -r rclone:cloud:restic/myhost snapshots --host myhost --tag home-cloud
restic -r rclone:cloud:restic/myhost restore latest --host myhost --tag home-cloud \
       --include /home/alice/Documents --target /tmp/restore
# or browse: mkdir /tmp/m && restic -r … mount /tmp/m
```

Keep the password, the rclone config and keeper's ssh key in a safe place **outside** the machine
you back up — if the machine is gone, so is `/etc/keeper`.

## Troubleshooting

- **"cannot read /etc/keeper/…"** — the file is missing, or you ran `keeper run` without root.
- **`Fatal: unable to open config file` / `repository does not exist`** — the repository was never
  initialised (step 3), or the path is wrong.
- **`Host key verification failed`** — `/etc/keeper/ssh/known_hosts` lacks the server (step 2). For
  a non-standard port the entry must look like `[host]:port`, which is what `ssh-keyscan -p` writes.
- **`403` on `forget`** — you set `keep`/`prune` on an append-only rest-server; `validate` normally
  catches this.
- **The job stays "waiting for …"** — another job of its queue is running; it starts when that one
  ends.
