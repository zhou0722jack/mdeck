#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
APP_NAME="MDeckBuilds"
DISPLAY_NAME="MDeck Builds"
OUT_APP="${1:-$REPO_ROOT/dist/${APP_NAME}.app}"

echo "==> Building $APP_NAME (release)..."
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
    for candidate in /Applications/Xcode.app/Contents/Developer /Applications/Xcode-beta.app/Contents/Developer; do
        if [[ -d "$candidate" ]]; then
            export DEVELOPER_DIR="$candidate"
            break
        fi
    done
fi
echo "==> Using DEVELOPER_DIR=${DEVELOPER_DIR:-$(xcode-select -p)}"
cd "$SCRIPT_DIR"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/MDeckReleaseViewer"
if [[ ! -x "$BIN_PATH" ]]; then
    echo "error: built binary not found at $BIN_PATH" >&2
    exit 1
fi

echo "==> Assembling macOS app bundle at $OUT_APP..."
rm -rf "$OUT_APP"
mkdir -p "$OUT_APP/Contents/MacOS" "$OUT_APP/Contents/Resources"

cp "$BIN_PATH" "$OUT_APP/Contents/MacOS/$APP_NAME"
chmod +x "$OUT_APP/Contents/MacOS/$APP_NAME"

# Build AppIcon.icns from the repo's 1024px mdeck icon if available
SOURCE_ICON="$REPO_ROOT/app/Madeira/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
if [[ -f "$SOURCE_ICON" ]] && command -v sips >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
    TMP_ICON_DIR="$(mktemp -d)"
    ICONSET="$TMP_ICON_DIR/AppIcon.iconset"
    mkdir -p "$ICONSET"
    for sz in 16 32 128 256 512; do
        sips -z "$sz" "$sz" "$SOURCE_ICON" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null 2>&1
        sz2=$((sz * 2))
        sips -z "$sz2" "$sz2" "$SOURCE_ICON" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null 2>&1
    done
    if iconutil -c icns "$ICONSET" -o "$OUT_APP/Contents/Resources/AppIcon.icns" 2>/dev/null; then
        echo "==> Embedded AppIcon.icns from mdeck AppIcon-1024.png"
    fi
    rm -rf "$TMP_ICON_DIR"
fi

cat > "$OUT_APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.mdeck.builds-viewer</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.developer-tools</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

echo "==> Ad-hoc signing $OUT_APP..."
codesign --force --deep --sign - "$OUT_APP"

echo "==> Done! App ready at: $OUT_APP"
