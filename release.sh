#!/bin/bash
# Neues Release bauen und als GitHub Release veröffentlichen.
#
#   ./release.sh 0.2.0 "Was ist neu (eine Zeile oder mehrere, mit \n getrennt)"
#
# Ablauf: VERSION setzen → build.sh (mit Updates) → ZIP + DMG → ZIP mit Sparkle-Schlüssel
# signieren → appcast.xml → Commit „Release x.y.z“ + Tag vX.Y.Z pushen → GitHub Release mit
# ZIP, DMG und appcast.xml (erst als Entwurf, nach dem Upload veröffentlicht).
# Installierte Apps lesen https://github.com/<GITHUB_REPO>/releases/latest/download/appcast.xml
# und finden das Update bei ihrer nächsten Prüfung (täglich bzw. „Nach Updates suchen …“).
# Voraussetzung: GitHub CLI angemeldet (gh auth login).
set -euo pipefail
cd "$(dirname "$0")"

die() { echo "Fehler: $*" >&2; exit 1; }

NEW="${1:-}"
NOTES="${2:-}"
[[ "$NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Aufruf: ./release.sh <x.y.z> [\"Release-Notes\"]"

source app.env
[ -f release.env ] && source release.env
[ -n "${GITHUB_REPO:-}" ] || die "GITHUB_REPO fehlt in app.env"
command -v gh >/dev/null || die "GitHub CLI fehlt (brew install gh)"
gh auth status >/dev/null 2>&1 || die "GitHub CLI nicht angemeldet (gh auth login)"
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
gh release view "v$NEW" --repo "$GITHUB_REPO" >/dev/null 2>&1 && die "GitHub Release v$NEW existiert schon"
if [ "$(gh repo view "$GITHUB_REPO" --json visibility -q .visibility)" != "PUBLIC" ]; then
	echo "WARNUNG: $GITHUB_REPO ist nicht öffentlich – installierte Apps finden das Update erst,"
	echo "         wenn das Repo öffentlich ist (der Feed braucht sonst eine Anmeldung)."
	read -r -p "Trotzdem fortfahren? [j/N] " ok; [ "$ok" = "j" ] || exit 1
fi
OLD="$(tr -d '[:space:]' < VERSION)"
if [ "$OLD" = "$NEW" ]; then
	echo "→ VERSION steht schon auf $NEW (Tag fehlt noch)"
else
	[ "$(printf '%s\n%s\n' "$OLD" "$NEW" | sort -V | tail -1)" = "$NEW" ] \
		|| die "Neue Version $NEW muss größer sein als $OLD"
fi

printf '%s\n' "$NEW" > VERSION
trap 'echo "Abbruch – VERSION auf $OLD zurückgesetzt" >&2; git checkout -q -- VERSION' ERR
ENABLE_UPDATES=1 ./build.sh

ZIP="dist/$APP_NAME-$NEW.zip"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "dist/$APP_NAME.app" "$ZIP"
# DMG nur für die Erstinstallation; Updates laufen über das ZIP.
DMG="dist/$APP_NAME-$NEW.dmg"
scripts/make-dmg.sh "dist/$APP_NAME.app" "$DMG"

SPARKLE_BIN=".build/artifacts/sparkle/Sparkle/bin"
SIG="$("$SPARKLE_BIN/sign_update" --account "$SPARKLE_ACCOUNT" "$ZIP")"   # sparkle:edSignature="…" length="…"

ZIP_URL="https://github.com/$GITHUB_REPO/releases/download/v$NEW/$(basename "$ZIP")"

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

trap - ERR
git add VERSION
git diff --cached --quiet || git commit -q -m "Release $NEW"
git tag -a "v$NEW" -m "Release $NEW"

echo "→ Push main + v$NEW"
git push -q origin main
git push -q origin "v$NEW"

# Erst als Entwurf mit allen Dateien anlegen, dann veröffentlichen: So zeigt
# …/releases/latest/download/appcast.xml nie auf ein Release, dem das ZIP noch fehlt.
publish() {
	gh release create "v$NEW" "$ZIP" "$DMG" dist/appcast.xml --repo "$GITHUB_REPO" \
		--verify-tag --draft --title "$APP_NAME $NEW" --notes "$(printf '%b' "${NOTES:-Version $NEW}")" \
		&& gh release edit "v$NEW" --repo "$GITHUB_REPO" --draft=false --latest >/dev/null
}
echo "→ GitHub Release v$NEW"
publish || die "GitHub Release fehlgeschlagen. Tag v$NEW ist gepusht; Entwurf ggf. löschen
  (gh release delete v$NEW --repo $GITHUB_REPO) und nur diesen Schritt wiederholen:
  gh release create v$NEW $ZIP $DMG dist/appcast.xml --repo $GITHUB_REPO --verify-tag --title \"$APP_NAME $NEW\""

echo
echo "✓ $APP_NAME $NEW veröffentlicht: https://github.com/$GITHUB_REPO/releases/tag/v$NEW"
echo "  Neuinstallation: DMG von der Releases-Seite – Bestandsnutzer bekommen das Update automatisch"
