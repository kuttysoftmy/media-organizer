#!/bin/sh
# Builds MediaOrganizer.app (ad-hoc signed) from the Swift sources.
set -eu
cd "$(dirname "$0")"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/moz-module-cache2}"
SCRATCH="${SCRATCH_PATH:-/tmp/moz-build2}"

xcrun swift build -c release --disable-sandbox --scratch-path "$SCRATCH"
BIN_DIR="$(xcrun swift build -c release --disable-sandbox --scratch-path "$SCRATCH" --show-bin-path)"

APP="MediaOrganizer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN_DIR/MediaOrganizer" "$APP/Contents/MacOS/MediaOrganizer"
chmod +x "$APP/Contents/MacOS/MediaOrganizer"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>MediaOrganizer</string>
    <key>CFBundleDisplayName</key>
    <string>Media Organizer</string>
    <key>CFBundleIdentifier</key>
    <string>com.kiss.mediaorganizer</string>
    <key>CFBundleExecutable</key>
    <string>MediaOrganizer</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.1.2</string>
    <key>CFBundleVersion</key>
    <string>4</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP"
echo "Built: $(pwd)/$APP"
