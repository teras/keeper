## zfs: snapshot of a dataset + retention, only <dataset>@<prefix>-YYYYMMDD-HHMM.

import std/[strutils, times, json, sets]
import ../config, ../runner, ../context, ../retention
import snapnames

proc listSnapshots(r: Runner, job: Job): (bool, seq[Snap]) =
  let o = r.query(@["zfs", "list", "-H", "-p", "-t", "snapshot", "-o", "name,creation", "-d", "1", job.dataset])
  if o.code != 0: return (false, @[])
  var snaps: seq[Snap]
  for line in o.output.splitLines:
    let f = line.split('\t')
    if f.len != 2: continue
    let full = f[0]
    let at = full.find('@')
    if at < 0 or full[0 ..< at] != job.dataset: continue
    let name = full[at + 1 .. ^1]
    if not isSnapName(job.prefix, name): continue
    try: snaps.add Snap(name: name, created: fromUnix(parseBiggestInt(f[1])))
    except ValueError: discard
  (true, snaps)

proc runZfs*(ctx: Ctx): JobResult =
  let job = ctx.job
  let name = snapName(job.prefix, getTime())
  var (listed, snaps) = ctx.r.listSnapshots(job)
  if not listed: return failed("cannot list snapshots of " & job.dataset)
  var res = ok(name)
  var exists = false
  for s in snaps:
    if s.name == name: exists = true
  if exists:
    ctx.r.log "snapshot " & job.dataset & "@" & name & " already exists, skipping"
  else:
    let o = ctx.r.run Cmd(argv: @["zfs", "snapshot", job.dataset & "@" & name], mutating: true, timeout: ctx.remaining)
    res = fromOutcome(o, "snapshot")
    if not res.isSuccess: return res
    res.message = name
    if not ctx.dryRun:
      (listed, snaps) = ctx.r.listSnapshots(job)
      if not listed: return failed("cannot list snapshots of " & job.dataset)
  let keep = keepSet(snaps, job.keep)
  var deleted = 0
  for s in snaps:
    if s.name in keep: continue
    let o = ctx.r.run Cmd(argv: @["zfs", "destroy", job.dataset & "@" & s.name], mutating: true, timeout: ctx.remaining)
    if o.code == 0: inc deleted
    else: res = res.worse(fromOutcome(o, "destroy " & s.name))
  ctx.r.log "retention: " & $snaps.len & " snapshots, kept " & $keep.len & ", deleted " & $deleted
  res.stats = %*{"count": snaps.len - deleted, "latest": name}
  res
