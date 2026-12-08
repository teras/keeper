## The rebuild's rules that need no root: who sshd lets in, which interfaces are the
## machine's own, where datasets mount, what is below a backup's file system.

import std/[unittest, tables, sets, json, tempfiles, os, osproc, sequtils, algorithm]
include rebuild
import sysinfo

suite "rebuild":
  test "who sshd lets in":
    var c = {"allowusers": @["alice", "bob@10.0.0.*"], "permitrootlogin": @["prohibit-password"],
             "passwordauthentication": @["yes"]}.toTable
    check permits(c, "alice", @["alice"]) == ""
    check permits(c, "bob", @["bob"]) == ""
    check permits(c, "carol", @["carol", "sudo"]).len > 0
    c = {"allowgroups": @["admins"], "passwordauthentication": @["yes"]}.toTable
    check permits(c, "alice", @["alice", "admins"]) == ""
    check permits(c, "alice", @["alice"]).len > 0
    c = {"permitrootlogin": @["no"], "passwordauthentication": @["yes"]}.toTable
    check permits(c, "root", @["root"]).len > 0
    check permits(c, "alice", @["alice"]) == ""
    # passwords off and no key where sshd looks
    let d = createTempDir("keeper-ssh", "")
    defer: removeDir(d)
    c = {"passwordauthentication": @["no"], "authorizedkeysfile": @[d & "/keys/%u"]}.toTable
    check permits(c, "nobody-here", @[]).len > 0
    createDir(d / "keys")
    writeFile(d / "keys/nobody-here", "ssh-ed25519 AAAA x\n")
    check permits(c, "nobody-here", @[]) == ""

  test "the machine's own interfaces":
    let j = """[{"ifname":"lo","link_type":"loopback","address":"00:00:00:00:00:00"},
                {"ifname":"enp2s0","link_type":"ether","address":"AA:BB:CC:00:00:01"},
                {"ifname":"bond0","link_type":"ether","address":"aa:bb:cc:00:00:01"},
                {"ifname":"enp7s0","link_type":"ether","address":"aa:bb:cc:00:00:09","permaddr":"aa:bb:cc:00:00:02"},
                {"ifname":"docker0","link_type":"ether","address":"02:42:00:00:00:00"},
                {"ifname":"wg0","link_type":"none"},
                {"ifname":"enp2s0.10","link_type":"ether","address":"aa:bb:cc:00:00:01"}]"""
    check physicalMacs(j) == ["aa:bb:cc:00:00:01", "aa:bb:cc:00:00:02"].toHashSet
    check addresses("""[{"addr_info":[{"local":"192.0.2.10"},{"local":"fe80::1"}]}]""") == ["192.0.2.10", "fe80::1"].toHashSet

  test "where datasets mount":
    let p = parseJson("""{"name":"tank","datasets":[
      {"name":"tank","props":{}},
      {"name":"tank/media","props":{"mountpoint":"/srv/media"}},
      {"name":"tank/media/photos","props":{}},
      {"name":"tank/vm","props":{"@volsize":"10G"}},
      {"name":"tank/old","props":{"mountpoint":"legacy"}}]}""")
    check mountpoints(p) == @[("tank", "/tank"), ("tank/media", "/srv/media"),
                              ("tank/media/photos", "/srv/media/photos"), ("tank/vm", ""), ("tank/old", "")]

  test "file systems below a backup's source":
    let fm = "/ ext4\n/home ext4\n/home/alice/big xfs\n/proc proc\n/srv/data zfs\n/srv/data/x zfs\n"
    check belowSources(fm, @["/home", "/srv/data/x"]) == @["/home/alice/big"]
    check belowSources(fm, @["/srv"]) == @["/srv/data", "/srv/data/x"]
    let fuse = "/home ext4 /dev/sda2\n/home/alice/Files fuse.gocryptfs /home/alice/.cipher\n" &
               "/home/alice/remote fuse.sshfs bob@host:/srv\n"
    check belowSources(fuse, @["/home/alice"]) == @["/home/alice/remote"]
    check belowSources(fuse & "/home/alice/Vault fuse.gocryptfs /mnt/cipher\n", @["/home/alice"]) ==
          @["/home/alice/remote", "/home/alice/Vault"]

  test "restore arguments: excludes per path":
    check restoreArgs("abc", @["/home/alice"], @[], "/") ==
          @[@["restore", "abc", "--target", "/", "--include", "/home/alice"]]
    let ex = @["/var/lib/dpkg", "/var/spool/postfix", "**/.config/syncthing", "/var/lib/systemd"]
    check restoreArgs("abc", @["/var", "/home/alice", "/var/lib/systemd/x"], ex, "/") ==
          @[@["restore", "abc:/var", "--target", "/var", "--exclude", "/lib/dpkg", "--exclude", "/spool/postfix",
              "--exclude", "**/.config/syncthing", "--exclude", "/lib/systemd"],
            @["restore", "abc:/home/alice", "--target", "/home/alice", "--exclude", "**/.config/syncthing"]]
    check restoreArgs("abc", @["/srv"], @["**/x"], "/mnt/r") ==
          @[@["restore", "abc:/srv", "--target", "/mnt/r/srv", "--exclude", "**/x"]]

  test "restore arguments: restic takes them":
    if findExe("restic").len == 0: skip()
    else:
      let d = createTempDir("keeper-restore", "")
      defer: removeDir(d)
      for f in ["var/lib/dpkg/a", "var/lib/keep/b", "home/u/.config/syncthing/k", "home/u/x"]:
        createDir((d / "s" / f).parentDir)
        writeFile(d / "s" / f, "z\n")
      putEnv("RESTIC_PASSWORD", "x")
      check execShellCmd("restic init -q -r " & d & "/r && restic backup -q -r " & d & "/r " & d & "/s") == 0
      let id = execProcess("restic", args = ["-r", d & "/r", "snapshots", "--json"], options = {poUsePath}).parseJson[0]{"id"}.getStr
      for a in restoreArgs(id, @[d & "/s/var", d & "/s/home"], @[d & "/s/var/lib/dpkg", "**/.config/syncthing"], d & "/o"):
        check execProcess("restic", args = @["-r", d & "/r", "-q"] & a, options = {poUsePath, poStdErrToStdOut}).find("Fatal") < 0
      check fileExists(d & "/o" & d & "/s/var/lib/keep/b")
      check not fileExists(d & "/o" & d & "/s/var/lib/dpkg/a")
      check fileExists(d & "/o" & d & "/s/home/u/x")
      check not fileExists(d & "/o" & d & "/s/home/u/.config/syncthing/k")

  test "fstab by file system":
    let t = "UUID=R /           btrfs subvol=@,noatime 0 0\n" &
            "UUID=E /boot       vfat  defaults 0 2\n" &
            "UUID=R /home       btrfs subvol=@home 0 0\n" &
            "UUID=R /var/log    btrfs subvol=@log 0 0\n" &
            "# UUID=X /old ext4 defaults 0 0\n" &
            "UUID=D /data/a btrfs subvol=A,nofail 0 0\n" &
            "UUID=D /data/b   btrfs subvol=/B 0 0\n" &
            "nas:/share /share  nfs   nofail 0 0\n" &
            "/swapfile none     swap  defaults 0 0\n"
    let g = fstabGroups(fstabLines(t))
    check g.len == 5
    check g[0].mapIt(it.mp) == @["/", "/home", "/var/log"]
    check g[2].mapIt(it.mp) == @["/data/a", "/data/b"]
    check g[2].mapIt(it.subvol) == @["A", "B"]
    check g[3][0].fs == "nfs" and g[4][0].fs == "swap"

  test "install by halves":
    let pkgs = toSeq(1 .. 100).mapIt("p" & $it)
    var runs = 0
    let bad = ["p7", "p63"]
    let failed = inHalves(pkgs) do (piece: seq[string]) -> Halving:
      inc runs
      if piece.anyIt(it in bad): hFailed else: hOk
    check failed.sorted == @["p63", "p7"]
    check runs < 30
    var n = 0
    let stopped = inHalves(pkgs) do (piece: seq[string]) -> Halving:
      inc n
      if n == 3: hStop else: hFailed
    check stopped.len > 0

  test "pacman: the providers":
    let info = "Repository      : extra\nName            : rpm-tools\nVersion         : 6.0.1-2\n" &
               "Provides        : rpm=6.0.1  rpmextract=1.0-4  rpm-org\n\n" &
               "Repository      : core\nName            : bash\nProvides        : sh\n\n" &
               "Repository      : extra\nName            : flatpak-builder\nProvides        : None\n"
    check providing(info) == @["rpm-tools", "bash"]

  test "pacman: conflicts":
    let info = "Name            : rpm-tools\nConflicts With  : rpm  rpmextract>=1.0\n\n" &
               "Name            : bash\nConflicts With  : None\n"
    check conflicts(info) == {"rpm-tools": @["rpm", "rpmextract"]}.toTable

  test "an OAuth remote without its token needs a log in":
    let d = createTempDir("keeper-rclone", "")
    defer: removeDir(d)
    writeFile(d / "rclone.conf", "[cloud]\ntype = onedrive\ndrive_id = x\n\n[b2remote]\ntype = b2\nkey = k\n\n[Drive]\ntype = drive\ntoken = {\"a\":1}\n")
    writeFile(d / "keeper.toml", "host = \"h\"\nuser = \"" & getEnv("USER") & "\"\n")
    let h = Host(kit: Kit(host: "h"), cfg: loadConfig(d / "keeper.toml"))
    check h.needsLogin("cloud")
    check not h.needsLogin("b2remote")
    check not h.needsLogin("Drive")

  test "a new OAuth token, the rest of the remote kept":
    let conf = "[b2remote]\ntype = b2\nkey = k\n\n[cloud]\ntype = onedrive\ndrive_id = 99D0\ndrive_type = personal\n\n[X]\ntype = local\n"
    let t = withToken(conf, "cloud", "{\"access_token\":\"a\"}")
    check "drive_id = 99D0\ndrive_type = personal\ntoken = {\"access_token\":\"a\"}\n" in t
    check t.count("token =") == 1
    check withToken(t, "cloud", "{\"b\":1}").count("token =") == 1
    check "token = {\"b\":1}" in withToken(t, "cloud", "{\"b\":1}")
    check withToken("[cloud]\ntype = onedrive\n", "cloud", "{}") == "[cloud]\ntype = onedrive\ntoken = {}\n"
