## Thin wrappers over the system calls keeper needs: flock, the private mount
## namespace used by `from`, and privilege dropping for jobs with `user`.

import std/[os, posix, monotimes, times, strutils, tables, osproc, streams]

# ---------------------------------------------------------------- flock

proc c_flock(fd: cint, op: cint): cint {.importc: "flock", header: "<sys/file.h>".}

const
  LOCK_SH = 1.cint
  LOCK_EX = 2.cint
  LOCK_NB = 4.cint

type Lock* = object
  fd*: cint
  path*: string

proc isLocked*(l: Lock): bool = l.fd >= 0

proc openLockFile(path: string): cint =
  createDir(path.parentDir)
  result = posix.open(path.cstring, O_RDWR or O_CREAT or O_CLOEXEC, 0o644)
  if result < 0: raiseOSError(osLastError(), "cannot open lock file " & path)

proc tryLock*(path: string, exclusive = true): Lock =
  ## Non-blocking. Returns a lock with fd = -1 when someone else holds it.
  let fd = openLockFile(path)
  let op = (if exclusive: LOCK_EX else: LOCK_SH) or LOCK_NB
  if c_flock(fd, op) == 0: return Lock(fd: fd, path: path)
  let err = osLastError()
  discard posix.close(fd)
  if err.int32 != EWOULDBLOCK: raiseOSError(err, "flock " & path)
  Lock(fd: -1, path: path)

proc waitLock*(path: string, exclusive = true, timeout: int64): Lock =
  ## Polls until the lock is free or `timeout` seconds pass (fd = -1 then).
  let start = getMonoTime()
  while true:
    result = tryLock(path, exclusive)
    if result.isLocked or (getMonoTime() - start).inSeconds >= timeout: return
    sleep 1000

proc setHolder*(l: Lock, name: string) =
  ## Written into the lock file, so that whoever waits can say for whom.
  if l.fd < 0: return
  discard ftruncate(l.fd, 0)
  discard pwrite(l.fd, name.cstring, name.len, 0)

proc holder*(path: string): string =
  try: readFile(path) except IOError: ""

proc release*(l: var Lock) =
  if l.fd >= 0:
    discard posix.close(l.fd)   # closing the descriptor releases the flock
    l.fd = -1

# ---------------------------------------------------------------- mount namespace

proc c_unshare(flags: cint): cint {.importc: "unshare", cdecl.}
proc c_mount(source, target, fstype: cstring, flags: culong, data: pointer): cint {.importc: "mount", cdecl.}

const
  CLONE_NEWNS = 0x00020000.cint
  MS_RDONLY = 1.culong
  MS_REMOUNT = 32.culong
  MS_BIND = 4096.culong
  MS_REC = 16384.culong
  MS_PRIVATE = culong(1 shl 18)

proc privateMountNamespace*() =
  ## After this, mounts made by this process (and its children) are invisible to
  ## the rest of the system. Making "/" recursively private is mandatory: under
  ## systemd everything is shared, and a bind would otherwise propagate back and
  ## hide the live directory system-wide.
  if c_unshare(CLONE_NEWNS) != 0: raiseOSError(osLastError(), "unshare(CLONE_NEWNS)")
  if c_mount(nil, "/", nil, MS_REC or MS_PRIVATE, nil) != 0:
    raiseOSError(osLastError(), "mount --make-rprivate /")

proc bindReadOnly*(source, target: string) =
  if c_mount(source.cstring, target.cstring, nil, MS_BIND, nil) != 0:
    raiseOSError(osLastError(), "bind " & source & " on " & target)
  if c_mount(nil, target.cstring, nil, MS_REMOUNT or MS_BIND or MS_RDONLY, nil) != 0:
    raiseOSError(osLastError(), "remount read-only " & target)

const O_PATH = 0o10000000.cint

proc openPath*(path: string): cint =
  ## A handle on `path` (symlinks followed) that keeps pointing at it after something is
  ## mounted over it: `/proc/self/fd/<handle>` can then be bound elsewhere. -1 if absent.
  posix.open(path.cstring, O_PATH or O_CLOEXEC)

proc closeFd*(fd: cint) =
  if fd >= 0: discard posix.close(fd)

# ---------------------------------------------------------------- users

proc c_setgroups(size: csize_t, list: ptr Gid): cint {.importc: "setgroups", header: "<grp.h>".}

type UserInfo* = object
  name*: string
  uid*: Uid
  gid*: Gid
  home*: string

proc parsePasswd*(text, name: string): (bool, UserInfo) =
  ## The entry of `name` in passwd(5) format ("name:x:uid:gid:gecos:home:shell").
  for line in text.splitLines:
    let f = line.split(':')
    if f.len < 7 or f[0] != name: continue
    try:
      return (true, UserInfo(name: name, uid: Uid(parseInt(f[2])), gid: Gid(parseInt(f[3])), home: f[5]))
    except ValueError: discard

var knownUsers: Table[string, UserInfo]

proc lookupUser*(name: string): UserInfo =
  ## Not getpwnam(): keeper is linked statically, and glibc's NSS modules, loaded at
  ## run time from the host, crash a static binary (an unknown user was a SIGSEGV).
  ## /etc/passwd first; then `getent`, a dynamic binary that uses the host's NSS
  ## properly (LDAP, sssd, systemd-homed).
  if name in knownUsers: return knownUsers[name]
  var (found, u) = try: parsePasswd(readFile("/etc/passwd"), name)
                   except IOError: (false, UserInfo())
  if not found and name.len > 0 and not name.startsWith("-"):
    try:
      let p = startProcess("getent", args = ["passwd", name], options = {poUsePath})
      defer: p.close
      let output = p.outputStream.readAll
      # the name must match: `getent passwd 0` would answer with root
      if p.waitForExit(10_000) == 0: (found, u) = parsePasswd(output, name)
    except CatchableError, OSError: discard
  if not found: raise newException(OSError, "unknown user '" & name & "'")
  knownUsers[name] = u
  u

proc becomeUser*(u: UserInfo): bool =
  ## For use in a forked child right before exec. Order matters: groups and gid
  ## while still root, uid last. Only the user's primary group: initgroups()
  ## needs glibc's NSS modules, which crash a static binary (SIGSEGV).
  var g = u.gid
  c_setgroups(1, addr g) == 0 and setgid(u.gid) == 0 and setuid(u.uid) == 0 and
    getuid() == u.uid

proc isRoot*(): bool = geteuid() == 0

proc chownTo*(path: string, u: UserInfo) =
  if posix.chown(path.cstring, u.uid, u.gid) != 0: raiseOSError(osLastError(), "chown " & path)

# ---------------------------------------------------------------- files

proc writeFileAtomic*(path, content: string, mode = 0o644) =
  ## tmp + fsync + rename: readers see the old or the new file, never half of one.
  let tmp = path & ".tmp." & $getpid()
  let fd = posix.open(tmp.cstring, O_WRONLY or O_CREAT or O_TRUNC or O_CLOEXEC, mode.Mode)
  if fd < 0: raiseOSError(osLastError(), "cannot write " & tmp)
  var off = 0
  while off < content.len:
    let n = posix.write(fd, content[off].unsafeAddr, content.len - off)
    if n < 0:
      let err = osLastError()
      discard posix.close(fd)
      removeFile(tmp)
      raiseOSError(err, "write " & tmp)
    off += n
  discard fsync(fd)
  discard posix.close(fd)
  discard posix.chmod(tmp.cstring, mode.Mode)   # umask may have narrowed it
  moveFile(tmp, path)
