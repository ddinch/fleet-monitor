#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

app="build/Fleet Monitor.app"
executable="$app/Contents/MacOS/FleetMonitor"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Scripts/Info.plist "$app/Contents/Info.plist"

binaries=()
for arch in ${FLEET_ARCHS:-$(uname -m)}; do
    target=(-c release --triple "$arch-apple-macosx26.0")
    swift build "${target[@]}" --product FleetMonitor -debug-info-format none \
        -Xswiftc -file-prefix-map -Xswiftc "$PWD=."
    binary="$(swift build "${target[@]}" --show-bin-path)/FleetMonitor"
    # Use the active SDK for system menus, even when SwiftPM stamps the minimum OS.
    vtool -set-build-version macos 26.0 "$(xcrun --show-sdk-version)" -replace \
        -output "build/FleetMonitor-$arch" "$binary"
    strip -S -x "build/FleetMonitor-$arch"
    binaries+=("build/FleetMonitor-$arch")
done
lipo -create "${binaries[@]}" -output "$executable"

swift Scripts/Icon.swift
iconutil -c icns build/Fleet.iconset -o "$app/Contents/Resources/Fleet.icns"
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    codesign --force --sign "$SIGN_IDENTITY" --options runtime --timestamp "$app"
else
    codesign --force --sign - "$app"
fi
codesign --verify --strict --all-architectures "$app"
echo "Built $app"
