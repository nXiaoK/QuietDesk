#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
check_root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/connection-entry-checks}"
export CLANG_MODULE_CACHE_PATH="$check_root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
swift_build=(swift build --scratch-path "$check_root" --disable-sandbox --cache-path "$check_root/cache" \
    --config-path "$check_root/configuration" --security-path "$check_root/security")
"${swift_build[@]}" --product QuietDesk
build_directory="$("${swift_build[@]}" --show-bin-path)"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    @"$build_directory/QuietDesk.product/Objects.LinkFileList" AppChecks/ConnectionEntryChecks.swift \
    -o "$build_directory/ConnectionEntryChecks"
"$build_directory/ConnectionEntryChecks"

# Exercise the actual form builders with an isolated defaults domain and no production host.
app="$check_root/WorkspaceDomainChecks.app"
mkdir -p "$app/Contents/MacOS" "$check_root/fixture-domain/Library"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.quietdesk.checks.domain</string>
<key>CFBundleExecutable</key><string>WorkspaceDomainChecks</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
<key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    @"$build_directory/QuietDesk.product/Objects.LinkFileList" AppChecks/WorkspaceDomainChecks.swift \
    -o "$app/Contents/MacOS/WorkspaceDomainChecks"
codesign --force --sign - "$app"
CFFIXED_USER_HOME="$check_root/fixture-domain" "$app/Contents/MacOS/WorkspaceDomainChecks"
