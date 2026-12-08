## keeper recover → rebuild: this machine, a fresh install of the host's distribution with
## ssh and nothing else, becomes the host again, from the host's last backup of /etc (with
## the sysinfo that travels in it) and its data backups. Step by step, each shown before it
## runs, each skippable:
##
##   repos and keys → packages → users and groups → disks (ZFS pools, other mounts) →
##   the files of /etc → systemd units → data → lingering users → ssh host keys →
##   hostname → timers → keeper install
##
## The /etc of the backup is restored aside (/var/lib/keeper-rebuild), never over the live
## one. Rules rather than lists decide what is copied:
##   - a file a package owns, and a conffile as its package ships it, stays this machine's
##     (the new package's version); only what the admin edited or added is copied;
##   - what describes the old machine (network addressing, boot, kernel modules, disks) is
##     copied only when this is the same hardware (the same network interfaces), or asked;
##   - how the machine is reached (ssh, firewall) is checked after the copy: a config that
##     would not start sshd, or listens on an address this machine lacks, is put back.
## Package scripts may not start services meanwhile (policy-rc.d, where packages do).
## Timers, keeper's included, come last, after the data: nothing may act on half-restored data.
##
## A rehearsal (--rehearsal) rebuilds without becoming the host, to practise on a VM while
## the host lives. One invariant instead of name lists: the units enabled here after the
## rebuild are the ones enabled before it (the host's are only listed, to start by hand);
## the host's users' own units do not start; nothing of the host's network, access, boot or
## identity (hostname, ssh keys) is taken; no lingering, no keeper timers.

import std/[os, strutils, json, tables, sets, posix, sequtils, algorithm, times]
{.push warning[Deprecated]: off.}
import std/md5
{.pop.}
import config, runner, sys, recoverlib, kit, distro
import engines/check

const
  WorkDir = "/var/lib/keeper-rebuild"
  PolicyRc = "/usr/sbin/policy-rc.d"

  NeverCopy = [
    # this machine's own, generated, or done by a step of its own (hostid: the pools step)
    "fstab", "crypttab", "machine-id", "hostname", "hosts", "hostid", "mtab", "adjtime", "resolv.conf",
    "passwd", "passwd-", "shadow", "shadow-", "group", "group-", "gshadow", "gshadow-",
    "subuid", "subuid-", "subgid", "subgid-", ".pwd.lock", "ld.so.cache", "initramfs-tools/conf.d/resume",
    "ssh/ssh_host_*", "keeper/sysinfo/*", "ssl/certs/*", "ca-certificates/extracted/*", "alternatives/*",
    "pacman.d/gnupg/*", "zfs/zpool.cache", "zfs/zfs-list.cache/*", "udev/rules.d/70-persistent-net.rules",
    "systemd/system/keeper@*", "systemd/system/*.wants/*", "systemd/system/*.requires/*",
    "systemd/system/*.upholds/*", "systemd/user/*.wants/*"]
  BootFiles = [
    # how the old machine booted: shown, never applied (the base OS boots its own way)
    "default/grub", "default/grub.d/*", "grub.d/*", "kernel/cmdline", "kernel/install.d/*",
    "initramfs-tools/*", "dracut.conf", "dracut.conf.d/*", "mkinitcpio.conf", "mkinitcpio.d/*", "dkms/*"]
  MachineFiles = [
    # describe the old machine's hardware and network: right on the same hardware, asked otherwise
    "network/*", "netplan/*", "NetworkManager/*", "systemd/network/*", "systemd/resolved.conf",
    "systemd/resolved.conf.d/*", "wpa_supplicant/*", "dhcp/*", "dhcpcd.conf", "resolvconf/*", "dnsmasq.conf",
    "dnsmasq.d/*", "modules", "modules-load.d/*", "modprobe.d/*", "udev/rules.d/*", "mdadm/*", "mdadm.conf",
    "lvm/*", "default/cpufrequtils", "sensors.d/*", "X11/xorg.conf", "X11/xorg.conf.d/*", "hdparm.conf",
    "smartd.conf", "smartmontools/*"]
  AccessFiles = [
    # who gets in, and how: checked after the copy, never taken in a rehearsal
    "ssh/sshd_config", "ssh/sshd_config.d/*", "systemd/system/ssh.socket.d/*", "systemd/system/sshd.socket.d/*",
    "systemd/system/ssh.service.d/*", "systemd/system/sshd.service.d/*", "default/ssh", "conf.d/sshd",
    "hosts.allow", "hosts.deny", "nftables.conf", "nftables.d/*", "iptables/*", "iptables.rules", "ip6tables.rules",
    "ufw/*", "default/ufw", "firewalld/*", "fail2ban/*", "pam.d/*", "security/*", "nsswitch.conf", "sssd/*",
    "krb5.conf", "ldap/*", "nslcd.conf", "login.defs", "securetty", "shells", "nologin", "sudoers", "sudoers.d/*",
    "doas.conf"]
  RehearsalNeverCopy = [
    # the host's duties and the secrets that identify it to other systems (a list, so never
    # complete: the units invariant is what keeps a rehearsal quiet)
    "wireguard/*", "openvpn/*", "libvirt/qemu/autostart/*", "cron.d/*", "crontab", "anacrontab",
    "exports", "exports.d/*", "auto.*", "autofs*", "cloud/*", "keeper/*", "krb5.keytab", "ipsec.secrets",
    "ipsec.d/*", "swanctl/*", "ppp/*secrets", "zerotier-one/*", "tailscale/*", "iscsi/*", "nvme/*",
    "ddclient.conf", "ddclient/*", "inadyn.conf", "machine-info", "samba/*", "postfix/*", "exim4/*"]
  IdentityUnits = [
    # act as the host the moment they run, even once by hand: masked in a rehearsal (a
    # heuristic by behaviour: talks to other systems as the host)
    "wg-quick@*", "wg-watch@*", "openvpn*", "strongswan*", "ipsec*", "tailscaled*", "zerotier*", "nebula*",
    "postfix*", "exim4*", "fetchmail*", "getmail*", "mbsync*", "samba-ad-dc*", "smbd*", "nmbd*", "winbind*",
    "sssd*", "realmd*", "nfs-server*", "keepalived*", "corosync*", "pacemaker*", "bird*", "frr*",
    "isc-dhcp-server*", "kea-*", "dnsmasq*", "ddclient*", "inadyn*", "gitlab-runner*", "act_runner*",
    "mosquitto*", "nut-*", "apcupsd*", "libvirt-guests*", "libvirtd*", "docker*", "containerd*", "podman*",
    "lxd*", "incus*", "avahi-daemon*", "syncthing*", "cron.service", "cronie.service", "anacron*",
    "alertmanager*", "prometheus-alertmanager*", "zabbix*", "telegraf*"]
  Plumbing = [
    # storage that the rebuilt disks need at boot: kept enabled in a rehearsal
    "zfs*", "lvm2*", "dm-event*", "mdmonitor*", "blk-availability*"]
  NetworkUnits = [
    # the host's network: a rehearsal keeps this machine's
    "NetworkManager*", "networking.service", "systemd-networkd*", "systemd-resolved*", "wpa_supplicant*",
    "ModemManager*", "netplan*", "dhcpcd*", "iwd*", "ssh.socket", "ssh.service", "sshd.service", "sshd.socket",
    "cloud-*"]
  NeverRestore = [
    # the OS's own state: the packages made it here; restoring the host's breaks this one
    "/var/lib/dpkg", "/var/lib/apt", "/var/lib/ucf", "/var/cache/apt", "/var/lib/pacman", "/var/cache/pacman",
    "/var/lib/systemd", "/var/lib/dhcp", "/var/lib/NetworkManager", "/var/lib/cloud", "/var/lib/dkms",
    "/var/lib/initramfs-tools", "/var/lib/grub", "/var/log/journal", "/var/lib/docker/overlay2",
    "/var/lib/docker/image", "/var/lib/containers/storage/overlay", "/var/lib/containers/storage/overlay-images",
    "/var/lib/containers/storage/overlay-layers"]
  RehearsalNeverRestore = [
    # what would act as the host once restored: queued mail, cron, VPN and sync identities
    "/var/spool/postfix", "/var/spool/exim4", "/var/spool/cron", "/var/spool/anacron", "/var/lib/tailscale",
    "/var/lib/zerotier-one", "/var/lib/syncthing", "/var/lib/samba/private", "**/.config/syncthing",
    "**/.local/state/syncthing"]
  SystemDirs = ["/usr", "/bin", "/sbin", "/lib", "/lib32", "/lib64", "/libx32", "/boot", "/efi"]
  PoolCreateProps = ["ashift", "autoexpand", "autoreplace", "autotrim", "comment", "compatibility",
                     "delegation", "failmode", "listsnapshots", "multihost"]
  NetFs = ["nfs", "nfs4", "cifs", "smb3", "smbfs", "sshfs", "fuse.sshfs", "glusterfs", "ceph", "davfs", "9p"]

type
  Rebuild = ref object
    h: Host
    old, here: OsInfo            ## the host's distribution (from the sysinfo) and this machine's
    sameOs: bool
    sameHardware: bool           ## the host's network interfaces (by MAC) are all here
    enabledBefore: HashSet[string]   ## units enabled here before the rebuild
    stage: string                ## the restored /etc
    etcTime: string              ## of the snapshot it came from
    policyRc: bool               ## we wrote policy-rc.d
    deferred: seq[(string, string)]  ## the host's timers and paths: armed after the data
    networkCopied: bool
    skippedPools: HashSet[string]    ## pools not rebuilt (root on ZFS): their datasets are plain directories here
    plainDirs: HashSet[string]       ## the host's file systems that are directories of / here, by choice
    byHand: seq[string]          ## what is left for the operator, said again at the end

  Packaged = object
    conffiles: Table[string, string]   ## /etc path → pristine md5
    owned: HashSet[string]             ## /etc paths a package owns (not conffiles)

proc rehearsal(b: Rebuild): bool = b.h.s.rehearsal
proc host(b: Rebuild): string = b.h.kit.host

proc sh(argv: varargs[string]): bool =
  say "$ " & @argv.join(" ")
  interactive(@argv, @[("DEBIAN_FRONTEND", "noninteractive")]) == 0

proc q(b: Rebuild, argv: varargs[string]): (int, string) =
  let o = b.h.s.r.query(@argv, timeout = 600)
  (o.code, o.output)

proc query(b: Rebuild): Query =
  let r = b.h.s.r
  result = proc (argv: seq[string]): (int, string) =
    let o = r.query(argv, timeout = 600)
    (o.code, o.output)

proc matchesAny(rel: string, patterns: openArray[string]): bool =
  for p in patterns:
    if globMatch(p, rel): return true

proc staged(b: Rebuild, rel: string): string = b.stage / rel
proc readStaged(b: Rebuild, rel: string): string =
  try: readFile(b.staged(rel)) except IOError: ""
proc info(b: Rebuild, name: string): string = b.readStaged("keeper/sysinfo/" & name)

proc listSome(items: seq[string], n = 40) =
  for x in items[0 ..< min(n, items.len)]: say "    " & x
  if items.len > n: say "    ... and " & $(items.len - n) & " more"

proc differs(a, b: string): bool =
  ## Content, link target or mode.
  var sa, sb: Stat
  if lstat(a.cstring, sa) != 0 or lstat(b.cstring, sb) != 0: return true
  if S_ISLNK(sa.st_mode) != S_ISLNK(sb.st_mode): return true
  if S_ISLNK(sa.st_mode): return expandSymlink(a) != expandSymlink(b)
  if (sa.st_mode.int and 0o7777) != (sb.st_mode.int and 0o7777) or sa.st_size != sb.st_size: return true
  readFile(a) != readFile(b)

# ---------------------------------------------------------------- the /etc of the backup

proc etcSource(b: Rebuild): bool =
  ## Restores the newest /etc of the host into WorkDir/stage.
  let h = b.h
  var jobs: seq[Job]
  for j in h.cfg.jobs:
    if j.engine == ekRestic and j.source.anyIt("/etc".isUnder(h.cfg.expandHome(it))): jobs.add j
  if jobs.len == 0:
    warn h.kit.host & " has no backup of /etc: nothing to rebuild from"
    return false
  var rs: seq[Repo]
  for r in h.repos:
    for j in jobs:
      if j.name in r.jobs and r notin rs: rs.add r
  rs.sortRepos
  say "trying the repos with " & h.kit.host & "'s /etc ..."
  h.probe(rs)
  var repo: Repo
  while true:
    var items: seq[string]
    for r in rs: items.add r.url & "  - " & r.status
    let c = menu("where from is /etc restored", items)
    if c < 0: return false
    if rs[c].status == "ok":
      repo = rs[c]
      break
    # a cloud behind a browser login may be all that is left: log in, and try again
    let remote = rcloneRemote(rs[c].url)
    if remote.len > 0 and h.needsLogin(remote) and yes("log in to " & remote & " now", true):
      if h.reconnect(remote): h.probe(rs)
    else: warn rs[c].url & " does not open now: " & rs[c].status
  var tags: seq[string]
  for j in jobs:
    if j.name in repo.jobs: tags.add j.name
  var snaps: seq[Snapshot]
  try:
    for s in h.snapshots(repo, h.kit.host):
      if s.tags.anyIt(it in tags): snaps.add s
  except IOError as e:
    warn e.msg
    return false
  if snaps.len == 0:
    warn "no snapshot of " & tags.join(", ")
    return false
  var sitems: seq[string]
  for s in snaps[0 ..< min(20, snaps.len)]: sitems.add s.time & "  " & s.short & "  " & s.tags.join(",")
  let sc = menu("which snapshot (the newest is first)", sitems)
  if sc < 0: return false
  let snap = snaps[sc]
  b.etcTime = snap.time
  let stageRoot = WorkDir / "stage"
  if dirExists(stageRoot / "etc"):
    if not yes(stageRoot & " already holds an /etc: replace it with " & snap.short, true):
      b.stage = stageRoot / "etc"
      return true
    removeDir(stageRoot / "etc")
  createDir(stageRoot)
  setFilePermissions(WorkDir, {fpUserRead, fpUserWrite, fpUserExec})
  let (argv, env) = h.resticEnv(repo)
  if interactive(argv & @["restore", snap.id, "--target", stageRoot, "--include", "/etc"], env) != 0:
    warn "restore of /etc failed"
    return false
  b.stage = stageRoot / "etc"
  if not dirExists(b.stage / "keeper/sysinfo"):
    warn "this /etc has no keeper/sysinfo (a backup older than keeper's sysinfo): " &
         "no package list, no pool layout, no record of which files are the packages'"
  true

# ---------------------------------------------------------------- what this machine is

proc physicalMacs(netJson: string): HashSet[string] =
  ## MACs of the real network interfaces in `ip -j addr` / `ip -j link` output (not bridges,
  ## containers, tunnels or VPNs).
  const Virtual = ["lo", "docker", "veth", "br-", "virbr", "vnet", "tap", "tun", "wg", "lxc", "cni", "podman",
                   "flannel", "cali", "vxlan", "bond", "dummy", "zt", "tailscale"]
  let j = try: parseJson(netJson) except CatchableError: newJArray()
  for n in j.getElems:
    let name = n{"ifname"}.getStr
    if n{"link_type"}.getStr != "ether" or Virtual.anyIt(name.startsWith(it)) or "." in name: continue
    let mac = (if n{"permaddr"}.getStr.len > 0: n{"permaddr"}.getStr else: n{"address"}.getStr).toLowerAscii
    if mac.len > 0: result.incl mac

proc addresses(netJson: string): HashSet[string] =
  let j = try: parseJson(netJson) except CatchableError: newJArray()
  for n in j.getElems:
    for a in n{"addr_info"}.getElems:
      if a{"local"}.getStr.len > 0: result.incl a{"local"}.getStr

proc liveNet(b: Rebuild): string = b.q("ip", "-j", "addr")[1]

proc compare(b: Rebuild): bool =
  ## The host's distribution against this one, its network interfaces against these. False: stop.
  let rel = b.info("os-release")
  b.here = liveOs()
  if not b.here.supported:
    warn b.here.whyUnsupported
    return false
  if rel.len == 0:
    warn "the backup does not say which distribution " & b.h.kit.host & " ran: taken to be this one, " & b.here.describe
    b.old = b.here
  else:
    b.old = parseOsRelease(rel)
  say b.h.kit.host & " ran " & b.old.describe & "; this machine runs " & b.here.describe
  if b.old.family != b.here.family:
    warn "a different family of distributions: its packages and /etc do not fit here."
    warn "install " & b.old.describe & " on this machine, or restore files only."
    return false
  b.sameOs = sameRelease(b.old, b.here)
  if not b.sameOs:
    warn "a different release: repos written for the old one are left out, every file of /etc the"
    warn "packages ship stays as this release has it, and only what the admin edited is copied."
    if not typed("rebuild " & b.old.describe & " on " & b.here.describe, "yes"): return false
  let oldMacs = physicalMacs(b.info("network.json"))
  let liveMacs = physicalMacs(b.liveNet)
  b.sameHardware = oldMacs.len > 0 and oldMacs <= liveMacs
  say (if b.sameHardware: "the same network interfaces as " & b.h.kit.host & ": the same hardware"
       else: "other network interfaces than " & b.h.kit.host & "'s: other hardware (or a VM)")
  true

# ---------------------------------------------------------------- repos and packages

proc repoStep(b: Rebuild) =
  var n = 0
  var bound: seq[string]
  for f in walkDirRec(b.stage, yieldFilter = {pcFile, pcLinkToFile}, relative = true):
    if not f.matchesAny(repoFiles(b.here, b.stage)): continue
    let content = b.readStaged(f)
    if not b.sameOs and releaseBound(b.here, f, content, b.old):
      bound.add f
      continue
    createDir(("/etc" / f).parentDir)
    copyFileWithPermissions(b.staged(f), "/etc" / f)
    inc n
  if bound.len > 0:
    warn $bound.len & " repo files written for " & b.old.describe & " left out (adjust them by hand for this release):"
    listSome(bound)
  # the keys that live outside /etc (/usr/share/keyrings), saved by the sysinfo; never over a package's own
  let keys = b.staged("keeper/sysinfo/keyrings")
  var k = 0
  if dirExists(keys):
    for f in walkDirRec(keys):
      let dest = f[keys.len .. ^1]
      if fileExists(dest): continue
      createDir(dest.parentDir)
      copyFile(f, dest)
      setFilePermissions(dest, {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
      inc k
  say $n & " repo files" & (if k > 0: ", " & $k & " keys from outside /etc" else: "")
  let custom = customRepos(b.here, b.stage)
  if custom.len > 0:
    warn "repos that are not the distribution's own: " & custom.join(" ") & " - their signing keys must be imported"
    warn "first (pacman-key --recv-keys <key> && pacman-key --lsign-key <key>), or the refresh fails"
  for c in addArchs(b.here, b.info("architectures").splitWhitespace): discard sh(c)
  if b.here.family == fArch: say "pacman refreshes by upgrading this machine first (-Syu): no partial upgrades"
  if not sh(refreshCmd(b.here)):
    warn "refreshing the package index failed (above): the packages of the failing repos will be missing"

proc providing*(info: string): seq[string] =
  ## The packages in `pacman -Si` output that provide something under another name.
  var name = ""
  for line in info.splitLines:
    if line.startsWith("Name"): name = line.split(':', 1)[1].strip
    elif line.startsWith("Provides") and name.len > 0:
      if line.split(':', 1)[1].strip != "None" and name notin result: result.add name

proc conflicts*(info: string): Table[string, seq[string]] =
  ## package → the names it conflicts with (versions dropped), from `pacman -Si` output.
  var name = ""
  for line in info.splitLines:
    if line.startsWith("Name"): name = line.split(':', 1)[1].strip
    elif line.startsWith("Conflicts With") and name.len > 0:
      let v = line.split(':', 1)[1].strip
      if v != "None":
        result[name] = v.splitWhitespace.mapIt(it.split({'<', '>', '='})[0])

type Halving* = enum hOk, hFailed, hStop

proc inHalves*(items: seq[string], attempt: proc (piece: seq[string]): Halving): seq[string] =
  ## For a list that failed as a whole: the items that fail on their own, trying halves
  ## (what succeeds is done); on hStop, the ones not yet done too.
  var todo = @[items]
  while todo.len > 0:
    let part = todo.pop
    if part.len <= 1:
      result.add part
      continue
    let half = part.len div 2
    for piece in [part[0 ..< half], part[half .. ^1]]:
      case attempt(piece)
      of hOk: discard
      of hFailed:
        if piece.len == 1: result.add piece
        else: todo.add piece
      of hStop:
        result.add piece
        for t in todo: result.add t
        return

proc packages(b: Rebuild) =
  let text = b.info("packages")
  if text.len == 0:
    warn "no package list in the sysinfo"
    return
  let list = parsePackages(text)
  if list.family != b.here.family:
    warn "the package list is for another package manager"
    return
  let available = availablePackages(b.here, b.query)
  if available.len == 0:
    warn "cannot list the packages of the repos"
    return
  var install, missing, machine: seq[string]
  for p in list.repo:
    if machinePackage(b.here, p.split(':')[0]): machine.add p
    elif p.split(':')[0] in available: install.add p
    else: missing.add p
  if machine.len > 0:
    say $machine.len & " describe the old machine (kernels, boot, guest tools), left out; this one keeps its own:"
    listSome(machine)
  if missing.len > 0:
    warn $missing.len & " not in any repo here (left out):"
    listSome(missing, 80)
  if list.foreign.len > 0:
    warn $list.foreign.len & " were not from a repo (AUR, local builds): build them later as a user, " &
         "with an AUR helper (yay -S / paru -S) or makepkg -si:"
    listSome(list.foreign, 80)
  say $install.len & " packages to install (never removing one to make room: a conflict stops instead)"
  if install.len == 0 or not yes("install them", true): return
  # what the host held back (pacman's IgnorePkg/IgnoreGroup) is about its upgrades, not a
  # first install: pacman would refuse it here, and with it whatever depends on it. The
  # install reads a copy of pacman.conf without them; pacman.conf itself keeps the hold.
  var pacmanConf = ""
  if b.here.family == fArch:
    var held: seq[string]
    var conf: seq[string]
    for line in readFile("/etc/pacman.conf").splitLines:
      let l = line.strip
      if l.startsWith("IgnorePkg") or l.startsWith("IgnoreGroup"):
        let v = l.split('=', 1)
        if v.len == 2: held.add v[1].splitWhitespace
        conf.add "# " & line
      else: conf.add line
    if held.len > 0:
      pacmanConf = WorkDir / "pacman.conf"
      writeFileAtomic(pacmanConf, conf.join("\n") & "\n", 0o644)
      say b.host & " held back " & held.join(" ") & " (IgnorePkg): installed at the repos' version all the same"
      b.byHand.add "held back on " & b.host & ", installed here at the repos' version: " & held.join(" ") &
                   " (downgrade by hand if the hold had a reason)"
  proc cmd(pkgs: seq[string]): seq[string] =
    result = installCmd(b.here, pkgs)
    if result.len > 1 and result[0] == "apt-get":   # a fresh image's own unattended upgrade may hold the lock
      result.insert(["-o", "DPkg::Lock::Timeout=900"], 1)
    if result.len > 1 and result[0] == "pacman" and pacmanConf.len > 0: result.insert(["--config", pacmanConf], 1)
  let env = installEnv(b.here) & @[("NEEDRESTART_MODE", "l")]
  if b.here.family == fDebian:
    # the image's own upgrades would fight for dpkg's lock meanwhile
    discard sh("systemctl", "stop", "apt-daily.timer", "apt-daily-upgrade.timer", "unattended-upgrades.service")
    # modules built by dkms (zfs) need the headers of the kernel that runs here
    let headers = "linux-headers-" & b.q("uname", "-r")[1].strip
    if headers in available: discard interactive(cmd(@[headers]), env)
  # pacman picks a dependency's provider by its name, even when a package of the same
  # transaction provides it too (rpm-tools provides rpmextract, which flatpak-builder needs:
  # pacman takes rpmextract, which conflicts with rpm-tools). The host had its providers
  # installed first; so here: the packages of the list that provide something, then the rest.
  childInterrupted = false
  if b.here.family == fArch:
    var argv = @["pacman"]
    if pacmanConf.len > 0: argv.add ["--config", pacmanConf]
    let info = b.q(argv & @["-Si"] & install)[1]
    # what this machine has, as a dependency only, that the host had not, and that one of the
    # host's packages conflicts with: it stands where the host had another (a provider)
    var hostHad = initHashSet[string]()
    for line in b.info("versions").splitLines:
      let f = line.splitWhitespace
      if f.len >= 1: hostHad.incl f[0]
    let deps = b.q("pacman", "-Qqd")[1].splitLines.toHashSet
    var inTheWay: seq[string]
    for name, cs in conflicts(info):
      if name notin install: continue
      for c in cs:
        if c in deps and c notin hostHad and hostHad.len > 0 and c notin inTheWay: inTheWay.add c
    if inTheWay.len > 0:
      say "installed here as dependencies, not on " & b.host & ", in conflict with its packages: " & inTheWay.join(" ")
      if yes("remove them (what needed them gets " & b.host & "'s package instead)", true):
        discard sh(@["pacman", "-Rdd", "--noconfirm"] & inTheWay)
    let providers = providing(info).filterIt(it in install)
    if providers.len > 0:
      say "first, the " & $providers.len & " that stand in for other packages (Provides): " & providers.join(" ")
      if interactive(cmd(providers), env) != 0 and childInterrupted:
        childInterrupted = false
        warn "install stopped"
        return
  if interactive(cmd(install), env) == 0: return
  if childInterrupted:   # stopped by Ctrl-C, not failed
    childInterrupted = false
    warn "install stopped"
    return
  # one transaction is all or nothing: one package in the way stops them all. Halve the
  # list until what fails is found; every half that installs is done in one go.
  say "the install failed (above): finding the packages in the way, by halves; Ctrl-C stops"
  var runs = 0
  let failed = inHalves(install) do (piece: seq[string]) -> Halving:
    inc runs
    say "(" & $runs & ") " & $piece.len & " packages" & (if piece.len <= 3: ": " & piece.join(" ") else: "")
    result = if interactive(cmd(piece), env) == 0: hOk else: hFailed
    if childInterrupted:
      childInterrupted = false
      if yes("stop looking for them", true): result = hStop
  if failed.len > 0:
    warn $failed.len & " would not install, or were not tried (" & $runs & " runs):"
    listSome(failed, 200)

# ---------------------------------------------------------------- users

type Account = object
  name: string
  uid, gid: int
  gecos, home, shell: string

proc parseAccounts(text: string): seq[Account] =
  for line in text.splitLines:
    let f = line.split(':')
    if f.len >= 7:
      try: result.add Account(name: f[0], uid: parseInt(f[2]), gid: parseInt(f[3]), gecos: f[4], home: f[5], shell: f[6])
      except ValueError: discard

proc groupLines(text: string): seq[seq[string]] =
  for line in text.splitLines:
    let f = line.split(':')
    if f.len >= 4: result.add f

proc rootPassword(b: Rebuild) =
  ## Real mode: root's password as on the host, for a provider's console when ssh is gone.
  for line in b.readStaged("shadow").splitLines:
    let f = line.split(':')
    if f.len > 1 and f[0] == "root" and f[1].len > 1 and f[1][0] notin {'!', '*'}:
      if yes("root's password as on " & b.host & " (for a console login)", false):
        discard b.h.s.r.run Cmd(argv: @["chpasswd", "-e"], stdinData: "root:" & f[1] & "\n", timeout: 30)

proc users(b: Rebuild) =
  ## The host's users and groups that this machine lacks after the packages made theirs:
  ## people (uid ≥ 1000) and system users (a spare one costs nothing, a missing one breaks
  ## the service whose files it owns). Same uid and gid when free; otherwise another, and
  ## the restored files are re-owned by name.
  let old = parseAccounts(b.readStaged("passwd"))
  let oldGroups = groupLines(b.readStaged("group"))
  proc live(): seq[Account] = parseAccounts(readFile("/etc/passwd"))
  proc liveGroups(): seq[seq[string]] = groupLines(readFile("/etc/group"))
  proc groupNamed(name: string): bool = liveGroups().anyIt(it[0] == name)
  proc gidFree(gid: int): bool = not liveGroups().anyIt(it[2] == $gid)
  proc uidFree(uid: int): bool = not live().anyIt(it.uid == uid)
  proc addGroup(name: string, gid: int) =
    if groupNamed(name): return
    var argv = @["groupadd"]
    if gid < 1000: argv.add "-r"
    if gidFree(gid): argv.add ["-g", $gid]
    else: warn "  gid " & $gid & " is taken here: group " & name & " gets another"
    if not sh(argv & @[name]): warn "  groupadd " & name & " failed"
  let shadow = b.readStaged("shadow")
  if not b.rehearsal: b.rootPassword
  let oldAdmin = wheelGroups(b.old)
  let hereAdmin = wheelGroups(b.here)
  for a in old:
    if a.uid == 0 or a.uid >= 60000 or a.name == "nobody": continue
    let person = a.uid >= 1000
    let exists = live().anyIt(it.name == a.name)
    if exists:
      let l = live().filterIt(it.name == a.name)[0]
      if l.uid != a.uid: say "  " & a.name & " is uid " & $l.uid & " here, " & $a.uid & " on " & b.h.kit.host &
                             ": restored files are re-owned by name"
    else:
      var gname = a.name
      for g in oldGroups:
        if g[2] == $a.gid: gname = g[0]
      addGroup(gname, a.gid)
      var shell = a.shell
      if not fileExists(shell):
        warn "  " & shell & " is not here: " & a.name & " gets /bin/bash for now (chsh -s " & shell & " " & a.name & " later)"
        shell = "/bin/bash"
      var argv = @["useradd", "-g", gname, "-d", a.home, "-s", shell, "-c", a.gecos]
      if not person: argv.add "-r"
      if not dirExists(a.home) and person: argv.add "-m"
      else: argv.add "-M"
      if uidFree(a.uid): argv.add ["-u", $a.uid]
      else:
        let other = live().filterIt(it.uid == a.uid)
        warn "  uid " & $a.uid & " is " & (if other.len > 0: other[0].name else: "taken") & " here: " & a.name &
             " gets another; restored files are re-owned by name"
        if person and not yes("  create " & a.name & " with another uid", true): continue
      if not sh(argv & @[a.name]):
        warn "  useradd " & a.name & " failed"
        continue
    var groups: seq[string]
    for g in oldGroups:
      if a.name notin g[3].split(','): continue
      var name = g[0]
      if name in oldAdmin and not groupNamed(name) and hereAdmin.len > 0: name = hereAdmin[0]
      if not groupNamed(name):
        if name == g[0]: addGroup(name, (try: parseInt(g[2]) except ValueError: 1000))
      if groupNamed(name) and name notin groups: groups.add name
    if groups.len > 0 and not sh("usermod", "-a", "-G", groups.join(","), a.name):
      warn "  usermod -G for " & a.name & " failed"
    for line in shadow.splitLines:
      let f = line.split(':')
      if f.len > 1 and f[0] == a.name and f[1].len > 1 and f[1][0] notin {'!', '*'}:
        say "$ chpasswd -e (" & a.name & "'s password from the backup)"
        discard b.h.s.r.run Cmd(argv: @["chpasswd", "-e"], stdinData: a.name & ":" & f[1] & "\n", timeout: 30)
    # rootless containers: their files carry ids from these ranges (a range that overlaps
    # another user's here would mix their files)
    for file in ["subuid", "subgid"]:
      var lines: seq[string]
      var had = false
      for line in (try: readFile("/etc" / file) except IOError: "").splitLines:
        if line.len > 0 and not line.startsWith(a.name & ":"): lines.add line
      for line in b.readStaged(file).splitLines:
        if line.startsWith(a.name & ":"):
          lines.add line
          had = true
      if had:
        proc span(l: string): (int, int) =
          let f = l.split(':')
          try: (parseInt(f[1]), parseInt(f[1]) + parseInt(f[2])) except CatchableError: (0, 0)
        let mine = span(lines[^1])
        for l in lines[0 ..< ^1]:
          let o = span(l)
          if o[0] < mine[1] and mine[0] < o[1]:
            warn "  " & file & ": " & a.name & "'s range overlaps " & l.split(':')[0] & "'s here"
        writeFileAtomic("/etc" / file, lines.join("\n") & "\n", 0o644)

proc idMaps(b: Rebuild): (Table[int, int], Table[int, int]) =
  ## Old uid/gid → the one with the same name here, where they differ.
  var uidByName, gidByName: Table[string, int]
  for a in parseAccounts(readFile("/etc/passwd")): uidByName[a.name] = a.uid
  for g in groupLines(readFile("/etc/group")):
    try: gidByName[g[0]] = parseInt(g[2]) except ValueError: discard
  for a in parseAccounts(b.readStaged("passwd")):
    if a.name in uidByName and uidByName[a.name] != a.uid: result[0][a.uid] = uidByName[a.name]
  for g in groupLines(b.readStaged("group")):
    try:
      if g[0] in gidByName and gidByName[g[0]] != parseInt(g[2]): result[1][parseInt(g[2])] = gidByName[g[0]]
    except ValueError: discard

# ---------------------------------------------------------------- disks

type Disk = object
  name, path, model, serial: string
  size: BiggestInt

proc emptyDisks(b: Rebuild): seq[Disk] =
  ## Unused block devices: a whole disk, a partition, or a volume the operator prepared
  ## (LUKS, LVM, RAID), with nothing on it and nothing below it, not mounted.
  let (rc, o) = b.q("lsblk", "-J", "-b", "-o", "NAME,PATH,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL,SERIAL,RO")
  if rc != 0: return
  var acc: seq[Disk]
  proc walk(ds: JsonNode) =
    for d in ds.getElems:
      if d{"children"} != nil:
        walk(d{"children"})
        continue
      let t = d{"type"}.getStr
      if not (t in ["disk", "part", "crypt", "lvm"] or t.startsWith("raid")) or d{"fstype"}.getStr.len > 0 or
         d{"mountpoint"}.getStr.len > 0 or d{"ro"}.getBool: continue
      acc.add Disk(name: d{"name"}.getStr, path: d{"path"}.getStr, size: d{"size"}.getBiggestInt,
                   model: d{"model"}.getStr, serial: d{"serial"}.getStr)
  walk(parseJson(o){"blockdevices"})
  acc

proc byId(b: Rebuild, dev: string): string =
  ## A stable name for `dev` (/dev/disk/by-id/…), or dev itself.
  if dirExists("/dev/disk/by-id"):
    for kind, l in walkDir("/dev/disk/by-id"):
      if kind == pcLinkToFile and (try: expandFilename(l) except OSError: "") == dev and "-part" notin l and
         not l.extractFilename.startsWith("nvme-eui"):
        return l
  dev

proc showDisks(ds: seq[Disk]) =
  for d in ds: say "    " & d.name.alignLeft(8) & formatSize(d.size).alignLeft(10) & d.model & (if d.serial.len > 0: "  serial " & d.serial else: "")

proc pickDisks(b: Rebuild, what: string, n: int, free: var seq[Disk], exact = false): seq[Disk] =
  ## `n` disks (or more, unless `exact`) out of `free`, their paths stable (by-id); none = skip.
  while true:
    say "  empty disks here:"
    showDisks(free)
    let a = ask("  disks for " & what & " (" & $n & ", names separated by spaces; empty = skip)")
    if a.len == 0: return @[]
    let names = a.splitWhitespace
    var picked: seq[Disk]
    for nm in names:
      for d in free:
        if d.name == nm.replace("/dev/", "") and d notin picked: picked.add d
    if picked.len != names.len or names.len < n or (exact and names.len != n):
      warn "  pick " & $n & " of the disks above"
      continue
    for d in picked: free.delete free.find(d)
    for d in picked:
      var d = d
      d.path = b.byId(d.path)
      result.add d
    return

proc capacity(kind: string, ds: seq[Disk]): BiggestInt =
  ## Roughly what a data vdev of these disks holds, before ZFS's own overhead.
  let smallest = ds.mapIt(it.size).min
  case kind
  of "mirror": smallest
  of "raidz1": smallest * (ds.len - 1)
  of "raidz2": smallest * (ds.len - 2)
  of "raidz3": smallest * (ds.len - 3)
  else: ds.mapIt(it.size).foldl(a + b)

proc vdevMin(kind: string): int =
  case kind
  of "mirror": 2
  of "raidz1": 2
  of "raidz2": 3
  of "raidz3": 4
  else: 1

proc createOpts(b: Rebuild, props: JsonNode, flag: string): seq[string] =
  ## -o/-O options a dataset is created with: its local properties, and its encryption when
  ## it is an encryption root (the key comes from the staged /etc when it was kept there).
  for k, v in props:
    if not k.startsWith("@"): result.add [flag, k & "=" & v.getStr]
  let enc = props{"@encryption"}.getStr
  if enc.len > 0 and props.hasKey("@keyformat"):
    result.add [flag, "encryption=" & enc, flag, "keyformat=" & props{"@keyformat"}.getStr]
    let loc = props{"@keylocation"}.getStr
    if loc.len > 0: result.add [flag, "keylocation=" & loc]
    if props.hasKey("@pbkdf2iters"): result.add [flag, "pbkdf2iters=" & props{"@pbkdf2iters"}.getStr]
    if loc.startsWith("file:///etc/"):
      let key = loc[7 .. ^1]
      if not fileExists(key) and fileExists(b.staged(key[5 .. ^1])):
        createDir(key.parentDir)
        copyFile(b.staged(key[5 .. ^1]), key)
        setFilePermissions(key, {fpUserRead})
        say "  key " & key & " from the backup"
    elif loc == "prompt": say "  encrypted with a passphrase: zfs asks for it"

proc mountpoints(p: JsonNode): seq[(string, string)] =
  ## (dataset, where it mounts) for every dataset of a pool in the sysinfo: its own
  ## mountpoint, or its parent's with its name below; "" for none/legacy/volumes.
  var at: Table[string, string]
  for d in p{"datasets"}.getElems:
    let ds = d{"name"}.getStr
    let props = d{"props"}
    var mp = props{"mountpoint"}.getStr
    if props.hasKey("@volsize"): mp = "none"
    elif mp.len == 0:
      let parent = ds.rsplit('/', 1)[0]
      mp = if '/' notin ds: "/" & ds
           elif at.getOrDefault(parent).len > 0: at[parent] / ds.rsplit('/', 1)[1]
           else: ""
    at[ds] = (if mp in ["none", "legacy", "-"]: "" else: mp)
    result.add (ds, at[ds])

proc mountOk(b: Rebuild, mp: string): bool =
  ## Whether a new file system may be mounted on mp: never over the system's own
  ## directories, and over a directory with files in it only when the operator says so
  ## (what is in it would be hidden: in a rehearsal, maybe the operator's own home).
  const System = ["/", "/usr", "/etc", "/boot", "/var", "/root", "/bin", "/sbin", "/lib", "/lib64", "/opt", "/srv"]
  if mp in System:
    warn "  " & mp & " is this machine's own: not mounted there"
    return false
  if dirExists(mp) and toSeq(walkDir(mp)).len > 0:
    return yes("  " & mp & " has files here; mount over it (they are hidden until it is unmounted)", false)
  true

proc pools(b: Rebuild) =
  let text = b.info("zpools.json")
  let pools = try: parseJson(text) except CatchableError: newJArray()
  if pools.len == 0:
    say "no ZFS pools in the sysinfo"
    return
  if findExe("zpool").len == 0:
    warn "zpool is missing (its package did not install?)" &
         (if b.here.family == fArch: " - on Arch/Manjaro, install the zfs module for this kernel first (zfs-dkms, or linuxNN-zfs)" else: "")
    return
  discard sh("modprobe", "zfs")
  # the pools carry the hostid of the system that last used them: the host's, in real mode
  # (it becomes the host, and its own imports stay valid); never in a rehearsal (two systems
  # with the same hostid defeat the guard against double imports)
  let hostid = b.staged("hostid")
  if not b.rehearsal and fileExists(hostid) and differs(hostid, "/etc/hostid"):
    copyFileWithPermissions(hostid, "/etc/hostid")
    say "/etc/hostid is " & b.host & "'s now"
  var free = b.emptyDisks
  for p in pools:
    let name = p{"name"}.getStr
    let mps = mountpoints(p)
    if mps.anyIt(it[1] == "/"):
      warn "pool " & name & " held " & b.host & "'s root file system: not rebuilt (this machine has its own root);"
      warn "  its datasets' data is restored as directories of this root"
      b.skippedPools.incl name
      continue
    if b.q("zpool", "list", "-H", name)[0] == 0:
      say "pool " & name & " is here already"
      continue
    let (_, importable) = b.q("zpool", "import")
    if importable.splitLines.anyIt(it.strip == "pool: " & name):
      say "pool " & name & " is on disks of this machine (from " & b.host & ")"
      if yes("import it, without mounting yet", true):
        if sh("zpool", "import", "-N", "-f", name):
          for (ds, mp) in mps:
            if mp.len > 0 and b.mountOk(mp): discard sh("zfs", "mount", ds)
      continue
    heading "pool " & name & " - create it again, empty"
    let allocated = p{"allocated"}.getBiggestInt(-1)
    if allocated >= 0:
      say "  was: " & formatSize(p{"size"}.getBiggestInt) & ", " & formatSize(allocated) & " of it used"
    for v in p{"vdevs"}.getElems:
      say "  was: " & (if v{"section"}.getStr.len > 0: v{"section"}.getStr & " " else: "") & v{"kind"}.getStr &
          " of " & $v{"disks"}.len & ": " & v{"disks"}.getElems.mapIt(it.getStr.extractFilename).join(" ")
    var spec: seq[string]
    var section = ""
    var dataVdevs = 0
    var holds = 0'i64
    var number = 0
    for v in p{"vdevs"}.getElems:
      let kind = v{"kind"}.getStr
      let n = max(v{"disks"}.len, vdevMin(kind))
      inc number
      let ds = b.pickDisks((if v{"section"}.getStr.len > 0: v{"section"}.getStr & " " else: "") & kind & " #" & $number,
                           (if kind == "disk": 1 else: n), free, exact = kind == "disk")
      if ds.len == 0: continue
      if v{"section"}.getStr != section:
        section = v{"section"}.getStr
        spec.add (case section
                  of "logs": "log"
                  of "spares": "spare"
                  else: section)
      if kind != "disk": spec.add kind
      spec.add ds.mapIt(it.path)
      if section == "":
        inc dataVdevs
        holds += capacity(kind, ds)
    if dataVdevs == 0:
      warn "no disks: pool " & name & " not created"
      continue
    var argv = @["zpool", "create"]
    for k, v in p{"props"}:
      if k in PoolCreateProps: argv.add ["-o", k & "=" & v.getStr]
    let datasets = p{"datasets"}.getElems
    if datasets.len > 0 and datasets[0]{"name"}.getStr == name:
      argv.add b.createOpts(datasets[0]{"props"}, "-O")
    # nothing is mounted until each mount point is known to be safe
    let rootMp = if mps.len > 0: mps[0][1] else: ""
    let rootOk = rootMp.len > 0 and b.mountOk(rootMp)
    if not rootOk: argv.add ["-O", "canmount=noauto"]
    argv.add name
    argv.add spec
    say "  the new pool holds about " & formatSize(holds)
    if allocated > holds: warn "  " & name & "'s data (" & formatSize(allocated) & ") will not fit in it"
    say "  " & argv.join(" ")
    if not typed("  this erases the disks above", name): continue
    if not sh(argv): continue
    if not rootOk and rootMp.len > 0:
      b.byHand.add "zfs set canmount=on " & name & " (left unmounted: " & rootMp & ")"
    var mountMe: seq[string]
    for d in datasets:
      let ds = d{"name"}.getStr
      if ds == name: continue
      var c = @["zfs", "create", "-p", "-u"]
      let props = d{"props"}
      if props.hasKey("@volsize"):
        c = @["zfs", "create", "-p", "-V", props{"@volsize"}.getStr]
        if props.hasKey("@volblocksize"): c.add ["-o", "volblocksize=" & props{"@volblocksize"}.getStr]
      if props{"@encryptionroot"}.getStr == ds: c.add b.createOpts(props, "-o")
      else:
        for k, v in props:
          if not k.startsWith("@"): c.add ["-o", k & "=" & v.getStr]
      if not sh(c & @[ds]):
        warn "  " & ds & " not created"
        continue
      for (x, mp) in mps:
        if x == ds and mp.len > 0:
          if b.mountOk(mp): mountMe.add ds
          else: b.byHand.add "zfs mount " & ds & " (left unmounted: " & mp & ")"
    for ds in mountMe: discard sh("zfs", "mount", ds)

type FstabLine = object
  spec, mp, fs: string
  fields: seq[string]

proc fstabLines*(text: string): seq[FstabLine] =
  for line in text.splitLines:
    let f = line.splitWhitespace
    if f.len >= 4 and not f[0].startsWith("#"): result.add FstabLine(spec: f[0], mp: f[1], fs: f[2], fields: f)

proc fstabGroups*(lines: seq[FstabLine]): seq[seq[FstabLine]] =
  ## The lines by file system (the same spec: btrfs subvolumes of one disk, bind targets of
  ## one partition), in the order of their first line.
  for l in lines:
    var found = false
    for g in result.mitems:
      if g[0].spec == l.spec:
        g.add l
        found = true
    if not found: result.add @[l]

proc subvol(l: FstabLine): string =
  for o in l.fields[3].split(','):
    if o.startsWith("subvol="): return o[7 .. ^1].strip(chars = {'/'})

proc mounts(b: Rebuild) =
  ## The other file systems of the old fstab, one file system at a time (all its mount
  ## points together: btrfs subvolumes of one disk): as before when it is here, on a new
  ## empty disk otherwise (with its subvolumes), or as plain directories of this root.
  ## What shared the old root's file system (its /var/log, /var/cache subvolumes) belongs
  ## to that root: this machine has its own. Network ones as they were (not in a rehearsal:
  ## it would write into the live host's shares). LVM, RAID and LUKS are not rebuilt: they
  ## are named, to set up by hand before this step.
  const Local = ["ext2", "ext3", "ext4", "xfs", "btrfs", "vfat", "exfat", "f2fs"]
  const RootMps = ["/", "/boot", "/boot/efi", "/efi"]
  proc liveMps(): HashSet[string] =
    for l in fstabLines(readFile("/etc/fstab")): result.incl l.mp
  var notHere: seq[string]
  for line in b.readStaged("crypttab").splitLines:
    if line.strip.len > 0 and not line.strip.startsWith("#"): notHere.add "LUKS: " & line.splitWhitespace[0]
  for line in b.readStaged("mdadm/mdadm.conf").splitLines & b.readStaged("mdadm.conf").splitLines:
    if line.startsWith("ARRAY"): notHere.add "RAID: " & line.splitWhitespace[1]
  var free = b.emptyDisks
  let was = try: parseJson(b.info("filesystems.json")) except CatchableError: newJArray()
  proc add(l: FstabLine, spec: string) =
    ## The line, for spec, into this fstab, `nofail` (a disk missing at boot must not stop
    ## the boot), and mounted, unless what is at its mount point here says otherwise.
    var f = l.fields
    f[0] = spec
    if "nofail" notin f[3].split(','): f[3].add ",nofail"
    if l.fs in NetFs and "_netdev" notin f[3]: f[3].add ",_netdev"
    if not b.mountOk(l.mp):
      b.byHand.add "mount " & l.mp & " (its fstab line is in " & b.stage & "/fstab)"
      return
    writeFileAtomic("/etc/fstab", readFile("/etc/fstab").strip(leading = false) & "\n" & f.join(" ") & "\n", 0o644)
    createDir(l.mp)
    discard sh("systemctl", "daemon-reload")
    if "noauto" notin f[3].split(','): discard sh("mount", l.mp)
  let all = fstabLines(b.readStaged("fstab"))
  for g in fstabGroups(all):
    let spec = g[0].spec
    let fs = g[0].fs
    if g.anyIt(it.mp in RootMps):
      let others = g.filterIt(it.mp notin RootMps and it.fs != "swap").mapIt(it.mp)
      if others.len > 0: say "on " & b.host & "'s root file system, as here: " & others.join(" ")
      continue
    let lines = g.filterIt(it.fs != "swap" and it.mp != "none" and it.mp notin liveMps())
    if lines.len == 0: continue
    let mps = lines.mapIt(it.mp).join(" ")
    if spec.startsWith("/dev/mapper/") or spec.startsWith("/dev/md") or spec.startsWith("/dev/dm-"):
      notHere.add "LVM/RAID/LUKS volume " & spec & " for " & mps
      continue
    if fs in NetFs:
      if b.rehearsal:
        say "  " & mps & " (" & fs & " " & spec & "): not in a rehearsal (the live host's share)"
        continue
      heading mps & " (" & fs & ", " & spec & ")"
      if yes("  mount as on " & b.host, true):
        for l in lines: add(l, spec)
      continue
    if fs == "zfs":
      for l in lines: add(l, spec)   # legacy mountpoints of datasets the pools step made
      continue
    if fs notin Local:
      notHere.add fs & " " & spec & " for " & mps
      continue
    heading mps & " (" & fs & ", " & spec & ")"
    var used = 0'i64
    var size = 0'i64
    for w in was:
      if lines.anyIt(it.mp == w{"target"}.getStr):
        used = max(used, w{"used"}.getBiggestInt)
        size = max(size, w{"size"}.getBiggestInt)
    if size > 0: say "  was: " & formatSize(size) & ", " & formatSize(used) & " of it used"
    let subvols = lines.mapIt(it.subvol).filterIt(it.len > 0)
    if subvols.len > 0: say "  subvolumes: " & subvols.join(" ")
    if (spec.startsWith("UUID=") and b.q("blkid", "-U", spec[5 .. ^1])[0] == 0) or
       (spec.startsWith("LABEL=") and b.q("blkid", "-L", spec[6 .. ^1])[0] == 0):
      say "  its file system is on a disk here"
      if yes("  mount it as before", true):
        for l in lines: add(l, spec)
      continue
    let how = menu(mps & ": its disk is not here", @["a new " & fs & " on an empty disk",
                   "plain directories of this root (no file system of their own)"], back = "skip")
    if how < 0: continue
    if how == 1:
      for l in lines:
        createDir(l.mp)
        b.plainDirs.incl l.mp
      say "  directories of /: " & mps
      continue
    let ds = b.pickDisks(mps & " (a new, empty " & fs & ")", 1, free, exact = true)
    if ds.len == 0: continue
    if used > ds[0].size: warn "  the data (" & formatSize(used) & ") will not fit on " & formatSize(ds[0].size)
    let dev = ds[0].path
    if not typed("  mkfs." & fs & " erases " & dev, dev.extractFilename): continue
    if not sh("mkfs." & fs, dev): continue
    let (rc, uuid) = b.q("blkid", "-s", "UUID", "-o", "value", dev)
    if rc != 0 or uuid.strip.len == 0: continue
    if fs == "btrfs" and subvols.len > 0:
      # the subvolumes the mount points name, on the new file system's top level
      let top = WorkDir / "btrfs-top"
      createDir(top)
      if sh("mount", "-o", "subvolid=5", dev, top):
        for sv in subvols:
          if sv.contains('/'): createDir(top / sv.parentDir)
          discard sh("btrfs", "subvolume", "create", top / sv)
        discard sh("umount", top)
    for l in lines: add(l, "UUID=" & uuid.strip)
  for l in all:
    if l.fs == "swap" and l.spec.startsWith("/") and not l.spec.startsWith("/dev/"): notHere.add "swap file " & l.spec
  if notHere.len > 0:
    warn "not rebuilt here (set them up by hand, then run this step again):"
    listSome(notHere)

# ---------------------------------------------------------------- /etc

proc packaged(b: Rebuild): Packaged =
  ## Which files of the host's /etc its packages own, and how they shipped the conffiles.
  for line in b.info("etc-packaged").splitLines:
    if line.startsWith("f "): result.owned.incl line[2 .. ^1]
    elif line.startsWith("c "):
      let f = line.split(' ', 2)
      if f.len == 3: result.conffiles[f[2]] = f[1]

type EtcPlan = object
  copy, edited, machine, access: seq[string]   ## to copy: as such; edited conffiles (another release); hardware; access
  removed: seq[string]          ## conffiles the host had deleted (its packages still list them): delete here too
  extra: seq[string]            ## access and network files this machine has and the host had not (an image's own)
  boot: seq[string]             ## how the old machine booted: shown only
  skipped: seq[(string, string)]               ## (file, why)

proc planEtc(b: Rebuild): EtcPlan =
  let pk = b.packaged
  let repoPats = repoFiles(b.here, b.stage)
  let known = pk.conffiles.len > 0 or pk.owned.len > 0
  for f in walkDirRec(b.stage, yieldFilter = {pcFile, pcLinkToFile, pcLinkToDir}, relative = true, skipSpecial = true):
    let abs = "/etc/" & f
    let src = b.stage / f
    if f.matchesAny(NeverCopy) or f.matchesAny(repoPats):
      result.skipped.add (f, "this machine's own, or a step of its own"); continue
    if b.rehearsal and f.matchesAny(RehearsalNeverCopy):
      result.skipped.add (f, "the host's duties (rehearsal)"); continue
    var edited = false
    if abs in pk.conffiles:
      if not symlinkExists(src) and getMD5(readFile(src)) == pk.conffiles[abs]:
        result.skipped.add (f, "as its package ships it"); continue
      edited = true
    elif abs in pk.owned:
      result.skipped.add (f, "its package's"); continue
    var st: Stat
    if lstat(abs.cstring, st) == 0:
      if S_ISDIR(st.st_mode):
        result.skipped.add (f, "a directory here"); continue
      if not differs(src, abs): continue
    if f.matchesAny(BootFiles):
      result.boot.add f
      result.skipped.add (f, "how the old machine booted (compare by hand)"); continue
    if f.matchesAny(AccessFiles):
      if b.rehearsal: result.skipped.add (f, "who gets in, and how (rehearsal)")
      else: result.access.add f
    elif f.matchesAny(MachineFiles):
      if b.rehearsal: result.skipped.add (f, "the host's hardware or network (rehearsal)")
      else: result.machine.add f
    elif edited and not b.sameOs: result.edited.add f
    else: result.copy.add f
  if not known: warn "the backup does not say which files of /etc are its packages': every file that differs is copied"
  # what the host deleted: a conffile its packages still list, not in its /etc
  for path, md5 in pk.conffiles:
    let rel = path[5 .. ^1]
    if not fileExists(b.stage / rel) and not symlinkExists(b.stage / rel) and fileExists(path) and
       not rel.matchesAny(NeverCopy) and not rel.matchesAny(BootFiles) and
       not (b.rehearsal and (rel.matchesAny(AccessFiles) or rel.matchesAny(MachineFiles))):
      result.removed.add rel
  # what this machine's image added that the host did not have, where it decides access or
  # the network (cloud-init's sshd drop-in that allows passwords, its netplan for the NIC)
  if not b.rehearsal:
    let mine = recordOwnership(b.here)
    var conf = initHashSet[string]()
    for (path, _) in mine.conffiles: conf.incl path
    for f in walkDirRec("/etc", yieldFilter = {pcFile, pcLinkToFile}, relative = true, skipSpecial = true):
      if not (f.matchesAny(AccessFiles) or f.matchesAny(MachineFiles)) or f.matchesAny(NeverCopy): continue
      if fileExists(b.stage / f) or symlinkExists(b.stage / f): continue
      if ("/etc/" & f) in mine.owned or ("/etc/" & f) in conf: continue
      result.extra.add f

proc copyEtc(b: Rebuild, rel: string, uids, gids: Table[int, int])

proc ensureDir(b: Rebuild, rel: string, uids, gids: Table[int, int]) =
  ## /etc/<rel> and its parents, with the owner and mode they had on the host.
  if rel.len == 0 or rel == "." or dirExists("/etc" / rel): return
  b.ensureDir(rel.parentDir, uids, gids)
  createDir("/etc" / rel)
  var st: Stat
  if stat((b.stage / rel).cstring, st) == 0:
    discard chown(("/etc" / rel).cstring, Uid(uids.getOrDefault(st.st_uid.int, st.st_uid.int)),
                  Gid(gids.getOrDefault(st.st_gid.int, st.st_gid.int)))
    discard chmod(("/etc" / rel).cstring, Mode(st.st_mode.int and 0o7777))

proc copyEtc(b: Rebuild, rel: string, uids, gids: Table[int, int]) =
  let src = b.stage / rel
  let dst = "/etc" / rel
  var st: Stat
  if lstat(src.cstring, st) != 0: return
  b.ensureDir(rel.parentDir, uids, gids)
  var old: Stat
  if lstat(dst.cstring, old) == 0:
    let keep = WorkDir / "etc-before" / rel   # what was here, to put back
    createDir(keep.parentDir)
    if not fileExists(keep) and not symlinkExists(keep):
      moveFile(dst, keep)
    else: removeFile(dst)
  if S_ISLNK(st.st_mode):
    createSymlink(expandSymlink(src), dst)
  else:
    copyFileWithPermissions(src, dst)
  let uid = uids.getOrDefault(st.st_uid.int, st.st_uid.int)
  let gid = gids.getOrDefault(st.st_gid.int, st.st_gid.int)
  discard lchown(dst.cstring, Uid(uid), Gid(gid))
  if not S_ISLNK(st.st_mode): discard chmod(dst.cstring, Mode(st.st_mode.int and 0o7777))

proc revertEtc(rel: string) =
  ## Puts back what was here before copyEtc (or removes what it added).
  let dst = "/etc" / rel
  let keep = WorkDir / "etc-before" / rel
  if fileExists(dst) or symlinkExists(dst): removeFile(dst)
  if fileExists(keep) or symlinkExists(keep): moveFile(keep, dst)

proc session(): (string, string) =
  ## (user, client address) of whoever runs this over ssh.
  let f = upEnv("SSH_CONNECTION").splitWhitespace
  (getEnv("SUDO_USER", "root"), (if f.len > 0: f[0] else: ""))

proc permits(cfg: Table[string, seq[string]], user: string, groups: seq[string]): string =
  ## "" when sshd with this config lets `user` in (by the lists, root login, and a way to
  ## authenticate); otherwise why not.
  let u = user
  proc listed(key, name: string): bool =
    for v in cfg.getOrDefault(key):
      for pat in v.splitWhitespace:
        if globMatch(pat.split('@')[0], name): return true
  if cfg.getOrDefault("allowusers").len > 0 and not listed("allowusers", u): return u & " is not in AllowUsers"
  if listed("denyusers", u): return u & " is in DenyUsers"
  if cfg.getOrDefault("allowgroups").len > 0 and not groups.anyIt(listed("allowgroups", it)):
    return "none of " & u & "'s groups is in AllowGroups"
  if groups.anyIt(listed("denygroups", it)): return "a group of " & u & " is in DenyGroups"
  if u == "root" and cfg.getOrDefault("permitrootlogin").join == "no": return "PermitRootLogin no, and this is root"
  if cfg.getOrDefault("passwordauthentication").join == "no" and cfg.getOrDefault("kbdinteractiveauthentication").join != "yes":
    let home = (try: lookupUser(u).home except OSError: "/home/" & u)
    var hasKey = false
    for v in cfg.getOrDefault("authorizedkeysfile"):
      for t in v.splitWhitespace:
        var path = t.multiReplace(("%h", home), ("%u", u), ("%%", "%"))
        if not path.startsWith("/"): path = home / path
        if (try: readFile(path).strip.len > 0 except IOError: false): hasKey = true
    if not hasKey: return "passwords are off and " & u & " has no key where sshd would look"
  ""

proc sshdConfig(b: Rebuild): Table[string, seq[string]] =
  ## What sshd would do with the config now for this session: `sshd -T -C`, the settings
  ## that decide who gets in (Match blocks evaluated for this user and address).
  const Keys = ["port", "listenaddress", "allowusers", "allowgroups", "denyusers", "denygroups",
                "passwordauthentication", "pubkeyauthentication", "permitrootlogin", "authorizedkeysfile",
                "authenticationmethods", "usepam", "kbdinteractiveauthentication"]
  let sshd = if fileExists("/usr/sbin/sshd"): "/usr/sbin/sshd" elif fileExists("/usr/bin/sshd"): "/usr/bin/sshd" else: "sshd"
  let (user, address) = session()
  var argv = @[sshd, "-T"]
  if address.len > 0: argv.add ["-C", "user=" & user & ",host=" & address & ",addr=" & address]
  let (rc, o) = b.q(argv)
  if rc != 0:
    result["error"] = @["exit " & $rc & ": " & b.h.s.lastLines(2).replace("\n", " ")]
    return
  for line in o.splitLines:
    let f = line.split(' ', 1)
    if f.len == 2 and f[0] in Keys: result.mgetOrPut(f[0], @[]).add f[1]

proc checks(b: Rebuild, copied: seq[string]) =
  ## After the copy: regenerate what is built from the copied files, and run the checker of
  ## every service whose config came over, where that checker is installed. Failures are shown.
  proc any(pats: openArray[string]): bool = copied.anyIt(it.matchesAny(pats))
  var run: seq[seq[string]]
  if any(["locale.gen"]) and findExe("locale-gen").len > 0: run.add @["locale-gen"]
  if any(["ca-certificates.conf", "ca-certificates/*", "ssl/*"]):
    if findExe("update-ca-certificates").len > 0: run.add @["update-ca-certificates"]
    elif findExe("update-ca-trust").len > 0: run.add @["update-ca-trust"]
  if any(["ld.so.conf", "ld.so.conf.d/*"]): run.add @["ldconfig"]
  if any(["aliases"]) and findExe("newaliases").len > 0: run.add @["newaliases"]
  if any(["udev/*"]): run.add @["udevadm", "control", "--reload"]
  for c in run: discard sh(c)
  var failed: seq[string]
  proc check(trigger: openArray[string], argv: seq[string]) =
    if any(trigger) and findExe(argv[0]).len > 0 and not sh(argv): failed.add argv.join(" ")
  check(["nftables.conf", "nftables.d/*"], @["nft", "-c", "-f", "/etc/nftables.conf"])
  check(["nginx/*"], @["nginx", "-t"])
  check(["apache2/*"], @["apache2ctl", "configtest"])
  check(["httpd/*"], @["apachectl", "configtest"])
  check(["caddy/*"], @["caddy", "validate", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"])
  check(["postfix/*"], @["postfix", "check"])
  check(["bind/*", "named.conf*"], @["named-checkconf"])
  check(["haproxy/*"], @["haproxy", "-c", "-f", "/etc/haproxy/haproxy.cfg"])
  if failed.len > 0:
    warn "these do not accept the copied config (the services would not start): " & failed.join("; ")
    b.byHand.add "fix the config that fails: " & failed.join("; ")

proc etcFiles(b: Rebuild) =
  let p = b.planEtc
  say $p.copy.len & " to copy (what the admin edited or added), " & $p.skipped.len & " left out" &
      (if p.edited.len > 0: ", " & $p.edited.len & " edited for the older release" else: "") &
      (if p.machine.len > 0: ", " & $p.machine.len & " of the old machine's hardware and network" else: "") &
      (if p.access.len > 0: ", " & $p.access.len & " of who gets in" else: "") &
      (if p.removed.len > 0: ", " & $p.removed.len & " the host had deleted" else: "") &
      (if p.extra.len > 0: ", " & $p.extra.len & " of this machine's image the host did not have" else: "")
  while true:
    let c = menu("/etc", @["copy (what is replaced or removed is kept under " & WorkDir & "/etc-before)",
                           "list what is copied", "list what is left out, and why"], back = "skip")
    if c < 0: return
    if c == 1:
      for f in p.copy: say "  " & f
      for f in p.edited: say "  (edited, older release) " & f
      for f in p.machine: say "  (hardware, network) " & f
      for f in p.access: say "  (who gets in) " & f
      for f in p.removed: say "  (deleted on the host) " & f
      for f in p.extra: say "  (this image's own) " & f
      continue
    if c == 2:
      for (f, why) in p.skipped: say "  " & f & "  - " & why
      continue
    break
  let (uids, gids) = b.idMaps
  let (user, address) = session()
  let groups = b.q("id", "-Gn", user)[1].splitWhitespace
  let sshBefore = b.sshdConfig
  var copied: seq[string]
  for f in p.copy:
    b.copyEtc(f, uids, gids)
    copied.add f
  if p.edited.len > 0:
    say "edited by the admin for " & b.old.describe & ", over this release's version of the file:"
    listSome(p.edited)
    if yes("copy them too (the old edits; read them against the new files later)", true):
      for f in p.edited:
        b.copyEtc(f, uids, gids)
        copied.add f
      b.byHand.add "compare the edited files written for " & b.old.describe & " with this release's (" &
                   WorkDir & "/etc-before has these)"
  if p.machine.len > 0:
    say "the old machine's network and hardware config:"
    listSome(p.machine)
    let ok = yes(if b.sameHardware: "the same hardware: copy them"
                 else: "OTHER hardware: copy them anyway (it may lose the network)", b.sameHardware)
    if ok:
      for f in p.machine:
        b.copyEtc(f, uids, gids)
        copied.add f
      b.networkCopied = p.machine.anyIt(it.matchesAny(["network/*", "netplan/*", "systemd/network/*", "NetworkManager/*"]))
      if b.networkCopied and not b.sameHardware:
        warn "the old network config is in place: the next boot may come up without this machine's address"
  for f in p.access:
    b.copyEtc(f, uids, gids)
    copied.add f
  if p.removed.len > 0:
    say "deleted on " & b.host & " (its packages still list them):"
    listSome(p.removed)
    if yes("delete them here too", true):
      for f in p.removed:
        let keep = WorkDir / "etc-before" / f
        createDir(keep.parentDir)
        if not fileExists(keep): moveFile("/etc" / f, keep) else: removeFile("/etc" / f)
        copied.add f
  # the image's own files: who gets in always; the network only when the host's replaced it
  let extra = p.extra.filterIt(it.matchesAny(AccessFiles) or b.networkCopied)
  if extra.len > 0:
    say "this machine's image has these, " & b.host & " had not (they decide who gets in" &
        (if b.networkCopied: ", or the network" else: "") & "):"
    listSome(extra)
    if yes("move them away (to " & WorkDir & "/etc-before), so that the host's config is the one that counts", true):
      for f in extra:
        let keep = WorkDir / "etc-before" / f
        createDir(keep.parentDir)
        if not fileExists(keep): moveFile("/etc" / f, keep) else: removeFile("/etc" / f)
        copied.add f
  if p.boot.len > 0:
    say $p.boot.len & " files of how " & b.host & " booted are not applied (this machine boots its own way); " &
        "compare by hand: " & b.stage & "/{" & p.boot[0 ..< min(4, p.boot.len)].join(",") & (if p.boot.len > 4: ",..." else: "") & "}"
  say "copied " & $copied.len & " files"
  # sudo must still work, and still for whoever runs this
  if copied.anyIt(it.startsWith("sudoers")):
    var why = ""
    if findExe("visudo").len > 0 and b.q("visudo", "-c")[0] != 0: why = "sudoers does not parse"
    elif user != "root" and b.q("sudo", "-n", "-l", "-U", user)[1].contains("not allowed"):
      why = user & " could not use sudo any more"
    if why.len > 0:
      warn why & ": the sudoers files are put back as they were here"
      for f in copied:
        if f.startsWith("sudoers"): revertEtc(f)
      b.byHand.add "sudo was not taken from " & b.host & " (" & why & "): its sudoers files are in " & b.stage
  # and ssh must still let this session's user in, from where it came
  let after = b.sshdConfig
  let accessCopied = copied.filterIt(it.matchesAny(AccessFiles))
  var why = ""
  if after.hasKey("error"): why = "sshd would not start: " & after["error"].join
  else:
    let here = addresses(b.liveNet)
    for la in after.getOrDefault("listenaddress"):
      let host = la.rsplit(':', 1)[0].strip(chars = {'[', ']'})
      if host notin ["0.0.0.0", "::"] and host notin here: why = "sshd would listen on " & host & ", not an address of this machine"
    if why.len == 0: why = permits(after, user, groups)
    if b.rehearsal and why.len == 0 and after != sshBefore:
      why = "ssh would answer differently than it does now (rehearsal: this machine keeps its access)"
  if why.len > 0 and accessCopied.len > 0:
    warn why & ": putting back " & accessCopied.join(" ")
    for f in accessCopied: revertEtc(f)
    b.byHand.add "who gets in was not taken from " & b.host & " (" & why & "): its files are in " & b.stage
  elif why.len > 0:
    warn why & " - and nothing of " & b.host & "'s was copied that decides it: check sshd here"
  elif not b.rehearsal:
    let ports = after.getOrDefault("port")
    if ports != sshBefore.getOrDefault("port"):
      warn "after the next restart of ssh it answers on port " & ports.join(",") &
           " (now " & sshBefore.getOrDefault("port").join(",") & "): open it wherever this machine's firewall is"
    # with ssh.socket (Ubuntu), sshd_config's Port is ignored: the socket listens where it says
    if b.q("systemctl", "is-enabled", "ssh.socket")[1].strip == "enabled" and
       not dirExists("/etc/systemd/system/ssh.socket.d") and ports.len > 0 and ports != @["22"]:
      let d = "/etc/systemd/system/ssh.socket.d"
      createDir(d)
      var listen = "[Socket]\nListenStream=\n"
      for p in (ports & sshBefore.getOrDefault("port")).deduplicate: listen.add "ListenStream=" & p & "\n"
      writeFileAtomic(d / "keeper-rebuild.conf", listen, 0o644)
      say "ssh here is socket-activated: " & d & "/keeper-rebuild.conf listens on " &
          (ports & sshBefore.getOrDefault("port")).deduplicate.join(", ")
    b.byHand.add "keep a console at hand for the first reboot: if ssh does not answer, the replaced files are in " &
                 WorkDir & "/etc-before"
  if address.len == 0: say "(not over ssh: who gets in was checked for " & user & " only)"
  b.checks(copied)

# ---------------------------------------------------------------- units

proc enabledNow(b: Rebuild): HashSet[string] =
  let (_, o) = b.q("systemctl", "list-unit-files", "--state=enabled", "--no-legend", "--plain")
  for line in o.splitLines:
    let f = line.splitWhitespace
    if f.len > 0: result.incl f[0]

proc hostUsers(b: Rebuild): seq[Account] =
  for a in parseAccounts(b.readStaged("passwd")):
    if a.uid >= 1000 and a.uid < 60000: result.add a

proc units(b: Rebuild) =
  ## Real: the enabled and masked units of the backup, as the symlinks it had; its timers
  ## and paths wait for the data. Rehearsal: the units enabled here stay what they were.
  let sys = b.stage / "systemd/system"
  var links, missing: seq[(string, string)]   # (relative link, target)
  var hostEnabled = initHashSet[string]()
  if dirExists(sys):
    for f in walkDirRec(sys, yieldFilter = {pcLinkToFile, pcLinkToDir}, relative = true):
      let target = expandSymlink(sys / f)
      let unit = f.extractFilename
      if target != "/dev/null": hostEnabled.incl unit
      if unit.startsWith("keeper@"): continue                 # keeper install, at the end
      let resolved = if target.isAbsolute: target else: ("/etc/systemd/system" / f).parentDir / target
      if target != "/dev/null" and not fileExists(resolved) and not fileExists("/etc/systemd/system" / unit):
        missing.add (f, target)
        continue
      let live = "/etc/systemd/system" / f
      if symlinkExists(live) and expandSymlink(live) == target: continue
      links.add (f, target)
  proc apply(ls: seq[(string, string)]) =
    for (f, t) in ls:
      let live = "/etc/systemd/system" / f
      createDir(live.parentDir)
      if symlinkExists(live) or fileExists(live): removeFile(live)
      createSymlink(t, live)
  if not b.rehearsal:
    let later = links.filterIt(it[1] != "/dev/null" and (it[0].endsWith(".timer") or it[0].endsWith(".path")))
    let now = links.filterIt(it notin later)
    say $now.len & " to enable or mask as on " & b.host & ", " & $later.len & " timers and paths after the data, " &
        $missing.len & " not installed here"
    for (f, t) in missing: say "  not here: " & f
    for (f, t) in now:
      if t == "/dev/null" and f.extractFilename.matchesAny(NetworkUnits):
        warn "  " & b.host & " masks " & f.extractFilename & ": this machine may need it (network, ssh, cloud-init)"
    if now.len > 0 and yes("apply", true): apply(now)
    b.deferred = later
    # what the packages enabled here that the host had not
    let extra = (b.enabledNow - b.enabledBefore).toSeq.filterIt(it notin hostEnabled and
                                                                   not it.matchesAny(Plumbing)).sorted
    if extra.len > 0:
      say "the packages enabled these, " & b.host & " had them off: " & extra.join(" ")
      if yes("disable them, as on " & b.host, true): discard sh(@["systemctl", "disable"] & extra)
  else:
    let masks = links.filterIt(it[1] == "/dev/null")
    let enables = links.filterIt(it[1] != "/dev/null")
    let list = WorkDir / "units-of-" & b.h.kit.host
    writeFileAtomic(list, enables.mapIt(it[0].extractFilename).deduplicate.sorted.join("\n") & "\n", 0o644)
    say "rehearsal: " & $enables.len & " units " & b.host & " had enabled are not enabled here (listed in " &
        list & "; `systemctl start <unit>` tries one); " & $missing.len & " not installed here"
    # the host's masks, but not of what this machine needs to be reached
    let safe = masks.filterIt(not it[0].extractFilename.matchesAny(NetworkUnits))
    if safe.len > 0: apply(safe)
    # what the packages enabled on their own stays off, but the storage the disks need
    let off = (b.enabledNow - b.enabledBefore).toSeq.filterIt(not it.matchesAny(Plumbing) or it.matchesAny(NetworkUnits)).sorted
    if off.len > 0:
      say "rehearsal: disabling what the packages enabled: " & off.join(" ")
      discard sh(@["systemctl", "disable"] & off)
    # and what would act as the host stays off even if started by hand
    let (_, o) = b.q("systemctl", "list-unit-files", "--no-legend", "--plain")
    var mask: seq[string]
    for line in o.splitLines:
      let f = line.splitWhitespace
      if f.len >= 2 and f[0].matchesAny(IdentityUnits) and f[1] notin ["masked", "static", "alias", "generated"] and
         not f[0].contains("@."):
        mask.add f[0]
    for (f, t) in enables:   # instances (wg-quick@<vpn>) are not in list-unit-files
      let unit = f.extractFilename
      if unit.matchesAny(IdentityUnits) and '@' in unit and not unit.contains("@.") and unit notin mask: mask.add unit
    if mask.len > 0:
      say "rehearsal: masking " & mask.join(" ")
      discard sh(@["systemctl", "mask"] & mask)
    # the host's users' own units (under their restored homes) start nothing: their user
    # manager starts an empty target instead of default.target
    writeFileAtomic("/etc/systemd/user/keeper-rehearsal.target",
                    "[Unit]\nDescription=keeper rehearsal: the host's user units stay off\n", 0o644)
    for a in b.hostUsers:
      let live = parseAccounts(readFile("/etc/passwd")).filterIt(it.name == a.name)
      if live.len == 0: continue
      let d = "/etc/systemd/system/user@" & $live[0].uid & ".service.d"
      createDir(d)
      writeFileAtomic(d / "keeper-rehearsal.conf",
                      "# keeper rebuild --rehearsal: " & a.name & "'s units on " & b.h.kit.host & " would act as it\n" &
                      "[Service]\nExecStart=\nExecStart=/usr/lib/systemd/systemd --user --unit=keeper-rehearsal.target\n", 0o644)
    say "rehearsal: the user units of " & b.hostUsers.mapIt(it.name).join(", ") & " do not start (" &
        "/etc/systemd/system/user@<uid>.service.d/keeper-rehearsal.conf)"
  discard sh("systemctl", "daemon-reload")

# ---------------------------------------------------------------- data

proc mountOf(b: Rebuild, path: string): (string, string) =
  ## (mount point, file system type) that path is (or will be) on here.
  var p = path
  while p.len > 1 and not dirExists(p) and not fileExists(p): p = p.parentDir
  let (rc, o) = b.q("findmnt", "-n", "-o", "TARGET,FSTYPE", "-T", p)
  if rc != 0: return ("/", "")
  let f = o.strip.splitWhitespace
  if f.len >= 2: (f[0], f[1]) else: ("/", "")

proc oldMounts(b: Rebuild): seq[string] =
  ## The mount points the host had (its file systems and its ZFS datasets) that are meant
  ## to be file systems of their own here too.
  for w in (try: parseJson(b.info("filesystems.json")) except CatchableError: newJArray()).getElems:
    let t = w{"target"}.getStr
    if t notin b.plainDirs: result.add t
  for p in (try: parseJson(b.info("zpools.json")) except CatchableError: newJArray()).getElems:
    if p{"name"}.getStr in b.skippedPools: continue
    for (ds, mp) in mountpoints(p):
      if mp.startsWith("/") and mp notin b.plainDirs: result.add mp
  result = result.filterIt(it != "/")

proc targetOk(b: Rebuild, path: string, old: seq[string]): string =
  ## "" when restoring path to its own place is safe; otherwise why not: it would land on
  ## another machine's share, or on the root disk where the host had a file system of its own.
  let (mp, fs) = b.mountOf(path)
  if fs in NetFs or fs.startsWith("fuse") or fs.startsWith("nfs"):
    return path & " is on " & fs & " (" & mp & "), a share of another machine"
  var want = "/"
  for m in old:
    if path.isUnder(m) and m.len > want.len: want = m
  if want != "/" and mp != want and not mp.isUnder(want):
    return path & " was on its own file system (" & want & ") on " & b.h.kit.host & "; here it would go to " & mp &
           " (mount it first: the pools and file systems steps)"
  ""

proc reown(root: string, uids, gids: Table[int, int]): int =
  ## Files restic restored with the host's numeric ids get the ids of the same names here.
  if uids.len == 0 and gids.len == 0: return
  proc fix(p: string): int =
    var st: Stat
    if lstat(p.cstring, st) != 0: return
    let u = uids.getOrDefault(st.st_uid.int, st.st_uid.int)
    let g = gids.getOrDefault(st.st_gid.int, st.st_gid.int)
    if u != st.st_uid.int or g != st.st_gid.int:
      discard lchown(p.cstring, Uid(u), Gid(g))
      return 1
  result = fix(root)
  if dirExists(root) and not symlinkExists(root):
    for p in walkDirRec(root, yieldFilter = {pcFile, pcLinkToFile, pcDir, pcLinkToDir}, followFilter = {pcDir}):
      result += fix(p)

proc authorizedKeys(): seq[(string, string)] =
  ## (path, content) of every authorized_keys here now: the way in of whoever runs this.
  for d in toSeq(walkDirs("/home/*")) & @["/root"]:
    let f = d / ".ssh/authorized_keys"
    if fileExists(f): result.add (f, readFile(f))

proc keepWayIn(saved: seq[(string, string)]): int =
  ## After a restore over the homes: the keys that let us in here are still there. How many
  ## were added back.
  for (f, content) in saved:
    let now = try: readFile(f) except IOError: ""
    var add: seq[string]
    for line in content.splitLines:
      if line.strip.len > 0 and line notin now.splitLines: add.add line
    if add.len == 0: continue
    createDir(f.parentDir)
    writeFileAtomic(f, now.strip(leading = false) & (if now.strip.len > 0: "\n" else: "") & add.join("\n") & "\n", 0o600)
    var st: Stat
    if stat(f.parentDir.parentDir.cstring, st) == 0:
      discard chown(f.parentDir.cstring, st.st_uid, st.st_gid)
      discard chown(f.cstring, st.st_uid, st.st_gid)
    say "  kept the way in: " & $add.len & " key(s) of this machine added back to " & f
    result += add.len

proc data(b: Rebuild) =
  ## Every path once, from the newest snapshot that holds it in any repo that answers;
  ## /etc is not restored again. Never onto another machine's share, never onto the root
  ## disk where the host had a file system of its own.
  let h = b.h
  var paths: seq[string]
  var jobsOf: Table[string, seq[string]]
  var derived: Table[string, string]   # path → the job that made the copy (a dump, a frozen copy)
  for j in h.cfg.jobs:
    if j.engine != ekRestic: continue
    for s in j.source:
      let p = h.cfg.expandHome(s)
      if p.isUnder("/etc"): continue
      if p == "/" or (SystemDirs.anyIt(p.isUnder(it)) and not p.isUnder("/usr/local")):
        warn "  " & p & ": the system's own files are not restored over this machine (restore its parts with \"restore files\")"
        continue
      if p notin paths: paths.add p
      jobsOf.mgetOrPut(p, @[]).add j.name
      if j.fromJob.len > 0: derived[p] = j.fromJob
  var rs = h.repos
  rs.sortRepos
  say "trying every repo ..."
  h.probe(rs)
  for r in rs: say "  " & r.url & ": " & r.status
  # a path that only a repo behind an OAuth login holds: offer the login
  var logins: seq[string]
  for r in rs:
    let remote = rcloneRemote(r.url)
    if r.status != "ok" and remote.len > 0 and remote notin logins:
      var only = false
      for p in paths:
        let js = jobsOf[p]
        var elsewhere = false
        for o in rs:
          if o.status == "ok" and o.jobs.anyIt(it in js): elsewhere = true
        if r.jobs.anyIt(it in js) and not elsewhere: only = true
      if only: logins.add remote
  for remote in logins:
    if yes("some paths are only in " & remote & " (rclone), which needs a login: log in now", true) and h.reconnect(remote):
      h.probe(rs)
  var snapsOf = h.snapshotsOf(rs, h.kit.host)
  # per path: the newest snapshot of a job that backs it up, across the repos
  type Pick = tuple[repo: Repo, snap: Snapshot]
  var groups: seq[(Pick, seq[string])]
  var lost: seq[string]
  for p in paths:
    var best: Pick
    for r in rs:
      for s in snapsOf.getOrDefault(r.url):
        if s.tags.anyIt(it in jobsOf[p]) and s.paths.anyIt(p.isUnder(it)) and s.time > best.snap.time:
          best = (r, s)
    if best.snap.id.len == 0:
      lost.add p
      continue
    var found = false
    for g in groups.mitems:
      if g[0].snap.id == best.snap.id and g[0].repo.url == best.repo.url:
        g[1].add p
        found = true
    if not found: groups.add (best, @[p])
  if lost.len > 0:
    warn "no repo that answers now holds these:"
    listSome(lost)
  let (uids, gids) = b.idMaps
  let old = b.oldMounts
  let wayIn = authorizedKeys()
  let excludes = @NeverRestore & (if b.rehearsal: @RehearsalNeverRestore else: @[])
  say "never restored here (this machine's own state" & (if b.rehearsal: ", and in a rehearsal what would act as the host" else: "") &
      "): " & excludes.join(" ")
  var wayInAdded = 0
  for (pick, ps) in groups:
    heading ps.join(" ")
    say "  newest: " & pick.snap.time & " " & pick.snap.short & " (" & pick.snap.tags.join(",") & ", " & pick.repo.url & ")"
    try:
      if b.etcTime.len > 0 and parse(b.etcTime, "yyyy-MM-dd HH:mm") - parse(pick.snap.time, "yyyy-MM-dd HH:mm") > initDuration(days = 1):
        warn "  older than the /etc it goes with (" & b.etcTime & ")"
    except CatchableError: discard
    var bad: seq[string]
    for p in ps:
      let why = b.targetOk(p, old)
      if why.len > 0:
        warn "  " & why
        bad.add p
    let good = ps.filterIt(it notin bad)
    if good.len == 0: continue
    let c = menu(good.join(" "), @["restore all of it", "choose a path"], back = "skip")
    if c < 0: continue
    var chosen = good
    if c == 1:
      let p = h.browse(pick.repo, pick.snap)
      if p.len == 0: continue
      chosen = @[p]
    if not h.restoreSnapshot(pick.repo, pick.snap, chosen, "/", excludes):
      warn "  not restored"
      continue
    var n = 0
    for p in chosen: n += reown(p, uids, gids)
    if n > 0: say "  " & $n & " files re-owned by name (their ids differ here)"
    wayInAdded += keepWayIn(wayIn)
    for p in chosen:
      if p in derived:
        b.byHand.add p & " is a copy made by the job " & derived[p] & " (a dump or a frozen copy): load it into its service by hand"
  if wayInAdded > 0 and not b.rehearsal:
    b.byHand.add "this machine's own ssh keys were added to the restored authorized_keys (to keep you in): " &
                 "remove them once a login with " & b.host & "'s keys works"
  # data from another major version of the software that owns it needs that software's upgrade
  proc versions(text: string): Table[string, string] =
    for line in text.splitLines:
      let f = line.splitWhitespace
      if f.len >= 2: result[f[0].split(':')[0]] = f[1]
  let was = versions(b.info("versions"))
  let now = versions(b.q(if b.here.family == fDebian: @["dpkg-query", "-W", "-f", "${binary:Package} ${Version}\n"]
                         else: @["pacman", "-Q"])[1])
  proc major(v: string): string =
    var x = v
    if ':' in x: x = x.split(':', 1)[1]
    x.split({'.', '-', '+', '~'})[0]
  var skew: seq[string]
  for name, v in now:
    if name in was and major(was[name]) != major(v) and dirExists("/var/lib" / name.split('-')[0]):
      skew.add name & " " & was[name] & " -> " & v
  if skew.len > 0:
    warn "another major version here than on " & b.host & ", with data in /var/lib (a database's files may need its upgrade, or the dump):"
    listSome(skew)
    b.byHand.add "check the data of the software whose major version changed: " & skew.join(", ")

# ---------------------------------------------------------------- the rest

proc linger(b: Rebuild) =
  for u in b.info("linger").splitLines:
    if u.len > 0: discard sh("loginctl", "enable-linger", u)

proc hostKeys(b: Rebuild) =
  var files: seq[(string, string, int)]   # (name, data, mode)
  for f in b.h.kit.files:
    if f.path.startsWith("/etc/ssh/ssh_host_"): files.add (f.path.extractFilename, f.data, f.mode)
  if files.len == 0 and dirExists(b.stage / "ssh"):
    for kind, f in walkDir(b.stage / "ssh"):
      if f.extractFilename.startsWith("ssh_host_"):
        var st: Stat
        discard stat(f.cstring, st)
        files.add (f.extractFilename, readFile(f), st.st_mode.int and 0o777)
  if files.len == 0:
    say "no ssh host keys in the kit or the backup"
    return
  say "this machine takes " & b.h.kit.host & "'s ssh identity: the next ssh to it warns that the key changed" &
      (if b.rehearsal: " (in a rehearsal it means two machines answer with the host's key: rather not)" else: "")
  if not yes("replace the host keys (" & $files.len & " files) and restart ssh", not b.rehearsal): return
  for (name, data, mode) in files:
    writeFileAtomic("/etc/ssh" / name, data, mode)
  discard sh("systemctl", "restart", sshUnit(b.here))

proc mergedHosts(b: Rebuild, host: string): string =
  ## This machine's /etc/hosts (its loopback and IPv6 lines) with the host's names for other
  ## machines; the host's own old address is left out when this machine does not have it.
  let here = addresses(b.liveNet)
  let oldOwn = addresses(b.info("network.json"))
  var lines: seq[string]
  for line in readFile("/etc/hosts").splitLines:
    let f = line.splitWhitespace
    if f.len >= 2 and f[0] == "127.0.1.1": continue
    lines.add line
  lines.insert("127.0.1.1\t" & host, min(1, lines.len))
  for line in b.readStaged("hosts").splitLines:
    let f = line.splitWhitespace
    if f.len < 2 or f[0].startsWith("#") or f[0].startsWith("127.") or f[0] == "::1" or f[0].startsWith("ff0") or
       f[0].startsWith("fe00"): continue
    if f[0] in oldOwn and f[0] notin here: continue
    if line notin lines: lines.add line
  lines.join("\n").strip(leading = false) & "\n"

proc hostname(b: Rebuild) =
  let host = b.h.kit.host
  if not yes("set the hostname to " & host, true): return
  discard sh("hostnamectl", "set-hostname", host)
  writeFileAtomic("/etc/hosts", b.mergedHosts(host), 0o644)
  say "/etc/hosts: this machine's, with " & host & "'s names for the others"
  if dirExists("/etc/cloud") and findExe("cloud-init").len > 0:
    # the image's cloud-init would set its own hostname and network again at every boot
    let cfg = "/etc/cloud/cloud.cfg.d/99-keeper-rebuild.cfg"
    let text = "# keeper rebuild: this machine is " & host & " now\npreserve_hostname: true\nmanage_etc_hosts: false\n" &
               (if b.networkCopied: "network: {config: disabled}\n" else: "")
    say "cloud-init is here: without a word it sets the hostname" & (if b.networkCopied: " and the network" else: "") &
        " again at every boot"
    if yes("write " & cfg & " so it does not", true): writeFileAtomic(cfg, text, 0o644)

proc timers(b: Rebuild) =
  ## The host's timers and paths, once the data is back.
  if b.deferred.len == 0:
    say "no timers or paths of " & b.h.kit.host & " left to enable"
    return
  say b.deferred.mapIt(it[0].extractFilename).join(" ")
  if not yes("enable them (they act on the restored data)", true): return
  for (f, t) in b.deferred:
    let live = "/etc/systemd/system" / f
    createDir(live.parentDir)
    if symlinkExists(live) or fileExists(live): removeFile(live)
    createSymlink(t, live)
  discard sh("systemctl", "daemon-reload")

proc install(b: Rebuild) =
  say "keeper's timers start the backups again: only after the data is back and looks right."
  if not yes("install keeper and its timers now", false): return
  let self = getAppFilename()
  discard sh(self, "install", "--config", b.h.kit.config)

var policyRcWritten = false   # for rebuildCleanup, on a Ctrl-C at a prompt

proc policyRcOn(b: Rebuild) =
  if not blocksServices(b.here) or fileExists(PolicyRc): return
  writeFileAtomic(PolicyRc, "#!/bin/sh\n# keeper rebuild: package scripts start no services\nexit 101\n", 0o755)
  b.policyRc = true
  policyRcWritten = true

proc rebuildCleanup*() =
  ## What a rebuild must not leave behind however it ends: the policy-rc.d it wrote would
  ## keep package scripts from starting services for good.
  if policyRcWritten and fileExists(PolicyRc) and "keeper rebuild" in readFile(PolicyRc): removeFile(PolicyRc)
  policyRcWritten = false

proc policyRcOff(b: Rebuild) =
  if b.policyRc: rebuildCleanup()
  b.policyRc = false

proc notRebuilt(b: Rebuild) =
  ## What the host's services ran that no package and no backup held: nothing brings it back.
  let lines = b.info("uncovered").strip.splitLines.filterIt(it.len > 0)
  if lines.len == 0: return
  warn "not rebuilt - the host's services ran these, which no package and no backup holds:"
  listSome(lines, 100)

proc hostAlive(b: Rebuild): string =
  ## An address where the host still answers with its own ssh host key, or "".
  var keys: seq[string]
  for f in walkFiles(b.stage / "ssh/ssh_host_*_key.pub"):
    let k = readFile(f).splitWhitespace
    if k.len >= 2: keys.add k[1]
  if keys.len == 0 or findExe("ssh-keyscan").len == 0: return ""
  var ports = @["22"]
  for line in b.readStaged("ssh/sshd_config").splitLines:
    let f = line.splitWhitespace
    if f.len == 2 and f[0].toLowerAscii == "port" and f[1] notin ports: ports.add f[1]
  let here = addresses(b.liveNet)
  for a in addresses(b.info("network.json")):
    if a in here or a.startsWith("127.") or a == "::1" or a.startsWith("fe80"): continue
    for p in ports:
      let (_, o) = b.q("ssh-keyscan", "-T", "3", "-p", p, a)
      for line in o.splitLines:
        let f = line.splitWhitespace
        if f.len >= 3 and f[2] in keys: return a & ":" & p

proc sameLan(b: Rebuild): string =
  ## A network of the host's (IPv4) that this machine is on too, or "".
  proc nets(netJson: string): seq[(uint32, uint32)] =
    let j = try: parseJson(netJson) except CatchableError: newJArray()
    for n in j.getElems:
      for a in n{"addr_info"}.getElems:
        if a{"family"}.getStr != "inet" or a{"local"}.getStr.startsWith("127."): continue
        let parts = a{"local"}.getStr.split('.')
        if parts.len != 4: continue
        var ip = 0'u32
        for x in parts: ip = (ip shl 8) or uint32(parseInt(x))
        let bits = a{"prefixlen"}.getInt
        let mask = if bits == 0: 0'u32 else: not ((1'u32 shl (32 - bits)) - 1)
        result.add (ip and mask, mask)
  let mine = nets(b.liveNet)
  for (net, mask) in nets(b.info("network.json")):
    for (n2, m2) in mine:
      if net == n2 and mask == m2:
        return $(net shr 24) & "." & $((net shr 16) and 255) & "." & $((net shr 8) and 255) & "." & $(net and 255)

proc rebuild*(h: Host) =
  if not isRoot():
    warn "rebuild needs root"
    return
  let b = Rebuild(h: h)
  if b.q("systemd-detect-virt", "-c")[0] == 0:
    warn "this is a container: it has no disks, kernel modules or hostname of its own to rebuild. Restore files instead."
    return
  b.enabledBefore = b.enabledNow
  heading "rebuild this machine as " & h.kit.host & (if b.rehearsal: " - REHEARSAL" else: "")
  say "rebuilt: repos, packages, users, ZFS pools and file systems on empty disks, the admin's /etc, units, data."
  say "never: the root file system, boot loader, kernel, initramfs, LVM/RAID/LUKS, swap (this machine's own);"
  say "what lives on other systems (DNS, port forwards, VPN peers, cloud logins); databases are restored as files."
  if upEnv("TMUX").len == 0 and upEnv("STY").len == 0:
    warn "not inside tmux or screen: a dropped connection stops a long restore half-way."
  if not b.rehearsal:
    warn "not a rehearsal: this machine becomes " & h.kit.host & " (network, VPN, mail, its timers, keeper's)."
    warn "while the real " & h.kit.host & " lives, use --rehearsal."
    if not typed("go on", h.kit.host): return
  if not b.etcSource: return
  if not b.compare: return
  if not b.rehearsal:
    let alive = b.hostAlive
    if alive.len > 0:
      warn h.kit.host & " answers at " & alive & " with its own ssh key: it lives. Use --rehearsal."
      return
  else:
    let lan = b.sameLan
    if lan.len > 0:
      warn "this machine is on " & h.kit.host & "'s own network (" & lan & "): whatever you start by hand here"
      warn "reaches the host's peers as the host. A rehearsal belongs on a network of its own (NAT)."
  b.policyRcOn
  defer: b.policyRcOff
  type Step = tuple[name: string, run: proc (b: Rebuild) {.nimcall.}]
  var steps: seq[Step]
  steps.add ("repos and keys", repoStep)
  steps.add ("packages", packages)
  steps.add ("ZFS pools", pools)
  steps.add ("other file systems", mounts)
  steps.add ("users and groups", users)   # after the disks: new homes go where the host had them
  steps.add ("the files of /etc", etcFiles)
  steps.add ("systemd units", units)
  steps.add ("data", data)
  if not b.rehearsal: steps.add ("lingering users", linger)
  steps.add ("ssh host keys", hostKeys)
  if not b.rehearsal:
    steps.add ("hostname", hostname)
    steps.add ("timers", timers)
    steps.add ("keeper install", install)
  var i = 0
  while i < steps.len:
    var items: seq[string]
    for k, st in steps: items.add (if k < i: "done  " elif k == i: "next  " else: "      ") & st.name
    let c = menu("rebuild of " & h.kit.host & ": steps", @["run the next step: " & steps[i].name, "skip it"] &
                 items.mapIt("  " & it), back = "stop")
    if c < 0: break
    if c == 1:
      inc i
      continue
    if c >= 2:
      i = c - 2   # jump to a step (again, or ahead)
      continue
    heading steps[i].name
    try: steps[i].run(b)
    except Quit:
      say "stopped in " & steps[i].name
      break
    except CatchableError as e: warn steps[i].name & ": " & e.msg
    inc i
  b.policyRcOff
  heading (if i >= steps.len: "rebuild done" else: "rebuild stopped")
  b.notRebuilt
  if b.rehearsal:
    b.byHand.add "keeper's own config stayed in the stage: keeper validate --config " & b.stage & "/keeper/keeper.toml"
  if b.byHand.len > 0:
    writeFileAtomic(WorkDir / "by-hand", b.byHand.join("\n") & "\n", 0o600)
    warn "left for you (also in " & WorkDir & "/by-hand):"
    for x in b.byHand: say "  - " & x
  say "the restored /etc is in " & WorkDir & "/stage (it holds secrets: remove it when done)."
  say "reboot, then check: zpool status, mounts, services (systemctl --failed), ssh from where you came."
  if b.rehearsal:
    say "rehearsal: none of the host's units, network, access, hostname or keeper timers were taken;"
    say "the units it had enabled are listed in " & WorkDir & "/units-of-" & h.kit.host & "."
