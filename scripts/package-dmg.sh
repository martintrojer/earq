#!/usr/bin/env bash
# Package build/earqd.app, build/earq, and skills/earq-setup/SKILL.md into a macOS .dmg.
# Usage: scripts/package-dmg.sh [version]   (default: 0.1.0)
set -euo pipefail

VERSION="${1:-0.1.0}"
ARCH="$(uname -m)"
cd "$(dirname "$0")/.."

if [ ! -d "build/earqd.app" ] || [ ! -f "build/earq" ]; then
  ./scripts/bundle-earqd.sh release
fi

STAGE="build/dmg-stage"
DMG="build/earq-${VERSION}-macos-${ARCH}.dmg"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE/skill"

cp -R build/earqd.app "$STAGE/earqd.app"
ln -s /Applications "$STAGE/Applications"
cp build/earq "$STAGE/earq"
cp skills/earq-setup/SKILL.md "$STAGE/skill/SKILL.md"
cp scripts/install-from-dmg.sh "$STAGE/install.sh"
chmod +x "$STAGE/install.sh"

hdiutil create \
  -volname "earq ${VERSION}" \
  -srcfolder "$STAGE" \
  -ov \
  -format UDZO \
  "$DMG"

rm -rf "$STAGE"
shasum -a 256 "$DMG" > "${DMG}.sha256"
echo "packaged $DMG"
