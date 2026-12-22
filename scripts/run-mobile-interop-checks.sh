#!/bin/bash
# Builds the Android Rust JNI library on macOS and runs bidirectional iOS + Android core interop checks
# against the real macOS QuietDeskCore host implementation.
set -euo pipefail

cd "$(dirname "$0")/.."
python3 scripts/check-wire-registry.py
mac_tools_only=0
if [[ "${1:-}" == "--mac-tools-only" || "${1:-}" == "--remote-apps-only" ]]; then mac_tools_only=1; fi
account_only=0
if [[ "${1:-}" == "--account-only" ]]; then account_only=1; fi
if [[ "$mac_tools_only" == 0 && "${1:-}" != "--run-only" ]]; then
    cmake_bin="$(bash scripts/windows-cmake.sh)"
    export PATH="$cmake_bin:$PATH"
fi
check_root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/mobile-interop-checks}"
export CLANG_MODULE_CACHE_PATH="$check_root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
export CARGO_TARGET_DIR="${QUIETDESK_WINDOWS_TARGET_DIR:-$PWD/work/windows-build/target}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$CARGO_TARGET_DIR"

dylib="$CARGO_TARGET_DIR/debug/libquietdesk_mobile_jni.dylib"
relay_bin="$check_root/quietdesk-relay"
tailnet_dylib="$check_root/libquietdesk_tailnet.dylib"
account_host="$check_root/QuietDeskTailnet-account-fixture"
account_server="$check_root/quietdesk-account-fixture"
id_fixture="$check_root/quietdesk-id-fixture"
if [[ "$mac_tools_only" == 0 ]]; then
    if [[ "${1:-}" != "--run-only" ]]; then
        (cd windows && cargo build --locked -p quietdesk-mobile-jni)
        if [[ "$account_only" == 0 ]]; then
            go -C relay build -o "$relay_bin" ./cmd/quietdesk-relay
        fi
        ./scripts/build-tailnet-mobile.sh macos "$check_root"
        CGO_ENABLED=0 go -C tailnet build -mod=readonly -tags ts_omit_logtail -o "$account_host" .
        go -C server build -o "$account_server" ./cmd/quietdesk-server
        go -C server test -mod=readonly -c -o "$id_fixture" ./e2e
    fi
    [[ -f "$dylib" ]] || { echo "Missing $dylib" >&2; exit 1; }
    if [[ "$account_only" == 0 ]]; then
        [[ -x "$relay_bin" ]] || { echo "Missing $relay_bin" >&2; exit 1; }
    fi
    [[ -f "$tailnet_dylib" ]] || { echo "Missing $tailnet_dylib" >&2; exit 1; }
    [[ -x "$account_host" && -x "$account_server" && -x "$id_fixture" ]] || { echo "Missing executable account fixtures" >&2; exit 1; }
fi

swift_build=(swift build --jobs 2 --scratch-path "$check_root" --disable-sandbox --cache-path "$check_root/cache" \
    --config-path "$check_root/configuration" --security-path "$check_root/security")
if [[ "${1:-}" != "--run-only" ]]; then
    "${swift_build[@]}" --target QuietDeskCore
fi
build_directory="$("${swift_build[@]}" --show-bin-path)"
core_objects=("$build_directory"/QuietDeskCore.build/*.swift.o)

if [[ "${1:-}" != "--run-only" ]]; then
    swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
        -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
        "${core_objects[@]}" \
        ios/QuietDeskMobile/MobileAccountManager.swift \
        ios/QuietDeskMobile/MobileAccountRoute.swift \
        ios/QuietDeskMobile/MobileRelayQuality.swift \
        ios/QuietDeskMobile/MobileEnrollmentLink.swift \
        ios/QuietDeskMobile/MobileAudioPlayer.swift \
        ios/QuietDeskMobile/MobileClipboardCoordinator.swift \
        ios/QuietDeskMobile/MobileCoreSession.swift \
        ios/QuietDeskMobile/MobileCollaboration.swift \
        ios/QuietDeskMobile/MobileCredentialStore.swift \
        ios/QuietDeskMobile/MobileInputMapper.swift \
        ios/QuietDeskMobile/MobilePortMappingManager.swift \
        ios/QuietDeskMobile/MobileRelayStore.swift \
        ios/QuietDeskMobile/MobileTailnetManager.swift \
        ios/QuietDeskMobile/MobileTextTransmission.swift \
        ios/QuietDeskMobile/MobileUpdateManager.swift \
        ios/QuietDeskMobile/MobileVideoCanvasView.swift \
        ios/QuietDeskMobile/MobileViewerSession.swift \
        Sources/QuietDesk/MacHostSessionTools.swift \
        AppChecks/MobileInteropChecks.swift \
        AppChecks/RelaySyncLiveFixture.swift \
        AppChecks/MobileRelaySyncChecks.swift \
        AppChecks/AndroidAccountHostChecks.swift \
        AppChecks/AndroidIDConnectChecks.swift \
        -o "$build_directory/MobileInteropChecks"
    if [[ "$mac_tools_only" == 1 ]]; then
        test_bundle="$check_root/MobileMacSessionToolsChecks.app/Contents"
        mkdir -p "$test_bundle/MacOS" "$check_root/mobile-tools-fixture-home/Library"
        cp "$build_directory/MobileInteropChecks" "$test_bundle/MacOS/MobileInteropChecks"
        cat > "$test_bundle/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>test.quietdesk.mobile-mac-session-tools</string>
<key>CFBundleExecutable</key><string>MobileInteropChecks</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
        if [[ "${1:-}" == "--remote-apps-only" ]]; then
            export PATH="$(bash scripts/windows-cmake.sh):$PATH"
            (cd windows && cargo build --locked -p quietdesk-mobile-jni)
            CFFIXED_USER_HOME="$check_root/mobile-tools-fixture-home" \
                "$test_bundle/MacOS/MobileInteropChecks" --remote-apps-only "$dylib"
        else
            CFFIXED_USER_HOME="$check_root/mobile-tools-fixture-home" \
                "$test_bundle/MacOS/MobileInteropChecks" --mac-tools-only
        fi
        exit 0
    fi
    swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
        -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
        "${core_objects[@]}" AppChecks/AndroidAccountChecks.swift -o "$check_root/AndroidAccountChecks"
fi
if [[ "${1:-}" == "--build-only" ]]; then
    exit 0
fi

export QUIETDESK_MOBILE_ACCOUNT_ONLY="$account_only"
export QUIETDESK_MOBILE_ACCOUNT_HOST_BIN="$account_host"
export QUIETDESK_MOBILE_ACCOUNT_SERVER_BIN="$account_server"
export QUIETDESK_MOBILE_ID_FIXTURE_BIN="$id_fixture"
source scripts/mobile-account-fixture.sh
trap stop_mobile_account_fixture EXIT
start_mobile_account_fixture "$check_root/account-fixture"
QUIETDESK_VERIFY_CONNECTION_REPORTS=1 "$build_directory/MobileInteropChecks" "$dylib" "$relay_bin" "$tailnet_dylib"
python3 scripts/check-connection-reports.py "$fixture_root/data/quietdesk.db" ios
stop_mobile_account_fixture
QUIETDESK_ANDROID_ACCOUNT_CHECK_DIR="$check_root" \
    QUIETDESK_ANDROID_ACCOUNT_RUST_TARGET_DIR="$CARGO_TARGET_DIR" \
    ./scripts/run-android-account-checks.sh --run-only
"$build_directory/MobileInteropChecks" "$dylib" "$relay_bin" "$tailnet_dylib" --android-id
