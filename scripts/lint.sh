#!/usr/bin/env bash
# Lint: formatting, compiler warnings as errors, and the clang static analyzer.
# Usage: scripts/lint.sh          # check everything, non-zero exit on any finding
#        scripts/lint.sh --fix    # rewrite formatting in place (warnings/analyzer need manual fixes)
#        scripts/lint.sh --format # formatting checks only (fast)
set -euo pipefail
cd "$(dirname "$0")/.."

SWIFT_PATHS=(Sources Tests Package.swift scripts/generate-icon.swift)
C_FILES=(Sources/earq_dsp/*.c Sources/earq_dsp/*.h Sources/earq_dsp/include/*.h)
CLANG_FORMAT="${CLANG_FORMAT:-$(command -v clang-format || xcrun --find clang-format 2>/dev/null || true)}"
SANDBOX=()
[ "${EARQ_DISABLE_SANDBOX:-1}" = "1" ] && SANDBOX=(--disable-sandbox)

if [ "${1:-}" = "--fix" ]; then
  ./scripts/embed-skill.sh >/dev/null
  swift format format -i -r --parallel "${SWIFT_PATHS[@]}"
  [ -n "$CLANG_FORMAT" ] && "$CLANG_FORMAT" -i "${C_FILES[@]}"
  echo "formatted"
  exit 0
fi

echo "== format"
swift format lint --strict -r --parallel "${SWIFT_PATHS[@]}"
if [ -n "$CLANG_FORMAT" ]; then
  "$CLANG_FORMAT" --dry-run -Werror "${C_FILES[@]}"
else
  echo "warning: clang-format not found; C formatting not checked" >&2
fi
[ "${1:-}" = "--format" ] && { echo "format clean"; exit 0; }

echo "== embedded skill is current"
tmp="$(mktemp)"; cp Sources/EarqCore/SkillText.swift "$tmp"
./scripts/embed-skill.sh >/dev/null
if ! diff -q "$tmp" Sources/EarqCore/SkillText.swift >/dev/null; then
  cp "$tmp" Sources/EarqCore/SkillText.swift; rm -f "$tmp"
  echo "Sources/EarqCore/SkillText.swift is stale: run scripts/embed-skill.sh" >&2; exit 1
fi
rm -f "$tmp"

echo "== compiler warnings (Swift -warnings-as-errors, C -Wall -Wextra -Wpedantic -Wshadow -Wconversion -Werror)"
# Separate scratch path so strict flags never invalidate the normal build cache.
swift build "${SANDBOX[@]}" --build-tests --scratch-path .build/lint \
  -Xswiftc -warnings-as-errors \
  -Xcc -Wall -Xcc -Wextra -Xcc -Wpedantic -Xcc -Wno-nullability-extension -Xcc -Wno-newline-eof \
  -Xcc -Wshadow -Xcc -Wconversion -Xcc -Wno-sign-conversion -Xcc -Werror

echo "== clang static analyzer (earq_dsp)"
SDK="$(xcrun --show-sdk-path)"
out="$(for f in Sources/earq_dsp/*.c; do
  xcrun clang --analyze -Xanalyzer -analyzer-output=text -std=c11 -isysroot "$SDK" \
    -ISources/earq_dsp/include -ISources/earq_dsp -o /dev/null "$f" 2>&1
done)"
if printf '%s' "$out" | grep -qE "warning:|error:"; then printf '%s\n' "$out"; exit 1; fi

echo "lint clean"
