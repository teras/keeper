## What `keeper recover` and its rebuild share: the prompts, the opened kit of one host
## laid out in a private directory, and restic against that host's repos, read-only
## (`--no-lock`: a rehearsal or a restore never writes to a repo).

import std/[os, osproc, strutils, json, terminal, posix, strtabs, algorithm, sequtils, tables, times]
import config, runner, kit, sys
import engines/resticlib

type
  Quit* = object of CatchableError
    ## The operator typed q, or stdin ended.

  Session* = ref object
    work*: string              ## private directory (tmpfs when possible), removed at the end
    bin*: string               ## the pinned restic and rclone
    cache*: string             ## restic's cache: on disk, it grows with the repo (encrypted, not secret)
    rehearsal*: bool           ## nothing on this machine may act as the host
    toolsOk*: bool
    r*: Runner                 ## queries; tool output goes to <work>/recover.log
    logPath*: string

  Host* = ref object
    s*: Session
    kit*: Kit
    root*: string              ## the kit's files at their paths under here
    cfg*: Config

  Repo* = object
    url*: string
    password*, restPassword*: string   ## paths on the host (under Host.root here)
    jobs*: seq[string]
    status*: string            ## "", "ok", or why it is not reachable

  Snapshot* = object
    id*, short*, time*, host*: string
    tags*, paths*: seq[string]

var childRunning* = false
  ## Ctrl-C while a tool runs is the tool's: it stops it, and we go on.
var childInterrupted* = false
  ## Set by such a Ctrl-C: a loop over many runs asks whether to stop.

# ---------------------------------------------------------------- prompts

proc tty(): bool = isatty(stdout)

proc say*(s: string) = stdout.writeLine s

proc heading*(s: string) =
  if tty(): stdout.styledWriteLine(styleBright, "\n", s)
  else: echo "\n", s

proc warn*(s: string) =
  if tty(): stdout.styledWriteLine(fgYellow, s)
  else: echo s

proc readLineOrQuit(): string =
  try: result = stdin.readLine
  except EOFError: raise newException(Quit, "end of input")

proc ask*(prompt: string, default = ""): string =
  stdout.write prompt & (if default.len > 0: " [" & default & "]" else: "") & ": "
  stdout.flushFile
  result = readLineOrQuit().strip
  if result.len == 0: result = default

proc askSecret*(prompt: string): string =
  ## Not echoed on a terminal; a plain line from a pipe (tests).
  if isatty(stdin): readPasswordFromStdin(prompt & ": ")
  else:
    stdout.write prompt & ": "
    stdout.flushFile
    readLineOrQuit()

proc yes*(prompt: string, default = false): bool =
  while true:
    let a = ask(prompt & (if default: " (Y/n)" else: " (y/N)")).toLowerAscii
    if a.len == 0: return default
    if a in ["y", "yes", "ν", "ναι"]: return true
    if a in ["n", "no", "ο", "όχι"]: return false

proc typed*(prompt, expected: string): bool =
  ## For what cannot be undone: the operator types the name.
  ask(prompt & " (type " & expected & " to go on)") == expected

proc menu*(title: string, items: seq[string], back = "back"): int =
  ## 0-based choice, or -1 for back.
  heading title
  for i, it in items: say "  " & align($(i + 1), 2) & ") " & it
  say "   0) " & back
  while true:
    let a = ask("choice")
    if a == "q": raise newException(Quit, "quit")
    try:
      let n = parseInt(a)
      if n == 0: return -1
      if n >= 1 and n <= items.len: return n - 1
    except ValueError: discard

# ---------------------------------------------------------------- commands

proc environment*(extra: seq[(string, string)]): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for (k, v) in envPairs(): result[k] = v
  for (k, v) in extra: result[k] = v

proc lookup(exe: string, env: seq[(string, string)]): string =
  ## exe on the PATH the child gets (the pinned tools are only there), not on ours.
  if '/' in exe: return exe
  var path = getEnv("PATH")
  for (k, v) in env:
    if k == "PATH": path = v
  for d in path.split(':'):
    if d.len > 0 and fileExists(d / exe): return d / exe
  exe

proc interactive*(argv: seq[string], env: seq[(string, string)] = @[]): int =
  ## On the terminal, as it happens.
  childRunning = true
  defer: childRunning = false
  try:
    let p = startProcess(lookup(argv[0], env), args = argv[1 .. ^1], env = environment(env), options = {poParentStreams})
    defer: p.close
    p.waitForExit
  except OSError as e:
    warn "  ! " & argv[0] & ": " & e.msg
    127

proc lastLines*(s: Session, n = 5): string =
  ## The end of the log, where a failed tool said why.
  let lines = (try: readFile(s.logPath) except IOError: "").strip.splitLines
  lines[max(0, lines.len - n) .. ^1].join("\n")

# ---------------------------------------------------------------- the host

proc openHost*(s: Session, k: Kit): Host =
  ## Lays the kit's files out under <work>/hosts/<host> (0600, like secrets) and reads
  ## the host's config from there, so that its relative paths (ssh/, rclone.conf) work.
  result = Host(s: s, kit: k, root: s.work / "hosts" / k.host)
  for f in k.files:
    let p = result.root & f.path
    createDir(p.parentDir)
    writeFileAtomic(p, f.data, 0o600)
  for d in walkDirRec(result.root, yieldFilter = {pcDir}, relative = false):
    setFilePermissions(d, {fpUserRead, fpUserWrite, fpUserExec})
  assumeUsers = true
  result.cfg = parseConfig(k.file(k.config).data, result.root & k.config)

proc repos*(h: Host): seq[Repo] =
  for j in h.cfg.jobs:
    if j.repo.len == 0: continue
    var found = false
    for r in result.mitems:
      if r.url == j.repo:
        r.jobs.add j.name
        if r.restPassword.len == 0: r.restPassword = j.restPassword
        found = true
    if not found:
      result.add Repo(url: j.repo, password: j.password, restPassword: j.restPassword, jobs: @[j.name])

proc reachOrder(url: string): int =
  ## LAN rest-server, then sftp, then local paths, then the clouds.
  if url.isRest: 0 elif url.isSftp: 1 elif url.isLocalRepo: 2 else: 3

proc sortRepos*(rs: var seq[Repo]) =
  rs.sort(proc (a, b: Repo): int = cmp(reachOrder(a.url), reachOrder(b.url)))

proc resticEnv*(h: Host, repo: Repo): (seq[string], seq[(string, string)]) =
  ## (argv prefix, environment) of restic for this repo.
  let t = h.cfg.connect(repo.url, (if repo.restPassword.len > 0: h.root & repo.restPassword else: ""))
  var env = @[("PATH", h.s.bin & ":" & getEnv("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")),
              ("HOME", h.s.work / "home"), ("RESTIC_CACHE_DIR", h.s.cache),
              ("RESTIC_PASSWORD_FILE", h.root & repo.password)]
  env.add t.env
  (@["restic", "-r", t.url] & t.opts & @["--no-lock"], env)

proc restic*(h: Host, repo: Repo, args: seq[string], timeout = 120'i64): Outcome =
  let (argv, env) = h.resticEnv(repo)
  h.s.r.run Cmd(argv: argv & args, env: env, capture: true, timeout: timeout)

proc rcloneRemote*(url: string): string =
  ## "rclone:cloud:restic/desk" → "cloud"
  if not url.startsWith("rclone:"): return ""
  let rest = url[7 .. ^1]
  let c = rest.find(':')
  if c > 0: rest[0 ..< c] else: ""

proc needsLogin*(h: Host, remote: string): bool =
  ## An rclone remote that logs in through a browser (OAuth) and has no token in the kit.
  const OAuth = ["onedrive", "drive", "dropbox", "box", "pcloud", "googlephotos", "yandex", "zoho", "jottacloud",
                 "hidrive", "premiumizeme", "putio", "sharefile", "mailru", "pikpak"]
  var inSection, isOAuth, hasToken = false
  for line in (try: readFile(h.cfg.dir / "rclone.conf") except IOError: "").splitLines:
    let l = line.strip
    if l.startsWith("["):
      if inSection: break
      inSection = l == "[" & remote & "]"
    elif inSection:
      let kv = l.split('=', 1)
      if kv.len == 2:
        if kv[0].strip == "type" and kv[1].strip in OAuth: isOAuth = true
        if kv[0].strip == "token" and kv[1].strip.len > 0: hasToken = true
  isOAuth and not hasToken

proc probe*(h: Host, rs: var seq[Repo]) =
  ## Every repo at once: does it open?
  var cmds: seq[Cmd]
  for r in rs:
    let (argv, env) = h.resticEnv(r)
    cmds.add Cmd(argv: argv & @["cat", "config"], env: env, capture: true, timeout: 45)
  let outs = h.s.r.runAll(cmds, limit = 8)
  for i, o in outs:
    let remote = rcloneRemote(rs[i].url)
    rs[i].status = if o.code == 0: "ok"
                   elif o.timedOut: "no answer"
                   elif o.code == 127: "restic missing"
                   elif remote.len > 0 and h.needsLogin(remote): "needs a log in (the kit keeps no OAuth token)"
                   elif o.code == 10: (if rs[i].url.isLocalRepo: "not here (it was on a disk of " & h.kit.host & "'s own)"
                                       else: "no repository there")
                   elif o.code == 12: "wrong password"
                   elif o.code == 11: "locked"
                   else: "fails (exit " & $o.code & ")"

proc parseSnapshots(json: string): seq[Snapshot] =
  for n in parseJson(json):
    var s = Snapshot(id: n{"id"}.getStr, short: n{"short_id"}.getStr, time: n{"time"}.getStr[0 ..< 16].replace("T", " "),
                     host: n{"hostname"}.getStr)
    for t in n{"tags"}.getElems: s.tags.add t.getStr
    for p in n{"paths"}.getElems: s.paths.add p.getStr
    result.add s
  result.sort(proc (a, b: Snapshot): int = cmp(b.time, a.time))

proc snapshots*(h: Host, repo: Repo, host = ""): seq[Snapshot] =
  var args = @["snapshots", "--json"]
  if host.len > 0: args.add ["--host", host]
  let o = h.restic(repo, args, timeout = 300)
  if o.code != 0: raise newException(IOError, "restic snapshots: exit " & $o.code)
  parseSnapshots(o.output)

proc snapshotsOf*(h: Host, rs: seq[Repo], host: string): Table[string, seq[Snapshot]] =
  ## The snapshots of `host` in every repo that opened, all asked at once (a cloud repo
  ## shared by many hosts takes minutes); repo url → snapshots, newest first.
  var cmds: seq[Cmd]
  var which: seq[Repo]
  for r in rs:
    if r.status != "ok": continue
    let (argv, env) = h.resticEnv(r)
    cmds.add Cmd(argv: argv & @["snapshots", "--json", "--host", host], env: env, capture: true, timeout: 900)
    which.add r
  if cmds.len == 0: return
  say "listing the snapshots in " & $cmds.len & " repos at once (a cloud repo may take minutes) ..."
  let t0 = epochTime()
  let outs = h.s.r.runAll(cmds, limit = 8)
  for i, o in outs:
    let took = $int(o.seconds) & "s"
    if o.code != 0:
      warn "  " & which[i].url & ": " & (if o.timedOut: "no answer" else: "fails (exit " & $o.code & ")") & ", " & took
      continue
    try:
      result[which[i].url] = parseSnapshots(o.output)
      say "  " & which[i].url & ": " & $result[which[i].url].len & " snapshots, " & took
    except JsonParsingError: warn "  " & which[i].url & ": unreadable answer"
  say "  (" & $int(epochTime() - t0) & "s in all)"

proc upEnv*(name: string): string =
  ## `name` from our environment, or from the nearest process up the chain that has it
  ## (sudo drops SSH_CONNECTION, TMUX… from ours).
  if existsEnv(name): return getEnv(name)
  var pid = getppid().int
  for _ in 0 ..< 20:
    if pid <= 1: break
    let env = try: readFile("/proc/" & $pid & "/environ") except IOError: ""
    for kv in env.split('\0'):
      if kv.startsWith(name & "="): return kv[name.len + 1 .. ^1]
    let stat = try: readFile("/proc/" & $pid & "/stat") except IOError: ""
    let f = stat[stat.rfind(')') + 2 .. ^1].splitWhitespace
    pid = (if f.len > 1: (try: parseInt(f[1]) except ValueError: 0) else: 0)
  ""

proc remoteType(h: Host, remote: string): string =
  var inSection = false
  for line in (try: readFile(h.cfg.dir / "rclone.conf") except IOError: "").splitLines:
    let l = line.strip
    if l.startsWith("["): inSection = l == "[" & remote & "]"
    elif inSection and l.startsWith("type"):
      let kv = l.split('=', 1)
      if kv.len == 2 and kv[0].strip == "type": return kv[1].strip

proc withToken*(conf, remote, token: string): string =
  ## rclone.conf with `token` set in the section of `remote` (the rest of it kept: which
  ## drive, which account).
  var lines: seq[string]
  var inSection, done = false
  for line in conf.splitLines:
    let l = line.strip
    if l.startsWith("["):
      if inSection and not done:   # at the end of the section, before its blank lines
        var at = lines.len
        while at > 0 and lines[at - 1].strip.len == 0: dec at
        lines.insert("token = " & token, at)
        done = true
      inSection = l == "[" & remote & "]"
    elif inSection and l.startsWith("token") and l.split('=', 1)[0].strip == "token":
      if not done: lines.add "token = " & token
      done = true
      continue
    lines.add line
  if inSection and not done:
    while lines.len > 0 and lines[^1].strip.len == 0: lines.setLen(lines.len - 1)
    lines.add "token = " & token
  lines.join("\n").strip(leading = false) & "\n"

proc reconnect*(h: Host, remote: string): bool =
  ## OAuth remotes have no token in the kit: a new one, from `rclone authorize` here or on
  ## any computer with a browser; the remote's other settings (which drive) stay the kit's.
  let kind = h.remoteType(remote)
  if kind.len == 0:
    warn remote & " is not in the kit's rclone.conf"
    return false
  say "Logging in to " & remote & " takes a browser. Either:"
  say "  - on any computer that has rclone and a browser, run   rclone authorize \"" & kind & "\""
  say "    log in there, and paste here the token it prints ({...}); or"
  let ssh = upEnv("SSH_CONNECTION").splitWhitespace
  if ssh.len >= 3:
    say "  - press Enter to log in from here: this machine waits on its own 127.0.0.1:53682, so first,"
    say "    on your computer:   ssh -N -L 53682:127.0.0.1:53682 " &
        getEnv("SUDO_USER", getEnv("USER", "root")) & "@" & ssh[2] & "   and open the link printed below."
  else:
    say "  - press Enter to log in from here (a browser on this machine, or the link printed below)."
  var token = askSecret("token (Enter: log in from here)").strip
  if token.len == 0:
    let outFile = h.s.work / "authorize.out"
    let rc = interactive(@["sh", "-c", "rclone authorize \"$1\" --auth-no-open-browser > \"$2\"", "sh", kind, outFile],
                         @[("PATH", h.s.bin & ":" & getEnv("PATH"))])
    let text = (try: readFile(outFile) except IOError: "")
    removeFile(outFile)
    if rc != 0:
      warn "rclone authorize failed"
      return false
    for line in text.splitLines:
      if line.strip.startsWith("{"): token = line.strip
  try: discard parseJson(token)
  except CatchableError:
    warn "that is not a token (rclone prints it as {...} between the arrows)"
    return false
  let conf = h.cfg.dir / "rclone.conf"
  writeFileAtomic(conf, withToken(readFile(conf), remote, token), 0o600)
  say "logged in to " & remote
  true

proc isDebian*(): bool = fileExists("/etc/debian_version") and findExe("apt-get").len > 0

proc rootOk*(): bool = isRoot()

# ---------------------------------------------------------------- restore

proc browse*(h: Host, repo: Repo, snap: Snapshot): string =
  ## A path inside the snapshot, or "" to cancel.
  var dir = if snap.paths.len == 1: snap.paths[0] else: "/"
  while true:
    let o = h.restic(repo, @["ls", "--json", snap.id, dir], timeout = 300)
    var dirs, files: seq[string]
    var items = @["restore " & dir]
    for line in o.output.splitLines:
      if not line.startsWith("{"): continue
      let n = try: parseJson(line) except JsonParsingError: continue
      let p = n{"path"}.getStr
      if p.len == 0 or p == dir or p.parentDir != dir: continue
      if n{"type"}.getStr == "dir": dirs.add p
      else: files.add p
    for d in dirs: items.add d.extractFilename & "/"
    for f in files: items.add f.extractFilename
    let c = menu(snap.short & ":" & dir, items, back = (if dir == "/" or dir in snap.paths: "cancel" else: "up"))
    if c < 0:
      if dir == "/" or dir in snap.paths: return ""
      dir = dir.parentDir
    elif c == 0: return dir
    elif c <= dirs.len: dir = dirs[c - 1]
    else: return files[c - 1 - dirs.len]

proc existing(path: string): string =
  ## path, or the nearest directory above it that exists.
  result = path
  while result.len > 1 and not dirExists(result) and not fileExists(result): result = result.parentDir

proc space*(path: string): (BiggestInt, Dev) =
  ## Free bytes (for an ordinary user) on the file system that path is, or will be, on.
  var st: Statvfs
  var sb: Stat
  let p = existing(path)
  if statvfs(p.cstring, st) != 0 or stat(p.cstring, sb) != 0: return (-1, 0)
  (BiggestInt(st.f_bavail) * BiggestInt(st.f_frsize), sb.st_dev)

proc fits*(what: string, need: BiggestInt, paths: seq[string]): bool =
  ## Says how much is needed and how much is free where it goes; false when it does not fit.
  var free: seq[(Dev, BiggestInt, string)]
  for p in paths:
    let (f, dev) = space(p)
    if f < 0: continue
    var seen = false
    for x in free:
      if x[0] == dev: seen = true
    if not seen: free.add (dev, f, existing(p))
  if free.len == 0:
    say "  " & what & ": " & formatSize(need)
    return true
  let total = free.mapIt(it[1]).foldl(a + b)
  say "  " & what & ": " & formatSize(need) & "; free: " &
      free.mapIt(formatSize(it[1]) & " on " & it[2]).join(", ")
  if need > total:
    warn "  it does not fit: " & formatSize(need - total) & " more than there is"
    return false
  true

proc restoreArgs*(snapId: string, paths, excludes: seq[string], target: string): seq[seq[string]] =
  ## The `restic restore` arguments for paths of a snapshot. Without excludes, one run with
  ## --include. With them (restic refuses both together), one run per path, of that path
  ## alone (`<id>:<path>` into <target><path>), its excludes rewritten below it; a path that
  ## an exclude covers is left out.
  if excludes.len == 0:
    var a = @["restore", snapId, "--target", target]
    for p in paths: a.add ["--include", p]
    return @[a]
  for p in paths:
    if excludes.anyIt(not it.startsWith("**") and p.isUnder(it)): continue
    var a = @["restore", snapId & ":" & p, "--target", (if target == "/": p else: target & p)]
    for e in excludes:
      if e.startsWith("**"): a.add ["--exclude", e]
      elif e.isUnder(p) and e != p: a.add ["--exclude", e[(if p == "/": 0 else: p.len) .. ^1]]
    result.add a

proc restoreSnapshot*(h: Host, repo: Repo, snap: Snapshot, paths: seq[string], defaultTarget: string,
                      excludes: seq[string] = @[]): bool =
  ## Dry run (with the size, and the free space where it goes), confirmation, restore.
  ## True when it ran and succeeded.
  # restic keeps every path whole below the target: say where the files end up
  let what = if paths.len == 1: paths[0] else: paths.join(", ")
  let first = paths[0]
  say "restore " & what
  if defaultTarget != "/":
    say "  Enter          -> into " & defaultTarget & first & "  (a copy, nothing else touched)"
  say (if defaultTarget == "/": "  Enter or /     -> back to " else: "  /              -> back to ") & first &
      " itself  (over what is there now)"
  say "  another dir D  -> into D" & first
  var target = ask("into", defaultTarget).strip(leading = false, chars = {'/'})   # "/mnt/r/" is "/mnt/r"
  if target.len == 0: target = "/"
  if not target.startsWith("/"):
    warn "an absolute path, please"
    return false
  if target != "/": say "  -> " & target & first
  let runs = restoreArgs(snap.id, paths, excludes, target)
  if runs.len == 0:
    warn "all of it is excluded"
    return false
  say "dry run ..."
  var need = 0'i64
  var files = 0'i64
  var sized = true
  for args in runs:
    let dry = h.restic(repo, args & @["--dry-run", "--json"], timeout = 3600)
    if dry.code != 0:
      warn "dry run failed (exit " & $dry.code & "):\n" & h.s.lastLines
      return false
    var found = false
    for line in dry.output.splitLines:
      if not line.startsWith("{"): continue
      let n = try: parseJson(line) except JsonParsingError: continue
      if n{"message_type"}.getStr == "summary":
        need += n{"total_bytes"}.getBiggestInt
        files += n{"total_files"}.getBiggestInt
        found = true
    if not found: sized = false
  var ok = true
  if sized:
    var dests: seq[string]
    for p in paths: dests.add (if target == "/": p else: target & p)
    ok = fits($files & " files", need, dests)
  if target == "/" and not typed("restore over this system's own files", "yes"): return false
  if not yes("restore now" & (if ok: "" else: " anyway"), ok): return false
  let (argv, env) = h.resticEnv(repo)
  for args in runs:
    if interactive(argv & args, env) != 0: return false
  true
