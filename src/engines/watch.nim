## watch: reads the status every host pushed, decides what is wrong, and tells
## a human — only when something changes (new problem / resolved), plus a short
## daily report whose absence is itself a signal. Writes the static page and a
## heartbeat that the hosts fetch back.
##
## A host that is silent is one problem ("laptop is silent"), not one per job:
## a laptop is not always on: one that a host on its LAN cannot reach either is asleep
## or off, not a problem. A problem must persist for `confirm` consecutive
## checks before it is reported, so the minutes after a boot stay quiet.
##
## A job may name hosts it `needs` (a repository on another host): while one of them is down,
## and until the job has tried again after it came back, its failures and its age are that
## host's, which is reported once (or, asleep, not at all), not the job's. A failure that another
## try follows soon is reported only when that try fails too. A job running again keeps what its
## last run said, so a retry does not "resolve" a problem that is still there.
##
## Two watches can watch each other, each pushing its status to the other: then each
## judges the other's watch job like any job, and `alive_only` hosts are judged only on
## whether they, and their watch, are alive. Without mail, Pushover is the only channel.

import std/[os, json, times, strutils, sequtils, algorithm, tables, sets, base64, math]
import ../config, ../runner, ../context, ../state, ../health, ../sys, ../page

const
  TrendWarnDays = 30.0     # warn when a disk is predicted full within this many days
  EventsKept = 100

type Problem* = object
  key*, host*, severity*, text*: string   ## severity: "warn" or "crit"

proc hostName(st: JsonNode, fallback: string): string =
  let h = st{"host"}.getStr
  if h.len > 0: h else: fallback

proc hostsDown*(statuses: seq[(string, JsonNode)], w: WatchConfig, self: string, now: Time): HashSet[string] =
  ## The hosts that are not there right now: unreadable, asleep or off, or silent for longer than
  ## their max_silence, and the configured ones that never reported. The watching host is there.
  var seen = initHashSet[string]()
  for (host, st) in statuses:
    seen.incl host
    if host == self: continue
    if st.isNil: result.incl host; continue
    let generated = try: parseIso(st{"generated"}.getStr)
                    except CatchableError: Time()
    if lanProbe(statuses, host, st, now).asleep or
       now - generated > initDuration(seconds = w.silence.getOrDefault(host, w.defaultSilence)):
      result.incl host
  for host in w.silence.keys:
    if host notin seen and host != self: result.incl host

proc evaluate*(statuses: seq[(string, JsonNode)], w: WatchConfig, self: string, now: Time,
               upSince = initTable[string, Time]()): seq[Problem] =
  ## Pure: statuses are (host, status.json); `self` is the watching host. `upSince`: when each
  ## host that was down was first seen back (the watch keeps it).
  var seen = initHashSet[string]()
  var known = toHashSet([self])
  for (host, _) in statuses: known.incl host
  for host in w.silence.keys: known.incl host
  let down = hostsDown(statuses, w, self, now)
  for (host, st) in statuses:
    seen.incl host
    if st.isNil:
      result.add Problem(key: host & "/unreadable", host: host, severity: "crit",
                         text: host & ": status file is unreadable")
      continue
    let generated = try: parseIso(st{"generated"}.getStr)
                    except CatchableError: Time()
    let silence = w.silence.getOrDefault(host, w.defaultSilence)
    let lan = lanProbe(statuses, host, st, now)
    # asleep or off, not stuck: its jobs are not late, only paused, but its failures stand
    let asleep = host != self and lan.asleep
    if not asleep and host != self and now - generated > initDuration(seconds = silence):
      result.add Problem(key: host & "/silent", host: host, severity: "crit",
                         text: host & " is silent: last report " &
                               (if generated == Time(): "never" else: generated.clock(now)) &
                               (if lan.by.len > 0: ", yet it answers on the LAN (" & lan.by & ")" else: ""))
      continue   # its jobs are not judged on stale data
    let aliveOnly = host in w.aliveOnly
    for j in st{"jobs"}.getElems:
      # a watch does not judge its own watch job (it is running it); another host's, it does
      let isWatch = j{"engine"}.getStr == "watch"
      if isWatch and host == self: continue
      if aliveOnly and not isWatch: continue
      let name = j{"name"}.getStr
      # a host it needs is not there, or came back after its last try: only that host is the
      # problem (and an asleep host is none at all)
      var waits = false
      let ended = try: parseIso(j{"last"}{"end"}.getStr) except CatchableError: Time()
      for n in j{"needs"}.getElems:
        let need = n.getStr
        if need notin known:
          result.add Problem(key: host & "/" & name & "/needs", host: host, severity: "crit",
                             text: host & "/" & name & ": needs '" & need & "', a host this watch does not know")
        elif need in down or (need in upSince and ended < upSince[need]):
          waits = true
      # asleep: paused; running again (a retry, or after a boot): not late until its max_age.
      # Either way, what its last run said still stands.
      let held = asleep or j.catchingUp(now)
      let c = if held: knownColor(j) else: jobColor(j, now)
      if c in ["green", "grey"] or waits: continue
      # one failure that another try follows soon is not a problem yet: a timeout, a cloud's
      # hiccup; the second failure in a row, or its age, is
      if c == "red" and not (not held and j.tooOld(now)) and j.failedRuns <= 1 and j.triesAgainSoon: continue
      let lastOk = j{"last_ok"}.getStr
      let state = j{"state"}.getStr
      var text = host & "/" & name & ": " &
                 (if state == "running": j{"last"}{"result"}.getStr & ", running again"
                  elif state.len > 0: state else: "never ran")
      text.add ", last ok " & (if lastOk.len > 0: parseIso(lastOk).clock(now) else: "never")
      text.add " (max " & j{"max_age"}.getStr & ")"
      let msg = j{"last"}{"message"}.getStr
      if msg.len > 0: text.add " — " & msg
      result.add Problem(key: host & "/" & name, host: host,
                         severity: (if c == "red": "crit" else: "warn"), text: text)
    if aliveOnly: continue
    for d in st{"disks"}.getElems:
      let trend = d{"trend_per_day"}.getFloat
      let used = d{"used"}.getFloat
      if trend > 0:
        let days = (1.0 - used) / trend
        if days < TrendWarnDays:
          result.add Problem(key: host & "/" & d{"job"}.getStr & "/trend", host: host, severity: "warn",
                             text: host & ":" & d{"path"}.getStr & " grows " & formatFloat(trend * 100, ffDecimal, 2) &
                                   "%/day, full in ~" & $int(round(days)) & " days")
  for host in w.silence.keys:
    if host notin seen and host != self:
      result.add Problem(key: host & "/silent", host: host, severity: "crit", text: host & " has never reported")

proc trackHosts*(hosts: JsonNode, down: HashSet[string], known: seq[string], now: Time): Table[string, Time] =
  ## Updates `hosts` ({host: {"down": bool, "up_since": time}}) with this check and returns
  ## when each host that had been down was first seen back.
  for host in known:
    var h = hosts{host}
    if host in down:
      hosts[host] = %*{"down": true}
    elif not h.isNil and h{"down"}.getBool:
      hosts[host] = %*{"down": false, "up_since": now.isoTime}
  for host, h in hosts:
    let t = h{"up_since"}.getStr
    if t.len > 0:
      try: result[host] = parseIso(t)
      except CatchableError: discard

proc loadStatuses(ctx: Ctx): seq[(string, JsonNode)] =
  result.add (ctx.cfg.host, (try: parseFile(ctx.cfg.statusFile) except CatchableError: nil))
  let inbox = ctx.cfg.watch.inbox
  if dirExists(inbox):
    for kind, path in walkDir(inbox):
      if kind != pcFile or not path.endsWith(".json"): continue
      let fallback = path.extractFilename[0 ..< ^5]
      let st = try: parseFile(path) except CatchableError: nil
      let host = if st.isNil: fallback else: st.hostName(fallback)
      if host != ctx.cfg.host: result.add (host, st)
  result.sort(proc (a, b: (string, JsonNode)): int = cmp(a[0], b[0]))

# ---------------------------------------------------------------- delivery

proc sendMail(ctx: Ctx, subject, body: string): bool =
  let w = ctx.cfg.watch
  let msg = "From: keeper <" & w.mailFrom & ">\n" &
            "To: " & w.mailTo & "\n" &
            "Subject: =?UTF-8?B?" & encode(subject) & "?=\n" &
            "Date: " & now().format("ddd, dd MMM yyyy HH:mm:ss ") & now().format("zz") & "00\n" &
            "Message-ID: <keeper." & $getTime().toUnix & "." & $getCurrentProcessId() & "@" &
              w.mailFrom.split('@')[^1] & ">\n" &
            "MIME-Version: 1.0\nContent-Type: text/plain; charset=utf-8\nContent-Transfer-Encoding: 8bit\n\n" &
            body & "\n"
  if ctx.dryRun:
    echo "would mail: ", subject
    return true
  var argv: seq[string]
  if w.smtp.len > 0:
    # straight to the mail server; the password (if any) never appears in argv
    argv = @["curl", "-sS", "--max-time", "60", "--url", w.smtp, "--mail-from", w.mailFrom,
             "--mail-rcpt", w.mailTo, "--upload-file", "-"]
    if w.smtpUser.len > 0:
      argv.add ["--ssl-reqd", "--netrc-file", "NETRC"]
    var netrc = ""
    if w.smtpUser.len > 0:
      let host = w.smtp.split("://")[1].split(':')[0].split('/')[0]
      netrc = ctx.cfg.stateDir / "tmp-netrc"
      writeFileAtomic(netrc, "machine " & host & " login " & w.smtpUser & " password " &
                             readFile(w.smtpPassword).strip & "\n", 0o600)
      argv[argv.find("NETRC")] = netrc
    let o = ctx.r.run Cmd(argv: argv, stdinData: msg.replace("\n", "\r\n"), timeout: 90)
    if netrc.len > 0: removeFile(netrc)
    return o.code == 0
  let o = ctx.r.run Cmd(argv: @[w.sendmail, "-t", "-oi"], stdinData: msg, timeout: 60)
  o.code == 0

proc pushover(ctx: Ctx, token, title, message: string, priority = 1): bool =
  ## true when Pushover took the message
  let w = ctx.cfg.watch
  if token.len == 0: return false
  if ctx.dryRun:
    echo "would send pushover: ", title
    return true
  # the keys go through stdin, stripped: a trailing newline in the file makes them invalid
  let keys = try: "form-string = \"token=" & readFile(token).strip & "\"\n" &
                  "form-string = \"user=" & readFile(w.pushoverUser).strip & "\"\n"
             except IOError as e:
               ctx.r.log "pushover: " & e.msg
               return false
  let o = ctx.r.run Cmd(argv: @["curl", "-sS", "--fail-with-body", "--max-time", "30", "--config", "-",
    "--form-string", "title=" & title, "--form-string", "message=" & message,
    "--form-string", "priority=" & $priority, w.pushoverUrl], stdinData: keys, timeout: 60)
  if o.code != 0: ctx.r.log "pushover: curl exit " & $o.code & ": " & o.output.strip
  o.code == 0

proc plural(n: int, word: string): string = $n & " " & word & (if n > 1: "s" else: "")

proc pushoverOnly(ctx: Ctx, newAlerts, resolved: seq[Problem]): bool =
  ## Without mail, every new problem and every resolution goes to Pushover; true when all arrived.
  let w = ctx.cfg.watch
  result = true
  if newAlerts.len > 0:
    let crit = newAlerts.anyIt(it.severity == "crit")
    result = ctx.pushover(w.pushoverToken, "keeper: " & plural(newAlerts.len, "problem"),
                          newAlerts.mapIt(it.text).join("\n"), priority = (if crit: 1 else: 0))
  if result and resolved.len > 0:
    let token = if w.pushoverOkToken.len > 0: w.pushoverOkToken else: w.pushoverToken
    result = ctx.pushover(token, "keeper: " & $resolved.len & " resolved",
                          resolved.mapIt(it.text).join("\n"), priority = 0)

proc summary(statuses: seq[(string, JsonNode)], now: Time): string =
  for (host, st) in statuses:
    if st.isNil:
      result.add host & ": unreadable\n"
      continue
    let generated = try: parseIso(st{"generated"}.getStr) except CatchableError: Time()
    result.add "\n" & host & " (reported " & generated.clock(now) &
               (if lanProbe(statuses, host, st, now).asleep: ", asleep or off: not answering on the LAN"
                else: "") & ")\n"
    for j in st{"jobs"}.getElems:
      let lastOk = j{"last_ok"}.getStr
      result.add "  " & jobColor(j, now).alignLeft(7) & j{"name"}.getStr.alignLeft(22) &
                 (if lastOk.len > 0: "ok " & parseIso(lastOk).clock(now) else: "never ok") & "\n"
    for d in st{"disks"}.getElems:
      result.add "  disk " & d{"path"}.getStr & ": " & formatFloat(d{"used"}.getFloat * 100, ffDecimal, 1) &
                 "% used, " & $(d{"free"}.getBiggestInt div (1 shl 30)) & "G free, " & d{"health"}.getStr & "\n"

# ---------------------------------------------------------------- run

proc runWatch*(ctx: Ctx): JobResult =
  let w = ctx.cfg.watch
  let now = getTime()
  let statuses = ctx.loadStatuses
  var hosts = ctx.st.data{"hosts"}
  if hosts.isNil or hosts.kind != JObject: hosts = newJObject()
  var known = @[ctx.cfg.host]
  for (host, _) in statuses: known.add host
  for host in w.silence.keys: known.add host
  let upSince = trackHosts(hosts, hostsDown(statuses, w, ctx.cfg.host, now), known, now)
  ctx.st.data["hosts"] = hosts
  let current = evaluate(statuses, w, ctx.cfg.host, now, upSince)

  var tracked = ctx.st.data{"problems"}
  if tracked.isNil or tracked.kind != JObject: tracked = newJObject()
  var events = ctx.st.data{"events"}
  if events.isNil or events.kind != JArray: events = newJArray()

  var newAlerts, resolved: seq[Problem]
  var currentKeys = initHashSet[string]()
  for p in current:
    currentKeys.incl p.key
    var t = tracked{p.key}
    if t.isNil:
      t = %*{"count": 0, "since": now.isoTime, "alerted": false}
      tracked[p.key] = t
    t["count"] = %(t{"count"}.getInt + 1)
    t["severity"] = %p.severity
    t["text"] = %p.text
    t["host"] = %p.host
    if not t{"alerted"}.getBool and t{"count"}.getInt >= w.confirm:
      newAlerts.add p
  var gone: seq[string]
  for key, t in tracked:
    if key notin currentKeys:
      if t{"alerted"}.getBool:
        resolved.add Problem(key: key, host: t{"host"}.getStr, severity: t{"severity"}.getStr,
                             text: t{"text"}.getStr)
      else:
        gone.add key   # never reported: forget it quietly
  for key in gone: tracked.delete(key)

  var res = ok()
  if newAlerts.len > 0 or resolved.len > 0:
    var subject = "[keeper] "
    if newAlerts.len > 0: subject.add $newAlerts.len & " problem" & (if newAlerts.len > 1: "s" else: "")
    if resolved.len > 0:
      subject.add (if newAlerts.len > 0: ", " else: "") & $resolved.len & " resolved"
    var body = ""
    if newAlerts.len > 0:
      body.add "NEW\n"
      for p in newAlerts: body.add "  [" & p.severity & "] " & p.text & "\n"
    if resolved.len > 0:
      body.add "\nRESOLVED\n"
      for p in resolved: body.add "  " & p.text & "\n"
    var active: seq[string]
    for key, t in tracked:
      if key notin currentKeys: continue
      if t{"alerted"}.getBool or key in newAlerts.mapIt(it.key): active.add "  [" & t{"severity"}.getStr & "] " & t{"text"}.getStr
    body.add "\nACTIVE NOW\n" & (if active.len > 0: active.join("\n") else: "  none") & "\n"
    body.add summary(statuses, now)
    let byMail = w.mailTo.len > 0
    if (if byMail: ctx.sendMail(subject, body) else: ctx.pushoverOnly(newAlerts, resolved)):
      for p in newAlerts:
        tracked[p.key]["alerted"] = %true
        events.add %*{"time": now.isoTime, "kind": "problem", "severity": p.severity, "text": p.text}
      for p in resolved:
        tracked.delete(p.key)
        events.add %*{"time": now.isoTime, "kind": "resolved", "severity": p.severity, "text": p.text}
      # with mail, Pushover is the phone's copy of the critical ones; the mail went out, so a
      # failed push does not undo it
      let crit = newAlerts.filterIt(it.severity == "crit")
      if byMail and crit.len > 0:
        discard ctx.pushover(w.pushoverToken, "keeper: " & plural(crit.len, "problem"),
                             crit.mapIt(it.text).join("\n"))
      let fixed = resolved.filterIt(it.severity == "crit")   # the ones that reached the phone
      if byMail and fixed.len > 0:
        discard ctx.pushover(w.pushoverOkToken, "keeper: " & $fixed.len & " resolved",
                             fixed.mapIt(it.text).join("\n"), priority = 0)
    else:
      # not marked as alerted: the next check tries again
      res = JobResult(result: "warning", message: (if byMail: "could not send mail" else: "could not reach Pushover"))
  while events.len > EventsKept: events.elems.delete(0)

  # daily report, once, after report_at (by mail only: a daily push to the phone would be noise)
  let today = now.local.format("yyyy-MM-dd")
  if w.mailTo.len > 0 and now.local.format("HH:mm") >= w.reportAt and ctx.st.data{"report_day"}.getStr != today:
    var active = 0
    for key, t in tracked:
      if t{"alerted"}.getBool: inc active
    let subject = "[keeper] daily: " & (if active == 0: "all fine" else: $active & " active problem" & (if active > 1: "s" else: ""))
    var body = ""
    for key, t in tracked:
      if t{"alerted"}.getBool: body.add "  [" & t{"severity"}.getStr & "] " & t{"text"}.getStr & "\n"
    body.add summary(statuses, now)
    if ctx.sendMail(subject, body): ctx.st.data["report_day"] = %today
    else: res = JobResult(result: "warning", message: "could not send the daily report")

  ctx.st.data["problems"] = tracked
  ctx.st.data["events"] = events

  var alerted: seq[JsonNode]
  var pending = 0
  for key, t in tracked:
    if t{"alerted"}.getBool: alerted.add %*{"key": key, "severity": t{"severity"}, "text": t{"text"}, "since": t{"since"}}
    else: inc pending
  let heartbeat = %*{"host": ctx.cfg.host, "generated": now.isoTime, "problems": alerted, "pending": pending}
  let html = renderPage(statuses, tracked, events, w.confirm, ctx.cfg.host, now)
  if ctx.dryRun:
    echo "would write ", w.www / "index.html", " and ", w.heartbeat
  else:
    createDir(w.www)
    writeFileAtomic(w.www / "index.html", html)
    createDir(w.heartbeat.parentDir)
    writeFileAtomic(w.heartbeat, pretty(heartbeat))
  if res.message.len == 0:
    res.message = (if alerted.len == 0: "all fine" else: $alerted.len & " active") &
                  (if pending > 0: ", " & $pending & " pending" else: "")
  res.stats = %*{"hosts": statuses.len, "problems": alerted.len, "pending": pending}
  res
