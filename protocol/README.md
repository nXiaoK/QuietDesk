# Desktop wire registry

[registry.json](registry.json) owns the message and capability numbers. The
registered message payload limits exclude the four-byte big-endian frame length
and the one-byte kind. The existing frame ceiling is 16 MiB including the
kind. Many legacy handlers impose smaller limits per operation. The table
records their outer limits and preserves historically accepted framing
behavior. Message 48 is Apple-only. It retains its existing value and is
unrecognized by Rust.

`control` means TLS desktop control, either with `quietdesk-control/1` or
with the legacy no-ALPN fallback. The TLS auxiliary channels are
`quietdesk-media/1`, `quietdesk-bulk/1`, `quietdesk-mapping/1` and
`quietdesk-files/1`. A screen-wall thumbnail uses a dedicated TLS role,
`quietdesk-screen-wall/1`. The Mac host accepts frame acknowledgements
on that connection and keeps it out of the interactive control path.
Media datagrams use a separately bound DTLS path with
their own record kinds and length ceiling. Keep those record kinds distinct
from this framed message namespace. Approval, relay signaling and account
requests also have separate framing.

### Interactive media input

The optional media request and offer flags `datagramInteractive` and
`reliableInputV1` enable acknowledged clicks, wheel, gestures and keyboard
events. They use the verified DTLS media association of this attempt. Kind
12 contains a bounded sequence of two-byte big-endian lengths followed by
ordinary input JSON objects. Each object carries a positive UInt64
`reliableSequence`. Kind 13 is the contiguous UInt64 acknowledgement in
network order. Acknowledgement indicates that the receiver has retired
these events. It grants no permission and does not confirm OS injection.
The initial sequence is one. Negotiation failure keeps existing TLS input.

Both paths share the same receive window and preserve the original sequence
and application epoch on fallback. A release, input-source switch or text
request flushes outstanding events onto the ordered control connection.
Motion and drag use kind 7 and a separate `pointerSequence`. They never enter
the acknowledged queue. Revalidate permission and canvas when draining a gap.

A host requiring stream-scoped input advertises `streamInputV1` only after the
viewer requests all three flags. Every input datagram then carries
`inputStreamV1` with `sessionID`, `transportEpoch` and `codecEpoch`. The host
checks the committed stream and current capture binding. Uncommitted packets
cannot advance acknowledgements. Keep scoped input on TLS behind the viewer's
commit until a subsequent frame proves that the host resumed the same stream.
Preserve the binding when handing a packet to TLS. Unextended viewers use
ordered TLS for such hosts. Temporary assistance
keeps its existing permission-scoped input path.

### Capability negotiation version 1

The host includes optional Boolean `capabilityNegotiationV1: true` in its
existing Hello. The sender omits the field when adding it would exceed the
existing 4 KiB JSON ceiling. After accepting that authenticated Hello, a supporting viewer
sends one kind 51 offer. The offer itself signals viewer support. The host
responds with one offer only after accepting the viewer's offer. The payload
is a list of big-endian unsigned 16-bit identifiers, at most 128 bytes. The
empty set is valid. Implementations ignore unknown IDs and collapse repeated
IDs within one offer. A second offer, an unsolicited offer at a viewer, an
odd-length offer or an oversized offer is a protocol error. Offers are bound
to the current authenticated control connection and are discarded with that
connection. Capture, initial stream settings, and first-frame credits proceed
without waiting for negotiation.

Each side computes the intersection of its implemented capabilities and the
received offer. Capability 1, `textChat`, retains its RWP-01 identifier and
consent vectors. Normal Windows sharing and the interactive Win32 viewer offer
the extensions implemented by their session tools. Each temporary assistance
endpoint keeps the capability set of its separate admission path. The fixtures
exercise the full contracts below. Existing keyboard, clipboard, and standalone
file paths keep their platform-specific admission and cancellation behavior.

[Desktop transition confirmations](DesktopTransition.md) use capability 25
and kind 78 on a separately admitted control stream. Ordinary sharing does
not offer this extension.

### Updating and checking

Add a new number to the registry and run `python3 scripts/check-wire-registry.py
--write` to regenerate the checked-in Swift and Rust bindings. Existing build
and interop scripts check these bindings without rewriting them. Preserve
every published number and rebase before assigning a candidate number. Coordinate
changes to an unpublished allocation with its downstream owners.

[Fixtures](fixtures/rwp-01/) contain frozen Swift- and Rust-encoded framed
bytes for a legacy Hello, the same Hello with an unknown field, the legacy
H.264 first frame and its acknowledgement, and a capability offer.
`vectors.json` records expected intersections, protocol error categories and
chat policy outcomes. The Swift fixture generator uses a synthetic 32×32
picture. Rust consumes it, re-encodes its decoded packet and emits its own
serialized Hello and offer, which Swift then consumes. The interop check also
runs a live, synthetic 640×360 stream in both directions over loopback TLS,
including through an opaque TCP forwarder.

Run `scripts/run-windows-interop-checks.sh --capabilities-only`. To check a
specific old Rust build, set `QUIETDESK_BASELINE_PROBE` to its absolute
executable path. The script runs it as both viewer and host.

### Session permission snapshots (RWP-18)

Capability 2 allows kind 52 on the authenticated desktop control channel from
host to viewer. After capability agreement, the host sends its current snapshot
and subsequent revisions. The JSON object contains `sessionID` (UUID),
`revision` (positive UInt64, strictly increasing within the session), and
`grants` (UInt32). Bits 0–9 are view, input, clipboard to host, clipboard to
viewer, files to host, files to viewer, recording, chat, system summary, and
power. Bits 10–15 are annotation, pen, touch, talk to host, talk to viewer,
and screenshot. A viewer saving an authorized screenshot needs the current
view and screenshot grants. Recording has its own grant and consent exchange.
Unknown bits convey no permission to an implementation without the
corresponding operation. A viewer drops old revisions and refuses a different
session ID on the same connection. Reconnect creates a fresh mirror.

Use one `SessionPermissionGate` at the host per admitted session and locally
authenticated actor/target. The host creates the session ID. Viewer identity
and target binding come from authenticated admission and never from the peer's
message body. Authorize at queue admission and call `perform` with the same
ticket and required permission at the final bounded effect. A policy change
invalidates previously issued tickets, including after regrant. A replacement
gate also starts with no valid tickets from its predecessor. Policy updates
and effects share a lock. An already committed effect may finish. Queue
handlers must return to the gate before each independent write, delivery, or
input injection. Indefinite tasks must use the removed permissions returned by
`replace`/`end` to cancel subscriptions or transfers and release pressed keys.
Schedule `end` and the same cleanup at the local grant deadline. The monotonic
deadline also denies further effects if that callback is delayed.

Map platform and legacy inputs to the same gate, including data sent through an
auxiliary channel and pending callbacks. Long-lived pairings may seed the gate
from current legacy settings, including existing OS and clipboard policies.
Temporary assistance (RWP-28) supplies explicit grants, a short local deadline,
and a new binding per admission. If the peer cannot represent the restrictions
required by a workflow, the admitting host may decline admission. The mirror
is display and outbound policy information. The host gate remains authoritative.
An endpoint should offer a capability when its native handlers own the
corresponding entry points. RWP-02, 19–22 and 28 use the same contract across
platforms.

### Chat

Kind 53 requires capabilities 1 and 2. Use one `SessionChat` on the serial
owner of the authenticated control channel, bound to the snapshot session ID.
Both peers send a consent event before exchanging text. A JSON packet carries
`sessionID` and a positive, strictly increasing UInt64 `sequence` per sender.
It has either Boolean `consent`, or `text` and `recipientConsent` (the sequence
of the recipient's current positive consent). Text is 1–1024 UTF-8 bytes. The
whole JSON payload is at most 4096 bytes; sender and receiver admit at most one
text delivery every 100 ms. Display accepted text as plain text.

The host gates text delivery and send with `chat`. Always process consent
changes on a negotiated channel. On host permission removal reset consent,
drop pending text and send a withdrawal. Revalidate the old ticket if delivery
is deferred. For an authenticated resume of the same conversation, discard
the old connection, retain both high-water counters and reset both consents.
Exchange fresh consent and accept only text addressed to the new consent epoch.
A new session starts with fresh counters and no consent. The core has no
transcript, retry queue, or command execution.

### Recording consent

Capabilities 2 and 3 enable viewer-to-host request 54, host-to-viewer decision
55, and bilateral stop 56. Each carries `sessionID` and a positive monotonic
UInt64 `request` scoped to the connection. A request also carries Boolean
`remoteAudio`, false by default at the local viewer. A decision carries
Boolean `allowed`. Stop has no additional fields. There is one active consent
exchange and a 30-second local pending deadline at each end. Schedule
`expire` at that deadline and send the returned stop to clear the peer state,
including when an approval was already in flight. A host UI response
must use the ticket from that request. On the host, authorize view and
recording at request time and recheck the original permission ticket before
approval. Hold the recording indicator at both endpoints during the authorized
period, and show actual file and track state from the local recorder.

The viewer request follows an explicit local recording action. The viewer may
open/write the recording only using an approved `RecordingTicket`; queued
sample writes carry that exact ticket. Stop, permission withdrawal, disconnect
and lifecycle teardown invalidate it before finalizing any already written
segments. Apply a revoked snapshot and any stop on the same serial owner used
for sample commits. A previous approval cannot authorise a new recording.
The default omits remote audio and local microphone consent is a separate
platform concern. Use a fresh state machine and request on reconnect. The
consent result conveys permission, and the recorder reports disk/format
outcomes independently.

### System summary

Capabilities 2 and 4 enable viewer-to-host request 57 and host-to-viewer result
58. On the authenticated control connection, a request carries the snapshot
`sessionID` and a fresh UUID `id`. The reply echoes both and carries exactly
one of `summary` or `failure` (`denied`, `unavailable`). A partial summary may
include OS version, architecture, hardware model, logical processor count and
memory in MiB. Omit unknown fields, and use `unavailable` if no fields are
available. Each string is a single display label of at most 128 UTF-8 bytes.
Keep names, identifiers, network information and other inventory off this
contract. The existing Hello platform field continues to describe the host
platform.

Use `SessionSystemSummaryQuery` with one outstanding viewer request and a
10-second local deadline. Discard stale replies, clear the summary on
permission removal or disconnect, and use fresh request IDs. The host
validates the request against the bound connection, authorizes
`systemSummary` before local collection and rechecks the same ticket before
replying with data. Cache local OS facts or rate-limit collection per session.
Only an explicit tool request should collect and disclose the summary.

### Quality preset attribution

Capability 5 allows optional `presetID` on existing stream settings request
18, subject to the existing live settings support. The tag is 1–64 ASCII
letters, digits, period, hyphen or underscore. Apple handlers may use the
existing `SessionQualityPreset` raw value. The host validates and applies the
ordinary explicit `settings` with its existing limits. An unknown or invalid
tag has no effect on those values. The existing result 19 is authoritative
for what actually applied. Keep saved custom values in local settings and
omit the tag when sending a custom selection or talking to a legacy peer.

### Windows system-audio surround

Capability 23 allows desktop audio control message 38 to carry a `speakerMask`.
The viewer offers its active WASAPI layout and the host confirms the mask after
opening a matching capture stream. The supported masks are `0x0003` for stereo,
`0x003f` for 5.1 with rear surrounds and `0x063f` for 7.1. Older peers and
mismatched endpoints use the existing 48 kHz stereo stream.

The accepted epoch binds the mask to audio frame 39 or DTLS record kind 9.
Surround frames use header version 2 with six or eight channels and Opus
mapping family 1. Stereo and separately authorized push-to-talk keep version 1.
On endpoint loss, a disabled status can carry `retryStereoEpoch` matching the
active surround epoch. The viewer can then open a fresh stereo subscription.
The [Rust session tests](../windows/core/tests/loopback.rs) exercise recovery
and compatibility with older peers.

### Power action results

Capability 6 allows optional `powerOutcome` on desktop action result 36.
Use the existing request 35, request ID, Hello action flags and confirmation
flow. The host checks input and power grants at the action's final local
submission boundary. Viewing alone provides neither authorization. Preserve
the ordinary result ID and error string for older viewers.

For lock, restart and shutdown, the outcome can be `submitted`, `denied`,
`failed` or `unconfirmed`. Submitted means the local system accepted the
request for execution. It conveys no observation about the final machine
state. A lost reply, disconnect or unfamiliar outcome remains unconfirmed. An
explicit system error is preserved even if the result also says submitted.
Keep the existing timeout and avoid automatic retries of power actions.

### Handler integration

On Apple platforms each connection owns an `AppleSessionExtensions` instance. Its read-only `capabilities` supplies the live negotiation to typed tool handlers, including the viewer permission mirror. Fetch it at the handler boundary. Ending the connection clears it.

| Work package | Integration boundary |
| --- | --- |
| RWP-02 and RWP-19 | Register a host gate and viewer mirror in each Apple session. Use the gate for legacy and extended operations at their existing dispatch points. Serialize recorder commits, render consent on both sides, and report actual disk and system outcomes. |
| RWP-20 | The Windows session drawer publishes ordinary-session permissions, exchanges chat consent, requests summary facts, and confirms or withdraws recording. Power submission uses the ordinary session gate and its existing action result. Existing input and clipboard changes still use their platform handlers. Run `scripts/run-windows-recording-checks.sh` for independent decode of synthetic H.264, HEVC, and optional Opus recordings. |
| RWP-21 and RWP-22 | Read the viewer mirror and current tool state through the Swift session or Rust JNI. Clear pending requests, consent and subscriptions on lifecycle teardown. Publish capability IDs only for implemented paths. |
| RWP-28 | Create a separate binding and local expiry for each approved guest. Seed only the grants explicitly approved for that session. For files to the guest, obtain the host user's selection and limit each local ticket to that approved transfer in the handler. |

Run `scripts/run-session-tools-protocol-checks.sh` for the isolated handlers
and [RWP-18 framed samples](fixtures/rwp-18/). Both cores emit and consume the
other core's frames. The checks use synthetic policy, text, recorder callbacks
and OS facts. Run the RWP-01 loopback check for first-frame and baseline
connection compatibility.

### Collaboration (RWP-33)

[Collaboration v1](Collaboration.md) covers annotation, directional voice,
pen, touch, participant pointers, control handoff and reverse sharing. The
native endpoints offer the subset their role and platform can handle. The
registered IDs and the cross-language fixtures are shared by those endpoints.

### Other session capabilities

| IDs | Feature and implementation reference |
| --- | --- |
| 12, 13, 19 | [Host camera, PDF transfer for printing and one-time print queue](SessionPeripherals.md) |
| 14 | [Interactive terminal between two Macs](InteractiveTerminal.md) |
| 15 | [Gamepad state and vibration](SessionGamepads.md) |
| 20 | [Serial bridge between two Macs](SessionSerialBridge.md) |
| 21 | [Read-only presentation membership and raised hands](Presentation.md) |
| 22 | [Linux session microphone](SessionMicrophone.md) |
| 23 | [Windows system-audio surround](#windows-system-audio-surround) |
| 25 | [Desktop transition confirmations](DesktopTransition.md) |
| 26, 27 | [Mac remote applications, windows and apps-only sessions](RemoteApplication.md) |

### Input blocked by an elevated window

When a Windows host and a viewer both offer `independentAnnotations` (32),
each endpoint keeps its own strokes and sends only changes to its own layer.
A clear affects only the sender's layer. This adds no message types or rights.
It requires `annotation`, `sessionPermissions`, a committed media canvas and
current view and annotation grants. Without agreement the Windows host keeps
echoing accepted marks. Native Mac and Linux boards retain their existing
independent layer behavior.

After both endpoints negotiate `inputBlockNotice` (31), the host may send
control message `inputBlockNotice` (82) only to the viewer whose input was
blocked. The payload is one unsigned byte. Code 1 means an elevated Windows
window blocked input. Ignore unknown codes. No window, process or pointer
metadata is transmitted. Send immediately, then at most once per 10 seconds
per connection.
