#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
check_root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/host-session-lifecycle-checks}"
export CLANG_MODULE_CACHE_PATH="$check_root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
swift_build=(swift build --scratch-path "$check_root" --disable-sandbox --cache-path "$check_root/cache" \
    --config-path "$check_root/configuration" --security-path "$check_root/security")
"${swift_build[@]}" --product QuietDesk
build_directory="$("${swift_build[@]}" --show-bin-path)"
check_app="$check_root/HostSessionLifecycleChecks.app"
check_binary="$check_app/Contents/MacOS/HostSessionLifecycleChecks"
mkdir -p "$(dirname "$check_binary")" "$check_root/fixture-home/Library"
cat > "$check_app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>local.quietdesk.checks.host-session</string>
    <key>CFBundleExecutable</key><string>HostSessionLifecycleChecks</string>
    <key>CFBundleName</key><string>QuietDesk Synthetic Host Session Checks</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    @"$build_directory/QuietDesk.product/Objects.LinkFileList" AppChecks/HostSessionLifecycleChecks.swift \
    -o "$check_binary"
CFFIXED_USER_HOME="$check_root/fixture-home" "$check_binary"
