#!/usr/bin/env bash
# Finish installing earq after mounting the DMG.
# Usage: bash /Volumes/earq*/install.sh
set -euo pipefail

DMG_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="/Applications/earqd.app"

if [ -d "$DMG_DIR/earqd.app" ]; then
  if pgrep -x earqd >/dev/null 2>&1; then
    echo "Stopping running earqd..."
    pkill -TERM -x earqd 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      pgrep -x earqd >/dev/null 2>&1 || break
      sleep 0.2
    done
  fi
  echo "Installing earqd.app to /Applications..."
  rm -rf "$APP"
  cp -R "$DMG_DIR/earqd.app" "$APP"
elif [ ! -d "$APP" ]; then
  echo "error: earqd.app not found in /Applications. Drag earqd.app to Applications first." >&2
  exit 1
fi

echo "Clearing macOS quarantine flag on $APP..."
xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true

echo "Linking earq CLI to /usr/local/bin/earq..."
if [ -w /usr/local/bin ] || ( [ ! -e /usr/local/bin ] && [ -w /usr/local ] ); then
  mkdir -p /usr/local/bin
  ln -sf "$APP/Contents/MacOS/earq" /usr/local/bin/earq
else
  sudo mkdir -p /usr/local/bin
  sudo ln -sf "$APP/Contents/MacOS/earq" /usr/local/bin/earq
fi

echo "Installing the earq-setup agent skill..."
# A small stub that defers to `earq skill`, so app updates update the instructions too.
"$APP/Contents/MacOS/earq" skill install >/dev/null || echo "warning: skill install failed; run 'earq skill install' to see why" >&2

PROFILES="$HOME/Library/Application Support/earq/profiles"
mkdir -p "$PROFILES"
if command -v git >/dev/null 2>&1 && [ ! -d "$PROFILES/.git" ]; then
  git -C "$PROFILES" init -q || true
fi

echo "Launching earqd.app..."
open "$APP"

cat <<'DONE'

Done! Next steps:
  1. Click the ear icon in your macOS menubar -> Output -> pick your USB DAC.
  2. Open your coding agent (Claude Code, Codex, Cursor, pi, etc.) and say:
       "Set up my headphones with earq"
DONE
