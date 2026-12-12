#!/bin/bash
# Gleicht den String Catalog Localization/Localizable.xcstrings mit den Texten im Code ab – wie
# Xcode beim Bauen: Der Compiler meldet alle lokalisierbaren Schlüssel (`Text("…")`,
# `String(localized: "…")`, …), neue kommen ohne Übersetzung in den Katalog, nicht mehr
# benutzte werden als „stale“ markiert (dann von Hand löschen).
# Danach fehlende Übersetzungen ergänzen (Katalog in Xcode öffnen oder JSON bearbeiten);
# `swift test` (LocalizationTests) schlägt fehl, solange eine fehlt. Mehr: Kommentar in build.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/strings"

# Eigener Build-Ordner: Der Compiler schreibt .stringsdata nur für Dateien, die er übersetzt.
swift build --build-path "$TMP/build" \
	-Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$TMP/strings"
xcrun xcstringstool sync Localization/Localizable.xcstrings --stringsdata "$TMP"/strings/*.stringsdata
echo "→ Localization/Localizable.xcstrings abgeglichen – fehlende Übersetzungen zeigt: swift test --filter LocalizationTests"
