## The static page of the watch: the problems, then a tab for every
## host with its jobs, one for the disks with their trend, one for the recent events.
## Nothing dynamic on the server; the scripts only switch tabs and check that the
## page itself is not stale.

import std/[json, times, strutils, sequtils, xmltree, os]
import config, state, health

const Template = staticRead("page.html")

proc esc(s: string): string = xmltree.escape(s)

proc span(s: int64): string =
  if s < 120: $s & "s"
  elif s < 3600: $(s div 60) & "m"
  elif s < 2 * 86400: $(s div 3600) & "h " & $(s mod 3600 div 60) & "m"
  else: $(s div 86400) & "d"

proc ago(t: Time, now: Time): string =
  let s = (now - t).inSeconds
  if s < 0: "in " & span(-s)
  elif s < 120: $s & "s"
  elif s < 3600: $(s div 60) & "m"
  elif s < 2 * 86400: $(s div 3600) & "h " & $(s mod 3600 div 60) & "m"
  else: $(s div 86400) & "d"

proc isoAgo(s: string, now: Time): string =
  if s.len == 0: return "—"
  try: "<span title=\"" & esc(s) & "\">" & parseIso(s).ago(now) & "</span>"
  except CatchableError: esc(s)

proc bytes(n: BiggestInt): string =
  var v = n.float
  for unit in ["B", "KiB", "MiB", "GiB", "TiB"]:
    if v < 1024 or unit == "TiB": return formatFloat(v, ffDecimal, (if unit == "B": 0 else: 1)) & " " & unit
    v /= 1024

proc dot(color: string): string = "<span class=\"dot " & color & "\"></span>"

proc resultColor(r: string): string =
  case r
  of "ok": "green"
  of "warning": "yellow"
  of "": "grey"
  else: "red"

proc strip(history: JsonNode): string =
  result = "<span class=\"strip\">"
  let h = history.getElems
  for r in h[max(0, h.len - 30) .. ^1]:
    result.add "<i class=\"" & resultColor(r{"result"}.getStr) & "\" title=\"" &
               esc(r{"end"}.getStr & " " & r{"result"}.getStr & " " & r{"message"}.getStr) & "\"></i>"
  result.add "</span>"

proc size(stats: JsonNode): string =
  if stats{"total"} != nil: bytes(stats{"total"}.getBiggestInt) &
    (if stats{"added"} != nil: " <span class=\"muted\">+" & bytes(stats{"added"}.getBiggestInt) & "</span>" else: "")
  elif stats{"count"} != nil:
    let n = stats{"count"}.getInt
    $n & (if n == 1: " snapshot" else: " snapshots")
  elif stats{"used"} != nil: formatFloat(stats{"used"}.getFloat * 100, ffDecimal, 1) & "% used"
  else: ""

proc nextRun(j: JsonNode, now: Time): string =
  ## A pending retry; late if the last start + every is well past; otherwise when systemd
  ## will start it (from the host's status), or, from an older keeper, last start + every.
  if j{"state"}.getStr == "running": return "now"
  if j{"retry"}.getStr.len > 0:   # a failure systemd will retry
    try:
      let t = parseIso(j{"retry"}.getStr)
      return (if t <= now: "retry due" else: "retry " & t.ago(now))
    except CatchableError: discard
  let start = j{"last"}{"start"}.getStr
  var expected = Time()
  if start.len > 0:
    try:
      expected = parseIso(start) + initDuration(seconds = parseDuration(j{"every"}.getStr("1d")))
      let late = (now - expected).inSeconds
      if late > 15 * 60: return "overdue " & span(late)
    except CatchableError: discard
  try:
    let next = if j{"next"}.getStr.len > 0: parseIso(j{"next"}.getStr) else: expected
    if next == Time(): "—"
    elif next <= now: "due"
    else: next.ago(now)
  except CatchableError: "—"

proc hostColor(st: JsonNode, lan: LanProbe, now: Time): string =
  if st.isNil: return "red"
  result = "green"
  for j in st{"jobs"}.getElems:
    result = worstColor(result, if lan.asleep: knownColor(j) else: jobColor(j, now))
  if lan.asleep and result == "green": result = "grey"   # nothing wrong is known, and nothing new

proc hostSection(host: string, st: JsonNode, lan: LanProbe, now: Time): string =
  if st.isNil:
    return "<h2>" & dot("red") & esc(host) & "</h2><div class=\"card\"><table><tr><td>status file is unreadable</td></tr></table></div>"
  let color = hostColor(st, lan, now)
  result = "<h2>" & dot(color) & esc(host) & " <span class=\"muted\">" &
           (if lan.asleep: "asleep or off: not answering on the LAN (" & esc(lan.by) & ", " &
                             isoAgo(lan.at.isoTime, now) & " ago) · "
            else: "") & "reported " &
           isoAgo(st{"generated"}.getStr, now) & " ago · keeper " & esc(st{"keeper"}.getStr) & "</span></h2>"
  result.add "<div class=\"card\"><table><tr><th></th><th>job</th><th>state</th><th>last ok</th><th>max</th>" &
             "<th>next</th><th class=\"num\">duration</th><th>size</th><th>recent runs</th><th>message</th></tr>"
  for j in st{"jobs"}.getElems:
    let last = j{"last"}
    let color = jobColor(j, now)
    var st = j{"state"}.getStr
    if st == "": st = (if color == "grey": "new" else: "never")
    if st == "running":
      st = (if j{"waiting_for"}.getStr.len > 0: "waiting for " & esc(j{"waiting_for"}.getStr) & " "
            else: "running ") & isoAgo(j{"running_since"}.getStr, now)
    result.add "<tr><td>" & dot(color) & "</td><td>" & esc(j{"name"}.getStr) &
      " <span class=\"muted\">" & esc(j{"engine"}.getStr) & "</span></td><td>" & st & "</td><td>" &
      isoAgo(j{"last_ok"}.getStr, now) & "</td><td>" & esc(j{"max_age"}.getStr) & "</td><td>" & nextRun(j, now) &
      "</td><td class=\"num\">" & (if last != nil and last.kind == JObject: formatFloat(last{"duration"}.getFloat, ffDecimal, 1) & "s" else: "") &
      "</td><td>" & size(j{"stats"}) & "</td><td>" & strip(j{"history"}) & "</td><td class=\"msg\">" &
      esc(if last != nil and last.kind == JObject: last{"message"}.getStr else: "") & "</td></tr>"
  result.add "</table></div>"

proc renderPage*(statuses: seq[(string, JsonNode)], problems, events: JsonNode, confirm: int, watcher: string,
                 now: Time): string =
  var body = ""
  # problems
  var items = ""
  var color = "green"   # the worst severity listed: crit is red, warn yellow
  for key, t in problems:
    let sev = t{"severity"}.getStr
    color = worstColor(color, if sev == "crit": "red" else: "yellow")
    let note = if t{"alerted"}.getBool: "" else: " <span class=\"muted\">(unconfirmed, " & $t{"count"}.getInt & "/" & $confirm & ")</span>"
    items.add "<li><span class=\"sev-" & sev & "\">" & sev & "</span> " & esc(t{"text"}.getStr) &
              " <span class=\"muted\">since " & isoAgo(t{"since"}.getStr, now) & "</span>" & note & "</li>"
  body.add "<h2>" & (if items.len == 0: dot("green") & "no problems" else: dot(color) & "problems") & "</h2>"
  if items.len > 0: body.add "<div class=\"card\" style=\"padding:6px 14px\"><ul class=\"problems\">" & items & "</ul></div>"
  # one tab per host, then disks and events; the problems above stay on every tab
  var tabs, sections = ""
  proc tab(id, color, label, html: string) =
    tabs.add "<a href=\"#" & esc(id) & "\">" & (if color.len > 0: dot(color) else: "") & esc(label) & "</a>"
    sections.add "<section class=\"tab\" id=\"" & esc(id) & "\">" & html & "</section>"
  for (host, st) in statuses:
    let lan = lanProbe(statuses, host, st, now)
    tab("host-" & host, hostColor(st, lan, now), host, hostSection(host, st, lan, now))
  var disksColor = "green"
  var disks = ""
  disks.add "<h2>disks</h2><div class=\"card\"><table><tr><th></th><th>host</th><th>path</th><th class=\"num\">used</th>" &
           "<th class=\"num\">free</th><th class=\"num\">size</th><th class=\"num\">trend/day</th><th>last scrub</th><th>problems</th></tr>"
  for (host, st) in statuses:
    if st.isNil: continue
    for d in st{"disks"}.getElems:
      let health = d{"health"}.getStr
      disksColor = worstColor(disksColor, resultColor(if health == "failed": "failed" else: health))
      disks.add "<tr><td>" & dot(resultColor(if health == "failed": "failed" else: health)) & "</td><td>" & esc(host) &
        "</td><td>" & esc(d{"path"}.getStr) & "</td><td class=\"num\">" & formatFloat(d{"used"}.getFloat * 100, ffDecimal, 1) &
        "%</td><td class=\"num\">" & bytes(d{"free"}.getBiggestInt) & "</td><td class=\"num\">" & bytes(d{"size"}.getBiggestInt) &
        "</td><td class=\"num\">" & formatFloat(d{"trend_per_day"}.getFloat * 100, ffDecimal, 2) & "%</td><td>" &
        isoAgo(d{"last_scrub"}.getStr, now) & "</td><td class=\"msg\">" &
        esc(d{"problems"}.getElems.mapIt(it.getStr).join("; ")) & "</td></tr>"
  disks.add "</table></div>"
  # the physical disks, from the smart jobs
  var smart = ""
  for (host, st) in statuses:
    if st.isNil: continue
    for d in st{"smart"}.getElems:
      let health = d{"health"}.getStr
      let color = if health == "asleep": "grey" else: resultColor(health)
      disksColor = worstColor(disksColor, color)
      smart.add "<tr><td>" & dot(color) & "</td><td>" & esc(host) & "</td><td>" &
        esc(d{"device"}.getStr.extractFilename) & "</td><td>" & esc(d{"model"}.getStr) &
        "</td><td class=\"muted\">" & esc(d{"serial"}.getStr) & "</td><td class=\"num\">" &
        (if d{"hours"}.getInt > 0: formatFloat(d{"hours"}.getInt / 8766, ffDecimal, 1) & " y" else: "—") &
        "</td><td class=\"msg\">" & (if health == "asleep": "asleep, not checked"
                                        else: esc(d{"problems"}.getElems.mapIt(it.getStr).join("; "))) & "</td></tr>"
  if smart.len > 0:
    disks.add "<h2>SMART</h2><div class=\"card\"><table><tr><th></th><th>host</th><th>device</th><th>model</th>" &
              "<th>serial</th><th class=\"num\">powered on</th><th>problems</th></tr>" & smart & "</table></div>"
  tab("disks", disksColor, "disks", disks)
  var log = "<h2>events</h2><div class=\"card\"><table class=\"events\">"
  let ev = events.getElems
  if ev.len == 0: log.add "<tr><td>none yet</td></tr>"
  for i in countdown(ev.high, max(0, ev.len - 50)):
    let e = ev[i]
    log.add "<tr><td>" & esc(e{"time"}.getStr.replace("T", " ")[0 ..< min(16, e{"time"}.getStr.len)]) & "</td><td>" &
      dot(if e{"kind"}.getStr == "resolved": "green" elif e{"severity"}.getStr == "crit": "red" else: "yellow") &
      "</td><td>" & esc(e{"kind"}.getStr) & "</td><td class=\"msg\">" & esc(e{"text"}.getStr) & "</td></tr>"
  log.add "</table></div>"
  tab("events", "", "events", log)
  body.add "<nav class=\"tabs\">" & tabs & "</nav>" & sections
  Template.multiReplace(("{{BODY}}", body), ("{{GENERATED_MS}}", $(now.toUnixFloat * 1000).int64),
                        ("{{GENERATED}}", esc(now.isoTime)), ("{{WATCHER}}", esc(watcher)))
