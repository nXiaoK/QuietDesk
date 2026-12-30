# Session serial bridge

macOS 14 or later, native desktop host to native desktop viewer. The host
reads one selected serial port and the viewer writes to one selected serial
port. Both endpoints use an already available serial driver and 115200 baud,
8 data bits, no parity, one stop bit and no flow control. Both must grant
this specific operation in person. The regular negotiated desktop input
permission must also remain active. Start from a personally paired session
using a pairing code or a full-scope account credential. Presentation,
screen-wall and desktop-only scoped sessions omit
the serial bridge. The host checks the unlocked console, desktop pause,
privacy curtain and built-in display dimming before forwarding.

In the host's **本机共享** view, open the inbound session's **串口转发…**.
Select a port and choose **批准读取并发送请求**. In the viewer's live
session, choose **审核串口转发请求…** from the notice or session controls.
Select the output port and choose **批准写入并开始** or **拒绝**.
The session controls list the peer, direction, local device and activity.
Use **立即停止** or end the corresponding session to stop. Console lock, desktop
pause, permission withdrawal, unplug, I/O failure or desktop disconnect
ends the grant. The idle and approval deadline is 30 seconds and the
absolute deadline is five minutes from the offer. Reopening or reconnecting
requires both approvals again.

The picker lists only local IOKit serial callout devices. An existing
OS/vendor driver must expose a compatible port to the local user. The
user's selection is tracked by the registry entry and device node.
The opened descriptor is bound to that device for the life of the grant.
The OS may return busy at open, and advisory locking plus terminal
exclusivity prevent conflicting QuietDesk grants and ordinary competing
new opens where supported by the driver. Other processes that already hold
the terminal may still interfere if their driver supports concurrent opens.
The source's input buffer is cleared before forwarding starts. Stop
discards the destination's pending app data and requests a flush of its
pending serial output. A chunk already sent can arrive before the stop
notification. Data already delivered to hardware cannot be recalled.

## Wire contract

Capability 20 and message 75 use the authenticated desktop control
connection. Each payload is one opcode followed by a 16-byte UUID.
Only data carries additional bytes, between 1 and 1024. The host sends
offer (1) after local approval. The viewer sends accept (2) after local
approval. The host sends one data chunk (3) and waits for credit (4) from
the viewer before reading more. Credit confirms the destination OS accepted
the entire chunk, and says nothing about delivery by the device. Either
peer can send stop (5). All traffic after offer must match the current
grant UUID, phase and direction. There is no remote device name, device
path, command, enumeration or raw USB request in the protocol. Grants and
serial contents are kept in memory and are scoped to this connection.

## Device and release matrix

| Category | Public system interfaces and compatibility | Distribution and acceptance |
| --- | --- | --- |
| Serial, macOS → macOS | **Implemented, synthetic transaction verified.** IOKit serial device discovery and BSD termios. Only the fixed serial profile above is supported. Windows COM ports and other pairings are unimplemented. | Uses an already installed driver. No driver payload or installer changes. Physical adapter compatibility, contention with third-party tools and a two-Mac GUI session remain unverified. With isolated hardware, send a known binary record from a serial instrument simulator to a receiving terminal/logger and compare its bytes. |
| Scanner | **Unimplemented.** macOS [ImageCaptureCore](https://developer.apple.com/documentation/imagecapturecore) with `ICScannerDevice`, or Windows [WIA](https://learn.microsoft.com/en-us/windows-hardware/drivers/image/developing-a-wia-scanner-driver) for devices already supported by the platform. | Validate the OS/vendor scanner driver and signed distribution separately. In an isolated two-machine test, select one scanner, scan a synthetic page in a real application and verify output, cancel, busy and unplug. Assess a platform-specific virtual scanner driver only if an application must discover the device through its native scanner API. |
| USB | **Unimplemented.** [USBDriverKit](https://developer.apple.com/documentation/usbdriverkit) for qualifying custom devices on macOS, or [WinUSB](https://learn.microsoft.com/en-us/windows-hardware/drivers/usbcon/windows-desktop-app-for-a-usb-device) for a device interface with the WinUSB function driver. Neither API gives arbitrary applications a remote USB device. Bulk storage has no entry or wire operation. | Any custom macOS extension would need [Apple-issued DriverKit entitlements](https://developer.apple.com/documentation/driverkit/requesting-entitlements-for-driverkit-development) and signed System Extension distribution. Any Windows driver package would need the applicable [Microsoft signing](https://learn.microsoft.com/en-us/windows-hardware/drivers/install/kernel-mode-code-signing-requirements--windows-vista-and-later-) and installation path. Validate one approved USB interface and app transaction, rejection of other interfaces including storage, and unplug/reconnect on clean test machines. |
| Smart card and security key | **Unimplemented.** Scope a standard signature to [CryptoTokenKit](https://developer.apple.com/documentation/cryptotokenkit/using-cryptographic-assets-stored-on-a-smart-card) or a Windows [smart-card provider/minidriver](https://learn.microsoft.com/en-us/windows-hardware/drivers/smartcard/smart-card-minidriver-overview) with a local system or vendor PIN UI. | Use a supported OS/vendor driver and synthetic certificate first. Verify one known challenge signature from a real application after local confirmation, then verify rejection, cancellation, timeout and card removal. PIN entry, PIN transport, raw card traffic, and export of private keys or other credentials are outside the proposed interface. |

Run `scripts/run-mac-serial-bridge-checks.sh`. It uses production
session extension dispatch, the existing TLS control transport bound to
loopback, and two disposable pseudo-terminals for the positive transaction.
Other PTYs verify isolation, occupied port, unplug, disconnect and release.
The PTYs are supplied by the check process and never enter the product
picker. No real device or driver installation is needed. Revert the RWP-77
feature commit to remove the capability and UI. There are no persistent
grants or database migrations.
