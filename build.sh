#!/bin/bash
# Builds NeverOnTop.app into ./build
set -euo pipefail
cd "$(dirname "$0")"

APP=build/NeverOnTop.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -O -swift-version 5 \
    -framework AppKit -framework ApplicationServices -framework ServiceManagement \
    Sources/main.swift -o "$APP/Contents/MacOS/NeverOnTop"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>NeverOnTop</string>
    <key>CFBundleExecutable</key><string>NeverOnTop</string>
    <key>CFBundleIdentifier</key><string>local.neverontop</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.1</string>
    <key>LSMinimumSystemVersion</key><string>12.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

# Sign with a real certificate so the Accessibility grant survives rebuilds.
# (Ad-hoc signatures are tied to the binary's hash, so macOS treats every build
# as a new app and the permission silently stops applying.)
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning \
    | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')}"
if [ -n "$IDENTITY" ]; then
    codesign --force --options runtime --sign "$IDENTITY" "$APP"
else
    echo "warning: no signing certificate found; using ad-hoc signing." >&2
    echo "         You'll need to re-grant Accessibility after every rebuild." >&2
    codesign --force --sign - "$APP"
fi
echo "Built $APP"
