import std/[unittest, os, json, times, strutils, sets, tables]
import config, state, jobs
import engines/watch
import page

let base = getTempDir() / "keeper-twatch"
removeDir(base)
createDir(base / "inbox")
let mailLog = base / "mails.txt"
writeFile(base / "sendmail", "#!/bin/sh\ncat >> " & mailLog & "\necho '=====' >> " & mailLog & "\n")
setFilePermissions(base / "sendmail", {fpUserRead, fpUserWrite, fpUserExec})

let toml = """
host = "watcher"
user = "$1"
state_dir = "$2/state"
cache_dir = "$2/cache"

[watch]
inbox = "$2/inbox"
www = "$2/www"
mail_to = "me@example.com"
sendmail = "$2/sendmail"
report_at = "23:59"
confirm = 2
[watch.hosts.desk]
max_silence = "1d"
[watch.hosts.nas]
max_silence = "2h"

[[job]]
name = "watch"
engine = "watch"
every = "15m"
""" % [getEnv("USER"), base]
let cfg = parseConfig(toml, base / "keeper.toml")

proc hostStatus(host: string, generated: Time, jobs: JsonNode): JsonNode =
  %*{"host": host, "generated": generated.isoTime, "keeper": "0.1", "jobs": jobs, "disks": []}

proc job(name: string, state: string, lastOk: Time, maxAge = "3h"): JsonNode =
  %*{"name": name, "engine": "restic", "every": "1h", "max_age": maxAge, "state": state,
     "last_ok": (if lastOk == Time(): newJNull() else: %lastOk.isoTime),
     "last": {"start": lastOk.isoTime, "end": lastOk.isoTime, "result": state, "duration": 1.0}, "history": []}

let now = getTime()

suite "evaluate":
  test "healthy":
    let s = @[("desk", hostStatus("desk", now, %[job("a", "ok", now)])),
              ("nas", hostStatus("nas", now, %[job("b", "ok", now)]))]
    check evaluate(s, cfg.watch, "watcher", now).len == 0
  test "silent host is one problem, its jobs are not judged":
    let old = now - initDuration(days = 2)
    let s = @[("desk", hostStatus("desk", old, %[job("a", "failed", old), job("b", "failed", old)])),
              ("nas", hostStatus("nas", now, %[]))]
    let p = evaluate(s, cfg.watch, "watcher", now)
    check p.len == 1
    check p[0].key == "desk/silent"
  test "per-host silence":
    let s = @[("desk", hostStatus("desk", now - initDuration(hours = 3), %[])),
              ("nas", hostStatus("nas", now - initDuration(hours = 3), %[]))]
    let p = evaluate(s, cfg.watch, "watcher", now)
    check p.len == 1 and p[0].key == "nas/silent"
  test "stale and failed jobs":
    let s = @[("desk", hostStatus("desk", now, %[job("old", "ok", now - initDuration(hours = 5)),
                                                  job("warn", "warning", now), job("ok", "ok", now)])),
              ("nas", hostStatus("nas", now, %[]))]
    let p = evaluate(s, cfg.watch, "watcher", now)
    check p.len == 2
    check p[0].severity == "crit" and "desk/old" in p[0].text
    check p[1].severity == "warn"
  test "a new job waits for its first run, then turns red":
    var fresh = %*{"name": "new", "engine": "maintain", "every": "1d", "max_age": "1d12h", "state": "",
                   "created": (now - initDuration(hours = 2)).isoTime, "last_ok": nil, "last": nil, "history": []}
    var s = @[("desk", hostStatus("desk", now, %[fresh])), ("nas", hostStatus("nas", now, %[]))]
    check evaluate(s, cfg.watch, "watcher", now).len == 0
    fresh["created"] = %(now - initDuration(days = 2)).isoTime
    s = @[("desk", hostStatus("desk", now, %[fresh])), ("nas", hostStatus("nas", now, %[]))]
    check evaluate(s, cfg.watch, "watcher", now).len == 1
  test "configured host that never reported":
    let p = evaluate(@[("desk", hostStatus("desk", now, %[]))], cfg.watch, "watcher", now)
    check p.len == 1 and p[0].text == "nas has never reported"
  test "a silent host that the LAN cannot reach either is asleep, not silent":
    let old = now - initDuration(days = 2)
    proc probed(reachable: bool, at: Time): seq[(string, JsonNode)] =
      var nas = hostStatus("nas", now, %[])
      nas["probes"] = %*{"desk": {"reachable": reachable, "at": at.isoTime}}
      @[("desk", hostStatus("desk", old, %[job("a", "ok", old)])), ("nas", nas)]
    let recent = now - initDuration(minutes = 5)
    check evaluate(probed(false, recent), cfg.watch, "watcher", now).len == 0
    var p = evaluate(probed(true, recent), cfg.watch, "watcher", now)   # it answers: stuck
    check p.len == 1 and p[0].key == "desk/silent" and "answers on the LAN (nas)" in p[0].text
    p = evaluate(probed(false, now - initDuration(hours = 1)), cfg.watch, "watcher", now)   # probe too old
    check p.len == 1 and p[0].key == "desk/silent" and "LAN" notin p[0].text
    p = evaluate(probed(false, old - initDuration(minutes = 1)), cfg.watch, "watcher", now)   # before its report
    check p.len == 1 and p[0].key == "desk/silent"
    let page = renderPage(probed(false, recent), newJObject(), newJArray(), 2, "watcher", now)
    check "<a href=\"#host-desk\"><span class=\"dot grey\">" in page and "not answering on the LAN (nas" in page
  test "an asleep host's jobs are not late, even before it counts as silent":
    let slept = now - initDuration(hours = 1)
    var nas = hostStatus("nas", now, %[])
    nas["probes"] = %*{"desk": {"reachable": false, "at": (now - initDuration(minutes = 5)).isoTime}}
    let s = @[("desk", hostStatus("desk", slept, %[job("disk-home", "ok", slept, "45m")])), ("nas", nas)]
    check evaluate(s, cfg.watch, "watcher", now).len == 0
    nas["probes"]["desk"]["reachable"] = %true   # awake and late: that is a problem
    check evaluate(s, cfg.watch, "watcher", now).len == 1
  test "an asleep host's failures still stand":
    let slept = now - initDuration(hours = 1)
    var nas = hostStatus("nas", now, %[])
    nas["probes"] = %*{"desk": {"reachable": false, "at": (now - initDuration(minutes = 5)).isoTime}}
    var failed = job("home-nas", "failed", slept - initDuration(hours = 5))
    let s = @[("desk", hostStatus("desk", slept, %[job("disk-home", "ok", slept, "45m"), failed])), ("nas", nas)]
    let p = evaluate(s, cfg.watch, "watcher", now)
    check p.len == 1 and p[0].key == "desk/home-nas" and p[0].severity == "crit"
    check "<a href=\"#host-desk\"><span class=\"dot red\">" in renderPage(s, newJObject(), newJArray(), 2, "watcher", now)
    failed["state"] = %"warning"
    check evaluate(s, cfg.watch, "watcher", now)[0].severity == "warn"
    check "<a href=\"#host-desk\"><span class=\"dot yellow\">" in renderPage(s, newJObject(), newJArray(), 2, "watcher", now)
  test "a job catching up after a boot is not a problem until its max_age":
    var late = job("late", "running", now - initDuration(days = 3))
    late["running_since"] = %(now - initDuration(minutes = 40)).isoTime
    late["waiting_for"] = %"home-nas"
    let s = @[("desk", hostStatus("desk", now, %[late])), ("nas", hostStatus("nas", now, %[]))]
    check evaluate(s, cfg.watch, "watcher", now).len == 0
    late["running_since"] = %(now - initDuration(hours = 4)).isoTime   # max_age is 3h
    let s2 = @[("desk", hostStatus("desk", now, %[late])), ("nas", hostStatus("nas", now, %[]))]
    check evaluate(s2, cfg.watch, "watcher", now).len == 1
  test "a retry keeps the problem: running again does not resolve it":
    # a backup that fails at noon: every hourly retry looked "resolved", then failed again
    var j = job("media-lan", "running", now - initDuration(days = 1))
    j["last"] = %*{"start": (now - initDuration(hours = 1)).isoTime, "end": (now - initDuration(hours = 1)).isoTime,
                   "result": "failed", "message": "backup: exit 1"}
    j["history"] = %[j["last"], j["last"]]
    j["running_since"] = %now.isoTime
    j["max_age"] = %"1d12h"
    let p = evaluate(@[("desk", hostStatus("desk", now, %[j])), ("nas", hostStatus("nas", now, %[]))],
                     cfg.watch, "watcher", now)
    check p.len == 1 and p[0].key == "desk/media-lan" and p[0].severity == "crit"
    check "failed, running again" in p[0].text
  test "a standing warning stays while its job runs again":
    # a check every 5' like the watch: its warning came and went at random
    var j = job("services", "running", now)
    j["last"]["result"] = %"warning"
    j["running_since"] = %now.isoTime
    let p = evaluate(@[("desk", hostStatus("desk", now, %[j])), ("nas", hostStatus("nas", now, %[]))],
                     cfg.watch, "watcher", now)
    check p.len == 1 and p[0].severity == "warn"
  test "a first failure that another try follows soon is not a problem yet":
    proc failed(runs: int): JsonNode =
      result = job("check-cloud", "failed", now - initDuration(hours = 1), "1d12h")
      for i in 1 .. runs: result["history"].add result["last"]
    var j = failed(1)
    j["retry"] = %(now + initDuration(minutes = 50)).isoTime
    proc judge(j: JsonNode): seq[Problem] =
      evaluate(@[("desk", hostStatus("desk", now, %[j])), ("nas", hostStatus("nas", now, %[]))], cfg.watch, "watcher", now)
    check judge(j).len == 0
    j["state"] = %"running"   # the retry itself
    j["running_since"] = %now.isoTime
    check judge(j).len == 0
    j = failed(2)   # the retry failed too
    j["retry"] = %(now + initDuration(minutes = 50)).isoTime
    check judge(j).len == 1
    j = failed(1)   # no retry, the next run is a day away
    j["next"] = %(now + initDuration(hours = 23)).isoTime
    check judge(j).len == 1
    j = failed(1)   # a check every 5': its next run is the second try
    j["last"]["end"] = %(now - initDuration(minutes = 1)).isoTime
    j["next"] = %(now + initDuration(minutes = 4)).isoTime
    check judge(j).len == 0
    j = failed(1)   # too old already: no waiting
    j["last_ok"] = %(now - initDuration(days = 2)).isoTime
    j["retry"] = %(now + initDuration(minutes = 50)).isoTime
    check judge(j).len == 1
    j = failed(1)   # an interrupted run between two failures neither counts nor breaks the row
    j["history"] = %[j["last"], %*{"result": "interrupted"}, j["last"]]
    j["retry"] = %(now + initDuration(minutes = 50)).isoTime
    check judge(j).len == 1
  test "a run stopped by a shutdown is not a failure; only its age counts":
    # a cloud backup stopped: "backup: stopped", red for 42h
    var j = job("home-cloud", "interrupted", now - initDuration(hours = 2), "1d12h")
    proc judge(j: JsonNode): seq[Problem] =
      evaluate(@[("desk", hostStatus("desk", now, %[j])), ("nas", hostStatus("nas", now, %[]))], cfg.watch, "watcher", now)
    check judge(j).len == 0
    j["last_ok"] = %(now - initDuration(days = 2)).isoTime
    check judge(j).len == 1
  test "a job that needs an absent host waits for it; only the host counts":
    # the NAS backs up to the rest-server on a desktop that gets switched off
    let off = now - initDuration(hours = 3)
    var lan = job("media-lan", "failed", now - initDuration(days = 2), "1d12h")
    lan["needs"] = %["desk"]
    lan["history"] = %[lan["last"], lan["last"], lan["last"]]
    lan["last"]["end"] = %(now - initDuration(minutes = 30)).isoTime
    var nas = hostStatus("nas", now, %[lan])
    nas["probes"] = %*{"desk": {"reachable": false, "at": (now - initDuration(minutes = 5)).isoTime}}
    let asleep = @[("desk", hostStatus("desk", off, %[])), ("nas", nas)]
    check evaluate(asleep, cfg.watch, "watcher", now).len == 0   # asleep: nothing at all
    nas["probes"]["desk"]["reachable"] = %true   # on, but silent: the host, not the job
    var p = evaluate(@[("desk", hostStatus("desk", now - initDuration(days = 2), %[])), ("nas", nas)], cfg.watch, "watcher", now)
    check p.len == 1 and p[0].key == "desk/silent"
    nas.delete("probes")
    let back = @[("desk", hostStatus("desk", now, %[])), ("nas", nas)]
    # back, but the job has not tried since: still the host's
    check evaluate(back, cfg.watch, "watcher", now, {"desk": now - initDuration(minutes = 10)}.toTable).len == 0
    # it tried after the host came back, and failed: its own problem now
    p = evaluate(back, cfg.watch, "watcher", now, {"desk": now - initDuration(hours = 2)}.toTable)
    check p.len == 1 and p[0].key == "nas/media-lan"
    check evaluate(back, cfg.watch, "watcher", now).len == 1   # never down: judged as usual
  test "a job that needs a host the watch does not know is a problem":
    var lan = job("media-lan", "ok", now)
    lan["needs"] = %["dsek"]
    let p = evaluate(@[("desk", hostStatus("desk", now, %[])), ("nas", hostStatus("nas", now, %[lan]))],
                     cfg.watch, "watcher", now)
    check p.len == 1 and p[0].key == "nas/media-lan/needs" and "'dsek'" in p[0].text
  test "the watch remembers when a host came back":
    var hosts = newJObject()
    let t0 = now - initDuration(hours = 1)
    check trackHosts(hosts, initHashSet[string](), @["desk", "nas"], t0).len == 0   # never down
    discard trackHosts(hosts, toHashSet(["desk"]), @["desk", "nas"], t0)
    check hosts["desk"]["down"].getBool
    let up = trackHosts(hosts, initHashSet[string](), @["desk", "nas"], now)
    check up.len == 1 and up["desk"].isoTime == now.isoTime
    check trackHosts(hosts, initHashSet[string](), @["desk", "nas"], now + initDuration(minutes = 5))["desk"].isoTime == now.isoTime
  test "disk trend":
    var st = hostStatus("desk", now, %[])
    st["disks"] = %[%*{"job": "disk-home", "path": "/home", "used": 0.9, "trend_per_day": 0.01, "health": "ok"}]
    let p = evaluate(@[("desk", st), ("nas", hostStatus("nas", now, %[]))], cfg.watch, "watcher", now)
    check p.len == 1 and "full in ~10 days" in p[0].text

suite "watch run":
  writeFile(base / "inbox/desk.json", $hostStatus("desk", now, %[job("home-nas", "failed", now - initDuration(hours = 5))]))
  writeFile(base / "inbox/nas.json", $hostStatus("nas", now, %[job("zfs", "ok", now)]))
  test "first check: pending, nothing sent":
    let r = execute(cfg, cfg.jobByName("watch"))
    check r.result == "ok"
    check "1 pending" in r.message
    check not fileExists(mailLog)
    check fileExists(base / "www/index.html")
    check "desk/home-nas" in readFile(base / "www/index.html")
    let hb = parseFile(base / "watch.json")
    check hb["problems"].len == 0 and hb["pending"].getInt == 1
  test "second check: confirmed, one mail":
    let r = execute(cfg, cfg.jobByName("watch"))
    check r.message == "1 active"
    let m = readFile(mailLog)
    check m.count("=====") == 1
    check "To: me@example.com" in m
    check "desk/home-nas: failed" in m
    check parseFile(base / "watch.json")["problems"].len == 1
  test "no repeat while it persists":
    discard execute(cfg, cfg.jobByName("watch"))
    check readFile(mailLog).count("=====") == 1
  test "resolved: one more mail":
    writeFile(base / "inbox/desk.json", $hostStatus("desk", now, %[job("home-nas", "ok", getTime())]))
    let r = execute(cfg, cfg.jobByName("watch"))
    check r.message == "all fine"
    let m = readFile(mailLog)
    check m.count("=====") == 2
    check "RESOLVED" in m
    let page = readFile(base / "www/index.html")
    check "no problems" in page and "resolved" in page
  test "failed mail is retried":
    writeFile(base / "sendmail", "#!/bin/sh\nexit 1\n")
    writeFile(base / "inbox/desk.json", $hostStatus("desk", now, %[job("home-nas", "failed", now - initDuration(hours = 5))]))
    discard execute(cfg, cfg.jobByName("watch"))
    let r = execute(cfg, cfg.jobByName("watch"))
    check r.result == "warning"
    check parseFile(base / "watch.json")["problems"].len == 0   # not marked alerted
    writeFile(base / "sendmail", "#!/bin/sh\ncat >> " & mailLog & "\necho '=====' >> " & mailLog & "\n")
    discard execute(cfg, cfg.jobByName("watch"))
    check readFile(mailLog).count("=====") == 3

suite "page":
  test "a pending retry shows as next":
    var j = job("photos-b2", "failed", now - initDuration(hours = 3))
    j["every"] = %"1d"
    j["next"] = %(now + initDuration(hours = 20, seconds = 30)).isoTime
    j["retry"] = %(now + initDuration(minutes = 42, seconds = 30)).isoTime
    check "retry in 42m" in renderPage(@[("nas", hostStatus("nas", now, %[j]))], newJObject(), newJArray(), 2, "watcher", now)
    j["retry"] = %(now - initDuration(minutes = 1)).isoTime
    check "retry due" in renderPage(@[("nas", hostStatus("nas", now, %[j]))], newJObject(), newJArray(), 2, "watcher", now)
    j.delete("retry")
    check "in 20h 0m" in renderPage(@[("nas", hostStatus("nas", now, %[j]))], newJObject(), newJArray(), 2, "watcher", now)
  test "a tab per host, then disks and events; the problems above them":
    let p = renderPage(@[("desk", hostStatus("desk", now, %[job("home-nas", "ok", now)])),
                         ("vps.example.org", hostStatus("vps.example.org", now, %[job("site-local", "failed", now)]))],
                       newJObject(), newJArray(), 2, "watcher", now)
    check p.find("no problems") < p.find("<nav class=\"tabs\">")
    for id in ["host-desk", "host-vps.example.org", "disks", "events"]:
      check ("href=\"#" & id & "\"") in p and ("<section class=\"tab\" id=\"" & id & "\">") in p
    check "<a href=\"#host-vps.example.org\"><span class=\"dot red\">" in p
  test "the SMART disks share the disks tab, and colour it":
    var st = hostStatus("nas", now, %[job("smart", "failed", now)])
    st["smart"] = %*[{"job": "smart", "device": "/dev/sdc", "model": "OCZ-VERTEX4", "serial": "OCZ-0000",
                      "hours": 40000, "health": "failed", "problems": ["reallocated sectors 5 → 7 (since 2026-01-01)"]},
                     {"job": "smart", "device": "/dev/sdb", "model": "", "serial": "", "hours": 0,
                      "health": "asleep", "problems": []}]
    let p = renderPage(@[("nas", st)], newJObject(), newJArray(), 2, "watcher", now)
    let tab = p[p.find("<section class=\"tab\" id=\"disks\">") .. ^1]
    check "<h2>SMART</h2>" in tab and "OCZ-VERTEX4" in tab and "4.6 y" in tab
    check "reallocated sectors 5 → 7" in tab and "asleep, not checked" in tab
    check "<a href=\"#disks\"><span class=\"dot red\">" in p
    check "<h2>SMART</h2>" notin renderPage(@[("desk", hostStatus("desk", now, %[]))], newJObject(), newJArray(), 2, "watcher", now)
  test "the problems heading takes the worst severity":
    proc heading(sevs: varargs[string]): string =
      var probs = newJObject()
      for i, s in sevs: probs["k" & $i] = %*{"severity": s, "text": "t", "since": now.isoTime, "alerted": true}
      renderPage(@[], probs, newJArray(), 2, "watcher", now)
    check "<span class=\"dot yellow\"></span>problems" in heading("warn")
    check "<span class=\"dot red\"></span>problems" in heading("warn", "crit")
  test "the watch job colours its host's tab":
    var w = job("watch", "warning", now)
    w["engine"] = %"watch"
    let p = renderPage(@[("vps.example.org", hostStatus("vps.example.org", now, %[job("site-local", "ok", now), w]))],
                       newJObject(), newJArray(), 2, "vps.example.org", now)
    check "<a href=\"#host-vps.example.org\"><span class=\"dot yellow\">" in p

suite "two watches watching each other":
  # the guardian: a watch with no mail, only Pushover, that judges the main watch only on whether
  # it (and its watch) is alive; the main watch's other jobs are the main watch's own business
  let gbase = getTempDir() / "keeper-twatch-guard"
  removeDir(gbase)
  createDir(gbase / "inbox")
  writeFile(gbase / "token", "t\n")
  writeFile(gbase / "user", "u\n")
  writeFile(gbase / "pushover-ok", "{\"status\":1}\n")   # curl reads it as the answer of the API
  let gtoml = """
host = "guard"
user = "$1"
state_dir = "$2/state"
cache_dir = "$2/cache"

[push]
target = "sftp://keeper@main:22//var/lib/keeper/inbox"

[watch]
inbox = "$2/inbox"
www = "$2/www"
confirm = 2
pushover_token = "$2/token"
pushover_user = "$2/user"
pushover_url = "file://$2/pushover-ok"
[watch.hosts.main]
max_silence = "45m"
alive_only = true
[watch.hosts.guard]
alive_only = true

[[job]]
name = "watch"
engine = "watch"
every = "5m"
""" % [getEnv("USER"), gbase]
  let g = parseConfig(gtoml, gbase / "keeper.toml")
  proc watchJob(state: string, lastOk: Time): JsonNode =
    result = job("watch", state, lastOk, "45m")
    result["engine"] = %"watch"

  test "config":
    check g.watch.mailTo == "" and g.watch.aliveOnly.contains("main") and g.watch.aliveOnly.contains("guard")
    check g.pushTarget.len > 0 and g.hasWatch
    check cfg.watch.pushoverUrl == "https://api.pushover.net/1/messages.json"
    let bad = proc (t: string): string =
      try:
        discard parseConfig(t, gbase / "keeper.toml")
        "no error"
      except ConfigError as e: e.msg
    check "nothing to notify with" in bad(gtoml.replace("pushover_token = \"" & gbase & "/token\"\n", "")
                                               .replace("pushover_user = \"" & gbase & "/user\"\n", ""))
    check "watch.report_at needs mail_to" in bad(gtoml.replace("confirm = 2\n", "confirm = 2\nreport_at = \"09:00\"\n"))
    check "pushover_url must be" in bad(gtoml.replace("file://", "ftp://"))
  test "the other host's watch job is judged; its other jobs and disks are not":
    var st = hostStatus("main", now, %[job("site-local", "failed", now - initDuration(days = 2)),
                                       watchJob("ok", now)])
    st["disks"] = %[%*{"job": "disk-root", "path": "/", "used": 0.95, "trend_per_day": 0.02, "health": "ok"}]
    check evaluate(@[("main", st)], g.watch, "guard", now).len == 0
    st["jobs"] = %[watchJob("ok", now - initDuration(hours = 2))]   # its watch stopped, the rest runs
    let p = evaluate(@[("main", st)], g.watch, "guard", now)
    check p.len == 1 and p[0].key == "main/watch" and p[0].severity == "crit"
  test "a silent main watch host":
    let p = evaluate(@[("main", hostStatus("main", now - initDuration(hours = 1), %[watchJob("ok", now)]))],
                     g.watch, "guard", now)
    check p.len == 1 and p[0].key == "main/silent"
  test "its own jobs are left to the main watch":
    let own = hostStatus("guard", now, %[job("disk-root", "failed", now - initDuration(days = 2))])
    check evaluate(@[("guard", own), ("main", hostStatus("main", now, %[watchJob("ok", now)]))],
                   g.watch, "guard", now).len == 0
  test "a watch still skips its own watch job, and judges another's when not alive_only":
    let s = @[("desk", hostStatus("desk", now, %[watchJob("failed", now - initDuration(days = 1))])),
              ("nas", hostStatus("nas", now, %[])),
              ("watcher", hostStatus("watcher", now, %[watchJob("failed", now - initDuration(days = 1))]))]
    let p = evaluate(s, cfg.watch, "watcher", now)
    check p.len == 1 and p[0].key == "desk/watch"
  test "Pushover only: pending, then one push, marked alerted":
    writeFile(gbase / "inbox/main.json", $hostStatus("main", now - initDuration(hours = 2), %[watchJob("ok", now)]))
    var r = execute(g, g.jobByName("watch"))
    check r.result == "ok" and "1 pending" in r.message
    r = execute(g, g.jobByName("watch"))
    check r.message == "1 active"
    check parseFile(gbase / "watch.json")["problems"].len == 1
  test "Pushover unreachable: a warning, not marked, tried again":
    writeFile(gbase / "inbox/main.json", $hostStatus("main", now, %[watchJob("ok", now)]))
    discard execute(g, g.jobByName("watch"))   # resolved
    check parseFile(gbase / "watch.json")["problems"].len == 0
    removeFile(gbase / "pushover-ok")
    writeFile(gbase / "inbox/main.json", $hostStatus("main", now - initDuration(hours = 2), %[watchJob("ok", now)]))
    discard execute(g, g.jobByName("watch"))
    let r = execute(g, g.jobByName("watch"))
    check r.result == "warning" and r.message == "could not reach Pushover"
    check parseFile(gbase / "watch.json")["problems"].len == 0
    writeFile(gbase / "pushover-ok", "{\"status\":1}\n")
    check execute(g, g.jobByName("watch")).message == "1 active"

suite "clock times in texts":
  test "today, this week, before":
    let now = dateTime(2026, mDec, 8, 15, 0, 0, zone = local()).toTime
    check clock(now - initDuration(minutes = 4), now) == "14:56"
    check clock(dateTime(2026, mDec, 7, 23, 50, 0, zone = local()).toTime, now) == "Mon 23:50"
    check clock(dateTime(2026, mNov, 30, 2, 35, 0, zone = local()).toTime, now) == "30 Nov 02:35"
    check clock(dateTime(2025, mNov, 30, 2, 35, 0, zone = local()).toTime, now) == "2025-11-30 02:35"
