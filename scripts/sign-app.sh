#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/lib-signing.sh"
app="${1:?Usage: sign-app.sh APP}"
identity="$(resolve_signing_identity)"
if [[ -n "$identity" && "$identity" != "-" ]]; then
  # Never fall back to ad-hoc if an expected identity is missing or locked.
  if is_notarized_identity "$identity"; then
    codesign --force --options runtime --timestamp --sign "$identity" --identifier dev.nearclip.mac "$app"
  else
    codesign --force --options runtime --timestamp=none --sign "$identity" --identifier dev.nearclip.mac "$app"
  fi
else
  echo "Development-only ad-hoc signature: macOS permissions can expire after a rebuild." >&2
  codesign --force --sign - --identifier dev.nearclip.mac "$app"
fi
codesign --verify --deep --strict "$app"
