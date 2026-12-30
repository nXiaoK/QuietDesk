//! Cross-platform C ABI and Android JNI bridge over `quietdesk-core`.
//!
//! Exposes both standard `extern "C"` functions (used by `AppChecks/MobileInteropChecks.swift` on macOS)
//! and `Java_local_quietdesk_mobile_core_NativeBridge_*` JNI symbols (used by the Android app).

#![allow(clippy::missing_safety_doc)]

mod account_bridge;
mod account_files;
mod account_session;
mod account_viewer;
mod assistance;
mod collaboration_bridge;
mod field_camera;
mod host_bridge;
pub mod jni_ffi;
mod mobile_bridge;
mod relay_menu;
#[cfg(any(target_os = "android", test))]
mod relay_trust;
mod rollout;
mod screenshot;

use jni_ffi::{
    JNIEnv, jboolean, jbyteArray, jclass, jfloatArray, jint, jlong, jstring, make_jbyte_array,
    make_jfloat_array, make_jstring, read_jbyte_array, read_jstring,
};
#[cfg(target_os = "android")]
mod recording;
use quietdesk_core::account::parse_account_address;
use quietdesk_core::audio::{AudioPlayout, INTERLEAVED_SAMPLES};
use quietdesk_core::audio_session::{AudioPlayback, PlaybackEvent};
use quietdesk_core::capabilities::SessionCapability;
use quietdesk_core::clipboard::{
    self, Action as ClipAction, Exchange as ClipExchange, Input as ClipInput, Kind as ClipKind,
    Payload as ClipPayload, Revision as ClipRevision, Role as ClipRole,
};
use quietdesk_core::clipboard_session::SessionClipboard;
use quietdesk_core::collaboration::{Effect, Point, Surface, SurfaceAction};
use quietdesk_core::connection_report::{
    Control as ReportControl, Entry as ReportEntry, Reason as ReportReason, Role as ReportRole,
};
use quietdesk_core::cursor::{CursorImage, CursorPosition, CursorPresentationState};
use quietdesk_core::invitation::ConnectionInvitation;
use quietdesk_core::keymap::{self, mac};
use quietdesk_core::media::{DecodeReceipt, MediaStreamId, window};
use quietdesk_core::messages::{
    DesktopActionRequest, DeviceIdentity, InputAction, InputKind, RemoteDesktopAction, RemoteInput,
    SessionEffectsState, StreamSettings, VideoCodec, device_display_name,
};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::pairing_approval;
use quietdesk_core::peer::{self, PeerConfig};
use quietdesk_core::qr::QrMatrix;
use quietdesk_core::qr_decode;
use quietdesk_core::relay::{
    self, RelayConnectionStrategy, RelayCredential, RelayEndpoint, RelayNodeCertificate,
    RelayPeerAssistMode, RelayTrust, RelayViewerBridge, RelayViewerConfig,
};
use quietdesk_core::reliability::{self, RetryStatus, ViewerControl};
use quietdesk_core::remote_application::{ApplicationRequest, ApplicationResponse};
use quietdesk_core::session_chat::SessionChatEvent;
use quietdesk_core::session_permissions::{SessionPermission, SessionPermissionSnapshot};
use quietdesk_core::session_recording::RecordingStatus;
use quietdesk_core::session_system_summary::{SessionSummaryFailure, SessionSummaryOutcome};
use quietdesk_core::session_tools::{
    INTERACTIVE_CAPABILITIES, SessionToolCommand, SessionToolEvent,
};
use quietdesk_core::tls;
use quietdesk_core::video::VideoPacket;
use quietdesk_core::viewer::{
    CollaborationCommand, TerminalFrame, ViewerCommand, ViewerEvent, ViewerPlatform,
    ViewerVideoCapabilities, read_viewer_hello,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::{HashMap, VecDeque};
use std::ffi::{CString, c_char};
use std::num::NonZeroU32;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;
use tokio::net::TcpStream;
use tokio::runtime::Runtime;
use tokio::sync::mpsc;
use uuid::Uuid;

static RUNTIME: LazyLock<Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .thread_name("quietdesk-mobile")
        .build()
        .expect("mobile tokio runtime initializes")
});

static NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);
static VIEWERS: LazyLock<Mutex<HashMap<u64, Arc<ViewerBridgeSession>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static APPROVALS: LazyLock<Mutex<HashMap<u64, ApprovalBridgeSession>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct QdVideoFrameMeta {
    pub sequence: u32,
    pub codec: u32, // 0 = H.264, 1 = HEVC
    pub is_keyframe: u32,
    pub is_media_frame: u32,
}

struct QueuedFrame {
    meta: QdVideoFrameMeta,
    annex_b: Vec<u8>,
    receipt: DecodeReceipt,
    first_in_stream: bool,
}

#[derive(Default)]
struct VideoQueue {
    frames: VecDeque<QueuedFrame>,
    receiving: Option<MediaStreamId>,
    next_tag: u64,
    pending: VecDeque<(u64, DecodeReceipt, u32)>,
}

impl VideoQueue {
    fn enqueue(&mut self, frame: QueuedFrame) -> quietdesk_core::error::Result<()> {
        // Negotiated streams also enforce their window in the core. Bound legacy peers here
        // before they can accumulate compressed pictures or receipts without an Android consumer.
        let queued_bytes: usize = self.frames.iter().map(|f| f.annex_b.len()).sum();
        if self.frames.len() + self.pending.len() >= window::MAX_DYNAMIC_FRAMES
            || queued_bytes + frame.annex_b.len() > window::MAX_BUFFERED_BYTES
        {
            return Err(quietdesk_core::DeskError::invalid("视频解码队列超过上限"));
        }
        self.frames.push_back(frame);
        Ok(())
    }

    fn receiving(&mut self, stream: Option<MediaStreamId>) {
        if self.receiving != stream {
            self.receiving = stream;
            self.frames
                .retain(|f| matches!(f.receipt, DecodeReceipt::Legacy(_)));
            self.pending
                .retain(|(_, r, _)| matches!(r, DecodeReceipt::Legacy(_)));
        }
    }

    fn reset(&mut self) {
        self.frames.clear();
        self.pending.clear();
        self.receiving = None;
        // A late MediaCodec callback can arrive after reconnect with the same packet sequence.
        // Never reuse its presentation tag during the lifetime of this viewer handle.
    }

    fn pop(&mut self) -> Option<(QueuedFrame, u64)> {
        let frame = self.frames.pop_front()?;
        self.next_tag += 1;
        self.pending
            .push_back((self.next_tag, frame.receipt, frame.meta.codec));
        Some((frame, self.next_tag))
    }

    fn take_tag(&mut self, tag: u64) -> Option<(DecodeReceipt, u32)> {
        let index = self.pending.iter().position(|(t, _, _)| *t == tag)?;
        self.pending
            .remove(index)
            .map(|(_, receipt, codec)| (receipt, codec))
    }
}

#[derive(Default)]
struct ViewerSharedState {
    unattended_pin: Option<(Uuid, tokio::sync::oneshot::Sender<String>)>,
    events: VecDeque<Value>,
    video: VideoQueue,
    received_picture_bytes: u64,
    reported_picture_bytes: u64,
    last_usage_report: Option<std::time::Instant>,
    screenshot: screenshot::Screenshot,
    audio_pcm: VecDeque<Vec<f32>>,
    voice: collaboration_bridge::Voice,
    ack_sender: Option<mpsc::UnboundedSender<DecodeReceipt>>,
    cursor_image: Option<Arc<CursorImage>>,
    cursor_image_seq: u64,
    cursor_position: Option<CursorPosition>,
    permissions: Option<SessionPermissionSnapshot>,
    clipboard_tx: Option<mpsc::Sender<ClipInput>>,
    local_clip_token: u64,
    staged_clipboard: Option<ClipPayload>,
    remote_manifest: Option<(ClipRevision, ClipKind)>,
    file_scope: Uuid,
    file_charge: Option<&'static str>,
    pending_file_offer: Option<(ClipRevision, Uuid)>,
    received_png: Option<Vec<u8>>,
    received_files_dir: Option<PathBuf>,
    relay_bridge: Option<Arc<RelayViewerBridge>>,
    relay_menu: relay_menu::RelayMenu,
    relay_usage: Option<Value>,
}

impl ViewerSharedState {
    fn cursor_event(&mut self, cursor: &CursorPresentationState) -> Value {
        let image_changed = match (&self.cursor_image, &cursor.image) {
            (Some(a), Some(b)) => !Arc::ptr_eq(a, b),
            (None, None) => false,
            _ => true,
        };
        if image_changed {
            self.cursor_image.clone_from(&cursor.image);
            self.cursor_image_seq = self.cursor_image_seq.wrapping_add(1);
        }
        // Shape and binding updates also carry the last position. Replaying it
        // would pull the local cursor back during a click or after a drag.
        let moved = cursor.position != self.cursor_position;
        self.cursor_position = cursor.position;
        let pos = cursor.position.as_ref();
        let img = cursor.image.as_ref();
        json!({
            "event": "cursor",
            "enabled": cursor.enabled,
            "positionChanged": moved,
            "inDisplay": pos.map(|p| p.inside_display).unwrap_or(false),
            "x": pos.map(|p| p.x).unwrap_or(0.5),
            "y": pos.map(|p| p.y).unwrap_or(0.5),
            "hasImage": img.is_some(),
            "imageSeq": self.cursor_image_seq,
            "logicalWidth": img.map(|i| i.logical_width).unwrap_or(16.0),
            "logicalHeight": img.map(|i| i.logical_height).unwrap_or(24.0),
            "hotSpotX": img.map(|i| i.hot_spot_x).unwrap_or(0.0),
            "hotSpotY": img.map(|i| i.hot_spot_y).unwrap_or(0.0),
        })
    }

    fn cursor_png(&self, expected_seq: Option<u64>) -> Option<Vec<u8>> {
        if expected_seq.is_some_and(|seq| seq != self.cursor_image_seq) {
            return None;
        }
        self.cursor_image.as_ref().map(|img| img.png.clone())
    }

    // Count complete encoded picture payloads once at delivery, before any decoder retries.
    // One state survives transport changes and automatic reconnections for the same viewer.
    fn received_picture(&mut self, packet: &VideoPacket) {
        let bytes = packet.vps.len() + packet.sps.len() + packet.pps.len() + packet.avcc.len();
        self.received_picture_bytes = self.received_picture_bytes.saturating_add(bytes as u64);
    }

    fn accepts_files(&self, scope: Option<Uuid>) -> bool {
        // Older C callers have no scope and only use the unmetered path.
        !self.file_scope.is_nil()
            && (scope == Some(self.file_scope) || scope.is_none() && self.file_charge.is_none())
    }

    fn relay_sample(
        &mut self,
        sample: Option<quietdesk_core::account_relay::RelayUsage>,
        notify: bool,
    ) {
        if notify {
            self.events
                .push_back(json!({"event": "relayBudgetWarning"}));
        }
        // Coalesce whilst backgrounded. These counters describe a single
        // route, and must not be delivered after its handoff or termination.
        self.relay_usage = Some(
            json!({"event":"relayUsage","usage":sample.map(|value|json!({
                "platform":value.platform,"lastBudget":value.last_budget,
                "used":value.used.to_string(),"reserved":value.reserved.to_string(),
                "remaining":value.remaining.map(|b|b.to_string())
            }))}),
        );
    }

    fn usage_report(&mut self, now: std::time::Instant) -> Option<Value> {
        if self.received_picture_bytes == self.reported_picture_bytes
            || self
                .last_usage_report
                .is_some_and(|last| now.duration_since(last) < Duration::from_secs(1))
        {
            return None;
        }
        self.last_usage_report = Some(now);
        self.reported_picture_bytes = self.received_picture_bytes;
        Some(json!({"event": "pictureBytes", "bytes": self.received_picture_bytes}))
    }

    fn request_unattended_pin(&mut self, invalid: bool) -> tokio::sync::oneshot::Receiver<String> {
        let (send, receive) = tokio::sync::oneshot::channel();
        let request = Uuid::new_v4();
        self.unattended_pin = Some((request, send));
        self.events
            .push_back(json!({"event": "accountPIN", "request": request, "invalid": invalid}));
        receive
    }

    fn permits(&self, required: SessionPermission) -> bool {
        self.permissions
            .is_none_or(|snapshot| snapshot.permissions().contains(required))
    }
}

struct ViewerBridgeSession {
    voice_slot: Arc<tokio::sync::Semaphore>,
    assist_stop: Option<tokio::sync::watch::Sender<bool>>,
    command_tx: mpsc::UnboundedSender<reliability::ViewerControl>,
    shared: Mutex<ViewerSharedState>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StartViewerConfig {
    #[serde(default)]
    host: String,
    #[serde(default)]
    port: u16,
    #[serde(default)]
    code: String,
    approved_id: Option<Uuid>,
    account_secret: Option<String>,
    assistance: Option<assistance::Invitation>,
    account_approved: Option<account_viewer::SavedCredential>,
    #[serde(default = "default_edge")]
    longest_edge: i64,
    #[serde(default = "default_fps")]
    frames_per_second: i64,
    #[serde(default = "default_mbps")]
    megabits: i64,
    video_capabilities: Option<ViewerVideoCapabilities>,
    #[serde(default = "default_true")]
    auto_reconnect: bool,
    #[serde(default = "default_true")]
    allow_udp: bool,
    device_id: Option<String>,
    device_name: Option<String>,
    storage_dir: Option<String>,
    #[serde(default)]
    collaboration: bool,
    #[serde(default)]
    collaboration_mic: bool,
    #[serde(default)]
    remote_applications: bool,
    #[serde(default)]
    application_only: bool,
    relay_endpoint: Option<String>,
    relay_access_key: Option<String>,
    relay_device_id: Option<String>,
    relay_strategy: Option<RelayConnectionStrategy>,
    relay_peer_assist: Option<RelayPeerAssistMode>,
    relay_pinned_cert: Option<String>,
    #[serde(rename = "relayCertSHA256")]
    relay_cert_sha256: Option<String>,
}

enum ApprovalOutcome {
    Pending,
    Approved(pairing_approval::Grant),
    Failed(quietdesk_core::DeskError),
}

struct ApprovalState {
    comparison: Option<String>,
    outcome: ApprovalOutcome,
}

struct ApprovalBridgeSession {
    state: Arc<Mutex<ApprovalState>>,
    task: tokio::task::JoinHandle<()>,
}

fn default_edge() -> i64 {
    1920
}
fn default_fps() -> i64 {
    60
}
fn default_mbps() -> i64 {
    12
}
fn default_true() -> bool {
    true
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase", rename_all_fields = "camelCase")]
enum BridgeCommand {
    RelayMenu {
        scope: Uuid,
        command: relay_menu::Action,
    },
    Terminal {
        session_id: Uuid,
        frame: String,
    },
    CanvasPresented {
        stream: Option<MediaStreamId>,
        width: Option<i64>,
        height: Option<i64>,
    },
    AnnotationConsent {
        enabled: bool,
    },
    CollaborationListen {
        enabled: bool,
    },
    CollaborationSurface {
        lane: u8,
        canvas: u32,
        revision: u64,
        action: SurfaceAction,
        points: Vec<Point>,
    },
    SystemSummary,
    StartRecording,
    StopRecording,
    ChatConsent {
        allowed: bool,
    },
    SendChat {
        text: String,
    },
    Disconnect,
    Idle {
        idle: bool,
    },
    RetryNow,
    AccountPin {
        request: Uuid,
        pin: String,
    },
    AutoReconnect {
        enabled: bool,
    },
    Pause {
        paused: bool,
    },
    ReleaseInput,
    SelectCodec {
        codec: String,
    },
    Quality {
        longest_edge: i64,
        frames_per_second: i64,
        megabits: i64,
        preset_id: Option<String>,
    },
    SelectDisplay {
        display_id: u32,
    },
    RemoteApplication {
        request: ApplicationRequest,
    },
    RemoteAudio {
        enabled: bool,
    },
    SendClipboard {
        text: String,
    },
    RequestClipboard,
    Input {
        input: RemoteInput,
    },
    FlushPointer {
        input: RemoteInput,
    },
    TypeText {
        text: String,
        #[serde(default)]
        submit_return: bool,
    },
    CancelTypeText,
    MacKey {
        key_code: u16,
        down: bool,
        #[serde(default)]
        repeat: bool,
        #[serde(default)]
        flags: u64,
    },
    AndroidKey {
        key_code: i32,
        down: bool,
        #[serde(default)]
        repeat: bool,
        #[serde(default)]
        meta_state: i32,
        #[serde(default)]
        sticky_flags: u64,
    },
    AsciiText {
        text: String,
        #[serde(default)]
        sticky_flags: u64,
    },
    InputAction {
        action: String,
    },
    SessionEffects {
        #[serde(default)]
        muted: bool,
        #[serde(default)]
        privacy: bool,
        #[serde(default)]
        lock_on_disconnect: bool,
        #[serde(default)]
        dim_built_in_display: bool,
    },
    UnlockSession {
        password: String,
    },
    DesktopAction {
        action: RemoteDesktopAction,
        request_id: Option<Uuid>,
    },
    PushClipboardText {
        text: String,
    },
    PullRemoteClipboard,
    SendFiles {
        paths: Vec<String>,
        scope: Option<Uuid>,
    },
    RespondFileOffer {
        accept: bool,
        scope: Option<Uuid>,
        offer: Option<Uuid>,
    },
    NetworkChanged,
}

// Account and manual dialing may open bridges that never carry a desktop.
// Attach to the selected one, and ignore callbacks queued before a reconnect.
fn observe_selected_relay(session: &Arc<ViewerBridgeSession>, bridge: &Arc<RelayViewerBridge>) {
    let session = Arc::downgrade(session);
    let selected = Arc::downgrade(bridge);
    bridge.observe_peer(Some(Arc::new(move |entry| {
        let (Some(session), Some(selected)) = (session.upgrade(), selected.upgrade()) else {
            return;
        };
        let mut guard = session.shared.lock().unwrap();
        if guard
            .relay_bridge
            .as_ref()
            .is_some_and(|active| Arc::ptr_eq(active, &selected))
        {
            guard.events.push_back(json!({
                "event": "relayPath", "state": entry.state, "viaRelay": true, "observation": entry
            }));
        }
    })));
}

struct BridgeViewerPlatform {
    shared_relay: bool,
    exchange_peer: Option<quietdesk_core::account_relay::ExchangePeer>,
    legacy_video: bool,
    account_round_trip: Option<quietdesk_core::route_history::RoundTripObserver>,
    collaboration: bool,
    capabilities: Vec<SessionCapability>,
    shared: Arc<ViewerBridgeSession>,
    video_capabilities: ViewerVideoCapabilities,
    identity: Option<DeviceIdentity>,
    storage_dir: Option<PathBuf>,
    relay_bridge: Option<Arc<RelayViewerBridge>>,
    #[cfg(target_os = "android")]
    recorder: recording::VideoRecorder,
    #[cfg(target_os = "android")]
    recording_writing: bool,
}

impl BridgeViewerPlatform {
    fn permission_snapshot_changed(&mut self, snapshot: Option<SessionPermissionSnapshot>) {
        let mut shared = self.shared.shared.lock().unwrap();
        shared.screenshot.permission(snapshot);
        shared.permissions = snapshot;
        if snapshot.is_none() {
            shared.clipboard_tx = None;
            shared.staged_clipboard = None;
            shared.remote_manifest = None;
            shared.pending_file_offer = None;
            shared.received_png = None;
        }
        let permissions = snapshot.map(SessionPermissionSnapshot::permissions);
        let event = json!({
            "event": "sessionPermissions",
            "sessionID": snapshot.map(|s| s.session_id),
            "revision": snapshot.map(|s| s.revision),
            "view": permissions.map(|p| p.contains(SessionPermission::VIEW)),
            "talkToHost": permissions.map(|p| p.contains(SessionPermission::TALK_TO_HOST)),
            "talkToViewer": permissions.map(|p| p.contains(SessionPermission::TALK_TO_VIEWER)),
            "annotate": permissions.map(|p| p.contains(SessionPermission::ANNOTATE)),
            "pen": permissions.map(|p| p.contains(SessionPermission::PEN)),
            "touch": permissions.map(|p| p.contains(SessionPermission::TOUCH)),
            "input": permissions.map(|p| p.contains(SessionPermission::INPUT)),
            "power": permissions.map(|p| p.contains(SessionPermission::POWER)),
            "systemSummary": permissions.map(|p| p.contains(SessionPermission::SYSTEM_SUMMARY)),
            "chat": permissions.map(|p| p.contains(SessionPermission::CHAT)),
            "screenshot": permissions.map(|p| p.contains(SessionPermission::SCREENSHOT)),
            "recording": permissions.map(|p| p.contains(SessionPermission::RECORDING)),
            "filesToViewer": permissions.map(|p| p.contains(SessionPermission::FILES_TO_VIEWER)),
            "filesToHost": permissions.map(|p| p.contains(SessionPermission::FILES_TO_HOST)),
            "clipboardToHost": permissions.map(|p| p.contains(SessionPermission::CLIPBOARD_TO_HOST)),
            "clipboardToViewer": permissions.map(|p| p.contains(SessionPermission::CLIPBOARD_TO_VIEWER)),
        });
        shared.events.push_back(event);
    }

    fn recording_state(&mut self, status: RecordingStatus) {
        let (state, error) = match status {
            RecordingStatus::Waiting => ("pending", None),
            RecordingStatus::Approved => ("approved", None),
            RecordingStatus::Denied => ("denied", None),
            RecordingStatus::Stopped => ("stopped", None),
            RecordingStatus::Failed { error, .. } => ("failed", Some(error)),
            _ => return,
        };
        #[cfg(target_os = "android")]
        let (segments, error) = if matches!(state, "stopped" | "failed") {
            self.recording_writing = false;
            let (segments, finish_error) = self.recorder.finish();
            (segments, error.or(finish_error))
        } else {
            (Vec::new(), error)
        };
        #[cfg(not(target_os = "android"))]
        let segments: Vec<PathBuf> = Vec::new();
        self.shared.shared.lock().unwrap().events.push_back(json!({
            "event": "recording", "state": state, "error": error, "segments": segments,
        }));
    }

    fn chat_event(&mut self, event: SessionChatEvent) {
        let event = match event {
            SessionChatEvent::PeerConsent(allowed) => {
                json!({ "event": "chatPeer", "allowed": allowed })
            }
            SessionChatEvent::Text(text) => json!({ "event": "chatText", "text": text }),
        };
        self.shared.shared.lock().unwrap().events.push_back(event);
    }

    fn chat_local_consent(&mut self, allowed: bool) {
        self.shared
            .shared
            .lock()
            .unwrap()
            .events
            .push_back(json!({ "event": "chatLocal", "allowed": allowed }));
    }

    fn chat_sent(&mut self, text: &str) {
        self.shared
            .shared
            .lock()
            .unwrap()
            .events
            .push_back(json!({ "event": "chatText", "text": text, "local": true }));
    }

    fn system_summary_result(&mut self, outcome: Option<SessionSummaryOutcome>) {
        let (summary, failure) = match outcome {
            Some(Ok(summary)) => (Some(summary), None),
            Some(Err(failure)) => (None, Some(failure)),
            None => (None, None),
        };
        self.shared.shared.lock().unwrap().events.push_back(json!({
            "event": "systemSummary",
            "summary": summary,
            "failure": failure,
        }));
    }

    fn tool_event(&mut self, event: SessionToolEvent) {
        match event {
            SessionToolEvent::Permissions {
                snapshot,
                chat,
                recording,
                summary,
                ..
            } => {
                self.shared.shared.lock().unwrap().events.push_back(json!({
                    "event": "sessionCapabilities", "chat": chat, "recording": recording, "systemSummary": summary,
                }));
                self.permission_snapshot_changed(Some(snapshot));
            }
            SessionToolEvent::Closed => {
                #[cfg(target_os = "android")]
                if self.recording_writing {
                    self.recording_state(RecordingStatus::Stopped);
                }
                self.permission_snapshot_changed(None);
            }
            SessionToolEvent::Chat(event) => self.chat_event(event),
            SessionToolEvent::LocalChatConsent(allowed) => self.chat_local_consent(allowed),
            SessionToolEvent::ChatSent(text) => self.chat_sent(&text),
            SessionToolEvent::Summary(outcome) => self.system_summary_result(Some(outcome)),
            SessionToolEvent::SummaryTimedOut => {
                self.system_summary_result(Some(Err(SessionSummaryFailure::Unavailable)))
            }
            SessionToolEvent::Recording(status) => self.recording_state(status),
            SessionToolEvent::Status(_) => {}
        }
    }
}

impl ViewerPlatform for BridgeViewerPlatform {
    fn requests_presentation_binding(&self) -> bool {
        self.collaboration
    }

    fn manages_collaboration(&self) -> bool {
        self.collaboration
    }

    fn collaboration_negotiated(
        &mut self,
        capabilities: &quietdesk_core::capabilities::SessionCapabilities,
    ) {
        if self.collaboration {
            use SessionCapability::*;
            let enabled = |feature| {
                capabilities.supports(SessionPermissions) && capabilities.supports(feature)
            };
            self.shared.shared.lock().unwrap().events.push_back(json!({
                "event": "collaborationCapabilities", "terminal": enabled(InteractiveTerminal),
                "annotation": enabled(Annotation), "pen": enabled(PenInput), "touch": enabled(TouchInput),
                "remoteApplication": enabled(RemoteApplication),
                "talkToHost": enabled(TalkToHost), "talkToViewer": enabled(TalkToViewer),
            }));
        }
    }

    fn remote_application(&mut self, response: &ApplicationResponse, waiting: bool) {
        let mut shared = self.shared.shared.lock().unwrap();
        if matches!(response, ApplicationResponse::State { .. }) && waiting {
            shared.screenshot.source_changed();
        }
        shared.events.push_back(json!({
            "event": "remoteApplication", "response": response, "waiting": waiting,
        }));
    }

    fn remote_application_ready(&mut self) {
        self.shared.shared.lock().unwrap().events.push_back(json!({
            "event": "remoteApplicationReady",
        }));
    }

    fn collaboration_canvas(&mut self, canvas: Option<quietdesk_core::messages::VideoStreamState>) {
        if self.collaboration {
            self.shared.shared.lock().unwrap().events.push_back(json!({
                "event": "collaborationCanvas", "state": canvas,
            }));
        }
    }

    fn collaboration_effects(&mut self, effects: Vec<Effect>) {
        if effects.is_empty() {
            return;
        }
        let mut shared = self.shared.shared.lock().unwrap();
        for effect in effects {
            let event = match effect {
                Effect::Draw(points) => json!({ "event": "collaborationDraw", "points": points }),
                Effect::Clear => json!({ "event": "collaborationClear" }),
                voice => match shared.voice.apply(voice) {
                    Some(event) => event,
                    None => continue,
                },
            };
            if shared.events.len() >= 512 {
                shared.events.pop_front();
            }
            shared.events.push_back(event);
        }
    }

    fn terminal_frame(&mut self, session_id: Uuid, payload: &[u8]) {
        let mut shared = self.shared.shared.lock().unwrap();
        // The protocol has just one in-flight chunk in each direction.
        // Bound a misbehaving peer independently of input and permission events.
        let pending = shared
            .events
            .iter()
            .filter(|e| e["event"] == "terminalFrame")
            .count();
        if pending > 3 {
            return;
        }
        let frame = if pending < 3 {
            relay::base64_encode(payload)
        } else {
            String::new()
        };
        shared
            .events
            .push_back(json!({"event":"terminalFrame","sessionID":session_id,"frame":frame}));
    }

    fn session_capabilities(&self) -> &[SessionCapability] {
        if self.collaboration {
            &self.capabilities
        } else if cfg!(target_os = "android") && self.storage_dir.is_some() {
            INTERACTIVE_CAPABILITIES
        } else {
            &[
                SessionCapability::SessionPermissions,
                SessionCapability::TextChat,
                SessionCapability::SystemSummary,
                SessionCapability::QualityPreset,
            ]
        }
    }

    fn tracks_desktop_action_replies(&self) -> bool {
        true
    }

    #[cfg(target_os = "android")]
    fn record_platform_video(
        &mut self,
        packet: &VideoPacket,
        size: (i64, i64),
        new_stream: bool,
    ) -> quietdesk_core::error::Result<()> {
        let directory = self
            .storage_dir
            .as_ref()
            .expect("recording requires app storage")
            .join("recordings");
        let wrote = self.recorder.write(&directory, packet, size, new_stream)?;
        if wrote && !self.recording_writing {
            self.recording_writing = true;
            self.shared
                .shared
                .lock()
                .unwrap()
                .events
                .push_back(json!({ "event": "recording", "state": "writing" }));
        }
        Ok(())
    }

    fn codec_menu(&mut self, menu: quietdesk_core::viewer::CodecMenu) {
        self.shared
            .shared
            .lock()
            .unwrap()
            .events
            .push_back(json!({ "event": "codecs", "menu": menu }));
    }

    fn video_capabilities(&self) -> ViewerVideoCapabilities {
        self.video_capabilities.clone()
    }

    fn supports_audio_playback(&self) -> bool {
        true
    }

    fn start_audio_playback(
        &mut self,
        epoch: NonZeroU32,
        paused: bool,
    ) -> quietdesk_core::error::Result<AudioPlayback> {
        let mut playout = AudioPlayout::new(epoch)?;
        let (playback, mut worker) = AudioPlayback::channel(paused);
        let shared = self.shared.clone();
        {
            shared.shared.lock().unwrap().audio_pcm.clear();
        }
        RUNTIME.spawn(async move {
            if worker.events.send(PlaybackEvent::Ready).await.is_err() {
                return;
            }
            let mut interval = tokio::time::interval(std::time::Duration::from_millis(10));
            loop {
                tokio::select! {
                    maybe_pkt = worker.packets.recv() => {
                        let Some(pkt) = maybe_pkt else { break };
                        if !worker.paused.borrow().paused {
                            let in_flight = shared.shared.lock().unwrap().audio_pcm.len();
                            playout.push(pkt, in_flight);
                            drain_audio_playout(&mut playout, &shared);
                        }
                    }
                    _ = interval.tick() => {
                        if !worker.paused.borrow().paused {
                            drain_audio_playout(&mut playout, &shared);
                        }
                    }
                }
            }
        });
        Ok(playback)
    }

    fn open_clipboard(&mut self) -> Option<SessionClipboard> {
        let base_dir = self
            .storage_dir
            .clone()
            .unwrap_or_else(|| std::env::temp_dir().join("quietdesk_mobile_clip"));
        let staging_dir = base_dir.join("staging");
        let received_dir = base_dir.join("received");
        let _ = std::fs::create_dir_all(&staging_dir);
        let _ = std::fs::create_dir_all(&received_dir);
        let exchange = ClipExchange::start(ClipRole::Viewer, staging_dir, true, true).ok()?;
        let input_tx = exchange.input.clone();
        {
            let mut guard = self.shared.shared.lock().unwrap();
            guard.clipboard_tx = Some(input_tx.clone());
            guard.received_files_dir = Some(received_dir.clone());
            guard.remote_manifest = None;
            guard.pending_file_offer = None;
        }
        let shared_ref = self.shared.clone();
        Some(SessionClipboard::new(exchange, move |action| {
            handle_clipboard_native_action(action, &shared_ref, &input_tx, &received_dir);
        }))
    }

    fn local_identity(&self) -> Option<&DeviceIdentity> {
        self.identity.as_ref()
    }

    fn video(&mut self, packet: VideoPacket) -> quietdesk_core::error::Result<()> {
        let annex_b = packet.decoder_bytes()?;
        let sequence = packet.sequence;
        let meta = QdVideoFrameMeta {
            sequence,
            codec: match packet.codec {
                VideoCodec::Av1 => 2,
                VideoCodec::Hevc => 1,
                _ => 0,
            },
            is_keyframe: u32::from(packet.is_key_frame()),
            is_media_frame: 0,
        };
        let mut guard = self.shared.shared.lock().unwrap();
        guard.received_picture(&packet);
        guard.video.enqueue(QueuedFrame {
            meta,
            annex_b,
            receipt: DecodeReceipt::Legacy(sequence),
            first_in_stream: false,
        })?;
        if !self.legacy_video {
            guard.events.push_back(json!({"event":"legacyVideo"}));
            self.legacy_video = true;
        }
        Ok(())
    }

    fn media_receiving(&mut self, stream: Option<MediaStreamId>) {
        let mut shared = self.shared.shared.lock().unwrap();
        shared.screenshot.receiving(stream);
        shared.video.receiving(stream);
    }

    fn media_video(
        &mut self,
        packet: VideoPacket,
        stream: MediaStreamId,
        first_in_stream: bool,
    ) -> quietdesk_core::error::Result<()> {
        let annex_b = packet.decoder_bytes()?;
        let sequence = packet.sequence;
        let meta = QdVideoFrameMeta {
            sequence,
            codec: match packet.codec {
                VideoCodec::Av1 => 2,
                VideoCodec::Hevc => 1,
                _ => 0,
            },
            is_keyframe: u32::from(packet.is_key_frame()),
            is_media_frame: 1,
        };
        let mut guard = self.shared.shared.lock().unwrap();
        guard.received_picture(&packet);
        guard.video.enqueue(QueuedFrame {
            meta,
            annex_b,
            receipt: DecodeReceipt::Media(stream, sequence),
            first_in_stream,
        })
    }

    fn datagram_authenticated(&mut self, secret: [u8; 32]) {
        if let Some(peer) = &self.exchange_peer {
            peer.authorize(secret);
        }
    }

    fn relay_bridge(&self) -> Option<&quietdesk_core::relay::RelayViewerBridge> {
        self.relay_bridge.as_deref()
    }

    fn relayed_datagrams(&self) -> bool {
        self.shared_relay || self.relay_bridge.is_some()
    }

    fn media_path_observation(&mut self, entry: &quietdesk_core::media::MediaPathObservation) {
        self.shared.shared.lock().unwrap().events.push_back(json!({
            "event": "mediaPath", "observation": entry
        }));
    }

    fn event(&mut self, event: ViewerEvent) {
        if self.collaboration {
            self.shared
                .shared
                .lock()
                .unwrap()
                .screenshot
                .observe(&event);
        }
        let mut serialized = match event {
            ViewerEvent::Annotation { .. }
            | ViewerEvent::GamepadAccess(_)
            | ViewerEvent::GamepadFeedback(_)
            | ViewerEvent::ControlHandoff { .. } => return,
            ViewerEvent::Connected {
                application_only,
                name,
                device_id,
                can_control,
                stream,
                live_settings,
                session_pause,
                input_actions,
                application_input_actions,
                relative_mouse,
                trackpad_gestures,
                clipboard_sync,
                remote_audio,
                type_text,
                session_effects,
                session_lock,
                display_dimming,
                built_in_display_dimmable,
                session_unlock,
                screen_locked,
                desktop_actions,
                show_desktop,
                lock_screen_action,
                restart_system,
                shut_down_system,
                host_platform,
                display_windows: _,
            } => json!({
                "event": "connected",
                "applicationOnly": application_only,
                "name": name,
                "deviceId": device_id.map(|id| id.to_string()),
                "canControl": can_control,
                "width": stream.width,
                "height": stream.height,
                "longestEdge": stream.settings.longest_edge,
                "framesPerSecond": stream.settings.frames_per_second,
                "megabits": stream.settings.megabits,
                "liveSettings": live_settings,
                "sessionPause": session_pause,
                "inputActions": input_actions,
                "applicationInputActions": application_input_actions,
                "relativeMouse": relative_mouse,
                "trackpadGestures": trackpad_gestures,
                "clipboardSync": clipboard_sync,
                "remoteAudio": remote_audio,
                "typeText": type_text,
                "sessionEffects": session_effects,
                "sessionLock": session_lock,
                "displayDimming": display_dimming,
                "builtInDisplayDimmable": built_in_display_dimmable,
                "sessionUnlock": session_unlock,
                "screenLocked": screen_locked,
                "desktopActions": desktop_actions,
                "showDesktop": show_desktop,
                "lockScreenAction": lock_screen_action,
                "restartSystem": restart_system,
                "shutDownSystem": shut_down_system,
                "hostPlatform": host_platform,
            }),
            ViewerEvent::Stream { stream, error } => json!({
                "event": "stream",
                "width": stream.width,
                "height": stream.height,
                "longestEdge": stream.settings.longest_edge,
                "framesPerSecond": stream.settings.frames_per_second,
                "megabits": stream.settings.megabits,
                "error": error,
            }),
            ViewerEvent::MediaCommitted(stream) => json!({
                "event": "mediaCommitted",
                "sessionId": stream.session_id.to_string(),
                "transportEpoch": stream.transport_epoch,
                "codecEpoch": stream.codec_epoch,
            }),
            ViewerEvent::Control(can_control) => json!({
                "event": "control",
                "canControl": can_control,
            }),
            ViewerEvent::Displays {
                displays,
                selected,
                pending,
                error,
                revision,
                ..
            } => json!({
                "event": "displays",
                "selected": selected,
                "pending": pending,
                "error": error,
                "revision": revision,
                "displays": displays.into_iter().map(|d| json!({
                    "id": d.id,
                    "name": d.name,
                    "width": d.width,
                    "height": d.height,
                    "isMain": d.is_main,
                })).collect::<Vec<_>>(),
            }),
            ViewerEvent::Paused { paused, error } => json!({
                "event": "paused",
                "paused": paused,
                "error": error,
            }),
            ViewerEvent::RoundTrip(ms) => {
                if let Some(observe) = &self.account_round_trip {
                    observe(ms);
                }
                json!({"event": "rtt", "milliseconds": ms})
            }
            ViewerEvent::ClipboardText(text) => json!({
                "event": "clipboardText",
                "text": text,
            }),
            ViewerEvent::ClipboardStatus(status) => json!({
                "event": "clipboardStatus",
                "status": status,
            }),
            ViewerEvent::Audio {
                enabled,
                pending,
                error,
            } => json!({
                "event": "audio",
                "enabled": enabled,
                "pending": pending,
                "error": error,
            }),
            ViewerEvent::Cursor(cursor) => {
                let mut guard = self.shared.shared.lock().unwrap();
                let ev = guard.cursor_event(&cursor);
                if guard.events.len() >= 512 {
                    guard.events.pop_front();
                }
                guard.events.push_back(ev);
                return;
            }
            ViewerEvent::InputBlockedByElevatedWindow => return,
            ViewerEvent::InputStatus(feedback) => json!({
                "event": "inputStatus",
                "message": feedback.message,
                "capsLocked": feedback.caps_locked,
            }),
            ViewerEvent::InputActionTimeout => json!({
                "event": "inputActionTimeout",
            }),
            ViewerEvent::TypeTextResult(result) => json!({
                "event": "typeTextResult",
                "typedCount": result.typed_count,
                "cancelled": result.cancelled,
                "error": result.error,
            }),
            ViewerEvent::SessionEffects { state, error } => json!({
                "event": "sessionEffects",
                "muted": state.muted,
                "privacy": state.privacy,
                "lockOnDisconnect": state.lock_on_disconnect,
                "dimBuiltInDisplay": state.dim_built_in_display,
                "error": error,
            }),
            ViewerEvent::SessionUnlock(res) => json!({
                "event": "sessionUnlock",
                "outcome": res.outcome,
                "error": res.error,
            }),
            ViewerEvent::Tool(event) => {
                self.tool_event(event);
                return;
            }
            ViewerEvent::DesktopAction(res) => json!({
                "event": "desktopAction",
                "requestId": res.id,
                "powerOutcome": res.power_outcome(),
                "error": res.error,
            }),
        };
        let mut guard = self.shared.shared.lock().unwrap();
        if guard.events.len() >= 512 {
            guard.events.pop_front();
        }
        if serialized["event"] == "connected" {
            serialized["fileScope"] = json!(guard.file_scope);
            serialized["fileBilling"] = json!(guard.file_charge.unwrap_or("free"));
        }
        guard.events.push_back(serialized);
    }
}

fn drain_audio_playout(playout: &mut AudioPlayout, shared: &Arc<ViewerBridgeSession>) {
    loop {
        let in_flight = shared.shared.lock().unwrap().audio_pcm.len();
        if in_flight >= 4 {
            break;
        }
        match playout.next(in_flight) {
            Ok(Some(pcm)) => {
                let mut guard = shared.shared.lock().unwrap();
                if guard.audio_pcm.len() >= 6 {
                    guard.audio_pcm.pop_front();
                }
                guard.audio_pcm.push_back(pcm.to_vec());
            }
            _ => break,
        }
    }
}

fn copy_path_recursive(src: &std::path::Path, dst: &std::path::Path) -> std::io::Result<()> {
    if src.is_dir() {
        std::fs::create_dir_all(dst)?;
        for entry in std::fs::read_dir(src)? {
            let entry = entry?;
            copy_path_recursive(&entry.path(), &dst.join(entry.file_name()))?;
        }
        Ok(())
    } else {
        if let Some(parent) = dst.parent() {
            std::fs::create_dir_all(parent)?;
        }
        std::fs::copy(src, dst).map(|_| ())
    }
}

fn handle_clipboard_native_action(
    action: ClipAction,
    shared: &Arc<ViewerBridgeSession>,
    input_tx: &mpsc::Sender<ClipInput>,
    received_dir: &std::path::Path,
) {
    match action {
        ClipAction::CountFileRoots { token, .. } => {
            let _ = input_tx.try_send(ClipInput::FileRootCount {
                token,
                include_names: false,
                count: None,
                names: None,
            });
        }
        ClipAction::Read { token, kind } => {
            let payload = {
                let guard = shared.shared.lock().unwrap();
                match (&guard.staged_clipboard, kind) {
                    (_, _) if !guard.permits(SessionPermission::CLIPBOARD_TO_HOST) => None,
                    (Some(ClipPayload::Text(t)), ClipKind::Text) => {
                        Some(ClipPayload::Text(t.clone()))
                    }
                    (Some(ClipPayload::Png(p)), ClipKind::Png) => Some(ClipPayload::Png(p.clone())),
                    _ => None,
                }
            };
            let _ = input_tx.try_send(ClipInput::Read { token, payload });
        }
        ClipAction::Advertise {
            revision,
            kind,
            file_root_count,
        } => {
            let mut guard = shared.shared.lock().unwrap();
            guard.remote_manifest = Some((revision, kind));
            guard.events.push_back(json!({
                "event": "clipboardManifest",
                "kind": kind,
                "fileRootCount": file_root_count,
            }));
        }
        ClipAction::Clear => {
            let mut guard = shared.shared.lock().unwrap();
            guard.remote_manifest = None;
            guard.pending_file_offer = None;
        }
        ClipAction::FileOffer(offer) => {
            let mut guard = shared.shared.lock().unwrap();
            if !guard.permits(SessionPermission::FILES_TO_VIEWER) {
                let _ = input_tx.try_send(ClipInput::Decision {
                    revision: offer.revision,
                    accept: false,
                });
                return;
            }
            if !guard
                .clipboard_tx
                .as_ref()
                .is_some_and(|tx| tx.same_channel(input_tx))
            {
                return;
            }
            let id = Uuid::new_v4();
            let scope = guard.file_scope;
            guard.pending_file_offer = Some((offer.revision, id));
            guard.events.push_back(json!({
                "event": "fileOffer", "offer": id, "scope": scope,
                "names": offer.names,
                "roots": offer.roots,
                "entries": offer.entries,
                "bytes": offer.bytes,
                "explicitDrop": offer.explicit_drop,
            }));
        }
        ClipAction::Apply {
            revision, payload, ..
        } => {
            let required = match &payload {
                ClipPayload::Files(_) => SessionPermission::FILES_TO_VIEWER,
                _ => SessionPermission::CLIPBOARD_TO_VIEWER,
            };
            if !shared.shared.lock().unwrap().permits(required) {
                let _ = input_tx.try_send(ClipInput::Applied {
                    revision,
                    success: false,
                });
                return;
            }
            match payload {
                ClipPayload::Text(text) => {
                    let _ = input_tx.try_send(ClipInput::Applied {
                        revision,
                        success: true,
                    });
                    shared.shared.lock().unwrap().events.push_back(json!({
                        "event": "clipboardText",
                        "text": text,
                    }));
                }
                ClipPayload::Png(png) => {
                    let _ = input_tx.try_send(ClipInput::Applied {
                        revision,
                        success: true,
                    });
                    let mut guard = shared.shared.lock().unwrap();
                    guard.received_png = Some(png);
                    guard.events.push_back(json!({
                        "event": "clipboardPng",
                    }));
                }
                ClipPayload::Files(paths) => {
                    let mut saved_paths = Vec::new();
                    let mut ok = true;
                    let batch_dir = received_dir.join(Uuid::new_v4().to_string());
                    for src in &paths {
                        if let Some(name) = src.file_name() {
                            let dst = batch_dir.join(name);
                            if copy_path_recursive(src, &dst).is_ok() {
                                saved_paths.push(dst.to_string_lossy().into_owned());
                            } else {
                                ok = false;
                            }
                        }
                    }
                    let _ = input_tx.try_send(ClipInput::Applied {
                        revision,
                        success: ok,
                    });
                    shared.shared.lock().unwrap().events.push_back(json!({
                        "event": "filesReceived",
                        "success": ok,
                        "paths": saved_paths,
                    }));
                }
            }
        }
        ClipAction::Status(status) => {
            shared.shared.lock().unwrap().events.push_back(json!({
                "event": "clipboardStatus",
                "status": status,
            }));
        }
    }
}

fn into_c_string(value: String) -> *mut c_char {
    CString::new(
        value
            .into_bytes()
            .into_iter()
            .filter(|&b| b != 0)
            .collect::<Vec<_>>(),
    )
    .map(CString::into_raw)
    .unwrap_or(std::ptr::null_mut())
}

fn slice_str<'a>(ptr: *const u8, len: usize) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    let bytes = unsafe { std::slice::from_raw_parts(ptr, len) };
    std::str::from_utf8(bytes).ok()
}

fn parse_invitation_json(text: &str) -> String {
    match ConnectionInvitation::parse(text) {
        Some(inv) => json!({
            "ok": true,
            "address": inv.address,
            "port": inv.port,
            "code": inv.code,
            "text": inv.text(),
        })
        .to_string(),
        None => json!({ "ok": false }).to_string(),
    }
}

fn decode_qr_luminance_json(
    y_plane: &[u8],
    width: usize,
    height: usize,
    row_stride: usize,
) -> String {
    match qr_decode::decode_luminance(y_plane, width, height, row_stride) {
        Some(text) => json!({ "ok": true, "text": text }).to_string(),
        None => json!({ "ok": false }).to_string(),
    }
}

fn normalize_pairing_code_str(raw: &str) -> String {
    PairingKey::parse(raw)
        .map(|key| key.code())
        .unwrap_or_default()
}

fn encode_qr_json(text: &str) -> String {
    match QrMatrix::encode_bytes(text.as_bytes()) {
        Ok(matrix) => {
            let size = matrix.size();
            let rows: Vec<String> = (0..size)
                .map(|y| {
                    (0..size)
                        .map(|x| if matrix.get(x, y) { '1' } else { '0' })
                        .collect()
                })
                .collect();
            json!({ "ok": true, "size": size, "rows": rows }).to_string()
        }
        Err(err) => json!({ "ok": false, "error": err.to_string() }).to_string(),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RelayInspectRequest {
    endpoint: String,
    access_key: String,
    pinned_cert: Option<String>,
    #[serde(rename = "certSHA256")]
    cert_sha256: Option<String>,
    device_id: Option<String>,
}

fn block_on_safe<F: std::future::Future<Output = T> + Send, T: Send>(fut: F) -> T {
    if tokio::runtime::Handle::try_current().is_ok() {
        std::thread::scope(|s| {
            s.spawn(|| RUNTIME.block_on(fut))
                .join()
                .expect("relay op thread")
        })
    } else {
        RUNTIME.block_on(fut)
    }
}

fn relay_probe_cert_json(endpoint_str: &str) -> String {
    let Ok(endpoint) = RelayEndpoint::parse(endpoint_str) else {
        return json!({ "ok": false, "error": "中继地址格式无效" }).to_string();
    };
    match block_on_safe(relay::probe_relay_certificate(&endpoint)) {
        Ok(cert) => json!({
            "ok": true,
            "endpoint": endpoint.address(),
            "fingerprint": cert.fingerprint_sha256(),
            "derBase64": relay::base64_encode(cert.der()),
        })
        .to_string(),
        Err(err) => json!({ "ok": false, "error": err.to_string() }).to_string(),
    }
}

fn relay_inspect_json(req_json: &str) -> String {
    let Ok(req) = serde_json::from_str::<RelayInspectRequest>(req_json) else {
        return json!({ "ok": false, "error": "检测参数格式无效" }).to_string();
    };
    let endpoint = match RelayEndpoint::parse(&req.endpoint) {
        Ok(ep) => ep,
        Err(err) => return json!({ "ok": false, "error": err.to_string() }).to_string(),
    };
    let access_key = match relay::parse_access_key(&req.access_key) {
        Ok(k) => k,
        Err(err) => return json!({ "ok": false, "error": err.to_string() }).to_string(),
    };
    let trust = match configured_relay_trust(req.pinned_cert.as_deref(), req.cert_sha256.as_deref())
    {
        Ok(trust) => trust,
        Err(err) => return json!({ "ok": false, "error": err.to_string() }).to_string(),
    };
    let target_dev = req
        .device_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .and_then(|s| Uuid::parse_str(s).ok());
    match block_on_safe(relay::inspect_relay_node(
        &endpoint,
        &RelayCredential::AccessKey(access_key),
        &trust,
        target_dev,
    )) {
        Ok(info) => json!({
            "ok": true,
            "latencyMs": info.latency_ms,
            "serverVersion": info.server_version,
            "capabilities": info.capabilities,
            "deviceOnline": info.device_online,
        })
        .to_string(),
        Err(err) => json!({ "ok": false, "error": err.to_string() }).to_string(),
    }
}

const BUILTIN_UPDATE_FEED_JSON: &str = include_str!("../../../Resources/update-feed.json");

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BuiltinFeedConfig {
    public_keys: Vec<quietdesk_core::update::UpdatePublicKey>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AndroidVerifyUpdateRequest {
    envelope_json: String,
    current_version: String,
    current_build: u64,
    sdk_int: u32,
    abi: String,
    package_name: Option<String>,
    repository: Option<String>,
    #[serde(default)]
    allow_loopback_for_testing: bool,
    test_public_keys: Option<Vec<quietdesk_core::update::UpdatePublicKey>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AndroidVerifyApkRequest {
    file_path: String,
    expected_size: u64,
    expected_sha256: String,
}

fn verify_android_update_json(req_json: &str) -> String {
    use quietdesk_core::update::{
        AndroidUpdateAvailability, AndroidVerificationResult, PRODUCTION_ANDROID_PACKAGE,
        verify_android_manifest,
    };

    let Ok(req) = serde_json::from_str::<AndroidVerifyUpdateRequest>(req_json) else {
        return json!({ "ok": false, "error": "更新校验请求格式无效" }).to_string();
    };
    let pkg = req
        .package_name
        .as_deref()
        .filter(|s| !s.is_empty())
        .unwrap_or(PRODUCTION_ANDROID_PACKAGE);
    let repo = req
        .repository
        .as_deref()
        .filter(|s| !s.is_empty())
        .unwrap_or("nXiaoK/QuietDesk");

    let keys = if req.allow_loopback_for_testing && pkg != PRODUCTION_ANDROID_PACKAGE {
        match req.test_public_keys {
            Some(k) if !k.is_empty() => k,
            _ => match serde_json::from_str::<BuiltinFeedConfig>(BUILTIN_UPDATE_FEED_JSON) {
                Ok(cfg) => cfg.public_keys,
                Err(_) => {
                    return json!({ "ok": false, "error": "内置更新公钥表解析失败" }).to_string();
                }
            },
        }
    } else {
        match serde_json::from_str::<BuiltinFeedConfig>(BUILTIN_UPDATE_FEED_JSON) {
            Ok(cfg) => cfg.public_keys,
            Err(_) => return json!({ "ok": false, "error": "内置更新公钥表解析失败" }).to_string(),
        }
    };

    let verified = match verify_android_manifest(
        req.envelope_json.as_bytes(),
        &keys,
        pkg,
        req.allow_loopback_for_testing,
        repo,
    ) {
        Ok(v) => v,
        Err(err) => return json!({ "ok": false, "error": err.to_string() }).to_string(),
    };

    match verified {
        AndroidVerificationResult::RequiresManualUpdate {
            schema,
            release_notes_url,
        } => json!({
            "ok": true,
            "availability": "manualRequired",
            "schema": schema,
            "releaseNotesURL": release_notes_url,
        })
        .to_string(),
        AndroidVerificationResult::Supported(manifest) => {
            match manifest.assess(
                &req.current_version,
                req.current_build,
                req.sdk_int,
                &req.abi,
            ) {
                Ok(AndroidUpdateAvailability::UpToDate) => json!({
                    "ok": true,
                    "availability": "upToDate",
                    "version": manifest.version,
                })
                .to_string(),
                Ok(AndroidUpdateAvailability::InconsistentBuild) => json!({
                    "ok": false,
                    "error": "更新清单构建号低于当前已安装版本",
                })
                .to_string(),
                Ok(AndroidUpdateAvailability::RequiresNewerAndroid(min_sdk)) => json!({
                    "ok": true,
                    "availability": "requiresNewerAndroid",
                    "minimumSdkInt": min_sdk,
                    "releaseNotesURL": manifest.release_notes_url,
                })
                .to_string(),
                Ok(AndroidUpdateAvailability::Available) => {
                    let Some((matched_abi, archive)) = manifest.selected_package(&req.abi) else {
                        return json!({ "ok": true, "availability": "upToDate" }).to_string();
                    };
                    json!({
                        "ok": true,
                        "availability": "available",
                        "version": manifest.version,
                        "build": manifest.build,
                        "matchedAbi": matched_abi,
                        "url": archive.url,
                        "size": archive.size,
                        "sha256": archive.sha256,
                        "notes": manifest.notes,
                        "releaseNotesURL": manifest.release_notes_url,
                    })
                    .to_string()
                }
                Err(err) => json!({ "ok": false, "error": err.to_string() }).to_string(),
            }
        }
    }
}

fn verify_apk_file_json(req_json: &str) -> String {
    let Ok(req) = serde_json::from_str::<AndroidVerifyApkRequest>(req_json) else {
        return json!({ "ok": false, "error": "APK 校验请求参数无效" }).to_string();
    };
    match quietdesk_core::update::verify_apk_file(
        std::path::Path::new(&req.file_path),
        req.expected_size,
        &req.expected_sha256,
    ) {
        Ok(()) => json!({ "ok": true }).to_string(),
        Err(err) => json!({ "ok": false, "error": err.to_string() }).to_string(),
    }
}

pub(crate) fn configured_relay_trust(
    pinned_cert: Option<&str>,
    fingerprint: Option<&str>,
) -> quietdesk_core::error::Result<RelayTrust> {
    let fingerprint = fingerprint.map(str::trim).filter(|value| !value.is_empty());
    if let Some(encoded) = pinned_cert.map(str::trim).filter(|value| !value.is_empty()) {
        let cert = RelayNodeCertificate::from_base64_or_pem(encoded)?;
        if let Some(pin) = fingerprint
            && !cert
                .fingerprint_sha256()
                .replace(':', "")
                .eq_ignore_ascii_case(&pin.replace(':', ""))
        {
            return Err(quietdesk_core::error::DeskError::invalid(
                "中继固定证书 SHA-256 指纹不匹配",
            ));
        }
        Ok(RelayTrust::Certificate(cert))
    } else {
        RelayTrust::from_fingerprint(fingerprint)
    }
}

#[derive(Clone)]
struct ParsedRelayDial {
    endpoint: RelayEndpoint,
    access_key: [u8; 32],
    device_id: Uuid,
    trust: RelayTrust,
    peer_assist: RelayPeerAssistMode,
}

fn parse_viewer_route(
    cfg: &StartViewerConfig,
) -> Option<(RelayConnectionStrategy, Option<ParsedRelayDial>)> {
    let strategy = cfg
        .relay_strategy
        .unwrap_or(RelayConnectionStrategy::Direct);
    let has_direct = !cfg.host.trim().is_empty() && cfg.port > 0;

    let parsed_relay: Option<ParsedRelayDial> = if strategy != RelayConnectionStrategy::Direct {
        if let Some(ep_str) = cfg
            .relay_endpoint
            .as_deref()
            .filter(|s| !s.trim().is_empty())
        {
            let ep = RelayEndpoint::parse(ep_str).ok()?;
            let ak = relay::parse_access_key(cfg.relay_access_key.as_deref()?).ok()?;
            let dev_id = Uuid::parse_str(cfg.relay_device_id.as_deref()?.trim()).ok()?;
            let trust = configured_relay_trust(
                cfg.relay_pinned_cert.as_deref(),
                cfg.relay_cert_sha256.as_deref(),
            )
            .ok()?;
            let assist = cfg
                .relay_peer_assist
                .unwrap_or(RelayPeerAssistMode::Automatic);
            Some(ParsedRelayDial {
                endpoint: ep,
                access_key: ak,
                device_id: dev_id,
                trust,
                peer_assist: assist,
            })
        } else {
            if !has_direct {
                return None;
            }
            None
        }
    } else {
        None
    };

    match strategy {
        RelayConnectionStrategy::Direct if !has_direct => None,
        RelayConnectionStrategy::Relay if parsed_relay.is_none() => None,
        RelayConnectionStrategy::Automatic if !has_direct && parsed_relay.is_none() => None,
        _ => Some((strategy, parsed_relay)),
    }
}

async fn connect_for_approval(
    host: String,
    port: u16,
    timeout: Duration,
) -> quietdesk_core::error::Result<TcpStream> {
    outbound_proxy::connect(ProxyScope::Direct, &host, port, timeout).await
}

async fn request_viewer_approval(
    cfg: StartViewerConfig,
    strategy: RelayConnectionStrategy,
    relay: Option<ParsedRelayDial>,
    on_comparison: impl FnOnce(String),
) -> quietdesk_core::error::Result<pairing_approval::Grant> {
    let name = device_display_name(cfg.device_name.as_deref().unwrap_or("QuietDesk Android"));
    if strategy == RelayConnectionStrategy::Direct || relay.is_none() {
        let stream = connect_for_approval(cfg.host, cfg.port, Duration::from_secs(10)).await?;
        return pairing_approval::request_on(stream, &name, on_comparison).await;
    }
    if strategy == RelayConnectionStrategy::Automatic && !cfg.host.trim().is_empty() && cfg.port > 0
    {
        let mandatory = outbound_proxy::required(ProxyScope::Direct);
        match connect_for_approval(cfg.host, cfg.port, Duration::from_millis(3500)).await {
            Ok(stream) => {
                return pairing_approval::request_on(stream, &name, on_comparison).await;
            }
            Err(error) if mandatory && !outbound_proxy::required(ProxyScope::Relay) => {
                return Err(error);
            }
            Err(_) => {}
        }
    }
    let relay = relay.expect("relay route was parsed");
    let bridge = RelayViewerBridge::start(RelayViewerConfig {
        endpoint: relay.endpoint,
        credential: RelayCredential::AccessKey(relay.access_key),
        device_id: relay.device_id,
        trust: relay.trust,
        udp_enabled: false,
        peer_assist: RelayPeerAssistMode::Off,
        on_peer_path: None,
    })
    .await?;
    pairing_approval::request("127.0.0.1", bridge.local_port(), &name, on_comparison).await
}

fn start_approval_internal(config_json: &str) -> u64 {
    let Ok(cfg) = serde_json::from_str::<StartViewerConfig>(config_json) else {
        return 0;
    };
    let Some((strategy, route)) = parse_viewer_route(&cfg) else {
        return 0;
    };
    let handle = NEXT_HANDLE.fetch_add(1, Ordering::Relaxed);
    let state = Arc::new(Mutex::new(ApprovalState {
        comparison: None,
        outcome: ApprovalOutcome::Pending,
    }));
    let task_state = state.clone();
    let task = RUNTIME.spawn(async move {
        let result = request_viewer_approval(cfg, strategy, route, |comparison| {
            task_state.lock().unwrap().comparison = Some(comparison);
        })
        .await;
        task_state.lock().unwrap().outcome = match result {
            Ok(grant) => ApprovalOutcome::Approved(grant),
            Err(error) => ApprovalOutcome::Failed(error),
        };
    });
    APPROVALS
        .lock()
        .unwrap()
        .insert(handle, ApprovalBridgeSession { state, task });
    handle
}

fn approval_status_internal(handle: u64) -> String {
    let approvals = APPROVALS.lock().unwrap();
    let Some(session) = approvals.get(&handle) else {
        return json!({ "state": "failed", "reason": "授权请求已取消" }).to_string();
    };
    let state = session.state.lock().unwrap();
    match &state.outcome {
        ApprovalOutcome::Pending => match &state.comparison {
            Some(comparison) => json!({ "state": "comparison", "comparison": comparison }),
            None => json!({ "state": "waiting" }),
        },
        ApprovalOutcome::Approved(grant) => json!({
            "state": "approved",
            "comparison": state.comparison,
            "id": grant.id,
            "code": grant.key.code(),
        }),
        ApprovalOutcome::Failed(error) => json!({
            "state": "failed",
            "reason": error.to_string(),
            "reasonCode": error.access_problem().map(|problem| problem.code()),
        }),
    }
    .to_string()
}

fn stop_approval_internal(handle: u64) {
    if let Some(session) = APPROVALS.lock().unwrap().remove(&handle) {
        session.task.abort();
    }
}

fn start_viewer_internal(config_json: &str) -> u64 {
    let Ok(cfg) = serde_json::from_str::<StartViewerConfig>(config_json) else {
        return 0;
    };
    if let Some(invitation) = cfg.assistance {
        if cfg.application_only {
            return 0;
        }
        return assistance::start(invitation);
    }
    let Ok(account_target) = parse_account_address(&cfg.host) else {
        return 0;
    };
    let legacy = if account_target.is_none() {
        let Ok(key) = PairingKey::parse(&cfg.code) else {
            return 0;
        };
        let Some((strategy, relay)) = parse_viewer_route(&cfg) else {
            return 0;
        };
        Some((key, strategy, relay))
    } else {
        None
    };
    let video_capabilities = cfg.video_capabilities.unwrap_or_default();
    let approved_id = cfg.approved_id;
    let quality = StreamSettings::new(cfg.longest_edge, cfg.frames_per_second, cfg.megabits);
    let identity = cfg
        .device_id
        .as_deref()
        .and_then(|raw| Uuid::parse_str(raw).ok())
        .map(|id| DeviceIdentity {
            id,
            name: device_display_name(cfg.device_name.as_deref().unwrap_or("QuietDesk Android")),
        });

    let storage_dir = cfg.storage_dir.as_deref().map(PathBuf::from);
    let (command_tx, command_rx) = mpsc::unbounded_channel();
    let remote_applications = cfg.remote_applications;
    // The desktop JNI loopback uses the same stream-presentation handshake as Android.
    let collaboration = (cfg!(target_os = "android") || remote_applications)
        && cfg.collaboration
        && cfg.storage_dir.is_some();
    let application_only = cfg.application_only;
    if application_only && !(remote_applications && collaboration) {
        return 0;
    }
    let collaboration_mic = cfg.collaboration_mic;
    let bridge = Arc::new(ViewerBridgeSession {
        voice_slot: collaboration_bridge::sample_slot(),
        command_tx,
        assist_stop: None,
        shared: Mutex::default(),
    });
    let handle = NEXT_HANDLE.fetch_add(1, Ordering::Relaxed);
    VIEWERS.lock().unwrap().insert(handle, bridge.clone());

    let entry = if cfg.account_secret.is_some() || cfg.account_approved.is_some() {
        ReportEntry::Id
    } else if account_target.is_some() {
        ReportEntry::Account
    } else if legacy.as_ref().is_some_and(|(_, _, relay)| relay.is_some()) {
        ReportEntry::Relay
    } else {
        ReportEntry::Manual
    };
    let report = account_bridge::begin_report(ReportRole::Viewer, entry);
    let host = cfg.host;
    let port = cfg.port;
    let auto_reconnect =
        cfg.auto_reconnect && cfg.account_secret.is_none() && cfg.account_approved.is_none();
    let account_secret = cfg.account_secret.map(Arc::<str>::from);
    let account_approved = cfg.account_approved.map(Arc::new);
    let allow_udp = cfg.allow_udp;
    let allow_exchange_peer = cfg.relay_peer_assist != Some(RelayPeerAssistMode::Off);
    let session_ref = bridge;
    let account_routes =
        account_target.map(|nid| (nid, Arc::new(account_viewer::ViewerRoutes::new(nid))));

    RUNTIME.spawn(async move {
        let status_ref = session_ref.clone();
        let dial_host = host.clone();
        let dial_events_ref = session_ref.clone();
        let run_key = legacy.as_ref().map(|(key, _, _)| key.clone());
        let manual_requires_proxy = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let run_ref = session_ref.clone();
        let run_identity = identity.clone();
        let run_storage = storage_dir.clone();

        let current = &report;
        let end = reliability::run_switchable(
            quality,
            auto_reconnect,
            command_rx,
            move |status| {
                let payload = match status {
                    RetryStatus::Waiting {
                        attempt,
                        deadline,
                        reason,
                    } => json!({
                        "event": "reconnecting",
                        "attempt": attempt,
                        "delaySeconds": deadline.saturating_duration_since(std::time::Instant::now()).as_secs_f64(),
                        "reason": reason,
                    }),
                    RetryStatus::Switching { fallback } => json!({
                        "event": "relaySwitching",
                        "fallback": fallback,
                    }),
                    RetryStatus::Connecting { attempt } => json!({
                        "event": "retryConnecting",
                        "attempt": attempt,
                    }),
                    RetryStatus::Deferred { reason } => json!({
                        "event": "retryDeferred",
                        "reason": reason,
                    }),
                };
                status_ref.shared.lock().unwrap().events.push_back(payload);
            },
            move |selected| {
                let host = dial_host.clone();
                let legacy = legacy.clone();
                let ev_ref = dial_events_ref.clone();
                let account_routes = account_routes.clone();
                let manual_requires_proxy = manual_requires_proxy.clone();
                let account_secret = account_secret.clone();
                let account_approved = account_approved.clone();
                async move {
                    if let Some((nid, account_routes)) = account_routes {
                        let (stream, hello, mut route) = account_viewer::viewer(
                            nid, account_routes, (account_secret.as_deref(), account_approved.as_deref()),
                            account_viewer::ViewerTransport { allow_udp, application_only }, selected,
                            || ev_ref.shared.lock().unwrap().events.push_back(json!({"event":"accountWaiting"})),
                            |invalid| ev_ref.shared.lock().unwrap().request_unattended_pin(invalid),
                        ).await?;
                        if let Some(saved) = route.saved.take() {
                            ev_ref.shared.lock().unwrap().events.push_back(saved);
                        }
                        ev_ref.shared.lock().unwrap().events.push_back(json!({
                            "event": "accountRoute", "label": &route.label, "scope": route.credential.scope,
                            "controlRoute": route.diagnostic_route(), "selection": route.selection(),
                        }));
                        return Ok((stream, Some(hello), route.relay.clone(), Some(route)));
                    }
                    let (key, strategy, relay_opt) = legacy.expect("manual viewer configuration is parsed");
                    let dial_direct = |target_host: String, target_port: u16, dial_key: PairingKey, ev_sink: Arc<ViewerBridgeSession>| async move {
                        let mut stream = if application_only {
                            let tcp = outbound_proxy::connect(ProxyScope::Direct, &target_host, target_port, tls::HANDSHAKE_TIMEOUT).await?;
                            tls::connect_application_on(tcp, &dial_key, approved_id).await?
                        } else {
                            tls::dial_device(&target_host, target_port, &dial_key, approved_id).await?
                        };
                        let hello = read_viewer_hello(&mut stream, application_only).await?;
                        ev_sink.shared.lock().unwrap().events.push_back(json!({
                            "event": "relayPath", "state": if outbound_proxy::required(ProxyScope::Direct) { "directProxy" } else { "direct" },
                            "viaRelay": false,
                        }));
                        Ok::<_, quietdesk_core::DeskError>((stream, Some(hello)))
                    };

                    if strategy == RelayConnectionStrategy::Direct || relay_opt.is_none() {
                        let (stream, hello) = dial_direct(host, port, key, ev_ref).await?;
                        return Ok((stream, hello, None, None));
                    }
                    let mandatory_direct = outbound_proxy::required(ProxyScope::Direct);
                    if strategy == RelayConnectionStrategy::Automatic
                        && !host.trim().is_empty()
                        && port > 0
                        && (mandatory_direct || !manual_requires_proxy.load(Ordering::Relaxed))
                    {
                        match tokio::time::timeout(Duration::from_millis(3500),
                            dial_direct(host.clone(), port, key.clone(), ev_ref.clone())
                        ).await {
                            Ok(Ok((stream, hello))) => {
                                return Ok((stream, hello, None, None));
                            }
                            Ok(Err(error)) if mandatory_direct && !outbound_proxy::required(ProxyScope::Relay) => return Err(error),
                            Err(_) if mandatory_direct && !outbound_proxy::required(ProxyScope::Relay) => {
                                return Err(quietdesk_core::DeskError::Network("设备直连代理线路接通超时".into()));
                            }
                            _ => {}
                        }
                    }

                    let dial = relay_opt.expect("relay config present");
                    let rb = Arc::new(
                        RelayViewerBridge::start(RelayViewerConfig {
                            endpoint: dial.endpoint,
                            credential: RelayCredential::AccessKey(dial.access_key),
                            device_id: dial.device_id,
                            trust: dial.trust,
                            udp_enabled: allow_udp,
                            peer_assist: dial.peer_assist,
                            on_peer_path: None,
                        })
                        .await?,
                    );
                    let mandatory_relay = outbound_proxy::required(ProxyScope::Relay);
                    if mandatory_relay { manual_requires_proxy.store(true, Ordering::Relaxed); }

                    let secure = async {
                        let tcp = rb.connect_tcp().await?;
                        if application_only {
                            return tls::connect_application_on(tcp, &key, approved_id).await;
                        }
                        match approved_id {
                            Some(id) => tls::connect_trusted_on(tcp, id, &key).await,
                            None => tls::connect_on(tcp, &key).await,
                        }
                    }.await;
                    match secure {
                        Ok(mut stream) => {
                            let hello = read_viewer_hello(&mut stream, application_only).await?;
                            ev_ref.shared.lock().unwrap().events.push_back(json!({
                                "event": "relayPath",
                                "state": if mandatory_relay { "relayProxy" } else { "relay" },
                                "viaRelay": true,
                            }));
                            Ok((stream, Some(hello), Some(rb), None))
                        }
                        Err(err) => {
                            let upstream = rb.last_error();
                            rb.stop();
                            if let Some(msg) = upstream {
                                if msg.contains("证书") || msg.contains("凭据") || msg.contains("不匹配") {
                                    Err(quietdesk_core::DeskError::Pairing(msg))
                                } else {
                                    Err(quietdesk_core::DeskError::Network(msg))
                                }
                            } else {
                                Err(err)
                            }
                        }
                    }
                }
            },
            move |(stream, hello, relay_bridge, account_route), attempt| {
                let shared_relay = account_route.as_ref().is_some_and(|route| route.shared_relay());
                let control = if relay_bridge.is_some() || shared_relay {
                    ReportControl::Relay
                } else {
                    ReportControl::Direct
                };
                let attempt = attempt.with_report(current.select(control));
                let proxied_direct = account_route.as_ref().map_or_else(
                    || relay_bridge.is_none() && outbound_proxy::required(ProxyScope::Direct),
                    |route| route.proxied_direct(),
                );
                let attempt = match stream.get_ref().peer_addr() {
                    Ok(addr) if !proxied_direct => {
                        let attempt = if let Some(route) = &account_route {
                            attempt.with_trusted_auxiliary(addr, route.credential.id, route.credential.key.clone())
                        } else if let Some(key) = run_key.as_ref().filter(|_| approved_id.is_none()) {
                            attempt.with_auxiliary(addr, key.clone())
                        } else {
                            attempt
                        };
                        if account_route.as_ref().map_or(allow_udp, |route| route.allow_udp)
                            && (relay_bridge.is_none() && !shared_relay || !outbound_proxy::required(ProxyScope::Relay))
                        {
                            attempt.with_datagrams(addr)
                        } else {
                            attempt
                        }
                    }
                    _ => attempt,
                };
                let platform_ref = run_ref.clone();
                let identity = run_identity.clone();
                let attempt_storage = run_storage.clone();
                let video_capabilities = video_capabilities.clone();
                async move {
                    let (peer, incoming) =
                        peer::spawn_with_initial_message(stream, PeerConfig::default(), hello);
                    let (ack_tx, ack_rx) = mpsc::unbounded_channel();
                    {
                        let mut guard = platform_ref.shared.lock().unwrap();
                        guard.video.reset();
                        guard.screenshot.reset();
                        guard.audio_pcm.clear();
                        guard.ack_sender = Some(ack_tx);
                        guard.file_scope = Uuid::new_v4();
                        guard.file_charge = account_route.as_ref().and_then(|route|route.file_charge);
                        guard.relay_bridge = relay_bridge.clone();
                        guard.relay_menu.bind(account_route.as_ref().and_then(|r| r.relay_picker(account_target?, &attempt)));
                    }
                    if let Some(bridge) = &relay_bridge {
                        observe_selected_relay(&platform_ref, bridge);
                    }
                    let mut platform = BridgeViewerPlatform {
                        shared_relay,
                        exchange_peer: account_route.as_ref()
                            .filter(|route| route.allow_udp && allow_exchange_peer)
                            .and_then(|route| route.exchange_link()?.peer()),
                        legacy_video: false,
                        account_round_trip: account_route.as_ref().and_then(|route| route.round_trip_observer()),
                        collaboration,
                        capabilities: INTERACTIVE_CAPABILITIES.iter().copied().chain([
                            SessionCapability::Annotation,
                            SessionCapability::IndependentAnnotations,
                            SessionCapability::PenInput,
                            SessionCapability::TouchInput,
                            SessionCapability::TalkToViewer,
                        ]).chain(collaboration_mic.then_some(SessionCapability::TalkToHost))
                          .chain(remote_applications.then_some(SessionCapability::RemoteApplication))
                          .chain(remote_applications.then_some(SessionCapability::ApplicationOnly))
                          .chain((collaboration && mobile_bridge::terminal_available()).then_some(SessionCapability::InteractiveTerminal)).collect(),
                        #[cfg(target_os = "android")]
                        recorder: recording::VideoRecorder::default(),
                        #[cfg(target_os = "android")]
                        recording_writing: false,
                        shared: platform_ref.clone(),
                        video_capabilities,
                        identity,
                        storage_dir: attempt_storage,
                        relay_bridge: relay_bridge.clone(),
                    };
                    let started_at = account_viewer::now();
                    let run = attempt.run(peer.clone(), incoming, &mut platform, ack_rx);
                    let result = if let Some(route) = &account_route {
                        let run = quietdesk_core::account_relay::SharedRelay::with_usage(
                            route.exchange_link(),
                            run,
                            |usage, notify| platform_ref.shared.lock().unwrap().relay_sample(usage, notify),
                        );
                        tokio::pin!(run);
                        tokio::select! {
                            result = &mut run => result,
                            _ = route.invalidated() => {
                                peer.close();
                                quietdesk_core::viewer::ViewerEnd::from(quietdesk_core::DeskError::Pairing("账号会话已结束，或本机已退出登录".into()))
                            }
                        }
                    } else {
                        run.await
                    };
                    if let Some(bridge) = &relay_bridge {
                        bridge.observe_peer(None);
                    }
                    {
                        let mut guard = platform_ref.shared.lock().unwrap();
                        guard.relay_bridge = None;
                        guard.relay_menu.bind(None);
                        guard.relay_usage = None;
                        guard.file_scope = Uuid::nil();
                        guard.file_charge = None;
                        guard.pending_file_offer = None;
                        guard.clipboard_tx = None;
                        guard.screenshot.reset();
                    }
                    if let Some(mut route) = account_route {
                        route.ended(&result);
                        route.report(started_at, if result.retryable { "failed" } else { "ok" });
                    }
                    if let Some(rb) = relay_bridge {
                        rb.stop();
                    }
                    peer.finished().await;
                    result
                }
            },
        )
        .await;

        report.finish(ReportReason::viewer(&end)).await;
        session_ref.shared.lock().unwrap().events.push_back(json!({
            "event": "ended",
            "reason": end.reason,
            "reasonCode": end.access_problem.map(|problem| problem.code()),
            "hostEnded": end.host_ended,
            "retryable": end.retryable,
            "localStop": end.local_stop,
        }));
    });

    handle
}

fn android_meta_to_mac_flags(meta_state: i32) -> u64 {
    // Android KeyEvent.META_SHIFT_ON = 0x1, META_ALT_ON = 0x2, META_CTRL_ON = 0x1000, META_META_ON = 0x10000.
    let mut flags = 0u64;
    if (meta_state & 0x1) != 0 {
        flags |= mac::FLAG_SHIFT | 0x02;
    }
    if (meta_state & 0x2) != 0 {
        flags |= mac::FLAG_OPTION | 0x20;
    }
    if (meta_state & 0x1000) != 0 {
        flags |= mac::FLAG_CONTROL | 0x01;
    }
    if (meta_state & 0x10000) != 0 {
        flags |= mac::FLAG_COMMAND | 0x08;
    }
    flags
}

fn build_mac_key_event(key_code: u16, down: bool, repeat: bool, base_flags: u64) -> RemoteInput {
    if let Some((dev_bit, mod_bit)) = mac::modifier_flags(key_code) {
        let mut inp = RemoteInput::new(InputKind::Flags);
        inp.key_code = key_code;
        inp.flags = if down {
            base_flags | dev_bit | mod_bit
        } else {
            base_flags & !(dev_bit | mod_bit)
        };
        inp
    } else {
        let mut inp = RemoteInput::new(if down {
            InputKind::KeyDown
        } else {
            InputKind::KeyUp
        });
        inp.key_code = key_code;
        inp.is_repeat = down && repeat;
        inp.flags = base_flags | mac::key_flags(key_code);
        inp
    }
}

fn send_viewer_command_internal(handle: u64, cmd_json: &str) -> i32 {
    let Some(session) = VIEWERS.lock().unwrap().get(&handle).cloned() else {
        return -1;
    };
    let Ok(parsed) = serde_json::from_str::<BridgeCommand>(cmd_json) else {
        return -2;
    };
    let send_one = |ctrl: ViewerControl| -> i32 {
        if session.command_tx.send(ctrl).is_ok() {
            0
        } else {
            -3
        }
    };
    match parsed {
        BridgeCommand::RelayMenu { scope, command } => session
            .shared
            .lock()
            .unwrap()
            .relay_menu
            .perform(scope, command),
        BridgeCommand::CanvasPresented {
            stream,
            width,
            height,
        } => send_one(
            ViewerCommand::Collaboration(CollaborationCommand::Presented(
                stream
                    .zip(width)
                    .zip(height)
                    .map(|((stream, width), height)| (stream, width, height)),
            ))
            .into(),
        ),
        BridgeCommand::CollaborationListen { enabled } => {
            send_one(ViewerCommand::Collaboration(CollaborationCommand::Listen(enabled)).into())
        }
        BridgeCommand::AnnotationConsent { enabled } => send_one(
            ViewerCommand::Collaboration(CollaborationCommand::AnnotationConsent(enabled)).into(),
        ),
        BridgeCommand::CollaborationSurface {
            lane,
            canvas,
            revision,
            action,
            points,
        } => {
            let surface = match lane {
                0 => Surface::Annotation,
                1 => Surface::Pen,
                2 => Surface::Touch,
                _ => return -2,
            };
            send_one(
                ViewerCommand::Collaboration(CollaborationCommand::Surface {
                    surface,
                    canvas,
                    revision,
                    action,
                    points,
                })
                .into(),
            )
        }
        BridgeCommand::Terminal { session_id, frame } => {
            if frame.len() > 5464 {
                return -2;
            }
            let Some(payload) =
                relay::base64_decode(&frame).filter(|p| !p.is_empty() && p.len() <= 4096)
            else {
                return -2;
            };
            send_one(
                ViewerCommand::Terminal(TerminalFrame {
                    session_id,
                    payload,
                })
                .into(),
            )
        }
        BridgeCommand::ChatConsent { allowed } => {
            send_one(ViewerCommand::Tool(SessionToolCommand::ChatConsent(allowed)).into())
        }
        BridgeCommand::SendChat { text } => {
            send_one(ViewerCommand::Tool(SessionToolCommand::ChatText(text)).into())
        }
        BridgeCommand::StartRecording => {
            send_one(ViewerCommand::Tool(SessionToolCommand::StartPlatformRecording).into())
        }
        BridgeCommand::StopRecording => {
            send_one(ViewerCommand::Tool(SessionToolCommand::StopRecording).into())
        }
        BridgeCommand::SystemSummary => {
            send_one(ViewerCommand::Tool(SessionToolCommand::Summary).into())
        }
        BridgeCommand::Disconnect => send_one(ViewerCommand::Disconnect.into()),
        BridgeCommand::Idle { idle } => send_one(ViewerControl::Idle(idle)),
        BridgeCommand::RetryNow => send_one(ViewerControl::RetryNow),
        BridgeCommand::AccountPin { request, pin } => {
            let pending = session
                .shared
                .lock()
                .unwrap()
                .unattended_pin
                .take_if(|(id, _)| *id == request);
            if pending.is_some_and(|(_, send)| send.send(pin).is_ok()) {
                0
            } else {
                -3
            }
        }
        BridgeCommand::AutoReconnect { enabled } => send_one(ViewerControl::AutoReconnect(enabled)),
        BridgeCommand::Pause { paused } => send_one(ViewerCommand::Pause(paused).into()),
        BridgeCommand::ReleaseInput => send_one(ViewerCommand::ReleaseInput.into()),
        BridgeCommand::SelectCodec { codec } => {
            let preference = match codec.as_str() {
                "auto" => None,
                "h264" => Some(VideoCodec::H264),
                "hevc" => Some(VideoCodec::Hevc),
                "av1" => Some(VideoCodec::Av1),
                _ => return -2,
            };
            send_one(ViewerCommand::SelectCodec(preference).into())
        }
        BridgeCommand::Quality {
            longest_edge,
            frames_per_second,
            megabits,
            preset_id,
        } => {
            let settings = StreamSettings::new(longest_edge, frames_per_second, megabits);
            let command = match preset_id {
                Some(id) => ViewerCommand::QualityPreset(settings, id),
                None => ViewerCommand::Quality(settings),
            };
            send_one(command.into())
        }
        BridgeCommand::RemoteApplication { request } => {
            send_one(ViewerCommand::RemoteApplication(request).into())
        }
        BridgeCommand::SelectDisplay { display_id } => {
            send_one(ViewerCommand::SelectDisplay(display_id).into())
        }
        BridgeCommand::RemoteAudio { enabled } => {
            send_one(ViewerCommand::RemoteAudio(enabled).into())
        }
        BridgeCommand::SendClipboard { text } => {
            send_one(ViewerCommand::SendClipboard(text).into())
        }
        BridgeCommand::RequestClipboard => send_one(ViewerCommand::RequestClipboard.into()),
        BridgeCommand::Input { input } => send_one(ViewerCommand::Input(input).into()),
        BridgeCommand::FlushPointer { input } => {
            send_one(ViewerCommand::FlushPointer(Box::new(input)).into())
        }
        BridgeCommand::TypeText {
            text,
            submit_return,
        } => send_one(
            ViewerCommand::TypeText {
                text,
                submit_return,
            }
            .into(),
        ),
        BridgeCommand::CancelTypeText => send_one(ViewerCommand::CancelTypeText.into()),
        BridgeCommand::MacKey {
            key_code,
            down,
            repeat,
            flags,
        } => send_one(
            ViewerCommand::Input(build_mac_key_event(key_code, down, repeat, flags)).into(),
        ),
        BridgeCommand::AndroidKey {
            key_code,
            down,
            repeat,
            meta_state,
            sticky_flags,
        } => {
            if key_code == 115 {
                // Caps Lock toggle action on key down
                if down {
                    return send_one(
                        ViewerCommand::Input(InputAction::ToggleCapsLock.remote_input()).into(),
                    );
                }
                return 0;
            }
            let Some(mac_code) = keymap::android_keycode_to_mac(key_code) else {
                return -4;
            };
            let combined_flags = android_meta_to_mac_flags(meta_state) | sticky_flags;
            send_one(
                ViewerCommand::Input(build_mac_key_event(mac_code, down, repeat, combined_flags))
                    .into(),
            )
        }
        BridgeCommand::AsciiText { text, sticky_flags } => {
            for ch in text.chars() {
                let Some((mac_code, shift)) = keymap::ascii_to_mac_key(ch) else {
                    continue;
                };
                let flags = sticky_flags | if shift { mac::FLAG_SHIFT | 0x02 } else { 0 };
                let down_ev = build_mac_key_event(mac_code, true, false, flags);
                let up_ev = build_mac_key_event(mac_code, false, false, flags);
                if session
                    .command_tx
                    .send(ViewerCommand::Input(down_ev).into())
                    .is_err()
                    || session
                        .command_tx
                        .send(ViewerCommand::Input(up_ev).into())
                        .is_err()
                {
                    return -3;
                }
            }
            0
        }
        BridgeCommand::InputAction { action } => {
            let act = match action.as_str() {
                "switchInputSource" => InputAction::SwitchInputSource,
                "toggleCapsLock" => InputAction::ToggleCapsLock,
                _ => return -2,
            };
            send_one(ViewerCommand::Input(act.remote_input()).into())
        }
        BridgeCommand::SessionEffects {
            muted,
            privacy,
            lock_on_disconnect,
            dim_built_in_display,
        } => send_one(
            ViewerCommand::SessionEffects(SessionEffectsState {
                muted,
                privacy,
                lock_on_disconnect,
                dim_built_in_display,
            })
            .into(),
        ),
        BridgeCommand::UnlockSession { password } => {
            send_one(ViewerCommand::UnlockSession(password).into())
        }
        BridgeCommand::DesktopAction { action, request_id } => {
            let command = match request_id {
                Some(id) => ViewerCommand::DesktopRequest(DesktopActionRequest { id, action }),
                None => ViewerCommand::DesktopAction(action),
            };
            send_one(command.into())
        }
        BridgeCommand::PushClipboardText { text } => {
            let mut guard = session.shared.lock().unwrap();
            if !guard.permits(SessionPermission::CLIPBOARD_TO_HOST) {
                return -3;
            }
            if let Some(tx) = guard.clipboard_tx.clone() {
                guard.local_clip_token = guard.local_clip_token.wrapping_add(1);
                let token = guard.local_clip_token;
                guard.staged_clipboard = Some(ClipPayload::Text(text));
                drop(guard);
                if tx
                    .try_send(ClipInput::LocalChanged {
                        token,
                        kind: Some(ClipKind::Text),
                    })
                    .is_ok()
                {
                    0
                } else {
                    -3
                }
            } else {
                drop(guard);
                send_one(ViewerCommand::SendClipboard(text).into())
            }
        }
        BridgeCommand::PullRemoteClipboard => {
            let (tx_opt, manifest_opt) = {
                let guard = session.shared.lock().unwrap();
                if let Some((_, kind)) = guard.remote_manifest {
                    let required = if kind == ClipKind::Files {
                        SessionPermission::FILES_TO_VIEWER
                    } else {
                        SessionPermission::CLIPBOARD_TO_VIEWER
                    };
                    if !guard.permits(required) {
                        return -3;
                    }
                }
                (guard.clipboard_tx.clone(), guard.remote_manifest)
            };
            if let (Some(tx), Some((rev, _))) = (tx_opt, manifest_opt) {
                if tx.try_send(ClipInput::Paste(rev)).is_ok() {
                    0
                } else {
                    -3
                }
            } else {
                send_one(ViewerCommand::RequestClipboard.into())
            }
        }
        BridgeCommand::SendFiles { paths, scope } => {
            let guard = session.shared.lock().unwrap();
            if !guard.accepts_files(scope) || !guard.permits(SessionPermission::FILES_TO_HOST) {
                return -3;
            }
            let Some(tx) = &guard.clipboard_tx else {
                return -3;
            };
            let path_bufs: Vec<PathBuf> = paths.into_iter().map(PathBuf::from).collect();
            if tx.try_send(ClipInput::DropFiles(path_bufs)).is_ok() {
                0
            } else {
                -3
            }
        }
        BridgeCommand::RespondFileOffer {
            accept,
            scope,
            offer,
        } => {
            let (tx_opt, rev_opt, accept) = {
                let mut guard = session.shared.lock().unwrap();
                if !guard.accepts_files(scope)
                    || ((scope.is_some() || offer.is_some())
                        && !guard
                            .pending_file_offer
                            .is_some_and(|(_, id)| offer == Some(id)))
                {
                    return -3;
                }
                let accept = accept && guard.permits(SessionPermission::FILES_TO_VIEWER);
                (
                    guard.clipboard_tx.clone(),
                    guard
                        .pending_file_offer
                        .take()
                        .map(|(revision, _)| revision),
                    accept,
                )
            };
            let (Some(tx), Some(revision)) = (tx_opt, rev_opt) else {
                return -3;
            };
            if tx
                .try_send(ClipInput::Decision { revision, accept })
                .is_ok()
            {
                0
            } else {
                -3
            }
        }
        BridgeCommand::NetworkChanged => {
            let rb = session.shared.lock().unwrap().relay_bridge.clone();
            if let Some(bridge) = rb {
                bridge.notify_network_changed();
            }
            let _ = session.command_tx.send(ViewerControl::RetryNow);
            0
        }
    }
}

fn pop_viewer_audio_pcm_internal(handle: u64) -> Option<Vec<f32>> {
    let session = VIEWERS.lock().unwrap().get(&handle).cloned()?;
    session.shared.lock().unwrap().audio_pcm.pop_front()
}

fn pop_viewer_received_png_internal(handle: u64) -> Option<Vec<u8>> {
    let session = VIEWERS.lock().unwrap().get(&handle).cloned()?;
    session.shared.lock().unwrap().received_png.take()
}

fn stage_viewer_clipboard_png_internal(handle: u64, png_bytes: Vec<u8>) -> i32 {
    if png_bytes.is_empty() || png_bytes.len() > clipboard::MAX_PNG_BYTES {
        return -2;
    }
    let Some(session) = VIEWERS.lock().unwrap().get(&handle).cloned() else {
        return -1;
    };
    let mut guard = session.shared.lock().unwrap();
    if !guard.permits(SessionPermission::CLIPBOARD_TO_HOST) {
        return -3;
    }
    let Some(tx) = guard.clipboard_tx.clone() else {
        return -3;
    };
    guard.local_clip_token = guard.local_clip_token.wrapping_add(1);
    let token = guard.local_clip_token;
    guard.staged_clipboard = Some(ClipPayload::Png(png_bytes));
    drop(guard);
    if tx
        .try_send(ClipInput::LocalChanged {
            token,
            kind: Some(ClipKind::Png),
        })
        .is_ok()
    {
        0
    } else {
        -3
    }
}

fn get_viewer_cursor_png_internal(handle: u64, expected_seq: Option<u64>) -> Option<Vec<u8>> {
    let session = VIEWERS.lock().unwrap().get(&handle).cloned()?;
    let guard = session.shared.lock().unwrap();
    guard.cursor_png(expected_seq)
}

fn poll_viewer_events_internal(handle: u64, max_events: usize) -> String {
    let Some(session) = VIEWERS.lock().unwrap().get(&handle).cloned() else {
        return "[]".to_string();
    };
    let mut guard = session.shared.lock().unwrap();
    if let Some(menu) = guard.relay_menu.event() {
        guard.events.push_back(menu);
    }
    let count = max_events.clamp(1, 128).min(guard.events.len());
    let mut batch = Vec::with_capacity(count);
    for _ in 0..count {
        if let Some(ev) = guard.events.pop_front() {
            batch.push(ev);
        }
    }
    if batch.len() < max_events.clamp(1, 128)
        && let Some(sample) = guard.relay_usage.take()
    {
        batch.push(sample);
    }
    if batch.len() < max_events.clamp(1, 128)
        && let Some(report) = guard.usage_report(std::time::Instant::now())
    {
        batch.push(report);
    }
    Value::Array(batch).to_string()
}

fn pop_viewer_frame_internal(handle: u64) -> Option<(QueuedFrame, u64)> {
    let session = VIEWERS.lock().unwrap().get(&handle).cloned()?;
    session.shared.lock().unwrap().video.pop()
}

// The original C interop API correlates by packet sequence. The Android codec uses
// unique local tags so an output from a retired stream cannot ACK a replacement frame.
fn confirm_viewer_decoded_internal(handle: u64, sequence: u32) -> bool {
    let Some(session) = VIEWERS.lock().unwrap().get(&handle).cloned() else {
        return false;
    };
    let mut guard = session.shared.lock().unwrap();
    let Some(index) = guard.video.pending.iter().position(|(_, r, _)| {
        matches!(r, DecodeReceipt::Legacy(seq) | DecodeReceipt::Media(_, seq) if *seq == sequence)
    }) else { return false };
    let (_, receipt, _) = guard.video.pending.remove(index).unwrap();
    guard
        .ack_sender
        .as_ref()
        .is_some_and(|sender| sender.send(receipt).is_ok())
}

fn complete_viewer_tag(handle: u64, tag: u64, success: bool, downgrade: bool) -> bool {
    let Some(session) = VIEWERS.lock().unwrap().get(&handle).cloned() else {
        return false;
    };
    let mut guard = session.shared.lock().unwrap();
    let Some((receipt, codec)) = guard.video.take_tag(tag) else {
        return false;
    };
    if success {
        guard
            .ack_sender
            .as_ref()
            .is_some_and(|sender| sender.send(receipt).is_ok())
    } else {
        session
            .command_tx
            .send(
                ViewerCommand::DecoderFailed(if downgrade && codec == 2 {
                    DecodeReceipt::Av1Failed
                } else {
                    receipt
                })
                .into(),
            )
            .is_ok()
    }
}

fn stop_viewer_internal(handle: u64) {
    if let Some(session) = VIEWERS.lock().unwrap().remove(&handle) {
        if let Some(stop) = &session.assist_stop {
            stop.send_replace(true);
        } else {
            let _ = session.command_tx.send(ViewerCommand::Disconnect.into());
        }
    }
}

// MARK: - C ABI (used by AppChecks/MobileInteropChecks.swift)

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_parse_invitation(ptr: *const u8, len: usize) -> *mut c_char {
    let Some(text) = slice_str(ptr, len) else {
        return into_c_string(json!({ "ok": false }).to_string());
    };
    into_c_string(parse_invitation_json(text))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_encode_qr(ptr: *const u8, len: usize) -> *mut c_char {
    let Some(text) = slice_str(ptr, len) else {
        return into_c_string(json!({ "ok": false }).to_string());
    };
    into_c_string(encode_qr_json(text))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_decode_qr_luminance(
    ptr: *const u8,
    len: usize,
    width: u32,
    height: u32,
    row_stride: u32,
) -> *mut c_char {
    if ptr.is_null() {
        return into_c_string(json!({ "ok": false }).to_string());
    }
    let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
    into_c_string(decode_qr_luminance_json(
        slice,
        width as usize,
        height as usize,
        row_stride as usize,
    ))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_normalize_pairing_code(
    ptr: *const u8,
    len: usize,
) -> *mut c_char {
    let Some(text) = slice_str(ptr, len) else {
        return into_c_string(String::new());
    };
    into_c_string(normalize_pairing_code_str(text))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_viewer_start(ptr: *const u8, len: usize) -> u64 {
    let Some(json_str) = slice_str(ptr, len) else {
        return 0;
    };
    start_viewer_internal(json_str)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_viewer_command(handle: u64, ptr: *const u8, len: usize) -> i32 {
    let Some(json_str) = slice_str(ptr, len) else {
        return -2;
    };
    send_viewer_command_internal(handle, json_str)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_viewer_poll_events(handle: u64, max_events: u32) -> *mut c_char {
    into_c_string(poll_viewer_events_internal(handle, max_events as usize))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_viewer_pop_video_frame(
    handle: u64,
    out_meta: *mut QdVideoFrameMeta,
    out_buf: *mut u8,
    buf_cap: usize,
) -> isize {
    let Some(session) = VIEWERS.lock().unwrap().get(&handle).cloned() else {
        return 0;
    };
    let mut guard = session.shared.lock().unwrap();
    let Some(front) = guard.video.frames.front() else {
        return 0;
    };
    if !out_meta.is_null() {
        unsafe { *out_meta = front.meta };
    }
    if out_buf.is_null() || buf_cap < front.annex_b.len() {
        return -(front.annex_b.len() as isize);
    }
    let (frame, _) = guard.video.pop().unwrap();
    drop(guard);
    unsafe { std::ptr::copy_nonoverlapping(frame.annex_b.as_ptr(), out_buf, frame.annex_b.len()) };
    frame.annex_b.len() as isize
}

#[unsafe(no_mangle)]
pub extern "C" fn qd_mobile_viewer_decoded(handle: u64, sequence: u32) -> bool {
    confirm_viewer_decoded_internal(handle, sequence)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_viewer_cursor_png(
    handle: u64,
    out_buf: *mut u8,
    buf_cap: usize,
) -> isize {
    let Some(png) = get_viewer_cursor_png_internal(handle, None) else {
        return 0;
    };
    if !out_buf.is_null() && buf_cap >= png.len() {
        unsafe { std::ptr::copy_nonoverlapping(png.as_ptr(), out_buf, png.len()) };
        png.len() as isize
    } else {
        -(png.len() as isize)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_viewer_pop_audio_pcm(
    handle: u64,
    out_floats: *mut f32,
    float_cap: usize,
) -> isize {
    let Some(pcm) = pop_viewer_audio_pcm_internal(handle) else {
        return 0;
    };
    if !out_floats.is_null() && float_cap >= pcm.len() {
        unsafe { std::ptr::copy_nonoverlapping(pcm.as_ptr(), out_floats, pcm.len()) };
        pcm.len() as isize
    } else {
        -(INTERLEAVED_SAMPLES as isize)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_viewer_pop_received_png(
    handle: u64,
    out_buf: *mut u8,
    buf_cap: usize,
) -> isize {
    let Some(png) = pop_viewer_received_png_internal(handle) else {
        return 0;
    };
    if !out_buf.is_null() && buf_cap >= png.len() {
        unsafe { std::ptr::copy_nonoverlapping(png.as_ptr(), out_buf, png.len()) };
        png.len() as isize
    } else {
        -(png.len() as isize)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_viewer_stage_clipboard_png(
    handle: u64,
    ptr: *const u8,
    len: usize,
) -> i32 {
    if ptr.is_null() || len == 0 {
        return -2;
    }
    let bytes = unsafe { std::slice::from_raw_parts(ptr, len) }.to_vec();
    stage_viewer_clipboard_png_internal(handle, bytes)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_relay_probe_cert(ptr: *const u8, len: usize) -> *mut c_char {
    let Some(endpoint_str) = slice_str(ptr, len) else {
        return into_c_string(json!({ "ok": false, "error": "地址为空" }).to_string());
    };
    into_c_string(relay_probe_cert_json(endpoint_str))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_relay_inspect(ptr: *const u8, len: usize) -> *mut c_char {
    let Some(req_json) = slice_str(ptr, len) else {
        return into_c_string(json!({ "ok": false, "error": "参数为空" }).to_string());
    };
    into_c_string(relay_inspect_json(req_json))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_account_command(ptr: *const u8, len: usize) -> *mut c_char {
    let input = if len <= account_bridge::MAX_REQUEST {
        slice_str(ptr, len).unwrap_or("")
    } else {
        ""
    };
    into_c_string(account_bridge::execute(input))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_port_mapping_command(ptr: *const u8, len: usize) -> *mut c_char {
    let Some(cmd_json) = slice_str(ptr, len) else {
        return into_c_string(json!({ "ok": false, "error": "命令为空" }).to_string());
    };
    into_c_string(mobile_bridge::execute_port_mapping_command(
        &RUNTIME, cmd_json,
    ))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_verify_android_update(
    ptr: *const u8,
    len: usize,
) -> *mut c_char {
    let Some(req_json) = slice_str(ptr, len) else {
        return into_c_string(json!({ "ok": false, "error": "参数为空" }).to_string());
    };
    into_c_string(verify_android_update_json(req_json))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_verify_apk_file(ptr: *const u8, len: usize) -> *mut c_char {
    let Some(req_json) = slice_str(ptr, len) else {
        return into_c_string(json!({ "ok": false, "error": "参数为空" }).to_string());
    };
    into_c_string(verify_apk_file_json(req_json))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_host_start(ptr: *const u8, len: usize) -> *mut c_char {
    let Some(req_json) = slice_str(ptr, len) else {
        return into_c_string(json!({ "ok": false, "error": "参数为空" }).to_string());
    };
    into_c_string(host_bridge::start_host_json(&RUNTIME, req_json))
}

#[unsafe(no_mangle)]
pub extern "C" fn qd_mobile_host_has_frame_credit(handle: u64) -> bool {
    host_bridge::host_has_frame_credit(handle)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_host_submit_h264(
    handle: u64,
    ptr: *const u8,
    len: usize,
) -> i32 {
    if ptr.is_null() || len == 0 {
        return -2;
    }
    let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
    host_bridge::host_submit_h264_annex_b(handle, slice)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_host_submit_audio_pcm_i16(
    handle: u64,
    ptr: *const u8,
    len: usize,
) -> i32 {
    if ptr.is_null() || len == 0 {
        return 0;
    }
    let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
    host_bridge::host_submit_audio_pcm_i16_le(handle, slice)
}

#[unsafe(no_mangle)]
pub extern "C" fn qd_mobile_host_poll_events(handle: u64) -> *mut c_char {
    into_c_string(host_bridge::host_poll_events_json(handle))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_host_command(
    handle: u64,
    ptr: *const u8,
    len: usize,
) -> *mut c_char {
    let Some(cmd_json) = slice_str(ptr, len) else {
        return into_c_string(json!({ "ok": false, "error": "命令为空" }).to_string());
    };
    into_c_string(host_bridge::host_command_json(handle, cmd_json))
}

#[unsafe(no_mangle)]
pub extern "C" fn qd_mobile_host_stop(handle: u64) {
    host_bridge::stop_host(handle);
}

#[unsafe(no_mangle)]
pub extern "C" fn qd_mobile_viewer_stop(handle: u64) {
    stop_viewer_internal(handle);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn qd_mobile_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe { drop(CString::from_raw(ptr)) };
    }
}

use quietdesk_core::outbound_proxy::{self, Scope as ProxyScope};

// MARK: - Android JNI Symbols (`local.quietdesk.mobile.core.NativeBridge`)

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_configureOutboundProxy(
    env: *mut JNIEnv,
    _class: jclass,
    profiles: jstring,
) {
    let raw = unsafe { read_jstring(env, profiles) }.unwrap_or_default();
    let scopes: Value = serde_json::from_str(&raw)
        .unwrap_or_else(|_| json!({"account": null, "relay": null, "direct": null}));
    outbound_proxy::configure(&scopes);
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_validateOutboundProxy(
    env: *mut JNIEnv,
    _class: jclass,
    profile: jstring,
) -> jni_ffi::jboolean {
    let raw = unsafe { read_jstring(env, profile) }.unwrap_or_default();
    serde_json::from_str(&raw)
        .is_ok_and(|value| outbound_proxy::Profile::parse(value).is_ok())
        .into()
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_parseInvitation(
    env: *mut JNIEnv,
    _class: jclass,
    text: jstring,
) -> jstring {
    let raw = unsafe { read_jstring(env, text) }.unwrap_or_default();
    unsafe { make_jstring(env, &parse_invitation_json(&raw)) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_encodeQr(
    env: *mut JNIEnv,
    _class: jclass,
    text: jstring,
) -> jstring {
    let raw = unsafe { read_jstring(env, text) }.unwrap_or_default();
    unsafe { make_jstring(env, &encode_qr_json(&raw)) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_normalizePairingCode(
    env: *mut JNIEnv,
    _class: jclass,
    code: jstring,
) -> jstring {
    let raw = unsafe { read_jstring(env, code) }.unwrap_or_default();
    unsafe { make_jstring(env, &normalize_pairing_code_str(&raw)) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_decodeQrLuminance(
    env: *mut JNIEnv,
    _class: jclass,
    y_plane: jbyteArray,
    width: jint,
    height: jint,
    row_stride: jint,
) -> jstring {
    if width <= 0 || height <= 0 || row_stride < width {
        return unsafe { make_jstring(env, &json!({ "ok": false }).to_string()) };
    }
    let Some(bytes) = (unsafe { read_jbyte_array(env, y_plane, 16 * 1024 * 1024) }) else {
        return unsafe { make_jstring(env, &json!({ "ok": false }).to_string()) };
    };
    let result =
        decode_qr_luminance_json(&bytes, width as usize, height as usize, row_stride as usize);
    unsafe { make_jstring(env, &result) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerStart(
    env: *mut JNIEnv,
    _class: jclass,
    config_json: jstring,
) -> jlong {
    let Some(cfg) = (unsafe { read_jstring(env, config_json) }) else {
        return 0;
    };
    start_viewer_internal(&cfg) as jlong
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_approvalStart(
    env: *mut JNIEnv,
    _class: jclass,
    config_json: jstring,
) -> jlong {
    let Some(cfg) = (unsafe { read_jstring(env, config_json) }) else {
        return 0;
    };
    start_approval_internal(&cfg) as jlong
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_approvalStatus(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
) -> jstring {
    unsafe { make_jstring(env, &approval_status_internal(handle as u64)) }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_approvalStop(
    _env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
) {
    stop_approval_internal(handle as u64);
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerCommand(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    cmd_json: jstring,
) -> jint {
    let Some(cmd) = (unsafe { read_jstring(env, cmd_json) }) else {
        return -2;
    };
    send_viewer_command_internal(handle as u64, &cmd)
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerPollEvents(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    max_events: jint,
) -> jstring {
    let events = poll_viewer_events_internal(handle as u64, max_events.max(1) as usize);
    unsafe { make_jstring(env, &events) }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerScreenshotToken(
    _env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    session_high: jlong,
    session_low: jlong,
    transport_epoch: jlong,
    codec_epoch: jlong,
    width: jint,
    height: jint,
) -> jlong {
    let Some(session) = VIEWERS.lock().unwrap().get(&(handle as u64)).cloned() else {
        return 0;
    };
    let shared = session.shared.lock().unwrap();
    let stream = MediaStreamId {
        session_id: Uuid::from_u64_pair(session_high as u64, session_low as u64),
        transport_epoch: transport_epoch as u32,
        codec_epoch: codec_epoch as u32,
    };
    shared.screenshot.token(stream, width.into(), height.into()) as jlong
}

/// Android-private prefix: presentation tag, codec and flags, then the negotiated stream identity.
#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerPopVideoFrame(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
) -> jbyteArray {
    let Some((frame, tag)) = pop_viewer_frame_internal(handle as u64) else {
        return std::ptr::null_mut();
    };
    let flags = frame.meta.is_keyframe | (u32::from(frame.first_in_stream) << 1);
    let mut packet = Vec::with_capacity(40 + frame.annex_b.len());
    packet.extend_from_slice(&tag.to_be_bytes());
    packet.extend_from_slice(&frame.meta.codec.to_be_bytes());
    packet.extend_from_slice(&flags.to_be_bytes());
    if let DecodeReceipt::Media(stream, _) = frame.receipt {
        packet.extend_from_slice(stream.session_id.as_bytes());
        packet.extend_from_slice(&stream.transport_epoch.to_be_bytes());
        packet.extend_from_slice(&stream.codec_epoch.to_be_bytes());
    } else {
        packet.extend_from_slice(&[0; 24]);
    }
    packet.extend_from_slice(&frame.annex_b);
    unsafe { make_jbyte_array(env, &packet) }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerFinishVideoFrame(
    _env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    tag: jlong,
    success: jboolean,
    downgrade: jboolean,
) -> jboolean {
    jboolean::from(complete_viewer_tag(
        handle as u64,
        tag as u64,
        success != 0,
        downgrade != 0,
    ))
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerGetCursorPng(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    image_seq: jlong,
) -> jbyteArray {
    let Some(png) = get_viewer_cursor_png_internal(handle as u64, Some(image_seq as u64)) else {
        return std::ptr::null_mut();
    };
    unsafe { make_jbyte_array(env, &png) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerPopAudioPcm(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
) -> jfloatArray {
    let Some(pcm) = pop_viewer_audio_pcm_internal(handle as u64) else {
        return std::ptr::null_mut();
    };
    unsafe { make_jfloat_array(env, &pcm) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerPopReceivedPng(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
) -> jbyteArray {
    let Some(png) = pop_viewer_received_png_internal(handle as u64) else {
        return std::ptr::null_mut();
    };
    unsafe { make_jbyte_array(env, &png) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerStageClipboardPng(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    png_bytes: jbyteArray,
) -> jint {
    let Some(bytes) = (unsafe { read_jbyte_array(env, png_bytes, clipboard::MAX_PNG_BYTES) })
    else {
        return -2;
    };
    stage_viewer_clipboard_png_internal(handle as u64, bytes)
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_relayProbeCertificate(
    env: *mut JNIEnv,
    _class: jclass,
    endpoint: jstring,
) -> jstring {
    let raw = unsafe { read_jstring(env, endpoint) }.unwrap_or_default();
    unsafe { make_jstring(env, &relay_probe_cert_json(&raw)) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_relayInspectNode(
    env: *mut JNIEnv,
    _class: jclass,
    config_json: jstring,
) -> jstring {
    let raw = unsafe { read_jstring(env, config_json) }.unwrap_or_default();
    unsafe { make_jstring(env, &relay_inspect_json(&raw)) }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerStop(
    _env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
) {
    stop_viewer_internal(handle as u64);
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_accountCommandUtf8(
    env: *mut JNIEnv,
    _class: jclass,
    input: jbyteArray,
) -> jbyteArray {
    let input = unsafe { read_jbyte_array(env, input, account_bridge::MAX_REQUEST) };
    let text = input
        .as_deref()
        .and_then(|input| std::str::from_utf8(input).ok())
        .unwrap_or("");
    unsafe { make_jbyte_array(env, account_bridge::execute(text).as_bytes()) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_portMappingCommand(
    env: *mut JNIEnv,
    _class: jclass,
    cmd_json: jstring,
) -> jstring {
    let raw = unsafe { read_jstring(env, cmd_json) }.unwrap_or_default();
    unsafe {
        make_jstring(
            env,
            &mobile_bridge::execute_port_mapping_command(&RUNTIME, &raw),
        )
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_selectAndroidUpdate(
    env: *mut JNIEnv,
    _class: jclass,
    req_json: jstring,
) -> jstring {
    let raw = unsafe { read_jstring(env, req_json) }.unwrap_or_default();
    unsafe { make_jstring(env, &rollout::select(&raw)) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_verifyAndroidUpdate(
    env: *mut JNIEnv,
    _class: jclass,
    req_json: jstring,
) -> jstring {
    let raw = unsafe { read_jstring(env, req_json) }.unwrap_or_default();
    unsafe { make_jstring(env, &verify_android_update_json(&raw)) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_verifyApkFile(
    env: *mut JNIEnv,
    _class: jclass,
    req_json: jstring,
) -> jstring {
    let raw = unsafe { read_jstring(env, req_json) }.unwrap_or_default();
    unsafe { make_jstring(env, &verify_apk_file_json(&raw)) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_formatInvitation(
    env: *mut JNIEnv,
    _class: jclass,
    address: jstring,
    port: jint,
    pairing_code: jstring,
) -> jstring {
    let addr = unsafe { read_jstring(env, address) }.unwrap_or_default();
    let code = unsafe { read_jstring(env, pairing_code) }.unwrap_or_default();
    if !(1..=65_535).contains(&port) {
        return unsafe { make_jstring(env, "") };
    }
    let formatted = PairingKey::parse(&code)
        .and_then(|key| ConnectionInvitation::new(&addr, port as u16, &key))
        .map(|inv| inv.text())
        .unwrap_or_default();
    unsafe { make_jstring(env, &formatted) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_terminalCommandUtf8(
    env: *mut JNIEnv,
    _class: jclass,
    command: jbyteArray,
) -> jbyteArray {
    let reply = unsafe { read_jbyte_array(env, command, 24 * 1024) }
        .and_then(mobile_bridge::terminal_command)
        .unwrap_or_default();
    unsafe { make_jbyte_array(env, reply.as_bytes()) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_accountFilesCommandUtf8(
    env: *mut JNIEnv,
    _class: jclass,
    command: jbyteArray,
) -> jbyteArray {
    let text = unsafe { read_jbyte_array(env, command, account_bridge::MAX_REQUEST) }
        .and_then(|bytes| String::from_utf8(bytes).ok())
        .unwrap_or_default();
    let reply = account_files::execute(&text);
    unsafe { make_jbyte_array(env, reply.as_bytes()) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_hostStart(
    env: *mut JNIEnv,
    _class: jclass,
    config_json: jstring,
) -> jstring {
    let raw = unsafe { read_jstring(env, config_json) }.unwrap_or_default();
    unsafe { make_jstring(env, &host_bridge::start_host_json(&RUNTIME, &raw)) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_hostStartWithAccountTrust(
    env: *mut JNIEnv,
    _class: jclass,
    config_json: jstring,
    store: jni_ffi::jobject,
) -> jstring {
    let raw = unsafe { read_jstring(env, config_json) }.unwrap_or_default();
    unsafe {
        make_jstring(
            env,
            &host_bridge::start_host_with_trust(&RUNTIME, &raw, env, store),
        )
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_hostHasFrameCredit(
    _env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
) -> jboolean {
    u8::from(host_bridge::host_has_frame_credit(handle as u64))
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_hostSubmitVideo(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    generation: jlong,
    av1: jboolean,
    config: jboolean,
    bytes: jbyteArray,
) -> jint {
    let Some(bytes) = (unsafe { read_jbyte_array(env, bytes, 8 * 1024 * 1024) }) else {
        return -2;
    };
    let codec = if av1 != 0 {
        VideoCodec::Av1
    } else {
        VideoCodec::H264
    };
    host_bridge::host_submit_video(
        handle as u64,
        Some(generation as u64),
        codec,
        config != 0,
        &bytes,
    )
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_hostFinishEncoderConfigure(
    _env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    generation: jlong,
    av1: jboolean,
) {
    host_bridge::host_finish_encoder_configure(handle as u64, generation as u64, av1 != 0);
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_hostFinishAv1Probe(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    id: jstring,
    config: jbyteArray,
    picture: jbyteArray,
) {
    let Some(id) = (unsafe { read_jstring(env, id) }).and_then(|id| Uuid::parse_str(&id).ok())
    else {
        return;
    };
    let config = unsafe { read_jbyte_array(env, config, 16 * 1024) }.unwrap_or_default();
    let picture = unsafe { read_jbyte_array(env, picture, 8 * 1024 * 1024) }.unwrap_or_default();
    host_bridge::host_finish_av1_probe(handle as u64, id, &config, &picture);
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_hostSubmitAudioPcm(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    pcm_le_bytes: jbyteArray,
) -> jint {
    const MAX_PCM_BYTES: usize = 256 * 1024;
    let Some(bytes) = (unsafe { read_jbyte_array(env, pcm_le_bytes, MAX_PCM_BYTES) }) else {
        return -2;
    };
    host_bridge::host_submit_audio_pcm_i16_le(handle as u64, &bytes)
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_hostPollEventsUtf8(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
) -> jbyteArray {
    let events_json = host_bridge::host_poll_events_json(handle as u64);
    unsafe { make_jbyte_array(env, events_json.as_bytes()) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_hostCommand(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    cmd_json: jstring,
) -> jstring {
    let raw = unsafe { read_jstring(env, cmd_json) }.unwrap_or_default();
    unsafe { make_jstring(env, &host_bridge::host_command_json(handle as u64, &raw)) }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_hostStop(
    _env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
) {
    host_bridge::stop_host(handle as u64);
}

#[cfg(test)]
mod video_queue_tests {
    #[test]
    fn clipboard_file_decisions_cannot_follow_a_reconnect_or_bypass_a_metered_route() {
        let mut state = ViewerSharedState::default();
        assert!(!state.accepts_files(None));
        let scope = Uuid::new_v4();
        state.file_scope = scope;
        assert!(state.accepts_files(None));
        state.file_charge = Some("mutual");
        assert!(!state.accepts_files(None));
        assert!(state.accepts_files(Some(scope)));
        state.file_scope = Uuid::new_v4();
        state.file_charge = None;
        assert!(!state.accepts_files(Some(scope)));
    }

    #[test]
    fn relay_samples_replace_stale_usage_without_replacing_the_warning() {
        let mut state = ViewerSharedState::default();
        let usage = quietdesk_core::account_relay::RelayUsage {
            platform: false,
            used: 9_007_199_254_740_993,
            reserved: 400,
            remaining: None,
            last_budget: true,
        };
        state.relay_sample(Some(usage), true);
        let event = state.relay_usage.as_ref().unwrap();
        assert_eq!(event["usage"]["used"], "9007199254740993");
        assert!(event["usage"]["remaining"].is_null());
        state.relay_sample(None, false);
        assert!(state.relay_usage.take().unwrap()["usage"].is_null());
        assert_eq!(state.events.len(), 1);
        assert_eq!(state.events[0]["event"], "relayBudgetWarning");
    }

    use super::*;

    #[test]
    fn cursor_image_matches_its_hotspot_and_does_not_replay_old_motion() {
        let mut bridge = ViewerSharedState::default();
        let mut cursor = CursorPresentationState::default();
        let mut position = CursorPosition {
            cursor_id: Uuid::new_v4(),
            epoch: 1,
            sequence: 1,
            inside_display: true,
            x: 0.25,
            y: 0.75,
        };
        cursor.position = Some(position);
        cursor.image = Some(Arc::new(
            CursorImage::from_rgba(1, 1, 1.0, 1.0, 0.0, 0.0, &[0, 0, 0, 255]).unwrap(),
        ));
        let first = bridge.cursor_event(&cursor);
        assert_eq!(first["positionChanged"], true);
        let seq = first["imageSeq"].as_u64().unwrap();
        assert!(bridge.cursor_png(Some(seq)).is_some());
        cursor.image = Some(Arc::new(
            CursorImage::from_rgba(1, 1, 1.0, 1.0, 0.5, 0.5, &[255; 4]).unwrap(),
        ));
        let shape = bridge.cursor_event(&cursor);
        assert_eq!(shape["positionChanged"], false);
        assert_eq!(shape["hotSpotX"], 0.5);
        assert!(bridge.cursor_png(Some(seq)).is_none());
        assert_eq!(
            bridge.cursor_png(shape["imageSeq"].as_u64()),
            bridge.cursor_png(None)
        );
        position.sequence += 1;
        position.x = 0.75;
        cursor.position = Some(position);
        let moved = bridge.cursor_event(&cursor);
        assert_eq!(moved["positionChanged"], true);
        assert_eq!(moved["imageSeq"], shape["imageSeq"]);
        cursor.image = None;
        assert_eq!(bridge.cursor_event(&cursor)["hasImage"], false);
        assert!(bridge.cursor_png(None).is_none());
    }

    fn frame(receipt: DecodeReceipt) -> QueuedFrame {
        QueuedFrame {
            meta: QdVideoFrameMeta::default(),
            annex_b: vec![1],
            receipt,
            first_in_stream: false,
        }
    }

    #[test]
    fn usage_counts_payload_once_and_survives_a_decoder_reset() {
        let mut state = ViewerSharedState::default();
        let packet = VideoPacket {
            sequence: 10,
            codec: VideoCodec::Hevc,
            vps: vec![0; 2],
            sps: vec![0; 3],
            pps: vec![0; 4],
            avcc: vec![0; 5],
        };
        let now = std::time::Instant::now();
        assert!(state.usage_report(now).is_none());
        state.received_picture(&packet);
        assert_eq!(state.usage_report(now).unwrap()["bytes"], 14);
        state.video.reset();
        assert!(state.usage_report(now + Duration::from_secs(1)).is_none());
        state.received_picture(&packet);
        assert!(state.usage_report(now).is_none());
        assert_eq!(
            state.usage_report(now + Duration::from_secs(1)).unwrap()["bytes"],
            28
        );
        assert!(ViewerSharedState::default().usage_report(now).is_none());
    }

    #[test]
    fn repeated_media_notifications_keep_every_frame_and_pending_decode() {
        let stream = MediaStreamId {
            session_id: Uuid::new_v4(),
            transport_epoch: 1,
            codec_epoch: 1,
        };
        let mut queue = VideoQueue::default();
        queue.receiving(Some(stream));
        for sequence in 10..15 {
            queue
                .enqueue(frame(DecodeReceipt::Media(stream, sequence)))
                .unwrap();
            queue.receiving(Some(stream));
        }
        let tags: Vec<_> = (10..15).map(|_| queue.pop().unwrap().1).collect();
        for (sequence, tag) in (10..15).zip(tags) {
            queue.receiving(Some(stream));
            assert_eq!(
                queue.take_tag(tag).map(|(receipt, _)| receipt),
                Some(DecodeReceipt::Media(stream, sequence))
            );
        }
        assert!(queue.pending.is_empty());
    }

    #[test]
    fn late_decoder_output_cannot_ack_a_reused_sequence_after_switch_or_reconnect() {
        let old = MediaStreamId {
            session_id: Uuid::new_v4(),
            transport_epoch: 1,
            codec_epoch: 1,
        };
        let next = MediaStreamId {
            transport_epoch: 2,
            ..old
        };
        let mut queue = VideoQueue::default();
        queue.receiving(Some(old));
        queue.enqueue(frame(DecodeReceipt::Legacy(7))).unwrap();
        queue.enqueue(frame(DecodeReceipt::Media(old, 7))).unwrap();
        queue.enqueue(frame(DecodeReceipt::Media(old, 8))).unwrap();
        let legacy = queue.pop().unwrap().1;
        let old_tag = queue.pop().unwrap().1;
        queue.receiving(Some(next));
        assert!(queue.pop().is_none());
        queue.enqueue(frame(DecodeReceipt::Media(next, 7))).unwrap();
        let new_tag = queue.pop().unwrap().1;
        assert_eq!(queue.take_tag(old_tag), None);
        assert_eq!(
            queue.take_tag(legacy).map(|(receipt, _)| receipt),
            Some(DecodeReceipt::Legacy(7))
        );
        queue.reset();
        queue.enqueue(frame(DecodeReceipt::Legacy(7))).unwrap();
        let reconnected = queue.pop().unwrap().1;
        assert_ne!(reconnected, new_tag);
        assert_eq!(queue.take_tag(new_tag), None);
        assert_eq!(
            queue.take_tag(reconnected).map(|(receipt, _)| receipt),
            Some(DecodeReceipt::Legacy(7))
        );
    }
    #[test]
    fn legacy_queue_bounds_include_handed_off_pictures_without_forging_receipts() {
        let mut queue = VideoQueue::default();
        for seq in 0..window::MAX_DYNAMIC_FRAMES as u32 {
            queue.enqueue(frame(DecodeReceipt::Legacy(seq))).unwrap();
        }
        let (_, tag) = queue.pop().unwrap();
        assert!(queue.enqueue(frame(DecodeReceipt::Legacy(42))).is_err());
        assert_eq!(
            queue.take_tag(tag).map(|(receipt, _)| receipt),
            Some(DecodeReceipt::Legacy(0))
        );
        queue.enqueue(frame(DecodeReceipt::Legacy(42))).unwrap();
    }
}

// The mock proxy changes process-wide routes, including those used by approval
// tasks on RUNTIME. Only tests that share these routes need to take this lock.
#[cfg(test)]
static TEST_PROXY_ROUTES: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

#[cfg(test)]
mod approval_tests {
    use super::*;

    #[test]
    fn approval_status_keeps_the_comparison_when_the_host_approves_immediately() {
        let _routes = TEST_PROXY_ROUTES.blocking_lock();
        let (listener, port) = RUNTIME.block_on(async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            (listener, port)
        });
        let grant = pairing_approval::Grant::generate().unwrap();
        let host_grant = grant.clone();
        let host = RUNTIME.spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            assert_eq!(
                pairing_approval::classify(&mut stream).await.unwrap(),
                pairing_approval::Incoming::Approval
            );
            let pending = pairing_approval::accept(stream, "Synthetic host")
                .await
                .unwrap();
            let comparison = pending.comparison_code().to_owned();
            pending.finish(Some(&host_grant)).await.unwrap();
            comparison
        });
        let cfg = json!({ "host": "127.0.0.1", "port": port, "deviceName": "Synthetic Android" })
            .to_string();
        assert_eq!(
            start_viewer_internal(&cfg),
            0,
            "missing code must not start a desktop session"
        );
        let handle = start_approval_internal(&cfg);
        assert_ne!(handle, 0);
        let (status, host_comparison) = RUNTIME.block_on(async {
            tokio::time::timeout(Duration::from_secs(3), async {
                let host_comparison = host.await.unwrap();
                loop {
                    let status: Value =
                        serde_json::from_str(&approval_status_internal(handle)).unwrap();
                    match status["state"].as_str().unwrap() {
                        "approved" => break (status, host_comparison),
                        "failed" => panic!("approval ended before the grant"),
                        _ => tokio::time::sleep(Duration::from_millis(10)).await,
                    }
                }
            })
            .await
            .unwrap()
        });
        assert_eq!(status["comparison"], host_comparison);
        assert_eq!(status["id"], grant.id.to_string());
        assert!(
            status["code"]
                .as_str()
                .is_some_and(|code| code == grant.key.code())
        );
        stop_approval_internal(handle);
        let stopped: Value = serde_json::from_str(&approval_status_internal(handle)).unwrap();
        assert_eq!(stopped["state"], "failed");
        assert!(stopped.get("code").is_none());
    }
}
