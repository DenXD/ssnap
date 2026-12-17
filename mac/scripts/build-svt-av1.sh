#!/usr/bin/env bash
# Builds the SVT-AV1 encoder as a static library into Vendor/svt-av1 (used for background AV1 re-encoding).
# Needs cmake (brew install cmake). Runs once; build-app.sh calls it when the library is missing.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="v4.3.0"
SHA256="95ce8fc2381ba707e65ac8b9b2e165915bfbe9cd4d2f7b0f58d64ce31bd98f6d"
OUT="$(pwd)/Vendor/svt-av1"
[[ -f "$OUT/lib/libSvtAv1Enc.a" ]] && exit 0

command -v cmake >/dev/null || { echo "cmake is required: brew install cmake" >&2; exit 1; }
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

curl -sSfL -o "$TMP/src.tar.gz" "https://gitlab.com/AOMediaCodec/SVT-AV1/-/archive/$VERSION/SVT-AV1-$VERSION.tar.gz"
echo "$SHA256  $TMP/src.tar.gz" | shasum -a 256 -c - >/dev/null
tar xzf "$TMP/src.tar.gz" -C "$TMP"

cmake -S "$TMP/SVT-AV1-$VERSION" -B "$TMP/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    -DBUILD_APPS=OFF -DBUILD_TESTING=OFF -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DCMAKE_INSTALL_PREFIX="$OUT" >/dev/null
cmake --build "$TMP/build" -j "$(sysctl -n hw.ncpu)" >/dev/null
cmake --install "$TMP/build" >/dev/null
rm -rf "$OUT/lib/pkgconfig" "$OUT/lib/cmake"
echo "Built SVT-AV1 $VERSION into $OUT"
