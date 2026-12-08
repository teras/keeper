## The life of one run: lock, detect a previous run that died, log file,
## "running" → engine → result, state + status.json, log retention.

import std/[os, times, monotimes, json]
import std/posix except Time
import config, runner, state, context, sys, push
import engines/[btrfs, zfs, restic, maintain, disk, watch, command, smart, check]

proc dispatch(ctx: Ctx): JobResult =
  case ctx.job.engine
  of ekBtrfs: runBtrfs(ctx)
  of ekZfs: runZfs(ctx)
  of ekRestic: runRestic(ctx)
  of ekMaintain: runMaintain(ctx)
  of ekDisk: runDisk(ctx)
  of ekWatch: runWatch(ctx)
  of ekCommand: runCommand(ctx)
  of ekSmart: runSmart(ctx)
  of ekCheck: runCheck(ctx)

proc execute*(cfg: Config, job: Job, dryRun = false, waitForLock = 0'i64, nested = false): JobResult

proc newCtx(cfg: Config, job: Job, r: Runner, st: JobState, dryRun: bool): Ctx =
  let ctx = Ctx(cfg: cfg, job: job, r: r, st: st,
                deadline: getMonoTime() + initDuration(seconds = job.timeout))
  ctx.runOther = proc (other: Job): JobResult =
    # another job (the snapshot of `from`) under its own lock, log and state; the
    # queue is already ours, taking it (or another) could wait for ourselves
    execute(cfg, other, dryRun, waitForLock = other.timeout + 60, nested = true)
  ctx

proc safeDispatch(ctx: Ctx): JobResult =
  try: dispatch(ctx)
  except CatchableError as e:
    ctx.r.log "! " & e.msg
    failed(e.msg)

proc waitQueue(cfg: Config, job: Job, r: Runner, st: var JobState): (Lock, JobResult) =
  ## The jobs of a queue run one at a time. A job waits rather than giving up:
  ## systemd merges the ticks of a timer whose oneshot is still starting, so a job
  ## held back for hours runs once when the queue is free, not once per tick missed.
  let path = cfg.lockFile("queue-" & job.queue)
  var lock = tryLock(path, true)
  if not lock.isLocked:
    let other = holder(path)
    let who = if other.len > 0: other else: "another job"
    r.log "waiting for the queue " & job.queue & ": " & who & " is running"
    st.state = "running"
    st.runningSince = getTime().isoTime
    st.waitingFor = who
    cfg.saveState(st)
    cfg.composeStatus
    cfg.pushStatus(r)
    let start = getMonoTime()
    while not lock.isLocked:
      if stopWasRequested():
        return (lock, JobResult(result: "interrupted", message: "stopped while waiting for " & who))
      if (getMonoTime() - start).inSeconds >= QueueWait:
        return (lock, failed("waited " & formatDuration(QueueWait) & " for the queue " & job.queue & " (" & who & ")"))
      sleep 1000
      lock = tryLock(path, true)
    r.log "the queue is free after " & $(getMonoTime() - start).inSeconds & "s"
  lock.setHolder(job.name)
  (lock, ok())

proc retryGuess(job: Job, res: JobResult, nested: bool): (string, string) =
  ## The retry systemd will make of this failure, for the status sent now, before this
  ## process exits and systemd holds the job in auto-restart (from then on it is asked).
  ## Only when it surely will: a failure (exit 1), not a stop, and this process is the
  ## service itself (its parent is PID 1; `keeper run` from a shell has sudo's).
  if job.retry > 0 and not nested and res.result notin ["ok", "warning", "busy"] and
      not stopWasRequested() and getppid() == 1:
    result = (job.name, (getTime() + initDuration(seconds = job.retry)).isoTime)

proc execute*(cfg: Config, job: Job, dryRun = false, waitForLock = 0'i64, nested = false): JobResult =
  if dryRun:
    let ctx = newCtx(cfg, job, newRunner(2, dryRun = true), cfg.loadState(job.name), true)
    return safeDispatch(ctx)

  for d in [cfg.stateDir, cfg.stateDir / "state", cfg.stateDir / "locks", cfg.logDir(job.name)]:
    createDir(d)
  let lockPath = cfg.lockFile("job-" & job.name)
  var lock = if waitForLock > 0: waitLock(lockPath, true, waitForLock) else: tryLock(lockPath, true)
  if not lock.isLocked:
    return JobResult(result: "busy", message: job.name & " is already running")
  defer: lock.release

  var st = cfg.loadState(job.name)
  if st.state == "running":
    # we hold the lock, so whoever wrote "running" is gone
    if st.waitingFor.len > 0:
      # it never started: nothing to record
      st.state = st.last.result
      st.runningSince = ""
      st.waitingFor = ""
    else:
      st.record RunRec(start: st.runningSince, finish: getTime().isoTime, result: "interrupted",
                       message: "the previous run ended without recording a result")

  var startTime = getTime()
  var logPath = cfg.logDir(job.name) / startTime.local.format("yyyyMMdd-HHmmss") & ".log"
  if fileExists(logPath): logPath = logPath[0 ..< ^4] & "-" & $getpid() & ".log"
  let logFd = posix.open(logPath.cstring, O_WRONLY or O_CREAT or O_APPEND or O_CLOEXEC, 0o644)
  if logFd < 0: raiseOSError(osLastError(), "cannot open " & logPath)
  defer: discard posix.close(logFd)

  let r = newRunner(logFd)
  r.log "keeper " & KeeperVersion & ": " & job.name & " (" & $job.engine & ") on " & cfg.host
  var queue: Lock
  defer: queue.release
  if job.queue.len > 0 and not nested:
    var waited: JobResult
    (queue, waited) = cfg.waitQueue(job, r, st)
    if not queue.isLocked:
      r.log "result: " & waited.result & " — " & waited.message
      let now = getTime()
      st.record RunRec(start: startTime.isoTime, finish: now.isoTime, result: waited.result,
                       duration: (now - startTime).inMilliseconds.float / 1000, message: waited.message)
      cfg.saveState(st)
      cfg.composeStatus(retryGuess(job, waited, nested))
      cfg.pushStatus(r)
      return waited
    startTime = getTime()   # the run starts now, the wait is not part of it
  st.state = "running"
  st.waitingFor = ""
  st.runningSince = startTime.isoTime
  cfg.saveState(st)
  cfg.composeStatus
  cfg.pushStatus(r)   # "running" is visible remotely: a run that never ends is noticed
  let ctx = newCtx(cfg, job, r, st, false)
  var res = safeDispatch(ctx)
  if stopWasRequested() and res.result in ["ok", "warning", "failed"]:
    res = JobResult(result: "interrupted", message: "stopped" & (if res.message.len > 0: "; " & res.message else: ""),
                    stats: res.stats)
  let endTime = getTime()
  r.log "result: " & res.result & (if res.message.len > 0: " — " & res.message else: "")

  st = ctx.st
  if res.stats != nil: st.stats = res.stats
  st.record RunRec(start: startTime.isoTime, finish: endTime.isoTime, result: res.result,
                   duration: (endTime - startTime).inMilliseconds.float / 1000, message: res.message)
  cfg.saveState(st)
  cfg.composeStatus(retryGuess(job, res, nested))
  cfg.pushStatus(r)
  cfg.pruneLogs(job.name)
  res
