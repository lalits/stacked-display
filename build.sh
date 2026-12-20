#!/bin/bash
# Builds ~/Applications/StackedDisplay.app
set -euo pipefail
cd "$(dirname "$0")"
APP="$HOME/Applications/StackedDisplay.app"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -import-objc-header VirtualDisplay.h Layout.swift main.swift -o "$APP/Contents/MacOS/StackedDisplay"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.stackeddisplay</string>
<key>CFBundleName</key><string>StackedDisplay</string>
<key>CFBundleExecutable</key><string>StackedDisplay</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
codesign --force -s - "$APP"
echo "built $APP"
