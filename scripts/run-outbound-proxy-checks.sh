#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
check_root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/outbound-proxy-checks}"
mkdir -p "$check_root"
fixture="$(mktemp -d "$check_root/check.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
umask 077
swiftc -target "$(uname -m)-apple-macos14.0" -j 2 \
    Sources/QuietDeskCore/OutboundProxy.swift Sources/QuietDeskCore/OutboundProxyFramer.swift \
    AppChecks/OutboundProxyChecks.swift -o "$fixture/native-proxy-check"
"$fixture/native-proxy-check" --fallback-policy
python3 scripts/tests/outbound-proxy-fixture.py "$fixture/native-proxy-check" "$@"
