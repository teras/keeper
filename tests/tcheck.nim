## The check engine's judgements, from canned tool output.
import std/[unittest, json, times, strutils]
import config, runner, engines/check

let now = fromUnix(1_790_000_000)

proc unit(name = "caddy", critical = false): Check =
  Check(kind: ckUnit, name: name, target: name & ".service", critical: critical, timeout: 10)

proc show(active, sub: string, restarts = 0, res = "success", since = 1_790_000_000 - 720): Outcome =
  Outcome(code: 0, output: "LoadState=loaded\nActiveState=" & active & "\nSubState=" & sub &
          "\nResult=" & res & "\nNRestarts=" & $restarts & "\nStateChangeTimestamp=@" & $since & "\n")

suite "unit":
  test "active is fine, the first time sets the baseline":
    let r = newJObject()
    check judgeUnit(unit(), show("active", "running", 3), r, now).verdict == vOk
    check r["caddy"].getInt == 3
  test "a restart since the last run is a warning":
    let r = %*{"caddy": 3}
    let f = judgeUnit(unit(), show("active", "running", 5), r, now)
    check f.verdict == vWarn and f.message == "restarted 2 times since the last check"
    check judgeUnit(unit(), show("active", "running", 5), r, now).verdict == vOk
  test "a count that went down (the unit was restarted by hand) is a new baseline":
    let r = %*{"caddy": 5}
    check judgeUnit(unit(), show("active", "running", 0), r, now).verdict == vOk
    check r["caddy"].getInt == 0
  test "down":
    let f = judgeUnit(unit(), show("failed", "failed", 0, "exit-code"), newJObject(), now)
    check f.verdict == vFail and f.message == "failed, exit-code for 12m"
    let g = judgeUnit(unit(), show("activating", "auto-restart"), newJObject(), now)
    check g.message == "activating (auto-restart) for 12m"
  test "unknown unit, no bus":
    let o = Outcome(code: 0, output: "LoadState=not-found\nActiveState=inactive\n")
    check judgeUnit(unit(), o, newJObject(), now).message == "no such unit"
    let e = Outcome(code: 1, output: "Failed to connect to bus: No medium found\n")
    check judgeUnit(unit(), e, newJObject(), now).message == "Failed to connect to bus: No medium found"

suite "http":
  let c = Check(kind: ckHttp, name: "example.org", target: "https://example.org/", timeout: 10, contains: "Example Domain")
  test "status and text":
    check judgeHttp(c, Outcome(code: 0, output: "<h1>Example Domain</h1>\n@@keeper-http-status@@200")).verdict == vOk
    check judgeHttp(c, Outcome(code: 0, output: "x\n@@keeper-http-status@@502")).message == "HTTP 502"
    check judgeHttp(c, Outcome(code: 0, output: "oops\n@@keeper-http-status@@200")).message ==
      "\"Example Domain\" not on the page (HTTP 200)"
    var e = c
    e.status = 301
    check judgeHttp(e, Outcome(code: 0, output: "\n@@keeper-http-status@@200")).message == "HTTP 200, expected 301"
  test "curl errors":
    check judgeHttp(c, Outcome(code: 28, output: "curl: (28) Operation timed out")).message == "no answer in 10s"
    check judgeHttp(c, Outcome(code: 60, output: "curl: (60) SSL certificate problem: certificate has expired\n")).message ==
      "SSL certificate problem: certificate has expired"

suite "tls":
  test "why a handshake failed":
    check tlsError("depth=0 CN=mail.example.org\nverify error:num=62:hostname mismatch\n40:error:0A000086:SSL") ==
      "certificate: hostname mismatch"
    check tlsError("40F4:error:8000006F:system library:BIO_connect:Connection refused:crypto/bio") ==
      "connection refused"
    check tlsError("something else") == "TLS handshake failed"
  test "certificate dates":
    check parseNotAfter("notAfter=Jan  1 00:00:00 2030 GMT\n") == parse("2030-01-01 00:00:00", "yyyy-MM-dd HH:mm:ss", utc()).toTime
    let c = Check(kind: ckTls, name: "mx", certDays: 14)
    check certFinding(c, now + initDuration(days = 30), now).verdict == vOk
    let soon = certFinding(c, now + initDuration(days = 5), now)
    check soon.verdict == vWarn and soon.message.startsWith("certificate expires in 5d")
    check certFinding(c, now - initDuration(days = 1), now).verdict == vFail
  test "server certificate":
    let txt = "CONNECTED\n-----BEGIN CERTIFICATE-----\nAAA\n-----END CERTIFICATE-----\n---\n-----BEGIN CERTIFICATE-----\nBBB\n-----END CERTIFICATE-----\n"
    check serverCert(txt) == "-----BEGIN CERTIFICATE-----\nAAA\n-----END CERTIFICATE-----\n"

suite "command and tcp":
  let c = Check(kind: ckCommand, name: "q", timeout: 60)
  test "exit codes":
    check judgeCommand(c, Outcome(code: 0, output: "fine\n")).verdict == vOk
    check judgeCommand(c, Outcome(code: 1, output: "\n  queue 40\n")).message == "queue 40"
    check judgeCommand(c, Outcome(code: 7, output: "")).message == "exit 7"
    check judgeCommand(c, Outcome(code: 143, timedOut: true)).message == "no result in 60s"
  test "tcp":
    let t = Check(kind: ckTcp, name: "p", target: "127.0.0.1:1", timeout: 10)
    check judgeTcp(t, Outcome(code: 1, output: "bash: connect: Connection refused\nbash: line 1: /dev/tcp/127.0.0.1/1: Connection refused\n")).message ==
      "connection refused"

suite "failed units":
  test "own and ignored units are left out":
    let o = "lxcfs.service loaded failed failed FUSE\nkeeper@x.service loaded failed failed k\nfoo.service loaded failed failed Foo\n"
    check failedUnitNames(o, @["lxcfs.*"]) == @["foo.service"]
  test "why and since when":
    let f = judgeFailed("Id=foo.service\nResult=exit-code\nStateChangeTimestamp=@" & $(1_790_000_000 - 3 * 86400) & "\n", now)
    check f.len == 1 and f[0].verdict == vWarn and f[0].message == "failed (exit-code) for 3d"
    let g = judgeFailed("Id=foo.service\nResult=exit-code\n", now, critical = true)
    check g[0].verdict == vFail and g[0].critical
    check summarize(g, 1).result == "failed"

suite "kernel errors":
  proc entry(msg: string, ago: int64): string =
    $ %*{"MESSAGE": msg, "__REALTIME_TIMESTAMP": $((1_790_000_000 - ago) * 1_000_000)}
  let t = 1_790_000_000'i64
  test "nothing, or only ignored":
    check judgeKernel("", @[], 3600, now, newJObject()).verdict == vOk
    let m = newJObject()
    check judgeKernel(entry("Bluetooth: hci0: unexpected event 0xff", 60), @["unexpected event"], 3600, now, m).verdict == vOk
    check m{"checked"}.getBiggestInt == t and m{"newest"} == nil
  test "the newest one and how many":
    let o = entry("amdgpu 0000:03:00.0: ring gfx_0.0.0 timeout", 1200) & "\n" &
            entry("net0: link reset after a timeout reading a PTM register", 60) & "\n" &
            entry("INFO: task kworker/u128:0 blocked in I/O wait for more than 122 seconds.", 1800) & "\n"
    let f = judgeKernel(o, @["PTM register"], 3600, now, newJObject())
    check f.verdict == vWarn and not f.critical
    check f.message == "2 errors, the last at " & clock(fromUnix(t - 1200), now) & ": amdgpu 0000:03:00.0: ring gfx_0.0.0 timeout"
    check judgeKernel(o, @[], 3600, now, newJObject(), critical = true).verdict == vFail
  test "reported from when it was first seen, not from when it happened":
    # logged just before the host went off for the night; seen at the next boot, 11 hours later
    let o = entry("amdgpu 0000:03:00.0: ring gfx_0.0.0 timeout", 11 * 3600)
    var m = %*{"checked": t - 11 * 3600 - 120}
    check kernelSince(m, 3600, now).toUnix == t - 11 * 3600 - 180   # back to the last run
    let f = judgeKernel(o, @[], 3600, now, m)
    check f.verdict == vWarn and f.message == "1 error, the last at " & clock(fromUnix(t - 11 * 3600), now) & ": amdgpu 0000:03:00.0: ring gfx_0.0.0 timeout"
    check m{"newest"}.getBiggestInt == t - 11 * 3600 and m{"seen"}.getBiggestInt == t
    # 50 minutes later: still reported, and still read from far enough back to find it
    let later = fromUnix(t + 50 * 60)
    check kernelSince(m, 3600, later).toUnix == t - 11 * 3600
    check judgeKernel(o, @[], 3600, later, m).verdict == vWarn
    # an hour after it was seen: over
    let over = fromUnix(t + 3600)
    check kernelSince(m, 3600, over).toUnix == t      # within, from the run 10 minutes before
    check judgeKernel(o, @[], 3600, over, m).verdict == vOk
  test "a new error while one is reported renews the time":
    var m = %*{"checked": t - 300, "newest": t - 1800, "seen": t - 1800}
    let o = entry("old", 1800) & "\n" & entry("new", 30)
    check judgeKernel(o, @[], 3600, now, m).message == "2 errors, the last at " & clock(fromUnix(t - 30), now) & ": new"
    check m{"newest"}.getBiggestInt == t - 30 and m{"seen"}.getBiggestInt == t
  test "an error ignored later is not reported any more":
    var m = %*{"checked": t - 300, "newest": t - 7200, "seen": t - 600}
    check kernelSince(m, 3600, now).toUnix == t - 7200
    check judgeKernel(entry("noise", 7200), @["noise"], 3600, now, m).verdict == vOk
  test "warnings too: messages, not errors":
    check judgeKernel(entry("x", 60) & "\n" & entry("y", 30), @[], 3600, now, newJObject(), priority = "warning").message ==
      "2 messages, the last at " & clock(fromUnix(t - 30), now) & ": y"
  test "the command":
    let c = kernelCmd(now, "crit", 45)
    check c.timeout == 45 and "crit" in c.argv and "--since=@1790000000" in c.argv and "_TRANSPORT=kernel" in c.argv
    check "SYSLOG_IDENTIFIER=kernel" in c.argv   # not systemd's own lines in the kernel log
  test "a message that is not UTF-8, and lines that are not JSON":
    let o = """{"MESSAGE":[104,105,255],"__REALTIME_TIMESTAMP":"1789999940000000"}""" & "\nnot json\n"
    let f = judgeKernel(o, @[], 3600, now, newJObject())
    check f.verdict == vWarn and f.message == "1 error, the last at " & clock(fromUnix(t - 60), now) & ": hi?"
  test "a long message is cut on a character":
    let f = judgeKernel(entry("α".repeat(300), 60), @[], 3600, now, newJObject())
    check f.message.endsWith(": " & "α".repeat(200) & "…")

suite "summary":
  test "all fine":
    let r = summarize(@[Finding(name: "a"), Finding(name: "b")], 2)
    check r.result == "ok" and r.message == "2 checks ok"
  test "worst first, colour from the critical ones":
    let fs = @[Finding(name: "w", verdict: vWarn, message: "restarted once since the last check"),
               Finding(name: "n", verdict: vFail, message: "HTTP 502"),
               Finding(name: "c", critical: true, verdict: vFail, message: "inactive (dead) for 5m")]
    let r = summarize(fs, 3)
    check r.result == "failed"
    check r.message == "c: inactive (dead) for 5m; n: HTTP 502; w: restarted once since the last check"
    check summarize(fs[0 .. 1], 2).result == "warning"

suite "what is about the host":
  let sys = Job(name: "services", engine: ekCheck, failedUnits: true)
  let gpg = Job(name: "key-expiry", engine: ekCheck)
  let kern = Job(name: "kernel", engine: ekCheck, kernelErrors: true)
  test "only the jobs that watch the system say it":
    let cfg = Config(jobs: @[gpg, sys])
    check cfg.watchesHost(sys)
    check not cfg.watchesHost(gpg)
    check Config(jobs: @[gpg, kern]).watchesHost(kern)
  test "if none watches the system, every check job says it":
    check Config(jobs: @[gpg]).watchesHost(gpg)
