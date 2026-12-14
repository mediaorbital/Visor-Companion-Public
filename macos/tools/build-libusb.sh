#!/bin/sh
# Builds the static libusb-1.0 the Mac app links, from the official release source, for
# macOS 12 and later. The download is checked against a pinned SHA-256 (the same value
# Homebrew's libusb formula records for this file) before anything is unpacked.
#   macos/tools/build-libusb.sh <prefix>     installs include/ and lib/libusb-1.0.a in <prefix>
set -eu
VERSION=1.0.30
URL="https://github.com/libusb/libusb/releases/download/v$VERSION/libusb-$VERSION.tar.bz2"
SHA256=fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
PREFIX=$1
[ -f "$PREFIX/lib/libusb-1.0.a" ] && [ "$(cat "$PREFIX/VERSION" 2>/dev/null)" = "$VERSION" ] && exit 0

WORK="$PREFIX.work"
rm -rf "${WORK:?}" "${PREFIX:?}"
mkdir -p "$WORK"
curl -fsSL --proto '=https' -o "$WORK/libusb.tar.bz2" "$URL"
echo "$SHA256  $WORK/libusb.tar.bz2" | shasum -a 256 -c - >/dev/null || { echo "libusb download does not match the pinned SHA-256" >&2; exit 1; }
tar -xjf "$WORK/libusb.tar.bz2" -C "$WORK"
SRC=$(cd "$WORK/libusb-$VERSION" && pwd -P)
(cd "$SRC" && ./configure --quiet --prefix="$(mkdir -p "$PREFIX" && cd "$PREFIX" && pwd -P)" \
    --enable-static --disable-shared --disable-dependency-tracking \
    CFLAGS="-O2 -arch arm64 -mmacosx-version-min=12.0 -ffile-prefix-map=$SRC=/libusb-$VERSION" \
  && make --quiet -j"$(sysctl -n hw.ncpu)" >/dev/null && make --quiet install >/dev/null)
echo "$VERSION" > "$PREFIX/VERSION"
rm -rf "${WORK:?}"
echo "libusb $VERSION built for macOS 12+ in $PREFIX"
