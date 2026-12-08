## grey (waiting for its first run) / green / yellow / red for a job, from the age of its last success: silence is
## an alarm. A run stopped by a shutdown (interrupted) is not a failure: only its age counts. Used by
## `keeper status`, the watch and the page (and, the same rules, by the widget).

import std/[json, times]
import config, state

proc jobColor*(job: JsonNode, now = getTime()): string =
  let maxAge = initDuration(seconds = parseDuration(job{"max_age"}.getStr("1d")))
  let st = job{"state"}.getStr
  let lastOk = job{"last_ok"}.getStr
  if lastOk.len == 0:
    # never succeeded: grey while it still waits for its first run, red after that
    let created = job{"created"}.getStr
    if st in ["", "running", "interrupted"] and created.len > 0 and now - parseIso(created) <= maxAge: return "grey"
    return "red"
  if now - parseIso(lastOk) > maxAge: return "red"
  if st == "running":
    let since = job{"running_since"}.getStr
    if since.len > 0 and now - parseIso(since) > maxAge: return "yellow"
    let last = job{"last"}{"result"}.getStr
    return if last in ["", "ok", "interrupted"]: "green" elif last == "warning": "yellow" else: "red"
  case st
  of "ok", "interrupted": "green"   # stopped (a shutdown), not failed: its age decides
  of "warning": "yellow"
  else: "red"

type LanProbe* = object
  by*: string       ## the host that looked; empty: nobody did, since the last report
  reachable*: bool
  at*: Time

proc lanProbe*(statuses: seq[(string, JsonNode)], host: string, st: JsonNode, now: Time): LanProbe =
  ## What a host on the same LAN (`[push] probe`) saw of `host` most recently, if it looked
  ## after `host`'s last report and within the last 30 minutes. A silent host that does not
  ## answer there is asleep or off; one that does is stuck.
  let generated = if st.isNil: Time()
                  else: (try: parseIso(st{"generated"}.getStr) except CatchableError: Time())
  for (other, os) in statuses:
    if other == host or os.isNil: continue
    let p = os{"probes"}{host}
    if p.isNil: continue
    var at: Time
    try: at = parseIso(p{"at"}.getStr)
    except CatchableError: continue
    if at <= generated or now - at > initDuration(minutes = 30): continue
    if result.by.len == 0 or at > result.at:
      result = LanProbe(by: other, reachable: p{"reachable"}.getBool, at: at)

proc asleep*(lan: LanProbe): bool = lan.by.len > 0 and not lan.reachable

proc catchingUp*(job: JsonNode, now = getTime()): bool =
  ## Running or waiting for its queue, and not for longer than its max_age: after a
  ## boot the missed jobs run one by one, and one late only because it waits its
  ## turn is not a problem yet.
  if job{"state"}.getStr != "running": return false
  let since = job{"running_since"}.getStr
  if since.len == 0: return false
  try: now - parseIso(since) <= initDuration(seconds = parseDuration(job{"max_age"}.getStr("1d")))
  except CatchableError: false

proc knownColor*(job: JsonNode): string =
  ## What is known of a job, whatever its age: for a host that is asleep, whose jobs
  ## are paused, not late, but whose failures still stand.
  let st = job{"state"}.getStr
  if st in ["", "running"]:
    let last = job{"last"}{"result"}.getStr
    return if last == "": "grey" elif last in ["ok", "interrupted"]: "green" elif last == "warning": "yellow" else: "red"
  case st
  of "ok", "interrupted": "green"
  of "warning": "yellow"
  else: "red"

proc tooOld*(job: JsonNode, now = getTime()): bool =
  ## Red by age alone: no success for longer than max_age, or none at all after its grace period.
  let maxAge = initDuration(seconds = parseDuration(job{"max_age"}.getStr("1d")))
  let lastOk = job{"last_ok"}.getStr
  if lastOk.len > 0: return now - parseIso(lastOk) > maxAge
  let created = job{"created"}.getStr
  created.len == 0 or now - parseIso(created) > maxAge

proc failedRuns*(job: JsonNode): int =
  ## How many runs in a row have failed, the newest last; an interrupted run (a shutdown)
  ## neither counts nor breaks the row.
  var runs = job{"history"}.getElems
  if runs.len == 0 and job{"last"}.kind == JObject: runs = @[job{"last"}]
  for i in countdown(runs.high, 0):
    let r = runs[i]{"result"}.getStr
    if r in ["failed", "timeout"]: inc result
    elif r notin ["interrupted", "busy"]: break

const SoonAfter* = 3600   ## seconds: a failure followed by another try within this is not yet a problem

proc triesAgainSoon*(job: JsonNode): bool =
  ## Running again now, waiting for its retry, or its next run comes soon after the failure.
  if job{"state"}.getStr == "running" or job{"retry"}.getStr.len > 0: return true
  let next = job{"next"}.getStr
  let ended = job{"last"}{"end"}.getStr
  if next.len == 0 or ended.len == 0: return false
  try: parseIso(next) - parseIso(ended) <= initDuration(seconds = SoonAfter)
  except CatchableError: false

proc worstColor*(a, b: string): string =
  const order = ["grey", "green", "yellow", "red"]
  if order.find(b) > order.find(a): b else: a
