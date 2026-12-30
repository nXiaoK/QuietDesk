# Session microphone

QuietDesk for Linux can route an explicitly selected PipeWire input on the
viewer's machine into a temporary source on the sharing host. It uses the
authenticated desktop connection and works in view-only mode. Microphone
consent, mute and stop are independent of playback and push-to-talk.

- On the viewer, identify the intended input and its `object.serial` with
  `pw-dump`. Run `quietdesk view --microphone-source SERIAL address HOST PORT`
  and supply the pairing code on stdin. The same option can precede `invite`
  (invitation on stdin) or `account UUID` (signed-in account device).
  Check the serial again after an input reconnect or PipeWire restart.
- On the host, run `quietdesk share --session-microphone [IP:PORT]` and
  approve the screen-sharing request. Supplying only `--session-microphone`
  uses the Linux sharing default of `0.0.0.0:5908`.
- The viewer presses **Ctrl+Alt+Shift+7** to request microphone sharing.
  The host chooses **Allow microphone** in the sharing panel. The host
  selects **QuietDesk Session Microphone** as the input in the receiving
  application. The source is visible to local clients under the user's
  PipeWire permissions. QuietDesk leaves default routing and application
  access under the control of the local session manager.
- Press **Ctrl+Alt+Shift+8** to mute or resume. Press **Ctrl+Alt+Shift+7**
  again or choose **Stop microphone** on the host to revoke the route.
  The sharing panel and viewer title show the current state. A new
  request needs fresh consent. Session closure or loss of either
  participating PipeWire daemon releases the route.

Only one QuietDesk session for the same local user can capture a selected
source in a PipeWire graph at a time. The viewer reports when a source is
already in use, and the current session keeps its lease while muted. Another
QuietDesk session can use a different source or graph at the same time.
Local recording applications can still use the source.

The desktop package uses the native userspace PipeWire client library.
A session manager is needed for input selection. The acceptance target is
PipeWire 1.0 with WirePlumber 0.4 on Ubuntu 24.04 ARM64. Camera mapping,
Windows and macOS virtual devices, signed drivers and commercial meeting
applications remain open.

## Wire format

The authenticated control channel carries message 77 after both roles
negotiate capability 22. The payload starts with a one-byte tag and a
nonzero unsigned 64-bit request ID in network byte order. The viewer
increments the ID for each request. The ID identifies one consent
attempt within one transport connection.

| Tag | Description | Body after request ID |
| --- | --- | --- |
| 1 | Viewer requests sharing | Empty |
| 2 | Host approved and published the temporary source | Empty |
| 3 | Either party declines, fails or stops the matching route | Empty |
| 4 | Viewer sends one period of audio | 1,920 bytes of mono S16LE at 48 kHz |
| 5 | Viewer mutes and host clears queued samples | Empty |
| 6 | Viewer resumes | Empty |

The viewer opens its selected input after host approval. The receiver
writes PCM for the active, unmuted request. PipeWire fills underruns with
silence. The app bounds the local PCM queues to four periods. The sender
drops new periods when pending control-channel writes would exceed 8 KiB.
Muting or stopping invalidates audio still in the application send queue.
A frame already being written and audio already in transport or playback
buffers can finish. The host clears its PCM buffer on mute and removes the
source on local revocation. Raw audio uses about 768 kbit/s before headers.

## Isolated acceptance

`scripts/tests/linux-session-microphone.py` accepts the packaged
`quietdesk` binary as its argument. Run it inside a loopback-only network
namespace with an unprivileged Xvfb PAM login, a private session D-Bus
bus with AT-SPI available, and a private `/dev` without `/dev/snd`.
The fixture creates two separate PipeWire graphs, disables WirePlumber
hardware monitors and uses `pw-cat` and `pw-record` as the generator and
consumer. It uses no physical devices or commercial applications.
