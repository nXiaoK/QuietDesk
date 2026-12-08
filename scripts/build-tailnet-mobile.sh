#!/bin/bash
# Builds the embedded userspace Tailscale / Headscale (`tailnet/mobile`) library:
#   ./scripts/build-tailnet-mobile.sh ios-sim       -> work/ios-build/tailnet/sim/libquietdesk_tailnet.a
#   ./scripts/build-tailnet-mobile.sh ios-device    -> work/ios-build/tailnet/device/libquietdesk_tailnet.a
#   ./scripts/build-tailnet-mobile.sh android [all|arm64|x86_64] -> work/android-apk/tailnet-libs/<abi>/libquietdesk_tailnet.so
#   ./scripts/build-tailnet-mobile.sh macos <out>   -> <out>/libquietdesk_tailnet.dylib
set -euo pipefail
cd "$(dirname "$0")/.."

target_kind="${1:-}"
go_flags=(-mod=readonly -trimpath -buildvcs=false -tags ts_omit_logtail)

source_stamp() {
    {
        printf '%s\n' account/go.mod tailnet/go.mod tailnet/go.sum
        if [[ -f account/go.sum ]]; then printf '%s\n' account/go.sum; fi
        find account tailnet -type f -name '*.go' -print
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
        out_dir="${QUIETDESK_IOS_BUILD_DIR:-$PWD/work/ios-build}/tailnet/sim"
        if [[ -f "$out_dir/libquietdesk_tailnet.a" && "$(cat "$out_dir/.stamp" 2>/dev/null || true)" == "$stamp-universal" ]]; then
            exit 0
        fi
        mkdir -p "$out_dir/arm64" "$out_dir/x86_64"
        sim_sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
        sim_cc="$(xcrun --sdk iphonesimulator --find clang)"
        CGO_ENABLED=1 GOOS=ios GOARCH=arm64 CC="$sim_cc" \
            CGO_CFLAGS="-isysroot $sim_sdk -target arm64-apple-ios17.0-simulator" \
            CGO_LDFLAGS="-isysroot $sim_sdk -target arm64-apple-ios17.0-simulator" \
            go -C tailnet build "${go_flags[@]}" -buildmode=c-archive \
            -o "$out_dir/arm64/libquietdesk_tailnet.a" ./mobile
        CGO_ENABLED=1 GOOS=ios GOARCH=amd64 CC="$sim_cc" \
            CGO_CFLAGS="-isysroot $sim_sdk -target x86_64-apple-ios17.0-simulator" \
            CGO_LDFLAGS="-isysroot $sim_sdk -target x86_64-apple-ios17.0-simulator" \
            go -C tailnet build "${go_flags[@]}" -buildmode=c-archive \
            -o "$out_dir/x86_64/libquietdesk_tailnet.a" ./mobile
        xcrun lipo -create \
            "$out_dir/arm64/libquietdesk_tailnet.a" \
            "$out_dir/x86_64/libquietdesk_tailnet.a" \
            -output "$out_dir/libquietdesk_tailnet.a"
        echo "$stamp-universal" > "$out_dir/.stamp"
        ;;

    ios-device)
        if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
            [[ -d "/Applications/Xcode.app/Contents/Developer" ]] && export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
        fi
        out_dir="${QUIETDESK_IOS_BUILD_DIR:-$PWD/work/ios-build}/tailnet/device"
        if [[ -f "$out_dir/libquietdesk_tailnet.a" && "$(cat "$out_dir/.stamp" 2>/dev/null || true)" == "$stamp" ]]; then
            exit 0
        fi
        mkdir -p "$out_dir"
        dev_sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
        dev_cc="$(xcrun --sdk iphoneos --find clang)"
        CGO_ENABLED=1 GOOS=ios GOARCH=arm64 CC="$dev_cc" \
            CGO_CFLAGS="-isysroot $dev_sdk -target arm64-apple-ios17.0" \
            CGO_LDFLAGS="-isysroot $dev_sdk -target arm64-apple-ios17.0" \
            go -C tailnet build "${go_flags[@]}" -buildmode=c-archive \
            -o "$out_dir/libquietdesk_tailnet.a" ./mobile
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
            out_dir="$work_root/tailnet-libs/$abi"
            if [[ -f "$out_dir/libquietdesk_tailnet.so" && "$(cat "$out_dir/.stamp" 2>/dev/null || true)" == "$stamp" ]]; then
                continue
            fi
            mkdir -p "$out_dir"
            CGO_ENABLED=1 GOOS=android GOARCH="$go_arch" CC="$cc" \
                CGO_LDFLAGS="-Wl,-z,max-page-size=16384" \
                go -C tailnet build "${go_flags[@]}" -buildmode=c-shared \
                -o "$out_dir/libquietdesk_tailnet.so" ./mobile
            "$ndk_bin/llvm-strip" --strip-unneeded "$out_dir/libquietdesk_tailnet.so"
            rm -f "$out_dir/libquietdesk_tailnet.h"
            echo "$stamp" > "$out_dir/.stamp"
        done
        ;;

    macos)
        out_dir="${2:-$PWD/work/mobile-interop-checks}"
        if [[ -f "$out_dir/libquietdesk_tailnet.dylib" && "$(cat "$out_dir/.tailnet.stamp" 2>/dev/null || true)" == "$stamp" ]]; then
            exit 0
        fi
        mkdir -p "$out_dir"
        CGO_ENABLED=1 GOOS=darwin \
            go -C tailnet build "${go_flags[@]}" -buildmode=c-shared \
            -o "$out_dir/libquietdesk_tailnet.dylib" ./mobile
        rm -f "$out_dir/libquietdesk_tailnet.h"
        echo "$stamp" > "$out_dir/.tailnet.stamp"
        ;;

    *)
        echo "用法: ./scripts/build-tailnet-mobile.sh <ios-sim|ios-device|android|macos>" >&2
        exit 1
        ;;
esac
