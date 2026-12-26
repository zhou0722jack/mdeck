#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$PWD/dist/NativeGuest-Debug.ipa"
mkdir -p "$PWD/dist"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app="$work/Payload/NativeGuest.app"
mkdir -p "$app/zh-Hans.lproj"
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
target=arm64-apple-ios18.0
core=integration/LinuxArm64
for src in "$core"/{NativeGuest,Arm64CPU,Arm64Integer,Arm64Memory,Arm64Vector,ElfLoader,GuestMemory,GuestVM,GuestFS,GuestThreads,GuestProcess,GuestSignals,GuestNetwork,RootImage,LinuxStartup,LinuxSyscall,NGSample}.c; do
  xcrun --sdk iphoneos clang -isysroot "$sdk" -target "$target" -std=c11 -DDEBUG=1 -O0 -g \
    -c "$src" -o "$work/$(basename "$src" .c).o"
done
xcrun --sdk iphoneos swiftc -swift-version 5 -parse-as-library -D DEBUG -D NATIVEGUEST_STANDALONE -Onone -g \
  -sdk "$sdk" -target "$target" -module-name NativeGuestDebug \
  -import-objc-header "$core/NativeGuest.h" tools/nativeguest/NativeGuestApp.swift \
  app/Madeira/LinuxArm64Diagnostic.swift "$work"/*.o -o "$work/NativeGuest"
cp "$work/NativeGuest" "$app/NativeGuest"
cp tools/nativeguest/Info.plist "$app/"
plutil -replace CFBundleVersion -string "${GITHUB_RUN_NUMBER:-1}" "$app/Info.plist"
for size in 120 152 167 180; do
  sips -z "$size" "$size" app/Madeira/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png \
    --out "$app/Icon$size.png" >/dev/null
done
python3 - "$app/zh-Hans.lproj/Localizable.strings" <<'PY'
import json, pathlib, plistlib, sys
catalog = json.loads(pathlib.Path("app/Madeira/Localizable.xcstrings").read_text())["strings"]
view = pathlib.Path("app/Madeira/LinuxArm64Diagnostic.swift").read_text()
strings = {k: v["localizations"]["zh-Hans"]["stringUnit"]["value"]
           for k, v in catalog.items() if '"' + k + '"' in view}
assert {"Run ARM64 sample", "Run P3.6 interpreter workload", "Run 60-second CPU baseline", "Share result"} <= strings.keys()
pathlib.Path(sys.argv[1]).write_bytes(plistlib.dumps(strings, fmt=plistlib.FMT_BINARY))
PY
plutil -lint "$app/Info.plist"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict --verbose "$app"
xcrun lipo "$app/NativeGuest" -verify_arch arm64
xcrun otool -L "$app/NativeGuest"
(cd "$work" && zip -qr NativeGuest-Debug.ipa Payload)
cp "$work/NativeGuest-Debug.ipa" "$out"
shasum -a 256 "$out"
