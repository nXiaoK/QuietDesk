#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
check_root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/udp-native-proof}"
export CLANG_MODULE_CACHE_PATH="$check_root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
swift_build=(swift build --jobs 2 --scratch-path "$check_root" --disable-sandbox --cache-path "$check_root/cache" \
    --config-path "$check_root/configuration" --security-path "$check_root/security")
"${swift_build[@]}" --target QuietDeskCore
build_directory="$("${swift_build[@]}" --show-bin-path)"
core_objects=("$build_directory"/QuietDeskCore.build/*.swift.o)
binary="$build_directory/MediaSessionChecks"
if [[ "${1:-}" == --managed-idle-proof ]]; then
    bundle="$check_root/ManagedIdleMediaChecks.app"
    mkdir -p "$bundle/Contents/MacOS"
    cat >"$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>local.quietdesk.checks.managed-idle-media</string>
    <key>CFBundleExecutable</key><string>MediaSessionChecks</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST
    binary="$bundle/Contents/MacOS/MediaSessionChecks"
fi
swiftc -j 2 -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" AppChecks/MediaFixturePort.swift AppChecks/MediaSessionChecks.swift -o "$binary"
if [[ "${1:-}" == --managed-idle-proof ]]; then
    QUIETDESK_IDLE_NATIVE_MEDIA="$binary" go -C server test -p 2 ./internal/server -run '^TestWebPasskeyDesktopReverification$' -count=1 -v
else
    "$binary" "$@"
fi
