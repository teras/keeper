## Snapshot names shared by the btrfs and zfs engines: <prefix>-YYYYMMDD-HHMM, local time.

import std/[strutils, times]

proc snapName*(prefix: string, t: Time): string =
  prefix & "-" & t.local.format("yyyyMMdd-HHmm")

proc isSnapName*(prefix, name: string): bool =
  ## Only names that keeper itself would produce, for this prefix.
  if not name.startsWith(prefix & "-"): return false
  let rest = name[prefix.len + 1 .. ^1]
  rest.len == 13 and rest[8] == '-' and rest[0 .. 7].allCharsInSet(Digits) and
    rest[9 .. 12].allCharsInSet(Digits)
