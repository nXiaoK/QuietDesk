#!/usr/bin/env bash
set -euo pipefail

APP="${1:-dist/QuietDesk.app}"
verify_args=(--verify --deep --strict --verbose=2)
EXPECTED_SHA1="${QUIETDESK_SIGNING_LEAF_SHA1:-}"
if [[ -n "$EXPECTED_SHA1" ]]; then
    NORMALIZED_SHA1="$(printf '%s' "$EXPECTED_SHA1" | tr -d ': ' | tr '[:upper:]' '[:lower:]')"
    if [[ ! "$NORMALIZED_SHA1" =~ ^[0-9a-f]{40}$ ]]; then
        echo "ERROR: Invalid certificate fingerprint." >&2
        exit 1
    fi
    verify_args+=(-R="certificate leaf = H\"$NORMALIZED_SHA1\"")
fi
codesign "${verify_args[@]}" "$APP"
codesign -d -r- "$APP"
echo "  [OK] Certificate pin check completed."
