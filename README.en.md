# QuietDesk

[简体中文](README.md) · [Download QuietDesk](https://github.com/nXiaoK/QuietDesk/releases) · [User guide](docs/usage.md)

QuietDesk is a native cross-platform remote desktop. Mac, Windows, Linux and Android devices can control or share a desktop. An iPhone or iPad can control a device or share its own screen for viewing during an approved temporary assistance session. A Mac can also accept a paired browser viewer or controller. Connect directly on a LAN, or use built-in Tailscale, Headscale or a self-hosted relay across networks, depending on what both devices support.

<p align="center">
  <img src="docs/images/macos-devices.png" width="980" alt="The QuietDesk macOS window with a device list, device details, quick actions and a synthetic route assessment">
</p>

## Screenshots

All screenshots use synthetic demo data. The mobile clients connect to a loopback test host.

| macOS · Local sharing | macOS · Network and routes |
| --- | --- |
| <img src="docs/images/macos-sharing.png" width="420" alt="Local address, hidden pairing code, connection QR button and background sharing tab"> | <img src="docs/images/macos-network.png" width="420" alt="Official Tailscale and self-hosted Headscale online together, with relay, port mapping and route testing tabs"> |

| iOS · Operations panel | iOS · Computer keyboard |
| --- | --- |
| <img src="docs/images/ios-operations.png" width="240" alt="Remote picture on a black canvas with the bottom toolbar and in-session operations panel"> | <img src="docs/images/ios-keyboard.png" width="240" alt="Letter page of the two-page computer keyboard with the key combination toggle"> |

| Android · Landscape pointer controls | Android · System actions |
| --- | --- |
| <img src="docs/images/android-landscape.png" width="480" alt="Landscape session with the toolbar on the right, mouse buttons and scroll control"> | <img src="docs/images/android-system-actions.png" width="210" alt="Lock, restart and shut down actions while connected to the demo host"> |

## Platforms and downloads

Use the download listed for your platform in the release notes. A platform can keep its previous build when another platform updates. Linux desktop packages are built on Ubuntu 24.04. Build from source for other distributions. [GitHub Releases](https://github.com/nXiaoK/QuietDesk/releases)

| Platform | Roles | Download and install |
| --- | --- | --- |
| macOS 14+ · Apple silicon and Intel | Controller, host | Universal `-macOS-universal.dmg` or `-macOS-universal.zip`. Move QuietDesk to Applications |
| Windows 10 / 11 · x64 and ARM64 | Controller, host | Native Rust / Win32. Choose the `-Setup.exe` installer or portable ZIP for your architecture. [Windows guide](docs/windows.md) |
| Linux · Debian-family amd64 / arm64 | Controller, attended X11 / Wayland host, unattended X11 host | Download the `.deb` for your architecture (Ubuntu 24.04), or build from source. [Linux guide](linux/README.md) |
| iOS / iPadOS 17.0+ | Controller, view-only screen sharing during temporary assistance | Re-sign and install the `-iOS-unsigned.ipa`. System screen broadcasting requires the app and broadcast extension to be signed for the same accessible App Group. [Mobile guide](docs/mobile.md) |
| Android 10 / API 29+ | Controller, root-free host | Signed `-Android-arm64-v8a.apk` or `-Android-universal.apk` with arm64-v8a and x86_64. In-app updates are verified before installation. [Mobile guide](docs/mobile.md) |

macOS, Windows, iOS and Android verify their own release manifests with Ed25519. On iOS, QuietDesk checks the manifest in the app and you install the IPA with your chosen tool. [Update security](docs/security.md#应用内更新)

## Quick start

1. Open local sharing on the host and turn it on. The Mac needs Screen Recording permission, and remote keyboard and mouse input also needs Accessibility. On Android, approve screen capture for the current share and enable the Accessibility service if you want remote control. [Permissions](docs/usage.md#permissions)
2. On the same LAN, create a connection on the controller. Enter the host address, sharing port (default `5908` on Mac, Windows and Android, or `9999` on Linux) and pairing code. You can also paste a `quietdesk://` invitation, or scan a QR code generated locally by the host with QuietDesk for iOS or Android.
3. On mobile, leave the pairing code blank to request approval from a compatible Mac, Windows or Android host. An Android host must have a pairing code and active sharing. Request approval over its LAN or embedded-network address. Compare the digits shown on both devices, accept and trust the device on the host, then confirm on your phone or tablet. Future connections can use the credentials granted to that device. [Connection approval](docs/security.md#连接审批与设备信任)

You can also sign in to the same QuietDesk account server on both devices. Open **My Devices** for a device on your account, or choose **Connect by device ID** and enter the other device's ID and verification code or fixed password. [Device ID and trust guide](docs/account.md#通过设备-id-连接)

In the account portal, you can enable two-step verification, approve new devices and revoke browser sessions. macOS, Windows and Android hosts can manage access lists and report cross-account visitors. [Account security and device approval](docs/account.md#账号安全与设备批准) · [Visitor lists and reports](docs/account.md#来访名单与举报)

## Connection routes

- **Direct LAN connection.** A Mac can advertise its share over Bonjour. macOS, Windows, iOS and Android can discover these devices. A controller with Wake-on-LAN support can send a wake packet to a saved device. [Discovery, direct connection and wake](docs/usage.md#发现直连与唤醒)
- **QuietDesk account.** Connect to devices on your account from My Devices. QuietDesk tries available LAN, personal network, public network and platform relay routes. You can add a personal Headscale network or a Tailscale tailnet to your account. Across accounts, device ID connections use temporary access on the server's public network or a platform relay. [Personal networks](docs/account.md#个人线路) · [Server deployment](server/README.md)
- **Tailscale and Headscale.** macOS, Windows, iOS and Android have two built-in nodes that can stay online at the same time. Use `tailscale:100.x.y.z` or `headscale:100.x.y.z`. QuietDesk picks a network based on peer visibility and shows the P2P or DERP path when it can determine it. [Dual-network guide](docs/tailscale.md)
- **Self-hosted relay.** Mac, Windows, iOS / iPadOS and Android controllers can connect through a self-hosted node. Windows supports manual relay connections and can register a host on an account-synced node. Supported pairs can try QDP1 UDP hole punching. On Mac, you can measure, compare and save route quality results. [Sync relay nodes](docs/relay.md#账号同步的自托管中继) · [Node deployment](relay/README.md)
- **TCP port mapping.** Mac, Windows, iOS and Android controllers can reach an approved remote TCP service through a local loopback port. Same-account mapping supports Mac, Windows and Android hosts. [Port mapping](docs/usage.md#tcp-端口映射)

## Session features

- **Video and sound.** Encrypted UDP is preferred, with adaptive Cauchy RS error correction, sender backlog throttling and TCP fallback. H.264 is the compatibility codec. Supported pairs can use HEVC, HEVC 4:4:4 or AV1 when both endpoints pass their capability checks. Mac-to-Mac settings go up to 240 fps and 100 Mbps. Actual performance depends on both devices, displays and the route. Where supported, QuietDesk can cap the encode size to viewport pixels, refine still frames, switch remote displays and play 48 kHz Opus system audio. Windows-to-Windows sessions can play 5.1 or 7.1 surround when the audio endpoints have matching layouts.
- **Control and files.** QuietDesk negotiates an independent cursor on connection. It supports a view-only lock, on-demand clipboard text and image retrieval, chunked file transfers approved by the recipient each time, and simulated typing when the host supports it. On iOS, iPadOS and Android, the session shows the lock, restart and shut down actions the host supports. [Full user guide](docs/usage.md) · [Security model](docs/security.md)
- **Touch and physical input.** Phones and tablets use a black stage with the toolbar at the bottom in portrait or on the right in landscape, plus an in-session operations panel. Switch between touch and pointer modes, use the input method or two-page computer keyboard, and send key combinations. iPadOS and Android support external keyboards and mice, with relative pointer capture where the OS and host allow it. [Mobile session controls](docs/mobile.md#远控会话)

## Guides

- [Full user guide](docs/usage.md) · [Windows](docs/windows.md) · [Linux](linux/README.md) · [iOS / iPadOS and Android](docs/mobile.md) · [Browser controls and view-only TV access](docs/guides/browser-access.md)
- [Accounts and device IDs](docs/account.md) · [Tailscale / Headscale](docs/tailscale.md) · [Platform and self-hosted relays](docs/relay.md) · [Node deployment](relay/README.md) · [Security and privacy](docs/security.md)
- [Development](docs/development.md) · [MIT license](LICENSE)
