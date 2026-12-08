## smart: the health of every disk the host sees, as SMART reports it. smartd
## runs the self-tests; keeper reads the result, so that it reaches the watch.
## Disks are known by serial number: the sdX names shift between boots.
##
## A problem: the drive's own verdict failed, an attribute below its threshold,
## pending or offline-uncorrectable sectors, reallocated / uncorrectable sectors
## or NVMe media errors that rose, the last self-test failed, NVMe spare below
## its threshold or a critical warning. A warning: CRC errors that rose (a
## cable), NVMe wear past 90%, a disk that cannot be read. A counter that rose
## is reported for `RiseHold`, then its new value is the baseline: an old
## reallocated sector is not a problem, a new one is.

import std/[json, times, strutils, os]
import ../runner, ../context, ../state

const
  RiseHold* = 7 * 86400'i64

type
  Counter = object
    key, label: string
    severe: bool        ## a rise is a problem, not a warning

  Assessment* = object
    label*: string
    problems*, warnings*: seq[string]
    asleep*: bool

const
  AtaCounters = [(5, Counter(key: "reallocated", label: "reallocated sectors", severe: true)),
                 (187, Counter(key: "uncorrectable", label: "reported uncorrectable", severe: true)),
                 (199, Counter(key: "crc", label: "CRC errors", severe: false))]
  NvmeFailedTests = [5, 6, 7]   # fatal error, unknown segment failed, segments failed

proc diskKey*(d: JsonNode): string =
  let serial = d{"serial_number"}.getStr
  if serial.len > 0: serial else: d{"device"}{"name"}.getStr

proc diskLabel(d: JsonNode): string =
  let dev = d{"device"}{"name"}.getStr.extractFilename
  var id = d{"model_name"}.getStr
  if d{"serial_number"}.getStr.len > 0: id.add " " & d{"serial_number"}.getStr
  if id.len > 0: dev & " (" & id.strip & ")" else: dev

proc day(t: int64): string = fromUnix(t).local.format("yyyy-MM-dd")

proc forget(n: JsonNode, key: string) =
  if n.hasKey(key): n.delete(key)

proc checkRise(a: var Assessment, base: JsonNode, c: Counter, value: int64, now: int64) =
  ## `base` is the disk's state: {"counters": {key: n}, "rises": {key: {from, to, since}}}.
  let counters = base["counters"]
  let rises = base["rises"]
  if not counters.hasKey(c.key) or value < counters[c.key].getBiggestInt:
    counters[c.key] = %value       # first seen, or went down (pending sectors rewritten)
    rises.forget(c.key)
    return
  let was = counters[c.key].getBiggestInt
  if value == was:
    rises.forget(c.key)
    return
  if not rises.hasKey(c.key) or value != rises[c.key]["to"].getBiggestInt:
    rises[c.key] = %*{"from": was, "to": value, "since": now}   # rose again: reported afresh
  let r = rises[c.key]
  if now - r["since"].getBiggestInt >= RiseHold:
    counters[c.key] = %value
    rises.forget(c.key)
    return
  let msg = c.label & " " & $was & " → " & $value & " (since " & day(r["since"].getBiggestInt) & ")"
  if c.severe: a.problems.add msg else: a.warnings.add msg

proc assess*(d: JsonNode, base: JsonNode, now: int64): Assessment =
  ## Pure: `d` is `smartctl -j -a` of one disk, `base` its state (updated in place).
  result.label = diskLabel(d)
  let msgs = block:
    var m: seq[string]
    for x in d{"smartctl"}{"messages"}.getElems: m.add x{"string"}.getStr
    m
  if d{"smart_status"}.isNil:
    if msgs.join(" ").contains("STANDBY"): result.asleep = true
    else: result.warnings.add "cannot read SMART" & (if msgs.len > 0: ": " & msgs[^1] else: "")
    return
  if not base.hasKey("counters"): base["counters"] = newJObject()
  if not base.hasKey("rises"): base["rises"] = newJObject()
  base["label"] = %result.label

  if not d["smart_status"]{"passed"}.getBool(true): result.problems.add "SMART overall health: FAILED"

  # ATA
  for attr in d{"ata_smart_attributes"}{"table"}.getElems:
    let id = attr{"id"}.getInt
    let raw = attr{"raw"}{"value"}.getBiggestInt
    if attr{"when_failed"}.getStr == "now":
      result.problems.add attr{"name"}.getStr & " below threshold"
    if id == 197 and raw > 0: result.problems.add $raw & " pending sectors"
    if id == 198 and raw > 0: result.problems.add $raw & " offline uncorrectable sectors"
    for (cid, c) in AtaCounters:
      if id == cid: result.checkRise(base, c, raw, now)
  let ataTest = d{"ata_smart_self_test_log"}{"standard"}{"table"}
  if ataTest != nil and ataTest.len > 0:
    let st = ataTest[0]{"status"}
    if st.hasKey("passed") and not st["passed"].getBool:
      result.problems.add "last self-test: " & st{"string"}.getStr

  # NVMe
  let n = d{"nvme_smart_health_information_log"}
  if n != nil:
    if n{"critical_warning"}.getInt != 0:
      result.problems.add "critical warning 0x" & toHex(n["critical_warning"].getInt, 2)
    if n.hasKey("available_spare") and n{"available_spare"}.getInt < n{"available_spare_threshold"}.getInt:
      result.problems.add "spare " & $n["available_spare"].getInt & "% below threshold"
    if n{"percentage_used"}.getInt >= 90: result.warnings.add "wear " & $n["percentage_used"].getInt & "%"
    if n.hasKey("media_errors"):
      result.checkRise(base, Counter(key: "media", label: "media errors", severe: true),
                       n["media_errors"].getBiggestInt, now)
  let nvmeTest = d{"nvme_self_test_log"}{"table"}
  if nvmeTest != nil and nvmeTest.len > 0:
    let r = nvmeTest[0]{"self_test_result"}
    if r{"value"}.getInt in NvmeFailedTests:
      result.problems.add "last self-test: " & r{"string"}.getStr

proc runSmart*(ctx: Ctx): JobResult =
  let scan = ctx.r.query(@["smartctl", "-j", "--scan"])
  let devices = try: parseJson(scan.output){"devices"}.getElems
                except CatchableError: @[]
  if devices.len == 0: return failed("smartctl --scan found no disks")
  var known = ctx.st.data{"disks"}
  if known == nil or known.kind != JObject: known = newJObject()
  let now = getTime().toUnix
  var problems, warnings: seq[string]
  var disks = newJArray()
  for dev in devices:
    let name = dev{"name"}.getStr
    # -n standby: a disk that sleeps is not woken up for this. No -d from the scan: it
    # does not open the disks and calls every SATA disk "scsi"; left alone, smartctl
    # finds "sat" itself
    let o = ctx.r.query(@["smartctl", "-j", "-a", "-n", "standby", name])
    let d = try: parseJson(o.output) except CatchableError: nil
    if d == nil or d.kind != JObject:
      warnings.add name.extractFilename & ": cannot read SMART (exit " & $o.code & ")"
      continue
    let key = d.diskKey
    let base = if known.hasKey(key): known[key] else: newJObject()
    let a = assess(d, base, now)
    if base.len > 0: known[key] = base   # a sleeping disk leaves no empty entry
    for p in a.problems: problems.add a.label & ": " & p
    for w in a.warnings: warnings.add a.label & ": " & w
    let health = if a.asleep: "asleep" elif a.problems.len > 0: "failed"
                 elif a.warnings.len > 0: "warning" else: "ok"
    disks.add %*{"device": name, "model": d{"model_name"}.getStr, "serial": d{"serial_number"}.getStr,
                 "hours": d{"power_on_time"}{"hours"}.getInt, "health": health,
                 "problems": a.problems & a.warnings}
  ctx.st.data["disks"] = known
  let res = if problems.len > 0: "failed" elif warnings.len > 0: "warning" else: "ok"
  JobResult(result: res, message: (problems & warnings).join("; "), stats: %*{"disks": disks})
