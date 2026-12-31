#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/metal-viewer-checks}"
mkdir -p "$root/ModuleCache"
swiftc -O -parse-as-library -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$root/ModuleCache" \
    Sources/QuietDesk/MetalVideoRenderer.swift AppChecks/MetalVideoChecks.swift -o "$root/MetalVideoChecks"
"$root/MetalVideoChecks"
bash scripts/run-input-checks.sh --metal-video "$@"
