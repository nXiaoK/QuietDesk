#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/mac-session-camera-checks}"
swift_build=(swift build --jobs 2 --scratch-path "$root")
"${swift_build[@]}" --target QuietDeskCore
bin="$("${swift_build[@]}" --show-bin-path)"
swiftc -j 2 -D QUIETDESK_LINKED_CORE -parse-as-library -target "$(uname -m)-apple-macosx14.0" -I "$bin/Modules" \
    "$bin"/QuietDeskCore.build/*.swift.o Sources/QuietDesk/{DeskTheme,HostScreenUnlocker,SessionToolsView,HostSessionDrawer,MacSessionCamera,MacSessionCameraControls}.swift \
    AppChecks/MacSessionCameraChecks.swift -o "$root/MacSessionCameraChecks"
"$root/MacSessionCameraChecks"
