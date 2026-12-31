# Session gamepads

Capability 15 is negotiated over the authenticated control connection with
capability 2 (session permissions). The desktop host offers it only after a
gamepad provider has opened successfully for that session. Opening is deferred
until a valid first offer requests both gamepads and session permissions.
An unavailable provider leaves the rest of the negotiation intact. The viewer also
requires the current view and input grants and a running, unpaused session.
Legacy peers omit capability 15 and receive no gamepad traffic. Gamepad traffic travels exclusively on the control connection.

| Message | Sender | JSON payload |
| --- | --- | --- |
| 69 | Viewer | `{"device":{"slot":0,"generation":1},"sequence":1,"state":{"buttons":0,"sticks":[0,0,0,0],"triggers":[0,0]},"revision":1}` |
| 70 | Host | `{"device":{"slot":0,"generation":1},"motors":[0,180,0,0]}` |

Each payload is limited to 4096 bytes. The host checks the permissions revision
at input commit. Devices occupy slots 0 through 3 within one authenticated
session. The provider owns its corresponding virtual slots exclusively for that
session. A generation identifies one physical controller registration. Each
registration begins with a neutral snapshot and sequence 1. Later snapshots
with nonincreasing sequences and retired generations are discarded. `state:
null` releases a slot. Identical snapshots refresh the lease without rewriting
the device. A normal release, policy withdrawal, canvas loss, or transport
close clears the virtual device and its feedback. A 350 ms lease bounds held
input when a stalled link has not reported a close yet.

Button bits 0–17 are Menu, View, A, B, X, Y, D-pad Up/Down/Left/Right, left
and right shoulder, left and right stick click, then paddles 1–4. Stick axes
are left X/Y and right X/Y, in −32767…32767 with up and right positive. The
viewer applies a 15% radial dead zone to each stick and rescales the remainder.
Triggers use 0…255 after a 5% dead zone. The Windows viewer polls about every
16 ms and renews unchanged states after 96 ms.

Feedback carries four motor amplitudes (0…255) for left and right main motors
and left and right trigger motors. A zero array stops vibration. `motors:
null` retires the lease. The viewer applies feedback to the matching device
generation while it owns input, and stops vibration on removal, release, or
after 350 ms without renewal. The same device must report neutral before a
fresh registration after release.

## Platform and acceptance status

- Windows desktop viewers use the public Windows.Gaming.Input API for GIP and
  XUSB controllers. In the session input menu, **手柄转发** is enabled by default when the
  session grants input and the focused window owns it. It can be disabled
  for that window. Unsupported sessions show **手柄转发（当前会话不可用）**.
- The shipping Windows host omits capability 15 from its session offer.
  Its virtual controller provider is available only in the core test fixture.
  The Windows installer includes no virtual gamepad driver. Microsoft
  applies kernel-driver signing requirements to virtual drivers. XInput and
  Windows.Gaming.Input read physical controller state and set vibration.
  Publishing controller state to another game requires a virtual device provider.
- The macOS, iOS, Android and Linux products do not advertise capability 15.
  The Swift registry recognizes the assigned identifiers for compatibility.
- `cargo test --locked -j 2 -p quietdesk-core --test loopback rwp46` from
  `windows/` drives the host and viewer session handlers over loopback TCP
  and authenticated TLS, using a synthetic virtual device provider. It covers
  two independent slots, axes and dead zones, ordering and duplicate states,
  missing heartbeats, replacement, misdirected feedback, focus release, input
  role handoff, and disconnect cleanup.
- Physical acceptance requires an isolated Windows machine with a supported
  signed provider. Record the driver signer and version, OS, connection type,
  controller models, and game. Verify that two physical devices drive
  distinct game players, then unplug or reconnect either device, switch the
  input owner, and interrupt the network with input and rumble active. Verify
  the other player does not move or vibrate and that old input does not resume.
- Back out by reverting the RWP-46 implementation commit before enabling any
  backend in a later release. There is no persisted controller configuration.

Platform references [Windows gamepad and vibration](https://learn.microsoft.com/en-us/windows/uwp/gaming/gamepad-and-vibration) and [Microsoft kernel-mode signing](https://learn.microsoft.com/en-us/windows-hardware/drivers/install/kernel-mode-code-signing-requirements--windows-vista-and-later-).
