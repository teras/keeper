## A minimal ustar archive, built and read in memory: the contents of a kit never touch
## the disk unencrypted. Regular files only.

import std/strutils

type TarEntry* = object
  name*: string
  mode*, uid*, gid*: int
  mtime*: int64
  data*: string

proc octal(n: int64, width: int): string =
  ## Zero-padded octal of `width - 1` digits, NUL-terminated.
  result = toOct(n, width - 1) & "\0"

proc put(h: var string, off: int, s: string) =
  for i, c in s: h[off + i] = c

proc header(e: TarEntry): string =
  var name = e.name
  var prefix = ""
  if name.len > 100:
    let cut = name.rfind('/', last = min(name.len - 2, 155))
    if cut < 0 or name.len - cut - 1 > 100: raise newException(ValueError, "path too long for tar: " & e.name)
    prefix = name[0 ..< cut]
    name = name[cut + 1 .. ^1]
  result = newString(512)
  result.put 0, name
  result.put 100, octal(e.mode and 0o7777, 8)
  result.put 108, octal(e.uid, 8)
  result.put 116, octal(e.gid, 8)
  result.put 124, octal(e.data.len, 12)
  result.put 136, octal(e.mtime, 12)
  result.put 148, "        "
  result[156] = '0'
  result.put 257, "ustar\x0000"
  result.put 345, prefix
  var sum = 0
  for c in result: sum += ord(c)
  result.put 148, toOct(sum, 6) & "\0 "

proc pack*(entries: seq[TarEntry]): string =
  for e in entries:
    result.add header(e)
    result.add e.data
    result.add repeat('\0', (512 - e.data.len mod 512) mod 512)
  result.add repeat('\0', 1024)

proc field(h: string, off, len: int): string =
  result = h[off ..< off + len]
  let z = result.find('\0')
  if z >= 0: result.setLen z

proc num(h: string, off, len: int): int64 =
  let s = field(h, off, len).strip
  if s.len == 0: return 0
  try: parseOctInt(s).int64
  except ValueError: raise newException(ValueError, "corrupt tar header")

proc unpack*(data: string): seq[TarEntry] =
  var pos = 0
  while pos + 512 <= data.len:
    let h = data[pos ..< pos + 512]
    if h == repeat('\0', 512): break
    var sum = 0
    for i, c in h: sum += (if i in 148 ..< 156: ord(' ') else: ord(c))
    if sum != num(h, 148, 8): raise newException(ValueError, "bad tar checksum")
    let size = num(h, 124, 12).int
    if h[156] notin {'0', '\0'}: raise newException(ValueError, "unsupported tar entry type")
    if pos + 512 + size > data.len: raise newException(ValueError, "truncated tar")
    let prefix = field(h, 345, 155)
    let name = field(h, 0, 100)
    result.add TarEntry(name: (if prefix.len > 0: prefix & "/" & name else: name),
                        mode: num(h, 100, 8).int, uid: num(h, 108, 8).int, gid: num(h, 116, 8).int,
                        mtime: num(h, 136, 12), data: data[pos + 512 ..< pos + 512 + size])
    pos += 512 + (size + 511) div 512 * 512
