## check: are the services up? A list of checks, run at the same time, each with its
## own timeout: a systemd unit is active (and did not restart since the last run), a web
## page answers as expected, a port accepts connections or a TLS handshake with a valid
## certificate that does not expire soon, a command of the user's exits 0. Optionally,
## every unit of the system manager left in the `failed` state, and the errors the kernel logged
## lately (each yellow, or red if critical).
##
## With a `[kit]`, also whether the kit is stale (yellow: run `keeper kit`). And what the
## enabled services run that neither a package nor a backup holds (yellow: a rebuild could
## not bring it back), as the sysinfo found it before the last backup of /etc. These two are
## about the host, not the job: only the check jobs that watch the system (failed_units or
## kernel_errors) say them, or every check job if none does.
##
## A failed check makes the job red when the check is critical, yellow otherwise;
## warnings (a restart, a certificate close to expiry, a command's exit 1) are yellow.
## The message names what is wrong, most serious first.

import std/[json, strutils, times, uri, net, algorithm, os]
from std/unicode import validateUtf8, runeLen, runeSubStr
import ../config, ../runner, ../context, ../kit

type
  Verdict* = enum vOk = "ok", vWarn = "warning", vFail = "failed"

  Finding* = object
    name*: string
    critical*: bool
    verdict*: Verdict
    message*: string

proc fnmatch(pattern, s: cstring, flags: cint): cint {.importc, header: "<fnmatch.h>".}

proc globMatch*(pattern, s: string): bool = fnmatch(pattern.cstring, s.cstring, 0) == 0

proc age*(secs: int64): string =
  ## A short, rounded age: 45s, 12m, 5h, 3d.
  if secs < 60: $max(secs, 0) & "s"
  elif secs < 3600: $(secs div 60) & "m"
  elif secs < Day: $(secs div 3600) & "h"
  else: $(secs div Day) & "d"

proc firstLine*(s: string): string =
  for line in s.splitLines:
    if line.strip.len > 0: return line.strip

proc lastLine(s: string): string =
  let lines = s.strip.splitLines
  if lines.len > 0: lines[^1].strip else: ""

# ---------------------------------------------------------------- unit

proc showProps*(output: string): seq[(string, string)] =
  ## `systemctl show` output, one block per unit, as key=value pairs (other lines skipped).
  for line in output.splitLines:
    let i = line.find('=')
    if i > 0 and line[0 ..< i].allCharsInSet(Letters + Digits): result.add (line[0 ..< i], line[i + 1 .. ^1])

proc prop(props: seq[(string, string)], key: string): string =
  for (k, v) in props:
    if k == key: return v

proc unixStamp(v: string): int64 =
  ## `@1790000000` (systemctl --timestamp=unix); 0 when unset.
  if v.len > 1 and v[0] == '@':
    try: return parseBiggestInt(v[1 .. ^1])
    except ValueError: discard
  0

proc judgeUnit*(c: Check, o: Outcome, restarts: JsonNode, now: Time): Finding =
  ## `restarts` holds each unit check's last NRestarts; it is updated here.
  result = Finding(name: c.name, critical: c.critical)
  let props = showProps(o.output)
  if o.timedOut: return Finding(name: c.name, critical: c.critical, verdict: vFail,
                                message: "systemctl did not answer in " & $c.timeout & "s")
  if o.code != 0 or props.len == 0:
    var why = ""
    for line in o.output.splitLines:
      if line.strip.len > 0 and '=' notin line: why = line.strip
    result.verdict = vFail
    result.message = if why.len > 0: why else: "systemctl: exit " & $o.code
    return
  if props.prop("LoadState") == "not-found":
    result.verdict = vFail
    result.message = "no such unit"
    return
  # the count is kept while the unit is down too: once it is back, its restarts show
  let n = try: parseBiggestInt(props.prop("NRestarts")) except ValueError: -1'i64
  let was = restarts{c.name}
  if n >= 0: restarts[c.name] = %n
  let active = props.prop("ActiveState")
  if active notin ["active", "reloading"]:
    result.verdict = vFail
    var what = active
    let sub = props.prop("SubState")
    if sub.len > 0 and sub != active: what.add " (" & sub & ")"
    let res = props.prop("Result")
    if res.len > 0 and res != "success": what.add ", " & res
    let since = unixStamp(props.prop("StateChangeTimestamp"))
    if since > 0: what.add " for " & age(now.toUnix - since)
    result.message = what
    return
  if n >= 0 and was != nil and n > was.getBiggestInt:
    let d = n - was.getBiggestInt
    result.verdict = vWarn
    result.message = "restarted " & (if d == 1: "once" else: $d & " times") & " since the last check"

proc unitCmd(c: Check): Cmd =
  var argv = @["systemctl"]
  if c.user.len > 0: argv.add ["--user", "--machine=" & c.user & "@"]
  argv.add ["show", "--timestamp=unix", "-p", "LoadState,ActiveState,SubState,Result,NRestarts,StateChangeTimestamp",
            "--", c.target]
  Cmd(argv: argv, capture: true, stderrToo: true, timeout: c.timeout)

# ---------------------------------------------------------------- tls (and the certificate of https)

const Marker = "\n@@keeper-http-status@@"

proc hostPort*(target: string): (string, string) =
  let i = target.rfind(':')
  var host = target[0 ..< i]
  if host.startsWith("[") and host.endsWith("]"): host = host[1 ..< ^1]
  (host, target[i + 1 .. ^1])

proc isIp(host: string): bool =
  try:
    discard parseIpAddress(host)
    true
  except ValueError: false

proc tlsCmd(host, port, starttls: string, timeout: int64): Cmd =
  var argv = @["openssl", "s_client", "-connect", (if ':' in host: "[" & host & "]" else: host) & ":" & port,
               "-verify_return_error"]
  if host.isIp: argv.add ["-verify_ip", host]
  else: argv.add ["-servername", host, "-verify_hostname", host]
  if starttls.len > 0: argv.add ["-starttls", starttls]
  Cmd(argv: argv, capture: true, stderrToo: true, timeout: timeout)

proc tlsError*(output: string): string =
  ## Why a handshake failed, from openssl's words.
  for line in output.splitLines:
    let i = line.find("verify error:num=")
    if i >= 0:
      let parts = line[i .. ^1].split(':')
      if parts.len >= 3: return "certificate: " & parts[2 .. ^1].join(":")
  for line in output.splitLines:
    for (needle, text) in [("Name or service not known", "unknown host"),
                           ("Temporary failure in name resolution", "unknown host"),
                           ("Connection refused", "connection refused"),
                           ("No route to host", "no route to host"),
                           ("Network is unreachable", "network unreachable"),
                           ("Connection timed out", "connection timed out"),
                           ("didn't find starttls", "the server offers no STARTTLS")]:
      if needle in line: return text
  "TLS handshake failed"

proc serverCert*(output: string): string =
  ## The first PEM certificate s_client printed: the server's own.
  let a = output.find("-----BEGIN CERTIFICATE-----")
  if a < 0: return ""
  const endMark = "-----END CERTIFICATE-----"
  let b = output.find(endMark, a)
  if b < 0: return ""
  output[a ..< b + endMark.len] & "\n"

proc parseNotAfter*(output: string): Time =
  ## `openssl x509 -noout -enddate`: notAfter=Jan  1 00:00:00 2030 GMT
  let line = firstLine(output)
  if not line.startsWith("notAfter="): raise newException(ValueError, "no notAfter")
  let v = line["notAfter=".len .. ^1].splitWhitespace.join(" ")
  parse(v, "MMM d HH:mm:ss yyyy 'GMT'", utc()).toTime

proc certFinding*(c: Check, notAfter: Time, now: Time): Finding =
  result = Finding(name: c.name, critical: c.critical)
  let left = notAfter.toUnix - now.toUnix
  if left <= 0:
    result.verdict = vFail
    result.message = "certificate expired " & notAfter.utc.format("yyyy-MM-dd")
  elif c.certDays > 0 and left < c.certDays * Day:
    result.verdict = vWarn
    result.message = "certificate expires in " & age(left) & " (" & notAfter.utc.format("yyyy-MM-dd") & ")"

# ---------------------------------------------------------------- http

proc httpCmd(c: Check): Cmd =
  Cmd(argv: @["curl", "-sS", "--max-time", $c.timeout, "-A", "keeper", "-w", Marker & "%{http_code}",
              "--", c.target],
      capture: true, stderrToo: true, timeout: c.timeout + 5)

proc judgeHttp*(c: Check, o: Outcome): Finding =
  result = Finding(name: c.name, critical: c.critical, verdict: vFail)
  if o.timedOut or o.code == 28:
    result.message = "no answer in " & $c.timeout & "s"
    return
  let m = o.output.rfind(Marker)
  if o.code != 0 or m < 0:
    var why = ""
    for line in o.output.splitLines:
      if line.startsWith("curl: ("):
        let i = line.find(") ")
        why = if i > 0: line[i + 2 .. ^1] else: line
    result.message = if why.len > 0: why else: "curl: exit " & $o.code
    return
  let status = try: parseInt(o.output[m + Marker.len .. ^1].strip) except ValueError: 0
  let body = o.output[0 ..< m]
  if (c.status > 0 and status != c.status) or (c.status == 0 and status notin 200 .. 399):
    result.message = "HTTP " & $status & (if c.status > 0: ", expected " & $c.status else: "")
  elif c.contains.len > 0 and c.contains notin body:
    result.message = "\"" & c.contains & "\" not on the page (HTTP " & $status & ")"
  else:
    result.verdict = vOk

# ---------------------------------------------------------------- tcp, command

proc tcpCmd(c: Check): Cmd =
  let (host, port) = hostPort(c.target)
  Cmd(argv: @["bash", "-c", "exec 3<>\"/dev/tcp/$1/$2\"", "keeper", host, port],
      capture: true, stderrToo: true, timeout: c.timeout)

proc judgeTcp*(c: Check, o: Outcome): Finding =
  result = Finding(name: c.name, critical: c.critical)
  if o.timedOut:
    result.verdict = vFail
    result.message = "no answer in " & $c.timeout & "s"
  elif o.code != 0:
    result.verdict = vFail
    let line = lastLine(o.output)
    let i = line.rfind(": ")
    result.message = if i >= 0: line[i + 2 .. ^1].toLowerAscii elif line.len > 0: line else: "cannot connect"

proc commandCmd(c: Check): Cmd =
  Cmd(argv: @["sh", "-c", c.target], user: c.user, capture: true, timeout: c.timeout)

proc judgeCommand*(c: Check, o: Outcome): Finding =
  result = Finding(name: c.name, critical: c.critical)
  let said = firstLine(o.output)
  if o.timedOut:
    result.verdict = vFail
    result.message = "no result in " & $c.timeout & "s"
    return
  result.verdict = case o.code
    of 0: vOk
    of 1: vWarn
    else: vFail
  if result.verdict != vOk:
    result.message = if said.len > 0: said else: "exit " & $o.code

# ---------------------------------------------------------------- failed units

const OwnUnits = ["keeper@*", "keeper-*"]

proc failedUnitNames*(output: string, ignore: seq[string]): seq[string] =
  ## `systemctl list-units --state=failed --plain --no-legend`: the unit is the first word.
  for line in output.splitLines:
    let words = line.splitWhitespace
    if words.len == 0: continue
    let unit = words[0]
    var skip = false
    for g in OwnUnits: skip = skip or globMatch(g, unit)
    for g in ignore: skip = skip or globMatch(g, unit)
    if not skip: result.add unit

proc judgeFailed*(output: string, now: Time, critical = false): seq[Finding] =
  ## `systemctl show -p Id,Result,StateChangeTimestamp` of the failed units.
  var props: seq[(string, string)]
  proc flush(props: var seq[(string, string)], res: var seq[Finding]) =
    if props.len == 0: return
    var msg = "failed"
    let r = props.prop("Result")
    if r.len > 0 and r != "success": msg.add " (" & r & ")"
    let since = unixStamp(props.prop("StateChangeTimestamp"))
    if since > 0: msg.add " for " & age(now.toUnix - since)
    res.add Finding(name: props.prop("Id"), critical: critical, verdict: (if critical: vFail else: vWarn),
                    message: msg)
    props.setLen 0
  for line in output.splitLines:
    if line.strip.len == 0:
      flush(props, result)
      continue
    let i = line.find('=')
    if i > 0: props.add (line[0 ..< i], line[i + 1 .. ^1])
  flush(props, result)

# ---------------------------------------------------------------- kernel errors

const MessageMax = 200   ## characters of the kernel's message kept in the status: it goes to the watch

proc kernelCmd*(since: Time, priority: string, timeout: int64): Cmd =
  ## Every boot, not only this one: the errors that came before a crash matter most. Only the
  ## kernel's own messages: systemd and journald also write to the kernel log (/dev/kmsg), and
  ## the journal files those under the kernel transport too.
  Cmd(argv: @["journalctl", "_TRANSPORT=kernel", "SYSLOG_IDENTIFIER=kernel", "-p", priority,
              "--since=@" & $since.toUnix, "-o", "json", "--output-fields=MESSAGE", "--no-pager", "-q"],
      capture: true, timeout: timeout)

proc journalMessage(n: JsonNode): string =
  ## MESSAGE is a string, or an array of bytes when it is not valid UTF-8.
  let m = n{"MESSAGE"}
  if m == nil: return ""
  case m.kind
  of JString: m.getStr
  of JArray:
    var s = ""
    for b in m: s.add char(b.getInt and 0xff)
    s
  else: ""

proc kernelSince*(mem: JsonNode, within: int64, now: Time): Time =
  ## Where to start reading: `within` back, and further when needed — to the previous run, if
  ## the host was off or keeper did not run in between (a minute of overlap), and to the error
  ## still being reported.
  var since = now.toUnix - within
  let checked = mem{"checked"}.getBiggestInt(0)
  if checked > 0: since = min(since, checked - 60)
  let newest = mem{"newest"}.getBiggestInt(0)
  if newest > 0 and now.toUnix - mem{"seen"}.getBiggestInt(0) < within: since = min(since, newest)
  fromUnix(since)

proc judgeKernel*(output: string, ignore: seq[string], within: int64, now: Time, mem: JsonNode,
                  critical = false, priority = "err"): Finding =
  ## `journalctl -o json` of the kernel's errors: the newest one not ignored, and how many. An
  ## error is reported for `within` from when it was first seen here, not from when it happened:
  ## one logged just before a crash, or while keeper did not run, still gets its time. `mem` keeps
  ## the newest error seen and when (updated here).
  result = Finding(name: "kernel", critical: critical)
  let t = now.toUnix
  var count = 0
  var latest = ""
  var latestAt = 0'i64
  for line in output.splitLines:
    if line.strip.len == 0: continue
    let n = try: parseJson(line) except JsonParsingError: continue
    let msg = journalMessage(n).strip
    if msg.len == 0: continue
    var skip = false
    for p in ignore: skip = skip or p in msg
    if skip: continue
    inc count
    let at = try: parseBiggestInt(n{"__REALTIME_TIMESTAMP"}.getStr) div 1_000_000 except ValueError: t
    if at >= latestAt:
      latestAt = at
      latest = msg
  mem["checked"] = %t
  if count == 0: return
  if latestAt > mem{"newest"}.getBiggestInt(0):
    mem["newest"] = %latestAt
    mem["seen"] = %t
  let stillShown = latestAt == mem{"newest"}.getBiggestInt(0) and t - mem{"seen"}.getBiggestInt(0) < within
  if not stillShown and latestAt < t - within: return
  result.verdict = if critical: vFail else: vWarn
  # it goes into the status JSON: valid UTF-8 only, and not cut in the middle of a character
  if validateUtf8(latest) >= 0:
    for c in latest.mitems:
      if c.ord >= 0x80: c = '?'
  if latest.runeLen > MessageMax: latest = latest.runeSubStr(0, MessageMax) & "…"
  # "errors" when only errors are read (priority err or more serious), "messages" otherwise
  let noun = if priority in ["emerg", "alert", "crit", "err"]: "error" else: "message"
  result.message = $count & " " & noun & (if count == 1: "" else: "s") & ", the last at " &
                   clock(fromUnix(latestAt), now) & ": " & latest

# ---------------------------------------------------------------- the job

proc watchesHost*(cfg: Config, job: Job): bool =
  ## Does this check job say what is about the host (the kit, the rebuild)? The ones that watch
  ## the system do; if none does, every check job, so that it is never left unsaid.
  proc system(j: Job): bool = j.engine == ekCheck and (j.failedUnits or j.kernelErrors)
  if job.system: return true
  for j in cfg.jobs:
    if j.system: return false
  true

proc summarize*(findings: seq[Finding], checked: int): JobResult =
  ## Worst first: critical failures, other failures, warnings.
  proc rank(f: Finding): int =
    if f.verdict == vFail and f.critical: 0
    elif f.verdict == vFail: 1
    else: 2
  var bad: seq[Finding]
  for f in findings:
    if f.verdict != vOk: bad.add f
  bad.sort(proc (a, b: Finding): int = cmp(rank(a), rank(b)), SortOrder.Ascending)
  var stats = newJArray()
  for f in findings:
    var n = %*{"name": f.name, "result": $f.verdict}
    if f.critical: n["critical"] = %true
    if f.message.len > 0: n["message"] = %f.message
    stats.add n
  if bad.len == 0:
    return ok($checked & (if checked == 1: " check ok" else: " checks ok"), %*{"checks": stats})
  var msgs: seq[string]
  for f in bad: msgs.add f.name & ": " & f.message
  let res = if rank(bad[0]) == 0: "failed" else: "warning"
  JobResult(result: res, message: msgs.join("; "), stats: %*{"checks": stats})

proc runCheck*(ctx: Ctx): JobResult =
  let job = ctx.job
  let now = getTime()
  # phase 1: every check, and the list of failed units, at the same time
  var cmds: seq[Cmd]
  var slots: seq[(int, string)]   # (check index or -1, what the command is for)
  for i, c in job.checks:
    case c.kind
    of ckUnit:
      cmds.add unitCmd(c); slots.add (i, "unit")
    of ckHttp:
      cmds.add httpCmd(c); slots.add (i, "http")
      if c.certDays > 0:
        let u = parseUri(c.target)
        cmds.add tlsCmd(u.hostname, (if u.port.len > 0: u.port else: "443"), "", c.timeout)
        slots.add (i, "cert")
    of ckTcp:
      cmds.add tcpCmd(c); slots.add (i, "tcp")
    of ckTls:
      let (host, port) = hostPort(c.target)
      cmds.add tlsCmd(host, port, c.starttls, c.timeout); slots.add (i, "tls")
    of ckCommand:
      cmds.add commandCmd(c); slots.add (i, "command")
  if job.failedUnits:
    cmds.add Cmd(argv: @["systemctl", "list-units", "--state=failed", "--plain", "--no-legend", "--all"],
                 capture: true, timeout: 30)
    slots.add (-1, "failed")
  var kernelMem = ctx.st.data{"kernel"}
  if kernelMem == nil or kernelMem.kind != JObject: kernelMem = newJObject()
  if job.kernelErrors:
    cmds.add kernelCmd(kernelSince(kernelMem, job.kernelWithin, now), job.kernelPriority, job.kernelTimeout)
    slots.add (-1, "kernel")
  let outs = ctx.r.runAll(cmds)

  var restarts = ctx.st.data{"restarts"}
  if restarts == nil or restarts.kind != JObject: restarts = newJObject()
  var current = newJObject()
  var findings = newSeq[Finding](job.checks.len)
  for i, c in job.checks: findings[i] = Finding(name: c.name, critical: c.critical)
  var certs: seq[(int, string)]   # (check index, PEM) for phase 2
  var failedList = ""
  for k, (i, what) in slots:
    let o = outs[k]
    case what
    of "unit":
      findings[i] = judgeUnit(job.checks[i], o, restarts, now)
      if restarts.hasKey(job.checks[i].name): current[job.checks[i].name] = restarts[job.checks[i].name]
    of "http": findings[i] = judgeHttp(job.checks[i], o)
    of "tcp": findings[i] = judgeTcp(job.checks[i], o)
    of "command": findings[i] = judgeCommand(job.checks[i], o)
    of "tls":
      let c = job.checks[i]
      if o.timedOut:
        findings[i] = Finding(name: c.name, critical: c.critical, verdict: vFail,
                              message: "no answer in " & $c.timeout & "s")
      elif o.code != 0:
        findings[i] = Finding(name: c.name, critical: c.critical, verdict: vFail, message: tlsError(o.output))
      else:
        certs.add (i, serverCert(o.output))
    of "cert":
      # only the expiry: whether the page answers, certificate included, is curl's to say
      if o.code == 0: certs.add (i, serverCert(o.output))
    of "failed":
      if o.code == 0: failedList = o.output
      else: findings.add Finding(name: "failed units", verdict: vWarn, message: "systemctl list-units: exit " & $o.code)
    of "kernel":
      if o.code == 0 and not o.timedOut:
        findings.add judgeKernel(o.output, job.kernelIgnore, job.kernelWithin, now, kernelMem, job.kernelCritical,
                                 job.kernelPriority)
        ctx.st.data["kernel"] = kernelMem
      else:
        findings.add Finding(name: "kernel", verdict: vWarn,
                             message: (if o.timedOut: "journalctl did not answer in " & $job.kernelTimeout & "s"
                                       else: "journalctl: exit " & $o.code))
  ctx.st.data["restarts"] = current

  # phase 2: the dates of the certificates, and why the failed units failed
  var cmds2: seq[Cmd]
  for (i, pem) in certs:
    cmds2.add Cmd(argv: @["openssl", "x509", "-noout", "-enddate"], stdinData: pem, capture: true, timeout: 10)
  let failedNames = if job.failedUnits: failedUnitNames(failedList, job.failedIgnore) else: @[]
  if failedNames.len > 0:
    cmds2.add Cmd(argv: @["systemctl", "show", "--timestamp=unix", "-p", "Id,Result,StateChangeTimestamp", "--"] &
                        failedNames, capture: true, timeout: 30)
  let outs2 = ctx.r.runAll(cmds2)
  for k, (i, pem) in certs:
    let c = job.checks[i]
    if findings[i].verdict == vFail: continue   # a failure already says more
    let f = try: certFinding(c, parseNotAfter(outs2[k].output), now)
            except ValueError, TimeParseError:
              Finding(name: c.name, critical: c.critical, verdict: vWarn, message: "cannot read the certificate's date")
    if f.verdict > findings[i].verdict: findings[i] = f
  if failedNames.len > 0:
    let o = outs2[^1]
    let judged = if o.code == 0: judgeFailed(o.output, now, job.failedCritical) else: @[]
    if judged.len > 0: findings.add judged
    else:
      for u in failedNames:
        findings.add Finding(name: u, critical: job.failedCritical,
                             verdict: (if job.failedCritical: vFail else: vWarn), message: "failed")
  # the kit: does it still hold the files as they are now?
  let forHost = ctx.cfg.watchesHost(job)
  if forHost and ctx.cfg.hasKit:
    let (stale, why) = staleness(ctx.cfg)
    findings.add Finding(name: "kit", verdict: (if stale: vWarn else: vOk), message: why)
  # what a rebuild could not bring back: the services' files that no package and no backup hold
  # (the sysinfo finds them before each backup of /etc)
  var paths: seq[string]
  let sysinfo = if not forHost: ""
                else: (try: readFile(ctx.cfg.dir / "sysinfo/uncovered") except IOError: "")
  for line in sysinfo.strip.splitLines:
    let p = line.split(' ', 1)[^1]
    var ignored = false
    for i in ctx.cfg.rebuildIgnore:
      if p.isUnder(i): ignored = true
    if p.len > 0 and not ignored and p notin paths: paths.add p
  let uncovered = paths.join(" ")
  if paths.len > 0:
    findings.add Finding(name: "rebuild", verdict: vWarn,
                         message: "not in a package or a backup: " & paths[0 ..< min(5, paths.len)].join(", ") &
                                  (if paths.len > 5: " (+" & $(paths.len - 5) & ")" else: ""))
  summarize(findings, job.checks.len + (if job.failedUnits: 1 else: 0) + (if job.kernelErrors: 1 else: 0) +
                      (if forHost and ctx.cfg.hasKit: 1 else: 0) + (if uncovered.len > 0: 1 else: 0))
