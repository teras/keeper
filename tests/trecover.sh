#!/bin/bash
# keeper recover end to end, without root or network: a local restic repo, a kit,
# then recover from file:// driven through its prompts, and the restored files compared.
set -euo pipefail
keeper=$1
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
mkdir -p "$d/etc/keeper" "$d/src/sub" "$d/kits" "$d/out" "$d/w"
echo "photo" > "$d/src/a.jpg"
echo "deep" > "$d/src/sub/b.txt"
echo "repopass" > "$d/etc/keeper/restic.pass"
chmod 600 "$d/etc/keeper/restic.pass"
export RESTIC_PASSWORD_FILE=$d/etc/keeper/restic.pass
restic init -q -r "$d/repo"
restic backup -q -r "$d/repo" --host nas --tag data "$d/src"
unset RESTIC_PASSWORD_FILE

# the identity (keeper is built with cheap argon2id and scrypt costs for the tests)
printf 'master-1\nmaster-1\n123456\n123456\n' |
  "$keeper" kit-key --output "$d/kits/identity.age" > "$d/kitkey.out"
recipient=$(grep -o 'age1[a-z0-9]*' "$d/kitkey.out")
cat > "$d/etc/keeper/keeper.toml" <<TOML
host = "nas"
user = "$(id -un)"
state_dir = "$d/state"
[kit]
recipient = "$recipient"
[[job]]
name = "data"
engine = "restic"
source = "$d/src"
repo = "$d/repo"
password = "$d/etc/keeper/restic.pass"
every = "1d"
at = "03:00"
TOML
"$keeper" kit --config "$d/etc/keeper/keeper.toml" > /dev/null
cp "$d/state/kit/nas.age" "$d/kits/"

# wrong PIN once, then: host 1 → restore files → repo 1 → snapshot 1 → all of it → into out/ → yes
printf '%s\n' master-1 000000 master-1 123456 1 2 1 1 1 "$d/out" y 0 0 0 0 |
  "$keeper" recover "file://$d/kits" --system-tools --work "$d/w" > "$d/recover.out" 2>&1 || {
    cat "$d/recover.out"; exit 1; }
grep -q "wrong master password or PIN" "$d/recover.out"
grep -q "files: .*; free: .* on " "$d/recover.out" || { echo "recover did not show the free space"; exit 1; }
cmp "$d/src/a.jpg" "$d/out$d/src/a.jpg"
cmp "$d/src/sub/b.txt" "$d/out$d/src/sub/b.txt"
[ -z "$(ls -A "$d/w")" ] || { echo "recover left files behind in its work directory"; exit 1; }

# the kit is a standard age file: the identity recover shows opens it with age and tar
if command -v age > /dev/null; then
  printf '%s\n' master-1 123456 1 5 show 0 0 |
    "$keeper" recover "file://$d/kits" --system-tools --work "$d/w" 2>&1 |
    grep -o 'AGE-SECRET-KEY-1[A-Z0-9]*' > "$d/identity" || { echo "recover showed no identity"; exit 1; }
  mkdir "$d/plain"
  age -d -i "$d/identity" "$d/kits/nas.age" | tar -x -C "$d/plain"
  cmp "$d/etc/keeper/restic.pass" "$d/plain/files$d/etc/keeper/restic.pass"
  [ -f "$d/plain/MANIFEST" ] && [ -f "$d/plain/kit.json" ]
fi
echo "recover: ok"
