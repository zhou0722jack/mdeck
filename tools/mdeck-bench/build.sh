#!/bin/sh
# Builds MDeckBench.exe, a plain x86-64 Windows (PE32+, GUI subsystem) D3D11
# benchmark that mdeck runs through FEX -> Wine -> DXMT -> Metal, and copies it
# into app/Madeira/ so the app bundle ships it (Library › Desktop tools ›
# Performance benchmark deploys it to C:\Tools\MDeckBench.exe).
#
# Uses the repository's own llvm-mingw toolchain; no winebuild, no Wine
# builtin marker: the result is an ordinary guest executable.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
TOOLCHAIN="${MDECK_BENCH_TOOLCHAIN:-$ROOT/toolchains/llvm-mingw-20260421-ucrt-macos-universal}"
CXX="$TOOLCHAIN/bin/x86_64-w64-mingw32-clang++"
STRIP="$TOOLCHAIN/bin/x86_64-w64-mingw32-strip"
OUT="$HERE/MDeckBench.exe"
APP_COPY="$ROOT/app/Madeira/MDeckBench.exe"

if [ ! -x "$CXX" ]; then
    echo "build.sh: missing $CXX (unpack toolchains/llvm-mingw-20260421-ucrt-macos-universal.tar.xz)" >&2
    exit 1
fi

"$CXX" -std=c++17 -O2 -Wall -Wextra -Werror \
    -mwindows -static -static-libgcc -static-libstdc++ \
    -fno-ident -Wl,--no-insert-timestamp \
    -o "$OUT.tmp" "$HERE/mdeck_bench.cpp" \
    -ld3d11 -ldxgi -luuid -lwinmm -lgdi32 -luser32
if [ -x "$STRIP" ]; then
    "$STRIP" --strip-all "$OUT.tmp"
fi
mv -f "$OUT.tmp" "$OUT"
cp -f "$OUT" "$APP_COPY"
echo "build.sh: $(wc -c < "$OUT" | tr -d ' ') bytes -> $OUT"
echo "build.sh: copied to $APP_COPY"
