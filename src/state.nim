## Job state. Every job writes only its own state/<job>.json (atomically), so two
## jobs finishing together never lose each other's update. status.json is then
## composed from all of them under a lock; the widget and the push read that.

import std/[os, json, times, monotimes, strutils, algorithm, osproc, streams, tables]
import config, sys

const
  HistoryLen = 50
  Version {.strdefine: "VERSION".} = "dev"
  Build {.strdefine: "BUILD".} = ""
  KeeperVersion* = Version & (if Build.len > 0: "+" & Build else: "")

type
  RunRec* = object
    start*, finish*: string
    result*: string        ## ok, warning, failed, timeout, interrupted
    duration*: float
    message*: string

  JobState* = object
    name*: string
    created*: string       ## when this job first appeared (grace until its first run)
    state*: string         ## the above, "running", or "" (never ran)
    runningSince*: string
    waitingFor*: string    ## while "running": the job that holds its queue
    last*: RunRec
    lastOk*: string
    stats*: JsonNode
    history*: seq[RunRec]
    data*: JsonNode        ## engine-private (check cursor, restore test time, disk samples)

proc isoTime*(t: Time): string = t.local.format("yyyy-MM-dd'T'HH:mm:sszzz")
proc parseIso*(s: string): Time = parse(s, "yyyy-MM-dd'T'HH:mm:sszzz").toTime

proc stateFile*(cfg: Config, job: string): string = cfg.stateDir / "state" / job & ".json"
proc statusFile*(cfg: Config): string = cfg.stateDir / "status.json"
proc lockFile*(cfg: Config, name: string): string = cfg.stateDir / "locks" / name & ".lock"
proc logDir*(cfg: Config, job: string): string = cfg.stateDir / "logs" / job

proc toJson(r: RunRec): JsonNode =
  result = %*{"start": r.start, "end": r.finish, "result": r.result, "duration": r.duration}
  if r.message.len > 0: result["message"] = %r.message

proc toRunRec(n: JsonNode): RunRec =
  RunRec(start: n{"start"}.getStr, finish: n{"end"}.getStr, result: n{"result"}.getStr,
         duration: n{"duration"}.getFloat, message: n{"message"}.getStr)

proc toJson*(s: JobState): JsonNode =
  result = %*{"name": s.name, "created": s.created, "state": s.state}
  result["running_since"] = if s.runningSince.len > 0: %s.runningSince else: newJNull()
  if s.waitingFor.len > 0: result["waiting_for"] = %s.waitingFor
  result["last"] = if s.last.result.len > 0: s.last.toJson else: newJNull()
  result["last_ok"] = if s.lastOk.len > 0: %s.lastOk else: newJNull()
  result["stats"] = if s.stats.isNil: newJObject() else: s.stats
  var h = newJArray()
  for r in s.history: h.add r.toJson
  result["history"] = h
  result["data"] = if s.data.isNil: newJObject() else: s.data

proc loadState*(cfg: Config, job: string): JobState =
  result = JobState(name: job, stats: newJObject(), data: newJObject())
  let f = cfg.stateFile(job)
  if not fileExists(f): return
  let n = try: parseFile(f)
          except CatchableError: return   # a broken file must not stop the backup
  result.created = n{"created"}.getStr
  result.state = n{"state"}.getStr
  result.runningSince = n{"running_since"}.getStr
  result.waitingFor = n{"waiting_for"}.getStr
  if n{"last"} != nil and n["last"].kind == JObject: result.last = n["last"].toRunRec
  result.lastOk = n{"last_ok"}.getStr
  if n{"stats"} != nil and n["stats"].kind == JObject: result.stats = n["stats"]
  if n{"data"} != nil and n["data"].kind == JObject: result.data = n["data"]
  for r in n{"history"}.getElems: result.history.add r.toRunRec

proc saveState*(cfg: Config, s: JobState) =
  createDir(cfg.stateDir / "state")
  writeFileAtomic(cfg.stateFile(s.name), pretty(s.toJson))

proc record*(s: var JobState, r: RunRec) =
  ## Closes a run: last, history, last_ok (warning counts as success for age).
  s.last = r
  s.state = r.result
  s.runningSince = ""
  s.waitingFor = ""
  if r.result in ["ok", "warning"]: s.lastOk = r.finish
  s.history.add r
  if s.history.len > HistoryLen: s.history = s.history[^HistoryLen .. ^1]

proc nextRuns*(): Table[string, string] =
  ## When systemd will start each job next: its timers know the schedule, the catch-up
  ## after a boot and the random delay. Empty where there is no systemd to ask.
  try:
    let p = startProcess("systemctl", args = ["list-timers", "--all", "-o", "json", "--no-pager"],
                         options = {poUsePath})
    defer: p.close
    let output = p.outputStream.readAll
    if p.waitForExit(5000) != 0: return
    for t in parseJson(output).getElems:
      let unit = t{"unit"}.getStr
      let next = t{"next"}.getBiggestInt
      if unit.startsWith("keeper@") and unit.endsWith(".timer") and next > 0:
        result[unit["keeper@".len ..< ^".timer".len]] = fromUnix(next div 1_000_000).isoTime
  except CatchableError, OSError: discard

proc pendingRetries*(cfg: Config): Table[string, string] =
  ## When systemd will retry each job that failed: its service waits in auto-restart for
  ## `retry`, on the monotonic clock (it stops while the host sleeps, as systemd's does).
  ## A job that is not waiting there, after a reboot, a stop or a run by hand, has none.
  var units: seq[string]
  for job in cfg.jobs:
    if job.retry > 0: units.add "keeper@" & job.name & ".service"
  if units.len == 0: return
  try:
    let p = startProcess("systemctl", args = @["show", "-p", "Id,SubState,StateChangeTimestampMonotonic"] & units,
                         options = {poUsePath})
    defer: p.close
    let output = p.outputStream.readAll
    if p.waitForExit(5000) != 0: return
    let now = getMonoTime().ticks div 1000   # µs, like systemd's
    for unit in output.split("\n\n"):
      var f: Table[string, string]
      for line in unit.splitLines:
        let i = line.find('=')
        if i > 0: f[line[0 ..< i]] = line[i + 1 .. ^1]
      let id = f.getOrDefault("Id")
      if not (id.startsWith("keeper@") and id.endsWith(".service") and
              f.getOrDefault("SubState").startsWith("auto-restart")): continue
      let job = cfg.jobByName(id["keeper@".len ..< ^".service".len])
      if job == nil: continue
      let left = parseBiggestInt(f["StateChangeTimestampMonotonic"]) + job.retry * 1_000_000 - now
      result[job.name] = (getTime() + initDuration(microseconds = max(left, 0))).isoTime
  except CatchableError, OSError: discard

proc reachable(address: string): bool =
  ## One echo reply within 2 s (a request every 0.2 s until then).
  try:
    let p = startProcess("ping", args = ["-n", "-q", "-c", "1", "-i", "0.2", "-w", "2", address],
                         options = {poUsePath, poStdErrToStdOut})
    defer: p.close
    discard p.outputStream.readAll
    p.waitForExit(10_000) == 0
  except CatchableError, OSError: false

proc composeStatus*(cfg: Config, retryGuess = ("", "")) =
  ## status.json = config facts (every, max_age) + each job's state. `retryGuess` (job, time):
  ## the retry of a job that has just failed, before systemd holds it in auto-restart.
  var lock = waitLock(cfg.lockFile("status"), true, 60)
  defer: lock.release
  var jobs = newJArray()
  var disks = newJArray()
  var smart = newJArray()
  let next = nextRuns()
  let retries = cfg.pendingRetries
  for job in cfg.jobs:
    var s = cfg.loadState(job.name)
    if s.created.len == 0:
      # first time this job is seen: start its grace period now
      s.created = getTime().isoTime
      try: cfg.saveState(s)
      except OSError: discard
    var n = s.toJson
    n.delete("data")
    n["engine"] = %($job.engine)
    n["every"] = %job.everyStr
    n["max_age"] = %formatDuration(job.maxAge)
    if job.needs.len > 0: n["needs"] = %job.needs
    if job.name in next: n["next"] = %next[job.name]
    if job.name in retries: n["retry"] = %retries[job.name]
    elif job.name == retryGuess[0]: n["retry"] = %retryGuess[1]
    jobs.add n
    if job.engine == ekDisk and s.stats.len > 0:
      var d = s.stats.copy
      d["job"] = %job.name
      disks.add d
    if job.engine == ekSmart and s.stats.len > 0:
      for d in s.stats{"disks"}.getElems:
        var e = d.copy
        e["job"] = %job.name
        smart.add e
  # watched: this host pushes to a watch, or is one; the widget shows the watch's heartbeat only then
  let status = %*{"host": cfg.host, "generated": getTime().isoTime, "keeper": KeeperVersion,
                  "watched": cfg.pushTarget.len > 0 or cfg.hasWatch, "jobs": jobs, "disks": disks,
                  "smart": smart}
  if cfg.probes.len > 0:
    # whether the LAN hosts answer: a silent host that does not is asleep or off
    var probes = newJObject()
    for (host, address) in cfg.probes:
      probes[host] = %*{"reachable": reachable(address), "at": getTime().isoTime}
    status["probes"] = probes
  writeFileAtomic(cfg.statusFile, pretty(status))

proc pruneLogs*(cfg: Config, job: string, keepDays = 30, keepMin = 20) =
  ## Deletes logs older than keepDays, but always keeps the newest keepMin.
  let dir = cfg.logDir(job)
  if not dirExists(dir): return
  var logs: seq[string]
  for kind, path in walkDir(dir):
    if kind == pcFile and path.endsWith(".log"): logs.add path
  if logs.len <= keepMin: return
  logs.sort()   # names are timestamps
  let limit = getTime() - initDuration(days = keepDays)
  for path in logs[0 ..< logs.len - keepMin]:
    if getLastModificationTime(path) < limit: removeFile(path)
