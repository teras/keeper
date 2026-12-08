# `engine = "check"` — are the services up?

Checks that the things a host exists for are running and answering: systemd services, web sites,
mail ports, and anything else a small command of yours can test. A dead service no one looks at
reaches the watch — mail, and Pushover for the ones you mark critical — like a failed backup does.

One job per host is usually enough: it holds a list of checks, runs them side by side, and its
colour is the worst of theirs. For checks at a different pace — some every 5 minutes, some every
hour — make a second job with its own `every`; the two never wait for each other.

```toml
[[job]]
name   = "check"
engine = "check"
every  = "5m"
checks = [
  { unit = "mailserver", critical = true },
  { unit = "caddy", critical = true },
  { unit = "syncthing", user = "alice" },
  { http = "https://example.org/", contains = "Example Domain", critical = true },
  { tls = "mail.example.org:587", starttls = "smtp" },
  { name = "webapp", user = "alice", command = "pm2 jlist | jq -e 'all(.[]; .pm2_env.status == \"online\")' >/dev/null" },
]
```

TOML allows an array over several lines, but each `{ … }` must stay on one line.

## The checks

Every entry has exactly one of `unit`, `http`, `tcp`, `tls`, `command`, and optionally:

| Field | Meaning |
|---|---|
| `name` | how the check is called in messages. Defaults to the unit, the URL or `host:port`; required for `command`. Unique within the job. |
| `critical` | `true`: when it fails the job is **red** (mail and Pushover). Default `false`: **yellow** (mail only). |
| `timeout` | default `10s`; `60s` for `command`. |

**Nothing is critical by default**: a service does not say how much it matters to you, so you
decide, one check at a time. Warnings — a certificate close to expiry, a service that restarted, a
command that exits 1 — are yellow even on a critical check.

### `unit` — a systemd service

```toml
{ unit = "mailserver" }                  # the ".service" suffix is optional
{ unit = "syncthing", user = "alice" } # a service of that user's own systemd
```

| | Result |
|---|---|
| Active (a timer: waiting for its next run) | green |
| Anything else: inactive, failed, starting, waiting to be restarted after a crash | failure |
| It restarted since the last run (systemd's `NRestarts` rose): it crashed and came back | yellow |

With `user`, the user's systemd must be running while nobody is logged in: `loginctl
enable-linger <user>`. A unit that does not exist is a failure ("no such unit").

### `http` — a web page

```toml
{ http = "https://app.example.org/health" }
{ http = "https://example.org/", contains = "Example Domain" }
{ http = "http://192.0.2.10:8080/health", status = 200 }
```

| Field | Meaning |
|---|---|
| `status` | the expected HTTP status. Default: any 2xx or 3xx (redirects are not followed). |
| `contains` | text the page must contain; catches a server that answers with an error page. |
| `cert_days` | for `https`: yellow when the certificate expires within this many days. Default `14`. |

A connection error, a timeout, an invalid certificate, a wrong status or missing text is a failure.

### `tcp` and `tls` — a port

```toml
{ tcp = "192.0.2.10:5353" }
{ tls = "mail.example.org:993" }
{ tls = "mail.example.org:587", starttls = "smtp" }
```

`tcp` only connects. `tls` also completes the TLS handshake and verifies the certificate against the
host name; `starttls` (`smtp`, `imap`) asks for TLS first, for ports that start in plain text.
`cert_days` as for `http`.

### `command` — anything else

```toml
{ name = "dns", command = "dig +short +time=3 @127.0.0.1 -p 5353 example.org | grep -q ." }
{ name = "mail-queue", command = "/usr/local/bin/check-mail-queue", critical = true }
```

Run with `sh -c`, as root unless `user` is given (then as that user, with its home and no
password). The exit code is the result, as in Nagios and its plugins:

| Exit | Result |
|---|---|
| 0 | green |
| 1 | yellow |
| 2 or anything else, or killed by the timeout | failure |

The first line the command prints becomes the message; without one, the exit code does. The
command runs with the job's environment only — no session, no agent, no terminal — and must never
wait for input.

## Failed units, as a safety net

```toml
failed_units = true
failed_units = { ignore = ["archlinux-keyring-wkd-sync.service", "lxcfs.service"] }
failed_units = { critical = true }
```

Optional, off unless set. Every unit of the **system** manager that is in the `failed` state right
now (`systemctl --failed`) turns the job **yellow** — or **red** with `critical = true`, as for any
other check — with one line per unit: its name, why it failed and since when. It is for what no
specific check covers.

- A unit that failed and was restarted, or a timer job whose next run succeeded, is not `failed`
  any more: only failures nobody acted on are reported.
- keeper's own units (`keeper@*`, `keeper-*`) are left out: keeper reports its jobs itself.
- A unit that is failed and should stay that way: add it to `ignore` (globs allowed), or clear it
  with `systemctl reset-failed <unit>` — it comes back only if it fails again. keeper itself never
  resets anything.
- Users' own systemd instances are not included: desktop sessions have too many units that fail
  and restart all the time. Check the ones that matter with `{ unit = …, user = … }`.
- A service caught in a restart loop is not `failed` until systemd gives up on it; the `unit` check
  sees the restarts earlier.

## Kernel errors

```toml
kernel_errors = true
kernel_errors = { ignore = ["ACPI BIOS Error", "Bluetooth: hci0: unexpected event"] }
kernel_errors = { within = "3h", priority = "crit", critical = true }
```

Optional, off unless set. Errors the kernel logged turn the job **yellow** — or **red** with
`critical = true` — with the newest one and how many there were:

```
kernel: 3 errors, the last at 14:40: amdgpu 0000:03:00.0: ring gfx_0.0.0 timeout
```

It is for what neither a service nor a disk counter shows: a GPU that hung and was reset, the OOM
killer, a task stuck in I/O, an NVMe controller that timed out, a driver that no longer loads after
a kernel upgrade, a hardware error (MCE). Services that fail are the `unit` checks' and
`failed_units`' job, disk errors the [disk](disk.md) and [smart](smart.md) engines'; this covers
the rest.

It pairs well with a quiet boot: with `quiet loglevel=3` on the kernel's command line these errors
no longer scroll past on the console, too fast to read — they come here instead.

### Settings

`kernel_errors = true` turns it on with the defaults; a table sets any of:

| Field | Default | Meaning |
|---|---|---|
| `within` | `1h` | How long an error is reported, counted from the run that **first found it** — not from when it was logged. At least the job's `every`, and long enough for the watch to mail it: the watch mails a problem once it has seen it `confirm` times in a row (by default twice, 15 minutes apart), so below about 45 minutes a short-lived report may never reach you. |
| `priority` | `"err"` | The least serious level that counts, as in `journalctl -p`: `emerg`, `alert`, `crit`, `err`, `warning`, `notice`, `info`, `debug`. The more serious ones always count too. |
| `ignore` | none | Messages to leave out: each entry is a piece of the message, matched as plain text (not a pattern), case-sensitive. An entry matches a message that contains it anywhere. |
| `critical` | `false` | `true`: the job turns **red** (mail and Pushover) instead of yellow. |
| `timeout` | `30s` | For reading the journal. Shorter than the job's `timeout`. |

`kernel_errors = false`, or leaving it out, turns it off.

### How it decides

Every run reads the kernel's messages (`journalctl _TRANSPORT=kernel SYSLOG_IDENTIFIER=kernel -p
<priority>`) from **every boot**, not only the current one, drops the ignored ones, and looks at
what is left. Only the kernel's own: systemd and journald also write lines into the kernel log, and
the journal files them under the kernel too; those are left out (a failing unit is what
`failed_units` is for).

- **An error is reported from when it is first seen.** It stays reported for `within` from the run
  that found it, then the job turns green again on its own — nothing needs acknowledging. A new
  error starts the time again.
- **Nothing falls between two runs.** Each run reads from where the previous one stopped, however
  long ago that was. Errors logged just before a crash, or before the host was switched off for the
  night or a week, are found at the next boot and reported from then.
- **The first run** after the setting is turned on reads only the last `within`: older errors,
  from before keeper looked, are not reported.
- The message shows the newest error — its first 200 characters — when it was logged (the time on the clock: the text is read later, in a mail), and
  how many were found. With `priority` below `err` it says "messages" instead of "errors".

Where it stopped and the newest error it reported are kept in the job's state
(`<state_dir>/<job>.json`, under `"kernel"`). Deleting that state is harmless: the next run reads
the last `within` again.

### Setting it up on a new machine

1. **Make the journal persistent**, or a reboot erases the errors that came before it — the ones
   that matter most after a crash. Most distributions keep it on disk once the directory exists
   (`Storage=auto`, the default in `journald.conf`):

   ```sh
   sudo mkdir -p /var/log/journal
   sudo systemd-tmpfiles --create --prefix /var/log/journal
   sudo journalctl --flush
   ```

   Its size is bounded by journald (by default 10% of the file system, at most 4 GB).

2. **See what the kernel already logs.** Every machine has a few errors its hardware or firmware
   logs at every boot, or every resume from suspend, and that mean nothing. Count them over the
   last month:

   ```sh
   sudo journalctl _TRANSPORT=kernel SYSLOG_IDENTIFIER=kernel -p err --since -30d -o cat -q |
     sed -E 's/[0-9]+/N/g' | sort | uniq -c | sort -rn | head -40
   ```

3. **Ignore the noise, and only the noise.** What appears day after day, at every boot, and is
   known to be harmless goes into `ignore` — with a piece of text specific enough to match only
   that message (`"unexpected event"`, not `"Bluetooth"`, which would hide every error of the
   Bluetooth driver). What appears only now and then is usually worth a look first: that is what this
   check is for.

   ```toml
   kernel_errors = { ignore = [
     "ACPI BIOS Error",                   # firmware, at every boot
     "Bluetooth: hci0: unexpected event", # an unused onboard radio
     "link is not ready",                 # an unplugged network port
   ] }
   ```

   The list may span lines, as here: TOML allows new lines inside a list, even within `{ … }`
   (what must stay on one line is the `{ … }` of each entry of `checks`).

4. `sudo keeper validate`, then `sudo keeper run <job>` and `keeper status` to see the result.
   Nothing needs installing again: the setting is read at every run.

A new error that turns out to be noise later: add it to `ignore`; the next run no longer reports
it.

### When it cannot read the journal

If `journalctl` fails or does not answer within `timeout`, the check is yellow with
`journalctl: exit <n>` or `journalctl did not answer in <n>s`, and the state is left as it was, so
the next run reads from the same point. keeper runs as root, which can read the whole journal.

## The message

The job's message names what is wrong, most serious first:

```
mailserver: inactive (dead) for 12m; example.org: HTTP 502; dns: exit 1
```

When everything is fine it is short: `14 checks ok`. It appears in the mail, on the watch's page
and in the widget.

## The kit

On a host with a [`[kit]`](../recovery.md), the check job that watches the system also says whether
the kit still holds the files as they are now: yellow `kit is stale (…): run keeper kit` when one changed, appeared or
went away, or when there is no kit yet.

## What a rebuild could not bring back

The check job that watches the system also reads the host's sysinfo (written before each backup of `/etc`, see
[recovery](../recovery.md)) and turns yellow on `rebuild: not in a package or a backup: …` —
what the enabled services run or keep their state in that no package owns and no backup holds,
and file systems mounted below a backup's source. Back them up, or list the ones that do not
matter under `[rebuild] ignore`.

These two are about the host, not about a job: only the check jobs with `failed_units` or
`kernel_errors` say them, so that a check job of its own (a daily one, say) does not repeat them
and stay yellow until its next run. On a host where no check job has either, every check job says
them.

## Where to run a check

A host checking itself does not see DNS, routing, firewall or certificate problems that only
someone outside meets. Run the `unit` and `command` checks on the host itself, and the `http` and
`tls` checks of a public server from **another** host. A server checking its own web sites is
still useful, but only another host notices when the whole server is gone.

The watch sees a host that stops reporting (`max_silence`); only a
[second watch](watch.md#two-watches-watching-each-other) sees the watch host itself stop —
without one, the only sign is the missing daily report.

## Notes

- Up to four checks run at a time, each within its own `timeout`: a check that does not answer
  holds back no other. They are light — a `systemctl show`, a request, a handshake — so a list of
  twenty takes a few seconds and next to no CPU. Keep the sum of the timeouts, divided by four,
  below the job's `timeout` (default `2m`).
- A check that fails once is not yet a mail: the watch's `confirm` waits for the next check.
