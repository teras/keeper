## command: a consistent copy of something that cannot be read while it runs (a
## database, a mail store), made by a command of the user's, kept like a snapshot.
## keeper gives the command an empty directory as $1; only when it succeeds does
## the directory become a copy (a failed or half-made one is never read). restic
## jobs read the latest copy with `from`, bound over `source`. Deletes only copies
## whose name it would produce itself, and never one that a backup is reading.

import std/[os, times, json, sets, algorithm, strutils]
import ../config, ../runner, ../context, ../retention, ../canary, ../sys
import snapnames, btrfs

proc partialName(name: string): string = "." & name & ".partial"

proc listCopies*(job: Job, foreign: var seq[string]): seq[Snap] =
  ## The time of a copy is the moment it was completed (the directory's mtime, set
  ## by keeper after the rename), never its name.
  if not dirExists(job.dest): return
  for kind, path in walkDir(job.dest):
    let name = path.extractFilename
    if name.startsWith("."): continue
    if kind == pcDir and isSnapName(job.prefix, name):
      result.add Snap(name: name, created: getLastModificationTime(path))
    elif name.startsWith(job.prefix & "-"):
      foreign.add name

proc latestCopy*(job: Job): Snap =
  var foreign: seq[string]
  var copies = listCopies(job, foreign)
  if copies.len == 0: return Snap()
  copies.sort(proc (a, b: Snap): int = cmp(b.created, a.created))
  copies[0]

proc remove(ctx: Ctx, path: string): Outcome =
  ctx.r.run Cmd(argv: @["rm", "-rf", "--one-file-system", "--", path], mutating: true, timeout: ctx.remaining)

proc prune(ctx: Ctx): JobResult =
  let job = ctx.job
  var foreign: seq[string]
  let copies = listCopies(job, foreign)
  for f in foreign: ctx.r.log "not touching " & (job.dest / f) & ": not a copy made by keeper"
  let keep = keepSet(copies, job.keep)
  var deleted, pinned = 0
  var res = ok()
  for c in copies:
    if c.name in keep: continue
    let path = job.dest / c.name
    if ctx.dryRun:
      echo "would delete: ", path
      continue
    var pin = tryLock(job.pinPath(c.name), exclusive = true)
    if not pin.isLocked:
      ctx.r.log "in use, kept for now: " & path
      inc pinned
      continue
    let o = ctx.remove(path)
    if o.code == 0:
      inc deleted
      removeFile(job.pinPath(c.name))
    else:
      res = res.worse(fromOutcome(o, "delete " & c.name))
    pin.release
  ctx.r.log "retention: " & $copies.len & " copies, kept " & $keep.len & ", deleted " & $deleted &
            (if pinned > 0: ", " & $pinned & " in use" else: "")
  res.stats = %*{"count": copies.len - deleted}
  res

proc canaryDirs(ctx: Ctx, copy: string): seq[string] =
  ## Where the first source of every restic job that reads this copy falls inside it.
  for j in ctx.cfg.jobs:
    if j.engine == ekRestic and j.fromJob == ctx.job.name:
      let rel = relativePath(j.source[0], ctx.job.source[0])
      let dir = if rel == ".": copy else: copy / rel
      if dir notin result: result.add dir

proc runCommand*(ctx: Ctx): JobResult =
  let job = ctx.job
  let name = snapName(job.prefix, getTime())
  let target = job.dest / name
  let partial = job.dest / partialName(name)
  var res = ok()
  # a run that died leaves its partial directory behind
  if not ctx.dryRun and dirExists(job.dest):
    for kind, path in walkDir(job.dest):
      let n = path.extractFilename
      if kind == pcDir and n.startsWith("." & job.prefix & "-") and n.endsWith(".partial"):
        ctx.r.log "removing an unfinished copy: " & path
        discard ctx.remove(path)
  if dirExists(target):
    # a repeated local hour (end of DST): one copy less per year
    ctx.r.log "copy " & target & " already exists, skipping"
  elif ctx.dryRun:
    echo "would run: ", job.run, "  with $1 = ", partial
    echo "would rename ", partial, " to ", target
  else:
    createDir(partial)
    setFilePermissions(partial, {fpUserRead, fpUserWrite, fpUserExec})
    let o = ctx.r.run Cmd(argv: @["/bin/sh", "-c", job.run, "keeper", partial],
                          mutating: true, timeout: ctx.remaining)
    res = fromOutcome(o, "command")
    if not res.isSuccess:
      discard ctx.remove(partial)
      return res
    for dir in ctx.canaryDirs(partial):
      try: ctx.r.writeCanary(dir)
      except OSError as e:
        discard ctx.remove(partial)
        return failed("canary: " & e.msg & " (does the command put the data where `source` expects it?)")
    moveDir(partial, target)
    setLastModificationTime(target, getTime())
    ctx.r.log "copy ready: " & target
    res.message = name
  let p = ctx.prune
  result = res.worse(p)
  result.stats = p.stats
  if result.stats != nil: result.stats["latest"] = %name
