#!/usr/bin/env bash
# Builds build/SSnap.app. Usage: scripts/build-app.sh [release|debug]
# Signs with SSNAP_SIGN_IDENTITY, else "SSnap Dev" (scripts/create-dev-cert.sh), else ad-hoc.
# Ad-hoc signatures change on every build, which makes macOS forget the Screen Recording permission.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
./scripts/build-svt-av1.sh
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

APP="build/SSnap.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/SSnap" "$APP/Contents/MacOS/SSnap"
cp Resources/Info.plist "$APP/Contents/Info.plist"

IDENTITY="${SSNAP_SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]] && security find-certificate -c "SSnap Dev" >/dev/null 2>&1; then
    IDENTITY="SSnap Dev"
fi
codesign --force --sign "${IDENTITY:--}" --identifier dev.ssnap.mac "$APP"
echo "Built $(pwd)/$APP"
