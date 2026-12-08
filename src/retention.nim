## Which snapshots to keep. Same semantics as restic's forget: sorted newest
## first, each rule keeps the newest snapshot of each of its N most recent
## buckets (hour, day, ISO week, month, year, in local time). The newest
## snapshot is always kept. Times come from the filesystem (creation time),
## never from the name.

import std/[times, sets, algorithm]
import config

type Snap* = object
  name*: string
  created*: Time

proc bucket(t: Time, kind: int, zone: Timezone): string =
  let dt = t.inZone(zone)
  case kind
  of 0: dt.format("yyyy-MM-dd-HH")
  of 1: dt.format("yyyy-MM-dd")
  of 2:
    let (week, year) = dt.getIsoWeekAndYear
    $year & "-W" & $week
  of 3: dt.format("yyyy-MM")
  else: dt.format("yyyy")

proc keepSet*(snaps: seq[Snap], keep: Keep, zone = local()): HashSet[string] =
  var sorted = snaps
  sorted.sort(proc (a, b: Snap): int = cmp(b.created, a.created))
  if sorted.len == 0: return
  result.incl sorted[0].name
  for i in 0 ..< min(keep.last, sorted.len): result.incl sorted[i].name
  let counts = [keep.hourly, keep.daily, keep.weekly, keep.monthly, keep.yearly]
  for kind, n in counts:
    if n <= 0: continue
    var taken = 0
    var last = ""
    for s in sorted:
      if taken >= n: break
      let b = bucket(s.created, kind, zone)
      if b != last:
        result.incl s.name
        inc taken
        last = b
