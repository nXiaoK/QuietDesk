#!/bin/bash
# Checks the installed unattended service on a disposable Ubuntu machine: it installs the package
# and GDM, signs the service in to a throwaway account, sets the unattended password, and expects
# a device of that account to reach GDM's login screen with nobody signed in or approving.
# It changes the machine it runs on (packages, GDM, an enabled system service), so it only runs
# where QUIETDESK_DISPOSABLE_MACHINE=1 says that is acceptable.
set -euo pipefail
cd "$(dirname "$0")/.."

package="${1:?Usage: $0 /path/to/quietdesk-client.deb}"
[[ "${QUIETDESK_DISPOSABLE_MACHINE:-}" == 1 ]] || { echo "Set QUIETDESK_DISPOSABLE_MACHINE=1 on a throwaway machine" >&2; exit 2; }
[[ "$(id -u)" != 0 ]] || { echo "Run as an ordinary user with sudo" >&2; exit 2; }

mkdir -p work
work="$(mktemp -d "$PWD/work/linux-unattended-system.XXXXXXXX")"
source scripts/mobile-account-fixture.sh
report() {
    status=$?
    if [[ $status != 0 ]]; then
        {
            loginctl list-sessions || true
            loginctl seat-status seat0 || true
            sudo journalctl -b -u quietdesk-unattended.service -u gdm.service --no-pager | tail -80 || true
        } >&2
    fi
    stop_mobile_account_fixture
    rm -rf -- "$work"
    exit "$status"
}
trap report EXIT

export DEBIAN_FRONTEND=noninteractive
sudo -E apt-get install -y --no-install-recommends gdm3 gnome-shell gnome-session-bin \
    xserver-xorg-core xserver-xorg-video-dummy xserver-xorg-input-libinput dbus-x11 >/dev/null
sudo systemctl stop gdm.service
# A screen for a machine with no display adapter.
sudo install -d /etc/X11/xorg.conf.d
sudo tee /etc/X11/xorg.conf.d/10-quietdesk-check.conf >/dev/null <<'XORG'
Section "Device"
    Identifier "check"
    Driver "dummy"
    VideoRam 32768
EndSection
Section "Monitor"
    Identifier "check"
    HorizSync 5-200
    VertRefresh 5-200
    Modeline "1280x720" 74.48 1280 1336 1472 1664 720 721 724 746
EndSection
Section "Screen"
    Identifier "check"
    Device "check"
    Monitor "check"
    DefaultDepth 24
    SubSection "Display"
        Depth 24
        Modes "1280x720"
    EndSubSection
EndSection
XORG
sudo -E apt-get install -y "$package" >/dev/null
if systemctl --quiet is-enabled quietdesk-unattended.service; then
    echo "The package enabled unattended sharing by itself" >&2
    exit 1
fi

start_mobile_account_fixture "$work"
pin=246810
sign_in() { # the client command that reaches an account
    "$@" server "$QUIETDESK_MOBILE_ACCOUNT_URL" "$QUIETDESK_MOBILE_ACCOUNT_FINGERPRINT" >/dev/null
    printf '%s\n' "$QUIETDESK_MOBILE_ACCOUNT_PASSWORD" | "$@" login "$QUIETDESK_MOBILE_ACCOUNT_USERNAME"
}
viewer() { XDG_STATE_HOME="$work/viewer" quietdesk account "$@"; }
# The host admits three exchanges from one address in ten seconds.
probe() { sleep 4; printf '%s\n' "$1" | XDG_STATE_HOME="$work/viewer" timeout 60 quietdesk account probe "$host"; }

sign_in viewer
if printf '%s\n' "$pin" | sudo quietdesk unattended enable --x11 >/dev/null 2>&1; then
    echo "Unattended sharing was enabled without an account" >&2
    exit 1
fi
sign_in sudo quietdesk unattended account
printf '%s\n' "$pin" | sudo quietdesk unattended enable --x11
systemctl --quiet is-enabled quietdesk-unattended.service
systemctl --quiet is-active quietdesk-unattended.service
grep -q '^WaylandEnable=false' /etc/gdm3/custom.conf
sudo test "$(sudo stat -c '%U %a' /var/lib/quietdesk/unattended/password.json)" = 'root 600'
if sudo grep -q "$pin" /var/lib/quietdesk/unattended/password.json; then
    echo "The password was stored in the clear" >&2
    exit 1
fi
host="$(sudo quietdesk unattended account status | python3 -c 'import json, sys; print(json.load(sys.stdin)["device"]["uuid"])')"

# The service is already up when the display manager starts, as after a boot.
if probe "$pin" >/dev/null 2>&1; then
    echo "A screen was shared before the display manager started" >&2
    exit 1
fi
sudo systemctl start gdm.service
for _ in $(seq 60); do
    session="$(loginctl show-seat seat0 -p ActiveSession --value 2>/dev/null || true)"
    [[ -n "$session" && "$(loginctl show-session "$session" -p Class --value)" == greeter ]] && break
    sleep 1
done
[[ "$(loginctl show-session "$session" -p Class --value)" == greeter ]] || { echo "GDM did not show a login screen" >&2; exit 1; }
[[ "$(loginctl show-session "$session" -p Type --value)" == x11 ]] || { echo "GDM's login screen is not on X11" >&2; exit 1; }

for attempt in $(seq 4); do
    refusal="$(probe 135790 2>&1 >/dev/null)" && { echo "A wrong password was accepted" >&2; exit 1; }
    [[ "$refusal" == *无人值守密码不正确* ]] && break
done
[[ "$refusal" == *无人值守密码不正确* ]] || { echo "Unexpected refusal: $refusal" >&2; exit 1; }
for attempt in $(seq 10); do
    hello="$(probe "$pin")" && break
done
python3 - "$hello" <<'PY'
import json, sys
hello = json.loads(sys.argv[1])
assert hello["name"], hello
assert (hello["width"], hello["height"]) == (1280, 720), hello
PY

# Restarting the service, as a boot does, keeps the account and the password.
sudo systemctl restart quietdesk-unattended.service
for attempt in $(seq 10); do
    again="$(probe "$pin")" && break
done
[[ "$again" == "$hello" ]] || { echo "No login screen after a restart: $again" >&2; exit 1; }

sudo quietdesk unattended disable >/dev/null
if systemctl --quiet is-enabled quietdesk-unattended.service || systemctl --quiet is-active quietdesk-unattended.service; then
    echo "The service survived disable" >&2
    exit 1
fi
sudo test ! -e /var/lib/quietdesk/unattended/password.json
echo "Linux unattended system checks passed: GDM login screen $hello"
