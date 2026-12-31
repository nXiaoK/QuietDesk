# QuietDesk for Linux

[Desktop workspace](../docs/desktop-workspace.md) · [Connection guide](../docs/usage.md) · [Relay nodes](../docs/relay.md) · [Client diagnostics](../docs/client-diagnostics.md)

The desktop package includes the shared Tauri and React workspace, the Rust session host, a native SDL viewer and the Go account bridge. The workspace runs locally in English or Chinese. Open sessions have their own windows, so the device list, account status, transfer progress and traffic totals can keep updating while you work.

## Download a Debian package

Choose `quietdesk-client_VERSION-BUILD_amd64.deb` or `quietdesk-client_VERSION-BUILD_arm64.deb` and its matching `.sha256` file from [Releases](https://github.com/nXiaoK/QuietDesk/releases). Run the following commands in the download directory, substituting the actual version, build and architecture.

```sh
package=quietdesk-client_VERSION-BUILD_amd64.deb
sha256sum -c "$package.sha256"
dpkg-deb -f "$package" Version Architecture Depends
sudo apt install "./$package"
quietdesk --version
```

The desktop build uses distribution versions of SDL2, FFmpeg, WebKitGTK, PipeWire and the system tray libraries. Build on your target distribution if the package dependencies cannot be resolved. To upgrade, install the newer package with APT. Run `quietdesk update check` to query the stable channel. Use `quietdesk update check beta` to opt in to a single beta check. A beta release may be unstable. The next check defaults to stable and never offers a downgrade. The command verifies the signed rollout and release metadata, prints the DEB URL and expected SHA-256 digest for your architecture, and leaves installation to APT. Compare the digest from `sha256sum "$package"` with the signed value before installing.

## Install and use

Launch **QuietDesk** from your desktop menu or run `quietdesk` as your normal user. The main executable is `/usr/bin/quietdesk`. The workspace and account bridge are installed in `/usr/lib/quietdesk`.

| Workspace | What to do |
| --- | --- |
| Devices | Paste an invitation, type a nine-digit ID or enter an address. Check nearby devices, saved records and signed-in devices. Use the detail drawer for history, files and wake options. |
| Sharing | Inspect the current permissions, display and listening address. Start sharing, check the actual status and handle visitors individually. |
| Traffic and nodes | Review available and reserved traffic, daily usage and private nodes. Filter the community list and set favorites or region preferences. |
| Files | Browse local and remote folders side by side. Sort or filter before choosing a destination. Check the transfer queue and any pending approvals. |
| Sessions and tools | Return to a session, check a screen wall, inspect diagnostics or disconnect a viewer. |
| Settings and account | Sign in, review access, edit shortcuts, configure TCP mappings or proxies, or start temporary assistance. Open Self-hosted relays to add, check, edit, disable or remove local nodes before or after signing in. Save the configuration to apply changes. Account registrations and local registrations use separate IDs. |

Direct and owner-operated routes take priority. A favorite changes the order of eligible community candidates. File transfers and port mappings over metered routes require a matching quote and approval. Transfers over the threshold and unknown sizes, including long-lived mappings, require a second confirmation. The direct-and-owned-only setting blocks metered use for these operations. Check the route card in the session for current measurements and charges.

### Open a remote desktop

Select a device or enter a destination. For a different account, verify the ID with the other person and use the current code or a password configured by the host. To see a single application on a compatible Mac, use the application option and choose an allowed window. The session bar shows the active target, protection state, available displays, route, sound and control. Open the drawer to access the tools offered by both ends.

These local shortcuts use **Ctrl+Alt+Shift** with the number shown.

| Key | Action |
| --- | --- |
| 1 | Show viewer controls |
| 2 | Switch between fitting the image and actual pixels |
| 3 | Toggle remote playback |
| 4 / 5 | Review sending or receiving clipboard text |
| 6 | Choose an audio output |
| 7 / 8 | Request or stop a supported PipeWire microphone session, or mute the active microphone |

A compositor can reserve a shortcut. Actual pixels can crop the picture in a small window. Remote playback and microphone sharing use separate permissions.

### Share your desktop

Open **Sharing**, or use `quietdesk share` to open the workspace with the sharing controls. The default bind address is `0.0.0.0:5908`. Choose a different listener with `quietdesk share 192.168.1.10:5908` when that address belongs to the host. Avoid exposing a listener beyond the intended network. Wait for the listening status before sending connection information. The tray provides quick access to the workspace, sharing and active sessions on desktops with a compatible tray host.

- **X11** requires an active local session known to systemd-logind. The monitors on the same X root screen appear as one canvas. Check which content is visible before allowing a viewer.
- **Wayland** needs PipeWire, a working desktop portal and a local selection for each capture. View-only sharing requests ScreenCast. Control also needs RemoteDesktop and the input permissions the portal grants. Cancellation, revocation, loss of the selected source, logout or an inactive session can stop sharing. Use the desktop's system chooser again to restart.
- Use `quietdesk share --session-microphone` and `quietdesk view --microphone-source PIPEWIRE_SERIAL account DEVICE_UUID` to request session microphone support where available. The remote party must allow it.

### Unattended sharing

Use this only on a computer where the owner has authorized login-screen access. The system service runs as root, uses its own device and account state and follows the active X11 seat, including the login screen and locked desktop. A local sign-in or sign-out can end a connection. Reconnect to the active seat after it changes. Wayland's per-session chooser makes unattended Wayland capture unavailable.

1. Check `quietdesk --help`. Sign in with `sudo quietdesk unattended account login USERNAME` using protected standard input. Verify the account using `sudo quietdesk unattended account status`.
2. With X11 already selected, run `sudo quietdesk unattended enable` and choose a six-digit password. It enables `quietdesk-unattended.service`. Use a different `IP:PORT` if the normal sharing listener already owns port 5908. The optional `--x11` flag changes `WaylandEnable` in `/etc/gdm3/custom.conf` when available. That change affects the display manager and can require a reboot. Review the display-manager configuration before choosing it.
3. Check `sudo quietdesk unattended status` and `journalctl -u quietdesk-unattended.service`. Connect from another device on the same account with the unattended password. Change it using `sudo quietdesk unattended password`.
4. Use `sudo quietdesk unattended disable` to stop boot sharing. Sign out of the service account separately if you no longer need it. The service state under `/var/lib/quietdesk/unattended` and the desktop user's account state are separate. Removing the package can leave local state behind.

## Terminal commands

Run `quietdesk --help` for the installed build. Use protected standard input for pairing secrets, invitations, account passwords and optional second-line TOTP codes. Avoid putting them in shell history or process arguments. Examples using Bash follow.

```bash
read -rsp 'Account password: ' password
printf '\n'
printf '%s\n' "$password" | quietdesk account login USERNAME
unset password
quietdesk account status
quietdesk account telemetry status
quietdesk account telemetry connections status
```

Both desktop and service accounts use https://desk.xiaok.eu.org. On upgrade, sign-ins from other services are preserved separately on this machine. Sign in again with an official account. Nine-digit IDs, balances and node ownership do not migrate. LAN pairing and local relay settings are retained. A legacy unattended password is kept active only for a matching signed-in or suspended official account. Otherwise, after signing in, set a new one with `sudo quietdesk unattended password`. Error reporting and connection reporting are separate opt-ins. The system service has its own preferences. Stop the service before editing a busy service account.

```bash
read -rsp 'Pairing code: ' pairing
printf '\n'
printf '%s\n' "$pairing" | quietdesk lan probe 192.168.1.10 5908
printf '%s\n' "$pairing" | quietdesk view address 192.168.1.10 5908
unset pairing
quietdesk view account DEVICE_UUID
```

`quietdesk view invite` reads a full invitation from standard input. The LAN probe checks the authenticated handshake and the host's first application message. A successful probe alone does not verify capture or input.

## Build a Debian package

Use the Rust version in [rust-toolchain.toml](../windows/rust-toolchain.toml), the Go toolchain required by [account-helper](../account-helper/go.mod), Node.js 22 and npm. On a matching Debian-family build host, install the build dependencies below. Use `arm64` on an Arm host. The [builder](../scripts/build-linux-client.sh) checks the installed executable's reported version and generates a SHA-256 file in `outputs/linux-client/`.

```sh
sudo apt install build-essential cmake perl pkg-config python3 dpkg-dev \
  libsdl2-dev libgtk-3-dev libwebkit2gtk-4.1-dev libayatana-appindicator3-dev \
  libxcb1-dev libxcb-xtest0-dev libsystemd-dev libavcodec-dev libavutil-dev \
  libswscale-dev libgstreamer-plugins-base1.0-dev libpipewire-0.3-dev
./scripts/build-linux-client.sh amd64
```

`QUIETDESK_LINUX_CLI_ONLY=1` selects a smaller musl command-line build for LAN probing and account management. It needs the matching target and C toolchain. Use the desktop package for viewing or sharing.

## Verify a build

```sh
cargo clippy --manifest-path windows/Cargo.toml --locked -p quietdesk-linux --features desktop --all-targets -- -D warnings
cargo test --manifest-path windows/Cargo.toml --locked -p quietdesk-linux --features desktop
```

Run the [workspace checks](../scripts/run-linux-workspace-checks.sh) in a disposable environment. A virtual X display cannot verify a physical GPU, a Wayland compositor's consent dialog, real input devices or a distribution's login manager.

The [isolated microphone check](../scripts/tests/linux-session-microphone.py) needs an unprivileged account in a disposable container with only loopback networking, no sound devices, PipeWire tools and WirePlumber. Build the test binary with the command below and pass the resulting test executable to the fixture. This mode uses a private graph, a synthetic signal, two TLS peers and an external recorder. It checks consent, rejection, mute, resume and removal without opening a desktop session.

```sh
cargo test --manifest-path windows/Cargo.toml --locked -p quietdesk-linux --features desktop --bin quietdesk --no-run
dbus-run-session -- python3 scripts/tests/linux-session-microphone.py --transport "$TEST_BINARY"
```
