#!/bin/bash
# The release binary: a static build, without the compiler's notes (.comment, .note.stapsdt),
# and its SHA256SUMS, in target/release/. The version stamp is the UTC date and the commit.
set -eu
cd "$(dirname "$0")/.."
rm -f target/keeper
make local
mkdir -p target/release
objcopy --remove-section=.comment --remove-section=.note.stapsdt target/keeper target/release/keeper
(cd target/release && sha256sum keeper > SHA256SUMS)
target/release/keeper --version
cat target/release/SHA256SUMS
