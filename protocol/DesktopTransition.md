# Desktop transition confirmations v1

Capability 25 (`desktopTransitionV1`) and kind 78 (`desktopTransition`) apply
only on a dedicated, authenticated control stream with negotiated capability
2 (`sessionPermissions`). Both endpoints must have explicitly agreed to both
capabilities. Normal sharing, the boot check, temporary assistance and the
mobile bridge do not offer this combination. No machine login route is
enabled by this allocation. There is no downgrade to an ordinary session.

This exchange synchronizes presentation for two locally admitted sources
within **one** connection. It confers no authority to open a desktop, to
change users or to inject input. A peer can lie about what it has painted.
The host checks its own approval, source identity and deadline on every
delivery and again before enabling input. A new connection must repeat
admission with a fresh control session ID and empty state.

## Wire format

Use the existing TLS control frame. These offsets are in its payload.
Integers are unsigned and big-endian. UUIDs occupy 16 bytes in network
order. A nil UUID, a zero epoch or revision, trailing data,
truncation, a reserved operation or the wrong direction is an error.

| Offset | Bytes | Value |
| ---: | ---: | --- |
| 0 | 1 | 1 request presentation, 2 presented, 3 request clear, 4 cleared |
| 1 | 16 | Session ID from the authenticated control binding and kind 52 |
| 17 | 8 | Surface epoch 1 or 2 |
| 25 | 8 | Current permission revision |
| 33 | 16 | Fresh random one-use UUID chosen by the host for this request |
| 49 | 16 | Media session ID, operations 1 and 2 only |
| 65 | 4 | Transport epoch, operations 1 and 2 only |
| 69 | 4 | Codec epoch, operations 1 and 2 only |
| 73 | 8 | Opening IDR frame ID, always 1, operations 1 and 2 only |

Operations 1 and 2 are exactly 81 bytes. Operations 3 and 4 are exactly
49 bytes. The host sends requests. The viewer returns only the corresponding
receipt, changing just the operation. A single request may be outstanding.
The send and receive order is that of the control stream. The media session
has its own identifier and keeps it through the switch. Its transport and
codec epochs must both increase. [Shared vectors](fixtures/desktop-transition-v1.json)
give the exact bytes of all three exchanges.

## Ordered exchange

Kind 52 permission snapshots form the following sequence. A revision missing
from the sequence, inconsistent session ID, or extra grant ends the exchange.

| Revision | Surface | Grants | Required event |
| ---: | ---: | --- | --- |
| 1 | 1 | none | Start with a blank viewer. Await local approval of this source. |
| 2 | 1 | view | Commit the opening IDR on both sides. Exchange 1 → 2 after presentation. |
| 3 | 1 | view, input | Revalidate locally. Accept input only for the current stamp and stream. |
| 4 | 1 | none | Retire the source. Clear the viewer immediately. Exchange 3 → 4 after clearing. |
| 5 | 2 | view | Bind a freshly approved source and new media epochs. Repeat 1 → 2. |
| 6 | 2 | view, input | Revalidate locally. Old input and frame work remains invalid. |
| 7 | 2 | none | End, clear and release all resources. |

On a planned switch revoke grants before retiring the old source. Stop
capture and input, release held input through the old owner, discard queued
work, invalidate pending screenshots and retire decoder and presentation
buffers. Start clearing on the zero-grant snapshot even if its request is
delayed. Do not attach the new source until the exact clear receipt arrives.
Keep the stamp, stream and request with each queued operation and verify
them at its last cancellable point. A display callback must report the
actual painted opening IDR or completed blanking. Network delivery, decoder
readiness and a paint request alone do not establish presentation.

A mismatched but well-formed receipt is discarded without a local lookup,
without consuming the pending request and without extending any deadline.
An unexpected request, malformed control record, timeout, loss of local
authority, failure to retire a source, unexpected desktop interruption,
cancellation or transport failure ends the session. Schedule a local timer
for the earliest approval, source or transition deadline and check again at
use. Signal termination and close even if permissions were already zero.
Never infer a planned switch solely from a zero snapshot or desktop event.
A terminal close supersedes every pending receipt. No later callback may
restore a previous frame, permission or connection.

## Checking interoperability

On macOS, run `bash scripts/run-windows-interop-checks.sh --capabilities-only`.
The [Rust test host](../windows/probe/src/desktop_transition.rs) closes its
loopback listener after accepting a single TLS connection. It replays two
synthetic H.264 keyframes of different sizes, both numbered one. The
[Swift viewer](../AppChecks/DesktopTransitionInterop.swift) checks the
permission snapshots, decodes with VideoToolbox and draws to an in-memory
bitmap. It checks the bitmap is empty before acknowledging the clear and
compares the final control session ID with the host's. The test also rejects
stale input tickets and requires a final revocation.

This check covers the shared TLS path with the full media commit exchange.
It uses no system desktop or real input. It cannot establish Windows
pre-sign-in access, physical presentation or continuity across a real logon.
