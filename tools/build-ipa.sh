#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
JOBS="${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || echo 8)}"
export ROOT JOBS

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

[[ "$(uname -s)" == "Darwin" ]] || die "Madeira must be built on macOS with Xcode."
command -v xcodebuild >/dev/null || die "Xcode is required. Install it from the App Store first."
command -v xcrun >/dev/null || die "Xcode command-line tools are required."
command -v brew >/dev/null || die "Homebrew is required: https://brew.sh"
command -v python3 >/dev/null || die "python3 is required (ships with Xcode command-line tools)."

if [[ "${MADEIRA_BUILD_ONLY:-0}" == 1 ]]; then
  # This manual route builds only the universal app with fresh signing.
  unset MADEIRA_OBELISK_PAYLOAD MADEIRA_GRAPHICS_216_IPA MADEIRA_VERIFY_ONLY
elif [[ -n "${MADEIRA_GRAPHICS_216_IPA:-}" ]]; then
  python3 "$ROOT/tools/build/graphics-216.py" verify "$MADEIRA_GRAPHICS_216_IPA"
fi

log "Installing build dependencies"
if [[ "${MADEIRA_RUNTIME_INPUT:-}" == 50584088401 && "$(uname -m)" == x86_64 ]]; then
  # The Intel image has CMake and Ninja. Meson is needed only by the PE recipes.
  brew install bison
  command -v flex >/dev/null || brew install flex
  for tool in cmake ninja pkg-config; do
    command -v "$tool" >/dev/null || brew install "$tool"
  done
else
  brew install cmake ninja meson pkg-config autoconf automake libtool bison flex sevenzip llvm
fi
export PATH="$(brew --prefix bison)/bin:$(brew --prefix llvm)/bin:$PATH"

log "Checking out submodules"
git -C "$ROOT" submodule update --init --recursive

if [[ "${MADEIRA_BUILD_ONLY:-0}" != 1 ]]; then
  log "Validating bundled Wine prefix"
  bash "$ROOT/tools/check-prefix-template.sh" "$ROOT/app/Madeira/prefix-template.tar.gz"
fi

"$ROOT/tools/build/setup-llvm-mingw.sh"
if [[ "${MADEIRA_RUNTIME_INPUT:-}" == 50584088401 ]]; then
  export PATH="$PATH:$ROOT/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin"
fi
bash "$ROOT/build/steam-bootstrap/build.sh"
# Madeira Dock: without dockhost.exe in the bundle the app hides Dock and the Steam library.
if [[ "${MADEIRA_BUILD_ONLY:-0}" != 1 ]]; then
  log "Building Madeira Dock"
  "$ROOT/build/madeira-dock/build.sh"
fi
"$ROOT/tools/build/build-wine.sh"
if [[ "${MADEIRA_BUILD_ONLY:-0}" != 1 && "${MADEIRA_CHECK_RECLAIM:-0}" == 1 ]]; then
  log "Checking iPhoneOS arm64 reclamation and symbols with generated Wine headers"
  uname -m
  xcrun --sdk iphoneos --show-sdk-version
  test -s "$ROOT/wine/build-macos/include/config.h"
  python3 "$ROOT/tests/host/check-dead-reclaim.py"
  log "iPhoneOS reclamation checks exited 0"
fi
"$ROOT/tools/build/build-fex-ios.sh"
"$ROOT/build/rppairing-ios/build.sh"
"$ROOT/tools/build/build-freetype-ios.sh"

log "Building GnuTLS stack for iOS"
"$ROOT/build/gnutls-ios/build.sh"
"$ROOT/tools/build/sync-gnutls-libs.sh"

log "Building FFmpeg for iOS"
"$ROOT/build/ffmpeg/build.sh"

log "Bootstrapping wineserver"
"$ROOT/build/wineserver/build.sh"

log "Building Wine unix libraries"
"$ROOT/build/ntdll-unix/build.sh"
"$ROOT/build/win32u-unix/build.sh"

"$ROOT/tools/build/build-llvm-ios.sh"
# Xcode 26 installs the Metal compiler separately; returns at once when present.
xcodebuild -downloadComponent MetalToolchain >/dev/null 2>&1 || true
"$ROOT/tools/build/build-shader-headers.sh"
"$ROOT/tools/build/build-dxmt-ios.sh"
"$ROOT/tools/build/prepare-vcruntime.sh"
"$ROOT/build/stage-licenses.sh"

if [[ "${MADEIRA_BUILD_ONLY:-0}" == 1 ]]; then
  log "Assembling this run's runtime components"
  python3 "$ROOT/tools/build/direct-runtime.py" stage
else
  log "Building and verifying the bundled runtime components"
  python3 "$ROOT/tools/build/runtime-components.py" build all
  if [[ "${GITHUB_ACTIONS:-}" != true ]]; then
    "$ROOT/build/wine-i386/build.sh"
  fi
fi
"$ROOT/tools/build/package-ipa.sh"
[[ "${MADEIRA_VERIFY_ONLY:-0}" != 1 ]] || exit 0

printf '\n\033[1;32mDone: %s/dist/Madeira.ipa\033[0m\n' "$ROOT"
