#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
check_root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/file-transfer-checks}"
export CLANG_MODULE_CACHE_PATH="$check_root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
swift_build=(swift build --jobs "${QUIETDESK_SWIFT_JOBS:-2}" --scratch-path "$check_root" --disable-sandbox --cache-path "$check_root/cache"
    --config-path "$check_root/configuration" --security-path "$check_root/security")
"${swift_build[@]}" --target QuietDeskCore
bin="$("${swift_build[@]}" --show-bin-path)"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" -I "$bin/Modules" \
    -module-cache-path "$CLANG_MODULE_CACHE_PATH" "$bin"/QuietDeskCore.build/*.swift.o \
    Sources/QuietDesk/FileTransferManager.swift Sources/QuietDesk/FileTransferHostIngress.swift \
    Sources/QuietDesk/PortMappingManager.swift -D QUIETDESK_LINKED_CORE Sources/QuietDesk/{PortMappingApprovalCard,HostSessionDrawer,SessionToolsView}.swift Sources/QuietDesk/DeskTheme.swift \
    AppChecks/RelayOpaqueProxy.swift AppChecks/FileTransferSessionChecks.swift -o "$bin/FileTransferSessionChecks"
fixture="$(mktemp -d "$check_root/file-transfer.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
"$bin/FileTransferSessionChecks" "$fixture"
