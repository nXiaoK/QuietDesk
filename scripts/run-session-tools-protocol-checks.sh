#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
python3 scripts/check-wire-registry.py
root="$PWD/work/rwp-18"
export CARGO_TARGET_DIR="${QUIETDESK_WINDOWS_TARGET_DIR:-$PWD/work/windows-build/target}"
export PATH="$(bash scripts/windows-cmake.sh):$PATH"
mkdir -p "$root" "$CARGO_TARGET_DIR"
export CLANG_MODULE_CACHE_PATH="$root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
(cd windows && cargo test --locked -p quietdesk-core --test session_tools)
swift_build=(swift build --scratch-path "$root/swift" --disable-sandbox --cache-path "$root/cache" --config-path "$root/configuration" --security-path "$root/security")
"${swift_build[@]}" --target QuietDeskCore
build_directory="$("${swift_build[@]}" --show-bin-path)"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    -I "$build_directory/Modules" "$build_directory"/QuietDeskCore.build/*.swift.o \
    AppChecks/SessionToolsProtocolChecks.swift -o "$root/SessionToolsProtocolChecks"
"$root/SessionToolsProtocolChecks"
