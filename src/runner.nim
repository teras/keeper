## Runs external tools the way a backup job must: never waiting for input
## (stdin is /dev/null or a pipe that is already closed), in their own process
## group, with a timeout that kills the whole group, output straight into the
## run's log file (no pipes, no deadlocks), and a clean environment.

import std/[os, posix, monotimes, times, strutils, tempfiles]
import sys

type
  Runner* = ref object
    dryRun*: bool
    logFd*: cint           ## where tool output and our own log lines go
    baseEnv*: seq[(string, string)]

  Cmd* = object
    argv*: seq[string]
    env*: seq[(string, string)]
    user*: string          ## run as this user instead of root
    stdinData*: string     ## fed through a pipe (passwords); otherwise /dev/null
    timeout*: int64        ## seconds, 0 = none
    mutating*: bool        ## skipped (only printed) in dry-run
    capture*: bool         ## stdout goes to `Outcome.output` instead of the log
    tee*: bool             ## stdout goes to the log as it happens, and also to `Outcome.output`
    display*: string       ## what to print instead of argv (hides secrets)
    stderrToo*: bool       ## with capture: stderr goes to `Outcome.output` too

  Outcome* = object
    code*: int             ## exit code, 128+signal when killed by a signal
    timedOut*: bool
    interrupted*: bool     ## keeper itself was asked to stop
    output*: string
    seconds*: float

const KillGrace = 60   # seconds between SIGTERM and SIGKILL

var stopRequested {.volatile.} = false

proc onStop(sig: cint) {.noconv.} =
  stopRequested = true

proc installStopHandler*() =
  ## systemctl stop / shutdown: stop the running tool cleanly and still record
  ## the result, instead of dying with the state left at "running".
  var sa: Sigaction
  sa.sa_handler = onStop
  discard sigemptyset(sa.sa_mask)
  sa.sa_flags = 0
  discard sigaction(SIGTERM, sa, nil)
  discard sigaction(SIGINT, sa, nil)

proc stopWasRequested*(): bool = stopRequested

proc defaultEnv*(): seq[(string, string)] =
  result = @[("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"),
             ("LC_ALL", "C")]
  if existsEnv("TZ"): result.add ("TZ", getEnv("TZ"))

proc newRunner*(logFd: cint, dryRun = false): Runner =
  Runner(logFd: logFd, dryRun: dryRun, baseEnv: defaultEnv())

proc stamp*(): string = now().format("yyyy-MM-dd'T'HH:mm:sszzz")

proc log*(r: Runner, msg: string) =
  let line = stamp() & "  " & msg & "\n"
  discard posix.write(r.logFd, line.cstring, line.len)

proc shown*(c: Cmd): string =
  if c.display.len > 0: return c.display
  for i, a in c.argv:
    if i > 0: result.add ' '
    result.add quoteShell(a)
  if c.user.len > 0: result = "[as " & c.user & "] " & result

proc findTool(name: string, env: seq[(string, string)]): string =
  if '/' in name: return name
  for (k, v) in env:
    if k == "PATH":
      for dir in v.split(':'):
        let p = dir / name
        if fileExists(p) and access(p.cstring, X_OK) == 0: return p
  ""

type
  Child = object
    ## A started command, until it is reaped.
    c: Cmd
    pid: Pid
    capPath: string
    logStart: Off
    start, killedAt: MonoTime
    signalled, killed, done: bool
    outcome: Outcome

proc spawn(r: Runner, c: Cmd): Child =
  result.c = c
  if r.dryRun and c.mutating:
    echo "would run: ", c.shown
    result.done = true
    return
  r.log "$ " & c.shown
  var env = r.baseEnv
  for (k, v) in c.env:
    var replaced = false
    for e in env.mitems:
      if e[0] == k:
        e[1] = v
        replaced = true
    if not replaced: env.add (k, v)
  let exe = findTool(c.argv[0], env)
  if exe.len == 0:
    r.log "! command not found: " & c.argv[0]
    result.outcome = Outcome(code: 127)
    result.done = true
    return
  var user: UserInfo
  if c.user.len > 0: user = lookupUser(c.user)

  # everything the child needs is prepared before fork
  var envStrs: seq[string]
  for (k, v) in env: envStrs.add k & "=" & v
  let cargv = allocCStringArray(c.argv)
  let cenv = allocCStringArray(envStrs)
  defer:
    deallocCStringArray(cargv)
    deallocCStringArray(cenv)

  var stdinFd: cint
  if c.stdinData.len > 60_000:
    # too big for a pipe written before fork (it would block): go through a file
    let (f, path) = createTempFile("keeper-", ".in")
    f.write c.stdinData
    close(f)
    stdinFd = posix.open(path.cstring, O_RDONLY)
    removeFile(path)   # the open descriptor keeps it readable
  elif c.stdinData.len > 0:
    var fds: array[2, cint]
    if pipe(fds) != 0: raiseOSError(osLastError(), "pipe")
    # small secrets fit in the pipe buffer: write everything, close, no deadlock
    if posix.write(fds[1], c.stdinData.cstring, c.stdinData.len) != c.stdinData.len:
      raiseOSError(osLastError(), "write to pipe")
    discard posix.close(fds[1])
    stdinFd = fds[0]
  else:
    stdinFd = posix.open("/dev/null", O_RDONLY)
  var outFd = r.logFd
  if c.capture:
    let (f, path) = createTempFile("keeper-", ".out")
    close(f)
    result.capPath = path
    outFd = posix.open(path.cstring, O_WRONLY or O_TRUNC)
    if user.name.len > 0: discard posix.chown(path.cstring, user.uid, user.gid)
  let errFd = if c.capture and c.stderrToo: outFd else: r.logFd

  # tee: remember where the log ends now; afterwards read back what was added
  result.logStart = if c.tee: lseek(r.logFd, 0, SEEK_END) else: 0

  result.start = getMonoTime()
  let pid = fork()
  if pid < 0: raiseOSError(osLastError(), "fork")
  if pid == 0:
    # child
    discard setpgid(0, 0)
    discard dup2(stdinFd, 0)
    discard dup2(outFd, 1)
    discard dup2(errFd, 2)
    for fd in 3.cint ..< 1024.cint: discard posix.close(fd)
    var dfl: Sigaction
    dfl.sa_handler = SIG_DFL
    discard sigaction(SIGTERM, dfl, nil)
    discard sigaction(SIGINT, dfl, nil)
    if user.name.len > 0 and not becomeUser(user): exitnow(126)
    discard chdir("/")
    discard execve(exe.cstring, cargv, cenv)
    exitnow(127)

  discard setpgid(pid, pid)
  discard posix.close(stdinFd)
  if c.capture: discard posix.close(outFd)
  result.pid = pid

proc reap(r: Runner, ch: var Child, status: cint) =
  ch.done = true
  ch.outcome.seconds = (getMonoTime() - ch.start).inMilliseconds.float / 1000
  ch.outcome.code = if WIFEXITED(status): WEXITSTATUS(status).int
                    elif WIFSIGNALED(status): 128 + WTERMSIG(status).int
                    else: 255
  if ch.c.capture:
    ch.outcome.output = readFile(ch.capPath)
    removeFile(ch.capPath)
  elif ch.c.tee:
    let all = readFile("/proc/self/fd/" & $r.logFd)
    if ch.logStart.int < all.len: ch.outcome.output = all[ch.logStart.int .. ^1]
  r.log "→ exit " & $ch.outcome.code & " (" & formatFloat(ch.outcome.seconds, ffDecimal, 1) & "s)" &
        ": " & ch.c.argv[0].extractFilename

proc waitAll(r: Runner, children: var seq[Child], queued: seq[Cmd] = @[], limit = 1) =
  ## Reaps every child; a timeout or a stop kills its whole process group. The `queued`
  ## commands start as others end, at most `limit` running at a time.
  var next = 0
  while true:
    var running = 0
    for ch in children:
      if not ch.done: inc running
    while next < queued.len and running < limit and not stopRequested:
      children.add r.spawn(queued[next])
      inc next
      if not children[^1].done: inc running
    var pending = next < queued.len and not stopRequested
    for ch in children.mitems:
      if ch.done: continue
      var status: cint
      let w = waitpid(ch.pid, status, WNOHANG)
      if w == ch.pid:
        r.reap(ch, status)
        continue
      if w < 0 and osLastError().int32 != EINTR: raiseOSError(osLastError(), "waitpid")
      pending = true
      let elapsed = (getMonoTime() - ch.start).inSeconds
      if not ch.signalled and (stopRequested or (ch.c.timeout > 0 and elapsed >= ch.c.timeout)):
        if stopRequested:
          ch.outcome.interrupted = true
          r.log "! stop requested, sending SIGTERM to the process group"
        else:
          ch.outcome.timedOut = true
          r.log "! timeout after " & $elapsed & "s, sending SIGTERM to the process group of " &
                ch.c.argv[0].extractFilename
        discard kill(-ch.pid, SIGTERM)
        ch.signalled = true
        ch.killedAt = getMonoTime()
      elif ch.signalled and not ch.killed and (getMonoTime() - ch.killedAt).inSeconds >= KillGrace:
        r.log "! still running " & $KillGrace & "s after SIGTERM, sending SIGKILL"
        discard kill(-ch.pid, SIGKILL)
        ch.killed = true
    if not pending: break
    sleep 100

proc run*(r: Runner, c: Cmd): Outcome =
  var children = @[r.spawn(c)]
  r.waitAll(children)
  children[0].outcome

proc runAll*(r: Runner, cmds: seq[Cmd], limit = 4): seq[Outcome] =
  ## Runs the commands at most `limit` at a time, each with its own timeout, so that a
  ## slow one does not hold the others back; outcomes in the order of `cmds`. Commands
  ## not started because of a stop are reported as interrupted.
  var children: seq[Child]
  r.waitAll(children, cmds, limit)
  for ch in children: result.add ch.outcome
  while result.len < cmds.len: result.add Outcome(code: 255, interrupted: true)

proc cmd*(argv: varargs[string]): Cmd = Cmd(argv: @argv)

proc query*(r: Runner, argv: seq[string], timeout = 120'i64): Outcome =
  ## Read-only command whose stdout we need. Runs even in dry-run.
  r.run Cmd(argv: argv, capture: true, timeout: timeout)
