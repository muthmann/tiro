#!/bin/bash
# DMG für die Erstinstallation: App + Verknüpfung auf /Applications zum Hineinziehen + Kurzanleitung.
# Updates laufen danach über Sparkle (ZIP) – die DMG braucht man nur einmal.
#
#   scripts/make-dmg.sh dist/Tiro.app dist/Tiro-0.1.0.dmg
set -euo pipefail

APP="${1:?Aufruf: make-dmg.sh <App.app> <Ziel.dmg>}"
DMG="${2:?Aufruf: make-dmg.sh <App.app> <Ziel.dmg>}"
NAME="$(basename "$APP" .app)"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

ditto "$APP" "$STAGE/$NAME.app"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/Installation.txt" <<EOF
$NAME $VERSION – Installation

1. Drag "$NAME" onto "Applications". Start it from there – not from this window or
   from "Downloads", otherwise the app cannot update itself.

2. On first launch macOS says it cannot verify the app (it is not notarized by Apple).
   Then open System Settings → Privacy & Security, scroll down and click
   "Open Anyway" (once; asks for your Mac password).

3. Allow microphone, system audio recording and, optionally, calendar access.

$NAME then checks for updates daily and installs them when you confirm.
Manually: Settings → General → "Check for updates …".
EOF

rm -f "$DMG"
hdiutil create -quiet -volname "$NAME $VERSION" -srcfolder "$STAGE" \
	-fs HFS+ -format UDZO -imagekey zlib-level=9 "$DMG"
hdiutil verify -quiet "$DMG"
echo "→ DMG: $DMG"
