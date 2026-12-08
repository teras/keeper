## keeper recover <URL of the kits>: the day every disk of the house is gone. On any
## live Linux, as root: fetches the kits, unlocks the identity with the master password
## and the PIN, and guides the restore of one host: from which repo (what answers now),
## which snapshot, which paths, where, after a dry run. Or rebuilds this machine as the
## host (rebuild.nim). Everything unencrypted stays in a private directory in memory
## (/dev/shm) and is removed on the way out, Ctrl-C included.

import std/[os, strutils, posix]
import sodium, agefile, kit, tools, runner, sys, recoverlib, rebuild

var cleanupDir = ""
var cleanupBin = ""   # the tools' own directory, when the work dir is noexec
const ST_NOEXEC = 8   # statvfs f_flag on Linux

proc cleanup() =
  rebuildCleanup()
  if cleanupDir.len > 0 and dirExists(cleanupDir):
    # a `restic mount` that was killed may leave its mount point behind
    discard execShellCmd("grep -q ' " & cleanupDir & "/' /proc/mounts && fusermount -uz " &
                         quoteShell(cleanupDir / "mnt") & " 2>/dev/null")
    removeDir(cleanupDir)
  cleanupDir = ""
  if cleanupBin.len > 0 and dirExists(cleanupBin): removeDir(cleanupBin)
  cleanupBin = ""

proc onControlC() {.noconv.} =
  if childRunning:
    childInterrupted = true
    return
  cleanup()
  stdout.write "\n"
  quit 130

proc makeWork(base: string): string =
  let parent = if base.len > 0: base
               elif dirExists("/dev/shm") and access("/dev/shm", W_OK) == 0: "/dev/shm"
               else: getTempDir()
  var tmpl = parent / "keeper-recover.XXXXXX"
  if mkdtemp(tmpl.cstring) == nil: raiseOSError(osLastError(), "mkdtemp in " & parent)
  setFilePermissions(tmpl, {fpUserRead, fpUserWrite, fpUserExec})
  tmpl

# ---------------------------------------------------------------- kits

proc isLocal*(url: string): bool =
  ## A path here, not a site: it says so (file://, /, ./, ~), or it is a bare file name ending in
  ## .tar.gz. A bare name is always a site, whatever is in the current directory; a relative
  ## path to a directory starts with ./.
  url.startsWith("file://") or url.startsWith("/") or url.startsWith(".") or url.startsWith("~") or
    (url.endsWith(".tar.gz") and '/' notin url)

proc kitsArchive*(url: string): string =
  ## Where to download the kits from: a GitHub repo's latest tree, or any https address that
  ## answers with a .tar.gz. "https://" is optional, a bare name is a Cloudflare Pages site, and
  ## a site without a path means its k.tar.gz: "kits" is https://kits.pages.dev/k.tar.gz.
  var u = url.strip
  if u.startsWith("http://"): raise newException(IOError, "not over plain http: use https://")
  if not u.startsWith("https://"):
    if u.len == 0: raise newException(IOError, "where are the kits?")
    let host = u.split('/')[0]
    if not host.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '-', '.'}) or host.startsWith("-"):
      raise newException(IOError, "not a site's name: " & host)
    u = "https://" & (if "." in host: u else: host & ".pages.dev" & u[host.len .. ^1])
  if u.startsWith("https://github.com/") and not u.endsWith(".tar.gz"):
    let parts = u[19 .. ^1].strip(chars = {'/'}).split('/')
    if parts.len < 2: raise newException(IOError, "expected https://github.com/<owner>/<repo>")
    return "https://github.com/" & parts[0] & "/" & parts[1].replace(".git", "") & "/archive/HEAD.tar.gz"
  let afterHost = u.find('/', u.find("://") + 3)
  if afterHost < 0 or u[afterHost .. ^1].strip(chars = {'/'}).len == 0:
    u = (if afterHost < 0: u else: u[0 ..< afterHost]) & "/k.tar.gz"
  u

proc unpackKits(archive, dest: string) =
  ## A .tar.gz with identity.age and the kits, at its top or in one directory (as GitHub's
  ## archives have it): unpacked as files only, owned by whoever runs this.
  let raw = dest / "raw"
  createDir(raw)
  if interactive(@["tar", "-xzf", archive, "-C", raw, "--no-same-owner", "--no-same-permissions"]) != 0:
    raise newException(IOError, "cannot unpack " & archive)
  var dir = raw
  if not fileExists(raw / IdentityName):
    for kind, d in walkDir(raw):
      if kind == pcDir and fileExists(d / IdentityName): dir = d
  for kind, f in walkDir(dir):
    if kind == pcFile and f.endsWith(".age"): moveFile(f, dest / f.extractFilename)
  removeDir(raw)

proc fetchKits(s: Session, url: string): string =
  ## The directory with identity.age and the kits.
  let dest = s.work / "kits"
  createDir(dest)
  if isLocal(url):
    let local = expandTilde(if url.startsWith("file://"): url[7 .. ^1] else: url)
    if dirExists(local):
      say "the kits here, in " & local
      for kind, f in walkDir(local):
        if kind == pcFile and f.endsWith(".age"): copyFile(f, dest / f.extractFilename)
    elif fileExists(local):
      say "the kits here, in " & local
      unpackKits(local, dest)
    else: raise newException(IOError, "no such directory or file: " & local)
    return dest
  let archive = kitsArchive(url)
  say "fetching " & archive
  if interactive(@["curl", "-fsSL", "--proto", "=https", "--retry", "3", "-o", s.work / "kits.tar.gz", archive]) != 0:
    raise newException(IOError, "download failed: " & archive)
  unpackKits(s.work / "kits.tar.gz", dest)
  removeFile(s.work / "kits.tar.gz")
  dest

proc unlock(dir: string): string =
  let path = dir / IdentityName
  if not fileExists(path): raise newException(IOError, "no " & IdentityName & " in the kits")
  let data = readFile(path)
  for attempt in 1 .. 3:
    var master = askSecret("master password")
    var pin = askSecret("PIN")
    say "unlocking (a few seconds, on purpose) ..."
    try:
      let secret = unlockIdentity(data, master, pin)
      master.wipe
      pin.wipe
      return secret
    except AgeError as e:
      master.wipe
      pin.wipe
      if e.kind != aeNoMatch: raise
      warn "wrong master password or PIN"
  raise newException(Quit, "three wrong attempts")

proc openKits(dir, secret: string): seq[Kit] =
  for kind, f in walkDir(dir):
    if not f.endsWith(".age") or f.extractFilename == IdentityName: continue
    try: result.add openKit(secret, readFile(f))
    except CatchableError as e: warn "  ! " & f.extractFilename & ": " & e.msg

# ---------------------------------------------------------------- restore files

proc mountRepo(h: Host, repo: Repo) =
  let mnt = h.s.work / "mnt"
  createDir(mnt)
  say "the repo appears under " & mnt & " (snapshots/, hosts/, tags/); browse it from another"
  say "terminal or a file manager. Ctrl-C here unmounts it."
  let (argv, env) = h.resticEnv(repo)
  discard interactive(argv & @["mount", mnt], env)

proc snapshotMenu(h: Host, repo: Repo) =
  var all = false
  while true:
    let snaps = try: h.snapshots(repo, if all: "" else: h.kit.host)
                except IOError as e:
                  warn e.msg & "\n" & h.s.lastLines
                  return
    var items: seq[string]
    for s in snaps[0 ..< min(40, snaps.len)]:
      items.add s.time & "  " & s.short & "  " & (if all: s.host & "  " else: "") & s.tags.join(",") & "  " & s.paths.join(" ")
    items.add (if all: "only " & h.kit.host & "'s snapshots" else: "all hosts' snapshots")
    items.add "mount the repo to browse it"
    let c = menu(repo.url & ": " & $snaps.len & " snapshots" & (if snaps.len > 40: " (newest 40)" else: ""), items)
    if c < 0: return
    if c == items.len - 2:
      all = not all
      continue
    if c == items.len - 1:
      h.mountRepo(repo)
      continue
    let snap = snaps[c]
    let a = menu("snapshot " & snap.short & " of " & snap.host & ", " & snap.time,
                 @["restore all of it (" & snap.paths.join(" ") & ")", "choose a path"])
    if a < 0: continue
    var paths = snap.paths
    if a == 1:
      let p = h.browse(repo, snap)
      if p.len == 0: continue
      paths = @[p]
    if h.restoreSnapshot(repo, snap, paths, "/mnt/restore"): say "restored."
    else: warn "not restored."

proc ensureTools(s: Session): bool =
  if not s.toolsOk: s.toolsOk = ensureTools(s.bin, say)
  s.toolsOk

proc restoreFiles(h: Host) =
  if not h.s.ensureTools:
    warn "without restic nothing can be restored"
    return
  var rs = h.repos
  rs.sortRepos
  say "trying every repo ..."
  h.probe(rs)
  while true:
    var items: seq[string]
    var logins: seq[string]
    for r in rs: items.add r.url & "  - " & r.status & "  (" & r.jobs.join(", ") & ")"
    for r in rs:
      let remote = rcloneRemote(r.url)
      if r.status != "ok" and remote.len > 0 and remote notin logins: logins.add remote
    for l in logins: items.add "log in to " & l & " (rclone)"
    items.add "try them all again"
    let c = menu("repositories of " & h.kit.host, items)
    if c < 0: return
    if c == items.len - 1:
      h.probe(rs)
    elif c >= rs.len:
      if h.reconnect(logins[c - rs.len]): h.probe(rs)
    elif rs[c].status != "ok":
      let remote = rcloneRemote(rs[c].url)
      if remote.len > 0 and h.needsLogin(remote):
        if yes("log in to " & remote & " now", true) and h.reconnect(remote): h.probe(rs)
      else:
        warn rs[c].url & " does not open now: " & rs[c].status &
             (if rs[c].status.startsWith("fails"): "\n" & h.s.lastLines(3) else: "")
    else:
      h.snapshotMenu(rs[c])

# ---------------------------------------------------------------- kit files

proc writeFiles(h: Host) =
  let dest = ask("write the kit's files under", "/root/kit-" & h.kit.host)
  for f in h.kit.files:
    let p = dest & f.path
    createDir(p.parentDir)
    writeFileAtomic(p, f.data, f.mode)
    if isRoot(): discard posix.chown(p.cstring, Uid(f.uid), Gid(f.gid))
    say "  " & p
  say $h.kit.files.len & " files (owner and mode as on " & h.kit.host & ")"

proc hostMenu(s: Session, k: Kit, secret: string) =
  let h = try: s.openHost(k)
          except CatchableError as e:
            warn "cannot read the config of " & k.host & ": " & e.msg
            return
  while true:
    var items = @["what the kit holds (MANIFEST)", "restore files from a backup",
                  "rebuild this machine as " & k.host & (if s.rehearsal: " (rehearsal)" else: ""),
                  "write the kit's files to a directory", "show the identity (for the age tool)"]
    let c = menu(k.host & " - kit of " & k.created & ", keeper " & k.version, items)
    case c
    of -1: return
    of 0: say k.manifest
    of 1: h.restoreFiles
    of 2:
      if not s.ensureTools: warn "without restic nothing can be restored"
      else: h.rebuild
    of 3: h.writeFiles
    of 4:
      if typed("the identity opens every kit", "show"): say formatIdentity(secret)
    else: discard

proc recoverMain*(url: string, rehearsal: bool, workBase = "", systemTools = false): int =
  initSodium()
  # the locale ssh brings along may not exist here yet (a fresh machine): every tool would
  # warn about it on every run, burying what matters. C.UTF-8 always exists.
  var drop: seq[string]
  for (k, _) in envPairs():
    if k.startsWith("LC_") or k == "LANGUAGE": drop.add k
  for k in drop: delEnv(k)
  putEnv("LANG", "C.UTF-8")
  let s = Session(rehearsal: rehearsal, toolsOk: systemTools)
  s.work = makeWork(workBase)
  cleanupDir = s.work
  setControlCHook(onControlC)
  defer: cleanup()
  # the tools run from the work dir, unless it is mounted noexec (/dev/shm often is)
  var st: Statvfs
  let noexec = statvfs(s.work.cstring, st) == 0 and (st.f_flag and ST_NOEXEC) != 0
  if noexec: cleanupBin = makeWork(getTempDir())
  s.bin = if noexec: cleanupBin / "bin" else: s.work / "bin"
  createDir(s.bin)
  s.cache = (if isRoot(): "/var/cache/keeper-recover" else: getHomeDir() / ".cache/keeper-recover")
  createDir(s.cache)
  createDir(s.work / "home")
  s.logPath = s.work / "recover.log"
  let fd = posix.open(s.logPath.cstring, O_WRONLY or O_CREAT or O_APPEND or O_CLOEXEC, 0o600)
  s.r = newRunner(fd)
  heading "keeper recover" & (if rehearsal: " - rehearsal: nothing here will act as the host" else: "")
  if not isRoot(): warn "not root: owners will not be restored, and rebuild is not possible"
  try:
    let dir = s.fetchKits(url)
    var secret = unlock(dir)
    defer: secret.wipe
    let kits = openKits(dir, secret)
    if kits.len == 0:
      warn "no kit opened"
      return 1
    while true:
      var items: seq[string]
      for k in kits: items.add k.host & "  (" & k.created & ")"
      let c = menu("hosts", items, back = "quit")
      if c < 0: return 0
      s.hostMenu(kits[c], secret)
  except Quit:
    say ""
    return 0
  except CatchableError as e:
    warn "keeper recover: " & e.msg
    return 1
