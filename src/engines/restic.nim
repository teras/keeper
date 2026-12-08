## restic: backup, plus forget/prune only for repos that have no home to
## maintain them (B2, OneDrive).
##
## With `from`, the backup reads the latest read-only snapshot of a btrfs job (or the latest
## copy of a command job): each of its sources is bound from it over the live path in a
## private mount namespace, so restic sees the same paths as always (parent snapshot and
## forget groups are host+paths), frozen, and everything else stays live.

import std/[os, times, json, strutils, sequtils]
import ../config, ../runner, ../context, ../canary, ../sys, ../excludes, ../retention, ../sysinfo
import resticlib, btrfs, snapnames, command

proc snapshotBinds*(root, snapshot: string, sources: seq[string]): seq[(string, string)] =
  ## (path in the snapshot, live path) for each source: `snapshot` holds what was at `root`.
  for s in sources:
    let rel = if s == root: "" elif root == "/": s[1 .. ^1] else: s[root.len + 1 .. ^1]
    result.add ((if rel.len > 0: snapshot / rel else: snapshot), s)

const LiveSystem* = ["/etc/resolv.conf", "/etc/hosts", "/etc/host.conf", "/etc/nsswitch.conf",
                     "/etc/gai.conf", "/etc/ssl", "/etc/ca-certificates", "/etc/pki"]
  ## What restic itself needs to reach the repo (name resolution, TLS roots). A snapshot's
  ## copy may be stale (the DNS server of the day it was taken), so these stay live even
  ## when a source over them comes from a snapshot; the backup then holds the live ones.

proc liveOverlays*(binds: seq[(string, string)]): seq[string] =
  ## The LiveSystem paths that a snapshot bind would hide.
  for p in LiveSystem:
    if binds.anyIt(p.isUnder(it[1])): result.add p

proc freshSnapshot(ctx: Ctx, snapJob: Job, pin: var Lock): Snap =
  ## The latest snapshot of `snapJob`, pinned; taken here if it is missing or
  ## older than the snapshot job's `every`. Does not depend on which timer fires first.
  for attempt in 0 ..< 3:
    let latest = if snapJob.engine == ekCommand: latestCopy(snapJob) else: ctx.r.latestSnapshot(snapJob)
    let fresh = latest.name.len > 0 and getTime() - latest.created <= initDuration(seconds = snapJob.every)
    if fresh or attempt > 0 and latest.name.len > 0:
      if ctx.dryRun: return latest
      pin = waitLock(snapJob.pinPath(latest.name), exclusive = false, timeout = 60)
      if pin.isLocked and dirExists(snapJob.dest / latest.name): return latest
      pin.release   # deleted between listing and pinning: look again
      continue
    if ctx.dryRun:
      echo "would take a snapshot first (job ", snapJob.name, ")"
      return Snap(name: snapName(snapJob.prefix, getTime()))
    ctx.r.log "latest snapshot of " & snapJob.name & " is " &
              (if latest.name.len > 0: "stale (" & latest.name & ")" else: "missing") & ", taking one"
    let res = ctx.runOther(snapJob)
    if not res.isSuccess and res.result != "busy":
      raise newException(IOError, "snapshot job " & snapJob.name & ": " & res.result & " " & res.message)
  raise newException(IOError, "no usable snapshot of " & snapJob.name)

proc newestFile*(dirs: seq[string]): Time =
  ## The newest modification time of the files under `dirs`, ignoring our canary;
  ## Time() when there are none.
  for d in dirs:
    if fileExists(d):
      result = max(result, getLastModificationTime(d))
      continue
    for f in walkDirRec(d):
      if f.extractFilename != CanaryName: result = max(result, getLastModificationTime(f))

proc sourceAge(job: Job): JobResult =
  ## For sources that something else fills (another system's backups): a backup
  ## of files that stopped coming is a success of no use.
  let newest = newestFile(job.source)
  if newest == Time(): return failed("no files in " & job.source[0])
  let age = getTime() - newest
  if age > initDuration(seconds = job.sourceMaxAge):
    return failed("newest file is " & $age.inHours & "h old (source_max_age " & formatDuration(job.sourceMaxAge) & ")")
  ok()

proc addedTooMuch(ctx: Ctx, added: int64): JobResult =
  ## `warn_added`: a backup that grew the repo this much is yellow, naming the biggest files
  ## that changed since the last good run read its source, so a stray download is seen the
  ## same day. ctime, not mtime: a download keeps the server's mtime.
  let job = ctx.job
  var msg = "added " & formatSize(added) & " (warn_added " & formatSize(job.warnAdded) & ")"
  for i in countdown(ctx.st.history.high, 0):
    let prev = ctx.st.history[i]
    if prev.result notin ["ok", "warning"]: continue
    var since = try: parseResticTime(prev.start) except ValueError: break
    if job.fromJob.len > 0:   # that run read a snapshot up to `every` older than its start
      since = since - initDuration(seconds = ctx.cfg.jobByName(job.fromJob).every)
    let o = ctx.r.query(@["find"] & job.source & @["-xdev"] & ctx.cfg.findPrune(job.excludes) &
                        @["-type", "f", "-size", "+50M", "-newerct", "@" & $since.toUnix, "-printf", "%s %p\n"],
                        timeout = 600)
    let big = biggestFiles(o.output)
    if big.len > 0: msg &= "; biggest changed files: " & big
    break
  JobResult(result: "warning", message: msg)

proc runRestic*(ctx: Ctx): JobResult =
  let job = ctx.job
  var pin = Lock(fd: -1)
  defer: pin.release
  # the description of this machine goes along with its /etc (from a snapshot, the snapshot
  # job wrote it before taking the snapshot: the live one is not what is read)
  if job.fromJob.len == 0 and job.source.anyIt(ctx.cfg.dir.isUnder(it)):
    writeSysinfo(ctx.cfg, ctx.r)
  if job.fromJob.len > 0:
    let snapJob = ctx.cfg.jobByName(job.fromJob)
    let snap = try: ctx.freshSnapshot(snapJob, pin)
               except IOError as e: return failed(e.msg)
    # only this job's sources, each from the snapshot at its own place: the rest stays live
    # (a snapshot of / would otherwise freeze keeper's own state dir under it)
    let binds = snapshotBinds(snapJob.source[0], snapJob.dest / snap.name, job.source)
    if ctx.dryRun:
      for (src, s) in binds: echo "would bind ", src, " read-only on ", s, " (private mount namespace)"
    else:
      privateMountNamespace()
      # handles on the live files before the snapshot hides them
      var live: seq[(string, cint)]
      for p in liveOverlays(binds):
        let fd = openPath(p)
        if fd >= 0: live.add (p, fd)
      defer:
        for (_, fd) in live: closeFd(fd)
      for (src, s) in binds:
        if not dirExists(src) and not fileExists(src):
          return failed(s & " is not in the snapshot " & snap.name & " of " & snapJob.name)
        bindReadOnly(src, s)
        ctx.r.log "reading " & src & " at " & s
      for (p, fd) in live:
        if not dirExists(p) and not fileExists(p): continue   # not in the snapshot: there is nothing to bind it on
        try:
          bindReadOnly("/proc/self/fd/" & $fd, p)
          ctx.r.log "keeping " & p & " live"
        except OSError as e: ctx.r.log "! " & e.msg & ": restic sees the snapshot's " & p
  else:
    try: ctx.r.writeCanary(job.source[0])
    except OSError as e: ctx.r.log "! canary: " & e.msg

  let rclone = ctx.rcloneCheck
  ctx.unlock
  var args = @["backup", "--json", "--host", ctx.cfg.host, "--tag", job.name, "--one-file-system"]
  if job.compression.len > 0: args.add ["--compression", job.compression]
  args = args &
             ctx.cfg.excludeArgs(job.excludes) & job.source
  let o = ctx.restic(args, tee = true)   # progress visible in the log while it runs
  var res: JobResult
  if o.interrupted or o.timedOut: res = fromOutcome(o, "backup")
  elif o.code == 0: res = ok()
  elif o.code == 3: res = JobResult(result: "warning", message: "some files could not be read (see log)")
  else:
    let why = exitError(o.output)
    return failed("backup: exit " & $o.code & (if why.len > 0: ": " & why else: ""))
  let summary = parseJsonLines(o.output, "summary")
  if summary != nil:
    res.stats = %*{"added": summary{"data_added"}.getBiggestInt, "total": summary{"total_bytes_processed"}.getBiggestInt,
                   "files_new": summary{"files_new"}.getInt, "files_changed": summary{"files_changed"}.getInt,
                   "snapshot": summary{"snapshot_id"}.getStr[0 ..< min(8, summary{"snapshot_id"}.getStr.len)]}
  if not res.isSuccess: return res
  if job.warnAdded > 0 and summary != nil and summary{"data_added"}.getBiggestInt > job.warnAdded:
    res = res.worse(ctx.addedTooMuch(summary{"data_added"}.getBiggestInt))
  if job.sourceMaxAge > 0: res = res.worse(job.sourceAge)

  if job.hasKeep: res = res.worse(ctx.forget(ctx.cfg.host, job.name, job.keep))
  if job.prune and res.isSuccess: res = res.worse(ctx.prune)
  res.worse(rclone)
