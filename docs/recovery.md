# Disaster recovery: kits and `keeper recover`

The everyday restore — a file from yesterday, with the machine alive — needs nothing but restic.
This is for the other day: the disks of the house are gone, and with them the passwords, the keys
and the configs that open the backups waiting on the network.

A **kit** is everything needed to restore one host, in one encrypted file. `keeper recover`, on
any live Linux, unlocks the kits with something you know and guides the restore — or rebuilds a
fresh machine as the host.

## The pieces

- **One identity** (an X25519 key pair, as in [age](https://age-encryption.org)), made once with
  `keeper kit-key`. Its private half is stored in `identity.age`, a standard age file under a
  passphrase (age's scrypt). That passphrase is not typed: keeper derives it from your master
  password and a 6-digit PIN through argon2id (1 GiB, 16 passes, salted with the file's own
  salt), so every guess costs argon2id and scrypt both, and the file shows nothing of keeper.
  Everything rests on the master password: the PIN adds only about 20 bits, so if the master
  ever leaks, the work factor slows the search through the PINs but does not stop it. Use a
  master that is long and random (several random words), and used nowhere else.
- **The recipient** — the public half, `age1…` — goes into the config of every host. Making a kit
  needs no secret on the host.
- **A kit per host**, `<host>.age`, written by `keeper kit` on the host itself: nothing secret ever
  travels unencrypted. Every kit is padded to a multiple of 256 KiB, so its size says nothing.
- **One place** that holds `identity.age` and the kits, reachable from anywhere without logging in
  (everything in it is encrypted). Upload by hand, under names that say nothing: keeper finds
  the host inside the kit, not in its name.

Kits are standard age files: with the identity, `age -d -i key <kit>.age | tar -x` opens one
without keeper (`keeper recover` can show the identity; opening identity.age itself needs keeper).

## What a kit holds

A tar inside the age file:

- `kit.json` (host, config path, date, keeper version), `MANIFEST` (the repos, how each is
  reached, which jobs use them, the files of the kit), `README`;
- under `files/`, at their paths on the host, with owner and mode:
  - the config, and everything else in its directory (passwords, keeper's ssh key and
    `known_hosts`, `rclone.conf`);
  - the secret files the config names elsewhere;
  - whatever `include` adds.

`rclone.conf` goes in **without OAuth tokens**: rclone refreshes them all the time, so a kit
would be stale within the hour. On the day, `keeper recover` offers the log-in (`rclone config
reconnect`): on a machine without a browser, or reached over ssh, it says how — `rclone authorize`
on any computer with a browser, or an ssh tunnel to the login page. What the log-in itself needs
(the account's password, its second factor or recovery codes) must be at hand without the backups:
in your memory, or in a file of the kit (`include`).

```toml
[kit]
recipient = "age1…"                # printed by keeper kit-key
dir       = "/var/lib/keeper/kit"  # default: <state_dir>/kit
include   = ["/etc/ssh/ssh_host_*", "~/.ssh/id_ed25519"]   # optional; globs; ~ = home of `user`
```

`keeper kit` writes `<dir>/<host>.age` (0644: it is encrypted, and you copy it off without root)
and `<dir>/<host>.fp`, the sha256 of every file as it went in. A host's [check](engines/check.md)
job compares that with the files now and turns yellow — `kit is stale (…): run keeper kit` — when
any changed, appeared or went away. `keeper validate` checks the recipient and that every
`include` matches something.

Two things to keep in mind:

- age proves nothing about who made a file: anyone with the recipient can make a kit that opens.
  The kits are as authentic as the place you keep them.
- Changing the master password is a new `identity.age`. If the master **leaked**, that is not
  enough: every old `identity.age` you ever published still opens with it. Make a new identity,
  new kits, and change the secrets the old kits held.

## `keeper kit-key`

Once, on your workstation, as yourself:

```sh
keeper kit-key                 # asks for the master password and the PIN (twice), writes identity.age
keeper kit-key --verify        # later: do I still remember them? (prints the recipient)
```

`identity.age` goes to `$XDG_DATA_HOME/keeper/kits/` (`~/.local/share/keeper/kits/`), the
directory to keep the kits in as well; `--output` puts it elsewhere.

The master password must look the same from any keyboard: a decomposed accent (a letter plus a
combining mark) is refused, type the accented letter itself.

## `keeper recover`

```sh
keeper recover mykits                             # https://mykits.pages.dev/k.tar.gz
keeper recover kits.example.org                   # any other site's k.tar.gz, https:// optional
keeper recover /mnt/usb/kits                      # here: a directory of kits, or their .tar.gz (./ for a relative path)
keeper recover https://github.com/<you>/<kits>     # a GitHub repo
keeper recover /mnt/usb/kits --system-tools        # offline: this system's restic and rclone
keeper recover file:///root/kits --rehearsal       # practice a rebuild while the host lives
```

A bare name is always a site, never something in the current directory; only https.

The place holds `identity.age` and the kits, nothing else: a directory, or a `.tar.gz` with them
at its top or in one directory. `keeper kit` names a kit after its host; publish it under a
name that says nothing, since keeper finds the host inside. For example, as yourself, with the
kits copied next to `identity.age`:

```sh
mkdir k && cp identity.age k/
for f in *.age; do [ "$f" = identity.age ] || cp "$f" "k/$(head -c 6 /dev/urandom | xxd -p).age"; done
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime=@0 --format=ustar -cf - k | gzip -n -9 > k.tar.gz
```

Never publish the `.fp` files next to the kits: they hold checksums of the secrets.

As root (owners and modes are restored only then). It:

1. fetches the kits into a private directory in memory (`/dev/shm`), removed on the way out,
   Ctrl-C included (restic's cache, encrypted, goes to `/var/cache/keeper-recover`: it grows
   with the repo). Unlocking takes 1 GiB of memory for a few seconds: a machine with less cannot
   open the kits;
2. downloads restic and rclone from their official releases and checks them against the sha256
   **built into keeper** (`src/toolspins.nim`, written by `scripts/tools.sh` from the
   GPG-verified `SHA256SUMS` at release time) — the checksums next to a download would only prove
   that the download is complete. With `--system-tools`, or when a download fails and the system
   has one, the system's tool is used;
3. asks for the master password and the PIN, and opens every kit;
4. per host: shows the manifest, **restores files**, **rebuilds this machine**, writes the kit's
   files to a directory (an ssh key you need right now), or shows the identity.

Restoring files: every repo of the host is tried at once and listed with what answers now (LAN
rest-server, sftp, local, clouds — OAuth remotes with a "log in" entry); then a snapshot (this
host's, or every host's), all of it or a path browsed inside it, a target directory, a dry run
(how much it is, how much is free where it goes: when it does not fit, the restore asks with "no"
as the answer), the restore. Or mount the repo and browse it. Every restic command runs with `--no-lock`: recovering
never writes to a repo.

## Rebuild

For a fresh install of the host's distribution — Debian or Ubuntu (apt), Arch or Manjaro
(pacman) — with ssh and nothing else. Another family is refused (install the host's
distribution, or restore files only); another release of the same one is allowed after you
type `yes`, with the rules below for what is copied.

The host's newest backup of `/etc` carries the rest: before every backup that includes `/etc`,
the restic engine writes `<config dir>/sysinfo/`:

- `os-release`; the packages installed on purpose (and, on Arch, those that came from no repo);
- which files of `/etc` the packages own, with the checksum each conffile shipped with;
- the keys of the repos that live outside `/etc` (`/usr/share/keyrings`), foreign architectures;
- the users that linger; the network interfaces and addresses;
- the disks; the layout, properties, encryption and size of the ZFS pools; how full each file
  system was;
- `uncovered`: what the enabled services run, or keep their state in, that no package owns and
  no backup of the host holds (`/opt/…`, `/usr/local/…`, `/var/lib/<service>`; empty directories
  do not count), and the file systems mounted below a backup's source (the backup stops at file
  system boundaries). The host's [check](engines/check.md) job turns yellow on it: a rebuild
  could not bring those back. Add them to a backup, or, when they do not matter (state a service
  makes again), say so:

  ```toml
  [rebuild]
  ignore = ["/var/lib/AccountsService", "/var/lib/power-profiles-daemon"]   # the check stays quiet about these
  ```

  The rebuild still lists them at the end.

Users, groups, fstab, repos and units are in `/etc` already.

What it never does, and says so up front: the root file system, boot loader, kernel,
initramfs, LVM, RAID, LUKS and swap are this machine's own (install the base OS your way); what
lives on other systems (DNS records, port forwards, VPN peers, cloud logins) is out of reach;
databases and mail stores come back as files, never loaded. It refuses to run in a container,
and, in real mode, while the host still answers with its own ssh key anywhere it had an address.
Run it inside tmux or screen: a dropped connection stops a long restore half-way.

The `/etc` of the backup is restored aside, into `/var/lib/keeper-rebuild/stage` (it holds
secrets: remove it when done), never over the live one. Then, step by step, each shown before it
runs, each skippable:

| Step | What |
|---|---|
| repos and keys | the host's repo files, keys, preferences; on another release, the files written for the old one are left out (listed); repos that are not the distribution's own are named (their keys must be imported); the index refreshed (on Arch, `-Syu`: no partial upgrades) |
| packages | the host's list, minus what no repo here has, minus what describes the old machine (kernels, bootloaders, guest tools, initramfs generators); never removing a package to make room — a conflict stops instead. Those from no repo (AUR) are listed, to build by hand. On Debian the image's own upgrades are stopped first, and the headers of the running kernel installed (for dkms) |
| ZFS pools | `zpool import -N` if the disks survived; otherwise created again on empty disks or partitions you pick: the same layout, properties, datasets, volumes, encryption (a key kept under `/etc` comes from the backup; a passphrase is asked) — with how big the pool was and how full, and what the new disks hold; you type the pool's name to confirm. Nothing is mounted over the system's directories, nor over a directory with files in it unless you say so. In real mode `/etc/hostid` becomes the host's first. A pool that held the host's root is not rebuilt |
| other file systems | the old fstab's other mounts, one file system at a time (all its mount points together, `nofail`): as before if it is here, otherwise `mkfs` on an empty disk or partition you name — with the btrfs subvolumes its mount points name — or plain directories of `/`; what shared the old root's file system (its `/var/log`, `/var/cache` subvolumes) stays this machine's root's; network shares as they were (not in a rehearsal). LVM, RAID, LUKS and swap files are named, not rebuilt |
| users and groups | after the disks, so that new homes go where the host had them. People and system users, with their uid and gid when free (another one otherwise: the restored files are re-owned by name), groups (sudo ↔ wheel mapped), password hash, subuid/subgid (an overlapping range is named); a missing login shell falls back to bash, named. In real mode, root's password if you want it (for a console) |
| the files of `/etc` | only what the admin edited or added: a file a package owns, and a conffile (dpkg's, ucf's, pacman's) as its package shipped it, stay this machine's; a conffile the host deleted is deleted here too. The old machine's network and hardware files are copied when this is the same hardware (the same network interfaces), otherwise only if you say so; how it booted is only shown. Then: what the copied files feed is regenerated (locales, certificates, `ldconfig`, aliases, udev), every service whose config came over is checked where its checker is installed (`nft -c`, `nginx -t`, `apachectl`, `caddy validate`, `postfix check`, `named-checkconf`, `haproxy -c`), sudoers must parse and still let you use sudo, and sshd must start, listen on an address this machine has and still let *this session's* user in from where it came (`sshd -T -C`: AllowUsers/Groups, root login, a key where sshd looks when passwords are off) — otherwise those files are put back. In real mode the image's own access files the host did not have (cloud-init's sshd drop-in that allows passwords) are moved away, and its network files too when the host's network replaced them. What is replaced is kept in `etc-before/`. Never: fstab, machine-id, hostname, hosts, hostid, passwd and friends, the host keys, generated caches (`zpool.cache`, certificates, `ld.so.cache`) |
| systemd units | enabled and masked as on the host (its symlinks); what the packages enabled that the host had off is disabled; its timers and paths wait for the data |
| data | every backed-up path once, from the newest snapshot that holds it in any repo that answers. Never onto another machine's share, nor onto the root disk where the host had a file system of its own (mount it first); never the system's own files (`/usr` but `/usr/local`, `/boot`…) nor its state (`/var/lib/dpkg`, `/var/lib/pacman`, `/var/lib/systemd`, container image layers…). Files are re-owned by name where ids differ; the `authorized_keys` that let you in here are kept. A dump or a frozen copy (a job with `from`) is named, to load by hand; software whose major version changed is named (a database's files may need its upgrade) |
| lingering users | `loginctl enable-linger` (not in a rehearsal) |
| ssh host keys | from the kit (or the backup); the next ssh warns that the key changed |
| hostname | `/etc/hosts` merged (this machine's, with the host's names for the others); if cloud-init is here, told to keep them. Not in a rehearsal |
| timers | the host's, now that the data is back. Not in a rehearsal |
| keeper install | not in a rehearsal; only once the data is back: a backup of half-restored data must never reach a repo |

Where package scripts start services (Debian), they may not meanwhile (a temporary `policy-rc.d`).
At the end: the `uncovered` list (what nothing brought back), and what is left for you, also
written to `/var/lib/keeper-rebuild/by-hand`.

`--rehearsal` rebuilds without becoming the host, for practice on a VM while the host lives. One
invariant rather than lists of names: **the units enabled after the rebuild are the ones enabled
before it** — the host's are only listed (`/var/lib/keeper-rebuild/units-of-<host>`, to try one
with `systemctl start`), what the packages enabled is disabled again (but the storage the disks
need: ZFS, LVM), and the host's masks apply except on what this machine needs to be reached. What
would act as the host even when started by hand is masked — a heuristic by behaviour: VPNs,
mail, AD and Samba, NFS server, DHCP and DNS servers, VRRP and cluster daemons, dynamic DNS, CI
runners, MQTT, UPS daemons, container and VM runtimes, avahi, syncthing, cron, alerting. The host's
users' own units do not start (their user manager starts an empty target), nobody lingers. None of
the host's network, access (ssh, PAM, sudo, firewall), boot and hardware config, VPN, cron or VM
autostart is copied, nor the secrets that identify it to other systems (keytabs, VPN and sync
identities, keeper's own config: it stays in the stage), nor its hostname, hostid or ssh host keys
(unless you insist); queued mail, crontabs and sync identities are not restored; keeper's timers
are never installed. A rehearsal on the host's own network is warned about: it belongs behind NAT.
