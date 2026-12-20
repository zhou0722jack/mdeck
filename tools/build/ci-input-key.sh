#!/usr/bin/env bash
set -euo pipefail
xcode=$(xcodebuild -version)
sdk=$(xcrun --sdk iphoneos --show-sdk-version)
compiler=$(xcrun clang --version)
# The default Darwin target embeds the runner's kernel version, not an SDK input.
# Keep the full banner for errors and preserve the target architecture in the key.
compiler_key=$(printf '%s\n' "$compiler" | awk '/^Target: .*[-]apple[-]darwin[0-9.]+$/ { sub(/darwin[0-9.]+$/, "darwin") } { print }')

sdk_build=$(xcrun --sdk iphoneos --show-sdk-build-version)
macos_sdk=$(xcrun --sdk macosx --show-sdk-version)
macos_sdk_build=$(xcrun --sdk macosx --show-sdk-build-version)
repo_root=$(git rev-parse --show-toplevel)
rustc=$(cd "$repo_root/build/rppairing-ios" && rustc -vV)
fingerprint() { shasum -a 256 | cut -c1-20; }
flags() { env | LC_ALL=C sort | awk -F= -v pattern="$1" '$1 ~ pattern'; }
key=$( { printf '%s\n' "$xcode" "$sdk" "$sdk_build" "$macos_sdk" "$macos_sdk_build" "$compiler_key"; uname -sm; flags '^(CC|CXX|AR|RANLIB|CFLAGS|CXXFLAGS|CPPFLAGS|LDFLAGS|SDKROOT|MACOSX_DEPLOYMENT_TARGET|IPHONEOS_DEPLOYMENT_TARGET|ImageOS)$'; } | fingerprint)
rust=$( { printf '%s\n' "$key" "$rustc"; flags '^(RUSTFLAGS|CARGO_ENCODED_RUSTFLAGS|RUSTUP_TOOLCHAIN)$'; } | fingerprint)
graphics=$( { printf '%s\n' "$key"; flags '^(DXMT_METAL_STD|MADEIRA_ONLY|MADEIRA_MSC_ROOT)$'; } | fingerprint)
# The shared IPA cache is universal-only. Never emit the private input path.
ipa_cacheable=true
linux_payload=0
graphics_payload=0
if [[ -n "${MADEIRA_OBELISK_PAYLOAD:-}" ]]; then linux_payload=1; ipa_cacheable=false; fi
if [[ -n "${MADEIRA_GRAPHICS_216_IPA:-}" ]]; then graphics_payload=1; ipa_cacheable=false; fi
ipa=$( { printf '%s\n' "$key" "$rust" "$graphics" "linux=$linux_payload" "graphics216=$graphics_payload"; flags '^(CONFIGURATION|MADEIRA_MOLTENVK)$'; } | fingerprint)
if [[ -n "${MADEIRA_PLANNED_SDK:-}" && "$key" != "$MADEIRA_PLANNED_SDK" ]]; then
  printf '%s\n' "$xcode" "iOS SDK: $sdk ($sdk_build)" "macOS SDK: $macos_sdk ($macos_sdk_build)" "$compiler" >&2
  echo "ERROR: this runner's build inputs differ from the planned IPA key" >&2
  exit 1
fi
if [[ -n "${MADEIRA_PLANNED_IPA:-}" && "$ipa" != "$MADEIRA_PLANNED_IPA" ]]; then
  printf 'Planned app key: %s\nActual app key: %s\nRust key: %s\nGraphics key: %s\n%s\n' \
    "$MADEIRA_PLANNED_IPA" "$ipa" "$rust" "$graphics" "$rustc" >&2
  echo "ERROR: this runner's app build inputs differ from the planned IPA key" >&2
  exit 1
fi
printf 'key=%s\nrust=%s\ngraphics=%s\nipa=%s\nipa_cacheable=%s\n' "$key" "$rust" "$graphics" "$ipa" "$ipa_cacheable" >> "$GITHUB_OUTPUT"
