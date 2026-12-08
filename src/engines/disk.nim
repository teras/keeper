## disk: space (threshold and growth rate) and health (device errors, pool
## state, age and result of the last scrub). The scrub itself is done by the
## system (btrfs-scrub@.timer, zfsutils cron); keeper checks that it happened.

import std/[json, times, strutils, math, algorithm]
import std/posix except Time
import ../config, ../runner, ../context, ../state

const
  SampleEvery = 3600'i64        # one usage sample per hour
  SampleKeep = 30 * 86400'i64   # for 30 days
  TrendWindow = 7 * 86400'i64   # trend over the last 7 days
  TrendMinDays = 3              # ...but only once there are 3 day-to-day changes
  DayTolerance = 3 * 3600'i64   # how far a sample may be from the hour it stands for

type Usage = object
  size, free: int64
  used: float

proc statvfsUsage(path: string): Usage =
  var s: Statvfs
  if statvfs(path.cstring, s) != 0: raise newException(OSError, "statvfs " & path)
  let bs = int64(s.f_frsize)
  let usedBlocks = int64(s.f_blocks) - int64(s.f_bfree)
  let avail = int64(s.f_bavail)
  result.size = (usedBlocks + avail) * bs      # like df: reserved blocks are not "free"
  result.free = avail * bs
  result.used = if usedBlocks + avail > 0: usedBlocks / (usedBlocks + avail) else: 0.0

proc parseCTime*(s: string): Time =
  ## "Sun Sep 14 00:24:01 2026" (local time)
  let f = s.splitWhitespace
  if f.len < 5: raise newException(ValueError, "bad time '" & s & "'")
  parse(f[1] & " " & f[2] & " " & f[3] & " " & f[4], "MMM d HH:mm:ss yyyy", local()).toTime

proc trendPerDay*(samples: JsonNode, now: int64): float =
  ## Growth of the used fraction per day: the median of the day-to-day changes over the
  ## trend window. A one-off jump (a first backup, a cleanup) moves a single day and is
  ## ignored; a steady growth, even one that comes all at once every night, moves them all.
  var daily: seq[(int64, float)]   # the sample nearest to each of now, now - 1d, …
  for k in 0'i64 .. TrendWindow div 86400:
    let target = now - k * 86400
    var best: JsonNode = nil
    for s in samples:
      let d = abs(s[0].getBiggestInt - target)
      if d <= DayTolerance and (best.isNil or d < abs(best[0].getBiggestInt - target)): best = s
    if not best.isNil and (daily.len == 0 or daily[^1][0] != best[0].getBiggestInt):
      daily.add (best[0].getBiggestInt, best[1].getFloat)
  var rates: seq[float]
  for i in 1 ..< daily.len:   # a day the host was off is skipped: the change spans more days
    rates.add (daily[i - 1][1] - daily[i][1]) / (float(daily[i - 1][0] - daily[i][0]) / 86400)
  if rates.len < TrendMinDays: return 0
  rates.sort
  let m = rates.len div 2
  if rates.len mod 2 == 1: rates[m] else: (rates[m - 1] + rates[m]) / 2

proc btrfsHealth(ctx: Ctx, path: string, problems, warnings: var seq[string]): string =
  ## Returns the time of the last scrub ("" if unknown).
  let st = ctx.r.query(@["btrfs", "device", "stats", path])
  if st.code != 0 and st.output.len == 0:
    problems.add "cannot read device stats"
  for line in st.output.splitLines:
    let f = line.splitWhitespace
    if f.len == 2 and f[1] != "0":
      problems.add "device error counter " & f[0] & " = " & f[1]
  let sc = ctx.r.query(@["btrfs", "scrub", "status", path])
  for line in sc.output.splitLines:
    let i = line.find(':')
    if i < 0: continue
    let key = line[0 ..< i].strip
    let val = line[i + 1 .. ^1].strip
    case key
    of "Scrub started":
      try: result = parseCTime(val).isoTime
      except ValueError: discard
    of "Status":
      if val notin ["finished", "running"]: warnings.add "last scrub: " & val
    of "Error summary":
      if val != "no errors found": problems.add "scrub found errors: " & val

proc zfsScanTime*(line: string): string =
  ## The scrub's time from the "scan:" line of `zpool status`: when the last one finished, or,
  ## while one runs, when it started (a running scrub counts as fresh, as with btrfs).
  ##   "scan: scrub repaired 0B in 04:00:00 with 0 errors on Sun Jan  4 04:00:00 2026"
  ##   "scan: scrub in progress since Thu Jan  1 03:00:00 2026"
  const Running = "scrub in progress since "
  var at = line.find(Running)
  if at >= 0: at += Running.len
  else:
    at = line.rfind(" on ")
    if at < 0: return ""
    at += 4
  try: parseCTime(line[at .. ^1]).isoTime
  except ValueError: ""

proc zfsHealth(ctx: Ctx, pool: string, u: var Usage, problems, warnings: var seq[string]): string =
  let l = ctx.r.query(@["zpool", "list", "-H", "-p", "-o", "size,alloc,free,health", pool])
  let f = l.output.strip.split('\t')
  if l.code != 0 or f.len != 4:
    problems.add "cannot read pool " & pool
    return
  u.size = parseBiggestInt(f[0])
  u.free = parseBiggestInt(f[2])
  u.used = parseBiggestInt(f[1]) / u.size
  if f[3] != "ONLINE": problems.add "pool " & pool & " is " & f[3]
  let st = ctx.r.query(@["zpool", "status", pool])
  for raw in st.output.splitLines:
    let line = raw.strip
    if line.startsWith("scan:"):
      result = zfsScanTime(line)
      let w = line.find(" with ")
      if w > 0 and not line[w .. ^1].startsWith(" with 0 errors"): problems.add line
    elif line.startsWith("errors:") and line != "errors: No known data errors":
      problems.add line

proc runDisk*(ctx: Ctx): JobResult =
  let job = ctx.job
  var problems, warnings: seq[string]
  var u: Usage
  var lastScrub = ""
  var target = job.path
  if job.pool.len > 0:
    target = job.pool
    lastScrub = ctx.zfsHealth(job.pool, u, problems, warnings)
  else:
    u = statvfsUsage(job.path)
    let fs = ctx.r.query(@["findmnt", "-n", "-o", "FSTYPE", "-T", job.path]).output.strip
    if fs == "btrfs": lastScrub = ctx.btrfsHealth(job.path, problems, warnings)

  if job.crit > 0 and u.used >= job.crit: problems.add "used " & $round(u.used * 100, 1) & "%"
  elif job.warn > 0 and u.used >= job.warn: warnings.add "used " & $round(u.used * 100, 1) & "%"
  if job.critFree > 0 and u.free <= job.critFree: problems.add "free " & $(u.free div (1 shl 30)) & "G"
  elif job.warnFree > 0 and u.free <= job.warnFree: warnings.add "free " & $(u.free div (1 shl 30)) & "G"
  if job.scrubMaxAge > 0:
    if lastScrub.len == 0: warnings.add "no scrub found"
    elif getTime() - parseIso(lastScrub) > initDuration(seconds = job.scrubMaxAge):
      warnings.add "last scrub " & lastScrub

  let now = getTime().toUnix
  var samples = ctx.st.data{"samples"}
  if samples == nil or samples.kind != JArray: samples = newJArray()
  if samples.len == 0 or now - samples[^1][0].getBiggestInt >= SampleEvery:
    samples.add %*[now, round(u.used, 5)]
  var kept = newJArray()
  for s in samples:
    if now - s[0].getBiggestInt <= SampleKeep: kept.add s
  ctx.st.data["samples"] = kept

  let health = if problems.len > 0: "failed" elif warnings.len > 0: "warning" else: "ok"
  let stats = %*{"path": target, "size": u.size, "free": u.free, "used": round(u.used, 4),
                 "trend_per_day": round(trendPerDay(kept, now), 5), "health": health,
                 "last_scrub": (if lastScrub.len > 0: %lastScrub else: newJNull()),
                 "problems": problems & warnings}
  JobResult(result: health, message: (problems & warnings).join("; "), stats: stats)
