#!/bin/bash
# Neues Release bauen und in die GitLab-Package-Registry hochladen.
#
#   ./release.sh 0.2.0 "Was ist neu (eine Zeile oder mehrere, mit \n getrennt)"
#
# Ablauf: VERSION setzen → build.sh → ZIP → mit Sparkle-Schlüssel signieren → appcast.xml
# erzeugen → ZIP + DMG hochladen → Commit „Release x.y.z“ + Tag vX.Y.Z → beides pushen.
# Installierte Apps finden das Update dann bei ihrer nächsten Prüfung (täglich bzw.
# „Nach Updates suchen …“).
set -euo pipefail
cd "$(dirname "$0")"

die() { echo "Fehler: $*" >&2; exit 1; }

NEW="${1:-}"
NOTES="${2:-}"
[[ "$NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Aufruf: ./release.sh <x.y.z> [\"Release-Notes\"]"

source app.env
[ -f release.env ] || die "release.env fehlt (Vorlage: release.env.example)"
source release.env
for v in GITLAB_URL GITLAB_PROJECT_ID UPDATE_TOKEN_USER UPDATE_TOKEN GITLAB_UPLOAD_TOKEN; do
	[ -n "${!v:-}" ] || die "$v ist in release.env nicht gesetzt"
done
if [ "${SIGN_IDENTITY:--}" = "-" ]; then
	echo "WARNUNG: ad-hoc-signiert – jedes Update setzt bei allen die Berechtigungen zurück."
	echo "         Abhilfe: scripts/create-signing-cert.sh + SIGN_IDENTITY in release.env"
	read -r -p "Trotzdem fortfahren? [j/N] " ok; [ "$ok" = "j" ] || exit 1
fi

git diff --quiet && git diff --cached --quiet || die "Arbeitskopie hat uncommittete Änderungen"
BRANCH="$(git symbolic-ref --short HEAD)"
[ "$BRANCH" = "main" ] || die "Releases nur von main (aktuell: $BRANCH)"
# Vor dem Upload prüfen, dass der Push danach klappt (nicht hinter origin/main).
git fetch -q origin main
[ -z "$(git rev-list HEAD..origin/main)" ] || die "origin/main hat neuere Commits – erst git pull"
git rev-parse -q --verify "refs/tags/v$NEW" >/dev/null && die "Tag v$NEW existiert schon"
OLD="$(tr -d '[:space:]' < VERSION)"
if [ "$OLD" = "$NEW" ]; then
	echo "→ VERSION steht schon auf $NEW (Tag fehlt noch)"
else
	[ "$(printf '%s\n%s\n' "$OLD" "$NEW" | sort -V | tail -1)" = "$NEW" ] \
		|| die "Neue Version $NEW muss größer sein als $OLD"
fi

printf '%s\n' "$NEW" > VERSION
trap 'echo "Abbruch – VERSION auf $OLD zurückgesetzt" >&2; git checkout -q -- VERSION' ERR
./build.sh

ZIP="dist/$APP_NAME-$NEW.zip"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "dist/$APP_NAME.app" "$ZIP"
# DMG nur für die Erstinstallation; Updates laufen über das ZIP.
DMG="dist/$APP_NAME-$NEW.dmg"
scripts/make-dmg.sh "dist/$APP_NAME.app" "$DMG"

SPARKLE_BIN=".build/artifacts/sparkle/Sparkle/bin"
SIG="$("$SPARKLE_BIN/sign_update" --account "$SPARKLE_ACCOUNT" "$ZIP")"   # sparkle:edSignature="…" length="…"

REGISTRY="${GITLAB_URL%/}/api/v4/projects/$GITLAB_PROJECT_ID/packages/generic/$APP_NAME"
ZIP_URL="$REGISTRY/$NEW/$(basename "$ZIP")"

# Release-Notes: \n → Zeilenumbruch, HTML escapen.
NOTES_HTML="$(printf '%b' "${NOTES:-Version $NEW}" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' | sed 's/$/<br>/')"

cat > dist/appcast.xml <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>$APP_NAME</title>
    <item>
      <title>Version $NEW</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$NEW</sparkle:version>
      <sparkle:shortVersionString>$NEW</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_MACOS</sparkle:minimumSystemVersion>
      <description><![CDATA[$NOTES_HTML]]></description>
      <enclosure url="$ZIP_URL" type="application/octet-stream" $SIG />
    </item>
  </channel>
</rss>
XML
xmllint --noout dist/appcast.xml

upload() {  # <datei> <ziel-url>
	echo "→ Upload $(basename "$1") → $2"
	curl --fail-with-body --silent --show-error \
		--header "PRIVATE-TOKEN: $GITLAB_UPLOAD_TOKEN" \
		--upload-file "$1" "$2" >/dev/null
}
upload "$ZIP" "$ZIP_URL"
upload "$DMG" "$REGISTRY/$NEW/$(basename "$DMG")"
# Gleicher Dateiname in Version „feed“: GitLab liefert beim Download immer den neuesten Upload.
upload dist/appcast.xml "$REGISTRY/feed/appcast.xml"

trap - ERR
git add VERSION
git diff --cached --quiet || git commit -q -m "Release $NEW"
git tag -a "v$NEW" -m "Release $NEW"

echo "→ Push main + v$NEW"
git push -q origin main
git push -q origin "v$NEW"

echo
echo "✓ $APP_NAME $NEW veröffentlicht."
echo "  Für Neuinstallationen: $DMG weitergeben – Bestandsnutzer bekommen das Update automatisch"
