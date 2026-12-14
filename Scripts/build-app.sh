#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product FleetMonitor
binary="$(swift build -c release --show-bin-path)/FleetMonitor"
app="build/Fleet Monitor.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Scripts/Info.plist "$app/Contents/Info.plist"
cp "$binary" "$app/Contents/MacOS/FleetMonitor"

# SwiftPM can stamp the deployment target as the SDK. Use the active SDK for system menus.
vtool -set-build-version macos 26.0 "$(xcrun --show-sdk-version)" -replace \
    -output "$app/Contents/MacOS/FleetMonitor" "$app/Contents/MacOS/FleetMonitor"
swift Scripts/Icon.swift
iconutil -c icns build/Fleet.iconset -o "$app/Contents/Resources/Fleet.icns"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "Built $app"
