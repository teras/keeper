## What differs between the package managers of the hosts keeper rebuilds: Debian and
## its derivatives (apt/dpkg) and Arch and its derivatives (pacman). sysinfo asks here
## what to record at backup time; rebuild asks what to copy, which commands to run and
## what to leave out. Every command goes through a `Query`, so that rebuild logs and
## times it and the tests fake it. Another family is refused, never half-handled:
## `supported` says no and `whyUnsupported` says why.

import std/[os, strutils, sets, sequtils]

type
  Family* = enum fUnknown, fDebian, fArch
  OsInfo* = object
    id*, idLike*, versionId*, codename*, pretty*: string
    family*: Family
  Query* = proc (argv: seq[string]): (int, string)   ## exit code, stdout
  Ownership* = object
    conffiles*: seq[(string, string)]   ## (absolute path, pristine md5) of the package manager's config files
    owned*: HashSet[string]             ## every file an installed package owns (both /bin/x and /usr/bin/x)

const
  DpkgStatus = "/var/lib/dpkg/status"
  DpkgInfo = "/var/lib/dpkg/info"
  PacmanLocal = "/var/lib/pacman/local"
  MergedDirs = ["/bin", "/sbin", "/lib", "/lib32", "/lib64", "/libx32"]   ## symlinks into /usr on merged systems
  ArchRepos = ["core", "extra", "community", "multilib", "core-testing", "extra-testing", "multilib-testing",
               "testing", "community-testing", "kde-unstable", "gnome-unstable", "core-debug", "extra-debug",
               "multilib-debug"]

# ---------------------------------------------------------------- os-release

proc parseOsRelease*(text: string): OsInfo =
  ## os-release(5): KEY=value, the value maybe quoted. The family comes from ID and ID_LIKE.
  for line in text.splitLines:
    let l = line.strip
    if l.startsWith("#") or '=' notin l: continue
    let (k, v0) = (l[0 ..< l.find('=')], l[l.find('=') + 1 .. ^1])
    var v = v0.strip
    if v.len >= 2 and v[0] in {'"', '\''} and v[^1] == v[0]: v = v[1 ..< ^1]
    case k
    of "ID": result.id = v
    of "ID_LIKE": result.idLike = v
    of "VERSION_ID": result.versionId = v
    of "VERSION_CODENAME": result.codename = v
    of "PRETTY_NAME": result.pretty = v
    else: discard
  let ids = @[result.id] & result.idLike.splitWhitespace
  if ids.anyIt(it in ["debian", "ubuntu"]): result.family = fDebian
  elif ids.anyIt(it in ["arch", "archlinux"]): result.family = fArch

proc liveOs*(): OsInfo =
  ## The running system: /etc/os-release, or where it is a symlink to.
  for f in ["/etc/os-release", "/usr/lib/os-release"]:
    if fileExists(f): return parseOsRelease(readFile(f))

proc supported*(o: OsInfo): bool = o.family != fUnknown

proc describe*(o: OsInfo): string =
  ## "Debian GNU/Linux 13 (trixie)", or what the ID says when there is no PRETTY_NAME.
  if o.pretty.len > 0: o.pretty
  elif o.id.len > 0: (o.id & " " & o.versionId).strip
  else: "unknown system"

proc whyUnsupported*(o: OsInfo): string =
  ## Empty when supported; otherwise the message rebuild refuses with.
  if o.supported: ""
  else: o.describe & " (ID=" & o.id & (if o.idLike.len > 0: ", ID_LIKE=" & o.idLike else: "") &
        ") is not a family keeper knows: Debian/Ubuntu (apt) and Arch/Manjaro (pacman) only"

proc rolling(o: OsInfo): bool = o.family == fArch

proc sameRelease*(a, b: OsInfo): bool =
  ## The same distribution and, unless it rolls, the same release (VERSION_ID, and the
  ## codename for a Debian testing without one).
  a.id == b.id and (a.rolling or (a.versionId == b.versionId and a.codename == b.codename))

# ---------------------------------------------------------------- packages (backup time)

proc recordPackages*(o: OsInfo, q: Query): string =
  ## The text of sysinfo/packages: "# apt" or "# pacman", then the packages installed on
  ## purpose, one per line (`apt-mark showmanual`; `pacman -Qqe`). On pacman the ones no
  ## repo has (AUR, local builds: `pacman -Qqm`) are set apart after a "# foreign" line,
  ## since `pacman -S` cannot install them. Empty when the list cannot be read.
  case o.family
  of fDebian:
    let (rc, text) = q(@["apt-mark", "showmanual"])
    if rc == 0: result = "# apt\n" & text
  of fArch:
    let (rc, explicit) = q(@["pacman", "-Qqe"])
    if rc != 0: return
    let (frc, fo) = q(@["pacman", "-Qqm"])
    let foreign = (if frc == 0: fo else: "").splitLines.toHashSet
    var repo, aur: seq[string]
    for p in explicit.splitLines:
      if p.len == 0: continue
      if p in foreign: aur.add p else: repo.add p
    result = "# pacman\n" & repo.join("\n") & "\n"
    if aur.len > 0: result.add "# foreign\n" & aur.join("\n") & "\n"
  of fUnknown: discard

proc parsePackages*(text: string): tuple[family: Family, repo: seq[string], foreign: seq[string]] =
  ## sysinfo/packages back: the family from the first line, the "# foreign" section apart.
  var foreign = false
  for i, line in text.splitLines.toSeq:
    let l = line.strip
    if i == 0:
      result.family = if l == "# apt": fDebian elif l == "# pacman": fArch else: fUnknown
      continue
    if l == "# foreign": foreign = true
    elif l.len > 0 and not l.startsWith("#"):
      if foreign: result.foreign.add l else: result.repo.add l

proc hostArch(): string =
  ## dpkg's name for this machine's architecture.
  when hostCPU == "amd64": "amd64"
  elif hostCPU == "arm64": "arm64"
  elif hostCPU == "i386": "i386"
  elif hostCPU == "arm": "armhf"
  else: hostCPU

proc parseDpkgStatus*(status: string): (seq[string], seq[(string, string)]) =
  ## /var/lib/dpkg/status → (installed packages, their conffiles as (path, pristine md5)).
  ## A removed package's leftovers ("deinstall ok config-files") and obsolete conffiles
  ## (left behind by an older version) are nobody's any more.
  for para in status.split("\n\n"):
    var pkg, arch = ""
    var installed, inConf = false
    var conf: seq[(string, string)]
    for line in para.splitLines:
      if line.startsWith(" ") and inConf:
        let f = line.splitWhitespace
        if f.len >= 2 and "obsolete" notin f[2 .. ^1]: conf.add (f[0], f[1])
        continue
      inConf = line.startsWith("Conffiles:")
      if line.startsWith("Package: "): pkg = line[9 .. ^1].strip
      elif line.startsWith("Architecture: "): arch = line[14 .. ^1].strip
      elif line.startsWith("Status: "): installed = line.endsWith(" installed")
    if not installed or pkg.len == 0: continue
    result[0].add (if arch in ["", "all", hostArch()]: pkg else: pkg & ":" & arch)
    result[1].add conf

proc parsePacmanFiles*(text: string): (seq[string], seq[(string, string)]) =
  ## One /var/lib/pacman/local/<pkg>/files: (the files under %FILES%, directories left
  ## out; the (path, md5) under %BACKUP%), paths made absolute.
  var section = ""
  for line in text.splitLines:
    if line.startsWith("%") and line.endsWith("%"):
      section = line
      continue
    if line.len == 0: continue
    case section
    of "%FILES%":
      if not line.endsWith("/"): result[0].add "/" & line
    of "%BACKUP%":
      let f = line.split('\t')
      if f.len == 2: result[1].add ("/" & f[0], f[1])
    else: discard

proc merged(): seq[(string, string)] =
  ## (/bin, /usr/bin)… for the directories that are symlinks into /usr on this machine.
  for d in MergedDirs:
    if symlinkExists(d):
      let t = expandSymlink(d)
      result.add (d, if t.isAbsolute: t else: "/" & t)

proc withAliases*(paths: HashSet[string], links: seq[(string, string)]): HashSet[string] =
  ## Every path also under its other names: /bin/sh is /usr/bin/sh where /bin → usr/bin,
  ## and /sbin/sh too where /sbin → usr/bin.
  result = paths
  for p in paths:
    var real = p
    for (link, target) in links:
      if p.startsWith(link & "/"): real = target & p[link.len .. ^1]
    result.incl real
    for (link, target) in links:
      if real.startsWith(target & "/"): result.incl link & real[target.len .. ^1]

proc recordOwnership*(o: OsInfo): Ownership =
  ## Read straight from the package database: which files the installed packages own,
  ## and the pristine checksums of their config files.
  var owned = initHashSet[string]()
  case o.family
  of fDebian:
    let (pkgs, conf) = parseDpkgStatus(try: readFile(DpkgStatus) except IOError: "")
    result.conffiles = conf
    for pk in pkgs:
      for name in [pk, pk.split(':')[0]]:   # Multi-Arch: same packages list as <pkg>:<arch>.list
        for line in (try: readFile(DpkgInfo / name & ".list") except IOError: "").splitLines:
          if line.startsWith("/") and line != "/." and not dirExists(line): owned.incl line
  of fArch:
    for kind, dir in walkDir(PacmanLocal):
      if kind != pcDir: continue
      let (files, backup) = parsePacmanFiles(try: readFile(dir / "files") except IOError: "")
      for f in files: owned.incl f
      result.conffiles.add backup
  of fUnknown: discard
  result.owned = withAliases(owned, merged())

# ---------------------------------------------------------------- repos and keys

proc signedBy*(sources: string): seq[string] =
  ## The key files apt's sources name: `Signed-By: <path>…` (deb822) and `[signed-by=<path>]`
  ## (one-line). An inline key (a block in the .sources file) is in /etc already.
  for line in sources.splitLines:
    let l = line.strip
    if l.startsWith("#"): continue
    var vals: seq[string]
    if l.toLowerAscii.startsWith("signed-by:"): vals = l[10 .. ^1].splitWhitespace
    else:
      let i = l.toLowerAscii.find("signed-by=")
      if i >= 0:
        let e = l.find({' ', ']'}, i)
        vals = l[i + 10 ..< (if e < 0: l.len else: e)].split(',')
    for v in vals:
      if v.startsWith("/") and v notin result: result.add v

proc aptSources(etcRoot: string): string =
  for f in @[etcRoot / "apt/sources.list"] & toSeq(walkFiles(etcRoot / "apt/sources.list.d/*")):
    result.add (try: readFile(f) except IOError: "") & "\n"

proc outsideKeys*(o: OsInfo, etcRoot = "/etc"): seq[string] =
  ## Key files the repos are trusted with that live outside /etc, so outside the backup
  ## of /etc: apt's Signed-By under /usr/share/keyrings. pacman has none: its trust is
  ## the keyring under /etc/pacman.d/gnupg, rebuilt from the keyring packages, and a
  ## custom repo's key is imported by hand again (see `customRepos`).
  if o.family == fDebian:
    for k in signedBy(aptSources(etcRoot)):
      if not k.startsWith("/etc/"): result.add k

proc pacmanRepos*(conf: string): seq[string] =
  ## The repositories pacman.conf declares, in order ("[core]"… but not [options]).
  for line in conf.splitLines:
    let l = line.strip
    if l.startsWith("[") and l.endsWith("]") and l != "[options]": result.add l[1 ..< ^1]

proc customRepos*(o: OsInfo, etcRoot = "/etc"): seq[string] =
  ## pacman repos that are not the distribution's own: their signing keys were imported
  ## into the keyring by hand (pacman-key --recv-keys, --lsign-key) and must be again.
  if o.family != fArch: return
  for r in pacmanRepos(try: readFile(etcRoot / "pacman.conf") except IOError: ""):
    if r notin ArchRepos and r notin result: result.add r

proc foreignArchs*(o: OsInfo, q: Query): seq[string] =
  ## dpkg's extra architectures (i386 for wine…); pacman's multilib is a repo in pacman.conf.
  if o.family == fDebian:
    let (rc, text) = q(@["dpkg", "--print-foreign-architectures"])
    if rc == 0:
      for a in text.splitLines:
        if a.strip.len > 0: result.add a.strip

# ---------------------------------------------------------------- rebuild time

proc repoFiles*(o: OsInfo, etcRoot = "/etc"): seq[string] =
  ## The files of /etc (relative, globs) that make the package manager see the host's
  ## repos: copied first, before the packages. pacman: pacman.conf and the files of
  ## pacman.d (mirrorlist and other Include files) but not pacman.d/gnupg, the machine's
  ## keyring: its master key and trust are this machine's own (pacman-key --init,
  ## --populate), and hooks/ are ordinary files for the /etc step.
  case o.family
  of fDebian:
    result = @["apt/sources.list", "apt/sources.list.d/*", "apt/keyrings/*", "apt/trusted.gpg", "apt/trusted.gpg.d/*",
               "apt/preferences.d/*", "apt/auth.conf.d/*"]
  of fArch:
    result = @["pacman.conf"]
    if dirExists(etcRoot / "pacman.d"):
      for kind, f in walkDir(etcRoot / "pacman.d"):
        if kind in {pcFile, pcLinkToFile}: result.add "pacman.d/" & f.extractFilename
  of fUnknown: discard

proc aptSuites*(content: string): seq[string] =
  ## The suites a sources file names: the field after the URI of a `deb`/`deb-src` line,
  ## the values of `Suites:` in deb822.
  for line in content.splitLines:
    let l = line.strip
    if l.startsWith("#"): continue
    if l.toLowerAscii.startsWith("suites:"): result.add l[7 .. ^1].splitWhitespace
    elif l.startsWith("deb ") or l.startsWith("deb-src "):
      var f = l.splitWhitespace[1 .. ^1]
      if f.len > 0 and f[0].startsWith("["):   # options: [arch=amd64 signed-by=…] maybe with spaces
        while f.len > 0 and not f[0].endsWith("]"): f.delete 0
        if f.len > 0: f.delete 0
      if f.len >= 2 and f[0] notin ["cdrom:", "file:"]: result.add f[1]

proc releaseBound*(o: OsInfo, rel, content: string, old: OsInfo): bool =
  ## Whether a repo file is written for the old release: it names its codename as a suite
  ## ("bookworm", "bookworm-security", "noble-updates"). Not copied when the release here
  ## differs: the fresh machine's own sources serve its release. pacman: never.
  if o.family != fDebian or old.codename.len == 0: return false
  for s in aptSuites(content):
    if s == old.codename or s.startsWith(old.codename & "-"): return true

proc addArchs*(o: OsInfo, archs: seq[string]): seq[seq[string]] =
  ## The commands that make the extra architectures known before the repos are read.
  if o.family == fDebian:
    for a in archs: result.add @["dpkg", "--add-architecture", a]

proc refreshCmd*(o: OsInfo): seq[string] =
  ## Reads the repos. pacman: -Syu, not -Sy: on a rolling distribution a package installed
  ## against a newer database than the system was built with is a partial upgrade
  ## (libraries missing their new soname); a fresh install is brought current first.
  case o.family
  of fDebian: @["apt-get", "update"]
  of fArch: @["pacman", "-Syu", "--noconfirm"]
  of fUnknown: @[]

proc availablePackages*(o: OsInfo, q: Query): HashSet[string] =
  ## Every name the repos here offer, without an architecture qualifier.
  let (rc, text) = case o.family
                   of fDebian: q(@["apt-cache", "pkgnames"])
                   of fArch: q(@["pacman", "-Slq"])
                   of fUnknown: (1, "")
  if rc != 0: return
  for line in text.splitLines:
    let n = line.strip.split(':')[0]
    if n.len > 0: result.incl n

proc installCmd*(o: OsInfo, pkgs: seq[string]): seq[string] =
  ## Non-interactive, and never removing a package to make room: apt's --no-remove fails
  ## instead; pacman asks "remove X?" for a conflict and --noconfirm takes the default,
  ## no, so the transaction fails. (A replacement the repo declares — a package renamed —
  ## does go through: that is the repo's word, not a conflict.) --needed: what is here
  ## already is not reinstalled. Config files: the package's are kept where they exist
  ## (--force-confold; pacman writes .pacnew on its own).
  case o.family
  of fDebian: @["apt-get", "install", "-y", "--no-remove", "-o", "Dpkg::Options::=--force-confold"] & pkgs
  of fArch: @["pacman", "-S", "--needed", "--noconfirm"] & pkgs
  of fUnknown: @[]

proc installEnv*(o: OsInfo): seq[(string, string)] =
  ## What keeps the package scripts from asking (debconf).
  if o.family == fDebian: @[("DEBIAN_FRONTEND", "noninteractive")] else: @[]

proc machinePackage*(o: OsInfo, name: string): bool =
  ## Packages that describe the old machine, not the host: its kernels (with their
  ## headers and out-of-tree modules), bootloader, initramfs generator, cloud and
  ## hypervisor guest tools. The fresh machine has its own; these are left out of the
  ## list to install, and named, so that the user knows.
  for p in ["grub", "shim", "systemd-boot", "syslinux", "extlinux", "u-boot", "refind", "cloud-init",
            "cloud-guest-utils", "cloud-initramfs", "initramfs-tools", "dracut", "mkinitcpio", "booster",
            "open-vm-tools", "qemu-guest-agent", "spice-vdagent", "virtualbox-guest", "hyperv-daemons",
            "xe-guest-utilities"]:
    if name.startsWith(p): return true
  case o.family
  of fDebian:
    # nearly every linux-* is a kernel, its headers, modules or tools for one version;
    # the exceptions are the few that serve any kernel
    if name.startsWith("linux-"):
      let what = name[6 .. ^1].split('-')[0]
      return what notin ["base", "libc", "sysctl", "doc", "source", "perf", "cpupower", "firmware"]
    # modules built for one kernel (dkms mkdeb: zfs-modules-6.1.0-1-amd64)
    let i = name.find("-modules-")
    if i >= 0 and name.len > i + 9 and name[i + 9].isDigit: return true
  of fArch:
    if name.startsWith("linux"):
      let r = name[5 .. ^1]   # "", "71", "-lts", "-lts-headers", "612-nvidia", "-meta", "-zfs-meta"
      if r.len == 0 or r[0].isDigit: return true
      for k in ["-lts", "-zen", "-hardened", "-rt", "-headers"]:
        if r.startsWith(k): return true
      # Manjaro's metas: linux-meta, linux-headers-meta, linux-nvidia-meta, linux-zfs-meta…
      if r.endsWith("-meta") and not r.startsWith("-firmware"): return true
    # modules built for one of Arch's kernels: nvidia / nvidia-lts, zfs-linux-zen, acpi_call-lts…
    if name.startsWith("zfs-linux") or name.startsWith("spl-linux"): return true
    for k in ["-arch", "-lts", "-zen", "-hardened", "-rt"]:
      if name.endsWith(k) and not name.endsWith("-dkms" & k): return true
    if name in ["nvidia", "nvidia-open", "broadcom-wl", "r8168", "acpi_call", "tp_smapi", "bbswitch", "vhba-module"]:
      return true
  of fUnknown: discard
  false

proc blocksServices*(o: OsInfo): bool =
  ## Whether package scripts start services on install unless told not to: Debian's do
  ## (invoke-rc.d, stopped by a policy-rc.d exiting 101); Arch's never start anything.
  o.family == fDebian

proc sshUnit*(o: OsInfo): string =
  ## The ssh server's unit: Debian's "ssh" (sshd is an alias), Arch's "sshd".
  if o.family == fArch: "sshd" else: "ssh"

proc wheelGroups*(o: OsInfo): seq[string] =
  ## The group that grants sudo on this family, so that a member of the host's can be
  ## made a member of this machine's.
  case o.family
  of fDebian: @["sudo"]
  of fArch: @["wheel"]
  of fUnknown: @[]
