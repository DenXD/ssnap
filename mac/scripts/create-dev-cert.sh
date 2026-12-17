#!/usr/bin/env bash
# Creates a self-signed "SSnap Dev" code-signing identity in the login keychain.
# Signing every build with the same identity keeps the Screen Recording permission
# across rebuilds. Remove with: security delete-identity -c "SSnap Dev"
set -euo pipefail

NAME="SSnap Dev"
if security find-certificate -c "$NAME" >/dev/null 2>&1; then
    echo "\"$NAME\" already exists"
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -subj "/CN=$NAME" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=critical,codeSigning" 2>/dev/null

# -legacy: macOS `security` can't read OpenSSL 3's default PKCS#12 encryption.
LEGACY=""
openssl pkcs12 -help 2>&1 | grep -q -- "-legacy" && LEGACY="-legacy"
openssl pkcs12 -export $LEGACY -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
    -out "$TMP/identity.p12" -passout pass:ssnap -name "$NAME"

security import "$TMP/identity.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
    -P ssnap -T /usr/bin/codesign
echo "Created \"$NAME\""
