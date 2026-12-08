## Kits: tar, sanitizing, fingerprints, staleness, identity; the sysinfo parsers.

import std/[os, strutils, unittest, tempfiles, json]
import sodium, agefile, tarball, kit, config, sysinfo, distro

initSodium()

suite "tar":
  test "round trip, long names":
    let entries = @[TarEntry(name: "kit.json", mode: 0o644, data: "{}"),
                    TarEntry(name: "files/etc/keeper/restic.pass", mode: 0o600, uid: 0, gid: 0, data: "x\n"),
                    TarEntry(name: "files/" & repeat("d/", 60) & "f", mode: 0o640, uid: 1000, gid: 1000,
                             data: repeat("z", 1000)),
                    TarEntry(name: "empty", mode: 0o644, data: "")]
    let back = unpack(pack(entries))
    check back.len == entries.len
    for i, e in entries:
      check back[i].name == e.name
      check back[i].mode == e.mode
      check back[i].uid == e.uid
      check back[i].data == e.data

  test "gnu tar reads it":
    let dir = createTempDir("keeper-tar", "")
    defer: removeDir(dir)
    writeFile(dir / "a.tar", pack(@[TarEntry(name: "x/y.txt", mode: 0o600, data: "hello\n")]))
    check execShellCmd("tar -xf " & quoteShell(dir / "a.tar") & " -C " & quoteShell(dir)) == 0
    check readFile(dir / "x/y.txt") == "hello\n"

suite "kit":
  test "rclone tokens are left out":
    let conf = "[cloud]\ntype = onedrive\ntoken = {\"access_token\":\"x\"}\ndrive_id = 1\n\n[b2remote]\ntype = b2\nkey = k\n"
    let s = sanitize("/etc/keeper/rclone.conf", conf)
    check "token" notin s
    check "drive_id = 1" in s
    check "key = k" in s
    check sanitize("/etc/keeper/other.conf", conf) == conf

  test "make, open, stale":
    let dir = createTempDir("keeper-kit", "")
    defer: removeDir(dir)
    let secret = newIdentity()
    createDir(dir / "etc/keeper/ssh")
    writeFile(dir / "etc/keeper/restic.pass", "pw\n")
    writeFile(dir / "etc/keeper/ssh/id_ed25519", "KEY\n")
    writeFile(dir / "extra.txt", "more\n")
    let toml = "host = \"nas\"\nuser = \"root\"\nstate_dir = \"" & dir & "/state\"\n" &
               "[kit]\nrecipient = \"" & recipientOf(secret) & "\"\ninclude = [\"" & dir & "/extra*\"]\n" &
               "[[job]]\nname = \"b\"\nengine = \"restic\"\nsource = \"/etc\"\nrepo = \"/tmp/r\"\n" &
               "password = \"" & dir & "/etc/keeper/restic.pass\"\nevery = \"1d\"\nat = \"03:00\"\n"
    writeFile(dir / "etc/keeper/keeper.toml", toml)
    let cfg = loadConfig(dir / "etc/keeper/keeper.toml")
    check cfg.staleness[0]                       # no kit yet
    discard cfg.writeKit
    check not cfg.staleness[0]
    let k = openKit(secret, readFile(cfg.kitFile))
    check readFile(cfg.kitFile).len == encrypt(parseRecipient(recipientOf(secret)), repeat('\0', PadTo)).len
    check k.host == "nas"
    check k.file(dir / "etc/keeper/ssh/id_ed25519").data == "KEY\n"
    check k.hasFile(dir / "extra.txt")
    check k.file(cfg.file).data == toml
    check "restic" in k.manifest
    writeFile(dir / "etc/keeper/restic.pass", "pw2\n")
    let (stale, why) = cfg.staleness
    check stale
    check "restic.pass" in why
    discard cfg.writeKit
    check not cfg.staleness[0]
    writeFile(dir / "etc/keeper/new-secret", "s\n")   # anything new in the config's directory
    check cfg.staleness[0]

  test "identity: master + PIN":
    let (data, recipient) = makeIdentity("Kωδικός-1", "123456")
    check "\n-> scrypt " in data and "argon2" notin data     # a standard age file, nothing of keeper
    check unlockIdentity(data, "Kωδικός-1", "123456").recipientOf == recipient
    expect AgeError: discard unlockIdentity(data, "Kωδικός-1", "123457")
    expect AgeError: discard unlockIdentity(data, "Kωδικος-1", "123456")
    expect AgeError: discard decryptWithPassphrase("Kωδικός-1123456", data)   # the plain passphrase is not it

  test "identity: the stretch with the real costs, a known answer (cross-checked with argon2-cffi)":
    # part of the format: if this changes, every identity.age made before no longer opens
    check stretchKey("Kωδικός-1" & "123456", "0123456789abcdef", 16, 1024) ==
          "5CGOwBUe4ocFzYj6Uh3UkeLRqVsVIyzJbPv8OHc8Q1I="

  test "master: one key from any keyboard":
    check checkMaster("Kωδικός") == ""
    check checkMaster("Kωδικός").len > 0     # decomposed accent
    check checkMaster("K\u1F7Dδικός").len > 0     # polytonic omega with oxia
    check checkMaster("").len > 0
    check checkPin("123456") == ""
    check checkPin("12345").len > 0
    check checkPin("12345a").len > 0

suite "sysinfo":
  test "zpool status: mirror":
    let o = """  pool: tank
 state: ONLINE
config:

	NAME                                            STATE     READ WRITE CKSUM
	tank                                            ONLINE       0     0     0
	  mirror-0                                      ONLINE       0     0     0
	    /dev/disk/by-id/wwn-0x5000000000000001-part1  ONLINE       0     0     0
	    /dev/disk/by-id/wwn-0x5000000000000002-part1  ONLINE       0     0     0

errors: No known data errors
"""
    let v = parseZpoolStatus(o)
    check v.len == 1
    check v[0].kind == "mirror"
    check v[0].section == ""
    check v[0].disks.len == 2

  test "zpool status: stripe, raidz, log, cache":
    let o = """config:

	NAME          STATE
	tank          ONLINE
	  /dev/sda    ONLINE
	  raidz1-1    ONLINE
	    /dev/sdb  ONLINE
	    /dev/sdc  ONLINE
	    /dev/sdd  ONLINE
	logs
	  /dev/sde    ONLINE
	cache
	  /dev/sdf    ONLINE
"""
    let v = parseZpoolStatus(o)
    check v.len == 4
    check v[0].kind == "disk" and v[0].disks == @["/dev/sda"]
    check v[1].kind == "raidz1" and v[1].disks.len == 3
    check v[2].section == "logs" and v[2].disks == @["/dev/sde"]
    check v[3].section == "cache"

  test "local properties only":
    let o = "tank\tmountpoint\t/srv/tank\tlocal\ntank\tatime\ton\tdefault\n" &
            "tank/media\tcompression\toff\tlocal\ntank/media\tmountpoint\t/srv/tank/media\tinherited from tank\n"
    let p = parseProps(o)
    check p == @[("tank", "mountpoint", "/srv/tank"), ("tank/media", "compression", "off")]

  test "df: local file systems, how full":
    let o = "Mounted on     Type         1B-blocks          Used\n" &
            "/              ext4       50000000000   20000000000\n" &
            "/dev/shm       tmpfs       8000000000             0\n" &
            "/srv/a btrfs     900000000000  400000000000\n" &
            "/srv/b zfs    9000000000000 5000000000000\n"
    let fs = parseDf(o)
    check fs.len == 2
    check fs[0]{"target"}.getStr == "/" and fs[0]{"used"}.getBiggestInt == 20000000000
    check fs[1]{"fstype"}.getStr == "btrfs" and fs[1]{"size"}.getBiggestInt == 900000000000

  test "apt keys named by the sources":
    let src = "Types: deb\nURIs: https://apt.syncthing.net/\nSigned-By: /usr/share/keyrings/vendor-a.gpg\n\n" &
              "deb [arch=amd64 signed-by=/usr/share/keyrings/vendor-b.gpg] https://x/ any main\n" &
              "#deb [signed-by=/usr/share/keyrings/old.gpg] http://y/ bullseye main\n" &
              "Signed-By: /usr/share/keyrings/vendor-a.gpg /etc/apt/keyrings/b.asc\n" &
              "Signed-By:\n -----BEGIN PGP PUBLIC KEY BLOCK-----\n"
    check signedBy(src) == @["/usr/share/keyrings/vendor-a.gpg", "/usr/share/keyrings/vendor-b.gpg", "/etc/apt/keyrings/b.asc"]

  test "what the services run (systemctl show, Id last)":
    let o = "ExecStart={ path=/opt/appserver/bin/appserver ; argv[]=/opt/appserver/bin/appserver --config x ; ignore_errors=no }\n" &
            "WorkingDirectory=/opt/appserver\nId=appserver.service\n\n" &
            "ExecStart={ path=/usr/sbin/sshd ; argv[]=/usr/sbin/sshd -D ; ignore_errors=no }\nWorkingDirectory=!/\nId=ssh.service\n\n" &
            "ExecStart=\nWorkingDirectory=\nId=empty.service\n"
    check parseExecPaths(o) == @[("appserver.service", "/opt/appserver/bin/appserver"), ("appserver.service", "/opt/appserver"),
                                 ("ssh.service", "/usr/sbin/sshd"), ("ssh.service", "/")]
