#!/usr/bin/env bash
# Format checks for Swift (swift format, .swift-format) and C (clang-format, .clang-format).
# Usage: scripts/lint.sh          # check only, non-zero exit on any difference
#        scripts/lint.sh --fix    # rewrite files in place
set -euo pipefail
cd "$(dirname "$0")/.."

SWIFT_PATHS=(Sources Tests Package.swift scripts/generate-icon.swift)
C_FILES=(Sources/earq_dsp/*.c Sources/earq_dsp/*.h Sources/earq_dsp/include/*.h)
CLANG_FORMAT="${CLANG_FORMAT:-$(command -v clang-format || xcrun --find clang-format 2>/dev/null || true)}"

if [ "${1:-}" = "--fix" ]; then
  swift format format -i -r --parallel "${SWIFT_PATHS[@]}"
  [ -n "$CLANG_FORMAT" ] && "$CLANG_FORMAT" -i "${C_FILES[@]}"
  echo "formatted"
  exit 0
fi

swift format lint --strict -r --parallel "${SWIFT_PATHS[@]}"
if [ -n "$CLANG_FORMAT" ]; then
  "$CLANG_FORMAT" --dry-run -Werror "${C_FILES[@]}"
else
  echo "warning: clang-format not found; C files not checked" >&2
fi
echo "lint clean"
