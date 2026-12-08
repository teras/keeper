## `.keeper-canary`: a small file written into the first source of each backup
## right before its snapshot. A weekly restore of it from the repo, and a check
## that it is intact and current, proves that restoring works — `check` alone
## does not.

import std/[os, strutils, times, sysrand]
import std/posix except Time
import runner, sys

const CanaryName* = ".keeper-canary"

proc fnv(s: string): string =
  var h = 0xcbf29ce484222325'u64
  for c in s:
    h = (h xor uint64(ord(c))) * 0x100000001b3'u64
  toHex(h).toLowerAscii

proc canaryContent*(t: Time): string =
  var rnd = ""
  for b in urandom(8): rnd.add toHex(b.int, 2).toLowerAscii
  let body = "keeper-canary v1 " & $t.toUnix & " " & rnd
  body & " " & fnv(body) & "\n"

proc writeCanary*(r: Runner, dir: string) =
  let path = dir / CanaryName
  if r.dryRun:
    echo "would write: ", path
    return
  var st: Stat
  if stat(dir.cstring, st) != 0: raiseOSError(osLastError(), "stat " & dir)
  writeFileAtomic(path, canaryContent(getTime()))
  discard posix.chown(path.cstring, st.st_uid, st.st_gid)   # it lives in the user's files
  r.log "canary written: " & path

proc verifyCanary*(content: string, snapshotTime: Time, maxLag = initDuration(days = 2)): string =
  ## "" when fine, else what is wrong.
  let f = content.strip.splitWhitespace
  if f.len != 5 or f[0] != "keeper-canary" or f[1] != "v1": return "not a canary"
  if fnv(f[0 .. 3].join(" ")) != f[4]: return "canary content is corrupt"
  let written = try: fromUnix(parseBiggestInt(f[2]))
                except ValueError: return "canary has no valid time"
  if written > snapshotTime + initDuration(minutes = 5): return "canary is newer than its snapshot"
  if snapshotTime - written > maxLag:
    return "canary is stale (written " & $(snapshotTime - written).inHours & "h before the snapshot)"
  ""
