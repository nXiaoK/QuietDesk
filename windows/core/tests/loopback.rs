//! A host session and a viewer session of this crate talking over an in-memory connection, with
//! stand-ins for capture, decoding, input and the clipboard.

use quietdesk_core::audio::{AudioControl, AudioEncoder, AudioLayout, AudioPacket, AudioState, INTERLEAVED_SAMPLES};
use quietdesk_core::audio_session::{AudioCapture, AudioPlayback, CaptureEvent, CaptureWorker, PlaybackEvent, PlaybackWorker};
use quietdesk_core::capabilities::SessionCapability as Cap;
use quietdesk_core::display::{DisplaySwitch, DisplayWindow, HostDisplays, RemoteDisplayInfo};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::gamepad::{Device, Feedback, GamepadState, HostGamepads, LEASE, Update, ViewerDevices, WireUpdate};
use quietdesk_core::host::{self, FrameSink, HostCommand, HostEvent, HostOptions, HostPlatform, InputActionOutcome};
use quietdesk_core::input::InjectOp;
use quietdesk_core::keymap::MacModifierMapping;
use quietdesk_core::media::{DecodeReceipt, MediaControl, MediaFrame, MediaOperation, MediaStreamId, ViewerMedia, ViewerMediaEvent};
use quietdesk_core::messages::{
    DeviceIdentity, Hello, InputAction, InputFeedback, InputKind, RemoteInput, SessionEffectsRequest, SessionEffectsResult, SessionEffectsState,
    StreamSettings, StreamSettingsRequest, VideoCodec, VideoStreamState,
};
use quietdesk_core::peer::{self, PeerConfig, PeerEvent};
use quietdesk_core::video::{EncodedFrame, VideoPacket};
use quietdesk_core::viewer::{self, ViewerCommand, ViewerEnd, ViewerEvent, ViewerPlatform, ViewerVideoCapabilities};
use quietdesk_core::wire::{Message, MessageKind};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot};

#[derive(Default)]
struct HostLog {
    gamepad_bindings: Option<Arc<Mutex<GamepadLog>>>,
    audio_input: Option<(std::num::NonZeroU32, CaptureWorker)>,
    supports_sound: bool,
    surround_supported: bool,
    audio_offer: AudioLayout,
    configured: Vec<StreamSettings>,
    injected: Vec<InjectOp>,
    clipboard: Option<String>,
    paused: bool,
    supports_input_only: bool,
    spans_desktop: bool,
    stopped: bool,
    refuse: Option<StreamSettings>,
    static_desktop: bool,
    stale_frame_on_key_request: bool,
    displays: Vec<RemoteDisplayInfo>,
    selected: u32,
    refused_display: Option<u32>,
    hevc_available: bool,
    main10_pq: bool,
    switched: Vec<u32>,
    actions: Vec<(InputAction, tokio::sync::oneshot::Sender<Result<InputActionOutcome>>)>,
    supports_actions: bool,
    supports_desktop_actions: bool,
    desktop_requests: Vec<quietdesk_core::messages::RemoteDesktopAction>,
    supports_gestures: bool,
    gesture_check: Option<tokio::time::Instant>,
    checked_gesture: bool,
    refuse_next_button_down: bool,
    effect_approval: Option<mpsc::UnboundedSender<(SessionEffectsState, oneshot::Sender<bool>)>>,
    effects: SessionEffectsState,
    privacy_probe_passes: bool,
    canvas: Option<std::num::NonZeroU32>,
    desktop: Option<tokio::sync::watch::Receiver<Option<quietdesk_core::messages::DesktopWait>>>,
}

struct Capture {
    main10_requested: bool,
    codec: VideoCodec,
    frames: FrameSink,
    key: bool,
    stale: bool,
    produced: usize,
}

struct FakeHost {
    log: Arc<Mutex<HostLog>>,
    sink: Arc<Mutex<Option<Capture>>>,
}

type GamepadLog = Vec<(u8, Option<GamepadState>)>;

struct SyntheticGamepads(Arc<Mutex<GamepadLog>>);

impl HostGamepads for SyntheticGamepads {
    fn set_state(&mut self, slot: u8, state: Option<GamepadState>) {
        self.0.lock().unwrap().push((slot, state));
    }

    fn motors(&mut self, slot: u8) -> Option<[u8; 4]> {
        (slot == 1).then_some([0, 180, 0, 0])
    }
}

impl HostPlatform for FakeHost {
    fn open_gamepads(&mut self) -> Option<Box<dyn HostGamepads>> {
        self.log.lock().unwrap().gamepad_bindings.clone().map(|log| Box::new(SyntheticGamepads(log)) as Box<dyn HostGamepads>)
    }

    fn session_capabilities(&self) -> &[Cap] {
        let log = self.log.lock().unwrap();
        if log.surround_supported {
            &[Cap::SurroundSystemAudio]
        } else if log.gamepad_bindings.is_some() {
            &[Cap::SessionPermissions]
        } else {
            &[]
        }
    }

    fn session_tool_binding(&self) -> Option<(String, String)> {
        self.log.lock().unwrap().gamepad_bindings.as_ref().map(|_| ("fixture-viewer".to_owned(), "fixture-host".to_owned()))
    }

    fn supports_display_windows(&self) -> bool {
        true
    }

    fn desktop_interrupted(&self) -> impl Future<Output = quietdesk_core::messages::DesktopWait> + Send + 'static {
        let receiver = self.log.lock().unwrap().desktop.clone();
        async move {
            match receiver {
                Some(mut state) => state.wait_for(Option::is_some).await.unwrap().unwrap(),
                None => std::future::pending().await,
            }
        }
    }

    fn canvas_available(&self) -> bool {
        let log = self.log.lock().unwrap();
        log.canvas.is_none() || log.displays.iter().any(|display| display.id == log.selected)
    }

    fn offers_session_effects(&self) -> bool {
        self.log.lock().unwrap().effect_approval.is_some()
    }

    fn session_effects(&self) -> SessionEffectsState {
        self.log.lock().unwrap().effects
    }

    fn request_effect_consent(&self, effects: SessionEffectsState) -> Result<oneshot::Receiver<bool>> {
        let (approve, answer) = oneshot::channel();
        self.log.lock().unwrap().effect_approval.as_ref().unwrap().send((effects, approve)).unwrap();
        Ok(answer)
    }

    async fn set_session_effects(&mut self, requested: SessionEffectsState, approved: SessionEffectsState) -> Result<()> {
        let mut log = self.log.lock().unwrap();
        log.effects.muted = requested.muted && (approved.muted || log.effects.muted);
        log.effects.privacy = requested.privacy && (log.effects.privacy || (approved.privacy && log.privacy_probe_passes));
        Ok(())
    }

    fn clear_session_effects(&mut self) {
        self.log.lock().unwrap().effects = SessionEffectsState::default();
    }

    fn supports_desktop_actions(&self) -> bool {
        self.log.lock().unwrap().supports_desktop_actions
    }

    fn desktop_action(&mut self, action: quietdesk_core::messages::RemoteDesktopAction) -> Result<()> {
        self.log.lock().unwrap().desktop_requests.push(action);
        Ok(())
    }

    fn supports_audio_capture(&self) -> bool {
        self.log.lock().unwrap().supports_sound
    }

    fn start_audio_capture(&mut self, epoch: std::num::NonZeroU32, _redundant: bool, paused: bool) -> Result<AudioCapture> {
        let (input, worker) = AudioCapture::channel(paused);
        self.log.lock().unwrap().audio_input = Some((epoch, worker));
        Ok(input)
    }

    fn start_system_audio_capture(&mut self, epoch: std::num::NonZeroU32, redundant: bool, paused: bool, offered: AudioLayout) -> Result<AudioCapture> {
        self.log.lock().unwrap().audio_offer = offered;
        self.start_audio_capture(epoch, redundant, paused)
    }

    fn supports_trackpad_gestures(&self) -> bool {
        self.log.lock().unwrap().supports_gestures
    }

    fn supports_relative_mouse(&self) -> bool {
        self.log.lock().unwrap().supports_input_only
    }

    fn supports_input_only(&self) -> bool {
        self.log.lock().unwrap().supports_input_only
    }

    fn set_pointer_spans_desktop(&mut self, spans: bool) {
        self.log.lock().unwrap().spans_desktop = spans;
    }

    fn gesture_check_at(&self) -> Option<tokio::time::Instant> {
        self.log.lock().unwrap().gesture_check
    }

    fn check_gestures(&mut self) {
        let mut log = self.log.lock().unwrap();
        log.checked_gesture = true;
        log.gesture_check = None;
    }
    fn supports_input_actions(&self) -> bool {
        self.log.lock().unwrap().supports_actions
    }

    fn input_action(&mut self, action: InputAction) -> impl Future<Output = Result<InputActionOutcome>> + Send + 'static {
        let (complete, result) = tokio::sync::oneshot::channel();
        self.log.lock().unwrap().actions.push((action, complete));
        async move { result.await.unwrap() }
    }
    fn display_size(&mut self) -> Result<(u32, u32)> {
        let log = self.log.lock().unwrap();
        Ok(log.displays.iter().find(|screen| screen.id == log.selected).map_or((2560, 1440), |screen| (screen.width, screen.height)))
    }

    async fn displays(&mut self) -> Result<Option<HostDisplays>> {
        let log = self.log.lock().unwrap();
        if log.displays.is_empty() {
            return Ok(None);
        }
        let active = log.displays.iter().find(|screen| screen.id == log.selected);
        Ok(Some(HostDisplays { displays: log.displays.clone(), selected_display_id: active.unwrap_or(&log.displays[0]).id, needs_restart: active.is_none() }))
    }

    async fn switch_display(&mut self, id: u32, settings: StreamSettings, frames: FrameSink) -> Result<DisplaySwitch> {
        let mut log = self.log.lock().unwrap();
        if log.refused_display == Some(id) {
            return Ok(DisplaySwitch::Retained("无法切换采集源".into()));
        }
        let screen = log.displays.iter().find(|screen| screen.id == id).unwrap();
        let (width, height) = settings.dimensions(screen.width, screen.height);
        log.selected = id;
        log.switched.push(id);
        log.canvas = log.canvas.map(|generation| generation.checked_add(1).unwrap());
        let canvas_generation = log.canvas;
        drop(log);
        let mut sink = self.sink.lock().unwrap();
        let codec = sink.as_ref().map_or(VideoCodec::H264, |capture| capture.codec);
        let main10_requested = sink.as_ref().is_some_and(|capture| capture.main10_requested);
        *sink = Some(Capture { main10_requested, codec, frames, key: true, stale: false, produced: 0 });
        Ok(DisplaySwitch::Applied(VideoStreamState { canvas_generation, canvas_binding: None, settings, width: width.into(), height: height.into() }))
    }

    async fn configure(&mut self, settings: StreamSettings, frames: FrameSink) -> Result<VideoStreamState> {
        *self.sink.lock().unwrap() = None;
        if self.log.lock().unwrap().refuse == Some(settings) {
            return Err(DeskError::platform("编码器不支持该尺寸"));
        }
        {
            let mut log = self.log.lock().unwrap();
            log.configured.push(settings);
            log.paused = false;
        }
        *self.sink.lock().unwrap() = Some(Capture { main10_requested: false, codec: VideoCodec::H264, frames, key: true, stale: false, produced: 0 });
        let (source_width, source_height) = self.display_size()?;
        let (width, height) = settings.dimensions(source_width, source_height);
        let canvas_generation = self.log.lock().unwrap().canvas;
        Ok(VideoStreamState { canvas_generation, canvas_binding: None, settings, width: i64::from(width), height: i64::from(height) })
    }

    async fn probe_hevc(&mut self, _: StreamSettings) -> bool {
        self.log.lock().unwrap().hevc_available
    }

    async fn probe_main10_pq(&mut self, _: StreamSettings) -> bool {
        self.log.lock().unwrap().main10_pq
    }

    async fn configure_color(
        &mut self,
        settings: StreamSettings,
        codec: VideoCodec,
        main10_pq: bool,
        frames: FrameSink,
    ) -> Result<(VideoStreamState, VideoCodec)> {
        let result = self.configure_codec(settings, codec, frames).await?;
        self.sink.lock().unwrap().as_mut().unwrap().main10_requested = main10_pq;
        Ok(result)
    }

    async fn configure_codec(&mut self, settings: StreamSettings, requested: VideoCodec, frames: FrameSink) -> Result<(VideoStreamState, VideoCodec)> {
        let state = self.configure(settings, frames).await?;
        let codec = if self.log.lock().unwrap().hevc_available { requested } else { VideoCodec::H264 };
        self.sink.lock().unwrap().as_mut().unwrap().codec = codec;
        Ok((state, codec))
    }

    async fn set_paused(&mut self, paused: bool) -> Result<()> {
        self.log.lock().unwrap().paused = paused;
        if let Some(capture) = self.sink.lock().unwrap().as_mut() {
            capture.key = true;
        }
        Ok(())
    }

    async fn request_key_frame(&mut self) -> Result<()> {
        let stale = self.log.lock().unwrap().stale_frame_on_key_request;
        let mut slot = self.sink.lock().unwrap();
        let capture = slot.as_mut().expect("keyframe requested before capture started");
        assert!(!capture.frames.has_credit(), "capture must wait until the keyframe request has taken effect");
        capture.key = true;
        capture.stale = stale;
        Ok(())
    }

    fn inject(&mut self, operations: &[InjectOp]) -> bool {
        let mut log = self.log.lock().unwrap();
        if log.refuse_next_button_down && operations.iter().any(|op| matches!(op, InjectOp::Button { down: true, .. })) {
            log.refuse_next_button_down = false;
            return false;
        }
        log.injected.extend_from_slice(operations);
        if operations.iter().any(|op| matches!(op, InjectOp::Gesture { .. })) {
            log.gesture_check = Some(tokio::time::Instant::now() + Duration::from_millis(5));
        }
        if operations.contains(&InjectOp::CancelGestures) {
            log.gesture_check = None;
        }
        true
    }

    fn clipboard_text(&mut self) -> Option<String> {
        self.log.lock().unwrap().clipboard.clone()
    }

    fn set_clipboard_text(&mut self, text: &str) -> Result<()> {
        self.log.lock().unwrap().clipboard = Some(text.to_string());
        Ok(())
    }

    fn stop(&mut self) {
        self.log.lock().unwrap().stopped = true;
        *self.sink.lock().unwrap() = None;
    }
}

/// Encodes a frame whenever the viewer has credit, like a capture loop on a busy screen.
async fn produce_frames(sink: Arc<Mutex<Option<Capture>>>, log: Arc<Mutex<HostLog>>) {
    loop {
        tokio::time::sleep(Duration::from_millis(1)).await;
        let mut slot = sink.lock().unwrap();
        let log = log.lock().unwrap();
        let Some(capture) = slot.as_mut() else { continue };
        if log.paused || (log.static_desktop && !capture.key) || !capture.frames.has_credit() {
            continue;
        }
        if capture.codec == VideoCodec::Hevc && !log.hevc_available {
            capture.codec = VideoCodec::H264;
            capture.key = true;
        }
        // The encoder may still return one dependent frame that was in flight when the request came in.
        let key = capture.key && !capture.stale;
        if key {
            capture.key = false;
        }
        let frame = match (capture.codec, key) {
            (VideoCodec::Hevc, true) if capture.main10_requested && log.selected == 1 => {
                let fixture = include_bytes!("../src/video/fixtures/main10-p3-pq.hevc");
                quietdesk_core::video::FrameAssembler::new(VideoCodec::Hevc).assemble(fixture).unwrap().unwrap()
            }
            (VideoCodec::Hevc, true) => {
                EncodedFrame { codec: VideoCodec::Hevc, vps: vec![0x40, 1], sps: vec![0x42, 1], pps: vec![0x44, 1], avcc: vec![0, 0, 0, 2, 0x26, 1] }
            }
            (VideoCodec::Hevc, false) => EncodedFrame { codec: VideoCodec::Hevc, vps: vec![], sps: vec![], pps: vec![], avcc: vec![0, 0, 0, 2, 2, 1] },
            (_, true) => key_frame(),
            (_, false) => EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![0, 0, 0, 2, 0x41, 4] },
        };
        capture.stale = false;
        capture.frames.submit(frame);
        capture.produced += 1;
    }
}

fn key_frame() -> EncodedFrame {
    EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67, 1], pps: vec![0x68, 2], avcc: vec![0, 0, 0, 2, 0x65, 3] }
}

#[derive(Default)]
struct ViewerLog {
    gamepad_support: bool,
    display_window: Option<DisplayWindow>,
    hevc_available: bool,
    main10_pq: bool,
    supports_sound: bool,
    surround_supported: bool,
    surround_agreed: bool,
    output_layout: AudioLayout,
    rendered_layout: AudioLayout,
    audio_output: Option<PlaybackWorker>,
    events: Vec<ViewerEvent>,
    packets: Vec<VideoPacket>,
    /// Packet index of the decoded keyframe at each commit.
    commits: Vec<(MediaStreamId, usize)>,
    held_receipts: Option<Vec<DecodeReceipt>>,
}

struct FakeViewer {
    log: Arc<Mutex<ViewerLog>>,
    acknowledgements: mpsc::UnboundedSender<DecodeReceipt>,
    identity: Option<DeviceIdentity>,
}

impl FakeViewer {
    fn receive(&self, packet: VideoPacket, receipt: DecodeReceipt) {
        let mut log = self.log.lock().unwrap();
        if let Some(held) = &mut log.held_receipts {
            held.push(receipt);
        } else {
            let _ = self.acknowledgements.send(receipt);
        }
        log.packets.push(packet);
    }
}

impl ViewerPlatform for FakeViewer {
    fn session_capabilities(&self) -> &[Cap] {
        let log = self.log.lock().unwrap();
        if log.surround_supported {
            &[Cap::SurroundSystemAudio]
        } else if log.gamepad_support {
            &[Cap::SessionPermissions, Cap::Gamepad]
        } else {
            &[]
        }
    }

    fn display_window(&self) -> Option<DisplayWindow> {
        self.log.lock().unwrap().display_window
    }

    fn video_capabilities(&self) -> ViewerVideoCapabilities {
        let mut capabilities = ViewerVideoCapabilities::default();
        let log = self.log.lock().unwrap();
        capabilities.main10_pq = log.main10_pq;
        if log.hevc_available {
            capabilities.decoders.push(viewer::DecoderCapability { codec: VideoCodec::Hevc, maximum_frame_rate: 60, maximum_megabits: 100 });
        }
        capabilities
    }
    fn collaboration_negotiated(&mut self, capabilities: &quietdesk_core::capabilities::SessionCapabilities) {
        self.log.lock().unwrap().surround_agreed = capabilities.supports(Cap::SurroundSystemAudio);
    }

    fn system_audio_output_layout(&self) -> AudioLayout {
        self.log.lock().unwrap().output_layout
    }

    fn start_system_audio_playback(&mut self, epoch: std::num::NonZeroU32, paused: bool, layout: AudioLayout) -> Result<AudioPlayback> {
        self.log.lock().unwrap().rendered_layout = layout;
        self.start_audio_playback(epoch, paused)
    }

    fn supports_audio_playback(&self) -> bool {
        self.log.lock().unwrap().supports_sound
    }

    fn start_audio_playback(&mut self, _epoch: std::num::NonZeroU32, paused: bool) -> Result<AudioPlayback> {
        let (output, worker) = AudioPlayback::channel(paused);
        self.log.lock().unwrap().audio_output = Some(worker);
        Ok(output)
    }

    fn local_identity(&self) -> Option<&DeviceIdentity> {
        self.identity.as_ref()
    }
    fn video(&mut self, packet: VideoPacket) -> Result<()> {
        let receipt = DecodeReceipt::Legacy(packet.sequence);
        self.receive(packet, receipt);
        Ok(())
    }

    fn media_video(&mut self, packet: VideoPacket, stream: MediaStreamId, _: bool) -> Result<()> {
        let receipt = DecodeReceipt::Media(stream, packet.sequence);
        self.receive(packet, receipt);
        Ok(())
    }

    fn event(&mut self, event: ViewerEvent) {
        let mut log = self.log.lock().unwrap();
        if let ViewerEvent::MediaCommitted(stream) = event {
            let index = log.packets.len().checked_sub(1).expect("no decoded frame at commit");
            assert!(log.packets[index].is_key_frame(), "each commit follows its own IDR");
            log.commits.push((stream, index));
        }
        log.events.push(event);
    }
}

async fn until(what: &str, mut condition: impl FnMut() -> bool) {
    for _ in 0..2000 {
        if condition() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    panic!("timed out waiting until {what}");
}

struct Fixture {
    viewer_link: peer::PeerHandle,
    host_log: Arc<Mutex<HostLog>>,
    viewer_log: Arc<Mutex<ViewerLog>>,
    host_events: Arc<Mutex<Vec<HostEvent>>>,
    sink: Arc<Mutex<Option<Capture>>>,
    acknowledgements: mpsc::UnboundedSender<DecodeReceipt>,
    host_commands: mpsc::UnboundedSender<HostCommand>,
    viewer_commands: mpsc::UnboundedSender<ViewerCommand>,
}

impl Fixture {
    fn stream_events(&self) -> Vec<(StreamSettings, (i64, i64), Option<String>)> {
        let log = self.viewer_log.lock().unwrap();
        log.events
            .iter()
            .filter_map(|event| match event {
                ViewerEvent::Stream { stream, error } => Some((stream.settings, (stream.width, stream.height), error.clone())),
                _ => None,
            })
            .collect()
    }

    fn packet_count(&self) -> usize {
        self.viewer_log.lock().unwrap().packets.len()
    }

    fn outstanding(&self) -> usize {
        self.sink.lock().unwrap().as_ref().unwrap().frames.outstanding()
    }

    fn hold_decoder(&self) -> usize {
        let mut log = self.viewer_log.lock().unwrap();
        assert!(log.held_receipts.replace(Vec::new()).is_none());
        log.packets.len()
    }

    fn resume_decoder(&self) {
        let mut log = self.viewer_log.lock().unwrap();
        for receipt in log.held_receipts.take().unwrap() {
            self.acknowledgements.send(receipt).unwrap();
        }
    }

    fn has_event(&self, wanted: &ViewerEvent) -> bool {
        self.viewer_log.lock().unwrap().events.contains(wanted)
    }
}

/// Runs both sessions next to `scenario` and returns how each ended.
async fn run_sessions<S, F>(quality: StreamSettings, refuse: Option<StreamSettings>, scenario: S) -> (DeskError, ViewerEnd, Fixture)
where
    S: FnOnce(Arc<Fixture>) -> F,
    F: Future<Output = ()>,
{
    run_sessions_with_codecs(quality, refuse, (false, false), false, scenario).await
}

async fn run_sessions_with_codecs<S, F>(
    quality: StreamSettings,
    refuse: Option<StreamSettings>,
    (host_hevc, viewer_hevc): (bool, bool),
    main10_pq: bool,
    scenario: S,
) -> (DeskError, ViewerEnd, Fixture)
where
    S: FnOnce(Arc<Fixture>) -> F,
    F: Future<Output = ()>,
{
    run_session_fixture(quality, refuse, (host_hevc, viewer_hevc), main10_pq, None, scenario).await
}

async fn run_session_fixture<S, F>(
    quality: StreamSettings,
    refuse: Option<StreamSettings>,
    (host_hevc, viewer_hevc): (bool, bool),
    main10_pq: bool,
    gamepad_bindings: Option<Arc<Mutex<GamepadLog>>>,
    scenario: S,
) -> (DeskError, ViewerEnd, Fixture)
where
    S: FnOnce(Arc<Fixture>) -> F,
    F: Future<Output = ()>,
{
    let gamepad_support = gamepad_bindings.is_some();
    let config = PeerConfig { heartbeat: Duration::from_millis(50), idle_timeout: Duration::from_secs(5) };
    let ((host_peer, host_incoming), (viewer_peer, viewer_incoming)) = if gamepad_support {
        use quietdesk_core::{
            PairingKey,
            tls::{self, Acceptor},
        };
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let key = PairingKey::generate().unwrap();
        let acceptor = Acceptor::new(&key).unwrap();
        let server = async {
            let (tcp, _) = listener.accept().await.unwrap();
            acceptor.accept(tcp).await.unwrap()
        };
        let (host, client) = tokio::join!(server, tls::connect("127.0.0.1", address.port(), &key));
        (peer::spawn(host, config), peer::spawn(client.unwrap(), config))
    } else {
        let (host, viewer) = tokio::io::duplex(256 * 1024);
        (peer::spawn(host, config), peer::spawn(viewer, config))
    };
    let host_log = Arc::new(Mutex::new(HostLog {
        gamepad_bindings,
        hevc_available: host_hevc,
        main10_pq,
        clipboard: Some("来自被控端".to_string()),
        refuse,
        displays: vec![RemoteDisplayInfo::new(1, "横屏", 2560, 1440, true), RemoteDisplayInfo::new(2, "竖屏", 1080, 1920, false)],
        selected: 1,
        supports_actions: true,
        ..HostLog::default()
    }));
    let sink = Arc::new(Mutex::new(None));
    let mut host_platform = FakeHost { log: host_log.clone(), sink: sink.clone() };
    let viewer_log = Arc::new(Mutex::new(ViewerLog { gamepad_support, hevc_available: viewer_hevc, main10_pq, ..ViewerLog::default() }));
    let (acknowledgements, acknowledged) = mpsc::unbounded_channel();
    let mut viewer_platform = FakeViewer { log: viewer_log.clone(), acknowledgements: acknowledgements.clone(), identity: None };
    let (host_commands, host_command_queue) = mpsc::unbounded_channel();
    let (viewer_commands, viewer_command_queue) = mpsc::unbounded_channel();
    let host_events = Arc::new(Mutex::new(Vec::new()));
    let fixture = Arc::new(Fixture {
        viewer_link: viewer_peer.clone(),
        host_log: host_log.clone(),
        viewer_log,
        host_events: host_events.clone(),
        sink: sink.clone(),
        acknowledgements,
        host_commands,
        viewer_commands,
    });
    let options = host_options();
    let producer = tokio::spawn(produce_frames(sink, host_log));
    let record = move |event| host_events.lock().unwrap().push(event);
    let (host_end, viewer_end, ()) = tokio::join!(
        host::run(host_peer, host_incoming, &mut host_platform, options, host_command_queue, record),
        viewer::run(viewer_peer, viewer_incoming, &mut viewer_platform, quality, viewer_command_queue, acknowledged),
        scenario(fixture.clone()),
    );
    producer.abort();
    let fixture = Arc::try_unwrap(fixture).ok().expect("the scenario returned its fixture");
    (host_end, viewer_end, fixture)
}

fn host_options() -> HostOptions {
    HostOptions {
        name: "检查用电脑".to_string(),
        device_id: None,
        allow_control: true,
        clipboard: true,
        preferred: StreamSettings::new(1920, 30, 8),
        limit: StreamSettings::new(2560, 60, 30),
        modifiers: MacModifierMapping::Standard,
        preferred_display: None,
    }
}

#[tokio::test]
async fn rwp32_two_authenticated_display_windows_keep_separate_capture_and_hotplug_lifetimes() {
    use quietdesk_core::{
        PairingKey,
        tls::{self, Acceptor},
    };
    use tokio::net::TcpListener;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let key = PairingKey::generate().unwrap();
    let acceptor = Acceptor::new(&key).unwrap();
    let connect = || async {
        let server = async {
            let (tcp, _) = listener.accept().await.unwrap();
            acceptor.accept(tcp).await.unwrap()
        };
        let (host, client) = tokio::join!(server, tls::connect("127.0.0.1", port, &key));
        (peer::spawn(host, PeerConfig::default()), peer::spawn(client.unwrap(), PeerConfig::default()))
    };
    let ((main_host, main_in), (main_view, main_messages)) = connect().await;
    let ((side_host, side_in), (side_view, side_messages)) = connect().await;
    let layout = || HostLog {
        displays: vec![RemoteDisplayInfo::new(1, "Main", 2560, 1440, true), RemoteDisplayInfo::new(2, "Portrait", 1080, 1920, false)],
        selected: 1,
        canvas: Some(std::num::NonZeroU32::MIN),
        ..HostLog::default()
    };
    let mut main = FakeHost { log: Arc::new(Mutex::new(layout())), sink: Arc::default() };
    let mut side = FakeHost { log: Arc::new(Mutex::new(layout())), sink: Arc::default() };
    let main_log = main.log.clone();
    let side_log = side.log.clone();
    let main_producer = tokio::spawn(produce_frames(main.sink.clone(), main_log.clone()));
    let side_producer = tokio::spawn(produce_frames(side.sink.clone(), side_log.clone()));
    let (_main_host_commands, main_host_queue) = mpsc::unbounded_channel();
    let (side_host_commands, side_host_queue) = mpsc::unbounded_channel();
    let (main_commands, main_queue) = mpsc::unbounded_channel();
    let (side_commands, side_queue) = mpsc::unbounded_channel();
    let (main_receipts, main_decoded) = mpsc::unbounded_channel();
    let (side_receipts, side_decoded) = mpsc::unbounded_channel();
    let mut main_viewer = FakeViewer { log: Arc::default(), acknowledgements: main_receipts, identity: None };
    let mut side_viewer = FakeViewer {
        log: Arc::new(Mutex::new(ViewerLog { display_window: Some(DisplayWindow { id: 2, host: None }), ..Default::default() })),
        acknowledgements: side_receipts,
        identity: None,
    };
    let main_view_log = main_viewer.log.clone();
    let side_view_log = side_viewer.log.clone();
    let quality = StreamSettings::new(1920, 30, 8);
    let scenario = async {
        let bound = |log: &Arc<Mutex<ViewerLog>>, id| {
            let log = log.lock().unwrap();
            let (stream, _) = log.commits.last()?;
            let selected = log.events.iter().rev().find_map(|event| match event {
                ViewerEvent::Displays { selected, pending: None, .. } => *selected,
                _ => None,
            });
            (selected == Some(id)
                && log.events.iter().any(|event| {
                    matches!(event,
                        ViewerEvent::Stream { stream: state, error: None } if state.canvas_generation.is_some() && state.canvas_binding == Some(*stream)
                    )
                }))
            .then_some(*stream)
        };
        until("both windows have a separately bound frame", || bound(&main_view_log, 1).is_some() && bound(&side_view_log, 2).is_some()).await;
        assert_ne!(bound(&main_view_log, 1), bound(&side_view_log, 2));
        let packet_sizes = |log: &Arc<Mutex<ViewerLog>>| log.lock().unwrap().packets.iter().map(VideoPacket::encoded_len).sum::<usize>();
        let before = packet_sizes(&main_view_log) + packet_sizes(&side_view_log);
        let started = std::time::Instant::now();
        tokio::time::sleep(Duration::from_millis(250)).await;
        let bytes = packet_sizes(&main_view_log) + packet_sizes(&side_view_log) - before;
        println!("synthetic total media payload {:.6} Mbit/s across both windows", bytes as f64 * 8.0 / started.elapsed().as_secs_f64() / 1_000_000.0);
        assert!(bytes > 0);

        assert!(main_log.lock().unwrap().switched.is_empty());
        assert_eq!(side_log.lock().unwrap().switched, [2]);
        let mut input = RemoteInput::new(InputKind::KeyDown);
        input.key_code = 8;
        main_commands.send(ViewerCommand::Input(input.clone())).unwrap();
        side_commands.send(ViewerCommand::Input(input)).unwrap();
        until("only the granted window can inject", || !main_log.lock().unwrap().injected.is_empty()).await;
        assert!(side_log.lock().unwrap().injected.is_empty());

        side_log.lock().unwrap().displays.retain(|display| display.id != 2);
        side_host_commands.send(HostCommand::RefreshDisplays).unwrap();
        until("unplug ends the pinned window", || side_log.lock().unwrap().stopped).await;
        assert_eq!(side_log.lock().unwrap().switched, [2]);
        let frames = main_view_log.lock().unwrap().packets.len();
        until("main window continues after side window closes", || main_view_log.lock().unwrap().packets.len() > frames + 3).await;
        assert_eq!(main_log.lock().unwrap().selected, 1);
        main_commands.send(ViewerCommand::Disconnect).unwrap();
    };
    let (_, _, _, side_end, ()) = tokio::time::timeout(Duration::from_secs(10), async {
        tokio::join!(
            host::run(main_host, main_in, &mut main, host_options(), main_host_queue, |_| {}),
            host::run(side_host, side_in, &mut side, host_options().additional_windows_viewer(), side_host_queue, |_| {}),
            viewer::run(main_view, main_messages, &mut main_viewer, quality, main_queue, main_decoded),
            viewer::run(side_view, side_messages, &mut side_viewer, quality, side_queue, side_decoded),
            scenario,
        )
    })
    .await
    .unwrap();
    assert!(side_end.host_ended);
    main_producer.abort();
    side_producer.abort();
}

#[tokio::test]
async fn rwp31_tcp_viewers_isolate_backpressure_release_input_and_replace_the_display_epoch() {
    use quietdesk_core::messages::DesktopWait;
    use tokio::net::{TcpListener, TcpStream};
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let pair = || async {
        let (client, server) = tokio::join!(TcpStream::connect(listener.local_addr().unwrap()), listener.accept());
        (server.unwrap().0, client.unwrap())
    };
    let (slow_host, slow_client) = pair().await;
    let (fast_host, fast_client) = pair().await;
    let (slow_host, slow_in) = peer::spawn(slow_host, PeerConfig::default());
    let (fast_host, fast_in) = peer::spawn(fast_host, PeerConfig::default());
    let (slow_peer, mut slow_messages) = peer::spawn(slow_client, PeerConfig::default());
    let (fast_peer, fast_messages) = peer::spawn(fast_client, PeerConfig::default());
    let (desktop, desktop_state) = tokio::sync::watch::channel(None);
    let log = || HostLog {
        displays: vec![RemoteDisplayInfo::new(1, "First", 1920, 1080, true), RemoteDisplayInfo::new(2, "Second", 1920, 1080, false)],
        selected: 1,
        supports_actions: true,
        canvas: Some(std::num::NonZeroU32::MIN),
        desktop: Some(desktop_state.clone()),
        ..Default::default()
    };
    let mut slow = FakeHost { log: Arc::new(Mutex::new(log())), sink: Arc::default() };
    let mut fast = FakeHost { log: Arc::new(Mutex::new(log())), sink: Arc::default() };
    let (slow_commands, slow_queue) = mpsc::unbounded_channel();
    let (fast_commands, fast_queue) = mpsc::unbounded_channel();
    let (fast_controls, fast_control_queue) = mpsc::unbounded_channel();
    let (receipts, receipt_queue) = mpsc::unbounded_channel();
    let mut viewer = FakeViewer { log: Arc::default(), acknowledgements: receipts, identity: None };
    let view = viewer.log.clone();
    let fast_log = fast.log.clone();
    let slow_log = slow.log.clone();
    let slow_sink = slow.sink.clone();
    let producers = [tokio::spawn(produce_frames(slow.sink.clone(), slow_log.clone())), tokio::spawn(produce_frames(fast.sink.clone(), fast_log.clone()))];
    let settings = StreamSettings::new(1920, 30, 8);
    let fast_options = HostOptions { allow_control: false, ..host_options() };
    let injected_key = quietdesk_core::keymap::PcKey::Scan { code: 0x2E, extended: false };
    let down = InjectOp::Key { key: injected_key, down: true };
    let up = InjectOp::Key { key: injected_key, down: false };
    let key = |peer: &peer::PeerHandle| {
        let mut input = RemoteInput::new(InputKind::KeyDown);
        input.key_code = 8;
        input.independent_caps_lock = Some(true);
        peer.send(&Message::json(MessageKind::Input, &input).unwrap()).unwrap();
    };
    let scenario = async {
        let hello: Hello = next_message(&mut slow_messages).await.read_json().unwrap();
        assert!(hello.can_control);
        let first = next_message(&mut slow_messages).await;
        assert_eq!(first.kind, MessageKind::Video);
        assert!(VideoPacket::decode(&first.payload).unwrap().is_key_frame());
        until("the old viewer fills its frame credits", || slow_sink.lock().unwrap().as_ref().is_some_and(|capture| !capture.frames.has_credit())).await;
        let slow_count = slow_sink.lock().unwrap().as_ref().unwrap().produced;
        until("independent viewer keeps decoding", || view.lock().unwrap().packets.len() > 10).await;
        assert_eq!(slow_sink.lock().unwrap().as_ref().unwrap().produced, slow_count);
        let before = {
            let view = view.lock().unwrap();
            let (stream, index) = view.commits[0];
            assert!(view.packets[index].is_key_frame());
            assert!(view.events.iter().any(|event| matches!(
                event, ViewerEvent::Stream { stream: state, error: None }
                    if state.canvas_generation.is_some_and(|generation| generation.get() == 1) && state.canvas_binding == Some(stream)
            )));
            stream
        };

        key(&slow_peer);
        until("owner has a held key", || slow_log.lock().unwrap().injected == [down]).await;
        let (released, confirmation) = oneshot::channel();
        slow_commands.send(HostCommand::RelinquishInput(released)).unwrap();
        confirmation.await.unwrap();
        assert_eq!(slow_log.lock().unwrap().injected, [down, up]);
        fast_commands.send(HostCommand::AllowControl(true)).unwrap();
        until("other viewer receives control", || view.lock().unwrap().events.contains(&ViewerEvent::Control(true))).await;
        key(&fast_peer);
        until("second viewer holds a key after handoff", || fast_log.lock().unwrap().injected == [down]).await;
        slow_peer.abort();
        until("old viewer disconnects", || slow_log.lock().unwrap().stopped).await;
        let received = view.lock().unwrap().packets.len();
        until("remaining viewer keeps decoding after disconnect", || view.lock().unwrap().packets.len() > received + 5).await;

        fast_log.lock().unwrap().displays.retain(|display| display.id == 2);
        key(&fast_peer);
        until("detached canvas releases the old key before topology refresh", || fast_log.lock().unwrap().injected == [down, up]).await;
        fast_commands.send(HostCommand::RefreshDisplays).unwrap();
        until("a new same-size canvas commits", || view.lock().unwrap().commits.len() > 1).await;
        {
            let view = view.lock().unwrap();
            let (after, index) = view.commits[1];
            assert_ne!(after, before);
            assert!(view.packets[index].is_key_frame());
            assert!(view.events.iter().any(|event| matches!(
                event, ViewerEvent::Stream { stream: state, error: None }
                    if state.canvas_generation.is_some_and(|generation| generation.get() == 2) && state.canvas_binding == Some(after)
            )));
        }
        key(&fast_peer);
        until("the new canvas accepts input", || fast_log.lock().unwrap().injected.last() == Some(&down)).await;
        desktop.send_replace(Some(DesktopWait::SessionChanged));
    };
    let (_, ended, _, ()) = tokio::time::timeout(Duration::from_secs(12), async {
        tokio::join!(
            host::run(slow_host, slow_in, &mut slow, host_options(), slow_queue, |_| {}),
            host::run(fast_host, fast_in, &mut fast, fast_options, fast_queue, |_| {}),
            viewer::run(fast_peer.clone(), fast_messages, &mut viewer, settings, fast_control_queue, receipt_queue),
            scenario,
        )
    })
    .await
    .unwrap();
    drop(fast_controls);
    assert!(ended.to_string().contains(DesktopWait::SessionChanged.message()));
    assert_eq!(fast_log.lock().unwrap().injected, [down, up, down, up]);
    assert!(fast.sink.lock().unwrap().is_none());
    for producer in producers {
        producer.abort();
    }
}

#[tokio::test]
async fn hevc_needs_both_roles_and_a_device_loss_reopens_in_h264() {
    let quality = StreamSettings::new(1920, 60, 20);
    // A second HEVC-capable connection after the failure must probe and select again.
    for (host_hevc, viewer_hevc, lose_device) in [(true, false, false), (false, true, false), (true, true, true), (true, true, false)] {
        let (_, viewer, _) = tokio::time::timeout(
            Duration::from_secs(4),
            run_sessions_with_codecs(quality, None, (host_hevc, viewer_hevc), false, |fixture| async move {
                until("the opening picture commits", || !fixture.viewer_log.lock().unwrap().commits.is_empty()).await;
                let first = {
                    let log = fixture.viewer_log.lock().unwrap();
                    let (first, index) = log.commits[0];
                    let expected = if host_hevc && viewer_hevc { VideoCodec::Hevc } else { VideoCodec::H264 };
                    assert_eq!(log.packets[index].codec, expected);
                    first
                };
                if lose_device {
                    fixture.viewer_commands.send(ViewerCommand::SelectDisplay(2)).unwrap();
                    until("the new display commits an HEVC opening picture", || {
                        let log = fixture.viewer_log.lock().unwrap();
                        log.commits.iter().any(|(stream, index)| *stream != first && log.packets[*index].codec == VideoCodec::Hevc)
                    })
                    .await;
                    fixture.host_log.lock().unwrap().hevc_available = false;
                    until("the H.264 recovery picture commits", || {
                        let log = fixture.viewer_log.lock().unwrap();
                        log.commits.iter().any(|(stream, index)| *stream != first && log.packets[*index].codec == VideoCodec::H264)
                    })
                    .await;
                    let manual = StreamSettings::new(1280, 30, 8);
                    fixture.viewer_commands.send(ViewerCommand::Quality(manual)).unwrap();
                    until("a lower manual ceiling applies after recovery", || {
                        fixture.stream_events().iter().any(|(settings, _, error)| *settings == manual && error.is_none())
                    })
                    .await;
                }
                fixture.viewer_commands.send(ViewerCommand::Disconnect).unwrap();
            }),
        )
        .await
        .unwrap();
        assert!(viewer.local_stop, "{}", viewer.reason);
    }
}

#[tokio::test]
async fn main10_negotiation_survives_sdr_display_switch_and_codec_recovery() {
    let quality = StreamSettings::new(1920, 60, 20);
    let (_, viewer, _) = tokio::time::timeout(
        Duration::from_secs(4),
        run_sessions_with_codecs(quality, None, (true, true), true, |fixture| async move {
            let committed = || {
                let log = fixture.viewer_log.lock().unwrap();
                log.commits
                    .iter()
                    .map(|(_, index)| {
                        let packet = &log.packets[*index];
                        (packet.codec, quietdesk_core::video::hevc_sps_is_main10_pq(&packet.sps))
                    })
                    .collect::<Vec<_>>()
            };
            until("Main10 opening", || committed().last() == Some(&(VideoCodec::Hevc, true))).await;
            fixture.viewer_commands.send(ViewerCommand::SelectDisplay(2)).unwrap();
            until("SDR opening", || committed().last() == Some(&(VideoCodec::Hevc, false))).await;
            fixture.viewer_commands.send(ViewerCommand::SelectDisplay(1)).unwrap();
            until("Main10 restored", || committed().len() >= 3 && committed().last() == Some(&(VideoCodec::Hevc, true))).await;
            fixture.host_log.lock().unwrap().hevc_available = false;
            until("H.264 recovery", || committed().last() == Some(&(VideoCodec::H264, false))).await;
            fixture.viewer_commands.send(ViewerCommand::Disconnect).unwrap();
        }),
    )
    .await
    .unwrap();
    assert!(viewer.local_stop, "{}", viewer.reason);
}

#[tokio::test]
async fn losing_the_capture_producer_ends_the_connected_session() {
    let sessions = run_sessions(StreamSettings::new(1920, 30, 8), None, |fixture| async move {
        until("the viewer commits a stream", || !fixture.viewer_log.lock().unwrap().commits.is_empty()).await;
        *fixture.sink.lock().unwrap() = None;
    });
    let (reason, viewer, _) = tokio::time::timeout(Duration::from_secs(2), sessions).await.expect("capture loss must wake the host");
    assert_eq!(reason.to_string(), "屏幕采集已停止");
    assert!(viewer.retryable && !viewer.host_ended);
}

#[tokio::test]
async fn a_session_negotiates_streams_controls_and_ends_as_the_macos_roles_do() {
    let quality = StreamSettings::new(1920, 60, 20);
    let (host_end, viewer_end, fixture) = run_sessions(quality, None, |fixture| async move {
        // The viewer's first request arrives inside the host's grace period, so the stream starts once, as asked.
        until("the first stream commits", || !fixture.viewer_log.lock().unwrap().commits.is_empty()).await;
        assert_eq!(fixture.host_log.lock().unwrap().configured, [quality]);
        assert_eq!(fixture.stream_events(), [(quality, (1920, 1080), None)]);
        {
            let log = fixture.viewer_log.lock().unwrap();
            let hello_stream =
                VideoStreamState { canvas_generation: None, canvas_binding: None, settings: StreamSettings::new(1920, 30, 8), width: 1920, height: 1080 };
            assert_eq!(
                log.events[0],
                ViewerEvent::Connected {
                    name: "检查用电脑".to_string(),
                    device_id: None,
                    can_control: true,
                    stream: hello_stream,
                    live_settings: true,
                    session_pause: true,
                    input_actions: true,
                    relative_mouse: false,
                    trackpad_gestures: false,
                    clipboard_sync: false,
                    remote_audio: false,
                    type_text: false,
                    session_effects: false,
                    session_lock: false,
                    display_dimming: false,
                    built_in_display_dimmable: false,
                    session_unlock: false,
                    screen_locked: false,
                    desktop_actions: false,
                    show_desktop: false,
                    lock_screen_action: false,
                    restart_system: false,
                    shut_down_system: false,
                    host_platform: None,
                    display_windows: true,
                }
            );
            assert!(log.events.contains(&ViewerEvent::Control(true)), "the viewer subscribed to control changes");
            assert!(log.packets[0].is_key_frame());
        }
        let first = fixture.viewer_log.lock().unwrap().commits[0].1;
        until("frames keep coming while acknowledged", || fixture.packet_count() > first + 9).await;
        assert!(fixture.viewer_log.lock().unwrap().packets[first + 1..=first + 9].iter().all(|packet| !packet.is_key_frame()));

        let stalled = fixture.hold_decoder() + 6;
        until("the entire window reaches the decoder", || fixture.packet_count() == stalled).await;
        tokio::time::sleep(Duration::from_millis(40)).await;
        assert_eq!(fixture.packet_count(), stalled, "receipt of a frame alone does not return credit");
        assert_eq!(fixture.outstanding(), 6);
        fixture.resume_decoder();
        until("frames resume once acknowledged", || fixture.packet_count() > stalled + 3).await;

        // A request above the host's limit is lowered to it, and the viewer learns what it got.
        fixture.viewer_commands.send(ViewerCommand::Quality(StreamSettings::new(8192, 60, 100))).unwrap();
        let limit = StreamSettings::new(2560, 60, 30);
        until("the lowered quality is confirmed", || fixture.stream_events().len() == 2).await;
        assert_eq!(fixture.stream_events()[1], (limit, (2560, 1440), None));
        until("the quality change commits a new media stream", || fixture.viewer_log.lock().unwrap().commits.len() == 2).await;

        // Input reaches the host as key and pointer operations; a pause releases what is held.
        let mut key = RemoteInput::new(InputKind::KeyDown);
        key.key_code = 0x08;
        fixture.viewer_commands.send(ViewerCommand::Input(key)).unwrap();
        until("the key is injected", || fixture.host_log.lock().unwrap().injected.iter().any(|op| matches!(op, InjectOp::Key { down: true, .. }))).await;
        fixture.viewer_commands.send(ViewerCommand::Pause(true)).unwrap();
        until("the pause is confirmed", || fixture.has_event(&ViewerEvent::Paused { paused: true, error: None })).await;
        assert!(fixture.host_log.lock().unwrap().injected.iter().any(|op| matches!(op, InjectOp::Key { down: false, .. })));
        assert!(fixture.host_events.lock().unwrap().contains(&HostEvent::Paused(true)));
        let paused_at = fixture.packet_count();
        fixture.viewer_commands.send(ViewerCommand::Quality(quality)).unwrap();
        until("a quality change while paused takes effect", || fixture.stream_events().len() == 3).await;
        assert_eq!(fixture.stream_events()[2], (quality, (1920, 1080), None));
        assert!(fixture.host_log.lock().unwrap().paused, "the replacement encoder inherits the session pause");
        tokio::time::sleep(Duration::from_millis(30)).await;
        assert_eq!(fixture.packet_count(), paused_at);
        assert_eq!(fixture.viewer_log.lock().unwrap().commits.len(), 2);
        fixture.viewer_commands.send(ViewerCommand::Pause(false)).unwrap();
        until("the resumed media stream commits", || fixture.viewer_log.lock().unwrap().commits.len() == 3).await;
        {
            let log = fixture.viewer_log.lock().unwrap();
            assert_eq!(log.commits[2].1, paused_at, "the first frame after resuming is the committed keyframe");
            for commits in log.commits.windows(2) {
                let (old, new) = (commits[0].0, commits[1].0);
                assert_eq!(old.session_id, new.session_id);
                assert!(new.transport_epoch > old.transport_epoch && new.codec_epoch > old.codec_epoch);
            }
        }
        fixture.host_log.lock().unwrap().static_desktop = true;
        until("all in-flight frames settle after the two switches", || fixture.outstanding() == 0).await;

        // The host's user withdraws control: the viewer hears it and later input is not injected.
        fixture.host_commands.send(HostCommand::AllowControl(false)).unwrap();
        until("the viewer hears control was withdrawn", || fixture.has_event(&ViewerEvent::Control(false))).await;
        let injected = fixture.host_log.lock().unwrap().injected.len();
        let mut click = RemoteInput::new(InputKind::Down);
        (click.x, click.y) = (0.5, 0.5);
        fixture.viewer_commands.send(ViewerCommand::Input(click)).unwrap();

        // Clipboard text travels only when asked for, in both directions.
        fixture.viewer_commands.send(ViewerCommand::RequestClipboard).unwrap();
        until("the host's clipboard text arrives", || fixture.has_event(&ViewerEvent::ClipboardText("来自被控端".to_string()))).await;
        assert_eq!(fixture.host_log.lock().unwrap().injected.len(), injected);
        fixture.viewer_commands.send(ViewerCommand::SendClipboard("来自控制端".to_string())).unwrap();
        until("the viewer's clipboard text is stored", || fixture.host_log.lock().unwrap().clipboard.as_deref() == Some("来自控制端")).await;

        fixture.host_commands.send(HostCommand::End).unwrap();
    })
    .await;
    assert_eq!(host_end.to_string(), "被控端已结束本次连接");
    assert!(viewer_end.host_ended && !viewer_end.retryable, "{viewer_end:?}");
    assert!(fixture.host_log.lock().unwrap().stopped);
}

#[tokio::test]
async fn a_failed_quality_change_keeps_the_previous_stream_and_reports_why() {
    let refused = StreamSettings::new(2560, 60, 30);
    let (_, viewer_end, fixture) = run_sessions(StreamSettings::new(1920, 30, 8), Some(refused), |fixture| async move {
        until("the first frame arrives", || fixture.packet_count() >= 1).await;
        fixture.viewer_commands.send(ViewerCommand::Quality(refused)).unwrap();
        until("the refusal is reported", || fixture.stream_events().len() == 2).await;
        let (settings, size, error) = fixture.stream_events()[1].clone();
        assert_eq!((settings, size), (StreamSettings::new(1920, 30, 8), (1920, 1080)));
        assert!(error.unwrap().contains("编码器不支持"));
        let resumed = fixture.packet_count();
        until("the previous stream continues", || fixture.packet_count() > resumed + 2).await;
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(fixture.stream_events().len(), 2, "the viewer does not ask again for what was declined");
        fixture.viewer_commands.send(ViewerCommand::Disconnect).unwrap();
    })
    .await;
    assert!(!viewer_end.host_ended);
    assert_eq!(fixture.host_log.lock().unwrap().configured, [StreamSettings::new(1920, 30, 8), StreamSettings::new(1920, 30, 8)]);
}

#[tokio::test]
async fn updating_the_display_list_or_confirming_the_same_local_screen_keeps_the_active_stream() {
    run_sessions(StreamSettings::new(1920, 30, 8), None, |fixture| async move {
        until("the first stream commits", || !fixture.viewer_log.lock().unwrap().commits.is_empty()).await;
        fixture.host_log.lock().unwrap().displays[1].name = "已更名".into();
        fixture.host_commands.send(HostCommand::RefreshDisplays).unwrap();
        until("the viewer receives a topology change", || {
            fixture
                .viewer_log
                .lock()
                .unwrap()
                .events
                .iter()
                .any(|event| matches!(event, ViewerEvent::Displays { displays, revision: 0, .. } if displays[1].name == "已更名"))
        })
        .await;
        fixture.host_commands.send(HostCommand::SelectDisplay(None)).unwrap();
        until("the local preference is confirmed", || fixture.host_events.lock().unwrap().contains(&HostEvent::LocalDisplaySelected(None))).await;
        assert!(fixture.host_log.lock().unwrap().switched.is_empty());
        assert_eq!(fixture.stream_events().len(), 1);
        assert_eq!(fixture.viewer_log.lock().unwrap().commits.len(), 1);
        fixture.viewer_commands.send(ViewerCommand::Disconnect).unwrap();
    })
    .await;
}

#[tokio::test]
async fn keys_wait_for_the_confirmed_input_action_and_revoking_control_cancels_the_next_one() {
    run_sessions(StreamSettings::new(1920, 30, 8), None, |fixture| async move {
        until("the stream is ready", || !fixture.viewer_log.lock().unwrap().commits.is_empty()).await;
        let action = |kind: InputAction| fixture.viewer_commands.send(ViewerCommand::Input(kind.remote_input())).unwrap();
        let mut key = RemoteInput::new(InputKind::KeyDown);
        key.key_code = 8;
        key.independent_caps_lock = Some(true);
        action(InputAction::SwitchInputSource);
        fixture.viewer_commands.send(ViewerCommand::Input(key.clone())).unwrap();
        fixture.viewer_commands.send(ViewerCommand::RequestClipboard).unwrap();
        until("the host processed commands following the input", || fixture.has_event(&ViewerEvent::ClipboardText("来自被控端".into()))).await;
        assert!(fixture.host_log.lock().unwrap().injected.is_empty());
        let (sent, complete) = fixture.host_log.lock().unwrap().actions.pop().unwrap();
        assert_eq!(sent, InputAction::SwitchInputSource);
        let confirmed = InputFeedback { message: "已确认合成输入源".into(), caps_locked: false };
        complete.send(Ok(InputActionOutcome::Confirmed(confirmed.clone()))).unwrap();
        until("the viewer receives actual feedback", || fixture.has_event(&ViewerEvent::InputStatus(confirmed.clone()))).await;
        let pressed = InjectOp::Key { key: quietdesk_core::keymap::PcKey::Scan { code: 0x2E, extended: false }, down: true };
        assert_eq!(fixture.host_log.lock().unwrap().injected, [pressed]);
        action(InputAction::ToggleCapsLock);
        key.key_code = 0;
        fixture.viewer_commands.send(ViewerCommand::Input(key)).unwrap();
        until("the second action started", || !fixture.host_log.lock().unwrap().actions.is_empty()).await;
        let (_, cancelled) = fixture.host_log.lock().unwrap().actions.pop().unwrap();
        fixture.host_commands.send(HostCommand::AllowControl(false)).unwrap();
        until("the viewer learns that control was revoked", || fixture.has_event(&ViewerEvent::Control(false))).await;
        assert!(cancelled.is_closed());
        assert_eq!(fixture.host_log.lock().unwrap().injected.len(), 2, "only the previously held C key was released");
        fixture.viewer_commands.send(ViewerCommand::Disconnect).unwrap();
    })
    .await;
}

#[tokio::test]
async fn an_unconfirmed_action_blocks_keyboard_input_until_a_real_pointer_press() {
    run_sessions(StreamSettings::new(1920, 30, 8), None, |fixture| async move {
        until("the stream is ready", || !fixture.viewer_log.lock().unwrap().commits.is_empty()).await;
        let send = |input| fixture.viewer_commands.send(ViewerCommand::Input(input)).unwrap();
        let mut key = RemoteInput::new(InputKind::KeyDown);
        key.key_code = 8;
        key.independent_caps_lock = Some(true);
        send(InputAction::SwitchInputSource.remote_input());
        send(key.clone());
        fixture.viewer_commands.send(ViewerCommand::RequestClipboard).unwrap();
        until("the host has read the queued key", || fixture.has_event(&ViewerEvent::ClipboardText("来自被控端".into()))).await;
        let (_, complete) = fixture.host_log.lock().unwrap().actions.pop().unwrap();
        let feedback = InputFeedback { message: "请点击远端输入位置后继续".into(), caps_locked: true };
        complete.send(Ok(InputActionOutcome::Unconfirmed(feedback.clone()))).unwrap();
        until("the failure includes the observed Caps state", || fixture.has_event(&ViewerEvent::InputStatus(feedback.clone()))).await;
        fixture.host_log.lock().unwrap().refuse_next_button_down = true;
        send(RemoteInput::new(InputKind::Move));
        send(key.clone());
        let mut flags = RemoteInput::new(InputKind::Flags);
        flags.key_code = quietdesk_core::keymap::mac::SHIFT;
        flags.flags = quietdesk_core::keymap::mac::FLAG_SHIFT;
        send(flags);
        send(InputAction::ToggleCapsLock.remote_input());
        fixture.viewer_commands.send(ViewerCommand::ReleaseInput).unwrap();
        send(key.clone());
        send(RemoteInput::new(InputKind::Down));
        send(RemoteInput::new(InputKind::Up));
        send(key.clone());
        send(RemoteInput::new(InputKind::Down));
        send(RemoteInput::new(InputKind::Up));
        send(key);
        let pressed = InjectOp::Key { key: quietdesk_core::keymap::PcKey::Scan { code: 0x2e, extended: false }, down: true };
        until("typing resumes after the click", || fixture.host_log.lock().unwrap().injected.contains(&pressed)).await;
        {
            use quietdesk_core::input::MouseButton;
            let log = fixture.host_log.lock().unwrap();
            let accepted_click = log.injected.iter().position(|op| *op == InjectOp::Button { button: MouseButton::Left, down: true }).unwrap();
            assert!(log.injected[..accepted_click].iter().all(|op| !matches!(op, InjectOp::Key { .. })));
            assert_eq!(log.injected.iter().filter(|op| matches!(op, InjectOp::Key { .. })).collect::<Vec<_>>(), [&pressed]);
            assert!(log.actions.is_empty());
        }
        fixture.viewer_commands.send(ViewerCommand::Disconnect).unwrap();
    })
    .await;
}

#[tokio::test]
async fn a_forwarded_modifier_cannot_combine_with_the_platform_shortcut() {
    run_sessions(StreamSettings::new(1920, 30, 8), None, |fixture| async move {
        until("the stream is ready", || !fixture.viewer_log.lock().unwrap().commits.is_empty()).await;
        let mut flags = RemoteInput::new(InputKind::Flags);
        flags.key_code = quietdesk_core::keymap::mac::SHIFT;
        flags.flags = quietdesk_core::keymap::mac::FLAG_SHIFT;
        fixture.viewer_commands.send(ViewerCommand::Input(flags)).unwrap();
        fixture.viewer_commands.send(ViewerCommand::Input(InputAction::SwitchInputSource.remote_input())).unwrap();
        fixture.viewer_commands.send(ViewerCommand::RequestClipboard).unwrap();
        until("the host handled the action", || fixture.has_event(&ViewerEvent::ClipboardText("来自被控端".into()))).await;
        {
            let log = fixture.host_log.lock().unwrap();
            assert!(log.actions.is_empty());
            let shift = quietdesk_core::keymap::pc::LEFT_SHIFT;
            assert_eq!(log.injected, [InjectOp::Key { key: shift, down: true }, InjectOp::Key { key: shift, down: false }]);
        }
        fixture.viewer_commands.send(ViewerCommand::Disconnect).unwrap();
    })
    .await;
}

#[tokio::test]
async fn an_unknown_capability_cannot_enable_control_or_file_transfer() {
    use quietdesk_core::messages::ControlStatus;

    let (left, right) = tokio::io::duplex(8192);
    let (host, incoming) = peer::spawn(left, PeerConfig::default());
    let (viewer, mut messages) = peer::spawn(right, PeerConfig::default());
    let log = Arc::new(Mutex::new(HostLog::default()));
    let mut platform = FakeHost { log: log.clone(), sink: Arc::default() };
    let (_commands, queue) = mpsc::unbounded_channel();
    let mut options = host_options();
    options.allow_control = false;
    let exchange = async {
        let hello: Hello = next_message(&mut messages).await.read_json().unwrap();
        assert_eq!(hello.capability_negotiation_v1, Some(true));
        assert!(!hello.can_control);
        viewer.send(&Message::new(MessageKind::CapabilityOffer, vec![0xff, 0xfe])).unwrap();
        assert_eq!(next_message(&mut messages).await.kind, MessageKind::CapabilityOffer);

        viewer.send(&Message::json(MessageKind::Input, &RemoteInput::new(InputKind::Down)).unwrap()).unwrap();
        viewer.send(&Message::empty(MessageKind::ControlStatus)).unwrap();
        let status = next_message(&mut messages).await;
        assert_eq!(status.kind, MessageKind::ControlStatus);
        assert!(!status.read_json::<ControlStatus>().unwrap().can_control);
        assert!(log.lock().unwrap().injected.is_empty());

        // A valid standalone file hello is still inadmissible on desktop control.
        let file_hello = serde_json::json!({"hello":{"clientVersion":1,"clientName":"fixture","deviceID":null}});
        viewer.send(&Message::json(MessageKind::FileControl, &file_hello).unwrap()).unwrap();
    };
    let (reason, ()) =
        tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(host::run(host, incoming, &mut platform, options, queue, |_| {}), exchange) })
            .await
            .unwrap();
    assert!(matches!(reason, DeskError::Invalid(ref message) if message.contains("不支持")));
}

#[tokio::test]
async fn same_loopback_target_accepts_the_same_action_over_pairing_and_an_account_grant() {
    use quietdesk_core::PairingKey;
    use quietdesk_core::messages::{DesktopActionRequest, DesktopActionResult, RemoteDesktopAction};
    use quietdesk_core::pairing_approval::{Incoming, classify};
    use quietdesk_core::tls::{self, Acceptor};
    use tokio::io::AsyncWriteExt;
    use tokio::net::TcpListener;
    use uuid::Uuid;

    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let manual = PairingKey::generate().unwrap();
    let account = PairingKey::generate().unwrap();
    let grant = Uuid::new_v4();
    let log = Arc::new(Mutex::new(HostLog { supports_desktop_actions: true, ..HostLog::default() }));
    let serve = async {
        for expected in [Incoming::Legacy, Incoming::Trusted(grant)] {
            let (mut tcp, _) = listener.accept().await.unwrap();
            let incoming = classify(&mut tcp).await.unwrap();
            assert_eq!(incoming, expected);
            let acceptor = match incoming {
                Incoming::Legacy => Acceptor::new(&manual),
                Incoming::Trusted(id) => Acceptor::new_trusted(id, &account),
                _ => unreachable!(),
            }
            .unwrap();
            let (peer, messages) = peer::spawn(acceptor.accept(tcp).await.unwrap(), PeerConfig::default());
            let (_commands, queue) = mpsc::unbounded_channel();
            let mut platform = FakeHost { log: log.clone(), sink: Arc::default() };
            host::run(peer, messages, &mut platform, host_options(), queue, |_| {}).await;
        }
    };
    let use_action = async {
        for (index, trusted) in [false, true].into_iter().enumerate() {
            let mut stream = if trusted {
                tls::connect_trusted("127.0.0.1", port, grant, &account).await.unwrap()
            } else {
                tls::connect("127.0.0.1", port, &manual).await.unwrap()
            };
            let hello: Hello = viewer::read_initial_hello(&mut stream).await.unwrap().read_json().unwrap();
            assert!(hello.can_control);
            until("synthetic capture is ready", || log.lock().unwrap().configured.len() > index).await;
            let action = RemoteDesktopAction::MissionControl;
            assert!(action.supported_by(&hello));
            let request = DesktopActionRequest { id: Uuid::new_v4(), action };
            stream.write_all(&Message::json(MessageKind::DesktopActionRequest, &request).unwrap().framed().unwrap()).await.unwrap();
            loop {
                let reply = quietdesk_core::wire::read_message(&mut stream).await.unwrap().unwrap();
                if reply.kind == MessageKind::DesktopActionResult {
                    assert_eq!(reply.read_json::<DesktopActionResult>().unwrap(), DesktopActionResult::new(request.id, None));
                    break;
                }
            }
        }
    };
    tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(serve, use_action) }).await.unwrap();
    assert_eq!(log.lock().unwrap().desktop_requests, [RemoteDesktopAction::MissionControl; 2]);
}

#[tokio::test]
async fn unsupported_system_action_returns_error_and_keeps_session_open() {
    use quietdesk_core::messages::DesktopActionResult;
    let (left, right) = tokio::io::duplex(8192);
    let (host, incoming) = peer::spawn(left, PeerConfig::default());
    let (viewer, mut messages) = peer::spawn(right, PeerConfig::default());
    let log = Arc::new(Mutex::new(HostLog { supports_desktop_actions: true, ..Default::default() }));
    let mut platform = FakeHost { log: log.clone(), sink: Arc::default() };
    let (commands, queue) = mpsc::unbounded_channel();
    let exchange = async {
        let hello: Hello = next_message(&mut messages).await.read_json().unwrap();
        assert_eq!(hello.desktop_actions_v1, Some(true));
        assert_eq!(hello.restart_system_v1, None);
        until("capture starts", || !log.lock().unwrap().configured.is_empty()).await;
        let id = uuid::Uuid::new_v4();
        viewer
            .send(
                &Message::json(
                    MessageKind::DesktopActionRequest,
                    &serde_json::json!({
                        "id": id, "action": "restartSystem"
                    }),
                )
                .unwrap(),
            )
            .unwrap();
        let reply = next_message(&mut messages).await;
        assert_eq!(reply.kind, MessageKind::DesktopActionResult);
        let result: DesktopActionResult = reply.read_json().unwrap();
        assert_eq!(result.id, id);
        assert_eq!(result.error.as_deref(), Some("当前系统不支持该远端操作"));
        viewer.send(&Message::new(MessageKind::Clipboard, b"still connected".to_vec())).unwrap();
        until("host handles another message", || log.lock().unwrap().clipboard.as_deref() == Some("still connected")).await;
        commands.send(HostCommand::End).unwrap();
    };
    tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(host::run(host, incoming, &mut platform, host_options(), queue, |_| {}), exchange) })
        .await
        .unwrap();
}

#[tokio::test]
async fn only_a_capable_host_starts_gestures_and_cancels_its_contacts_on_release() {
    use quietdesk_core::messages::{Hello, ScrollPhase, TrackpadGesture};
    for supported in [false, true] {
        let (left, right) = tokio::io::duplex(8192);
        let (host, incoming) = peer::spawn(left, PeerConfig::default());
        let (viewer, mut messages) = peer::spawn(right, PeerConfig::default());
        let log = Arc::new(Mutex::new(HostLog { supports_gestures: supported, ..Default::default() }));
        let mut platform = FakeHost { log: log.clone(), sink: Arc::default() };
        let (commands, queue) = mpsc::unbounded_channel();
        let exchange = async {
            let hello: Hello = next_message(&mut messages).await.read_json().unwrap();
            assert_eq!(hello.trackpad_gestures_v1, supported.then_some(true));
            until("capture starts", || !log.lock().unwrap().configured.is_empty()).await;
            let mut input = RemoteInput::new(InputKind::Magnify);
            (input.x, input.y) = (0.5, 0.2);
            input.magnification = Some(0.15);
            input.gesture_phase = Some(ScrollPhase::Began);
            viewer.send(&Message::json(MessageKind::Input, &input).unwrap()).unwrap();
            if supported {
                until("the platform can check its contacts without another input", || log.lock().unwrap().checked_gesture).await;
            }
            viewer.send(&Message::empty(MessageKind::ReleaseInput)).unwrap();
            viewer.send(&Message::new(MessageKind::Clipboard, b"received".to_vec())).unwrap();
            until("the host passed the release", || log.lock().unwrap().clipboard.as_deref() == Some("received")).await;
            {
                let log = log.lock().unwrap();
                if supported {
                    assert_eq!(
                        log.injected,
                        [
                            InjectOp::Gesture { gesture: TrackpadGesture::Magnify(0.15), phase: Some(ScrollPhase::Began), x: 0.5, y: 0.2, relative: false },
                            InjectOp::CancelGestures
                        ]
                    );
                } else {
                    assert!(log.injected.is_empty());
                }
            }
            commands.send(HostCommand::End).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(host::run(host, incoming, &mut platform, host_options(), queue, |_| {}), exchange) })
            .await
            .unwrap();
    }
}

async fn pause_confirmed(messages: &mut mpsc::Receiver<PeerEvent>, id: uuid::Uuid, paused: bool) {
    loop {
        let message = next_message(messages).await;
        if message.kind == MessageKind::SessionPauseResult {
            let result: quietdesk_core::messages::SessionPauseResult = message.read_json().unwrap();
            assert_eq!((result.id, result.paused, result.error), (id, paused, None));
            return;
        }
    }
}

#[tokio::test]
async fn an_input_only_pause_keeps_input_on_a_capable_host_and_an_ordinary_pause_blocks_it() {
    use quietdesk_core::messages::{Hello, SessionPauseRequest};
    for supported in [false, true] {
        let (left, right) = tokio::io::duplex(64 * 1024);
        let (host, incoming) = peer::spawn(left, PeerConfig::default());
        let (viewer, mut messages) = peer::spawn(right, PeerConfig::default());
        let log = Arc::new(Mutex::new(HostLog { supports_input_only: supported, ..Default::default() }));
        let mut platform = FakeHost { log: log.clone(), sink: Arc::default() };
        let (commands, queue) = mpsc::unbounded_channel();
        let exchange = async {
            let hello: Hello = next_message(&mut messages).await.read_json().unwrap();
            assert_eq!(hello.input_only_v1, supported.then_some(true));
            until("capture starts", || !log.lock().unwrap().configured.is_empty()).await;
            let pause = |paused, keep_input| {
                let request = SessionPauseRequest { id: uuid::Uuid::new_v4(), paused, keep_input };
                viewer.send(&Message::json(MessageKind::SessionPauseRequest, &request).unwrap()).unwrap();
                request.id
            };
            let mut moved = RemoteInput::new(InputKind::Move);
            (moved.x, moved.y) = (0.25, 0.75);
            let op = InjectOp::Move { x: 0.25, y: 0.75 };

            let id = pause(true, Some(true));
            pause_confirmed(&mut messages, id, true).await;
            assert!(log.lock().unwrap().paused);
            assert_eq!(log.lock().unwrap().spans_desktop, supported);
            viewer.send(&Message::json(MessageKind::Input, &moved).unwrap()).unwrap();
            viewer.send(&Message::new(MessageKind::Clipboard, b"first".to_vec())).unwrap();
            until("the host passed the input", || log.lock().unwrap().clipboard.as_deref() == Some("first")).await;
            assert_eq!(log.lock().unwrap().injected.contains(&op), supported);

            let id = pause(true, None);
            pause_confirmed(&mut messages, id, true).await;
            assert!(!log.lock().unwrap().spans_desktop);
            log.lock().unwrap().injected.clear();
            viewer.send(&Message::json(MessageKind::Input, &moved).unwrap()).unwrap();
            viewer.send(&Message::new(MessageKind::Clipboard, b"second".to_vec())).unwrap();
            until("the host passed the blocked input", || log.lock().unwrap().clipboard.as_deref() == Some("second")).await;
            assert!(!log.lock().unwrap().injected.contains(&op));

            let id = pause(false, Some(true));
            pause_confirmed(&mut messages, id, false).await;
            assert!(!log.lock().unwrap().paused && !log.lock().unwrap().spans_desktop);
            commands.send(HostCommand::End).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(host::run(host, incoming, &mut platform, host_options(), queue, |_| {}), exchange) })
            .await
            .unwrap();
    }
}

#[tokio::test]
async fn an_unadvertised_relative_mouse_cannot_click_the_absolute_placeholder() {
    use quietdesk_core::messages::Hello;
    let (left, right) = tokio::io::duplex(8192);
    let (host, incoming) = peer::spawn(left, PeerConfig::default());
    let (viewer, mut messages) = peer::spawn(right, PeerConfig::default());
    let log = Arc::new(Mutex::new(HostLog::default()));
    let mut platform = FakeHost { log: log.clone(), sink: Arc::default() };
    let (commands, queue) = mpsc::unbounded_channel();
    let exchange = async {
        let hello: Hello = next_message(&mut messages).await.read_json().unwrap();
        assert!(hello.relative_mouse_v1.is_none());
        until("capture starts", || !log.lock().unwrap().configured.is_empty()).await;
        let mut absolute = RemoteInput::new(InputKind::Move);
        absolute.x = 0.8;
        absolute.y = 0.3;
        for input in [RemoteInput::new(InputKind::Down).at_current_pointer(), absolute] {
            viewer.send(&Message::json(MessageKind::Input, &input).unwrap()).unwrap();
        }
        let moved = InjectOp::Move { x: 0.8, y: 0.3 };
        until("ordinary movement is accepted", || log.lock().unwrap().injected.contains(&moved)).await;
        assert_eq!(log.lock().unwrap().injected, [moved]);
        commands.send(HostCommand::End).unwrap();
    };
    tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(host::run(host, incoming, &mut platform, host_options(), queue, |_| {}), exchange) })
        .await
        .unwrap();
}

#[tokio::test]
async fn an_unavailable_input_action_cannot_disable_legacy_caps_synchronization() {
    use quietdesk_core::messages::Hello;
    let (left, right) = tokio::io::duplex(64 * 1024);
    let (host, incoming) = peer::spawn(left, PeerConfig::default());
    let (viewer, mut messages) = peer::spawn(right, PeerConfig::default());
    let log = Arc::new(Mutex::new(HostLog::default()));
    let mut platform = FakeHost { log: log.clone(), sink: Arc::default() };
    let (commands, queue) = mpsc::unbounded_channel();
    let exchange = async {
        let hello = next_message(&mut messages).await;
        assert_eq!(hello.kind, MessageKind::Hello);
        assert!(hello.read_json::<Hello>().unwrap().input_actions.is_none());
        until("capture starts", || !log.lock().unwrap().configured.is_empty()).await;
        let mut key = RemoteInput::new(InputKind::KeyDown);
        key.key_code = 8;
        key.flags = quietdesk_core::keymap::mac::FLAG_CAPS_LOCK;
        key.independent_caps_lock = Some(true);
        for input in [InputAction::ToggleCapsLock.remote_input(), key] {
            viewer.send(&Message::json(MessageKind::Input, &input).unwrap()).unwrap();
        }
        until("the legacy key is injected", || !log.lock().unwrap().injected.is_empty()).await;
        {
            let log = log.lock().unwrap();
            assert!(log.actions.is_empty());
            assert_eq!(log.injected[0], InjectOp::CapsLock(true));
        }
        commands.send(HostCommand::End).unwrap();
    };
    tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(host::run(host, incoming, &mut platform, host_options(), queue, |_| {}), exchange) })
        .await
        .unwrap();
}

#[tokio::test]
async fn an_older_viewer_reconnects_for_a_new_screen_size_without_receiving_display_messages() {
    let (host_stream, viewer_stream) = tokio::io::duplex(64 * 1024);
    let (host_peer, incoming) = peer::spawn(host_stream, PeerConfig::default());
    let (_viewer, mut from_host) = peer::spawn(viewer_stream, PeerConfig::default());
    let log = HostLog {
        displays: vec![RemoteDisplayInfo::new(1, "主屏", 2560, 1440, true), RemoteDisplayInfo::new(2, "外接屏", 720, 1280, false)],
        selected: 1,
        ..HostLog::default()
    };
    let mut capture = FakeHost { log: Arc::new(Mutex::new(log)), sink: Arc::default() };
    let (commands, queue) = mpsc::unbounded_channel();
    let (notices, mut updates) = mpsc::unbounded_channel();
    let host = host::run(host_peer, incoming, &mut capture, host_options(), queue, |event| {
        let _ = notices.send(event);
    });
    let client = async {
        assert!(matches!(from_host.recv().await.unwrap(), PeerEvent::Message(message) if message.kind == MessageKind::Hello));
        commands.send(HostCommand::SelectDisplay(Some(2))).unwrap();
        while let Some(event) = from_host.recv().await {
            if let PeerEvent::Message(message) = event {
                assert_ne!(message.kind, MessageKind::DisplayControl);
            }
        }
    };
    let (reason, ()) = tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(host, client) }).await.unwrap();
    assert!(reason.is_retryable());
    assert_eq!(capture.log.lock().unwrap().switched, [2]);
    assert!(std::iter::from_fn(|| updates.try_recv().ok()).any(|event| event == HostEvent::LocalDisplaySelected(Some(2))));
}

#[tokio::test]
async fn a_paused_display_switch_resumes_on_the_selected_screen_and_rolls_back_a_failed_switch() {
    run_sessions(StreamSettings::new(1920, 30, 8), None, |fixture| async move {
        until("the first stream commits", || !fixture.viewer_log.lock().unwrap().commits.is_empty()).await;
        fixture.viewer_commands.send(ViewerCommand::Pause(true)).unwrap();
        until("the viewer pauses", || fixture.has_event(&ViewerEvent::Paused { paused: true, error: None })).await;
        fixture.viewer_commands.send(ViewerCommand::SelectDisplay(2)).unwrap();
        until("the second display is selected", || {
            fixture
                .viewer_log
                .lock()
                .unwrap()
                .events
                .iter()
                .any(|event| matches!(event, ViewerEvent::Displays { selected: Some(2), pending: None, error: None, revision: 1, .. }))
        })
        .await;
        assert_eq!(fixture.stream_events().last().unwrap().1, (1080, 1920));
        assert!(fixture.host_log.lock().unwrap().paused);
        assert_eq!(fixture.viewer_log.lock().unwrap().commits.len(), 1);
        fixture.viewer_commands.send(ViewerCommand::Pause(false)).unwrap();
        until("the new screen commits its keyframe", || fixture.viewer_log.lock().unwrap().commits.len() == 2).await;
        fixture.host_log.lock().unwrap().refused_display = Some(1);
        fixture.viewer_commands.send(ViewerCommand::SelectDisplay(1)).unwrap();
        until("the failed selection reports the live screen", || {
            fixture
                .viewer_log
                .lock()
                .unwrap()
                .events
                .iter()
                .any(|event| matches!(event, ViewerEvent::Displays { selected: Some(2), pending: None, error: Some(reason), revision: 1, .. } if reason == "无法切换采集源"))
        })
        .await;
        until("the retained source resumes", || fixture.viewer_log.lock().unwrap().commits.len() == 3).await;
        assert_eq!(fixture.stream_events().last().unwrap().1, (1080, 1920));
        {
            let mut log = fixture.host_log.lock().unwrap();
            log.refused_display = None;
            log.displays.retain(|screen| screen.id != 2);
        }
        fixture.host_commands.send(HostCommand::RefreshDisplays).unwrap();
        until("removal commits the remaining screen", || fixture.viewer_log.lock().unwrap().commits.len() == 4).await;
        assert_eq!(fixture.stream_events().last().unwrap().1, (1920, 1080));
        assert_eq!(fixture.host_log.lock().unwrap().switched, [2, 1]);
        assert!(fixture.viewer_log.lock().unwrap().events.iter().any(|event| matches!(event, ViewerEvent::Displays { selected: Some(1), revision: 2, .. })));
        assert!(!fixture.host_events.lock().unwrap().iter().any(|event| matches!(event, HostEvent::LocalDisplaySelected(_))));
        fixture.viewer_commands.send(ViewerCommand::Disconnect).unwrap();
    })
    .await;
}

#[tokio::test]
async fn resume_retires_the_old_window_and_only_encodes_one_new_idr_until_commit() {
    let (_, viewer_end, _) = run_sessions(StreamSettings::new(1920, 30, 8), None, |fixture| async move {
        until("the first stream commits", || !fixture.viewer_log.lock().unwrap().commits.is_empty()).await;
        fixture.host_log.lock().unwrap().stale_frame_on_key_request = true;
        let stalled = fixture.hold_decoder() + 4;
        until("the previous stream has no credit", || fixture.packet_count() == stalled).await;

        fixture.viewer_commands.send(ViewerCommand::Pause(true)).unwrap();
        until("pause is confirmed", || fixture.has_event(&ViewerEvent::Paused { paused: true, error: None })).await;
        fixture.viewer_commands.send(ViewerCommand::Pause(false)).unwrap();
        until("the new keyframe arrives despite the four outstanding old frames", || fixture.packet_count() == stalled + 1).await;
        assert!(fixture.viewer_log.lock().unwrap().packets[stalled].is_key_frame());
        let encoded = fixture.sink.lock().unwrap().as_ref().unwrap().produced;
        tokio::time::sleep(Duration::from_millis(80)).await;
        assert_eq!(fixture.packet_count(), stalled + 1);
        assert_eq!(fixture.sink.lock().unwrap().as_ref().unwrap().produced, encoded, "the encoder must not advance past an uncommitted keyframe");
        assert_eq!(fixture.outstanding(), 1);
        assert_eq!(fixture.viewer_log.lock().unwrap().commits.len(), 1);

        // These callbacks include old-stream decodes that finished after the host retired that stream.
        fixture.host_log.lock().unwrap().static_desktop = true;
        fixture.resume_decoder();
        until("the held keyframe commits", || fixture.viewer_log.lock().unwrap().commits.len() == 2).await;
        until("every credit is returned exactly once", || fixture.outstanding() == 0).await;
        let next = fixture.hold_decoder() + 4;
        fixture.host_log.lock().unwrap().static_desktop = false;
        until("all four slots are available to the resumed stream", || fixture.packet_count() == next).await;
        assert_eq!(fixture.outstanding(), 4);
        fixture.viewer_commands.send(ViewerCommand::Disconnect).unwrap();
    })
    .await;
    assert!(!viewer_end.retryable);
}

async fn next_message(messages: &mut mpsc::Receiver<PeerEvent>) -> Message {
    loop {
        match messages.recv().await.unwrap() {
            PeerEvent::Message(reply) => return reply,
            PeerEvent::RoundTrip(_) | PeerEvent::AssistanceInput(..) => continue,
            PeerEvent::Closed(reason) => panic!("session closed while waiting for a message: {reason}"),
        }
    }
}

#[tokio::test]
async fn session_effects_require_local_approval_and_report_actual_state_after_path_change_and_revocation() {
    let (host_stream, viewer_stream) = tokio::io::duplex(64 * 1024);
    let (host, incoming) = peer::spawn(host_stream, PeerConfig::default());
    let (viewer, mut messages) = peer::spawn(viewer_stream, PeerConfig::default());
    let (consent, mut local) = mpsc::unbounded_channel();
    let log = Arc::new(Mutex::new(HostLog { effect_approval: Some(consent), ..HostLog::default() }));
    let mut platform = FakeHost { log: log.clone(), sink: Arc::new(Mutex::new(None)) };
    let (commands, command_queue) = mpsc::unbounded_channel();
    let send_effects = |state| {
        let request = SessionEffectsRequest { id: uuid::Uuid::new_v4(), state };
        viewer.send(&Message::json(MessageKind::SessionEffectsRequest, &request).unwrap()).unwrap();
        request.id
    };

    async fn result(messages: &mut mpsc::Receiver<PeerEvent>, id: Option<uuid::Uuid>) -> SessionEffectsResult {
        loop {
            let message = next_message(messages).await;
            if message.kind == MessageKind::SessionEffectsResult {
                let result: SessionEffectsResult = message.read_json().unwrap();
                if result.id == id {
                    return result;
                }
            }
        }
    }

    let scenario = async {
        let hello: Hello = next_message(&mut messages).await.read_json().unwrap();
        assert_eq!(hello.session_effects, Some(true));
        assert_eq!(hello.session_lock_v1, None);
        let settings = StreamSettingsRequest::new(host_options().preferred);
        viewer.send(&Message::json(MessageKind::StreamSettingsRequest, &settings).unwrap()).unwrap();
        while next_message(&mut messages).await.kind != MessageKind::StreamSettingsResult {}

        let both = SessionEffectsState { muted: true, privacy: true, ..Default::default() };
        let denied = send_effects(both);
        let (prompt, approve) = local.recv().await.unwrap();
        assert_eq!(prompt, both);
        assert_eq!(log.lock().unwrap().effects, SessionEffectsState::default());
        approve.send(false).unwrap();
        let answer = result(&mut messages, Some(denied)).await;
        assert_eq!(answer.state, SessionEffectsState::default());
        assert!(answer.error.is_some());

        // The audio path passes its probe, while the screen path cannot be separated.
        let mixed = send_effects(both);
        local.recv().await.unwrap().1.send(true).unwrap();
        let answer = result(&mut messages, Some(mixed)).await;
        assert_eq!(answer.state, SessionEffectsState { muted: true, ..Default::default() });
        assert!(answer.error.is_some());

        log.lock().unwrap().privacy_probe_passes = true;
        let requested = send_effects(both);
        let (prompt, approve) = local.recv().await.unwrap();
        assert!(prompt.privacy && !prompt.muted);
        approve.send(true).unwrap();
        assert_eq!(result(&mut messages, Some(requested)).await.state, both);

        // Simulate loss of the verified display surface.
        log.lock().unwrap().effects.privacy = false;
        let changed = result(&mut messages, None).await;
        assert!(changed.state.muted && !changed.state.privacy && changed.error.is_some());

        let cancelled = send_effects(both);
        let (_, approve) = local.recv().await.unwrap();
        commands.send(HostCommand::AllowControl(false)).unwrap();
        assert_eq!(result(&mut messages, Some(cancelled)).await.state, SessionEffectsState::default());
        assert!(approve.send(true).is_err());

        commands.send(HostCommand::End).unwrap();
    };
    tokio::time::timeout(Duration::from_secs(4), async {
        tokio::join!(host::run(host, incoming, &mut platform, host_options(), command_queue, |_| {}), scenario);
    })
    .await
    .unwrap();
    assert_eq!(log.lock().unwrap().effects, SessionEffectsState::default());
}

#[tokio::test]
async fn a_host_binds_the_first_viewer_id_and_accepts_a_later_name_without_granting_control() {
    use quietdesk_core::messages::ControlStatus;
    for enabled in [false, true] {
        let (left, right) = tokio::io::duplex(16 * 1024);
        let (host, incoming) = peer::spawn(left, PeerConfig::default());
        let (viewer, mut replies) = peer::spawn(right, PeerConfig::default());
        let mut platform = FakeHost { log: Arc::default(), sink: Arc::default() };
        let (_commands, queue) = mpsc::unbounded_channel();
        let local_id = enabled.then(uuid::Uuid::new_v4);
        let options = HostOptions { device_id: local_id, allow_control: false, ..host_options() };
        let remote_id = uuid::Uuid::new_v4();
        let mut notices = Vec::new();
        let (events, mut observed) = mpsc::unbounded_channel();
        let exchange = async {
            let hello: Hello = next_message(&mut replies).await.read_json().unwrap();
            assert_eq!((hello.device_id, hello.device_identity_exchange), (local_id, enabled.then_some(true)));
            let announce = |id: uuid::Uuid, name: &str| {
                viewer.send(&Message::json(MessageKind::DeviceIdentity, &DeviceIdentity { id, name: name.into() }).unwrap()).unwrap()
            };
            announce(remote_id, "  首个\n设备 ");
            if enabled {
                announce(remote_id, "首个 设备");
                announce(remote_id, "已改名");
                viewer.send(&Message::empty(MessageKind::ControlStatus)).unwrap();
                let status = next_message(&mut replies).await;
                assert_eq!(status.kind, MessageKind::ControlStatus);
                assert!(!status.read_json::<ControlStatus>().unwrap().can_control);
                announce(uuid::Uuid::new_v4(), "冒名设备");
            }
        };
        let (end, ()) = tokio::time::timeout(Duration::from_secs(3), async {
            tokio::join!(
                host::run(host, incoming, &mut platform, options, queue, |notice| {
                    let _ = events.send(notice);
                }),
                exchange
            )
        })
        .await
        .unwrap();
        while let Ok(notice) = observed.try_recv() {
            if let HostEvent::ViewerIdentity(identity) = notice {
                notices.push(identity);
            }
        }
        assert!(!end.is_retryable());
        if enabled {
            assert_eq!(end.to_string(), "连接中的设备标识发生变化");
            assert_eq!(notices, [DeviceIdentity { id: remote_id, name: "首个 设备".into() }, DeviceIdentity { id: remote_id, name: "已改名".into() }]);
        } else {
            assert!(notices.is_empty());
        }
    }
}

#[tokio::test]
async fn a_viewer_exchanges_only_an_available_local_identity_and_treats_the_host_id_as_metadata() {
    let host_id = uuid::Uuid::new_v4();
    let viewer_id = uuid::Uuid::new_v4();
    for (id, exchange_id, local) in
        [(Some(host_id), None, true), (Some(host_id), Some(false), true), (None, Some(true), true), (Some(host_id), Some(true), false)]
    {
        let (left, right) = tokio::io::duplex(16 * 1024);
        let (host, mut replies) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (commands, queue) = mpsc::unbounded_channel();
        let (acknowledgements, decoded) = mpsc::unbounded_channel();
        let log = Arc::new(Mutex::new(ViewerLog::default()));
        let mut platform =
            FakeViewer { log: log.clone(), acknowledgements, identity: local.then(|| DeviceIdentity { id: viewer_id, name: "本机\r名字".into() }) };
        let quality = StreamSettings::new(1920, 30, 8);
        let exchange = async {
            let mut hello = serde_json::json!({"version":1,"name":"主机\n名字","width":1280,"height":720,"settings":quality,"canControl":false});
            if let Some(id) = id {
                hello["deviceID"] = serde_json::json!(id);
            }
            if let Some(exchange_id) = exchange_id {
                hello["deviceIdentityExchange"] = serde_json::json!(exchange_id);
            }
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            until("the remote display name and optional ID are delivered", || {
                log.lock()
                    .unwrap()
                    .events
                    .iter()
                    .any(|notice| matches!(notice,ViewerEvent::Connected{device_id,name,..} if *device_id==id && name=="主机 名字"))
            })
            .await;
            commands.send(ViewerCommand::ReleaseInput).unwrap();
            if exchange_id == Some(true) && local {
                let identity = next_message(&mut replies).await;
                assert_eq!(identity.kind, MessageKind::DeviceIdentity);
                assert_eq!(identity.read_json::<DeviceIdentity>().unwrap(), DeviceIdentity { id: viewer_id, name: "本机 名字".into() });
            }
            assert_eq!(next_message(&mut replies).await.kind, MessageKind::ReleaseInput);
            // Only viewers send message 21; even a correctly encoded identity from this host is invalid.
            host.send(&Message::json(MessageKind::DeviceIdentity, &DeviceIdentity { id: host_id, name: "主机".into() }).unwrap()).unwrap();
        };
        let (end, ()) = tokio::time::timeout(Duration::from_secs(3), async {
            tokio::join!(viewer::run(viewer, incoming, &mut platform, quality, queue, decoded), exchange)
        })
        .await
        .unwrap();
        assert!(!end.retryable && !end.host_ended && !end.local_stop);
    }
}

#[tokio::test]
async fn a_prepare_before_the_first_settings_keeps_its_transaction_until_capture_starts() {
    let (host_stream, viewer_stream) = tokio::io::duplex(64 * 1024);
    let (host, incoming) = peer::spawn(host_stream, PeerConfig::default());
    let (viewer, mut messages) = peer::spawn(viewer_stream, PeerConfig::default());
    let log = Arc::new(Mutex::new(HostLog::default()));
    let mut platform = FakeHost { log: log.clone(), sink: Arc::new(Mutex::new(None)) };
    let (commands, command_queue) = mpsc::unbounded_channel();
    let ask = async {
        assert_eq!(next_message(&mut messages).await.kind, MessageKind::Hello);
        viewer.send(&ViewerMedia::request().message().unwrap()).unwrap();
        let offer = MediaControl::read(&next_message(&mut messages).await).unwrap();
        let events = ViewerMedia::default().control(&offer, tokio::time::Instant::now()).unwrap();
        let [ViewerMediaEvent::Send(prepare)] = &events[..] else { panic!("missing prepare") };
        viewer.send(prepare).unwrap();

        // This viewer leaves initial settings to the host. Readiness must wait for its capture pipeline.
        let ready = MediaControl::read(&next_message(&mut messages).await).unwrap();
        assert_eq!(ready.operation, MediaOperation::Ready);
        assert_eq!(ready.transaction_id, MediaControl::read(prepare).unwrap().transaction_id);
        assert_eq!(log.lock().unwrap().configured, [host_options().preferred]);
        commands.send(HostCommand::End).unwrap();
    };
    tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(host::run(host, incoming, &mut platform, host_options(), command_queue, |_| {}), ask) })
        .await
        .expect("capture must finish the pending prepare");
}

#[tokio::test]
async fn an_old_host_gets_legacy_acknowledgements_and_cannot_send_unnegotiated_media() {
    for capability in [None, Some(false)] {
        let (host_stream, viewer_stream) = tokio::io::duplex(64 * 1024);
        let (host, mut messages) = peer::spawn(host_stream, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(viewer_stream, PeerConfig::default());
        let log = Arc::new(Mutex::new(ViewerLog::default()));
        let (acknowledgements, decoded) = mpsc::unbounded_channel();
        let (commands, command_queue) = mpsc::unbounded_channel();
        let mut platform = FakeViewer { log: log.clone(), acknowledgements, identity: None };
        let settings = StreamSettings::new(1920, 30, 8);
        let packet = VideoPacket::h264(19, key_frame());
        let old_host = async {
            let mut hello = serde_json::json!({"version":1, "name":"Old host", "width":1920, "height":1080, "settings":settings, "canControl":false});
            hello["displays"] = serde_json::json!([RemoteDisplayInfo::new(1, "主屏", 1920, 1080, true), RemoteDisplayInfo::new(2, "外接屏", 1280, 720, false)]);
            if let Some(value) = capability {
                hello["mediaTransportV1"] = serde_json::json!(value);
                hello["displaySwitchingV1"] = serde_json::json!(value);
            }
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            host.send(&Message::new(MessageKind::Video, packet.encode().unwrap())).unwrap();
            let reply = next_message(&mut messages).await;
            assert_eq!(reply, Message::new(MessageKind::Acknowledgement, packet.sequence.to_be_bytes().to_vec()));
            commands.send(ViewerCommand::SelectDisplay(2)).unwrap();
            until("a local selection learns that display switching is unavailable", || {
                log.lock().unwrap().events.iter().any(|event| matches!(event, ViewerEvent::Displays { selected: None, pending: None, error: Some(_), .. }))
            })
            .await;
            commands.send(ViewerCommand::ReleaseInput).unwrap();
            assert_eq!(next_message(&mut messages).await.kind, MessageKind::ReleaseInput);
            let stream = MediaStreamId { session_id: uuid::Uuid::new_v4(), transport_epoch: 1, codec_epoch: 1 };
            host.send(&MediaFrame::new(stream, 1, packet.clone()).unwrap().message().unwrap()).unwrap();
        };
        let (end, ()) = tokio::time::timeout(Duration::from_secs(3), async {
            tokio::join!(viewer::run(viewer, incoming, &mut platform, settings, command_queue, decoded), old_host)
        })
        .await
        .expect("unnegotiated media should close the session");
        assert!(!end.retryable && !end.host_ended);
        let log = log.lock().unwrap();
        assert_eq!(log.packets, [packet]);
        assert!(log.commits.is_empty());
    }
}

#[tokio::test(start_paused = true)]
async fn an_unanswered_sound_request_releases_capture_and_a_late_status_cannot_start_playback() {
    let (left, right) = tokio::io::duplex(8192);
    let (host, mut messages) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (commands, queue) = mpsc::unbounded_channel();
    let (acknowledgements, decoded) = mpsc::unbounded_channel();
    let log = Arc::new(Mutex::new(ViewerLog { supports_sound: true, ..Default::default() }));
    let mut platform = FakeViewer { log: log.clone(), acknowledgements, identity: None };
    let settings = StreamSettings::new(1920, 30, 8);
    let exchange = async {
        let hello = serde_json::json!({"version":1,"name":"test","width":640,"height":360,"settings":settings,"canControl":false,"remoteAudioV1":true});
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        until("the viewer can ask for sound", || log.lock().unwrap().events.iter().any(|e| matches!(e, ViewerEvent::Connected { remote_audio: true, .. })))
            .await;
        commands.send(ViewerCommand::RemoteAudio(true)).unwrap();
        commands.send(ViewerCommand::RemoteAudio(true)).unwrap();
        commands.send(ViewerCommand::ReleaseInput).unwrap();
        let AudioControl::Request { request_id, enabled: true, .. } = AudioControl::read(&next_message(&mut messages).await).unwrap() else {
            panic!("missing enable request")
        };
        assert_eq!(next_message(&mut messages).await.kind, MessageKind::ReleaseInput);
        tokio::time::advance(Duration::from_secs(16)).await;
        let release = AudioControl::read(&next_message(&mut messages).await).unwrap();
        assert!(matches!(release, AudioControl::Request { enabled: false, .. }));
        assert!(
            log.lock()
                .unwrap()
                .events
                .iter()
                .any(|e| matches!(e, ViewerEvent::Audio { enabled:false, pending:false, error:Some(error) } if error.contains("超时")))
        );
        let status = |id, epoch| {
            AudioControl::Status {
                request_id: Some(id),
                state: AudioState::Enabled { epoch, magic_cookie: None, redundant_opus: true, layout: Default::default() },
            }
            .message()
            .unwrap()
        };
        host.send(&status(request_id, 1.try_into().unwrap())).unwrap();
        host.send(&Message::new(MessageKind::Video, VideoPacket::h264(9, key_frame()).encode().unwrap())).unwrap();
        assert_eq!(next_message(&mut messages).await.kind, MessageKind::Acknowledgement);
        assert!(log.lock().unwrap().audio_output.is_none());
        commands.send(ViewerCommand::RemoteAudio(true)).unwrap();
        let AudioControl::Request { request_id: retry_id, enabled: true, .. } = AudioControl::read(&next_message(&mut messages).await).unwrap() else {
            panic!("missing retry")
        };
        assert_ne!(retry_id, request_id);
        host.send(&status(retry_id, 2.try_into().unwrap())).unwrap();
        until("the new epoch opens the local audio worker", || log.lock().unwrap().audio_output.is_some()).await;
        let playing = ViewerEvent::Audio { enabled: true, pending: false, error: None };
        let worker = log.lock().unwrap().audio_output.take().unwrap();
        assert!(!log.lock().unwrap().events.contains(&playing));
        worker.events.send(PlaybackEvent::Ready).await.unwrap();
        until("sound is active after the worker confirms it", || log.lock().unwrap().events.contains(&playing)).await;
        commands.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) =
        tokio::time::timeout(Duration::from_secs(20), async { tokio::join!(viewer::run(viewer, incoming, &mut platform, settings, queue, decoded), exchange) })
            .await
            .unwrap();
    assert!(end.local_stop);
}

#[tokio::test]
async fn audio_encoded_before_a_pause_cannot_escape_after_the_same_epoch_resumes() {
    use quietdesk_core::messages::{SessionPauseRequest, SessionPauseResult};
    let (left, right) = tokio::io::duplex(8192);
    let (host, incoming) = peer::spawn(left, PeerConfig::default());
    let (viewer, mut messages) = peer::spawn(right, PeerConfig::default());
    let log = Arc::new(Mutex::new(HostLog { supports_sound: true, ..Default::default() }));
    let mut platform = FakeHost { log: log.clone(), sink: Arc::default() };
    let (commands, queue) = mpsc::unbounded_channel();
    let exchange = async {
        let hello: Hello = next_message(&mut messages).await.read_json().unwrap();
        assert_eq!(hello.remote_audio_v1, Some(true));
        let request_id = uuid::Uuid::new_v4();
        viewer.send(&AudioControl::Request { request_id, enabled: true, redundant_opus: false, layout: Default::default() }.message().unwrap()).unwrap();
        until("the host creates its capture worker", || log.lock().unwrap().audio_input.is_some()).await;
        let (epoch, worker) = log.lock().unwrap().audio_input.take().unwrap();
        let original = worker.paused.borrow().revision;
        worker.events.send(CaptureEvent::Ready).await.unwrap();
        let status = AudioControl::read(&next_message(&mut messages).await).unwrap();
        assert!(matches!(status,AudioControl::Status{request_id:Some(id),state:AudioState::Enabled{epoch:current,..}} if id==request_id && current==epoch));
        let mut encoder = AudioEncoder::new(epoch, false).unwrap();
        let pcm = [0.0; INTERLEAVED_SAMPLES];
        let old_packet = encoder.encode(&pcm).unwrap();
        for paused in [true, false] {
            let request = SessionPauseRequest { id: uuid::Uuid::new_v4(), paused, keep_input: None };
            viewer.send(&Message::json(MessageKind::SessionPauseRequest, &request).unwrap()).unwrap();
            let result: SessionPauseResult = next_message(&mut messages).await.read_json().unwrap();
            assert_eq!((result.id, result.paused, result.error), (request.id, paused, None));
        }
        let resumed = *worker.paused.borrow();
        assert!(!resumed.paused && resumed.revision > original);
        worker.events.send(CaptureEvent::Packet(old_packet, original)).await.unwrap();
        encoder.reset_after_pause().unwrap();
        let current = encoder.encode(&pcm).unwrap();
        let expected_sequence = current.sequence();
        worker.events.send(CaptureEvent::Packet(current, resumed.revision)).await.unwrap();
        let frame = next_message(&mut messages).await;
        assert_eq!(frame.kind, MessageKind::AudioFrame);
        assert_eq!(AudioPacket::read(&frame.payload).unwrap().sequence(), expected_sequence);
        commands.send(HostCommand::End).unwrap();
    };
    tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(host::run(host, incoming, &mut platform, host_options(), queue, |_| {}), exchange) })
        .await
        .unwrap();
}

#[tokio::test]
async fn audio_preference_restored_before_the_capability_reply_upgrades_the_subscription() {
    let (left, right) = tokio::io::duplex(8192);
    let (host, mut messages) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (commands, queue) = mpsc::unbounded_channel();
    let (acknowledgements, decoded) = mpsc::unbounded_channel();
    let log = Arc::new(Mutex::new(ViewerLog { supports_sound: true, surround_supported: true, output_layout: AudioLayout::Surround71, ..Default::default() }));
    let mut platform = FakeViewer { log: log.clone(), acknowledgements, identity: None };
    let settings = StreamSettings::new(1920, 30, 8);
    let exchange = async {
        let hello = serde_json::json!({"version":1,"name":"fixture","width":640,"height":360,"settings":settings,
            "canControl":false,"remoteAudioV1":true,"capabilityNegotiationV1":true});
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        assert_eq!(next_message(&mut messages).await.kind, MessageKind::CapabilityOffer);
        commands.send(ViewerCommand::RemoteAudio(true)).unwrap();
        let AudioControl::Request { request_id: old_request, layout: AudioLayout::Stereo, .. } =
            AudioControl::read(&next_message(&mut messages).await).unwrap()
        else {
            panic!("expected an initial legacy subscription")
        };

        host.send(&Message::new(MessageKind::CapabilityOffer, (Cap::SurroundSystemAudio as u16).to_be_bytes().to_vec())).unwrap();
        let AudioControl::Request { request_id, layout: AudioLayout::Surround71, .. } = AudioControl::read(&next_message(&mut messages).await).unwrap() else {
            panic!("expected a replacement surround subscription")
        };
        assert_ne!(request_id, old_request);
        for (id, epoch, layout) in [(old_request, 1, AudioLayout::Stereo), (request_id, 2, AudioLayout::Surround71)] {
            let state = AudioState::Enabled { epoch: std::num::NonZeroU32::new(epoch).unwrap(), magic_cookie: None, redundant_opus: true, layout };
            host.send(&AudioControl::Status { request_id: Some(id), state }.message().unwrap()).unwrap();
        }
        until("only the new audio request opens output", || log.lock().unwrap().audio_output.is_some()).await;
        assert_eq!(log.lock().unwrap().rendered_layout, AudioLayout::Surround71);
        commands.send(ViewerCommand::Disconnect).unwrap();
    };
    tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(viewer::run(viewer, incoming, &mut platform, settings, queue, decoded), exchange) })
        .await
        .unwrap();
}

#[tokio::test]
async fn system_surround_restarts_stereo_on_device_loss_and_old_peers_stay_stereo() {
    for (negotiated, preferred, capture_changes) in
        [(true, AudioLayout::Surround71, false), (true, AudioLayout::Surround51, true), (false, AudioLayout::Surround71, false)]
    {
        let (left, right) = tokio::io::duplex(32_768);
        let (host, host_in) = peer::spawn(left, PeerConfig::default());
        let (viewer, viewer_in) = peer::spawn(right, PeerConfig::default());
        let capture = Arc::new(Mutex::new(HostLog { supports_sound: true, surround_supported: negotiated, ..Default::default() }));
        let output = Arc::new(Mutex::new(ViewerLog { supports_sound: true, surround_supported: true, output_layout: preferred, ..Default::default() }));
        let mut host_platform = FakeHost { log: capture.clone(), sink: Arc::default() };
        let (acknowledgements, decoded) = mpsc::unbounded_channel();
        let mut viewer_platform = FakeViewer { log: output.clone(), acknowledgements, identity: None };
        let (host_commands, host_queue) = mpsc::unbounded_channel();
        let (viewer_commands, viewer_queue) = mpsc::unbounded_channel();
        let settings = StreamSettings::new(1920, 30, 8);
        let exercise = async {
            until("connection and capability exchange", || {
                let log = output.lock().unwrap();
                log.events.iter().any(|e| matches!(e, ViewerEvent::Connected { remote_audio: true, .. })) && (!negotiated || log.surround_agreed)
            })
            .await;
            viewer_commands.send(ViewerCommand::RemoteAudio(true)).unwrap();
            let mut last_epoch = None;
            let layouts: &[_] = if negotiated { &[preferred, AudioLayout::Stereo] } else { &[AudioLayout::Stereo] };
            for &layout in layouts {
                until("audio worker", || capture.lock().unwrap().audio_input.is_some()).await;
                let (epoch, worker) = {
                    let mut log = capture.lock().unwrap();
                    assert_eq!(log.audio_offer, layout);
                    log.audio_input.take().unwrap()
                };
                assert!(last_epoch.is_none_or(|previous| previous < epoch));
                last_epoch = Some(epoch);
                let ready = if layout == AudioLayout::Stereo { CaptureEvent::Ready } else { CaptureEvent::SurroundReady(layout) };
                worker.events.send(ready).await.unwrap();
                until("output is opened with selected layout", || output.lock().unwrap().audio_output.is_some()).await;
                let mut renderer = {
                    let mut log = output.lock().unwrap();
                    assert_eq!(log.rendered_layout, layout);
                    log.audio_output.take().unwrap()
                };
                renderer.events.send(PlaybackEvent::Ready).await.unwrap();
                let mut encoder = AudioEncoder::with_layout(epoch, true, layout).unwrap();
                let packet = encoder.encode(&vec![0.0; layout.channels() * 960]).unwrap();
                worker.events.send(CaptureEvent::Packet(packet.clone(), 0)).await.unwrap();
                assert_eq!(renderer.packets.recv().await, Some(packet));
                if layout != AudioLayout::Stereo && capture_changes {
                    worker.events.send(CaptureEvent::SurroundLayoutLost).await.unwrap();
                } else if layout != AudioLayout::Stereo {
                    renderer.events.send(PlaybackEvent::Failed(DeskError::platform("synthetic output layout loss"))).await.unwrap();
                } else {
                    viewer_commands.send(ViewerCommand::RemoteAudio(false)).unwrap();
                }
                worker.events.closed().await;
                assert!(renderer.packets.recv().await.is_none());
            }
            viewer_commands.send(ViewerCommand::Disconnect).unwrap();
            let _ = host_commands.send(HostCommand::End);
        };
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::join!(
                host::run(host, host_in, &mut host_platform, host_options(), host_queue, |_| {}),
                viewer::run(viewer, viewer_in, &mut viewer_platform, settings, viewer_queue, decoded),
                exercise,
            );
        })
        .await
        .unwrap();
    }
}

mod account_exchange {
    mod relay_ticket;

    use quietdesk_core::account::{AccountBridge, AccountBridgeError, AccountCredential, DecisionAction, DeviceId, ExchangeMode, ExchangeResult, SessionId};
    use quietdesk_core::account_exchange::{self, ExchangeError, HostExchangeResult, ViewerExchangeError};
    use quietdesk_core::pairing::PairingKey;
    use quietdesk_core::tls::CredentialScope;
    use serde_json::{Value, json};
    use std::collections::VecDeque;
    use std::future::pending;
    use std::sync::Mutex;
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream, duplex};
    use tokio::time::Instant;
    use uuid::Uuid;

    const V1: &str = "VjEA";
    const H1: &str = "SDE=";
    const V2: &str = "VjI=";
    const H2: &str = "SDI=";
    const EXP: i64 = 1_999_000_000;
    type Reply = Result<Value, AccountBridgeError>;
    type Call = (&'static str, Value, Reply);

    struct KernelScript(Mutex<VecDeque<Call>>);

    impl KernelScript {
        fn new(calls: Vec<Call>) -> Self {
            Self(Mutex::new(calls.into()))
        }

        fn verify(&self) {
            assert!(self.0.lock().unwrap().is_empty(), "remaining kernel calls");
        }
    }

    impl AccountBridge for KernelScript {
        fn request(&self, operation: &str, params: Value) -> Reply {
            let (expected_op, expected_params, reply) = self.0.lock().unwrap().pop_front().expect("unexpected kernel call");
            assert_eq!(operation, expected_op);
            assert_eq!(params, expected_params);
            reply
        }
    }

    fn viewer_start(target: Uuid) -> Call {
        ("qdax.viewer.start", json!({"mode": "account", "uuid": target}), Ok(json!({"session": "viewer", "send": V1})))
    }

    fn viewer_next() -> Call {
        ("qdax.viewer.step", json!({"session": "viewer", "recv": H1}), Ok(json!({"done": false, "send": V2})))
    }

    fn host_start() -> Call {
        ("qdax.host.start", json!({}), Ok(json!({"session": "host"})))
    }

    fn host_next() -> Call {
        ("qdax.host.step", json!({"session": "host", "recv": V1}), Ok(json!({"done": false, "send": H1})))
    }

    fn cancel(session: &'static str) -> Call {
        ("qdax.cancel", json!({"session": session}), Ok(json!({})))
    }

    fn response_to_decide(action: &str) -> Call {
        let decision = json!({
            "mode": "account", "action": action, "scope": "full", "exp": EXP,
            "peer": {"uuid": Uuid::new_v4(), "nid": 123456789, "name": "Fake viewer",
                "platform": "android", "account": "Fake account", "sameAccount": true},
        });
        ("qdax.host.step", json!({"session": "host", "recv": V2}), Ok(json!({"done": false, "decision": decision})))
    }

    async fn read_opening(peer: &mut DuplexStream) {
        let mut prefix = [0; 5];
        peer.read_exact(&mut prefix).await.unwrap();
        assert_eq!(&prefix, b"QDPX\x01");
        assert_eq!(peer.read_u16().await.unwrap(), 3);
        let mut payload = [0; 3];
        peer.read_exact(&mut payload).await.unwrap();
        assert_eq!(&payload, b"V1\0");
    }

    fn approved_exchange(target: Uuid, credential: &AccountCredential) -> (KernelScript, KernelScript) {
        let host = json!({"uuid": target, "nid": 987654321, "name": "Fake host", "platform": "windows"});
        let viewer_bridge = KernelScript::new(vec![
            viewer_start(target),
            viewer_next(),
            (
                "qdax.viewer.step",
                json!({"session": "viewer", "recv": H2}),
                Ok(json!({"done": true, "result": {"ok": true, "cred": credential, "host": host, "reason": ""}})),
            ),
        ]);
        let host_bridge = KernelScript::new(vec![
            host_start(),
            host_next(),
            response_to_decide("approve"),
            ("qdax.host.finish", json!({"session": "host", "allow": true, "cred": credential}), Ok(json!({"done": true, "send": H2}))),
        ]);
        (viewer_bridge, host_bridge)
    }

    #[tokio::test]
    async fn opens_an_account_session_over_the_four_frames_and_returns_its_credential() {
        let target = Uuid::new_v4();
        let credential =
            AccountCredential { id: Uuid::new_v4(), key: PairingKey::generate().unwrap(), scope: CredentialScope::Full, exp: EXP, persistent: false };
        let (viewer_bridge, host_bridge) = approved_exchange(target, &credential);
        let (viewer, mut listener) = duplex(128);
        let accept = async {
            let mut prefix = [0; 5];
            listener.read_exact(&mut prefix).await.unwrap();
            assert_eq!(&prefix, b"QDPX\x01");
            account_exchange::serve(listener, &host_bridge, async |decision| {
                assert_eq!(decision.mode, ExchangeMode::Account);
                assert_eq!(decision.action, DecisionAction::Approve);
                assert_eq!(decision.scope, CredentialScope::Full);
                assert_eq!(decision.exp, EXP);
                assert!(decision.peer.same_account);
                Ok(Some(credential.clone()))
            })
            .await
        };
        let (viewer_result, host_result) = tokio::join!(account_exchange::request_account(viewer, &viewer_bridge, target), accept);
        assert_eq!(host_result.unwrap(), HostExchangeResult::Approved);
        let ExchangeResult::Approved { credential: grant, host } = viewer_result.unwrap() else { panic!("grant was not delivered") };
        assert_eq!(grant, credential);
        assert_eq!(host.uuid, target);
        viewer_bridge.verify();
        host_bridge.verify();
    }

    fn unattended_decision(pin: &str) -> Call {
        let decision = json!({
            "mode": "account", "action": "approve", "scope": "full", "exp": EXP, "unattendedPIN": pin,
            "peer": {"uuid": Uuid::new_v4(), "nid": 123456789, "name": "Fake viewer",
                "platform": "linux", "account": "Fake account", "sameAccount": true},
        });
        ("qdax.host.step", json!({"session": "host", "recv": V2}), Ok(json!({"done": false, "decision": decision})))
    }

    #[tokio::test]
    async fn an_unattended_host_admits_the_viewer_that_offers_its_password() {
        let target = Uuid::new_v4();
        let credential =
            AccountCredential { id: Uuid::new_v4(), key: PairingKey::generate().unwrap(), scope: CredentialScope::Full, exp: EXP, persistent: false };
        let host = json!({"uuid": target, "nid": 987654321, "name": "Fake host", "platform": "linux"});
        let viewer_bridge = KernelScript::new(vec![
            ("qdax.viewer.start", json!({"mode": "account", "uuid": target, "unattendedPIN": "246810"}), Ok(json!({"session": "viewer", "send": V1}))),
            viewer_next(),
            (
                "qdax.viewer.step",
                json!({"session": "viewer", "recv": H2}),
                Ok(json!({"done": true, "result": {"ok": true, "cred": credential, "host": host, "reason": ""}})),
            ),
        ]);
        let host_bridge = KernelScript::new(vec![
            host_start(),
            host_next(),
            unattended_decision("246810"),
            ("qdax.host.finish", json!({"session": "host", "allow": true, "cred": credential}), Ok(json!({"done": true, "send": H2}))),
        ]);
        let (viewer, mut listener) = duplex(128);
        let accept = async {
            let mut prefix = [0; 5];
            listener.read_exact(&mut prefix).await.unwrap();
            account_exchange::serve_unattended(listener, &host_bridge, async |decision| {
                assert_eq!(decision.unattended_pin.as_deref(), Some("246810"));
                account_exchange::UnattendedAnswer::Allow(credential.clone())
            })
            .await
        };
        let (viewer_result, host_result) = tokio::join!(account_exchange::request_account_unattended(viewer, &viewer_bridge, target, "246810"), accept);
        assert_eq!(host_result.unwrap(), HostExchangeResult::Approved);
        let ExchangeResult::Approved { credential: grant, .. } = viewer_result.unwrap() else { panic!("grant was not delivered") };
        assert_eq!(grant, credential);
        viewer_bridge.verify();
        host_bridge.verify();
    }

    #[tokio::test]
    async fn an_unattended_host_tells_the_viewer_why_its_password_was_refused() {
        let target = Uuid::new_v4();
        let viewer_bridge = KernelScript::new(vec![
            ("qdax.viewer.start", json!({"mode": "account", "uuid": target, "unattendedPIN": ""}), Ok(json!({"session": "viewer", "send": V1}))),
            viewer_next(),
            (
                "qdax.viewer.step",
                json!({"session": "viewer", "recv": H2}),
                Ok(json!({"done": true, "result": {"ok": false, "reason": "unattended_pin_required"}})),
            ),
        ]);
        let host_bridge = KernelScript::new(vec![
            host_start(),
            host_next(),
            unattended_decision(""),
            (
                "qdax.host.finish",
                json!({"session": "host", "allow": false, "rejection": "unattended_pin_required"}),
                Ok(json!({"done": true, "send": H2, "rejected": {"reason": "unattended_pin_required"}})),
            ),
        ]);
        let (viewer, mut listener) = duplex(128);
        let accept = async {
            let mut prefix = [0; 5];
            listener.read_exact(&mut prefix).await.unwrap();
            account_exchange::serve_unattended(listener, &host_bridge, async |decision| {
                assert_eq!(decision.unattended_pin.as_deref(), Some(""));
                account_exchange::UnattendedAnswer::Reject("unattended_pin_required")
            })
            .await
        };
        let (viewer_result, host_result) = tokio::join!(account_exchange::request_account_unattended(viewer, &viewer_bridge, target, ""), accept);
        assert_eq!(host_result.unwrap(), HostExchangeResult::Rejected { reason: "unattended_pin_required".into() });
        let ExchangeResult::Rejected(rejection) = viewer_result.unwrap() else { panic!("refusal was not delivered") };
        assert_eq!(rejection.reason, "unattended_pin_required");
        viewer_bridge.verify();
        host_bridge.verify();
    }

    #[tokio::test(start_paused = true)]
    async fn expired_confirmation_returns_an_explicit_denial() {
        let target = Uuid::new_v4();
        let viewer_bridge = KernelScript::new(vec![
            viewer_start(target),
            viewer_next(),
            (
                "qdax.viewer.step",
                json!({"session": "viewer", "recv": H2}),
                Ok(json!({"done": true, "result": {"ok": false, "reason": "denied", "message": "对方拒绝了连接"}})),
            ),
        ]);
        let host_bridge = KernelScript::new(vec![
            host_start(),
            host_next(),
            response_to_decide("confirm"),
            ("qdax.host.finish", json!({"session": "host", "allow": false}), Ok(json!({"done": true, "send": H2}))),
        ]);
        let (viewer, mut listener) = duplex(128);
        let started = Instant::now();
        let accept = async {
            let mut prefix = [0; 5];
            listener.read_exact(&mut prefix).await.unwrap();
            account_exchange::serve(listener, &host_bridge, |decision| {
                assert_eq!(decision.action, DecisionAction::Confirm);
                pending()
            })
            .await
        };
        let (viewer_result, host_result) = tokio::join!(account_exchange::request_account(viewer, &viewer_bridge, target), accept);
        assert_eq!(started.elapsed(), Duration::from_secs(60));
        assert_eq!(host_result.unwrap(), HostExchangeResult::Denied);
        let ExchangeResult::Rejected(rejection) = viewer_result.unwrap() else { panic!("denial was not delivered") };
        assert_eq!(rejection.reason, "denied");
        assert_eq!(rejection.retry_after, 0);
        viewer_bridge.verify();
        host_bridge.verify();
    }

    #[tokio::test]
    async fn a_kernel_rejection_is_sent_without_invoking_the_host_decision() {
        let target = Uuid::new_v4();
        let viewer_bridge = KernelScript::new(vec![
            viewer_start(target),
            viewer_next(),
            (
                "qdax.viewer.step",
                json!({"session": "viewer", "recv": H2}),
                Ok(json!({"done": true, "result": {"ok": false, "reason": "locked", "message": "对方已暂时锁定，稍后再试", "retryAfter": 300}})),
            ),
        ]);
        let host_bridge = KernelScript::new(vec![
            host_start(),
            host_next(),
            ("qdax.host.step", json!({"session": "host", "recv": V2}), Ok(json!({"done": true, "send": H2, "rejected": {"reason": "locked"}}))),
        ]);
        let (viewer, mut listener) = duplex(128);
        let accept = async {
            let mut prefix = [0; 5];
            listener.read_exact(&mut prefix).await.unwrap();
            account_exchange::serve(listener, &host_bridge, async |_| panic!("kernel already rejected the exchange")).await
        };
        let (viewer_result, host_result) = tokio::join!(account_exchange::request_account(viewer, &viewer_bridge, target), accept);
        assert_eq!(host_result.unwrap(), HostExchangeResult::Rejected { reason: "locked".into() });
        let ExchangeResult::Rejected(rejection) = viewer_result.unwrap() else { panic!("rejection was not delivered") };
        assert_eq!(rejection.reason, "locked");
        assert_eq!(rejection.retry_after, 300);
        viewer_bridge.verify();
        host_bridge.verify();
    }

    #[tokio::test]
    async fn id_exchange_passes_local_secret_to_the_kernel_and_flushes_the_rejected_session() {
        let nid = DeviceId::try_from(987654321).unwrap();
        let sid = SessionId::try_from("s_AAAAAAAAAAAAAAAAAAAAAA".to_owned()).unwrap();
        let secret = "合成密码 Abcde";
        let viewer_bridge = KernelScript::new(vec![
            ("qdax.viewer.start", json!({"mode": "code", "nid": nid, "secret": secret, "session": sid}), Ok(json!({"session": "viewer", "send": V1}))),
            viewer_next(),
            (
                "qdax.viewer.step",
                json!({"session": "viewer", "recv": H2}),
                Ok(json!({"done": true, "result": {"ok": false, "reason": "bad_secret", "message": "验证码不正确"}})),
            ),
        ]);
        let host_bridge = KernelScript::new(vec![
            host_start(),
            host_next(),
            (
                "qdax.host.step",
                json!({"session": "host", "recv": V2}),
                Ok(json!({"done": true, "send": H2, "rejected": {"reason": "bad_secret"}, "endSession": sid})),
            ),
            ("session.flushEnd", json!({"session": sid}), Ok(json!({"ok": true}))),
        ]);
        let (viewer, mut listener) = duplex(128);
        let accept = async {
            let mut prefix = [0; 5];
            listener.read_exact(&mut prefix).await.unwrap();
            assert_eq!(prefix, account_exchange::PREFIX);
            account_exchange::serve(listener, &host_bridge, async |_| panic!("kernel already rejected the exchange")).await
        };
        let (viewer_result, host_result) = tokio::join!(account_exchange::request_code(viewer, &viewer_bridge, nid, secret, &sid), accept);
        assert_eq!(host_result.unwrap(), HostExchangeResult::Rejected { reason: "bad_secret".into() });
        let ExchangeResult::Rejected(rejection) = viewer_result.unwrap() else { panic!("rejection was not delivered") };
        assert_eq!(rejection.reason, "bad_secret");
        viewer_bridge.verify();
        host_bridge.verify();
    }

    #[tokio::test]
    async fn kernel_finish_rejection_overrides_a_provisional_native_grant() {
        let nid = DeviceId::try_from(987654321).unwrap();
        let sid = SessionId::try_from("s_AAAAAAAAAAAAAAAAAAAAAA".to_owned()).unwrap();
        let credential =
            AccountCredential { id: Uuid::new_v4(), key: PairingKey::generate().unwrap(), scope: CredentialScope::Desktop, exp: EXP, persistent: false };
        let viewer_bridge = KernelScript::new(vec![
            ("qdax.viewer.start", json!({"mode": "code", "nid": nid, "secret": "synthetic", "session": sid}), Ok(json!({"session": "viewer", "send": V1}))),
            viewer_next(),
            ("qdax.viewer.step", json!({"session": "viewer", "recv": H2}), Ok(json!({"done": true, "result": {"ok": false, "reason": "not_allowed"}}))),
        ]);
        let host_bridge = KernelScript::new(vec![
            host_start(),
            host_next(),
            (
                "qdax.host.step",
                json!({"session": "host", "recv": V2}),
                Ok(json!({"done": false, "decision": {
                    "mode": "code", "action": "confirm", "scope": "desktop", "exp": EXP, "session": sid,
                    "peer": {"uuid": Uuid::new_v4(), "nid": 123456789, "name": "Synthetic viewer", "platform": "android",
                        "account": "Synthetic account", "accountID": Uuid::new_v4(), "sameAccount": false}
                }})),
            ),
            (
                "qdax.host.finish",
                json!({"session": "host", "allow": true, "cred": credential}),
                Ok(json!({"done": true, "send": H2, "rejected": {"reason": "not_allowed"}, "endSession": sid})),
            ),
            ("session.flushEnd", json!({"session": sid}), Ok(json!({"ok": true}))),
        ]);
        let (viewer, mut listener) = duplex(128);
        let accept = async {
            let mut prefix = [0; 5];
            listener.read_exact(&mut prefix).await.unwrap();
            assert_eq!(prefix, account_exchange::PREFIX);
            account_exchange::serve(listener, &host_bridge, async |_| Ok(Some(credential))).await
        };
        let (viewer_result, host_result) = tokio::join!(account_exchange::request_code(viewer, &viewer_bridge, nid, "synthetic", &sid), accept);
        assert_eq!(host_result.unwrap(), HostExchangeResult::Rejected { reason: "not_allowed".into() });
        let ExchangeResult::Rejected(rejection) = viewer_result.unwrap() else { panic!("kernel refusal was lost") };
        assert_eq!(rejection.reason, "not_allowed");
        viewer_bridge.verify();
        host_bridge.verify();
    }

    #[tokio::test]
    async fn invalid_host_hello_closes_the_route_before_the_viewer_sends_a_second_frame() {
        let target = Uuid::new_v4();
        let bridge = KernelScript::new(vec![
            viewer_start(target),
            (
                "qdax.viewer.step",
                json!({"session": "viewer", "recv": H1}),
                Err(AccountBridgeError { code: "handshake".into(), message: "对端证书校验失败".into() }),
            ),
            cancel("viewer"),
        ]);
        let (viewer, mut peer) = duplex(128);
        let invalid_host = async {
            read_opening(&mut peer).await;
            peer.write_all(b"\0\x02H1").await.unwrap();
            assert_eq!(peer.read_u8().await.unwrap_err().kind(), std::io::ErrorKind::UnexpectedEof);
        };
        let (result, ()) = tokio::join!(account_exchange::request_account(viewer, &bridge, target), invalid_host);
        let error = result.unwrap_err();
        assert!(matches!(error, ViewerExchangeError::InvalidHostReply(ExchangeError::Bridge(_))));
        assert!(error.retry_next_route());
        bridge.verify();
    }

    #[tokio::test(start_paused = true)]
    async fn viewer_distinguishes_the_h1_and_h2_deadlines() {
        let target = Uuid::new_v4();
        for host_answers in [false, true] {
            let mut calls = vec![viewer_start(target)];
            if host_answers {
                calls.push(viewer_next());
            }
            calls.push(cancel("viewer"));
            let bridge = KernelScript::new(calls);
            let (viewer, mut peer) = duplex(128);
            let silent_host = async {
                read_opening(&mut peer).await;
                if host_answers {
                    peer.write_all(b"\0\x02H1").await.unwrap();
                    let mut data = [0; 4];
                    peer.read_exact(&mut data).await.unwrap();
                    assert_eq!(&data, b"\0\x02V2");
                }
                assert_eq!(peer.read_u8().await.unwrap_err().kind(), std::io::ErrorKind::UnexpectedEof);
            };
            let started = Instant::now();
            let (result, ()) = tokio::join!(account_exchange::request_account(viewer, &bridge, target), silent_host);
            let error = result.unwrap_err();
            if host_answers {
                assert!(matches!(error, ViewerExchangeError::AfterHostReply(ExchangeError::Timeout)));
                assert!(!error.retry_next_route());
                assert_eq!(started.elapsed(), Duration::from_secs(75));
            } else {
                assert!(matches!(error, ViewerExchangeError::BeforeHostReply { prefix_sent: true, source: ExchangeError::Timeout }));
                assert!(error.retry_next_route());
                assert_eq!(started.elapsed(), Duration::from_secs(10));
            }
            bridge.verify();
        }
    }

    #[tokio::test(start_paused = true)]
    async fn host_times_out_waiting_for_either_viewer_frame() {
        for viewer_starts in [false, true] {
            let mut calls = vec![host_start()];
            if viewer_starts {
                calls.push(host_next());
            }
            calls.push(cancel("host"));
            let bridge = KernelScript::new(calls);
            let (host, mut peer) = duplex(128);
            let silent_viewer = async {
                if viewer_starts {
                    peer.write_all(b"\0\x03V1\0").await.unwrap();
                    let mut data = [0; 4];
                    peer.read_exact(&mut data).await.unwrap();
                    assert_eq!(&data, b"\0\x02H1");
                }
                assert_eq!(peer.read_u8().await.unwrap_err().kind(), std::io::ErrorKind::UnexpectedEof);
            };
            let started = Instant::now();
            let (result, ()) = tokio::join!(account_exchange::serve(host, &bridge, async |_| panic!("the viewer never sent V2")), silent_viewer);
            assert!(matches!(result, Err(ExchangeError::Timeout)));
            assert_eq!(started.elapsed(), Duration::from_secs(10));
            bridge.verify();
        }
    }
}

#[tokio::test]
async fn temporary_assistance_starts_in_view_only_and_cancellation_releases_input() {
    use quietdesk_core::capabilities::{SessionCapabilities, SessionCapability};
    use quietdesk_core::session_permissions::{SessionPermission, SessionPermissionMirror};
    use quietdesk_core::temporary_assistance::AssistScope;
    use std::time::Instant;
    use uuid::Uuid;

    let host_log = Arc::new(Mutex::new(HostLog::default()));
    let sink = Arc::new(Mutex::new(None));
    let producer = tokio::spawn(produce_frames(sink.clone(), host_log.clone()));
    let mut platform = FakeHost { log: host_log.clone(), sink };
    let (client, server) = tokio::io::duplex(65536);
    let scope = Arc::new(AssistScope::new(Uuid::new_v4(), "fixture-invite".into(), false, Instant::now() + Duration::from_secs(5)));
    let (host_peer, host_incoming) = peer::spawn_assistance(server, PeerConfig::default(), scope.clone());
    let (viewer, mut incoming) = peer::spawn(client, PeerConfig::default());
    let (control, commands) = mpsc::unbounded_channel();
    let options = HostOptions { allow_control: false, clipboard: false, ..host_options() };

    let host = host::run_temporary_assistance(host_peer, host_incoming, &mut platform, options, commands, |_| {}, &scope);
    let viewer_scenario = async {
        let hello: Hello = next_assist_message(&mut incoming, MessageKind::Hello).await.read_json().unwrap();
        let mut capabilities = SessionCapabilities::viewer(hello.capability_negotiation_v1 == Some(true), &[SessionCapability::SessionPermissions]);
        assert!(!hello.can_control);
        let too_early = tokio::time::timeout(Duration::from_millis(300), async {
            while let Some(event) = incoming.recv().await {
                if matches!(event, PeerEvent::Message(message) if message.kind == MessageKind::Video) {
                    return true;
                }
            }
            false
        })
        .await;
        assert!(too_early.is_err());

        assert!(host_log.lock().unwrap().configured.is_empty());
        viewer.send(&capabilities.initial_offer().unwrap()).unwrap();
        capabilities.receive(&next_assist_message(&mut incoming, MessageKind::CapabilityOffer).await.payload).unwrap();
        let mut mirror = SessionPermissionMirror::default();
        mirror.receive(&next_assist_message(&mut incoming, MessageKind::SessionPermissions).await, &capabilities).unwrap();
        assert_eq!(mirror.snapshot().unwrap().permissions(), SessionPermission::VIEW);

        let video = next_assist_message(&mut incoming, MessageKind::Video).await;
        assert!(VideoPacket::decode(&video.payload).unwrap().is_key_frame());
        let mut key = RemoteInput::new(InputKind::KeyDown);
        key.key_code = 0;
        let input = Message::json(MessageKind::Input, &key).unwrap();
        viewer.send(&input).unwrap();
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(host_log.lock().unwrap().injected.is_empty());
        control.send(HostCommand::AllowControl(true)).unwrap();
        mirror.receive(&next_assist_message(&mut incoming, MessageKind::SessionPermissions).await, &capabilities).unwrap();
        assert_eq!(mirror.snapshot().unwrap().permissions(), SessionPermission::VIEW | SessionPermission::INPUT);
        viewer.send(&input).unwrap();
        until("the approved key reaches the host", || !host_log.lock().unwrap().injected.is_empty()).await;
        control.send(HostCommand::AllowControl(false)).unwrap();
        mirror.receive(&next_assist_message(&mut incoming, MessageKind::SessionPermissions).await, &capabilities).unwrap();
        assert_eq!(mirror.snapshot().unwrap().permissions(), SessionPermission::VIEW);
        let key_events = || host_log.lock().unwrap().injected.iter().filter(|op| matches!(op, InjectOp::Key { .. })).count();
        until("withdrawing input releases the held key", || key_events() == 2).await;
        viewer.send(&input).unwrap();
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(key_events(), 2);
        control.send(HostCommand::AllowControl(true)).unwrap();
        mirror.receive(&next_assist_message(&mut incoming, MessageKind::SessionPermissions).await, &capabilities).unwrap();
        viewer.send(&input).unwrap();
        until("new local approval enables input again", || key_events() == 3).await;
    };
    {
        tokio::pin!(host, viewer_scenario);
        tokio::select! {
            _ = &mut host => panic!("assistance unexpectedly stopped"),
            () = &mut viewer_scenario => {}
        }
    }
    assert!(host_log.lock().unwrap().stopped);
    assert!(scope.gate.snapshot().permissions().is_empty());
    let log = host_log.lock().unwrap();
    let keystrokes: Vec<_> = log
        .injected
        .iter()
        .filter_map(|op| match op {
            InjectOp::Key { key, down } => Some((*key, *down)),
            _ => None,
        })
        .collect();
    let key = quietdesk_core::keymap::pc_key(0).unwrap();
    assert_eq!(keystrokes, [(key, true), (key, false), (key, true), (key, false)], "withdrawing permission and ending each release a held key");
    producer.abort();
}

async fn next_assist_message(incoming: &mut mpsc::Receiver<PeerEvent>, kind: MessageKind) -> Message {
    tokio::time::timeout(Duration::from_secs(4), async {
        while let Some(event) = incoming.recv().await {
            if let PeerEvent::Message(message) = event
                && message.kind == kind
            {
                return message;
            }
        }
        panic!("the host disconnected before sending {kind:?}");
    })
    .await
    .unwrap()
}

#[tokio::test]
async fn organization_tls_lease_blocks_upgrades_and_closes_bound_channels() {
    use quietdesk_core::PairingKey;
    use quietdesk_core::account::{AccountBridge, AccountBridgeError, ExchangeDecision};
    use quietdesk_core::host::HostConnections;
    use quietdesk_core::messages::ControlStatus;
    use quietdesk_core::organization_session::OrganizationGrant;
    use quietdesk_core::pairing_approval::{Incoming, classify};
    use quietdesk_core::tls::{self, Acceptor, AuxiliaryRole, ChannelRole, CredentialScope};
    use serde_json::{Value, json};
    use std::sync::atomic::{AtomicBool, Ordering};
    use tokio::io::AsyncWriteExt;
    use tokio::net::TcpListener;
    use tokio::time::{Instant, timeout};
    use uuid::Uuid;

    struct Bridge {
        revoked: AtomicBool,
        ended: mpsc::UnboundedSender<Uuid>,
    }
    impl AccountBridge for Bridge {
        fn request(&self, operation: &str, params: Value) -> std::result::Result<Value, AccountBridgeError> {
            match operation {
                "qdax.host.organizationActive" => Ok(json!({"ok": !self.revoked.load(Ordering::Acquire)})),
                "qdax.host.organizationEnded" => {
                    self.ended.send(serde_json::from_value(params["id"].clone()).unwrap()).unwrap();
                    Ok(json!({}))
                }
                _ => panic!("unexpected kernel operation: {operation}"),
            }
        }
    }

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let key = PairingKey::generate().unwrap();
    let id = Uuid::new_v4();
    let grant_id = Uuid::new_v4();
    let decision: ExchangeDecision = serde_json::from_value(json!({
        "mode":"organization", "action":"confirm", "scope":"desktop", "exp":1,
        "organizationGrantId":grant_id, "policy":{"denyControl":true,"requireWatermark":false},
        "peer":{"uuid":Uuid::new_v4(),"nid":123456789,"name":"Synthetic viewer","platform":"android",
            "account":"fixture","sameAccount":false}
    }))
    .unwrap();
    let (ended, mut ends) = mpsc::unbounded_channel();
    let bridge = Arc::new(Bridge { revoked: AtomicBool::new(false), ended });
    let grant = OrganizationGrant::new(&decision, bridge.clone(), Instant::now() + Duration::from_secs(12)).unwrap();
    grant.watch(id);
    let acceptor = Acceptor::new_trusted_scoped(id, &key, CredentialScope::Desktop).unwrap();
    let accept = || async {
        let (mut tcp, _) = listener.accept().await.unwrap();
        assert!(matches!(classify(&mut tcp).await.unwrap(), Incoming::Trusted(received) if received == id));
        acceptor.accept_channel(tcp).await
    };
    let (host, viewer) = tokio::join!(accept(), tls::connect_trusted("127.0.0.1", address.port(), id, &key));
    let (ChannelRole::Control, host) = host.unwrap() else { panic!("control not negotiated") };
    let session = grant.begin().unwrap();
    assert!(grant.begin().is_none(), "an organization PSK can fund only one control session");
    let (host, incoming) = peer::spawn(host, PeerConfig::default());
    let (viewer, mut replies) = peer::spawn(viewer.unwrap(), PeerConfig::default());

    let (file_host, file_client) = tokio::join!(accept(), tls::connect_trusted_files("127.0.0.1", address.port(), id, &key));
    assert!(file_host.is_err() && file_client.is_err());
    let (map_host, map_client) = tokio::join!(accept(), tls::connect_trusted_port_mapping("127.0.0.1", address.port(), id, &key, CredentialScope::Full));
    assert!(map_host.is_err() && map_client.is_err());

    let (commands, queue) = mpsc::unbounded_channel();
    let (auxiliary, accepted) = mpsc::channel(4);
    let (events, mut observed) = mpsc::unbounded_channel();
    let mut platform = FakeHost { log: Arc::default(), sink: Arc::default() };
    let log = platform.log.clone();
    let host_task = async {
        let run = host::run_with_auxiliary(
            host.clone(),
            incoming,
            &mut platform,
            host_options(),
            queue,
            |event| {
                let _ = events.send(event);
            },
            HostConnections { auxiliary: Some(accepted), deny_control: grant.deny_control(), ..Default::default() },
        );
        let revoke = async {
            grant.invalidated().await;
            commands.send(HostCommand::End).unwrap();
        };
        tokio::join!(run, revoke);
        host.finished().await;
        drop(session);
    };
    let viewer_task = async {
        async fn next(replies: &mut mpsc::Receiver<PeerEvent>, kind: MessageKind) -> Message {
            loop {
                let message = next_message(replies).await;
                if message.kind == kind {
                    return message;
                }
            }
        }
        let hello: Hello = next(&mut replies, MessageKind::Hello).await.read_json().unwrap();
        assert!(!hello.can_control);
        viewer.send(&Message::empty(MessageKind::ControlStatus)).unwrap();
        assert!(!next(&mut replies, MessageKind::ControlStatus).await.read_json::<ControlStatus>().unwrap().can_control);
        commands.send(HostCommand::AllowControl(true)).unwrap();
        loop {
            if let HostEvent::ControlPermission(allowed) = observed.recv().await.unwrap() {
                assert!(!allowed);
                break;
            }
        }
        let request = StreamSettingsRequest::new(host_options().preferred);
        viewer.send(&Message::json(MessageKind::StreamSettingsRequest, &request).unwrap()).unwrap();
        next(&mut replies, MessageKind::StreamSettingsResult).await;
        let mut key_input = RemoteInput::new(InputKind::KeyDown);
        key_input.key_code = 8;
        viewer.send(&Message::json(MessageKind::Input, &key_input).unwrap()).unwrap();
        viewer.send(&quietdesk_core::media::ViewerMedia::request().message().unwrap()).unwrap();
        let media = MediaControl::read(&next(&mut replies, MessageKind::MediaControl).await).unwrap();
        assert_eq!(media.operation, MediaOperation::Offer);
        let mut channels = Vec::new();
        for role in [AuxiliaryRole::Video, AuxiliaryRole::Bulk] {
            let (host, viewer) = tokio::join!(accept(), tls::connect_trusted_auxiliary(address, id, &key, role));
            let (negotiated, host) = host.unwrap();
            assert_eq!(negotiated, ChannelRole::Media(role));
            let mut viewer = viewer.unwrap();
            let bind = Message::json(
                MessageKind::MediaControl,
                &json!({
                    "operation":"bind", "sessionID":media.session_id,
                    "token":openssl::base64::encode_block(media.token.as_ref().unwrap()), "role":role.as_str()
                }),
            )
            .unwrap();
            viewer.write_all(&bind.framed().unwrap()).await.unwrap();
            auxiliary.send((role, host)).await.unwrap();
            let (peer, mut incoming) = peer::spawn(viewer, PeerConfig::default());
            let bound = MediaControl::read(&next(&mut incoming, MessageKind::MediaControl).await).unwrap();
            assert_eq!(bound.operation, MediaOperation::Bound);
            channels.push((peer, incoming));
        }
        assert!(log.lock().unwrap().injected.is_empty());
        bridge.revoked.store(true, Ordering::Release);
        let revoked_at = Instant::now();
        viewer.finished().await;
        for (peer, _incoming) in channels {
            peer.finished().await;
        }
        assert!(revoked_at.elapsed() < Duration::from_millis(2600));
        assert_eq!(ends.recv().await, Some(grant_id));
        assert!(!grant.valid());
    };
    timeout(Duration::from_secs(8), async {
        tokio::join!(host_task, viewer_task);
    })
    .await
    .unwrap();

    let deadline = Instant::now() + Duration::from_millis(20);
    let offline = OrganizationGrant::new(&decision, bridge, deadline).unwrap();
    offline.invalidated().await;
    assert!(!offline.valid() && offline.begin().is_none());
}

#[tokio::test]
async fn rwp46_gamepad_snapshots_follow_focus_permission_and_device_lifetimes_over_tls() {
    let log = Arc::new(Mutex::new(Vec::new()));
    let changes = log.clone();
    let quality = StreamSettings::new(1280, 30, 8);
    run_session_fixture(quality, None, (false, false), false, Some(log.clone()), |fixture| async move {
        let access = || {
            fixture
                .viewer_log
                .lock()
                .unwrap()
                .events
                .iter()
                .rev()
                .find_map(|event| match event {
                    ViewerEvent::GamepadAccess(revision) => Some(*revision),
                    _ => None,
                })
                .flatten()
        };
        until("negotiated gamepad input and committed picture", || access().is_some() && fixture.packet_count() != 0).await;
        let revision = std::cell::Cell::new(access().unwrap());
        let mut local = ViewerDevices::default();
        let mut motors = Vec::new();
        let send = |updates: Vec<Update>| {
            for update in updates {
                fixture.viewer_commands.send(ViewerCommand::Gamepad(WireUpdate { update, revision: revision.get() })).unwrap();
            }
        };
        let send_one = |device, sequence, state| {
            send(vec![Update { device, sequence, state }]);
        };
        let neutral = GamepadState::default();
        let first = Device { slot: 0, generation: 1 };
        let second = Device { slot: 1, generation: 2 };
        let now = tokio::time::Instant::now();
        let feedback = Feedback { device: second, motors: Some([0, 180, 0, 0]) };
        send(local.poll([(10, neutral), (20, neutral)], now, |_, _| unreachable!()));
        until("only player two receives feedback", || fixture.has_event(&ViewerEvent::GamepadFeedback(feedback))).await;
        local.feedback(feedback, now, |pad, values| {
            motors.push((*pad, values));
            true
        });
        assert_eq!(motors, [(20, [0, 180, 0, 0])]);

        let left = GamepadState::mapped(4, [0.6, -0.8, 0.04, 0.05], [0.05, 1.0]);
        let right = GamepadState::mapped(8, [0.0, 0.0, -1.0, 0.0], [0.0, 0.0]);
        assert_eq!(left.sticks, [19660, -26214, 0, 0]);
        assert_eq!(left.triggers, [0, 255]);
        assert_eq!(right.sticks, [0, 0, -32767, 0]);
        send(local.poll([(20, right), (10, left)], now, |_, _| unreachable!()));
        until("player one and two get different axes and buttons", || {
            let observed = changes.lock().unwrap();
            observed.contains(&(0, Some(left))) && observed.contains(&(1, Some(right)))
        })
        .await;
        send_one(first, 2, Some(neutral)); // Replay with a different value.
        send_one(first, 3, Some(left)); // Heartbeat: renew without repeating the press.
        send(local.poll([(10, left)], now, |pad, values| {
            motors.push((*pad, values));
            true
        }));
        until("hot unplug ends only player two", || changes.lock().unwrap().last() == Some(&(1, None))).await;
        assert_eq!(&changes.lock().unwrap()[..], &[(0, Some(neutral)), (1, Some(neutral)), (0, Some(left)), (1, Some(right)), (1, None)]);
        assert_eq!(motors.last(), Some(&(20, [0; 4])));
        send(local.poll([(10, left), (30, neutral)], now, |_, _| unreachable!()));
        let replacement = Device { slot: 1, generation: 3 };
        let replacement_feedback = Feedback { device: replacement, motors: feedback.motors };
        until("hotplug registers a different device lease", || fixture.has_event(&ViewerEvent::GamepadFeedback(replacement_feedback))).await;
        local.feedback(feedback, now, |_, _| panic!("old feedback reached a replacement controller"));
        local.feedback(replacement_feedback, now, |pad, values| {
            motors.push((*pad, values));
            true
        });
        assert_eq!(motors.last(), Some(&(30, [0, 180, 0, 0])));
        let _ = local.poll([(10, left), (30, neutral)], now + LEASE, |pad, values| {
            motors.push((*pad, values));
            true
        });
        assert_eq!(motors.last(), Some(&(30, [0; 4])));

        until("lost heartbeats expire player one's lease", || fixture.has_event(&ViewerEvent::GamepadFeedback(Feedback { device: first, motors: None }))).await;
        send_one(first, 4, Some(left)); // Late retry cannot reactivate an expired lease.
        let _ = local.clear(|_, _| unreachable!());
        send(local.poll([(10, neutral)], now, |_, _| unreachable!()));
        send(local.poll([(10, left)], now, |_, _| unreachable!()));
        until("refocus accepts a fresh neutral registration and press", || {
            changes.lock().unwrap().iter().filter(|item| **item == (0, Some(left))).count() == 2
        })
        .await;
        fixture.viewer_commands.send(ViewerCommand::ReleaseInput).unwrap();
        until("focus release clears the virtual controller", || changes.lock().unwrap().last() == Some(&(0, None))).await;

        let _ = local.clear(|_, _| unreachable!());
        send(local.poll([(10, neutral)], now, |_, _| unreachable!()));
        until("before role handoff", || changes.lock().unwrap().last() == Some(&(0, Some(neutral)))).await;
        let (released, receipt) = oneshot::channel();
        fixture.host_commands.send(HostCommand::RelinquishInput(released)).unwrap();
        receipt.await.unwrap();
        assert_eq!(changes.lock().unwrap().last(), Some(&(0, None)));
        until("view-only role loses gamepad input", || fixture.has_event(&ViewerEvent::GamepadAccess(None))).await;
        send(local.poll([(10, left)], now, |_, _| unreachable!()));
        fixture.host_commands.send(HostCommand::AllowControl(true)).unwrap();
        until("input role returns", || access().is_some_and(|current| current > revision.get())).await;
        // A queued neutral registration from the previous grant must not revive that controller.
        send_one(Device { slot: 2, generation: 1 }, 1, Some(neutral));
        revision.set(access().unwrap());
        assert_eq!(changes.lock().unwrap().last(), Some(&(0, None)));
        let _ = local.clear(|_, _| unreachable!());
        send(local.poll([(10, neutral)], now, |_, _| unreachable!()));
        send(local.poll([(10, left)], now, |_, _| unreachable!()));
        until("new input owner can use the controller", || changes.lock().unwrap().last() == Some(&(0, Some(left)))).await;
        fixture.viewer_link.abort();
    })
    .await;
    let observed = log.lock().unwrap();
    assert_eq!(observed.last(), Some(&(0, None)));
    assert!(!observed.iter().any(|(slot, _)| *slot == 2));
}
