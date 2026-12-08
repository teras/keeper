## keeper — snapshots, backups, verification and monitoring, driven by one
## config per host. Not a daemon: systemd timers start `keeper run <job>`.

import std/[os, strutils, json, times, sets, terminal, monotimes, sequtils]
import std/posix except Time
import cligen
import config, runner, state, jobs, systemd, sys, health, sodium, agefile, kit, recover, recoverlib

const
  DefaultConfig = "/etc/keeper/keeper.toml"
  DefaultStatus = "/var/lib/keeper/status.json"

proc die(msg: string): int =
  stderr.writeLine "keeper: " & msg
  1

proc load(file: string): Config =
  loadConfig(absolutePath(file))

template guarded(body: untyped): int =
  try: body
  except ConfigError as e: die(e.msg)
  except OSError, IOError, ValueError:
    die(getCurrentExceptionMsg())

# ---------------------------------------------------------------- run

proc runJobs(jobs: seq[string], config = DefaultConfig, dryRun = false): int =
  ## Run jobs now (what the timers do). With --dry-run, print the exact
  ## commands, and what would be deleted, without changing anything.
  guarded:
    let cfg = load(config)
    if jobs.len == 0: return die("which job? (see: keeper list)")
    if not dryRun and not isRoot(): return die("run needs root (or use --dry-run)")
    installStopHandler()
    var rc = 0
    for name in jobs:
      let job = cfg.jobByName(name)
      if job == nil: return die("unknown job '" & name & "'")
      let res = execute(cfg, job, dryRun)
      echo name, ": ", res.result, (if res.message.len > 0: " - " & res.message else: "")
      if res.result notin ["ok", "warning", "busy"]: rc = 1
    rc

# ---------------------------------------------------------------- status

proc age(t: Time): string =
  let s = (getTime() - t).inSeconds
  if s < 60: $s & "s"
  elif s < 3600: $(s div 60) & "m"
  elif s < 2 * 86400: $(s div 3600) & "h" & (if s < 36000: $(s mod 3600 div 60) & "m" else: "")
  else: $(s div 86400) & "d"

proc status(config = DefaultConfig, json = false): int =
  ## Show the state of all jobs on this host.
  guarded:
    # status.json is world-readable, the config is not: a normal user reads the default location
    let file = if fileExists(config) and access(config.cstring, R_OK) == 0: load(config).statusFile
               else: DefaultStatus
    if not fileExists(file): return die("no status yet: " & file)
    let st = parseFile(file)
    if json:
      echo pretty(st)
      return 0
    let tty = isatty(stdout)
    echo (if tty: "" else: alignLeft("COLOR", 7)), alignLeft("JOB", 22), alignLeft("STATE", 13), alignLeft("LAST OK", 10), alignLeft("MAX", 7), "LAST RUN"
    var rc = 0
    for j in st["jobs"]:
      let c = jobColor(j)
      if c == "red": rc = 1
      let lastOk = j{"last_ok"}.getStr
      let last = j{"last"}
      var info = ""
      if last != nil and last.kind == JObject:
        info = last{"result"}.getStr & " " & age(parseIso(last{"end"}.getStr)) & " ago, " &
               formatFloat(last{"duration"}.getFloat, ffDecimal, 1) & "s"
        if last{"message"}.getStr.len > 0: info.add " - " & last{"message"}.getStr
      var stateStr = j{"state"}.getStr
      if stateStr == "": stateStr = (if c == "grey": "new" else: "never")
      if stateStr == "running":
        stateStr = (if j{"waiting_for"}.getStr.len > 0: "waiting " else: "running ") &
                   age(parseIso(j{"running_since"}.getStr))
      let line = alignLeft(j{"name"}.getStr, 22) & alignLeft(stateStr, 13) &
                 alignLeft(if lastOk.len > 0: age(parseIso(lastOk)) else: "-", 10) &
                 alignLeft(j{"max_age"}.getStr, 7) & info
      if tty:
        let fg = case c
                 of "green": fgGreen
                 of "yellow": fgYellow
                 of "grey": fgWhite
                 else: fgRed
        stdout.styledWriteLine(fg, line)
      else:
        echo c.alignLeft(7), line
    rc

# ---------------------------------------------------------------- list / validate

proc list(config = DefaultConfig): int =
  ## List the jobs of this host and when they run.
  guarded:
    let cfg = load(config)
    for j in cfg.jobs:
      echo alignLeft(j.name, 22), alignLeft($j.engine, 10), alignLeft(j.onCalendar, 22),
           "max_age ", formatDuration(j.maxAge), ", timeout ", formatDuration(j.timeout),
           (if j.retry > 0: ", retry " & formatDuration(j.retry) else: ""),
           (if j.queue.len > 0: ", queue " & j.queue else: "")
    0

proc validate(config = DefaultConfig): int =
  ## Check the config, and that the files it refers to exist.
  guarded:
    let cfg = load(config)
    var problems: seq[string]
    var files = initHashSet[string]()
    for j in cfg.jobs:
      for f in [j.password, j.restPassword]:
        if f.len > 0: files.incl f
      if j.repo.isSftp: files.incl cfg.dir / "ssh/id_ed25519"
      if j.repo.startsWith("rclone:"): files.incl cfg.dir / "rclone.conf"
      if j.engine in {ekBtrfs, ekCommand} and not dirExists(j.dest): problems.add j.name & ": dest " & j.dest & " does not exist"
      for i, s in j.source:
        # restic takes single files too; only the first source holds the canary, so it is a directory
        if not (dirExists(s) or (i > 0 and j.engine == ekRestic and fileExists(s))):
          problems.add j.name & ": source " & s & " does not exist"
      if j.repo.isLocalRepo and not dirExists(j.repo): problems.add j.name & ": repo " & j.repo & " does not exist"
    if cfg.hasKit:
      try: discard parseRecipient(cfg.kit.recipient)
      except ValueError as e: problems.add "kit: " & e.msg
      let (_, kitProblems) = cfg.collectPaths
      for p in kitProblems: problems.add "kit: " & p
      if not cfg.jobs.anyIt(it.engine == ekCheck):
        problems.add "kit: no check job, so nothing will say when the kit is stale"
    for f in files:
      if not fileExists(f): problems.add "missing file " & f
      else:
        var st: Stat
        if stat(f.cstring, st) == 0 and (st.st_mode.int and 0o077) != 0:
          problems.add f & " is readable by others (should be root 0600)"
    for p in problems: echo "problem: ", p
    echo cfg.jobs.len, " jobs, ", problems.len, " problems"
    if problems.len > 0: 1 else: 0

# ---------------------------------------------------------------- kit

proc askTwice(what: string, check: proc (s: string): string): string =
  while true:
    result = askSecret(what)
    let why = check(result)
    if why.len > 0:
      stderr.writeLine "keeper: " & what & ": " & why
      continue
    if askSecret(what & " again") == result: return
    stderr.writeLine "keeper: they differ, once more"

proc kitsDir(): string =
  ## Where the workstation keeps identity.age and the kits: $XDG_DATA_HOME/keeper/kits.
  let base = getEnv("XDG_DATA_HOME")
  (if base.isAbsolute: base else: getHomeDir() / ".local/share") / "keeper/kits"

proc kitKey(output = "", verify = false, force = false): int =
  ## Once, on the workstation, as yourself: make the key pair of the kits. Asks for the
  ## master password and a 6-digit PIN, writes identity.age (it goes next to the kits) and
  ## prints the recipient for [kit]. With --verify: unlock an identity.age (do I still
  ## remember them?). The default place is XDG_DATA_HOME/keeper/kits.
  guarded:
    initSodium()
    let output = if output.len > 0: output else: kitsDir() / IdentityName
    if verify:
      let data = readFile(output)
      var master = askSecret("master password")
      var pin = askSecret("PIN")
      defer:
        master.wipe
        pin.wipe
      let t0 = getMonoTime()
      try:
        let secret = unlockIdentity(data, master, pin)
        echo "unlocked in ", (getMonoTime() - t0).inMilliseconds, " ms; recipient ", recipientOf(secret)
        return 0
      except AgeError: return die("wrong master password or PIN")
    if fileExists(output) and not force:
      return die(output & " exists (an old identity still opens the kits made for it; --force to replace)")
    let master = askTwice("master password", checkMaster)
    let pin = askTwice("PIN", checkPin)
    echo "deriving the key (a few seconds, on purpose) ..."
    let t0 = getMonoTime()
    let (data, recipient) = makeIdentity(master, pin)
    let took = (getMonoTime() - t0).inMilliseconds
    createDir(output.parentDir)
    writeFileAtomic(output, data, 0o644)
    if unlockIdentity(readFile(output), master, pin).recipientOf != recipient: return die("verification failed")
    echo "wrote ", output, " (", took, " ms to unlock here)"
    echo "in the config of every host:\n\n[kit]\nrecipient = \"", recipient, "\""
    0

proc kitCmd(config = DefaultConfig): int =
  ## Write this host's kit (<kit.dir>/<host>.age, encrypted: 0644) and its fingerprint.
  ## Needs root, to read the secrets that go in.
  guarded:
    initSodium()
    let cfg = load(config)
    if not cfg.hasKit: return die("no [kit] in " & config)
    let path = cfg.writeKit
    let (paths, _) = cfg.collectPaths
    echo "wrote ", path, " (", paths.len, " files, ", getFileSize(path), " bytes)"
    echo "copy it to the kits repository, next to identity.age"
    0

proc recoverCmd(url: seq[string], rehearsal = false, work = "", systemTools = false): int =
  ## After a disaster, on any live Linux, as root: fetch the kits (a directory or a .tar.gz
  ## here; else a site's .tar.gz, its k.tar.gz if no path is given, a bare name being
  ## <name>.pages.dev; or a GitHub repo), unlock them with the master password and the PIN, and restore files or
  ## rebuild this machine as one of the hosts. --rehearsal: rebuild without becoming the host
  ## (no network config, no keeper timers, nothing that writes to the repos), for practice on
  ## a VM while the host lives.
  if url.len != 1: return die("recover <the kits: a name, a site, a directory or a .tar.gz>")
  recoverMain(url[0], rehearsal, work, systemTools)

# ---------------------------------------------------------------- install

proc sh(r: Runner, argv: varargs[string]): bool =
  r.run(Cmd(argv: @argv, mutating: true, timeout: 120)).code == 0

proc install(config = DefaultConfig, dryRun = false): int =
  ## Install the binary to /usr/local/bin, write the systemd units and the
  ## polkit rule, and enable the timers.
  guarded:
    let cfg = load(config)
    if not dryRun and not isRoot(): return die("install needs root")
    let r = newRunner(2, dryRun)
    var units: seq[(string, string)]
    for j in cfg.jobs:
      units.add (j.unitName("service"), cfg.serviceUnit(j))
      units.add (j.unitName("timer"), j.timerUnit)
    var wanted = initHashSet[string]()
    for (name, _) in units: wanted.incl name
    let stale = if dirExists(UnitDir): generatedUnits() else: @[]

    if dryRun:
      echo "would install ", getAppFilename(), " as ", InstalledBinary
      for (name, text) in units:
        echo "\n--- ", UnitDir / name, "\n", text
      echo "--- ", PolkitFile, "\n", cfg.polkitRule
      for name in stale:
        if name notin wanted: echo "would remove ", UnitDir / name
      return 0

    let self = getAppFilename()
    if self != InstalledBinary:
      # never let root run a binary that a normal user can replace
      let tmp = InstalledBinary & ".new"
      copyFile(self, tmp)
      discard posix.chown(tmp.cstring, 0, 0)
      setFilePermissions(tmp, {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
      moveFile(tmp, InstalledBinary)
      echo "installed ", InstalledBinary
    for name in stale:
      if name notin wanted:
        if name.endsWith(".timer") or name.startsWith("keeper-"): discard r.sh("systemctl", "disable", "--now", name)
        removeFile(UnitDir / name)
        echo "removed ", name
    for (name, text) in units:
      writeFileAtomic(UnitDir / name, text)
    createDir(PolkitFile.parentDir)
    writeFileAtomic(PolkitFile, cfg.polkitRule)
    # 0755: jobs with `user` need to reach their own 0700 subdirectories
    for d in [cfg.stateDir, cfg.cacheDir]:
      createDir(d)
      setFilePermissions(d, {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
    composeStatus(cfg)   # new jobs show up (as "new") right away, not after the next run
    if not r.sh("systemctl", "daemon-reload"): return die("systemctl daemon-reload failed")
    var rc = 0
    for j in cfg.jobs:
      if not r.sh("systemctl", "enable", "--now", j.unitName("timer")): rc = 1
    echo units.len, " units written; timers: systemctl list-timers 'keeper@*'"
    rc

proc uninstall(config = DefaultConfig, dryRun = false): int =
  ## Disable and remove all units generated by keeper, and the polkit rule.
  ## State, logs, snapshots and repos are left alone.
  guarded:
    if not dryRun and not isRoot(): return die("uninstall needs root")
    let r = newRunner(2, dryRun)
    for name in generatedUnits():
      if name.endsWith(".timer"): discard r.sh("systemctl", "disable", "--now", name)
      if dryRun: echo "would remove ", UnitDir / name
      else: removeFile(UnitDir / name)
    if fileExists(PolkitFile) and readFile(PolkitFile).startsWith(Marker.replace("#", "//")):
      if dryRun: echo "would remove ", PolkitFile
      else: removeFile(PolkitFile)
    discard r.sh("systemctl", "daemon-reload")
    0

when isMainModule:
  clCfg.version = KeeperVersion
  dispatchMulti(
    [runJobs, cmdName = "run", help = {"jobs": "job names", "config": "config file", "dry-run": "print, do not execute"}],
    [status, help = {"config": "config file", "json": "print status.json"}],
    [list, help = {"config": "config file"}],
    [validate, help = {"config": "config file"}],
    [install, help = {"config": "config file", "dry-run": "print, do not execute"}],
    [uninstall, help = {"config": "config file", "dry-run": "print, do not execute"}],
    [kitKey, cmdName = "kit-key", help = {"output": "the identity file (default ~/.local/share/keeper/kits/identity.age)", "verify": "unlock it, to check",
     "force": "replace an existing one"}],
    [kitCmd, cmdName = "kit", help = {"config": "config file"}],
    [recoverCmd, cmdName = "recover", help = {"url": "where the kits are", "rehearsal": "practice: do not become the host",
     "work": "directory for the unlocked files (default /dev/shm)",
     "system-tools": "use this system's restic and rclone (offline), not the pinned downloads"}])
