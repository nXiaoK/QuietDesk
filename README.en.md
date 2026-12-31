# QuietDesk

[简体中文](README.md) · [Downloads and checksums](https://github.com/nXiaoK/QuietDesk/releases) · [Getting started](docs/usage.md)

Use QuietDesk to reach your computer, help someone by entering a nine-digit device ID, or transfer files. Pair devices on a LAN without an account. For remote access, QuietDesk tries direct paths and your own relays first. Sharing spare relay capacity can earn traffic credit for later sessions.

This repository contains the five clients, the shared protocols, the account client and helper, and the standalone relay. Use [manual GitHub Actions workflows](docs/actions-release.md) for packaging and releases. See [Development](docs/development.md), [Local previews](docs/local-package.md) and [Contributors](AUTHORS.md).

![Connect by ID, invitation or address in the shared desktop workspace](docs/images/workspace-devices-en.png)

## Before upgrading

Account features now use [QuietDesk's official service](https://desk.xiaok.eu.org) exclusively. If you used a different service, keep your [previous installer](https://github.com/nXiaoK/QuietDesk/releases) and local files. The client preserves the old account separately and asks you to sign in again. Device IDs, balances and node ownership do not migrate automatically. LAN access, local relays and connection history remain available.

## Choose a download

| Platform | Package | Roles and requirements |
| --- | --- | --- |
| macOS 14+, Apple silicon and Intel | Universal DMG or ZIP | Viewer and host, application sharing, presentations and file transfer |
| [Windows 10 / 11](docs/windows.md) | x64 or ARM64 installer or portable ZIP | Viewer and host. The desktop workspace uses WebView2 |
| [Linux](linux/README.md) | `quietdesk-client` DEB for amd64 or arm64 | Viewer, attended X11 or Wayland sharing, unattended X11 access |
| [iOS / iPadOS 17+](docs/mobile.md) | Unsigned IPA, sign before installation | Viewer, view-only system screen broadcast and rear camera assistance |
| [Android 10+](docs/mobile.md) | arm64-v8a APK or universal APK with x86_64 | Viewer, screen sharing and control with local approval, rear camera assistance |
| One-time help | Notarized QuietDeskAssist for Mac or signed QuietDesk-Assist for Windows, when included in the release | Check the technician, choose what to share and end the invitation at any time |

## First session

1. On the host, open **Sharing** and allow screen capture. Leave control disabled for a view-only session.
2. On the viewer, open **Devices**. Enter the address shown by the host, including its port, such as `192.0.2.15:5908`. You can also paste a `quietdesk://` invitation or scan its QR code on mobile. Replace the example address with the actual host address.
3. For help across accounts, sign in to the same server with separate accounts. Enter the host's nine-digit ID, verify the code or password, and wait for local approval when required. [Device access](docs/account.md)
4. Check the active route in the top bar. The speaker controls remote playback. Open the tools drawer for chat, files, screenshots and peripherals. On mobile, open the session controls. [Session guide](docs/guides/desktop-tools.md)

## Traffic and relays

Direct paths do not spend community credit. Using your own relay earns and spends zero credit. A community relay earns one byte for each byte charged to a viewer after both sides confirm forwarding. Platform traffic uses a separate daily quota. **Sharing a relay, spending credit and allowing metered file transfers or port mappings are separate decisions.**

To use an existing private relay, open **Settings and account → Self-hosted relays → Add relay** on desktop or **Me → Self-hosted relays** on mobile. You can do this before or after signing in. The access code stays local and is only used to authenticate to that relay. Adding it does not publish the node or incur platform fees.

For an account-managed relay, open **Traffic and relays** on desktop or the relay page in the web console. Add a relay and run the one-time command on its host. After the probe, keep it private or choose limits and offer it to the community. Favorite relays and region preferences influence routing without locking a session to an unavailable node. [Accounting](docs/relay.md) · [Relay deployment](relay/README.md)

The workspace screenshot uses synthetic device records. The linked guides are in Chinese.

## More guides

- [Desktop workspace](docs/desktop-workspace.md) · [Mobile](docs/mobile.md) · [Permissions and security](docs/security.md)
- [Diagnostics](docs/client-diagnostics.md) · [Performance](docs/performance-diagnostics.md)
- [Development](docs/development.md) · [Protocol](protocol/README.md) · [MIT license](LICENSE)
