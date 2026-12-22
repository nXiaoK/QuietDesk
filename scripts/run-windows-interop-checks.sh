#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
python3 scripts/check-wire-registry.py
cmake_bin="$(bash scripts/windows-cmake.sh)"
if [[ ":$PATH:" != *":$cmake_bin:"* ]]; then
    export PATH="$cmake_bin:$PATH"
fi
check_root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/windows-interop-checks}"
export CLANG_MODULE_CACHE_PATH="$check_root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
export CARGO_TARGET_DIR="${QUIETDESK_WINDOWS_TARGET_DIR:-$PWD/work/windows-build/target}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$CARGO_TARGET_DIR"

# The Windows client's portable code: its own tests, then the headless probe built from the same crate.
if [[ "${1:-}" == "--capabilities-only" ]]; then
    (cd windows && cargo test --locked -p quietdesk-core --test wire_registry)
    (cd windows && cargo test --locked -p quietdesk-core --test loopback an_unknown_capability)
elif [[ "${1:-}" != "--account-only" && "${1:-}" != "--idconnect-only" && "${1:-}" != "--peers-only" ]]; then
    (cd windows && cargo test --locked -p quietdesk-core -p quietdesk-probe)
fi
if [[ "${1:-}" != "--peers-only" ]]; then (cd windows && cargo build --locked -p quietdesk-probe); fi
if [[ "${1:-}" == "--rust-only" ]]; then exit 0; fi

swift_build=(swift build --scratch-path "$check_root" --disable-sandbox --cache-path "$check_root/cache" \
    --config-path "$check_root/configuration" --security-path "$check_root/security")
"${swift_build[@]}" --target QuietDeskCore
build_directory="$("${swift_build[@]}" --show-bin-path)"
core_objects=("$build_directory"/QuietDeskCore.build/*.swift.o)
if [[ $# -eq 0 || "${1:-}" == "--peers-only" ]]; then
    (cd windows && cargo build --locked -p quietdesk-core --example relay_peer)
    swiftc -target "$(uname -m)-apple-macosx14.0" \
        -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
        "${core_objects[@]}" AppChecks/RelayPeerDriver.swift -o "$build_directory/RelayPeerDriver"
    python3 scripts/check-relay-peer-interop.py "$build_directory/RelayPeerDriver" "$CARGO_TARGET_DIR/debug/examples/relay_peer"
    if [[ "${1:-}" == "--peers-only" ]]; then exit 0; fi
fi
if [[ $# -eq 0 ]]; then
    file_fixture="$build_directory/WindowsFileCenterInterop"
    swiftc -j 2 -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
        -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
        "${core_objects[@]}" AppChecks/WindowsFileCenterInterop.swift -o "$file_fixture"
    (cd windows && QUIETDESK_MAC_FILE_FIXTURE="$file_fixture" cargo test --locked -p quietdesk-core --lib \
        file_transfer::macos_tests::swift_and_rust_exchange_files_and_approve_distribution_in_both_directions -- --ignored --exact)
fi
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" Sources/QuietDesk/Capture.swift Sources/QuietDesk/OrganizationWatermark.swift Sources/QuietDesk/CaptureLifecycle.swift Sources/QuietDesk/InputSources.swift Sources/QuietDesk/InputSourceContext.swift \
    Sources/QuietDesk/AppDataLocation.swift Sources/QuietDesk/EmbeddedTailnet.swift \
    AppChecks/RelayOpaqueProxy.swift AppChecks/WireRegistryChecks.swift AppChecks/DesktopTransitionInterop.swift \
    AppChecks/MediaFixturePort.swift AppChecks/WindowsInteropChecks.swift -o "$build_directory/WindowsInteropChecks"
fixture_directory="$(mktemp -d "$check_root/fixture.XXXXXX")"
trap 'rm -rf "$fixture_directory"' EXIT
if [[ "${1:-}" == "--idconnect-only" ]]; then
    python3 scripts/check-windows-account-interop.py "$check_root" "$build_directory/WindowsInteropChecks" \
        "$CARGO_TARGET_DIR/debug/quietdesk-probe" "$fixture_directory" --idconnect-only
    exit 0
fi
fixture_args=("$CARGO_TARGET_DIR/debug/quietdesk-probe" "$fixture_directory")
if [[ "${1:-}" != "--account-only" ]]; then
    capability_args=("${fixture_args[@]}" --capabilities-only)
    if [[ -n "${QUIETDESK_BASELINE_PROBE:-}" ]]; then capability_args+=("$QUIETDESK_BASELINE_PROBE"); fi
    "$build_directory/WindowsInteropChecks" "${capability_args[@]}"
fi
if [[ "${1:-}" == "--capabilities-only" ]]; then exit 0; fi
if [[ "${1:-}" == "--account-only" ]]; then fixture_args+=("--account-only"); fi
"$build_directory/WindowsInteropChecks" "${fixture_args[@]}"
python3 scripts/check-windows-account-interop.py "$check_root" "$build_directory/WindowsInteropChecks" \
    "$CARGO_TARGET_DIR/debug/quietdesk-probe" "$fixture_directory"
