use quietdesk_core::audio::{AudioEncoder, INTERLEAVED_SAMPLES};
use quietdesk_core::audio_session::{AudioCapture, AudioPlayback, CaptureEvent, CaptureWorker, PlaybackWorker};
use quietdesk_core::capabilities::SessionCapability;
use quietdesk_core::collaboration::{Packet, Point, Surface, SurfaceAction, SurfaceUpdate};
use quietdesk_core::display::{HostDisplays, RemoteDisplayInfo};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::host::{self, FrameSink, FrameSubmission, HostCommand, HostEvent, HostOptions, HostPlatform};
use quietdesk_core::input::InjectOp;
use quietdesk_core::media::{DecodeReceipt, MediaStreamId};
use quietdesk_core::messages::{StreamSettings, VideoCodec, VideoStreamState};
use quietdesk_core::peer::{self, PeerConfig};
use quietdesk_core::session_chat::SessionChatEvent;
use quietdesk_core::session_permissions::{SessionPermission as Permission, SessionPermissionBinding, SessionPermissionGate};
use quietdesk_core::session_recording::{RecordingStatus, RecordingTrack, RecordingWriter};
use quietdesk_core::session_system_summary::{SessionSummaryFailure, SessionSummaryOutcome, SessionSystemSummary};
use quietdesk_core::session_tools::{HostToolCommand, INTERACTIVE_CAPABILITIES, SessionToolCommand, SessionToolEvent};
use quietdesk_core::video::{EncodedFrame, VideoPacket};
use quietdesk_core::viewer::{self, ViewerCommand, ViewerEvent, ViewerPlatform};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;
use uuid::Uuid;

type SharedPolicy = (SessionPermissionBinding, Arc<SessionPermissionGate>);

#[derive(Default)]
struct SyntheticVoice {
    capture: Option<mpsc::UnboundedSender<(std::num::NonZeroU32, CaptureWorker)>>,
    playback: Option<mpsc::UnboundedSender<PlaybackWorker>>,
}

impl SyntheticVoice {
    fn open_mic(&self, epoch: std::num::NonZeroU32) -> Result<AudioCapture> {
        let (capture, worker) = AudioCapture::channel(false);
        self.capture.as_ref().expect("configured synthetic microphone").send((epoch, worker)).unwrap();
        Ok(capture)
    }

    fn open_speaker(&self) -> Result<AudioPlayback> {
        let (playback, worker) = AudioPlayback::channel(false);
        self.playback.as_ref().expect("configured synthetic speaker").send(worker).unwrap();
        Ok(playback)
    }
}

struct HostModel {
    independent: bool,
    android: Option<SharedPolicy>,
    capture: mpsc::UnboundedSender<FrameSink>,
    marks: Option<mpsc::UnboundedSender<Vec<Point>>>,
    contacts: Option<mpsc::UnboundedSender<(Surface, Vec<Point>)>>,
    voice: SyntheticVoice,
}

impl HostPlatform for HostModel {
    fn draws_annotations(&self, caps: &quietdesk_core::capabilities::SessionCapabilities) -> bool {
        self.independent && caps.supports(SessionCapability::IndependentAnnotations)
    }
    fn start_voice_capture(&mut self, epoch: std::num::NonZeroU32) -> Result<AudioCapture> {
        self.voice.open_mic(epoch)
    }

    fn start_voice_playback(&mut self, _: std::num::NonZeroU32) -> Result<AudioPlayback> {
        self.voice.open_speaker()
    }

    fn session_capabilities(&self) -> &[SessionCapability] {
        if self.voice.capture.is_some() {
            &[SessionCapability::SessionPermissions, SessionCapability::TalkToHost, SessionCapability::TalkToViewer]
        } else if self.marks.is_some() && self.independent {
            DRAWING
        } else if self.marks.is_some() {
            &[SessionCapability::SessionPermissions, SessionCapability::Annotation, SessionCapability::PenInput, SessionCapability::TouchInput]
        } else {
            INTERACTIVE_CAPABILITIES
        }
    }

    fn displays(&mut self) -> impl std::future::Future<Output = Result<Option<HostDisplays>>> + Send + 'static {
        std::future::ready(Ok(self.marks.as_ref().map(|_| HostDisplays {
            displays: vec![RemoteDisplayInfo::new(1, "Synthetic", 640, 360, true)],
            selected_display_id: 1,
            needs_restart: false,
        })))
    }

    fn contacts(&mut self, surface: Surface, points: &[Point]) {
        if let Some(contacts) = &self.contacts {
            let _ = contacts.send((surface, points.to_vec()));
        }
    }

    fn annotation(&mut self, points: Option<&[Point]>) {
        if let (Some(marks), Some(points)) = (&self.marks, points) {
            marks.send(points.to_vec()).unwrap();
        }
    }

    fn session_tool_binding(&self) -> Option<(String, String)> {
        Some(("synthetic-android-viewer".into(), "synthetic-windows-host".into()))
    }

    fn shared_session_policy(&self) -> Option<SharedPolicy> {
        self.android.clone()
    }

    fn recording_accepts_remote_audio(&self) -> bool {
        self.android.is_none()
    }

    fn system_summary(&mut self) -> SessionSummaryOutcome {
        Ok(SessionSystemSummary { os_version: Some(if self.android.is_some() { "Android 15" } else { "Windows 11" }.into()), ..Default::default() })
    }

    fn display_size(&mut self) -> Result<(u32, u32)> {
        Ok((640, 360))
    }

    async fn configure(&mut self, settings: StreamSettings, sink: FrameSink) -> Result<VideoStreamState> {
        self.capture.send(sink).unwrap();
        Ok(VideoStreamState {
            canvas_generation: self.marks.as_ref().map(|_| std::num::NonZeroU32::MIN),
            canvas_binding: None,
            settings,
            width: 640,
            height: 360,
        })
    }

    async fn request_key_frame(&mut self) -> Result<()> {
        Ok(())
    }

    async fn set_paused(&mut self, _: bool) -> Result<()> {
        Ok(())
    }

    fn inject(&mut self, operations: &[InjectOp]) -> bool {
        assert!(self.marks.is_none() || operations.is_empty(), "annotation performed system input");
        true
    }

    fn clipboard_text(&mut self) -> Option<String> {
        None
    }

    fn set_clipboard_text(&mut self, _: &str) -> Result<()> {
        Ok(())
    }

    fn stop(&mut self) {}
}

const DRAWING: &[SessionCapability] = &[
    SessionCapability::SessionPermissions,
    SessionCapability::Annotation,
    SessionCapability::PenInput,
    SessionCapability::TouchInput,
    SessionCapability::IndependentAnnotations,
];
struct ViewerModel {
    independent: bool,
    tools: mpsc::UnboundedSender<SessionToolEvent>,
    canvas: Option<mpsc::UnboundedSender<ViewerEvent>>,
    voice: SyntheticVoice,
    pictures: mpsc::UnboundedSender<()>,
    decoded: mpsc::UnboundedSender<DecodeReceipt>,
    windows_writer_opens: usize,
    android_muxer_samples: usize,
}

impl ViewerPlatform for ViewerModel {
    fn start_voice_capture(&mut self, epoch: std::num::NonZeroU32) -> Result<AudioCapture> {
        self.voice.open_mic(epoch)
    }

    fn start_audio_playback(&mut self, _: std::num::NonZeroU32, _: bool) -> Result<AudioPlayback> {
        self.voice.open_speaker()
    }

    fn session_capabilities(&self) -> &[SessionCapability] {
        if self.voice.capture.is_some() {
            &[SessionCapability::SessionPermissions, SessionCapability::TalkToHost, SessionCapability::TalkToViewer]
        } else if self.canvas.is_some() && self.independent {
            DRAWING
        } else if self.canvas.is_some() {
            &[SessionCapability::SessionPermissions, SessionCapability::Annotation, SessionCapability::PenInput, SessionCapability::TouchInput]
        } else {
            INTERACTIVE_CAPABILITIES
        }
    }

    fn event(&mut self, event: ViewerEvent) {
        if let ViewerEvent::Tool(event) = event {
            let _ = self.tools.send(event);
        } else if let Some(canvas) = &self.canvas {
            let _ = canvas.send(event);
        }
    }

    fn video(&mut self, packet: VideoPacket) -> Result<()> {
        self.decoded.send(DecodeReceipt::Legacy(packet.sequence)).unwrap();
        self.pictures.send(()).unwrap();
        Ok(())
    }

    fn media_video(&mut self, packet: VideoPacket, stream: MediaStreamId, _: bool) -> Result<()> {
        self.decoded.send(DecodeReceipt::Media(stream, packet.sequence)).unwrap();
        self.pictures.send(()).unwrap();
        Ok(())
    }

    fn open_recording(&mut self, _: RecordingTrack) -> Result<RecordingWriter> {
        self.windows_writer_opens += 1;
        Err(DeskError::platform("synthetic Windows recording writer"))
    }

    fn record_platform_video(&mut self, _: &VideoPacket, _: (i64, i64), _: bool) -> Result<()> {
        self.android_muxer_samples += 1;
        Ok(())
    }
}

async fn wait_tool(events: &mut mpsc::UnboundedReceiver<SessionToolEvent>, matches: impl Fn(&SessionToolEvent) -> bool) -> SessionToolEvent {
    loop {
        let event = events.recv().await.expect("tool event before session ends");
        if matches(&event) {
            return event;
        }
    }
}

async fn exchange(android_host: bool) {
    let (left, right) = tokio::io::duplex(8192);
    let (host_peer, host_incoming) = peer::spawn(left, PeerConfig::default());
    let (viewer_peer, viewer_incoming) = peer::spawn(right, PeerConfig::default());
    let (host_tx, host_rx) = mpsc::unbounded_channel();
    let (viewer_tx, viewer_rx) = mpsc::unbounded_channel();
    let (host_tools, mut host_events) = mpsc::unbounded_channel();
    let (viewer_tools, mut viewer_events) = mpsc::unbounded_channel();
    let (capture, mut captures) = mpsc::unbounded_channel();
    let (decoded, decode_rx) = mpsc::unbounded_channel();
    let (pictures, mut frames) = mpsc::unbounded_channel();

    let android = android_host.then(|| {
        let binding =
            SessionPermissionBinding { session_id: Uuid::new_v4(), actor_id: "synthetic-windows-viewer".into(), target_id: "synthetic-android-host".into() };
        let gate = Arc::new(SessionPermissionGate::new(binding.clone(), Permission::VIEW | Permission::RECORDING, None));
        (binding, gate)
    });
    let mut host = HostModel { independent: false, android: android.clone(), capture, marks: None, contacts: None, voice: Default::default() };
    let mut viewer = ViewerModel {
        independent: false,
        tools: viewer_tools,
        canvas: None,
        voice: Default::default(),
        pictures,
        decoded,
        windows_writer_opens: 0,
        android_muxer_samples: 0,
    };
    let quality = StreamSettings::new(1280, 30, 4);
    let options = HostOptions {
        name: "synthetic interoperability host".into(),
        device_id: None,
        allow_control: false,
        clipboard: false,
        preferred: quality,
        limit: quality,
        modifiers: Default::default(),
        preferred_display: None,
    };
    let steps = async {
        let SessionToolEvent::Permissions { snapshot, chat: true, recording: true, summary: true, .. } =
            wait_tool(&mut viewer_events, |event| matches!(event, SessionToolEvent::Permissions { .. })).await
        else {
            panic!("shared tool capabilities failed to negotiate");
        };
        let id = snapshot.session_id;
        let host_command = |command| host_tx.send(HostCommand::Tool(id, command)).unwrap();
        let viewer_command = |command| viewer_tx.send(ViewerCommand::Tool(command)).unwrap();
        let set_grant = |grant, allowed, command| {
            if let Some((binding, gate)) = &android {
                assert_eq!(binding.session_id, id);
                gate.set_grant(grant, allowed);
                host_tx.send(HostCommand::RefreshToolPolicy).unwrap();
            } else {
                host_command(command);
            }
        };
        let permission = |grant, want| move |event: &SessionToolEvent| matches!(event, SessionToolEvent::Permissions { snapshot, .. } if snapshot.permissions().contains(grant) == want);

        viewer_command(SessionToolCommand::Summary);
        wait_tool(&mut viewer_events, |event| *event == SessionToolEvent::Summary(Err(SessionSummaryFailure::Denied))).await;
        set_grant(Permission::SYSTEM_SUMMARY, true, HostToolCommand::AllowSummary(true));
        wait_tool(&mut viewer_events, permission(Permission::SYSTEM_SUMMARY, true)).await;
        viewer_command(SessionToolCommand::Summary);
        let SessionToolEvent::Summary(Ok(summary)) = wait_tool(&mut viewer_events, |event| matches!(event, SessionToolEvent::Summary(_))).await else {
            panic!("host summary was not delivered");
        };
        assert_eq!(summary.os_version.as_deref(), Some(if android_host { "Android 15" } else { "Windows 11" }));
        set_grant(Permission::SYSTEM_SUMMARY, false, HostToolCommand::AllowSummary(false));
        wait_tool(&mut viewer_events, permission(Permission::SYSTEM_SUMMARY, false)).await;
        viewer_command(SessionToolCommand::Summary);
        wait_tool(&mut viewer_events, |event| *event == SessionToolEvent::Summary(Err(SessionSummaryFailure::Denied))).await;

        set_grant(Permission::SCREENSHOT, true, HostToolCommand::AllowScreenshot(true));
        wait_tool(&mut viewer_events, permission(Permission::SCREENSHOT, true)).await;
        set_grant(Permission::SCREENSHOT, false, HostToolCommand::AllowScreenshot(false));
        wait_tool(&mut viewer_events, permission(Permission::SCREENSHOT, false)).await;

        if let Some((_, gate)) = &android {
            gate.set_grant(Permission::CHAT, true);
        }
        host_command(HostToolCommand::ChatConsent(true));
        wait_tool(&mut viewer_events, |event| *event == SessionToolEvent::Chat(SessionChatEvent::PeerConsent(true))).await;
        if android_host {
            wait_tool(&mut viewer_events, permission(Permission::CHAT, true)).await;
        }
        viewer_command(SessionToolCommand::ChatText("before viewer consent".into()));
        wait_tool(&mut viewer_events, |event| matches!(event, SessionToolEvent::Status(_))).await;
        viewer_command(SessionToolCommand::ChatConsent(true));
        wait_tool(&mut host_events, |event| *event == SessionToolEvent::Chat(SessionChatEvent::PeerConsent(true))).await;
        viewer_command(SessionToolCommand::ChatText("synthetic viewer to host".into()));
        assert_eq!(
            wait_tool(&mut host_events, |event| matches!(event, SessionToolEvent::Chat(SessionChatEvent::Text(_)))).await,
            SessionToolEvent::Chat(SessionChatEvent::Text("synthetic viewer to host".into()))
        );
        host_command(HostToolCommand::ChatText("synthetic host to viewer".into()));
        assert_eq!(
            wait_tool(&mut viewer_events, |event| matches!(event, SessionToolEvent::Chat(SessionChatEvent::Text(_)))).await,
            SessionToolEvent::Chat(SessionChatEvent::Text("synthetic host to viewer".into()))
        );

        if let Some((_, gate)) = &android {
            gate.set_grant(Permission::CHAT, false);
            host_tx.send(HostCommand::RefreshToolPolicy).unwrap();
            wait_tool(&mut viewer_events, permission(Permission::CHAT, false)).await;
        }
        host_command(HostToolCommand::ChatConsent(false));
        wait_tool(&mut viewer_events, |event| *event == SessionToolEvent::Chat(SessionChatEvent::PeerConsent(false))).await;
        viewer_command(SessionToolCommand::ChatText("after withdrawal".into()));
        wait_tool(&mut viewer_events, |event| matches!(event, SessionToolEvent::Status(_))).await;

        let sink = captures.recv().await.unwrap();
        let frame = || EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67, 1], pps: vec![0x68, 2], avcc: vec![0, 0, 0, 2, 0x65, 3] };
        viewer_command(if android_host {
            SessionToolCommand::StartRecording { path: PathBuf::from("synthetic-must-not-open.mp4"), remote_audio: false }
        } else {
            SessionToolCommand::StartPlatformRecording
        });
        let SessionToolEvent::Recording(RecordingStatus::Requested { ticket, remote_audio: false }) =
            wait_tool(&mut host_events, |event| matches!(event, SessionToolEvent::Recording(RecordingStatus::Requested { .. }))).await
        else {
            panic!("missing video-only consent prompt");
        };
        while !sink.has_credit() {
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
        assert_eq!(sink.try_submit(frame()), FrameSubmission::Queued);
        frames.recv().await.unwrap();
        host_command(HostToolCommand::DecideRecording(ticket, false));
        wait_tool(&mut viewer_events, |event| *event == SessionToolEvent::Recording(RecordingStatus::Denied)).await;
        while !sink.has_credit() {
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
        assert_eq!(sink.try_submit(frame()), FrameSubmission::Queued);
        frames.recv().await.unwrap();

        viewer_tx.send(ViewerCommand::Disconnect).unwrap();
        host_tx.send(HostCommand::End).unwrap();
    };
    tokio::time::timeout(Duration::from_secs(5), async {
        tokio::join!(
            host::run(host_peer, host_incoming, &mut host, options, host_rx, |event| {
                if let HostEvent::Tool(event) = event {
                    let _ = host_tools.send(event);
                }
            }),
            viewer::run(viewer_peer, viewer_incoming, &mut viewer, quality, viewer_rx, decode_rx),
            steps
        )
    })
    .await
    .unwrap();
    assert_eq!(viewer.windows_writer_opens, 0);
    assert_eq!(viewer.android_muxer_samples, 0);
}

#[tokio::test]
async fn windows_viewer_and_android_host_use_the_same_tool_session() {
    exchange(true).await;
}

#[tokio::test]
async fn android_viewer_and_windows_host_use_the_same_tool_session() {
    exchange(false).await;
}

#[tokio::test]
async fn view_only_annotation_requires_a_committed_canvas_and_explicit_grant() {
    drawing_exchange(false, true).await
}
#[tokio::test]
async fn host_can_draw_only_on_a_current_independent_authorized_layer() {
    drawing_exchange(true, true).await
}
#[tokio::test]
async fn upgraded_host_keeps_echoing_for_a_legacy_viewer() {
    drawing_exchange(true, false).await
}
async fn drawing_exchange(host_board: bool, viewer_board: bool) {
    let (left, right) = tokio::io::duplex(8192);
    let (host_peer, host_incoming) = peer::spawn(left, PeerConfig::default());
    let (viewer_peer, viewer_incoming) = peer::spawn(right, PeerConfig::default());
    let raw_viewer = viewer_peer.clone();
    let (host_tx, host_rx) = mpsc::unbounded_channel();
    let (viewer_tx, viewer_rx) = mpsc::unbounded_channel();
    let (viewer_tools, mut viewer_events) = mpsc::unbounded_channel();
    let (canvas, mut canvas_events) = mpsc::unbounded_channel();
    let (capture, mut captures) = mpsc::unbounded_channel();
    let (decoded, decode_rx) = mpsc::unbounded_channel();
    let (pictures, mut frames) = mpsc::unbounded_channel();
    let (marks, mut received_marks) = mpsc::unbounded_channel();
    let (contacts, mut received_contacts) = mpsc::unbounded_channel();

    let quality = StreamSettings::new(1280, 30, 4);
    let options = HostOptions {
        name: "synthetic annotation host".into(),
        device_id: None,
        allow_control: false,
        clipboard: false,
        preferred: quality,
        limit: quality,
        modifiers: Default::default(),
        preferred_display: None,
    };
    let mut host = HostModel { independent: host_board, android: None, capture, marks: Some(marks), contacts: Some(contacts), voice: Default::default() };
    let mut viewer = ViewerModel {
        independent: viewer_board,
        tools: viewer_tools,
        canvas: Some(canvas),
        voice: Default::default(),
        pictures,
        decoded,
        windows_writer_opens: 0,
        android_muxer_samples: 0,
    };
    let steps = async {
        let SessionToolEvent::Permissions { snapshot, annotation: true, .. } =
            wait_tool(&mut viewer_events, |event| matches!(event, SessionToolEvent::Permissions { .. })).await
        else {
            panic!("annotation did not negotiate")
        };
        assert!(!snapshot.permissions().contains(Permission::ANNOTATE));
        host_tx.send(HostCommand::Tool(snapshot.session_id, HostToolCommand::AllowAnnotation(true))).unwrap();
        let SessionToolEvent::Permissions { snapshot, .. } = wait_tool(&mut viewer_events, |event| matches!(event, SessionToolEvent::Permissions { .. })).await
        else {
            unreachable!()
        };
        assert!(snapshot.permissions().contains(Permission::ANNOTATE));
        assert!(!snapshot.permissions().contains(Permission::INPUT));

        let sink = captures.recv().await.unwrap();
        let mut generation = 0;
        let stream = loop {
            tokio::select! {
                event = canvas_events.recv() => match event.unwrap() {
                    ViewerEvent::Stream { stream, .. } if stream.canvas_binding.is_some() => {
                        generation = stream.canvas_generation.unwrap().get();
                    }
                    ViewerEvent::MediaCommitted(stream) => break stream,
                    _ => {}
                },
                _ = tokio::time::sleep(Duration::from_millis(5)) => {
                    if sink.has_credit() {
                        sink.try_submit(EncodedFrame {
                            codec: VideoCodec::H264, vps: vec![], sps: vec![0x67, 1], pps: vec![0x68, 2],
                            avcc: vec![0, 0, 0, 2, 0x65, 3],
                        });
                        let _ = frames.try_recv();
                    }
                }
            }
        };
        assert_ne!(generation, 0);
        let points = vec![Point { id: 0, x: 5000, y: 5000, pressure: None, tilt_x: None, tilt_y: None }];
        let update = |sequence, canvas| SurfaceUpdate { revision: snapshot.revision, sequence, canvas, action: SurfaceAction::Points, points: points.clone() };
        raw_viewer.send(&Packet::Surface(Surface::Annotation, update(2, generation + 1)).message().unwrap()).unwrap();
        viewer_tx
            .send(ViewerCommand::Surface(Surface::Annotation, update(1, generation), MediaStreamId { codec_epoch: stream.codec_epoch + 1, ..stream }))
            .unwrap();
        viewer_tx.send(ViewerCommand::Surface(Surface::Annotation, update(1, generation), stream)).unwrap();
        assert_eq!(received_marks.recv().await.unwrap(), points);
        let expected = if host_board && viewer_board {
            let send = |target, data| host_tx.send(HostCommand::Tool(snapshot.session_id, HostToolCommand::Annotate(target, data))).unwrap();
            send(MediaStreamId { codec_epoch: stream.codec_epoch + 1, ..stream }, update(1, generation));
            send(stream, update(1, generation + 1));
            let mut stale = update(1, generation);
            stale.revision += 1;
            send(stream, stale);
            let mut reply = update(1, generation);
            reply.points[0].x = 7300;
            let expected = reply.points.clone();
            send(stream, reply);
            expected
        } else {
            points.clone()
        };
        loop {
            if let ViewerEvent::Annotation { stream: drawn, generation: canvas, points: Some(mark) } = canvas_events.recv().await.unwrap() {
                assert_eq!((drawn, canvas, mark), (stream, generation, expected.clone()));
                break;
            }
        }

        host_tx.send(HostCommand::Tool(snapshot.session_id, HostToolCommand::AllowAnnotation(false))).unwrap();
        wait_tool(
            &mut viewer_events,
            |event| matches!(event, SessionToolEvent::Permissions { snapshot, .. } if !snapshot.permissions().contains(Permission::ANNOTATE)),
        )
        .await;
        raw_viewer.send(&Packet::Surface(Surface::Annotation, update(3, generation)).message().unwrap()).unwrap();
        assert!(tokio::time::timeout(Duration::from_millis(60), received_marks.recv()).await.is_err());

        host_tx.send(HostCommand::AllowControl(true)).unwrap();
        host_tx.send(HostCommand::Tool(snapshot.session_id, HostToolCommand::AllowPen(true))).unwrap();
        host_tx.send(HostCommand::Tool(snapshot.session_id, HostToolCommand::AllowTouch(true))).unwrap();
        let SessionToolEvent::Permissions { snapshot, .. } = wait_tool(&mut viewer_events, |event| {
            matches!(event, SessionToolEvent::Permissions { snapshot, .. } if snapshot.permissions().contains(Permission::INPUT | Permission::PEN | Permission::TOUCH))
        }).await else { unreachable!() };
        while received_contacts.try_recv().is_ok() {}
        let pen = Point { id: 0, x: 4100, y: 3900, pressure: Some(6812), tilt_x: Some(-2110), tilt_y: Some(707) };
        let touch = vec![
            Point { id: 1, x: 3200, y: 3000, pressure: None, tilt_x: None, tilt_y: None },
            Point { id: 3, x: 5400, y: 5500, pressure: None, tilt_x: None, tilt_y: None },
        ];
        let update = |sequence, points| SurfaceUpdate { revision: snapshot.revision, sequence, canvas: generation, action: SurfaceAction::Begin, points };
        viewer_tx.send(ViewerCommand::Surface(Surface::Pen, update(1, vec![pen.clone()]), stream)).unwrap();
        viewer_tx.send(ViewerCommand::Surface(Surface::Touch, update(1, touch.clone()), stream)).unwrap();
        assert_eq!(received_contacts.recv().await.unwrap(), (Surface::Pen, vec![pen.clone()]));
        assert_eq!(received_contacts.recv().await.unwrap(), (Surface::Touch, touch));
        host_tx.send(HostCommand::AllowControl(false)).unwrap();
        assert_eq!(received_contacts.recv().await.unwrap(), (Surface::Pen, vec![]));
        assert_eq!(received_contacts.recv().await.unwrap(), (Surface::Touch, vec![]));
        wait_tool(&mut viewer_events, |event| matches!(event, SessionToolEvent::Permissions { snapshot, .. } if !snapshot.permissions().contains(Permission::INPUT) && !snapshot.permissions().contains(Permission::PEN) && !snapshot.permissions().contains(Permission::TOUCH))).await;
        raw_viewer.send(&Packet::Surface(Surface::Pen, update(2, vec![pen])).message().unwrap()).unwrap();
        assert!(tokio::time::timeout(Duration::from_millis(60), received_contacts.recv()).await.is_err());
        viewer_tx.send(ViewerCommand::Disconnect).unwrap();
        host_tx.send(HostCommand::End).unwrap();
    };
    tokio::time::timeout(Duration::from_secs(10), async {
        tokio::join!(
            host::run(host_peer, host_incoming, &mut host, options, host_rx, |_| {}),
            viewer::run(viewer_peer, viewer_incoming, &mut viewer, quality, viewer_rx, decode_rx),
            steps
        )
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn push_to_talk_tracks_are_independent_of_input_and_stop_on_local_withdrawal() {
    let (left, right) = tokio::io::duplex(8192);
    let (host_peer, host_incoming) = peer::spawn(left, PeerConfig::default());
    let (viewer_peer, viewer_incoming) = peer::spawn(right, PeerConfig::default());
    let (host_tx, host_rx) = mpsc::unbounded_channel();
    let (viewer_tx, viewer_rx) = mpsc::unbounded_channel();
    let (viewer_tools, mut viewer_events) = mpsc::unbounded_channel();
    let (capture, _captures) = mpsc::unbounded_channel();
    let (decoded, decode_rx) = mpsc::unbounded_channel();
    let (pictures, _frames) = mpsc::unbounded_channel();
    let (host_mic, mut host_mics) = mpsc::unbounded_channel();
    let (host_speaker, mut host_speakers) = mpsc::unbounded_channel();
    let (viewer_mic, mut viewer_mics) = mpsc::unbounded_channel();
    let (viewer_speaker, mut viewer_speakers) = mpsc::unbounded_channel();

    let mut host = HostModel {
        independent: false,
        android: None,
        capture,
        marks: None,
        contacts: None,
        voice: SyntheticVoice { capture: Some(host_mic), playback: Some(host_speaker) },
    };
    let mut viewer = ViewerModel {
        independent: false,
        tools: viewer_tools,
        canvas: None,
        pictures,
        decoded,
        windows_writer_opens: 0,
        android_muxer_samples: 0,
        voice: SyntheticVoice { capture: Some(viewer_mic), playback: Some(viewer_speaker) },
    };
    let quality = StreamSettings::new(1280, 30, 4);
    let options = HostOptions {
        name: "synthetic voice host".into(),
        device_id: None,
        allow_control: true,
        clipboard: false,
        preferred: quality,
        limit: quality,
        modifiers: Default::default(),
        preferred_display: None,
    };
    let steps = async {
        let SessionToolEvent::Permissions { snapshot, talk_to_host: true, talk_to_viewer: true, .. } =
            wait_tool(&mut viewer_events, |event| matches!(event, SessionToolEvent::Permissions { .. })).await
        else {
            panic!("voice did not negotiate")
        };
        assert!(!snapshot.permissions().contains(Permission::TALK_TO_HOST));
        assert!(!snapshot.permissions().contains(Permission::TALK_TO_VIEWER));
        let host_tool = |command| host_tx.send(HostCommand::Tool(snapshot.session_id, command)).unwrap();
        host_tool(HostToolCommand::AllowTalkToHost(true));
        wait_tool(
            &mut viewer_events,
            |event| matches!(event, SessionToolEvent::Permissions { snapshot, .. } if snapshot.permissions().contains(Permission::TALK_TO_HOST)),
        )
        .await;

        host_tool(HostToolCommand::TalkPressed(true));
        assert!(tokio::time::timeout(Duration::from_millis(40), host_mics.recv()).await.is_err());
        viewer_tx.send(ViewerCommand::TalkPressed(true)).unwrap();
        let (epoch, viewer_mic) = viewer_mics.recv().await.unwrap();
        let mut viewer_encoder = AudioEncoder::new(epoch, false).unwrap();
        viewer_mic.events.send(CaptureEvent::Ready).await.unwrap();
        let mut host_playback = host_speakers.recv().await.unwrap();
        let samples = std::array::from_fn::<_, INTERLEAVED_SAMPLES, _>(|i| ((i as f32) * 0.04).sin() * 0.1);
        let packet = viewer_encoder.encode(&samples).unwrap();
        viewer_mic.events.send(CaptureEvent::Packet(packet.clone(), 0)).await.unwrap();
        assert_eq!(host_playback.packets.recv().await.unwrap(), packet);

        host_tool(HostToolCommand::AllowTalkToViewer(true));
        wait_tool(
            &mut viewer_events,
            |event| matches!(event, SessionToolEvent::Permissions { snapshot, .. } if snapshot.permissions().contains(Permission::TALK_TO_VIEWER)),
        )
        .await;
        viewer_tx.send(ViewerCommand::ListenToVoice(true)).unwrap();
        host_tool(HostToolCommand::TalkPressed(true));
        let (epoch, host_mic) = host_mics.recv().await.unwrap();
        let mut host_encoder = AudioEncoder::new(epoch, false).unwrap();
        host_mic.events.send(CaptureEvent::Ready).await.unwrap();
        let mut viewer_playback = viewer_speakers.recv().await.unwrap();

        host_tx.send(HostCommand::AllowControl(false)).unwrap();
        wait_tool(
            &mut viewer_events,
            |event| matches!(event, SessionToolEvent::Permissions { snapshot, .. } if !snapshot.permissions().contains(Permission::INPUT)),
        )
        .await;
        let packet = host_encoder.encode(&samples).unwrap();
        host_mic.events.send(CaptureEvent::Packet(packet.clone(), 0)).await.unwrap();
        assert_eq!(viewer_playback.packets.recv().await.unwrap(), packet);
        assert!(!host_mic.events.is_closed());
        assert!(!viewer_mic.events.is_closed());

        viewer_tx.send(ViewerCommand::TalkPressed(false)).unwrap();
        viewer_mic.events.closed().await;
        assert!(host_playback.packets.recv().await.is_none());
        assert!(host_playback.paused.borrow().paused);
        assert!(!host_mic.events.is_closed());

        viewer_tx.send(ViewerCommand::ListenToVoice(false)).unwrap();
        assert!(viewer_playback.packets.recv().await.is_none());
        assert!(viewer_playback.paused.borrow().paused);
        host_tool(HostToolCommand::AllowTalkToViewer(false));
        host_mic.events.closed().await;
        viewer_tx.send(ViewerCommand::Disconnect).unwrap();
        host_tx.send(HostCommand::End).unwrap();
    };
    tokio::time::timeout(Duration::from_secs(10), async {
        tokio::join!(
            host::run(host_peer, host_incoming, &mut host, options, host_rx, |_| {}),
            viewer::run(viewer_peer, viewer_incoming, &mut viewer, quality, viewer_rx, decode_rx),
            steps
        )
    })
    .await
    .unwrap();
}
