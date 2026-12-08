#!/bin/bash
# Builds the static libsodium that keeper links (src/sodium.nim) into target/sodium/.
# The tarball is checked against a pinned sha256 and, when minisign is installed,
# against libsodium's signature.
#   scripts/sodium.sh            glibc, with the system's gcc (what `make local` uses)
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=1.0.22
SHA256=adbdd8f16149e81ac6078a03aca6fc03b592b89ef7b5ed83841c086191be3349
PUBKEY=RWQf6LRCGA9i53mlYecO4IzT51TGPpvWucNSCh1CBM0QTaLn73Y7GFO3
URL=https://download.libsodium.org/libsodium/releases/libsodium-$VERSION.tar.gz

out=$PWD/target/sodium
if [ -f "$out/lib/libsodium.a" ] && [ "$(cat "$out/VERSION" 2>/dev/null)" = "$VERSION" ]; then
  echo "libsodium $VERSION already built: $out/lib/libsodium.a"
  exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/dl"
curl -fsSL -o "$work/dl/libsodium.tar.gz" "$URL"
curl -fsSL -o "$work/dl/libsodium.tar.gz.minisig" "$URL.minisig"
echo "$SHA256  $work/dl/libsodium.tar.gz" | sha256sum -c --quiet -
if command -v minisign >/dev/null; then
  minisign -Vm "$work/dl/libsodium.tar.gz" -x "$work/dl/libsodium.tar.gz.minisig" -P "$PUBKEY"
else
  echo "minisign not installed: checked the pinned sha256 only"
fi

mkdir "$work/src"
tar -xzf "$work/dl/libsodium.tar.gz" -C "$work/src"
cd "$work/src/libsodium-$VERSION"
./configure --disable-shared --enable-static --prefix="$work/out" \
  CFLAGS="-O2 -ffunction-sections -fdata-sections" >/dev/null
make -j"$(nproc)" >/dev/null 2>&1
make install >/dev/null

rm -rf "$out"
mkdir -p "$out/lib"
cp "$work/out/lib/libsodium.a" "$out/lib/"
echo "$VERSION" > "$out/VERSION"
echo "built $out/lib/libsodium.a"
