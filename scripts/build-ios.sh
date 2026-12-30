#!/bin/bash
# Builds QuietDesk for iOS/iPadOS (Simulator check and/or unsigned IPA release) with zero paid entitlements.
set -euo pipefail

mode="${1:-all}"
if [[ "$mode" == "verify-broadcast" && $# != 2 ]] ||
   [[ "$mode" != "verify-broadcast" && ( $# -gt 1 || ! "$mode" =~ ^(all|ipa|simulator)$ ) ]]; then
    echo "用法: ./scripts/build-ios.sh [all|ipa|simulator] 或 verify-broadcast <已签名.app>" >&2
    exit 1
fi

broadcast_group="${QUIETDESK_BROADCAST_GROUP:-}"
require_broadcast="${QUIETDESK_REQUIRE_BROADCAST:-0}"
if [[ "$require_broadcast" != 0 && "$require_broadcast" != 1 ]]; then
    echo "QUIETDESK_REQUIRE_BROADCAST 必须为 0 或 1" >&2
    exit 1
fi
if [[ -n "$broadcast_group" || "$require_broadcast" == 1 || "$mode" == "verify-broadcast" ]]; then
    segment='[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?'
    pattern="^group[.]${segment}([.]${segment})*$"
    if ! (export LC_ALL=C; [[ "$broadcast_group" =~ $pattern ]]); then
        echo "请设置有效的 QUIETDESK_BROADCAST_GROUP，例如 group.com.example.quietdesk" >&2
        exit 1
    fi
fi

verify_broadcast_extension() {
    local app="$1" extension="$1/PlugIns/QuietDeskBroadcast.appex"
    [[ -f "$extension/QuietDeskBroadcast" ]] || { echo "ReplayKit broadcast extension missing" >&2; exit 1; }
    python3 - "$app" "$extension" "$broadcast_group" "$mode" <<'PYTHON'
import datetime, plistlib, re, subprocess, sys
from pathlib import Path

app_path, extension_path = (Path(path).absolute() for path in sys.argv[1:3])
group, mode = sys.argv[3:]
app = plistlib.loads((app_path / "Info.plist").read_bytes())
extension = plistlib.loads((extension_path / "Info.plist").read_bytes())
if any(info.get("QuietDeskBroadcastGroup") != group for info in (app, extension)):
    raise SystemExit("主应用或扩展的 QuietDeskBroadcastGroup 与请求值不符")
if (
    extension["CFBundleIdentifier"] != app["CFBundleIdentifier"] + ".broadcast"
    or not extension.get("CFBundleName")
    or any(app[key] != extension[key] for key in ("CFBundleVersion", "CFBundleShortVersionString"))
    or extension["NSExtension"]["NSExtensionPointIdentifier"] != "com.apple.broadcast-services-upload"
    or extension["NSExtension"]["RPBroadcastProcessMode"] != "RPBroadcastProcessModeSampleBuffer"
):
    raise SystemExit("Invalid ReplayKit broadcast extension metadata")

def run(*args):
    return subprocess.run(args, check=True, stdin=subprocess.DEVNULL, capture_output=True).stdout

def signed_team(bundle, info, label):
    try:
        signed = plistlib.loads(run("codesign", "--display", "--entitlements", "-", "--xml", bundle))
        profile = plistlib.loads(run("security", "cms", "-D", "-i", bundle / "embedded.mobileprovision"))
        allowed = profile["Entitlements"]
        team = signed["com.apple.developer.team-identifier"]
        identifier = signed["application-identifier"]
        if (not re.fullmatch(r"[A-Z0-9]{10}", team) or profile["TeamIdentifier"] != [team]
                or allowed["com.apple.developer.team-identifier"] != team
                or identifier != allowed["application-identifier"] or identifier.partition(".")[2] != info["CFBundleIdentifier"]
                or profile["ExpirationDate"] <= datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)):
            raise SystemExit(f"{label}的团队、App ID 或描述文件有效期不符")
        for source in (signed, allowed):
            groups = source.get("com.apple.security.application-groups")
            if not isinstance(groups, list) or group not in groups:
                raise SystemExit(f"{label}的签名和描述文件必须同时包含指定 App Group")
        run("codesign", "--verify", "--strict", "-R", f'=anchor apple generic and certificate leaf[subject.OU] = "{team}"', bundle)
        return team
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, AttributeError, plistlib.InvalidFileException):
        raise SystemExit(f"{label}签名验证失败，或无法读取有效的签名权限与嵌入描述文件") from None

if mode == "verify-broadcast":
    if signed_team(app_path, app, "主应用") != signed_team(extension_path, extension, "广播扩展"):
        raise SystemExit("主应用与广播扩展的签名团队不一致")
    print("广播签名与 App Group 静态检查通过，仍需真机验证共享容器和收帧")
elif group:
    print("广播 App Group 元数据匹配，未验证签名、描述文件或真机广播能力")
PYTHON
}

if [[ "$mode" == "verify-broadcast" ]]; then
    verify_broadcast_extension "$2"
    exit 0
fi

cd "$(dirname "$0")/.."
python3 scripts/check-wire-registry.py

if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
    if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
        export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
    else
        echo "未找到 iOS SDK（需要安装 Xcode.app）" >&2
        exit 1
    fi
fi

version="${QUIETDESK_VERSION:-$(python3 scripts/version.py current | sed -n '1p')}"
build="${QUIETDESK_BUILD_NUMBER:-$(python3 scripts/version.py current | sed -n '2p')}"
derived="${QUIETDESK_IOS_BUILD_DIR:-$PWD/work/ios-build}"
output="${QUIETDESK_IOS_DIST_DIR:-$PWD/outputs/ios}"
mkdir -p "$derived" "$output"

if [[ "$mode" == "all" || "$mode" == "simulator" ]]; then
    QUIETDESK_IOS_BUILD_DIR="$derived" ./scripts/build-account-helper-mobile.sh ios-sim
    sim_account_lib="$derived/account-helper/sim/libquietdesk_account_helper.a"
    xcodebuild -quiet -jobs 2 -project ios/QuietDeskMobile.xcodeproj \
        -scheme QuietDeskMobile \
        -configuration Debug \
        -sdk iphonesimulator \
        -destination 'generic/platform=iOS Simulator' \
        -derivedDataPath "$derived/sim" \
        MARKETING_VERSION="$version" \
        CURRENT_PROJECT_VERSION="$build" \
        QUIETDESK_ACCOUNT_SERVER="${QUIETDESK_ACCOUNT_SERVER:-}" \
        QUIETDESK_BROADCAST_GROUP="$broadcast_group" \
        SWIFT_INCLUDE_PATHS="$PWD/ios/QuietDeskAccountHelper" \
        OTHER_LDFLAGS="\$(inherited) $sim_account_lib -framework Security -framework CoreFoundation -lresolv" \
        CODE_SIGNING_ALLOWED=NO \
        CODE_SIGNING_REQUIRED=NO \
        CODE_SIGN_IDENTITY="" \
        build
    sim_app="$derived/sim/Build/Products/Debug-iphonesimulator/QuietDeskMobile.app"
    [[ -f "$sim_app/QuietDeskMobile" ]] || { echo "Simulator binary missing" >&2; exit 1; }
    plutil -lint "$sim_app/Info.plist" >/dev/null
    verify_broadcast_extension "$sim_app"
    echo "iOS Simulator build verified: $sim_app"
fi

if [[ "$mode" == "all" || "$mode" == "ipa" ]]; then
    QUIETDESK_IOS_BUILD_DIR="$derived" ./scripts/build-account-helper-mobile.sh ios-device
    dev_account_lib="$derived/account-helper/device/libquietdesk_account_helper.a"
    xcodebuild -quiet -jobs 2 -project ios/QuietDeskMobile.xcodeproj \
        -scheme QuietDeskMobile \
        -configuration Release \
        -sdk iphoneos \
        -destination 'generic/platform=iOS' \
        -derivedDataPath "$derived/device" \
        ARCHS=arm64 \
        ONLY_ACTIVE_ARCH=NO \
        MARKETING_VERSION="$version" \
        CURRENT_PROJECT_VERSION="$build" \
        QUIETDESK_ACCOUNT_SERVER="${QUIETDESK_ACCOUNT_SERVER:-}" \
        QUIETDESK_BROADCAST_GROUP="$broadcast_group" \
        SWIFT_INCLUDE_PATHS="$PWD/ios/QuietDeskAccountHelper" \
        OTHER_LDFLAGS="\$(inherited) $dev_account_lib -framework Security -framework CoreFoundation -lresolv" \
        CODE_SIGNING_ALLOWED=NO \
        CODE_SIGNING_REQUIRED=NO \
        CODE_SIGN_IDENTITY="" \
        build

    device_app="$derived/device/Build/Products/Release-iphoneos/QuietDeskMobile.app"
    binary="$device_app/QuietDeskMobile"
    [[ -f "$binary" ]] || { echo "iOS device binary missing" >&2; exit 1; }
    [[ "$(xcrun lipo -archs "$binary")" == "arm64" ]] || { echo "Unexpected iOS archs" >&2; exit 1; }

    verify_broadcast_extension "$device_app"
    extension="$device_app/PlugIns/QuietDeskBroadcast.appex"
    [[ "$(xcrun lipo -archs "$extension/QuietDeskBroadcast")" == "arm64" ]] || { echo "Unexpected extension archs" >&2; exit 1; }

    # Audit zero restricted/paid entitlements so free Apple ID sideloading (AltStore/SideStore/Sideloadly/TrollStore) works.
    entitlements="$(
        codesign -d --entitlements :- "$device_app" 2>/dev/null || true
        codesign -d --entitlements :- "$extension" 2>/dev/null || true
    )"
    for forbidden in "com.apple.developer.networking.networkextension" \
                     "com.apple.developer.networking.multicast" \
                     "com.apple.security.application-groups" \
                     "aps-environment"; do
        if grep -Fq "$forbidden" <<< "$entitlements"; then
            echo "Forbidden restricted entitlement found in unsigned iOS app: $forbidden" >&2
            exit 1
        fi
    done

    cp Resources/AccountHelper-Licenses.txt "$device_app/AccountHelper-Licenses.txt"
    plutil -lint "$device_app/Info.plist" >/dev/null
    python3 - "$device_app/Info.plist" "Resources/update-feed.json" <<'PY'
import json, plistlib, sys
with open(sys.argv[1], "rb") as f:
    plist = plistlib.load(f)
with open(sys.argv[2], "r", encoding="utf-8") as f:
    feed = json.load(f)
if plist.get("QuietDeskUpdatePublicKeys") != feed.get("publicKeys"):
    raise SystemExit("iOS Info.plist QuietDeskUpdatePublicKeys out of sync with Resources/update-feed.json")
PY

    ipa="$output/QuietDesk-$version-iOS-unsigned.ipa"
    staging="$(mktemp -d "$derived/ipa-stage.XXXXXX")"
    trap 'rm -rf "$staging"' EXIT
    mkdir -p "$staging/Payload"
    cp -R "$device_app" "$staging/Payload/QuietDeskMobile.app"
    rm -f "$ipa"
    (cd "$staging" && zip -qry -X "$ipa" Payload)
    unzip -tq "$ipa" >/dev/null
    (
        cd "$output"
        shasum -a 256 "QuietDesk-$version-iOS-unsigned.ipa" | tee "SHA256SUMS-$version-iOS.txt"
    )

    if [[ -n "${QUIETDESK_UPDATE_SIGNING_KEY:-}" ]]; then
        repo="${QUIETDESK_REPOSITORY:-nXiaoK/QuietDesk}"
        rev="$(git rev-parse HEAD 2>/dev/null || true)"
        tool_scratch="$derived/update-tool"
        mkdir -p "$tool_scratch/ModuleCache"
        CLANG_MODULE_CACHE_PATH="$tool_scratch/ModuleCache" \
        SWIFTPM_MODULECACHE_OVERRIDE="$tool_scratch/ModuleCache" \
            swift run --scratch-path "$tool_scratch" --disable-sandbox QuietDeskUpdateTool sign-ios \
            --version "$version" \
            --build "$build" \
            --revision "$rev" \
            --tag "v$version" \
            --repository "$repo" \
            --ipa "$ipa" \
            --out "$output/QuietDesk-ios-update.json"
        CLANG_MODULE_CACHE_PATH="$tool_scratch/ModuleCache" \
        SWIFTPM_MODULECACHE_OVERRIDE="$tool_scratch/ModuleCache" \
            swift run --scratch-path "$tool_scratch" --disable-sandbox QuietDeskUpdateTool verify-ios \
            --version "$version" \
            --build "$build" \
            --revision "$rev" \
            --repository "$repo" \
            --ipa "$ipa" \
            --manifest "$output/QuietDesk-ios-update.json"
    fi
fi
