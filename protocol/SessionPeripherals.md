# Session peripherals

On a personal Mac desktop session with a manual pairing code or a full-scope account credential, the host can offer its selected camera or send a PDF to print. The native Windows viewer also advertises PDF receipt and support for jobs from the Mac one-time queue on personal sessions. These capabilities use the authenticated desktop control connection and negotiated session permissions. Desktop-only credentials do not grant these operations. Older peers continue their existing session.

## Camera

Capability 12 uses message 64 for JSON control (`action`, `id`) and message 65
for one frame (16 UUID bytes followed by JPEG). The host sends `started` only
after its local device picker and confirmation. The viewer sends `ready` to
allow the next frame. JPEG is limited to 96 KiB and 640 pixels per side, at up
to five frames per second. The track contains video only. Each start uses a
different UUID. `stopped` may come from either peer, and `failed` closes a
failed track. With no progress for four seconds either side ends the track.

A separate field-assistance session can send the selected rear camera from
iOS or Android to a Mac technician. The phone user starts the camera share
locally and can freeze the frame for annotation. Voice uses separate consent.
[Apple mobile sender](../ios/QuietDeskMobile/MobileFieldCamera.swift) ·
[Android sender](../android/rust-jni/src/field_camera.rs) ·
[Mac receiver](../Sources/QuietDesk/FieldCameraViewer.swift)

## PDF printing

Capability 13 uses JSON control message 66 (`action`, `id`, optional
`outcome` and optional `fromQueue`) and file message 67. The host sends an `offer` with a fresh job
UUID. Each file message prefixes its existing clipboard file-transfer message
with the 16 UUID bytes and one byte for the original kind. The restricted
transfer instance uses the existing file offer, approval, file I/O, counters
and acknowledgements. It has no system pasteboard binding. In flight, the same
authenticated session must still grant `filesToViewer`. Admission restricts
each job to a single regular PDF, at most 64 MiB, with a name of at most 120
UTF-8 bytes. The Windows viewer additionally limits the preview to 256 pages. The receiver validates the offered basename before receiving the
file and binds the file entry to that exact name. A session accepts one job at
a time and the viewer app has one system print sheet at a time.

The viewer explicitly accepts the file and separately opens its system print
panel. Transfer completion confirms receipt of bytes. `submitted` reports
that the viewer system returned success submitting to the spool, while
`finished` covers another successful print-panel outcome such as saving.
Neither status represents paper output. Either side can send `cancelled` or
`failed` to end the job. Ending an unsubmitted job closes any print panel
and removes its transfer directory when file I/O has stopped. A job already
handed to the platform spool is managed by the platform queue.

### One-time system print queue

With a supported macOS host, a macOS or Windows viewer, and the file grant active, the host
locally selects **开启此会话的打印队列** on the intended inbound session.
In the source application's Print dialog, select the temporary **QuietDesk PDF**
printer whose suffix matches the session controls. The controls also show the
loopback IPP URI for clients that let you specify a destination. The destination
accepts PDF up to 64 MiB and the intake expires in two minutes. Use the manual
PDF picker when the source application cannot submit PDF to the IPP destination.

QuietDesk launches the macOS CUPS IPP service bound to localhost, with a
private disposable spool. The queue uses the system's local printer discovery.
QuietDesk does not add a persistent printer, change the default, install drivers
or run print document contents as programs. It closes the intake after one job.
The host reviews the first page, page count and available paper/duplex settings,
then locally confirms **发送给此会话的控制端**. Only that session receives the
usual PDF offer. The viewer locally accepts it and independently picks the
destination and final options in the native print panel. The source's IPP
settings describe the input job. The destination's capabilities determine the
final print settings.

Queue intake requires capability 19, `sessionPrintQueue`, on both sides.
Queue offers set `fromQueue: true` so the viewer requires a local action
for both steps and rejects an already-seen job UUID. Sessions with older
viewers retain the existing RWP-40 approval flow.
Before send, closing the intake or losing the session discards the staged job.
Once the PDF is sent, loss of the final receipt leaves the print result
unconfirmed. Reopen the queue and submit again only after checking the viewer
queue. The viewer's queue acknowledgement does not certify paper output.

The queue uses the macOS-supplied CUPS tools and adds no signed helper or print
driver. The QuietDesk app still follows RWP-16 distribution signing. The Windows viewer receives the existing protocol, previews PDF pages in memory and submits approved jobs through the native Windows print dialog and spooler. Windows host intake needs clean-VM validation of the inbox IPP class driver and its supported formats before it can be enabled. [Windows printing guide](../docs/guides/desktop-tools.md#在-windows-打印-mac-发来的-pdf). A vendor driver would have its own
hardware and Microsoft signing acceptance. [Microsoft print platform guidance](https://learn.microsoft.com/en-us/windows-hardware/drivers/print/point-and-print-with-driver-packages)

## Reproduction and remaining acceptance

- Build the native app and use two consenting Macs. In **本机共享**, expand the
  inbound session and select **选择并共享摄像头…**, choose a device, and click
  **批准并开启**. The host session drawer shows the transition from
  **正在开启摄像头** to **正在共享摄像头** and has
  **立即停止**. The viewer gets **等待远端摄像头画面** followed by **远端摄像头**.
  Switch devices, stop from each side, and test a device becoming disconnected
  or busy, system camera permission removal, screen lock, privacy curtain and
  reconnect. The viewer’s devices drawer shows **当前会话不可用** for unsupported
  combinations. Reconnect requires another local start.
- With the existing file grant enabled, choose **选择 PDF 交给控制端打印…** under
  the same host session. The viewer sees the file name and size with **接收 PDF**
  and **拒收**. Accept, then choose **打开系统打印面板…**. Check cancel in the
  sheet, cancel or disconnect from the host, turn off the file grant, and
  retry from a new selection. The host sees **PDF 已传输 · 等待控制端打印**
  until rendering or printing ends. The viewer receives **PDF 已接收 · 可以打开系统打印面板**
  before opening the sheet. The final host spool status is prefixed
  **控制端报告：**. The viewer’s devices drawer shows **当前会话不可用** when
  permission or negotiation is missing.
- Run `scripts/run-mac-session-camera-checks.sh` and
  `scripts/run-mac-session-pdf-print-checks.sh`. Set
  `QUIETDESK_CHECK_BUILD_DIR` to an existing scratch path for the same checkout
  to reuse Swift artifacts. The checks drive the production session handlers and
  workflow actions with synthetic JPEG, temporary PDF, and a fake print panel.
  The PDF test also discovers the synthetic destination through CUPS, sends a
  generated landscape PDF through two loopback IPP services and checks
  one-time intake, local approval, replay, disconnect and spool cleanup.
  Native device picking, visible state across Spaces, system permission dialogs,
  real print sheet, print queue and paper output need physical acceptance.
- For a backout, revert the PDF feature commit first if both features are being
  removed, then revert the camera visibility fix and the camera feature commit. Neither adds persisted grants
  or modifies existing credential records.
- For an RWP-76-only backout, revert its implementation commit. The RWP-40
  PDF picker and the existing file authorization remain available.
