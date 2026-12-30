#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
python3 scripts/check-wire-registry.py

root="$PWD/work/rwp-33"
mkdir -p "$root/ModuleCache"
fixture_directory="$(mktemp -d "$root/fixtures.XXXXXX")"
trap 'rm -rf "$fixture_directory"' EXIT
export PATH="$(bash scripts/windows-cmake.sh):$PATH"
export CARGO_TARGET_DIR="${QUIETDESK_WINDOWS_TARGET_DIR:-$root/rust}"

(
    cd windows
    cargo test --locked -j 2 -p quietdesk-core --test collaboration --no-run --message-format=json-render-diagnostics
) > "$root/cargo.jsonl"
rust_check="$(python3 - "$root/cargo.jsonl" <<'PY'
import json
import sys
with open(sys.argv[1]) as output:
    for line in output:
        item = json.loads(line)
        if item.get("target", {}).get("name") == "collaboration" and item.get("executable"):
            print(item["executable"])
            break
    else:
        raise SystemExit("Missing collaboration test executable")
PY
)"
swiftc -package-name QuietDesk -parse-as-library -j 2 -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$root/ModuleCache" Sources/QuietDeskCore/*.swift \
    AppChecks/CollaborationChecks.swift -o "$root/CollaborationChecks"

"$rust_check" --nocapture
"$root/CollaborationChecks" "$PWD/protocol/fixtures/rwp-33"
RWP33_FIXTURES="$fixture_directory" RWP33_EMIT=1 "$rust_check"
"$root/CollaborationChecks" "$fixture_directory" --emit
RWP33_FIXTURES="$fixture_directory" "$rust_check" --nocapture
