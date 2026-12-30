#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

architecture="${1:-amd64}"
case "$architecture" in
    amd64) processor=x86_64 ;;
    arm64) processor=aarch64 ;;
    *) echo "Usage: $0 [amd64|arm64]" >&2; exit 2 ;;
esac
if [[ $# -gt 1 ]]; then
    echo "Usage: $0 [amd64|arm64]" >&2
    exit 2
fi
if ! command -v dpkg-deb >/dev/null; then
    echo "dpkg-deb is required to package the Linux client" >&2
    exit 1
fi

if [[ "${QUIETDESK_LINUX_CLI_ONLY:-0}" == 1 ]]; then
    target="$processor-unknown-linux-musl"
    cargo_features=()
else
    target="$processor-unknown-linux-gnu"
    cargo_features=(--features desktop)
    if [[ "$(uname -s)" != Linux || "$(dpkg --print-architecture)" != "$architecture" ]] ||
        ! command -v dpkg-shlibdeps >/dev/null; then
        echo "Build desktop packages on a matching Debian-family host with dpkg-dev." >&2
        exit 1
    fi
fi

root="$PWD"
build="${QUIETDESK_LINUX_BUILD_DIR:-$root/work/linux-client}"
dist="${QUIETDESK_LINUX_DIST_DIR:-$root/outputs/linux-client}"
mkdir -p "$build" "$dist"
build="$(cd "$build" && pwd)"
dist="$(cd "$dist" && pwd)"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$build/target}"
mkdir -p "$CARGO_TARGET_DIR"
CARGO_TARGET_DIR="$(cd "$CARGO_TARGET_DIR" && pwd)"
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct 2>/dev/null || echo 0)}"
export LC_ALL=C
umask 022

channel="$(sed -n 's/^channel = "\(.*\)"/\1/p' windows/rust-toolchain.toml)"
# A release build passes its allocated version; the binary reads the same two variables.
read -r QUIETDESK_VERSION QUIETDESK_BUILD_NUMBER < <(python3 - <<'PY'
import os
from scripts.version import ROOT, build_number, configuration, parse_version

release = configuration(ROOT)
version = os.environ.get("QUIETDESK_VERSION") or release["version"]
parse_version(version)
print(version, build_number(os.environ.get("QUIETDESK_BUILD_NUMBER") or release["build"]))
PY
)
export QUIETDESK_VERSION QUIETDESK_BUILD_NUMBER
version="$QUIETDESK_VERSION-$QUIETDESK_BUILD_NUMBER"

stage="$(mktemp -d "$build/stage.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
package="$stage/root"
install -d -m 0755 "$package/DEBIAN" "$package/usr/bin" "$package/usr/lib/quietdesk" "$package/usr/share/doc/quietdesk-client"

cargo "+$channel" build --manifest-path windows/Cargo.toml --locked --release --jobs 2 \
    --target "$target" --package quietdesk-linux ${cargo_features[@]+"${cargo_features[@]}"}
install -m 0755 "$CARGO_TARGET_DIR/$target/release/quietdesk" "$package/usr/bin/quietdesk"
if [[ "${QUIETDESK_LINUX_CLI_ONLY:-0}" != 1 ]]; then
    # Node is only used here. The WebView loads the packaged asset graph.
    bash scripts/build-workspace-ui.sh
    cargo "+$channel" build --manifest-path windows/Cargo.toml --locked --release --jobs 2 \
        --target "$target" --package quietdesk-workspace
    install -m 0755 "$CARGO_TARGET_DIR/$target/release/QuietDeskWorkspace" "$package/usr/lib/quietdesk/QuietDeskWorkspace"
    install -D -m 0644 ios/QuietDeskMobile/Assets.xcassets/QuietDeskBrand.imageset/QuietDeskBrand.png \
        "$package/usr/share/icons/hicolor/144x144/apps/quietdesk.png"
    install -m 0644 desktop/dist/workspace-licenses.md "$package/usr/share/doc/quietdesk-client/workspace-licenses.md"
    # Desktop builds are native, so the packaged binary can confirm the version it reports.
    reported="$("$package/usr/bin/quietdesk" --version)"
    if [[ "$reported" != "QuietDesk $QUIETDESK_VERSION ($QUIETDESK_BUILD_NUMBER)" ]]; then
        echo "Built client reports '$reported', expected $version" >&2
        exit 1
    fi
fi
CGO_ENABLED=0 GOOS=linux GOARCH="$architecture" go -C account-helper build -p 2 -mod=readonly -trimpath -buildvcs=false \
    -ldflags '-s -w -buildid=' -o "$package/usr/lib/quietdesk/quietdesk-account-bridge" .

depends="ca-certificates, curl"
recommends=
description='Command-line account sign-in and authenticated LAN pairing check.'
if [[ "${QUIETDESK_LINUX_CLI_ONLY:-0}" != 1 ]]; then
    install -D -m 0644 linux/quietdesk.desktop "$package/usr/share/applications/quietdesk.desktop"
    # Installed disabled; `quietdesk unattended enable` turns it on.
    install -D -m 0644 linux/quietdesk-unattended.service "$package/usr/lib/systemd/system/quietdesk-unattended.service"
    cat > "$package/DEBIAN/prerm" <<'PRERM'
#!/bin/sh
set -e
if [ -d /run/systemd/system ]; then
    case "$1" in
        remove) systemctl disable --now quietdesk-unattended.service >/dev/null 2>&1 || true ;;
        # The replacing version starts it again if it still ships the service.
        # deb-systemd-invoke honours a local policy-rc.d.
        upgrade) deb-systemd-invoke stop quietdesk-unattended.service >/dev/null 2>&1 || true ;;
    esac
fi
PRERM
    cat > "$package/DEBIAN/postinst" <<'POSTINST'
#!/bin/sh
set -e
if [ "$1" = configure ] && [ -d /run/systemd/system ]; then
    systemctl daemon-reload >/dev/null 2>&1 || true
    if systemctl --quiet is-enabled quietdesk-unattended.service 2>/dev/null; then
        deb-systemd-invoke restart quietdesk-unattended.service >/dev/null 2>&1 || true
    fi
fi
POSTINST
    chmod 0755 "$package/DEBIAN/prerm" "$package/DEBIAN/postinst"
    mkdir "$stage/debian"
    cat > "$stage/debian/control" <<'SHLIBS'
Source: quietdesk-client
Section: net
Priority: optional
Maintainer: QuietDesk
Build-Depends: libsdl2-dev (>= 2.26), libgtk-3-dev, libwebkit2gtk-4.1-dev, libayatana-appindicator3-dev, libxcb1-dev, libxcb-xtest0-dev, libsystemd-dev, libavcodec-dev, libavutil-dev, libswscale-dev, libgstreamer-plugins-base1.0-dev, libpipewire-0.3-dev

Package: quietdesk-client
Architecture: any
Description: QuietDesk native Linux client
SHLIBS
    shlib_depends="$(cd "$stage" && dpkg-shlibdeps -O -e "$package/usr/bin/quietdesk" -e "$package/usr/lib/quietdesk/QuietDeskWorkspace")"
    # SDL loads EGL and GLES at runtime for the Wayland renderer.
    depends="$depends, avahi-utils, init-system-helpers, zenity, libegl1, libgles2, gstreamer1.0-pipewire, gstreamer1.0-plugins-base, ${shlib_depends#shlibs:Depends=}"
    recommends=$'\nRecommends: fonts-noto-cjk'
    description='Offline desktop workspace, remote desktop viewer, attended and unattended desktop sharing, and account sign-in.'
fi

cat LICENSE Resources/AccountHelper-Licenses.txt windows/licenses/THIRD-PARTY-OPUS.txt \
    > "$package/usr/share/doc/quietdesk-client/copyright"
cat > "$package/DEBIAN/control" <<CONTROL
Package: quietdesk-client
Version: $version
Architecture: $architecture
Section: net
Priority: optional
Maintainer: QuietDesk
Depends: $depends$recommends
Description: QuietDesk native Linux client
 $description
CONTROL
python3 - "$package" <<'PY'
import os
import sys
from pathlib import Path

root = Path(sys.argv[1])
timestamp = int(os.environ["SOURCE_DATE_EPOCH"])
for path in [root, *root.rglob("*")]:
    os.utime(path, (timestamp, timestamp))
PY

name="quietdesk-client_${version}_${architecture}.deb"
dpkg-deb --root-owner-group --uniform-compression --threads-max=1 -Zgzip -z9 --build "$package" "$stage/$name"
mv -f "$stage/$name" "$dist/$name"
(cd "$dist" && sha256sum "$name" > "$name.sha256")
printf '%s\n' "$dist/$name"
