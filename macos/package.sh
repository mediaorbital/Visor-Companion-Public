#!/bin/sh
# Builds the app (macos/build.sh --tests) and the release files the website downloads:
#   macos/build/release/Visor-Companion-macOS.dmg
#   macos/build/release/SHA256SUMS.txt
# The file names stay the same in every release (like visor-companion.exe on Windows), so the
# newest one is always found under the newest "mac-v<version>" release.
set -eu
MAC=$(cd "$(dirname "$0")" && pwd -P)
REPO=$(cd "$MAC/.." && pwd -P)
cd "$MAC"
"$MAC/build.sh" --tests
VERSION=$(defaults read "$MAC/build/Visor Companion.app/Contents/Info" CFBundleShortVersionString)

OUT="$MAC/build/release"
STAGE="$MAC/build/stage"
rm -rf "${OUT:?}" "${STAGE:?}"
mkdir -p "$OUT" "$STAGE"
ditto "$MAC/build/Visor Companion.app" "$STAGE/Visor Companion.app"
ln -s /Applications "$STAGE/Applications"
sed "s/{VERSION}/$VERSION/g" resources/readme.txt > "$STAGE/READ-ME · LEIA-ME.txt"
cp resources/AppIcon.icns "$STAGE/.VolumeIcon.icns"
DMG="$OUT/Visor-Companion-macOS.dmg"
hdiutil create -quiet -volname "Visor Companion $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
rm -rf "${STAGE:?}"

# Check what a user receives: mount the image and scan every file in it.
MOUNT=$(mktemp -d)
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$MOUNT" "$DMG"
LEAKS="$HOME|$REPO|/opt/homebrew|/usr/local/Cellar|/Users/|\.rustup|$(id -un)"
FULLNAME=$(id -F 2>/dev/null || true)
[ -n "$FULLNAME" ] && LEAKS="$LEAKS|$FULLNAME"
LEAKED=$(find "$MOUNT" -type f -exec sh -c 'strings -a "$1" | grep -qiE "$2" && echo "$1"' _ {} "$LEAKS" \; || true)
hdiutil detach -quiet "$MOUNT"
rmdir "$MOUNT"
[ -z "$LEAKED" ] || { echo "build-machine data leaked into: $LEAKED" >&2; rm -f "$DMG"; exit 1; }

(cd "$OUT" && shasum -a 256 Visor-Companion-macOS.dmg > SHA256SUMS.txt)
echo "Visor Companion $VERSION for Mac:"
cat "$OUT/SHA256SUMS.txt"
