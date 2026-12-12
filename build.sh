#!/bin/bash
# Baut die App (Release) und assembliert dist/<APP_NAME>.app:
# Bundle + Info.plist + Icon + Sparkle.framework + Signierung.
#
# Konfiguration: app.env (eingecheckt) und optional release.env (gitignored, s. release.env.example).
# Ohne release.env entsteht ein ad-hoc signierter Build; Auto-Updates nur mit ENABLE_UPDATES=1.
set -euo pipefail
cd "$(dirname "$0")"

source app.env
[ -f release.env ] && source release.env
VERSION="$(tr -d '[:space:]' < VERSION)"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

echo "→ swift build -c release ($APP_NAME $VERSION)"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
APP="dist/$APP_NAME.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks"
cp "$BIN_DIR/$EXECUTABLE" "$APP/Contents/MacOS/$EXECUTABLE"

# SwiftPM trägt als SDK-Version die Mindestversion ein (15.0). macOS behandelt die App dann
# wie für Sequoia gelinkt (Kompatibilitätsmodus, alter Look unter macOS 26+) → echte SDK-Version setzen.
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
vtool -set-build-version macos "$MIN_MACOS" "$SDK_VERSION" -replace \
	-output "$APP/Contents/MacOS/$EXECUTABLE" "$APP/Contents/MacOS/$EXECUTABLE"

# Lokalisierung. Quelle aller UI-Texte ist der String Catalog Localization/Localizable.xcstrings
# (Entwicklungssprache Englisch: Schlüssel = englischer Text im Code, `Text("…")` bzw.
# `String(localized: "…")`). Er wird hier zu <Sprache>.lproj/Localizable.strings(dict) kompiliert;
# macOS wählt die Sprache aus den Systemeinstellungen (auch pro App unter Allgemein →
# Sprache & Region → Apps). Ohne Bundle (.build/debug/Tiro, swift test) ist alles Englisch.
# Neue Texte: scripts/sync-strings.sh trägt sie in den Katalog ein; Übersetzungen ergänzen
# (Xcode oder JSON) – LocalizationTests prüft, dass keine fehlt.
# Neue Sprache: Übersetzungen im Katalog ergänzen, Sprache in LOCALIZATIONS eintragen und unten
# eine InfoPlist.strings (Berechtigungstexte) für sie anlegen.
LOCALIZATIONS="en de"
RES="$APP/Contents/Resources"
mkdir -p "$RES"
xcrun xcstringstool compile Localization/Localizable.xcstrings --output-directory "$RES"
for lang in $LOCALIZATIONS; do mkdir -p "$RES/$lang.lproj"; done
cat > "$RES/de.lproj/InfoPlist.strings" <<STRINGS
"NSMicrophoneUsageDescription" = "$APP_NAME nimmt dein Mikrofon auf, um deine eigene Stimme in die Meeting-Aufnahme zu mischen.";
"NSCalendarsFullAccessUsageDescription" = "$APP_NAME übernimmt Titel und Teilnehmer des laufenden Termins als Meeting-Namen und Namensvorschläge für die Sprecher.";
"NSAudioCaptureUsageDescription" = "$APP_NAME nimmt den Ton der Meeting-App (Webex/Teams/Zoom) auf, während ein Meeting läuft.";
STRINGS
plutil -lint -s "$RES/de.lproj/InfoPlist.strings"
LOCALIZATION_KEYS="	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleLocalizations</key>
	<array>$(for lang in $LOCALIZATIONS; do printf '\n\t\t<string>%s</string>' "$lang"; done)
	</array>"

# App-Icon: Assets/AppIcon.png (1024 × 1024, transparent, Körper 824 px im macOS-Raster)
# → AppIcon.icns mit allen Größen.
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
	sips -z $size $size Assets/AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
	sips -z $((size * 2)) $((size * 2)) Assets/AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$RES/AppIcon.icns"
rm -rf "$(dirname "$ICONSET")"

# Sparkle einbetten. Die XPC-Services braucht nur eine Sandbox-App → weglassen.
ditto "$BIN_DIR/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
rm -rf "$APP/Contents/Frameworks/Sparkle.framework/XPCServices" \
       "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/$EXECUTABLE"

# Update-Feed: Appcast des neuesten GitHub-Releases. Nur für Release-Builds (release.sh setzt
# ENABLE_UPDATES=1), damit selbst gebaute Apps sich nicht durch die offizielle ersetzen.
UPDATE_KEYS=""
if [ "${ENABLE_UPDATES:-0}" = "1" ]; then
	[ -n "${GITHUB_REPO:-}" ] || { echo "Fehler: GITHUB_REPO fehlt in app.env" >&2; exit 1; }
	FEED_URL="https://github.com/$GITHUB_REPO/releases/latest/download/appcast.xml"
	UPDATE_KEYS="	<key>SUFeedURL</key>
	<string>$FEED_URL</string>
	<key>SUPublicEDKey</key>
	<string>$SPARKLE_PUBLIC_KEY</string>
	<key>SUEnableAutomaticChecks</key>
	<true/>"
	echo "→ Updates: $FEED_URL"
else
	echo "→ Updates: aus (nur mit ENABLE_UPDATES=1, z. B. über release.sh)"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>
	<string>$APP_NAME</string>
	<key>CFBundleDisplayName</key>
	<string>$APP_NAME</string>
	<key>CFBundleIdentifier</key>
	<string>$BUNDLE_ID</string>
	<key>CFBundleExecutable</key>
	<string>$EXECUTABLE</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
$LOCALIZATION_KEYS
	<!-- Sparkle vergleicht CFBundleVersion → bei jedem Release erhöhen (VERSION-Datei) -->
	<key>CFBundleShortVersionString</key>
	<string>$VERSION</string>
	<key>CFBundleVersion</key>
	<string>$VERSION</string>
	<key>LSMinimumSystemVersion</key>
	<string>$MIN_MACOS</string>
	<!-- Nur Menubar, kein Dock-Icon -->
	<key>LSUIElement</key>
	<true/>
	<key>NSMicrophoneUsageDescription</key>
	<string>$APP_NAME records your microphone to mix your own voice into the meeting recording.</string>
	<!-- Laufender Termin → Meeting-Name + Teilnehmer als Namensvorschläge -->
	<key>NSCalendarsFullAccessUsageDescription</key>
	<string>$APP_NAME uses the title and attendees of the current calendar event as the meeting name and as name suggestions for the speakers.</string>
	<!-- Pflicht für Core-Audio-Prozess-Taps (Systemaudio der Meeting-App) -->
	<key>NSAudioCaptureUsageDescription</key>
	<string>$APP_NAME records the audio of the meeting app (Webex/Teams/Zoom) while a meeting is running.</string>
	<!-- NeMo-Speech.cpp-Server läuft lokal (http://127.0.0.1:8100) -->
	<key>NSAppTransportSecurity</key>
	<dict>
		<key>NSAllowsArbitraryLoads</key>
		<true/>
	</dict>
$UPDATE_KEYS
</dict>
</plist>
PLIST
plutil -lint -s "$APP/Contents/Info.plist"

# Signieren – von innen nach außen, ohne --deep.
# Ad-hoc („-“): Jeder neue Build setzt erteilte Berechtigungen (Mikrofon, Audioaufnahme,
# Kalender) zurück. Mit fester Identität (scripts/create-signing-cert.sh) bleiben sie erhalten.
if [ "$SIGN_IDENTITY" = "-" ]; then
	echo "→ Signierung: ad-hoc (Berechtigungen werden bei jedem Build zurückgesetzt)"
else
	echo "→ Signierung: $SIGN_IDENTITY"
fi
SPK="$APP/Contents/Frameworks/Sparkle.framework"
sign() { codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$@"; }
sign "$SPK/Versions/B/Autoupdate"
sign "$SPK/Versions/B/Updater.app"
sign "$SPK"
sign "$APP"
codesign --verify --strict "$APP"

echo "→ Fertig: $APP ($VERSION)"
echo "  Start: open $APP"
