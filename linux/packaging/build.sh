#!/bin/sh
# Builds the packages and the archive for servers into dist/linux/. Runs on Linux, or in the container CI uses.
#   packaging/build.sh <version>
set -eu
cd "$(dirname "$0")"
export VERSION="${1:?which version?}" ARCH="${ARCH:-$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')}"
TARGET="${CARGO_TARGET_DIR:-$(cd .. && pwd)/target}" # nfpm finds nothing through ".."
export BIN="$TARGET/release"
OUT="$(cd ../.. && pwd)/dist/linux"; mkdir -p "$OUT"
(cd .. && cargo build --release -p syncliko -p syncliko-window)
# Names without a version, so that a link to the latest release always works.
nfpm package -f nfpm.yaml -p deb -t "$OUT/syncliko-linux-$ARCH.deb"
nfpm package -f nfpm.yaml -p rpm -t "$OUT/syncliko-linux-$ARCH.rpm"
nfpm package -f nfpm.yaml -p archlinux -t "$OUT/syncliko-linux-$ARCH.pkg.tar.zst"
# A static binary for servers, if the target is installed.
T="$(uname -m)-unknown-linux-musl"
if rustc --print target-libdir --target "$T" 2>/dev/null | xargs ls >/dev/null 2>&1; then
  (cd .. && cargo build --release -p syncliko --target "$T")
  tar -C "$TARGET/$T/release" -czf "$OUT/syncliko-linux-$ARCH.tar.gz" syncliko
fi
ls -l "$OUT"
