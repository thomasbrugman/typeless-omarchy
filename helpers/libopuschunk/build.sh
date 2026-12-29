#!/usr/bin/env bash
# Builds the arm64 reimplementation of libopuschunk.so, the continuous-
# encoding chunk session backend that Typeless 2.5.0 bundles in
# resources/lib/libopuschunk. It reuses the static libopus + libopusenc that
# helpers/libopusenc/build.sh already builds.
#
# Output: ../out/libopuschunk/build/linux/arm64/libopuschunk.so
# Usage:  ./build.sh [--clean]
#   env: OUT_DIR overrides the output directory
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${OUT_DIR:-$HERE/../out/libopuschunk/build/linux/arm64}"
OPUSENC_DIR="$HERE/../libopusenc"
PREFIX="$OPUSENC_DIR/work/prefix"

if [[ "${1:-}" == "--clean" ]]; then
  rm -rf "$OUT_DIR"
fi

if [[ ! -f "$PREFIX/lib/libopusenc.a" || ! -f "$PREFIX/lib/libopus.a" ]]; then
  "$OPUSENC_DIR/build.sh"
fi

CC="${CC:-gcc}"
mkdir -p "$OUT_DIR"
"$CC" -O2 -g -fPIC -Wall -Wextra -fstack-protector-strong -D_FORTIFY_SOURCE=2 \
  -I"$PREFIX/include/opus" -shared \
  -Wl,-soname,libopuschunk.so \
  -Wl,-z,max-page-size=65536 -Wl,-z,now -Wl,-z,relro \
  -Wl,--no-undefined -Wl,--as-needed \
  -Wl,--version-script="$HERE/exports.map" \
  -o "$OUT_DIR/libopuschunk.so" "$HERE/src/libopuschunk.c" \
  "$PREFIX/lib/libopusenc.a" "$PREFIX/lib/libopus.a" -lm

echo ">> built $OUT_DIR/libopuschunk.so"
file "$OUT_DIR/libopuschunk.so"
readelf -d "$OUT_DIR/libopuschunk.so" | grep -E 'NEEDED|SONAME'
nm -D --defined-only "$OUT_DIR/libopuschunk.so" | awk '{print "  export", $3}'
