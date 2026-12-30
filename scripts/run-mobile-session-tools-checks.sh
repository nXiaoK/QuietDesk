#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/mobile-session-tools-checks}"
export CLANG_MODULE_CACHE_PATH="$root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
swift_build=(swift build --jobs 2 --scratch-path "$root" --disable-sandbox --cache-path "$root/cache" \
    --config-path "$root/configuration" --security-path "$root/security")
"${swift_build[@]}" --target QuietDeskCore
bin="$("${swift_build[@]}" --show-bin-path)"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    -I "$bin/Modules" "$bin"/QuietDeskCore.build/*.swift.o \
    Sources/QuietDesk/MacHostSessionTools.swift ios/QuietDeskMobile/MobileClipboardCoordinator.swift \
    AppChecks/MobileSessionToolsChecks.swift -o "$bin/MobileSessionToolsChecks"
"$bin/MobileSessionToolsChecks" "$@"
