#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="$PWD/../dist"
mkdir -p "$out"
work=$(mktemp -d)
app="$work/Payload/Starry.app"
mkdir -p "$app"
xcodebuild -version
sdk=iphoneos
target=arm64-apple-ios18.0
if [[ "${1:-}" == simulator ]]; then
  sdk=iphonesimulator
  target="$(uname -m)-apple-ios18.0-simulator"
fi
xcrun --sdk "$sdk" swiftc -swift-version 5 -parse-as-library -O -whole-module-optimization \
  -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" -target "$target" \
  -module-name Starry *.swift -o "$app/Starry"
cp Night.jpg Dusk.jpg Icon*.png Info.plist "$app/"
if [[ "$sdk" == iphonesimulator ]]; then
  plutil -replace CFBundleSupportedPlatforms.0 -string iPhoneSimulator "$app/Info.plist"
fi
plutil -replace CFBundleVersion -string "${GITHUB_RUN_NUMBER:-1}" "$app/Info.plist"
codesign --force --sign - --timestamp=none "$app"
if [[ "$sdk" == iphoneos ]]; then
  cd "$work"
  zip -qr Madeira-Starry-UI.ipa Payload
  cp Madeira-Starry-UI.ipa "$out/"
else
  echo "$app" > "$out/sim-path"
fi
