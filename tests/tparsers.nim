import std/[unittest, times, strutils, json, os]
import config, systemd, canary, push, sys, state
import engines/[btrfs, disk, snapnames, resticlib, maintain, smart]

suite "btrfs":
  test "subvolume show":
    let output = """
/mnt/backup/snapshots/auto/@home-20260101-1200
	Name: 			@home-20260101-1200
	UUID: 			5c1d7f43-6a8b-e449-a9a8-0b4a9f0c7e11
	Parent UUID: 		0d8e7b3a-1f7e-4c4d-9a1e-44aa2d1e0f10
	Received UUID: 		-
	Creation time: 		2026-01-01 12:00:00 +0100
	Subvolume ID: 		1234
	Flags: 			readonly
"""
    let i = parseSubvolShow(output)
    check i.ok and i.readonly and i.snapshot
    check i.created == parse("2026-01-01 11:00:00", "yyyy-MM-dd HH:mm:ss", utc()).toTime
  test "a plain subvolume is not a snapshot":
    let i = parseSubvolShow("\tParent UUID: \t-\n\tCreation time: 2026-01-01 12:00:00 +0100\n\tFlags: -\n")
    check i.ok and not i.readonly and not i.snapshot
  test "names":
    check isSnapName("@home", "@home-20260101-1200")
    check not isSnapName("@", "@home-20260101-1200")
    check isSnapName("@", "@-20260101-1200")
    check not isSnapName("@home", "@home-20260101-1200.old")
    check not isSnapName("@home", "@home-2026092-0900")

suite "disk":
  test "ctime":
    check parseCTime("Sun Jan  4 04:00:00 2026") == parse("2026-01-04 04:00:00", "yyyy-MM-dd HH:mm:ss", local()).toTime
    check parseCTime("Mon Jan  5 04:00:00 2026").local.monthday == 5
  test "zfs scan":
    check zfsScanTime("scan: scrub repaired 0B in 04:00:00 with 0 errors on Sun Jan  4 04:00:00 2026") ==
          parseCTime("Sun Jan  4 04:00:00 2026").isoTime
    check zfsScanTime("scan: scrub in progress since Thu Oct  1 03:00:01 2026") ==
          parseCTime("Thu Oct  1 03:00:01 2026").isoTime
    check zfsScanTime("scan: none requested") == ""
  test "trend":
    let now = 1_000_000_000'i64
    var s = newJArray()
    for d in 0 .. 6: s.add %*[now - (6 - d) * 86400, 0.5 + d.float * 0.01]
    check abs(trendPerDay(s, now) - 0.01) < 1e-9
  test "no trend from a few hours of samples":
    let now = 1_000_000_000'i64
    var s = newJArray()
    for h in 0 .. 5: s.add %*[now - (5 - h) * 3600, 0.4 + h.float * 0.01]
    check trendPerDay(s, now) == 0
  test "one-off jumps do not make a trend":
    # a week of hourly samples, flat but for a first backup (+4%) and a cleanup (-3%)
    let now = 1_000_000_000'i64
    var s = newJArray()
    for h in 0 .. 7 * 24:
      let t = now - (7 * 24 - h) * 3600
      s.add %*[t, 0.75 + (if h >= 60: 0.04 else: 0.0) - (if h >= 130: 0.03 else: 0.0)]
    check abs(trendPerDay(s, now)) < 1e-9
  test "a nightly growth is a trend":
    # +1% every night at the same hour, flat in between
    let now = 1_000_000_000'i64
    var s = newJArray()
    for h in 0 .. 7 * 24:
      s.add %*[now - (7 * 24 - h) * 3600, 0.5 + float((h + 5) div 24) * 0.01]
    check abs(trendPerDay(s, now) - 0.01) < 1e-9
  test "days the host was off are bridged":
    let now = 1_000_000_000'i64
    var s = newJArray()
    for d in [0, 1, 4, 5, 6]:   # off on days 2 and 3
      s.add %*[now - (6 - d) * 86400, 0.5 + d.float * 0.01]
    check abs(trendPerDay(s, now) - 0.01) < 1e-9

suite "restic":
  test "time":
    check parseResticTime("2026-01-01T12:00:00.123456789+01:00") == parse("2026-01-01 11:00:00", "yyyy-MM-dd HH:mm:ss", utc()).toTime
    check parseResticTime("2026-01-01T12:00:00Z") == parse("2026-01-01 12:00:00", "yyyy-MM-dd HH:mm:ss", utc()).toTime
  test "keep args":
    check keepArgs(Keep(hourly: 48, withinDaily: "30d")) == @["--keep-hourly", "48", "--keep-within-daily", "30d"]
  test "exit error":
    check exitError("{\"message_type\":\"status\"}\nrclone: ERROR : 503\n" &
      "{\"message_type\":\"exit_error\",\"code\":1,\"message\":\"unable to create lock in backend\"}") ==
      "unable to create lock in backend"
    check exitError("{\"message_type\":\"summary\"}") == ""
  test "biggest files":
    check biggestFiles("100 /a\n5368709120 /m/x.gguf\n2048 /b c\n\n", n = 2) == "/m/x.gguf (5GiB), /b c (2KiB)"
    check biggestFiles("") == ""

suite "canary":
  test "roundtrip":
    let t = getTime()
    let c = canaryContent(t)
    check verifyCanary(c, t + initDuration(minutes = 30)) == ""
    check "stale" in verifyCanary(c, t + initDuration(days = 3))
    check "newer" in verifyCanary(c, t - initDuration(hours = 1))
    check "corrupt" in verifyCanary(c.replace("keeper-canary v1 ", "keeper-canary v1 1"), t)

const exampleToml = staticRead("../examples/workstation.toml")

suite "systemd":
  let cfg = parseConfig(exampleToml.replace("\"alice\"", "\"" & getEnv("USER") & "\""),
                        "/etc/keeper/keeper.toml")
  test "calendar":
    check cfg.jobByName("disk-home").onCalendar == "*-*-* *:00/15:00"
    check cfg.jobByName("snap-home").onCalendar == "*-*-* *:00:00"
    check cfg.jobByName("projects-b2").onCalendar == "*-*-* 17:00:00"
  test "units":
    let s = cfg.serviceUnit(cfg.jobByName("home-nas"))
    check s.startsWith(Marker)
    check "ExecStart=/usr/local/bin/keeper run --config /etc/keeper/keeper.toml home-nas" in s
    check "After=network-online.target" in s
    check "Restart=" notin s
    let t = cfg.jobByName("projects-b2").timerUnit
    check "Persistent=true" in t and "RandomizedDelaySec=10m" in t
    check "RandomizedDelaySec" notin cfg.jobByName("snap-home").timerUnit
  test "polkit":
    let p = cfg.polkitRule
    check ("subject.user == \"" & getEnv("USER") & "\"") in p
    check "/^keeper@[a-z0-9_-]+\\.service$/" in p
  test "push to a remembered address":
    let plain = cfg.sftpArgs
    check plain[^1] == "alice@vps.example.org" and "HostKeyAlias=vps.example.org" notin plain
    let a = cfg.sftpArgs("203.0.113.7")
    check a[^1] == "alice@203.0.113.7"
    check "HostKeyAlias=[vps.example.org]:2222" in a   # the key is still checked as the VPS's, as known_hosts has it
    check a[a.find("-P") + 1] == "2222"

suite "repair":
  test "damaged packs from check output":
    let output = """
error: load <data/3fa2b1c4d5>: Load(<data/3fa2b1c4d5>, 0, 0) returned error
pack 9e8d7c6b5a4f: not referenced in any index
Pack ID does not match, want 3fa2b1c4, got 11111111
pack 9e8d7c6b5a4f: does not exist
"""
    check damagedPacks(output) == @["3fa2b1c4d5", "9e8d7c6b5a4f"]

suite "rclone":
  test "version":
    check rcloneVersionOk("rclone v1.75.1\n- os/version: arch")
    check rcloneVersionOk("rclone v1.70.0")
    check not rcloneVersionOk("rclone v1.69.3")
    check not rcloneVersionOk("rclone v1.60.1-DEV")
    check rcloneVersionOk("rclone v2.0.0")
    check not rcloneVersionOk("garbage")

suite "users":
  test "passwd entry":
    let text = "root:x:0:0::/root:/bin/bash\nalice:x:1000:1000:Alice A:/home/alice:/bin/zsh\n"
    let (found, u) = parsePasswd(text, "alice")
    check found
    check u.uid.int == 1000 and u.gid.int == 1000 and u.home == "/home/alice"
    check not parsePasswd(text, "ali")[0]
    check not parsePasswd("broken:x:1000\n", "broken")[0]

suite "smart":
  proc sample(name: string): JsonNode = parseFile(currentSourcePath().parentDir / "smart" / name & ".json")
  proc setRaw(d: JsonNode, id, value: int) =
    for a in d["ata_smart_attributes"]["table"]:
      if a["id"].getInt == id: a["raw"]["value"] = %value
  let t0 = 1_000_000_000'i64
  test "healthy disks as they are today":
    for name in ["ocz", "wd", "nvme"]:
      var base = newJObject()
      let a = assess(sample(name), base, t0)
      check a.problems.len == 0 and a.warnings.len == 0 and not a.asleep
  test "the OCZ's old reallocated sectors are the baseline, a new one is a problem":
    var base = newJObject()
    let d = sample("ocz")
    discard assess(d, base, t0)
    check base["counters"]["reallocated"].getInt == 5
    d.setRaw(5, 7)
    let a = assess(d, base, t0 + 3600)
    check a.label == "sdc (OCZ-VERTEX4 OCZ-0000TEST0000000A)"
    check a.problems.len == 1 and "reallocated sectors 5 → 7" in a.problems[0]
    # still reported a day later, accepted after RiseHold
    check assess(d, base, t0 + 86400).problems.len == 1
    check assess(d, base, t0 + 3600 + RiseHold).problems.len == 0
    check base["counters"]["reallocated"].getInt == 7
    check assess(d, base, t0 + 2 * RiseHold).problems.len == 0
  test "rising again restarts the hold":
    var base = newJObject()
    let d = sample("ocz")
    discard assess(d, base, t0)
    d.setRaw(5, 6)
    discard assess(d, base, t0 + 10)
    d.setRaw(5, 9)
    discard assess(d, base, t0 + RiseHold - 10)
    let a = assess(d, base, t0 + RiseHold + 10)
    check a.problems.len == 1 and "5 → 9" in a.problems[0]
  test "CRC errors that rise are a warning (a cable)":
    var base = newJObject()
    let d = sample("wd")
    discard assess(d, base, t0)
    d.setRaw(199, 3)
    let a = assess(d, base, t0 + 60)
    check a.problems.len == 0 and a.warnings.len == 1 and "CRC errors 0 → 3" in a.warnings[0]
  test "pending sectors are a problem from the first sight":
    var base = newJObject()
    let d = sample("wd")
    d.setRaw(197, 2)
    check assess(d, base, t0).problems == @["2 pending sectors"]
  test "a failed self-test, a failed verdict":
    var base = newJObject()
    let d = sample("wd")
    d["ata_smart_self_test_log"]["standard"]["table"][0]["status"] =
      %*{"value": 121, "string": "Completed: read failure", "passed": false}
    d["smart_status"]["passed"] = %false
    let a = assess(d, base, t0)
    check "last self-test: Completed: read failure" in a.problems
    check "SMART overall health: FAILED" in a.problems
  test "an aborted self-test is not a failure":
    var base = newJObject()
    let d = sample("wd")
    d["ata_smart_self_test_log"]["standard"]["table"][0]["status"] = %*{"value": 16, "string": "Aborted by host"}
    check assess(d, base, t0).problems.len == 0
  test "NVMe":
    var base = newJObject()
    let d = sample("nvme")
    discard assess(d, base, t0)
    let n = d["nvme_smart_health_information_log"]
    n["media_errors"] = %1
    n["available_spare"] = %5
    n["percentage_used"] = %93
    let a = assess(d, base, t0 + 60)
    check a.problems.len == 2 and a.warnings == @["wear 93%"]
  test "a sleeping disk is left alone; an unreadable one is a warning":
    var base = newJObject()
    let sleeping = %*{"smartctl": {"exit_status": 2, "messages": [{"string": "Device is in STANDBY mode, exit(2)", "severity": "information"}]},
                      "device": {"name": "/dev/sdb"}}
    let a = assess(sleeping, base, t0)
    check a.asleep and a.problems.len == 0 and a.warnings.len == 0
    let broken = %*{"smartctl": {"exit_status": 2, "messages": [{"string": "Unknown USB bridge", "severity": "error"}]},
                    "device": {"name": "/dev/sde"}}
    check assess(broken, base, t0).warnings == @["cannot read SMART: Unknown USB bridge"]
