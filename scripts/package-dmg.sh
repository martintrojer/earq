#!/usr/bin/env bash
# Package build/earqd.app (with the bundled earq CLI and built-in skill), earq, and install.sh into a .dmg.
# Usage: scripts/package-dmg.sh [version]   (default: version from Sources/EarqCore/Version.swift)
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="${1:-$(sed -n 's/.*current = "\(.*\)".*/\1/p' Sources/EarqCore/Version.swift)}"
ARCH="$(uname -m)"

if [ ! -d "build/earqd.app" ] || [ ! -f "build/earq" ]; then
  ./scripts/bundle-earqd.sh release
fi

STAGE="build/dmg-stage"
DMG="build/earq-${VERSION}-macos-${ARCH}.dmg"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"

cp -R build/earqd.app "$STAGE/earqd.app"
ln -s /Applications "$STAGE/Applications"
cp build/earq "$STAGE/earq"
cp scripts/install-from-dmg.sh "$STAGE/install.sh"
chmod +x "$STAGE/install.sh"

hdiutil create \
  -volname "earq ${VERSION}" \
  -srcfolder "$STAGE" \
  -ov \
  -format UDZO \
  "$DMG"

rm -rf "$STAGE"
(cd "$(dirname "$DMG")" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "packaged $DMG"
