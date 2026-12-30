#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

scratch="${QUIETDESK_IOS_BROADCAST_SWIFT_DIR:-$PWD/work/ios-broadcast-checks/swift}"
work="$PWD/work/ios-broadcast-checks"
mkdir -p "$work"
fixture="$(mktemp -d "$work/fixture.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT

swift_build=(swift build --jobs 2 --scratch-path "$scratch")
"${swift_build[@]}" --target QuietDeskCore
bin="$("${swift_build[@]}" --show-bin-path)"
swiftc -j 2 -parse-as-library -target "$(uname -m)-apple-macosx14.0" -I "$bin/Modules" \
    "$bin"/QuietDeskCore.build/*.swift.o ios/BroadcastShared/BroadcastInvitation.swift \
    ios/QuietDeskBroadcast/BroadcastVideoCanvas.swift AppChecks/IOSBroadcastChecks.swift \
    -o "$work/IOSBroadcastChecks"
"$work/IOSBroadcastChecks" "$fixture"
