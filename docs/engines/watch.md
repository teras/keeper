# `engine = "watch"` — the guardian

Every backup system fails silently sooner or later: a timer that stopped, a password that
changed, a disk that filled, a machine that has not been switched on for a month. The watch is the
answer to "who watches the backups?". One host — ideally one that is always on and **not** in the
same place as the others, such as a small VPS — collects the status of every host, and tells a human
by mail (and optionally Pushover) **only when something changes**: a new problem, or a problem
resolved. Plus one short daily report, whose absence is itself a signal.

It also writes a static HTML status page.

## How it fits together

```
 laptop ──┐                                   ┌─► mail / Pushover (only on change)
 nas    ──┼── status.json over sftp ─► watch ─┼─► daily report
 server ──┘       (on every change)     host  └─► static page (index.html)
    ▲                                    │
    └──────── watch.json (heartbeat) ◄───┘  fetched back on every push
```

- Each host has a `[push]` section. After every change of state (a job starts, ends, fails) it
  uploads its `status.json` to the watch host's *inbox* over sftp, with keeper's own key.
- The watch host runs a job with `engine = "watch"`, usually every 15 minutes. It reads the inbox
  plus its own status, decides what is wrong, sends notifications and writes the page.
- On every push, the host also fetches back the watch's heartbeat (`watch.json`), so each host knows
  whether its guardian is alive; the [widget](../../plasmoid/README.md) shows it.

**Silence is an alarm.** Every check is based on the age of the last success, not on "no error
arrived": a job whose timer has stopped turns red once its `max_age` has passed, and a host that
stops reporting is reported as silent.

## Setting it up

### 1. On the watch host: the inbox and the page

Each other host logs in over sftp as an account of its own, `sftp-<name>` (`sftp-laptop`,
`sftp-nas`), that can only do sftp inside `/srv/sftp`, and with only what it needs: its own
status in the inbox. Not as yourself: `restrict,command="internal-sftp"` alone still lets a key
write anywhere the account can, its own `~/.ssh/authorized_keys` included, and so get a shell.
And not one account for all: then any host could fake another's status, or touch what only one
of them needs (an sftp repo).

```sh
sudo groupadd --system sftp-inbox
for n in laptop nas; do
  sudo useradd --system --user-group --groups sftp-inbox --home-dir / --shell /usr/sbin/nologin sftp-$n
done
sudo install -d -m 0755 /srv/sftp /srv/sftp/var /srv/sftp/var/lib /srv/sftp/var/lib/keeper
sudo install -d -m 1770 -g sftp-inbox /srv/sftp/var/lib/keeper/inbox   # sticky: each replaces only its own file
sudo install -d -m 0755 /etc/ssh/sftp.d          # root's: one file per account, its key only
sudo tee /etc/ssh/sshd_config.d/50-sftp.conf <<'CONF'
Match User sftp-laptop,sftp-nas
    AuthorizedKeysFile /etc/ssh/sftp.d/%u
    ChrootDirectory /srv/sftp
    ForceCommand internal-sftp -u 0002
    AllowTcpForwarding no
    AllowStreamLocalForwarding no
    AllowAgentForwarding no
    X11Forwarding no
    PermitTunnel no
    PermitTTY no
CONF
sudo sshd -t && sudo systemctl reload ssh
sudo install -d -m 0755 /var/www/keeper
```

The chroot directory and every directory above it must belong to root and be writable by no one
else. Inside it an account sees `/var/lib/keeper/inbox`, the path the hosts push to; on this host
`[watch] inbox` is the real one, `/srv/sftp/var/lib/keeper/inbox`. Each key goes in the file of
its account only (step 2), so that it opens no other.

The heartbeat is written next to the inbox (`watch.json` in the inbox's parent directory, unless
`heartbeat` says otherwise), inside the chroot: the hosts fetch it over sftp.

### 2. On every other host: keeper's ssh key and `[push]`

```sh
sudo install -d -m 0700 /etc/keeper/ssh
sudo ssh-keygen -t ed25519 -N "" -C "keeper@$(hostname)" -f /etc/keeper/ssh/id_ed25519
sudo sh -c 'ssh-keyscan -p 22 watch.example.org > /etc/keeper/ssh/known_hosts'
sudo cat /etc/keeper/ssh/id_ed25519.pub
```

Put each public key, alone, in the file of its account on the watch host (step 1):

```
# /etc/ssh/sftp.d/sftp-laptop
restrict,command="internal-sftp" ssh-ed25519 AAAA… keeper@laptop
```

Then, in each host's `keeper.toml`:

```toml
[push]
target = "sftp://sftp-laptop@watch.example.org:22//var/lib/keeper/inbox"   # // = absolute path
# probe = { laptop = "192.0.2.20" }   # optional, see "Hosts that sleep" below
```

The path must be the inbox as sftp sees it, inside the chroot. Use an absolute path
(`//abs/path`); a single `/` means a path relative to the account's home. The heartbeat is fetched
from the inbox's parent directory, so that must be where the watch host writes it.

A failed push is logged and retried on the next state change; it never changes the result of a job.

### 3. On the watch host: `[watch]` and the job

```toml
host = "watch"
user = "keeper"

[watch]
inbox     = "/srv/sftp/var/lib/keeper/inbox"
www       = "/var/www/keeper"
mail_to   = "you@example.org"
mail_from = "keeper@example.org"             # default: keeper@<host>
smtp      = "smtp://mail.example.org:587/watch.example.org"   # path = EHLO name; or smtps://…:465
smtp_user = "keeper@example.org"
smtp_password = "/etc/keeper/smtp.pass"      # a file, root 0600
report_at = "08:00"
confirm   = 2
max_silence = "1d"

[watch.hosts.nas]
max_silence = "2h"                           # the NAS is always on: 2 h of silence is a problem

[watch.hosts.laptop]
max_silence = "3d"                           # a laptop is often off

[[job]]
name   = "watch"
engine = "watch"
every  = "15m"
```

```sh
sudo keeper validate
sudo keeper run watch --dry-run     # "would mail: …", "would write …"
sudo keeper install
```

The watch host can (and should) have jobs of its own — disk checks, its own backups. It does not
need a `[push]` section: it reads its own status directly.

### 4. Serve the page (optional)

`www/index.html` is a self-contained static file, rewritten on every check. Serve it with any web
server, **behind a password** — it lists your hosts, paths and problems. With Caddy:

```
keeper.example.org {
	root * /var/www/keeper
	basic_auth {
		you <hash from `caddy hash-password`>
	}
	header Cache-Control "no-store"
	file_server
}
```

## Fields of `[watch]`

| Field | Required | Meaning |
|---|---|---|
| `inbox` | yes | Directory the hosts push their `<host>.json` into. |
| `www` | yes | Directory for the static page (`index.html`). |
| `mail_to` | no* | Recipient of the notifications. Without it the watch notifies by Pushover only, and sends no daily report; *at least one of `mail_to` and `pushover_token` is required. The mail fields below need `mail_to`. |
| `mail_from` | no | Sender. Default `keeper@<host>`. With `smtp_user`, use an address that account may send as. |
| `smtp` | no | `smtp://host:port/ehlo-name` or `smtps://host:port/ehlo-name`: send directly with `curl`. Without it, the local `sendmail` is used. |
| `smtp_user`, `smtp_password` | no | SMTP login; the password is a **file**. Requires TLS (STARTTLS on `smtp://`). |
| `sendmail` | no | Path of the sendmail binary. Default `/usr/sbin/sendmail`. |
| `report_at` | no | `HH:MM`, local time, of the daily report. Default `08:00`. |
| `confirm` | no | How many consecutive checks a problem must persist before it is reported. Default `2` (with `every = "15m"`: 15–30 minutes), so reboots and short hiccups stay quiet. |
| `max_silence` | no | How long a host may go without reporting. Default `1d`. |
| `hosts.<name>.max_silence` | no | Per host override. A host listed here that has never reported is itself a problem. |
| `hosts.<name>.alive_only` | no | `true`: that host is judged only on whether it is alive — it reports within its `max_silence`, and its own watch job, if it has one, is not late or failing. Its other jobs and its disks are left out. For a watch that guards another watch; see [Two watches](#two-watches-watching-each-other). |
| `pushover_token`, `pushover_user` | no | Files with a [Pushover](https://pushover.net) application token and user key: **critical** problems also go to the phone. Without `mail_to`, **every** new problem (critical at high priority, warnings at normal) and every resolution goes there. |
| `pushover_ok_token` | no | File with the token of a second Pushover application, for "resolved" notices — give it its own name and icon (e.g. [examples/pushover/](../../examples/pushover/)) to tell the two apart at a glance. |
| `pushover_url` | no | The Pushover API. Default `https://api.pushover.net/1/messages.json`; change it only for a compatible service (a `file://` URL is accepted for tests). |
| `heartbeat` | no | Where to write `watch.json`. Default: the inbox's parent directory. |

The job itself takes only `name`, `engine`, `every` (and optionally `max_age`, `timeout`). A config
with a `[watch]` section needs exactly one watch job, and vice versa.

A watch host may also have a `[push]` section, to report to another watch (see below). It then
fetches no heartbeat back: it keeps its own.

## What counts as a problem

| Problem | Severity |
|---|---|
| A host has been silent for longer than its `max_silence` (one problem per host, not one per job) | critical |
| A host's status file cannot be read | critical |
| A job is red: no success for longer than its `max_age`, or its last runs failed (see below) | critical |
| A job is yellow: its last run ended with a warning, or it has been running for longer than `max_age` | warning |
| A disk is predicted full within 30 days (from the [disk](disk.md) job's trend) | warning |

A job that is waiting its turn or running after a boot is not reported as late until it has been
at it for longer than its `max_age`: the jobs missed while a machine was off run one by one. A job
that runs again keeps what its last run said: a failing job that retries stays one problem, it is
not "resolved" for the minutes of each retry.

What is **not** a problem, because it is noise or because something else already is the problem:

- **One failure that another try follows soon**: the job's `retry` is pending, it is running
  again, or its next run comes within an hour (a check every 5 minutes). A timeout, a cloud's
  hiccup, a site that did not answer once are reported only if the next try fails too, or if the
  job is past its `max_age` anyway.
- **A run stopped by a shutdown** (`interrupted`): the machine was switched off in the middle of a
  backup. Only the age counts: if it never gets to finish, it turns red at its `max_age`.
- **A job whose host it needs is down**: see below.

## Jobs that need another host

A backup to a repository on another machine of yours fails whenever that machine is off. That
machine being off is the news, if it is news at all (one that is asleep is not); the failures of
everything that writes to it are only its consequence. Name it in the job:

```toml
# on the NAS: a copy of the photos to the rest-server on the desktop, which is not always on
[[job]]
name  = "photos-desktop"
engine = "restic"
repo  = "rest:http://keeper@desktop.lan:8000/photos"
needs = ["desktop"]               # the host's name as the watch knows it
# ...
```

While a host the job needs is down (asleep or off, silent, or unreadable), the job's failures and
its age are not reported: the host is, once, as "silent" (or, asleep, not at all). When the host is
back, the job is judged again once it has tried after the host's return: a retry that succeeds
leaves nothing to report, one that fails is the job's own problem. The watch remembers when each
host came back (in its state). A `needs` naming a host the watch does not know is itself a problem.

## Hosts that sleep

A laptop or a desktop that is switched off is not a problem: it has nothing new to lose. But a
machine that is **on and stuck** is. keeper tells the two apart with a *probe*: a host that is
always on and shares a LAN with the sleeper pings it and reports the answer with every status.

```toml
# on the NAS, which is always on
[push]
target = "sftp://sftp-nas@watch.example.org:22//var/lib/keeper/inbox"
probe  = { laptop = "192.0.2.20" }
```

A silent host that the prober cannot reach either (looked at after its last report and within the
last 30 minutes) is shown as **asleep or off**: grey, a line in the daily report, no mail. One that
answers the ping while staying silent is alive and stuck, and that is reported. Without a probe a
host is simply silent once `max_silence` has passed, so its `max_silence` has to cover the time it
is off.

## The notifications

A mail is sent only when the set of problems changes:

```
Subject: [keeper] 1 problem, 1 resolved

NEW
  [crit] laptop/home-cloud: failed, last ok Sat 14:00 (max 1d12h) — backup: exit 1

RESOLVED
  nas is silent: last report 05:10

ACTIVE NOW
  [crit] laptop/home-cloud: failed, …

laptop (reported 08:00)
  red    home-cloud            ok Sat 14:00
  …
```

The daily report after `report_at` lists the active problems and the state of every host and job.
If a mail cannot be sent, the watch job turns yellow and tries again on the next check; problems
are not marked as reported until the mail has actually gone out.

With `mail_to`, Pushover is the phone's copy of the critical problems (and, with
`pushover_ok_token`, of their resolution); a push that fails does not undo a mail that went out.
Without `mail_to`, Pushover is the only channel: new problems and resolutions go there, and a push
that fails is treated like a mail that failed — `could not reach Pushover`, tried again next time.

## Two watches watching each other

One watch sees every host that stops reporting — except itself. If the watch host goes down, its
provider has an outage, or only its keeper stops, nothing is sent at all: the only sign is a daily
report that does not come. A second, small watch on **another provider** closes that gap. Each
pushes its status to the other, and each judges the other only on whether it is alive:

```
 main watch host                                  guardian host (another provider)
 ───────────────  ── pushes its status ──────►    ────────────────────────────────
 [watch] all hosts                                [watch] Pushover only
 [push]  → guardian   ◄── pushes its status ──    [push]  → main watch
         alive_only                                        alive_only: the main watch host,
                                                                       and itself
```

- **The guardian notices** the main watch host falling silent (it stops pushing: down, unreachable,
  or keeper stopped) or its watch job going late or failing while the host still reports. It tells
  you by **Pushover only**: when the main watch host is down, so may be your mail.
- **The main watch notices** the guardian falling silent, like any other host, and judges its jobs
  (disk, services) as usual.
- **No double notifications**: the guardian judges the main host with `alive_only`, so a failed
  backup there is reported once, by the main watch. It judges itself with `alive_only` too: its
  own jobs are the main watch's business.
- **The same Pushover application** as the main watch will do: the guardian's messages say which
  host fell silent. An application of its own gives them their own name and icon, and a token that
  can be revoked without touching the main watch.

On the guardian:

```toml
[push]
target = "sftp://sftp-guardian@watch.example.org:22//var/lib/keeper/inbox"   # to the main watch

[watch]
inbox          = "/srv/sftp/var/lib/keeper/inbox"   # the main watch host pushes here
www            = "/var/lib/keeper/www"
pushover_token = "/etc/keeper/pushover.token"   # the main watch's app will do
pushover_user  = "/etc/keeper/pushover.user"
max_silence    = "45m"                            # the main watch host pushes at least every 15'
[watch.hosts."watch.example.org"]
alive_only = true
[watch.hosts."guardian.example.org"]              # this host's own name: its jobs are left out
alive_only = true

[[job]]
name   = "watch"
engine = "watch"
every  = "5m"
```

On the main watch host, add a `[push]` to the guardian's inbox and give the guardian a
`max_silence`:

```toml
[push]
target = "sftp://sftp-main@guardian.example.org:22//var/lib/keeper/inbox"

[watch.hosts."guardian.example.org"]
max_silence = "1h"
```

The push goes over sftp with keeper's own key, set up as in step 2 above, in both directions: the
guardian's key in an account of its own on the main host (`sftp-guardian`), for its status only,
and the main host's key in one on the guardian. Each then reaches only the other's inbox: whoever takes the guardian,
a small machine elsewhere that may be less watched, does not get the main host. The main watch host pushes on every change of state of any of its jobs, which with a
watch every 15 minutes is at least that often: keep the guardian's `max_silence` at about three
times the main watch's `every`.

## Troubleshooting

- **A host is "silent" but its jobs run** — its pushes fail. Look for `push to … failed` in any job
  log on that host (`/var/lib/keeper/logs/*/`); usually the key is not in the file of its account under `/etc/ssh/sftp.d/`, the
  host key is missing from `/etc/keeper/ssh/known_hosts`, or the inbox is not writable by the sftp
  account.
- **"could not send mail"** — run `sudo keeper run watch` and read the log: curl's error is there.
  Mail sent without authentication from a VPS often fails SPF and lands in spam; use `smtp_user`.
- **No daily report** — that *is* the alarm: the watch host itself is down or its timer stopped.
  A [second watch](#two-watches-watching-each-other) tells you so by Pushover within the hour.
