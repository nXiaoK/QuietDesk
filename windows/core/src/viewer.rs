//! The viewer side of a session: the role of `DeskModel.handleViewer` in the macOS application, for a
//! viewer that negotiates its media paths and platform capabilities with the host.

mod application;
mod quality;

use crate::audio::{self, AudioPacket};
use crate::audio_session::{AudioPlayback, ViewerAudio};
use crate::auxiliary::{Auxiliary, AuxiliaryEvent};
use crate::capabilities::{SessionCapabilities, SessionCapability};
use crate::clipboard::pdf_print;
use crate::clipboard_session::SessionClipboard;
use crate::collaboration::{Access, Effect, Packet, Point, Receiver as CollaborationReceiver, Surface, SurfaceAction, SurfaceUpdate, TalkAction, TalkControl};
use crate::cursor::{CursorControl, CursorOperation, CursorPosition, CursorPresentationState, CursorShape};
use crate::datagram_path::{DatagramPath, PathEvent};
use crate::display::{DisplayControl, DisplayWindow, RemoteDisplayInfo};
use crate::error::{DeskError, Result};
use crate::media::fragment::{ReceiveEvent, Receiver};
use crate::media::{DecodeReceipt, MediaControl, MediaStreamId, ViewerMedia, ViewerMediaEvent};
use crate::media::{FeedbackKind, MediaFeedback, MediaOperation, MediaPath};
use crate::messages::{
    ChromaSubsampling, ControlStatus, DesktopActionRequest, DesktopActionResult, DesktopPowerOutcome, DeviceIdentity, HOST_ENDED_REASON, Hello, InputFeedback,
    RemoteDesktopAction, RemoteInput, SessionEffectsRequest, SessionEffectsResult, SessionEffectsState, SessionPauseRequest, SessionPauseResult,
    SessionTermination, SessionUnlockRequest, SessionUnlockResult, StreamSettings, StreamSettingsRequest, StreamSettingsResult, TerminationOperation,
    TypeTextRequest, TypeTextResult, VideoCodec, VideoStreamState, device_display_name,
};
use crate::peer::{PeerEvent, PeerHandle, input_echo};
use crate::reliability::{Attempt, AttemptProgress};
use crate::remote_application::{ApplicationRequest, ApplicationResponse};
use crate::session_permissions::SessionPermission;
use crate::session_recording::{RecordingSample, RecordingStatus, RecordingTrack, RecordingWriter};
use crate::session_tools::{SessionToolCommand, SessionToolEvent, ViewerTools};
use crate::tls::AuxiliaryRole;
use crate::video::VideoPacket;
use crate::wire::{self, Message, MessageKind};
use quality::{AdaptiveQuality, Selection};
pub use quality::{DecoderCapability, VideoScenario, ViewerVideoCapabilities};
use std::collections::VecDeque;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};
use tokio::sync::mpsc;
use tokio::time::Instant;
use uuid::Uuid;

/// A host that authenticated but never describes its screen is treated as failed.
const HELLO_TIMEOUT: Duration = Duration::from_secs(30);
/// How long a requested clipboard text is still accepted.
const CLIPBOARD_REPLY_TIMEOUT: Duration = Duration::from_secs(5);
const MAX_PENDING_DESKTOP_ACTIONS: usize = 8;
const TOOL_REPLY_TIMEOUT: Duration = Duration::from_secs(30);
const INPUT_REPLY_TIMEOUT: Duration = Duration::from_secs(6);
const PAUSE_REPLY_TIMEOUT: Duration = Duration::from_secs(15);
/// A host that does not confirm a quality change in this time has stopped responding.
const SETTINGS_REPLY_TIMEOUT: Duration = Duration::from_secs(25);

fn initial_hello(message: &Message) -> Result<Hello> {
    if message.kind != MessageKind::Hello {
        return Err(DeskError::invalid("缺少会话信息"));
    }
    let hello: Hello = message.read_json()?;
    hello.validate()?;
    Ok(hello)
}

/// Confirms the first application message before an embedded-node attempt commits to its route.
pub async fn read_initial_hello<S: AsyncRead + AsyncWrite + Unpin>(stream: &mut S) -> Result<Message> {
    read_viewer_hello(stream, false).await
}

/// Verify the requested scope before committing to a direct, relay or account route.
pub async fn read_viewer_hello<S: AsyncRead + AsyncWrite + Unpin>(stream: &mut S, require_application_only: bool) -> Result<Message> {
    tokio::time::timeout(HELLO_TIMEOUT, async {
        loop {
            let message = wire::read_message(stream).await?.ok_or_else(|| DeskError::Network("对方已断开连接".into()))?;
            match message.kind {
                MessageKind::Ping => {
                    let payload = if message.payload.len() == 8 { message.payload } else { Vec::new() };
                    stream.write_all(&Message::new(MessageKind::Pong, payload).framed()?).await?;
                }
                MessageKind::Pong => {}
                _ => {
                    let hello = initial_hello(&message)?;
                    if require_application_only && hello.application_only_v1 != Some(true) {
                        return Err(DeskError::invalid("对端不支持仅应用模式，已停止连接"));
                    }
                    return Ok(message);
                }
            }
        }
    })
    .await
    .map_err(|_| DeskError::Network("加密连接建立后超过 30 秒未收到共享信息".into()))?
}

/// Opaque SSH traffic is private even in debug builds. Bind queued frames to
/// the current permission session so a reconnect cannot inherit a terminal.
pub struct TerminalFrame {
    pub session_id: Uuid,
    pub payload: Vec<u8>,
}

// Releasing a bridge remains possible after the input grant was withdrawn.
fn terminal_end(payload: &[u8]) -> bool {
    serde_json::from_slice::<serde_json::Value>(payload)
        .ok()
        .is_some_and(|v| v.get("operation").and_then(|op| op.as_object()).is_some_and(|op| op.len() == 1 && op.contains_key("end")))
}

impl std::fmt::Debug for TerminalFrame {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("TerminalFrame")
    }
}

#[derive(Debug)]
pub enum ViewerCommand {
    /// The local decoder lost its reference chain. The receipt fences callbacks from retired streams.
    DecoderFailed(DecodeReceipt),
    Input(RemoteInput),
    Gamepad(crate::gamepad::WireUpdate),
    /// The canvas flushed this movement before a reliable click, wheel, gesture or key.
    FlushPointer(Box<RemoteInput>),
    /// The window lost the keyboard: the host lets go of every key and button.
    ReleaseInput,
    ControlHandoff {
        request: bool,
    },
    Quality(StreamSettings),
    QualityPreset(StreamSettings, String),
    /// A manual choice that requires confirmation from the currently connected host.
    SessionQuality {
        settings: StreamSettings,
        preset: Option<String>,
    },
    VideoScenario(VideoScenario),
    SelectDisplay(u32),
    RemoteApplication(ApplicationRequest),
    RemoteAudio(bool),
    SendClipboard(String),
    RequestClipboard,
    AutomaticClipboard {
        enabled: bool,
        receives: bool,
    },
    /// Stops or resumes the picture while keeping the session, when the host supports it.
    Pause(bool),
    /// Asks a `typeTextV1` host to type printable text directly without touching the remote clipboard.
    TypeText {
        text: String,
        submit_return: bool,
    },
    CancelTypeText,
    SessionEffects(SessionEffectsState),
    UnlockSession(String),
    DesktopAction(RemoteDesktopAction),
    Tool(SessionToolCommand),
    Terminal(TerminalFrame),
    CancelPdfPrint(Uuid),
    Collaboration(CollaborationCommand),
    TalkPressed(bool),
    ListenToVoice(bool),
    Surface(crate::collaboration::Surface, crate::collaboration::SurfaceUpdate, MediaStreamId),
    Disconnect,
}

#[derive(serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
enum ControlHandoffSignal {
    Request,
    Withdraw,
    Grant,
    Reset,
}

#[derive(Debug)]
pub enum CollaborationCommand {
    Presented(Option<(MediaStreamId, i64, i64)>),
    AnnotationConsent(bool),
    Listen(bool),
    TalkStart { revision: u64, epoch: u32, live: std::sync::Arc<std::sync::atomic::AtomicBool> },
    TalkStop(u32),
    TalkSample { packet: crate::audio::AudioPacket, captured: std::time::Instant, _slot: tokio::sync::OwnedSemaphorePermit },
    Surface { surface: Surface, canvas: u32, revision: u64, action: SurfaceAction, points: Vec<Point> },
}

#[derive(Clone, Debug, PartialEq)]
pub enum ViewerEvent {
    Connected {
        application_only: bool,
        name: String,
        device_id: Option<Uuid>,
        can_control: bool,
        stream: VideoStreamState,
        live_settings: bool,
        session_pause: bool,
        input_actions: bool,
        application_input_actions: bool,
        relative_mouse: bool,
        trackpad_gestures: bool,
        clipboard_sync: bool,
        remote_audio: bool,
        type_text: bool,
        session_effects: bool,
        session_lock: bool,
        display_dimming: bool,
        built_in_display_dimmable: bool,
        session_unlock: bool,
        screen_locked: bool,
        desktop_actions: bool,
        show_desktop: bool,
        lock_screen_action: bool,
        restart_system: bool,
        shut_down_system: bool,
        host_platform: Option<String>,
        display_windows: bool,
    },
    /// The stream now has this size and quality; `error` says why a requested change was not applied.
    Stream {
        stream: VideoStreamState,
        error: Option<String>,
    },
    /// The viewer committed this stream after decoding its first keyframe and receiving the host's commit.
    MediaCommitted(MediaStreamId),
    Cursor(Arc<CursorPresentationState>),
    Control(bool),
    ManagedIdleLocked(bool),
    ControlHandoff {
        available: bool,
        requested: bool,
        withdrawn: bool,
    },
    GamepadAccess(Option<u64>),
    GamepadFeedback(crate::gamepad::Feedback),
    InputBlockedByElevatedWindow,
    InputStatus(InputFeedback),
    InputActionTimeout,
    Displays {
        canvas: Option<VideoStreamState>,
        displays: Vec<RemoteDisplayInfo>,
        selected: Option<u32>,
        pending: Option<u32>,
        error: Option<String>,
        /// Local capture geometry that subsequently received pictures belong to.
        revision: u64,
    },
    Paused {
        paused: bool,
        error: Option<String>,
    },
    RoundTrip(f64),
    ClipboardText(String),
    ClipboardStatus(String),
    Audio {
        enabled: bool,
        pending: bool,
        error: Option<String>,
    },
    TypeTextResult(TypeTextResult),
    SessionEffects {
        state: SessionEffectsState,
        error: Option<String>,
    },
    SessionUnlock(SessionUnlockResult),
    DesktopAction(DesktopActionResult),
    Tool(SessionToolEvent),
    Annotation {
        stream: MediaStreamId,
        generation: u32,
        points: Option<Vec<crate::collaboration::Point>>,
    },
}

/// Why a session ended.
#[derive(Debug)]
pub struct ViewerEnd {
    pub reason: String,
    pub access_problem: Option<crate::error::AccessProblem>,
    /// The host's user ended the session on purpose; reconnecting would be unwelcome.
    pub host_ended: bool,
    pub retryable: bool,
    /// The viewer's owner requested the stop or closed its command channel.
    pub local_stop: bool,
}

impl ViewerEnd {
    pub(crate) fn stopped(reason: &str) -> Self {
        Self { reason: reason.into(), access_problem: None, host_ended: false, retryable: false, local_stop: true }
    }

    pub fn should_retry(&self, auto_reconnect: bool) -> bool {
        auto_reconnect && self.retryable && !self.host_ended
    }
}

impl From<DeskError> for ViewerEnd {
    fn from(error: DeskError) -> Self {
        Self { retryable: error.is_retryable(), reason: error.to_string(), access_problem: error.access_problem(), host_ended: false, local_stop: false }
    }
}

pub trait ViewerPlatform {
    /// The peer explicitly ended this session. Retire its picture and controls
    /// before waiting for recording, media and transport workers to drain.
    /// Transient transport loss does not trigger this callback.
    fn host_ended(&mut self) {}

    fn requests_presentation_binding(&self) -> bool {
        false
    }

    fn display_window(&self) -> Option<DisplayWindow> {
        None
    }

    fn manages_collaboration(&self) -> bool {
        false
    }
    fn remote_application(&mut self, _response: &ApplicationResponse, _waiting: bool) {}
    fn remote_application_ready(&mut self) {}
    fn collaboration_negotiated(&mut self, _capabilities: &SessionCapabilities) {}
    fn collaboration_canvas(&mut self, _canvas: Option<VideoStreamState>) {}
    fn collaboration_effects(&mut self, _effects: Vec<Effect>) {}
    fn start_voice_capture(&mut self, _epoch: std::num::NonZeroU32) -> Result<crate::audio_session::AudioCapture> {
        Err(DeskError::platform("本机麦克风不可用"))
    }

    /// Poll or deliver a microphone extension body after bilateral capability negotiation.
    fn session_microphone(&mut self, _peer: &PeerHandle, _body: Option<&[u8]>) {}

    fn terminal_frame(&mut self, _session_id: Uuid, _payload: &[u8]) {}

    fn session_capabilities(&self) -> &[SessionCapability] {
        &[]
    }
    /// Interactive tool menus can serialize requests and wait for a correlated result.
    fn pdf_print_event(&mut self, _event: pdf_print::Event) {}

    fn tracks_tool_replies(&self) -> bool {
        false
    }
    fn open_recording(&mut self, _track: RecordingTrack) -> Result<RecordingWriter> {
        Err(DeskError::platform("当前控制端无法录制"))
    }
    fn record_platform_video(&mut self, _packet: &VideoPacket, _size: (i64, i64), _new_stream: bool) -> Result<()> {
        Ok(())
    }
    fn tracks_desktop_action_replies(&self) -> bool {
        self.tracks_tool_replies()
    }
    fn video_capabilities(&self) -> ViewerVideoCapabilities {
        ViewerVideoCapabilities::default()
    }
    fn system_audio_output_layout(&self) -> crate::audio::AudioLayout {
        crate::audio::AudioLayout::Stereo
    }
    fn start_system_audio_playback(&mut self, epoch: std::num::NonZeroU32, paused: bool, _layout: crate::audio::AudioLayout) -> Result<AudioPlayback> {
        self.start_audio_playback(epoch, paused)
    }
    fn supports_audio_playback(&self) -> bool {
        false
    }
    fn start_audio_playback(&mut self, _epoch: std::num::NonZeroU32, _paused: bool) -> Result<AudioPlayback> {
        Err(DeskError::platform("当前系统不支持播放远端声音"))
    }
    fn open_clipboard(&mut self) -> Option<SessionClipboard> {
        None
    }
    /// The installation's persistent identity, if available for this authenticated session.
    fn local_identity(&self) -> Option<&DeviceIdentity> {
        None
    }
    /// A legacy frame. The platform reports its sequence once the decoder has taken it.
    fn video(&mut self, packet: VideoPacket) -> Result<()>;
    /// Retire work for the previous media receiver before delivering any commands for its replacement.
    /// Receiving a candidate stream leaves the last committed picture visible.
    fn media_receiving(&mut self, _stream: Option<MediaStreamId>) {}
    /// Media feedback confirms decoded output. A buffering decoder must report this sequence only
    /// when it produces the corresponding picture, including the keyframe that opens the stream.
    fn media_video(&mut self, packet: VideoPacket, stream: MediaStreamId, first_in_stream: bool) -> Result<()>;
    /// Numeric transport transitions, independent of rendering or peer selection.
    fn media_path_observation(&mut self, _observation: &crate::media::MediaPathObservation) {}
    fn media_committed(&mut self, stream: MediaStreamId) -> Result<()> {
        self.event(ViewerEvent::MediaCommitted(stream));
        Ok(())
    }
    /// Called once a DTLS datagram path passes session-key authentication and bilateral challenge,
    /// providing the 32-byte HKDF secret for `QDP1` relay-assisted direct UDP hole punching.
    fn datagram_authenticated(&mut self, _secret: [u8; 32]) {}
    /// Media uses the local bridge to an authenticated relay, not the desktop socket directly.
    fn relay_bridge(&self) -> Option<&crate::relay::RelayViewerBridge> {
        None
    }
    fn relayed_datagrams(&self) -> bool {
        self.relay_bridge().is_some()
    }
    fn relay_video_limit(&self, committed_udp: bool) -> Option<i64> {
        self.relay_bridge()?.video_limit(committed_udp)
    }
    fn confirmed_quality_for_host(
        &mut self,
        _device_id: Option<Uuid>,
        settings: StreamSettings,
        scenario: Option<VideoScenario>,
    ) -> (StreamSettings, Option<VideoScenario>) {
        (settings, scenario)
    }
    fn quality_selection(&mut self, _settings: StreamSettings, _scenario: Option<VideoScenario>, _applied: bool) {}
    fn system_audio_layout(&mut self, _layout: crate::audio::AudioLayout) {}
    fn event(&mut self, event: ViewerEvent);
}

struct ReceivingDatagrams {
    frames: Receiver,
    stream: MediaStreamId,
    poll_at: Instant,
}

struct SettingsRequest {
    id: Uuid,
    sent: Instant,
    selection: Selection,
    relay_limit: Option<i64>,
    automatic: bool,
    quality_revision: u64,
    cursor_request_id: Option<Uuid>,
}

struct ViewerSession<'a, P: ViewerPlatform> {
    capabilities: SessionCapabilities,
    gamepad_access: Option<u64>,
    control_requested: bool,
    control_withdrawn: bool,
    tools: ViewerTools,
    pdf_print: pdf_print::Receiver,
    mobile_collaboration: Option<CollaborationReceiver>,
    mobile_collaboration_started: Instant,
    annotation_consent: bool,
    listen_consent: bool,
    annotation_withdrawn: u64,
    listen_withdrawn: u64,
    talk: Option<(u64, u32, std::sync::Arc<std::sync::atomic::AtomicBool>)>,
    talk_epoch: u32,
    surface_sequences: [u64; 3],
    canvas: Option<VideoStreamState>,
    newest_canvas: Option<std::num::NonZeroU32>,
    last_canvas_binding: Option<(std::num::NonZeroU32, MediaStreamId)>,
    presented: Option<(MediaStreamId, i64, i64)>,
    collaboration: Option<crate::collaboration::Receiver>,
    voice: crate::collaboration::Voice,
    listen_to_voice: bool,
    collaboration_started: Instant,
    peer: &'a PeerHandle,
    platform: &'a mut P,
    hello: Option<Hello>,
    media: Option<ViewerMedia>,
    cursor: CursorPresentationState,
    cursor_requested: bool,
    pending_cursor: Option<(Uuid, Instant)>,
    stream: Option<VideoStreamState>,
    desired: StreamSettings,
    desired_preset: Option<String>,
    scenario: Option<VideoScenario>,
    confirmed_quality: (StreamSettings, Option<VideoScenario>),
    quality_revision: u64,
    confirm_quality: bool,
    manual_quality: bool,
    negotiated_preset_due: bool,
    applied_main10_request: bool,
    video_capabilities: ViewerVideoCapabilities,
    applied_codec: VideoCodec,
    allow_advanced: bool,
    awaiting_h264: bool,
    adaptive: Option<AdaptiveQuality>,
    displays: Vec<RemoteDisplayInfo>,
    selected_display: Option<u32>,
    display_revision: u64,
    display_request: Option<(Uuid, u32, Instant)>,
    display_window: Option<DisplayWindow>,
    display_window_confirmed: bool,
    application: application::ApplicationViewer,
    pending_settings: Option<SettingsRequest>,
    pending_pause: Option<(Uuid, Instant)>,
    tracks_tool_replies: bool,
    tracks_desktop_action_replies: bool,
    pending_type_text: Option<(Uuid, Instant)>,
    pending_desktop_actions: VecDeque<(DesktopActionRequest, Instant)>,
    paused: bool,
    input_reply_deadline: Option<Instant>,
    queued_input: VecDeque<(RemoteInput, bool, Option<Uuid>)>,
    input_echo_sequence: u32,
    pointer_sequence: u64,
    waiting_for_input_echo: bool,
    clipboard_requested: Option<Instant>,
    clipboard: Option<SessionClipboard>,
    audio: ViewerAudio,
    auxiliary: Auxiliary,
    datagrams: DatagramPath,
    udp_receiver: Option<ReceivingDatagrams>,
    host_ended: bool,
    progress: &'a AttemptProgress,
}

/// Runs a session on an authenticated connection until it ends. `quality` is the viewer's preference;
/// `acknowledgements` reports the sequence numbers completed by the platform as specified by `ViewerPlatform`.
pub async fn run<P: ViewerPlatform>(
    peer: PeerHandle,
    incoming: mpsc::Receiver<PeerEvent>,
    platform: &mut P,
    quality: StreamSettings,
    commands: mpsc::UnboundedReceiver<ViewerCommand>,
    acknowledgements: mpsc::UnboundedReceiver<DecodeReceipt>,
) -> ViewerEnd {
    Attempt::new(quality, commands).run(peer, incoming, platform, acknowledgements).await
}

pub(crate) async fn run_attempt<P: ViewerPlatform>(
    peer: PeerHandle,
    mut incoming: mpsc::Receiver<PeerEvent>,
    platform: &mut P,
    attempt: Attempt,
    mut acknowledgements: mpsc::UnboundedReceiver<DecodeReceipt>,
) -> ViewerEnd {
    let Attempt { quality, video_scenario, confirm_quality, mut commands, progress, auxiliary, datagram } = attempt;
    let display_window = platform.display_window();
    let mut session = ViewerSession {
        capabilities: SessionCapabilities::viewer(false, &[]),
        gamepad_access: None,
        control_requested: false,
        control_withdrawn: false,
        tools: ViewerTools::default(),
        pdf_print: Default::default(),
        mobile_collaboration: None,
        mobile_collaboration_started: Instant::now(),
        annotation_consent: false,
        listen_consent: false,
        annotation_withdrawn: 0,
        listen_withdrawn: 0,
        talk: None,
        talk_epoch: 0,
        surface_sequences: [0; 3],
        canvas: None,
        newest_canvas: None,
        last_canvas_binding: None,
        presented: None,
        collaboration: None,
        voice: Default::default(),
        listen_to_voice: false,
        collaboration_started: Instant::now(),
        peer: &peer,
        video_capabilities: platform.video_capabilities(),
        tracks_tool_replies: platform.tracks_tool_replies(),
        tracks_desktop_action_replies: platform.tracks_desktop_action_replies(),
        platform,
        hello: None,
        media: None,
        cursor: CursorPresentationState::default(),
        cursor_requested: false,
        pending_cursor: None,
        stream: None,
        desired: quality,
        desired_preset: None,
        scenario: video_scenario,
        confirmed_quality: (quality, video_scenario),
        quality_revision: 0,
        confirm_quality,
        manual_quality: false,
        negotiated_preset_due: false,
        applied_main10_request: false,
        applied_codec: VideoCodec::H264,
        allow_advanced: true,
        awaiting_h264: false,
        adaptive: None,
        displays: Vec::new(),
        selected_display: None,
        display_revision: 0,
        display_request: None,
        display_window,
        display_window_confirmed: false,
        application: Default::default(),
        pending_settings: None,
        pending_pause: None,
        pending_type_text: None,
        pending_desktop_actions: VecDeque::new(),
        paused: false,
        input_reply_deadline: None,
        queued_input: VecDeque::new(),
        input_echo_sequence: 0,
        pointer_sequence: 0,
        waiting_for_input_echo: false,
        clipboard_requested: None,
        clipboard: None,
        audio: ViewerAudio::default(),
        auxiliary: Auxiliary::viewer(auxiliary),
        datagrams: DatagramPath::new(datagram),
        udp_receiver: None,
        host_ended: false,
        progress: &progress,
    };
    let hello_by = Instant::now() + HELLO_TIMEOUT;
    let mut microphone_poll = crate::peer::microphone_poll();
    let end = loop {
        let collaboration_by = session
            .mobile_collaboration
            .as_ref()
            .and_then(CollaborationReceiver::next_expiry)
            .map(|ms| session.mobile_collaboration_started + Duration::from_millis(ms));
        let settings_by = session.pending_settings.as_ref().map(|request| request.sent + SETTINGS_REPLY_TIMEOUT);
        let pause_by = session.pending_pause.map(|(_, deadline)| deadline);
        let media_by = session.media.as_ref().and_then(ViewerMedia::deadline);
        let quality_by = session.adaptive.as_ref().and_then(AdaptiveQuality::deadline);
        let cursor_by = session.pending_cursor.map(|(_, deadline)| deadline);
        let application_by = session.application.deadline;
        let display_by = session.display_request.map(|(_, _, deadline)| deadline);
        let input_by = session.input_reply_deadline;
        let typing_by = session.pending_type_text.filter(|_| session.tracks_tool_replies).map(|(_, deadline)| deadline);
        let desktop_by = session.pending_desktop_actions.front().map(|(_, deadline)| *deadline);
        let tool_by = session.tools.deadline().map(Instant::from_std);
        let print_by = session.pdf_print.deadline();
        let fragment_by = session.udp_receiver.as_ref().map(|receiver| receiver.poll_at);
        let bulk = session.auxiliary.peer(AuxiliaryRole::Bulk).cloned();
        let voice_by = session
            .collaboration
            .as_ref()
            .and_then(crate::collaboration::Receiver::next_expiry)
            .map(|time| session.collaboration_started + Duration::from_millis(time));
        session.sync_gamepad_access();
        let outcome = tokio::select! {
            _ = microphone_poll.tick(), if session.capabilities.supports(SessionCapability::SessionMicrophone) => {
                session.platform.session_microphone(&peer, None);
                Ok(())
            }
            _ = tokio::time::sleep_until(collaboration_by.unwrap_or(hello_by)), if collaboration_by.is_some() => {
                session.sync_collaboration();
                Ok(())
            }
            _ = tokio::time::sleep_until(voice_by.unwrap_or(hello_by)), if voice_by.is_some() => {
                session.refresh_collaboration();
                Ok(())
            }
            voice = session.voice.next() => session.voice_capture_event(voice),
            _ = tokio::time::sleep_until(tool_by.unwrap_or(hello_by)), if tool_by.is_some() => {
                if let Some(event) = session.tools.expire_summary() {
                    session.platform.event(ViewerEvent::Tool(event));
                }
                let notice = session.tools.expire_recording(&peer);
                session.report_recording(notice)
            }
            _ = tokio::time::sleep_until(print_by.unwrap_or(hello_by)), if print_by.is_some() => {
                let effects = session.pdf_print.close(pdf_print::Outcome::Failed, true);
                session.print_effects(effects)
            }
            decision = session.pdf_print.next() => {
                let effects = if session.print_allowed() {
                    session.pdf_print.decide(decision)
                } else {
                    session.pdf_print.close(pdf_print::Outcome::Cancelled, true)
                };
                session.print_effects(effects)
            }
            notice = ViewerTools::next_recording_notice(&mut session.tools.writer) => {
                let notice = session.tools.recording_notice(notice, &peer);
                session.report_recording(notice)
            }
            event = incoming.recv() => match event {
                Some(PeerEvent::Message(message)) => session.receive(message),
                Some(PeerEvent::RoundTrip(milliseconds)) => {
                    if let Some(quality) = &mut session.adaptive {
                        quality.control_round_trip(milliseconds, Instant::now());
                    }
                    session.platform.event(ViewerEvent::RoundTrip(milliseconds)); Ok(())
                }
                Some(PeerEvent::AssistanceInput(..)) => Err(DeskError::invalid("会话输入角色无效")),
                Some(PeerEvent::Closed(reason)) => Err(reason),
                None => Err(DeskError::Network("连接已关闭".to_string())),
            },
            audio = session.audio.next() => {
                let playing = session.audio.playing();
                session.audio.deliver(audio, &peer, session.platform).and_then(|()| session.audio_changed(playing))
            }
            event = session.datagrams.next() => session.datagram_event(event),
            _ = tokio::time::sleep_until(fragment_by.unwrap_or(hello_by)), if fragment_by.is_some() => session.poll_datagrams(),
            event = session.auxiliary.next() => session.auxiliary_event(event),
            status = SessionClipboard::next(&mut session.clipboard, &peer, bulk.as_ref()) => match status {
                Ok(Some(status)) => { session.platform.event(ViewerEvent::ClipboardStatus(status)); Ok(()) }
                Ok(None) => Ok(()),
                Err(error) => Err(error),
            },
            receipt = acknowledgements.recv() => match receipt {
                Some(receipt) => session.decoded(receipt),
                None => Err(DeskError::platform("视频解码已停止")),
            },
            command = commands.recv() => match command {
                Some(ViewerCommand::Disconnect) | None => break ViewerEnd::stopped("已断开连接"),
                Some(command) => session.command(command),
            },
            _ = tokio::time::sleep_until(hello_by), if session.hello.is_none() => {
                Err(DeskError::Network("加密连接建立后超过 30 秒未收到共享信息".to_string()))
            }
            _ = tokio::time::sleep_until(settings_by.unwrap_or(hello_by)), if settings_by.is_some() => {
                Err(DeskError::Network("画质调整超过 25 秒未确认".to_string()))
            }
            _ = tokio::time::sleep_until(pause_by.unwrap_or(hello_by)), if pause_by.is_some() => {
                Err(DeskError::Network("暂停或恢复画面超时，需要重新连接".into()))
            }
            _ = tokio::time::sleep_until(media_by.unwrap_or(hello_by)), if media_by.is_some() => {
                session.update_media(|media| media.tick(Instant::now()))
            }
            _ = tokio::time::sleep_until(quality_by.unwrap_or(hello_by)), if quality_by.is_some() => {
                session.sample_quality()
            }
            _ = tokio::time::sleep_until(cursor_by.unwrap_or(hello_by)), if cursor_by.is_some() => {
                Err(DeskError::Network("光标模式切换超时，重新建立会话".into()))
            }
            _ = tokio::time::sleep_until(application_by.unwrap_or(hello_by)), if application_by.is_some() => {
                Err(DeskError::invalid("远程应用画面未就绪，连接已结束"))
            }
            _ = tokio::time::sleep_until(display_by.unwrap_or(hello_by)), if display_by.is_some() => {
                if session.display_window.is_some() {
                    Err(DeskError::invalid("分窗显示器切换超时"))
                } else if session.hello.as_ref().is_some_and(|hello| hello.display_windows_v1 == Some(true)) {
                    Err(DeskError::Network("切换显示器超时，重新建立会话".into()))
                } else {
                    session.display_request = None;
                    session.sync_collaboration();
                    session.display_event(Some("切换显示器超时，请稍后重试".into()));
                    Ok(())
                }
            }
            _ = tokio::time::sleep_until(typing_by.unwrap_or(hello_by)), if typing_by.is_some() => {
                let (id, _) = session.pending_type_text.take().unwrap();
                session.platform.event(ViewerEvent::TypeTextResult(TypeTextResult {
                    id, typed_count: 0, cancelled: false, error: Some("未收到结果，实际输入量未知".into()),
                }));
                Ok(())
            }
            _ = tokio::time::sleep_until(desktop_by.unwrap_or(hello_by)), if desktop_by.is_some() => {
                session.expire_desktop_action();
                Ok(())
            }
            _ = tokio::time::sleep_until(input_by.unwrap_or(hello_by)), if input_by.is_some() => session.input_timeout(),
        };
        if let Err(error) = outcome {
            let mut end = ViewerEnd::from(error);
            // A decoder can stop while the host's final notice is already in the peer queue.
            if !session.host_ended && end.retryable {
                let notice = (0..incoming.len()).find_map(|_| match incoming.try_recv() {
                    Ok(PeerEvent::Message(message)) if message.kind == MessageKind::SessionTermination => Some(message),
                    _ => None,
                });
                if let Some(notice) = notice
                    && let Err(termination) = session.receive(notice)
                {
                    end = ViewerEnd::from(termination);
                }
            }
            if session.application.scoped() {
                // Reconnecting cannot recover a connection-local window and would expose the desktop.
                end.retryable = false;
            }
            if session.host_ended {
                end.host_ended = true;
                end.retryable = false;
            }
            break end;
        }
    };
    if end.host_ended {
        session.platform.host_ended();
    }
    let _ = session.stop_talk();
    if let Some(receiver) = &mut session.mobile_collaboration {
        session.platform.collaboration_effects(receiver.configure(None, SessionPermission::default(), 0));
    }
    let _ = session.voice.release(session.tools.snapshot().map(|snapshot| snapshot.revision), &peer);
    session.voice.stop_playback();
    while !session.pending_desktop_actions.is_empty() {
        session.expire_desktop_action();
    }
    let stop = session.tools.stop_recording(&peer);
    let _ = session.report_recording(stop);
    if session.tools.writer.is_some() {
        let finish = async {
            while session.tools.writer.is_some() {
                let notice = ViewerTools::next_recording_notice(&mut session.tools.writer).await;
                let outcome = session.tools.recording_notice(notice, &peer);
                session.report_recording(outcome)?;
            }
            Ok::<(), DeskError>(())
        };
        if tokio::time::timeout(Duration::from_secs(2), finish).await.is_err() {
            session.platform.event(ViewerEvent::Tool(SessionToolEvent::Status("录制仍在完成写盘，请检查所选位置".into())));
        }
    }
    if !session.platform.session_capabilities().is_empty() {
        let effects = session.pdf_print.close(pdf_print::Outcome::Cancelled, false);
        let _ = session.print_effects(effects);
        session.platform.event(ViewerEvent::Tool(SessionToolEvent::Closed));
    }
    let _ = progress.end.set(std::time::Instant::now());
    peer.close();
    end
}

impl<P: ViewerPlatform> ViewerSession<'_, P> {
    fn collaboration_canvas(&self) -> Option<(u32, MediaStreamId)> {
        let state = self.stream?;
        let stream = state.canvas_binding?;
        let (current, _) = self.media.as_ref()?.quality_route()?;
        (!self.paused && self.display_request.is_none() && current == stream).then_some((state.canvas_generation?.get(), stream))
    }

    fn hold_voice(&mut self, held: bool) -> Result<()> {
        let Some(snapshot) = self.tools.snapshot() else { return Ok(()) };
        if !held {
            if self.voice.held() {
                self.platform.event(ViewerEvent::Tool(SessionToolEvent::Status("麦克风已关闭".into())));
            }
            return self.voice.release(Some(snapshot.revision), self.peer);
        }
        if self.capabilities.supports(SessionCapability::TalkToHost)
            && snapshot.permissions().contains(SessionPermission::VIEW | SessionPermission::TALK_TO_HOST)
            && let Err(error) = self.voice.hold(|epoch| self.platform.start_voice_capture(epoch))
        {
            self.platform.event(ViewerEvent::Tool(SessionToolEvent::Status(error.to_string())));
        }
        Ok(())
    }

    fn voice_capture_event(&mut self, event: crate::audio_session::CaptureEvent) -> Result<()> {
        let Some(snapshot) = self.tools.snapshot() else { return self.voice.release(None, self.peer) };
        if !snapshot.permissions().contains(SessionPermission::VIEW | SessionPermission::TALK_TO_HOST) {
            return self.voice.release(Some(snapshot.revision), self.peer);
        }
        let ready = matches!(event, crate::audio_session::CaptureEvent::Ready);
        match self.voice.deliver(event, snapshot.revision, self.peer) {
            Ok(()) if ready => self.platform.event(ViewerEvent::Tool(SessionToolEvent::Status("麦克风已开启 · 松开 F8 关闭".into()))),
            Err(error) => {
                self.voice.release(Some(snapshot.revision), self.peer)?;
                self.platform.event(ViewerEvent::Tool(SessionToolEvent::Status(error.to_string())));
            }
            _ => {}
        }
        Ok(())
    }

    fn refresh_collaboration(&mut self) {
        use crate::collaboration::Effect;
        let canvas = self.collaboration_canvas().map_or(0, |(canvas, _)| canvas);
        let Some(receiver) = &mut self.collaboration else { return };
        let snapshot = self.tools.snapshot();
        let grants = snapshot.map(|snapshot| snapshot.permissions()).unwrap_or_default();
        let local = if self.listen_to_voice { grants } else { grants.removing(SessionPermission::TALK_TO_VIEWER) };
        let mut effects = receiver.configure(snapshot, local, canvas);
        effects.extend(receiver.expire(self.collaboration_started.elapsed().as_millis() as u64));
        if effects.contains(&Effect::StopTalk) {
            self.voice.stop_playback();
        }
        if !grants.contains(SessionPermission::VIEW | SessionPermission::TALK_TO_HOST) {
            let _ = self.voice.release(snapshot.map(|snapshot| snapshot.revision), self.peer);
        }
    }

    fn receive_collaboration(&mut self, message: &Message) -> Result<()> {
        use crate::collaboration::Effect;
        self.refresh_collaboration();
        let canvas = self.collaboration_canvas();
        let Some(receiver) = &mut self.collaboration else { return Ok(()) };
        for effect in receiver.receive(message, self.collaboration_started.elapsed().as_millis() as u64)? {
            let points = match effect {
                Effect::Draw(points) => Some(points),
                Effect::Clear => None,
                voice => {
                    if let Err(error) = self.voice.play(voice, |epoch| self.platform.start_audio_playback(epoch, false)) {
                        self.voice.stop_playback();
                        self.platform.event(ViewerEvent::Tool(SessionToolEvent::Status(error.to_string())));
                    }
                    continue;
                }
            };
            if let Some((generation, stream)) = canvas {
                self.platform.event(ViewerEvent::Annotation { stream, generation, points });
            }
        }
        Ok(())
    }

    fn print_allowed(&self) -> bool {
        self.capabilities.supports(SessionCapability::SessionPDFPrint)
            && self.capabilities.supports(SessionCapability::SessionPermissions)
            && self.tools.allowed(SessionPermission::VIEW | SessionPermission::FILES_TO_VIEWER)
    }

    fn print_effects(&mut self, effects: pdf_print::Effects) -> Result<()> {
        if let Some(event) = effects.event {
            self.platform.pdf_print_event(event);
        }
        for message in effects.messages {
            self.peer.send(&message)?;
        }
        Ok(())
    }

    fn receive(&mut self, message: Message) -> Result<()> {
        let Some(hello) = &self.hello else {
            return self.connected(initial_hello(&message)?);
        };
        match message.kind {
            MessageKind::TerminalSession => {
                if self.terminal_access()
                    && let Some(snapshot) = self.tools.snapshot()
                {
                    let payload = if message.payload.len() <= 11_264 { &message.payload[..] } else { &[] };
                    self.platform.terminal_frame(snapshot.session_id, payload);
                }
            }
            MessageKind::SessionMicrophone if self.capabilities.supports(SessionCapability::SessionMicrophone) => {
                self.platform.session_microphone(self.peer, Some(&message.payload));
            }
            MessageKind::CapabilityOffer => {
                self.capabilities.receive(&message.payload)?;
                if self.application.application_only
                    && ![SessionCapability::ApplicationOnly, SessionCapability::SessionPermissions, SessionCapability::RemoteApplication]
                        .iter()
                        .all(|cap| self.capabilities.supports(*cap))
                {
                    return Err(DeskError::invalid("对端不支持仅应用模式，已停止连接"));
                }
                if self.scenario.is_some() && self.capabilities.supports(SessionCapability::QualityPreset) {
                    // Hello may have required an immediate numeric answer while the offer was in flight.
                    self.negotiated_preset_due = true;
                    self.quality_revision = self.quality_revision.wrapping_add(1);
                    self.request_settings()?;
                }
                if self.capabilities.supports(SessionCapability::SurroundSystemAudio) {
                    let playing = self.audio.playing();
                    self.audio.enable_surround(self.peer, self.platform)?;
                    self.audio_changed(playing)?;
                }
                if self.supports_handoff() {
                    self.report_handoff();
                }
                self.platform.collaboration_negotiated(&self.capabilities);
                if crate::collaboration::negotiated(&self.capabilities) {
                    let receiver = CollaborationReceiver::new(Access::new(&self.capabilities));
                    if self.platform.manages_collaboration() {
                        self.mobile_collaboration = Some(receiver);
                    } else {
                        self.collaboration = Some(receiver);
                    }
                }
            }
            MessageKind::RemoteApplication if self.capabilities.supports(SessionCapability::RemoteApplication) => {
                let response = ApplicationResponse::read(&message)?;
                match self.application.receive(&response)? {
                    application::Update::Ignore => return Ok(()),
                    application::Update::Forward => {}
                    application::Update::Rebind => {
                        self.canvas = None;
                        self.platform.collaboration_canvas(None);
                        self.sync_collaboration();
                    }
                }
                if self.application.blocks_input() && matches!(response, ApplicationResponse::State { .. }) {
                    self.release_application_input()?;
                }
                self.platform.remote_application(&response, self.application.waiting());
            }
            MessageKind::ControlHandoff if self.supports_handoff() => {
                match message.read_json::<ControlHandoffSignal>()? {
                    ControlHandoffSignal::Reset => self.control_requested = false,
                    ControlHandoffSignal::Grant => {
                        if self.control_requested {
                            self.control_requested = false;
                            self.control_withdrawn = false;
                        }
                    }
                    _ => return Err(DeskError::invalid("交接控制消息方向无效")),
                }
                self.report_handoff();
            }
            MessageKind::AnnotationUpdate | MessageKind::PenUpdate | MessageKind::TouchUpdate | MessageKind::TalkControl | MessageKind::TalkFrame
                if self.mobile_collaboration.is_some() =>
            {
                self.sync_collaboration();
                let now = self.collaboration_now();
                let effects = self.mobile_collaboration.as_mut().unwrap().receive(&message, now)?;
                self.platform.collaboration_effects(effects);
            }
            MessageKind::PdfPrintControl | MessageKind::PdfPrintFile => {
                if self.capabilities.supports(SessionCapability::SessionPDFPrint) {
                    let effects = self.pdf_print.receive(message, self.print_allowed(), self.capabilities.supports(SessionCapability::SessionPrintQueue));
                    self.print_effects(effects)?;
                }
            }
            MessageKind::SessionPermissions | MessageKind::SessionChat | MessageKind::SessionSystemSummaryResult => {
                let allowed_input = self.tools.allowed(SessionPermission::INPUT);
                if let Some(event) = self.tools.receive(message, &self.capabilities, self.peer)? {
                    let permissions = match &event {
                        SessionToolEvent::Permissions { snapshot, .. } => Some(snapshot.permissions()),
                        _ => None,
                    };
                    self.platform.event(ViewerEvent::Tool(event));
                    if let Some(grants) = permissions {
                        if self.application.application_only {
                            if !self.tools.allowed(SessionPermission::VIEW) {
                                return Err(DeskError::invalid("应用观看授权已结束"));
                            }
                            self.application.access_granted();
                        }
                        if !self.print_allowed() {
                            let effects = self.pdf_print.close(pdf_print::Outcome::Cancelled, true);
                            self.print_effects(effects)?;
                        }
                        self.sync_collaboration();
                        if self.talk.as_ref().is_some_and(|(revision, _, _)| self.tools.snapshot().is_none_or(|snapshot| snapshot.revision != *revision)) {
                            self.stop_talk()?;
                        }
                        self.refresh_collaboration();
                        let notice = self.tools.cancel_on_policy(self.peer);
                        self.report_recording(notice)?;
                        if allowed_input && !grants.contains(SessionPermission::INPUT) {
                            self.cancel_input_replies(true)?;
                        }
                        if !grants.contains(SessionPermission::VIEW) {
                            self.host_ended = true;
                            return Err(DeskError::Network("远端已停止观看许可".into()));
                        }
                    }
                }
            }
            MessageKind::AnnotationUpdate | MessageKind::TalkControl | MessageKind::TalkFrame => self.receive_collaboration(&message)?,
            MessageKind::RecordingDecision | MessageKind::RecordingStop => {
                let notice = self.tools.receive_recording(&message, self.peer, |track| self.platform.open_recording(track));
                self.report_recording(notice)?;
            }
            MessageKind::Video if self.application.application_only => return Err(DeskError::invalid("仅应用模式不能接收未绑定的视频")),
            MessageKind::Video => {
                let packet = VideoPacket::decode(&message.payload)?;
                if let Some(media) = &mut self.media {
                    media.legacy(packet.sequence, message.payload.len())?;
                }
                if self.accepts_packet(&packet, packet.is_key_frame())? {
                    self.record_video(&packet, false)?;
                    self.platform.video(packet)?;
                }
            }
            MessageKind::MediaControl => {
                let control = MediaControl::read(&message)?;
                if control.operation == MediaOperation::PeerCandidates {
                    self.datagrams.peer_control.receive(control);
                    return Ok(());
                }
                if control.operation == MediaOperation::Stats {
                    if self.media.is_none() {
                        return Err(DeskError::invalid("当前连接未协商媒体会话"));
                    }
                    if let Some(quality) = &mut self.adaptive {
                        quality.host_stats(&control);
                    }
                    return Ok(());
                }
                if control.operation == MediaOperation::Offer {
                    let media = self.media.as_mut().ok_or_else(|| DeskError::invalid("当前连接未协商媒体会话"))?;
                    if !media.has_offer() {
                        let udp = self.datagrams.offer(&control, false);
                        media.set_udp_available(udp);
                        if udp {
                            self.datagrams.peer_control.accept_offer(&control, self.peer);
                        }
                        self.auxiliary.offer(&control);
                    }
                }
                self.update_media(|media| media.control(&control, Instant::now()))?;
            }
            MessageKind::DisplayControl if hello.display_switching_v1 == Some(true) || self.application.application_only => {
                if !self.application.needs_selection() {
                    self.receive_displays(DisplayControl::read(&message)?)?;
                }
            }
            MessageKind::MediaFrame => self.update_media(|media| media.frame(&message.payload, Instant::now()))?,
            MessageKind::CursorControl | MessageKind::CursorPosition | MessageKind::CursorShape
                if hello.independent_cursor_v1 == Some(true) && self.media.is_some() =>
            {
                self.receive_cursor(message)?
            }
            MessageKind::StreamSettingsResult if hello.live_settings == Some(true) => {
                let result: StreamSettingsResult = message.read_json()?;
                // A reply to a request this viewer no longer waits for changes nothing.
                let Some(request) = self.pending_settings.take_if(|pending| pending.id == result.id) else { return Ok(()) };
                let requested = request.selection.settings;
                result.state.validate()?;
                let codec = result.codec.unwrap_or(VideoCodec::H264);
                let known_chroma = result.chroma_subsampling.is_none_or(|chroma| chroma == ChromaSubsampling::Yuv420);
                let changed = self.quality_revision != request.quality_revision;
                // A canvas announced with the display list is not repeated in a settings reply.
                let retained = result.error.is_some()
                    && codec == self.applied_codec
                    && self.stream.is_some_and(|current| {
                        (current.settings, current.width, current.height) == (result.state.settings, result.state.width, result.state.height)
                    });
                let h264_fallback = codec == VideoCodec::H264 && request.selection.codec != codec && !retained;
                if h264_fallback {
                    self.allow_advanced = false;
                }
                let effective = self.video_capabilities.select_codec(hello, result.state.settings, self.allow_advanced, codec, None);
                let expected_codec = retained || codec == request.selection.codec || h264_fallback;
                let within_limits = effective.is_some_and(|effective| effective.settings == result.state.settings);
                if !known_chroma || !expected_codec || (!retained && effective.is_none()) || (h264_fallback && !within_limits) {
                    if self.awaiting_h264 {
                        return Err(DeskError::invalid("画质回复超出已协商的范围"));
                    }
                    self.allow_advanced = false;
                    self.awaiting_h264 = true;
                    if self.pending_cursor.is_some_and(|(id, _)| Some(id) == request.cursor_request_id) {
                        self.pending_cursor = None;
                        self.cursor_requested = false;
                    }
                    let fallback = self.selection(self.desired)?;
                    return self.send_selection(fallback, false);
                }
                // A host can retain its previous settings when it declines a change.
                if !retained && (!within_limits || result.state.settings.limited_to(&requested) != result.state.settings) {
                    return Err(DeskError::invalid("画质回复超出已协商的范围"));
                }
                self.awaiting_h264 = false;
                let codec_changed = codec != self.applied_codec;
                self.applied_codec = codec;
                if !retained && result.error.is_none() {
                    self.applied_main10_request = codec == VideoCodec::Hevc && request.selection.main10_pq;
                }
                if let Some(quality) = &mut self.adaptive {
                    let previous = self.stream.expect("host hello initializes the video state");
                    let now = Instant::now();
                    let in_place = !codec_changed
                        && result.restarts_stream == Some(false)
                        && (previous.width, previous.height) == (result.state.width, result.state.height)
                        && StreamSettings { megabits: previous.settings.megabits, ..result.state.settings } == previous.settings;
                    quality.record_limit_result(request.relay_limit, requested.megabits, result.error.is_none());
                    quality.confirm(
                        requested.megabits,
                        previous.settings.megabits,
                        result.state.settings.megabits,
                        request.automatic,
                        result.error.is_none(),
                        now,
                    );
                    if !in_place {
                        quality.use_stream(None, now);
                    }
                }
                self.stream = Some(result.state);
                self.sync_collaboration();
                if result.error.is_some() && self.pending_cursor.is_some_and(|(id, _)| Some(id) == request.cursor_request_id) {
                    // The host declined the initial settings without confirming the cursor mode.
                    self.pending_cursor = None;
                    self.cursor_requested = false;
                }
                let succeeded = result.error.is_none();
                self.platform.event(ViewerEvent::Stream { stream: result.state, error: result.error });
                if !changed && !request.automatic {
                    self.finish_manual_quality(succeeded)?;
                }
                if changed {
                    self.request_settings()?;
                }
                self.request_cursor()?;
            }
            MessageKind::ControlStatus if hello.control_status_updates == Some(true) => {
                let status: ControlStatus = message.read_json()?;
                self.hello.as_mut().unwrap().can_control = status.can_control;
                if let Some(locked) = status.managed_idle_locked {
                    self.platform.event(ViewerEvent::ManagedIdleLocked(locked));
                }
                if !status.can_control {
                    self.cancel_input_replies(false)?;
                }
                self.platform.event(ViewerEvent::Control(status.can_control));
            }
            MessageKind::GamepadFeedback if self.gamepad_access.is_some() => {
                let feedback: crate::gamepad::Feedback = message.read_json()?;
                feedback.device.index()?;
                self.platform.event(ViewerEvent::GamepadFeedback(feedback));
            }
            MessageKind::InputBlockNotice if self.capabilities.supports(SessionCapability::InputBlockNotice) => {
                if message.payload == [1] {
                    self.platform.event(ViewerEvent::InputBlockedByElevatedWindow);
                }
            }
            MessageKind::InputStatus if hello.supports_input_actions() => {
                let feedback: InputFeedback = message.read_json()?;
                if let Some(deadline) = self.input_reply_deadline
                    && !self.waiting_for_input_echo
                {
                    let now = Instant::now();
                    if now >= deadline {
                        return self.input_timeout();
                    }
                    self.input_reply_deadline = None;
                    self.platform.event(ViewerEvent::InputStatus(feedback));
                    while self.queued_input.front().is_some_and(|(next, ..)| self.input_reply_deadline.is_none() || next.kind.action().is_none()) {
                        let (input, flush, epoch) = self.queued_input.pop_front().unwrap();
                        self.send_input(input, flush, epoch)?;
                    }
                }
            }
            MessageKind::Pong if hello.supports_input_actions() => {
                if message.payload == input_echo(self.input_echo_sequence) {
                    self.waiting_for_input_echo = false;
                }
            }
            MessageKind::SessionPauseResult if hello.session_pause == Some(true) => {
                let result: SessionPauseResult = message.read_json()?;
                if self.pending_pause.is_some_and(|(id, _)| id == result.id) {
                    self.pending_pause = None;
                    self.paused = result.paused;
                    self.sync_collaboration();
                    if self.paused {
                        let notice = self.tools.stop_recording(self.peer);
                        self.report_recording(notice)?;
                    }
                    self.audio.pause(self.paused);
                    self.datagrams.pause(self.paused);
                    if self.media.is_some() {
                        self.update_media(|media| media.set_paused(result.paused, Instant::now()))?;
                    }
                    self.platform.event(ViewerEvent::Paused { paused: result.paused, error: result.error });
                }
            }
            MessageKind::SessionTermination if hello.session_termination_v1 == Some(true) => {
                let notice: SessionTermination = message.read_json()?;
                if notice.operation != TerminationOperation::Ended {
                    return Err(DeskError::invalid("结束连接消息方向无效"));
                }
                self.host_ended = true;
                return Err(DeskError::Network(notice.desktop.map_or(HOST_ENDED_REASON, |state| state.message()).into()));
            }
            MessageKind::AudioControl if self.audio.supported => {
                let playing = self.audio.playing();
                self.audio.status(&message, self.platform, self.paused, self.peer)?;
                self.audio_changed(playing)?;
            }
            MessageKind::AudioFrame if self.audio.supported => {
                if !self.paused && self.audio.receives() {
                    self.play_audio(AudioPacket::read_system(&message.payload, self.audio.surround_supported)?)?;
                }
            }
            kind if SessionClipboard::accepts(kind) => {
                self.clipboard.as_ref().ok_or_else(|| DeskError::invalid("尚未协商自动剪贴板"))?.receive(message)?;
            }
            MessageKind::Clipboard => {
                // Only text this viewer asked for moments ago is taken.
                if self.clipboard_requested.take().is_some_and(|asked| asked.elapsed() <= CLIPBOARD_REPLY_TIMEOUT)
                    && self.permits(SessionPermission::CLIPBOARD_TO_VIEWER)
                {
                    let text = String::from_utf8(message.payload).ok().filter(|text| text.len() <= wire::MAXIMUM_CLIPBOARD_BYTES);
                    self.platform.event(ViewerEvent::ClipboardText(text.ok_or_else(|| DeskError::invalid("剪贴板文字过大或编码无效"))?));
                }
            }
            MessageKind::TypeTextResult if hello.type_text_v1 == Some(true) => {
                let res: TypeTextResult = message.read_json()?;
                let matched = self.pending_type_text.take_if(|(id, _)| *id == res.id).is_some();
                if matched || !self.tracks_tool_replies {
                    res.validate()?;
                    self.platform.event(ViewerEvent::TypeTextResult(res));
                }
            }
            MessageKind::SessionEffectsResult if hello.session_effects == Some(true) => {
                let res: SessionEffectsResult = message.read_json()?;
                self.platform.event(ViewerEvent::SessionEffects { state: res.state, error: res.error });
            }
            MessageKind::SessionUnlockResult if hello.session_unlock_v1 == Some(true) => {
                let res: SessionUnlockResult = message.read_json()?;
                self.platform.event(ViewerEvent::SessionUnlock(res));
            }
            MessageKind::DesktopActionResult if hello.desktop_actions_v1 == Some(true) => {
                let mut res: DesktopActionResult = message.read_json()?;
                if !self.tracks_desktop_action_replies {
                    self.platform.event(ViewerEvent::DesktopAction(res));
                    return Ok(());
                }
                if let Some(index) = self.pending_desktop_actions.iter().position(|(request, _)| request.id == res.id) {
                    let (request, _) = self.pending_desktop_actions.remove(index).expect("active desktop action");
                    if request.action.is_power_action() {
                        let outcome = res.negotiated_power_outcome(&request, &self.capabilities).unwrap_or(DesktopPowerOutcome::Unconfirmed);
                        res = DesktopActionResult::local_power_result(res.id, outcome, res.error);
                    } else {
                        res = DesktopActionResult::new(res.id, res.error);
                    }
                    self.platform.event(ViewerEvent::DesktopAction(res));
                }
            }
            _ => return Err(DeskError::invalid("收到当前角色不支持的消息")),
        }
        Ok(())
    }

    fn audio_changed(&mut self, was_playing: bool) -> Result<()> {
        if was_playing && !self.audio.playing() {
            let notice = self.tools.audio_stopped(self.peer);
            self.report_recording(notice)?;
        }
        Ok(())
    }

    fn report_recording(&mut self, notice: Result<Option<RecordingStatus>>) -> Result<()> {
        if let Some(status) = notice? {
            self.platform.event(ViewerEvent::Tool(SessionToolEvent::Recording(status)));
        }
        Ok(())
    }

    fn record_video(&mut self, packet: &VideoPacket, opening: bool) -> Result<()> {
        if !self.paused
            && let Some(format) = self.stream
        {
            let notice =
                self.tools.sample(false, || RecordingSample::Video { format, time: std::time::Instant::now(), packet: packet.clone(), opening }, self.peer);
            self.report_recording(notice)?;
            if let Some(Err(error)) = self.tools.platform_video_sample(|| self.platform.record_platform_video(packet, (format.width, format.height), opening)) {
                self.tools.stop_recording(self.peer)?;
                self.report_recording(Ok(Some(RecordingStatus::Failed { files: Vec::new(), error: error.to_string() })))?;
            }
        }
        Ok(())
    }

    fn play_audio(&mut self, packet: AudioPacket) -> Result<()> {
        let playing = self.audio.playing();
        let mut notice = None;
        self.audio.play(packet, self.peer, self.platform, |audio| {
            notice = self.tools.sample(true, || RecordingSample::Audio { time: std::time::Instant::now(), packet: audio.clone() }, self.peer)?;
            Ok(())
        })?;
        self.report_recording(Ok(notice))?;
        self.audio_changed(playing)
    }

    fn connected(&mut self, mut hello: Hello) -> Result<()> {
        let display_windows = hello.display_windows_v1 == Some(true) && hello.display_switching_v1 == Some(true);
        if let Some(display) = self.display_window {
            if display.host.is_some() && display.host != hello.device_id {
                return Err(DeskError::invalid("分窗连接的主机身份已变化"));
            }
            if !display_windows || !hello.displays.as_ref().is_some_and(|list| list.iter().any(|item| item.id == display.id)) {
                return Err(DeskError::invalid("对端无法共享所选分窗显示器"));
            }
        }
        let application_only = hello.application_only_v1 == Some(true);
        if application_only {
            self.application.require_selection();
        }
        if application_only
            && (self.display_window.is_some()
                || !self.platform.requests_presentation_binding()
                || !self.platform.session_capabilities().contains(&SessionCapability::ApplicationOnly))
        {
            return Err(DeskError::invalid("当前连接不支持仅应用模式"));
        }
        let tool_capabilities: &[SessionCapability] = &self
            .platform
            .session_capabilities()
            .iter()
            .copied()
            .filter(|cap| {
                if application_only {
                    use SessionCapability::*;
                    return matches!(cap, ApplicationOnly | SessionPermissions | RemoteApplication | QualityPreset);
                }
                if *cap == SessionCapability::ApplicationOnly {
                    return false;
                }
                *cap != SessionCapability::RemoteApplication
                    || (self.display_window.is_none()
                        && hello.display_switching_v1 == Some(true)
                        && hello.media_transport_v1 == Some(true)
                        && hello.host_platform.as_deref() == Some("macos"))
            })
            .chain((!application_only && self.tracks_desktop_action_replies).then_some(SessionCapability::PowerActionOutcome))
            .collect::<Vec<_>>();
        self.capabilities = SessionCapabilities::viewer(hello.capability_negotiation_v1 == Some(true), tool_capabilities);
        if let Some(offer) = self.capabilities.initial_offer() {
            self.peer.send(&offer)?;
        }
        let stream = VideoStreamState { canvas_generation: None, canvas_binding: None, settings: hello.settings, width: hello.width, height: hello.height };
        self.stream = Some(stream);
        let live_settings = hello.live_settings == Some(true);
        let _ = self.progress.hello.set(std::time::Instant::now());
        if hello.clipboard_sync == Some(true) {
            self.clipboard = self.platform.open_clipboard();
        }
        self.audio.supported = hello.remote_audio_v1 == Some(true) && self.platform.supports_audio_playback();
        if self.confirm_quality {
            (self.desired, self.scenario) = self.platform.confirmed_quality_for_host(hello.device_id, self.desired, self.scenario);
            self.confirmed_quality = (self.desired, self.scenario);
        }
        self.platform.event(ViewerEvent::Connected {
            application_only,
            remote_audio: self.audio.supported,
            clipboard_sync: self.clipboard.is_some(),
            name: device_display_name(&hello.name),
            display_windows,
            device_id: hello.device_id,
            can_control: hello.can_control,
            stream,
            live_settings,
            session_pause: hello.session_pause == Some(true),
            input_actions: hello.supports_input_actions(),
            application_input_actions: hello.supports_application_input_actions(),
            relative_mouse: hello.relative_mouse_v1 == Some(true),
            trackpad_gestures: hello.trackpad_gestures_v1 == Some(true),
            type_text: hello.type_text_v1 == Some(true),
            session_effects: hello.session_effects == Some(true),
            session_lock: hello.session_lock_v1 == Some(true),
            display_dimming: hello.display_dimming_v1 == Some(true),
            built_in_display_dimmable: hello.built_in_display_dimmable == Some(true),
            session_unlock: hello.session_unlock_v1 == Some(true),
            screen_locked: hello.screen_locked == Some(true),
            desktop_actions: hello.desktop_actions_v1 == Some(true),
            show_desktop: hello.desktop_actions_v1 == Some(true) && hello.show_desktop_v1 == Some(true),
            lock_screen_action: RemoteDesktopAction::LockScreen.supported_by(&hello),
            restart_system: RemoteDesktopAction::RestartSystem.supported_by(&hello),
            shut_down_system: RemoteDesktopAction::ShutDownSystem.supported_by(&hello),
            host_platform: hello.host_platform.as_ref().filter(|platform| matches!(platform.as_str(), "macos" | "windows" | "android")).cloned(),
        });
        if hello.device_identity_exchange == Some(true)
            && let Some(identity) = self.platform.local_identity()
        {
            self.peer.send(&identity.message()?)?;
        }
        if hello.supports_input_actions() {
            self.peer.order_input_echoes(MessageKind::Pong);
        }
        if hello.session_termination_v1 == Some(true) {
            self.peer
                .send(&Message::json(MessageKind::SessionTermination, &SessionTermination { operation: TerminationOperation::Subscribe, desktop: None })?)?;
        }
        if hello.control_status_updates == Some(true) {
            self.peer.send(&Message::empty(MessageKind::ControlStatus))?;
        }
        if hello.display_switching_v1 == Some(true) || application_only {
            self.displays = hello.displays.take().unwrap_or_default();
            self.selected_display = hello.selected_display_id.or_else(|| self.displays.first().map(|display| display.id));
            if self.display_window.is_none() && !application_only {
                self.display_event(None);
            }
            let subscription = if self.platform.requests_presentation_binding() && hello.host_platform.as_deref() == Some("macos") {
                DisplayControl::subscribe_with_binding()?
            } else {
                DisplayControl::Subscribe.message()?
            };
            self.peer.send(&subscription)?;
        }
        if hello.media_transport_v1 == Some(true) {
            let mut media = ViewerMedia::default();
            if self.auxiliary.enabled() {
                media.enable_auxiliary();
            }
            let mut request = ViewerMedia::request();
            media.request_fast_recovery(&mut request);
            media.request_dynamic_window(&mut request);
            if cfg!(windows) && self.confirm_quality && hello.host_platform.as_deref() == Some("macos") {
                request.decode_window_v1 = Some(true);
            }
            if self.datagrams.enabled() {
                self.datagrams.request_relay_probes(&mut request, self.platform.relayed_datagrams());
                self.datagrams.peer_control.request(&mut request, self.platform.relay_bridge().is_some_and(|bridge| bridge.peer_control));
                request.request_fragment_features();
                media.request_interactive(&mut request);
                if self.audio.supported {
                    media.request_datagram_audio(&mut request);
                }
            }
            self.media = Some(media);
            self.peer.send(&request.message()?)?;
        }
        let confirm = live_settings && hello.initial_stream_negotiation_v1 == Some(true);
        let initial_cursor = hello.initial_cursor_negotiation_v1 == Some(true) && hello.independent_cursor_v1 == Some(true) && self.media.is_some();
        let adaptive = live_settings && hello.adaptive_video_v1 == Some(true) && self.media.is_some();
        self.hello = Some(hello);
        let selection = self.selection(self.desired)?;
        if adaptive {
            self.adaptive = Some(AdaptiveQuality::new(selection.settings.megabits, Instant::now()));
        }
        if confirm {
            // The host holds its first frame until it hears the viewer's choice, even an unchanged one.
            let mut request = StreamSettingsRequest::new(selection.settings);
            if initial_cursor {
                request.cursor_request_id = Some(self.begin_cursor_request());
                request.independent_cursor = Some(true);
            }
            self.send_settings(request, selection, false)?;
        } else {
            self.request_settings()?;
        }
        if let Some(display) = self.display_window {
            self.select_display(display.id, true)?;
        }
        Ok(())
    }

    fn display_event(&mut self, error: Option<String>) {
        self.platform.event(ViewerEvent::Displays {
            canvas: self.canvas,
            displays: self.displays.clone(),
            selected: self.selected_display,
            pending: self.display_request.map(|(_, target, _)| target),
            error,
            revision: self.display_revision,
        });
    }

    fn select_display(&mut self, id: u32, keep_display: bool) -> Result<()> {
        if self.display_request.is_some() || (!keep_display && self.selected_display == Some(id)) {
            self.display_event(None);
            return Ok(());
        }
        if !self.displays.iter().any(|display| display.id == id) {
            self.display_event(Some("所选显示器当前不可用".into()));
            return Ok(());
        }
        let request = Uuid::new_v4();
        self.cancel_input_replies(true)?;
        let keep_display = self.hello.as_ref().is_some_and(|hello| hello.display_windows_v1 == Some(true)).then_some(keep_display);
        self.peer.send(&DisplayControl::Select { id: request, display_id: id, keep_display }.message()?)?;
        self.display_request = Some((request, id, Instant::now() + Duration::from_secs(15)));
        self.sync_collaboration();
        self.display_event(None);
        Ok(())
    }

    fn receive_displays(&mut self, control: DisplayControl) -> Result<()> {
        let restarted = matches!(control, DisplayControl::State { video_state: Some(state), .. }
            if state.canvas_binding.is_none() || self.stream.and_then(|previous| previous.canvas_binding) != state.canvas_binding);
        let (displays, selected, state, error) = match control {
            DisplayControl::State { displays, selected, video_state } => (displays, selected, video_state, None),
            DisplayControl::Result { id, displays, selected, video_state, error } => {
                if self.display_request.is_none_or(|(pending, _, _)| pending != id) {
                    return Ok(());
                }
                self.display_request = None;
                if let Some(expected) = self.display_window {
                    if error.is_some() || selected != expected.id {
                        return Err(DeskError::invalid(error.unwrap_or_else(|| "分窗显示器不匹配".into())));
                    }
                    self.display_window_confirmed = true;
                }
                (displays, selected, error.is_none().then_some(video_state), error)
            }
            _ => return Err(DeskError::invalid("显示器控制消息方向无效")),
        };
        if self.display_window_confirmed && self.display_window.map(|display| display.id) != Some(selected) {
            return Err(DeskError::invalid("分窗显示器已变化"));
        }
        if (self.mobile_collaboration.is_some() || self.application.application_only)
            && let Some(state) = state
            && let Some(generation) = state.canvas_generation
        {
            if self.newest_canvas.is_some_and(|previous| generation < previous)
                || self.last_canvas_binding.is_some_and(|(previous, binding)| generation != previous && state.canvas_binding == Some(binding))
            {
                return Ok(());
            }
            self.newest_canvas = Some(generation);
            if let Some(binding) = state.canvas_binding {
                self.last_canvas_binding = Some((generation, binding));
            }
        }
        if let Some(previous) = self.displays.iter().find(|screen| Some(screen.id) == self.selected_display)
            && error.is_none()
            && (restarted
                || previous.id != selected
                || state.zip(self.stream).is_some_and(|(next, old)| (next.width, next.height) != (old.width, old.height))
                || displays
                    .iter()
                    .any(|screen| screen.id == selected && (screen.width, screen.height, screen.bounds) != (previous.width, previous.height, previous.bounds)))
        {
            self.display_revision += 1;
            self.cancel_input_replies(false)?;
        }
        if error.is_none() && (state.is_some() || self.selected_display != Some(selected)) {
            self.canvas = state;
            self.platform.collaboration_canvas(state);
        }
        if let Some(stream) = state {
            if stream.settings.frames_per_second > 60 {
                return Err(DeskError::invalid("显示器画质超出已协商的范围"));
            }
            self.stream = Some(stream);
            self.platform.event(ViewerEvent::Stream { stream, error: None });
        }
        self.displays = displays;
        self.selected_display = Some(selected);
        self.sync_collaboration();
        self.display_event(error);
        Ok(())
    }

    fn auxiliary_event(&mut self, event: AuxiliaryEvent) -> Result<()> {
        match event {
            AuxiliaryEvent::Bound(AuxiliaryRole::Video) | AuxiliaryEvent::Lost(AuxiliaryRole::Video) => {
                self.update_media(|media| media.set_video_bound(matches!(event, AuxiliaryEvent::Bound(_)), Instant::now()))
            }
            AuxiliaryEvent::Message(AuxiliaryRole::Video, message) => {
                let update =
                    self.media.as_mut().ok_or_else(|| DeskError::invalid("媒体会话尚未协商"))?.frame_on(MediaPath::Tcp, &message.payload, Instant::now());
                match update {
                    Ok(events) => self.apply_media_events(events),
                    Err(_) => {
                        self.auxiliary.close(AuxiliaryRole::Video);
                        self.update_media(|media| media.set_video_bound(false, Instant::now()))
                    }
                }
            }
            AuxiliaryEvent::Message(role, message) => {
                if !self.clipboard.as_ref().is_some_and(|copy| copy.receive(message).is_ok()) {
                    self.auxiliary.close(role);
                }
                Ok(())
            }
            _ => Ok(()),
        }
    }

    fn datagram_event(&mut self, event: PathEvent) -> Result<()> {
        match event {
            PathEvent::Verified => {
                if let Some(secret) = self.datagrams.peer_assist_secret() {
                    if let Some(bridge) = self.platform.relay_bridge() {
                        bridge.authorize(self.datagrams.peer_control.grant(secret));
                    } else {
                        self.platform.datagram_authenticated(secret);
                    }
                }
                self.update_media(|media| media.set_udp_verified(true, Instant::now()))
            }
            PathEvent::Lost => self.lose_datagrams(self.datagrams.last_loss()),
            PathEvent::Record(6, mut data)
                if self.hello.as_ref().is_some_and(|hello| hello.independent_cursor_v1 == Some(true))
                    && self.media.as_ref().is_some_and(ViewerMedia::interactive_datagrams)
                    && self.datagrams.authenticated() =>
            {
                self.receive_cursor(Message::new(MessageKind::CursorPosition, data.split_off(1)))
            }
            PathEvent::Record(audio::DATAGRAM_KIND, data) if self.media.as_ref().is_some_and(ViewerMedia::receives_datagram_audio) => {
                let packet = AudioPacket::read_system(&data[1..], self.audio.surround_supported)?;
                if self.paused { Ok(()) } else { self.play_audio(packet) }
            }
            PathEvent::Record(kind @ (3 | 5 | 8 | 10), data) => {
                let parity = matches!(kind, 8 | 10);
                if parity && !self.media.as_ref().is_some_and(|media| media.accepts_fec(kind)) {
                    return Ok(());
                }
                let Some(receiver) = &mut self.udp_receiver else { return Ok(()) };
                let now = Instant::now();
                let events = if parity { receiver.frames.parity(kind, &data[1..], now) } else { receiver.frames.push(&data[1..], now) };
                match events {
                    Ok(events) => self.receive_datagrams(events),
                    Err(_) => self.lose_datagrams(crate::media::cause::INVALID_RECORD),
                }
            }
            _ => Ok(()),
        }
    }

    fn lose_datagrams(&mut self, cause: u8) -> Result<()> {
        if cause == crate::media::cause::INVALID_RECORD {
            self.datagrams.invalid_record();
        }
        self.update_media(|media| media.update_udp(false, Instant::now(), cause))
    }

    fn poll_datagrams(&mut self) -> Result<()> {
        let Some(receiver) = &mut self.udp_receiver else { return Ok(()) };
        let now = Instant::now();
        receiver.poll_at = now + Duration::from_millis(10);
        receiver.frames.set_round_trip(self.datagrams.rtt());
        let events = receiver.frames.poll(now);
        self.receive_datagrams(events)
    }

    fn sync_datagram_receiver(&mut self) {
        let stream = self.media.as_ref().filter(|media| media.frame_path() == MediaPath::Udp).and_then(ViewerMedia::receiving_stream);
        if stream != self.udp_receiver.as_ref().map(|receiver| receiver.stream) {
            self.udp_receiver = stream.map(|stream| {
                let capacity = self.media.as_ref().expect("an active datagram stream has a media session").receive_capacity();
                ReceivingDatagrams { frames: Receiver::with_capacity(stream, capacity), stream, poll_at: Instant::now() }
            });
        }
    }

    fn send_datagram_feedback(&self, feedback: &MediaFeedback) {
        let payload = feedback.message().payload;
        let mut datagram = Vec::with_capacity(1 + payload.len());
        datagram.push(4);
        datagram.extend_from_slice(&payload);
        // NACK and cumulative decode status are repeated by the receiver if the send queue is full.
        self.datagrams.send(datagram);
    }

    fn receive_datagrams(&mut self, events: Vec<ReceiveEvent>) -> Result<()> {
        for event in events {
            match event {
                ReceiveEvent::Frame(frame) => self.update_media(|media| media.assembled_frame(frame, Instant::now()))?,
                ReceiveEvent::Feedback(feedback) => {
                    self.send_datagram_feedback(&feedback);
                    if let Some(media) = &mut self.media {
                        media.observe_repair(feedback.kind, Instant::now());
                    }
                    if feedback.kind == FeedbackKind::Nack
                        && let Some(quality) = &mut self.adaptive
                    {
                        quality.repair_requested(feedback.header.stream);
                    }
                    if feedback.kind == FeedbackKind::Expired {
                        return self.update_media(|media| media.udp_delivery_failed(Instant::now()));
                    }
                }
            }
        }
        Ok(())
    }

    fn update_media(&mut self, update: impl FnOnce(&mut ViewerMedia) -> Result<Vec<ViewerMediaEvent>>) -> Result<()> {
        let media = self.media.as_mut().ok_or_else(|| DeskError::invalid("当前连接未协商媒体会话"))?;
        media.note_pong(self.datagrams.last_pong());
        let events = update(media)?;
        self.apply_media_events(events)
    }

    fn apply_media_events(&mut self, events: Vec<ViewerMediaEvent>) -> Result<()> {
        self.platform.media_receiving(self.media.as_ref().and_then(ViewerMedia::receiving_stream));
        if let Some(quality) = &mut self.adaptive {
            quality.use_stream(self.media.as_ref().and_then(ViewerMedia::quality_route), Instant::now());
        }
        self.sync_datagram_receiver();
        let mut after_commit = Vec::new();
        for event in events {
            match event {
                ViewerMediaEvent::Send(message) => self.peer.send(&message)?,
                ViewerMediaEvent::DatagramPrepare(record) => {
                    self.datagrams.send(record);
                }
                ViewerMediaEvent::DatagramFeedback(feedback) => {
                    self.send_datagram_feedback(&feedback);
                    if feedback.kind == FeedbackKind::Decoded
                        && let Some(receiver) = &mut self.udp_receiver
                    {
                        let ready = receiver.frames.decoded(feedback.header, Instant::now());
                        self.receive_datagrams(ready)?;
                    }
                }
                ViewerMediaEvent::Video(packet, stream, first_in_stream) => {
                    if !packet.is_key_frame()
                        && let Some(quality) = &mut self.adaptive
                    {
                        quality.received(stream, packet.avcc.len());
                    }
                    if self.accepts_packet(&packet, first_in_stream)? {
                        self.record_video(&packet, first_in_stream)?;
                        self.platform.media_video(packet, stream, first_in_stream)?;
                    }
                }
                ViewerMediaEvent::Committed(stream) => {
                    self.datagrams.media_committed(self.media.as_ref().and_then(ViewerMedia::committed_path) == Some(MediaPath::Udp));
                    if self.cursor.commit(stream) {
                        self.platform.event(ViewerEvent::Cursor(Arc::new(self.cursor.clone())));
                    }
                    self.platform.media_committed(stream)?;
                    if let Some(receiver) = &mut self.udp_receiver {
                        after_commit = receiver.frames.committed(stream, Instant::now());
                    }
                }
            }
        }
        if self.datagrams.verified()
            && let Some(media) = self.media.as_ref().filter(|media| !media.udp_verified())
        {
            if media.lost_udp_playback() {
                self.datagrams.playback_interrupted();
            } else {
                self.datagrams.retire();
            }
        }
        if let Some(media) = &mut self.media {
            if let Some((cause, failed_probe, delay)) = self.datagrams.take_retry() {
                media.record_retry(cause, failed_probe, delay);
            }
            for observation in media.observations() {
                self.platform.media_path_observation(&observation);
            }
        }
        self.receive_datagrams(after_commit)?;
        // The host must receive committed before a request that interrupts capture to change cursor mode.
        self.request_cursor()
    }

    fn request_cursor(&mut self) -> Result<()> {
        if self.cursor_requested
            || self.hello.as_ref().is_none_or(|hello| hello.independent_cursor_v1 != Some(true))
            || self.media.as_ref().and_then(ViewerMedia::active).is_none()
            || self.pending_settings.is_some()
        {
            return Ok(());
        }
        let id = self.begin_cursor_request();
        self.peer.send(&CursorControl::request(id, true).message()?)
    }

    fn begin_cursor_request(&mut self) -> Uuid {
        let id = Uuid::new_v4();
        self.cursor_requested = true;
        self.pending_cursor = Some((id, Instant::now() + Duration::from_secs(25)));
        id
    }

    fn receive_cursor(&mut self, message: Message) -> Result<()> {
        let changed = match message.kind {
            MessageKind::CursorShape => self.cursor.update_shape(&CursorShape::decode(&message.payload)?),
            MessageKind::CursorPosition => self.cursor.update_position(&CursorPosition::decode(&message.payload)?),
            _ => {
                let control = CursorControl::read(&message)?;
                match control.operation {
                    CursorOperation::Status => {
                        if self.pending_cursor.map(|(id, _)| id) != control.request_id {
                            return Ok(());
                        }
                        self.pending_cursor = None;
                        self.cursor.status(&control)
                    }
                    CursorOperation::Binding => self.cursor.bind(&control),
                    CursorOperation::Request => return Err(DeskError::invalid("光标控制方向无效")),
                }
            }
        };
        if changed {
            if let Some(stream) = self.media.as_ref().and_then(ViewerMedia::active) {
                self.cursor.commit(stream);
            }
            self.platform.event(ViewerEvent::Cursor(Arc::new(self.cursor.clone())));
        }
        Ok(())
    }

    fn decoded(&mut self, receipt: DecodeReceipt) -> Result<()> {
        if matches!(receipt, DecodeReceipt::HevcFailed | DecodeReceipt::Av1Failed) {
            if !self.allow_advanced {
                return Ok(());
            }
            self.allow_advanced = false;
            self.awaiting_h264 = true;
            // A pending request can also carry initial cursor negotiation. Keep its
            // acknowledgement independent of the replacement quality request.
            let fallback = self.selection(self.desired)?;
            return self.send_selection(fallback, false);
        }
        if let Some(media) = &mut self.media {
            let events = media.decoded(receipt)?;
            return self.apply_media_events(events);
        }
        if let DecodeReceipt::Legacy(sequence) = receipt {
            self.peer.send(&Message::new(MessageKind::Acknowledgement, sequence.to_be_bytes().to_vec()))?;
        }
        Ok(())
    }

    fn selection(&self, settings: StreamSettings) -> Result<Selection> {
        self.video_capabilities
            .select(self.hello.as_ref().expect("quality negotiation follows the host hello"), settings, self.allow_advanced, self.scenario)
            .ok_or_else(|| DeskError::platform("没有双方都支持的视频解码格式"))
    }

    fn accepts_packet(&mut self, packet: &VideoPacket, opening: bool) -> Result<bool> {
        if self.awaiting_h264 || self.application.needs_selection() {
            return Ok(false);
        }
        // The first media keyframe can arrive before the initial settings result.
        let requested = self.pending_settings.as_ref().is_some_and(|pending| pending.selection.codec == packet.codec);
        let decodable = self.video_capabilities.decoders.iter().any(|decoder| decoder.codec == packet.codec);
        if decodable && opening && packet.is_key_frame() && packet.codec == VideoCodec::H264 && matches!(self.applied_codec, VideoCodec::Hevc | VideoCodec::Av1)
        {
            self.allow_advanced = false;
            self.applied_codec = VideoCodec::H264;
            return Ok(true);
        }
        if decodable && (packet.codec == self.applied_codec || requested) {
            return Ok(true);
        }
        Err(DeskError::invalid("视频帧使用了未协商的解码格式"))
    }

    fn relay_video_limit(&self) -> Option<i64> {
        self.adaptive.as_ref()?;
        let udp = self.media.as_ref().and_then(ViewerMedia::committed_path) == Some(MediaPath::Udp);
        let cap = self.platform.relay_video_limit(udp)?;
        let rates =
            if self.hello.as_ref()?.extended_video_settings == Some(true) { &StreamSettings::BIT_RATES[..] } else { &StreamSettings::LEGACY_BIT_RATES[..] };
        rates.iter().rev().copied().find(|&r| r <= cap)
    }

    /// Asks for the desired quality when it differs from the stream and no request is in flight.
    fn request_settings(&mut self) -> Result<()> {
        if self.hello.as_ref().is_none_or(|hello| hello.live_settings != Some(true)) || self.pending_settings.is_some() {
            return Ok(());
        }
        let mut desired = self.selection(self.desired)?;
        if let Some(limit) = self.relay_video_limit() {
            desired.settings.megabits = desired.settings.megabits.min(limit);
        }
        if self.stream.is_some_and(|stream| stream.settings == desired.settings)
            && self.applied_codec == desired.codec
            && self.applied_main10_request == desired.main10_pq
            && !self.negotiated_preset_due
            && self.scenario == self.confirmed_quality.1
        {
            return self.finish_manual_quality(true);
        }
        let request = StreamSettingsRequest::new(desired.settings);
        self.send_settings(request, desired, false)
    }

    fn send_selection(&mut self, selection: Selection, automatic: bool) -> Result<()> {
        self.send_settings(StreamSettingsRequest::new(selection.settings), selection, automatic)
    }

    fn send_settings(&mut self, mut request: StreamSettingsRequest, mut selection: Selection, automatic: bool) -> Result<()> {
        // Apply the latest limit to the wire request, preserving the saved choice and adaptive ceiling.
        let limit = self.relay_video_limit();
        if let Some(cap) = limit {
            selection.settings.megabits = selection.settings.megabits.min(cap);
            request.settings = selection.settings;
        }
        let named_codec = self.hello.as_ref().is_some_and(|hello| hello.hevc_video_v1 == Some(true) || hello.av1_video_v1 == Some(true));
        request.codec =
            (named_codec && (selection.codec != VideoCodec::H264 || self.awaiting_h264 || self.applied_codec != VideoCodec::H264)).then_some(selection.codec);
        if selection.main10_pq {
            request.main10_decode_color_v1 = Some(crate::messages::VideoColorProfile::main10_pq());
        }
        if !automatic {
            self.negotiated_preset_due = false;
            request.set_preset_id(self.scenario.map(VideoScenario::id).or(self.desired_preset.as_deref()), &self.capabilities);
        }
        request.in_place_bitrate_v1 = self.adaptive.is_some().then_some(true);
        self.pending_settings = Some(SettingsRequest {
            id: request.id,
            sent: Instant::now(),
            selection,
            relay_limit: limit,
            automatic,
            quality_revision: self.quality_revision,
            cursor_request_id: request.cursor_request_id,
        });
        self.peer.send(&Message::json(MessageKind::StreamSettingsRequest, &request)?)
    }

    fn sample_quality(&mut self) -> Result<()> {
        let stream = self.stream.expect("adaptive samples belong to a committed video stream");
        let limit = self.relay_video_limit();
        let can_view = self.permits(SessionPermission::VIEW);
        let quality = self.adaptive.as_mut().expect("only an adaptive session schedules quality samples");
        let udp_rtt = if self.datagrams.verified() && self.media.as_ref().is_some_and(|media| media.frame_path() == MediaPath::Udp) {
            Some(self.datagrams.rtt())
        } else {
            None
        };
        let ready = can_view && self.pending_settings.is_none() && self.display_request.is_none() && self.pending_pause.is_none();
        let suggested = quality.sample(stream.settings, udp_rtt, ready, Instant::now());
        if ready && let Some(megabits) = quality.limited_suggestion(stream.settings.megabits, suggested, limit) {
            let preferred = StreamSettings { megabits, ..stream.settings };
            let selection = if self.scenario.is_some() {
                Selection { settings: preferred, codec: self.applied_codec, main10_pq: self.applied_main10_request }
            } else {
                self.selection(preferred)?
            };
            if selection.settings != stream.settings || selection.codec != self.applied_codec {
                if self.scenario.is_none() {
                    self.desired = selection.settings;
                }
                log::info!("viewer adapting video bitrate: {} to {} Mbps", stream.settings.megabits, selection.settings.megabits);
                return self.send_selection(selection, true);
            }
        }
        Ok(())
    }

    fn supports_handoff(&self) -> bool {
        self.capabilities.supports(SessionCapability::ControlHandoff) && self.capabilities.supports(SessionCapability::SessionPermissions)
    }

    fn report_handoff(&mut self) {
        self.platform.event(ViewerEvent::ControlHandoff {
            available: self.supports_handoff(),
            requested: self.control_requested,
            withdrawn: self.control_withdrawn,
        });
    }

    fn permits(&self, required: SessionPermission) -> bool {
        !(self.control_withdrawn && (required.contains(SessionPermission::INPUT) || required.contains(SessionPermission::POWER)))
            && (!self.capabilities.supports(SessionCapability::SessionPermissions) || self.tools.allowed(required))
    }

    fn terminal_access(&self) -> bool {
        self.capabilities.supports(SessionCapability::InteractiveTerminal)
            && self.capabilities.supports(SessionCapability::SessionPermissions)
            && self.hello.as_ref().is_some_and(|h| h.can_control && h.host_platform.as_deref() == Some("macos"))
            && self.permits(SessionPermission::VIEW | SessionPermission::INPUT)
            && !self.paused
            && self.pending_pause.is_none()
    }

    fn sync_gamepad_access(&mut self) {
        let allowed = self.capabilities.supports(SessionCapability::Gamepad)
            && self.capabilities.supports(SessionCapability::SessionPermissions)
            && self.permits(SessionPermission::INPUT | SessionPermission::VIEW)
            && self.hello.as_ref().is_some_and(|hello| hello.can_control)
            && !self.paused
            && self.pending_pause.is_none()
            && self.display_request.is_none();
        let revision = self.tools.snapshot().filter(|_| allowed).map(|snapshot| snapshot.revision);
        if self.gamepad_access != revision {
            self.gamepad_access = revision;
            self.platform.event(ViewerEvent::GamepadAccess(revision));
        }
    }

    fn choose_quality(&mut self, settings: StreamSettings, preset: Option<String>, scenario: Option<VideoScenario>) -> Result<()> {
        settings.validate_control_values()?;
        if self.hello.as_ref().is_some_and(|hello| hello.live_settings != Some(true)) {
            return Ok(());
        }
        if scenario.is_some() && (self.display_window.is_some() || !self.permits(SessionPermission::VIEW)) {
            self.platform.quality_selection(self.confirmed_quality.0, self.confirmed_quality.1, false);
            return Ok(());
        }
        if self.confirm_quality {
            self.video_capabilities = self.platform.video_capabilities();
        }
        self.manual_quality |= self.confirm_quality || scenario.is_some() || self.scenario.is_some() || self.confirmed_quality.1.is_some();
        self.quality_revision = self.quality_revision.wrapping_add(1);
        self.desired = settings;
        self.desired_preset = preset;
        self.scenario = scenario;
        self.update_quality_ceiling()?;
        self.request_settings()
    }

    fn update_quality_ceiling(&mut self) -> Result<()> {
        if self.hello.is_some() {
            let selection = self.selection(self.desired)?;
            if let Some(adaptive) = &mut self.adaptive {
                adaptive.choose(selection.settings.megabits, Instant::now());
            }
        }
        Ok(())
    }

    fn finish_manual_quality(&mut self, succeeded: bool) -> Result<()> {
        if succeeded {
            self.confirmed_quality = (self.desired, self.scenario);
        } else if self.manual_quality {
            (self.desired, self.scenario) = self.confirmed_quality;
            self.desired_preset = None;
            self.update_quality_ceiling()?;
        }
        if std::mem::take(&mut self.manual_quality) {
            self.platform.quality_selection(self.confirmed_quality.0, self.confirmed_quality.1, succeeded);
        }
        Ok(())
    }

    fn release_application_input(&mut self) -> Result<()> {
        self.cancel_input_replies(true)?;
        if let Some((id, _)) = self.pending_type_text.take() {
            self.peer.send(&Message::json(MessageKind::TypeTextRequest, &TypeTextRequest::cancel(id))?)?;
            self.platform.event(ViewerEvent::TypeTextResult(TypeTextResult { id, typed_count: 0, cancelled: true, error: None }));
        }
        Ok(())
    }

    fn application_request(&mut self, request: ApplicationRequest) -> Result<()> {
        if !self.capabilities.supports(SessionCapability::RemoteApplication) || !self.capabilities.supports(SessionCapability::SessionPermissions) {
            return Ok(());
        }
        let available = self.permits(SessionPermission::VIEW)
            && !self.paused
            && self.pending_pause.is_none()
            && self.display_request.is_none()
            && self.pending_desktop_actions.is_empty();
        let may_launch = self.hello.as_ref().is_some_and(|hello| hello.can_control) && self.permits(SessionPermission::INPUT);
        match self.application.begin(&request, available, may_launch) {
            Ok(true) => {
                if matches!(request, ApplicationRequest::Select { .. } | ApplicationRequest::Desktop { .. }) {
                    self.release_application_input()?;
                }
                self.peer.send(&request.message()?)
            }
            Ok(false) => Ok(()),
            Err(error) => {
                self.platform.remote_application(&error, self.application.waiting());
                Ok(())
            }
        }
    }

    fn command(&mut self, command: ViewerCommand) -> Result<()> {
        match command {
            ViewerCommand::CancelPdfPrint(id) => {
                let effects = self.pdf_print.cancel(id);
                self.print_effects(effects)
            }
            ViewerCommand::Quality(settings) => self.choose_quality(settings, None, None),
            ViewerCommand::QualityPreset(settings, id) => self.choose_quality(settings, Some(id), None),
            ViewerCommand::SessionQuality { settings, preset } => self.choose_quality(settings, preset, None),
            ViewerCommand::VideoScenario(scenario) => self.choose_quality(self.desired, None, Some(scenario)),
            _ if self.hello.is_none() => Ok(()),
            ViewerCommand::Terminal(frame) => {
                if self.tools.snapshot().is_some_and(|s| s.session_id == frame.session_id)
                    && self.capabilities.supports(SessionCapability::InteractiveTerminal)
                    && !frame.payload.is_empty()
                    && frame.payload.len() <= 4096
                    && (self.terminal_access() || terminal_end(&frame.payload))
                {
                    self.peer.send(&Message::new(MessageKind::TerminalSession, frame.payload))?;
                }
                Ok(())
            }
            ViewerCommand::Input(input) => self.queue_input(input, false),
            ViewerCommand::Gamepad(frame) => {
                if self.gamepad_access == Some(frame.revision) {
                    self.peer.send(&Message::json(MessageKind::GamepadState, &frame)?)?;
                }
                Ok(())
            }
            ViewerCommand::FlushPointer(input) => self.queue_input(*input, true),
            ViewerCommand::DecoderFailed(receipt) => match receipt {
                DecodeReceipt::HevcFailed | DecodeReceipt::Av1Failed => self.decoded(receipt),
                DecodeReceipt::Media(stream, sequence) => self.update_media(|media| media.decoder_failed(stream, sequence, Instant::now())),
                DecodeReceipt::Legacy(sequence) => {
                    if let Some(media) = self.media.as_mut().filter(|media| media.has_offer()) {
                        media.retire_legacy_decode(sequence);
                        Ok(())
                    } else {
                        Err(DeskError::platform("视频解码器需要重新建立连接以获取关键帧"))
                    }
                }
            },
            ViewerCommand::ReleaseInput => self.cancel_input_replies(true),
            ViewerCommand::ControlHandoff { request } => {
                if !self.supports_handoff() || (request && self.control_requested) {
                    return Ok(());
                }
                self.control_requested = request;
                let signal = if request {
                    ControlHandoffSignal::Request
                } else {
                    self.control_withdrawn = true;
                    self.cancel_input_replies(true)?;
                    self.sync_gamepad_access();
                    ControlHandoffSignal::Withdraw
                };
                self.report_handoff();
                self.peer.send(&Message::json(MessageKind::ControlHandoff, &signal)?)
            }
            ViewerCommand::RemoteApplication(request) => self.application_request(request),
            ViewerCommand::SelectDisplay(id) if self.display_window.is_none() && !self.application.scoped() => self.select_display(id, false),
            ViewerCommand::SelectDisplay(_) => Ok(()),
            ViewerCommand::RemoteAudio(enabled) => {
                let playing = self.audio.playing();
                self.audio.request(enabled, self.peer, self.platform)?;
                self.audio_changed(playing)
            }
            ViewerCommand::SendClipboard(text) => {
                if !self.permits(SessionPermission::CLIPBOARD_TO_HOST) {
                    return Ok(());
                }
                if text.len() > wire::MAXIMUM_CLIPBOARD_BYTES {
                    return Err(DeskError::invalid("文字剪贴板最大支持 1 MB"));
                }
                self.peer.send(&Message::new(MessageKind::Clipboard, text.into_bytes()))
            }
            ViewerCommand::AutomaticClipboard { enabled, receives } => self.clipboard.as_ref().map_or(Ok(()), |copy| copy.preferences(enabled, receives)),
            ViewerCommand::RequestClipboard => {
                if !self.permits(SessionPermission::CLIPBOARD_TO_VIEWER) {
                    return Ok(());
                }
                self.clipboard_requested = Some(Instant::now());
                self.peer.send(&Message::empty(MessageKind::RequestClipboard))
            }
            ViewerCommand::Pause(paused) => {
                if self.application.needs_selection() {
                    return Ok(());
                }
                if !self.hello.as_ref().is_some_and(|hello| hello.session_pause == Some(true)) || self.pending_pause.is_some() {
                    return Ok(());
                }
                if paused {
                    let notice = self.tools.stop_recording(self.peer);
                    self.report_recording(notice)?;
                }
                let request = SessionPauseRequest { id: Uuid::new_v4(), paused, keep_input: None };
                self.cancel_input_replies(false)?;
                self.pending_pause = Some((request.id, Instant::now() + PAUSE_REPLY_TIMEOUT));
                self.peer.send(&Message::json(MessageKind::SessionPauseRequest, &request)?)
            }
            ViewerCommand::TypeText { text, submit_return } => {
                let Some(hello) = &self.hello else { return Ok(()) };
                if self.tracks_tool_replies && self.pending_type_text.is_some() {
                    return Ok(());
                }
                let available = hello.can_control
                    && !self.application.blocks_input()
                    && !self.paused
                    && hello.type_text_v1 == Some(true)
                    && self.permits(SessionPermission::INPUT);
                if !available && !self.tracks_tool_replies {
                    return Ok(());
                }
                let mut req = TypeTextRequest::new(&text, submit_return)?;
                req.application_epoch = self.application.epoch();
                if !available || self.tracks_tool_replies && self.pending_pause.is_some() {
                    self.platform.event(ViewerEvent::TypeTextResult(TypeTextResult {
                        id: req.id,
                        typed_count: 0,
                        cancelled: false,
                        error: Some("当前会话无法模拟键入".into()),
                    }));
                    return Ok(());
                }
                self.pending_type_text = Some((req.id, Instant::now() + TOOL_REPLY_TIMEOUT));
                self.peer.send(&Message::json(MessageKind::TypeTextRequest, &req)?)
            }
            ViewerCommand::CancelTypeText => {
                let pending = if self.tracks_tool_replies { self.pending_type_text } else { self.pending_type_text.take() };
                if let Some((id, _)) = pending
                    && self.hello.as_ref().is_some_and(|h| h.type_text_v1 == Some(true))
                {
                    let req = TypeTextRequest::cancel(id);
                    self.peer.send(&Message::json(MessageKind::TypeTextRequest, &req)?)?;
                }
                Ok(())
            }
            ViewerCommand::SessionEffects(mut state) => {
                let Some(hello) = &self.hello else { return Ok(()) };
                if hello.session_effects != Some(true) {
                    return Ok(());
                }
                if hello.session_lock_v1 != Some(true) {
                    state.lock_on_disconnect = false;
                }
                if hello.display_dimming_v1 != Some(true) {
                    state.dim_built_in_display = false;
                }
                let req = SessionEffectsRequest { id: Uuid::new_v4(), state };
                self.peer.send(&Message::json(MessageKind::SessionEffectsRequest, &req)?)
            }
            ViewerCommand::UnlockSession(password) => {
                let Some(hello) = &self.hello else { return Ok(()) };
                if self.application.scoped() || hello.session_unlock_v1 != Some(true) || !hello.can_control || self.control_withdrawn {
                    return Ok(());
                }
                let req = SessionUnlockRequest::new(&password)?;
                self.peer.send(&Message::json(MessageKind::SessionUnlockRequest, &req)?)
            }
            ViewerCommand::DesktopAction(action) => {
                let Some(hello) = &self.hello else { return Ok(()) };
                if self.tracks_tool_replies && !self.pending_desktop_actions.is_empty()
                    || self.pending_desktop_actions.len() >= MAX_PENDING_DESKTOP_ACTIONS
                    || self.pending_desktop_actions.iter().any(|(request, _)| action.is_power_action() && request.action == action)
                {
                    return Ok(());
                }
                let req = DesktopActionRequest { id: Uuid::new_v4(), action };
                let available =
                    !self.application.scoped() && hello.can_control && action.supported_by(hello) && self.permits(action.required_session_permissions());
                if !self.tracks_desktop_action_replies && !available {
                    return Ok(());
                }
                if self.tracks_desktop_action_replies {
                    if !available || self.paused || self.pending_pause.is_some() {
                        let error = Some("当前会话无法执行此操作".into());
                        let result = if req.action.is_power_action() {
                            DesktopActionResult::local_power_result(req.id, DesktopPowerOutcome::Denied, error)
                        } else {
                            DesktopActionResult::new(req.id, error)
                        };
                        self.platform.event(ViewerEvent::DesktopAction(result));
                        return Ok(());
                    }
                    self.pending_desktop_actions.push_back((req.clone(), Instant::now() + TOOL_REPLY_TIMEOUT));
                }
                self.peer.send(&Message::json(MessageKind::DesktopActionRequest, &req)?)
            }
            ViewerCommand::TalkPressed(held) => self.hold_voice(held),
            ViewerCommand::ListenToVoice(enabled) => {
                self.listen_to_voice = enabled;
                self.refresh_collaboration();
                Ok(())
            }
            ViewerCommand::Surface(surface, update, stream) => {
                use crate::collaboration::{Access, Packet};
                if self.collaboration_canvas() == Some((update.canvas, stream))
                    && let Some(required) = Access::new(&self.capabilities).required_permission(surface.kind(), true)
                    && self.permits(required)
                    && self.tools.snapshot().is_some_and(|snapshot| snapshot.revision == update.revision)
                {
                    self.peer.send(&Packet::Surface(surface, update).message()?)?;
                }
                Ok(())
            }
            ViewerCommand::Tool(SessionToolCommand::StartRecording { path, remote_audio }) => {
                if self.paused || self.pending_pause.is_some() || remote_audio && !self.audio.playing() {
                    self.platform.event(ViewerEvent::Tool(SessionToolEvent::Status("请确认画面和所选声音正在播放".into())));
                    return Ok(());
                }
                let notice = self.tools.start_recording(Some(path), remote_audio, self.peer);
                self.report_recording(notice)
            }
            ViewerCommand::Tool(SessionToolCommand::StartPlatformRecording) => {
                if self.paused || self.pending_pause.is_some() {
                    return self.report_recording(Ok(Some(RecordingStatus::Denied)));
                }
                let notice = self.tools.start_recording(None, false, self.peer);
                self.report_recording(notice)
            }
            ViewerCommand::Tool(SessionToolCommand::StopRecording) => {
                let notice = self.tools.stop_recording(self.peer);
                self.report_recording(notice)
            }
            ViewerCommand::Collaboration(command) => self.collaboration_command(command),
            ViewerCommand::Tool(command) => {
                if let Some(event) = self.tools.command(command, self.peer)? {
                    self.platform.event(ViewerEvent::Tool(event));
                }
                Ok(())
            }
            ViewerCommand::Disconnect => Ok(()),
        }
    }

    fn collaboration_now(&self) -> u64 {
        self.mobile_collaboration_started.elapsed().as_millis() as u64
    }

    fn visible_canvas(&self) -> Option<u32> {
        let declaration = self.canvas?;
        let identity = declaration.canvas_binding?;
        (self.presented == Some((identity, declaration.width, declaration.height))
            && self.stream.is_some_and(|stream| (stream.width, stream.height) == (declaration.width, declaration.height))
            && self.display_request.is_none()
            && !self.paused
            && self.pending_pause.is_none())
        .then(|| declaration.canvas_generation.map(|generation| generation.get()))
        .flatten()
    }

    fn sync_collaboration(&mut self) {
        let now = self.collaboration_now();
        let canvas = self.visible_canvas().unwrap_or(0);
        if canvas != 0 && self.application.presented() {
            self.platform.remote_application_ready();
        }
        if let Some(receiver) = &mut self.mobile_collaboration {
            let snapshot = self.tools.snapshot();
            let revision = snapshot.map_or(0, |snapshot| snapshot.revision);
            let mut local = SessionPermission::VIEW;
            if self.annotation_consent && revision > self.annotation_withdrawn {
                local = local | SessionPermission::ANNOTATE;
            }
            if self.listen_consent && revision > self.listen_withdrawn {
                local = local | SessionPermission::TALK_TO_VIEWER;
            }
            let mut effects = receiver.configure(snapshot, local, canvas);
            effects.extend(receiver.expire(now));
            self.platform.collaboration_effects(effects);
        }
    }

    fn collaboration_command(&mut self, command: CollaborationCommand) -> Result<()> {
        match command {
            CollaborationCommand::Presented(frame) => {
                self.presented = frame;
                self.sync_collaboration();
                Ok(())
            }
            CollaborationCommand::AnnotationConsent(enabled) => {
                if self.annotation_consent
                    && !enabled
                    && let Some(snapshot) = self.tools.snapshot()
                {
                    self.annotation_withdrawn = snapshot.revision;
                }
                self.annotation_consent = enabled;
                self.sync_collaboration();
                Ok(())
            }
            CollaborationCommand::Listen(enabled) => {
                if self.listen_consent
                    && !enabled
                    && let Some(snapshot) = self.tools.snapshot()
                {
                    self.listen_withdrawn = snapshot.revision;
                }
                self.listen_consent = enabled;
                self.sync_collaboration();
                Ok(())
            }
            CollaborationCommand::TalkStart { revision, epoch, live } => {
                let required = Access::new(&self.capabilities).required_permission(MessageKind::TalkControl, true);
                if epoch <= self.talk_epoch
                    || !live.load(std::sync::atomic::Ordering::Acquire)
                    || !required
                        .zip(self.tools.snapshot())
                        .is_some_and(|(grant, snapshot)| snapshot.revision == revision && snapshot.permissions().contains(grant))
                {
                    live.store(false, std::sync::atomic::Ordering::Release);
                    return Ok(());
                }
                self.stop_talk()?;
                self.talk_epoch = epoch;
                self.peer.send(&Packet::TalkControl(TalkControl { revision, epoch, action: TalkAction::Start }).message()?)?;
                self.talk = Some((revision, epoch, live));
                Ok(())
            }
            CollaborationCommand::TalkStop(epoch) => {
                if self.talk.as_ref().is_some_and(|(_, active, _)| *active == epoch) {
                    self.stop_talk()?;
                }
                Ok(())
            }
            CollaborationCommand::TalkSample { packet, captured, .. } => {
                if let Some((revision, epoch, live)) = &self.talk
                    && *epoch == packet.epoch().get()
                    && live.load(std::sync::atomic::Ordering::Acquire)
                    && captured.elapsed() < Duration::from_millis(60)
                    && self.peer.queued_send_bytes() <= 8 * 1024
                {
                    self.peer.send(&Packet::TalkFrame { revision: *revision, packet }.message()?)?;
                }
                Ok(())
            }
            CollaborationCommand::Surface { surface, canvas, revision, action, points } => {
                let Some(required) = Access::new(&self.capabilities).required_permission(surface.kind(), true) else { return Ok(()) };
                let Some(snapshot) = self.tools.snapshot().filter(|snapshot| snapshot.permissions().contains(required)) else { return Ok(()) };
                let revision_matches = snapshot.revision == revision || (action == SurfaceAction::End && revision > 0 && revision < snapshot.revision);
                if !revision_matches
                    || self.visible_canvas() != Some(canvas)
                    || (surface == Surface::Annotation && !self.annotation_consent && action != SurfaceAction::Clear)
                    || (required.contains(SessionPermission::INPUT) && !self.hello.as_ref().unwrap().can_control)
                {
                    return Ok(());
                }
                let sequence = &mut self.surface_sequences[surface as usize];
                let Some(next) = sequence.checked_add(1) else { return Ok(()) };
                let packet = Packet::Surface(surface, SurfaceUpdate { revision, sequence: next, canvas, action, points });
                if let Ok(message) = packet.message() {
                    *sequence = next;
                    self.peer.send(&message)?;
                }
                Ok(())
            }
        }
    }

    fn stop_talk(&mut self) -> Result<()> {
        if let Some((revision, epoch, live)) = self.talk.take() {
            live.store(false, std::sync::atomic::Ordering::Release);
            self.peer.send(&Packet::TalkControl(TalkControl { revision, epoch, action: TalkAction::Stop }).message()?)?;
        }
        Ok(())
    }

    fn cancel_input_replies(&mut self, release: bool) -> Result<()> {
        let awaiting = self.input_reply_deadline.take().is_some();
        self.queued_input.clear();
        if release || awaiting {
            self.peer.send(&Message::empty(MessageKind::ReleaseInput))?;
        }
        if awaiting {
            // inputStatus carries no request ID. The echo follows all earlier statuses and the release
            // on the remote connection, so a late result cannot be assigned to the next physical press.
            self.input_echo_sequence = self.input_echo_sequence.wrapping_add(1);
            self.waiting_for_input_echo = true;
            self.peer.send(&Message::new(MessageKind::Ping, input_echo(self.input_echo_sequence).to_vec()))?;
        }
        Ok(())
    }

    fn queue_input(&mut self, mut input: RemoteInput, flush: bool) -> Result<()> {
        let hello = self.hello.as_ref().unwrap();
        if !hello.can_control || !self.permits(SessionPermission::INPUT) || self.paused || self.pending_pause.is_some() || self.display_request.is_some() {
            return Ok(());
        }
        if self.application.blocks_input()
            || (self.application.scoped()
                && (input.relative_mouse == Some(true)
                    || (input.kind == crate::messages::InputKind::SwitchInputSource && !hello.supports_application_input_actions())))
        {
            return Ok(());
        }
        // Scope belongs to this session's queue, never to the platform's generic input event.
        let epoch = self.application.epoch();
        if input.relative_mouse == Some(true) && hello.relative_mouse_v1 != Some(true) {
            return Ok(());
        }
        if input.kind.is_gesture() && hello.trackpad_gestures_v1 != Some(true) {
            return Ok(());
        }
        if !hello.supports_input_actions() {
            if input.kind.action().is_some() {
                return Ok(());
            }
            input.independent_caps_lock = None;
        }
        // inputStatus has no request ID. Only one action can be confirmed at a time.
        if !self.queued_input.is_empty() || (self.input_reply_deadline.is_some() && input.kind.action().is_some()) {
            if self.queued_input.len() == crate::input::INPUT_QUEUE_CAPACITY {
                return self.input_timeout();
            }
            self.queued_input.push_back((input, flush, epoch));
            Ok(())
        } else {
            self.send_input(input, flush, epoch)
        }
    }

    fn send_input(&mut self, mut input: RemoteInput, flush: bool, epoch: Option<Uuid>) -> Result<()> {
        if self.application.blocks_input() || epoch != self.application.epoch() {
            return Ok(());
        }
        if input.kind.action().is_some() {
            self.input_reply_deadline = Some(Instant::now() + INPUT_REPLY_TIMEOUT);
        }
        if input.kind.is_pointer() {
            input.pointer_sequence = self.pointer_sequence.checked_add(1);
            if let Some(sequence) = input.pointer_sequence {
                self.pointer_sequence = sequence;
            }
        }
        let message = if let Some(epoch) = epoch {
            #[derive(serde::Serialize)]
            struct ScopedInput<'a> {
                #[serde(flatten)]
                input: &'a RemoteInput,
                #[serde(rename = "applicationEpoch")]
                epoch: Uuid,
            }
            Message::json(MessageKind::Input, &ScopedInput { input: &input, epoch })?
        } else {
            Message::json(MessageKind::Input, &input)?
        };
        if !flush
            && input.is_sequenced_motion()
            && message.payload.len() < crate::datagram_transport::MAX_DATAGRAM
            && self.media.as_ref().is_some_and(ViewerMedia::interactive_datagrams)
            && (self.datagrams.send_payload(7, &message.payload) || self.datagrams.authenticated())
        {
            // A saturated live motion lane drops samples; the next boundary is flushed on the control connection.
            return Ok(());
        }
        self.peer.send(&message)
    }

    fn expire_desktop_action(&mut self) {
        if let Some((request, _)) = self.pending_desktop_actions.pop_front() {
            let error = Some("未收到回执，执行结果未知".into());
            let result = if request.action.is_power_action() {
                DesktopActionResult::local_power_result(request.id, DesktopPowerOutcome::Unconfirmed, error)
            } else {
                DesktopActionResult::new(request.id, error)
            };
            self.platform.event(ViewerEvent::DesktopAction(result));
        }
    }

    fn input_timeout(&mut self) -> Result<()> {
        self.cancel_input_replies(false)?;
        self.platform.event(ViewerEvent::InputActionTimeout);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::{FeedbackKind, HostMedia, HostMediaEvent, MediaFeedback, MediaFrame, MediaOperation};
    use crate::peer::{self, PeerConfig};
    use crate::video::EncodedFrame;

    struct Decoder;

    impl ViewerPlatform for Decoder {
        fn session_capabilities(&self) -> &[SessionCapability] {
            &[SessionCapability::QualityPreset]
        }
        fn video(&mut self, _: VideoPacket) -> Result<()> {
            Ok(())
        }
        fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
            Ok(())
        }
        fn event(&mut self, _: ViewerEvent) {}
    }

    async fn next(events: &mut mpsc::Receiver<PeerEvent>) -> Message {
        loop {
            match events.recv().await.unwrap() {
                PeerEvent::Message(message) => return message,
                PeerEvent::RoundTrip(_) | PeerEvent::AssistanceInput(..) => {}
                PeerEvent::Closed(error) => panic!("session ended before expected message: {error}"),
            }
        }
    }

    #[tokio::test]
    async fn application_only_requires_a_matching_hello_before_route_confirmation() {
        for requested in [true, false] {
            for enforced in [true, false] {
                let (mut stream, mut viewer) = tokio::io::duplex(2048);
                let hello = serde_json::json!({
                    "version":1, "name":"Synthetic Mac", "width":640, "height":480, "canControl":true, "hostPlatform":"macos",
                    "settings":{"megabits":12,"longestEdge":1920,"framesPerSecond":30},
                    "mediaTransportV1":true, "capabilityNegotiationV1":true, "applicationOnlyV1":enforced
                });
                stream.write_all(&Message::json(MessageKind::Hello, &hello).unwrap().framed().unwrap()).await.unwrap();
                assert_eq!(read_viewer_hello(&mut viewer, requested).await.is_ok(), !requested || enforced);
            }
        }
    }

    #[tokio::test]
    async fn terminal_requires_bilateral_support_and_the_original_desktop_grant() {
        use crate::session_permissions::{SessionPermissionBinding, SessionPermissionGate};

        struct TerminalViewer(mpsc::UnboundedSender<ViewerEvent>, mpsc::UnboundedSender<Uuid>);
        impl ViewerPlatform for TerminalViewer {
            fn session_capabilities(&self) -> &[SessionCapability] {
                &[SessionCapability::SessionPermissions, SessionCapability::InteractiveTerminal]
            }
            fn video(&mut self, _: VideoPacket) -> Result<()> {
                unreachable!()
            }
            fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
                unreachable!()
            }
            fn terminal_frame(&mut self, id: Uuid, _: &[u8]) {
                self.1.send(id).unwrap()
            }
            fn event(&mut self, event: ViewerEvent) {
                self.0.send(event).unwrap()
            }
        }
        for enabled in [false, true] {
            let (left, right) = tokio::io::duplex(8192);
            let (host, mut requests) = peer::spawn(left, PeerConfig::default());
            let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
            let (input, commands) = mpsc::unbounded_channel();
            let (_decoder, acks) = mpsc::unbounded_channel();
            let (notices, mut events) = mpsc::unbounded_channel();
            let (tx, mut rx) = mpsc::unbounded_channel();
            let mut platform = TerminalViewer(notices, tx);
            let quality = StreamSettings::new(1920, 30, 8);
            let exchange = async {
                let hello = serde_json::json!({
                    "version": 1, "name": "synthetic", "width": 1280, "height": 720,
                    "settings": quality, "canControl": true, "capabilityNegotiationV1": true,"hostPlatform":"macos"
                });
                host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
                let offer = next(&mut requests).await;
                let mut local = vec![SessionCapability::SessionPermissions];
                if enabled {
                    local.push(SessionCapability::InteractiveTerminal)
                }
                let mut capabilities = SessionCapabilities::host(true, &local);
                host.send(&capabilities.receive(&offer.payload).unwrap().unwrap()).unwrap();
                let id = Uuid::new_v4();
                let gate = SessionPermissionGate::new(
                    SessionPermissionBinding { session_id: id, actor_id: "viewer".into(), target_id: "host".into() },
                    SessionPermission::VIEW,
                    None,
                );
                let payload = serde_json::to_vec(&serde_json::json!({"id":Uuid::new_v4(),"operation":{"request":{}}})).unwrap();
                let send = |session_id| input.send(ViewerCommand::Terminal(TerminalFrame { session_id, payload: payload.clone() })).unwrap();
                assert!(!format!("{:?}", TerminalFrame { session_id: id, payload: payload.clone() }).contains("request"));
                for permission in [SessionPermission::VIEW, SessionPermission::VIEW | SessionPermission::INPUT, SessionPermission::VIEW] {
                    gate.replace(permission);
                    host.send(&gate.snapshot().message(&capabilities).unwrap().unwrap()).unwrap();
                    while !matches!(events.recv().await.unwrap(), ViewerEvent::Tool(SessionToolEvent::Permissions { .. })) {}
                    send(Uuid::new_v4());
                    send(id);
                    input.send(ViewerCommand::ReleaseInput).unwrap();
                    host.send(&Message::new(MessageKind::TerminalSession, payload.clone())).unwrap();
                    let mut forwarded = 0;
                    loop {
                        let msg = next(&mut requests).await;
                        if msg.kind == MessageKind::ReleaseInput {
                            break;
                        }
                        assert_eq!(msg.kind, MessageKind::TerminalSession);
                        forwarded += 1;
                    }
                    let allowed = enabled && permission.contains(SessionPermission::INPUT);
                    assert_eq!(forwarded, usize::from(allowed));
                    if allowed {
                        assert_eq!(rx.recv().await.unwrap(), id)
                    } else {
                        assert!(tokio::time::timeout(Duration::from_millis(35), rx.recv()).await.is_err())
                    }
                }
                input.send(ViewerCommand::Disconnect).unwrap();
            };
            let (end, ()) =
                tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(run(viewer, incoming, &mut platform, quality, commands, acks), exchange) })
                    .await
                    .unwrap();
            assert!(end.local_stop);
        }
    }

    #[tokio::test]
    async fn withdrawn_viewer_input_waits_for_a_new_handoff_grant() {
        use crate::messages::InputKind;
        use crate::session_permissions::{SessionPermissionBinding, SessionPermissionGate};

        struct HandoffViewer(mpsc::UnboundedSender<ViewerEvent>);
        impl ViewerPlatform for HandoffViewer {
            fn session_capabilities(&self) -> &[SessionCapability] {
                &[SessionCapability::SessionPermissions, SessionCapability::ControlHandoff]
            }
            fn video(&mut self, _: VideoPacket) -> Result<()> {
                unreachable!()
            }
            fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
                unreachable!()
            }
            fn event(&mut self, event: ViewerEvent) {
                self.0.send(event).unwrap();
            }
        }

        let (left, right) = tokio::io::duplex(8192);
        let (host, mut requests) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let mut platform = HandoffViewer(notices);
        let quality = StreamSettings::new(1920, 30, 8);

        let exchange = async {
            let hello = serde_json::json!({
                "version": 1, "name": "synthetic", "width": 1280, "height": 720,
                "settings": quality, "canControl": true, "capabilityNegotiationV1": true
            });
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            let offer = next(&mut requests).await;
            let mut capabilities = SessionCapabilities::host(true, &[SessionCapability::SessionPermissions, SessionCapability::ControlHandoff]);
            host.send(&capabilities.receive(&offer.payload).unwrap().unwrap()).unwrap();
            let gate = SessionPermissionGate::new(
                SessionPermissionBinding { session_id: Uuid::new_v4(), actor_id: "viewer".into(), target_id: "host".into() },
                SessionPermission::VIEW | SessionPermission::INPUT,
                None,
            );
            host.send(&gate.snapshot().message(&capabilities).unwrap().unwrap()).unwrap();
            while !matches!(events.recv().await, Some(ViewerEvent::Tool(SessionToolEvent::Permissions { .. }))) {}

            input.send(ViewerCommand::ControlHandoff { request: false }).unwrap();
            assert_eq!(next(&mut requests).await.kind, MessageKind::ReleaseInput);
            assert!(matches!(next(&mut requests).await.read_json().unwrap(), ControlHandoffSignal::Withdraw));

            input.send(ViewerCommand::ControlHandoff { request: true }).unwrap();
            input.send(ViewerCommand::Input(RemoteInput::new(InputKind::Down))).unwrap();
            assert!(matches!(next(&mut requests).await.read_json().unwrap(), ControlHandoffSignal::Request));
            assert!(tokio::time::timeout(Duration::from_millis(40), next(&mut requests)).await.is_err());

            host.send(&Message::json(MessageKind::ControlHandoff, &ControlHandoffSignal::Grant).unwrap()).unwrap();
            while !matches!(events.recv().await, Some(ViewerEvent::ControlHandoff { requested: false, withdrawn: false, .. })) {}
            input.send(ViewerCommand::Input(RemoteInput::new(InputKind::Down))).unwrap();
            assert_eq!(next(&mut requests).await.kind, MessageKind::Input);
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) =
            tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut platform, quality, commands, acks), exchange) })
                .await
                .unwrap();
        assert!(end.local_stop);
    }

    #[tokio::test]
    async fn relay_cap_applies_to_startup_and_queued_settings_only_after_negotiation() {
        struct Limited;
        impl ViewerPlatform for Limited {
            fn video(&mut self, _: VideoPacket) -> Result<()> {
                unreachable!()
            }
            fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
                unreachable!()
            }
            fn relay_video_limit(&self, committed_udp: bool) -> Option<i64> {
                assert!(!committed_udp);
                Some(6)
            }
            fn event(&mut self, _: ViewerEvent) {}
        }
        for adaptive in [false, true] {
            let (left, right) = tokio::io::duplex(8192);
            let (host, mut requests) = peer::spawn(left, PeerConfig::default());
            let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
            let (input, commands) = mpsc::unbounded_channel();
            let (_decoder, acks) = mpsc::unbounded_channel();
            let initial = StreamSettings::new(1920, 30, 12);
            let exchange = async {
                let hello = serde_json::json!({
                    "version": 1, "name": "host", "width": 1920, "height": 1080, "settings": initial,
                    "canControl": false, "liveSettings": true, "initialStreamNegotiationV1": true,
                    "mediaTransportV1": true, "extendedVideoSettings": true, "adaptiveVideoV1": adaptive
                });
                host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
                assert_eq!(next(&mut requests).await.kind, MessageKind::MediaControl);
                let first: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
                assert_eq!(first.settings.megabits, if adaptive { 6 } else { 12 });
                input.send(ViewerCommand::Quality(StreamSettings::new(1280, 30, 8))).unwrap();
                let applied = StreamSettingsResult {
                    id: first.id,
                    state: VideoStreamState { canvas_generation: None, canvas_binding: None, settings: first.settings, width: 1920, height: 1080 },
                    codec: None,
                    chroma_subsampling: None,
                    restarts_stream: None,
                    error: None,
                };
                host.send(&Message::json(MessageKind::StreamSettingsResult, &applied).unwrap()).unwrap();
                let second: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
                assert_ne!(first.id, second.id);
                assert_eq!(second.settings, StreamSettings::new(1280, 30, if adaptive { 6 } else { 8 }));
                input.send(ViewerCommand::Disconnect).unwrap();
            };
            let mut platform = Limited;
            let (end, ()) =
                tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut platform, initial, commands, acks), exchange) })
                    .await
                    .unwrap();
            assert!(end.local_stop);
        }
    }

    #[tokio::test]
    async fn selected_preset_is_tagged_only_after_agreement() {
        for negotiated in [false, true] {
            let (left, right) = tokio::io::duplex(8192);
            let (host, mut requests) = peer::spawn(left, PeerConfig::default());
            let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
            let (input, commands) = mpsc::unbounded_channel();
            let (_decoder, acks) = mpsc::unbounded_channel();
            let initial = StreamSettings::new(1920, 30, 8);
            let mut capabilities = SessionCapabilities::host(negotiated, &[SessionCapability::QualityPreset]);
            let exchange = async {
                let mut hello = serde_json::json!({
                    "version": 1, "name": "host", "width": 1920, "height": 1080,
                    "settings": initial, "canControl": false, "liveSettings": true,
                    "initialStreamNegotiationV1": true
                });
                if negotiated {
                    hello["capabilityNegotiationV1"] = true.into();
                }
                host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
                if negotiated {
                    let offer = next(&mut requests).await;
                    assert_eq!(offer.kind, MessageKind::CapabilityOffer);
                    host.send(&capabilities.receive(&offer.payload).unwrap().unwrap()).unwrap();
                }
                let first: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
                let applied = StreamSettingsResult {
                    id: first.id,
                    state: VideoStreamState { canvas_generation: None, canvas_binding: None, settings: initial, width: 1920, height: 1080 },
                    codec: None,
                    chroma_subsampling: None,
                    restarts_stream: None,
                    error: None,
                };
                host.send(&Message::json(MessageKind::StreamSettingsResult, &applied).unwrap()).unwrap();
                let chosen = StreamSettings::new(1920, 30, 4);
                input.send(ViewerCommand::QualityPreset(chosen, "android.smooth".into())).unwrap();
                let request = next(&mut requests).await;
                let body: serde_json::Value = request.read_json().unwrap();
                let request: StreamSettingsRequest = request.read_json().unwrap();
                assert_eq!(request.settings, StreamSettings::new(1920, 30, 3));
                assert_eq!(body["presetID"].as_str(), negotiated.then_some("android.smooth"));
                input.send(ViewerCommand::Disconnect).unwrap();
            };
            let mut platform = Decoder;
            let (end, ()) =
                tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut platform, initial, commands, acks), exchange) })
                    .await
                    .unwrap();
            assert!(end.local_stop);
        }
    }

    #[tokio::test]
    async fn professional_request_is_capped_and_only_a_confirmed_selection_is_remembered() {
        struct Observer(mpsc::UnboundedSender<(StreamSettings, Option<VideoScenario>, bool)>, Arc<std::sync::atomic::AtomicI64>);
        impl ViewerPlatform for Observer {
            fn session_capabilities(&self) -> &[SessionCapability] {
                &[SessionCapability::QualityPreset]
            }
            fn video_capabilities(&self) -> ViewerVideoCapabilities {
                ViewerVideoCapabilities {
                    main10_pq: true,
                    display_refresh_hz: Some(self.1.load(std::sync::atomic::Ordering::Relaxed)),
                    decoders: vec![
                        DecoderCapability { codec: VideoCodec::H264, maximum_frame_rate: 60, maximum_megabits: 100 },
                        DecoderCapability { codec: VideoCodec::Hevc, maximum_frame_rate: 60, maximum_megabits: 100 },
                    ],
                }
            }
            fn video(&mut self, _: VideoPacket) -> Result<()> {
                unreachable!()
            }
            fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
                unreachable!()
            }
            fn quality_selection(&mut self, settings: StreamSettings, scenario: Option<VideoScenario>, applied: bool) {
                self.0.send((settings, scenario, applied)).unwrap();
            }
            fn event(&mut self, _: ViewerEvent) {}
        }

        for (modern, restore) in [(false, false), (true, false), (true, true)] {
            let (left, right) = tokio::io::duplex(8192);
            let (host, mut requests) = peer::spawn(left, PeerConfig::default());
            let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
            let (input, commands) = mpsc::unbounded_channel();
            let (_decoder, acks) = mpsc::unbounded_channel();
            let (notices, mut outcomes) = mpsc::unbounded_channel();
            let refresh = Arc::new(std::sync::atomic::AtomicI64::new(120));
            let mut platform = Observer(notices, refresh.clone());
            let initial = StreamSettings::new(1920, 30, 8);
            let ceiling = StreamSettings::new(2560, 60, 20);
            let exchange = async {
                let mut hello = serde_json::json!({
                    "version":1,"name":"synthetic","width":1920,"height":1080,"settings":initial,
                    "canControl":false,"liveSettings":true
                });
                if modern {
                    hello["capabilityNegotiationV1"] = true.into();
                    hello["hevcVideoV1"] = true.into();
                    hello["extendedVideoSettings"] = true.into();
                    hello["highRefreshVideoSettings"] = true.into();
                    hello["higherFrameRateVideoV1"] = true.into();
                    hello["maximumVideoSettings"] = serde_json::to_value(ceiling).unwrap();
                    hello["main10EncodeColorV1"] = serde_json::to_value(crate::messages::VideoColorProfile::main10_pq()).unwrap();
                }
                host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
                let receive = |message: Message| message.read_json::<StreamSettingsRequest>().unwrap();
                let reply = |request: StreamSettingsRequest, settings, error: Option<&str>| {
                    host.send(
                        &Message::json(
                            MessageKind::StreamSettingsResult,
                            &serde_json::json!({
                                "id":request.id,"state":{"width":1920,"height":1080,"settings":settings},
                                "codec":request.codec,"error":error
                            }),
                        )
                        .unwrap(),
                    )
                    .unwrap();
                };
                if modern {
                    let offer = next(&mut requests).await;
                    let mut caps = SessionCapabilities::host(true, &[SessionCapability::QualityPreset]);
                    host.send(&caps.receive(&offer.payload).unwrap().unwrap()).unwrap();
                    let baseline = receive(next(&mut requests).await);
                    assert!(serde_json::to_value(&baseline).unwrap().get("presetID").is_none());
                    let initial_settings = baseline.settings;
                    reply(baseline, initial_settings, None);
                    if restore {
                        let named = receive(next(&mut requests).await);
                        assert_eq!(serde_json::to_value(&named).unwrap()["presetID"], "clearOffice");
                        assert_eq!(named.settings, initial_settings);
                        reply(named, initial_settings, None);
                    }
                }
                input.send(ViewerCommand::VideoScenario(VideoScenario::DesignGradient)).unwrap();
                let gradient = receive(next(&mut requests).await);
                assert_eq!(serde_json::to_value(&gradient).unwrap()["presetID"].as_str(), modern.then_some("designGradient"));
                assert_eq!(gradient.codec, modern.then_some(VideoCodec::Hevc));
                assert_eq!(gradient.main10_decode_color_v1.is_some(), modern);
                assert_eq!(gradient.chroma_subsampling, None);
                let applied = if modern { ceiling } else { StreamSettings::new(3840, 30, 12) };
                assert_eq!(gradient.settings, applied);
                reply(gradient, applied, None);
                assert_eq!(outcomes.recv().await, Some((initial, Some(VideoScenario::DesignGradient), true)));

                refresh.store(30, std::sync::atomic::Ordering::Relaxed);
                input.send(ViewerCommand::VideoScenario(VideoScenario::HighRefresh)).unwrap();
                let motion = receive(next(&mut requests).await);
                assert_eq!(motion.settings, if modern { StreamSettings::new(1920, 30, 20) } else { StreamSettings::new(1920, 30, 12) });
                assert!(motion.main10_decode_color_v1.is_none());
                reply(motion, applied, Some("synthetic encoder refusal"));
                assert_eq!(outcomes.recv().await, Some((initial, Some(VideoScenario::DesignGradient), false)));

                let custom = StreamSettings::new(1280, 30, 4);
                input.send(ViewerCommand::SessionQuality { settings: custom, preset: None }).unwrap();
                let requested = receive(next(&mut requests).await);
                let applied_custom = requested.settings;
                reply(requested, applied_custom, None);
                assert_eq!(outcomes.recv().await, Some((custom, None, true)));
                input.send(ViewerCommand::Quality(initial)).unwrap();
                let rejected = receive(next(&mut requests).await);
                reply(rejected, applied_custom, Some("synthetic refusal"));
                assert_eq!(outcomes.recv().await, Some((custom, None, false)));

                input.send(ViewerCommand::VideoScenario(VideoScenario::ClearOffice)).unwrap();
                let office = receive(next(&mut requests).await);
                assert!(office.main10_decode_color_v1.is_none());
                input.send(ViewerCommand::Disconnect).unwrap();
                // The office request intentionally never receives a result.
            };
            let attempt = Attempt::new(initial, commands).with_confirmed_quality(initial, restore.then_some(VideoScenario::ClearOffice));
            let (end, ()) =
                tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run_attempt(viewer, incoming, &mut platform, attempt, acks), exchange) })
                    .await
                    .unwrap();
            assert!(end.local_stop);
            assert!(outcomes.try_recv().is_err());
        }
    }

    #[tokio::test]
    async fn an_unknown_profile_is_retried_once_and_playback_and_manual_changes_continue_in_h264() {
        check_named_codec_fallback(VideoCodec::Hevc, false).await;
    }

    #[tokio::test]
    async fn a_decoder_failure_requests_h264_and_preserves_manual_quality() {
        check_named_codec_fallback(VideoCodec::Hevc, true).await;
    }

    #[tokio::test]
    async fn av1_reconnect_renegotiates_and_decode_failure_falls_back() {
        for _ in 0..2 {
            check_named_codec_fallback(VideoCodec::Av1, true).await;
        }
    }

    async fn check_named_codec_fallback(codec: VideoCodec, decoder_failure: bool) {
        struct ReceivingViewer(mpsc::UnboundedSender<VideoCodec>, VideoCodec);
        impl ViewerPlatform for ReceivingViewer {
            fn video_capabilities(&self) -> ViewerVideoCapabilities {
                let mut caps = ViewerVideoCapabilities::default();
                caps.decoders.push(DecoderCapability { codec: self.1, maximum_megabits: 100, maximum_frame_rate: 60 });
                caps
            }
            fn video(&mut self, packet: VideoPacket) -> Result<()> {
                self.0.send(packet.codec).unwrap();
                Ok(())
            }
            fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
                unreachable!()
            }
            fn event(&mut self, _: ViewerEvent) {}
        }
        let (client, server) = tokio::io::duplex(4096);
        let (viewer, incoming) = peer::spawn(client, PeerConfig::default());
        let (host, mut requests) = peer::spawn(server, PeerConfig::default());
        let (control, commands) = mpsc::unbounded_channel();
        let (acks, receivers) = mpsc::unbounded_channel();
        let (pictures, mut decoded) = mpsc::unbounded_channel();
        let mut platform = ReceivingViewer(pictures, codec);
        let desired = StreamSettings::new(3840, 60, 30);
        let limit = StreamSettings::new(1920, 30, 12);
        let reply = |id: Uuid, codec: &str, settings| {
            Message::json(
                MessageKind::StreamSettingsResult,
                &serde_json::json!({
                    "id":id,"codec":codec,"state":{"settings":settings,"width":640,"height":360}
                }),
            )
            .unwrap()
        };
        let exchange = async {
            let hello = serde_json::json!({"version":1,"name":"host","width":640,"height":360,
                "settings":limit,"maximumVideoSettings":limit,"canControl":false,
                "hevcVideoV1":codec == VideoCodec::Hevc,"av1VideoV1":codec == VideoCodec::Av1,"liveSettings":true,"initialStreamNegotiationV1":true,
                "extendedVideoSettings":true,"highRefreshVideoSettings":true});
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            let initial: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
            assert_eq!((initial.codec, initial.settings), (Some(codec), limit));
            control.send(ViewerCommand::Quality(StreamSettings::new(1280, 60, 30))).unwrap();
            if decoder_failure {
                if codec == VideoCodec::Av1 {
                    let data = include_bytes!("../../../android/app/src/main/res/raw/viewer_av1_probe.obu");
                    let mut assembler = crate::video::FrameAssembler::new(codec);
                    let mut frame = assembler.assemble(data).unwrap().unwrap();
                    // Damage the coded picture while retaining the OBU envelope, as a
                    // decoder failure happens after a packet has passed wire validation.
                    frame.avcc[6..].fill(0);
                    let packet = VideoPacket::from_encoded(1, frame);
                    host.send(&Message::new(MessageKind::Video, packet.encode().unwrap())).unwrap();
                    assert_eq!(decoded.recv().await, Some(codec));
                }
                let failure = if codec == VideoCodec::Av1 { DecodeReceipt::Av1Failed } else { DecodeReceipt::HevcFailed };
                acks.send(failure).unwrap();
            } else {
                host.send(&reply(initial.id, "future-profile", limit)).unwrap();
            }
            let fallback: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
            assert_eq!(fallback.codec, Some(VideoCodec::H264));
            assert_ne!(initial.id, fallback.id);
            // A result for the retired ID must not cancel the H.264 request.
            host.send(&reply(initial.id, "future-profile", limit)).unwrap();
            host.send(&reply(fallback.id, "h264", fallback.settings)).unwrap();
            let packet =
                VideoPacket::h264(1, EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67], pps: vec![0x68], avcc: vec![0, 0, 0, 1, 0x65] });
            host.send(&Message::new(MessageKind::Video, packet.encode().unwrap())).unwrap();
            assert_eq!(decoded.recv().await, Some(VideoCodec::H264));
            let manual = StreamSettings::new(1920, 15, 8);
            control.send(ViewerCommand::Quality(manual)).unwrap();
            loop {
                let request: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
                assert_eq!(request.codec, None);
                if request.settings == manual {
                    break;
                }
                // A click racing the first fallback reply can be queued until its acknowledgement.
                assert_eq!(request.settings, StreamSettings::new(1280, 30, 12));
                host.send(&reply(request.id, "h264", request.settings)).unwrap();
            }
            control.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) =
            tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut platform, desired, commands, receivers), exchange) })
                .await
                .unwrap();
        assert!(end.local_stop);
    }

    struct Observer(mpsc::UnboundedSender<ViewerEvent>, bool);
    impl ViewerPlatform for Observer {
        fn session_capabilities(&self) -> &[SessionCapability] {
            &[SessionCapability::QualityPreset, SessionCapability::InputBlockNotice]
        }
        fn tracks_tool_replies(&self) -> bool {
            self.1
        }
        fn video(&mut self, _: VideoPacket) -> Result<()> {
            unreachable!()
        }
        fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
            unreachable!()
        }
        fn event(&mut self, event: ViewerEvent) {
            self.0.send(event).unwrap();
        }
    }

    #[tokio::test]
    async fn unknown_block_reason_is_ignored_before_a_known_notice_on_the_same_connection() {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut requests) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let mut observer = Observer(notices, true);
        let quality = StreamSettings::new(1920, 30, 8);
        let exchange = async {
            let hello = serde_json::json!({"version":1,"name":"host","width":1280,"height":720,"settings":quality,"canControl":true,
                "capabilityNegotiationV1":true,"controlStatusUpdates":true});
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            assert!(matches!(events.recv().await.unwrap(), ViewerEvent::Connected { .. }));
            let offer = next(&mut requests).await;
            assert_eq!(offer.kind, MessageKind::CapabilityOffer);
            let mut caps = SessionCapabilities::host(true, &[SessionCapability::InputBlockNotice]);
            host.send(&caps.receive(&offer.payload).unwrap().unwrap()).unwrap();
            for reason in [255, 1] {
                host.send(&Message::new(MessageKind::InputBlockNotice, vec![reason])).unwrap();
                host.send(&Message::json(MessageKind::ControlStatus, &ControlStatus { can_control: true, managed_idle_locked: None }).unwrap()).unwrap();
                let mut count = 0;
                loop {
                    match events.recv().await.unwrap() {
                        ViewerEvent::Control(true) => break,
                        ViewerEvent::InputBlockedByElevatedWindow => count += 1,
                        _ => {}
                    }
                }
                assert_eq!(count, usize::from(reason == 1));
            }
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
            .await
            .unwrap();
    }

    #[tokio::test]
    async fn preset_selection_sends_explicit_settings_and_a_negotiated_tag() {
        for negotiated in [false, true] {
            let (left, right) = tokio::io::duplex(8192);
            let (host, mut requests) = peer::spawn(left, PeerConfig::default());
            let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
            let (input, commands) = mpsc::unbounded_channel();
            let (_decoder, acks) = mpsc::unbounded_channel();
            let (notices, mut events) = mpsc::unbounded_channel();
            let mut observer = Observer(notices, true);
            let quality = StreamSettings::new(1920, 30, 8);
            let preset = StreamSettings::new(1280, 30, 3);
            let exchange = async {
                let hello = serde_json::json!({
                    "version": 1, "name": "host", "width": 1280, "height": 720,
                    "settings": quality, "canControl": true, "liveSettings": true,
                    "capabilityNegotiationV1": negotiated, "controlStatusUpdates": true
                });
                host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
                assert!(matches!(events.recv().await.unwrap(), ViewerEvent::Connected { .. }));
                if negotiated {
                    let offer = next(&mut requests).await;
                    assert_eq!(offer.kind, MessageKind::CapabilityOffer);
                    let mut caps = SessionCapabilities::host(true, &[SessionCapability::QualityPreset]);
                    host.send(&caps.receive(&offer.payload).unwrap().unwrap()).unwrap();
                    host.send(&Message::json(MessageKind::ControlStatus, &ControlStatus { can_control: true, managed_idle_locked: None }).unwrap()).unwrap();
                    while !matches!(events.recv().await.unwrap(), ViewerEvent::Control(true)) {}
                }
                input.send(ViewerCommand::QualityPreset(preset, "dataSaver".into())).unwrap();
                loop {
                    let request = next(&mut requests).await;
                    if request.kind == MessageKind::StreamSettingsRequest {
                        let json: serde_json::Value = request.read_json().unwrap();
                        assert_eq!(json["settings"], serde_json::to_value(preset).unwrap());
                        assert_eq!(json["presetID"].as_str(), negotiated.then_some("dataSaver"));
                        break;
                    }
                }
                input.send(ViewerCommand::Disconnect).unwrap();
            };
            tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
                .await
                .unwrap();
        }
    }

    #[tokio::test]
    async fn system_actions_are_sent_only_when_advertised() {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let mut observer = Observer(notices, true);
        let quality = StreamSettings::new(1920, 30, 8);
        let exchange = async {
            let hello = serde_json::json!({
                "version": 1, "name": "host", "width": 1280, "height": 720,
                "settings": quality, "canControl": true, "desktopActionsV1": true, "lockScreenActionV1": true
            });
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            assert!(matches!(
                events.recv().await.unwrap(),
                ViewerEvent::Connected { lock_screen_action: true, restart_system: false, shut_down_system: false, .. }
            ));
            input.send(ViewerCommand::DesktopAction(RemoteDesktopAction::RestartSystem)).unwrap();
            input.send(ViewerCommand::DesktopAction(RemoteDesktopAction::ShutDownSystem)).unwrap();
            input.send(ViewerCommand::DesktopAction(RemoteDesktopAction::LockScreen)).unwrap();
            let request: DesktopActionRequest = next(&mut from_viewer).await.read_json().unwrap();
            assert_eq!(request.action, RemoteDesktopAction::LockScreen);
            let response = DesktopActionResult::new(request.id, None);
            host.send(&Message::json(MessageKind::DesktopActionResult, &response).unwrap()).unwrap();
            loop {
                if let ViewerEvent::DesktopAction(result) = events.recv().await.unwrap()
                    && result.id == request.id
                {
                    assert_eq!(result.power_outcome(), Some(DesktopPowerOutcome::Unconfirmed));
                    break;
                }
            }
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) =
            tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
                .await
                .unwrap();
        assert!(end.local_stop);
    }

    #[tokio::test]
    async fn show_desktop_requires_its_own_host_capability() {
        for (platform, supported) in [(None, false), (Some("windows"), true)] {
            let (left, right) = tokio::io::duplex(8192);
            let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
            let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
            let (input, commands) = mpsc::unbounded_channel();
            let (_decoder, acks) = mpsc::unbounded_channel();
            let (notices, mut events) = mpsc::unbounded_channel();
            let mut observer = Observer(notices, true);
            let quality = StreamSettings::new(1920, 30, 8);
            let exchange = async {
                let mut hello = serde_json::json!({
                    "version": 1, "name": "host", "width": 1280, "height": 720,
                    "settings": quality, "canControl": true, "desktopActionsV1": true
                });
                if let Some(platform) = platform {
                    hello["hostPlatform"] = platform.into();
                    hello["showDesktopV1"] = supported.into();
                }
                host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
                let ViewerEvent::Connected { desktop_actions, show_desktop, host_platform, .. } = events.recv().await.unwrap() else {
                    panic!("expected a connected viewer");
                };
                assert!(desktop_actions);
                assert_eq!(show_desktop, supported);
                assert_eq!(host_platform.as_deref(), platform);
                input.send(ViewerCommand::DesktopAction(RemoteDesktopAction::ShowDesktop)).unwrap();
                if supported {
                    let desktop: DesktopActionRequest = next(&mut from_viewer).await.read_json().unwrap();
                    assert_eq!(desktop.action, RemoteDesktopAction::ShowDesktop);
                    let reply = DesktopActionResult::new(desktop.id, None);
                    host.send(&Message::json(MessageKind::DesktopActionResult, &reply).unwrap()).unwrap();
                }
                loop {
                    if let ViewerEvent::DesktopAction(result) = events.recv().await.unwrap() {
                        assert_eq!(result.error.is_none(), supported);
                        break;
                    }
                }
                input.send(ViewerCommand::DesktopAction(RemoteDesktopAction::MissionControl)).unwrap();
                let windows: DesktopActionRequest = next(&mut from_viewer).await.read_json().unwrap();
                assert_eq!(windows.action, RemoteDesktopAction::MissionControl);
                input.send(ViewerCommand::Disconnect).unwrap();
            };
            let (end, ()) =
                tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
                    .await
                    .unwrap();
            assert!(end.local_stop);
        }
    }

    #[tokio::test]
    async fn a_viewer_without_reply_tracking_can_send_continuous_ime_text() {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let mut observer = Observer(notices, false);
        let quality = StreamSettings::new(1920, 30, 8);
        let exchange = async {
            let hello = serde_json::json!({
                "version": 1, "name": "synthetic", "width": 1280, "height": 720,
                "settings": quality, "canControl": true, "typeTextV1": true
            });
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            assert!(matches!(events.recv().await.unwrap(), ViewerEvent::Connected { .. }));
            for text in ["甲", "乙"] {
                input.send(ViewerCommand::TypeText { text: text.into(), submit_return: false }).unwrap();
            }
            for text in ["甲", "乙"] {
                let request: TypeTextRequest = next(&mut from_viewer).await.read_json().unwrap();
                assert_eq!(request.text, text);
            }
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) =
            tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
                .await
                .unwrap();
        assert!(end.local_stop);
    }

    #[tokio::test(start_paused = true)]
    async fn tool_receipts_match_the_active_request_and_revocation_stops_new_commands() {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig { heartbeat: Duration::from_millis(10), ..PeerConfig::default() });
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let mut observer = Observer(notices, true);
        let quality = StreamSettings::new(1920, 30, 8);
        let exchange = async {
            let hello = serde_json::json!({
                "version": 1, "name": "synthetic", "width": 1280, "height": 720,
                "settings": quality, "canControl": true, "controlStatusUpdates": true,
                "desktopActionsV1": true, "restartSystemV1": true, "typeTextV1": true
            });
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            assert!(matches!(events.recv().await.unwrap(), ViewerEvent::Connected { .. }));
            assert_eq!(next(&mut from_viewer).await.kind, MessageKind::ControlStatus);
            input.send(ViewerCommand::TypeText { text: "AZ".into(), submit_return: false }).unwrap();
            let typed: TypeTextRequest = next(&mut from_viewer).await.read_json().unwrap();
            input.send(ViewerCommand::CancelTypeText).unwrap();
            let cancel: TypeTextRequest = next(&mut from_viewer).await.read_json().unwrap();
            assert_eq!(cancel, TypeTextRequest::cancel(typed.id));

            let mut receipt = TypeTextResult { id: Uuid::new_v4(), typed_count: 0, cancelled: false, error: None };
            host.send(&Message::json(MessageKind::TypeTextResult, &receipt).unwrap()).unwrap();
            receipt.id = typed.id;
            receipt.cancelled = true;
            receipt.typed_count = 1;
            host.send(&Message::json(MessageKind::TypeTextResult, &receipt).unwrap()).unwrap();
            loop {
                if let ViewerEvent::TypeTextResult(result) = events.recv().await.unwrap() {
                    assert_eq!(result, receipt);
                    break;
                }
            }

            host.send(&Message::json(MessageKind::ControlStatus, &ControlStatus { can_control: false, managed_idle_locked: None }).unwrap()).unwrap();
            loop {
                if let ViewerEvent::Control(can_control) = events.recv().await.unwrap() {
                    assert!(!can_control);
                    break;
                }
            }
            // Allow a heartbeat result to queue before the local action rejection.
            tokio::time::sleep(Duration::from_millis(20)).await;
            input.send(ViewerCommand::DesktopAction(RemoteDesktopAction::RestartSystem)).unwrap();
            loop {
                if let ViewerEvent::DesktopAction(result) = events.recv().await.unwrap() {
                    assert_eq!(result.power_outcome(), Some(DesktopPowerOutcome::Denied));
                    break;
                }
            }
            assert!(tokio::time::timeout(Duration::from_millis(100), next(&mut from_viewer)).await.is_err());
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) =
            tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
                .await
                .unwrap();
        assert!(end.local_stop);
    }

    #[tokio::test]
    async fn pointer_capabilities_are_independent_and_sequence_numbers_follow_wire_order() {
        use crate::messages::{InputKind, ScrollPhase};
        for (supported, gestures) in [(false, false), (false, true), (true, false), (true, true)] {
            let (left, right) = tokio::io::duplex(8192);
            let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
            let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
            let (input, commands) = mpsc::unbounded_channel();
            let (_decoder, acks) = mpsc::unbounded_channel();
            let (notices, mut events) = mpsc::unbounded_channel();
            let mut observer = Observer(notices, true);
            let quality = StreamSettings::new(1920, 30, 8);
            let exchange = async {
                let mut hello = serde_json::json!({"version":1,"name":"host","width":1280,"height":720,"settings":quality,"canControl":true});
                if supported {
                    hello["relativeMouseV1"] = serde_json::Value::Bool(true);
                }
                if gestures {
                    hello["trackpadGesturesV1"] = serde_json::Value::Bool(true);
                }
                host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
                assert!(
                    matches!(events.recv().await.unwrap(), ViewerEvent::Connected{relative_mouse,trackpad_gestures,..} if relative_mouse==supported && trackpad_gestures==gestures)
                );
                let mut relative = RemoteInput::new(InputKind::Move).at_current_pointer();
                relative.pointer_delta_x = Some(3.0);
                relative.pointer_delta_y = Some(-4.0);
                input.send(ViewerCommand::Input(relative)).unwrap();
                input.send(ViewerCommand::ReleaseInput).unwrap();
                input.send(ViewerCommand::Input(RemoteInput::new(InputKind::Down))).unwrap();
                if supported {
                    let movement: RemoteInput = next(&mut from_viewer).await.read_json().unwrap();
                    assert_eq!((movement.pointer_sequence, movement.relative_mouse), (Some(1), Some(true)));
                }
                assert_eq!(next(&mut from_viewer).await.kind, MessageKind::ReleaseInput);
                let absolute: RemoteInput = next(&mut from_viewer).await.read_json().unwrap();
                assert_eq!((absolute.kind, absolute.relative_mouse, absolute.pointer_sequence), (InputKind::Down, None, Some(if supported { 2 } else { 1 })));
                input.send(ViewerCommand::Input(RemoteInput::new(InputKind::SmartMagnify))).unwrap();
                let mut scroll = RemoteInput::new(InputKind::Scroll);
                scroll.delta_y = -0.75;
                scroll.scroll_phase = Some(ScrollPhase::Changed);
                input.send(ViewerCommand::Input(scroll)).unwrap();
                if gestures {
                    let smart: RemoteInput = next(&mut from_viewer).await.read_json().unwrap();
                    assert_eq!(smart.kind, InputKind::SmartMagnify);
                }
                let scroll: RemoteInput = next(&mut from_viewer).await.read_json().unwrap();
                assert_eq!((scroll.kind, scroll.delta_y, scroll.scroll_phase), (InputKind::Scroll, -0.75, Some(ScrollPhase::Changed)));
                input.send(ViewerCommand::Disconnect).unwrap();
            };
            let (end, ()) =
                tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
                    .await
                    .unwrap();
            assert!(end.local_stop);
        }
    }

    #[tokio::test(start_paused = true)]
    async fn cancelled_and_expired_input_status_cannot_be_assigned_to_a_later_press() {
        let (left, right) = tokio::io::duplex(64 * 1024);
        let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
        host.order_input_echoes(MessageKind::Ping);
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let mut observer = Observer(notices, true);
        let quality = StreamSettings::new(1920, 30, 8);
        let session = run(viewer, incoming, &mut observer, quality, commands, acks);
        let exchange = async {
            let hello = serde_json::json!({"version":1,"name":"host","width":1280,"height":720,"settings":quality,"canControl":true,"inputActions":true});
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            assert!(matches!(events.recv().await.unwrap(), ViewerEvent::Connected { input_actions: true, .. }));
            let press = || input.send(ViewerCommand::Input(crate::messages::InputAction::ToggleCapsLock.remote_input())).unwrap();
            let status = |text: &str| {
                let feedback = InputFeedback { message: text.into(), caps_locked: true };
                host.send(&Message::json(MessageKind::InputStatus, &feedback).unwrap()).unwrap();
                feedback
            };
            for expire in [false, true] {
                press();
                assert_eq!(next(&mut from_viewer).await.kind, MessageKind::Input);
                press();
                input.send(ViewerCommand::RequestClipboard).unwrap();
                assert_eq!(next(&mut from_viewer).await.kind, MessageKind::RequestClipboard, "the second action waits for feedback");
                if expire {
                    tokio::time::advance(INPUT_REPLY_TIMEOUT).await;
                    loop {
                        match events.recv().await.unwrap() {
                            ViewerEvent::InputActionTimeout => break,
                            ViewerEvent::RoundTrip(_) => {}
                            other => panic!("expected input timeout, got {other:?}"),
                        }
                    }
                } else {
                    input.send(ViewerCommand::ReleaseInput).unwrap();
                }
                assert_eq!(next(&mut from_viewer).await.kind, MessageKind::ReleaseInput);
                let fence = next(&mut from_viewer).await;
                assert_eq!(fence.kind, MessageKind::Ping);
                press();
                assert_eq!(next(&mut from_viewer).await.kind, MessageKind::Input);
                if expire {
                    host.send(&Message::new(MessageKind::Pong, input_echo(1).to_vec())).unwrap();
                }
                status("过期");
                host.send(&Message::new(MessageKind::Pong, fence.payload)).unwrap();
                let current = status("当前");
                loop {
                    match events.recv().await.unwrap() {
                        ViewerEvent::InputStatus(actual) => {
                            assert_eq!(actual, current);
                            break;
                        }
                        ViewerEvent::RoundTrip(_) => {}
                        other => panic!("unexpected input feedback: {other:?}"),
                    }
                }
            }
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) = tokio::time::timeout(Duration::from_secs(20), async { tokio::join!(session, exchange) }).await.unwrap();
        assert!(end.local_stop);
    }

    #[tokio::test(start_paused = true)]
    async fn pause_and_resume_require_a_matching_reply_even_while_heartbeats_continue() {
        for missing in [Some(true), Some(false), None] {
            let (left, right) = tokio::io::duplex(8192);
            let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
            let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
            let (input, commands) = mpsc::unbounded_channel();
            let (_decoder, acks) = mpsc::unbounded_channel();
            let (notices, mut events) = mpsc::unbounded_channel();
            let mut observer = Observer(notices, true);
            let quality = StreamSettings::new(1920, 30, 8);
            let session = run(viewer, incoming, &mut observer, quality, commands, acks);
            let exchange = async {
                let hello = serde_json::json!({"version":1,"name":"host","width":1280,"height":720,"settings":quality,"canControl":true,"sessionPause":true});
                host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
                assert!(matches!(events.recv().await.unwrap(), ViewerEvent::Connected { session_pause: true, .. }));
                let press = || input.send(ViewerCommand::Input(RemoteInput::new(crate::messages::InputKind::KeyDown))).unwrap();
                for paused in [true, false] {
                    input.send(ViewerCommand::Pause(paused)).unwrap();
                    let message = next(&mut from_viewer).await;
                    assert_eq!(message.kind, MessageKind::SessionPauseRequest);
                    let request: SessionPauseRequest = message.read_json().unwrap();
                    assert_eq!(request.paused, paused);
                    let wrong = missing == Some(paused);
                    let result = SessionPauseResult { id: if wrong { Uuid::new_v4() } else { request.id }, paused, error: None };
                    host.send(&Message::json(MessageKind::SessionPauseResult, &result).unwrap()).unwrap();
                    if wrong {
                        tokio::time::sleep(PAUSE_REPLY_TIMEOUT - Duration::from_secs(1)).await;
                        press();
                        input.send(ViewerCommand::Pause(!paused)).unwrap();
                        input.send(ViewerCommand::ReleaseInput).unwrap();
                        assert_eq!(next(&mut from_viewer).await.kind, MessageKind::ReleaseInput);
                        return;
                    }
                    while !matches!(events.recv().await.unwrap(), ViewerEvent::Paused { paused: current, error: None } if current == paused) {}
                }
                tokio::time::sleep(PAUSE_REPLY_TIMEOUT + Duration::from_secs(1)).await;
                press();
                assert_eq!(next(&mut from_viewer).await.kind, MessageKind::Input);
                input.send(ViewerCommand::Disconnect).unwrap();
            };
            let (end, ()) = tokio::time::timeout(Duration::from_secs(25), async { tokio::join!(session, exchange) }).await.unwrap();
            if missing.is_some() {
                assert!(end.reason.contains("暂停或恢复画面超时"), "{}", end.reason);
                assert!(end.should_retry(true));
                assert!(!end.should_retry(false));
            } else {
                assert!(end.local_stop);
            }
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_display_timeout_keeps_the_session_and_ignores_the_late_result() {
        let (left, right) = tokio::io::duplex(64 * 1024);
        let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let mut observer = Observer(notices, true);
        let quality = StreamSettings::new(1920, 30, 8);
        let session = run(viewer, incoming, &mut observer, quality, commands, acks);
        let exchange = async {
            let screens = vec![RemoteDisplayInfo::new(1, "主屏", 1280, 720, true), RemoteDisplayInfo::new(2, "副屏", 720, 1280, false)];
            let hello = serde_json::json!({"version":1,"name":"host","width":1280,"height":720,"settings":quality,
                "canControl":true,"displaySwitchingV1":true,"inputActions":true});
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            assert_eq!(DisplayControl::read(&next(&mut from_viewer).await).unwrap(), DisplayControl::Subscribe);
            let updated = DisplayControl::State {
                displays: screens.clone(),
                selected: 1,
                video_state: Some(VideoStreamState { canvas_generation: None, canvas_binding: None, settings: quality, width: 1280, height: 720 }),
            }
            .message()
            .unwrap();
            host.send(&updated).unwrap();
            while !matches!(events.recv().await.unwrap(), ViewerEvent::Displays { selected: Some(1), revision: 0, .. }) {}
            host.send(&updated).unwrap();
            while !matches!(events.recv().await.unwrap(), ViewerEvent::Displays { selected: Some(1), revision: 1, .. }) {}
            input.send(ViewerCommand::SelectDisplay(2)).unwrap();
            assert_eq!(next(&mut from_viewer).await.kind, MessageKind::ReleaseInput);
            let DisplayControl::Select { id, .. } = DisplayControl::read(&next(&mut from_viewer).await).unwrap() else { panic!("expected a display request") };
            while !matches!(events.recv().await.unwrap(), ViewerEvent::Displays { pending: Some(2), .. }) {}
            input.send(ViewerCommand::Input(crate::messages::InputAction::SwitchInputSource.remote_input())).unwrap();
            input.send(ViewerCommand::Input(RemoteInput::new(crate::messages::InputKind::KeyDown))).unwrap();
            input.send(ViewerCommand::RequestClipboard).unwrap();
            assert_eq!(next(&mut from_viewer).await.kind, MessageKind::RequestClipboard);
            tokio::time::advance(Duration::from_secs(15)).await;
            while !matches!(events.recv().await.unwrap(), ViewerEvent::Displays { selected: Some(1), pending: None, error: Some(_), .. }) {}
            host.send(
                &DisplayControl::Result {
                    id,
                    selected: 2,
                    displays: screens.clone(),
                    video_state: VideoStreamState { canvas_generation: None, canvas_binding: None, settings: quality, width: 720, height: 1280 },
                    error: None,
                }
                .message()
                .unwrap(),
            )
            .unwrap();
            host.send(&DisplayControl::State { displays: screens, selected: 1, video_state: None }.message().unwrap()).unwrap();
            loop {
                match events.recv().await.unwrap() {
                    ViewerEvent::Displays { selected: Some(1), revision: 1, .. } => break,
                    ViewerEvent::RoundTrip(_) => {}
                    unexpected => panic!("late display result changed the viewer: {unexpected:?}"),
                }
            }
            input.send(ViewerCommand::SelectDisplay(2)).unwrap();
            assert_eq!(next(&mut from_viewer).await.kind, MessageKind::ReleaseInput);
            let DisplayControl::Select { id: retry, .. } = DisplayControl::read(&next(&mut from_viewer).await).unwrap() else {
                panic!("expected a second request")
            };
            assert_ne!(id, retry);
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) = tokio::time::timeout(Duration::from_secs(40), async { tokio::join!(session, exchange) }).await.unwrap();
        assert!(end.local_stop);
    }

    #[tokio::test]
    async fn a_queued_host_ending_survives_a_concurrent_decoder_failure() {
        let (stream, _other) = tokio::io::duplex(4096);
        let (peer, _transport) = peer::spawn(stream, PeerConfig::default());
        let (events, incoming) = mpsc::channel(4);
        let quality = StreamSettings::new(1920, 30, 8);
        let hello = serde_json::json!({"version": 1, "name": "host", "width": 640, "height": 360,
            "settings": quality, "canControl": false, "sessionTerminationV1": true});
        let (_controls, commands) = mpsc::unbounded_channel();
        let (_decoder, acknowledgements) = mpsc::unbounded_channel();
        let termination = SessionTermination { operation: TerminationOperation::Ended, desktop: None };
        events.try_send(PeerEvent::Message(Message::json(MessageKind::Hello, &hello).unwrap())).unwrap();
        let packet =
            VideoPacket::h264(1, EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67], pps: vec![0x68], avcc: vec![0, 0, 0, 1, 0x65] });
        events.try_send(PeerEvent::Message(Message::new(MessageKind::Video, packet.encode().unwrap()))).unwrap();
        events.try_send(PeerEvent::Message(Message::json(MessageKind::SessionTermination, &termination).unwrap())).unwrap();

        #[derive(Default)]
        struct FailedDecoder(usize);
        impl ViewerPlatform for FailedDecoder {
            fn host_ended(&mut self) {
                self.0 += 1;
            }
            fn video(&mut self, _: VideoPacket) -> Result<()> {
                Err(DeskError::platform("解码已停止"))
            }
            fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
                unreachable!()
            }
            fn event(&mut self, _: ViewerEvent) {}
        }
        let mut decoder = FailedDecoder::default();
        let end = run(peer, incoming, &mut decoder, quality, commands, acknowledgements).await;
        assert_eq!(decoder.0, 1);
        assert!(end.host_ended);
        assert!(!end.retryable);
        assert_eq!(end.reason, HOST_ENDED_REASON);
    }

    #[tokio::test]
    async fn authenticated_audio_datagrams_and_reliable_frames_feed_the_same_requested_playback_epoch() {
        use crate::audio::{AudioControl, AudioEncoder, AudioState, INTERLEAVED_SAMPLES};
        use crate::audio_session::{PlaybackEvent, PlaybackWorker};
        use std::num::NonZeroU32;

        struct Output(Option<tokio::sync::oneshot::Sender<PlaybackWorker>>);
        impl ViewerPlatform for Output {
            fn supports_audio_playback(&self) -> bool {
                true
            }
            fn start_audio_playback(&mut self, _: NonZeroU32, paused: bool) -> Result<AudioPlayback> {
                let (handle, worker) = AudioPlayback::channel(paused);
                assert!(self.0.take().unwrap().send(worker).is_ok());
                Ok(handle)
            }
            fn event(&mut self, _: ViewerEvent) {}
            fn video(&mut self, _: VideoPacket) -> Result<()> {
                unreachable!()
            }
            fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
                unreachable!()
            }
        }

        let address = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        let mut path = DatagramPath::new(Some(address));
        let (left, right) = tokio::io::duplex(64 * 1024);
        let (host, mut messages) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (controls, queue) = mpsc::unbounded_channel();
        let (_decoder, acknowledgements) = mpsc::unbounded_channel();
        let (output, worker) = tokio::sync::oneshot::channel();
        let mut platform = Output(Some(output));
        let quality = StreamSettings::new(1920, 30, 8);
        let session = Attempt::new(quality, queue).with_datagrams(address).run(viewer, incoming, &mut platform, acknowledgements);
        let exchange = async {
            let hello = serde_json::json!({"version":1,"name":"host","width":640,"height":360,"settings":quality,"canControl":false,"remoteAudioV1":true,"mediaTransportV1":true});
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            let request = MediaControl::read(&next(&mut messages).await).unwrap();
            assert_eq!(request.datagram_audio, Some(true));
            let mut media = HostMedia::default();
            media.set_udp_available(true);
            let Some(HostMediaEvent::Send(mut offer)) = media.control(&request, false).unwrap().pop() else { panic!("expected offer") };
            offer.datagram_audio = Some(true);
            assert!(path.offer(&offer, true));
            host.send(&offer.message().unwrap()).unwrap();
            assert!(matches!(path.next().await, PathEvent::Verified));
            controls.send(ViewerCommand::RemoteAudio(true)).unwrap();
            let id = loop {
                let message = next(&mut messages).await;
                if message.kind == MessageKind::AudioControl {
                    let AudioControl::Request { request_id, enabled: true, .. } = AudioControl::read(&message).unwrap() else {
                        panic!("expected audio enable")
                    };
                    break request_id;
                }
            };
            let epoch = NonZeroU32::new(15).unwrap();
            let state = AudioState::Enabled { epoch, magic_cookie: None, redundant_opus: true, layout: crate::audio::AudioLayout::Stereo };
            host.send(&AudioControl::Status { request_id: Some(id), state }.message().unwrap()).unwrap();
            let mut worker = worker.await.unwrap();
            worker.events.send(PlaybackEvent::Ready).await.unwrap();
            let mut codec = AudioEncoder::new(epoch, true).unwrap();
            let earlier = AudioEncoder::new(NonZeroU32::new(14).unwrap(), false).unwrap().encode(&[0.0; INTERLEAVED_SAMPLES]).unwrap();
            assert!(path.send(earlier.datagram()));
            let first = codec.encode(&[0.0; INTERLEAVED_SAMPLES]).unwrap();
            assert!(path.send(first.datagram()));
            assert_eq!(worker.packets.recv().await.unwrap(), first);
            let next_frame = codec.encode(&[0.0; INTERLEAVED_SAMPLES]).unwrap();
            host.send(&next_frame.message()).unwrap();
            assert_eq!(worker.packets.recv().await.unwrap(), next_frame);
            assert!(path.send(vec![audio::DATAGRAM_KIND, 0]));
        };
        let (end, ()) = tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(session, exchange) }).await.unwrap();
        assert!(end.reason.contains("远端音频数据包长度无效"));
    }

    #[tokio::test]
    async fn the_viewer_repairs_a_missing_keyframe_fragment_and_falls_back_when_dtls_stops() {
        use crate::media::HostFrame;
        use crate::media::fragment::RepairCache;

        struct Output(mpsc::UnboundedSender<VideoPacket>);
        impl ViewerPlatform for Output {
            fn video(&mut self, _: VideoPacket) -> Result<()> {
                unreachable!()
            }
            fn media_video(&mut self, packet: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
                self.0.send(packet).unwrap();
                Ok(())
            }
            fn event(&mut self, _: ViewerEvent) {}
        }

        async fn feedback(path: &mut DatagramPath, kind: FeedbackKind, frame_id: u64) -> MediaFeedback {
            loop {
                let PathEvent::Record(4, bytes) = path.next().await else { panic!("the verified datagram path closed") };
                let feedback = MediaFeedback::decode(&bytes[1..]).unwrap();
                if feedback.kind == kind && feedback.header.frame_id == frame_id {
                    return feedback;
                }
            }
        }

        let address = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        let mut path = DatagramPath::new(Some(address));
        let (left, right) = tokio::io::duplex(64 * 1024);
        let (host, mut messages) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (commands, queue) = mpsc::unbounded_channel();
        let (decoder, acknowledgements) = mpsc::unbounded_channel();
        let (output, mut pictures) = mpsc::unbounded_channel();
        let mut platform = Output(output);
        let quality = StreamSettings::new(1920, 30, 8);
        let session = Attempt::new(quality, queue).with_datagrams(address).run(viewer, incoming, &mut platform, acknowledgements);
        let exchange = async {
            let hello =
                serde_json::json!({"version":1, "name":"host", "width":640, "height":360, "settings":quality, "canControl":false, "mediaTransportV1":true});
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            let request = MediaControl::read(&next(&mut messages).await).unwrap();
            assert_eq!(request.marked_repairs, Some(true));
            let mut media = HostMedia::default();
            media.set_udp_available(true);
            let Some(HostMediaEvent::Send(offer)) = media.control(&request, false).unwrap().pop() else { panic!("expected offer") };
            assert!(path.offer(&offer, true));
            host.send(&offer.message().unwrap()).unwrap();
            assert!(matches!(path.next().await, PathEvent::Verified));
            media.set_udp_verified(true);
            let prepare = MediaControl::read(&next(&mut messages).await).unwrap();
            assert_eq!(prepare.path.as_deref(), Some("udp"));
            media.control(&prepare, false).unwrap();
            let stream = media.preparing().unwrap();
            host.send(&media.prepared().unwrap().message().unwrap()).unwrap();
            let ready = MediaControl::read(&next(&mut messages).await).unwrap();
            media.control(&ready, false).unwrap();
            let mut avcc = 1500u32.to_be_bytes().to_vec();
            avcc.push(0x65);
            avcc.resize(1504, 7);
            let encoded = EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67], pps: vec![0x68], avcc };
            let HostFrame::Datagram(frame) = media.frame(3, encoded).unwrap() else { panic!("expected UDP IDR") };
            let now = Instant::now();
            let mut cache = RepairCache::new(stream);
            let parts = cache.insert(&frame, now, now + Duration::from_secs(2)).unwrap();
            assert_eq!(parts.len(), 2);
            let record = |kind: u8, index: usize| [vec![kind], parts[index].record()].concat();
            assert!(path.send(record(3, 1)));
            let missing = feedback(&mut path, FeedbackKind::Nack, 1).await;
            assert_eq!(missing.missing_ranges(), [crate::media::FragmentRange { first: 0, count: 1 }]);
            assert!(path.send(record(5, 0)));
            assert_eq!(feedback(&mut path, FeedbackKind::Reassembled, 1).await.header, frame.header);
            assert_eq!(pictures.recv().await.unwrap(), frame.packet);
            decoder.send(DecodeReceipt::Media(stream, 3)).unwrap();
            assert_eq!(feedback(&mut path, FeedbackKind::Decoded, 1).await.header, frame.header);
            let decoded_ready = MediaControl::read(&next(&mut messages).await).unwrap();
            assert_eq!(decoded_ready.operation, MediaOperation::DecodedReady);
            let Some(HostMediaEvent::Send(commit)) = media.control(&decoded_ready, false).unwrap().pop() else { panic!("expected commit") };
            host.send(&commit.message().unwrap()).unwrap();
            let committed = MediaControl::read(&next(&mut messages).await).unwrap();
            assert_eq!(committed.operation, MediaOperation::Committed);
            media.control(&committed, false).unwrap();
            let mut buffered = None;
            for sequence in 4..=12 {
                let delta = EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![0, 0, 0, 2, 0x41, sequence as u8] };
                let HostFrame::Datagram(source) = media.frame(sequence, delta).unwrap() else { panic!("expected UDP P frame") };
                let now = Instant::now();
                let parts = cache.insert(&source, now, now + Duration::from_secs(2)).unwrap();
                assert!(path.send([vec![3], parts[0].record()].concat()));
                cache.submitted(source.header, 0, now);
                assert_eq!(pictures.recv().await.unwrap(), source.packet);
                // This decoder produces the buffered picture only after receiving the following access unit.
                if let Some(previous) = buffered.replace(sequence) {
                    decoder.send(DecodeReceipt::Media(stream, previous)).unwrap();
                    let ack = feedback(&mut path, FeedbackKind::Decoded, source.header.frame_id - 1).await;
                    cache.feedback(&ack, Instant::now(), path.rtt());
                    assert_eq!(media.feedback(&ack), (1, vec![]));
                }
            }
            path.retire();
            let fallback = MediaControl::read(&next(&mut messages).await).unwrap();
            assert_eq!((fallback.operation, fallback.path.as_deref()), (MediaOperation::Prepare, Some("shared")));
            assert!(fallback.transport_epoch.unwrap() > stream.transport_epoch);
            commands.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) = tokio::time::timeout(Duration::from_secs(15), async { tokio::join!(session, exchange) }).await.unwrap();
        assert!(end.local_stop);
    }

    #[tokio::test]
    async fn a_refused_udp_transaction_releases_its_probe_while_reliable_video_continues() {
        let address = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        let (left, right) = tokio::io::duplex(64 * 1024);
        let (host, mut messages) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (commands, queue) = mpsc::unbounded_channel();
        let (_decoder, acknowledgements) = mpsc::unbounded_channel();
        let quality = StreamSettings::new(1920, 30, 8);
        let mut decoder = Decoder;
        let session = Attempt::new(quality, queue).with_datagrams(address).run(viewer, incoming, &mut decoder, acknowledgements);
        let exchange = async {
            let hello =
                serde_json::json!({"version":1, "name":"host", "width":640, "height":360, "settings":quality, "canControl":false, "mediaTransportV1":true});
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            let request = MediaControl::read(&next(&mut messages).await).unwrap();
            let mut media = HostMedia::default();
            media.set_udp_available(true);
            let Some(HostMediaEvent::Send(offer)) = media.control(&request, false).unwrap().pop() else { panic!("expected offer") };
            let mut path = DatagramPath::new(Some(address));
            assert!(path.offer(&offer, true));
            host.send(&offer.message().unwrap()).unwrap();
            assert!(matches!(path.next().await, PathEvent::Verified));
            let prepare = MediaControl::read(&next(&mut messages).await).unwrap();
            assert_eq!(prepare.path.as_deref(), Some("udp"));
            host.send(&MediaControl { operation: MediaOperation::Abort, switch_cause: None, ..prepare }.message().unwrap()).unwrap();
            let fallback = MediaControl::read(&next(&mut messages).await).unwrap();
            assert_eq!((fallback.operation, fallback.path.as_deref()), (MediaOperation::Prepare, Some("shared")));
            assert!(matches!(path.next().await, PathEvent::Lost));
            commands.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) = tokio::time::timeout(Duration::from_secs(6), async { tokio::join!(session, exchange) }).await.unwrap();
        assert!(end.local_stop);
    }

    #[tokio::test]
    async fn initial_cursor_negotiation_skips_the_post_commit_switch_and_falls_back_for_older_hosts() {
        #[derive(Default)]
        struct CursorDecoder {
            enabled_on: Option<MediaStreamId>,
        }
        impl ViewerPlatform for CursorDecoder {
            fn video(&mut self, _: VideoPacket) -> Result<()> {
                unreachable!()
            }
            fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
                Ok(())
            }
            fn event(&mut self, event: ViewerEvent) {
                if let ViewerEvent::Cursor(cursor) = event
                    && cursor.enabled
                {
                    self.enabled_on = cursor.committed_stream();
                }
            }
        }
        let original = StreamSettings::new(1920, 30, 8);
        let changed = StreamSettings::new(1280, 30, 6);
        for (supports_initial, desired, reject_initial) in [(true, original, false), (true, changed, false), (false, original, false), (true, changed, true)] {
            let (left, right) = tokio::io::duplex(16 * 1024);
            let (host, mut events) = peer::spawn(left, PeerConfig::default());
            let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
            let (commands, queue) = mpsc::unbounded_channel();
            let (decoder, acknowledgements) = mpsc::unbounded_channel();
            let mut platform = CursorDecoder::default();
            let exchange = async {
                let mut hello = serde_json::json!({"version":1,"name":"host","width":640,"height":360,"settings":original,
                    "canControl":true,"liveSettings":true,"extendedVideoSettings":true,"mediaTransportV1":true,"independentCursorV1":true,"initialStreamNegotiationV1":true});
                if supports_initial {
                    hello["initialCursorNegotiationV1"] = true.into();
                }
                host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
                let capabilities = MediaControl::read(&next(&mut events).await).unwrap();
                let first = next(&mut events).await;
                assert_eq!(first.kind, MessageKind::StreamSettingsRequest);
                let payload: serde_json::Value = first.read_json().unwrap();
                let settings: StreamSettingsRequest = first.read_json().unwrap();
                assert_eq!(settings.settings, desired);
                assert_eq!(payload.get("independentCursor").and_then(|value| value.as_bool()), supports_initial.then_some(true));
                assert_eq!(payload.get("cursorRequestID").is_some(), supports_initial);
                let cursor = Uuid::new_v4();
                if let Some(id) = settings.cursor_request_id.filter(|_| !reject_initial) {
                    // macOS can confirm the cursor mode before its initial settings reply.
                    host.send(&CursorControl::status(id, cursor, 1, true, None).message().unwrap()).unwrap();
                }
                let result = StreamSettingsResult {
                    id: settings.id,
                    state: VideoStreamState {
                        canvas_generation: None,
                        canvas_binding: None,
                        settings: if reject_initial { original } else { desired },
                        width: 640,
                        height: 360,
                    },
                    error: reject_initial.then(|| "settings unavailable".into()),
                    codec: None,
                    chroma_subsampling: None,
                    restarts_stream: Some(false),
                };
                host.send(&Message::json(MessageKind::StreamSettingsResult, &result).unwrap()).unwrap();
                let mut media = HostMedia::default();
                let Some(HostMediaEvent::Send(offer)) = media.control(&capabilities, false).unwrap().pop() else { panic!("expected offer") };
                host.send(&offer.message().unwrap()).unwrap();
                let prepare = MediaControl::read(&next(&mut events).await).unwrap();
                media.control(&prepare, false).unwrap();
                let stream = media.preparing().unwrap();
                if supports_initial && !reject_initial {
                    host.send(&CursorControl::binding(cursor, 1, true, stream).message().unwrap()).unwrap();
                }
                host.send(&media.prepared().unwrap().message().unwrap()).unwrap();
                let ready = MediaControl::read(&next(&mut events).await).unwrap();
                assert_eq!(media.control(&ready, false).unwrap(), vec![HostMediaEvent::ProduceKeyFrame]);
                let frame = EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67], pps: vec![0x68], avcc: vec![0, 0, 0, 1, 0x65] };
                let crate::media::HostFrame::Media(frame) = media.frame(1, frame).unwrap() else { panic!("expected shared IDR") };
                host.send(&frame).unwrap();
                assert_eq!(MediaFeedback::decode(&next(&mut events).await.payload).unwrap().kind, FeedbackKind::Reassembled);
                decoder.send(DecodeReceipt::Media(stream, 1)).unwrap();
                assert_eq!(MediaFeedback::decode(&next(&mut events).await.payload).unwrap().kind, FeedbackKind::Decoded);
                let decoded_ready = MediaControl::read(&next(&mut events).await).unwrap();
                let Some(HostMediaEvent::Send(commit)) = media.control(&decoded_ready, false).unwrap().pop() else { panic!("expected commit") };
                host.send(&commit.message().unwrap()).unwrap();
                assert_eq!(MediaControl::read(&next(&mut events).await).unwrap().operation, MediaOperation::Committed);
                if !supports_initial || reject_initial {
                    let separate = CursorControl::read(&next(&mut events).await).unwrap();
                    assert_eq!(separate.operation, CursorOperation::Request);
                    assert_ne!(separate.request_id, settings.cursor_request_id);
                }
                // Subsequent quality changes must never send another initial cursor selection.
                commands.send(ViewerCommand::Quality(StreamSettings::new(1280, 30, 5))).unwrap();
                let later = next(&mut events).await;
                assert_eq!(later.kind, MessageKind::StreamSettingsRequest);
                let later: StreamSettingsRequest = later.read_json().unwrap();
                assert_eq!((later.cursor_request_id, later.independent_cursor), (None, None));
                commands.send(ViewerCommand::Disconnect).unwrap();
                stream
            };
            let (end, stream) = tokio::time::timeout(Duration::from_secs(5), async {
                tokio::join!(run(viewer, incoming, &mut platform, desired, queue, acknowledgements), exchange)
            })
            .await
            .unwrap();
            assert!(end.local_stop);
            assert_eq!(platform.enabled_on, (supports_initial && !reject_initial).then_some(stream));
        }
    }

    #[tokio::test]
    async fn a_declined_quality_change_keeps_a_session_whose_canvas_came_with_the_display_list() {
        let (left, right) = tokio::io::duplex(64 * 1024);
        let (host, mut events) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (commands, queue) = mpsc::unbounded_channel();
        let (_decoder, acknowledgements) = mpsc::unbounded_channel();
        let quality = StreamSettings::new(1920, 30, 8);
        let mut platform = Decoder;
        let session = run(viewer, incoming, &mut platform, quality, queue, acknowledgements);
        let exchange = async {
            let hello = serde_json::json!({"version": 1, "name": "host", "width": 640, "height": 360, "settings": quality,
                "canControl": false, "liveSettings": true, "extendedVideoSettings": true, "displaySwitchingV1": true});
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            let current = VideoStreamState { canvas_generation: None, canvas_binding: None, settings: quality, width: 640, height: 360 };
            let canvas = VideoStreamState { canvas_generation: std::num::NonZeroU32::new(1), ..current };
            let displays = vec![RemoteDisplayInfo::new(1, "Main", 640, 360, true)];
            host.send(&DisplayControl::State { displays, selected: 1, video_state: Some(canvas) }.message().unwrap()).unwrap();
            for lower in [StreamSettings::new(1280, 30, 5), StreamSettings::new(1280, 30, 3)] {
                commands.send(ViewerCommand::Quality(lower)).unwrap();
                let request: StreamSettingsRequest = loop {
                    let message = next(&mut events).await;
                    if message.kind == MessageKind::StreamSettingsRequest {
                        break message.read_json().unwrap();
                    }
                };
                assert_eq!(request.settings, lower);
                // macOS answers a change it cannot take with the settings it kept and no canvas.
                let declined = StreamSettingsResult {
                    id: request.id,
                    state: current,
                    error: Some("busy".into()),
                    codec: None,
                    chroma_subsampling: None,
                    restarts_stream: Some(false),
                };
                host.send(&Message::json(MessageKind::StreamSettingsResult, &declined).unwrap()).unwrap();
            }
            commands.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) = tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(session, exchange) }).await.unwrap();
        assert!(end.local_stop);
    }

    #[tokio::test]
    async fn decode_window_is_opt_in_for_windows_desktop_viewing_a_mac() {
        for (platform, desktop) in [(Some("macos"), true), (Some("macos"), false), (Some("windows"), true), (None, true)] {
            let (left, right) = tokio::io::duplex(8192);
            let (host, mut messages) = peer::spawn(left, PeerConfig::default());
            let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
            let (commands, queue) = mpsc::unbounded_channel();
            let (_decoder, acknowledgements) = mpsc::unbounded_channel();
            let quality = StreamSettings::new(1920, 60, 12);
            let attempt = Attempt::new(quality, queue);
            let attempt = if desktop { attempt.with_confirmed_quality(quality, None) } else { attempt };
            let mut decoder = Decoder;
            let session = attempt.run(viewer, incoming, &mut decoder, acknowledgements);
            let exchange = async {
                let hello = serde_json::json!({"version":1, "name":"host", "width":640, "height":360, "settings":quality,
                    "canControl":false, "hostPlatform":platform, "mediaTransportV1":true, "extendedVideoSettings":true, "highRefreshVideoSettings":true});
                host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
                let message = next(&mut messages).await;
                let request = MediaControl::read(&message).unwrap();
                let expected = cfg!(windows) && desktop && platform == Some("macos");
                assert_eq!(request.dynamic_frame_window, Some(true));
                assert_eq!(request.decode_window_v1, expected.then_some(true));
                let json: serde_json::Value = message.read_json().unwrap();
                assert_eq!(json.get("decodeWindowV1").is_some(), expected);
                commands.send(ViewerCommand::Disconnect).unwrap();
            };
            let (end, ()) = tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(session, exchange) }).await.unwrap();
            assert!(end.local_stop);
        }
    }

    #[tokio::test]
    async fn delayed_legacy_decode_cannot_confirm_a_media_keyframe_reusing_its_sequence() {
        let (left, right) = tokio::io::duplex(64 * 1024);
        let (host, mut events) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (commands, queue) = mpsc::unbounded_channel();
        let (decoder, acknowledgements) = mpsc::unbounded_channel();
        let quality = StreamSettings::new(1920, 30, 8);
        let mut platform = Decoder;
        let session = run(viewer, incoming, &mut platform, quality, queue, acknowledgements);
        let exchange = async {
            let hello = serde_json::json!({"version": 1, "name": "host", "width": 640, "height": 360,
                "settings": quality, "canControl": false, "mediaTransportV1": true});
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            let request = MediaControl::read(&next(&mut events).await).unwrap();
            let packet = VideoPacket::h264(
                17,
                EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67, 1], pps: vec![0x68, 2], avcc: vec![0, 0, 0, 2, 0x65, 3] },
            );
            host.send(&Message::new(MessageKind::Video, packet.encode().unwrap())).unwrap();
            let mut media = HostMedia::default();
            let Some(HostMediaEvent::Send(offer)) = media.control(&request, false).unwrap().pop() else { panic!("expected offer") };
            host.send(&offer.message().unwrap()).unwrap();
            let prepare = MediaControl::read(&next(&mut events).await).unwrap();
            media.control(&prepare, false).unwrap();
            let stream = media.preparing().unwrap();
            host.send(&media.prepared().unwrap().message().unwrap()).unwrap();
            assert_eq!(MediaControl::read(&next(&mut events).await).unwrap().operation, MediaOperation::Ready);
            host.send(&MediaFrame::new(stream, 1, packet).unwrap().message().unwrap()).unwrap();
            assert_eq!(MediaFeedback::decode(&next(&mut events).await.payload).unwrap().kind, FeedbackKind::Reassembled);

            decoder.send(DecodeReceipt::Legacy(17)).unwrap();
            assert_eq!(next(&mut events).await, Message::new(MessageKind::Acknowledgement, 17u32.to_be_bytes().to_vec()));
            decoder.send(DecodeReceipt::Media(stream, 17)).unwrap();
            assert_eq!(MediaFeedback::decode(&next(&mut events).await.payload).unwrap().kind, FeedbackKind::Decoded);
            assert_eq!(MediaControl::read(&next(&mut events).await).unwrap().operation, MediaOperation::DecodedReady);
            commands.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) = tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(session, exchange) }).await.unwrap();
        assert!(!end.retryable);
    }

    #[tokio::test]
    async fn negotiated_motion_uses_dtls_while_flushes_buttons_and_scroll_share_one_reliable_sequence() {
        use crate::messages::InputKind;
        let address = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        let (left, right) = tokio::io::duplex(64 * 1024);
        let (host, mut messages) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (commands, queue) = mpsc::unbounded_channel();
        let (_decoder, acknowledgements) = mpsc::unbounded_channel();
        let (observer, mut events) = mpsc::unbounded_channel();
        let mut observer = Observer(observer, false);
        let quality = StreamSettings::new(1920, 30, 8);
        let session = Attempt::new(quality, queue).with_datagrams(address).run(viewer, incoming, &mut observer, acknowledgements);
        let exchange = async {
            let hello = serde_json::json!({"version":1,"name":"host","width":640,"height":360,"settings":quality,
                "canControl":true,"controlStatusUpdates":true,"mediaTransportV1":true});
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            assert_eq!(next(&mut messages).await.kind, MessageKind::ControlStatus);
            let request = MediaControl::read(&next(&mut messages).await).unwrap();
            assert_eq!(request.datagram_interactive, Some(true));
            commands.send(ViewerCommand::Input(RemoteInput::new(InputKind::Move))).unwrap();
            let first: RemoteInput = next(&mut messages).await.read_json().unwrap();
            assert_eq!((first.kind, first.pointer_sequence), (InputKind::Move, Some(1)));
            let mut media = HostMedia::default();
            media.set_udp_available(true);
            let Some(HostMediaEvent::Send(offer)) = media.control(&request, false).unwrap().pop() else { panic!("expected offer") };
            assert_eq!(offer.datagram_interactive, Some(true));
            let mut path = DatagramPath::new(Some(address));
            assert!(path.offer(&offer, true));
            host.send(&offer.message().unwrap()).unwrap();
            assert!(matches!(path.next().await, PathEvent::Verified));
            let prepare = MediaControl::read(&next(&mut messages).await).unwrap();
            assert_eq!(prepare.path.as_deref(), Some("udp"));
            for command in [
                ViewerCommand::Input(RemoteInput::new(InputKind::Move)),
                ViewerCommand::FlushPointer(Box::new(RemoteInput::new(InputKind::Move))),
                ViewerCommand::Input(RemoteInput::new(InputKind::Down)),
                ViewerCommand::Input(RemoteInput::new(InputKind::Drag)),
                ViewerCommand::Input(RemoteInput::new(InputKind::Scroll)),
                ViewerCommand::Input(RemoteInput::new(InputKind::Up)),
                ViewerCommand::Input(RemoteInput::new(InputKind::KeyDown)),
            ] {
                commands.send(command).unwrap();
            }
            for (kind, sequence) in
                [(InputKind::Move, Some(3)), (InputKind::Down, Some(4)), (InputKind::Scroll, Some(6)), (InputKind::Up, Some(7)), (InputKind::KeyDown, None)]
            {
                let message = next(&mut messages).await;
                assert_eq!(message.kind, MessageKind::Input);
                let input: RemoteInput = message.read_json().unwrap();
                assert_eq!((input.kind, input.pointer_sequence), (kind, sequence));
            }
            for (kind, sequence) in [(InputKind::Move, 2), (InputKind::Drag, 5)] {
                let PathEvent::Record(7, bytes) = path.next().await else { panic!("expected interactive UDP record") };
                let input: RemoteInput = serde_json::from_slice(&bytes[1..]).unwrap();
                assert_eq!((input.kind, input.pointer_sequence), (kind, Some(sequence)));
            }
            host.send(&Message::json(MessageKind::ControlStatus, &ControlStatus { can_control: false, managed_idle_locked: None }).unwrap()).unwrap();
            while !matches!(events.recv().await.unwrap(), ViewerEvent::Control(false)) {}
            commands.send(ViewerCommand::Input(RemoteInput::new(InputKind::Move))).unwrap();
            commands.send(ViewerCommand::ReleaseInput).unwrap();
            assert_eq!(next(&mut messages).await.kind, MessageKind::ReleaseInput);
            assert!(tokio::time::timeout(Duration::from_millis(50), path.next()).await.is_err());
            path.retire();
            loop {
                let next = MediaControl::read(&next(&mut messages).await).unwrap();
                if next.operation == MediaOperation::Prepare {
                    assert_eq!(next.path.as_deref(), Some("shared"));
                    break;
                }
            }
            host.send(&Message::json(MessageKind::ControlStatus, &ControlStatus { can_control: true, managed_idle_locked: None }).unwrap()).unwrap();
            while !matches!(events.recv().await.unwrap(), ViewerEvent::Control(true)) {}
            commands.send(ViewerCommand::Input(RemoteInput::new(InputKind::Move))).unwrap();
            let reliable: RemoteInput = next(&mut messages).await.read_json().unwrap();
            assert_eq!((reliable.kind, reliable.pointer_sequence), (InputKind::Move, Some(8)));
            commands.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) = tokio::time::timeout(Duration::from_secs(7), async { tokio::join!(session, exchange) }).await.unwrap();
        assert!(end.local_stop);
    }
}
