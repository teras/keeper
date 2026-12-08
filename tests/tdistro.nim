import std/[unittest, strutils, sets, os, tempfiles, sequtils]
import distro

# os-release of Debian 13, Ubuntu 24.04 and Manjaro, as of 2026-10
const
  Debian13 = """
PRETTY_NAME="Debian GNU/Linux 13 (trixie)"
NAME="Debian GNU/Linux"
VERSION_ID="13"
VERSION="13 (trixie)"
VERSION_CODENAME=trixie
DEBIAN_VERSION_FULL=13.7
ID=debian
HOME_URL="https://www.debian.org/"
"""
  Noble = """
PRETTY_NAME="Ubuntu 24.04.5 LTS"
NAME="Ubuntu"
VERSION_ID="24.04"
VERSION="24.04.5 LTS (Noble Numbat)"
VERSION_CODENAME=noble
ID=ubuntu
ID_LIKE=debian
UBUNTU_CODENAME=noble
"""
  Manjaro = """
NAME="Manjaro Linux"
PRETTY_NAME="Manjaro Linux"
ID=manjaro
ID_LIKE=arch
BUILD_ID=rolling
"""
  Fedora = """
NAME="Fedora Linux"
VERSION="42 (Server Edition)"
ID=fedora
VERSION_ID=42
PRETTY_NAME="Fedora Linux 42 (Server Edition)"
"""

let deb = parseOsRelease(Debian13)
let ubu = parseOsRelease(Noble)
let man = parseOsRelease(Manjaro)
let fed = parseOsRelease(Fedora)

proc fake(answers: openArray[(string, (int, string))]): Query =
  ## A Query that answers from a table keyed by the command's first two words.
  let a = @answers
  proc (argv: seq[string]): (int, string) =
    for (k, v) in a:
      if argv.join(" ").startsWith(k): return v
    (127, "")

suite "os-release":
  test "families":
    check deb.family == fDebian and deb.id == "debian" and deb.versionId == "13" and deb.codename == "trixie"
    check ubu.family == fDebian and ubu.id == "ubuntu" and ubu.idLike == "debian" and ubu.codename == "noble"
    check man.family == fArch and man.id == "manjaro" and man.versionId == "" and man.codename == ""
    check fed.family == fUnknown
    check parseOsRelease("ID=arch\nID_LIKE=\n").family == fArch
  test "supported and refused":
    check deb.supported and ubu.supported and man.supported and not fed.supported
    check deb.whyUnsupported == ""
    check "Fedora Linux 42 (Server Edition)" in fed.whyUnsupported and "ID=fedora" in fed.whyUnsupported
    check "pacman" in fed.whyUnsupported
    check parseOsRelease("").whyUnsupported.startsWith("unknown system")
  test "describe":
    check deb.describe == "Debian GNU/Linux 13 (trixie)"
    check parseOsRelease("ID=debian\nVERSION_ID=\"12\"\n").describe == "debian 12"
  test "same release":
    check sameRelease(deb, parseOsRelease(Debian13))
    check not sameRelease(deb, ubu)
    check not sameRelease(deb, parseOsRelease("ID=debian\nVERSION_ID=\"12\"\nVERSION_CODENAME=bookworm\n"))
    check sameRelease(man, parseOsRelease("ID=manjaro\nID_LIKE=arch\nVERSION_ID=25.0\n"))   # rolling
    check not sameRelease(man, parseOsRelease("ID=arch\n"))

suite "packages":
  test "record and parse: pacman with foreign":
    let q = fake({"pacman -Qqe": (0, "bash\nbrave-bin\npacman\nyay\n"), "pacman -Qqm": (0, "brave-bin\nyay\n")})
    let text = recordPackages(man, q)
    check text == "# pacman\nbash\npacman\n# foreign\nbrave-bin\nyay\n"
    let p = parsePackages(text)
    check p.family == fArch and p.repo == @["bash", "pacman"] and p.foreign == @["brave-bin", "yay"]
  test "record and parse: pacman without foreign":
    let text = recordPackages(man, fake({"pacman -Qqe": (0, "bash\n"), "pacman -Qqm": (1, "")}))
    check text == "# pacman\nbash\n" and "# foreign" notin text
    check parsePackages(text).foreign.len == 0
  test "record and parse: apt":
    let text = recordPackages(deb, fake({"apt-mark showmanual": (0, "bash\nlibc6:i386\nvim\n")}))
    check text == "# apt\nbash\nlibc6:i386\nvim\n"
    let p = parsePackages(text)
    check p.family == fDebian and p.repo == @["bash", "libc6:i386", "vim"] and p.foreign.len == 0
  test "nothing when the query fails, or the family is unknown":
    check recordPackages(deb, fake({"apt-mark": (1, "")})) == ""
    check recordPackages(man, fake({"pacman -Qqe": (1, "")})) == ""
    check recordPackages(fed, fake([])) == ""
    check parsePackages("").family == fUnknown
    check parsePackages("# dnf\nbash\n").family == fUnknown
  test "available":
    check availablePackages(deb, fake({"apt-cache pkgnames": (0, "bash\nlibc6:i386\n\nvim\n")}) ) ==
          ["bash", "libc6", "vim"].toHashSet
    check availablePackages(man, fake({"pacman -Slq": (0, "acl\namd-ucode\n")})) == ["acl", "amd-ucode"].toHashSet
    check availablePackages(man, fake({"pacman -Slq": (1, "acl\n")})).len == 0
  test "foreign architectures":
    check foreignArchs(ubu, fake({"dpkg --print-foreign-architectures": (0, "i386\n")})) == @["i386"]
    check foreignArchs(deb, fake({"dpkg --print-foreign-architectures": (0, "\n")})).len == 0
    check foreignArchs(man, fake([])).len == 0
    check addArchs(ubu, @["i386"]) == @[@["dpkg", "--add-architecture", "i386"]]
    check addArchs(man, @["i386"]).len == 0

suite "ownership":
  test "dpkg status (a Debian server)":
    # openssh-server's paragraph, podman's obsolete conffiles, a removed package, Multi-Arch: same
    let status = """
Package: openssh-server
Status: install ok installed
Priority: optional
Section: net
Architecture: amd64
Multi-Arch: foreign
Version: 1:10.0p1-7+deb13u4
Conffiles:
 /etc/default/ssh 500e3cf069fe9a7b9936108eb9d9c035
 /etc/pam.d/sshd 72487a556c4f0e23fd25ce21fc294ca8
 /etc/ssh/moduli c98cdde8efe28fedcde0028e61b5a53c
Description: secure shell (SSH) server, for secure access from remote machines
 sshd replaces the insecure rshd program, which is obsolete for most
 purposes.

Package: podman
Status: install ok installed
Architecture: amd64
Conffiles:
 /etc/cni/net.d/87-podman-ptp.conflist 9620d496ba7f35ac991f057152a9b93a obsolete
 /etc/containers/libpod.conf ceec5a77b5f6a56d212eeed7b707d322 obsolete
 /etc/containers/registries.conf 8f21d6a6a0d5b3c4ea6f3c4ad6a0d6d8

Package: autoconf
Status: deinstall ok config-files
Architecture: all
Conffiles:
 /etc/emacs/site-start.d/50autoconf.el 297521889d690871ec9d89c5eeff745a

Package: bind9-libs
Status: install ok installed
Architecture: amd64
Multi-Arch: same

Package: libc6
Status: install ok installed
Architecture: i386
Multi-Arch: same

"""
    let (pkgs, conf) = parseDpkgStatus(status)
    check pkgs == @["openssh-server", "podman", "bind9-libs", "libc6:i386"]
    check conf == @[("/etc/default/ssh", "500e3cf069fe9a7b9936108eb9d9c035"),
                    ("/etc/pam.d/sshd", "72487a556c4f0e23fd25ce21fc294ca8"),
                    ("/etc/ssh/moduli", "c98cdde8efe28fedcde0028e61b5a53c"),
                    ("/etc/containers/registries.conf", "8f21d6a6a0d5b3c4ea6f3c4ad6a0d6d8")]
  test "pacman files (a Manjaro desktop)":
    let files = """
%FILES%
etc/
etc/makepkg.conf
etc/makepkg.conf.d/
etc/makepkg.conf.d/rust.conf
etc/pacman.conf
usr/
usr/bin/
usr/bin/makepkg
usr/bin/pacman
usr/lib/libalpm.so.16.0.1

%BACKUP%
etc/pacman.conf	47c9e0074630d9c0517c238d2628881d
etc/makepkg.conf	073a012e695d9b44536385ba44bf067f
etc/makepkg.conf.d/rust.conf	cf4e30d77bb0190acc0d521d22202d20

"""
    let (owned, backup) = parsePacmanFiles(files)
    check owned == @["/etc/makepkg.conf", "/etc/makepkg.conf.d/rust.conf", "/etc/pacman.conf", "/usr/bin/makepkg",
                     "/usr/bin/pacman", "/usr/lib/libalpm.so.16.0.1"]
    check backup == @[("/etc/pacman.conf", "47c9e0074630d9c0517c238d2628881d"),
                      ("/etc/makepkg.conf", "073a012e695d9b44536385ba44bf067f"),
                      ("/etc/makepkg.conf.d/rust.conf", "cf4e30d77bb0190acc0d521d22202d20")]
    check parsePacmanFiles("%FILES%\nusr/\n")[0].len == 0
  test "merged /usr aliases":
    let both = withAliases(["/usr/bin/pacman", "/sbin/fsck", "/etc/pacman.conf"].toHashSet,
                           @[("/bin", "/usr/bin"), ("/sbin", "/usr/bin")])
    check both == ["/usr/bin/pacman", "/bin/pacman", "/sbin/pacman", "/sbin/fsck", "/usr/bin/fsck", "/bin/fsck",
                   "/etc/pacman.conf"].toHashSet
  test "this machine":
    let live = liveOs()
    if live.family == fArch and dirExists("/var/lib/pacman/local"):
      let own = recordOwnership(live)
      var md5 = ""
      for (p, m) in own.conffiles:
        if p == "/etc/pacman.conf": md5 = m
      check md5.len == 32 and md5.allCharsInSet(HexDigits)
      check "/usr/bin/pacman" in own.owned
      check "/bin/pacman" in own.owned        # /bin → usr/bin
      check "/sbin/pacman" in own.owned       # /sbin → usr/bin on Arch
      check "/usr/bin" notin own.owned         # directories are not files
      check "/etc/pacman.d/gnupg/pubring.gpg" notin own.owned
    elif live.family == fDebian and fileExists("/var/lib/dpkg/status"):
      let own = recordOwnership(live)
      check own.conffiles.anyIt(it[0] == "/etc/ssh/moduli" and it[1].len == 32)
      check "/usr/bin/dpkg" in own.owned and "/bin/dpkg" in own.owned
    else:
      skip()

suite "repos and keys":
  # a debian.sources and vendor-one.sources, an Ubuntu vendor-one.list and vendor-two.list,
  # a commented vendor-three.list, a key inside /etc
  const sources = """
Types: deb deb-src
URIs: http://deb.debian.org/debian/
Suites: trixie trixie-updates
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb deb-src
URIs: http://security.debian.org/debian-security/
Suites: trixie-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
"""
  const lists = """
deb [signed-by=/usr/share/keyrings/vendor-one-archive-keyring.gpg] https://apt.example.com/one/debian any-version main
deb [arch=amd64 signed-by=/usr/share/keyrings/vendor-two.gpg] https://apt.example.net/two nodistro main
#deb [signed-by=/usr/share/keyrings/vendor-three.gpg] http://apt.example.org/three bullseye main
deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian trixie stable
"""
  test "signed-by":
    check signedBy(sources & lists) == @["/usr/share/keyrings/debian-archive-keyring.gpg",
                                         "/usr/share/keyrings/vendor-one-archive-keyring.gpg",
                                         "/usr/share/keyrings/vendor-two.gpg", "/etc/apt/keyrings/docker.gpg"]
  test "keys outside /etc":
    let etc = createTempDir("keeper-distro", "")
    defer: removeDir(etc)
    createDir(etc / "apt/sources.list.d")
    writeFile(etc / "apt/sources.list", "# nothing here\n")
    writeFile(etc / "apt/sources.list.d/debian.sources", sources)
    writeFile(etc / "apt/sources.list.d/third.list", lists)
    check outsideKeys(deb, etc) == @["/usr/share/keyrings/debian-archive-keyring.gpg",
                                     "/usr/share/keyrings/vendor-one-archive-keyring.gpg",
                                     "/usr/share/keyrings/vendor-two.gpg"]
    check outsideKeys(man, etc).len == 0
    check outsideKeys(deb, etc / "none").len == 0
  test "suites":
    # a Debian sources.list and an Ubuntu ubuntu.sources
    const backup = """
#deb cdrom:[Debian GNU/Linux 13.0.0 _Trixie_ - Official amd64 NETINST]/ trixie contrib main non-free-firmware

deb http://deb.debian.org/debian/ trixie main non-free-firmware
deb-src http://deb.debian.org/debian/ trixie main non-free-firmware
deb http://security.debian.org/debian-security trixie-security main non-free-firmware
"""
    const ubuntu = """
Enabled: no
Types: deb
URIs: http://security.ubuntu.com/ubuntu
Suites: focal-security
Components: main restricted
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: http://security.ubuntu.com/ubuntu
Suites: noble-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
"""
    check aptSuites(backup) == @["trixie", "trixie", "trixie-security"]
    check aptSuites(ubuntu) == @["focal-security", "noble-security"]
    check aptSuites(lists) == @["any-version", "nodistro", "trixie"]
    check aptSuites("deb [ arch=amd64 signed-by=/k.gpg ] http://x/ bookworm main\n") == @["bookworm"]
  test "release bound":
    let bookworm = parseOsRelease("ID=debian\nVERSION_ID=\"12\"\nVERSION_CODENAME=bookworm\n")
    check releaseBound(deb, "apt/sources.list", "deb http://deb.debian.org/debian/ trixie main\n", deb)
    check releaseBound(deb, "apt/sources.list.d/sec.list", "deb http://security.debian.org/ trixie-security main\n", deb)
    check not releaseBound(deb, "apt/sources.list", "deb http://deb.debian.org/debian/ trixie main\n", bookworm)
    check not releaseBound(deb, "apt/sources.list.d/vendor-one.list", lists.splitLines[0] & "\n", deb)
    check releaseBound(deb, "apt/sources.list.d/docker.list", lists.splitLines[3] & "\n", deb)
    check releaseBound(deb, "apt/sources.list.d/debian.sources", sources, deb)
    check not releaseBound(deb, "x", "#deb http://deb.debian.org/debian/ trixie main\n", deb)
    check not releaseBound(man, "pacman.conf", "[trixie]\n", deb)
    check not releaseBound(deb, "x", "deb http://x/ manjaro main\n", man)   # no codename: never bound
  test "repo files":
    check repoFiles(deb) == @["apt/sources.list", "apt/sources.list.d/*", "apt/keyrings/*", "apt/trusted.gpg",
                              "apt/trusted.gpg.d/*", "apt/preferences.d/*", "apt/auth.conf.d/*"]
    let etc = createTempDir("keeper-distro", "")
    defer: removeDir(etc)
    createDir(etc / "pacman.d/gnupg")
    createDir(etc / "pacman.d/hooks")
    writeFile(etc / "pacman.conf", "[options]\n")
    writeFile(etc / "pacman.d/mirrorlist", "Server = https://mirror/$repo/$arch\n")
    writeFile(etc / "pacman.d/chaotic-mirrorlist", "Server = https://other/$repo/$arch\n")
    writeFile(etc / "pacman.d/gnupg/pubring.gpg", "")
    writeFile(etc / "pacman.d/hooks/refind.hook", "")
    check repoFiles(man, etc) == @["pacman.conf", "pacman.d/chaotic-mirrorlist", "pacman.d/mirrorlist"] or
          repoFiles(man, etc) == @["pacman.conf", "pacman.d/mirrorlist", "pacman.d/chaotic-mirrorlist"]
    check repoFiles(man, etc / "none") == @["pacman.conf"]
    check repoFiles(fed).len == 0
  test "pacman repos (a Manjaro pacman.conf)":
    const conf = """
[options]
HoldPkg      = pacman glibc manjaro-system
SigLevel    = Required DatabaseOptional

[core]
SigLevel = PackageRequired
Include = /etc/pacman.d/mirrorlist

[extra]
Include = /etc/pacman.d/mirrorlist

[multilib]
Include = /etc/pacman.d/mirrorlist

[chaotic-aur]
Include = /etc/pacman.d/chaotic-mirrorlist
"""
    check pacmanRepos(conf) == @["core", "extra", "multilib", "chaotic-aur"]
    let etc = createTempDir("keeper-distro", "")
    defer: removeDir(etc)
    writeFile(etc / "pacman.conf", conf)
    check customRepos(man, etc) == @["chaotic-aur"]
    check customRepos(deb, etc).len == 0
    check customRepos(man, etc / "none").len == 0
    if fileExists("/etc/pacman.conf") and liveOs().family == fArch:
      check "core" in pacmanRepos(readFile("/etc/pacman.conf"))

suite "commands":
  test "refresh and install":
    check refreshCmd(deb) == @["apt-get", "update"]
    check refreshCmd(man) == @["pacman", "-Syu", "--noconfirm"]
    check refreshCmd(fed).len == 0
    check installCmd(deb, @["vim", "libc6:i386"]) ==
          @["apt-get", "install", "-y", "--no-remove", "-o", "Dpkg::Options::=--force-confold", "vim", "libc6:i386"]
    check installCmd(man, @["vim"]) == @["pacman", "-S", "--needed", "--noconfirm", "vim"]
    check installCmd(fed, @["vim"]).len == 0
    check installEnv(deb) == @[("DEBIAN_FRONTEND", "noninteractive")]
    check installEnv(man).len == 0
  test "machine packages: debian":
    for p in ["linux-image-amd64", "linux-image-6.1.0-1-amd64", "linux-headers-6.1.0-1-amd64",
              "linux-headers-6.1.0-1-common", "linux-compiler-gcc-12-x86", "linux-generic",
              "linux-headers-generic", "linux-generic-hwe-24.04", "linux-modules-extra-6.8.0-45-generic",
              "grub-common", "grub-pc", "grub-efi-amd64-signed", "grub2-common", "shim-signed",
              "systemd-boot-efi", "initramfs-tools", "initramfs-tools-core", "dracut-install", "cloud-init",
              "cloud-guest-utils", "cloud-initramfs-growroot", "open-vm-tools", "qemu-guest-agent",
              "virtualbox-guest-utils", "hyperv-daemons", "zfs-modules-6.1.0-1-amd64"]:
      check machinePackage(deb, p)
    for p in ["linux-base", "linux-libc-dev", "linux-sysctl-defaults", "linux-firmware", "linux-perf",
              "linux-doc-6.1", "zfs-dkms", "zfsutils-linux", "zfs-zed", "util-linux", "os-prober", "efibootmgr",
              "linuxlogo", "openssh-server", "cloud-image-utils", "cloudflared"]:
      check not machinePackage(deb, p)
  test "machine packages: arch and manjaro":
    for p in ["linux", "linux71", "linux71-headers", "linux618-nvidia", "linux61-zfs", "linux-lts",
              "linux-lts-headers", "linux-zen", "linux-hardened", "linux-rt-lts", "linux-headers", "linux-meta",
              "linux-headers-meta", "linux-lts-meta", "linux-zfs-meta", "linux-nvidia-meta", "mkinitcpio",
              "mkinitcpio-busybox", "mkinitcpio-openswap", "dracut", "booster", "grub", "refind",
              "systemd-boot-manager", "syslinux", "nvidia", "nvidia-lts", "nvidia-open", "zfs-linux",
              "zfs-linux-lts", "acpi_call-lts", "virtualbox-host-modules-arch", "virtualbox-guest-utils",
              "qemu-guest-agent", "spice-vdagent", "cloud-init"]:
      check machinePackage(man, p)
    for p in ["linux-firmware", "linux-firmware-meta", "linux-firmware-nvidia", "linux-api-headers",
              "linuxdeploy-appimage", "linux-atm", "linux-tools", "util-linux", "zfs-dkms", "zfs-utils",
              "nvidia-dkms", "nvidia-utils", "archlinux-keyring", "manjaro-keyring", "efibootmgr", "pacman",
              "cloudflared", "aarch64-linux-gnu-gcc", "wireplumber", "vulkan-headers"]:
      check not machinePackage(man, p)
    check not machinePackage(fed, "linux-image-amd64")
  test "the rest":
    check blocksServices(deb) and blocksServices(ubu) and not blocksServices(man) and not blocksServices(fed)
    check sshUnit(deb) == "ssh" and sshUnit(ubu) == "ssh" and sshUnit(man) == "sshd"
    check wheelGroups(deb) == @["sudo"] and wheelGroups(man) == @["wheel"] and wheelGroups(fed).len == 0
