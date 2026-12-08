import std/[unittest, posix, strutils, os, monotimes, times]
import runner

let logPath = getTempDir() / "keeper-trunner.log"
let logFd = posix.open(logPath.cstring, O_WRONLY or O_CREAT or O_TRUNC or O_APPEND, 0o644)
let r = newRunner(logFd)

suite "runner":
  test "exit codes and capture":
    check r.run(cmd("true")).code == 0
    check r.run(cmd("false")).code == 1
    let o = r.run(Cmd(argv: @["sh", "-c", "echo out; echo err >&2; exit 3"], capture: true))
    check o.code == 3
    check o.output == "out\n"
    check "err" in readFile(logPath)
  test "tee: output lands in the log and is returned":
    let o = r.run(Cmd(argv: @["sh", "-c", "echo first; echo second"], tee: true))
    check o.output == "first\nsecond\n"
    check readFile(logPath).endsWith("first\nsecond\n" & readFile(logPath).split("second\n")[^1])
    check "first\nsecond\n" in readFile(logPath)
  test "stdin is /dev/null":
    let o = r.run(Cmd(argv: @["cat"], capture: true, timeout: 5))
    check o.code == 0 and o.output == "" and not o.timedOut
  test "stdin data":
    let o = r.run(Cmd(argv: @["cat"], capture: true, stdinData: "secret\n"))
    check o.output == "secret\n"
  test "large stdin does not block":
    let big = "x".repeat(200_000) & "\n"
    let o = r.run(Cmd(argv: @["wc", "-c"], capture: true, stdinData: big, timeout: 10))
    check o.output.strip == $big.len
  test "clean environment":
    putEnv("RESTIC_PASSWORD", "leak")
    let o = r.run(Cmd(argv: @["env"], capture: true, env: @[("X", "1")]))
    check "RESTIC_PASSWORD" notin o.output
    check "X=1" in o.output and "LC_ALL=C" in o.output
  test "timeout kills the whole group":
    let marker = getTempDir() / "keeper-trunner-child"
    removeFile(marker)
    let start = getMonoTime()
    # the grandchild would create the marker after 3s if it survived
    let o = r.run(Cmd(argv: @["sh", "-c", "(sleep 3; touch " & marker & ") & sleep 30"], timeout: 1))
    check o.timedOut
    check (getMonoTime() - start).inSeconds < 5
    sleep 3500
    check not fileExists(marker)
  test "missing command":
    check r.run(cmd("no-such-tool-keeper")).code == 127
  test "dry-run skips mutating commands only":
    let d = newRunner(logFd, dryRun = true)
    check d.run(Cmd(argv: @["false"], mutating: true)).code == 0
    check d.query(@["echo", "hi"]).output == "hi\n"
  test "runAll: at most `limit` at a time, outcomes in order, stderr on request":
    let start = getMonoTime()
    var cmds: seq[Cmd]
    for i in 1 .. 4: cmds.add Cmd(argv: @["sh", "-c", "sleep 1; echo " & $i], capture: true, timeout: 10)
    cmds.add Cmd(argv: @["sh", "-c", "echo oops >&2; exit 2"], capture: true, stderrToo: true)
    let outs = r.runAll(cmds, limit = 2)
    let took = (getMonoTime() - start).inMilliseconds
    check took >= 2000 and took < 3500   # two rounds of two, the fifth fits in the second
    check outs.len == 5
    for i in 0 .. 3: check outs[i].output == $(i + 1) & "\n"
    check outs[4].code == 2 and outs[4].output == "oops\n"
