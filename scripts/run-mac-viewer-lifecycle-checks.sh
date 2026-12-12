#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/mac-viewer-lifecycle-checks}"
export CLANG_MODULE_CACHE_PATH="$root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
swift_build=(swift build --jobs 3 --scratch-path "$root" --disable-sandbox --cache-path "$root/cache" \
    --config-path "$root/configuration" --security-path "$root/security")
"${swift_build[@]}" --product QuietDesk
bin="$("${swift_build[@]}" --show-bin-path)"
fixture="$(mktemp -d "$root/viewer-check.XXXXXXXX")"
app="$fixture/MacViewerLifecycleChecks.app"
mkdir -p "$app/Contents/MacOS" "$fixture/viewer-home/Library"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.quietdesk.checks.viewer-lifecycle</string>
<key>CFBundleExecutable</key><string>MacViewerLifecycleChecks</string>
<key>CFBundleName</key><string>QuietDesk Synthetic Viewer Lifecycle Checks</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$bin/ModuleCache" -I "$bin/Modules" \
    "$bin"/QuietDesk.build/*.swift.o "$bin"/QuietDeskCore.build/*.swift.o \
    AppChecks/MacViewerLifecycleChecks.swift -o "$app/Contents/MacOS/MacViewerLifecycleChecks"
CFFIXED_USER_HOME="$fixture/viewer-home" "$app/Contents/MacOS/MacViewerLifecycleChecks"
