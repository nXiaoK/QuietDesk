#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/mac-collaboration-checks}"
swift_build=(swift build --jobs 2 --scratch-path "$root")
"${swift_build[@]}" --target QuietDeskCore
bin="$("${swift_build[@]}" --show-bin-path)"
bundle="$root/MacCollaborationChecks.app"
mkdir -p "$bundle/Contents/MacOS"
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>test.quietdesk.rwp34</string>
<key>CFBundleExecutable</key><string>MacCollaborationChecks</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
swiftc -j 2 -parse-as-library -target "$(uname -m)-apple-macosx14.0" -I "$bin/Modules" \
    "$bin"/QuietDeskCore.build/*.swift.o Sources/QuietDesk/{MacCollaboration,MacControlHandoff,MacHostSessionTools,MacPushToTalk,RemoteAudioStream}.swift \
    AppChecks/MacCollaborationChecks.swift AppChecks/MacCollaborationTLS.swift AppChecks/SessionRoleExchangeChecks.swift -o "$bundle/Contents/MacOS/MacCollaborationChecks"
codesign --force --sign - "$bundle"
"$bundle/Contents/MacOS/MacCollaborationChecks"

if [[ "${1:-}" == "--rust-tls" ]]; then
    export PATH="$(bash scripts/windows-cmake.sh):$PATH"
    export CARGO_TARGET_DIR="${QUIETDESK_WINDOWS_TARGET_DIR:-$root/rust}"
    rust_log="$root/rust-collaboration.jsonl"
    (cd windows && cargo +1.100.0 test --locked -j 2 -p quietdesk-core --test collaboration \
        --no-run --message-format=json-render-diagnostics) > "$rust_log"
    rust_check="$(python3 - "$rust_log" <<'PYTHON'
import json
import sys

with open(sys.argv[1]) as lines:
    for line in lines:
        item = json.loads(line)
        if item.get("target", {}).get("name") == "collaboration" and item.get("executable"):
            print(item["executable"])
            break
    else:
        raise SystemExit("Missing Rust collaboration fixture")
PYTHON
)"
    tls_root="$(mktemp -d "$root/tls.XXXXXX")"
    RWP34_PORT_FILE="$tls_root/port" "$bundle/Contents/MacOS/MacCollaborationChecks" &
    fixture_pid=$!
    trap 'kill "$fixture_pid" 2>/dev/null || true; rm -rf "$tls_root"' EXIT
    for _ in {1..100}; do
        [[ -s "$tls_root/port" ]] && break
        sleep 0.05
    done
    port="$(cat "$tls_root/port")"
    RWP34_TLS_PORT="$port" "$rust_check" --exact mac_collaboration_over_tls_when_requested --nocapture
    wait "$fixture_pid"
fi
