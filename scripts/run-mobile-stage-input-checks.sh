#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/mobile-stage-input-checks}"
mkdir -p "$root/ModuleCache"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$root/ModuleCache" \
    ios/QuietDeskMobile/MobileInputMapper.swift AppChecks/MobileStageInputChecks.swift -o "$root/MobileStageInputChecks"
"$root/MobileStageInputChecks"
