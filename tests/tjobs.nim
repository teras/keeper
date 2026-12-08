## Runs real restic against a local repo in a temp dir. No root needed.
import std/[unittest, os, json, strutils, osproc, times]
import config, jobs, state, canary, sys, engines/command, engines/restic

let base = getTempDir() / "keeper-tjobs"
removeDir(base)
createDir(base / "src/sub")
writeFile(base / "src/sub/file.txt", "hello")
createDir(base / "src/node_modules")
createDir(base / "incoming")
writeFile(base / "incoming/backup-1.tar", "one")
writeFile(base / "src/node_modules/junk", "junk")
writeFile(base / "pw", "test-password\n")
setFilePermissions(base / "pw", {fpUserRead, fpUserWrite})
doAssert execCmd("restic init -q -r " & base / "repo" & " --password-file " & base / "pw") == 0

let toml = """
host = "testhost"
user = "$1"
state_dir = "$2/state"
cache_dir = "$2/cache"

[keep.k]
last = 2

[excludes.x]
patterns = ["node_modules"]

[[job]]
name = "bk"
engine = "restic"
source = ["$2/src"]
excludes = "x"
repo = "$2/repo"
password = "$2/pw"
every = "1h"

[[job]]
name = "mt"
engine = "maintain"
repo = "$2/repo"
password = "$2/pw"
forget = [ { host = "testhost", tag = "bk", keep = "k" } ]
prune = true
check = "1/3"
restore_test = "1w"
every = "1d"
at = "04:00"

[[job]]
name = "dk"
engine = "disk"
path = "$2"
every = "15m"
warn = "99%"

[[job]]
name = "cp"
engine = "command"
source = "$2/src"
prefix = "cp"
dest = "$2/copies"
run = "cp -a $2/src/. \"$$1\""
keep = { last = 2 }
every = "1h"

[[job]]
name = "cpbad"
engine = "command"
source = "$2/src"
prefix = "bad"
dest = "$2/copies"
run = "echo half > \"$$1/x\"; exit 3"
keep = { last = 1 }
every = "1h"

[[job]]
name = "fresh"
engine = "restic"
source = ["$2/incoming"]
repo = "$2/repo"
password = "$2/pw"
source_max_age = "1d"
every = "1h"

[[job]]
name = "ck"
engine = "check"
every = "5m"
checks = [
  { name = "fine", command = "echo all good" },
  { name = "meh", command = "echo half full; exit 1" },
  { name = "down", command = "echo it is down; exit 2", critical = true },
  { name = "soft", command = "exit 3" },
  { name = "slow", command = "sleep 30", timeout = "1s" },
  { tcp = "127.0.0.1:1" },
  { unit = "no-such-unit-keeper" },
]

[[job]]
name = "ckq"
engine = "check"
every = "5m"
queue = "q"
checks = [ { name = "t", command = "true" } ]

[[job]]
name = "fromcp"
engine = "restic"
from = "cp"
source = ["$2/src/sub"]
repo = "$2/repo"
password = "$2/pw"
every = "1d"
at = "05:00"
""" % [getEnv("USER"), base]
let cfg = parseConfig(toml, base / "keeper.toml")

proc snapshotsCount(): int =
  let (o, code) = execCmdEx("restic -q -r " & base / "repo" & " --password-file " & base / "pw" & " snapshots --json")
  doAssert code == 0, o
  parseJson(o).len

suite "restic + maintain":
  test "backup":
    for i in 0 ..< 3:
      let r = execute(cfg, cfg.jobByName("bk"))
      check r.result == "ok"
    check snapshotsCount() == 3
    check fileExists(base / "src" / CanaryName)
    let st = cfg.loadState("bk")
    check st.state == "ok"
    check st.history.len == 3
    check st.lastOk.len > 0
    check st.stats{"snapshot"}.getStr.len == 8
    let (ls, _) = execCmdEx("restic -q -r " & base / "repo" & " --password-file " & base / "pw" & " ls latest")
    check "file.txt" in ls
    check "node_modules" notin ls
  test "maintain":
    let r = execute(cfg, cfg.jobByName("mt"))
    check r.result == "ok"
    check r.message == ""
    check snapshotsCount() == 2
    let st = cfg.loadState("mt")
    check st.data{"check_next"}.getInt == 2
    check st.data{"restore_tested"}.getBiggestInt > 0
    let status = parseFile(cfg.statusFile)
    check status["jobs"].len == 9
    check "data" notin status["jobs"][0]
  test "restore test catches a broken canary":
    writeFile(base / "src" / CanaryName, "garbage\n")
    # back up the garbage without rewriting the canary: restic directly
    doAssert execCmd("restic -q -r " & base / "repo" & " --password-file " & base / "pw" &
                     " backup --host testhost --tag bk " & base / "src") == 0
    var st = cfg.loadState("mt")
    st.data["restore_tested"] = %0
    cfg.saveState(st)
    let r = execute(cfg, cfg.jobByName("mt"))
    check r.result == "failed"
    check "not a canary" in r.message
  test "wrong password fails, no prompt":
    writeFile(base / "pw", "wrong\n")
    let r = execute(cfg, cfg.jobByName("bk"))
    check r.result == "failed"
    writeFile(base / "pw", "test-password\n")
  test "a run that died is recorded as interrupted":
    var st = cfg.loadState("bk")
    st.state = "running"
    st.runningSince = "2026-01-01T00:00:00+01:00"
    cfg.saveState(st)
    let r = execute(cfg, cfg.jobByName("bk"))
    check r.result == "ok"
    st = cfg.loadState("bk")
    check st.history[^2].result == "interrupted"
    check st.history[^1].result == "ok"
  test "disk":
    let r = execute(cfg, cfg.jobByName("dk"))
    check r.result in ["ok", "warning"]
    let st = cfg.loadState("dk")
    check st.stats{"used"}.getFloat > 0
    check st.data{"samples"}.len == 1
    check parseFile(cfg.statusFile)["disks"].len == 1
  test "heavy jobs wait for their queue, light ones do not":
    # someone else holds the queue for 3 seconds
    let holder = startProcess("flock", args = [cfg.lockFile("queue-backup"), "sleep", "3"], options = {poUsePath})
    sleep 500
    let t0 = epochTime()
    check execute(cfg, cfg.jobByName("dk")).result in ["ok", "warning"]
    check epochTime() - t0 < 2
    let r = execute(cfg, cfg.jobByName("bk"))
    check r.result == "ok"
    check epochTime() - t0 >= 2
    discard holder.waitForExit
    holder.close
    let st = cfg.loadState("bk")
    check st.waitingFor == ""
    check st.history[^1].duration < 2   # the wait is not part of the run
    check holder(cfg.lockFile("queue-backup")) == "bk"
  test "queues are independent":
    let holder = startProcess("flock", args = [cfg.lockFile("queue-backup"), "sleep", "2"], options = {poUsePath})
    sleep 300
    let t0 = epochTime()
    check execute(cfg, cfg.jobByName("ckq")).result == "ok"   # another queue: no wait
    check epochTime() - t0 < 1
    discard holder.waitForExit
    holder.close
    let holder2 = startProcess("flock", args = [cfg.lockFile("queue-q"), "sleep", "2"], options = {poUsePath})
    sleep 300
    let t1 = epochTime()
    check execute(cfg, cfg.jobByName("ckq")).result == "ok"   # its own queue: waits
    check epochTime() - t1 >= 1
    discard holder2.waitForExit
    holder2.close
  test "check: parallel, worst first, one timeout does not hold the others":
    let t0 = epochTime()
    let r = execute(cfg, cfg.jobByName("ck"))
    check epochTime() - t0 < 6
    check r.result == "failed"                   # a critical check failed
    check r.message.startsWith("down: it is down; ")
    for part in ["soft: exit 3", "slow: no result in 1s", "127.0.0.1:1: connection refused",
                 "no-such-unit-keeper: no such unit", "meh: half full"]:
      check part in r.message
    check r.message.endsWith("meh: half full")   # warnings last
    check "fine" notin r.message
    let st = cfg.loadState("ck")
    check st.stats{"checks"}.len == 7
  test "a run killed while waiting for the host is not recorded":
    var st = cfg.loadState("bk")
    let runs = st.history.len
    st.state = "running"
    st.runningSince = "2026-01-01T00:00:00+01:00"
    st.waitingFor = "mt"
    cfg.saveState(st)
    check execute(cfg, cfg.jobByName("bk")).result == "ok"
    st = cfg.loadState("bk")
    check st.history.len == runs + 1
    check st.history[^1].result == "ok"
  test "command: a copy, its canary, retention":
    createDir(base / "copies")
    for i, old in ["cp-20260101-0000", "cp-20260102-0000"]:
      createDir(base / "copies" / old)
      setLastModificationTime(base / "copies" / old, getTime() - initDuration(days = 10 - i))
    createDir(base / "copies/cp-notmine")
    let r = execute(cfg, cfg.jobByName("cp"))
    check r.result == "ok"
    let latest = latestCopy(cfg.jobByName("cp"))
    check latest.name == r.message
    let copy = base / "copies" / latest.name
    check readFile(copy / "sub/file.txt") == "hello"
    check fileExists(copy / "sub" / CanaryName)          # where `fromcp` reads it
    check not dirExists(base / "copies/cp-20260101-0000")  # the oldest, beyond keep
    check dirExists(base / "copies/cp-20260102-0000")
    check dirExists(base / "copies/cp-notmine")
    check cfg.loadState("cp").stats{"count"}.getInt == 2
  test "command: a failed copy leaves nothing behind":
    let r = execute(cfg, cfg.jobByName("cpbad"))
    check r.result == "failed"
    var left: seq[string]
    for kind, path in walkDir(base / "copies"):
      if "bad" in path.extractFilename: left.add path
    check left.len == 0
  test "logs":
    var n = 0
    for f in walkFiles(cfg.logDir("bk") / "*.log"): inc n
    check n >= 4

suite "source_max_age":
  test "files that stopped coming turn the backup red":
    check execute(cfg, cfg.jobByName("fresh")).result == "ok"
    let old = getTime() - initDuration(days = 2)
    setLastModificationTime(base / "incoming/backup-1.tar", old)
    let r = execute(cfg, cfg.jobByName("fresh"))
    check r.result == "failed"
    check "newest file is 48h old" in r.message   # the canary written meanwhile does not count
    writeFile(base / "incoming/backup-2.tar", "two")
    check execute(cfg, cfg.jobByName("fresh")).result == "ok"

suite "from: what is bound":
  test "only the job's sources, each at its place":
    check snapshotBinds("/home", "/b/@home-1", @["/home/alice"]) == @[("/b/@home-1/alice", "/home/alice")]
    check snapshotBinds("/home", "/b/@home-1", @["/home"]) == @[("/b/@home-1", "/home")]
    # a snapshot of /: keeper's own state under /var/lib stays live
    check snapshotBinds("/", "/b/@-1", @["/etc", "/usr/local", "/var/lib/bluetooth"]) ==
          @[("/b/@-1/etc", "/etc"), ("/b/@-1/usr/local", "/usr/local"), ("/b/@-1/var/lib/bluetooth", "/var/lib/bluetooth")]

  test "what restic needs to reach the repo stays live under a bound /etc":
    # a snapshot's resolv.conf may name a DNS server that is gone
    check liveOverlays(snapshotBinds("/", "/b/@-1", @["/etc", "/usr/local"])) == @LiveSystem
    check liveOverlays(snapshotBinds("/", "/b/@-1", @["/"])) == @LiveSystem
    check liveOverlays(snapshotBinds("/", "/b/@-1", @["/etc/ssl"])) == @["/etc/ssl"]
    check liveOverlays(snapshotBinds("/home", "/b/@home-1", @["/home"])).len == 0
    check liveOverlays(snapshotBinds("/", "/b/@-1", @["/etcetera"])).len == 0
