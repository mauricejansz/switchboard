#!/bin/bash
# Builds build/Switchboard.app as a universal binary (Apple silicon + Intel).
# Needs only the Xcode Command Line Tools (swiftc) — no Xcode project.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=$(cat VERSION)
APP=build/Switchboard.app
mkdir -p build/obj

# Compile first: a failed build must not leave a half-deleted app behind.
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "$arch-apple-macos14" \
    app/main.swift -o "build/obj/Switchboard-$arch"
done
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
lipo -create build/obj/Switchboard-arm64 build/obj/Switchboard-x86_64 \
  -output "$APP/Contents/MacOS/Switchboard"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Switchboard</string>
  <key>CFBundleDisplayName</key><string>Switchboard</string>
  <key>CFBundleIdentifier</key><string>com.mauricejansz.switchboard</string>
  <key>CFBundleExecutable</key><string>Switchboard</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Switchboard closes the iTerm or Terminal tab of a Claude session when you ask it to.</string>
  <key>NSHumanReadableCopyright</key><string>© Maurice Jansz — MIT licence</string>
</dict></plist>
PLIST

# Ad-hoc signature: enough for a locally built app. Downloaded builds still
# need Developer ID signing + notarization to open without a Gatekeeper prompt.
codesign --force --sign - "$APP" >/dev/null
echo "Built $APP ($VERSION, $(lipo -archs "$APP/Contents/MacOS/Switchboard"))"
