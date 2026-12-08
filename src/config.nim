## Loading and full validation of /etc/keeper/keeper.toml.
## Anything unknown, missing or contradictory is an error: a backup tool that
## silently ignores a typo is a backup tool that silently does not back up.

import std/[os, strutils, tables, sets, times]
import parsetoml
import sys

type
  ConfigError* = object of ValueError

  EngineKind* = enum
    ekBtrfs = "btrfs", ekZfs = "zfs", ekRestic = "restic", ekMaintain = "maintain", ekDisk = "disk",
    ekWatch = "watch", ekCommand = "command", ekSmart = "smart", ekCheck = "check"

  Keep* = object
    ## Counts apply to both snapshot retention and `restic forget`.
    ## The `within*` values are restic durations (y/m/d/h, m = month) and apply to restic only.
    last*, hourly*, daily*, weekly*, monthly*, yearly*: int
    within*, withinHourly*, withinDaily*, withinWeekly*, withinMonthly*, withinYearly*: string

  Group* = object
    host*, tag*: string

  ForgetRule* = object
    host*, tag*: string
    keep*: Keep

  ExcludeSet* = object
    caches*: bool
    paths*, patterns*: seq[string]
    keep*: seq[string]         ## paths backed up even though a path or pattern excludes them
    ifPresent*: string         ## marker file: a directory that holds it is not backed up

  CheckKind* = enum
    ckUnit = "unit", ckHttp = "http", ckTcp = "tcp", ckTls = "tls", ckCommand = "command"

  Check* = object
    ## One entry of a check job's `checks`.
    kind*: CheckKind
    name*: string
    target*: string            ## the unit, URL, host:port or command
    user*: string              ## unit: that user's systemd; command: run as that user
    critical*: bool
    timeout*: int64
    status*: int               ## http: expected status, 0 = any 2xx or 3xx
    contains*: string          ## http
    starttls*: string          ## tls: "", "smtp", "imap"
    certDays*: int             ## http (https) / tls

  Job* = ref object
    name*: string
    engine*: EngineKind
    every*: int64              ## seconds
    everyStr*: string
    at*: string                ## "HH:MM", only for 1d / 1w
    weekday*: string           ## "Mon".."Sun", only for 1w
    timeout*, maxAge*, retry*: int64
    user*: string              ## run the tool as this user (maintain only)
    # btrfs / zfs / command
    prefix*, dest*, dataset*: string
    run*: string               ## command: makes the copy in the directory given as $1
    keep*: Keep
    hasKeep*: bool
    # btrfs source, restic sources
    source*: seq[string]
    # restic
    fromJob*: string
    excludes*: seq[string]
    repo*, password*, restPassword*: string
    compression*: string       ## "", "auto", "off", "max"
    sourceMaxAge*: int64       ## 0 = unset; the newest file of the sources must be younger
    warnAdded*: int64          ## 0 = unset; a backup that adds more bytes is a warning
    prune*: bool
    # maintain
    forget*: seq[ForgetRule]
    checkSubset*: int          ## 0 = no data check, else N of --read-data-subset=k/N
    restoreTest*: int64        ## 0 = never
    restore*: seq[Group]
    # disk
    path*, pool*: string
    warn*, crit*: float        ## used fraction, 0 = unset
    warnFree*, critFree*: int64 ## free bytes, 0 = unset
    scrubMaxAge*: int64
    # check
    checks*: seq[Check]
    failedUnits*: bool
    failedCritical*: bool      ## a failed unit makes the job red, not yellow
    failedIgnore*: seq[string] ## globs
    kernelErrors*: bool
    kernelWithin*: int64       ## seconds: how long an error is reported from when it was first seen
    kernelCritical*: bool
    kernelIgnore*: seq[string] ## substrings of the message
    kernelPriority*: string    ## this syslog priority or more serious (journalctl -p)
    kernelTimeout*: int64      ## for journalctl
    # every engine
    queue*: string             ## jobs of the same queue run one at a time; "" = none
    needs*: seq[string]        ## other hosts this job cannot work without (the watch's names)

  WatchConfig* = object
    ## `keeper watch` (a job with engine "watch"), on the host that receives the pushes.
    inbox*: string             ## <host>.json files pushed by the hosts
    heartbeat*: string         ## watch.json, fetched back by the hosts on every push
    www*: string               ## the static page
    mailTo*, mailFrom*: string
    sendmail*: string          ## local sendmail binary, or:
    smtp*: string              ## smtp://host:port (curl); takes precedence
    smtpUser*, smtpPassword*: string        ## optional, password is a file
    reportAt*: string          ## "HH:MM", daily report
    confirm*: int              ## consecutive checks before a problem is reported
    pushoverToken*, pushoverUser*: string   ## files; optional
    pushoverOkToken*: string   ## file; optional, a second app for "resolved"
    pushoverUrl*: string       ## the Pushover API
    aliveOnly*: HashSet[string] ## hosts judged only on whether they (and their watch) are alive
    silence*: Table[string, int64]          ## max_silence per host
    defaultSilence*: int64

  KitConfig* = object
    ## `keeper kit`: everything needed to restore this host, encrypted to `recipient`.
    recipient*: string         ## age1… (public: hosts hold no secret to make a kit)
    dir*: string               ## where <host>.age and <host>.fp are written
    extra*: seq[string]        ## `include`: more files (globs; `~` = home of `user`)

  PushTarget* = object
    user*, host*, port*: string
    dir*: string               ## as sftp sees it: relative to home, or absolute

  Config* = ref object
    file*: string
    dir*: string               ## directory of the config file: ssh/, rclone.conf live here
    host*, user*: string
    stateDir*, cacheDir*: string
    keeps*: Table[string, Keep]
    excludes*: Table[string, ExcludeSet]
    pushTarget*: string
    push*: PushTarget
    probes*: seq[(string, string)]  ## (host, address): LAN hosts this one tells the watch it can reach
    watch*: WatchConfig
    hasWatch*: bool
    kit*: KitConfig
    hasKit*: bool
    rebuildIgnore*: seq[string]  ## `[rebuild] ignore`: what a rebuild may lose (the check does not warn about it)
    jobs*: seq[Job]

const
  ValidEvery* = ["5m", "10m", "15m", "30m", "1h", "2h", "3h", "4h", "6h", "12h", "1d", "1w"]
  Weekdays* = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
  Day* = 86400'i64
  Priorities* = ["emerg", "alert", "crit", "err", "warning", "notice", "info", "debug"]
  KernelWithin* = 3600'i64   ## kernel_errors defaults
  KernelPriority* = "err"
  KernelTimeout* = 30'i64
  PushoverUrl* = "https://api.pushover.net/1/messages.json"

proc fail(msg: string) {.noreturn.} =
  raise newException(ConfigError, msg)

# ---------------------------------------------------------------- values

proc parseDuration*(s: string): int64 =
  ## keeper durations: `90s`, `15m`, `3h`, `45d`, `1w`, combinations like `1d12h`.
  ## Here `m` is minutes (unlike restic durations, see `validResticDuration`).
  if s.len == 0: fail "empty duration"
  var num = ""
  var total = 0'i64
  for c in s:
    if c.isDigit: num.add c
    else:
      if num.len == 0: fail "invalid duration '" & s & "'"
      let n = parseBiggestInt(num)
      let unit = case c
        of 's': 1'i64
        of 'm': 60'i64
        of 'h': 3600'i64
        of 'd': Day
        of 'w': 7 * Day
        else: fail "invalid duration unit '" & $c & "' in '" & s & "'"
      total += n * unit
      num = ""
  if num.len > 0: fail "duration '" & s & "' lacks a unit (s, m, h, d, w)"
  if total <= 0: fail "duration '" & s & "' must be positive"
  total

proc clock*(t: Time, now: Time): string =
  ## The time on the clock, not "4m ago": a problem's text is read later, in a mail or in the
  ## resolved list, when "ago" no longer says from when. Today: 02:35; this week: Mon 02:35;
  ## before: 30 Nov 02:35 (2025-11-30 02:35 in another year).
  let l = t.local
  let n = now.local
  if l.year == n.year and l.yearday == n.yearday: l.format("HH:mm")
  elif now - t < initDuration(days = 6) and t <= now: l.format("ddd HH:mm")
  elif l.year == n.year: l.format("d MMM HH:mm")
  else: l.format("yyyy-MM-dd HH:mm")


proc formatDuration*(secs: int64): string =
  ## Inverse of parseDuration, using the largest exact units.
  if secs <= 0: return "0s"
  var s = secs
  for (unit, size) in [("w", 7 * Day), ("d", Day), ("h", 3600'i64), ("m", 60'i64), ("s", 1'i64)]:
    if s >= size:
      result.add $(s div size) & unit
      s = s mod size

proc validResticDuration*(s: string): bool =
  ## restic's `--keep-within*` grammar: one or more `<n>y|m|d|h`.
  if s.len == 0: return false
  var hasDigit = false
  for c in s:
    if c.isDigit: hasDigit = true
    elif c in {'y', 'm', 'd', 'h'} and hasDigit: hasDigit = false
    else: return false
  not hasDigit

proc parseSize*(s: string): int64 =
  ## `40G`, `500M`, `2T` (binary units) or plain bytes.
  if s.len == 0: fail "empty size"
  let unit = s[^1].toUpperAscii
  let mult = case unit
    of 'K': 1024'i64
    of 'M': 1024'i64 * 1024
    of 'G': 1024'i64 * 1024 * 1024
    of 'T': 1024'i64 * 1024 * 1024 * 1024
    else: 1'i64
  let digits = if mult == 1: s else: s[0 ..^ 2]
  try: result = parseBiggestInt(digits) * mult
  except ValueError: fail "invalid size '" & s & "'"
  if result <= 0: fail "size '" & s & "' must be positive"

proc parsePercent(s, ctx: string): float =
  if not s.endsWith("%"): fail ctx & ": expected a percentage like \"80%\", got '" & s & "'"
  try: result = parseFloat(s[0 ..^ 2]) / 100
  except ValueError: fail ctx & ": invalid percentage '" & s & "'"
  if result <= 0 or result >= 1: fail ctx & ": percentage out of range: '" & s & "'"

proc parseClock(s, ctx: string): string =
  let parts = s.split(':')
  if parts.len != 2 or parts[0].len != 2 or parts[1].len != 2 or
      not parts[0].allCharsInSet(Digits) or not parts[1].allCharsInSet(Digits) or
      parseInt(parts[0]) > 23 or parseInt(parts[1]) > 59:
    fail ctx & ": 'at' must be HH:MM, got '" & s & "'"
  s

proc validName(s: string): bool =
  s.len > 0 and s[0] in {'a'..'z', '0'..'9'} and s.allCharsInSet({'a'..'z', '0'..'9', '-', '_'})

# ---------------------------------------------------------------- TOML access

type Section = object
  t: TomlTableRef
  ctx: string
  used: HashSet[string]

proc section(v: TomlValueRef, ctx: string): Section =
  if v.kind != TomlValueKind.Table: fail ctx & ": expected a table"
  Section(t: v.tableVal, ctx: ctx)

proc has(s: Section, key: string): bool = s.t.hasKey(key)

proc raw(s: var Section, key: string): TomlValueRef =
  s.used.incl key
  s.t[key]

proc str(s: var Section, key: string, default = "", required = false): string =
  if not s.has(key):
    if required: fail s.ctx & ": missing '" & key & "'"
    return default
  let v = s.raw(key)
  if v.kind != TomlValueKind.String: fail s.ctx & ": '" & key & "' must be a string"
  if v.stringVal.len == 0: fail s.ctx & ": '" & key & "' must not be empty"
  v.stringVal

proc strList(s: var Section, key: string, required = false): seq[string] =
  ## Accepts a single string or an array of strings.
  if not s.has(key):
    if required: fail s.ctx & ": missing '" & key & "'"
    return @[]
  let v = s.raw(key)
  case v.kind
  of TomlValueKind.String: result = @[v.stringVal]
  of TomlValueKind.Array:
    for e in v.arrayVal:
      if e.kind != TomlValueKind.String: fail s.ctx & ": '" & key & "' must contain strings"
      result.add e.stringVal
  else: fail s.ctx & ": '" & key & "' must be a string or an array of strings"
  for e in result:
    if e.len == 0: fail s.ctx & ": '" & key & "' contains an empty string"
  if required and result.len == 0: fail s.ctx & ": '" & key & "' must not be empty"

proc boolean(s: var Section, key: string, default = false): bool =
  if not s.has(key): return default
  let v = s.raw(key)
  if v.kind != TomlValueKind.Bool: fail s.ctx & ": '" & key & "' must be true or false"
  v.boolVal

proc integer(s: var Section, key: string): int =
  let v = s.raw(key)
  if v.kind != TomlValueKind.Int or v.intVal < 0: fail s.ctx & ": '" & key & "' must be a non-negative integer"
  int(v.intVal)

proc duration(s: var Section, key: string, default = 0'i64): int64 =
  if not s.has(key): return default
  let v = s.str(key)
  try: parseDuration(v)
  except ConfigError as e: fail s.ctx & ": '" & key & "': " & e.msg

proc finish(s: Section) =
  for k in s.t.keys:
    if k notin s.used: fail s.ctx & ": unknown key '" & k & "'"

# ---------------------------------------------------------------- pieces

proc parseKeep(v: TomlValueRef, ctx: string): Keep =
  var s = section(v, ctx)
  for key in ["last", "hourly", "daily", "weekly", "monthly", "yearly"]:
    if s.has(key):
      let n = s.integer(key)
      case key
      of "last": result.last = n
      of "hourly": result.hourly = n
      of "daily": result.daily = n
      of "weekly": result.weekly = n
      of "monthly": result.monthly = n
      of "yearly": result.yearly = n
  for key in ["within", "within_hourly", "within_daily", "within_weekly", "within_monthly", "within_yearly"]:
    if s.has(key):
      let d = s.str(key)
      if not validResticDuration(d): fail ctx & ": '" & key & "' is not a restic duration (like 7d, 4m, 2y): '" & d & "'"
      case key
      of "within": result.within = d
      of "within_hourly": result.withinHourly = d
      of "within_daily": result.withinDaily = d
      of "within_weekly": result.withinWeekly = d
      of "within_monthly": result.withinMonthly = d
      of "within_yearly": result.withinYearly = d
  s.finish
  if result == Keep(): fail ctx & ": empty keep policy (it would keep nothing)"

proc hasWithin*(k: Keep): bool =
  (k.within & k.withinHourly & k.withinDaily & k.withinWeekly & k.withinMonthly & k.withinYearly).len > 0

proc keepRef(cfg: Config, s: var Section, key: string): Keep =
  ## `keep = "name"` refers to [keep.name]; `keep = { … }` is inline.
  let v = s.raw(key)
  if v.kind == TomlValueKind.String:
    if v.stringVal notin cfg.keeps: fail s.ctx & ": unknown keep policy '" & v.stringVal & "'"
    cfg.keeps[v.stringVal]
  else:
    parseKeep(v, s.ctx & ".keep")

proc isAbsPath(p: string): bool = p.len > 0 and p[0] == '/'

var assumeUsers* = false
  ## `keeper recover` reads the config of a host that is gone: its users may not exist here.

proc userHome*(user: string): string =
  try: lookupUser(user).home
  except OSError:
    if assumeUsers: (if user == "root": "/root" else: "/home/" & user)
    else: fail "unknown user '" & user & "'"

proc expandHome*(cfg: Config, p: string): string =
  ## `~` and `~/x` expand to the home of the configured `user`.
  if p == "~": cfg.user.userHome
  elif p.startsWith("~/"): cfg.user.userHome / p[2 ..^ 1]
  else: p

proc isUnder*(path, root: string): bool =
  let r = if root.endsWith("/"): root else: root & "/"
  path == root or root == "/" or path.startsWith(r)

proc parsePushTarget*(url: string): PushTarget =
  ## sftp://user@host:port/dir (relative to home) or sftp://user@host:port//abs/dir
  if not url.startsWith("sftp://"): fail "push.target must be an sftp:// URL"
  let rest = url[7 .. ^1]
  let slash = rest.find('/')
  if slash < 0: fail "push.target has no directory"
  var authority = rest[0 ..< slash]
  let path = rest[slash + 1 .. ^1]
  result.dir = if path.startsWith("/"): path else: path.strip(chars = {'/'})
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
  if result.host.len == 0 or result.dir.len == 0: fail "invalid push.target " & url

proc isRest*(repo: string): bool = repo.startsWith("rest:")
proc isSftp*(repo: string): bool = repo.startsWith("sftp:")
proc isLocalRepo*(repo: string): bool = repo.isAbsPath

proc jobByName*(cfg: Config, name: string): Job =
  for j in cfg.jobs:
    if j.name == name: return j
  nil

# ---------------------------------------------------------------- jobs

const QueueWait* = 86400'i64
  ## How long a job waits for its queue before giving up.

proc defaultQueue(e: EngineKind): string =
  ## Jobs that load disk, network and memory for long share the queue "backup": one at
  ## a time per host. Snapshots, disk checks, service checks and the watch take seconds
  ## and are the heartbeat: no queue. A command job is a snapshot too: a backup that
  ## holds the queue may need a fresh copy, and a command job waiting for it could never
  ## make it.
  if e in {ekRestic, ekMaintain}: "backup" else: ""

proc defaultTimeout(e: EngineKind): int64 =
  case e
  of ekBtrfs, ekZfs: 5 * 60
  of ekDisk, ekWatch, ekCheck: 2 * 60
  of ekSmart: 5 * 60
  of ekRestic, ekMaintain: 12 * 3600
  of ekCommand: 3600

proc validHostPort(s: string): bool =
  let i = s.rfind(':')
  i > 0 and i < s.len - 1 and s[i + 1 .. ^1].allCharsInSet(Digits) and not s.startsWith("-") and
    ' ' notin s

proc parseChecks(job: Job, s: var Section) =
  if not s.has("checks") and not s.has("failed_units") and not s.has("kernel_errors"):
    fail s.ctx & ": nothing to check (no 'checks', 'failed_units' or 'kernel_errors')"
  if s.has("checks"):
    let cv = s.raw("checks")
    if cv.kind != TomlValueKind.Array: fail s.ctx & ": 'checks' must be an array of tables"
    var names = initHashSet[string]()
    for i, e in cv.arrayVal:
      var cs = section(e, s.ctx & ".checks[" & $(i + 1) & "]")
      var c: Check
      var kinds: seq[CheckKind]
      for k in CheckKind:
        if cs.has($k): kinds.add k
      if kinds.len != 1: fail cs.ctx & ": exactly one of unit, http, tcp, tls, command is required"
      c.kind = kinds[0]
      c.target = cs.str($c.kind)
      c.name = cs.str("name")
      c.critical = cs.boolean("critical")
      c.timeout = cs.duration("timeout", if c.kind == ckCommand: 60 else: 10)
      if c.timeout >= job.timeout: fail cs.ctx & ": 'timeout' must be shorter than the job's timeout"
      case c.kind
      of ckUnit:
        c.user = cs.str("user")
        if c.user.len > 0: discard userHome(c.user)
        if c.target.startsWith("-") or ' ' in c.target or '/' in c.target:
          fail cs.ctx & ": invalid unit '" & c.target & "'"
        if '.' notin c.target: c.target.add ".service"
        if c.name.len == 0: c.name = (if c.user.len > 0: c.user & ":" else: "") & c.target.replace(".service", "")
      of ckHttp:
        if not (c.target.startsWith("http://") or c.target.startsWith("https://")):
          fail cs.ctx & ": 'http' must be an http:// or https:// URL"
        if cs.has("status"):
          c.status = cs.integer("status")
          if c.status < 100 or c.status > 599: fail cs.ctx & ": 'status' must be an HTTP status (100-599)"
        c.contains = cs.str("contains")
        if cs.has("cert_days"):
          if not c.target.startsWith("https://"): fail cs.ctx & ": 'cert_days' needs an https:// URL"
          c.certDays = cs.integer("cert_days")
        elif c.target.startsWith("https://"): c.certDays = 14
        if c.name.len == 0:
          c.name = c.target.split("://", 1)[1]
          if c.name.endsWith("/"): c.name.setLen(c.name.len - 1)
      of ckTcp, ckTls:
        if not validHostPort(c.target): fail cs.ctx & ": '" & $c.kind & "' must be host:port, got '" & c.target & "'"
        if c.kind == ckTls:
          c.starttls = cs.str("starttls")
          if c.starttls notin ["", "smtp", "imap"]: fail cs.ctx & ": 'starttls' must be smtp or imap"
          c.certDays = if cs.has("cert_days"): cs.integer("cert_days") else: 14
        if c.name.len == 0: c.name = c.target
      of ckCommand:
        c.user = cs.str("user")
        if c.user.len > 0: discard userHome(c.user)
        if c.name.len == 0: fail cs.ctx & ": a command needs a 'name'"
      if c.name in names: fail cs.ctx & ": duplicate check name '" & c.name & "'"
      names.incl c.name
      cs.finish
      job.checks.add c
  if s.has("failed_units"):
    let fv = s.raw("failed_units")
    case fv.kind
    of TomlValueKind.Bool: job.failedUnits = fv.boolVal
    of TomlValueKind.Table:
      var fs = section(fv, s.ctx & ".failed_units")
      job.failedUnits = true
      job.failedIgnore = fs.strList("ignore")
      job.failedCritical = fs.boolean("critical")
      fs.finish
    else: fail s.ctx & ": 'failed_units' must be true, false or { critical = ..., ignore = [...] }"
  if s.has("kernel_errors"):
    let kv = s.raw("kernel_errors")
    job.kernelWithin = KernelWithin
    job.kernelPriority = KernelPriority
    job.kernelTimeout = KernelTimeout
    case kv.kind
    of TomlValueKind.Bool: job.kernelErrors = kv.boolVal
    of TomlValueKind.Table:
      var ks = section(kv, s.ctx & ".kernel_errors")
      job.kernelErrors = true
      job.kernelWithin = ks.duration("within", KernelWithin)
      job.kernelIgnore = ks.strList("ignore")
      job.kernelCritical = ks.boolean("critical")
      job.kernelPriority = ks.str("priority", default = KernelPriority)
      job.kernelTimeout = ks.duration("timeout", KernelTimeout)
      if job.kernelWithin < job.every: fail ks.ctx & ": 'within' must be at least the job's 'every'"
      if job.kernelPriority notin Priorities:
        fail ks.ctx & ": 'priority' must be one of " & Priorities.join(" ") & ", got '" & job.kernelPriority & "'"
      if job.kernelTimeout >= job.timeout: fail ks.ctx & ": 'timeout' must be shorter than the job's timeout"
      ks.finish
    else: fail s.ctx & ": 'kernel_errors' must be true, false or { within, priority, ignore, critical, timeout }"
  if job.checks.len == 0 and not job.failedUnits and not job.kernelErrors: fail s.ctx & ": nothing to check"

proc parseJob(cfg: Config, v: TomlValueRef, index: int): Job =
  var s = section(v, "job #" & $(index + 1))
  let name = s.str("name", required = true)
  if not validName(name): fail s.ctx & ": invalid name '" & name & "' (use a-z, 0-9, '-', '_')"
  s.ctx = "job '" & name & "'"
  let job = Job(name: name)
  let engine = s.str("engine", required = true)
  try: job.engine = parseEnum[EngineKind](engine)
  except ValueError: fail s.ctx & ": unknown engine '" & engine & "'"

  # schedule
  job.everyStr = s.str("every", required = true)
  if job.everyStr notin ValidEvery:
    fail s.ctx & ": 'every' must be one of " & ValidEvery.join(" ") & ", got '" & job.everyStr & "'"
  job.every = parseDuration(job.everyStr)
  if job.every >= Day:
    let at = s.str("at", required = true)
    if job.every == Day:
      job.at = parseClock(at, s.ctx)
    else:
      let parts = at.splitWhitespace
      if parts.len != 2 or parts[0] notin Weekdays:
        fail s.ctx & ": for every = \"1w\", 'at' must look like \"Mon 10:00\", got '" & at & "'"
      job.weekday = parts[0]
      job.at = parseClock(parts[1], s.ctx)
  elif s.has("at"):
    fail s.ctx & ": 'at' is only valid for daily and weekly jobs"
  job.maxAge = s.duration("max_age", if job.every < Day: 3 * job.every else: job.every * 3 div 2)
  if job.maxAge < job.every: fail s.ctx & ": 'max_age' is shorter than 'every'"
  job.timeout = s.duration("timeout", defaultTimeout(job.engine))
  job.retry = s.duration("retry")
  if job.retry > 0 and job.retry >= job.every: fail s.ctx & ": 'retry' must be shorter than 'every'"

  job.queue = s.str("queue", defaultQueue(job.engine))
  if job.queue.len > 0 and not validName(job.queue): fail s.ctx & ": invalid queue '" & job.queue & "' (use a-z, 0-9, '-', '_')"
  job.needs = s.strList("needs")
  for i, h in job.needs:
    if h == cfg.host: fail s.ctx & ": 'needs' names this host itself"
    if h in job.needs[0 ..< i]: fail s.ctx & ": 'needs' names '" & h & "' twice"
  if job.engine == ekMaintain:
    job.user = s.str("user")
    if job.user.len > 0: discard userHome(job.user)

  case job.engine
  of ekBtrfs:
    let src = s.str("source", required = true)
    if not src.isAbsPath: fail s.ctx & ": 'source' must be an absolute path"
    job.source = @[src.normalizedPath]
    job.prefix = s.str("prefix", required = true)
    job.dest = s.str("dest", required = true).normalizedPath
    if not job.dest.isAbsPath: fail s.ctx & ": 'dest' must be an absolute path"
  of ekCommand:
    let src = s.str("source", required = true)
    if not src.isAbsPath: fail s.ctx & ": 'source' must be an absolute path"
    job.source = @[src.normalizedPath]
    job.prefix = s.str("prefix", required = true)
    job.dest = s.str("dest", required = true).normalizedPath
    if not job.dest.isAbsPath: fail s.ctx & ": 'dest' must be an absolute path"
    if job.dest.isUnder(job.source[0]): fail s.ctx & ": 'dest' must not be inside 'source'"
    job.run = s.str("run", required = true)
  of ekZfs:
    job.dataset = s.str("dataset", required = true)
    job.prefix = s.str("prefix", required = true)
  of ekRestic:
    for src in s.strList("source", required = true):
      let p = cfg.expandHome(src)
      if not p.isAbsPath: fail s.ctx & ": source '" & src & "' must be absolute or start with ~"
      job.source.add p.normalizedPath
    job.fromJob = s.str("from")
    job.excludes = s.strList("excludes")
    job.repo = s.str("repo", required = true)
    job.password = s.str("password", required = true)
    job.restPassword = s.str("rest_password")
    job.compression = s.str("compression")
    if job.compression notin ["", "auto", "off", "max"]:
      fail s.ctx & ": 'compression' must be auto, off or max"
    job.prune = s.boolean("prune")
    job.sourceMaxAge = s.duration("source_max_age")
    if s.has("warn_added"): job.warnAdded = parseSize(s.str("warn_added"))
  of ekMaintain:
    job.repo = s.str("repo", required = true)
    job.password = s.str("password", required = true)
    if s.has("forget"):
      let fv = s.raw("forget")
      if fv.kind != TomlValueKind.Array: fail s.ctx & ": 'forget' must be an array of tables"
      for i, e in fv.arrayVal:
        var fs = section(e, s.ctx & ".forget[" & $i & "]")
        var rule = ForgetRule(host: fs.str("host", required = true), tag: fs.str("tag", required = true))
        if not fs.has("keep"): fail fs.ctx & ": missing 'keep'"
        rule.keep = cfg.keepRef(fs, "keep")
        fs.finish
        job.forget.add rule
    job.prune = s.boolean("prune")
    if s.has("check"):
      let c = s.str("check")
      let parts = c.split('/')
      if parts.len != 2 or parts[0] != "1" or not parts[1].allCharsInSet(Digits) or parts[1].len == 0 or
          parseInt(parts[1]) < 1:
        fail s.ctx & ": 'check' must look like \"1/15\" (read one of N data subsets per run), got '" & c & "'"
      job.checkSubset = parseInt(parts[1])
    job.restoreTest = s.duration("restore_test")
    if s.has("restore"):
      let rv = s.raw("restore")
      if rv.kind != TomlValueKind.Array: fail s.ctx & ": 'restore' must be an array of tables"
      for i, e in rv.arrayVal:
        var rs = section(e, s.ctx & ".restore[" & $i & "]")
        job.restore.add Group(host: rs.str("host", required = true), tag: rs.str("tag", required = true))
        rs.finish
    elif job.restoreTest > 0:
      for r in job.forget: job.restore.add Group(host: r.host, tag: r.tag)
    if job.restore.len > 0 and job.restoreTest == 0: fail s.ctx & ": 'restore' without 'restore_test'"
    if job.restoreTest > 0 and job.restore.len == 0:
      fail s.ctx & ": 'restore_test' needs 'forget' or 'restore' to know which snapshots to test"
    if job.forget.len == 0 and not job.prune and job.checkSubset == 0 and job.restoreTest == 0:
      fail s.ctx & ": nothing to do (no forget, prune, check or restore_test)"
  of ekDisk:
    job.path = s.str("path")
    job.pool = s.str("pool")
    if (job.path.len > 0) == (job.pool.len > 0): fail s.ctx & ": exactly one of 'path' or 'pool' is required"
    if job.path.len > 0 and not job.path.isAbsPath: fail s.ctx & ": 'path' must be absolute"
    if s.has("warn"): job.warn = parsePercent(s.str("warn"), s.ctx & ".warn")
    if s.has("crit"): job.crit = parsePercent(s.str("crit"), s.ctx & ".crit")
    try:
      if s.has("warn_free"): job.warnFree = parseSize(s.str("warn_free"))
      if s.has("crit_free"): job.critFree = parseSize(s.str("crit_free"))
    except ConfigError as e: fail s.ctx & ": " & e.msg
    if job.warn > 0 and job.crit > 0 and job.warn >= job.crit: fail s.ctx & ": 'warn' must be below 'crit'"
    if job.warnFree > 0 and job.critFree > 0 and job.warnFree <= job.critFree:
      fail s.ctx & ": 'warn_free' must be above 'crit_free'"
    if job.warn == 0 and job.crit == 0 and job.warnFree == 0 and job.critFree == 0:
      fail s.ctx & ": no thresholds (warn, crit, warn_free, crit_free)"
    job.scrubMaxAge = s.duration("scrub_max_age")
  of ekCheck:
    job.parseChecks(s)
  of ekWatch, ekSmart:
    discard

  if s.has("keep"):
    if job.engine notin {ekBtrfs, ekZfs, ekCommand, ekRestic}: fail s.ctx & ": 'keep' is not valid for engine " & $job.engine
    job.keep = cfg.keepRef(s, "keep")
    job.hasKeep = true
  if job.engine in {ekBtrfs, ekZfs, ekCommand} and not job.hasKeep:
    fail s.ctx & ": snapshot jobs need 'keep' (otherwise snapshots accumulate forever)"
  if job.engine in {ekBtrfs, ekZfs, ekCommand} and job.keep.hasWithin:
    fail s.ctx & ": 'within*' keep rules apply to restic only"
  s.finish
  job

proc validateRefs(cfg: Config) =
  var watchers = 0
  for j in cfg.jobs:
    if j.engine == ekWatch: inc watchers
  if watchers > 1: fail "only one watch job per host"
  if watchers == 1 and not cfg.hasWatch: fail "a watch job needs a [watch] section"
  if watchers == 0 and cfg.hasWatch: fail "[watch] without a job with engine = \"watch\""
  var names = initHashSet[string]()
  for j in cfg.jobs:
    if j.name in names: fail "duplicate job name '" & j.name & "'"
    names.incl j.name
  var prunes = initTable[string, string]()
  for j in cfg.jobs:
    let ctx = "job '" & j.name & "'"
    if j.engine == ekRestic:
      for e in j.excludes:
        if e notin cfg.excludes: fail ctx & ": unknown excludes '" & e & "'"
      if j.fromJob.len > 0:
        let f = cfg.jobByName(j.fromJob)
        if f == nil: fail ctx & ": 'from' refers to unknown job '" & j.fromJob & "'"
        if f.engine notin {ekBtrfs, ekCommand}: fail ctx & ": 'from' must refer to a btrfs or command job"
        for src in j.source:
          if not src.isUnder(f.source[0]):
            fail ctx & ": source '" & src & "' is not inside '" & f.source[0] & "' (the source of '" & f.name & "')"
      if j.repo.isRest:
        if j.hasKeep or j.prune:
          fail ctx & ": rest-server repos are append-only; forget/prune belong to the maintain job of the repo's host"
      elif j.restPassword.len > 0:
        fail ctx & ": 'rest_password' is only valid for rest: repos"
    if j.engine in {ekRestic, ekMaintain} and j.prune:
      if j.repo in prunes: fail ctx & ": repo '" & j.repo & "' is already pruned by job '" & prunes[j.repo] & "'"
      prunes[j.repo] = j.name
    if j.engine in {ekRestic, ekMaintain} and not j.password.isAbsPath:
      fail ctx & ": 'password' must be an absolute path to a file"

proc parseConfig*(text: string, file = "keeper.toml"): Config =
  let root = try: parsetoml.parseString(text, file)
             except TomlError as e: fail e.msg
  let cfg = Config(file: file, dir: file.parentDir)
  var s = section(root, file)
  cfg.host = s.str("host", required = true)
  cfg.user = s.str("user", required = true)
  discard userHome(cfg.user)
  cfg.stateDir = s.str("state_dir", "/var/lib/keeper")
  cfg.cacheDir = s.str("cache_dir", "/var/cache/keeper")
  if not cfg.stateDir.isAbsPath or not cfg.cacheDir.isAbsPath: fail "state_dir and cache_dir must be absolute"

  if s.has("keep"):
    let kv = s.raw("keep")
    if kv.kind != TomlValueKind.Table: fail "'keep' must be a table of named policies"
    for name, v in kv.tableVal:
      cfg.keeps[name] = parseKeep(v, "keep." & name)
  if s.has("excludes"):
    let ev = s.raw("excludes")
    if ev.kind != TomlValueKind.Table: fail "'excludes' must be a table of named lists"
    for name, v in ev.tableVal:
      var es = section(v, "excludes." & name)
      cfg.excludes[name] = ExcludeSet(caches: es.boolean("caches"), paths: es.strList("paths"),
                                      patterns: es.strList("patterns"), keep: es.strList("keep"),
                                      ifPresent: es.str("if_present"))
      es.finish
  if s.has("push"):
    var ps = section(s.raw("push"), "push")
    cfg.pushTarget = ps.str("target", required = true)
    cfg.push = parsePushTarget(cfg.pushTarget)
    if ps.has("probe"):
      let pv = ps.raw("probe")
      if pv.kind != TomlValueKind.Table: fail "push.probe must be a table: { host = \"address\" }"
      for name, v in pv.tableVal:
        if v.kind != TomlValueKind.String or v.stringVal.len == 0 or v.stringVal.startsWith("-"):
          fail "push.probe." & name & " must be an address"
        cfg.probes.add (name, v.stringVal)
    ps.finish
  if s.has("watch"):
    cfg.hasWatch = true
    var ws = section(s.raw("watch"), "watch")
    let w = addr cfg.watch
    w.inbox = ws.str("inbox", required = true)
    w.heartbeat = ws.str("heartbeat", w.inbox.parentDir / "watch.json")
    w.www = ws.str("www", required = true)
    w.mailTo = ws.str("mail_to")
    if w.mailTo.len == 0:
      # without mail, the mail settings would be silently ignored: a typo or a forgotten mail_to
      for k in ["mail_from", "smtp", "smtp_user", "smtp_password", "sendmail", "report_at"]:
        if ws.has(k): fail "watch." & k & " needs mail_to"
    w.mailFrom = ws.str("mail_from", "keeper@" & cfg.host)
    w.sendmail = ws.str("sendmail", "/usr/sbin/sendmail")
    w.smtp = ws.str("smtp")
    if w.smtp.len > 0 and not (w.smtp.startsWith("smtp://") or w.smtp.startsWith("smtps://")):
      fail "watch.smtp must be smtp://host:port or smtps://host:port"
    w.smtpUser = ws.str("smtp_user")
    w.smtpPassword = ws.str("smtp_password")
    if (w.smtpUser.len > 0) != (w.smtpPassword.len > 0): fail "watch: smtp_user and smtp_password go together"
    if w.smtpUser.len > 0 and w.smtp.len == 0: fail "watch: smtp_user needs smtp"
    w.reportAt = parseClock(ws.str("report_at", "08:00"), "watch")
    w.confirm = if ws.has("confirm"): ws.integer("confirm") else: 2
    if w.confirm < 1: fail "watch.confirm must be at least 1"
    w.pushoverToken = ws.str("pushover_token")
    w.pushoverUser = ws.str("pushover_user")
    if (w.pushoverToken.len > 0) != (w.pushoverUser.len > 0):
      fail "watch: pushover_token and pushover_user go together"
    w.pushoverOkToken = ws.str("pushover_ok_token")
    if w.pushoverOkToken.len > 0 and w.pushoverToken.len == 0:
      fail "watch: pushover_ok_token needs pushover_token"
    w.pushoverUrl = ws.str("pushover_url", PushoverUrl)
    if not (w.pushoverUrl.startsWith("https://") or w.pushoverUrl.startsWith("http://") or
            w.pushoverUrl.startsWith("file://")):
      fail "watch.pushover_url must be an http(s):// URL (file:// only for tests)"
    if w.mailTo.len == 0 and w.pushoverToken.len == 0:
      fail "watch: nothing to notify with; set mail_to, pushover_token, or both"
    w.defaultSilence = ws.duration("max_silence", Day)
    if ws.has("hosts"):
      let hv = ws.raw("hosts")
      if hv.kind != TomlValueKind.Table: fail "watch.hosts must be a table"
      for name, v in hv.tableVal:
        var hs = section(v, "watch.hosts." & name)
        w.silence[name] = hs.duration("max_silence", w.defaultSilence)
        if hs.boolean("alive_only"): w.aliveOnly.incl name
        hs.finish
    for p in [w.inbox, w.heartbeat, w.www]:
      if not p.isAbsPath: fail "watch: paths must be absolute"
    ws.finish
  if s.has("kit"):
    cfg.hasKit = true
    var ks = section(s.raw("kit"), "kit")
    cfg.kit.recipient = ks.str("recipient", required = true)
    if not cfg.kit.recipient.startsWith("age1") or cfg.kit.recipient.len != 62:
      fail "kit.recipient must be an age1... public key (keeper kit-key prints it)"
    cfg.kit.dir = ks.str("dir", cfg.stateDir / "kit")
    if not cfg.kit.dir.isAbsPath: fail "kit.dir must be absolute"
    for p in ks.strList("include"):
      let e = cfg.expandHome(p)
      if not e.isAbsPath: fail "kit.include: '" & p & "' must be absolute or start with ~"
      cfg.kit.extra.add e
    ks.finish
  if s.has("rebuild"):
    var rs = section(s.raw("rebuild"), "rebuild")
    for p in rs.strList("ignore"):
      let e = cfg.expandHome(p)
      if not e.isAbsPath: fail "rebuild.ignore: '" & p & "' must be absolute or start with ~"
      cfg.rebuildIgnore.add e
    rs.finish
  if s.has("job"):
    let jv = s.raw("job")
    if jv.kind != TomlValueKind.Array: fail "'job' must be an array of tables ([[job]])"
    for i, v in jv.arrayVal:
      cfg.jobs.add cfg.parseJob(v, i)
  s.finish
  cfg.validateRefs
  cfg

proc loadConfig*(file: string): Config =
  if not fileExists(file): fail "config file not found: " & file
  parseConfig(readFile(file), file)
