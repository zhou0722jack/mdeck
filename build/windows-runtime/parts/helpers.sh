#!/usr/bin/env bash
set -euo pipefail
R="${ROOT:?}"
TC="$R/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin"
bash "$R/build/faultrep/build.sh"
"$TC/arm64ec-w64-mingw32-clang" -shared -O2 -Wl,--no-insert-timestamp \
    -o "$R/app/Madeira/arm64ec-windows/wineios.drv" "$R/build/wineios-drv/wineios.c"
# aarch64-vulkan (185): the same stub for aarch64 sessions (a native ARM64 program, e.g. the ARM64 Java).
"$TC/aarch64-w64-mingw32-clang" -shared -O2 -Wl,--no-insert-timestamp \
    -o "$R/app/Madeira/aarch64-windows/wineios.drv" "$R/build/wineios-drv/wineios.c"
"$TC/x86_64-w64-mingw32-clang" -shared -O2 -nostdlib -fno-stack-protector \
    -Wl,--entry,DllMainCRTStartup,--no-insert-timestamp \
    -o "$R/app/Madeira/arm64ec-windows/tftrace-x64.dll" "$R/build/tftrace/tftrace-x64.c" -lkernel32

# Stage the iPhoneOS GL core and both audio architectures with their notices.
# SDL uses the bin directory. OpenAL expects the toolchain root instead.
WINEMETALGL_SDK=iphoneos bash "$R/build/winemetalgl-ios/fetch.sh"
LLVM_MINGW="$TC" SDL3_WORK="$R/toolchains/sdl3" bash "$R/build/sdl3/build.sh"
LLVM_MINGW="${TC%/bin}" bash "$R/build/openal-soft/build.sh"
