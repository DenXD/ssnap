#!/usr/bin/env bash
# The "onoff.top" code-signing identity, one for all my apps and every Mac that builds them. SSnap updates
# install, and macOS keeps the Screen Recording permission, only while all builds are signed with this identity.
#
#   scripts/signing-cert.sh create            Once, on the first Mac. Also writes a password-protected copy to
#                                             ~/Documents/onoff.top signing.p12; its password goes in the login keychain.
#   scripts/signing-cert.sh password          Copies that password to the clipboard.
#   scripts/signing-cert.sh import FILE.p12   On every other Mac. Asks for the password.
#
# Never commit the .p12: whoever has it and its password can sign updates that the apps accept.
set -euo pipefail

NAME="onoff.top"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
BACKUP="$HOME/Documents/$NAME signing.p12"
PASSWORD_ITEM="$NAME signing.p12 password"

refuse_duplicate() {
    if security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
        echo "\"$NAME\" is already in the login keychain"
        exit 0
    fi
}

case "${1:-}" in
create)
    refuse_duplicate
    [[ ! -e "$BACKUP" ]] || { echo "$BACKUP already exists. Import it instead of creating a new identity." >&2; exit 1; }
    TMP="$(mktemp -d)"
    trap 'rm -rf "${TMP:?}"' EXIT
    umask 077
    openssl req -x509 -newkey rsa:2048 -nodes -days 7300 \
        -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -subj "/CN=$NAME" \
        -addext "keyUsage=critical,digitalSignature" \
        -addext "extendedKeyUsage=critical,codeSigning" 2>/dev/null

    openssl rand -hex 12 | tr -d '\n' > "$TMP/password"
    # -legacy: macOS `security` can't read OpenSSL 3's default PKCS#12 encryption.
    LEGACY=""
    if openssl pkcs12 -help 2>&1 | grep -q -- "-legacy"; then LEGACY="-legacy"; fi
    openssl pkcs12 -export $LEGACY -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
        -out "$TMP/identity.p12" -passout "file:$TMP/password" -name "$NAME"

    security add-generic-password -U -a "$USER" -s "$PASSWORD_ITEM" -w "$(cat "$TMP/password")" "$KEYCHAIN"
    mkdir -p "$(dirname "$BACKUP")"
    cp "$TMP/identity.p12" "$BACKUP"
    security import "$TMP/identity.p12" -k "$KEYCHAIN" -P "$(cat "$TMP/password")" -T /usr/bin/codesign
    echo "Created \"$NAME\". Copy for your other Macs: $BACKUP"
    ;;
password)
    security find-generic-password -s "$PASSWORD_ITEM" -w "$KEYCHAIN" | tr -d '\n' | pbcopy
    echo "Password copied to the clipboard"
    ;;
import)
    FILE="${2:?Usage: signing-cert.sh import FILE.p12}"
    refuse_duplicate
    read -rsp "Password for $(basename "$FILE"): " PASSWORD
    echo
    security import "$FILE" -k "$KEYCHAIN" -P "$PASSWORD" -T /usr/bin/codesign
    echo "Imported \"$NAME\""
    ;;
*)
    sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
