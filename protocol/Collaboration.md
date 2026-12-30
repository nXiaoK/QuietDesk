# RWP-33 collaboration v1

IDs and limits are registered in [registry.json](registry.json). The five base messages (59–63) and later extensions described below travel on the authenticated, reliable control connection. An endpoint advertises each capability only after its platform handlers can commit and release that feature. Hello stays unchanged. A legacy Hello or a missing capability intersection leaves the extension disabled.

## Admission and ownership

| Lane | Sender | Capability | Host snapshot grants |
| --- | --- | --- | --- |
| Annotation | Either endpoint | `annotation` | `view + annotate` |
| Pen | Viewer | `penInput` | `view + input + pen` |
| Touch | Viewer | `touchInput` | `view + input + touch` |
| Push to talk | Viewer | `talkToHost` | `view + talkToHost` |
| Push to talk | Host | `talkToViewer` | `view + talkToViewer` |

Every lane also requires `sessionPermissions` and current endpoint-local consent for the listed grants. Initial collaboration grants are empty. Use the existing host gate and viewer mirror from RWP-18. Each RWP-30/31 participant owns its receiver, layer, counters, and its outgoing state. The shared capture owner supplies the selected canvas generation. Annotation and voice remain independent of the current input holder. Device input still requires the host's current exclusive input holder and local system-input permission. A viewer allowed to annotate can draw on its layer with system input disabled.

Construct `CollaborationAccess` / `Access` from the completed capability handshake. Use its sending permission to gate outbound work against the current host snapshot and local consent. Construct `CollaborationReceiver` / `Receiver` for inbound work. Serialize receive, configure, timer callbacks and effect commits on the same session owner. Configure from the latest gate or mirror and current local policy before processing a message. Apply configuration effects and timer effects immediately, including while no packets arrive. Send policy changes through the host snapshot so regrant has a new revision. A locally withdrawn permission stays closed to peer traffic until that regrant. On disconnect, configure with no snapshot and discard the receiver.

On the host, authorize OS effects against the authenticated binding and exact ingress snapshot revision. The permission ticket exposes its revision for comparison before committing through the gate. A rejected ticket must leave OS state unchanged. Serialize any external focus or device changes with that commit. Cleanup effects release previously committed state even after the gate closes. Keep downstream decoder, renderer and platform queues bounded, and discard queued work from expired epochs or revoked permissions before the associated release returns.

## Canvas and input

The host supplies a nonzero canvas generation for the selected display and increments it on display, rotation, crop, or mapping changes. The host sends the optional nonzero UInt32 `canvasGeneration` and optional `canvasBinding` together in the existing `VideoStreamState` carried by `DisplayControl.state` and successful `DisplayControl.result`. The binding reuses the `CursorStreamBinding` JSON fields `sessionID`, `transportEpoch` and `codecEpoch`; both epochs are nonzero. The host uses a distinct media identity for each mapping change and retires superseded streams. The viewer enables surface lanes only after presenting a frame whose own media identity and geometry match the declaration. Missing metadata or untagged legacy frames preserve rendering, mouse controls and independent voice while surface lanes remain disabled. A generation is scoped to the connection. A change clears the remote layer and releases both contact streams. Window resizing on the viewer uses the existing display geometry transform.

All three JSON surface messages use `revision` (u64), `sequence` (u64), `canvas` (u32), `action`, and `points`. Revision is the host permission snapshot revision. Sequences start at one and increase for the lifetime of each sender and lane on the connection, including across canvas changes and regrants. Do not wrap counters. The receiver ignores older, duplicate and wrong-canvas updates. The sequence watermark also advances for validated updates dropped by rate or phase checks. A stale-revision `end` on the current canvas can release contacts using its sequence.

Coordinates are unsigned integers from 0 through 10000 inclusive, measured left to right and top to bottom in the visible frame. Map to the selected display only after checking its current generation. Processing is bounded by the 4096-byte JSON limit.

- Annotation `points` draws an independent polyline batch of one to 32 points with ID zero. Retain up to 4096 points per sender layer and accept a batch at most every 16 ms. `clear` carries an empty array and clears that layer. Transport duplicates and clearing an empty layer are idempotent. Send clear when a fresh layer is required.
- Pen and touch use `begin`, `update`, and `end`. A begin or update is a complete contact snapshot for the lane. Pen carries exactly one point with ID zero, pressure 0–10000, and signed `tiltX`/`tiltY` in hundredths of a degree from −9000 through 9000. Touch carries one to ten unique IDs in 0–9 and omits the pen fields. An omitted contact is released. Keep IDs stable and avoid reusing one within a gesture. End carries an empty array and releases the entire lane. Nonempty updates have an 8 ms minimum interval. Coalesce motion only. Preserve begin, end and contact membership changes when scheduling outbound packets.
- After 300 ms without an accepted contact snapshot, emit an empty contact snapshot and require a fresh begin. Feed stationary held contacts periodically while the pointer still exists. On focus or ownership loss, stop transmitting and release the affected injection state. Canvas changes and revocation also release active contacts.

## Microphone tracks

Each direction has its own authorization, epoch counter, encoder/decoder and jitter/playback state. The existing system-audio track keeps its existing messages. `talkControl` carries JSON `revision`, `epoch` (u32), and `action` (`start` or `stop`). A fresh local press starts a greater epoch. A stop on the current epoch closes it, a stop arriving before its start closes that epoch, and a stop for an older epoch leaves the newer track active. A stale-revision stop can still close the currently active matching epoch. New starts have a 50 ms minimum interval.

`talkFrame` prefixes the existing version-1 Opus packet with the host snapshot revision as eight big-endian bytes. The packet is at most 1100 bytes and carries stereo, 48 kHz, 20 ms Opus with a nonzero sequence and no previous-packet redundancy. Validate Opus decode and duration in the platform's audio pipeline before output. Start sequence at one for each epoch. Accept strictly increasing frames for the active epoch with a 10 ms minimum interval. After 750 ms without accepted audio the receiver closes the epoch. Late frames cannot reopen playback. Keep sending valid Opus frames during silence while the press remains active.

On physical release, microphone authorization withdrawal, OS interruption, or session end, the sender stops capture immediately, drops queued microphone frames, and sends stop while the channel is available. The receiver clears queued audio on stop, revoke, watchdog expiry, and teardown. A new grant or restored device requires a fresh press. These checks use monotonic receiver time. There is no synchronized capture clock in v1, so the sender must drop delayed media before enqueue and avoid transport backlog.

## Native endpoints

| Endpoint | Available collaboration paths |
| --- | --- |
| macOS desktop | The host and viewer register directional voice. On macOS 14.4 and later both register annotation and participant pointers, and a viewer can send tablet pen input to a capable host. [Mac session bindings](../Sources/QuietDesk/MacCollaboration.swift) |
| Windows desktop | The interactive viewer and eligible sharing host offer annotation, pen, touch and both voice directions. Host input also depends on the effective control grant and native injection support. [Viewer](../windows/app/src/win/app/viewer/mod.rs) · [Host](../windows/app/src/win/pipeline.rs) |
| iOS / iPadOS | The desktop viewer can negotiate voice. On iOS 17.4 and later it binds annotation and touch to the presented frame, with pen input on iPad. The ReplayKit screen-sharing extension offers a separate viewing session. [Mobile viewer](../ios/QuietDeskMobile/MobileViewerSession.swift) |
| Android | The collaboration-enabled desktop viewer offers annotation, pen, touch and incoming voice. Its outgoing voice offer depends on microphone availability. Ordinary Android screen sharing uses its own host capability set. [Viewer](../android/rust-jni/src/lib.rs) · [Host](../android/rust-jni/src/host_bridge.rs) |

Run `bash scripts/run-collaboration-protocol-checks.sh` on macOS with the [pinned Rust toolchain](../windows/rust-toolchain.toml). The harness exchanges Swift and Rust fixtures using synthetic actors, normalized coordinates and Opus silence. Native pen input, microphone hardware and session UI require separate platform checks.

## Participant pointers

Offer `participantPointers` only when the endpoint can handle the negotiated
lane. Annotation consent and the current `view + annotate` grant also apply.
Kind 71 carries JSON with the current permission `revision` and presented
`canvas` generation. An update has a `point` containing normalized integer
`x` and `y` in 0 through 10000 and a `caption` (the empty string for no caption). Omit `point` to clear it. Captions and labels are plain
single-line text of at most 240 UTF-8 bytes.

Only the host publishes `participant` and `label`, assigned from its own
authenticated connection records. Host forwarding scopes updates to
participants viewing the same display and restamps each delivery with that
recipient's binding. Revocation, departure and a canvas change clear the
pointer. Renderers also expire idle pointers after five seconds.

## Control handoff

Capability 17 and kind 72 are independent of presentation. The payload is one
JSON string: the viewer sends `request` or `withdraw`, and the host sends
`grant` or `reset`. A request records the viewer's willingness to operate;
effective permission still comes from the current host permission snapshot
and control status. An explicit local host decision revokes the old holder
and releases input before assigning the new holder. Withdrawing disables
local input immediately, and a new request after withdrawal waits for a
fresh grant. The existing local handoff remains available for compatible
older viewers that do not negotiate this lane.

## Reverse screen sharing

Capability 18 creates a separate viewing grant on an existing authenticated
desktop control connection. Only the original viewer may share a screen. The
original host can send an `invite`; this grants nothing. An `offer` follows
the presenter's local confirmation of their main display. The original host
must independently accept the proposed screen before the presenter starts
capture. Either side can send `stop`.

Kind 73 carries JSON with `action` and a UUID `id` for the request. After
`accept`, the presenter sends `ready` with integer `width` and `height` up
to 1280. Kind 74 carries the 16-byte UUID followed by a standard H.264
`VideoPacket`, up to 512 KiB total. One frame may be outstanding. The original
host sends `acknowledge` with the decoded frame's UInt32 `sequence`.
Retired IDs cannot deliver video. There is no reverse input, remote audio,
clipboard or file lane.

On macOS the original host revokes local input control before opening
playback. Forward desktop video pauses across that Mac's inbound viewers to
keep the private reverse view out of their streams. Video resumes after the
reverse window is off-screen and the capture pipeline observes a newer
compositor timestamp. The host must approve a fresh handoff to restore input.
