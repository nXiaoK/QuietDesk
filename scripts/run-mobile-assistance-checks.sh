#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

mode="${1:-apple}"
case "$mode" in
    apple|android) ;;
    *) echo "Usage: $0 [apple|android]" >&2; exit 2 ;;
esac

check_root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/mobile-assistance-checks}"
export CARGO_TARGET_DIR="${QUIETDESK_WINDOWS_TARGET_DIR:-$PWD/work/windows-build/target}"
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}"
export GOMAXPROCS="${GOMAXPROCS:-2}"
mkdir -p "$CARGO_TARGET_DIR" "$check_root/tmp"
export TMPDIR="$check_root/tmp"
export PATH="$(bash scripts/windows-cmake.sh):$PATH"
(cd windows && cargo build --locked -p quietdesk-probe)
export QUIETDESK_ASSIST_TEST_HOST="$CARGO_TARGET_DIR/debug/quietdesk-probe"
go_test=(go -C server test -p 2 ./e2e -run '^TestTemporaryAssistMobileViewer$' -count=1 -v)
if [[ "$mode" == "android" ]]; then
    QUIETDESK_ASSIST_ANDROID_UI=1 QUIETDESK_ASSIST_MOBILE_VIEWER="$PWD/AppChecks/AndroidAssistanceUI.py" "${go_test[@]}"
    exit
fi

./scripts/build-tailnet-mobile.sh macos "$check_root"
swift_build=(swift build --jobs 2 --scratch-path "${QUIETDESK_ASSIST_SWIFT_DIR:-$check_root/swift}")
"${swift_build[@]}" --target QuietDeskCore
build_directory="$("${swift_build[@]}" --show-bin-path)"
core_objects=("$build_directory"/QuietDeskCore.build/*.swift.o)
swiftc -j 2 -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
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
        ios/QuietDeskMobile/MobileAssistance.swift \
        AppChecks/MobileAssistanceChecks.swift -o "$check_root/MobileAssistanceChecks"
export QUIETDESK_ASSIST_GO_DYLIB="$check_root/libquietdesk_tailnet.dylib"
export QUIETDESK_ASSIST_MOBILE_VIEWER="$check_root/MobileAssistanceChecks"
"${go_test[@]}"
