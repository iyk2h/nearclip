#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib-signing.sh
app="${1:?Usage: build-keychain-helper.sh APP}"
identity="$(resolve_signing_identity)"
if [[ "$identity" == "-" ]]; then
  echo "Ad-hoc helper: synthetic diagnostics only; real pairing requires certificate signing." >&2
fi
# Cache this small binary independently of app builds. Its partition ID must not
# change when only UI/transport code, app version, or build tools are updated.
timestamp="--timestamp=none"
timestamp_tag="nots"
if is_notarized_identity "$identity"; then
  timestamp="--timestamp"
  timestamp_tag="ts"
fi
source_hash="$(cat Helpers/NearClipKeyStore.m scripts/build-keychain-helper.sh | shasum -a 256 | cut -d ' ' -f 1)"
identity_hash="$(printf '%s' "$identity" | shasum -a 256 | cut -d ' ' -f 1)"
cache="${NEARCLIP_HELPER_CACHE:-build/keystore-cache}/$source_hash-$identity_hash-$timestamp_tag"
mkdir -p "$cache" "$app/Contents/Helpers"
helper="$cache/NearClipKeyStore"
if [[ ! -f "$helper" || ! -f "$cache/SHA256SUMS" ]]; then
  for arch in arm64 x86_64; do
    xcrun clang -arch "$arch" -mmacosx-version-min=13.0 -O2 -fobjc-arc -Wall -Wextra -Werror \
      -framework Foundation -framework Security -framework LocalAuthentication \
      Helpers/NearClipKeyStore.m -o "$cache/helper-$arch"
  done
  xcrun lipo -create "$cache/helper-arm64" "$cache/helper-x86_64" -output "$helper"
  rm -f "$cache/helper-arm64" "$cache/helper-x86_64"
  codesign --force --options runtime "$timestamp" --sign "$identity" --identifier dev.nearclip.keystore "$helper"
  shasum -a 256 "$helper" > "$cache/SHA256SUMS"
fi
shasum -a 256 -c "$cache/SHA256SUMS"
codesign --verify --strict "$helper"
cp "$helper" "$app/Contents/Helpers/NearClipKeyStore"
