# QuietDesk for Linux

The Linux client includes a native remote desktop viewer, attended X11 and Wayland sharing, unattended X11 sharing, account sign-in, and an authenticated LAN pairing check. It uses the shared Rust viewer and the existing Go account bridge. The package installs the QuietDesk launcher and its per-user account helper.

## Download a Debian package

GitHub Releases carry `quietdesk-client_VERSION-BUILD_amd64.deb` and `_arm64.deb` with a `.sha256` file each. They are built on Ubuntu 24.04 and depend on that release's SDL2 and FFmpeg libraries. On another distribution, build the package there. The client has no in-app update, so install a newer package to upgrade.

## Build a Debian package

Build on a Debian-family system for the matching amd64 or arm64 architecture. Use the Rust version pinned in `windows/rust-toolchain.toml` and the Go toolchain declared by `tailnet/go.mod`. For a Debian 12 build host, install the development packages and build:

```sh
sudo apt install build-essential cmake perl pkg-config python3 dpkg-dev libsdl2-dev libavcodec-dev libavutil-dev libswscale-dev libgtk-3-dev libxcb1-dev libxcb-xtest0-dev libsystemd-dev libgstreamer-plugins-base1.0-dev libpipewire-0.3-dev
./scripts/build-linux-client.sh amd64
```

Select `arm64` on an arm64 build host. The package depends on the distro's SDL2 and FFmpeg shared libraries. It also declares the EGL and OpenGL ES loaders used by the Wayland renderer and Zenity for SDL dialogs on Wayland. Build against the intended distribution's library ABI. For account sign-in and LAN pairing checks only, set `QUIETDESK_LINUX_CLI_ONLY=1` and use the matching Rust Linux musl target and C toolchain. The desktop viewer and sharing panel are included in the default desktop build.

The package and its SHA-256 checksum go into `outputs/linux-client/`. Use `SOURCE_DATE_EPOCH` to set a fixed package timestamp. The default is the source commit timestamp, or zero when building from an archive without Git metadata. Byte-for-byte comparison also depends on the compiler versions, dependency cache paths, and build directory. The package builder normalizes archive ownership and timestamps.

## Install and use

```sh
sudo apt install ./outputs/linux-client/quietdesk-client_VERSION-BUILD_amd64.deb
quietdesk --version
quietdesk --help
quietdesk account server https://your-account-server.example
```

For a private certificate, verify its SHA-256 fingerprint with the administrator and supply it as the second argument to `quietdesk account server` when prompted. Account login requires the server version that accepts Linux devices. The updated server keeps older clients' directory and event synchronization compatible by omitting Linux records from responses that lack the Linux opt-in. A pending Linux account sign-in can be approved from the account web console or a client with Linux account support.

Supply the password and optional TOTP code as separate stdin lines. For example, in Bash:

```bash
read -rsp 'Account password: ' password; printf '\n'
read -rsp 'TOTP (if required): ' totp; printf '\n'
printf '%s\n%s\n' "$password" "$totp" | quietdesk account login USERNAME
unset password totp
quietdesk account status
```

The account kernel controls the approval deadline. The client allows two minutes for sign-in when approval is unnecessary. The command reports the account kernel's terminal login result. It uses an independent state directory under `$XDG_STATE_HOME/quietdesk` or `~/.local/state/quietdesk` and holds a lock while operating on it. The directory contains both encrypted account state and its local key, protected by the user directory and file permissions. Run the client as the same unprivileged user across upgrades.

LAN probe works without an account or Internet access. Supply the host address and pairing port from QuietDesk and pipe the pairing code.

```bash
read -rsp 'Pairing code: ' pairing; printf '\n'
printf '%s\n' "$pairing" | quietdesk lan probe 192.168.1.10 9999
unset pairing
```

The LAN probe authenticates with the existing TLS pairing protocol, validates the host's first application message, and prints the name and dimensions reported by the host.

### Open a remote desktop

Open **QuietDesk** from the system launcher, or run `quietdesk` or `quietdesk view` in your desktop session. The GTK workbench has device, connection, sharing, network diagnostics, account and settings pages. Open a device from the signed-in account, or start a new connection with an address and code or a pairing invitation. Use `quietdesk view --terminal-menu` for the original interactive terminal prompt. Address and invitation commands can also read secrets from standard input.

The current Linux interface uses Simplified Chinese, following the macOS app's default. Install a CJK font such as the package's recommended `fonts-noto-cjk` if characters do not render.

```sh
quietdesk view address 192.168.1.10 9999 < pairing-code.txt
quietdesk view invite < pairing-invitation.txt
quietdesk view account DEVICE_UUID
```

Address and invitation connections use TCP over the installed network routes, including system-routed Tailnet addresses. The viewer supports same-account LAN and embedded-line routes published by the account bridge, subject to host authorization. Platform relay, ID/password exchange, and scoped temporary-assistance links are outside this viewer build.

The session toolbar reports the current SDL video backend, the active decoder once a picture arrives, and remote control and audio state. It also offers display scaling, audio, clipboard, microphone, shortcuts and disconnect actions. Actions that the session cannot use are disabled. Native Wayland rendering requires an EGL/OpenGL ES 2 implementation exposed to SDL. SDL may use X11 through XWayland, in which case the toolbar reports X11. Software video decoding remains available on either backend. FFmpeg uses H.264 or negotiated HEVC. VA-API appears only after a frame is decoded on a working device. Software decoding is available when the driver or codec profile is unsuitable. Set `QUIETDESK_SOFTWARE_DECODE=1` to force software decoding.

| Local shortcut | Action |
| --- | --- |
| Ctrl+Alt+Shift+1 | View controls |
| Ctrl+Alt+Shift+2 | Toggle aspect fit and actual pixels |
| Ctrl+Alt+Shift+3 | Toggle remote audio |
| Ctrl+Alt+Shift+4 | Review and approve sending local clipboard text |
| Ctrl+Alt+Shift+5 | Request remote clipboard text, then review and approve replacing the local clipboard |
| Ctrl+Alt+Shift+6 | Select the system default or a named audio output |
| Ctrl+Alt+Shift+7 | Request or stop sharing the selected PipeWire microphone when both endpoints have enabled session microphone support |
| Ctrl+Alt+Shift+8 | Mute or unmute the active session microphone |

Actual-pixel mode centers the image and crops it when the window is smaller. The viewer forwards focused keyboard and pointer input while the host allows control. System shortcuts that the compositor consumes stay local. Audio starts off and requires compatible host capture and a working local output. Clipboard transfers require explicit confirmation. Retryable disconnects reconnect while the window is attended. Closing the window cancels the session and its retries. A deliberate remote termination ends the session.

### Share your desktop

Launch **Share this desktop** from the QuietDesk application menu or run `quietdesk share` from the active local desktop. The panel opens with sharing off. Select **Start sharing**, give the one-time pairing code, host address and displayed port to the viewer, then choose **Allow view only** or **Allow view and control** when the authenticated request appears. TCP port 9999 is the default. To bind to one interface, run `quietdesk share IP:PORT` with the local IP address and port.

The panel stays above other windows when the window manager honors that preference. **Switch to view only** releases the viewer's held keys and buttons. **Stop sharing**, closing the panel, or minimizing it ends the session. Lock, logout, and loss of the active login end sharing and require a new pairing code and approval. A code expires after five minutes and the local approval prompt expires after one minute.

On X11, sharing requires an active local session with a matching display registered in systemd-logind. The primary X11 screen is shared as a single canvas, including all monitors on that root window. The host encodes compatibility H.264 with the distribution's FFmpeg/libx264. Keyboard and mouse require XTEST on a standard evdev X11 layout. Start sharing from an active user desktop. The X11 host supplies video and optional input. System audio playback and clipboard transfer are available on the Linux viewer when its peer provides them. Viewers that support live display updates can renegotiate the canvas after a resize. Older viewers may require a new connection and local approval.

On Wayland, QuietDesk opens the desktop's system chooser after the local viewer approval. **Allow view only** requests a single monitor or window through ScreenCast. **Allow view and control** is available when the portal advertises monitor capture, keyboard and pointer. It opens a combined RemoteDesktop request for one monitor, and enables input only when the portal grants both devices and reports a usable logical size. The desktop controls which sources and devices its dialog offers. Closing the QuietDesk panel cancels a pending selection.

Wayland needs an active local logind session, a working ScreenCast backend for that desktop, and PipeWire. The deb supplies the GStreamer capture libraries and PipeWire plugin. Install the distro's desktop portal backend if it is missing. The host connects through the session's portal-provided PipeWire file descriptor. Backends that support only ScreenCast provide view-only sharing. QuietDesk offers KDE Portal sessions as view-only because the native deb cannot require the system control prompt on Plasma 5.27. Backends with keyboard and pointer permission must also support the RemoteDesktop D-Bus `Notify*` methods for remote input. A failed input call ends the share. A Wayland session uses the Wayland path even when XWayland is available.

Every Wayland connection requires fresh consent. A portal cancellation, revoked permission, portal restart, logout, lock, inactive login, or loss or size change of the selected capture ends the share. Open a new panel to pair and select a source again. QuietDesk keeps restore tokens and screen selections out of persistent storage. During a live share, **Switch to view only** releases the viewer's held input and blocks further remote input. **Stop sharing** closes the portal session and its PipeWire source.

### Unattended sharing

Unattended sharing lets this computer be viewed and controlled after it boots, with nobody signed in and nobody approving the connection. It is off until an administrator turns it on:

```sh
sudo quietdesk unattended account server https://account.example.com
printf '%s\n' "$PASSWORD" | sudo quietdesk unattended account login USERNAME
sudo quietdesk unattended enable --x11
sudo quietdesk unattended password
sudo quietdesk unattended status
sudo quietdesk unattended disable
```

The service has its own account sign-in, separate from the one a desktop user makes with `quietdesk account login`, because it runs before anyone signs in to the computer. `unattended account` takes the same `server`, `login`, `status` and `logout` commands as `quietdesk account`. A second device on an account that requires approval of new devices waits for that approval once.

`enable` asks for a six-digit unattended password, starts `quietdesk-unattended.service` and enables it at boot. From then on this computer appears among the devices of the account. Another device signed in to the same account connects to it by entering the password; nothing is shown or asked on this computer. `password` replaces the password and ends the connections admitted with the old one. `disable` stops the service and discards the password, and leaves the account signed in.

Only a salted PBKDF2 verifier of the password is stored. Five wrong passwords from one device, or twelve in total, within five minutes lock the password for the rest of those five minutes. A device removed from the account, a sign-out, or a sign-in to another account ends its access. Anyone who can sign in to the account and knows the six digits gets the keyboard and mouse of the login screen and of every user's desktop, so protect the account with a strong password and two-step verification.

The viewer must be able to send the password: the macOS client and the Linux client (`quietdesk view account UUID`, or the device list in the workbench) can. Clients that cannot are refused. The service listens on port 9999 unless `enable` is given an `IP:PORT`, and viewers reach it over the local network. It does not join account lines or register with a platform relay.

The service runs as root and follows whatever the first seat shows: the display manager's login screen, then the desktop of the user who signs in, including its lock screen. A sign-in or sign-out ends the current connection, and the viewer connects again to the new screen. Text clipboard transfer and the session microphone are unavailable in unattended sessions.

Only X11 screens can be shared this way. A Wayland session asks the local user to pick a screen for every capture, so the service reports that it cannot share it. `--x11` sets `WaylandEnable=false` in `/etc/gdm3/custom.conf`, which moves GDM's login screen and sessions to X11 after a restart. With another display manager, choose an X11 session there.

Removing the package disables the service. Its account state and password verifier are kept in `/var/lib/quietdesk/unattended`, readable by root only.

To upgrade, install the newer `.deb` with APT. To roll back, reinstall the previous package with `apt install --allow-downgrades ./previous-package.deb`. Sign out using `quietdesk account logout` before removing the package if the account session should end. `sudo apt remove quietdesk-client` removes the packaged files. APT leaves user-owned account state in place so reinstalling can recover it. The Linux server and relay packages have separate binaries and paths.

From a source checkout, run `./scripts/run-linux-client-checks.sh /usr/bin/quietdesk` to exercise certificate pinning, login rejection, successful sign-in, persistence across invocations, and logout with an isolated local account service. The Rust test `cli_authenticates_and_reads_the_frozen_swift_legacy_hello` checks the LAN entry with a loopback TLS peer and the existing Swift wire fixture. Set `QUIETDESK_LAN_CHECK_CLIENT=/usr/bin/quietdesk` when running the test against an installed binary.

Run the software-decode and paired TCP loopback checks using the synthetic frame and the existing Swift legacy handshake fixture:

```sh
cargo test --manifest-path windows/Cargo.toml --locked -p quietdesk-linux --features desktop
```

For Linux-to-Linux microphone routing, start the host with `quietdesk share --session-microphone`. On the viewer, find the desired PipeWire input’s `object.serial` with `pw-dump`, then use `quietdesk view --microphone-source SERIAL address HOST PORT`. Press Ctrl+Alt+Shift+7 in the viewer and approve the request on the host. Select **QuietDesk Session Microphone** as the input in the receiving application. [Session microphone](../protocol/SessionMicrophone.md)
