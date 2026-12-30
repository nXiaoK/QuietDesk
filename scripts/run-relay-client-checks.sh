#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-}" in
    ""|--udp-blocked|--ipv6-udp|--private-udp-port|--mixed|--mixed-blocked|--build-only) ;;
    *) echo "Unsupported relay check mode" >&2; exit 2 ;;
esac
check_root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/relay-client-checks}"
export CLANG_MODULE_CACHE_PATH="$check_root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
export GOCACHE="${QUIETDESK_RELAY_GO_CACHE:-$PWD/work/relay-build/go-cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$GOCACHE"
swift_build=(swift build --scratch-path "$check_root" --disable-sandbox --cache-path "$check_root/cache" \
    --config-path "$check_root/configuration" --security-path "$check_root/security")
"${swift_build[@]}" --target QuietDeskCore
build_directory="$("${swift_build[@]}" --show-bin-path)"
core_objects=("$build_directory"/QuietDeskCore.build/*.swift.o)
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" AppChecks/RelayInteropChecks.swift AppChecks/RelayOpaqueProxy.swift -o "$build_directory/RelayInteropChecks"
if [[ "${1:-}" == "--build-only" ]]; then exit 0; fi
fixture_directory="$(mktemp -d "$check_root/relay-fixture.XXXXXX")"
fixture_directory="$(cd "$fixture_directory" && pwd)"
openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 1 -subj '/CN=QuietDesk alternate synthetic node' \
    -addext 'subjectAltName=IP:127.0.0.1' -addext 'extendedKeyUsage=serverAuth' \
    -keyout "$fixture_directory/alternate.key" -out "$fixture_directory/alternate.pem" > /dev/null 2> "$fixture_directory/openssl.log"
openssl x509 -in "$fixture_directory/alternate.pem" -outform DER -out "$fixture_directory/alternate.der"
blocked=0
private_port=0
ipv6_udp=0
if [[ "${1:-}" == "--udp-blocked" || "${1:-}" == "--mixed-blocked" ]]; then blocked=1; fi
if [[ "${1:-}" == "--ipv6-udp" ]]; then ipv6_udp=1; fi
if [[ "${1:-}" == "--private-udp-port" ]]; then private_port=1; fi
(cd relay && QUIETDESK_RELAY_FIXTURE_DIR="$fixture_directory" QUIETDESK_RELAY_FIXTURE_BLOCK_UDP="$blocked" QUIETDESK_RELAY_FIXTURE_PRIVATE_UDP_PORT="$private_port" QUIETDESK_RELAY_FIXTURE_IPV6_UDP="$ipv6_udp" go test -run '^TestNativeInteropFixture$' -count=1 -timeout=180s -v .) > "$fixture_directory/node.log" 2>&1 &
fixture_pid=$!
cleanup() { touch "$fixture_directory/finish"; wait "$fixture_pid" || true; }
trap cleanup EXIT
for ((attempt=0; attempt<200; attempt++)); do
    if [[ -f "$fixture_directory/fixture.json" ]]; then break; fi
    if ! kill -0 "$fixture_pid" 2>/dev/null; then cat "$fixture_directory/node.log"; exit 1; fi
    sleep 0.1
done
[[ -f "$fixture_directory/fixture.json" ]]
"$build_directory/RelayInteropChecks" "$fixture_directory" "${1:-}"
