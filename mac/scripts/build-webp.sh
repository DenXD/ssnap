#!/usr/bin/env bash
# Builds libwebp as static libraries into Vendor/webp (lossless screenshots; macOS can read WebP but not write it).
# Needs cmake (brew install cmake). Runs once; build-app.sh calls it when the library is missing.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="1.6.0"
SHA256="e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564"
OUT="$(pwd)/Vendor/webp"
[[ -f "$OUT/lib/libwebpmux.a" ]] && exit 0

command -v cmake >/dev/null || { echo "cmake is required: brew install cmake" >&2; exit 1; }
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

curl -sSfL -o "$TMP/src.tar.gz" "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-$VERSION.tar.gz"
echo "$SHA256  $TMP/src.tar.gz" | shasum -a 256 -c - >/dev/null
tar xzf "$TMP/src.tar.gz" -C "$TMP"

cmake -S "$TMP/libwebp-$VERSION" -B "$TMP/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DCMAKE_INSTALL_PREFIX="$OUT" \
    -DWEBP_BUILD_ANIM_UTILS=OFF -DWEBP_BUILD_CWEBP=OFF -DWEBP_BUILD_DWEBP=OFF -DWEBP_BUILD_GIF2WEBP=OFF \
    -DWEBP_BUILD_IMG2WEBP=OFF -DWEBP_BUILD_VWEBP=OFF -DWEBP_BUILD_WEBPINFO=OFF -DWEBP_BUILD_WEBPMUX=OFF \
    -DWEBP_BUILD_EXTRAS=OFF >/dev/null
cmake --build "$TMP/build" -j "$(sysctl -n hw.ncpu)" >/dev/null
cmake --install "$TMP/build" >/dev/null
rm -rf "$OUT/lib/pkgconfig" "$OUT/share"
echo "Built libwebp $VERSION into $OUT"
