#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/mac-session-tools-checks}"
export CLANG_MODULE_CACHE_PATH="$root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
bundle="$root/MacSessionToolsChecks.app/Contents"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$bundle/MacOS"
cat > "$bundle/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>test.quietdesk.mac-session-tools</string>
<key>CFBundleExecutable</key><string>MacSessionToolsChecks</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
swift_build=(swift build --jobs 2 --scratch-path "$root")
"${swift_build[@]}" --target QuietDeskCore
bin="$("${swift_build[@]}" --show-bin-path)"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" -I "$bin/Modules" \
    "$bin"/QuietDeskCore.build/*.swift.o Sources/QuietDesk/MacHostSessionTools.swift Sources/QuietDesk/RemoteFrameSnapshot.swift \
    AppChecks/MacSessionToolsChecks.swift -o "$bundle/MacOS/MacSessionToolsChecks"
"$bundle/MacOS/MacSessionToolsChecks"
