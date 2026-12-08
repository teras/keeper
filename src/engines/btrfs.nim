## btrfs: read-only snapshot of a subvolume + retention.
## Deletes only read-only snapshots inside `dest` whose name it would produce
## itself, and never one that a backup is reading (pin lock).

import std/[os, strutils, times, json, sets, algorithm]
import ../config, ../runner, ../context, ../retention, ../canary, ../sys, ../sysinfo
import snapnames

const PinDir* = ".pins"

type SubvolInfo* = object
  ok*, readonly*, snapshot*: bool
  created*: Time

proc parseBtrfsTime(s: string): Time =
  ## "2026-01-01 12:00:00 +0100"
  let f = s.splitWhitespace
  if f.len != 3 or f[2].len != 5: raise newException(ValueError, "unexpected time '" & s & "'")
  let base = parse(f[0] & " " & f[1], "yyyy-MM-dd HH:mm:ss", utc()).toTime
  let sign = if f[2][0] == '-': -1 else: 1
  let offset = parseInt(f[2][1 .. 2]) * 3600 + parseInt(f[2][3 .. 4]) * 60
  base - initDuration(seconds = sign * offset)

proc parseSubvolShow*(output: string): SubvolInfo =
  for line in output.splitLines:
    let i = line.find(':')
    if i < 0: continue
    let key = line[0 ..< i].strip
    let val = line[i + 1 .. ^1].strip
    case key
    of "Creation time":
      try: result.created = parseBtrfsTime(val)
      except ValueError: return
    of "Flags": result.readonly = "readonly" in val
    of "Parent UUID": result.snapshot = val != "-" and val.len > 0
  result.ok = result.created != Time()

proc subvolInfo(r: Runner, path: string): SubvolInfo =
  let o = r.query(@["btrfs", "subvolume", "show", path])
  if o.code == 0: result = parseSubvolShow(o.output)

proc pinPath*(job: Job, name: string): string = job.dest / PinDir / name & ".lock"

proc listSnapshots*(r: Runner, job: Job, foreign: var seq[string]): seq[Snap] =
  if not dirExists(job.dest): return
  for kind, path in walkDir(job.dest):
    let name = path.extractFilename
    if name.startsWith("."): continue
    if kind != pcDir or not isSnapName(job.prefix, name):
      if name.startsWith(job.prefix & "-"): foreign.add name
      continue
    let info = r.subvolInfo(path)
    if info.ok and info.readonly and info.snapshot:
      result.add Snap(name: name, created: info.created)
    else:
      foreign.add name

proc latestSnapshot*(r: Runner, job: Job): Snap =
  ## Newest by creation time (not by name); Snap() when there is none.
  var foreign: seq[string]
  var snaps = r.listSnapshots(job, foreign)
  if snaps.len == 0: return Snap()
  snaps.sort(proc (a, b: Snap): int = cmp(b.created, a.created))
  snaps[0]

proc prune(ctx: Ctx): JobResult =
  let job = ctx.job
  var foreign: seq[string]
  let snaps = ctx.r.listSnapshots(job, foreign)
  for f in foreign: ctx.r.log "not touching " & (job.dest / f) & ": not a read-only snapshot made by keeper"
  let keep = keepSet(snaps, job.keep)
  var deleted, pinned = 0
  var res = ok()
  for s in snaps:
    if s.name in keep: continue
    let path = job.dest / s.name
    if ctx.dryRun:
      echo "would delete: ", path
      continue
    var pin = tryLock(job.pinPath(s.name), exclusive = true)
    if not pin.isLocked:
      ctx.r.log "in use, kept for now: " & path
      inc pinned
      continue
    let o = ctx.r.run Cmd(argv: @["btrfs", "subvolume", "delete", path], mutating: true, timeout: ctx.remaining)
    if o.code == 0:
      inc deleted
      removeFile(job.pinPath(s.name))
    else:
      res = res.worse(fromOutcome(o, "delete " & s.name))
    pin.release
  ctx.r.log "retention: " & $snaps.len & " snapshots, kept " & $keep.len & ", deleted " & $deleted &
            (if pinned > 0: ", " & $pinned & " in use" else: "")
  res.stats = %*{"count": snaps.len - deleted}
  res

proc canaryDirs(ctx: Ctx): seq[string] =
  ## The first source of every restic job that reads from this snapshot job.
  for j in ctx.cfg.jobs:
    if j.engine == ekRestic and j.fromJob == ctx.job.name and j.source[0] notin result:
      result.add j.source[0]

proc runBtrfs*(ctx: Ctx): JobResult =
  let job = ctx.job
  let now = getTime()
  let name = snapName(job.prefix, now)
  let target = job.dest / name
  var res = ok()
  if dirExists(target):
    # a repeated local hour (end of DST): one snapshot less per year
    ctx.r.log "snapshot " & target & " already exists, skipping"
  else:
    for dir in ctx.canaryDirs:
      try: ctx.r.writeCanary(dir)
      except OSError as e: ctx.r.log "! canary: " & e.msg
    # a snapshot that holds keeper's config holds the description of this machine too, as
    # of now: the backups that read the snapshot (`from`) carry it
    if ctx.cfg.dir.isUnder(job.source[0]): writeSysinfo(ctx.cfg, ctx.r)
    let o = ctx.r.run Cmd(argv: @["btrfs", "subvolume", "snapshot", "-r", job.source[0], target],
                          mutating: true, timeout: ctx.remaining)
    res = fromOutcome(o, "snapshot")
    if not res.isSuccess: return res
    res.message = name
  let p = ctx.prune
  result = res.worse(p)
  result.stats = p.stats
  if result.stats != nil: result.stats["latest"] = %name
