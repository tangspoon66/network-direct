#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build"
APP="$OUT/网络直连.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
xcrun swiftc -O -target arm64-apple-macosx13.0 -framework AppKit "$ROOT/Sources/main.swift" -o "$APP/Contents/MacOS/网络直连"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
mkdir -p "$OUT/installer"
ditto "$APP" "$OUT/installer/网络直连.app"
if [ ! -L "$OUT/installer/应用程序" ]; then ln -s /Applications "$OUT/installer/应用程序"; fi
cp "$ROOT/README.md" "$OUT/installer/使用说明.md"
hdiutil create -volname '网络直连' -srcfolder "$OUT/installer" -ov -format UDZO "$OUT/网络直连-macOS.dmg"
hdiutil verify "$OUT/网络直连-macOS.dmg"
shasum -a 256 "$OUT/网络直连-macOS.dmg" > "$OUT/SHA256SUMS.txt"
printf 'Built: %s\n' "$OUT/网络直连-macOS.dmg"
