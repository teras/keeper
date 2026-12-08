## restic and rclone for `keeper recover`, on a system that has neither: downloaded from
## the official releases and checked against the sha256 built into this binary
## (src/toolspins.nim, written by scripts/tools.sh from the GPG-verified SHA256SUMS).
## The SHA256SUMS next to a download would only prove that the download is complete.

import std/[os, osproc, strutils, streams]
import sodium, toolspins

const Arch = when hostCPU == "amd64": "amd64" elif hostCPU == "arm64": "arm64" else: ""

proc run(argv: seq[string]): (int, string) =
  try:
    let p = startProcess(argv[0], args = argv[1 .. ^1], options = {poUsePath, poStdErrToStdOut})
    defer: p.close
    let output = p.outputStream.readAll
    (p.waitForExit, output)
  except OSError as e: (127, e.msg)

proc has(tool: string): bool = findExe(tool).len > 0

proc unpack(t: PinnedTool, archive, dest: string): string =
  ## "" or why it failed. With whatever this system has.
  case t.format
  of "bz2":
    if has("bzip2"):
      let (rc, o) = run(@["sh", "-c", "bzip2 -dc \"$1\" > \"$2\"", "sh", archive, dest])
      if rc == 0: return ""
      return "bzip2: " & o.strip
    if has("python3"):
      let (rc, o) = run(@["python3", "-I", "-c",
        "import bz2,sys,shutil; shutil.copyfileobj(bz2.open(sys.argv[1]), open(sys.argv[2],'wb'))", archive, dest])
      if rc == 0: return ""
      return "python3: " & o.strip
    "neither bzip2 nor python3 to unpack " & archive.extractFilename
  of "zip":
    let member = "rclone-v" & t.version & "-linux-" & t.arch & "/rclone"
    if has("unzip"):
      let (rc, o) = run(@["sh", "-c", "unzip -p \"$1\" \"$2\" > \"$3\"", "sh", archive, member, dest])
      if rc == 0: return ""
      return "unzip: " & o.strip
    if has("python3"):
      let (rc, o) = run(@["python3", "-I", "-c",
        "import zipfile,sys; open(sys.argv[3],'wb').write(zipfile.ZipFile(sys.argv[1]).read(sys.argv[2]))",
        archive, member, dest])
      if rc == 0: return ""
      return "python3: " & o.strip
    if has("bsdtar"):
      let (rc, o) = run(@["sh", "-c", "bsdtar -xOf \"$1\" \"$2\" > \"$3\"", "sh", archive, member, dest])
      if rc == 0: return ""
      return "bsdtar: " & o.strip
    "neither unzip, python3 nor bsdtar to unpack " & archive.extractFilename
  else: "unknown format " & t.format

proc fetchTool*(t: PinnedTool, binDir: string): string =
  ## Downloads, checks and unpacks one tool into binDir; "" or why it failed.
  let archive = binDir / t.url.extractFilename
  let (rc, o) = run(@["curl", "-fsSL", "--retry", "3", "-o", archive, t.url])
  if rc != 0: return "download failed: " & o.strip
  let got = sha256(readFile(archive)).toHex.toLowerAscii
  if got != t.sha256:
    removeFile(archive)
    return "sha256 mismatch for " & t.url.extractFilename & " (got " & got & ", expected " & t.sha256 & ")"
  let dest = binDir / t.name
  let why = unpack(t, archive, dest)
  removeFile(archive)
  if why.len > 0: return why
  setFilePermissions(dest, {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
  ""

proc ensureTools*(binDir: string, say: proc (s: string)): bool =
  ## The pinned restic and rclone in binDir. A tool that cannot be fetched falls back to
  ## the system's own, with a warning; false when one is missing altogether.
  createDir(binDir)
  result = true
  for t in PinnedTools:
    if t.arch != Arch: continue
    if fileExists(binDir / t.name): continue
    say "fetching " & t.name & " " & t.version & " ..."
    let why = fetchTool(t, binDir)
    if why.len == 0:
      say "  " & t.name & " " & t.version & ": sha256 ok"
    elif has(t.name):
      say "  ! " & why
      say "  ! using this system's " & t.name & " (" & findExe(t.name) & "), not the pinned one"
    else:
      say "  ! " & why
      result = false
