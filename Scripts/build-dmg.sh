#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dmg="build/Fleet-Monitor.dmg"
codesign --verify --strict --all-architectures "build/Fleet Monitor.app"
swift Scripts/Installer.swift
uv run --no-project --with 'dmgbuild==2.0.0' --with pyobjc-framework-Quartz \
    dmgbuild -s Scripts/dmg-settings.py "Fleet Monitor" "$dmg"
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$dmg"
    codesign --verify --strict "$dmg"
fi
hdiutil verify "$dmg"
