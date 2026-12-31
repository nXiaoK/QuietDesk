#!/bin/bash
# Local-only experimental endpoints. No product target links this Go module.
set -euo pipefail
cd "$(dirname "$0")/.."
root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/media-path-lab}"
mkdir -p "$root/ModuleCache"
root="$(cd "$root" && pwd -P)"
export CLANG_MODULE_CACHE_PATH="$root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
go -C AppChecks/MediaPathLab test -mod=readonly -timeout 60s ./...
go -C AppChecks/MediaPathLab build -trimpath -buildvcs=false -mod=readonly -o "$root/rtc-video" .
build=(swift build --jobs 3 --scratch-path "$root" --disable-sandbox --cache-path "$root/cache" \
    --config-path "$root/configuration" --security-path "$root/security")
"${build[@]}" --target QuietDeskCore
bin="$("${build[@]}" --show-bin-path)"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$bin/ModuleCache" -I "$bin/Modules" \
    "$bin"/QuietDeskCore.build/*.swift.o AppChecks/RelayOpaqueProxy.swift AppChecks/MediaFixturePort.swift \
    AppChecks/MediaPathLab/*.swift -o "$root/MediaPathLab"
"$root/MediaPathLab" "$root/rtc-video" "${1:-3}" "${2:-1}"
