#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source "$(dirname "$0")/sparkle.env"
version="$SPARKLE_VERSION"
sha="$SPARKLE_SHA256"
archive="build/vendor/Sparkle-$version.tar.xz"
root="build/vendor/sparkle-$version"
mkdir -p build/vendor
if [[ ! -f "$archive" ]]; then
  curl --retry 4 --retry-delay 2 --retry-all-errors --connect-timeout 15 --fail --location --proto '=https' --tlsv1.2 "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz" -o "$archive.part"
  mv "$archive.part" "$archive"
fi
printf '%s  %s\n' "$sha" "$archive" | shasum -a 256 -c - >&2
# Always extract verified bytes into a clean directory, never overwriting a mutable cache.
staging="$(mktemp -d "build/vendor/sparkle-extract.XXXXXX")"
cleanup() { rm -rf "$staging"; }
trap cleanup EXIT
tar -xJf "$archive" -C "$staging"
rm -rf "$root"
mv "$staging" "$root"
printf '%s\n' "$root"
