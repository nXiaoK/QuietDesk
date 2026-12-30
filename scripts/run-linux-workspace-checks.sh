#!/usr/bin/env bash
# Run a packaged Linux frontend in a private desktop and account directory.
set -euo pipefail
client="$(realpath "${1:?Pass the unpacked quietdesk executable}")"
test -x "$client"
test -x "$(dirname "$client")/../lib/quietdesk/QuietDeskWorkspace"
mkdir -p work
root="$(mktemp -d "$PWD/work/linux-workspace.XXXXXXXX")"
trap 'rm -rf -- "$root"' EXIT
export HOME="$root" XDG_STATE_HOME="$root/state" XDG_CACHE_HOME="$root/cache"
export XDG_CONFIG_HOME="$root/config" XDG_RUNTIME_DIR="$root/runtime"
install -d -m 700 "$XDG_RUNTIME_DIR"
unset WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS
export GDK_BACKEND=x11 XDG_SESSION_TYPE=x11 LIBGL_ALWAYS_SOFTWARE=1 WEBKIT_DISABLE_DMABUF_RENDERER=1
timeout 55 dbus-run-session -- xvfb-run -a -s '-screen 0 1440x900x24 -nolisten tcp' bash -se -- "$client" <<'SESSION'
set -euo pipefail
openbox >/dev/null 2>&1 &
manager=$!
"$1" workbench &
pid=$!
trap 'kill "$pid" "$manager" 2>/dev/null || true' EXIT
window="$(timeout 30 xdotool search --sync --onlyvisible --name '^QuietDesk$' | head -1)"
# A visible Tauri window requires both an initial snapshot and the ready event.
test -n "$window"
"$1" workbench
test "$(xdotool search --onlyvisible --name '^QuietDesk$' | wc -l)" -eq 1
xdotool windowactivate --sync "$window" key --clearmodifiers ctrl+comma
sleep .5
kill -TERM "$pid"
wait "$pid"
trap - EXIT
kill "$manager" || true
wait "$manager" || true
"$1" account status | python3 -c 'import json,sys; assert json.load(sys.stdin)["phase"]=="loggedOut"'
echo 'Linux workspace handshake, reactivation, exit and account lock release passed'
SESSION
