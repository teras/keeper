## Sends status.json to the watching host (sftp, keeper's own key, upload to a
## temporary name + rename: the watch never reads half a file) and fetches the
## watch's heartbeat back, so that this host can show whether its watcher lives.
## A host that runs a watch itself (two watches watching each other) keeps its own
## heartbeat and fetches none: the other watch is judged from the status it pushes.
## A failed push is logged and never changes the result of a job.
##
## The watching host's address is remembered after each push that worked: when a
## connection fails, the push is tried once more at that address. After a wake the
## network is back seconds before DNS is.

import std/[os, strutils, tempfiles]
import config, runner, state, sys

proc addressFile*(cfg: Config): string = cfg.stateDir / "push-address"

proc sftpArgs*(cfg: Config, address = ""): seq[string] =
  ## `address`: connect there instead of resolving the host; its key is still
  ## checked as the host's (HostKeyAlias).
  let t = cfg.push
  result = @["sftp", "-b", "BATCH", "-i", cfg.dir / "ssh/id_ed25519", "-o", "IdentitiesOnly=yes",
             "-o", "BatchMode=yes", "-o", "UserKnownHostsFile=" & cfg.dir / "ssh/known_hosts",
             "-o", "ConnectTimeout=30", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2"]
  if address.len > 0:   # as known_hosts stores it: [host]:port unless the port is 22
    result.add ["-o", "HostKeyAlias=" & (if t.port.len > 0 and t.port != "22": "[" & t.host & "]:" & t.port else: t.host)]
  if t.port.len > 0: result.add ["-P", t.port]
  let dest = if address.len > 0: address else: t.host
  result.add (if t.user.len > 0: t.user & "@" & dest else: dest)

proc rememberAddress(cfg: Config, r: Runner) =
  # getent, not the resolver in this process: keeper is linked statically, and glibc's
  # NSS modules, loaded at run time from the host, abort a static binary on other distros
  let o = r.run Cmd(argv: @["getent", "ahostsv4", cfg.push.host], capture: true, timeout: 10)
  let fields = o.output.splitWhitespace
  if o.code != 0 or fields.len == 0 or fields[0] == cfg.push.host: return
  if not fileExists(cfg.addressFile) or readFile(cfg.addressFile).strip != fields[0]:
    writeFileAtomic(cfg.addressFile, fields[0] & "\n")

proc heartbeatFile*(cfg: Config): string = cfg.stateDir / "watch.json"

proc pushStatus*(cfg: Config, r: Runner) =
  if cfg.pushTarget.len == 0 or r.dryRun: return
  let t = cfg.push
  let remote = t.dir & "/" & cfg.host & ".json"
  let heartbeat = t.dir.parentDir & "/watch.json"
  let fetched = cfg.heartbeatFile & ".tmp"
  removeFile(fetched)
  var batch = @[
    "put " & cfg.statusFile & " " & remote & ".tmp",
    "rename " & remote & ".tmp " & remote]
  if not cfg.hasWatch: batch.add "-get " & heartbeat & " " & fetched
  let (f, batchPath) = createTempFile("keeper-push-", ".sftp")
  f.write batch.join("\n") & "\n"
  close(f)
  defer: removeFile(batchPath)
  proc send(address = ""): Outcome =
    var argv = cfg.sftpArgs(address)
    argv[argv.find("BATCH")] = batchPath
    r.run Cmd(argv: argv, capture: true, timeout: 60)
  var o = send()
  if o.code == 255 and fileExists(cfg.addressFile):   # ssh could not connect
    o = send(readFile(cfg.addressFile).strip)
  if o.code != 0:
    r.log "! push to " & t.host & " failed (exit " & $o.code & "): " & o.output.strip.replace("\n", " | ")
  else: cfg.rememberAddress(r)
  if fileExists(fetched):
    setFilePermissions(fetched, {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
    moveFile(fetched, cfg.heartbeatFile)
