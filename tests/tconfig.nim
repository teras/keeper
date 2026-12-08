import std/[unittest, strutils, times, sets, os]
import config, excludes, retention

const exampleToml = staticRead("../examples/workstation.toml")

proc bad(text: string): string =
  try:
    discard parseConfig(text)
    "no error"
  except ConfigError as e: e.msg

const base = "host = \"h\"\nuser = \"" & "USER" & "\"\n"

proc cfgText(body: string): string =
  base.replace("USER", getEnv("USER")) & body

suite "durations":
  test "parse":
    check parseDuration("15m") == 900
    check parseDuration("1d12h") == 36 * 3600
    check parseDuration("1w") == 7 * 86400
    check formatDuration(36 * 3600) == "1d12h"
    check formatDuration(3 * 3600) == "3h"
  test "restic durations":
    check validResticDuration("7d")
    check validResticDuration("1y2m")
    check not validResticDuration("7")
    check not validResticDuration("d7")
    check not validResticDuration("7w")
  test "sizes":
    check parseSize("40G") == 40 * 1024 * 1024 * 1024
    check parseSize("100") == 100

suite "example config":
  let cfg = parseConfig(exampleToml.replace("\"alice\"", "\"" & getEnv("USER") & "\""))
  test "jobs":
    check cfg.jobs.len == 13
    let sm = cfg.jobByName("smart")
    check sm.engine == ekSmart and sm.timeout == 5 * 60 and sm.maxAge == 3 * 3600
    check sm.queue == "" and cfg.jobByName("home-nas").queue == "backup"
    let lan = cfg.jobByName("home-nas")
    check lan.engine == ekRestic
    check lan.fromJob == "snap-home"
    check lan.source == @[userHome(getEnv("USER"))]
    check lan.maxAge == 3 * 3600
    check lan.timeout == 12 * 3600
    let od = cfg.jobByName("home-cloud")
    check od.maxAge == 36 * 3600
    check od.at == "18:00"
    check od.compression == "max"
    check lan.compression == ""
    check od.keep.withinYearly == "100y"
    check cfg.jobByName("snap-root").keep == Keep(daily: 7, weekly: 4)
    check cfg.jobByName("disk-home").warn == 0.8
    let ip = cfg.jobByName("archive-b2")
    check ip.fromJob == "snap-data" and ip.queue == "backup" and not ip.prune
    check ip.source == @["/mnt/data/archive"]
  test "excludes":
    let args = cfg.excludeArgs(@["home"])
    let home = userHome(getEnv("USER"))
    check args[0] == "--exclude-caches"
    check (home & "/.config/**/Code Cache") in args
    check (home & "/.gradle/undefined-build") in args
    check (home & "/.m2/mvnd") in args
    check "node_modules" in args
    check "{" notin args.join(" ")
    check args[1 .. 2] == @["--exclude-if-present", ".nobackup"]
  test "projects excludes":
    let args = cfg.excludeArgs(@["home", "projects"])
    let home = userHome(getEnv("USER"))
    let keep = "!" & home & "/Projects/tools/build"
    check args.find(keep) > args.find("build") and args.find("build") > 0
    check args[^1] == keep
    check (home & "/Projects/sdk/*.tar.*") in args
    check cfg.jobByName("projects-b2").warnAdded == 1024 * 1024 * 1024
    check cfg.jobByName("projects-vps").warnAdded == 0
    let prune = cfg.findPrune(@["projects"])
    check prune[0] == "(" and prune[^3 .. ^1] == @[")", "-prune", "-o"]
    check "-name" in prune and "*.gguf" in prune and "-o" in prune

suite "validation":
  test "rebuild.ignore":
    let c = parseConfig(cfgText("[rebuild]\nignore = [\"/var/lib/AccountsService\", \"~/.cache\"]\n"))
    check c.rebuildIgnore == @["/var/lib/AccountsService", getHomeDir() / ".cache"]
    check "must be absolute" in bad(cfgText("[rebuild]\nignore = [\"var/lib/x\"]\n"))
    check "unknown key" in bad(cfgText("[rebuild]\nignor = []\n"))
  test "unknown key":
    check "unknown key 'evry'" in bad(cfgText("[[job]]\nname=\"a\"\nengine=\"disk\"\npath=\"/\"\nwarn=\"80%\"\nevry=\"1h\"\nevery=\"1h\"\n"))
  test "needs":
    let j = "[[job]]\nname=\"a\"\nengine=\"disk\"\npath=\"/\"\nwarn=\"80%\"\nevery=\"1h\"\n"
    check parseConfig(cfgText(j & "needs = \"desk\"\n")).jobByName("a").needs == @["desk"]
    check parseConfig(cfgText(j & "needs = [\"desk\", \"nas\"]\n")).jobByName("a").needs == @["desk", "nas"]
    check parseConfig(cfgText(j)).jobByName("a").needs.len == 0
    check "names this host itself" in bad(cfgText(j & "needs = \"h\"\n"))
    check "names 'desk' twice" in bad(cfgText(j & "needs = [\"desk\", \"desk\"]\n"))
    check "empty string" in bad(cfgText(j & "needs = [\"\"]\n"))
  test "daily needs at":
    check "missing 'at'" in bad(cfgText("[[job]]\nname=\"a\"\nengine=\"disk\"\npath=\"/\"\nwarn=\"80%\"\nevery=\"1d\"\n"))
  test "bad every":
    check "'every' must be one of" in bad(cfgText("[[job]]\nname=\"a\"\nengine=\"disk\"\npath=\"/\"\nwarn=\"80%\"\nevery=\"7m\"\n"))
  test "snapshots need keep":
    check "need 'keep'" in bad(cfgText("[[job]]\nname=\"a\"\nengine=\"btrfs\"\nsource=\"/home\"\nprefix=\"x\"\ndest=\"/b\"\nevery=\"1h\"\n"))
  test "rest repos are append-only":
    check "append-only" in bad(cfgText("[[job]]\nname=\"a\"\nengine=\"restic\"\nsource=\"/x\"\nrepo=\"rest:http://h/r\"\npassword=\"/p\"\nevery=\"1h\"\nprune=true\n"))
  test "one prune per repo":
    let j = "[[job]]\nname=\"NAME\"\nengine=\"restic\"\nsource=\"/x\"\nrepo=\"/r\"\npassword=\"/p\"\nevery=\"1h\"\nprune=true\n"
    check "already pruned" in bad(cfgText(j.replace("NAME", "a") & j.replace("NAME", "b")))
  test "from must contain the sources":
    check "is not inside" in bad(cfgText(
      "[keep.k]\ndaily=1\n[[job]]\nname=\"s\"\nengine=\"btrfs\"\nsource=\"/home\"\nprefix=\"x\"\ndest=\"/b\"\nevery=\"1h\"\nkeep=\"k\"\n" &
      "[[job]]\nname=\"a\"\nengine=\"restic\"\nsource=\"/etc\"\nfrom=\"s\"\nrepo=\"/r\"\npassword=\"/p\"\nevery=\"1h\"\n"))
  test "weekly at":
    let c = parseConfig(cfgText("[[job]]\nname=\"a\"\nengine=\"disk\"\npath=\"/\"\nwarn=\"80%\"\nevery=\"1w\"\nat=\"Sun 03:30\"\n"))
    check c.jobs[0].weekday == "Sun"
    check c.jobs[0].at == "03:30"
  test "maintain":
    let c = parseConfig(cfgText("[keep.lan]\ndaily=7\n[[job]]\nname=\"m\"\nengine=\"maintain\"\nrepo=\"/r\"\npassword=\"/p\"\n" &
      "forget = [ { host = \"desk\", tag = \"home-nas\", keep = \"lan\" } ]\nprune=true\ncheck=\"1/15\"\nrestore_test=\"1w\"\nevery=\"1d\"\nat=\"04:00\"\n"))
    let m = c.jobs[0]
    check m.checkSubset == 15
    check m.restore == @[Group(host: "desk", tag: "home-nas")]
    check m.forget[0].keep == Keep(daily: 7)

  test "push probes":
    let push = "[push]\ntarget = \"sftp://u@w:22/in\"\n"
    check parseConfig(cfgText(push & "probe = { laptop = \"192.0.2.5\" }\n")).probes == @[("laptop", "192.0.2.5")]
    check "must be an address" in bad(cfgText(push & "probe = { laptop = \"-f\" }\n"))
    check "must be a table" in bad(cfgText(push & "probe = \"laptop\"\n"))
  test "pushover ok token":
    let watch = "[watch]\ninbox = \"/in\"\nwww = \"/www\"\nmail_to = \"m@x\"\n"
    let keys = "pushover_token = \"/t\"\npushover_user = \"/u\"\n"
    let job = "[[job]]\nname = \"watch\"\nengine = \"watch\"\nevery = \"15m\"\n"
    check parseConfig(cfgText(watch & keys & "pushover_ok_token = \"/ok\"\n" & job)).watch.pushoverOkToken == "/ok"
    check "needs pushover_token" in bad(cfgText(watch & "pushover_ok_token = \"/ok\"\n" & job))

suite "check and queues":
  let job = "[[job]]\nname = \"c\"\nengine = \"check\"\nevery = \"5m\"\n"
  test "checks":
    let cfg = parseConfig(cfgText(job & """checks = [
  { unit = "caddy", critical = true },
  { unit = "timer.timer" },
  { http = "https://example.org/", contains = "Example Domain" },
  { http = "http://h:8080/ping", status = 200 },
  { tls = "mail.example.org:587", starttls = "smtp", cert_days = 20 },
  { tcp = "192.0.2.10:5353" },
  { name = "q", command = "true", timeout = "30s" },
]
failed_units = { critical = true, ignore = ["lxcfs.service"] }
"""))
    let c = cfg.jobs[0]
    check c.timeout == 120 and c.queue == ""
    check c.checks.len == 7
    check c.checks[0].target == "caddy.service" and c.checks[0].name == "caddy" and c.checks[0].critical
    check c.checks[1].target == "timer.timer"
    check c.checks[2].name == "example.org" and c.checks[2].certDays == 14 and c.checks[2].timeout == 10
    check c.checks[3].certDays == 0 and c.checks[3].status == 200
    check c.checks[4].starttls == "smtp" and c.checks[4].certDays == 20 and c.checks[4].name == "mail.example.org:587"
    check c.checks[6].timeout == 30
    check c.failedUnits and c.failedCritical and c.failedIgnore == @["lxcfs.service"]
  test "check errors":
    check "exactly one of" in bad(cfgText(job & "checks = [ { unit = \"a\", tcp = \"h:1\" } ]\n"))
    check "needs a 'name'" in bad(cfgText(job & "checks = [ { command = \"true\" } ]\n"))
    check "duplicate check name" in bad(cfgText(job & "checks = [ { unit = \"a\" }, { unit = \"a\" } ]\n"))
    check "host:port" in bad(cfgText(job & "checks = [ { tcp = \"h\" } ]\n"))
    check "unknown key 'critcal'" in bad(cfgText(job & "checks = [ { unit = \"a\", critcal = true } ]\n"))
    check "shorter than the job's timeout" in bad(cfgText(job & "checks = [ { unit = \"a\", timeout = \"5m\" } ]\n"))
    check "nothing to check" in bad(cfgText(job))
    check "starttls" in bad(cfgText(job & "checks = [ { tls = \"h:1\", starttls = \"pop\" } ]\n"))
  test "kernel errors":
    let a = parseConfig(cfgText(job & "kernel_errors = true\n")).jobs[0]
    check a.kernelErrors and a.kernelWithin == 3600 and not a.kernelCritical and a.checks.len == 0
    let b = parseConfig(cfgText(job & "kernel_errors = { within = \"6h\", critical = true, ignore = [\"ACPI\"] }\n")).jobs[0]
    check b.kernelErrors and b.kernelWithin == 6 * 3600 and b.kernelCritical and b.kernelIgnore == @["ACPI"]
    check a.kernelPriority == "err" and a.kernelTimeout == 30 and b.kernelPriority == "err"
    let c = parseConfig(cfgText(job & "kernel_errors = { priority = \"warning\", timeout = \"1m\" }\n")).jobs[0]
    check c.kernelPriority == "warning" and c.kernelTimeout == 60
    check "'priority' must be one of" in bad(cfgText(job & "kernel_errors = { priority = \"error\" }\n"))
    check "shorter than the job's timeout" in bad(cfgText(job & "kernel_errors = { timeout = \"2m\" }\n"))
    check "at least the job's 'every'" in bad(cfgText(job & "kernel_errors = { within = \"1m\" }\n"))
    check "contains an empty string" in bad(cfgText(job & "kernel_errors = { ignore = [\"\"] }\n"))
    check "unknown key 'withn'" in bad(cfgText(job & "kernel_errors = { withn = \"1h\" }\n"))
    check "nothing to check" in bad(cfgText(job & "kernel_errors = false\n"))
  test "queues":
    let cfg = parseConfig(cfgText(job & "checks = [ { unit = \"a\" } ]\nqueue = \"net\"\n"))
    check cfg.jobs[0].queue == "net"
    check "invalid queue" in bad(cfgText(job & "checks = [ { unit = \"a\" } ]\nqueue = \"Net 1\"\n"))

suite "braces":
  test "expand":
    check expandBraces("a{b,c}d") == @["abd", "acd"]
    check expandBraces("{x,y}/{1,2}") == @["x/1", "x/2", "y/1", "y/2"]
    check expandBraces("a{b,c{d,e}}") == @["ab", "acd", "ace"]
    check expandBraces("plain") == @["plain"]

suite "retention":
  let zone = utc()
  proc snap(s: string): Snap = Snap(name: s, created: parse(s, "yyyyMMdd-HHmm", zone).toTime)
  test "hourly and daily":
    var snaps: seq[Snap]
    # every hour for 5 days
    var t = parse("20260901-0000", "yyyyMMdd-HHmm", zone).toTime
    for i in 0 ..< 120:
      snaps.add Snap(name: t.inZone(zone).format("yyyyMMdd-HHmm"), created: t)
      t = t + initDuration(hours = 1)
    let kept = keepSet(snaps, Keep(hourly: 24, daily: 3), zone)
    # 24 newest hours (day 5) + newest of days 5, 4, 3 (day 5's is already counted)
    check kept.len == 24 + 2
    check "20260905-2300" in kept
    check "20260904-2300" in kept
    check "20260903-2300" in kept
    check "20260902-2300" notin kept
  test "newest always kept":
    let kept = keepSet(@[snap("20260101-0000"), snap("20260102-0000")], Keep(last: 0, yearly: 0, daily: 0, hourly: 0, weekly: 1), zone)
    check kept == toHashSet(["20260102-0000"])
  test "weekly uses iso weeks":
    # Sun 2026-09-20 and Mon 2026-09-21 are different ISO weeks
    let kept = keepSet(@[snap("20260920-1200"), snap("20260919-1200"), snap("20260921-1200")], Keep(weekly: 2), zone)
    check kept == toHashSet(["20260921-1200", "20260920-1200"])
  test "order independent of names":
    # a repeated local hour (DST): creation time decides, not the name
    let a = Snap(name: "x-0200-first", created: fromUnix(1000))
    let b = Snap(name: "x-0200-second", created: fromUnix(5000))
    check keepSet(@[b, a], Keep(last: 1), zone) == toHashSet(["x-0200-second"])

suite "examples":
  # every example parses (its user is this one: the configs name a real account)
  for f in ["workstation", "nas", "vps"]:
    test f:
      let text = readFile(currentSourcePath.parentDir.parentDir / "examples" / f & ".toml")
      let c = parseConfig(text.replace("\"alice\"", "\"" & getEnv("USER") & "\""), "/etc/keeper/keeper.toml")
      check c.jobs.len > 5
