#!/usr/bin/env bash
# Generic Homebrew Cask renderer for macOS arm64 .dmg apps driven by
# packaging/package.env.
#
#   packaging/homebrew/render-cask.sh <tag> <sha256-file> [out-file]
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=../package.env
source "$script_dir/../package.env"

tag=${1:?usage: render-cask.sh <tag> <sha256-file> [out-file]}
sha_file=${2:?usage: render-cask.sh <tag> <sha256-file> [out-file]}
out=${3:-}
version=${tag#v}

sha=$(awk '{ print $1; exit }' "$sha_file")
if [ -z "$sha" ]; then
  echo "render-cask.sh: missing checksum in $sha_file" >&2
  exit 1
fi

render() {
  cat <<EOF
cask "${PKG_NAME}" do
  arch arm: "arm64"

  version "${version}"
  sha256 "${sha}"

  url "https://github.com/${PKG_REPO}/releases/download/v#{version}/${PKG_DMG_PATTERN}"
  name "${PKG_NAME}"
  desc "${PKG_SUMMARY}"
  homepage "https://github.com/${PKG_REPO}"

EOF
  if [ -n "${PKG_MACOS_MIN:-}" ]; then
    printf '  depends_on macos: ">= :%s"\n' "$PKG_MACOS_MIN"
  fi
  cat <<EOF
  depends_on arch: :arm64

  app "${PKG_CASK_APP}"
EOF
  if [ -n "${PKG_CASK_BINARY:-}" ]; then
    printf '  binary "%s"\n' "$PKG_CASK_BINARY"
  fi
  if [ "${PKG_CASK_UNQUARANTINE:-0}" = "1" ]; then
    cat <<EOF

  postflight do
    system_command "/usr/bin/xattr",
                   args: ["-dr", "com.apple.quarantine", "#{appdir}/${PKG_CASK_APP}"],
                   sudo: false
  end
EOF
  fi
  if [ -f "$script_dir/caveats.txt" ]; then
    printf '\n  caveats <<~EOS\n'
    sed 's/^/    /; s/^    $//' "$script_dir/caveats.txt"
    printf '  EOS\n'
  fi
  printf 'end\n'
}

if [ -n "$out" ]; then
  mkdir -p "$(dirname "$out")"
  render >"$out"
else
  render
fi
