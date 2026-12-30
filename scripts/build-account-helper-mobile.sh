#!/bin/bash
# Builds the account and mobile terminal (`account-helper/mobile`) library:
#   ./scripts/build-account-helper-mobile.sh ios-sim       -> work/ios-build/account-helper/sim/libquietdesk_account_helper.a
#   ./scripts/build-account-helper-mobile.sh ios-device    -> work/ios-build/account-helper/device/libquietdesk_account_helper.a
#   ./scripts/build-account-helper-mobile.sh android [all|arm64|x86_64] -> work/android-apk/account-helper-libs/<abi>/libquietdesk_account_helper.so
#   ./scripts/build-account-helper-mobile.sh macos <out>   -> <out>/libquietdesk_account_helper.dylib
set -euo pipefail
cd "$(dirname "$0")/.."

target_kind="${1:-}"
go_flags=(-mod=readonly -trimpath -buildvcs=false)

source_stamp() {
    {
        printf '%s\n' account/go.mod relay/go.mod account-helper/go.mod account-helper/go.sum
        if [[ -f account/go.sum ]]; then printf '%s\n' account/go.sum; fi
        find account relay account-helper -type f -name '*.go' -print
    } | LC_ALL=C sort | while IFS= read -r file; do
        shasum -a 256 "$file"
    done | shasum -a 256 | awk '{print $1}'
}
stamp="$(source_stamp)"

case "$target_kind" in
    ios-sim)
        if ! xcrun --sdk iphonesimulator --show-sdk-path >/dev/null 2>&1; then
            [[ -d "/Applications/Xcode.app/Contents/Developer" ]] && export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
        fi
        out_dir="${QUIETDESK_IOS_BUILD_DIR:-$PWD/work/ios-build}/account-helper/sim"
        if [[ -f "$out_dir/libquietdesk_account_helper.a" && "$(cat "$out_dir/.stamp" 2>/dev/null || true)" == "$stamp-universal" ]]; then
            exit 0
        fi
        mkdir -p "$out_dir/arm64" "$out_dir/x86_64"
        sim_sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
        sim_cc="$(xcrun --sdk iphonesimulator --find clang)"
        CGO_ENABLED=1 GOOS=ios GOARCH=arm64 CC="$sim_cc" \
            CGO_CFLAGS="-isysroot $sim_sdk -target arm64-apple-ios17.0-simulator" \
            CGO_LDFLAGS="-isysroot $sim_sdk -target arm64-apple-ios17.0-simulator" \
            go -C account-helper build "${go_flags[@]}" -buildmode=c-archive \
            -o "$out_dir/arm64/libquietdesk_account_helper.a" ./mobile
        CGO_ENABLED=1 GOOS=ios GOARCH=amd64 CC="$sim_cc" \
            CGO_CFLAGS="-isysroot $sim_sdk -target x86_64-apple-ios17.0-simulator" \
            CGO_LDFLAGS="-isysroot $sim_sdk -target x86_64-apple-ios17.0-simulator" \
            go -C account-helper build "${go_flags[@]}" -buildmode=c-archive \
            -o "$out_dir/x86_64/libquietdesk_account_helper.a" ./mobile
        xcrun lipo -create \
            "$out_dir/arm64/libquietdesk_account_helper.a" \
            "$out_dir/x86_64/libquietdesk_account_helper.a" \
            -output "$out_dir/libquietdesk_account_helper.a"
        echo "$stamp-universal" > "$out_dir/.stamp"
        ;;

    ios-device)
        if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
            [[ -d "/Applications/Xcode.app/Contents/Developer" ]] && export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
        fi
        out_dir="${QUIETDESK_IOS_BUILD_DIR:-$PWD/work/ios-build}/account-helper/device"
        if [[ -f "$out_dir/libquietdesk_account_helper.a" && "$(cat "$out_dir/.stamp" 2>/dev/null || true)" == "$stamp" ]]; then
            exit 0
        fi
        mkdir -p "$out_dir"
        dev_sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
        dev_cc="$(xcrun --sdk iphoneos --find clang)"
        CGO_ENABLED=1 GOOS=ios GOARCH=arm64 CC="$dev_cc" \
            CGO_CFLAGS="-isysroot $dev_sdk -target arm64-apple-ios17.0" \
            CGO_LDFLAGS="-isysroot $dev_sdk -target arm64-apple-ios17.0" \
            go -C account-helper build "${go_flags[@]}" -buildmode=c-archive \
            -o "$out_dir/libquietdesk_account_helper.a" ./mobile
        echo "$stamp" > "$out_dir/.stamp"
        ;;

    android)
        arch_mode="${2:-all}"
        source scripts/android-toolchain.sh
        work_root="${QUIETDESK_ANDROID_WORK_DIR:-$PWD/work/android-apk}"
        if [[ "$arch_mode" == "all" ]]; then
            archs=(arm64 x86_64)
        else
            archs=("$arch_mode")
        fi
        for arch in "${archs[@]}"; do
            case "$arch" in
                arm64)
                    go_arch="arm64"
                    abi="arm64-v8a"
                    cc="$ndk_bin/aarch64-linux-android29-clang"
                    ;;
                x86_64)
                    go_arch="amd64"
                    abi="x86_64"
                    cc="$ndk_bin/x86_64-linux-android29-clang"
                    ;;
                *)
                    echo "Unsupported Android arch: $arch" >&2
                    exit 1
                    ;;
            esac
            out_dir="$work_root/account-helper-libs/$abi"
            if [[ -f "$out_dir/libquietdesk_account_helper.so" && "$(cat "$out_dir/.stamp" 2>/dev/null || true)" == "$stamp" ]]; then
                continue
            fi
            mkdir -p "$out_dir"
            CGO_ENABLED=1 GOOS=android GOARCH="$go_arch" CC="$cc" \
                CGO_LDFLAGS="-Wl,-z,max-page-size=16384" \
                go -C account-helper build "${go_flags[@]}" -buildmode=c-shared \
                -o "$out_dir/libquietdesk_account_helper.so" ./mobile
            "$ndk_bin/llvm-strip" --strip-unneeded "$out_dir/libquietdesk_account_helper.so"
            rm -f "$out_dir/libquietdesk_account_helper.h"
            echo "$stamp" > "$out_dir/.stamp"
        done
        ;;

    macos)
        # Host-only fixture for the iOS + Android interop harness. This
        # target has no production counterpart in either application.
        go_flags+=(-tags quietdesk_fixture)
        stamp="$stamp-loopback-fixture"
        out_dir="${2:-$PWD/work/mobile-interop-checks}"
        if [[ -f "$out_dir/libquietdesk_account_helper.dylib" && "$(cat "$out_dir/.account-helper.stamp" 2>/dev/null || true)" == "$stamp" ]]; then
            exit 0
        fi
        mkdir -p "$out_dir"
        CGO_ENABLED=1 GOOS=darwin \
            go -C account-helper build "${go_flags[@]}" -buildmode=c-shared \
            -o "$out_dir/libquietdesk_account_helper.dylib" ./mobile
        rm -f "$out_dir/libquietdesk_account_helper.h"
        echo "$stamp" > "$out_dir/.account-helper.stamp"
        ;;

    *)
        echo "用法: ./scripts/build-account-helper-mobile.sh <ios-sim|ios-device|android|macos>" >&2
        exit 1
        ;;
esac
