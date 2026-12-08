## What an engine gets to work with.

import std/[json, monotimes, times, strutils]
import config, runner, state

type
  JobResult* = object
    result*: string        ## ok, warning, failed, timeout, interrupted, busy
    message*: string
    stats*: JsonNode       ## nil = keep the previous stats

  Ctx* = ref object
    cfg*: Config
    job*: Job
    r*: Runner
    st*: JobState
    deadline*: MonoTime
    runOther*: proc (job: Job): JobResult   ## run another job through the full lifecycle

proc dryRun*(ctx: Ctx): bool = ctx.r.dryRun

proc remaining*(ctx: Ctx): int64 =
  ## Seconds left of the job's timeout; the timeout covers the whole job.
  max(1'i64, (ctx.deadline - getMonoTime()).inSeconds)

proc ok*(msg = "", stats: JsonNode = nil): JobResult = JobResult(result: "ok", message: msg, stats: stats)
proc failed*(msg: string, stats: JsonNode = nil): JobResult = JobResult(result: "failed", message: msg, stats: stats)

proc fromOutcome*(o: Outcome, what: string): JobResult =
  ## Result of a command that must exit 0.
  if o.interrupted: JobResult(result: "interrupted", message: what & ": stopped")
  elif o.timedOut: JobResult(result: "timeout", message: what & ": timed out")
  elif o.code != 0: failed(what & ": exit " & $o.code)
  else: ok()

proc isSuccess*(r: JobResult): bool = r.result in ["ok", "warning"]

proc worse*(a, b: JobResult): JobResult =
  ## Combine step results: the worst one wins, messages accumulate.
  const order = ["ok", "warning", "failed", "timeout", "interrupted"]
  result = if order.find(b.result) > order.find(a.result): b else: a
  var msgs: seq[string]
  for m in [a.message, b.message]:
    if m.len > 0: msgs.add m
  result.message = msgs.join("; ")
  result.stats = if b.stats != nil: b.stats else: a.stats
