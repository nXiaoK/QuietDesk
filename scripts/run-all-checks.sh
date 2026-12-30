#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
check_root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/all-checks}"
export QUIETDESK_CHECK_BUILD_DIR="$check_root"
export CLANG_MODULE_CACHE_PATH="$check_root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH"

python3 -m unittest discover -s scripts/tests -p 'test_*.py' -v
go -C account-helper test -mod=readonly ./...
./scripts/run-account-go-checks.sh
swift_build=(swift build --scratch-path "$check_root" --disable-sandbox --cache-path "$check_root/cache" \
    --config-path "$check_root/configuration" --security-path "$check_root/security")
"${swift_build[@]}" --product QuietDesk
"${swift_build[@]}" --product QuietDeskChecks
build_directory="$("${swift_build[@]}" --show-bin-path)"
"$build_directory/QuietDeskChecks"
QUIETDESK_DIAGNOSTIC_CHECK_DIR="${QUIETDESK_DIAGNOSTIC_CHECK_DIR:-$check_root/diagnostic-export}" \
    QUIETDESK_DIAGNOSTIC_EVIDENCE_DIR="${QUIETDESK_DIAGNOSTIC_EVIDENCE_DIR:-$check_root/diagnostic-evidence}" \
    ./scripts/run-diagnostic-export-checks.sh
for script in app file-result connection-entry apple-device-directory session-tools connection-recovery input caps-lock video session-quality cursor privacy-cursor session-data apple-session-extension mac-session-tools mac-session-camera mac-session-pdf-print mobile-session-tools host-session-lifecycle session-termination connection-startup capture-lifecycle host-power multi-session remote-desktop-actions session-effects unlock text-typing traffic log credential permission permission-next-step media-transport media-session media-blackhole media-impairment port-mapping file-transfer update; do
    "./scripts/run-$script-checks.sh"
done
./scripts/run-update-controller-checks.sh
./scripts/run-account-exchange-checks.sh
./scripts/run-relay-server-checks.sh
./scripts/run-relay-certificate-checks.sh
./scripts/run-relay-connection-checks.sh
for relay_mode in normal --udp-blocked --ipv6-udp --private-udp-port --mixed --mixed-blocked; do
    if [[ "$relay_mode" == normal ]]; then ./scripts/run-relay-client-checks.sh
    else ./scripts/run-relay-client-checks.sh "$relay_mode"; fi
done
