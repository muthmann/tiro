#!/bin/bash
# Einmalig auf dem Build-Mac: selbstsigniertes Code-Signing-Zertifikat anlegen.
#
# Warum: Ad-hoc-signierte Builds bekommen bei jedem Update eine neue Identität – macOS
# verwirft dann die erteilten Berechtigungen (Mikrofon, Audioaufnahme, Kalender). Mit einem
# festen Zertifikat bleiben sie über Updates hinweg erhalten. Ersetzt KEINE Notarisierung:
# Kollegen müssen die App beim allerersten Start trotzdem einmal freigeben.
#
# Danach in release.env: SIGN_IDENTITY="<Name>"
# Zertifikat + Schlüssel sichern (Schlüsselbundverwaltung → exportieren als .p12). Geht es
# verloren, fragt die App bei allen nach dem nächsten Update einmal neu nach Berechtigungen.
set -euo pipefail

NAME="${1:-Tiro Code Signing}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
	echo "Zertifikat „$NAME“ existiert schon:"
	security find-identity -p codesigning | grep "$NAME" || true
	exit 0
fi

cat > "$TMP/cert.cnf" <<EOF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF

openssl req -x509 -newkey rsa:3072 -nodes -days 3650 \
	-keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/cert.cnf" 2>/dev/null
PASS="$(openssl rand -hex 16)"
openssl pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
	-out "$TMP/id.p12" -passout "pass:$PASS" 2>/dev/null \
	|| openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
	-out "$TMP/id.p12" -passout "pass:$PASS"

echo "→ Importiere in den Login-Schlüsselbund (codesign darf den Schlüssel nutzen)"
security import "$TMP/id.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign >/dev/null

echo "→ Vertrauen für Codesignierung setzen (macOS fragt nach deinem Passwort)"
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP/cert.pem"

security find-identity -v -p codesigning | grep "$NAME"
echo "Fertig. In release.env eintragen: SIGN_IDENTITY=\"$NAME\""
