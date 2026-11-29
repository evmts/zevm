#!/usr/bin/env bash
# Installs the pinned jj release when `jj` is not on PATH. CI and container
# builds run this before tools/checkout-native.sh, which uses jj for every
# repository operation. The archive is checked against a pinned SHA-256.
#
#   bash tools/install-jj.sh [install-dir]    default: $HOME/.local/bin
set -euo pipefail

version=0.39.0
install_dir=${1:-$HOME/.local/bin}

if command -v jj >/dev/null 2>&1; then
  echo "install-jj: found $(jj --version)"
  exit 0
fi

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    target=x86_64-unknown-linux-musl
    sha256=8da8d96e9c8696c21ad47847a63d533e249acb0449d9af0f0562b5ea7b024f04
    ;;
  Linux-aarch64 | Linux-arm64)
    target=aarch64-unknown-linux-musl
    sha256=15bbb0199adf57929d1e3cd90ae0b47356858cbe374814769815a1fb87d5ad1d
    ;;
  Darwin-arm64)
    target=aarch64-apple-darwin
    sha256=525ee96fd1eda1be925b3827a964c58a9f14bc2bae411bd7d8422fe1af40ea19
    ;;
  Darwin-x86_64)
    target=x86_64-apple-darwin
    sha256=cdf0eb6f457165bfe5edc3afc16a5d10b3ea89cd682ebe333dabdec626373104
    ;;
  *)
    echo "install-jj: no pinned jj build for $(uname -s)-$(uname -m); install jj $version yourself" >&2
    exit 1
    ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
archive="jj-v$version-$target.tar.gz"
curl --retry 3 -fsSL "https://github.com/jj-vcs/jj/releases/download/v$version/$archive" -o "$work/$archive"
if command -v sha256sum >/dev/null 2>&1; then
  actual=$(sha256sum "$work/$archive" | cut -d' ' -f1)
else
  actual=$(shasum -a 256 "$work/$archive" | cut -d' ' -f1)
fi
if [ "$actual" != "$sha256" ]; then
  echo "install-jj: checksum mismatch for $archive (expected $sha256, got $actual)" >&2
  exit 1
fi
tar -xzf "$work/$archive" -C "$work" ./jj
mkdir -p "$install_dir"
install -m 0755 "$work/jj" "$install_dir/jj"
# Later GitHub Actions steps read PATH additions from this file.
if [ -n "${GITHUB_PATH:-}" ]; then echo "$install_dir" >>"$GITHUB_PATH"; fi
echo "install-jj: installed $("$install_dir/jj" --version) to $install_dir"
