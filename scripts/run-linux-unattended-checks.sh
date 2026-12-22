#!/bin/bash
# Checks that the unattended service admits a device of its own account that offers the unattended
# password to an X display with no approval, turns away one that does not, and reaches the
# display through the cookie file it was pointed at.
set -euo pipefail
cd "$(dirname "$0")/.."

client="${1:?Usage: $0 /path/to/quietdesk}"
for tool in Xvfb xauth openssl go curl; do
    command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 2; }
done

mkdir -p work
work="$(mktemp -d "$PWD/work/linux-unattended-check.XXXXXXXX")"
pids=()
source scripts/mobile-account-fixture.sh
cleanup() {
    for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
    stop_mobile_account_fixture
    wait 2>/dev/null || true
    rm -rf -- "$work"
}
trap cleanup EXIT

display=":$((200 + RANDOM % 300))"
xauth -f "$work/cookie" add "$display" . "$(openssl rand -hex 16)"
xauth -f "$work/other" add "$display" . "$(openssl rand -hex 16)"
Xvfb "$display" -auth "$work/cookie" -screen 0 1280x720x24 -nolisten tcp >"$work/xvfb.log" 2>&1 &
pids+=($!)
for _ in $(seq 50); do
    [[ -S "/tmp/.X11-unix/X${display#:}" ]] && break
    sleep 0.1
done
[[ -S "/tmp/.X11-unix/X${display#:}" ]] || { cat "$work/xvfb.log" >&2; echo "Xvfb did not start" >&2; exit 1; }

start_mobile_account_fixture "$work"
pin=246810
sign_in() { # the client command that reaches an account
    "$@" server "$QUIETDESK_MOBILE_ACCOUNT_URL" "$QUIETDESK_MOBILE_ACCOUNT_FINGERPRINT" >/dev/null
    printf '%s\n' "$QUIETDESK_MOBILE_ACCOUNT_PASSWORD" | "$@" login "$QUIETDESK_MOBILE_ACCOUNT_USERNAME"
}
viewer() { XDG_STATE_HOME="$work/viewer" "$client" account "$@"; }
host() { # state directory, unattended arguments
    env -u DISPLAY QUIETDESK_UNATTENDED_DIR="$1" "$client" unattended "${@:2}"
}
serve() { # state directory, port, cookie file; leaves the device's UUID in the directory
    install -d -m 0700 "$1"
    if host "$1" password </dev/null >/dev/null 2>&1; then
        echo "A password was saved without an account" >&2
        exit 1
    fi
    sign_in host "$1" account >&2
    if [[ "$1" == "$work/right" ]]; then
        host "$1" account telemetry connections on "$QUIETDESK_MOBILE_ACCOUNT_URL"
    fi
    if printf '12345\n' | host "$1" password >/dev/null 2>&1; then
        echo "A five-digit password was accepted" >&2
        exit 1
    fi
    printf '%s\n' "$pin" | host "$1" password >&2
    if grep -q "$pin" "$1/password.json"; then
        echo "The password was stored in the clear" >&2
        exit 1
    fi
    [[ "$(stat -c %a "$1/password.json")" == 600 ]]
    printf '0.0.0.0:%s\n' "$2" > "$1/bind"
    host "$1" account status | python3 -c 'import json, sys; print(json.load(sys.stdin)["device"]["uuid"])' > "$1/uuid"
    env -u DISPLAY QUIETDESK_UNATTENDED_DIR="$1" QUIETDESK_UNATTENDED_DISPLAY="$display" XAUTHORITY="$3" \
        "$client" unattended run >"$1/log" 2>&1 &
    pids+=($!)
    for _ in $(seq 100); do
        grep -q '本机可被同账号设备连接' "$1/log" && return
        sleep 0.1
    done
    cat "$1/log" >&2
    echo "The unattended service did not start" >&2
    exit 1
}
# The host admits three exchanges from one address in ten seconds.
probe() { sleep 4; printf '%s\n' "$2" | XDG_STATE_HOME="$work/viewer" timeout 60 "$client" account probe "$1"; }

sign_in viewer
port=$((20000 + RANDOM % 20000))
serve "$work/right" "$port" "$work/cookie"
right="$(<"$work/right/uuid")"

# Without the password the host says it wants one, once the account lists it as reachable.
for attempt in $(seq 15); do
    refusal="$(probe "$right" '' 2>&1 >/dev/null)" && { echo "Admitted without a password" >&2; exit 1; }
    [[ "$refusal" == *需要无人值守密码* ]] && break
done
[[ "$refusal" == *需要无人值守密码* ]] || { cat "$work/right/log" >&2; echo "No password request: $refusal" >&2; exit 1; }

refusal="$(probe "$right" 135790 2>&1 >/dev/null)" && { echo "A wrong password was accepted" >&2; exit 1; }
[[ "$refusal" == *无人值守密码不正确* ]] || { echo "Unexpected refusal: $refusal" >&2; exit 1; }

# Two connections in a row: the password stays valid and nobody approves either of them.
for attempt in 1 2; do
    hello="$(probe "$right" "$pin")" || { cat "$work/right/log" >&2; echo "Probe $attempt failed" >&2; exit 1; }
    python3 - "$hello" <<'PY'
import json, sys
hello = json.loads(sys.argv[1])
assert hello["name"], hello
assert (hello["width"], hello["height"]) == (1280, 720), hello
PY
done

serve "$work/wrong" "$((port + 1))" "$work/other"
wrong="$(<"$work/wrong/uuid")"
for attempt in $(seq 8); do
    if probe "$wrong" "$pin" >/dev/null 2>"$work/wrong/probe.log"; then
        echo "The display opened without its cookie" >&2
        exit 1
    fi
    # The password was right, so the viewer got as far as the display.
    grep -q '无法连接当前 X11 显示' "$work/wrong/log" && break
done
grep -q '无法连接当前 X11 显示' "$work/wrong/log" || {
    cat "$work/wrong/log" "$work/wrong/probe.log" >&2
    echo "The viewer never reached the display without its cookie" >&2
    exit 1
}
python3 - "$fixture_root/data/quietdesk.db" "$right" <<'REPORTS_PY'
import json, sqlite3, sys
from pathlib import Path
with sqlite3.connect(Path(sys.argv[1]).resolve().as_uri() + "?mode=ro", uri=True) as db:
    reports = db.execute("SELECT device_uuid, payload FROM connection_reports").fetchall()
assert len(reports) == 2, len(reports)
for device, payload in reports:
    report = json.loads(payload)
    assert device == sys.argv[2] and report["role"] == "host" and report["entry"] == "unattended"
    assert report["result"] not in ("connecting", "connected") and report["controlRoute"] == "direct"
print("PASS Linux unattended reporting only from the opted-in host")
REPORTS_PY
echo "Linux unattended checks passed: $hello"
