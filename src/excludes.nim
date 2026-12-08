## Shared exclude lists → restic arguments.
## restic understands `*`, `**` and `?` but not `{a,b}`, so braces are expanded here.
## `~` expands to the home of the configured user. Bare names (`node_modules`)
## are passed unchanged and match at any depth.

import std/[strutils, tables]
import config

proc expandBraces*(s: string): seq[string] =
  ## `a{b,c}d{e,f}` → abde abdf acde acdf. Nested groups are supported.
  let open = s.find('{')
  if open < 0: return @[s]
  var depth = 0
  var close = -1
  for i in open ..< s.len:
    if s[i] == '{': inc depth
    elif s[i] == '}':
      dec depth
      if depth == 0:
        close = i
        break
  if close < 0: raise newException(ConfigError, "unbalanced '{' in exclude '" & s & "'")
  # split the group on top-level commas
  var alts: seq[string]
  var cur = ""
  depth = 0
  for c in s[open + 1 ..< close]:
    if c == ',' and depth == 0:
      alts.add cur
      cur = ""
    else:
      if c == '{': inc depth
      elif c == '}': dec depth
      cur.add c
  alts.add cur
  let head = s[0 ..< open]
  let tails = expandBraces(s[close + 1 .. ^1])
  for a in alts:
    for x in expandBraces(head & a):
      for t in tails:
        result.add x & t

proc excludeArgs*(cfg: Config, names: seq[string]): seq[string] =
  ## `keep` paths go last as `!path`: restic lets a later negated pattern win, also for a
  ## directory that a pattern excludes (with all that is under it).
  var caches = false
  var seen, kept, markers: seq[string]
  for name in names:
    let set = cfg.excludes[name]
    caches = caches or set.caches
    if set.ifPresent.len > 0 and set.ifPresent notin markers: markers.add set.ifPresent
    for p in set.keep:
      let expanded = cfg.expandHome(p)
      if not expanded.startsWith("/"):
        raise newException(ConfigError, "excludes." & name & ": keep '" & p & "' must be absolute or start with ~")
      for e in expandBraces(expanded):
        if ("!" & e) notin kept: kept.add "!" & e
    for p in set.paths:
      let expanded = cfg.expandHome(p)
      if not expanded.startsWith("/"):
        raise newException(ConfigError, "excludes." & name & ": path '" & p & "' must be absolute or start with ~ (use 'patterns' for names)")
      for e in expandBraces(expanded):
        if e notin seen: seen.add e
    for p in set.patterns:
      if p.startsWith("~") or p.startsWith("/"):
        raise newException(ConfigError, "excludes." & name & ": pattern '" & p & "' is a path (use 'paths')")
      for e in expandBraces(p):
        if e notin seen: seen.add e
  if caches: result.add "--exclude-caches"
  for m in markers: result.add ["--exclude-if-present", m]
  for e in seen & kept: result.add ["--exclude", e]

proc findPrune*(cfg: Config, names: seq[string]): seq[string] =
  ## The same lists as a `find` expression that skips what they exclude: `( -name … -o
  ## -path … ) -prune -o`. Close enough for listing files (find's `*` crosses `/`, and
  ## `keep`, markers and CACHEDIR.TAG are not looked at).
  var tests: seq[string]
  for name in names:
    let set = cfg.excludes[name]
    for p in set.paths:
      for e in expandBraces(cfg.expandHome(p)): tests.add ["-path", e.replace("**", "*")]
    for p in set.patterns:
      for e in expandBraces(p):
        if '/' in e: tests.add ["-path", "*/" & e.replace("**", "*")]
        else: tests.add ["-name", e]
  if tests.len == 0: return
  result.add "("
  for i in countup(0, tests.high, 2):
    if i > 0: result.add "-o"
    result.add tests[i .. i + 1]
  result.add [")", "-prune", "-o"]
