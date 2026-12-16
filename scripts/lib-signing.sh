#!/bin/bash
resolve_signing_identity() {
  local identity="${SIGNING_IDENTITY:-}"
  local profile="${NEARCLIP_SIGNING_IDENTITY_FILE:-$HOME/Library/Application Support/NearClip Signing/identity.txt}"
  if [[ -z "$identity" && -f "$profile" ]]; then
    identity="$(cat "$profile")"
  fi
  if [[ -n "$identity" && "$identity" != "-" ]]; then
    printf '%s\n' "$identity"
    return 0
  fi
  if [[ "${NEARCLIP_REQUIRE_STABLE_SIGNING:-0}" == 1 ]]; then
    echo "No stable signing identity. Run scripts/setup-local-signing.py or set SIGNING_IDENTITY." >&2
    return 1
  fi
  printf '%s\n' "-"
}

is_notarized_identity() {
  local identity="$1"
  [[ -n "${NOTARY_PROFILE:-}" || "$identity" == "Developer ID Application:"* ]]
}
