#!/bin/bash
# Android's Rust JNI library against the shared Go account kernel, a real TLS service, and Swift host.
set -euo pipefail
cd "$(dirname "$0")/.."

check_root="${QUIETDESK_ANDROID_ACCOUNT_CHECK_DIR:-$PWD/work/android-account-checks}"
mkdir -p "$check_root"
check_root="$(cd "$check_root" && pwd)"
export CARGO_TARGET_DIR="${QUIETDESK_ANDROID_ACCOUNT_RUST_TARGET_DIR:-$check_root/rust}"
export CLANG_MODULE_CACHE_PATH="$check_root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH"

mode="${1:-}"
if [[ "$mode" != "--run-only" && "$mode" != "--serve-only" ]]; then
    export PATH="$(bash scripts/windows-cmake.sh):$PATH"
    (cd windows && cargo build --locked -p quietdesk-mobile-jni)
    ./scripts/build-tailnet-mobile.sh macos "$check_root"
    swift_build=(swift build --scratch-path "$check_root/swift" --disable-sandbox --cache-path "$check_root/cache"
        --config-path "$check_root/configuration" --security-path "$check_root/security")
    "${swift_build[@]}" --target QuietDeskCore
    build_directory="$("${swift_build[@]}" --show-bin-path)"
    swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
        -module-cache-path "$CLANG_MODULE_CACHE_PATH" -I "$build_directory/Modules" \
        "$build_directory"/QuietDeskCore.build/*.swift.o AppChecks/AndroidAccountChecks.swift -o "$check_root/AndroidAccountChecks"
fi
if [[ "$mode" == "--build-only" ]]; then exit 0; fi

fixture_script="${QUIETDESK_MOBILE_ACCOUNT_FIXTURE_SCRIPT:-$PWD/scripts/mobile-account-fixture.sh}"
source "$fixture_script"
trap 'stop_mobile_account_fixture' EXIT
start_mobile_account_fixture "$check_root"
run_directory="$(mktemp -d "$check_root/android-fixture.XXXXXX")"
args=("$CARGO_TARGET_DIR/debug/libquietdesk_mobile_jni.dylib" "$check_root/libquietdesk_tailnet.dylib" "$run_directory")
if [[ "$mode" == "--serve-only" ]]; then
    echo "ANDROID_ACCOUNT_FIXTURE_WORK=$run_directory"
    echo "ANDROID_ACCOUNT_FIXTURE_PORT=$mobile_account_port"
    "$check_root/AndroidAccountChecks" "${args[@]}" 127.0.0.1 --serve
else
    ip="${QUIETDESK_ANDROID_ACCOUNT_HOST_IP:-}"
    if [[ -z "$ip" ]]; then
        ip="$(ifconfig -a | awk '$1=="inet" && ($2 ~ /^10\./ || $2 ~ /^192\.168\./ || $2 ~ /^172\.(1[6-9]|2[0-9]|3[01])\./) && !found {print $2; found=1}')"
    fi
    if [[ -z "$ip" ]]; then
        echo "A local IPv4 interface is required to publish the synthetic account host." >&2
        exit 1
    fi
    if [[ -z "${QUIETDESK_MOBILE_ACCOUNT_FIXTURE_SCRIPT:-}" ]]; then
        QUIETDESK_VERIFY_CONNECTION_REPORTS=1 "$check_root/AndroidAccountChecks" "${args[@]}" "$ip"
        python3 scripts/check-connection-reports.py "$fixture_root/data/quietdesk.db" android
    else
        "$check_root/AndroidAccountChecks" "${args[@]}" "$ip"
    fi
fi
