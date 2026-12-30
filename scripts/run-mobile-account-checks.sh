#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/mobile-account-checks}"
export CLANG_MODULE_CACHE_PATH="$root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
swift_build=(swift build --jobs "${QUIETDESK_SWIFT_JOBS:-2}" --scratch-path "$root" --disable-sandbox --cache-path "$root/cache"
    --config-path "$root/configuration" --security-path "$root/security")
"${swift_build[@]}" --target QuietDeskCore
bin="$("${swift_build[@]}" --show-bin-path)"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    -I "$bin/Modules" "$bin"/QuietDeskCore.build/*.swift.o \
    ios/QuietDeskMobile/MobileEnrollmentLink.swift ios/QuietDeskMobile/MobileAccountManager.swift ios/QuietDeskMobile/MobileAccountRoute.swift \
    ios/QuietDeskMobile/Community/*.swift ios/QuietDeskMobile/MobileRelayStore.swift ios/QuietDeskMobile/MobileRelayQuality.swift \
    ios/QuietDeskMobile/MobileAccountFilesSheet.swift ios/QuietDeskMobile/MobileCredentialStore.swift \
    AppChecks/MobileAccountChecks.swift -o "$bin/MobileAccountChecks"
"$bin/MobileAccountChecks" "$root"
