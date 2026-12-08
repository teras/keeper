## Shared by the restic and maintain engines: how to reach a repo, with which
## identity, and without ever prompting.

import std/[os, strutils, json, times, algorithm]
import ../config, ../runner, ../context, ../sys

type Target* = object
  url*: string
  opts*: seq[string]
  env*: seq[(string, string)]

proc splitUrl(url: string): tuple[scheme, user, host, port, path: string] =
  ## "sftp://alice@vps.example.org:2222//backups" → sftp://, alice, vps.example.org, 2222, /backups
  let i = url.find("://")
  if i < 0: raise newException(ValueError, "not a URL: " & url)
  result.scheme = url[0 .. i + 2]
  var rest = url[i + 3 .. ^1]
  let slash = rest.find('/')
  var authority = if slash < 0: rest else: rest[0 ..< slash]
  result.path = if slash < 0: "" else: rest[slash .. ^1]
  let at = authority.rfind('@')
  if at >= 0:
    result.user = authority[0 ..< at]
    authority = authority[at + 1 .. ^1]
  let colon = authority.rfind(':')
  if colon >= 0:
    result.host = authority[0 ..< colon]
    result.port = authority[colon + 1 .. ^1]
  else:
    result.host = authority

proc sshCommand*(cfg: Config, user, host, port: string): string =
  ## keeper's own identity; BatchMode so that nothing can ever ask for a password.
  result = "ssh -i " & cfg.dir / "ssh/id_ed25519" & " -o IdentitiesOnly=yes -o BatchMode=yes" &
           " -o UserKnownHostsFile=" & cfg.dir / "ssh/known_hosts" &
           " -o ConnectTimeout=30 -o ServerAliveInterval=60 -o ServerAliveCountMax=5"
  if port.len > 0: result.add " -p " & port
  result.add " " & (if user.len > 0: user & "@" & host else: host)

proc readSecret(path: string): string =
  try: readFile(path).strip(leading = false, chars = {'\n', '\r'})
  except IOError: raise newException(IOError, "cannot read " & path & " (keeper runs as root)")

proc connect*(cfg: Config, repo, restPassword: string, withSecrets = true): Target =
  ## How restic reaches `repo` (`restPassword`: a file, or "").
  if repo.isRest:
    let u = splitUrl(repo[5 .. ^1])
    # credentials go through the environment, never in the URL (it is logged)
    result.url = "rest:" & u.scheme & u.host & (if u.port.len > 0: ":" & u.port else: "") & u.path
    if u.user.len > 0: result.env.add ("RESTIC_REST_USERNAME", u.user)
    if restPassword.len > 0 and withSecrets:
      result.env.add ("RESTIC_REST_PASSWORD", readSecret(restPassword))
  elif repo.isSftp:
    let u = splitUrl(repo)
    result.url = repo
    result.opts = @["-o", "sftp.command=" & cfg.sshCommand(u.user, u.host, u.port) & " -s sftp"]
  else:
    result.url = repo
  if repo.startsWith("rclone:"):
    result.env.add ("RCLONE_CONFIG", cfg.dir / "rclone.conf")

proc target(ctx: Ctx): Target = ctx.cfg.connect(ctx.job.repo, ctx.job.restPassword, not ctx.dryRun)

proc privateDirs(ctx: Ctx): (string, string) =
  ## HOME and restic cache, per identity: root and each `user` get their own.
  let suffix = if ctx.job.user.len > 0: "-" & ctx.job.user else: ""
  result = (ctx.cfg.stateDir / "home" & suffix, ctx.cfg.cacheDir / "restic" & suffix)
  if ctx.dryRun: return
  for d in [result[0], result[1]]:
    createDir(d)
    setFilePermissions(d, {fpUserRead, fpUserWrite, fpUserExec})
    if ctx.job.user.len > 0 and isRoot(): chownTo(d, lookupUser(ctx.job.user))

const StdinNotice = "reading repository password from stdin\n"
  ## restic before 0.17 writes this to stdout, ahead of anything else it prints:
  ## it would be the first line of every --json result and of every `dump`.

proc restic*(ctx: Ctx, args: seq[string], mutating = true, capture = false, tee = false): Outcome =
  ## The password goes in through stdin: not in a file the tool's user can read,
  ## not in the environment of a process that may run as a normal user.
  let t = ctx.target
  let (home, cache) = ctx.privateDirs
  var c = Cmd(argv: @["restic", "-r", t.url] & t.opts & @["--retry-lock", "1h"] & args,
              # one progress line per minute in the log, instead of several per second
              env: @[("HOME", home), ("RESTIC_CACHE_DIR", cache), ("RESTIC_PROGRESS_FPS", "0.016667")] & t.env,
              user: ctx.job.user, mutating: mutating, capture: capture, tee: tee, timeout: ctx.remaining)
  if not (ctx.dryRun and mutating):
    c.stdinData = readSecret(ctx.job.password) & "\n"
  result = ctx.r.run c
  if result.output.startsWith(StdinNotice):
    result.output = result.output[StdinNotice.len .. ^1]

proc keepArgs*(k: Keep): seq[string] =
  for (flag, n) in [("--keep-last", k.last), ("--keep-hourly", k.hourly), ("--keep-daily", k.daily),
                    ("--keep-weekly", k.weekly), ("--keep-monthly", k.monthly), ("--keep-yearly", k.yearly)]:
    if n > 0: result.add [flag, $n]
  for (flag, d) in [("--keep-within", k.within), ("--keep-within-hourly", k.withinHourly),
                    ("--keep-within-daily", k.withinDaily), ("--keep-within-weekly", k.withinWeekly),
                    ("--keep-within-monthly", k.withinMonthly), ("--keep-within-yearly", k.withinYearly)]:
    if d.len > 0: result.add [flag, d]

proc forget*(ctx: Ctx, host, tag: string, keep: Keep): JobResult =
  ## Only snapshots of this host with this tag: never anyone else's.
  ## One group for the whole tag: with restic's default (host,paths) a job whose
  ## source changed leaves its older snapshots alone in a group of their own,
  ## where the policy keeps them for ever.
  let o = ctx.restic(@["forget", "--group-by", "host,tags",
                       "--host", host, "--tag", tag] & keepArgs(keep))
  fromOutcome(o, "forget " & host & "/" & tag)

proc prune*(ctx: Ctx): JobResult =
  fromOutcome(ctx.restic(@["prune"]), "prune")

const MinRclone* = [1, 70, 0]

proc rcloneVersionOk*(output: string): bool =
  ## "rclone v1.75.1\n..." → at least MinRclone. Unknown → false.
  let first = output.strip.splitLines
  if first.len == 0: return false
  let f = first[0].splitWhitespace
  if f.len < 2 or not f[1].startsWith("v"): return false
  let parts = f[1][1 .. ^1].split({'.', '-'})
  for i in 0 ..< 3:
    let n = try: parseInt(parts[i]) except CatchableError: return false
    if n != MinRclone[i]: return n > MinRclone[i]
  true

proc rcloneCheck*(ctx: Ctx): JobResult =
  ## Old rclone can list but fail to download from some backends (OneDrive),
  ## which looks like "does not exist" / "wrong password" instead of what it is.
  if not ctx.job.repo.startsWith("rclone:"): return ok()
  let o = ctx.r.query(@["rclone", "version"], timeout = 30)
  if o.code == 0 and rcloneVersionOk(o.output): return ok()
  JobResult(result: "warning", message: "rclone " &
    (if o.code == 0: o.output.strip.splitLines[0] else: "not found") &
    " is older than " & MinRclone.join(".") & ": failures may be spurious; upgrade rclone")

proc unlock*(ctx: Ctx) =
  ## Removes stale locks only (needs synchronised clocks). Failure is not fatal:
  ## the real command will wait with --retry-lock and report.
  discard ctx.restic(@["unlock"])

proc parseResticTime*(s: string): Time =
  ## "2026-01-01T12:00:00.123456789+01:00" (fraction optional, or "Z")
  if s.len < 20: raise newException(ValueError, "bad time " & s)
  let base = parse(s[0 ..< 19], "yyyy-MM-dd'T'HH:mm:ss", utc()).toTime
  if s.endsWith("Z"): return base
  let tz = s[^6 .. ^1]
  if tz[0] notin {'+', '-'} or tz[3] != ':': raise newException(ValueError, "bad time zone in " & s)
  let offset = parseInt(tz[1 .. 2]) * 3600 + parseInt(tz[4 .. 5]) * 60
  base - initDuration(seconds = (if tz[0] == '-': -offset else: offset))

proc parseJsonLines*(output: string, messageType: string): JsonNode =
  ## Last line of `restic --json` output with this message_type, or nil.
  for line in output.splitLines:
    if line.startsWith("{"):
      try:
        let n = parseJson(line)
        if n{"message_type"}.getStr == messageType: result = n
      except JsonParsingError: discard

proc exitError*(output: string): string =
  ## Why `restic --json` gave up (its final exit_error line), or "".
  let n = parseJsonLines(output, "exit_error")
  if n != nil: n{"message"}.getStr else: ""

proc biggestFiles*(findOutput: string, n = 5): string =
  ## "path (size), …" of the `n` biggest in `find -printf '%s %p\n'` output, biggest first.
  var files: seq[(int64, string)]
  for line in findOutput.splitLines:
    let sp = line.find(' ')
    if sp > 0:
      try: files.add (parseBiggestInt(line[0 ..< sp]).int64, line[sp + 1 .. ^1])
      except ValueError: discard
  files.sort(proc (a, b: (int64, string)): int = cmp(b[0], a[0]))
  var parts: seq[string]
  for (size, path) in files[0 ..< min(n, files.len)]: parts.add path & " (" & formatSize(size) & ")"
  parts.join(", ")
