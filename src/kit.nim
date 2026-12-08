## The kit: everything needed to restore this host when every disk of the house is gone,
## in one file encrypted to the recipient of `[kit]` (`<dir>/<host>.age`). Hosts hold only
## the public key: making a kit needs no secret. Opening one needs the identity, which
## only `keeper recover` unlocks (master + PIN).
##
## Contents (a tar inside the age file): kit.json, MANIFEST, README, and under files/ the
## config, everything else in its directory (passwords, keeper's ssh key, rclone.conf
## without OAuth tokens), the secret files the config names elsewhere, and `include`.
##
## `<dir>/<host>.fp` lists the sha256 of every file as it went in: the check engine
## compares it with the files now and says when the kit is stale.

import std/[os, strutils, json, times, algorithm, posix, sets, tables, sequtils, unicode, base64]
import config, sys, sodium, agefile, tarball, state

const
  KitFormat* = 1
  FilesPrefix* = "files"
  PadTo* = 256 * 1024
    ## the tar is padded to a multiple of this, with a last entry of zeros (PAD), inside the tar
    ## so that `tar -x` reads all of it: published kits are all the same size, and a change of a
    ## host's config does not show in it

type
  KitFile* = object
    path*: string          ## absolute, as on the host
    mode*, uid*, gid*: int
    data*: string

  Kit* = object
    host*, config*, created*, version*: string
    files*: seq[KitFile]
    manifest*, readme*: string

proc kitFile*(cfg: Config): string = cfg.kit.dir / cfg.host & ".age"
proc fpFile*(cfg: Config): string = cfg.kit.dir / cfg.host & ".fp"
proc sysinfoDir*(cfg: Config): string = cfg.dir / "sysinfo"

proc sanitize*(path, data: string): string =
  ## OAuth tokens (OneDrive, …) are refreshed by rclone all the time: in the kit they
  ## would be stale within the hour, and make the kit look changed. Logging in again
  ## (`rclone config reconnect`) is part of the recovery.
  if path.extractFilename != "rclone.conf": return data
  for line in data.splitLines(keepEol = true):
    if not line.strip.startsWith("token ") and not line.strip.startsWith("token="): result.add line

proc hasGlob(p: string): bool = p.contains({'*', '?', '['})

proc collectPaths*(cfg: Config): (seq[string], seq[string]) =
  ## (files, problems): every file the kit holds, sorted.
  var found = initHashSet[string]()
  var problems: seq[string]
  proc add(p: string) =
    if fileExists(p): found.incl p
    else: problems.add "missing file " & p
  add cfg.file
  if dirExists(cfg.dir):
    for f in walkDirRec(cfg.dir, yieldFilter = {pcFile, pcLinkToFile}):
      if f.isUnder(cfg.sysinfoDir) or (cfg.hasKit and f.isUnder(cfg.kit.dir)) or ".tmp." in f: continue
      found.incl f
  for j in cfg.jobs:
    for f in [j.password, j.restPassword]:
      if f.len > 0: add f
  let w = cfg.watch
  for f in [w.smtpPassword, w.pushoverToken, w.pushoverUser, w.pushoverOkToken]:
    if f.len > 0 and f.startsWith("/"): add f
  for pattern in cfg.kit.extra:
    var n = 0
    var matches: seq[string]
    if pattern.hasGlob:
      for p in walkPattern(pattern): matches.add p
    else: matches.add pattern
    for p in matches:
      if dirExists(p):
        for f in walkDirRec(p, yieldFilter = {pcFile, pcLinkToFile}):
          found.incl f
          inc n
      elif fileExists(p):
        found.incl p
        inc n
    if n == 0: problems.add "kit.include: nothing matches " & pattern
  var files = toSeq(found)
  files.sort
  (files, problems)

proc readKitFile(path: string): KitFile =
  var st: Stat
  if stat(path.cstring, st) != 0: raiseOSError(osLastError(), path)
  KitFile(path: path, mode: st.st_mode.int and 0o7777, uid: st.st_uid.int, gid: st.st_gid.int,
          data: sanitize(path, readFile(path)))

proc fileSum(f: KitFile): string =
  sha256($f.mode & ":" & $f.uid & ":" & $f.gid & "\0" & f.data).toHex.toLowerAscii

proc fingerprint*(files: seq[KitFile]): string =
  ## "<sha256> <path>" per file: what `.fp` holds.
  for f in files: result.add f.fileSum & " " & f.path & "\n"

proc parseFingerprint(text: string): Table[string, string] =
  for line in text.splitLines:
    let i = line.find(' ')
    if i > 0: result[line[i + 1 .. ^1]] = line[0 ..< i]

proc staleness*(cfg: Config): (bool, string) =
  ## (stale, why). Not stale = the kit holds exactly the files as they are now.
  if not fileExists(cfg.fpFile) or not fileExists(cfg.kitFile): return (true, "no kit yet: run keeper kit")
  let (paths, problems) = cfg.collectPaths
  if problems.len > 0: return (true, problems[0])
  var now: seq[KitFile]
  for p in paths:
    try: now.add readKitFile(p)
    except IOError, OSError: return (true, "cannot read " & p)
  let old = parseFingerprint(readFile(cfg.fpFile))
  var changed: seq[string]
  var seen = initHashSet[string]()
  for f in now:
    seen.incl f.path
    if old.getOrDefault(f.path) != f.fileSum: changed.add f.path
  for p in old.keys:
    if p notin seen: changed.add p
  if changed.len == 0: return (false, "")
  changed.sort
  (true, "kit is stale (" & changed[0 ..< min(3, changed.len)].join(", ") &
         (if changed.len > 3: " and " & $(changed.len - 3) & " more" else: "") & "): run keeper kit")

# ---------------------------------------------------------------- MANIFEST / README

proc reachBy(repo: string): string =
  if repo.isRest: "rest-server (" & repo & ")"
  elif repo.isSftp: "sftp with keeper's ssh key (" & repo & ")"
  elif repo.startsWith("rclone:"): "rclone (" & repo & "); OAuth remotes: rclone config reconnect"
  elif repo.isLocalRepo: "local path on " & "the host (" & repo & ")"
  else: repo

proc manifest*(cfg: Config, files: seq[KitFile]): string =
  result = "keeper kit of " & cfg.host & ", made " & getTime().isoTime & " by keeper " & KeeperVersion & "\n"
  result.add "config: " & cfg.file & "\n\nRepositories (restic):\n"
  var repos: seq[string]
  for j in cfg.jobs:
    if j.repo.len > 0 and j.repo notin repos: repos.add j.repo
  var lastOk = initTable[string, string]()
  try:
    for j in parseFile(cfg.statusFile)["jobs"]: lastOk[j{"name"}.getStr] = j{"last_ok"}.getStr
  except CatchableError: discard
  for r in repos:
    result.add "\n  " & r & "\n    reach: " & reachBy(r) & "\n"
    for j in cfg.jobs:
      if j.repo != r: continue
      result.add "    " & $j.engine & " " & j.name & ": password " & j.password
      if j.engine == ekRestic: result.add ", tag " & j.name & ", host " & cfg.host & ", sources " & j.source.join(" ")
      let ok = lastOk.getOrDefault(j.name)
      if ok.len > 0: result.add ", last ok " & ok
      result.add "\n"
  result.add "\nFiles:\n"
  for f in files: result.add "  " & toOct(f.mode, 4) & " " & $f.uid & ":" & $f.gid & " " & f.path & "\n"

const Readme* = """
This is a keeper kit: what is needed to restore one host after a disaster.
It is an age file (age-encryption.org/v1) encrypted to an X25519 recipient.

  keeper recover <URL of the kits>      unlocks identity.age with the master
                                        password and the PIN, then guides the restore
  age -d -i <identity> <host>.age | tar -x
                                        the same by hand; `keeper recover` can
                                        show the identity

files/ holds the files at their paths on the host (owner and mode in the tar).
rclone.conf has no OAuth tokens: log in again with `rclone config reconnect <remote>:`.
"""

# ---------------------------------------------------------------- make / open

proc buildKit*(cfg: Config): (string, string) =
  ## (encrypted kit, fingerprint). Raises on unreadable or missing files.
  let (paths, problems) = cfg.collectPaths
  if problems.len > 0: raise newException(IOError, problems.join("; "))
  var files: seq[KitFile]
  for p in paths: files.add readKitFile(p)
  let now = getTime().toUnix
  let meta = %*{"format": KitFormat, "host": cfg.host, "config": cfg.file, "created": getTime().isoTime,
                "keeper": KeeperVersion}
  var entries = @[TarEntry(name: "kit.json", mode: 0o644, mtime: now, data: pretty(meta) & "\n"),
                  TarEntry(name: "MANIFEST", mode: 0o644, mtime: now, data: cfg.manifest(files)),
                  TarEntry(name: "README", mode: 0o644, mtime: now, data: Readme)]
  for f in files:
    entries.add TarEntry(name: FilesPrefix & f.path, mode: f.mode, uid: f.uid, gid: f.gid, mtime: now, data: f.data)
  let size = pack(entries).len + 512                 # with the PAD entry's own header
  entries.add TarEntry(name: "PAD", mode: 0o644, mtime: now, data: repeat('\0', (PadTo - size mod PadTo) mod PadTo))
  var plain = pack(entries)
  defer: plain.wipe
  (encrypt(parseRecipient(cfg.kit.recipient), plain), fingerprint(files))

proc writeKit*(cfg: Config): string =
  ## Writes <dir>/<host>.age (0644: it is encrypted, and copied off without root) and .fp.
  let (data, fp) = cfg.buildKit
  createDir(cfg.kit.dir)
  writeFileAtomic(cfg.kitFile, data, 0o644)
  writeFileAtomic(cfg.fpFile, fp, 0o600)
  cfg.kitFile

proc openKit*(secret, data: string): Kit =
  var plain = decrypt(secret, data)
  defer: plain.wipe
  for e in unpack(plain):
    case e.name
    of "kit.json":
      let m = parseJson(e.data)
      if m{"format"}.getInt != KitFormat: raise newException(ValueError, "unsupported kit format " & $m{"format"})
      result.host = m{"host"}.getStr
      result.config = m{"config"}.getStr
      result.created = m{"created"}.getStr
      result.version = m{"keeper"}.getStr
    of "MANIFEST": result.manifest = e.data
    of "README": result.readme = e.data
    else:
      if e.name.startsWith(FilesPrefix & "/"):
        result.files.add KitFile(path: e.name[FilesPrefix.len .. ^1], mode: e.mode, uid: e.uid, gid: e.gid,
                                 data: e.data)
  if result.host.len == 0 or result.config.len == 0: raise newException(ValueError, "not a keeper kit")

proc file*(k: Kit, path: string): KitFile =
  for f in k.files:
    if f.path == path: return f
  raise newException(KeyError, "the kit has no " & path)

proc hasFile*(k: Kit, path: string): bool =
  for f in k.files:
    if f.path == path: return true

# ---------------------------------------------------------------- identity

const IdentityName* = "identity.age"

proc checkMaster*(master: string): string =
  ## "" or why this master cannot be used. The key must come out the same from any
  ## keyboard: a decomposed accent (letter + combining mark) would give another key
  ## than the precomposed letter that looks the same.
  if master.len == 0: return "empty"
  if validateUtf8(master) >= 0: return "not valid UTF-8"
  for r in master.runes:
    if r.int in 0x300 .. 0x36F: return "contains a combining accent; type the accented letter itself"
    if r.int in 0x1F00 .. 0x1FFF: return "contains a polytonic Greek letter; type the monotonic one (ά, not ά)"
    if r.int < 0x20: return "contains a control character"
  ""

proc checkPin*(pin: string): string =
  if pin.len != 6 or not pin.allCharsInSet(Digits): "the PIN must be 6 digits" else: ""

const
  KitArgonOps* {.intdefine.} = 16       ## argon2id passes over 1 GiB: a few seconds on a fast desktop
  KitArgonMemMiB* {.intdefine.} = 1024
  KitScryptLogN* {.intdefine.} = 18     ## then age's scrypt, at age's own usual cost
    ## Part of the format, never to change: a standard age file has nowhere to keep them, so an
    ## identity made with others would not open. Only the tests build with cheap ones.
when (KitArgonOps, KitArgonMemMiB, KitScryptLogN) != (16, 1024, 18) and not defined(keeperCheapKdf):
  {.error: "the identity's costs are part of its format: build the tests with -d:keeperCheapKdf".}

proc stretchKey*(pw, salt: string, ops = KitArgonOps, memMiB = KitArgonMemMiB): string =
  ## The passphrase scrypt gets: base64 of argon2id(master & PIN, the stanza's salt).
  var k = argon2id(pw, salt, ops, memMiB)
  defer: k.wipe
  base64.encode(k)

proc stretch(pw: ref string): Prehash =
  ## identity.age is a standard age file under a passphrase; that passphrase is argon2id of the
  ## master and the PIN (salted with the file's own scrypt salt), so a guess costs argon2id's
  ## 1 GiB and passes on top of scrypt, and the file shows nothing of keeper. `pw` is wiped by
  ## the caller, the only copy.
  result = proc (salt: string): string = stretchKey(pw[], salt)

proc joined(master, pin: string): ref string =
  result = new string
  result[] = master & pin

proc makeIdentity*(master, pin: string): (string, string) =
  ## (identity.age, recipient)
  var secret = newIdentity()
  var text = formatIdentity(secret)
  let pw = joined(master, pin)
  defer:
    secret.wipe
    text.wipe
    pw[].wipe
  (encryptWithPassphrase(stretch(pw), text & "\n", KitScryptLogN), recipientOf(secret))

proc unlockIdentity*(data, master, pin: string): string =
  ## The 32-byte secret. Raises AgeError (aeNoMatch) on a wrong master or PIN.
  let pw = joined(master, pin)
  defer: pw[].wipe
  var text = decryptWithPassphrase(stretch(pw), data)
  defer: text.wipe
  parseIdentity(text)
