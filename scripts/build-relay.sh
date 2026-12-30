#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../relay"
relay_output="${QUIETDESK_RELAY_DIST_DIR:-$PWD/../outputs/relay}"
relay_version="${QUIETDESK_VERSION:-}"
if [[ -z "$relay_version" ]]; then
    relay_version="$(python3 -c 'import json; print(json.load(open("../version.json"))["version"])')"
fi
export GOCACHE="${QUIETDESK_RELAY_GO_CACHE:-$PWD/../work/relay-build/go-cache}"
mkdir -p "$relay_output" "$GOCACHE"
for relay_os in linux darwin windows; do
    suffix=""
    if [[ "$relay_os" == windows ]]; then suffix=".exe"; fi
    for relay_arch in amd64 arm64; do
        CGO_ENABLED=0 GOOS="$relay_os" GOARCH="$relay_arch" go build -mod=readonly -trimpath -buildvcs=false \
            -ldflags "-X quietdesk/relay.ServerVersion=$relay_version" \
            -o "$relay_output/quietdesk-relay-$relay_os-$relay_arch$suffix" ./cmd/quietdesk-relay
    done
done
cp README.md quietdesk-relay.service ../LICENSE "$relay_output/"
QUIETDESK_VERSION="$relay_version" python3 ../scripts/package-relay.py "$relay_output"
