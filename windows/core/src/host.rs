//! The host side of a session: the role of `DeskModel.accept` and `handleHost` in the macOS application,
//! for a host that streams over the control connection and advertises only what it implements.

use crate::audio_session::{AudioCapture, HostAudio};
use crate::auxiliary::{Accepted, Auxiliary, AuxiliaryEvent};
pub use crate::auxiliary::{AuxiliaryRouter, BoundAuxiliary, RoutedAuxiliary};
use crate::capabilities::{SessionCapabilities, SessionCapability};
use crate::clipboard_session::SessionClipboard;
use crate::cursor::{CursorControl, CursorImage, CursorOperation, CursorPosition, CursorReason, CursorShape};
use crate::datagram_frames::{DatagramFrames, LossHistory};
use crate::datagram_path::{DatagramPath, PathEvent};
use crate::display::{DisplayControl, DisplaySwitch, HostDisplays, RemoteDisplayInfo};
use crate::error::{DeskError, Result};
use crate::gamepad::{self, HostDevices, HostGamepads};
use crate::input::{HostInputTranslator, InjectOp};
use crate::keymap::MacModifierMapping;
use crate::media::window::{self, RoundTrips};
use crate::media::{FeedbackKind, FragmentFeatures, MediaFrameHeader, MediaPath, MediaStreamId};
use crate::media::{Gate, HostFrame, HostMedia, HostMediaEvent, MediaControl, MediaFeedback, MediaOperation};
use crate::messages::{
    ControlStatus, DesktopActionRequest, DesktopActionResult, DesktopPowerOutcome, DesktopWait, DeviceIdentity, HOST_ENDED_REASON, Hello, InputAction,
    InputFeedback, InputKind, RemoteDesktopAction, RemoteInput, SessionEffectsRequest, SessionEffectsResult, SessionEffectsState, SessionPauseRequest,
    SessionPauseResult, SessionTermination, StreamSettings, StreamSettingsRequest, StreamSettingsResult, TerminationOperation, TypeTextRequest, TypeTextResult,
    VideoCodec, VideoStreamState, device_display_name,
};
use crate::peer::{PeerEvent, PeerHandle};
use crate::session_permissions::{SessionPermission, SessionPermissionBinding, SessionPermissionGate, SessionPermissionTicket};
use crate::session_recording::RecordingStatus;
use crate::session_system_summary::{SessionSummaryFailure, SessionSummaryOutcome};
use crate::session_tools::{HostToolCommand, HostTools, SessionToolEvent};
use crate::temporary_assistance::AssistScope;
use crate::tls::AuxiliaryRole;
use crate::video::EncodedFrame;
use crate::video_pacing::VideoPacer;
use crate::wire::{self, Message, MessageKind};
use std::collections::VecDeque;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot, watch};
use tokio::time::Instant;
use unicode_segmentation::UnicodeSegmentation;
use uuid::Uuid;

/// How long a host that announced `initialStreamNegotiationV1` waits for the viewer's first settings
/// before it starts with the ones in its hello.
const INITIAL_SETTINGS_GRACE: Duration = Duration::from_millis(250);

#[derive(Default)]
struct Timing {
    count: u32,
    total: Duration,
    minimum: Option<Duration>,
}

impl Timing {
    fn record(&mut self, sample: Duration) {
        self.count += 1;
        self.total += sample;
        self.minimum = Some(self.minimum.map_or(sample, |minimum| minimum.min(sample)));
    }

    fn mean(&self) -> Option<Duration> {
        (self.count != 0).then(|| self.total / self.count)
    }
}

struct DeliveryProbe {
    header: MediaFrameHeader,
    started: Instant,
    serialization: Duration,
}

#[derive(Default)]
struct DeliverySamples {
    stream: Option<MediaStreamId>,
    admission: window::DeliveryWindow,
    pending: VecDeque<DeliveryProbe>,
    timings: Timing,
    floors: VecDeque<(Instant, Duration)>,
}

impl DeliverySamples {
    fn submitted(&mut self, header: MediaFrameHeader, started: Instant, serialization: Duration) {
        if self.stream != Some(header.stream) {
            *self = Self { stream: Some(header.stream), ..Self::default() };
        }
        if !header.is_idr {
            self.pending.push_back(DeliveryProbe { header, started, serialization });
        }
    }

    fn feedback(&mut self, feedback: &MediaFeedback, pristine: bool, now: Instant) {
        if self.stream != Some(feedback.header.stream) || !matches!(feedback.kind, FeedbackKind::Reassembled | FeedbackKind::Decoded) {
            return;
        }
        if let Some(index) = self.pending.iter().position(|probe| probe.header == feedback.header) {
            let probe = self.pending.remove(index).expect("matched a delivery probe");
            if pristine {
                let elapsed = now.saturating_duration_since(probe.started);
                let delivery = elapsed.saturating_sub(probe.serialization);
                self.timings.record(delivery);
                if feedback.kind == FeedbackKind::Reassembled {
                    self.admission.observe(delivery, now);
                }
            }
        }
        if feedback.kind == FeedbackKind::Decoded {
            self.pending.retain(|probe| probe.header.frame_id > feedback.header.frame_id);
        }
    }

    fn take_window(&mut self, now: Instant) -> Option<f64> {
        let timings = std::mem::take(&mut self.timings);
        self.floors.retain(|(at, _)| now.saturating_duration_since(*at) <= Duration::from_secs(30));
        if let Some(minimum) = timings.minimum {
            self.floors.push_back((now, minimum));
        }
        if timings.count < 3 {
            return None;
        }
        let floor = self.floors.iter().map(|(_, minimum)| *minimum).min()?;
        Some(timings.mean()?.saturating_sub(floor).as_secs_f64() * 1_000.0)
    }
}

struct CapturedFrame {
    generation: u64,
    frame: EncodedFrame,
    credit: FrameCredit,
}

struct FrameCredit {
    window: Arc<Mutex<FrameWindow>>,
    bytes: usize,
}

impl Drop for FrameCredit {
    fn drop(&mut self) {
        let mut window = self.window.lock().unwrap();
        window.outstanding -= 1;
        window.bytes -= self.bytes;
    }
}

struct FrameWindow {
    outstanding: usize,
    bytes: usize,
    limit: usize,
    gate: Gate,
    generation: u64,
    key_submitted: bool,
    encode_time: Timing,
}

impl FrameWindow {
    fn new(gate: Gate) -> Self {
        Self { outstanding: 0, bytes: 0, limit: FrameSink::WINDOW, gate, generation: 0, key_submitted: false, encode_time: Timing::default() }
    }

    fn set_gate(&mut self, gate: Gate) {
        if self.gate != gate {
            self.gate = gate;
            self.generation = self.generation.wrapping_add(1);
            self.key_submitted = false;
        }
    }

    fn has_credit(&self) -> bool {
        self.available_credit() != 0
    }

    fn available_credit(&self) -> usize {
        if self.bytes >= window::MAX_BUFFERED_BYTES {
            return 0;
        }
        let remaining = self.limit.saturating_sub(self.outstanding);
        match self.gate {
            Gate::Open => remaining,
            Gate::One if !self.key_submitted => remaining.min(1),
            _ => 0,
        }
    }
}

/// Where the capture pipeline delivers encoded frames, and how it learns that the viewer keeps up.
#[derive(Clone)]
pub struct FrameSink {
    frames: mpsc::UnboundedSender<CapturedFrame>,
    window: Arc<Mutex<FrameWindow>>,
}

/// The outcome at the capture queue, before transport or decoding.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FrameSubmission {
    Queued,
    /// Capture finished after the window filled or the current gate stopped accepting this frame.
    Dropped,
    /// The receiving stream has been replaced or the session has ended.
    Closed,
}

impl FrameSink {
    /// Frames a viewer may have received without acknowledging, as released viewers expect.
    pub const WINDOW: usize = window::LEGACY_FRAMES;

    /// Whether another frame may be encoded. A frame produced without credit only adds delay.
    pub fn has_credit(&self) -> bool {
        self.window.lock().unwrap().has_credit()
    }

    /// Frame slots an asynchronous encoder may account against while pictures are in flight.
    pub fn available_credit(&self) -> usize {
        self.window.lock().unwrap().available_credit()
    }

    /// Maximum frame credits granted by the current media negotiation and measured path.
    pub fn credit_limit(&self) -> usize {
        self.window.lock().unwrap().limit
    }

    /// Frames queued at capture or waiting for the viewer to acknowledge them.
    pub fn outstanding(&self) -> usize {
        self.window.lock().unwrap().outstanding
    }

    pub fn record_encode_time(&self, elapsed: Duration) {
        self.window.lock().unwrap().encode_time.record(elapsed);
    }

    /// Hands over one frame; false once the stream it belongs to has been replaced or the session ended.
    pub fn submit(&self, frame: EncodedFrame) -> bool {
        self.try_submit(frame) != FrameSubmission::Closed
    }

    pub fn try_submit(&self, frame: EncodedFrame) -> FrameSubmission {
        let mut window = self.window.lock().unwrap();
        if self.frames.is_closed() {
            return FrameSubmission::Closed;
        }
        // Capture may have started encoding just before a prepare closed the gate. Only an IDR
        // may consume the single permit; a queued frame from an older gate cannot consume it again.
        let bytes = frame.encoded_len();
        if !window.has_credit() || bytes > window::MAX_BUFFERED_BYTES - window.bytes || (window.gate == Gate::One && !frame.is_key_frame()) {
            return FrameSubmission::Dropped;
        }
        window.outstanding += 1;
        window.bytes += bytes;
        window.key_submitted = window.gate == Gate::One;
        let captured = CapturedFrame { generation: window.generation, frame, credit: FrameCredit { window: self.window.clone(), bytes } };
        let result = self.frames.send(captured);
        drop(window);
        if result.is_ok() { FrameSubmission::Queued } else { FrameSubmission::Closed }
    }
}

#[derive(Clone)]
pub struct HostCursorSample {
    pub image: Option<Arc<CursorImage>>,
    pub inside_display: bool,
    pub x: f64,
    pub y: f64,
}

struct HostCursor {
    id: Uuid,
    epoch: u32,
    revision: u64,
    sequence: u64,
    samples: Option<watch::Receiver<Option<HostCursorSample>>>,
    previous: Option<HostCursorSample>,
}

impl HostCursor {
    async fn changed(&mut self) -> Result<Option<HostCursorSample>> {
        let Some(samples) = &mut self.samples else { return std::future::pending().await };
        samples.changed().await.map_err(|_| DeskError::platform("光标采集已停止"))?;
        Ok(samples.borrow_and_update().clone())
    }

    fn send_sample(&mut self, peer: &PeerHandle, path: Option<&DatagramPath>, sample: HostCursorSample) -> Result<()> {
        let previous = self.previous.as_ref();
        if previous.is_none_or(|last| match (&last.image, &sample.image) {
            (Some(a), Some(b)) => !Arc::ptr_eq(a, b) && a != b,
            (None, None) => false,
            _ => true,
        }) {
            self.revision += 1;
            peer.send(&CursorShape { cursor_id: self.id, epoch: self.epoch, revision: self.revision, image: sample.image.clone() }.message()?)?;
        }
        if previous.is_none_or(|last| (last.inside_display, last.x, last.y) != (sample.inside_display, sample.x, sample.y)) {
            self.sequence += 1;
            let position = CursorPosition {
                cursor_id: self.id,
                epoch: self.epoch,
                sequence: self.sequence,
                inside_display: sample.inside_display,
                x: sample.x,
                y: sample.y,
            }
            .message()?;
            if !path.is_some_and(|path| path.send_payload(6, &position.payload)) {
                peer.send(&position)?;
            }
        }
        self.previous = Some(sample);
        Ok(())
    }
}

/// What a host needs from its machine. The session calls these from one task, never concurrently.
pub trait HostPlatform {
    fn start_voice_capture(&mut self, _epoch: std::num::NonZeroU32) -> Result<AudioCapture> {
        Err(DeskError::platform("本机麦克风不可用"))
    }

    fn start_voice_playback(&mut self, _epoch: std::num::NonZeroU32) -> Result<crate::audio_session::AudioPlayback> {
        Err(DeskError::platform("本机语音播放不可用"))
    }

    /// A native board can produce its own marks. Hosts without a board
    /// continue echoing accepted viewer marks on the negotiated surface.
    fn draws_annotations(&self, _capabilities: &SessionCapabilities) -> bool {
        false
    }
    fn annotation_canvas(&mut self, _canvas: Option<VideoStreamState>) {}
    fn annotation(&mut self, _points: Option<&[crate::collaboration::Point]>) {}
    fn contacts(&mut self, _surface: crate::collaboration::Surface, _points: &[crate::collaboration::Point]) {}

    fn desktop_status(&self) -> std::result::Result<(), DesktopWait> {
        Ok(())
    }
    fn desktop_interrupted(&self) -> impl Future<Output = DesktopWait> + Send + 'static {
        std::future::pending()
    }

    /// This platform binds a capture geometry to media epochs.
    fn uses_stream_canvas(&self) -> bool {
        false
    }

    /// Whether the current capture still maps to the announced surface.
    fn canvas_available(&self) -> bool {
        true
    }

    /// Video only, including paced datagram batches. Input always uses canvas_available.
    fn video_canvas_available(&self) -> bool {
        self.canvas_available()
    }

    fn open_gamepads(&mut self) -> Option<Box<dyn HostGamepads>> {
        None
    }

    /// Poll or deliver a microphone extension body after bilateral capability negotiation.
    fn session_microphone(&mut self, _peer: &PeerHandle, _body: Option<&[u8]>) {}

    fn session_capabilities(&self) -> &[SessionCapability] {
        &[]
    }
    fn session_tool_binding(&self) -> Option<(String, String)> {
        None
    }
    fn shared_session_policy(&self) -> Option<(SessionPermissionBinding, Arc<SessionPermissionGate>)> {
        None
    }
    fn session_authorized(&self) -> bool {
        true
    }
    fn recording_accepts_remote_audio(&self) -> bool {
        true
    }
    fn reports_async_power_outcomes(&self) -> bool {
        false
    }
    fn submit_power_action(
        &mut self,
        _action: RemoteDesktopAction,
        _ticket: Option<SessionPermissionTicket>,
    ) -> impl Future<Output = DesktopPowerOutcome> + Send {
        std::future::ready(DesktopPowerOutcome::Unconfirmed)
    }
    fn system_summary(&mut self) -> SessionSummaryOutcome {
        Err(SessionSummaryFailure::Unavailable)
    }
    /// Pixel size of the display that will be shared.
    fn display_size(&mut self) -> Result<(u32, u32)>;
    fn initial_display_size(&mut self) -> impl Future<Output = Result<(u32, u32)>> + Send {
        std::future::ready(self.display_size())
    }
    /// Current topology and the actual source (or the available replacement after removal).
    fn displays(&mut self) -> impl Future<Output = Result<Option<HostDisplays>>> + Send + 'static {
        std::future::ready(Ok(None))
    }
    /// A background scan may return None to keep the last known topology during a desktop transition.
    fn refresh_displays(&mut self) -> impl Future<Output = Result<Option<HostDisplays>>> + Send + 'static {
        self.displays()
    }
    /// Atomically replaces the frame sink, capture and input bounds, preserving the current pause and cursor modes.
    fn switch_display(&mut self, _id: u32, _settings: StreamSettings, _frames: FrameSink) -> impl Future<Output = Result<DisplaySwitch>> + Send {
        std::future::ready(Err(DeskError::platform("当前采集方式不支持切换显示器")))
    }
    /// Starts or restarts capture and encoding with these settings, delivering to `frames` from a keyframe on.
    /// Returns the size actually encoded and the settings actually in effect.
    fn configure(&mut self, settings: StreamSettings, frames: FrameSink) -> impl Future<Output = Result<VideoStreamState>> + Send;
    /// Probes the configured capture adapter before offering AV1 in Hello.
    fn probe_av1(&mut self, _settings: StreamSettings) -> impl Future<Output = bool> + Send {
        std::future::ready(false)
    }

    /// Probes the configured capture adapter before offering HEVC in Hello.
    fn probe_hevc(&mut self, _settings: StreamSettings) -> impl Future<Output = bool> + Send {
        std::future::ready(false)
    }

    fn probe_main10_pq(&mut self, _settings: StreamSettings) -> impl Future<Output = bool> + Send {
        std::future::ready(false)
    }

    fn configure_color(
        &mut self,
        settings: StreamSettings,
        codec: VideoCodec,
        _main10_pq: bool,
        frames: FrameSink,
    ) -> impl Future<Output = Result<(VideoStreamState, VideoCodec)>> + Send {
        self.configure_codec(settings, codec, frames)
    }

    fn configure_codec(
        &mut self,
        settings: StreamSettings,
        _codec: VideoCodec,
        frames: FrameSink,
    ) -> impl Future<Output = Result<(VideoStreamState, VideoCodec)>> + Send {
        let configure = self.configure(settings, frames);
        async { configure.await.map(|state| (state, VideoCodec::H264)) }
    }

    fn supports_adaptive_video(&self) -> bool {
        false
    }
    /// Best-effort transient adjustment, ordered with subsequent encoder commands.
    fn queue_bitrate(&mut self, _megabits: i64) {}
    /// Changes only the running encoder's bitrate, preserving its prediction state.
    fn set_bitrate(&mut self, _megabits: i64) -> impl Future<Output = Result<()>> + Send {
        std::future::ready(Err(DeskError::platform("当前编码器不支持动态码率")))
    }
    /// Finishes any in-progress encode and arms a keyframe of the current screen before the gate opens.
    fn request_key_frame(&mut self) -> impl Future<Output = Result<()>> + Send;
    fn supports_independent_cursor(&self) -> bool {
        false
    }
    /// On failure the platform keeps its previous capture mode and sampler.
    fn configure_cursor(&mut self, _samples: Option<watch::Sender<Option<HostCursorSample>>>) -> impl Future<Output = Result<()>> + Send {
        std::future::ready(Err(DeskError::platform("当前采集方式无法单独传送光标")))
    }
    /// Stops or resumes frame production; a resumed stream continues with a keyframe of the current screen.
    fn set_paused(&mut self, paused: bool) -> impl Future<Output = Result<()>> + Send;
    /// Returns true when the system accepted the complete batch for the shared display.
    fn inject(&mut self, operations: &[InjectOp]) -> bool;
    /// Applies only to the immediately preceding injection on this connection.
    fn input_blocked_by_elevated_window(&self) -> bool {
        false
    }
    fn release_input(&mut self, operations: &[InjectOp]) {
        self.inject(operations);
    }
    fn supports_input_actions(&self) -> bool {
        false
    }
    fn supports_relative_mouse(&self) -> bool {
        false
    }
    /// Relative movement may leave the shared display while the controller steers without a picture.
    fn supports_input_only(&self) -> bool {
        false
    }
    fn set_pointer_spans_desktop(&mut self, _spans: bool) {}
    fn supports_trackpad_gestures(&self) -> bool {
        false
    }
    /// A stable deadline while injected contacts require a target or driver check.
    fn gesture_check_at(&self) -> Option<Instant> {
        None
    }
    fn check_gestures(&mut self) {}
    /// Dropping the future cancels remaining work. Feedback describes the host's observed lock state.
    fn input_action(&mut self, _action: InputAction) -> impl Future<Output = Result<InputActionOutcome>> + Send + 'static {
        std::future::ready(Err(DeskError::platform("当前系统不支持远端键盘动作")))
    }
    fn start_system_audio_capture(
        &mut self,
        epoch: std::num::NonZeroU32,
        redundant: bool,
        paused: bool,
        _offered: crate::audio::AudioLayout,
    ) -> Result<AudioCapture> {
        self.start_audio_capture(epoch, redundant, paused)
    }
    fn supports_audio_capture(&self) -> bool {
        false
    }
    fn start_audio_capture(&mut self, _epoch: std::num::NonZeroU32, _redundant: bool, _paused: bool) -> Result<AudioCapture> {
        Err(DeskError::platform("当前系统不支持回传声音"))
    }
    fn supports_type_text(&self) -> bool {
        false
    }
    fn type_text(&mut self, _text: &str, _submit_return: bool) -> Result<usize> {
        Err(DeskError::platform("当前系统不支持直接输入文字"))
    }
    fn offers_session_effects(&self) -> bool {
        self.supports_session_lock()
    }
    fn session_effects(&self) -> SessionEffectsState {
        SessionEffectsState::default()
    }
    fn request_effect_consent(&self, _add: SessionEffectsState) -> Result<oneshot::Receiver<bool>> {
        Err(DeskError::platform("当前会话无法取得本机效果许可"))
    }
    fn set_session_effects(&mut self, _state: SessionEffectsState, _approved: SessionEffectsState) -> impl Future<Output = Result<()>> + Send {
        std::future::ready(Ok(()))
    }
    fn clear_session_effects(&mut self) {}
    fn supports_session_lock(&self) -> bool {
        false
    }
    fn lock_screen(&mut self) -> Result<()> {
        Err(DeskError::platform("当前系统不支持远端锁屏"))
    }
    fn supports_desktop_actions(&self) -> bool {
        false
    }
    fn supports_show_desktop(&self) -> bool {
        false
    }
    /// Whether `desktop_action` accepts this system action (lock screen, restart, shut down).
    fn supports_system_action(&self, _action: RemoteDesktopAction) -> bool {
        false
    }
    fn supports_display_windows(&self) -> bool {
        false
    }

    fn host_platform(&self) -> Option<&'static str> {
        None
    }
    fn desktop_action(&mut self, _action: RemoteDesktopAction) -> Result<()> {
        Err(DeskError::platform("当前系统不支持远端桌面动作"))
    }
    fn open_clipboard(&mut self, _enabled: bool) -> Option<SessionClipboard> {
        None
    }
    fn clipboard_text(&mut self) -> Option<String>;
    fn set_clipboard_text(&mut self, text: &str) -> Result<()>;
    fn stop(&mut self);
}

#[derive(Clone, Debug)]
pub struct HostOptions {
    pub name: String,
    pub device_id: Option<Uuid>,
    pub allow_control: bool,
    /// Whether the viewer may read and write the clipboard text with the manual clipboard messages.
    pub clipboard: bool,
    /// The quality a viewer without a preference of its own receives.
    pub preferred: StreamSettings,
    /// The most this host encodes, whatever a viewer asks for.
    pub limit: StreamSettings,
    pub modifiers: MacModifierMapping,
    pub preferred_display: Option<u32>,
}

/// The ordinary Windows listener allocates one full budget and up to three viewing budgets.
pub const WINDOWS_VIEWER_LIMIT: usize = 4;
pub const ADDITIONAL_DISPLAY_BUDGET: StreamSettings = StreamSettings::new(1920, 30, 6);

impl HostOptions {
    pub fn additional_windows_viewer(mut self) -> Self {
        self.allow_control = false;
        self.limit = self.limit.limited_to(&ADDITIONAL_DISPLAY_BUDGET);
        self
    }
}

#[derive(Debug)]
pub enum HostCommand {
    /// The user ended the session; a subscribed viewer is told so and does not reconnect by itself.
    End,
    AllowControl(bool),
    /// Local handoff barrier. A successful receipt follows cancellation and input release.
    RelinquishInput(oneshot::Sender<()>),
    Participant(uuid::Uuid, ParticipantAction),
    Clipboard(bool),
    SelectDisplay(Option<u32>),
    RefreshDisplays,
    /// Local Windows sharing UI only. The worker owns confirmation and the mode transaction.
    MatchLocalDisplay,
    /// Local Windows sharing UI only. Opens the pairing-code file channel until the named viewer's session ends; `None` closes it.
    AllowDirectFiles(Option<Uuid>),
    Tool(Uuid, HostToolCommand),
    RefreshToolPolicy,
}

#[derive(Clone, Copy, Debug)]
pub enum ParticipantAction {
    /// The owner shown in the local Windows menu, or None for an unowned session.
    GrantInput {
        expected_owner: Option<Uuid>,
    },
    ViewOnly,
    Remove,
}

#[derive(Clone, Debug, PartialEq)]
pub enum HostEvent {
    ViewerIdentity(DeviceIdentity),
    Streaming(VideoStreamState),
    Paused(bool),
    RoundTrip(f64),
    Displays { displays: Vec<RemoteDisplayInfo>, selected: u32, error: Option<String> },
    LocalDisplaySelected(Option<u32>),
    ClipboardStatus(String),
    AssistanceControl(bool),
    ControlPermission(bool),
    Effects(SessionEffectsState),
    Tool(SessionToolEvent),
}

enum DisplayChange {
    Refresh,
    Local(Option<u32>),
    Remote(Uuid, u32, bool),
}

#[derive(Debug)]
pub enum InputActionOutcome {
    Confirmed(InputFeedback),
    /// Caps was observed, but queued keys cannot safely be sent to the original target.
    Unconfirmed(InputFeedback),
}

type DisplayQuery = Pin<Box<dyn Future<Output = Result<Option<HostDisplays>>> + Send>>;
type PendingInputAction = Pin<Box<dyn Future<Output = Result<InputActionOutcome>> + Send>>;

#[derive(Default)]
struct InputBlockNotices {
    last: Option<Instant>,
}

impl InputBlockNotices {
    fn notify(&mut self, peer: &PeerHandle, caps: &SessionCapabilities, now: Instant) {
        if !caps.supports(SessionCapability::InputBlockNotice) || self.last.is_some_and(|last| now.duration_since(last) < Duration::from_secs(10)) {
            return;
        }
        if peer.send(&Message::new(MessageKind::InputBlockNotice, vec![1])).is_ok() {
            self.last = Some(now);
        }
    }
}

#[derive(Default)]
struct UdpBacklog {
    limited: bool,
    since: Option<Instant>,
}

impl UdpBacklog {
    fn reset(&mut self, state: Option<VideoStreamState>) -> Option<i64> {
        if std::mem::take(self).limited { state.map(|s| s.settings.megabits) } else { None }
    }

    fn observe(&mut self, now: Instant, queued: Duration, prediction: bool, target: i64) -> Option<i64> {
        let due = if self.limited { queued <= Duration::from_millis(35) } else { queued >= Duration::from_millis(100) };
        if !due {
            self.since = None;
            return None;
        }
        if !self.limited && !prediction {
            return None;
        }
        let threshold = Duration::from_millis(if self.limited { 1000 } else { 50 });
        if now.duration_since(*self.since.get_or_insert(now)) < threshold {
            return None;
        }
        self.since = None;
        self.limited = !self.limited;
        Some(if self.limited { (target / 2).max(1) } else { target })
    }
}

struct HostSession<'a, P: HostPlatform> {
    report: crate::connection_report::ConnectionReport,
    assist: Option<&'a AssistScope>,
    deny_control: bool,
    tools: Option<HostTools>,
    published_tool_revision: Option<u64>,
    capabilities: SessionCapabilities,
    peer: &'a PeerHandle,
    platform: &'a mut P,
    options: HostOptions,
    viewer_identity: Option<DeviceIdentity>,
    clipboard: Option<SessionClipboard>,
    audio: HostAudio,
    supports_audio: bool,
    auxiliary: Auxiliary,
    datagrams: DatagramPath,
    udp_frames: Option<DatagramFrames>,
    udp_loss: LossHistory,
    backlog: UdpBacklog,
    display_query: Option<DisplayQuery>,
    fragment_features: Option<FragmentFeatures>,
    displays: Option<HostDisplays>,
    display_subscribed: bool,
    remote_display: Option<u32>,
    keeps_display: bool,
    translator: HostInputTranslator,
    gamepads: Option<HostDevices>,
    input_actions: bool,
    relative_mouse: bool,
    input_only: bool,
    trackpad_gestures: bool,
    input_action: Option<PendingInputAction>,
    queued_input: VecDeque<(crate::reliable_input::WireInput, bool)>,
    reliable_inputs: Option<crate::reliable_input::Receiver>,
    stream_inputs: bool,
    input_block_notices: InputBlockNotices,
    keyboard_needs_click: bool,
    hevc_offered: bool,
    main10_offered: bool,
    main10_requested: bool,
    av1_offered: bool,
    video_codec: VideoCodec,
    /// `None` until the stream has started.
    state: Option<VideoStreamState>,
    collaboration: Option<crate::collaboration::Receiver>,
    voice: crate::collaboration::Voice,
    collaboration_started: Instant,
    binding_generation: u32,
    capture_generation: Option<std::num::NonZeroU32>,
    canvas_lost: bool,
    canvas_transition: bool,
    stopped: bool,
    frames: Option<mpsc::UnboundedReceiver<CapturedFrame>>,
    window: Arc<Mutex<FrameWindow>>,
    media: HostMedia,
    media_prepared: bool,
    cursor: HostCursor,
    recover_after: Instant,
    unacknowledged: VecDeque<(u32, FrameCredit)>,
    media_credits: VecDeque<FrameCredit>,
    round_trips: RoundTrips,
    adaptive_viewer: bool,
    delivery: DeliverySamples,
    sequence: u32,
    paused: bool,
    /// The controller paused picture and sound but keeps steering this computer.
    paused_keeps_input: bool,
    control_subscribed: bool,
    termination_subscribed: bool,
    lock_on_disconnect: bool,
    last_effects: SessionEffectsState,
    pending_effects: Option<(SessionEffectsRequest, SessionEffectsState, oneshot::Receiver<bool>, Instant)>,
    relay_device_id: Option<Uuid>,
    peer_assist_observer: Option<RelayAssistObserver>,
}

/// The address comes from the completed DTLS handshake on this desktop.
pub type RelayAssistObserver = Arc<dyn Fn(std::net::SocketAddr, crate::relay::PeerGrant) + Send + Sync>;

#[derive(Default)]
pub struct HostConnections {
    pub report: crate::connection_report::ConnectionReport,
    pub relay_assist: Option<RelayAssistObserver>,
    pub auxiliary: Option<Accepted>,
    pub deny_control: bool,
    pub routed_auxiliary: Option<RoutedAuxiliary>,
    pub datagram: Option<std::net::SocketAddr>,
    pub datagram_observer: Option<crate::datagram_transport::HostSocketObserver>,
    pub relay_device_id: Option<Uuid>,
}

impl From<Option<Accepted>> for HostConnections {
    fn from(auxiliary: Option<Accepted>) -> Self {
        Self { auxiliary, ..Self::default() }
    }
}

impl From<Accepted> for HostConnections {
    fn from(auxiliary: Accepted) -> Self {
        Some(auxiliary).into()
    }
}

/// Runs one viewer's session until it ends and returns why. `events` reports state for the user interface.
pub async fn run<P: HostPlatform>(
    peer: PeerHandle,
    incoming: mpsc::Receiver<PeerEvent>,
    platform: &mut P,
    options: HostOptions,
    commands: mpsc::UnboundedReceiver<HostCommand>,
    events: impl Fn(HostEvent),
) -> DeskError {
    run_with_auxiliary(peer, incoming, platform, options, commands, events, None).await
}

/// Accepts additional authenticated media streams during this control session.
pub async fn run_with_auxiliary<P: HostPlatform>(
    peer: PeerHandle,
    incoming: mpsc::Receiver<PeerEvent>,
    platform: &mut P,
    options: HostOptions,
    commands: mpsc::UnboundedReceiver<HostCommand>,
    events: impl Fn(HostEvent),
    connections: impl Into<HostConnections>,
) -> DeskError {
    run_session(peer, incoming, platform, options, commands, events, connections.into(), None).await
}

/// Compatibility for single-desktop callers. Multi-lease hosts should use
/// HostConnections::relay_assist to identify the verified forwarding socket.
#[allow(clippy::too_many_arguments)]
pub async fn run_with_relay_assist<P: HostPlatform>(
    peer: PeerHandle,
    incoming: mpsc::Receiver<PeerEvent>,
    platform: &mut P,
    options: HostOptions,
    commands: mpsc::UnboundedReceiver<HostCommand>,
    events: impl Fn(HostEvent),
    connections: impl Into<HostConnections>,
    peer_assist_observer: Option<Arc<dyn Fn([u8; 32]) + Send + Sync>>,
) -> DeskError {
    let mut connections = connections.into();
    if connections.relay_assist.is_none() {
        connections.relay_assist =
            peer_assist_observer.map(|callback| Arc::new(move |_, grant: crate::relay::PeerGrant| callback(grant.secret)) as RelayAssistObserver);
    }
    run_with_auxiliary(peer, incoming, platform, options, commands, events, connections).await
}

pub async fn run_temporary_assistance<P: HostPlatform>(
    peer: PeerHandle,
    incoming: mpsc::Receiver<PeerEvent>,
    platform: &mut P,
    options: HostOptions,
    commands: mpsc::UnboundedReceiver<HostCommand>,
    events: impl Fn(HostEvent),
    scope: &AssistScope,
) -> DeskError {
    let connections = HostConnections { relay_device_id: Some(scope.session_id()), ..Default::default() };
    run_session(peer, incoming, platform, options, commands, events, connections, Some(scope)).await
}

#[allow(clippy::too_many_arguments)]
async fn run_session<P: HostPlatform>(
    peer: PeerHandle,
    mut incoming: mpsc::Receiver<PeerEvent>,
    platform: &mut P,
    options: HostOptions,
    mut commands: mpsc::UnboundedReceiver<HostCommand>,
    events: impl Fn(HostEvent),
    connections: HostConnections,
    assist: Option<&AssistScope>,
) -> DeskError {
    let mut options = options;
    options.allow_control &= !connections.deny_control;
    let translator = HostInputTranslator::new(options.modifiers);
    let input_actions = assist.is_none() && platform.supports_input_actions();
    let relative_mouse = assist.is_none() && platform.supports_relative_mouse();
    let input_only = relative_mouse && platform.supports_input_only();
    let trackpad_gestures = assist.is_none() && platform.supports_trackpad_gestures();
    let clipboard = if assist.is_none() { platform.open_clipboard(options.clipboard) } else { None };
    let mut session = HostSession {
        gamepads: None,
        assist,
        deny_control: connections.deny_control,
        tools: if assist.is_none() {
            platform
                .shared_session_policy()
                .map(|(binding, gate)| HostTools::shared(binding, gate))
                .or_else(|| platform.session_tool_binding().map(|(actor, target)| HostTools::new(actor, target, options.allow_control, options.clipboard)))
        } else {
            None
        },
        published_tool_revision: None,
        capabilities: SessionCapabilities::host(false, &[]),
        supports_audio: assist.is_none() && platform.supports_audio_capture(),
        audio: HostAudio::default(),
        auxiliary: match connections.routed_auxiliary {
            Some(route) => Auxiliary::routed_host(route),
            None => Auxiliary::host(connections.auxiliary),
        },
        datagrams: DatagramPath::new(connections.datagram),
        udp_frames: None,
        udp_loss: LossHistory::default(),
        backlog: UdpBacklog::default(),
        display_query: None,
        fragment_features: None,
        clipboard,
        peer: &peer,
        platform,
        options,
        viewer_identity: None,
        displays: None,
        display_subscribed: false,
        remote_display: None,
        keeps_display: false,
        translator,
        input_actions,
        relative_mouse,
        input_only,
        trackpad_gestures,
        input_action: None,
        queued_input: VecDeque::new(),
        reliable_inputs: None,
        stream_inputs: false,
        input_block_notices: InputBlockNotices::default(),
        keyboard_needs_click: false,
        hevc_offered: false,
        main10_offered: false,
        main10_requested: false,
        av1_offered: false,
        video_codec: VideoCodec::H264,
        state: None,
        collaboration: None,
        voice: Default::default(),
        collaboration_started: Instant::now(),
        binding_generation: 0,
        capture_generation: None,
        canvas_lost: false,
        canvas_transition: false,
        stopped: false,
        frames: None,
        window: Arc::new(Mutex::new(FrameWindow::new(Gate::Open))),
        media: HostMedia::with_report(connections.report.clone()),
        report: connections.report,
        media_prepared: false,
        cursor: HostCursor { id: Uuid::new_v4(), epoch: 0, revision: 0, sequence: 0, samples: None, previous: None },
        recover_after: Instant::now(),
        unacknowledged: VecDeque::new(),
        media_credits: VecDeque::new(),
        round_trips: RoundTrips::default(),
        adaptive_viewer: false,
        delivery: DeliverySamples::default(),
        sequence: 0,
        paused: false,
        paused_keeps_input: false,
        control_subscribed: false,
        termination_subscribed: false,
        lock_on_disconnect: false,
        last_effects: SessionEffectsState::default(),
        pending_effects: None,
        relay_device_id: connections.relay_device_id,
        peer_assist_observer: connections.relay_assist,
    };
    session.datagrams.host_observer = connections.datagram_observer;
    let reason = {
        let interruption = session.platform.desktop_interrupted();
        tokio::select! {
            biased;
            reason = interruption => Err(reason),
            reason = session.serve(&mut incoming, &mut commands, &events) => session.platform.desktop_status().map(|()| reason),
        }
    };
    let reason = match reason {
        Ok(reason) => reason,
        Err(wait) => return session.end_for_desktop(wait).await,
    };
    if assist.is_none() {
        let _ = session.voice.release(session.tools.as_ref().map(|tools| tools.snapshot().revision), &peer);
        session.voice.stop_playback();
        session.release_input();
        session.platform.clear_session_effects();
        if session.lock_on_disconnect && session.platform.supports_session_lock() && session.platform.desktop_status().is_ok() {
            let _ = session.platform.lock_screen();
        }
        session.platform.stop();
        session.stopped = true;
        peer.close();
    }
    reason
}

impl<P: HostPlatform> Drop for HostSession<'_, P> {
    fn drop(&mut self) {
        self.platform.annotation_canvas(None);
        self.platform.annotation(None);
        if let Some(tools) = &self.tools {
            tools.end();
        }
        if let Some(scope) = self.assist {
            scope.gate.end();
        }
        if !self.stopped {
            self.peer.abort();
            self.platform.clear_session_effects();
            self.release_input();
            self.platform.stop();
        }
    }
}

impl<P: HostPlatform> HostSession<'_, P> {
    async fn serve(
        &mut self,
        incoming: &mut mpsc::Receiver<PeerEvent>,
        commands: &mut mpsc::UnboundedReceiver<HostCommand>,
        events: &impl Fn(HostEvent),
    ) -> DeskError {
        if let Err(reason) = self.platform.desktop_status() {
            return DeskError::Network(reason.message().into());
        }
        let initial = match self.announce(events).await {
            Ok(settings) => settings,
            Err(error) => return error,
        };
        let start_by = Instant::now() + INITIAL_SETTINGS_GRACE;
        let negotiate_by = Instant::now() + Duration::from_secs(8);
        let mut statistics = tokio::time::interval(Duration::from_secs(1));
        statistics.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut gamepad_poll = tokio::time::interval(gamepad::POLL);
        gamepad_poll.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut microphone_poll = crate::peer::microphone_poll();
        loop {
            if let Err(reason) = self.platform.desktop_status() {
                return DeskError::Network(reason.message().into());
            }
            if self.udp_frames.as_ref().is_some_and(|frames| Some(frames.stream) != self.media.udp_frame_stream()) {
                self.retire_datagram_frames();
            }
            self.check_backlog(false);
            self.datagrams.probe_transaction(self.media.pending_fast_challenge());
            if self.media.take_fast_keyframe() {
                if let Err(error) = self.request_opening_frame().await {
                    return error;
                }
                self.sync_gate();
            }
            let media_deadline = self.media.deadline().into_iter().chain(self.media.recovery().map(|_| self.recover_after)).min();
            let tool_by = self.tools.as_ref().and_then(HostTools::deadline).map(Instant::from_std);
            let gesture_check = self.platform.gesture_check_at();
            let udp_by = self.udp_frames.as_ref().map(DatagramFrames::deadline);
            let bulk = self.auxiliary.peer(AuxiliaryRole::Bulk).cloned();
            let admitted = self.assist.is_none() || self.capabilities.supports(SessionCapability::SessionPermissions);
            let contact_by = self
                .collaboration
                .as_ref()
                .and_then(crate::collaboration::Receiver::next_expiry)
                .map(|time| self.collaboration_started + Duration::from_millis(time));
            let outcome = tokio::select! {
                _ = microphone_poll.tick(), if self.capabilities.supports(SessionCapability::SessionMicrophone) => {
                    self.platform.session_microphone(self.peer, None);
                    Ok(())
                }
                _ = gamepad_poll.tick(), if self.gamepads.as_ref().is_some_and(HostDevices::active) => self.poll_gamepads(),
                _ = tokio::time::sleep_until(contact_by.unwrap_or(start_by)), if contact_by.is_some() => {
                    self.refresh_collaboration();
                    Ok(())
                }
                _ = tokio::time::sleep_until(tool_by.unwrap_or(start_by)), if tool_by.is_some() => self.stop_recording(true, events),
                _ = tokio::time::sleep_until(negotiate_by), if !admitted => Err(DeskError::invalid("技术员端未协商临时协助权限")),

                event = incoming.recv() => match event {
                    Some(PeerEvent::Message(message)) => self.receive(message, events).await,
                    Some(PeerEvent::AssistanceInput(input, ticket)) => {
                        self.receive_assistance_input(&input, &ticket);
                        Ok(())
                    }
                    Some(PeerEvent::RoundTrip(milliseconds)) => {
                        self.report.round_trip(milliseconds);
                        self.round_trips.record_control(Instant::now(), milliseconds);
                        self.sync_gate();
                        events(HostEvent::RoundTrip(milliseconds)); Ok(())
                    }
                    Some(PeerEvent::Closed(reason)) => Err(reason),
                    None => Err(DeskError::Network("连接已关闭".to_string())),
                },
                _ = tokio::time::sleep_until(start_by), if admitted && self.state.is_none() => self.start(initial, events).await.map(drop),
                _ = statistics.tick() => self.report_statistics().and_then(|()| self.publish_effects_change(events)),
                accepted = async {
                    let (_, _, decision, deadline) = self.pending_effects.as_mut().expect("pending effect consent");
                    matches!(tokio::time::timeout_at(*deadline, decision).await, Ok(Ok(true)))
                }, if self.pending_effects.is_some() => {
                    let (request, approved, _, _) = self.pending_effects.take().expect("pending effect consent");
                    if accepted {
                        self.apply_effects(request, approved, events).await
                    } else {
                        self.reply_effects(Some(request.id), Some("本机未批准会话效果".into()), events)
                    }
                },
                _ = tokio::time::sleep_until(media_deadline.unwrap_or(start_by)), if !self.paused && media_deadline.is_some() => self.tick_media(),
                _ = tokio::time::sleep_until(gesture_check.unwrap_or(start_by)), if gesture_check.is_some() => { self.platform.check_gestures(); Ok(()) }
                voice = self.voice.next() => {
                    self.voice_capture_event(voice, events);
                    Ok(())
                }
                audio = self.audio.next() => self.audio.deliver(audio, self.paused, self.peer, self.media.datagram_audio.then_some(&self.datagrams)),
                event = self.datagrams.next() => self.datagram_event(event).await,
                _ = tokio::time::sleep_until(udp_by.unwrap_or(start_by)), if udp_by.is_some() && !self.paused => {
                    if let Err(reason) = self.platform.desktop_status() {
                        return DeskError::Network(reason.message().into());
                    }
                    if !self.check_canvas_with(P::video_canvas_available) {
                        self.retire_datagram_frames();
                        Ok(())
                    } else if self.udp_frames.as_mut().is_some_and(|frames| !frames.pump(&self.datagrams, Instant::now())) {
                        self.interrupt_datagram_stream()
                    } else { Ok(()) }
                }
                event = self.auxiliary.next() => self.auxiliary_event(event),
                status = SessionClipboard::next(&mut self.clipboard, self.peer, bulk.as_ref()) => match status {
                    Ok(Some(status)) => { events(HostEvent::ClipboardStatus(status)); Ok(()) }
                    Ok(None) => Ok(()),
                    Err(error) => Err(error),
                },
                frame = next_frame(&mut self.frames) => {
                    if let Err(reason) = self.platform.desktop_status() {
                        return DeskError::Network(reason.message().into());
                    }
                    self.send_frame(frame)
                },
                feedback = async { self.input_action.as_mut().expect("active input action").await }, if self.input_action.is_some() => self.finish_input_action(feedback),
                sample = self.cursor.changed(), if !self.paused => match sample {
                    Ok(Some(sample)) => self.publish_cursor(sample),
                    Ok(None) => Ok(()),
                    Err(error) => Err(error),
                },
                result = async { self.display_query.as_mut().unwrap().await }, if self.display_query.is_some() => {
                    self.display_query = None;
                    match result {
                        Ok(None) => Ok(()),
                        other => self.apply_display(DisplayChange::Refresh, other, events).await,
                    }
                }
                command = commands.recv() => match command {
                    Some(HostCommand::End) | None => Err(self.end()),
                    Some(HostCommand::AllowControl(allowed)) => self.change_input_permission(allowed, events),
                    Some(HostCommand::RelinquishInput(released)) => {
                        let policy = self.change_input_permission(false, events);
                        let _ = released.send(());
                        policy
                    }
                    Some(HostCommand::Participant(..) | HostCommand::MatchLocalDisplay | HostCommand::AllowDirectFiles(..)) => Ok(()),
                    Some(HostCommand::Clipboard(enabled)) => {
                        self.options.clipboard = enabled;
                        self.clipboard.as_ref().map_or(Ok(()), |copy| copy.preferences(enabled, !self.paused))
                            .and_then(|()| self.update_tool_policy(events))
                    }
                    Some(HostCommand::RefreshToolPolicy) => self.publish_tool_policy(events),
                    Some(HostCommand::Tool(id, command)) => self.tool_command(id, command, events).await,
                    Some(HostCommand::RefreshDisplays) => {
                        if self.displays.is_some() && self.display_query.is_none() {
                            self.display_query = Some(Box::pin(self.platform.refresh_displays()));
                        }
                        Ok(())
                    }
                    Some(HostCommand::SelectDisplay(id)) => self.change_display(DisplayChange::Local(id), events).await,
                },
            };
            if let Err(reason) = outcome {
                return reason;
            }
        }
    }

    /// Sends the hello. Its settings are the ones the stream starts with unless the viewer asks first.
    async fn announce(&mut self, events: &impl Fn(HostEvent)) -> Result<StreamSettings> {
        if self.input_actions {
            self.peer.order_input_echoes(MessageKind::Ping);
        }
        let (pixel_width, pixel_height) = self.platform.initial_display_size().await?;
        self.displays = self.platform.displays().await?;
        if let Some(layout) = &self.displays {
            layout.validate()?;
            events(HostEvent::Displays { displays: layout.displays.clone(), selected: layout.selected_display_id, error: None });
        }
        let preferred = self.options.preferred.limited_to(&self.options.limit);
        let initial = preferred.legacy_compatible();
        self.hevc_offered = self.platform.probe_hevc(preferred.high_refresh_compatible()).await;
        self.main10_offered = self.hevc_offered && self.platform.probe_main10_pq(preferred.high_refresh_compatible()).await;
        self.av1_offered = self.platform.probe_av1(preferred.high_refresh_compatible()).await;
        let (width, height) = initial.dimensions(pixel_width, pixel_height);
        let (hello, advertised) = Hello {
            capability_negotiation_v1: None,
            application_only_v1: None,
            application_input_actions_v1: None,
            version: wire::VERSION,
            name: device_display_name(&self.options.name),
            device_id: self.options.device_id,
            device_identity_exchange: self.options.device_id.map(|_| true),
            width: i64::from(width),
            height: i64::from(height),
            settings: initial,
            can_control: self.options.allow_control,
            input_actions: self.input_actions.then_some(true),
            clipboard_sync: self.clipboard.is_some().then_some(true),
            remote_audio_v1: self.supports_audio.then_some(true),
            physical_file_paste_v1: self.clipboard.is_some().then_some(true),
            relative_mouse_v1: self.relative_mouse.then_some(true),
            input_only_v1: self.input_only.then_some(true),
            trackpad_gestures_v1: self.trackpad_gestures.then_some(true),
            live_settings: Some(true),
            control_status_updates: Some(true),
            extended_video_settings: Some(true),
            preferred_settings: Some(preferred.extended_compatible()),
            high_refresh_video_settings: Some(true),
            preferred_high_refresh_settings: Some(preferred.high_refresh_compatible()),
            higher_frame_rate_video_v1: None,
            hevc_video_v1: self.hevc_offered.then_some(true),
            main10_encode_color_v1: self.main10_offered.then(crate::messages::VideoColorProfile::main10_pq),
            av1_video_v1: self.av1_offered.then_some(true),
            maximum_video_settings: Some(self.options.limit),
            adaptive_video_v1: self.platform.supports_adaptive_video().then_some(true),
            session_pause: Some(true),
            media_transport_v1: self.assist.is_none().then_some(true),
            independent_cursor_v1: self.platform.supports_independent_cursor().then_some(true),
            relay_transport_v1: Some(true),
            relay_device_id: self.relay_device_id,
            initial_cursor_negotiation_v1: None,
            session_termination_v1: Some(true),
            initial_stream_negotiation_v1: Some(true),
            display_switching_v1: self.displays.as_ref().map(|_| true),
            display_windows_v1: (self.displays.is_some() && self.platform.supports_display_windows() && self.assist.is_none()).then_some(true),
            displays: self.displays.as_ref().map(|layout| layout.displays.clone()),
            selected_display_id: self.displays.as_ref().map(|layout| layout.selected_display_id),
            type_text_v1: self.platform.supports_type_text().then_some(true),
            session_effects: self.platform.offers_session_effects().then_some(true),
            session_lock_v1: self.platform.supports_session_lock().then_some(true),
            display_dimming_v1: None,
            built_in_display_dimmable: None,
            session_unlock_v1: None,
            screen_locked: None,
            desktop_actions_v1: self.platform.supports_desktop_actions().then_some(true),
            show_desktop_v1: (self.platform.supports_desktop_actions() && self.platform.supports_show_desktop()).then_some(true),
            lock_screen_action_v1: (self.platform.supports_desktop_actions() && self.platform.supports_system_action(RemoteDesktopAction::LockScreen))
                .then_some(true),
            restart_system_v1: (self.platform.supports_desktop_actions() && self.platform.supports_system_action(RemoteDesktopAction::RestartSystem))
                .then_some(true),
            shut_down_system_v1: (self.platform.supports_desktop_actions() && self.platform.supports_system_action(RemoteDesktopAction::ShutDownSystem))
                .then_some(true),
            host_platform: self.platform.host_platform().map(str::to_owned),
        }
        .announce_capabilities()?;
        let local = if self.assist.is_some() {
            let mut local = vec![SessionCapability::SessionPermissions];
            if self.platform.session_capabilities().contains(&SessionCapability::InputBlockNotice) {
                local.push(SessionCapability::InputBlockNotice);
            }
            local
        } else {
            self.platform.session_capabilities().iter().copied().filter(|capability| *capability != SessionCapability::Gamepad).collect()
        };
        self.capabilities = SessionCapabilities::host(advertised, &local);
        self.peer.send(&hello)?;
        self.report.connected(initial, width.into(), height.into(), None);
        Ok(initial)
    }

    async fn start(&mut self, settings: StreamSettings, events: &impl Fn(HostEvent)) -> Result<VideoStreamState> {
        self.start_codec(settings, VideoCodec::H264, false, events).await
    }

    async fn start_codec(&mut self, settings: StreamSettings, codec: VideoCodec, main10_pq: bool, events: &impl Fn(HostEvent)) -> Result<VideoStreamState> {
        self.display_query = None;
        self.reset_backlog();
        let previous = self.state.take();
        if previous.is_some() {
            self.interrupt_media()?;
        }
        let (sender, receiver) = mpsc::unbounded_channel();
        // Frames of the previous stream may still be queued; a new channel and counter leave them behind.
        self.window = Arc::new(Mutex::new(FrameWindow::new(self.capture_gate())));
        self.unacknowledged.clear();
        self.frames = None;
        let result = self.platform.configure_color(settings, codec, main10_pq, FrameSink { frames: sender, window: self.window.clone() }).await;
        self.audio.configuration_finished(self.peer)?;
        let (state, codec) = result?;
        let prior_generation = std::mem::replace(&mut self.capture_generation, state.canvas_generation);
        if state.canvas_generation.is_some() && prior_generation != state.canvas_generation {
            if previous.is_some() {
                self.release_input();
                self.canvas_transition = self.media.has_stream();
            }
            if self.display_subscribed && self.media.preparing().is_none() {
                self.publish_display_state(Some(state))?;
            }
        }
        self.video_codec = codec;
        self.main10_requested = main10_pq && codec == VideoCodec::Hevc;
        if self.paused {
            self.platform.set_paused(true).await?;
        }
        self.frames = Some(receiver);
        self.state = Some(state);
        self.canvas_lost = false;
        self.sync_gate();
        self.finish_preparation()?;
        let state = self.state.expect("capture state was installed before media preparation");
        self.report.video(state, self.video_codec);
        events(HostEvent::Streaming(state));
        Ok(state)
    }

    fn send_frame(&mut self, frame: Option<CapturedFrame>) -> Result<()> {
        let Some(captured) = frame else {
            return Err(DeskError::platform("屏幕采集已停止"));
        };
        if !self.check_canvas_with(P::video_canvas_available) {
            return Ok(());
        }
        if self.paused || captured.generation != self.window.lock().unwrap().generation {
            return Ok(());
        }
        if let Some(scope) = self.assist {
            return scope.perform(SessionPermission::VIEW, || self.deliver_frame(captured)).unwrap_or_else(|| Err(DeskError::invalid("临时协助许可已结束")));
        }
        self.deliver_frame(captured)
    }

    fn deliver_frame(&mut self, captured: CapturedFrame) -> Result<()> {
        if captured.frame.codec != self.video_codec {
            if !matches!(self.video_codec, VideoCodec::Hevc | VideoCodec::Av1) || captured.frame.codec != VideoCodec::H264 || !captured.frame.is_key_frame() {
                return Err(DeskError::platform("编码器在没有恢复帧的情况下更改了视频格式"));
            }
            match self.video_codec {
                VideoCodec::Hevc => self.hevc_offered = false,
                VideoCodec::Av1 => self.av1_offered = false,
                _ => unreachable!(),
            }
            self.video_codec = VideoCodec::H264;
            self.main10_requested = false;
            if self.media.has_stream() && self.media.gate() == Gate::Open {
                self.interrupt_media()?;
                return Ok(());
            }
        }
        self.sequence = self.sequence.wrapping_add(1);
        let frame = self.media.frame(self.sequence, captured.frame)?;
        let legacy = matches!(frame, HostFrame::Legacy(_));
        match frame {
            HostFrame::Legacy(packet) => {
                self.unacknowledged.push_back((self.sequence, captured.credit));
                self.peer.send(&Message::new(MessageKind::Video, packet.encode()?))?;
            }
            HostFrame::Media(message) => {
                self.media_credits.push_back(captured.credit);
                let path = self.media.frame_path();
                let target = self.state.map_or(self.options.preferred, |state| state.settings).megabits as u32;
                match path {
                    MediaPath::Shared => self.peer.send(&message)?,
                    MediaPath::Udp => return Err(DeskError::platform("UDP 帧被错误地放入可靠通道")),
                    MediaPath::Tcp => {
                        if !self.auxiliary.peer(AuxiliaryRole::Video).is_some_and(|video| video.send_video(&message, target).is_ok()) {
                            self.auxiliary.close(AuxiliaryRole::Video);
                            let update = self.media.set_video_bound(false);
                            self.apply_media_update(update)?;
                            return Ok(());
                        }
                    }
                }
                if self.adaptive_viewer {
                    let header = self.media.last_media_frame().expect("the reliable media frame was recorded");
                    let paced = if path == MediaPath::Tcp { VideoPacer::duration(target, message.payload.len()) } else { Duration::ZERO };
                    self.delivery.submitted(header, Instant::now(), paced);
                }
            }
            HostFrame::Datagram(frame) => {
                self.check_backlog(!frame.header.is_idr);
                self.media_credits.push_back(captured.credit);
                let now = Instant::now();
                if self.udp_frames.is_none() {
                    let settings = self.state.map_or(self.options.preferred, |state| state.settings);
                    let mut queue =
                        DatagramFrames::new(frame.header.stream, settings, self.fragment_features.unwrap_or_default(), now, std::mem::take(&mut self.udp_loss));
                    if self.media.capture_limits.dynamic {
                        queue.set_capacity(window::MAX_DYNAMIC_FRAMES);
                    }
                    self.udp_frames = Some(queue);
                }
                let header = frame.header;
                let queue = self.udp_frames.as_mut().expect("active UDP stream");
                match queue.insert(frame, now, self.datagrams.rtt()) {
                    Ok(serialization) => {
                        if self.adaptive_viewer {
                            self.delivery.submitted(header, now, serialization);
                        }
                        if !queue.pump(&self.datagrams, now) {
                            self.interrupt_datagram_stream()?;
                        }
                    }
                    Err(_) => self.interrupt_datagram_stream()?,
                }
            }
            HostFrame::Dropped => {
                self.sync_gate();
                return Ok(());
            }
        }
        self.report.video_frame(legacy);
        self.sync_gate();
        Ok(())
    }

    fn capture_gate(&self) -> Gate {
        if self.paused || self.canvas_lost { Gate::Closed } else { self.media.gate() }
    }

    fn report_statistics(&mut self) -> Result<()> {
        let encode = std::mem::take(&mut self.window.lock().unwrap().encode_time).mean().map(|time| (time.as_secs_f64() * 1_000.0).min(10_000.0));
        let delivery = self.delivery.take_window(Instant::now()).map(|milliseconds| milliseconds.min(60_000.0));
        if self.adaptive_viewer
            && self.capture_gate() == Gate::Open
            && (encode.is_some() || delivery.is_some())
            && let Some(session) = self.media.session_id()
        {
            self.peer.send(&MediaControl::stats(session, encode, delivery).message()?)?;
        }
        Ok(())
    }

    fn sync_annotation_canvas(&mut self) {
        if !self.platform.draws_annotations(&self.capabilities) {
            return;
        }
        let current = self.state.filter(|s| {
            !self.paused
                && s.canvas_generation.is_some()
                && s.canvas_binding.is_some()
                && s.canvas_binding == self.media.committed_canvas()
                && self.capabilities.supports(SessionCapability::Annotation)
                && self.capabilities.supports(SessionCapability::SessionPermissions)
                && self.tools.as_ref().is_some_and(|tools| tools.snapshot().permissions().contains(SessionPermission::VIEW | SessionPermission::ANNOTATE))
        });
        self.platform.annotation_canvas(current);
    }

    fn sync_gate(&mut self) {
        self.sync_annotation_canvas();
        let rtt =
            self.round_trips.effective(Instant::now(), self.media.frame_path() == MediaPath::Udp, self.datagrams.verified().then_some(self.datagrams.rtt()));
        let fps = self.state.map_or(self.options.preferred, |state| state.settings).frames_per_second;
        let mut window = self.window.lock().unwrap();
        window.limit = self.media.capture_limits.credits(fps, rtt);
        if self.media.capture_limits.dynamic && self.capture_gate() == Gate::Open {
            window.limit = self.delivery.admission.cap(window.limit, fps, Instant::now());
        }
        window.set_gate(self.capture_gate());
    }

    fn settle(&mut self, count: usize) {
        self.media_credits.drain(..count);
    }

    fn reset_backlog(&mut self) {
        if let Some(rate) = self.backlog.reset(self.state) {
            self.platform.queue_bitrate(rate);
        }
    }

    fn check_backlog(&mut self, prediction: bool) {
        if self.capture_gate() == Gate::Open
            && self.media.frame_path() == MediaPath::Udp
            && let (Some(state), Some(frames)) = (self.state, self.udp_frames.as_ref())
        {
            if let Some(rate) = self.backlog.observe(Instant::now(), frames.backlog_duration(), prediction, state.settings.megabits) {
                self.platform.queue_bitrate(rate);
            }
        } else {
            self.reset_backlog();
        }
    }

    fn retire_datagram_frames(&mut self) {
        self.reset_backlog();
        if let Some(frames) = self.udp_frames.take() {
            self.udp_loss = frames.into_loss_history();
        }
    }

    fn interrupt_datagram_stream(&mut self) -> Result<()> {
        self.retire_datagram_frames();
        self.interrupt_media()
    }

    fn lose_datagrams(&mut self) -> Result<()> {
        self.datagrams.retire();
        self.reset_backlog();
        self.udp_frames = None;
        self.udp_loss = LossHistory::default();
        self.media.note_pong(self.datagrams.last_pong());
        let update = self.media.set_udp_verified(false);
        self.apply_media_update(update)
    }

    async fn datagram_event(&mut self, event: PathEvent) -> Result<()> {
        match event {
            PathEvent::Verified => {
                if let (Some(observer), Some(peer), Some(secret)) =
                    (&self.peer_assist_observer, self.datagrams.authenticated_peer(), self.datagrams.peer_assist_secret())
                {
                    observer(peer, self.datagrams.peer_control.grant(secret).with_report(&self.report));
                }
                let update = self.media.set_udp_verified(true);
                self.apply_media_update(update)?;
                if self.media.frame_path() == MediaPath::Udp && self.media.preparing().is_some() {
                    self.prepare_media()?;
                }
            }
            PathEvent::Lost => return self.lose_datagrams(),
            PathEvent::FreshPong(id) => self.media.answered_fast_challenge(id),
            PathEvent::Record(7, mut data)
                if self.datagrams.authenticated()
                    && self.media.interactive_datagrams()
                    && self.options.allow_control
                    && !self.paused
                    && self.state.is_some() =>
            {
                self.receive_input_message(Message::new(MessageKind::Input, data.split_off(1)), true)?;
            }
            PathEvent::Record(crate::reliable_input::INPUT, data)
                if self.datagrams.authenticated() && self.media.interactive_datagrams() && self.reliable_inputs.is_some() =>
            {
                // An opening key frame may be visible to the viewer before its
                // commit reaches us. Let it retry instead of acknowledging early.
                if let Ok(batch) = crate::reliable_input::parse(&data[1..])
                    && batch.iter().all(|input| self.matches_input_stream(input, true))
                {
                    for input in batch {
                        self.receive_reliable_input(input)?;
                    }
                    if let Some(receiver) = &self.reliable_inputs {
                        self.datagrams.send_payload(crate::reliable_input::ACK, &receiver.acknowledgement());
                    }
                }
            }
            PathEvent::Record(11, mut data) if self.media.fast_recovery_negotiated() => {
                let message = Message::new(MessageKind::MediaControl, data.split_off(1));
                if let Ok(control) = MediaControl::read(&message)
                    && self.media.accepts_fast_copy(&control)
                {
                    self.receive_control(control).await?;
                }
            }
            PathEvent::Record(4, data) => {
                let Ok(feedback) = MediaFeedback::decode(&data[1..]) else { return Ok(()) };
                self.datagram_feedback(&feedback, false)?;
            }
            _ => {}
        }
        Ok(())
    }

    fn datagram_feedback(&mut self, feedback: &MediaFeedback, via_control: bool) -> Result<()> {
        // macOS repeats cumulative decode receipts on the control channel in case the UDP uplink stalls.
        // Only accept them for the current authenticated stream. Repairs and expiry remain datagram-only.
        if via_control
            && (feedback.kind != FeedbackKind::Decoded
                || self.paused
                || self.canvas_lost
                || !self.datagrams.verified()
                || !self.datagrams.authenticated()
                || self.media.udp_frame_stream() != Some(feedback.header.stream))
        {
            return Ok(());
        }
        let Some(frames) = &mut self.udp_frames else { return Ok(()) };
        if feedback.header.stream != frames.stream
            || (matches!(feedback.kind, FeedbackKind::Reassembled | FeedbackKind::Decoded) && !frames.fully_submitted(feedback.header))
        {
            return Ok(());
        }
        let now = Instant::now();
        self.delivery.feedback(feedback, !via_control && frames.needed_no_repair(feedback.header), now);
        if !frames.feedback(feedback, now, self.datagrams.rtt()) {
            return self.interrupt_datagram_stream();
        }
        let update = self.media.feedback(feedback);
        self.apply_media_update(update)
    }

    fn auxiliary_event(&mut self, event: AuxiliaryEvent) -> Result<()> {
        match event {
            AuxiliaryEvent::Bound(AuxiliaryRole::Video) | AuxiliaryEvent::Lost(AuxiliaryRole::Video) => {
                let update = self.media.set_video_bound(matches!(event, AuxiliaryEvent::Bound(_)));
                self.apply_media_update(update)?;
            }
            AuxiliaryEvent::Message(role, message) => {
                if !self.clipboard.as_ref().is_some_and(|copy| copy.receive(message).is_ok()) {
                    self.auxiliary.close(role);
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn send_control(&mut self, mut control: MediaControl) -> Result<()> {
        if let (Some(path), Some(epoch)) = (&control.path, control.transport_epoch) {
            log::info!("host media {:?} on {path} (epoch {epoch})", control.operation);
        }
        if control.operation == MediaOperation::Offer {
            let udp = self.datagrams.offer(&control, true);
            control.path = Some(if udp { "udp" } else { "tcp" }.into());
            if udp {
                self.datagrams.peer_control.offer(&mut control, self.peer);
            }
            self.media.set_udp_available(udp);
            if !udp {
                control.datagram_interactive = None;
                control.media_probe_v1 = None;
            }
            if !udp {
                self.reliable_inputs = None;
                self.stream_inputs = false;
            }
            control.reliable_input_v1 = self.reliable_inputs.as_ref().map(|_| true);
            control.stream_input_v1 = self.stream_inputs.then_some(true);
            control.datagram_audio = (udp && self.supports_audio && self.media.datagram_audio).then_some(true);
            if udp && let Some(features) = self.fragment_features {
                features.advertise(&mut control);
            }
            self.auxiliary.offer(&control);
        }
        if control.operation == MediaOperation::Commit
            && control.path.as_deref() == Some("udp")
            && let Some(frames) = &mut self.udp_frames
        {
            // The reliable opening handshake also proves that the first frame was decoded.
            let header = MediaFrameHeader { stream: frames.stream, frame_id: 1, is_idr: true };
            let ack = MediaFeedback::new(FeedbackKind::Decoded, header)?;
            frames.feedback(&ack, Instant::now(), self.datagrams.rtt());
        }
        if control.operation == MediaOperation::Recover {
            self.recover_after = Instant::now() + Duration::from_secs(1);
        }
        self.peer.send(&control.message()?)
    }

    fn finish_preparation(&mut self) -> Result<()> {
        if let Some(stream) = self.media.preparing() {
            if let Some(mut state) = self.state.filter(|state| state.canvas_generation.is_some()) {
                if [SessionCapability::Annotation, SessionCapability::PenInput, SessionCapability::TouchInput]
                    .into_iter()
                    .any(|cap| self.capabilities.supports(cap))
                {
                    self.platform.annotation(None);
                    self.release_contacts();
                    self.binding_generation = self.binding_generation.checked_add(1).ok_or_else(|| DeskError::platform("屏幕画布代次已耗尽，请重新连接"))?;
                    state.canvas_generation = std::num::NonZeroU32::new(self.binding_generation);
                }
                state.canvas_binding = Some(stream);
                self.state = Some(state);
                if self.display_subscribed {
                    self.publish_display_state(Some(state))?;
                }
            }
            if self.cursor.epoch > 0 {
                self.peer.send(&CursorControl::binding(self.cursor.id, self.cursor.epoch, self.cursor.samples.is_some(), stream).message()?)?;
            }
        }
        if let Some(ready) = self.media.prepared() {
            self.send_control(ready)?;
            self.media_prepared = true;
        }
        Ok(())
    }

    async fn configure_cursor(&mut self, request: CursorControl) -> Result<()> {
        if request.operation != CursorOperation::Request || !self.platform.supports_independent_cursor() || !self.media_prepared {
            return Err(DeskError::invalid("光标功能未协商"));
        }
        let epoch = self.cursor.epoch.checked_add(1).ok_or_else(|| DeskError::Network("光标模式代次已耗尽，请重新连接".into()))?;
        self.hold_for_configuration()?;
        let (sender, receiver) = watch::channel(None);
        let reason = match self.platform.configure_cursor(request.enabled.then_some(sender)).await {
            Ok(()) => {
                self.cursor.samples = request.enabled.then_some(receiver);
                self.paused.then_some(CursorReason::WaitingForResume)
            }
            Err(error) => {
                log::warn!("cursor capture mode was retained: {error}");
                Some(CursorReason::Unavailable)
            }
        };
        self.cursor.epoch = epoch;
        self.cursor.sequence = 0;
        self.cursor.revision = 0;
        self.cursor.previous = None;
        let id = request.request_id.expect("validated cursor request");
        self.peer.send(&CursorControl::status(id, self.cursor.id, epoch, self.cursor.samples.is_some(), reason).message()?)?;
        if !self.paused {
            self.send_current_cursor()?;
            if let Some(recover) = self.media.recovery() {
                self.send_control(recover)?;
            }
        }
        Ok(())
    }

    fn hold_for_configuration(&mut self) -> Result<()> {
        self.platform.annotation_canvas(None);
        let (settled, controls) = self.media.interrupted();
        self.platform.annotation(None);
        if let Some(state) = &mut self.state {
            state.canvas_binding = None;
        }
        self.window.lock().unwrap().set_gate(Gate::Closed);
        self.settle(settled);
        for control in controls.into_iter().filter(|control| control.operation == MediaOperation::Abort) {
            self.send_control(control)?;
        }
        Ok(())
    }

    fn publish_display_state(&self, video_state: Option<VideoStreamState>) -> Result<()> {
        if let Some(layout) = &self.displays {
            self.peer.send(&DisplayControl::State { displays: layout.displays.clone(), selected: layout.selected_display_id, video_state }.message()?)?;
        }
        Ok(())
    }

    async fn change_display(&mut self, change: DisplayChange, events: &impl Fn(HostEvent)) -> Result<()> {
        self.display_query = None;
        if self.displays.is_none() {
            return Ok(());
        }
        let result = self.platform.displays().await;
        self.apply_display(change, result, events).await
    }

    async fn apply_display(&mut self, change: DisplayChange, result: Result<Option<HostDisplays>>, events: &impl Fn(HostEvent)) -> Result<()> {
        let Some(previous) = &self.displays else { return Ok(()) };
        let previous_id = previous.selected_display_id;
        let mut next = result?.ok_or_else(|| DeskError::platform("当前没有可共享的显示器"))?;
        next.validate()?;
        let main = next.displays.iter().find(|screen| screen.is_main).map(|screen| screen.id).unwrap_or(next.selected_display_id);
        let available = |id: u32| next.displays.iter().any(|display| display.id == id);
        if self.keeps_display && !matches!(change, DisplayChange::Remote(..)) {
            if !available(previous_id) {
                let _ = self.end();
                return Err(DeskError::platform("当前分窗的显示器已断开"));
            }
            if matches!(change, DisplayChange::Local(_)) {
                return Ok(());
            }
        }
        let target = match change {
            DisplayChange::Refresh if self.keeps_display => previous_id,
            DisplayChange::Refresh if !available(previous_id) => self.options.preferred_display.filter(|id| available(*id)).unwrap_or(main),
            DisplayChange::Refresh if self.options.preferred_display.is_none() && self.remote_display.is_none() => main,
            DisplayChange::Refresh => next.selected_display_id,
            DisplayChange::Local(None) => main,
            DisplayChange::Local(Some(id)) | DisplayChange::Remote(_, id, _) => id,
        };
        let changes_budget = matches!(change, DisplayChange::Remote(_, _, true))
            && self.state.is_some_and(|state| state.settings != state.settings.limited_to(&ADDITIONAL_DISPLAY_BUDGET));
        let changed = target != previous_id || next.needs_restart || self.canvas_lost || changes_budget;
        if matches!(change, DisplayChange::Refresh) && !changed && previous.displays == next.displays {
            return Ok(());
        }
        let before = match self.state {
            Some(state) => state,
            None => self.start(self.options.preferred.limited_to(&self.options.limit).legacy_compatible(), events).await?,
        };
        let present = available(target);
        let held = present && changed;
        let error = if !present {
            Some("所选显示器当前不可用".into())
        } else if held {
            let settings = if self.keeps_display || matches!(change, DisplayChange::Remote(_, _, true)) {
                before.settings.limited_to(&ADDITIONAL_DISPLAY_BUDGET)
            } else {
                before.settings
            };
            match self.replace_display(target, settings, events).await? {
                Some(reason) if matches!(change, DisplayChange::Refresh) => return Err(DeskError::platform(reason)),
                other => other,
            }
        } else {
            None
        };
        let applied = held && error.is_none();
        let state = self.state.expect("capture started before selecting a display");
        next.selected_display_id = if error.is_some() { previous_id } else { target };
        if error.is_some() && !available(previous_id) {
            return Err(DeskError::platform("显示器切换失败，原共享显示器已断开"));
        }
        next.needs_restart = false;
        let selected = next.selected_display_id;
        events(HostEvent::Displays { displays: next.displays.clone(), selected, error: error.clone() });
        match change {
            DisplayChange::Local(preference) if error.is_none() => {
                self.options.preferred_display = preference;
                self.remote_display = None;
                events(HostEvent::LocalDisplaySelected(preference));
            }
            DisplayChange::Remote(_, _, keep_display) if error.is_none() => {
                self.remote_display = Some(selected);
                self.keeps_display |= keep_display;
            }
            DisplayChange::Refresh if self.remote_display != Some(selected) => self.remote_display = None,
            _ => {}
        }
        let notice = match change {
            DisplayChange::Remote(id, _, _) => Some(DisplayControl::Result { id, selected, displays: next.displays.clone(), video_state: state, error }),
            _ if self.display_subscribed => Some(DisplayControl::State { displays: next.displays.clone(), selected, video_state: applied.then_some(state) }),
            _ => None,
        };
        self.displays = Some(next);
        if let Some(notice) = notice {
            self.peer.send(&notice.message()?)?;
        } else if applied
            && (matches!(change, DisplayChange::Local(_))
                || (before.width, before.height) != (state.width, state.height)
                || before.canvas_generation != state.canvas_generation)
        {
            return Err(DeskError::Network("共享显示器已变化，请重新连接以更新画面尺寸".into()));
        }
        if held {
            if !self.paused {
                if let Some(recover) = self.media.recovery() {
                    self.send_control(recover)?;
                } else if !applied && !self.media.has_stream() {
                    self.platform.request_key_frame().await?;
                }
            }
            self.sync_gate();
        }
        Ok(())
    }

    async fn replace_display(&mut self, target: u32, quality: StreamSettings, events: &impl Fn(HostEvent)) -> Result<Option<String>> {
        self.display_query = None;
        self.reset_backlog();
        self.release_input();
        self.hold_for_configuration()?;
        let (sender, receiver) = mpsc::unbounded_channel();
        let window = Arc::new(Mutex::new(FrameWindow::new(Gate::Closed)));
        let sink = FrameSink { frames: sender, window: window.clone() };
        let result = self.platform.switch_display(target, quality, sink).await;
        self.audio.configuration_finished(self.peer)?;
        match result? {
            DisplaySwitch::Applied(state) => {
                self.window = window;
                self.frames = Some(receiver);
                self.unacknowledged.clear();
                self.capture_generation = state.canvas_generation;
                self.state = Some(state);
                self.canvas_lost = false;
                self.canvas_transition = state.canvas_generation.is_some() && self.media.has_stream();
                self.cursor.previous = None;
                self.report.video(state, self.video_codec);
                events(HostEvent::Streaming(state));
                Ok(None)
            }
            DisplaySwitch::Retained(reason) => Ok(Some(reason.graphemes(true).take(512).collect())),
        }
    }

    fn publish_cursor(&mut self, sample: HostCursorSample) -> Result<()> {
        let path = (!self.paused && self.media.interactive_datagrams()).then_some(&self.datagrams);
        self.cursor.send_sample(self.peer, path, sample)
    }

    fn send_current_cursor(&mut self) -> Result<()> {
        if let Some(sample) = self.cursor.samples.as_mut().and_then(|rx| rx.borrow_and_update().clone()) {
            self.publish_cursor(sample)?;
        }
        Ok(())
    }

    async fn request_opening_frame(&mut self) -> Result<()> {
        let deadline = self.media.deadline().expect("an opening stream has a transaction deadline");
        match tokio::time::timeout_at(deadline, self.platform.request_key_frame()).await {
            Ok(result) => result,
            Err(_) => self.tick_media(),
        }
    }

    async fn receive_control(&mut self, mut control: MediaControl) -> Result<()> {
        if let (Some(path), Some(epoch)) = (&control.path, control.transport_epoch) {
            log::info!("viewer media {:?} on {path} (epoch {epoch})", control.operation);
        }
        if control.operation == MediaOperation::PeerCandidates {
            self.datagrams.peer_control.receive(control);
            return Ok(());
        }
        if control.operation == MediaOperation::Request {
            self.datagrams.peer_control.accept_request(&control, self.peer_assist_observer.is_some() && self.datagrams.enabled());
            self.fragment_features.get_or_insert_with(|| FragmentFeatures::from_peer(&control));
            if self.media.session_id().is_none() && self.assist.is_none() {
                let scoped = self.platform.uses_stream_canvas();
                let reliable = self.datagrams.enabled()
                    && control.datagram_interactive == Some(true)
                    && control.reliable_input_v1 == Some(true)
                    && (!scoped || control.stream_input_v1 == Some(true));
                self.reliable_inputs = reliable.then(crate::reliable_input::Receiver::default);
                self.stream_inputs = scoped && reliable;
                if scoped && !self.stream_inputs {
                    // Legacy motion and button events must stay ordered with the
                    // viewer's canvas commit on the reliable connection.
                    control.datagram_interactive = None;
                }
            }
        }
        let fast_opening = self.media.fast_opening().filter(|header| {
            control.operation == MediaOperation::Committed
                && control.session_id == Some(header.stream.session_id)
                && control.transport_epoch == Some(header.stream.transport_epoch)
                && control.codec_epoch == Some(header.stream.codec_epoch)
        });
        if (control.operation == MediaOperation::DecodedReady || fast_opening.is_some()) && self.media.frame_path() == MediaPath::Udp {
            let ready =
                self.udp_frames.as_ref().is_some_and(|frames| frames.fully_submitted(MediaFrameHeader { stream: frames.stream, frame_id: 1, is_idr: true }));
            if !ready {
                return Ok(());
            }
        }
        self.media.note_pong(self.datagrams.last_pong());
        for event in self.media.control_with_datagram(&control, self.paused, self.datagrams.authenticated())? {
            match event {
                HostMediaEvent::Send(reply) => self.send_control(*reply)?,
                HostMediaEvent::Prepare(_) => self.prepare_media()?,
                HostMediaEvent::ProduceKeyFrame => self.request_opening_frame().await?,
                HostMediaEvent::Settled(count) => self.settle(count),
            }
        }
        if self.media.fast_opening().is_none()
            && let Some(header) = fast_opening
            && let Some(frames) = &mut self.udp_frames
        {
            frames.feedback(&MediaFeedback::new(FeedbackKind::Decoded, header)?, Instant::now(), self.datagrams.rtt());
        }
        if self.media.gate() == Gate::Open {
            self.canvas_transition = false;
        }
        self.sync_gate();
        Ok(())
    }

    fn prepare_media(&mut self) -> Result<()> {
        self.delivery = DeliverySamples::default();
        self.sync_gate();
        self.unacknowledged.clear();
        if self.state.is_some() {
            self.finish_preparation()?;
        }
        Ok(())
    }

    fn apply_media_update(&mut self, (settled, controls): (usize, Vec<MediaControl>)) -> Result<()> {
        self.sync_gate();
        self.settle(settled);
        for control in controls {
            self.send_control(control)?;
        }
        Ok(())
    }

    fn interrupt_media(&mut self) -> Result<()> {
        self.platform.annotation_canvas(None);
        self.release_contacts();
        self.platform.annotation(None);
        self.delivery = DeliverySamples::default();
        let update = self.media.interrupted();
        self.apply_media_update(update)
    }

    fn tick_media(&mut self) -> Result<()> {
        let now = Instant::now();
        let update = self.media.expire(now);
        self.apply_media_update(update)?;
        if now >= self.recover_after
            && let Some(recover) = self.media.recovery()
        {
            self.send_control(recover)?;
        }
        Ok(())
    }

    async fn end_for_desktop(&mut self, reason: DesktopWait) -> DeskError {
        self.window.lock().unwrap().set_gate(Gate::Closed);
        self.frames = None;
        self.udp_frames = None;
        self.datagrams.retire();
        self.auxiliary.close(AuxiliaryRole::Video);
        self.auxiliary.close(AuxiliaryRole::Bulk);
        self.audio.pause(true);
        self.platform.clear_session_effects();
        self.release_input();
        self.platform.stop();
        self.stopped = true;
        if let Some(scope) = self.assist {
            scope.gate.end();
        }

        if self.termination_subscribed
            && let Ok(notice) =
                Message::json(MessageKind::SessionTermination, &SessionTermination { operation: TerminationOperation::Ended, desktop: Some(reason) })
        {
            let _ = self.peer.retire_with_notice(&notice);
            let _ = tokio::time::timeout(Duration::from_millis(250), self.peer.finished()).await;
        }
        self.peer.abort();
        DeskError::Network(reason.message().into())
    }

    fn end(&mut self) -> DeskError {
        if self.termination_subscribed
            && let Ok(message) = Message::json(MessageKind::SessionTermination, &SessionTermination { operation: TerminationOperation::Ended, desktop: None })
        {
            let _ = self.peer.retire_with_notice(&message);
        }
        DeskError::Network(HOST_ENDED_REASON.to_string())
    }

    fn change_input_permission(&mut self, allowed: bool, events: &impl Fn(HostEvent)) -> Result<()> {
        let allowed = allowed && !self.deny_control;
        let pending = if allowed { None } else { self.pending_effects.take() };
        let policy = self.allow_control(allowed);
        if self.assist.is_none() {
            events(HostEvent::ControlPermission(self.options.allow_control));
        }
        policy?;
        if let Some((request, _, _, _)) = pending {
            self.reply_effects(Some(request.id), Some("本机已撤销控制权限".into()), events)?;
        }
        if let Some(scope) = self.assist {
            events(HostEvent::AssistanceControl(scope.gate.snapshot().permissions().contains(SessionPermission::INPUT)));
        }
        self.update_tool_policy(events)?;
        self.publish_effects_change(events)
    }

    fn allow_control(&mut self, allowed: bool) -> Result<()> {
        if self.options.allow_control == allowed {
            return Ok(());
        }
        if let Some(scope) = self.assist {
            scope.gate.replace(AssistScope::grants(allowed));
            if let Some(snapshot) = scope.gate.snapshot().message(&self.capabilities)? {
                self.peer.send(&snapshot)?;
            }
        }
        self.options.allow_control = allowed;
        if !allowed {
            self.platform.clear_session_effects();
            self.release_input();
        }
        if self.control_subscribed {
            self.peer.send(&Message::json(MessageKind::ControlStatus, &ControlStatus { can_control: allowed })?)?;
        }
        Ok(())
    }

    fn publish_tool_policy(&mut self, events: &impl Fn(HostEvent)) -> Result<()> {
        self.refresh_collaboration();
        let mut clear_effects = false;
        if let Some(tools) = &self.tools {
            let snapshot = tools.snapshot();
            if !snapshot.permissions().contains(SessionPermission::INPUT | SessionPermission::VIEW) {
                if let Some(gamepads) = &mut self.gamepads {
                    gamepads.clear(Some(self.peer));
                }
                clear_effects = true;
            }
            if self.published_tool_revision != Some(snapshot.revision)
                && let Some(message) = snapshot.message(&self.capabilities)?
            {
                self.peer.send(&message)?;
                self.published_tool_revision = Some(snapshot.revision);
                events(HostEvent::Tool(tools.event(snapshot, &self.capabilities)));
            }
        }
        if clear_effects {
            if let Some((request, _, _, _)) = self.pending_effects.take() {
                self.reply_effects(Some(request.id), Some("本机已撤销控制权限".into()), events)?;
            }
            self.platform.clear_session_effects();
            self.publish_effects_change(events)?;
        }
        Ok(())
    }

    fn update_tool_policy(&mut self, events: &impl Fn(HostEvent)) -> Result<()> {
        if let Some(tools) = &mut self.tools {
            tools.update(self.options.allow_control, self.options.clipboard);
        }
        self.publish_tool_policy(events)
    }

    async fn tool_command(&mut self, id: Uuid, command: HostToolCommand, events: &impl Fn(HostEvent)) -> Result<()> {
        let Some(tools) = &mut self.tools else { return Ok(()) };
        if !self.platform.session_authorized() || tools.snapshot().session_id != id {
            return Ok(());
        }
        match command {
            HostToolCommand::Annotate(stream, update) => {
                use crate::collaboration::{Packet, Surface};
                let required = SessionPermission::VIEW | SessionPermission::ANNOTATE;
                if !self.platform.draws_annotations(&self.capabilities)
                    || !self.capabilities.supports(SessionCapability::Annotation)
                    || !self.capabilities.supports(SessionCapability::SessionPermissions)
                    || self.paused
                    || !self.platform.canvas_available()
                    || self.media.committed_canvas() != Some(stream)
                    || self.state.is_none_or(|state| state.canvas_binding != Some(stream) || state.canvas_generation.map(|v| v.get()) != Some(update.canvas))
                    || tools.snapshot().revision != update.revision
                {
                    return Ok(());
                }
                let Some(ticket) = tools.authorize(required) else { return Ok(()) };
                let Ok(message) = Packet::Surface(Surface::Annotation, update).message() else { return Ok(()) };
                tools.commit(&ticket, required, || self.peer.send(&message)).unwrap_or(Ok(()))
            }
            HostToolCommand::AllowAnnotation(allow) | HostToolCommand::AllowPen(allow) | HostToolCommand::AllowTouch(allow) => {
                let (capability, permission) = match command {
                    HostToolCommand::AllowAnnotation(_) => (SessionCapability::Annotation, SessionPermission::ANNOTATE),
                    HostToolCommand::AllowPen(_) => (SessionCapability::PenInput, SessionPermission::PEN),
                    _ => (SessionCapability::TouchInput, SessionPermission::TOUCH),
                };
                if self.capabilities.supports(capability) && (!allow || permission == SessionPermission::ANNOTATE || self.options.allow_control) {
                    tools.allow_collaboration(permission, allow);
                    self.publish_tool_policy(events)?;
                }
                Ok(())
            }
            HostToolCommand::AllowTalkToHost(allow) | HostToolCommand::AllowTalkToViewer(allow) => {
                let (capability, permission) = if matches!(command, HostToolCommand::AllowTalkToHost(_)) {
                    (SessionCapability::TalkToHost, SessionPermission::TALK_TO_HOST)
                } else {
                    (SessionCapability::TalkToViewer, SessionPermission::TALK_TO_VIEWER)
                };
                if self.capabilities.supports(capability) {
                    tools.allow_collaboration(permission, allow);
                    self.publish_tool_policy(events)?;
                }
                Ok(())
            }
            HostToolCommand::TalkPressed(held) => self.hold_voice(held, events),
            HostToolCommand::AllowSummary(allow) => {
                tools.allow_summary(allow);
                self.update_tool_policy(events)
            }
            HostToolCommand::AllowScreenshot(allow) => {
                tools.allow_screenshot(allow);
                self.update_tool_policy(events)
            }
            HostToolCommand::AllowRecording(allow) => {
                tools.allow_recording(allow);
                self.update_tool_policy(events)?;
                if !allow {
                    self.stop_recording(false, events)?;
                }
                Ok(())
            }
            HostToolCommand::DecideRecording(ticket, allow) => {
                if let Some(status) = tools.decide_recording(ticket, allow, self.peer)? {
                    let approved = status == RecordingStatus::Approved;
                    events(HostEvent::Tool(SessionToolEvent::Recording(status)));
                    if approved {
                        let requested = tokio::time::timeout(Duration::from_secs(2), self.platform.request_key_frame()).await;
                        if !matches!(requested, Ok(Ok(()))) {
                            self.stop_recording(false, events)?;
                        }
                    }
                }
                Ok(())
            }
            HostToolCommand::StopRecording => self.stop_recording(false, events),
            HostToolCommand::StopRecordingTicket(ticket) => {
                if tools.matches_recording(ticket) {
                    self.stop_recording(false, events)?;
                }
                Ok(())
            }
            command => {
                let event = tools.command_chat(command, self.peer)?;
                self.publish_tool_policy(events)?;
                if let Some(event) = event {
                    events(HostEvent::Tool(event));
                }
                Ok(())
            }
        }
    }

    fn stop_recording(&mut self, expired: bool, events: &impl Fn(HostEvent)) -> Result<()> {
        if let Some(tools) = &mut self.tools
            && let Some(status) = tools.stop_recording(self.peer, expired)?
        {
            events(HostEvent::Tool(SessionToolEvent::Recording(status)));
        }
        Ok(())
    }

    fn check_canvas(&mut self) -> bool {
        self.check_canvas_with(P::canvas_available)
    }

    fn check_canvas_with(&mut self, available: impl FnOnce(&P) -> bool) -> bool {
        if !self.canvas_lost && !available(self.platform) {
            self.canvas_lost = true;
            self.window.lock().unwrap().set_gate(Gate::Closed);
            self.release_input();
        }
        !self.canvas_lost
    }

    fn release_contacts(&mut self) {
        if let Some(receiver) = &mut self.collaboration {
            for effect in receiver.release_contacts() {
                if let crate::collaboration::Effect::Contacts(surface, points) = effect {
                    self.platform.contacts(surface, &points);
                }
            }
        }
    }

    fn release_input(&mut self) {
        if let Some(gamepads) = &mut self.gamepads {
            gamepads.clear(Some(self.peer));
        }
        self.release_contacts();
        self.input_action = None;
        self.queued_input.clear();
        if let Some(receiver) = &mut self.reliable_inputs {
            receiver.discard_waiting();
        }
        let mut released = self.translator.release_all();
        if self.trackpad_gestures {
            // The platform may still own contacts if a preceding final frame failed.
            released.push(InjectOp::CancelGestures);
        }
        self.platform.release_input(&released);
    }

    fn require_keyboard_refocus(&mut self) {
        self.release_input();
        self.keyboard_needs_click = true;
    }

    fn pause_blocks_input(&self) -> bool {
        self.paused && !self.paused_keeps_input
    }

    fn gamepad_canvas_available(&mut self) -> bool {
        self.options.allow_control && !self.paused && self.state.is_some() && !self.canvas_transition && self.check_canvas()
    }

    fn poll_gamepads(&mut self) -> Result<()> {
        use SessionPermission as Grant;
        let allowed = self.platform.session_authorized() && self.gamepad_canvas_available();
        let gamepads = self.gamepads.as_mut().expect("active gamepad backend");
        if allowed
            && let Some(tools) = &self.tools
            && let Some(ticket) = tools.authorize(Grant::INPUT | Grant::VIEW)
            && let Some(result) = tools.commit(&ticket, Grant::INPUT | Grant::VIEW, || gamepads.poll(self.peer))
        {
            return result;
        }
        gamepads.clear(Some(self.peer));
        Ok(())
    }

    fn receive_gamepad(&mut self, message: &Message) -> Result<()> {
        if !self.capabilities.supports(SessionCapability::Gamepad) || !self.capabilities.supports(SessionCapability::SessionPermissions) {
            return Ok(());
        }
        let allowed = self.gamepad_canvas_available();
        let gamepads = self.gamepads.as_mut().expect("advertised gamepad backend");
        let required = SessionPermission::INPUT | SessionPermission::VIEW;
        let Some((tools, ticket)) = self.tools.as_ref().filter(|_| allowed).and_then(|tools| tools.authorize(required).map(|ticket| (tools, ticket))) else {
            gamepads.clear(Some(self.peer));
            return Ok(());
        };
        let frame: gamepad::WireUpdate = message.read_json()?;
        if frame.revision != ticket.revision() {
            return Ok(());
        }
        tools.commit(&ticket, required, || gamepads.receive(frame.update, self.peer)).unwrap_or(Ok(()))
    }

    fn matches_input_stream(&self, input: &crate::reliable_input::WireInput, datagram: bool) -> bool {
        if input.application_epoch.is_some() {
            return false;
        }
        match input.input_stream_v1 {
            Some(stream) => {
                self.stream_inputs && self.media.committed_canvas() == Some(stream) && self.state.is_some_and(|state| state.canvas_binding == Some(stream))
            }
            None => !datagram || !self.stream_inputs,
        }
    }

    fn receive_reliable_input(&mut self, input: crate::reliable_input::WireInput) -> Result<()> {
        let Some(receiver) = &mut self.reliable_inputs else { return Ok(()) };
        let ready = receiver.accept(input);
        if !self.options.allow_control || self.pause_blocks_input() || self.state.is_none() || self.canvas_transition {
            if let Some(receiver) = &mut self.reliable_inputs {
                receiver.discard_waiting();
            }
            return Ok(());
        }
        for event in ready {
            // The stream may have changed while waiting for a missing key.
            // Consume stale fallback copies without injecting on the new screen.
            if !self.matches_input_stream(&event, false) {
                self.release_input();
                continue;
            }
            self.apply_received_input(event, false)?;
        }
        Ok(())
    }

    fn receive_input_message(&mut self, message: Message, from_datagram: bool) -> Result<()> {
        let input: crate::reliable_input::WireInput = message.read_json()?;
        input.validate()?;
        if from_datagram && !input.input.is_sequenced_motion() {
            return Err(DeskError::invalid("交互数据报只能携带有序移动或拖动"));
        }
        if input.reliable_sequence.is_some() {
            return self.receive_reliable_input(input);
        }
        self.apply_received_input(input, from_datagram)
    }

    fn apply_received_input(&mut self, mut input: crate::reliable_input::WireInput, from_datagram: bool) -> Result<()> {
        if !self.matches_input_stream(&input, from_datagram)
            || !self.options.allow_control
            || self.pause_blocks_input()
            || self.state.is_none()
            || self.canvas_transition
            || (input.input.relative_mouse == Some(true) && !self.relative_mouse)
            || (input.input.kind.is_gesture() && !self.trackpad_gestures)
            || !self.check_canvas()
        {
            return Ok(());
        }
        if !self.input_actions {
            input.input.independent_caps_lock = None;
        }
        if self.input_action.is_none() {
            self.perform_input(&input, from_datagram);
        } else if self.queued_input.len() < crate::input::INPUT_QUEUE_CAPACITY {
            self.queued_input.push_back((input, from_datagram));
        } else if !from_datagram {
            if let Some(i) = self.queued_input.iter().position(|(_, datagram)| *datagram) {
                self.queued_input.remove(i);
                self.queued_input.push_back((input, false));
            } else {
                self.require_keyboard_refocus();
            }
        }
        Ok(())
    }

    fn perform_input(&mut self, event: &crate::reliable_input::WireInput, from_datagram: bool) {
        let input = &event.input;
        if !self.matches_input_stream(event, from_datagram) || (from_datagram && !self.translator.permits_datagram_drag(input)) {
            return;
        }
        let action = input.kind.action();
        if self.keyboard_needs_click && (action.is_some() || matches!(input.kind, InputKind::KeyDown | InputKind::KeyUp | InputKind::Flags)) {
            return;
        }
        if let Some(action) = action {
            if self.input_actions {
                if self.translator.shortcut_keys_held() {
                    self.require_keyboard_refocus();
                    return;
                }
                let action = self.platform.input_action(action);
                self.input_action = Some(Box::pin(async move {
                    tokio::time::timeout(Duration::from_secs(5), action).await.map_err(|_| DeskError::platform("远端键盘状态确认超时"))?
                }));
            }
        } else {
            self.apply_input(input);
        }
    }

    fn apply_input(&mut self, input: &RemoteInput) {
        let operations = self.translator.translate(input);
        if !self.platform.inject(&operations) {
            if self.platform.input_blocked_by_elevated_window() {
                self.input_block_notices.notify(self.peer, &self.capabilities, Instant::now());
            }
        } else if self.keyboard_needs_click && operations.iter().any(|op| matches!(op, InjectOp::Button { down: true, .. })) {
            self.keyboard_needs_click = false;
        }
    }

    fn receive_assistance_input(&mut self, input: &RemoteInput, ticket: &SessionPermissionTicket) {
        if let Some(scope) = self.assist
            && self.state.is_some()
            && input.relative_mouse != Some(true)
            && !input.kind.is_gesture()
            && input.kind.action().is_none()
        {
            scope.gate.perform(ticket, SessionPermission::INPUT, || self.apply_input(input));
        }
    }

    fn finish_input_action(&mut self, result: Result<InputActionOutcome>) -> Result<()> {
        self.input_action = None;
        let confirmed = matches!(result, Ok(InputActionOutcome::Confirmed(_)));
        if !confirmed {
            self.require_keyboard_refocus();
        }
        let feedback = match result {
            Ok(InputActionOutcome::Confirmed(feedback) | InputActionOutcome::Unconfirmed(feedback)) => feedback,
            Err(_) => return Ok(()),
        };
        let message = Message::json(MessageKind::InputStatus, &feedback)?;
        if message.payload.len() > wire::MAXIMUM_CONTROL_BYTES {
            self.require_keyboard_refocus();
            return Ok(());
        }
        self.peer.send(&message)?;
        while self.input_action.is_none()
            && let Some((input, from_datagram)) = self.queued_input.pop_front()
        {
            self.perform_input(&input, from_datagram);
        }
        Ok(())
    }

    fn effects_state(&self) -> SessionEffectsState {
        SessionEffectsState { lock_on_disconnect: self.lock_on_disconnect, ..self.platform.session_effects() }
    }

    fn reply_effects(&mut self, id: Option<Uuid>, error: Option<String>, events: &impl Fn(HostEvent)) -> Result<()> {
        let state = self.effects_state();
        if state != self.last_effects {
            self.last_effects = state;
            events(HostEvent::Effects(state));
        }
        self.peer.send(&Message::json(MessageKind::SessionEffectsResult, &SessionEffectsResult { id, state, error })?)
    }

    fn publish_effects_change(&mut self, events: &impl Fn(HostEvent)) -> Result<()> {
        let state = self.effects_state();
        if state != self.last_effects {
            let revoked = (self.last_effects.privacy && !state.privacy) || (self.last_effects.muted && !state.muted);
            self.reply_effects(None, revoked.then(|| "本机已撤销会话效果，或设备路径已变化".into()), events)?;
        }
        Ok(())
    }

    fn permits_effects(&self) -> bool {
        let input_allowed = self.tools.as_ref().is_none_or(|tools| tools.snapshot().permissions().contains(SessionPermission::INPUT | SessionPermission::VIEW));
        self.assist.is_none() && self.options.allow_control && input_allowed && !self.paused && self.state.is_some()
    }

    async fn request_effects(&mut self, request: SessionEffectsRequest, events: &impl Fn(HostEvent)) -> Result<()> {
        if !self.platform.offers_session_effects() {
            return self.reply_effects(Some(request.id), Some("此会话未提供远端隐私屏、系统静音、屏幕调暗或结束锁屏".into()), events);
        }
        if !self.permits_effects() {
            return self.reply_effects(Some(request.id), Some("当前未允许远端修改会话特效".into()), events);
        }
        let current = self.effects_state();
        let requested = request.state;
        if let Some((previous, _, _, _)) = self.pending_effects.take() {
            self.reply_effects(Some(previous.id), Some("上一条会话效果申请已取消".into()), events)?;
        }
        let add = SessionEffectsState { muted: requested.muted && !current.muted, privacy: requested.privacy && !current.privacy, ..Default::default() };
        if add.muted || add.privacy {
            let retained = SessionEffectsState { muted: requested.muted && current.muted, privacy: requested.privacy && current.privacy, ..Default::default() };
            if let Err(error) = self.platform.set_session_effects(retained, SessionEffectsState::default()).await {
                return self.reply_effects(Some(request.id), Some(error.to_string()), events);
            }
            self.release_input();
            return match self.platform.request_effect_consent(add) {
                Ok(decision) => {
                    self.pending_effects = Some((request, add, decision, Instant::now() + Duration::from_secs(45)));
                    self.publish_effects_change(events)
                }
                Err(error) => self.reply_effects(Some(request.id), Some(error.to_string()), events),
            };
        }
        self.apply_effects(request, SessionEffectsState::default(), events).await
    }

    async fn apply_effects(&mut self, request: SessionEffectsRequest, approved: SessionEffectsState, events: &impl Fn(HostEvent)) -> Result<()> {
        if !self.permits_effects() {
            return self.reply_effects(Some(request.id), Some("当前未允许远端修改会话特效".into()), events);
        }
        if self.platform.supports_session_lock() {
            self.lock_on_disconnect = request.state.lock_on_disconnect;
        }
        let result = self.platform.set_session_effects(request.state, approved).await;
        let actual = self.effects_state();
        let error = result.err().map(|error| error.to_string()).or_else(|| (request.state != actual).then(|| "当前系统或会话不支持所请求的效果".into()));
        self.reply_effects(Some(request.id), error, events)
    }

    fn refresh_collaboration(&mut self) {
        self.sync_annotation_canvas();
        use crate::collaboration::Effect;
        let Some(tools) = &self.tools else { return };
        let canvas = self
            .state
            .and_then(|state| {
                let binding = state.canvas_binding?;
                (!self.paused && Some(binding) == self.media.committed_canvas() && self.platform.canvas_available()).then_some(state.canvas_generation?.get())
            })
            .unwrap_or(0);
        let Some(receiver) = &mut self.collaboration else { return };
        let snapshot = tools.snapshot();
        if !snapshot.permissions().contains(SessionPermission::VIEW | SessionPermission::TALK_TO_VIEWER) {
            let _ = self.voice.release(Some(snapshot.revision), self.peer);
        }
        let local = if self.options.allow_control { snapshot.permissions() } else { snapshot.permissions().removing(SessionPermission::INPUT) };
        let mut effects = receiver.configure(Some(snapshot), local, canvas);
        effects.extend(receiver.expire(self.collaboration_started.elapsed().as_millis() as u64));
        for effect in effects {
            match effect {
                Effect::Clear => self.platform.annotation(None),
                Effect::Contacts(surface, points) => self.platform.contacts(surface, &points),
                Effect::StopTalk => self.voice.stop_playback(),
                _ => {}
            }
        }
    }

    fn hold_voice(&mut self, held: bool, events: &impl Fn(HostEvent)) -> Result<()> {
        let Some(tools) = &self.tools else { return Ok(()) };
        if !held {
            if self.voice.held() {
                events(HostEvent::Tool(SessionToolEvent::Status("麦克风已关闭".into())));
            }
            return self.voice.release(Some(tools.snapshot().revision), self.peer);
        }
        let required = SessionPermission::VIEW | SessionPermission::TALK_TO_VIEWER;
        if self.capabilities.supports(SessionCapability::TalkToViewer)
            && let Some(ticket) = tools.authorize(required)
            && let Some(Err(error)) = tools.commit(&ticket, required, || self.voice.hold(|epoch| self.platform.start_voice_capture(epoch)))
        {
            events(HostEvent::Tool(SessionToolEvent::Status(error.to_string())));
        }
        Ok(())
    }

    fn voice_capture_event(&mut self, event: crate::audio_session::CaptureEvent, events: &impl Fn(HostEvent)) {
        let Some(tools) = &self.tools else { return };
        let required = SessionPermission::VIEW | SessionPermission::TALK_TO_VIEWER;
        let ready = matches!(event, crate::audio_session::CaptureEvent::Ready);
        let result = tools.authorize(required).and_then(|ticket| {
            let revision = tools.snapshot().revision;
            tools.commit(&ticket, required, || self.voice.deliver(event, revision, self.peer))
        });
        match result {
            Some(Ok(())) if ready => events(HostEvent::Tool(SessionToolEvent::Status("麦克风已开启 · 松开 F8 关闭".into()))),
            Some(Err(error)) => {
                let _ = self.voice.release(Some(tools.snapshot().revision), self.peer);
                events(HostEvent::Tool(SessionToolEvent::Status(error.to_string())));
            }
            None => {
                let _ = self.voice.release(Some(tools.snapshot().revision), self.peer);
            }
            _ => {}
        }
    }

    fn receive_collaboration(&mut self, message: &Message, events: &impl Fn(HostEvent)) -> Result<()> {
        use crate::collaboration::{Access, Effect};
        self.refresh_collaboration();
        let Some((tools, receiver)) = self.tools.as_ref().zip(self.collaboration.as_mut()) else { return Ok(()) };
        let Some(required) = Access::new(&self.capabilities).required_permission(message.kind, false) else { return Ok(()) };
        let Some(ticket) = tools.authorize(required) else { return Ok(()) };
        let now = self.collaboration_started.elapsed().as_millis() as u64;
        tools
            .commit(&ticket, required, || {
                for effect in receiver.receive(message, now)? {
                    match effect {
                        Effect::Draw(points) => self.platform.annotation(Some(&points)),
                        Effect::Clear => self.platform.annotation(None),
                        Effect::Contacts(surface, points) => {
                            self.platform.contacts(surface, &points);
                            continue;
                        }
                        voice => {
                            if let Err(error) = self.voice.play(voice, |epoch| self.platform.start_voice_playback(epoch)) {
                                self.voice.stop_playback();
                                events(HostEvent::Tool(SessionToolEvent::Status(error.to_string())));
                            }
                            continue;
                        }
                    }
                    if !self.platform.draws_annotations(&self.capabilities) {
                        self.peer.send(message)?;
                    }
                }
                Ok(())
            })
            .unwrap_or(Ok(()))
    }

    async fn receive(&mut self, message: Message, events: &impl Fn(HostEvent)) -> Result<()> {
        if self.assist.is_some() {
            let admitted = self.capabilities.supports(SessionCapability::SessionPermissions);
            match message.kind {
                MessageKind::CapabilityOffer | MessageKind::Ping => {}
                MessageKind::ReleaseInput | MessageKind::Acknowledgement if admitted => {}
                _ => return Ok(()),
            }
        }
        if !self.platform.session_authorized() {
            return Err(self.end());
        }
        match message.kind {
            MessageKind::SessionMicrophone if self.capabilities.supports(SessionCapability::SessionMicrophone) => {
                self.platform.session_microphone(self.peer, Some(&message.payload));
            }
            MessageKind::CapabilityOffer => {
                let device = (self.assist.is_none() && !self.deny_control && self.tools.is_some()).then_some(SessionCapability::Gamepad);
                let reply = self.capabilities.receive_with_optional_device(&message.payload, device, || {
                    if !self.platform.session_authorized() {
                        return false;
                    }
                    self.gamepads = self.platform.open_gamepads().map(HostDevices::new);
                    self.gamepads.is_some()
                })?;
                if let Some(reply) = reply {
                    self.peer.send(&reply)?;
                }
                if crate::collaboration::negotiated(&self.capabilities) {
                    self.collaboration = Some(crate::collaboration::Receiver::new(crate::collaboration::Access::new(&self.capabilities)));
                }
                if let Some(scope) = self.assist {
                    let snapshot = scope.gate.snapshot().message(&self.capabilities)?.ok_or_else(|| DeskError::invalid("技术员端未协商临时协助权限"))?;
                    self.peer.send(&snapshot)?;
                }
                if let Some(tools) = &mut self.tools {
                    tools.negotiated(&self.capabilities);
                    self.publish_tool_policy(events)?;
                }
            }
            MessageKind::AnnotationUpdate | MessageKind::TouchUpdate | MessageKind::PenUpdate | MessageKind::TalkControl | MessageKind::TalkFrame => {
                self.receive_collaboration(&message, events)?;
            }
            MessageKind::SessionChat => {
                if let Some(tools) = &mut self.tools
                    && let Some(event) = tools.receive_chat(&message)?
                {
                    events(HostEvent::Tool(event));
                }
            }
            MessageKind::RecordingRequest | MessageKind::RecordingStop => {
                if let Some(tools) = &mut self.tools
                    && let Some(status) =
                        tools.recording_message(&message, self.paused || self.state.is_none(), self.platform.recording_accepts_remote_audio(), self.peer)?
                {
                    events(HostEvent::Tool(SessionToolEvent::Recording(status)));
                }
            }
            MessageKind::SessionSystemSummaryRequest => {
                if let Some(tools) = &mut self.tools {
                    tools.summary(&message, &self.capabilities, || self.platform.system_summary(), self.peer)?;
                }
            }
            MessageKind::DeviceIdentity if self.options.device_id.is_some() => {
                let mut identity: DeviceIdentity = message.read_json()?;
                if self.viewer_identity.as_ref().is_some_and(|known| known.id != identity.id) {
                    return Err(DeskError::invalid("连接中的设备标识发生变化"));
                }
                identity.name = device_display_name(&identity.name);
                if self.viewer_identity.as_ref() != Some(&identity) {
                    self.viewer_identity = Some(identity.clone());
                    events(HostEvent::ViewerIdentity(identity));
                }
            }
            MessageKind::Ping => self.peer.send(&Message::new(MessageKind::Pong, message.payload))?,
            MessageKind::Input => self.receive_input_message(message, false)?,
            MessageKind::GamepadState => self.receive_gamepad(&message)?,
            MessageKind::ReleaseInput => {
                self.release_input();
            }
            MessageKind::Acknowledgement => {
                let sequence = u32::from_be_bytes(message.payload[..].try_into().map_err(|_| DeskError::invalid("画面确认无效"))?);
                if let Some(position) = self.unacknowledged.iter().position(|(sent, _)| *sent == sequence) {
                    self.unacknowledged.remove(position);
                }
            }
            MessageKind::MediaControl => self.receive_control(MediaControl::read(&message)?).await?,
            MessageKind::CursorControl => self.configure_cursor(CursorControl::read(&message)?).await?,
            MessageKind::DisplayControl if self.displays.is_some() => match DisplayControl::read(&message)? {
                DisplayControl::Subscribe => {
                    self.display_subscribed = true;
                    self.publish_display_state(self.state.filter(|state| state.canvas_generation.is_some()))?;
                }
                DisplayControl::Select { id, display_id, keep_display } => {
                    self.display_subscribed = true;
                    self.change_display(DisplayChange::Remote(id, display_id, keep_display == Some(true) && self.platform.supports_display_windows()), events)
                        .await?;
                }
                _ => return Err(DeskError::invalid("显示器控制消息方向无效")),
            },
            MessageKind::MediaFeedback => {
                let feedback = MediaFeedback::decode(&message.payload)?;
                if self.media.frame_path() == MediaPath::Udp {
                    return self.datagram_feedback(&feedback, true);
                }
                self.delivery.feedback(&feedback, true, Instant::now());
                let update = self.media.feedback(&feedback);
                self.apply_media_update(update)?;
            }
            MessageKind::StreamSettingsRequest => {
                let request: StreamSettingsRequest = message.read_json()?;
                self.apply_settings(request, events).await?;
            }
            MessageKind::SessionPauseRequest => {
                let request: SessionPauseRequest = message.read_json()?;
                if request.paused {
                    if let Some((pending, _, _, _)) = self.pending_effects.take() {
                        self.reply_effects(Some(pending.id), Some("共享已暂停".into()), events)?;
                    }
                    self.platform.clear_session_effects();
                    self.publish_effects_change(events)?;
                    self.stop_recording(false, events)?;
                }
                self.release_input();
                if self.paused && !request.paused {
                    self.interrupt_media()?;
                }
                let error = match self.platform.set_paused(request.paused).await {
                    Ok(()) => {
                        self.reset_backlog();
                        self.paused = request.paused;
                        self.paused_keeps_input = self.paused && self.input_only && self.options.allow_control && request.keep_input == Some(true);
                        self.platform.set_pointer_spans_desktop(self.paused_keeps_input);
                        self.audio.pause(self.paused);
                        self.datagrams.pause(self.paused);
                        if let Some(clipboard) = &self.clipboard {
                            clipboard.preferences(self.options.clipboard, !self.paused)?;
                        }
                        if self.paused
                            && let Some(abort) = self.media.paused()
                        {
                            self.send_control(abort)?;
                        }
                        self.sync_gate();
                        if !self.paused {
                            self.send_current_cursor()?;
                        }
                        events(HostEvent::Paused(self.paused));
                        None
                    }
                    Err(error) => Some(error.to_string()),
                };
                let result = SessionPauseResult { id: request.id, paused: self.paused, error };
                self.peer.send(&Message::json(MessageKind::SessionPauseResult, &result)?)?;
            }
            MessageKind::ControlStatus => {
                if !message.payload.is_empty() {
                    return Err(DeskError::invalid("控制权限订阅消息无效"));
                }
                self.control_subscribed = true;
                let status = ControlStatus { can_control: self.options.allow_control };
                self.peer.send(&Message::json(MessageKind::ControlStatus, &status)?)?;
            }
            MessageKind::SessionTermination => {
                let notice: SessionTermination = message.read_json()?;
                if notice.operation != TerminationOperation::Subscribe {
                    return Err(DeskError::invalid("结束连接消息方向无效"));
                }
                self.termination_subscribed = true;
            }
            MessageKind::AudioControl if self.supports_audio => {
                self.audio.control(&message, self.platform, self.paused, self.peer, self.capabilities.supports(SessionCapability::SurroundSystemAudio))?
            }
            MessageKind::TypeTextRequest if self.platform.supports_type_text() => {
                let mut req: TypeTextRequest = message.read_json()?;
                if !req.cancel {
                    req.text = req.text.replace("\r\n", "\n").replace('\r', "\n");
                }
                req.validate()?;
                let reply = if req.cancel {
                    TypeTextResult { id: req.id, typed_count: 0, cancelled: true, error: None }
                } else if !self.options.allow_control || self.pause_blocks_input() || self.state.is_none() || self.canvas_transition || !self.check_canvas() {
                    TypeTextResult { id: req.id, typed_count: 0, cancelled: false, error: Some("当前未允许远端控制或会话已暂停".into()) }
                } else {
                    match self.platform.type_text(&req.text, req.submit_return) {
                        Ok(typed) => {
                            TypeTextResult { id: req.id, typed_count: typed.min(TypeTextRequest::MAXIMUM_CHARACTER_COUNT), cancelled: false, error: None }
                        }
                        Err(err) => {
                            let text: String = err.to_string().chars().filter(|c| !c.is_control()).take(240).collect();
                            TypeTextResult {
                                id: req.id,
                                typed_count: 0,
                                cancelled: false,
                                error: Some(if text.is_empty() { "无法输入文字".into() } else { text }),
                            }
                        }
                    }
                };
                self.peer.send(&Message::json(MessageKind::TypeTextResult, &reply)?)?;
            }
            MessageKind::SessionEffectsRequest => {
                let request: SessionEffectsRequest = message.read_json()?;
                self.request_effects(request, events).await?;
            }
            MessageKind::DesktopActionRequest if self.platform.supports_desktop_actions() => {
                let req: DesktopActionRequest = message.read_json()?;
                let action = req.action;
                let required = action.required_session_permissions();
                let ticket = self.tools.as_ref().and_then(|tools| tools.authorize(required));
                let allowed = self.tools.as_ref().map_or(self.options.allow_control, |_| ticket.is_some());
                let (outcome, error) = if self.paused || self.state.is_none() || !allowed {
                    (DesktopPowerOutcome::Denied, Some("当前未允许远端控制".into()))
                } else if action == RemoteDesktopAction::ShowDesktop && !self.platform.supports_show_desktop() {
                    (DesktopPowerOutcome::Failed, Some("当前系统不支持显示远端桌面".into()))
                } else if action.is_power_action() && !self.platform.supports_system_action(action) {
                    (DesktopPowerOutcome::Failed, Some("当前系统不支持该远端操作".into()))
                } else if action.is_power_action() && self.platform.reports_async_power_outcomes() {
                    self.release_input();
                    (self.platform.submit_power_action(action, ticket).await, None)
                } else {
                    self.release_input();
                    let result = match self.tools.as_ref().zip(ticket.as_ref()) {
                        Some((tools, ticket)) if !tools.has_shared_policy() => tools.commit(ticket, required, || self.platform.desktop_action(action)),
                        // Android's bridge validates the latest permission under its event queue lock.
                        _ => Some(self.platform.desktop_action(action)),
                    };
                    match result {
                        Some(Ok(())) => (DesktopPowerOutcome::Submitted, None),
                        Some(Err(error)) => {
                            let detail: String = error.to_string().chars().filter(|c| !c.is_control()).take(240).collect();
                            (DesktopPowerOutcome::Failed, Some(if detail.is_empty() { "无法执行远端动作".into() } else { detail }))
                        }
                        None => (DesktopPowerOutcome::Denied, Some("当前未允许远端控制".into())),
                    }
                };
                let result = DesktopActionResult::for_power_action(&req, outcome, error, &self.capabilities);
                self.peer.send(&Message::json(MessageKind::DesktopActionResult, &result)?)?;
            }
            kind if SessionClipboard::accepts(kind) => {
                self.clipboard.as_ref().ok_or_else(|| DeskError::invalid("尚未协商自动剪贴板"))?.receive(message)?;
            }
            MessageKind::Clipboard => {
                let text = String::from_utf8(message.payload).ok().filter(|text| text.len() <= wire::MAXIMUM_CLIPBOARD_BYTES);
                let text = text.ok_or_else(|| DeskError::invalid("剪贴板文字过大或编码无效"))?;
                if self.options.clipboard
                    && let Err(error) = self.platform.set_clipboard_text(&text)
                {
                    log::warn!("clipboard text from the viewer was not stored: {error}");
                }
            }
            MessageKind::RequestClipboard => {
                let text = if self.options.clipboard { self.platform.clipboard_text() } else { None };
                if let Some(text) = text.filter(|text| text.len() <= wire::MAXIMUM_CLIPBOARD_BYTES) {
                    self.peer.send(&Message::new(MessageKind::Clipboard, text.into_bytes()))?;
                }
            }
            _ => return Err(DeskError::invalid("收到当前角色不支持的消息")),
        }
        Ok(())
    }

    async fn apply_settings(&mut self, request: StreamSettingsRequest, events: &impl Fn(HostEvent)) -> Result<()> {
        self.display_query = None;
        self.reset_backlog();
        let old_window = self.window.clone();
        if self.state.is_some() {
            self.change_display(DisplayChange::Refresh, events).await?;
        }
        let display_restarted = !Arc::ptr_eq(&old_window, &self.window);
        let adaptive = self.platform.supports_adaptive_video();
        let previous_codec = self.video_codec;
        let codec = match request.codec {
            Some(VideoCodec::Av1) if self.av1_offered => VideoCodec::Av1,
            Some(VideoCodec::Hevc) if self.hevc_offered => VideoCodec::Hevc,
            _ => VideoCodec::H264,
        };
        let codec = if request.chroma_subsampling.is_none_or(|chroma| chroma == crate::messages::ChromaSubsampling::Yuv420) { codec } else { VideoCodec::H264 };
        let previous_main10 = self.main10_requested;
        let main10_pq = codec == VideoCodec::Hevc
            && self.main10_offered
            && request.main10_decode_color_v1.as_ref() == Some(&crate::messages::VideoColorProfile::main10_pq());
        let same_format = codec == previous_codec && main10_pq == previous_main10;
        let reply = |state: VideoStreamState, actual_codec, error: Option<String>, restarted: bool| StreamSettingsResult {
            id: request.id,
            state,
            error,
            codec: request.codec.map(|_| actual_codec),
            chroma_subsampling: request.chroma_subsampling.map(|_| crate::messages::ChromaSubsampling::Yuv420),
            restarts_stream: adaptive.then_some(restarted),
        };
        let requested = match request.settings.validate_control_values() {
            Ok(()) => {
                let limit = if self.keeps_display { self.options.limit.limited_to(&ADDITIONAL_DISPLAY_BUDGET) } else { self.options.limit };
                request.settings.limited_to(&limit)
            }
            Err(error) => {
                // Before the stream exists there is no state to report; the request is answered once it does.
                let restarted = self.state.is_none() || display_restarted;
                let state = match self.state {
                    Some(state) => state,
                    None => self.start(self.options.preferred.limited_to(&self.options.limit).legacy_compatible(), events).await?,
                };
                return self.peer.send(&Message::json(MessageKind::StreamSettingsResult, &reply(state, self.video_codec, Some(error.to_string()), restarted))?);
            }
        };
        let in_place = adaptive && request.in_place_bitrate_v1 == Some(true);
        self.adaptive_viewer |= in_place;
        if let Some(mut state) = self.state
            && same_format
            && in_place
            && !display_restarted
            && self.media.gate() == Gate::Open
            && state.settings.megabits != requested.megabits
            && state.settings.longest_edge == requested.longest_edge
            && state.settings.frames_per_second == requested.frames_per_second
        {
            match self.platform.set_bitrate(requested.megabits).await {
                Ok(()) => {
                    state.settings = requested;
                    self.state = Some(state);
                    if let Some(frames) = &mut self.udp_frames {
                        frames.set_bitrate(requested.megabits, Instant::now());
                    }
                    self.report.video(state, self.video_codec);
                    events(HostEvent::Streaming(state));
                    return self.peer.send(&Message::json(MessageKind::StreamSettingsResult, &reply(state, self.video_codec, None, false))?);
                }
                Err(error) => log::info!("encoder could not change bitrate in place: {error}"),
            }
        }
        let result = match self.state {
            Some(state) if state.settings == requested && same_format => reply(state, self.video_codec, None, display_restarted),
            previous => match self.start_codec(requested, codec, main10_pq, events).await {
                Ok(state) => reply(state, self.video_codec, None, true),
                Err(error) if codec == VideoCodec::Av1 => {
                    self.av1_offered = false;
                    log::warn!("AV1 stream settings {requested:?} failed; opening H.264: {error}");
                    reply(self.start_codec(requested, VideoCodec::H264, false, events).await?, self.video_codec, Some(error.to_string()), true)
                }
                Err(error) => {
                    // The failed attempt stopped the stream. Return to what worked, or end the session.
                    let Some(previous) = previous else { return Err(error) };
                    log::warn!("stream settings {requested:?} failed, restoring {:?}: {error}", previous.settings);
                    reply(self.start_codec(previous.settings, previous_codec, previous_main10, events).await?, self.video_codec, Some(error.to_string()), true)
                }
            },
        };
        self.peer.send(&Message::json(MessageKind::StreamSettingsResult, &result)?)
    }
}

async fn next_frame(frames: &mut Option<mpsc::UnboundedReceiver<CapturedFrame>>) -> Option<CapturedFrame> {
    match frames {
        Some(frames) => frames.recv().await,
        None => std::future::pending().await,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // The first heartbeat can complete between any two control messages.
    // Keep message order strict for tests that also check for duplicates.
    async fn next_control(events: &mut mpsc::Receiver<PeerEvent>) -> Message {
        loop {
            match events.recv().await.expect("control channel ended") {
                PeerEvent::RoundTrip(_) => continue,
                PeerEvent::Message(message) => return message,
                PeerEvent::Closed(reason) => panic!("host ended early: {reason}"),
                PeerEvent::AssistanceInput(..) => panic!("unexpected assistance input on a control channel"),
            }
        }
    }

    async fn receive_kind(events: &mut mpsc::Receiver<PeerEvent>, kind: MessageKind) -> Message {
        loop {
            let message = next_control(events).await;
            if message.kind == kind {
                return message;
            }
        }
    }

    #[test]
    fn sustained_udp_backlog_only_limits_the_encoder_and_recovers_after_one_second() {
        use crate::media::MediaFrame;
        use crate::video::{EncodedFrame, VideoPacket};
        let now = Instant::now();
        let stream = MediaStreamId { session_id: uuid::Uuid::new_v4(), transport_epoch: 1, codec_epoch: 1 };
        let settings = StreamSettings::new(1920, 60, 8);
        let state = VideoStreamState { canvas_generation: None, canvas_binding: None, width: 640, height: 360, settings };
        let mut queue = DatagramFrames::new(stream, settings, FragmentFeatures::default(), now, LossHistory::default());
        let mut avcc = 130_000u32.to_be_bytes().to_vec();
        avcc.push(0x65);
        avcc.resize(130_004, 1);
        let packet = VideoPacket::h264(1, EncodedFrame { codec: VideoCodec::H264, vps: vec![], avcc, sps: vec![0x67], pps: vec![0x68] });
        let frame = MediaFrame::new(stream, 1, packet).unwrap();
        let queued = queue.insert(frame, now, Duration::ZERO).unwrap();
        assert!(queued >= Duration::from_millis(100));
        let mut limit = UdpBacklog::default();
        let mut update = |ms, prediction| limit.observe(now + Duration::from_millis(ms), queue.backlog_duration(), prediction, state.settings.megabits);
        assert_eq!(update(0, true), None);
        assert_eq!(update(49, true), None);
        assert_eq!(update(50, false), None);
        assert_eq!(update(51, true), Some(4));
        assert_eq!(state.settings, settings);
        assert_eq!(queue.backlog_duration(), queued);
        let mut recover = |ms, depth| limit.observe(now + Duration::from_millis(ms), Duration::from_millis(depth), false, settings.megabits);
        assert_eq!(recover(60, 35), None);
        assert_eq!(recover(1059, 36), None);
        assert_eq!(recover(1060, 35), None);
        assert_eq!(recover(2059, 0), None);
        assert_eq!(recover(2060, 0), Some(8));
    }

    #[test]
    fn settings_change_clears_udp_limit_and_rebases_future_recovery() {
        let now = Instant::now();
        let mut state =
            VideoStreamState { canvas_generation: None, canvas_binding: None, width: 640, height: 360, settings: StreamSettings::new(1920, 30, 12) };
        let mut limit = UdpBacklog::default();
        let mut request = StreamSettingsRequest::new(StreamSettings::new(1920, 30, 6));
        request.in_place_bitrate_v1 = Some(true);
        for target in [12, 6] {
            let depth = Duration::from_millis(100);
            assert_eq!(limit.observe(now, depth, true, state.settings.megabits), None);
            assert_eq!(limit.observe(now + Duration::from_millis(50), depth, true, state.settings.megabits), Some(target / 2));
            assert_eq!(limit.reset(Some(state)), Some(target));
            assert_eq!(limit.reset(Some(state)), None);
            state.settings = request.settings;
        }
    }

    #[tokio::test]
    async fn blocked_notices_require_agreement_and_have_independent_ten_second_windows() {
        use crate::peer::{self, PeerConfig};
        fn pair() -> (PeerHandle, PeerHandle, mpsc::Receiver<PeerEvent>) {
            let (a, b) = tokio::io::duplex(4096);
            let (sender, _) = peer::spawn(a, PeerConfig::default());
            let (receiver, events) = peer::spawn(b, PeerConfig::default());
            (sender, receiver, events)
        }
        async fn expect(events: &mut mpsc::Receiver<PeerEvent>, kind: MessageKind) {
            let message = tokio::time::timeout(Duration::from_secs(2), next_control(events)).await.unwrap_or_else(|_| panic!("missing {kind:?}"));
            assert_eq!(message.kind, kind);
            if kind == MessageKind::InputBlockNotice {
                assert_eq!(message.payload, [1]);
            }
        }
        let (a, _left, mut first) = pair();
        let (b, _right, mut second) = pair();
        let (mut one, mut two) = (InputBlockNotices::default(), InputBlockNotices::default());
        let now = Instant::now();
        let local = &[SessionCapability::InputBlockNotice];
        let mut caps = SessionCapabilities::host(true, local);
        one.notify(&a, &caps, now);
        let mut legacy = caps.clone();
        legacy.receive(&[]).unwrap();
        one.notify(&a, &legacy, now);
        let marker = Message::empty(MessageKind::ReleaseInput);
        a.send(&marker).unwrap();
        expect(&mut first, marker.kind).await;
        caps.receive(&SessionCapabilities::viewer(true, local).initial_offer().unwrap().payload).unwrap();
        one.notify(&a, &caps, now);
        one.notify(&a, &caps, now + Duration::from_millis(9999));
        a.send(&marker).unwrap();
        b.send(&marker).unwrap();
        expect(&mut first, MessageKind::InputBlockNotice).await;
        expect(&mut first, marker.kind).await;
        expect(&mut second, marker.kind).await;
        two.notify(&b, &caps, now + Duration::from_secs(1));
        expect(&mut second, MessageKind::InputBlockNotice).await;
        one.notify(&a, &caps, now + Duration::from_secs(10));
        expect(&mut first, MessageKind::InputBlockNotice).await;
    }

    #[test]
    fn delivery_delay_excludes_repaired_frames_and_relearns_the_baseline_on_switch() {
        let now = Instant::now();
        let stream = MediaStreamId { session_id: Uuid::new_v4(), transport_epoch: 1, codec_epoch: 1 };
        let mut samples = DeliverySamples::default();
        let probe = |samples: &mut DeliverySamples, stream, frame_id, delay, pristine| {
            let header = MediaFrameHeader { stream, frame_id, is_idr: false };
            samples.submitted(header, now, Duration::from_millis(5));
            let feedback = MediaFeedback::new(FeedbackKind::Reassembled, header).unwrap();
            samples.feedback(&feedback, pristine, now + Duration::from_millis(delay));
        };
        for frame in 2..=4 {
            probe(&mut samples, stream, frame, 25, true);
        }
        assert_eq!(samples.take_window(now), Some(0.0));
        for frame in 5..=7 {
            probe(&mut samples, stream, frame, 65, true);
        }
        probe(&mut samples, stream, 8, 1_000, false);
        assert_eq!(samples.take_window(now + Duration::from_secs(1)), Some(40.0));
        let replacement = MediaStreamId { transport_epoch: 2, codec_epoch: 2, ..stream };
        for frame in 2..=4 {
            probe(&mut samples, replacement, frame, 80, true);
        }
        assert_eq!(samples.take_window(now + Duration::from_secs(2)), Some(0.0));
    }

    #[test]
    fn a_gate_change_fences_queued_frames_and_only_one_keyframe_consumes_the_permit() {
        let (frames, mut queue) = mpsc::unbounded_channel();
        let window = Arc::new(Mutex::new(FrameWindow::new(Gate::Open)));
        let sink = FrameSink { frames, window: window.clone() };
        let key = EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67, 1], pps: vec![0x68, 2], avcc: vec![0, 0, 0, 2, 0x65, 3] };
        let delta = EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![0, 0, 0, 2, 0x41, 4] };
        assert_eq!(sink.available_credit(), FrameSink::WINDOW);
        assert_eq!(sink.try_submit(key.clone()), FrameSubmission::Queued);
        window.lock().unwrap().set_gate(Gate::Closed);
        assert!(!sink.has_credit());
        assert_eq!(sink.try_submit(delta.clone()), FrameSubmission::Dropped);
        window.lock().unwrap().set_gate(Gate::One);
        assert_eq!(sink.available_credit(), 1, "the asynchronous encoder has only the opening slot");
        assert_eq!(sink.try_submit(delta.clone()), FrameSubmission::Dropped);
        assert!(sink.has_credit(), "a dependent frame was finishing when capture heard the request");
        assert_eq!(sink.try_submit(key.clone()), FrameSubmission::Queued);
        window.lock().unwrap().set_gate(Gate::One);
        assert!(!sink.has_credit(), "unrelated messages cannot reopen the permit");
        assert_eq!(sink.try_submit(delta), FrameSubmission::Dropped);
        assert_eq!(sink.try_submit(key), FrameSubmission::Dropped);
        let stale = queue.try_recv().unwrap();
        let current = queue.try_recv().unwrap();
        assert_ne!(stale.generation, current.generation);
        assert_eq!(current.generation, window.lock().unwrap().generation);
        assert!(queue.try_recv().is_err());
        assert_eq!(sink.outstanding(), 2);
    }

    #[test]
    fn credits_shrink_without_evicting_frames_and_the_byte_budget_follows_each_receipt() {
        let (frames, mut queue) = mpsc::unbounded_channel();
        let window = Arc::new(Mutex::new(FrameWindow::new(Gate::Open)));
        window.lock().unwrap().limit = window::MAX_DYNAMIC_FRAMES;
        let sink = FrameSink { frames, window: window.clone() };
        let sized = |bytes| EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![0; bytes - 8] };
        let cost = window::MAX_BUFFERED_BYTES / 3;
        for _ in 0..3 {
            assert_eq!(sink.try_submit(sized(cost)), FrameSubmission::Queued);
        }
        assert_eq!(sink.try_submit(sized(12)), FrameSubmission::Dropped);
        let oldest = queue.try_recv().unwrap();
        let next = queue.try_recv().unwrap();
        window.lock().unwrap().limit = 2;
        drop(next);
        assert_eq!(sink.outstanding(), 2);
        assert!(!sink.has_credit());
        drop(oldest);
        assert!(sink.has_credit());
        assert_eq!(window.lock().unwrap().bytes, cost);
        assert_eq!(sink.try_submit(sized(12)), FrameSubmission::Queued);
        drop(queue);
        assert_eq!(window.lock().unwrap().bytes, 0);
    }

    #[test]
    fn a_full_window_drops_frames_without_consuming_credit_and_a_closed_receiver_stops_capture() {
        let (frames, queue) = mpsc::unbounded_channel();
        let sink = FrameSink { frames, window: Arc::new(Mutex::new(FrameWindow::new(Gate::Open))) };
        let frame = EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![0, 0, 0, 2, 0x41, 1] };
        for _ in 0..FrameSink::WINDOW {
            assert_eq!(sink.try_submit(frame.clone()), FrameSubmission::Queued);
        }
        assert_eq!(sink.try_submit(frame.clone()), FrameSubmission::Dropped);
        assert!(sink.submit(frame.clone()));
        assert_eq!(queue.len(), FrameSink::WINDOW);
        assert_eq!(sink.outstanding(), FrameSink::WINDOW);
        drop(queue);
        assert_eq!(sink.try_submit(frame.clone()), FrameSubmission::Closed);
        assert!(!sink.submit(frame));
        assert_eq!(sink.outstanding(), 0);
    }

    #[tokio::test]
    async fn cursor_shapes_remain_reliable_and_position_uses_one_sequence_across_paths() {
        use crate::peer::{self, PeerConfig};
        let address = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        let offer = MediaControl {
            operation: MediaOperation::Offer,
            session_id: Some(Uuid::new_v4()),
            datagram_key: Some(vec![19; 32]),
            path: Some("udp".into()),
            ..crate::media::ViewerMedia::request()
        };
        let mut host = DatagramPath::new(Some(address));
        let mut viewer = DatagramPath::new(Some(address));
        assert!(host.offer(&offer, true));
        assert!(viewer.offer(&offer, false));
        let (left, right) = tokio::io::duplex(8192);
        let (reliable, _reverse) = peer::spawn(left, PeerConfig::default());
        let (_receiver, mut input) = peer::spawn(right, PeerConfig::default());
        let mut cursor = HostCursor { id: Uuid::new_v4(), epoch: 1, revision: 0, sequence: 0, samples: None, previous: None };
        let sample = |x| HostCursorSample { image: None, inside_display: true, x, y: 0.25 };
        tokio::time::timeout(Duration::from_secs(4), async {
            assert!(matches!(host.next().await, PathEvent::Verified));
            assert!(matches!(viewer.next().await, PathEvent::Verified));
            cursor.send_sample(&reliable, Some(&host), sample(0.25)).unwrap();
            let shape = next_control(&mut input).await;
            assert_eq!(shape.kind, MessageKind::CursorShape);
            assert_eq!(CursorShape::decode(&shape.payload).unwrap().revision, 1);
            let PathEvent::Record(6, record) = viewer.next().await else { panic!("expected cursor datagram") };
            let first = CursorPosition::decode(&record[1..]).unwrap();
            assert_eq!((first.cursor_id, first.epoch, first.sequence, first.x), (cursor.id, 1, 1, 0.25));
            host.retire();
            cursor.send_sample(&reliable, Some(&host), sample(0.5)).unwrap();
            let fallback = next_control(&mut input).await;
            assert_eq!(fallback.kind, MessageKind::CursorPosition);
            let next = CursorPosition::decode(&fallback.payload).unwrap();
            assert_eq!((next.cursor_id, next.epoch, next.sequence, next.x), (first.cursor_id, first.epoch, 2, 0.5));
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn desktop_interruption_releases_input_and_retires_the_frame_sink_before_reconnect() {
        use crate::peer::{self, PeerConfig};

        struct Desktop {
            state: watch::Receiver<Option<DesktopWait>>,
            sink: Option<FrameSink>,
            actions: mpsc::UnboundedSender<Vec<InjectOp>>,
        }

        impl HostPlatform for Desktop {
            fn desktop_interrupted(&self) -> impl Future<Output = DesktopWait> + Send + 'static {
                let mut state = self.state.clone();
                async move { state.wait_for(Option::is_some).await.unwrap().unwrap() }
            }
            fn display_size(&mut self) -> Result<(u32, u32)> {
                Ok((640, 360))
            }
            async fn configure(&mut self, settings: StreamSettings, sink: FrameSink) -> Result<VideoStreamState> {
                self.sink = Some(sink);
                Ok(VideoStreamState { canvas_generation: None, canvas_binding: None, width: 640, height: 360, settings })
            }
            async fn request_key_frame(&mut self) -> Result<()> {
                Ok(())
            }
            async fn set_paused(&mut self, _: bool) -> Result<()> {
                Ok(())
            }
            fn inject(&mut self, ops: &[InjectOp]) -> bool {
                if !ops.is_empty() {
                    self.actions.send(ops.to_vec()).unwrap();
                }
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

        let (left, right) = tokio::io::duplex(65536);
        let (host, incoming) = peer::spawn(left, PeerConfig::default());
        let (viewer, mut events) = peer::spawn(right, PeerConfig::default());
        let (_commands, queue) = mpsc::unbounded_channel();
        let (state, monitored) = watch::channel(None);
        let (actions, mut injected) = mpsc::unbounded_channel();
        let mut desktop = Desktop { state: monitored, sink: None, actions };
        let settings = StreamSettings::new(640, 15, 3);
        let options = HostOptions {
            name: "test".into(),
            device_id: None,
            allow_control: true,
            clipboard: false,
            preferred: settings,
            limit: settings,
            modifiers: Default::default(),
            preferred_display: None,
        };
        let session = run(host, incoming, &mut desktop, options, queue, |_| {});
        let scenario = async {
            let hello: Hello = receive_kind(&mut events, MessageKind::Hello).await.read_json().unwrap();
            assert_eq!(hello.session_effects, None);
            assert_eq!(hello.session_lock_v1, None);
            let subscribe = SessionTermination { operation: TerminationOperation::Subscribe, desktop: None };
            viewer.send(&Message::json(MessageKind::SessionTermination, &subscribe).unwrap()).unwrap();
            let request = StreamSettingsRequest::new(settings);
            viewer.send(&Message::json(MessageKind::StreamSettingsRequest, &request).unwrap()).unwrap();
            receive_kind(&mut events, MessageKind::StreamSettingsResult).await;
            let effects = SessionEffectsRequest {
                id: Uuid::new_v4(),
                state: SessionEffectsState { privacy: true, muted: true, lock_on_disconnect: true, dim_built_in_display: true },
            };
            viewer.send(&Message::json(MessageKind::SessionEffectsRequest, &effects).unwrap()).unwrap();
            let reply: SessionEffectsResult = receive_kind(&mut events, MessageKind::SessionEffectsResult).await.read_json().unwrap();
            assert_eq!(reply.id, Some(effects.id));
            assert_eq!(reply.state, SessionEffectsState::default());
            assert!(reply.error.unwrap().contains("此会话未提供"));
            let mut down = RemoteInput::new(InputKind::KeyDown);
            down.key_code = 8;
            viewer.send(&Message::json(MessageKind::Input, &down).unwrap()).unwrap();
            let sent = injected.recv().await.unwrap();
            let key = sent
                .iter()
                .find_map(|op| match *op {
                    InjectOp::Key { key, down: true } => Some(key),
                    _ => None,
                })
                .expect("the viewer's key was pressed");
            state.send_replace(Some(DesktopWait::Locked));
            viewer.send(&Message::json(MessageKind::Input, &RemoteInput::new(InputKind::Move)).unwrap()).unwrap();
            assert_eq!(injected.recv().await.unwrap(), [InjectOp::Key { key, down: false }]);
            let notice = receive_kind(&mut events, MessageKind::SessionTermination).await;
            assert_eq!(notice.read_json::<SessionTermination>().unwrap().desktop, Some(DesktopWait::Locked));
        };
        let (reason, ()) = tokio::time::timeout(Duration::from_secs(2), async { tokio::join!(session, scenario) }).await.unwrap();
        assert_eq!(reason.to_string(), DesktopWait::Locked.message());
        assert!(injected.try_recv().is_err());
        let frame = EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![0, 0, 0, 2, 0x41, 1] };
        assert_eq!(desktop.sink.unwrap().try_submit(frame), FrameSubmission::Closed);
    }

    struct DatagramSession {
        viewer: PeerHandle,
        from_host: mpsc::Receiver<PeerEvent>,
        path: DatagramPath,
        ready: MediaControl,
        sink: FrameSink,
        operations: mpsc::UnboundedReceiver<Vec<InjectOp>>,
        commands: mpsc::UnboundedSender<HostCommand>,
    }

    async fn datagram_session(allow_control: bool, check: impl AsyncFnOnce(DatagramSession)) -> DeskError {
        use crate::media::{ViewerMedia, ViewerMediaEvent};
        use crate::messages::StreamSettingsRequest;
        use crate::peer::{self, PeerConfig};
        struct Desktop {
            ops: mpsc::UnboundedSender<Vec<InjectOp>>,
            sinks: mpsc::UnboundedSender<FrameSink>,
        }
        impl HostPlatform for Desktop {
            fn display_size(&mut self) -> Result<(u32, u32)> {
                Ok((640, 360))
            }
            async fn configure(&mut self, settings: StreamSettings, sink: FrameSink) -> Result<VideoStreamState> {
                self.sinks.send(sink).unwrap();
                Ok(VideoStreamState { canvas_generation: None, canvas_binding: None, width: 640, height: 360, settings })
            }
            async fn request_key_frame(&mut self) -> Result<()> {
                Ok(())
            }
            async fn set_paused(&mut self, _: bool) -> Result<()> {
                Ok(())
            }
            fn inject(&mut self, ops: &[InjectOp]) -> bool {
                if !ops.is_empty() {
                    self.ops.send(ops.to_vec()).unwrap();
                }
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
        let address = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        let (a, b) = tokio::io::duplex(65536);
        let (host, incoming) = peer::spawn(a, PeerConfig::default());
        let (viewer, mut from_host) = peer::spawn(b, PeerConfig::default());
        let (commands, queue) = mpsc::unbounded_channel();
        let (ops, operations) = mpsc::unbounded_channel();
        let (sinks, mut capture) = mpsc::unbounded_channel();
        let mut platform = Desktop { ops, sinks };
        let settings = StreamSettings::new(1920, 30, 8);
        let options = HostOptions {
            name: "test".into(),
            device_id: None,
            allow_control,
            clipboard: false,
            preferred: settings,
            limit: settings,
            modifiers: MacModifierMapping::Standard,
            preferred_display: None,
        };
        let (verified, mut bound) = mpsc::unbounded_channel();
        let connections = HostConnections {
            datagram: Some(address),
            relay_assist: Some(Arc::new(move |peer, secret| {
                let _ = verified.send((peer, secret));
            })),
            ..Default::default()
        };
        let session = run_with_auxiliary(host, incoming, &mut platform, options, queue, |_| {}, connections);
        let exchange = async {
            receive_kind(&mut from_host, MessageKind::Hello).await;
            viewer.send(&Message::empty(MessageKind::ControlStatus)).unwrap();
            receive_kind(&mut from_host, MessageKind::ControlStatus).await;
            viewer.send(&Message::json(MessageKind::StreamSettingsRequest, &StreamSettingsRequest::new(settings)).unwrap()).unwrap();
            receive_kind(&mut from_host, MessageKind::StreamSettingsResult).await;
            let mut media = ViewerMedia::default();
            let mut request = ViewerMedia::request();
            media.request_interactive(&mut request);
            request.peer_assist_v1 = Some(true);
            request.relay_routing = Some(true);
            media.set_udp_available(true);
            viewer.send(&request.message().unwrap()).unwrap();
            let offer = MediaControl::read(&receive_kind(&mut from_host, MessageKind::MediaControl).await).unwrap();
            assert_eq!(offer.datagram_interactive, Some(true));
            assert_eq!(offer.reliable_input_v1, Some(true));
            assert_eq!(offer.stream_input_v1, None);
            assert_eq!(offer.peer_assist_v1, Some(true));
            assert!(bound.try_recv().is_err(), "the offer alone authorized peer assistance");
            let mut path = DatagramPath::new(Some(address));
            assert!(path.offer(&offer, false));
            media.control(&offer, Instant::now()).unwrap();
            assert!(matches!(path.next().await, PathEvent::Verified));
            let (source, secret) = bound.recv().await.unwrap();
            assert!(source.ip().is_loopback() && source.port() != 0);
            assert_eq!(Some(secret.secret), path.peer_assist_secret());
            let mut publication = secret.subscribe([7; 16]).expect("the first UDP offer must bind the control channel");
            publication.publish(&[]);
            let candidates = MediaControl::read(&receive_kind(&mut from_host, MessageKind::MediaControl).await).unwrap();
            assert_eq!(candidates.session_id, offer.session_id);
            assert_eq!(candidates.peer_datagram_id, Some(vec![7; 16]));
            let [ViewerMediaEvent::Send(prepare)] = &media.set_udp_verified(true, Instant::now()).unwrap()[..] else { panic!("expected prepare") };
            viewer.send(prepare).unwrap();
            let ready = MediaControl::read(&receive_kind(&mut from_host, MessageKind::MediaControl).await).unwrap();
            assert_eq!(ready.operation, MediaOperation::Ready);
            let sink = capture.recv().await.unwrap();
            check(DatagramSession { viewer, from_host, path, ready, sink, operations, commands }).await;
        };
        let (reason, ()) = tokio::time::timeout(Duration::from_secs(6), async { tokio::join!(session, exchange) }).await.unwrap();
        reason
    }

    #[tokio::test]
    async fn udp_video_uses_only_matching_reliable_decoded_receipts_to_reopen_the_window() {
        use crate::media::fragment::{ReceiveEvent, Receiver};

        async fn receive_video(path: &mut DatagramPath, frames: &mut Receiver) -> MediaFrameHeader {
            loop {
                if let PathEvent::Record(3, data) = path.next().await {
                    for event in frames.push(&data[1..], Instant::now()).unwrap() {
                        if let ReceiveEvent::Frame(frame) = event {
                            frames.decoded(frame.header, Instant::now());
                            return frame.header;
                        }
                    }
                }
            }
        }
        async fn barrier(viewer: &PeerHandle, from_host: &mut mpsc::Receiver<PeerEvent>) {
            viewer.send(&Message::empty(MessageKind::ControlStatus)).unwrap();
            let status: ControlStatus = receive_kind(from_host, MessageKind::ControlStatus).await.read_json().unwrap();
            assert!(!status.can_control);
        }
        datagram_session(false, async |session| {
            let DatagramSession { viewer, mut from_host, mut path, mut ready, sink, commands, .. } = session;
            let stream = MediaStreamId {
                session_id: ready.session_id.unwrap(),
                transport_epoch: ready.transport_epoch.unwrap(),
                codec_epoch: ready.codec_epoch.unwrap(),
            };
            let mut frames = Receiver::new(stream);
            viewer.send(&ready.message().unwrap()).unwrap();
            barrier(&viewer, &mut from_host).await;
            let key = EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67, 1], pps: vec![0x68, 2], avcc: vec![0, 0, 0, 2, 0x65, 3] };
            assert_eq!(sink.try_submit(key), FrameSubmission::Queued);
            assert_eq!(receive_video(&mut path, &mut frames).await.frame_id, 1);
            ready.operation = MediaOperation::DecodedReady;
            viewer.send(&ready.message().unwrap()).unwrap();
            let commit = MediaControl::read(&receive_kind(&mut from_host, MessageKind::MediaControl).await).unwrap();
            assert_eq!(commit.operation, MediaOperation::Commit);
            ready.operation = MediaOperation::Committed;
            viewer.send(&ready.message().unwrap()).unwrap();
            frames.committed(stream, Instant::now());
            barrier(&viewer, &mut from_host).await;
            // Lose every UDP receipt. More than a full window must still pass through the repair cache.
            let send = |kind, header| viewer.send(&MediaFeedback::new(kind, header).unwrap().message()).unwrap();
            let delta = EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![0, 0, 0, 2, 0x41, 4] };
            let mut previous = None;
            for _ in 0..4 {
                assert_eq!(sink.try_submit(delta.clone()), FrameSubmission::Queued);
                receive_video(&mut path, &mut frames).await;
                assert_eq!(sink.try_submit(delta.clone()), FrameSubmission::Queued);
                let header = receive_video(&mut path, &mut frames).await;
                if let Some(old) = previous {
                    send(FeedbackKind::Decoded, old);
                }
                let stale = MediaStreamId { codec_epoch: stream.codec_epoch + 1, ..stream };
                send(FeedbackKind::Decoded, MediaFrameHeader { stream: stale, ..header });
                send(FeedbackKind::Decoded, MediaFrameHeader { frame_id: header.frame_id + 1, ..header });
                send(FeedbackKind::Decoded, MediaFrameHeader { is_idr: true, ..header });
                send(FeedbackKind::Expired, header);
                barrier(&viewer, &mut from_host).await;
                assert_eq!(sink.outstanding(), 2);
                send(FeedbackKind::Decoded, header);
                barrier(&viewer, &mut from_host).await;
                assert_eq!(sink.outstanding(), 0, "cumulative control-channel receipt did not retire the decoded frames");
                previous = Some(header);
            }
            commands.send(HostCommand::End).unwrap();
        })
        .await;
    }

    #[tokio::test]
    async fn reliable_input_recovers_gaps_deduplicates_tls_and_retires_keys_on_revocation() {
        use crate::reliable_input::{ACK, INPUT};
        fn event(sequence: u64, kind: InputKind) -> Message {
            let input = crate::reliable_input::WireInput {
                input: RemoteInput::new(kind),
                reliable_sequence: Some(sequence),
                input_stream_v1: None,
                application_epoch: None,
            };
            Message::json(MessageKind::Input, &input).unwrap()
        }
        async fn send(path: &mut DatagramPath, message: &Message, through: u64) {
            let mut bytes = (message.payload.len() as u16).to_be_bytes().to_vec();
            bytes.extend_from_slice(&message.payload);
            assert!(path.send_payload(INPUT, &bytes));
            let PathEvent::Record(ACK, data) = path.next().await else { panic!("missing cumulative ack") };
            assert_eq!(&data[1..], &through.to_be_bytes());
        }
        datagram_session(true, async |session| {
            let DatagramSession { viewer, mut from_host, mut path, mut operations, commands, .. } = session;
            let down = event(1, InputKind::KeyDown);
            let up = event(2, InputKind::KeyUp);
            send(&mut path, &up, 0).await;
            assert!(operations.try_recv().is_err());
            send(&mut path, &down, 2).await;
            viewer.send(&down).unwrap();
            viewer.send(&up).unwrap();
            assert!(matches!(operations.recv().await.unwrap().as_slice(), [InjectOp::CapsLock(false), InjectOp::Key { down: true, .. }]));
            assert!(matches!(operations.recv().await.unwrap().as_slice(), [InjectOp::Key { down: false, .. }]));
            send(&mut path, &event(4, InputKind::KeyDown), 2).await;
            commands.send(HostCommand::AllowControl(false)).unwrap();
            assert!(!receive_kind(&mut from_host, MessageKind::ControlStatus).await.read_json::<ControlStatus>().unwrap().can_control);
            send(&mut path, &event(5, InputKind::KeyDown), 5).await;
            commands.send(HostCommand::AllowControl(true)).unwrap();
            assert!(receive_kind(&mut from_host, MessageKind::ControlStatus).await.read_json::<ControlStatus>().unwrap().can_control);
            for seq in 3..=5 {
                send(&mut path, &event(seq, InputKind::KeyDown), 5).await;
            }
            assert!(operations.try_recv().is_err());
            send(&mut path, &event(6, InputKind::KeyDown), 6).await;
            assert!(matches!(operations.recv().await.unwrap().as_slice(), [InjectOp::CapsLock(false), InjectOp::Key { down: true, .. }]));
            viewer.send(&Message::empty(MessageKind::ReleaseInput)).unwrap();
            assert!(matches!(operations.recv().await.unwrap().as_slice(), [InjectOp::Key { down: false, .. }]));
            commands.send(HostCommand::End).unwrap();
        })
        .await;
    }

    #[tokio::test]
    async fn datagram_drags_require_the_matching_reliable_button_and_never_grant_control() {
        fn pointer(kind: InputKind, seq: u64, x: f64) -> Message {
            let mut input = RemoteInput::new(kind);
            input.pointer_sequence = Some(seq);
            input.x = x;
            Message::json(MessageKind::Input, &input).unwrap()
        }
        let reason = datagram_session(true, async |session| {
            let DatagramSession { viewer, mut from_host, path, mut operations, commands, .. } = session;
            // The orphan with the larger sequence must not displace the following legitimate move.
            assert!(path.send_payload(7, &pointer(InputKind::Drag, 90, 0.9).payload));
            assert!(path.send_payload(7, &pointer(InputKind::Move, 1, 0.1).payload));
            assert_eq!(operations.recv().await.unwrap(), vec![InjectOp::Move { x: 0.1, y: 0.0 }]);
            viewer.send(&pointer(InputKind::Down, 2, 0.2)).unwrap();
            assert!(matches!(operations.recv().await.unwrap().as_slice(), [_, InjectOp::Button { down: true, .. }]));
            assert!(path.send_payload(7, &pointer(InputKind::Drag, 3, 0.3).payload));
            assert_eq!(operations.recv().await.unwrap(), vec![InjectOp::Move { x: 0.3, y: 0.0 }]);
            viewer.send(&pointer(InputKind::Up, 4, 0.4)).unwrap();
            assert!(matches!(operations.recv().await.unwrap().as_slice(), [_, InjectOp::Button { down: false, .. }]));
            assert!(path.send_payload(7, &pointer(InputKind::Move, 3, 0.3).payload));
            assert!(path.send_payload(7, &pointer(InputKind::Move, 5, 0.5).payload));
            assert_eq!(operations.recv().await.unwrap(), vec![InjectOp::Move { x: 0.5, y: 0.0 }]);
            commands.send(HostCommand::AllowControl(false)).unwrap();
            assert!(!receive_kind(&mut from_host, MessageKind::ControlStatus).await.read_json::<ControlStatus>().unwrap().can_control);
            assert!(path.send_payload(7, &pointer(InputKind::Move, 6, 0.6).payload));
            assert!(tokio::time::timeout(Duration::from_millis(50), operations.recv()).await.is_err());
            commands.send(HostCommand::AllowControl(true)).unwrap();
            assert!(receive_kind(&mut from_host, MessageKind::ControlStatus).await.read_json::<ControlStatus>().unwrap().can_control);
            // Edges on this lane are a protocol error and never reach platform input.
            assert!(path.send_payload(7, &pointer(InputKind::Down, 7, 0.7).payload));
            next_closed(&mut from_host).await;
            assert!(operations.try_recv().is_err());
        })
        .await;
        async fn next_closed(incoming: &mut mpsc::Receiver<PeerEvent>) {
            while let Some(event) = incoming.recv().await {
                if matches!(event, PeerEvent::Closed(_)) {
                    break;
                }
            }
        }
        assert!(reason.to_string().contains("有序移动或拖动"));
    }
}
