#!/usr/bin/env bash
# Build earqd and wrap it into build/earqd.app (plus copy the earq CLI to build/).
# Usage: scripts/bundle-earqd.sh [debug|release]   (default: release)
# SIGN_IDENTITY: codesign identity. Defaults to ad-hoc ("-"), which RESETS TCC
# (System Audio Recording) grants on every rebuild. Create a stable self-signed
# code-signing certificate in Keychain Access and export SIGN_IDENTITY="<name>".
set -euo pipefail

CONFIG="${1:-release}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
BUNDLE_ID="${BUNDLE_ID:-com.earq.earqd}"
cd "$(dirname "$0")/.."
VERSION="$(sed -n 's/.*current = "\(.*\)".*/\1/p' Sources/EarqCore/Version.swift)"
BUILD_NUMBER="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"

SWIFT_FLAGS=()
if [ "${EARQ_DISABLE_SANDBOX:-1}" = "1" ]; then
  SWIFT_FLAGS+=(--disable-sandbox)
fi

swift build "${SWIFT_FLAGS[@]}" -c "$CONFIG" --product earqd
swift build "${SWIFT_FLAGS[@]}" -c "$CONFIG" --product earq
BIN_DIR="$(swift build "${SWIFT_FLAGS[@]}" -c "$CONFIG" --show-bin-path)"

APP="build/earqd.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/earqd" "$APP/Contents/MacOS/earqd"
cp "$BIN_DIR/earq" "$APP/Contents/MacOS/earq"
cp "$BIN_DIR/earq" build/earq
if [ -f "assets/AppIcon.icns" ]; then
  cp "assets/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>earqd</string>
  <key>CFBundleExecutable</key><string>earqd</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>14.4</string>
  <key>LSUIElement</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>earq applies EQ to the audio of the app you choose.</string>
</dict>
</plist>
PLIST

if [ "$SIGN_IDENTITY" = "-" ]; then
  echo "note: signing ad-hoc; TCC grants reset on rebuild. Set SIGN_IDENTITY to a stable self-signed identity." >&2
fi
codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/MacOS/earq"
codesign --force --sign "$SIGN_IDENTITY" build/earq
codesign --force --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=1 "$APP"
echo "built $APP"
