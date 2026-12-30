#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/rwp38/build}"
mkdir -p "$root"
root="$(cd "$root" && pwd)"
swift_build=(swift build --jobs 2 --scratch-path "$root" --disable-sandbox)
"${swift_build[@]}" --target QuietDeskCore
bin="$("${swift_build[@]}" --show-bin-path)"
swiftc -j 2 -parse-as-library -target "$(uname -m)-apple-macosx14.0" -I "$bin/Modules" \
    "$bin"/QuietDeskCore.build/*.swift.o Sources/QuietDesk/{MacInteractiveTerminal,DiagnosticLog,AppDataLocation}.swift \
    AppChecks/MacInteractiveTerminalChecks.swift -o "$root/MacInteractiveTerminalChecks"

repo="$PWD"
GOMAXPROCS=2 go -C account build -p 2 -mod=readonly -o "$root/TerminalSSHFixture" "$repo/AppChecks/fixtures/terminal-ssh.go"
fixture="$(mktemp -d "$root/fixtures.XXXXXX")"
server_pid=
cleanup() {
    if [[ -n "$server_pid" ]]; then kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; fi
    for log in "$fixture"/*.log; do
        if [[ -f "$log" ]]; then cp "$log" "$root/terminal-fixture-${log##*/}"; fi
    done
    rm -rf "$fixture"
}
trap cleanup EXIT
ssh-keygen -q -t ed25519 -N "" -f "$fixture/identity"
touch "$fixture/empty-hosts"
"$root/TerminalSSHFixture" "$fixture/identity.pub" "$fixture/known_hosts" > "$fixture/server.log" &
server_pid=$!
for _ in {1..100}; do
    if [[ -s "$fixture/server.log" ]]; then break; fi
    kill -0 "$server_pid"
    sleep 0.05
done
"$root/MacInteractiveTerminalChecks" "$fixture" "$repo/AppChecks/fixtures/terminal-client.py" "$(head -n 1 "$fixture/server.log")"
