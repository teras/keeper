#!/bin/bash
# Runs all tests. Needs restic; the mount namespace test uses `unshare -r` (no root).
set -e
cd "$(dirname "$0")/.."
scripts/sodium.sh >/dev/null
if [ ! -d target/age-testkit ]; then   # the official age test vectors (C2SP/CCTV)
  k=$(mktemp -d)
  curl -fsSL -o "$k/cctv.tar.gz" https://github.com/C2SP/CCTV/archive/refs/heads/main.tar.gz
  tar -xzf "$k/cctv.tar.gz" -C "$k" CCTV-main/age/testdata
  mkdir -p target && mv "$k/CCTV-main/age/testdata" target/age-testkit
  rm -rf "$k"
fi
cheap="-d:keeperCheapKdf -d:KitArgonOps=1 -d:KitArgonMemMiB=8 -d:KitScryptLogN=10"   # the identity's costs, for tests only
for t in tests/t*.nim; do
  nim c -r --hints:off --path:src $cheap --outdir:target/tests "$t"
done
nim c --hints:off --path:src --outdir:target/tests --passL:-static tests/staticuser.nim 2>&1 | grep -v "statically linked" || true
target/tests/staticuser
nim c --hints:off --path:src --outdir:target/tests tests/nsbind.nim
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
mkdir "$d/snap" "$d/live"
echo snapshot > "$d/snap/f"
echo live > "$d/live/f"
echo "old dns" > "$d/snap/resolv.conf"
echo "new dns" > "$d/live/resolv.conf"
unshare -r target/tests/nsbind "$d/snap" "$d/live"
test "$(cat "$d/live/f")" = live
test "$(cat "$d/live/resolv.conf")" = "new dns"
nim c --hints:off --path:src $cheap -o:target/tests/keeper keeper.nim
tests/trecover.sh "$PWD/target/tests/keeper"
echo "all tests passed"
