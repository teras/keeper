## maintain: forget / prune / check / restore test on one repo, run where the
## repo lives (local path, no network) — or, for repos without a home (B2,
## OneDrive), from the host that is given the job.

import std/[os, json, times, strutils, algorithm]
import ../config, ../runner, ../context, ../canary, ../state, ../sys
import resticlib

proc damagedPacks*(output: string): seq[string] =
  ## Pack IDs that `restic check` reports as missing or damaged.
  for line in output.splitLines:
    for marker in ["data/", "pack "]:
      var i = line.find(marker)
      while i >= 0:
        var j = i + marker.len
        var id = ""
        while j < line.len and line[j] in HexDigits: (id.add line[j]; inc j)
        if id.len >= 8 and id notin result: result.add id
        i = line.find(marker, j)

proc repairScript*(cfg: Config, job: Job, packs: seq[string], subset: string): string =
  ## Same steps as the old bitrot: resolve IDs, show affected files, ask, repair,
  ## forget broken snapshots, prune; the next backups re-add the lost data.
  result = "#!/bin/bash\n# restic repair script written by keeper (" & job.name & ", " & now().format("yyyy-MM-dd HH:mm") & ")\n" &
    "# Run as root on " & cfg.host & ". Asks before changing anything.\nset -e\n" &
    "export RESTIC_REPOSITORY=" & quoteShell(job.repo) & "\n" &
    "export RESTIC_PASSWORD_FILE=" & quoteShell(job.password) & "\n" &
    "export RCLONE_CONFIG=" & quoteShell(cfg.dir / "rclone.conf") & "\n" &
    "SHORT_IDS=(" & packs.join(" ") & ")\n" & """
echo "1/5 resolving pack IDs"
ALL=$(restic list packs)
PACKS=()
for s in "${SHORT_IDS[@]}"; do
  m=$(echo "$ALL" | grep "^$s" || true)
  n=$(echo "$m" | grep -c . || true)
  if [ "$n" -eq 1 ]; then PACKS+=("$m"); echo "  $s -> $m"
  elif [ "$n" -eq 0 ]; then echo "  $s: not in the index (restic repair index may be needed)" >&2
  else echo "  $s matches $n packs; edit this script" >&2; exit 1; fi
done
[ "${#PACKS[@]}" -gt 0 ] || { echo "no packs resolved" >&2; exit 1; }
echo "2/5 affected files"
for p in "${PACKS[@]}"; do echo "--- $p"; restic find --pack "$p" || true; done
read -r -p "Repair? [y/N] " ans; [ "$ans" = y ] || exit 0
echo "3/5 restic repair packs"; restic repair packs "${PACKS[@]}" || true
echo "4/5 restic repair snapshots --forget"; restic repair snapshots --forget
echo "5/5 restic prune"; restic prune
""" & "echo \"done; the next backups re-add what was lost. Verify: restic check --read-data-subset=" & subset & "\"\n"

proc check(ctx: Ctx): JobResult =
  ## Full structure check every time, plus one of N data subsets in rotation.
  let n = ctx.job.checkSubset
  var k = ctx.st.data{"check_next"}.getInt(1)
  if k < 1 or k > n: k = 1
  let o = ctx.restic(@["check", "--read-data-subset=" & $k & "/" & $n], tee = true)
  result = fromOutcome(o, "check " & $k & "/" & $n)
  if not result.isSuccess and not o.timedOut and not o.interrupted and not ctx.dryRun:
    let packs = damagedPacks(o.output)
    if packs.len > 0:
      let dir = ctx.cfg.stateDir / "repair"
      createDir(dir)
      let path = dir / ctx.job.name & "-" & now().format("yyyyMMdd-HHmm") & ".sh"
      writeFileAtomic(path, repairScript(ctx.cfg, ctx.job, packs, $k & "/" & $n), 0o700)
      result.message.add "; " & $packs.len & " damaged pack(s), repair script: " & path
      ctx.r.log "repair script written: " & path
  if result.isSuccess and not ctx.dryRun:
    ctx.st.data["check_next"] = %(k mod n + 1)
    ctx.st.data["check_last"] = %($k & "/" & $n)

proc restoreOne(ctx: Ctx, g: Group): JobResult =
  let what = "restore test " & g.host & "/" & g.tag
  let o = ctx.restic(@["snapshots", "--json", "--host", g.host, "--tag", g.tag, "--latest", "1"],
                     mutating = false, capture = true)
  if o.code != 0: return fromOutcome(o, what & ": snapshots")
  var snaps = try: parseJson(o.output).getElems
              except JsonParsingError: return failed(what & ": cannot parse snapshot list")
  if snaps.len == 0: return failed(what & ": no snapshots")
  # --latest 1 is per host+paths group: take the newest overall
  snaps.sort(proc (a, b: JsonNode): int = cmp(b{"time"}.getStr, a{"time"}.getStr))
  let snap = snaps[0]
  let id = snap{"id"}.getStr
  let snapTime = try: parseResticTime(snap{"time"}.getStr)
                 except ValueError: return failed(what & ": cannot parse snapshot time")
  for p in snap{"paths"}.getElems:
    let file = p.getStr.strip(leading = false, chars = {'/'}) & "/" & CanaryName
    let d = ctx.restic(@["dump", id, file], mutating = false, capture = true)
    if d.code != 0: continue
    let problem = verifyCanary(d.output, snapTime)
    if problem.len > 0: return failed(what & ": " & problem)
    ctx.r.log what & ": ok (" & id[0 ..< 8] & ", " & file & ")"
    return ok()
  failed(what & ": no " & CanaryName & " in snapshot " & id[0 ..< min(8, id.len)])

proc restoreTest(ctx: Ctx): JobResult =
  result = ok()
  let last = ctx.st.data{"restore_tested"}.getBiggestInt(0)
  if getTime().toUnix - last < ctx.job.restoreTest:
    return
  if ctx.dryRun:
    for g in ctx.job.restore: echo "would test a restore of ", CanaryName, " from ", g.host, "/", g.tag
    return
  for g in ctx.job.restore:
    result = result.worse(ctx.restoreOne(g))
  if result.isSuccess:
    ctx.st.data["restore_tested"] = %getTime().toUnix

proc runMaintain*(ctx: Ctx): JobResult =
  let job = ctx.job
  result = ctx.rcloneCheck
  ctx.unlock
  for rule in job.forget:
    result = result.worse(ctx.forget(rule.host, rule.tag, rule.keep))
  if job.prune and result.isSuccess:
    result = result.worse(ctx.prune)
  if job.checkSubset > 0:
    result = result.worse(ctx.check)
  if job.restoreTest > 0:
    result = result.worse(ctx.restoreTest)
