//! Android Host Mode (`M-WP8`) session bridge over `quietdesk_core::host` and `RelayHostRegistration`.
//!
//! Drives the full QuietDesk host state machine (TLS 1.2 PSK + DTLS 1.2 PSK UDP media + auxiliary
//! TCP streams + 48 kHz Opus audio + `typeTextV1` + `sessionLockV1` + `desktopActionsV1` +
//! self-hosted Relay registration with `QDP1` hole-punching) for Android `MediaProjection`,
//! `AudioPlaybackCapture`, and `AccessibilityService`, as well as macOS `MobileInteropChecks`.

mod account;
mod pairings;
mod platform_relay;
mod trust;

use crate::account_session::RouteKind;
use quietdesk_core::connection_report::{
    Control as ReportControl, Entry as ReportEntry, Reason as ReportReason, Role as ReportRole,
};

use openssl::rand::rand_bytes;
use quietdesk_core::audio::{AudioEncoder, INTERLEAVED_SAMPLES};
use quietdesk_core::audio_session::{AudioCapture, CaptureEvent, CaptureWorker};
use quietdesk_core::capabilities::SessionCapability;
use quietdesk_core::clipboard::{
    Action as ClipAction, Exchange as ClipExchange, Input as ClipInput, Kind as ClipKind,
    Payload as ClipPayload, Revision as ClipRevision, Role as ClipRole,
};
use quietdesk_core::clipboard_session::SessionClipboard;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::host::{
    self, FrameSink, FrameSubmission, HostCommand, HostConnections, HostEvent, HostOptions,
    HostPlatform,
};
use quietdesk_core::input::{InjectOp, MouseButton};
use quietdesk_core::keymap::{MacModifierMapping, PcKey, pc};
use quietdesk_core::messages::{
    DesktopPowerOutcome, RemoteDesktopAction, StreamSettings, VideoCodec, VideoStreamState,
    device_display_name,
};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::pairing_approval::{Incoming, classify};
use quietdesk_core::peer::{self, PeerConfig};
use quietdesk_core::recording_consent::RecordingTicket;
use quietdesk_core::relay::{
    self, RelayCandidateKind, RelayCredential, RelayEndpoint, RelayHostConfig,
    RelayHostRegistration, RelayHostStatus, RelayPeerAssistMode, RelayPeerPathState, RelayTrust,
};
use quietdesk_core::session_chat::SessionChatEvent;
use quietdesk_core::session_permissions::{
    SessionPermission, SessionPermissionBinding, SessionPermissionGate, SessionPermissionTicket,
};
use quietdesk_core::session_recording::RecordingStatus;
use quietdesk_core::session_system_summary::{SessionSummaryOutcome, SessionSystemSummary};
use quietdesk_core::session_tools::{HostToolCommand, SessionToolEvent};
use quietdesk_core::tls;
use quietdesk_core::video::FrameAssembler;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::{HashMap, VecDeque};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, UdpSocket as StdUdpSocket};
use std::num::NonZeroU32;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};
use tokio::net::{TcpListener, TcpStream};
use tokio::runtime::{Handle, Runtime};
use tokio::sync::{mpsc, oneshot, watch};
use tokio::task::JoinSet;
use uuid::Uuid;

static NEXT_HOST_HANDLE: AtomicU64 = AtomicU64::new(1);
static HOSTS: LazyLock<Mutex<HashMap<u64, Arc<MobileHostInstance>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

const MAX_HOST_EVENTS: usize = 512;

#[derive(Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct HostRelaySpec {
    endpoint: String,
    access_key_base64: String,
    #[serde(default)]
    pinned_cert_der_base64: Option<String>,
    #[serde(default)]
    pinned_cert_sha256_hex: Option<String>,
    #[serde(default)]
    peer_assist: Option<String>,
}

struct ParsedHostRelay {
    spec: HostRelaySpec,
    endpoint: RelayEndpoint,
    access_key: [u8; 32],
    trust: RelayTrust,
    peer_assist: RelayPeerAssistMode,
}

struct HostRelayBinding {
    spec: HostRelaySpec,
    registration: RelayHostRegistration,
}

struct HostRelayIdentity {
    runtime: Handle,
    device_id: Uuid,
    owner_key: [u8; 32],
    local_port: u16,
}

fn parse_relay_specs(
    specs: Vec<HostRelaySpec>,
    verify_certificate: bool,
) -> Result<Vec<ParsedHostRelay>> {
    specs
        .into_iter()
        .map(|spec| {
            let endpoint = RelayEndpoint::parse(&spec.endpoint)?;
            let access_key = relay::base64_decode(spec.access_key_base64.trim())
                .and_then(|bytes| bytes.try_into().ok())
                .ok_or_else(|| DeskError::invalid("中继访问密钥无效（需 32 字节 Base64）"))?;
            let trust = crate::configured_relay_trust(
                spec.pinned_cert_der_base64.as_deref(),
                spec.pinned_cert_sha256_hex.as_deref(),
            )?;
            if verify_certificate && let RelayTrust::Certificate(cert) = &trust {
                cert.validate_for(&endpoint)?;
            }
            let peer_assist = parse_peer_assist(spec.peer_assist.as_deref());
            Ok(ParsedHostRelay {
                spec,
                endpoint,
                access_key,
                trust,
                peer_assist,
            })
        })
        .collect()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HostStartRequest {
    #[serde(default)]
    device_name: String,
    #[serde(default)]
    device_id: Option<String>,
    #[serde(default)]
    owner_key_base64: Option<String>,
    #[serde(default)]
    pairing_code: Option<String>,
    #[serde(default)]
    account_sharing: bool,
    #[serde(default)]
    port: Option<u16>,
    #[serde(default = "default_true")]
    allow_ephemeral_fallback: bool,
    #[serde(default = "default_screen_width")]
    screen_width: u32,
    #[serde(default = "default_screen_height")]
    screen_height: u32,
    #[serde(default = "default_true")]
    allow_control: bool,
    lock_screen_available: Option<bool>,
    android_version: Option<String>,
    #[serde(default)]
    audio_enabled: bool,
    #[serde(default = "default_true")]
    clipboard_enabled: bool,
    #[serde(default)]
    storage_dir: Option<String>,
    #[serde(default)]
    relays: Vec<HostRelaySpec>,
}

fn default_true() -> bool {
    true
}
fn default_screen_width() -> u32 {
    1080
}
fn default_screen_height() -> u32 {
    2400
}

#[derive(Deserialize)]
#[serde(tag = "cmd", rename_all = "camelCase")]
enum HostBridgeCommand {
    ReplaceRelays {
        relays: Vec<HostRelaySpec>,
    },
    #[serde(rename_all = "camelCase")]
    SetAllowControl {
        allowed: bool,
        lock_screen_available: Option<bool>,
    },
    ClaimPowerAction {
        id: Uuid,
    },
    SetSummaryPermission {
        id: Uuid,
        allowed: bool,
    },
    ChatConsent {
        id: Uuid,
        allowed: bool,
    },
    DecideRecording {
        token: Uuid,
        allowed: bool,
    },
    StopRecording {
        token: Uuid,
    },
    SendChat {
        id: Uuid,
        text: String,
    },
    #[serde(rename_all = "camelCase")]
    AuthorizeControlEvent {
        session_id: Uuid,
        revision: u64,
    },
    CompletePowerAction {
        id: Uuid,
        outcome: DesktopPowerOutcome,
    },
    DisconnectViewer,
    DecideAccountViewer {
        id: Uuid,
        allow: bool,
        #[serde(default)]
        trust: bool,
    },
    DecidePairing {
        id: Uuid,
        allow: bool,
    },
    RevokePairing {
        id: Uuid,
    },
    RevokeAccountTrust {
        id: Uuid,
    },
    DecideMapping {
        id: Uuid,
        allow: bool,
    },
    #[serde(rename_all = "camelCase")]
    RotatePairingCode {
        #[serde(default)]
        pairing_code: Option<String>,
    },
    #[serde(rename_all = "camelCase")]
    SetAudioEnabled {
        enabled: bool,
    },
    #[serde(rename_all = "camelCase")]
    UpdateScreenSize {
        width: u32,
        height: u32,
    },
    #[serde(rename_all = "camelCase")]
    SetClipboardText {
        text: String,
    },
    PullRemoteClipboard,
    #[serde(rename_all = "camelCase")]
    RespondFileOffer {
        accept: bool,
    },
}

enum ListenerControl {
    AllowControl(bool),
    PermissionsChanged,
    Tool(Uuid, HostToolCommand),
    DisconnectViewer,
    RotateKey(tls::Acceptor),
    Stop,
}

struct ActiveAudioState {
    encoder: AudioEncoder,
    worker: CaptureWorker,
    pcm_buf: Vec<f32>,
    was_paused: bool,
}

// MediaProjection keeps encoding even when the transport window is full. After losing
// one of those pictures its subsequent inter frames may reference pixels the viewer lacks.
struct EncoderReferenceChain {
    waiting_for_idr: bool,
    last_idr_request: Instant,
}

impl EncoderReferenceChain {
    const REQUEST_INTERVAL: Duration = Duration::from_millis(300);

    fn idr_requested(now: Instant) -> Self {
        Self {
            waiting_for_idr: true,
            last_idr_request: now,
        }
    }

    fn offer(&mut self, key: bool, submit: impl FnOnce() -> FrameSubmission) -> FrameSubmission {
        let result = if key || !self.waiting_for_idr {
            submit()
        } else {
            FrameSubmission::Dropped
        };
        self.waiting_for_idr = result != FrameSubmission::Queued;
        result
    }

    fn request_due(&mut self, now: Instant, has_credit: impl FnOnce() -> bool) -> bool {
        if self.waiting_for_idr
            && now.duration_since(self.last_idr_request) >= Self::REQUEST_INTERVAL
            && has_credit()
        {
            self.last_idr_request = now;
            return true;
        }
        false
    }
}

struct PendingPowerAction {
    id: Uuid,
    authorization: Authorization,
    reply: oneshot::Sender<DesktopPowerOutcome>,
    ticket: Option<SessionPermissionTicket>,
    claimed: bool,
}

impl PendingPowerAction {
    fn claim(&mut self) -> bool {
        if self.claimed || self.reply.is_closed() || !self.authorization.valid() {
            return false;
        }
        self.claimed = true;
        true
    }
}

struct LocalRecordingRequest {
    token: Uuid,
    consent: RecordingTicket,
}

struct HostSessionPolicy {
    binding: SessionPermissionBinding,
    gate: Arc<SessionPermissionGate>,
    authorization: Authorization,
    tools_announced: bool,
    chat_supported: bool,
    summary_supported: bool,
    recording_request: Option<LocalRecordingRequest>,
}

impl HostSessionPolicy {
    fn new(device_id: Uuid, authorization: Authorization) -> Self {
        let binding = SessionPermissionBinding {
            session_id: Uuid::new_v4(),
            actor_id: match &authorization {
                Authorization::Manual(epoch) => format!("legacy:{epoch}"),
                Authorization::Pairing(id, _) => id.to_string(),
                Authorization::Account(grant) => grant.peer().to_string(),
            },
            target_id: device_id.to_string(),
        };
        let gate = Arc::new(SessionPermissionGate::new(
            binding.clone(),
            SessionPermission::VIEW | SessionPermission::RECORDING,
            None,
        ));
        Self {
            binding,
            gate,
            authorization,
            tools_announced: false,
            chat_supported: false,
            summary_supported: false,
            recording_request: None,
        }
    }

    fn update(&mut self, allow_control: bool, clipboard: bool, lock_screen: bool) {
        const CLIPBOARD: SessionPermission = SessionPermission::CLIPBOARD_TO_HOST
            .union(SessionPermission::CLIPBOARD_TO_VIEWER)
            .union(SessionPermission::FILES_TO_HOST)
            .union(SessionPermission::FILES_TO_VIEWER);
        let mut grants = SessionPermission::default();
        if clipboard {
            grants = grants | CLIPBOARD;
        }
        if allow_control && !self.authorization.deny_control() {
            grants = grants | SessionPermission::INPUT;
            if lock_screen {
                grants = grants | SessionPermission::POWER;
            }
        }
        self.gate.replace_grants(
            CLIPBOARD | SessionPermission::INPUT | SessionPermission::POWER,
            grants,
        );
    }
}

struct HostSharedState {
    events: VecDeque<Value>,
    screen_width: u32,
    screen_height: u32,
    allow_control: bool,
    lock_screen_available: Option<bool>,
    android_version: Option<String>,
    power_action: Option<PendingPowerAction>,
    viewer_active: bool,
    policy: Option<HostSessionPolicy>,
    audio_enabled: bool,
    udp: bool,
    clipboard_enabled: bool,
    pairing_code: String,
    frame_sink: Option<FrameSink>,
    assembler: FrameAssembler,
    encoder_generation: u64,
    av1_probe: Option<(Uuid, oneshot::Sender<bool>)>,
    encoder_configure: Option<(u64, oneshot::Sender<bool>)>,
    encoder_reference: EncoderReferenceChain,
    paused: bool,
    audio: Option<ActiveAudioState>,
    clipboard_text: Option<String>,
    staged_clipboard: Option<ClipPayload>,
    clipboard_tx: Option<mpsc::Sender<ClipInput>>,
    local_clip_token: u64,
    remote_manifest: Option<(ClipRevision, ClipKind)>,
    pending_file_offer_rev: Option<ClipRevision>,
}

impl HostSharedState {
    fn end_viewer(&mut self) {
        self.viewer_active = false;
        self.power_action = None;
        if let Some(policy) = self.policy.take() {
            policy.gate.end();
        }
    }

    fn refresh_permissions(&mut self) {
        if let Some(policy) = self.policy.as_mut() {
            policy.update(
                self.allow_control,
                self.clipboard_enabled,
                self.lock_screen_available == Some(true),
            );
        }
    }

    fn tool_event(&mut self, event: SessionToolEvent) {
        let Some(policy) = self.policy.as_mut() else {
            return;
        };
        let id = policy.binding.session_id;
        let event = match event {
            SessionToolEvent::Permissions {
                snapshot,
                chat,
                summary,
                ..
            } => {
                if !policy.tools_announced {
                    policy.tools_announced = true;
                    self.events.push_back(
                        json!({ "event": "chatAvailable", "id": id, "supported": chat }),
                    );
                }
                policy.chat_supported = chat;
                policy.summary_supported = summary;
                json!({ "event": "summaryPermission", "id": id, "supported": summary,
                    "allowed": snapshot.permissions().contains(SessionPermission::SYSTEM_SUMMARY) })
            }
            SessionToolEvent::Chat(SessionChatEvent::PeerConsent(allowed)) => {
                json!({ "event": "chatPeer", "allowed": allowed })
            }
            SessionToolEvent::Chat(SessionChatEvent::Text(text))
                if policy
                    .gate
                    .snapshot()
                    .permissions()
                    .contains(SessionPermission::CHAT) =>
            {
                json!({ "event": "chatText", "text": text })
            }
            SessionToolEvent::ChatSent(text) => {
                json!({ "event": "chatText", "text": text, "local": true })
            }
            SessionToolEvent::LocalChatConsent(allowed) => {
                if !allowed {
                    self.events
                        .push_back(json!({ "event": "chatPeer", "allowed": false }));
                }
                json!({ "event": "chatLocal", "allowed": allowed })
            }
            SessionToolEvent::Recording(RecordingStatus::Requested { ticket, .. }) => {
                let token = Uuid::new_v4();
                policy.recording_request = Some(LocalRecordingRequest {
                    token,
                    consent: ticket,
                });
                json!({ "event": "recordingConsent", "state": "pending", "token": token })
            }
            SessionToolEvent::Recording(RecordingStatus::Approved) => {
                let Some(request) = &policy.recording_request else {
                    return;
                };
                json!({ "event": "recordingConsent", "state": "approved", "token": request.token })
            }
            SessionToolEvent::Recording(RecordingStatus::Stopped) => {
                policy.recording_request = None;
                json!({ "event": "recordingConsent", "state": "stopped" })
            }
            _ => return,
        };
        self.push_event(event);
    }

    fn push_control_event(&mut self, mut event: Value) {
        if let Some(policy) = &self.policy {
            let snapshot = policy.gate.snapshot();
            event["sessionID"] = json!(snapshot.session_id);
            event["permissionRevision"] = json!(snapshot.revision);
        }
        self.push_event(event);
    }

    fn push_event(&mut self, event: Value) {
        if self.events.len() >= MAX_HOST_EVENTS {
            self.events.pop_front();
        }
        self.events.push_back(event);
    }
}

struct MobileHostInstance {
    shared: Mutex<HostSharedState>,
    control_tx: mpsc::UnboundedSender<ListenerControl>,
    stop_tx: watch::Sender<bool>,
    relays: Mutex<Vec<HostRelayBinding>>,
    relay_identity: Option<HostRelayIdentity>,
    platform_relay: Mutex<Option<Arc<RelayHostRegistration>>>,
    accounts: account::Accounts,
    pairings: pairings::Pairings,
    mapping_approvals: Mutex<std::collections::HashMap<Uuid, oneshot::Sender<bool>>>,
}

impl MobileHostInstance {
    fn recording_command(
        &self,
        token: Uuid,
        command: impl FnOnce(RecordingTicket) -> HostToolCommand,
    ) -> String {
        let shared = self.shared.lock().unwrap();
        let ok = shared.policy.as_ref().is_some_and(|policy| {
            policy
                .recording_request
                .as_ref()
                .filter(|request| request.token == token)
                .is_some_and(|request| {
                    self.control_tx
                        .send(ListenerControl::Tool(
                            policy.binding.session_id,
                            command(request.consent),
                        ))
                        .is_ok()
                })
        });
        json!({ "ok": ok }).to_string()
    }

    fn replace_relays(self: &Arc<Self>, next: Vec<ParsedHostRelay>) -> Result<()> {
        let Some(identity) = &self.relay_identity else {
            return if next.is_empty() {
                Ok(())
            } else {
                Err(DeskError::invalid("传统配对未启用，无法登记自托管中继"))
            };
        };
        let mut bindings = self.relays.lock().unwrap();
        if *self.stop_tx.borrow() {
            return Err(DeskError::invalid("被控端已停止"));
        }
        let _runtime = identity.runtime.enter();
        let mut previous = std::mem::take(&mut *bindings);
        for relay in next {
            if let Some(index) = previous.iter().position(|old| old.spec == relay.spec) {
                bindings.push(previous.swap_remove(index));
            } else {
                bindings.push(self.start_relay(relay, identity));
            }
        }
        for old in previous {
            old.registration.stop();
        }
        Ok(())
    }

    fn start_relay(
        self: &Arc<Self>,
        relay: ParsedHostRelay,
        identity: &HostRelayIdentity,
    ) -> HostRelayBinding {
        let status_inst = Arc::downgrade(self);
        let path_inst = status_inst.clone();
        let status_ep = relay.endpoint.address();
        let path_ep = status_ep.clone();
        let registration = RelayHostRegistration::start(RelayHostConfig {
            endpoint: relay.endpoint,
            credential: RelayCredential::AccessKey(relay.access_key),
            device_id: identity.device_id,
            owner_key: identity.owner_key,
            local_port: identity.local_port,
            trust: relay.trust,
            peer_assist: relay.peer_assist,
            on_status: Some(Arc::new(move |status| {
                let (state, error) = match status {
                    RelayHostStatus::Connecting => ("connecting", None),
                    RelayHostStatus::Online => ("online", None),
                    RelayHostStatus::Failed(error) => ("failed", Some(error)),
                };
                if let Some(instance) = status_inst.upgrade() {
                    instance.emit(json!({"event": "relayStatus", "endpoint": status_ep,
                                        "state": state, "error": error}));
                }
            })),
            on_peer_path: Some(Arc::new(move |path| {
                let route = match path {
                    RelayPeerPathState::Relay => "relay",
                    RelayPeerPathState::Checking => "checking",
                    RelayPeerPathState::Direct(RelayCandidateKind::Host) => "directLan",
                    RelayPeerPathState::Direct(_) => "directP2p",
                    RelayPeerPathState::RelayFaster => "relayFaster",
                    RelayPeerPathState::Unreachable => "unreachable",
                };
                if let Some(instance) = path_inst.upgrade() {
                    instance.emit(
                        json!({"event": "relayPeerPath", "endpoint": path_ep, "path": route}),
                    );
                }
            })),
        });
        HostRelayBinding {
            spec: relay.spec,
            registration,
        }
    }

    // The platform ticket and the manual relay can identify different devices.
    // Bind the account route and Hello identity to the same live forward.
    fn session_route(&self, peer: SocketAddr) -> (Option<RouteKind>, Option<Uuid>) {
        if let Some(relay) = self
            .platform_relay
            .lock()
            .unwrap()
            .as_ref()
            .filter(|relay| relay.owns_local_endpoint(peer))
        {
            return (Some(RouteKind::Relay), Some(relay.device_id()));
        }
        if !peer.ip().is_loopback() {
            return (None, None);
        }
        match self.manual_relay_id(peer) {
            Some(id) => (None, Some(id)),
            None => (Some(RouteKind::Line), None),
        }
    }

    fn relay_assist_for(&self, peer: SocketAddr) -> Option<host::RelayAssistObserver> {
        if let Some(relay) = self
            .platform_relay
            .lock()
            .unwrap()
            .as_ref()
            .filter(|r| r.owns_local_endpoint(peer))
        {
            return relay.assist_observer();
        }
        self.relays
            .lock()
            .unwrap()
            .iter()
            .find(|r| r.registration.owns_local_endpoint(peer))?
            .registration
            .assist_observer()
    }

    fn manual_relay_id(&self, peer: SocketAddr) -> Option<Uuid> {
        self.relays
            .lock()
            .unwrap()
            .iter()
            .find(|relay| relay.registration.owns_local_endpoint(peer))
            .map(|relay| relay.registration.device_id())
    }

    fn account_route(&self, peer: SocketAddr) -> Option<RouteKind> {
        self.session_route(peer).0
    }

    fn emit(&self, event: Value) {
        self.shared.lock().unwrap().push_event(event);
    }

    fn approve_mapping(
        &self,
        target: quietdesk_core::port_mapping::PortMappingTarget,
    ) -> oneshot::Receiver<bool> {
        let id = Uuid::new_v4();
        let (reply, decision) = oneshot::channel();
        self.mapping_approvals.lock().unwrap().insert(id, reply);
        self.emit(json!({"event": "mappingApproval", "id": id, "host": target.host(), "port": target.port()}));
        decision
    }

    fn prune_mapping_approvals(&self) {
        self.mapping_approvals.lock().unwrap().retain(|id, reply| {
            if !reply.is_closed() {
                return true;
            }
            self.emit(json!({"event": "mappingApprovalDismissed", "id": id}));
            false
        });
    }

    fn update_udp(&self, available: bool) {
        let mut state = self.shared.lock().unwrap();
        if state.udp != available {
            state.udp = available;
            state.push_event(json!({ "event": "udpAvailability", "available": available }));
        }
    }
}

fn parse_peer_assist(raw: Option<&str>) -> RelayPeerAssistMode {
    match raw.unwrap_or("automatic") {
        "on" => RelayPeerAssistMode::On,
        "off" => RelayPeerAssistMode::Off,
        _ => RelayPeerAssistMode::Automatic,
    }
}

fn discover_lan_ipv4() -> Vec<String> {
    let mut out = Vec::new();
    for target in ["192.0.2.1:80", "198.51.100.1:80", "8.8.8.8:80"] {
        if let Ok(sock) = StdUdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0))
            && sock.connect(target).is_ok()
            && let Ok(local) = sock.local_addr()
            && let IpAddr::V4(v4) = local.ip()
            && !v4.is_loopback()
            && !v4.is_unspecified()
        {
            let txt = v4.to_string();
            if !out.contains(&txt) {
                out.push(txt);
            }
        }
    }
    out
}

pub fn start_host_json(runtime: &Runtime, req_json: &str) -> String {
    start_host(runtime, req_json, None)
}

/// `env` and `store` must be live references on the calling Java thread.
pub(super) unsafe fn start_host_with_trust(
    runtime: &Runtime,
    req_json: &str,
    env: *mut crate::jni_ffi::JNIEnv,
    store: crate::jni_ffi::jobject,
) -> String {
    start_host(runtime, req_json, unsafe {
        trust::jni::JavaStore::from_object(env, store)
    })
}

fn start_host(runtime: &Runtime, req_json: &str, store: Option<Box<dyn trust::Store>>) -> String {
    let req: HostStartRequest = match serde_json::from_str(req_json) {
        Ok(r) => r,
        Err(e) => {
            return json!({ "ok": false, "error": format!("被控端启动参数无效：{e}") }).to_string();
        }
    };

    let device_id = match req.device_id.as_deref().filter(|s| !s.trim().is_empty()) {
        Some(raw) => match Uuid::parse_str(raw.trim()) {
            Ok(id) => id,
            Err(_) => return json!({ "ok": false, "error": "设备 UUID 格式无效" }).to_string(),
        },
        None => Uuid::new_v4(),
    };

    let mut owner_key = [0u8; 32];
    if let Some(b64) = req
        .owner_key_base64
        .as_deref()
        .filter(|s| !s.trim().is_empty())
    {
        match relay::base64_decode(b64.trim()).filter(|v| v.len() == 32) {
            Some(decoded) => owner_key.copy_from_slice(&decoded),
            None => return json!({ "ok": false, "error": "中继归属密钥长度无效" }).to_string(),
        }
    } else if rand_bytes(&mut owner_key).is_err() {
        return json!({ "ok": false, "error": "无法生成中继归属密钥" }).to_string();
    }

    let code = req.pairing_code.as_deref().filter(|s| !s.trim().is_empty());
    let manual = match code {
        Some(code) => PairingKey::parse(code).map(Some),
        None if req.account_sharing => crate::account_bridge::active().and_then(|kernel| {
            kernel.refresh_state()?;
            if kernel.states().borrow().signed_in() {
                Ok(None)
            } else {
                Err(DeskError::invalid("请登录账号或设置配对码"))
            }
        }),
        None => PairingKey::generate().map(Some),
    };
    let (pairing_code, acceptor) = match manual.and_then(|key| {
        key.map(|key| tls::Acceptor::new(&key).map(|acceptor| (key.code(), Some(acceptor))))
            .unwrap_or_else(|| Ok((String::new(), None)))
    }) {
        Ok(manual) => manual,
        Err(e) => return json!({ "ok": false, "error": e.to_string() }).to_string(),
    };

    let requested_port = req.port.unwrap_or(5908);
    let listener_res = runtime.block_on(async {
        match TcpListener::bind(("0.0.0.0", requested_port)).await {
            Ok(l) => Ok(l),
            Err(_) if requested_port != 0 && req.allow_ephemeral_fallback => {
                TcpListener::bind(("0.0.0.0", 0)).await
            }
            Err(e) => Err(e),
        }
    });
    let listener = match listener_res {
        Ok(l) => l,
        Err(e) => {
            return json!({
                "ok": false,
                "error": format!("无法绑定被控端监听端口：{e}")
            })
            .to_string();
        }
    };
    let local_port = match listener.local_addr() {
        Ok(addr) => addr.port(),
        Err(e) => {
            return json!({ "ok": false, "error": format!("无法读取监听端口：{e}") }).to_string();
        }
    };
    let udp = StdUdpSocket::bind((Ipv4Addr::UNSPECIFIED, local_port)).is_ok();

    let parsed_relays = if acceptor.is_some() {
        match parse_relay_specs(req.relays, true) {
            Ok(relays) => relays,
            Err(err) => return json!({ "ok": false, "error": err.to_string() }).to_string(),
        }
    } else {
        Vec::new()
    };

    let screen_w = req.screen_width.clamp(240, 8192);
    let screen_h = req.screen_height.clamp(240, 8192);
    let storage_dir = req
        .storage_dir
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from);
    let device_name = device_display_name(if req.device_name.trim().is_empty() {
        "Android 设备"
    } else {
        &req.device_name
    });

    let (control_tx, control_rx) = mpsc::unbounded_channel();
    let (stop_tx, stop_rx) = watch::channel(false);

    let store = store.map(Arc::from);
    let instance = Arc::new(MobileHostInstance {
        mapping_approvals: Mutex::default(),
        shared: Mutex::new(HostSharedState {
            events: VecDeque::new(),
            screen_width: screen_w,
            screen_height: screen_h,
            allow_control: req.allow_control,
            lock_screen_available: req.lock_screen_available,
            android_version: req.android_version,
            power_action: None,
            viewer_active: false,
            policy: None,
            audio_enabled: req.audio_enabled,
            udp,
            clipboard_enabled: req.clipboard_enabled,
            pairing_code: pairing_code.clone(),
            frame_sink: None,
            assembler: FrameAssembler::default(),
            encoder_generation: 0,
            av1_probe: None,
            encoder_configure: None,
            encoder_reference: EncoderReferenceChain::idr_requested(Instant::now()),
            paused: false,
            audio: None,
            clipboard_text: None,
            staged_clipboard: None,
            clipboard_tx: None,
            local_clip_token: 0,
            remote_manifest: None,
            pending_file_offer_rev: None,
        }),
        control_tx,
        stop_tx,
        relays: Mutex::new(Vec::new()),
        relay_identity: acceptor.as_ref().map(|_| HostRelayIdentity {
            runtime: runtime.handle().clone(),
            device_id,
            owner_key,
            local_port,
        }),
        platform_relay: Mutex::new(None),
        accounts: account::Accounts::new(store.clone()),
        pairings: pairings::Pairings::new(store),
    });

    if let Err(err) = instance.replace_relays(parsed_relays) {
        return json!({ "ok": false, "error": err.to_string() }).to_string();
    }

    let handle = NEXT_HOST_HANDLE.fetch_add(1, Ordering::Relaxed);
    HOSTS.lock().unwrap().insert(handle, instance.clone());

    runtime.spawn(platform_relay::run(instance.clone(), local_port));
    runtime.spawn(serve_mobile_host(
        instance,
        listener,
        acceptor,
        device_name,
        device_id,
        storage_dir,
        control_rx,
        stop_rx,
    ));

    json!({
        "ok": true,
        "handle": handle,
        "localPort": local_port,
        "udp": udp,
        "deviceId": device_id.hyphenated().to_string(),
        "pairingCode": pairing_code,
        "ownerKeyBase64": relay::base64_encode(&owner_key),
        "lanIpv4": discover_lan_ipv4(),
    })
    .to_string()
}

#[derive(Clone)]
enum Authorization {
    Manual(u64),
    Pairing(Uuid, Arc<watch::Sender<bool>>),
    Account(Arc<account::Grant>),
}

impl Authorization {
    fn organization(
        &self,
    ) -> Option<&Arc<quietdesk_core::organization_session::OrganizationGrant>> {
        match self {
            Self::Account(grant) => grant.organization.as_ref(),
            _ => None,
        }
    }

    fn deny_control(&self) -> bool {
        self.organization()
            .is_some_and(|grant| grant.deny_control())
    }

    fn matches(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Manual(a), Self::Manual(b)) => a == b,
            (Self::Pairing(a, _), Self::Pairing(b, _)) => a == b,
            (Self::Account(a), Self::Account(b)) => a.id == b.id,
            _ => false,
        }
    }

    fn valid(&self) -> bool {
        match self {
            Self::Manual(_) => true,
            Self::Pairing(_, signal) => !*signal.borrow(),
            Self::Account(grant) => grant.valid(),
        }
    }

    async fn invalidated(&self) {
        match self {
            Self::Manual(_) => std::future::pending().await,
            Self::Pairing(_, signal) => {
                let _ = signal.subscribe().wait_for(|revoked| *revoked).await;
            }
            Self::Account(grant) => grant.invalidated().await,
        }
    }
}

enum Authentication {
    Ready(tls::Acceptor, Authorization),
    Stored(Uuid, bool, bool),
}

struct Ingress {
    manual: Option<tls::Acceptor>,
    manual_epoch: u64,
    device_name: String,
    pairing: JoinSet<()>,
    classified: JoinSet<Result<(Incoming, TcpStream, SocketAddr)>>,
    secured: JoinSet<Result<(tls::ChannelRole, tls::SecureStream, Authorization)>>,
    exchanges: JoinSet<()>,
    standalone: quietdesk_core::standalone_host::StandaloneHost,
    admission: account::Admission,
    poll: tokio::time::Interval,
}

impl Ingress {
    fn new(
        manual: Option<tls::Acceptor>,
        device_name: String,
        files: Option<quietdesk_core::file_transfer::FileTransferHost>,
    ) -> Self {
        Self {
            manual,
            manual_epoch: 0,
            device_name,
            pairing: JoinSet::new(),
            classified: JoinSet::new(),
            secured: JoinSet::new(),
            exchanges: JoinSet::new(),
            standalone: quietdesk_core::standalone_host::StandaloneHost::new(files),
            admission: account::Admission::default(),
            poll: tokio::time::interval(Duration::from_secs(1)),
        }
    }

    fn rotate(&mut self, acceptor: tls::Acceptor) {
        self.manual = Some(acceptor);
        self.manual_epoch = self.manual_epoch.wrapping_add(1);
    }

    fn classify(&mut self, mut stream: TcpStream, source: SocketAddr) {
        if self.classified.len() < 4 {
            let _ = stream.set_nodelay(true);
            self.classified.spawn(async move {
                let kind = classify(&mut stream).await?;
                Ok((kind, stream, source))
            });
        }
    }

    fn authenticate(
        &mut self,
        instance: &Arc<MobileHostInstance>,
        stream: TcpStream,
        kind: Incoming,
        source: SocketAddr,
        active: Option<&Authorization>,
    ) {
        let pending = match kind {
            Incoming::Exchange => {
                if self.exchanges.len() < 4
                    && self
                        .admission
                        .allow(source.ip(), tokio::time::Instant::now())
                {
                    let route = instance.account_route(source);
                    self.exchanges
                        .spawn(account::serve(instance.clone(), stream, route));
                }
                return;
            }
            Incoming::Trusted(id) => {
                if let Some(grant) = instance.accounts.lookup(id) {
                    Authentication::Ready(grant.acceptor.clone(), Authorization::Account(grant))
                } else {
                    let account_route = instance.account_route(source);
                    let allow_pairing = self.allows_pairing(instance, source, account_route);
                    match active {
                        Some(Authorization::Pairing(current, _))
                            if *current == id && allow_pairing =>
                        {
                            Authentication::Stored(id, true, false)
                        }
                        None if allow_pairing
                            || (account_route.is_some() && instance.accounts.has_store()) =>
                        {
                            Authentication::Stored(id, allow_pairing, account_route.is_some())
                        }
                        _ => return,
                    }
                }
            }
            Incoming::Legacy => {
                let Some(acceptor) = self.manual.clone() else {
                    return;
                };
                Authentication::Ready(acceptor, Authorization::Manual(self.manual_epoch))
            }
            Incoming::Approval => {
                if active.is_none()
                    && self.pairing.is_empty()
                    && self.allows_pairing(instance, source, instance.account_route(source))
                    && self
                        .admission
                        .allow(source.ip(), tokio::time::Instant::now())
                {
                    self.pairing.spawn(pairings::serve(
                        instance.clone(),
                        stream,
                        self.device_name.clone(),
                    ));
                }
                return;
            }
        };
        let standalone_only = match &pending {
            Authentication::Ready(_, authorization)
                if active.is_some_and(|current| !current.matches(authorization)) =>
            {
                if !matches!(authorization, Authorization::Account(grant) if grant.scope == tls::CredentialScope::Full)
                {
                    return;
                }
                true
            }
            _ => false,
        };
        if self.secured.len() < 4 {
            let instance = instance.clone();
            self.secured.spawn(async move {
                let (acceptor, authorization) = match pending {
                    Authentication::Ready(acceptor, authorization) => (acceptor, authorization),
                    Authentication::Stored(id, allow_pairing, account_route) => {
                        tokio::task::spawn_blocking(move || {
                            if allow_pairing
                                && let Some((acceptor, signal)) = instance.pairings.acceptor(id)
                            {
                                return Some((acceptor, Authorization::Pairing(id, signal)));
                            }
                            let grant = account_route
                                .then(|| instance.accounts.lookup_trusted(id))
                                .flatten()?;
                            Some((grant.acceptor.clone(), Authorization::Account(grant)))
                        })
                        .await
                        .ok()
                        .flatten()
                        .ok_or_else(|| DeskError::invalid("设备未获准连接"))?
                    }
                };
                let (role, stream) = acceptor.accept_channel(stream).await?;
                if standalone_only
                    && !matches!(role, tls::ChannelRole::Mapping | tls::ChannelRole::Files)
                {
                    return Err(DeskError::invalid("连接与当前桌面会话不匹配"));
                }
                Ok((role, stream, authorization))
            });
        }
    }

    fn allows_pairing(
        &self,
        instance: &MobileHostInstance,
        peer: SocketAddr,
        account_route: Option<RouteKind>,
    ) -> bool {
        // Both relay adapters enter through loopback. Only the embedded line is used for pairing.
        self.manual.is_some()
            && instance.pairings.available()
            && (!peer.ip().is_loopback() || account_route == Some(RouteKind::Line))
    }

    async fn next(
        &mut self,
        listener: &TcpListener,
        instance: &Arc<MobileHostInstance>,
        active: Option<&Authorization>,
    ) -> (Option<tls::AuxiliaryRole>, tls::SecureStream, Authorization) {
        loop {
            tokio::select! {
                accepted = listener.accept() => {
                    if let Ok((stream, source)) = accepted {
                        self.classify(stream, source);
                    }
                }
                classified = self.classified.join_next(), if !self.classified.is_empty() => {
                    if let Some(Ok(Ok((kind, stream, source)))) = classified {
                        self.authenticate(instance, stream, kind, source, active);
                    }
                }
                secured = self.secured.join_next(), if !self.secured.is_empty() => {
                    if let Some(Ok(Ok((role, stream, authorization)))) = secured {
                        let current = match &authorization {
                            Authorization::Manual(epoch) => *epoch == self.manual_epoch,
                            Authorization::Pairing(_, signal) => !*signal.borrow(),
                            Authorization::Account(grant) => grant.valid(),
                        };
                        if !current { continue; }
                        match role {
                            tls::ChannelRole::Control => return (None, stream, authorization),
                            tls::ChannelRole::Media(role) => return (Some(role), stream, authorization),
                            tls::ChannelRole::Mapping | tls::ChannelRole::Files => {
                                if let Authorization::Account(grant) = authorization
                                    && stream.get_ref().peer_addr().is_ok_and(|peer| instance.manual_relay_id(peer).is_none())
                                {
                                    let instance = instance.clone();
                                    self.standalone.accept(stream, role, grant.id, move || grant.valid(), move |target| instance.approve_mapping(target));
                                }
                            }
                        }
                    }
                }
                _ = self.exchanges.join_next(), if !self.exchanges.is_empty() => {}
                _ = self.pairing.join_next(), if !self.pairing.is_empty() => {}
                _ = self.poll.tick() => {
                    if let Ok(kernel) = crate::account_bridge::active() {
                        let _ = kernel.refresh_state();
                    }
                    instance.accounts.prune();
                    if active.is_none() && let Ok(address) = listener.local_addr() {
                        instance.update_udp(StdUdpSocket::bind(address).is_ok());
                    }
                }
            }
        }
    }

    fn reset_transports(&mut self) {
        self.classified = JoinSet::new();
        self.secured = JoinSet::new();
    }
}

#[allow(clippy::too_many_arguments)]
async fn serve_mobile_host(
    instance: Arc<MobileHostInstance>,
    listener: TcpListener,
    manual: Option<tls::Acceptor>,
    device_name: String,
    device_id: Uuid,
    storage_dir: Option<PathBuf>,
    mut control_rx: mpsc::UnboundedReceiver<ListenerControl>,
    mut stop_rx: watch::Receiver<bool>,
) {
    let files = storage_dir.as_ref().and_then(|directory| {
        quietdesk_core::file_transfer::FileTransferHost::local(
            &directory.join("standalone"),
            &device_name,
            "Android",
        )
        .ok()
    });
    let mut ingress = Ingress::new(manual, device_name.clone(), files);
    loop {
        if *stop_rx.borrow() {
            break;
        }
        let (stream, authorization) = loop {
            tokio::select! {
                _ = stop_rx.changed() => {
                    if *stop_rx.borrow() { return; }
                }
                ctrl = control_rx.recv() => {
                    match ctrl {
                        Some(ListenerControl::AllowControl(_)) => {}
                        Some(ListenerControl::DisconnectViewer | ListenerControl::PermissionsChanged | ListenerControl::Tool(..)) => {}
                        Some(ListenerControl::RotateKey(acceptor)) => ingress.rotate(acceptor),
                        Some(ListenerControl::Stop) | None => return,
                    }
                }
                (role, stream, authorization) = ingress.next(&listener, &instance, None) => {
                    if role.is_none() { break (stream, authorization); }
                }
            }
        };
        ingress.reset_transports();
        let (route, relay_device_id) = stream
            .get_ref()
            .peer_addr()
            .map(|peer| instance.session_route(peer))
            .unwrap_or_default();
        let entry = match &authorization {
            Authorization::Account(grant) if grant.is_id() => ReportEntry::Id,
            Authorization::Account(_) => ReportEntry::Account,
            _ => ReportEntry::Incoming,
        };
        let report = crate::account_bridge::begin_report(ReportRole::Host, entry);
        let control = match route {
            Some(RouteKind::Relay) => ReportControl::Relay,
            Some(RouteKind::Line) => ReportControl::Tailnet,
            None if relay_device_id.is_some() => ReportControl::Relay,
            None => ReportControl::Direct,
        };
        let mut id_session = match &authorization {
            Authorization::Account(grant) => match grant.begin_id(route).await {
                Ok(session) if grant.valid() && !*stop_rx.borrow() => session,
                _ => continue,
            },
            _ => None,
        };

        let organization_session = if let Some(organization) = authorization.organization() {
            let Some(session) = organization.begin() else {
                continue;
            };
            Some(session)
        } else {
            None
        };

        let (allow_control, clipboard_enabled) = {
            let guard = instance.shared.lock().unwrap();
            (guard.allow_control, guard.clipboard_enabled)
        };
        let options = HostOptions {
            name: device_name.clone(),
            device_id: Some(device_id),
            allow_control,
            clipboard: clipboard_enabled,
            preferred: StreamSettings::new(1920, 30, 8),
            limit: StreamSettings::new(2560, 60, 25),
            modifiers: MacModifierMapping::default(),
            preferred_display: None,
        };

        let (aux_tx, aux_rx) = mpsc::channel(4);
        let local_addr = stream.get_ref().local_addr().ok();
        let observed_udp = instance.clone();
        let connections = HostConnections {
            report: report.select(control),
            relay_assist: stream
                .get_ref()
                .peer_addr()
                .ok()
                .and_then(|peer| instance.relay_assist_for(peer)),
            auxiliary: Some(aux_rx),
            relay_device_id,
            deny_control: authorization.deny_control(),
            routed_auxiliary: None,
            datagram: local_addr,
            datagram_observer: Some(Arc::new(move |active, _| {
                if active {
                    observed_udp.update_udp(true);
                }
            })),
        };

        let account_viewer = match &authorization {
            Authorization::Account(grant) => {
                instance.emit(json!({
                    "event": "viewerIdentity",
                    "id": grant.peer(),
                    "name": grant.peer_name,
                    "scope": grant.scope,
                    "idMode": grant.is_id(),
                }));
                true
            }
            Authorization::Manual(_) | Authorization::Pairing(_, _) => {
                instance.emit(json!({ "event": "viewerConnected" }));
                false
            }
        };

        {
            let mut shared = instance.shared.lock().unwrap();
            shared.viewer_active = true;
            if shared.lock_screen_available.is_some() {
                shared.policy = Some(HostSessionPolicy::new(device_id, authorization.clone()));
                shared.refresh_permissions();
            }
        }
        let (peer, incoming) = peer::spawn(stream, PeerConfig::default());
        let (session_cmd_tx, session_cmd_rx) = mpsc::unbounded_channel();
        let mut platform =
            AndroidHostPlatform::new(instance.clone(), storage_dir.clone(), authorization.clone());
        let evt_inst = instance.clone();
        let session_note = if organization_session.is_none() {
            id_session.as_ref().and_then(|session| session.note_scope())
        } else {
            None
        };

        let session_fut = host::run_with_auxiliary(
            peer.clone(),
            incoming,
            &mut platform,
            options,
            session_cmd_rx,
            move |event| match event {
                HostEvent::ViewerIdentity(id) if !account_viewer => {
                    evt_inst.emit(json!({
                        "event": "viewerIdentity",
                        "id": id.id.hyphenated().to_string(),
                        "name": id.name,
                    }));
                }
                HostEvent::ViewerIdentity(_) => {}
                HostEvent::Streaming(state) => {
                    if let Some(scope) = &session_note {
                        evt_inst.emit(json!({ "event": "sessionNoteConsent", "scope": scope }));
                    }
                    evt_inst.emit(json!({
                        "event": "streaming",
                        "width": state.width,
                        "height": state.height,
                        "fps": state.settings.frames_per_second,
                        "megabits": state.settings.megabits,
                    }));
                }
                HostEvent::Paused(paused) => {
                    evt_inst.emit(json!({
                        "event": "paused",
                        "paused": paused,
                    }));
                }
                HostEvent::RoundTrip(ms) => {
                    evt_inst.emit(json!({
                        "event": "rtt",
                        "milliseconds": ms,
                    }));
                }
                HostEvent::ClipboardStatus(status) => {
                    evt_inst.emit(json!({
                        "event": "clipboardStatus",
                        "status": status,
                    }));
                }
                HostEvent::Displays { .. }
                | HostEvent::LocalDisplaySelected(_)
                | HostEvent::AssistanceControl(_)
                | HostEvent::ControlPermission(_)
                | HostEvent::Effects(_) => {}
                HostEvent::Tool(event) => evt_inst.shared.lock().unwrap().tool_event(event),
            },
            connections,
        );
        tokio::pin!(session_fut);
        let trusted_session = match &authorization {
            Authorization::Account(grant) if grant.is_trusted_reconnect() => id_session.as_ref(),
            _ => None,
        };

        let mut stopping = false;
        let mut ending = false;
        let reason = loop {
            tokio::select! {
                reason = &mut session_fut => break reason,
                _ = authorization.invalidated(), if !ending => {
                    ending = true;
                    instance.shared.lock().unwrap().end_viewer();
                    let _ = session_cmd_tx.send(HostCommand::End);
                }
                _ = async {
                    if let Some(session) = trusted_session { session.invalidated().await; }
                }, if !ending && trusted_session.is_some() => {
                    ending = true;
                    instance.shared.lock().unwrap().end_viewer();
                    let _ = session_cmd_tx.send(HostCommand::End);
                }
                _ = stop_rx.changed(), if !stopping => {
                    if *stop_rx.borrow() {
                        stopping = true;
                        ending = true;
                        instance.shared.lock().unwrap().end_viewer();
                        ingress.exchanges.abort_all();
                        let _ = session_cmd_tx.send(HostCommand::End);
                    }
                }
                (role, stream, _) = ingress.next(&listener, &instance, Some(&authorization)), if !stopping => {
                    if let Some(role) = role && !ending {
                        let _ = aux_tx.try_send((role, stream));
                    }
                }
                ctrl = control_rx.recv(), if !stopping => {
                    match ctrl {
                        Some(ListenerControl::AllowControl(allowed)) => {
                            let _ = session_cmd_tx.send(HostCommand::AllowControl(allowed));
                        }
                        Some(ListenerControl::PermissionsChanged) => {
                            let _ = session_cmd_tx.send(HostCommand::RefreshToolPolicy);
                        }
                        Some(ListenerControl::Tool(id, command)) => {
                            let _ = session_cmd_tx.send(HostCommand::Tool(id, command));
                        }
                        Some(ListenerControl::DisconnectViewer) => {
                            ending = true;
                            instance.shared.lock().unwrap().end_viewer();
                            let _ = session_cmd_tx.send(HostCommand::End);
                        }
                        Some(ListenerControl::RotateKey(acceptor)) => {
                            ingress.rotate(acceptor);
                            if matches!(authorization, Authorization::Manual(_)) {
                                ending = true;
                                instance.shared.lock().unwrap().end_viewer();
                                let _ = session_cmd_tx.send(HostCommand::End);
                            }
                        }
                        Some(ListenerControl::Stop) | None => {
                            stopping = true;
                            ending = true;
                            ingress.exchanges.abort_all();
                            let _ = session_cmd_tx.send(HostCommand::End);
                        }
                    }
                }
            }
        };
        ingress.reset_transports();
        peer.finished().await;
        drop(organization_session);
        report
            .finish(if ending {
                ReportReason::Local
            } else {
                ReportReason::error(&reason)
            })
            .await;
        if let Some(session) = &mut id_session {
            session.finish("ok");
        }
        instance.emit(json!({
            "event": "viewerDisconnected",
            "reason": reason.to_string(),
            "idMode": id_session.is_some(),
        }));
        if stopping {
            return;
        }
    }
}

struct AndroidHostPlatform {
    authorization: Authorization,
    instance: Arc<MobileHostInstance>,
    storage_dir: Option<PathBuf>,
    pointer_x: f64,
    pointer_y: f64,
    left_down: bool,
    shift_down: bool,
    last_tap_at: Option<Instant>,
    last_tap_pos: (f64, f64),
}

impl AndroidHostPlatform {
    fn new(
        instance: Arc<MobileHostInstance>,
        storage_dir: Option<PathBuf>,
        authorization: Authorization,
    ) -> Self {
        Self {
            authorization,
            instance,
            storage_dir,
            pointer_x: 0.5,
            pointer_y: 0.5,
            left_down: false,
            shift_down: false,
            last_tap_at: None,
            last_tap_pos: (0.5, 0.5),
        }
    }

    fn map_pc_key_char(key: PcKey, shift: bool) -> Option<char> {
        let PcKey::Scan {
            code,
            extended: false,
        } = key
        else {
            return None;
        };
        let ch = match code {
            0x02 => {
                if shift {
                    '!'
                } else {
                    '1'
                }
            }
            0x03 => {
                if shift {
                    '@'
                } else {
                    '2'
                }
            }
            0x04 => {
                if shift {
                    '#'
                } else {
                    '3'
                }
            }
            0x05 => {
                if shift {
                    '$'
                } else {
                    '4'
                }
            }
            0x06 => {
                if shift {
                    '%'
                } else {
                    '5'
                }
            }
            0x07 => {
                if shift {
                    '^'
                } else {
                    '6'
                }
            }
            0x08 => {
                if shift {
                    '&'
                } else {
                    '7'
                }
            }
            0x09 => {
                if shift {
                    '*'
                } else {
                    '8'
                }
            }
            0x0A => {
                if shift {
                    '('
                } else {
                    '9'
                }
            }
            0x0B => {
                if shift {
                    ')'
                } else {
                    '0'
                }
            }
            0x0C => {
                if shift {
                    '_'
                } else {
                    '-'
                }
            }
            0x0D => {
                if shift {
                    '+'
                } else {
                    '='
                }
            }
            0x10 => {
                if shift {
                    'Q'
                } else {
                    'q'
                }
            }
            0x11 => {
                if shift {
                    'W'
                } else {
                    'w'
                }
            }
            0x12 => {
                if shift {
                    'E'
                } else {
                    'e'
                }
            }
            0x13 => {
                if shift {
                    'R'
                } else {
                    'r'
                }
            }
            0x14 => {
                if shift {
                    'T'
                } else {
                    't'
                }
            }
            0x15 => {
                if shift {
                    'Y'
                } else {
                    'y'
                }
            }
            0x16 => {
                if shift {
                    'U'
                } else {
                    'u'
                }
            }
            0x17 => {
                if shift {
                    'I'
                } else {
                    'i'
                }
            }
            0x18 => {
                if shift {
                    'O'
                } else {
                    'o'
                }
            }
            0x19 => {
                if shift {
                    'P'
                } else {
                    'p'
                }
            }
            0x1A => {
                if shift {
                    '{'
                } else {
                    '['
                }
            }
            0x1B => {
                if shift {
                    '}'
                } else {
                    ']'
                }
            }
            0x1E => {
                if shift {
                    'A'
                } else {
                    'a'
                }
            }
            0x1F => {
                if shift {
                    'S'
                } else {
                    's'
                }
            }
            0x20 => {
                if shift {
                    'D'
                } else {
                    'd'
                }
            }
            0x21 => {
                if shift {
                    'F'
                } else {
                    'f'
                }
            }
            0x22 => {
                if shift {
                    'G'
                } else {
                    'g'
                }
            }
            0x23 => {
                if shift {
                    'H'
                } else {
                    'h'
                }
            }
            0x24 => {
                if shift {
                    'J'
                } else {
                    'j'
                }
            }
            0x25 => {
                if shift {
                    'K'
                } else {
                    'k'
                }
            }
            0x26 => {
                if shift {
                    'L'
                } else {
                    'l'
                }
            }
            0x27 => {
                if shift {
                    ':'
                } else {
                    ';'
                }
            }
            0x28 => {
                if shift {
                    '"'
                } else {
                    '\''
                }
            }
            0x29 => {
                if shift {
                    '~'
                } else {
                    '`'
                }
            }
            0x2B => {
                if shift {
                    '|'
                } else {
                    '\\'
                }
            }
            0x2C => {
                if shift {
                    'Z'
                } else {
                    'z'
                }
            }
            0x2D => {
                if shift {
                    'X'
                } else {
                    'x'
                }
            }
            0x2E => {
                if shift {
                    'C'
                } else {
                    'c'
                }
            }
            0x2F => {
                if shift {
                    'V'
                } else {
                    'v'
                }
            }
            0x30 => {
                if shift {
                    'B'
                } else {
                    'b'
                }
            }
            0x31 => {
                if shift {
                    'N'
                } else {
                    'n'
                }
            }
            0x32 => {
                if shift {
                    'M'
                } else {
                    'm'
                }
            }
            0x33 => {
                if shift {
                    '<'
                } else {
                    ','
                }
            }
            0x34 => {
                if shift {
                    '>'
                } else {
                    '.'
                }
            }
            0x35 => {
                if shift {
                    '?'
                } else {
                    '/'
                }
            }
            0x39 => ' ',
            _ => return None,
        };
        Some(ch)
    }
}

const ANDROID_HOST_CAPABILITIES: [SessionCapability; 6] = [
    SessionCapability::SessionPermissions,
    SessionCapability::TextChat,
    SessionCapability::SystemSummary,
    SessionCapability::QualityPreset,
    SessionCapability::RecordingConsent,
    SessionCapability::PowerActionOutcome,
];

impl HostPlatform for AndroidHostPlatform {
    fn shared_session_policy(
        &self,
    ) -> Option<(SessionPermissionBinding, Arc<SessionPermissionGate>)> {
        self.instance
            .shared
            .lock()
            .unwrap()
            .policy
            .as_ref()
            .map(|policy| (policy.binding.clone(), policy.gate.clone()))
    }

    fn session_authorized(&self) -> bool {
        self.authorization.valid()
    }

    fn session_capabilities(&self) -> &[SessionCapability] {
        if self.instance.shared.lock().unwrap().policy.is_some() {
            &ANDROID_HOST_CAPABILITIES
        } else {
            &[SessionCapability::QualityPreset]
        }
    }

    fn recording_accepts_remote_audio(&self) -> bool {
        false
    }

    fn system_summary(&mut self) -> SessionSummaryOutcome {
        Ok(SessionSystemSummary {
            os_version: self.instance.shared.lock().unwrap().android_version.clone(),
            architecture: Some(std::env::consts::ARCH.into()),
            ..SessionSystemSummary::default()
        })
    }

    fn display_size(&mut self) -> Result<(u32, u32)> {
        let guard = self.instance.shared.lock().unwrap();
        Ok((guard.screen_width, guard.screen_height))
    }

    async fn probe_av1(&mut self, settings: StreamSettings) -> bool {
        let id = Uuid::new_v4();
        let (send, receive) = oneshot::channel();
        {
            let mut guard = self.instance.shared.lock().unwrap();
            let (width, height) = settings.dimensions(guard.screen_width, guard.screen_height);
            guard.av1_probe = Some((id, send));
            guard.push_event(json!({
                "event": "encoderProbeAv1", "id": id, "width": width, "height": height,
                "fps": settings.frames_per_second, "megabits": settings.megabits,
            }));
        }
        tokio::time::timeout(Duration::from_secs(2), receive)
            .await
            .is_ok_and(|result| result.unwrap_or(false))
    }

    async fn configure(
        &mut self,
        settings: StreamSettings,
        frames: FrameSink,
    ) -> Result<VideoStreamState> {
        self.configure_codec(settings, VideoCodec::H264, frames)
            .await
            .map(|(state, _)| state)
    }

    async fn configure_codec(
        &mut self,
        settings: StreamSettings,
        codec: VideoCodec,
        frames: FrameSink,
    ) -> Result<(VideoStreamState, VideoCodec)> {
        let (width, height, configured) = {
            let mut guard = self.instance.shared.lock().unwrap();
            let (w, h) = settings.dimensions(guard.screen_width, guard.screen_height);
            guard.frame_sink = Some(frames);
            guard.encoder_generation += 1;
            let generation = guard.encoder_generation;
            let configured = if codec == VideoCodec::Av1 {
                let (send, receive) = oneshot::channel();
                guard.encoder_configure = Some((generation, send));
                Some(receive)
            } else {
                guard.encoder_configure = None;
                None
            };
            guard.assembler = FrameAssembler::new(codec);
            guard.encoder_reference = EncoderReferenceChain::idr_requested(Instant::now());
            guard.push_event(json!({
                "event": "encoderConfigure", "generation": generation, "av1": codec == VideoCodec::Av1,
                "width": w, "height": h, "fps": settings.frames_per_second, "megabits": settings.megabits,
            }));
            (w, h, configured)
        };
        let actual = match configured {
            Some(receive) => match tokio::time::timeout(Duration::from_secs(2), receive).await {
                Ok(Ok(true)) => VideoCodec::Av1,
                Ok(Ok(false)) => VideoCodec::H264,
                _ => return Err(DeskError::platform("Android AV1 编码器启动超时")),
            },
            None => VideoCodec::H264,
        };
        Ok((
            VideoStreamState {
                canvas_generation: None,
                canvas_binding: None,
                width: i64::from(width),
                height: i64::from(height),
                settings,
            },
            actual,
        ))
    }

    fn supports_adaptive_video(&self) -> bool {
        true
    }

    async fn set_bitrate(&mut self, megabits: i64) -> Result<()> {
        self.instance.emit(json!({
            "event": "encoderBitrate",
            "megabits": megabits,
        }));
        Ok(())
    }

    async fn request_key_frame(&mut self) -> Result<()> {
        let mut guard = self.instance.shared.lock().unwrap();
        guard.encoder_reference = EncoderReferenceChain::idr_requested(Instant::now());
        guard.push_event(json!({
            "event": "requestKeyFrame",
        }));
        Ok(())
    }

    async fn set_paused(&mut self, paused: bool) -> Result<()> {
        let mut guard = self.instance.shared.lock().unwrap();
        guard.paused = paused;
        if paused {
            guard.encoder_reference.waiting_for_idr = true;
        }
        guard.push_event(json!({
            "event": "paused",
            "paused": paused,
        }));
        Ok(())
    }

    fn inject(&mut self, operations: &[InjectOp]) -> bool {
        let mut guard = self.instance.shared.lock().unwrap();
        if !guard.viewer_active || !guard.allow_control || guard.paused {
            return false;
        }
        let sw = guard.screen_width.max(1) as f64;
        let sh = guard.screen_height.max(1) as f64;

        for op in operations {
            match *op {
                InjectOp::Move { x, y } => {
                    self.pointer_x = x.clamp(0.0, 1.0);
                    self.pointer_y = y.clamp(0.0, 1.0);
                    if self.left_down {
                        guard.push_control_event(json!({
                            "event": "injectGesture",
                            "kind": "dragMove",
                            "x": self.pointer_x,
                            "y": self.pointer_y,
                        }));
                    }
                }
                InjectOp::RelativeMove { dx, dy } => {
                    self.pointer_x = (self.pointer_x + (dx as f64) / sw).clamp(0.0, 1.0);
                    self.pointer_y = (self.pointer_y + (dy as f64) / sh).clamp(0.0, 1.0);
                    if self.left_down {
                        guard.push_control_event(json!({
                            "event": "injectGesture",
                            "kind": "dragMove",
                            "x": self.pointer_x,
                            "y": self.pointer_y,
                        }));
                    }
                }
                InjectOp::CurrentPointer => {}
                InjectOp::Button {
                    button: MouseButton::Left,
                    down: true,
                } => {
                    self.left_down = true;
                    guard.push_control_event(json!({
                        "event": "injectGesture",
                        "kind": "touchDown",
                        "x": self.pointer_x,
                        "y": self.pointer_y,
                    }));
                }
                InjectOp::Button {
                    button: MouseButton::Left,
                    down: false,
                } => {
                    if self.left_down {
                        self.left_down = false;
                        let now = Instant::now();
                        let is_double = self.last_tap_at.is_some_and(|prev| {
                            now.duration_since(prev) <= Duration::from_millis(280)
                                && (self.pointer_x - self.last_tap_pos.0).abs() < 0.04
                                && (self.pointer_y - self.last_tap_pos.1).abs() < 0.04
                        });
                        if is_double {
                            self.last_tap_at = None;
                        } else {
                            self.last_tap_at = Some(now);
                            self.last_tap_pos = (self.pointer_x, self.pointer_y);
                        }
                        guard.push_control_event(json!({
                            "event": "injectGesture",
                            "kind": "touchUp",
                            "x": self.pointer_x,
                            "y": self.pointer_y,
                            "doubleTap": is_double,
                        }));
                    }
                }
                InjectOp::Button {
                    button: MouseButton::Right,
                    down: true,
                } => {
                    guard.push_control_event(json!({
                        "event": "injectGesture",
                        "kind": "longPress",
                        "x": self.pointer_x,
                        "y": self.pointer_y,
                    }));
                }
                InjectOp::Button {
                    button: MouseButton::X1,
                    down: true,
                } => {
                    guard.push_control_event(json!({
                        "event": "globalAction",
                        "action": "back",
                    }));
                }
                InjectOp::Button {
                    button: MouseButton::X2,
                    down: true,
                } => {
                    guard.push_control_event(json!({
                        "event": "globalAction",
                        "action": "home",
                    }));
                }
                InjectOp::Button { .. } => {}
                InjectOp::Wheel {
                    vertical,
                    horizontal,
                } => {
                    guard.push_control_event(json!({
                        "event": "injectGesture",
                        "kind": "scroll",
                        "x": self.pointer_x,
                        "y": self.pointer_y,
                        "vertical": vertical,
                        "horizontal": horizontal,
                    }));
                }
                InjectOp::Key { key, down } => {
                    if key == pc::LEFT_SHIFT || key == pc::RIGHT_SHIFT {
                        self.shift_down = down;
                        continue;
                    }
                    if !down {
                        continue;
                    }
                    match key {
                        PcKey::Scan {
                            code: 0x01,
                            extended: false,
                        } => {
                            guard.push_control_event(
                                json!({ "event": "globalAction", "action": "back" }),
                            );
                        }
                        PcKey::Scan {
                            code: 0x47,
                            extended: true,
                        } => {
                            guard.push_control_event(
                                json!({ "event": "globalAction", "action": "home" }),
                            );
                        }
                        PcKey::Scan {
                            code: 0x3D,
                            extended: false,
                        } => {
                            guard.push_control_event(
                                json!({ "event": "globalAction", "action": "recents" }),
                            );
                        }
                        PcKey::Scan {
                            code: 0x3E,
                            extended: false,
                        } => {
                            guard.push_control_event(
                                json!({ "event": "globalAction", "action": "notifications" }),
                            );
                        }
                        PcKey::Scan {
                            code: 0x0E,
                            extended: false,
                        } => {
                            guard.push_control_event(
                                json!({ "event": "keyAction", "action": "backspace" }),
                            );
                        }
                        PcKey::Scan {
                            code: 0x53,
                            extended: true,
                        } => {
                            guard.push_control_event(
                                json!({ "event": "keyAction", "action": "forwardDelete" }),
                            );
                        }
                        PcKey::Scan {
                            code: 0x1C,
                            extended: _,
                        } => {
                            guard.push_control_event(
                                json!({ "event": "keyAction", "action": "enter" }),
                            );
                        }
                        PcKey::Scan {
                            code: 0x0F,
                            extended: false,
                        } => {
                            guard.push_control_event(
                                json!({ "event": "typeText", "text": "\t", "submitReturn": false }),
                            );
                        }
                        other if other == pc::LEFT_WINDOWS || other == pc::RIGHT_WINDOWS => {
                            guard.push_control_event(
                                json!({ "event": "globalAction", "action": "home" }),
                            );
                        }
                        other => {
                            if let Some(ch) = Self::map_pc_key_char(other, self.shift_down) {
                                guard.push_control_event(json!({
                                    "event": "typeText",
                                    "text": ch.to_string(),
                                    "submitReturn": false,
                                }));
                            }
                        }
                    }
                }
                InjectOp::CancelGestures => {
                    self.left_down = false;
                    guard.push_control_event(json!({
                        "event": "injectGesture",
                        "kind": "cancel",
                    }));
                }
                InjectOp::Gesture { .. } | InjectOp::CapsLock(_) => {}
            }
        }
        true
    }

    fn supports_relative_mouse(&self) -> bool {
        true
    }

    fn release_input(&mut self, _operations: &[InjectOp]) {
        self.shift_down = false;
        self.last_tap_at = None;
        if std::mem::take(&mut self.left_down) {
            self.instance.shared.lock().unwrap().push_event(json!({
                "event": "injectGesture",
                "kind": "cancel",
            }));
        }
    }

    fn supports_type_text(&self) -> bool {
        true
    }

    fn type_text(&mut self, text: &str, submit_return: bool) -> Result<usize> {
        let mut guard = self.instance.shared.lock().unwrap();
        if !guard.viewer_active || !guard.allow_control || guard.paused {
            return Err(DeskError::platform("当前未允许远端控制"));
        }
        let count = text.chars().count();
        guard.push_control_event(json!({
            "event": "typeText",
            "text": text,
            "submitReturn": submit_return,
        }));
        Ok(count)
    }

    fn supports_session_lock(&self) -> bool {
        true
    }

    fn lock_screen(&mut self) -> Result<()> {
        let mut guard = self.instance.shared.lock().unwrap();
        if !guard.allow_control {
            return Err(DeskError::platform("当前未允许远端控制"));
        }
        guard.push_control_event(json!({
            "event": "globalAction",
            "action": "lockScreen",
        }));
        Ok(())
    }

    fn supports_desktop_actions(&self) -> bool {
        true
    }

    fn supports_system_action(&self, action: RemoteDesktopAction) -> bool {
        action == RemoteDesktopAction::LockScreen
            && self
                .instance
                .shared
                .lock()
                .unwrap()
                .lock_screen_available
                .unwrap_or(true)
    }

    fn reports_async_power_outcomes(&self) -> bool {
        self.instance
            .shared
            .lock()
            .unwrap()
            .lock_screen_available
            .is_some()
    }

    async fn submit_power_action(
        &mut self,
        _: RemoteDesktopAction,
        ticket: Option<SessionPermissionTicket>,
    ) -> DesktopPowerOutcome {
        let Some(ticket) = ticket else {
            return DesktopPowerOutcome::Denied;
        };
        let id = Uuid::new_v4();
        let (reply, waiting) = oneshot::channel();
        {
            let mut shared = self.instance.shared.lock().unwrap();
            shared.power_action = Some(PendingPowerAction {
                id,
                authorization: self.authorization.clone(),
                reply,
                ticket: Some(ticket),
                claimed: false,
            });
            shared.push_event(json!({ "event": "powerAction", "id": id }));
        }
        tokio::time::timeout(Duration::from_secs(2), waiting)
            .await
            .ok()
            .and_then(|reply| reply.ok())
            .unwrap_or(DesktopPowerOutcome::Unconfirmed)
    }

    fn host_platform(&self) -> Option<&'static str> {
        Some("android")
    }

    fn desktop_action(&mut self, action: RemoteDesktopAction) -> Result<()> {
        let mut guard = self.instance.shared.lock().unwrap();
        if !guard.viewer_active || !guard.allow_control || guard.paused {
            return Err(DeskError::platform("当前未允许远端控制"));
        }
        let mapped = match action {
            RemoteDesktopAction::PreviousSpace => "back",
            RemoteDesktopAction::NextSpace => "home",
            RemoteDesktopAction::MissionControl => "recents",
            RemoteDesktopAction::LockScreen => "lockScreen",
            RemoteDesktopAction::RestartSystem | RemoteDesktopAction::ShutDownSystem => {
                return Err(DeskError::platform("当前系统不支持该远端操作"));
            }
            RemoteDesktopAction::ShowDesktop => {
                return Err(DeskError::platform("当前系统不支持显示远端桌面"));
            }
        };
        guard.push_control_event(json!({
            "event": "globalAction",
            "action": mapped,
        }));
        Ok(())
    }

    fn supports_audio_capture(&self) -> bool {
        self.instance.shared.lock().unwrap().audio_enabled
    }

    fn start_audio_capture(
        &mut self,
        epoch: NonZeroU32,
        redundant: bool,
        paused: bool,
    ) -> Result<AudioCapture> {
        let mut guard = self.instance.shared.lock().unwrap();
        if !guard.audio_enabled {
            return Err(DeskError::platform("被控端未开启系统声音共享"));
        }
        let encoder = AudioEncoder::new(epoch, redundant)?;
        let (capture, worker) = AudioCapture::channel(paused);
        let _ = worker.events.try_send(CaptureEvent::Ready);
        guard.audio = Some(ActiveAudioState {
            encoder,
            worker,
            pcm_buf: Vec::with_capacity(INTERLEAVED_SAMPLES * 2),
            was_paused: paused,
        });
        guard.push_event(json!({
            "event": "audioCapture",
            "enabled": true,
        }));
        Ok(capture)
    }

    fn open_clipboard(&mut self, enabled: bool) -> Option<SessionClipboard> {
        let base_dir = self
            .storage_dir
            .clone()
            .unwrap_or_else(|| std::env::temp_dir().join("quietdesk_android_host_clip"));
        let staging_dir = base_dir.join("staging");
        let received_dir = base_dir.join("received");
        let _ = std::fs::create_dir_all(&staging_dir);
        let _ = std::fs::create_dir_all(&received_dir);
        let exchange = ClipExchange::start(ClipRole::Host, staging_dir, enabled, true).ok()?;
        let input_tx = exchange.input.clone();
        {
            let mut guard = self.instance.shared.lock().unwrap();
            guard.clipboard_tx = Some(input_tx.clone());
            guard.remote_manifest = None;
            guard.pending_file_offer_rev = None;
        }
        let inst = self.instance.clone();
        Some(SessionClipboard::new(exchange, move |action| {
            handle_host_clipboard_action(action, &inst, &input_tx, &received_dir);
        }))
    }

    fn clipboard_text(&mut self) -> Option<String> {
        self.instance.shared.lock().unwrap().clipboard_text.clone()
    }

    fn set_clipboard_text(&mut self, text: &str) -> Result<()> {
        let mut guard = self.instance.shared.lock().unwrap();
        guard.clipboard_text = Some(text.to_owned());
        guard.push_event(json!({
            "event": "clipboardText",
            "text": text,
        }));
        Ok(())
    }

    fn stop(&mut self) {
        let mut guard = self.instance.shared.lock().unwrap();
        guard.end_viewer();
        guard.frame_sink = None;
        guard.audio = None;
        guard.clipboard_tx = None;
        guard.remote_manifest = None;
        guard.pending_file_offer_rev = None;
        if self.left_down {
            self.left_down = false;
            guard.push_event(json!({
                "event": "injectGesture",
                "kind": "cancel",
            }));
        }
        guard.push_event(json!({
            "event": "audioCapture",
            "enabled": false,
        }));
    }
}

fn copy_host_path_recursive(src: &Path, dst: &Path) -> std::io::Result<()> {
    if src.is_dir() {
        std::fs::create_dir_all(dst)?;
        for entry in std::fs::read_dir(src)? {
            let entry = entry?;
            copy_host_path_recursive(&entry.path(), &dst.join(entry.file_name()))?;
        }
        Ok(())
    } else {
        if let Some(parent) = dst.parent() {
            std::fs::create_dir_all(parent)?;
        }
        std::fs::copy(src, dst).map(|_| ())
    }
}

fn handle_host_clipboard_action(
    action: ClipAction,
    instance: &Arc<MobileHostInstance>,
    input_tx: &mpsc::Sender<ClipInput>,
    received_dir: &Path,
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
                let guard = instance.shared.lock().unwrap();
                match (&guard.staged_clipboard, kind) {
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
            let mut guard = instance.shared.lock().unwrap();
            guard.remote_manifest = Some((revision, kind));
            guard.push_event(json!({
                "event": "clipboardManifest",
                "kind": kind,
                "fileRootCount": file_root_count,
            }));
        }
        ClipAction::Clear | ClipAction::Status(_) => {
            let mut guard = instance.shared.lock().unwrap();
            if matches!(action, ClipAction::Clear) {
                guard.remote_manifest = None;
                guard.pending_file_offer_rev = None;
            }
        }
        ClipAction::FileOffer(offer) => {
            let mut guard = instance.shared.lock().unwrap();
            guard.pending_file_offer_rev = Some(offer.revision);
            guard.push_event(json!({
                "event": "fileOffer",
                "names": offer.names,
                "roots": offer.roots,
                "entries": offer.entries,
                "bytes": offer.bytes,
                "explicitDrop": offer.explicit_drop,
            }));
        }
        ClipAction::Apply {
            revision, payload, ..
        } => match payload {
            ClipPayload::Text(text) => {
                let _ = input_tx.try_send(ClipInput::Applied {
                    revision,
                    success: true,
                });
                let mut guard = instance.shared.lock().unwrap();
                guard.clipboard_text = Some(text.clone());
                guard.push_event(json!({
                    "event": "clipboardText",
                    "text": text,
                }));
            }
            ClipPayload::Png(png_bytes) => {
                let file_name = format!("QuietDesk-Clipboard-{}.png", revision.counter);
                let dst = received_dir.join(&file_name);
                let ok = std::fs::write(&dst, &png_bytes).is_ok();
                let _ = input_tx.try_send(ClipInput::Applied {
                    revision,
                    success: ok,
                });
                if ok {
                    instance.emit(json!({
                        "event": "clipboardImageSaved",
                        "path": dst.to_string_lossy(),
                        "bytes": png_bytes.len(),
                    }));
                }
            }
            ClipPayload::Files(paths) => {
                let mut saved_paths = Vec::new();
                let mut ok = true;
                for src in &paths {
                    if let Some(name) = src.file_name() {
                        let dst = received_dir.join(name);
                        if copy_host_path_recursive(src, &dst).is_ok() {
                            saved_paths.push(dst.to_string_lossy().into_owned());
                        } else {
                            ok = false;
                        }
                    }
                }
                let _ = input_tx.try_send(ClipInput::Applied {
                    revision,
                    success: ok && !saved_paths.is_empty(),
                });
                if !saved_paths.is_empty() {
                    instance.emit(json!({
                        "event": "filesReceived",
                        "paths": saved_paths,
                    }));
                }
            }
        },
    }
}

pub fn host_has_frame_credit(handle: u64) -> bool {
    let Some(inst) = HOSTS.lock().unwrap().get(&handle).cloned() else {
        return false;
    };
    let guard = inst.shared.lock().unwrap();
    !guard.paused && guard.frame_sink.as_ref().is_some_and(FrameSink::has_credit)
}

pub fn host_finish_encoder_configure(handle: u64, generation: u64, av1: bool) {
    let Some(host) = HOSTS.lock().unwrap().get(&handle).cloned() else {
        return;
    };
    let mut guard = host.shared.lock().unwrap();
    if let Some((_, result)) = guard
        .encoder_configure
        .take_if(|(pending, _)| *pending == generation)
    {
        let _ = result.send(av1);
    }
}

pub fn host_finish_av1_probe(handle: u64, id: Uuid, config: &[u8], picture: &[u8]) {
    let Some(host) = HOSTS.lock().unwrap().get(&handle).cloned() else {
        return;
    };
    let mut guard = host.shared.lock().unwrap();
    let Some((_, result)) = guard.av1_probe.take_if(|(pending, _)| *pending == id) else {
        return;
    };
    let mut assembler = FrameAssembler::new(VideoCodec::Av1);
    assembler.set_parameter_sets(config);
    let usable = matches!(assembler.assemble(picture), Ok(Some(frame)) if frame.is_key_frame());
    let _ = result.send(usable);
}

/// Submits an H.264 Annex-B buffer produced by `MediaCodec` (either `BUFFER_FLAG_CODEC_CONFIG`
/// parameter sets or an encoded access unit).
/// Returns: `0` = parameter sets cached, `1` = frame queued, `2` = dropped (backpressure / awaiting IDR),
/// `-1` = no active stream, `-2` = invalid Annex-B data.
pub fn host_submit_h264_annex_b(handle: u64, annex_b: &[u8]) -> i32 {
    host_submit_video(handle, None, VideoCodec::H264, false, annex_b)
}

pub fn host_submit_video(
    handle: u64,
    generation: Option<u64>,
    codec: VideoCodec,
    config: bool,
    bytes: &[u8],
) -> i32 {
    if bytes.is_empty() {
        return -2;
    }
    let Some(inst) = HOSTS.lock().unwrap().get(&handle).cloned() else {
        return -1;
    };
    let mut guard = inst.shared.lock().unwrap();
    if generation.is_some_and(|generation| generation != guard.encoder_generation) {
        return -1;
    }
    let Some(sink) = guard.frame_sink.clone() else {
        return -1;
    };
    if codec != guard.assembler.codec() {
        if guard.assembler.codec() != VideoCodec::Av1
            || codec != VideoCodec::H264
            || generation.is_none()
        {
            return -1;
        }
        guard.assembler = FrameAssembler::new(codec);
        guard.encoder_reference = EncoderReferenceChain::idr_requested(Instant::now());
    }
    if config && codec == VideoCodec::Av1 {
        guard.assembler.set_parameter_sets(bytes);
        return 0;
    }
    let frame = match guard.assembler.assemble(bytes) {
        Ok(Some(f)) => f,
        Ok(None) => return 0,
        Err(_) => {
            guard.encoder_reference.waiting_for_idr = true;
            return -2;
        }
    };
    if guard.paused {
        return 2;
    }
    match guard
        .encoder_reference
        .offer(frame.is_key_frame(), || sink.try_submit(frame))
    {
        FrameSubmission::Queued => 1,
        FrameSubmission::Dropped => 2,
        FrameSubmission::Closed => {
            guard.frame_sink = None;
            -1
        }
    }
}

/// Submits interleaved 48 kHz stereo signed 16-bit little-endian PCM bytes from Android
/// `AudioRecord` (`AudioPlaybackCapture`), encoding 20 ms Opus packets (`960` stereo frames).
pub fn host_submit_audio_pcm_i16_le(handle: u64, pcm_le_bytes: &[u8]) -> i32 {
    if pcm_le_bytes.len() < 4 {
        return 0;
    }
    let Some(inst) = HOSTS.lock().unwrap().get(&handle).cloned() else {
        return -1;
    };
    let mut guard = inst.shared.lock().unwrap();
    let Some(audio) = guard.audio.as_mut() else {
        return 0;
    };
    let run_state = *audio.worker.paused.borrow();
    if run_state.paused {
        audio.was_paused = true;
        audio.pcm_buf.clear();
        return 0;
    }
    if audio.was_paused {
        audio.was_paused = false;
        let _ = audio.encoder.reset_after_pause();
    }
    for &pair in pcm_le_bytes.as_chunks::<2>().0 {
        let sample = i16::from_le_bytes(pair);
        audio.pcm_buf.push((sample as f32) / 32768.0);
    }
    let mut sent = 0i32;
    while audio.pcm_buf.len() >= INTERLEAVED_SAMPLES {
        let mut block = [0.0f32; INTERLEAVED_SAMPLES];
        block.copy_from_slice(&audio.pcm_buf[..INTERLEAVED_SAMPLES]);
        audio.pcm_buf.drain(..INTERLEAVED_SAMPLES);
        match audio.encoder.encode(&block) {
            Ok(pkt) => {
                match audio
                    .worker
                    .events
                    .try_send(CaptureEvent::Packet(pkt, run_state.revision))
                {
                    Ok(()) => sent += 1,
                    Err(mpsc::error::TrySendError::Full(_)) => {}
                    Err(mpsc::error::TrySendError::Closed(_)) => {
                        guard.audio = None;
                        return -1;
                    }
                }
            }
            Err(_) => return -2,
        }
    }
    sent
}

pub fn host_poll_events_json(handle: u64) -> String {
    let Some(inst) = HOSTS.lock().unwrap().get(&handle).cloned() else {
        return "[]".to_string();
    };
    inst.prune_mapping_approvals();
    let mut guard = inst.shared.lock().unwrap();
    // An idle screen may produce no more pictures after the one that was dropped.
    // Retry from the event poll as soon as the transport can accept an IDR.
    let HostSharedState {
        encoder_reference,
        frame_sink,
        paused,
        ..
    } = &mut *guard;
    if !*paused
        && encoder_reference.request_due(Instant::now(), || {
            frame_sink.as_ref().is_some_and(FrameSink::has_credit)
        })
    {
        guard.push_event(json!({ "event": "requestKeyFrame" }));
    }
    if guard.events.is_empty() {
        return "[]".to_string();
    }
    let drained: Vec<Value> = guard.events.drain(..).collect();
    serde_json::to_string(&drained).unwrap_or_else(|_| "[]".to_string())
}

pub fn host_command_json(handle: u64, cmd_json: &str) -> String {
    let Some(inst) = HOSTS.lock().unwrap().get(&handle).cloned() else {
        return json!({ "ok": false, "error": "被控端实例不存在或已停止" }).to_string();
    };
    let parsed: HostBridgeCommand = match serde_json::from_str(cmd_json) {
        Ok(c) => c,
        Err(e) => return json!({ "ok": false, "error": format!("命令无效：{e}") }).to_string(),
    };
    match parsed {
        HostBridgeCommand::DecideMapping { id, allow } => {
            let reply = inst.mapping_approvals.lock().unwrap().remove(&id);
            json!({ "ok": reply.is_some_and(|reply| reply.send(allow).is_ok()) }).to_string()
        }
        HostBridgeCommand::ReplaceRelays { relays } => {
            match parse_relay_specs(relays, false).and_then(|configs| inst.replace_relays(configs))
            {
                Ok(()) => json!({ "ok": true }).to_string(),
                Err(err) => json!({ "ok": false, "error": err.to_string() }).to_string(),
            }
        }
        HostBridgeCommand::SetAllowControl { allowed, lock_screen_available } => {
            let mut shared = inst.shared.lock().unwrap();
            shared.allow_control = allowed;
            if lock_screen_available.is_some() {
                shared.lock_screen_available = lock_screen_available;
            }
            if !allowed && let Some(action) = shared.power_action.take_if(|action| !action.claimed) {
                let _ = action.reply.send(DesktopPowerOutcome::Denied);
            }
            shared.refresh_permissions();
            let _ = inst.control_tx.send(ListenerControl::AllowControl(allowed));
            json!({ "ok": true, "allowControl": allowed }).to_string()
        }
        HostBridgeCommand::DecideRecording { token, allowed } => {
            inst.recording_command(token, |ticket| HostToolCommand::DecideRecording(ticket, allowed))
        }
        HostBridgeCommand::StopRecording { token } => {
            inst.recording_command(token, HostToolCommand::StopRecordingTicket)
        }
        HostBridgeCommand::ChatConsent { id, allowed } => {
            let shared = inst.shared.lock().unwrap();
            let ok = shared.policy.as_ref().filter(|p| p.binding.session_id == id && p.chat_supported).is_some_and(|policy| {
                policy.gate.set_grant(SessionPermission::CHAT, allowed);
                inst.control_tx.send(ListenerControl::Tool(id, HostToolCommand::ChatConsent(allowed))).is_ok()
            });
            json!({ "ok": ok }).to_string()
        }
        HostBridgeCommand::SendChat { id, text } => {
            json!({ "ok": inst.control_tx.send(ListenerControl::Tool(id, HostToolCommand::ChatText(text))).is_ok() }).to_string()
        }
        HostBridgeCommand::SetSummaryPermission { id, allowed } => {
            let mut shared = inst.shared.lock().unwrap();
            let ok = if let Some(policy) = shared.policy.as_mut().filter(|p| p.binding.session_id == id && p.summary_supported) {
                policy.gate.set_grant(SessionPermission::SYSTEM_SUMMARY, allowed);
                let _ = inst.control_tx.send(ListenerControl::PermissionsChanged);
                true
            } else {
                false
            };
            json!({ "ok": ok }).to_string()
        }
        HostBridgeCommand::AuthorizeControlEvent { session_id, revision } => {
            let shared = inst.shared.lock().unwrap();
            let ok = !shared.paused && shared.policy.as_ref().is_some_and(|policy| {
                let snapshot = policy.gate.snapshot();
                snapshot.session_id == session_id && snapshot.revision == revision && policy.authorization.valid()
                    && snapshot.permissions().contains(SessionPermission::INPUT)
            });
            json!({ "ok": ok }).to_string()
        }
        HostBridgeCommand::ClaimPowerAction { id } => {
            let mut shared = inst.shared.lock().unwrap();
            let allowed = shared.viewer_active && shared.allow_control
                && shared.lock_screen_available == Some(true) && !shared.paused && !*inst.stop_tx.borrow();
            let HostSharedState { policy, power_action, .. } = &mut *shared;
            let ok = allowed && policy.as_ref().zip(power_action.as_mut()).is_some_and(|(policy, action)| {
                if action.id != id { return false; }
                let Some(ticket) = action.ticket.take() else { return false };
                policy.gate.perform(&ticket, SessionPermission::INPUT | SessionPermission::POWER, || action.claim()).unwrap_or(false)
            });
            json!({ "ok": ok }).to_string()
        }
        HostBridgeCommand::CompletePowerAction { id, outcome } => {
            let mut shared = inst.shared.lock().unwrap();
            let action = shared.power_action.take_if(|action| action.id == id);
            json!({ "ok": action.is_some_and(|action| {
                let outcome = if action.claimed { outcome } else { DesktopPowerOutcome::Denied };
                action.reply.send(outcome).is_ok()
            }) }).to_string()
        }
        HostBridgeCommand::DisconnectViewer => {
            inst.shared.lock().unwrap().end_viewer();
            let _ = inst.control_tx.send(ListenerControl::DisconnectViewer);
            json!({ "ok": true }).to_string()
        }
        HostBridgeCommand::DecideAccountViewer { id, allow, trust } => {
            let choice = match (allow, trust) {
                (true, true) => account::Choice::Trust,
                (true, false) => account::Choice::Allow,
                (false, _) => account::Choice::Deny,
            };
            if inst.accounts.decide(id, choice) {
                json!({ "ok": true }).to_string()
            } else {
                json!({ "ok": false, "error": "确认请求已结束" }).to_string()
            }
        }
        HostBridgeCommand::DecidePairing { id, allow } => {
            json!({ "ok": inst.pairings.decide(id, allow) }).to_string()
        }
        HostBridgeCommand::RevokePairing { id } => {
            json!({ "ok": inst.pairings.revoke(id) }).to_string()
        }
        HostBridgeCommand::RevokeAccountTrust { id } => {
            json!({ "ok": inst.accounts.revoke(id) }).to_string()
        }
        HostBridgeCommand::RotatePairingCode { pairing_code } => {
            let next_key = match pairing_code.as_deref().filter(|s| !s.trim().is_empty()) {
                Some(raw) => match PairingKey::parse(raw) {
                    Ok(k) => k,
                    Err(e) => return json!({ "ok": false, "error": e.to_string() }).to_string(),
                },
                None => match PairingKey::generate() {
                    Ok(k) => k,
                    Err(e) => return json!({ "ok": false, "error": e.to_string() }).to_string(),
                },
            };
            let acceptor = match tls::Acceptor::new(&next_key) {
                Ok(acceptor) => acceptor,
                Err(e) => return json!({ "ok": false, "error": e.to_string() }).to_string(),
            };
            let code = next_key.code();
            inst.shared.lock().unwrap().pairing_code = code.clone();
            let _ = inst.control_tx.send(ListenerControl::RotateKey(acceptor));
            json!({ "ok": true, "pairingCode": code }).to_string()
        }
        HostBridgeCommand::SetAudioEnabled { enabled } => {
            inst.shared.lock().unwrap().audio_enabled = enabled;
            json!({ "ok": true, "audioEnabled": enabled }).to_string()
        }
        HostBridgeCommand::UpdateScreenSize { width, height } => {
            let mut guard = inst.shared.lock().unwrap();
            guard.screen_width = width.clamp(240, 8192);
            guard.screen_height = height.clamp(240, 8192);
            json!({ "ok": true }).to_string()
        }
        HostBridgeCommand::SetClipboardText { text } => {
            let (tx_opt, token) = {
                let mut guard = inst.shared.lock().unwrap();
                guard.clipboard_text = Some(text.clone());
                guard.local_clip_token = guard.local_clip_token.wrapping_add(1);
                let tok = guard.local_clip_token;
                guard.staged_clipboard = Some(ClipPayload::Text(text));
                (guard.clipboard_tx.clone(), tok)
            };
            if let Some(tx) = tx_opt {
                let _ = tx.try_send(ClipInput::LocalChanged {
                    token,
                    kind: Some(ClipKind::Text),
                });
            }
            json!({ "ok": true }).to_string()
        }
        HostBridgeCommand::PullRemoteClipboard => {
            let (tx_opt, manifest_opt) = {
                let guard = inst.shared.lock().unwrap();
                (guard.clipboard_tx.clone(), guard.remote_manifest)
            };
            if let (Some(tx), Some((rev, _))) = (tx_opt, manifest_opt) {
                let _ = tx.try_send(ClipInput::Paste(rev));
            }
            json!({ "ok": true }).to_string()
        }
        HostBridgeCommand::RespondFileOffer { accept } => {
            let (tx_opt, rev_opt) = {
                let mut guard = inst.shared.lock().unwrap();
                (
                    guard.clipboard_tx.clone(),
                    guard.pending_file_offer_rev.take(),
                )
            };
            if let (Some(tx), Some(revision)) = (tx_opt, rev_opt) {
                let _ = tx.try_send(ClipInput::Decision { revision, accept });
            }
            json!({ "ok": true }).to_string()
        }
    }
}

pub fn stop_host(handle: u64) {
    let Some(inst) = HOSTS.lock().unwrap().remove(&handle) else {
        return;
    };
    let _ = inst.stop_tx.send(true);
    let _ = inst.control_tx.send(ListenerControl::Stop);
    if let Some(reg) = inst.platform_relay.lock().unwrap().as_ref() {
        reg.stop();
    }
    let mut regs = inst.relays.lock().unwrap();
    for bound in regs.drain(..) {
        bound.registration.stop();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use FrameSubmission::{Dropped, Queued};

    #[test]
    fn input_withdrawal_invalidates_queued_keys_and_releases_android_state() {
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let response: Value =
            serde_json::from_str(&start_host_json(&runtime, r#"{"port":0}"#)).unwrap();
        let handle = response["handle"].as_u64().unwrap();
        let instance = HOSTS.lock().unwrap().get(&handle).unwrap().clone();
        let authorization = Authorization::Manual(1);
        {
            let mut shared = instance.shared.lock().unwrap();
            shared.viewer_active = true;
            shared.policy = Some(HostSessionPolicy::new(
                Uuid::new_v4(),
                authorization.clone(),
            ));
        }
        let mut platform = AndroidHostPlatform::new(instance.clone(), None, authorization);
        let set_allowed = |allowed| {
            let command = json!({"cmd": "setAllowControl", "allowed": allowed});
            let reply = host_command_json(handle, &command.to_string());
            assert_eq!(serde_json::from_str::<Value>(&reply).unwrap()["ok"], true);
        };
        let key = |code| InjectOp::Key {
            key: PcKey::Scan {
                code,
                extended: false,
            },
            down: true,
        };
        set_allowed(false);
        assert!(!platform.inject(&[key(0x0e)]));
        set_allowed(true);
        assert!(platform.inject(&[key(0x2a), key(0x0e)]));
        assert!(platform.shift_down);
        platform.left_down = true;
        let queued = instance
            .shared
            .lock()
            .unwrap()
            .events
            .iter()
            .find(|event| event["action"] == "backspace")
            .unwrap()
            .clone();
        let authorize_queued = || {
            let command = json!({
                "cmd": "authorizeControlEvent",
                "sessionId": queued["sessionID"],
                "revision": queued["permissionRevision"]
            });
            serde_json::from_str::<Value>(&host_command_json(handle, &command.to_string())).unwrap()
        };
        assert_eq!(authorize_queued()["ok"], true);
        set_allowed(false);
        platform.release_input(&[]);
        assert!(!platform.shift_down && !platform.left_down);
        assert!(
            instance
                .shared
                .lock()
                .unwrap()
                .events
                .iter()
                .any(|event| event["kind"] == "cancel")
        );
        set_allowed(true);
        assert_eq!(authorize_queued()["ok"], false);
        stop_host(handle);
    }

    #[test]
    fn power_action_claim_observes_revocation_and_is_single_use() {
        let id = Uuid::new_v4();
        let (reply, _waiting) = oneshot::channel();
        let (revoked, _) = watch::channel(false);
        let revoked = Arc::new(revoked);
        let mut action = PendingPowerAction {
            id,
            authorization: Authorization::Pairing(Uuid::new_v4(), revoked.clone()),
            reply,
            ticket: None,
            claimed: false,
        };

        revoked.send_replace(true);
        assert!(!action.claim());

        let (reply, waiting) = oneshot::channel();
        action.reply = reply;
        action.authorization = Authorization::Manual(1);
        assert!(action.claim());
        assert!(!action.claim());
        assert!(action.reply.send(DesktopPowerOutcome::Failed).is_ok());
        assert_eq!(
            waiting.blocking_recv().unwrap(),
            DesktopPowerOutcome::Failed
        );
    }

    #[test]
    fn backpressure_resumes_with_an_accepted_idr() {
        let start = Instant::now();
        let mut chain = EncoderReferenceChain::idr_requested(start);
        let must_not_submit = || panic!("a dependent picture reached the sink");
        assert_eq!(chain.offer(true, || Queued), Queued);
        assert_eq!(chain.offer(false, || Queued), Queued);
        assert_eq!(chain.offer(false, || Dropped), Dropped);
        let later = start + Duration::from_secs(1);
        assert!(!chain.request_due(later, || false));
        // The screen is now idle. Credit returning alone must trigger recovery.
        assert!(chain.request_due(later, || true));
        for _ in 0..60 {
            assert_eq!(chain.offer(false, must_not_submit), Dropped);
            assert!(!chain.request_due(later, || true));
        }
        // The window filled between the credit probe and submission of the requested IDR.
        assert_eq!(chain.offer(true, || Dropped), Dropped);
        let retry = later + EncoderReferenceChain::REQUEST_INTERVAL;
        assert!(chain.request_due(retry, || true));
        assert_eq!(chain.offer(true, || Queued), Queued);
        assert_eq!(chain.offer(false, || Queued), Queued);
        assert!(!chain.request_due(retry + Duration::from_secs(3), || true));
    }

    #[test]
    fn sink_rejection_invalidates_an_active_chain_even_after_a_positive_credit_probe() {
        let start = Instant::now();
        let mut chain = EncoderReferenceChain::idr_requested(start);
        assert_eq!(chain.offer(true, || Queued), Queued);
        assert_eq!(chain.offer(false, || Dropped), Dropped);
        assert_eq!(chain.offer(false, || panic!("missing reference")), Dropped);
        assert_eq!(chain.offer(true, || Queued), Queued);
        assert_eq!(chain.offer(false, || Queued), Queued);
    }
}
