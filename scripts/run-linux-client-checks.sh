#!/bin/bash
# Exercise the installed client against a disposable, local account service.
set -euo pipefail
cd "$(dirname "$0")/.."
client="${1:-$(command -v quietdesk || true)}"
if [[ -z "$client" || ! -x "$client" ]]; then
    echo "Usage: $0 [/absolute/path/to/quietdesk]" >&2
    exit 2
fi

export GOMAXPROCS=2
export GOFLAGS="${GOFLAGS:+$GOFLAGS }-p=2"
mkdir -p work
check_root="$(mktemp -d "$PWD/work/linux-client-check.XXXXXXXX")"
source scripts/mobile-account-fixture.sh
cleanup() {
    stop_mobile_account_fixture
    rm -rf -- "$check_root"
}
trap cleanup EXIT
export XDG_STATE_HOME="$check_root/client"

"$client" --version
"$client" --help >/dev/null
start_mobile_account_fixture "$check_root"
if "$client" account server "$QUIETDESK_MOBILE_ACCOUNT_URL" >"$check_root/unpinned.log" 2>&1; then
    echo "Accepted a private certificate without its fingerprint" >&2
    exit 1
fi
grep -F "$QUIETDESK_MOBILE_ACCOUNT_FINGERPRINT" "$check_root/unpinned.log" >/dev/null
"$client" account server "$QUIETDESK_MOBILE_ACCOUNT_URL" "$QUIETDESK_MOBILE_ACCOUNT_FINGERPRINT"
if printf 'incorrect synthetic password\n' | "$client" account login "$QUIETDESK_MOBILE_ACCOUNT_USERNAME"; then
    echo "Accepted an incorrect password" >&2
    exit 1
fi
printf '%s\n' "$QUIETDESK_MOBILE_ACCOUNT_PASSWORD" | "$client" account login "$QUIETDESK_MOBILE_ACCOUNT_USERNAME"
"$client" account status | python3 -c '
import json, os, sys
status = json.load(sys.stdin)
assert status["phase"] == "loggedIn", status
assert status["account"]["username"] == os.environ["QUIETDESK_MOBILE_ACCOUNT_USERNAME"], status
assert 100_000_000 <= status["device"]["nid"] <= 999_999_999, status
'
observe_reports() {
    "$client" account telemetry "$@" status | python3 -c '
import json, sys
state = json.loads(sys.stdin.readline())
assert state["supported"] is True
print("on" if state["enabled"] else "off")
'
}
[[ "$(observe_reports connections)" == off ]]
if "$client" account telemetry connections on https://wrong.example; then
    echo "Accepted consent for a different origin" >&2
    exit 1
fi
"$client" account telemetry connections on "$QUIETDESK_MOBILE_ACCOUNT_URL"
[[ "$(observe_reports connections)" == on && "$(observe_reports)" == off ]]
[[ -f "$XDG_STATE_HOME/quietdesk/connection-reports.enabled" ]]
"$client" account telemetry connections off
[[ "$(observe_reports connections)" == off && ! -e "$XDG_STATE_HOME/quietdesk/connection-reports.enabled" ]]
"$client" account telemetry connections on "$QUIETDESK_MOBILE_ACCOUNT_URL"
"$client" account logout
[[ ! -e "$XDG_STATE_HOME/quietdesk/connection-reports.enabled" ]]
"$client" account status | python3 -c '
import json, sys
status = json.load(sys.stdin)
assert status["phase"] == "loggedOut" and status["account"] is None, status
'
echo 'Account fixture checks passed'
