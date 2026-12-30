# Mac remote applications

Mac hosts and supported viewers negotiate remote applications (26) and session
permissions (2). Message 79 uses JSON over the ordered control connection.
Neither end sends it on a legacy connection.

## Choosing the session mode

* An ordinary personal desktop session can switch to an app and back. Without
  the new fields and with the host restriction off, desktop behavior is unchanged.
* A viewer requesting apps only offers the TLS role `quietdesk-app/1` for the
  session. Keep the role across routes, approval and retries. Never retry a
  rejected apps-only request on a desktop role. A host enforcing apps only may
  also restrict an incoming personal connection on the normal control role.
* The host fixes the mode at authentication. A restricted hello sets
  `applicationOnlyV1` to true, advertises no desktop displays or desktop actions
  and requires media transport and capability negotiation. A requesting viewer
  must reject an ordinary hello. Both peers require capabilities 2, 26 and 27
  for a restricted session. Missing agreement is a connection failure.
* The initial 640 by 480 size reserves a decoder surface. It describes no
  captured display. The host may stage video preferences and exchange a
  catalog, but does not start capture or accept remote input until selection.
  The viewer must not display a video frame before the selected stream is
  bound. The host ends an unselected session after 180 seconds. Cancelling the
  first picker disconnects.
* A restricted session excludes desktop switching, desktop actions, remote
  audio, automatic clipboard sync, clipboard readback and other desktop tools. Reopening the picker changes
  the app or window within this mode. Losing the source never enables desktop
  capture.

## Window access

The Mac host checks its own active, unexpired unattended grant against the
authenticated connection and same-account device. This permits discovery of
open application windows even when manual sharing is off or registration-only.
An ordinary approval or trusted-device connection does not inherit that grant.
The host rechecks the local sharing revision, owner and permission at selection.
Only locally registered apps can be launched, with registered sharing enabled.

## Viewer requests

Each request carries an operation and a UUID id. The limit is 4096 bytes.

* list asks for a fresh catalog. dismiss cancels previews for the matching list id.
* select refers to the current catalog by applicationID and optionally windowID.
  Omitting windowID selects all eligible windows of that app on the chosen screen.
  The optional boolean activate requests focus. False or absent leaves the
  foreground application alone. An entry with no windows is a host-registered
  launch target. Both activation and launch require activate set to true and
  host control permission. A viewer cannot supply a path or arguments.
* desktop explicitly requests a return to full display capture. Both ends
  reject this operation in an apps-only session.

## Host replies

The envelope is limited to 192 KiB. Labels contain 1 to 256 UTF-8 bytes and
exclude control characters. The catalog and its images stay in session memory.

* catalog echoes the list id. Its applications array holds up to 96 entries.
  An entry has an opaque UUID id, name, 32 lowercase hex characters in key for
  favorites, and windows containing UUID id and title. IDs are distinct across
  one catalog, with at most 192 windows in total. Refresh replaces the catalog.
  A window may set the optional boolean `requiresRestore` to true. Missing or
  false means the normal visible-window behavior. Only an authorized unattended
  controller can restore a hidden or minimized window, with activate set to
  true. An app selection prefers its visible windows. If all are hidden or
  minimized, it requests restoration of the first eligible window. The host
  verifies an unambiguous identity and waits for stable on-screen geometry
  before capture. Discovery alone never activates or restores a window.
* thumbnail carries the list id, windowID and base64 jpeg of up to 24 KiB.
  Ignore images that no longer match the current catalog. Verify dimensions
  before rendering.
* state echoes a select or desktop id. A selection has a UUID epoch, name,
  optional windowTitle, and a focused boolean. Only a matching desktop reply
  may omit selection. An unsolicited state has no id and updates an active
  application source. A new source or changed geometry receives a fresh epoch.
  Display state 37 carries the actual video dimensions and canvas binding.
  A restricted session exposes one application surface. A matching source
  epoch, canvas binding and presented frame must precede control.
* failure echoes the request id and carries a bounded error. Keep the previous
  selection if capture has not changed. If a selected source disappears or the
  host cannot maintain its scope, terminate without restoring the desktop.

While a selection is active, input messages carry applicationEpoch. The host
requires an exact match, including the absence of the field on the desktop.
A matching epoch grants no permissions. The ordinary input gate, current
target ownership, focus and the hit-tested window must still permit delivery.

## Switching the Mac input source

A Mac host can advertise `applicationInputActionsV1` in its hello. A restricted
hello still omits the desktop `inputActions` field for legacy viewers. Without
the new flag, viewers must not send `switchInputSource` for an app or window.

Send this action on the ordered input channel with the current
`applicationEpoch` only after presenting the selected stream. The Mac checks
control permission and the selected keyboard target before changing its
system input source. It checks them again after input context activation
before confirming the change through `inputStatus`. The input source belongs
to the Mac user session and can affect other apps.

## Local composition in a single window

A Mac viewer and host can negotiate `applicationText` (30) with
`remoteApplication` and `sessionPermissions`. For a single window only,
the controller runs its own text input context. Marked text and candidate
selection stay local. A commit uses ordered input with kind `keyDown`,
keyCode and flags zero, isRepeat false, independentCapsLock absent, the
current applicationEpoch and an optional `applicationText` string of 1 to
20 UTF-16 units without control characters. Split longer text at Unicode
scalar boundaries. There is no separate key-up for the commit.

The host checks the negotiated capability, input permission, focused window
and epoch on its ordinary input queue. It posts a Unicode key pair only to
that process. Decline datagrams, other scopes and stale epochs. Unhandled
physical keys and shortcuts keep their existing semantics. Without agreement,
omit the field and use the previous keyboard path.

## Input method candidates

Mac peers can negotiate capability 29 (`applicationCandidates`). The host
sends message 81 on the ordered control channel. The first 16 bytes are the
current selection UUID in network order. A UUID alone clears the panel.
Otherwise the remaining bytes contain one JPEG up to 96 KiB, 1800 pixels
wide and 640 pixels tall. Ignore other epochs and expire inactive panels.

Only scoped keyboard input can start capture. Require view and input permission,
an active foreground target and one nearby floating window verified against
the active input method. Check the window, source and focus again after
capture. Capture this window independently, without the desktop, child
windows or pointer. Selection keys follow the ordinary input path. If the
panel is unavailable, viewers can compose locally and send confirmed text
using the existing application-scoped typing request.

## Explicit paste

Mac peers can negotiate directPaste (28) on the ordered control channel.
Message 80 carries a nonzero increasing UInt64 gesture number in big endian,
a flags byte (bit 0 for files, bit 1 for an application epoch), the optional
16-byte UUID of the active selection, and an action byte. A zero action aborts.
Actions 1 and 2 signal ready from host and commit from viewer respectively.
All three have no body. Otherwise the action is the existing clipboard message
kind and the remaining bytes are its payload. Only begin, entry, chunk and end
flow to the host. Receipts flow to the viewer and cancellation can flow either
way. Manifests, pulls and other messages are forbidden.

The controller starts one transfer per explicit Command-V. This authorizes
that paste within the host's current control and file or clipboard grant.
The receiver materializes all items, asks the viewer to confirm its original
focus and checks the selection, foreground window, clipboard generation and
permission ticket again before writing the Mac pasteboard and posting one
Command-V to that process. Stop on cancellation, a new copy, lost focus,
timeout or session end. Never automatically retry. Ordinary clipboard transfers
and drag-and-drop retain their own approval policy.
