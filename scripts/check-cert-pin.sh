#!/usr/bin/env bash
set -euo pipefail

APP="${1:-dist/QuietDesk.app}"
verify_args=(--verify --deep --strict --verbose=2)
EXPECTED_SHA1="${QUIETDESK_SIGNING_LEAF_SHA1:-}"
REQUIRE_SELF_SIGNED="${QUIETDESK_REQUIRE_SELF_SIGNED:-0}"
if [[ "$REQUIRE_SELF_SIGNED" == 1 && -z "$EXPECTED_SHA1" ]]; then
    echo "ERROR: Missing pinned signing certificate." >&2
    exit 1
fi
if [[ -n "$EXPECTED_SHA1" ]]; then
    NORMALIZED_SHA1="$(printf '%s' "$EXPECTED_SHA1" | tr -d ': ' | tr '[:upper:]' '[:lower:]')"
    if [[ ! "$NORMALIZED_SHA1" =~ ^[0-9a-f]{40}$ ]]; then
        echo "ERROR: Invalid certificate fingerprint." >&2
        exit 1
    fi
    verify_args+=(-R="certificate leaf = H\"$NORMALIZED_SHA1\"")
fi
if [[ "$REQUIRE_SELF_SIGNED" == 1 ]]; then
    verify_args+=(--all-architectures)
    for helper in QuietDeskAccountHelper QuietDeskWorkspace; do
        codesign "${verify_args[@]}" "$APP/Contents/Helpers/$helper"
    done
fi
codesign "${verify_args[@]}" "$APP"
codesign -d -r- "$APP"
echo "  [OK] Certificate pin check completed."
