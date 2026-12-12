#!/bin/bash
# Baut die App (Release) und assembliert dist/<APP_NAME>.app:
# Bundle + Info.plist + Sparkle.framework + Signierung.
#
# Konfiguration: app.env (eingecheckt) und optional release.env (gitignored, s. release.env.example).
# Ohne release.env entsteht ein lokaler Build ohne Auto-Updates, ad-hoc signiert.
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

# Sparkle einbetten. Die XPC-Services braucht nur eine Sandbox-App → weglassen.
ditto "$BIN_DIR/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
rm -rf "$APP/Contents/Frameworks/Sparkle.framework/XPCServices" \
       "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/$EXECUTABLE"

# Update-Feed in der (privaten) GitLab-Package-Registry – nur wenn konfiguriert.
UPDATE_KEYS=""
if [ -n "${GITLAB_URL:-}" ] && [ -n "${GITLAB_PROJECT_ID:-}" ]; then
	FEED_URL="${GITLAB_URL%/}/api/v4/projects/$GITLAB_PROJECT_ID/packages/generic/$APP_NAME/feed/appcast.xml"
	UPDATE_KEYS="	<key>SUFeedURL</key>
	<string>$FEED_URL</string>
	<key>SUPublicEDKey</key>
	<string>$SPARKLE_PUBLIC_KEY</string>
	<key>SUEnableAutomaticChecks</key>
	<true/>"
	if [ -n "${UPDATE_TOKEN:-}" ]; then
		AUTH="Basic $(printf '%s:%s' "$UPDATE_TOKEN_USER" "$UPDATE_TOKEN" | base64)"
		UPDATE_KEYS="$UPDATE_KEYS
	<!-- Lese-Token (read_package_registry) für die private Registry -->
	<key>TiroUpdateAuthorization</key>
	<string>$AUTH</string>"
	fi
	echo "→ Updates: $FEED_URL"
else
	echo "→ Updates: aus (keine release.env mit GITLAB_URL/GITLAB_PROJECT_ID)"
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
