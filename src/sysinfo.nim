## What it takes to set this machine up again, written to <config dir>/sysinfo/ right
## before every backup of /etc, so that it travels inside that backup and is always as
## fresh as the backup itself: the packages installed on purpose, the users that linger,
## the layout, properties and size of the ZFS pools, the disks, how full the file systems
## are, the network interfaces, which files of /etc the packages own (and the pristine
## checksum of their conffiles), and what the enabled services run that neither a package
## nor a backup holds. `keeper recover` (rebuild) reads it from the restored /etc. Users,
## groups, fstab, apt sources and units are in /etc already.

import std/[os, strutils, json, tables, sequtils, sets]
import config, runner, sys, distro

type
  Vdev* = object
    section*: string           ## "" (data), "logs", "cache", "spares", "special", "dedup"
    kind*: string              ## "mirror", "raidz1", …, or "disk" for a single-disk vdev
    disks*: seq[string]

proc parseZpoolStatus*(output: string): seq[Vdev] =
  ## The `config:` part of `zpool status -P <pool>`: the pool's name at some indent,
  ## sections (logs, cache…) at the same indent, vdevs 2 deeper, members 4 deeper.
  var inConfig = false
  var base = -1
  var section = ""
  for line in output.splitLines:
    if line.strip == "config:":
      inConfig = true
      continue
    if not inConfig: continue
    if line.strip.startsWith("errors:"): break
    if line.strip.len == 0 or line.strip.startsWith("NAME "): continue
    let text = line.replace("\t", "        ")
    let indent = text.len - text.strip(trailing = false).len
    let name = text.strip.splitWhitespace[0]
    if base < 0:
      base = indent   # the pool itself
      continue
    if indent == base:
      section = name
    elif indent == base + 2:
      if name.startsWith("/"): result.add Vdev(section: section, kind: "disk", disks: @[name])
      else:
        var kind = name
        let dash = name.rfind('-')
        if dash > 0 and name[dash + 1 .. ^1].allCharsInSet(Digits): kind = name[0 ..< dash]
        if kind == "raidz": kind = "raidz1"
        result.add Vdev(section: section, kind: kind)
    elif indent >= base + 4 and result.len > 0 and name.startsWith("/"):
      result[^1].disks.add name

proc parseProps*(output: string, wantSource = "local"): seq[(string, string, string)] =
  ## `zfs get -H -o name,property,value,source` / `zpool get -H -o name,property,value,source`
  for line in output.splitLines:
    let f = line.split('\t')
    if f.len >= 4 and f[3] == wantSource: result.add (f[0], f[1], f[2])

proc parseExecPaths*(show: string): seq[(string, string)] =
  ## `systemctl show -p Id -p ExecStart -p WorkingDirectory u1 u2 …` (a block per unit, Id
  ## anywhere in it) → (unit, path) of what each runs, and where.
  for blk in show.split("\n\n"):
    var unit = ""
    var paths: seq[string]
    for line in blk.splitLines:
      if line.startsWith("Id="): unit = line[3 .. ^1]
      elif line.startsWith("ExecStart=") or line.startsWith("ExecStartPre="):
        var i = line.find("path=")
        while i >= 0:
          let e = line.find(' ', i)
          paths.add line[i + 5 ..< (if e < 0: line.len else: e)]
          i = line.find("path=", i + 5)
      elif line.startsWith("WorkingDirectory="): paths.add line[17 .. ^1].strip(chars = {'!', '-', ' '})
      elif line.startsWith("StateDirectory="):
        for d in line[15 .. ^1].splitWhitespace: paths.add "/var/lib/" & d
      elif line.startsWith("EnvironmentFiles="):
        let f = line[17 .. ^1].splitWhitespace
        if f.len > 0: paths.add f[0]
    for p in paths:
      if unit.len > 0 and p.startsWith("/") and (unit, p) notin result: result.add (unit, p)

proc parseDf*(o: string): JsonNode =
  ## `df -B1 --output=target,fstype,size,used`: how big each local file system was, how full.
  ## Mount points with spaces are left out (df does not quote them).
  result = newJArray()
  for i, line in o.splitLines.toSeq:
    let f = line.splitWhitespace
    if i == 0 or f.len != 4 or f[1] in ["tmpfs", "devtmpfs", "efivarfs", "squashfs", "overlay", "zfs"]: continue
    try: result.add %*{"target": f[0], "fstype": f[1], "size": parseBiggestInt(f[2]), "used": parseBiggestInt(f[3])}
    except ValueError: discard

proc belowSources*(findmnt: string, sources: seq[string]): seq[string] =
  ## Mount points strictly below a backup source that no source starts at or within: the
  ## backup stops at the file system boundary, so they are in no backup. (`findmnt -rn -o
  ## TARGET,FSTYPE,SOURCE`; pseudo and memory file systems do not count, nor a fuse view of a
  ## directory a source holds, e.g. gocryptfs over its cipher directory.)
  const Pseudo = ["proc", "sysfs", "tmpfs", "devtmpfs", "devpts", "cgroup", "cgroup2", "overlay", "squashfs",
                  "autofs", "nsfs", "tracefs", "debugfs", "securityfs", "bpf", "pstore", "efivarfs", "configfs",
                  "mqueue", "hugetlbfs", "binfmt_misc", "fusectl", "ramfs", "rpc_pipefs", "nfsd", "fuse.portal",
                  "fuse.gvfsd-fuse", "fuse.lxcfs"]
  for line in findmnt.splitLines:
    let f = line.splitWhitespace
    if f.len < 2 or f[1] in Pseudo: continue
    let m = f[0].replace("\\x20", " ")
    if not sources.anyIt(m.isUnder(it) and m != it): continue
    if sources.anyIt(it.isUnder(m)): continue
    if f.len > 2 and f[1].startsWith("fuse.") and f[2].startsWith("/"):
      let backing = f[2].replace("\\x20", " ")
      if sources.anyIt(backing.isUnder(it)): continue
    if m notin result: result.add m

proc uncovered(cfg: Config, owned: HashSet[string],
               q: proc (argv: varargs[string]): string): string =
  ## "<unit> <path>" for what an enabled service runs (or runs in) that no package owns and
  ## no backup of this host holds: on the day, the rebuild cannot bring it back.
  var units: seq[string]
  for line in q("systemctl", "list-unit-files", "--state=enabled", "--type=service", "--no-legend", "--plain").splitLines:
    let f = line.splitWhitespace
    if f.len > 0 and "@." notin f[0]: units.add f[0]
  if units.len == 0: return ""
  var sources: seq[string]
  for j in cfg.jobs:
    if j.engine == ekRestic:
      for s in j.source: sources.add cfg.expandHome(s)
  for (unit, path) in parseExecPaths(q(@["systemctl", "show", "-p", "Id", "-p", "ExecStart", "-p", "ExecStartPre", "-p",
                                         "WorkingDirectory", "-p", "StateDirectory", "-p", "EnvironmentFiles"] & units)):
    let real = try: expandFilename(path) except OSError: path
    if path in owned or real in owned or ("/usr" & path) in owned or real.replace("/usr/", "/") in owned: continue
    if dirExists(real) and real in ["/", "/root", "/tmp", "/var/tmp"]: continue
    if real.isUnder("/var/lib/systemd") or real.isUnder("/var/cache") or real.isUnder("/run"): continue   # the OS's own state
    if sources.anyIt(path.isUnder(it) or real.isUnder(it)): continue
    if not fileExists(real) and not dirExists(real): continue
    if dirExists(real) and not toSeq(walkDirRec(real)).anyIt(true): continue   # empty: nothing to lose
    result.add unit & " " & path & "\n"
  # file systems mounted below a source: --one-file-system leaves them out of its backup
  for m in belowSources(q("findmnt", "-rn", "-o", "TARGET,FSTYPE,SOURCE"), sources):
    result.add "(mount) " & m & "\n"

proc writeSysinfo*(cfg: Config, r: Runner) =
  ## Never fails the backup: what cannot be read is logged and left out.
  let dir = cfg.dir / "sysinfo"
  if r.dryRun:
    echo "would write ", dir
    return
  createDir(dir)
  setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
  proc q(argv: varargs[string]): string =
    let o = r.query(@argv, timeout = 120)
    if o.code != 0: r.log "! sysinfo: " & argv.join(" ") & ": exit " & $o.code
    if o.code == 0: o.output else: ""
  let os = liveOs()
  let query: Query = proc (argv: seq[string]): (int, string) =
    let o = r.query(argv, timeout = 120)
    if o.code != 0: r.log "! sysinfo: " & argv.join(" ") & ": exit " & $o.code
    (o.code, o.output)
  let packages = recordPackages(os, query)
  if packages.len > 0: writeFileAtomic(dir / "packages", packages, 0o600)
  # keys of the repos that live outside /etc (/usr/share/keyrings): not in the backup otherwise
  for key in outsideKeys(os):
    if not fileExists(key): continue
    try:
      createDir((dir / "keyrings" & key).parentDir)
      writeFileAtomic(dir / "keyrings" & key, readFile(key), 0o644)
    except CatchableError as e: r.log "! sysinfo: " & key & ": " & e.msg
  var linger = ""
  if dirExists("/var/lib/systemd/linger"):
    for kind, f in walkDir("/var/lib/systemd/linger"): linger.add f.extractFilename & "\n"
  writeFileAtomic(dir / "linger", linger, 0o600)
  if fileExists("/etc/os-release"): writeFileAtomic(dir / "os-release", readFile("/etc/os-release"), 0o600)
  let disks = q("lsblk", "-J", "-b", "-o", "NAME,PATH,SIZE,TYPE,MODEL,SERIAL,WWN,FSTYPE,UUID,MOUNTPOINT")
  if disks.len > 0: writeFileAtomic(dir / "disks.json", disks, 0o600)
  var pools = newJArray()
  if findExe("zpool").len > 0:
    for name in q("zpool", "list", "-H", "-o", "name").splitLines:
      if name.len == 0: continue
      var vdevs = newJArray()
      for v in parseZpoolStatus(q("zpool", "status", "-P", name)):
        vdevs.add %*{"section": v.section, "kind": v.kind, "disks": v.disks}
      var props = newJObject()
      for (_, k, v) in parseProps(q("zpool", "get", "-H", "-o", "name,property,value,source", "all", name)):
        props[k] = %v
      var datasets = newJArray()
      var byName = initOrderedTable[string, JsonNode]()
      for ds in q("zfs", "list", "-H", "-o", "name", "-t", "filesystem,volume", "-r", name).splitLines:
        if ds.len > 0: byName[ds] = newJObject()
      for (ds, k, v) in parseProps(q("zfs", "get", "-H", "-o", "name,property,value,source", "-t",
                                     "filesystem,volume", "-r", "all", name)):
        if ds in byName: byName[ds][k] = %v
      # what is not "local" but a dataset is created with: its encryption (at the
      # encryption root) and a volume's size
      for line in q("zfs", "get", "-H", "-p", "-o", "name,property,value", "-t", "filesystem,volume", "-r",
                    "encryption,keyformat,keylocation,pbkdf2iters,encryptionroot,volsize,volblocksize", name).splitLines:
        let f = line.split('\t')
        if f.len == 3 and f[0] in byName and f[2] notin ["-", "none", "off"]: byName[f[0]]["@" & f[1]] = %f[2]
      for ds, p in byName: datasets.add %*{"name": ds, "props": p}
      let used = q("zpool", "list", "-Hp", "-o", "size,allocated", name).strip.split('\t')
      var pool = %*{"name": name, "props": props, "vdevs": vdevs, "datasets": datasets}
      if used.len == 2:
        try:
          pool["size"] = %parseBiggestInt(used[0])
          pool["allocated"] = %parseBiggestInt(used[1])
        except ValueError: discard
      pools.add pool
  writeFileAtomic(dir / "zpools.json", pretty(pools) & "\n", 0o600)
  let net = q("ip", "-j", "addr")
  if net.len > 0: writeFileAtomic(dir / "network.json", net, 0o600)
  if os.supported:
    writeFileAtomic(dir / "architectures", foreignArchs(os, query).join("\n"), 0o600)
    # which files of /etc are the packages' (and their pristine checksums), and every file
    # a package owns, for the services below
    let own = recordOwnership(os)
    var etc = ""
    var conf = initHashSet[string]()
    for (path, md5) in own.conffiles:
      if path.isUnder("/etc"):
        etc.add "c " & md5 & " " & path & "\n"
        conf.incl path
    for path in own.owned:
      if path.isUnder("/etc") and path notin conf and not dirExists(path): etc.add "f " & path & "\n"
    # ucf keeps its own pristine checksums for the config files it manages (php.ini, /etc/default/…)
    for line in (try: readFile("/var/lib/ucf/hashfile") except IOError: "").splitLines:
      let f = line.splitWhitespace
      if f.len == 2 and f[1].isUnder("/etc") and f[1] notin conf:
        etc.add "c " & f[0] & " " & f[1] & "\n"
        conf.incl f[1]
    writeFileAtomic(dir / "etc-packaged", etc, 0o600)
    # versions: a database's data from another major version needs its upgrade, not just a copy
    let versions = if os.family == fDebian: q("dpkg-query", "-W", "-f", "${binary:Package} ${Version}\n")
                   else: q("pacman", "-Q")
    writeFileAtomic(dir / "versions", versions, 0o600)
    writeFileAtomic(dir / "uncovered", uncovered(cfg, own.owned, q), 0o600)
  writeFileAtomic(dir / "filesystems.json",
                  pretty(parseDf(q("df", "-l", "-B1", "--output=target,fstype,size,used")) ) & "\n", 0o600)
  r.log "sysinfo written to " & dir
