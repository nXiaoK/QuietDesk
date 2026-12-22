//! One identified diagnostic per opt-in desktop attempt. Only typed projections
//! cross the account bridge. No transport or UI callback waits on disk or HTTP.
use crate::account::AccountBridge;
use crate::error::{AccessProblem, DeskError};
use crate::media::MediaPathObservation;
use crate::messages::{StreamSettings, VideoCodec};
use crate::relay::{ProbeRound, RelayPeerObservation};
use crate::viewer::ViewerEnd;
use serde::Serialize;
use serde_json::json;
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::sync::oneshot;
use uuid::Uuid;

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Role {
    Viewer,
    Host,
}

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Entry {
    Manual,
    Account,
    Id,
    Relay,
    Assist,
    Incoming,
    Unattended,
    Invite,
    Lan,
}

#[derive(Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Control {
    Direct,
    Relay,
    Tailnet,
}

impl Control {
    fn shared_video(self) -> &'static str {
        match self {
            Self::Direct => "directCompatibleTCP",
            Self::Relay => "relayCompatibleTCP",
            Self::Tailnet => "tailnetCompatibleTCP",
        }
    }
}

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Reason {
    Local,
    Remote,
    Auth,
    Permission,
    Network,
    Busy,
    Unavailable,
    Unknown,
}

impl Reason {
    pub fn viewer(end: &ViewerEnd) -> Self {
        if end.local_stop {
            Self::Local
        } else if end.host_ended {
            Self::Remote
        } else if let Some(problem) = end.access_problem {
            Self::access(problem)
        } else if end.retryable {
            Self::Network
        } else {
            Self::Unknown
        }
    }

    pub fn error(error: &DeskError) -> Self {
        match error {
            DeskError::Network(_) => Self::Network,
            DeskError::RelayCapacity(_) => Self::Busy,
            DeskError::RelayOffline(_) => Self::Unavailable,
            DeskError::Pairing(_) => Self::Auth,
            DeskError::Access { problem, .. } => Self::access(*problem),
            _ => Self::Unknown,
        }
    }

    fn access(problem: AccessProblem) -> Self {
        match problem {
            AccessProblem::Denied => Self::Permission,
            AccessProblem::BadSecret => Self::Auth,
        }
    }
}

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "camelCase")]
struct MediaEvent {
    at_ms: u64,
    #[serde(rename = "relayedUDP")]
    relayed_udp: bool,
    direct_peer: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    picture: Option<Picture>,
    #[serde(flatten)]
    observation: MediaPathObservation,
}

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "camelCase")]
struct Probe {
    at_ms: u64,
    peer_trace: u32,
    reason: u8,
    status_only: bool,
    #[serde(flatten)]
    round: ProbeRound,
}

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "camelCase")]
struct Picture {
    codec: Option<VideoCodec>,
    width: Option<i64>,
    height: Option<i64>,
    fps: Option<i64>,
    video_kbps: Option<i64>,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct Report {
    #[serde(rename = "reportID")]
    id: String,
    started_at: u64,
    role: Role,
    entry: Entry,
    result: &'static str,
    reason: Option<Reason>,
    duration_ms: u64,
    connected_ms: Option<u64>,
    first_frame_ms: Option<u64>,
    round_trip_ms: Option<u32>,
    control_route: Option<Control>,
    media_route: Option<&'static str>,
    peer_platform: Option<&'static str>,
    #[serde(flatten)]
    picture: Option<Picture>,
    dropped_media: u32,
    dropped_peer: u32,
    media_transitions: VecDeque<MediaEvent>,
    peer_observations: VecDeque<Probe>,
}

impl Report {
    fn submit(&self, bridge: &dyn AccountBridge, revision: &str) {
        let params = json!({"revision":revision, "report":self});
        let _ = bridge.request("account.connectionReports.submit", params);
    }

    fn video(&mut self, settings: StreamSettings, width: i64, height: i64, codec: VideoCodec) {
        self.picture = Some(Picture {
            codec: (codec != VideoCodec::Unknown).then_some(codec),
            width: (1..=65_536).contains(&width).then_some(width),
            height: (1..=65_536).contains(&height).then_some(height),
            fps: (1..=1000).contains(&settings.frames_per_second).then_some(settings.frames_per_second),
            video_kbps: settings.megabits.checked_mul(1000).filter(|kbps| (1..=10_000_000).contains(kbps)),
        });
    }
}

struct State {
    report: Report,
    generation: u64,
    started: Instant,
    urgent: bool,
    direct: bool,
    last_committed: Option<MediaPathObservation>,
}

impl State {
    fn now(&self) -> u64 {
        self.started.elapsed().as_millis().min(31_622_400_000) as u64
    }

    fn media(&mut self, observation: MediaPathObservation) {
        let at_ms = self.now();
        let report = &mut self.report;
        let relay = report.control_route == Some(Control::Relay);
        let tailnet = report.control_route == Some(Control::Tailnet);
        let relayed_udp = observation.path == 1 && relay;
        let direct_peer = relayed_udp && self.direct;
        // Retiring a direct pipe can change the outer route during shutdown.
        // Only video commits should replace the last decoded transport.
        if observation.phase == 2 {
            report.media_route = match observation.path {
                1 if direct_peer => Some("punchedUDP"),
                1 if relay => Some("relayUDP"),
                1 if tailnet => Some("tailnetUDP"),
                1 => Some("directUDP"),
                2 if relay => Some("relayTCP"),
                2 if tailnet => Some("tailnetTCP"),
                2 => Some("directTCP"),
                _ => report.control_route.map(Control::shared_video),
            };
            self.last_committed = Some(observation);
        }
        if report.media_transitions.len() == 64 {
            report.media_transitions.pop_front();
            report.dropped_media = report.dropped_media.saturating_add(1);
        }
        let picture = if observation.is_disruption() { report.picture } else { None };
        report.media_transitions.push_back(MediaEvent { at_ms, relayed_udp, direct_peer, picture, observation });
    }
}

struct Stream {
    state: Arc<Mutex<State>>,
    wake: mpsc::SyncSender<()>,
    first_frame: AtomicBool,
}

/// Kept by the owner across route changes and automatic reconnects.
#[derive(Default)]
pub struct ConnectionAttempt {
    stream: Option<Arc<Stream>>,
    done: Option<oneshot::Receiver<()>>,
}

/// A lease for one selected transport. Late callbacks from a retired
/// transport cannot change a newer connection, even within the same attempt.
#[derive(Clone, Default)]
pub struct ConnectionReport {
    stream: Option<Arc<Stream>>,
    generation: u64,
}

pub fn valid_revision(revision: &str) -> bool {
    revision.len() == 32 && revision.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

impl ConnectionAttempt {
    /// The owner supplies the revision from its signed-in, feature-enabled
    /// snapshot. The kernel verifies it again on every submission and retry.
    pub fn start(bridge: Arc<dyn AccountBridge>, revision: &str, role: Role, entry: Entry) -> Self {
        if !valid_revision(revision) {
            return Self::default();
        }
        let started = Instant::now();
        let Ok(epoch) = SystemTime::now().duration_since(UNIX_EPOCH) else { return Self::default() };
        let initial = Report {
            id: Uuid::new_v4().simple().to_string(),
            started_at: epoch.as_secs(),
            role,
            entry,
            result: "connecting",
            reason: None,
            duration_ms: 0,
            connected_ms: None,
            first_frame_ms: None,
            round_trip_ms: None,
            control_route: None,
            media_route: None,
            peer_platform: None,
            picture: None,
            dropped_peer: 0,
            dropped_media: 0,
            media_transitions: VecDeque::new(),
            peer_observations: VecDeque::new(),
        };
        let state = Arc::new(Mutex::new(State { report: initial.clone(), started, generation: 0, urgent: false, direct: false, last_committed: None }));
        let (wake, rx) = mpsc::sync_channel(1);
        let (tx, done) = oneshot::channel();
        let stream = Arc::new(Stream { state: state.clone(), wake, first_frame: AtomicBool::new(false) });
        let revision = revision.to_owned();
        let worker = std::thread::Builder::new().name("quietdesk-report".into()).spawn(move || {
            initial.submit(bridge.as_ref(), &revision);
            while rx.recv().is_ok() {
                // Coalesce bursts in a single bounded snapshot. Connection
                // establishment and shutdown bypass the checkpoint interval.
                let deadline = Instant::now() + Duration::from_secs(15);
                let snapshot = loop {
                    let mut guard = state.lock().unwrap();
                    let now = Instant::now();
                    if guard.urgent || now >= deadline {
                        guard.urgent = false;
                        guard.report.duration_ms = guard.now();
                        break guard.report.clone();
                    }
                    drop(guard);
                    let _ = rx.recv_timeout(deadline - now);
                };
                snapshot.submit(bridge.as_ref(), &revision);
                if snapshot.reason.is_some() {
                    break;
                }
            }
            let _ = tx.send(());
        });
        if worker.is_err() {
            return Self::default();
        }
        Self { stream: Some(stream), done: Some(done) }
    }

    pub fn select(&self, control: Control) -> ConnectionReport {
        let Some(stream) = &self.stream else { return ConnectionReport::default() };
        let mut guard = stream.state.lock().unwrap();
        guard.generation += 1;
        guard.direct = false;
        guard.last_committed = None;
        guard.report.control_route = Some(control);
        guard.report.media_route = Some("negotiating");
        stream.first_frame.store(false, Ordering::Relaxed);
        ConnectionReport { stream: Some(stream.clone()), generation: guard.generation }
    }

    fn end(&mut self, reason: Reason) {
        let Some(stream) = self.stream.take() else { return };
        let mut guard = stream.state.lock().unwrap();
        guard.report.reason = Some(reason);
        guard.report.result = match (guard.report.connected_ms, reason) {
            (Some(_), Reason::Local | Reason::Remote) => "ended",
            (Some(_), _) => "interrupted",
            (None, Reason::Local) => "cancelled",
            (None, Reason::Auth | Reason::Permission | Reason::Busy) => "denied",
            _ => "failed",
        };
        guard.urgent = true;
        let _ = stream.wake.try_send(());
    }

    /// Only wait for the kernel's local enqueue, never the network upload.
    pub async fn finish(mut self, reason: Reason) {
        self.end(reason);
        if let Some(done) = self.done.take() {
            let _ = tokio::time::timeout(Duration::from_secs(1), done).await;
        }
    }
}

impl Drop for ConnectionAttempt {
    fn drop(&mut self) {
        self.end(Reason::Unknown);
    }
}

impl ConnectionReport {
    fn update(&self, urgent: bool, apply: impl FnOnce(&mut State)) {
        let Some(stream) = &self.stream else { return };
        let mut state = stream.state.lock().unwrap();
        if state.report.reason.is_some() || state.generation != self.generation {
            return;
        }
        apply(&mut state);
        state.urgent |= urgent;
        let _ = stream.wake.try_send(());
    }

    pub(crate) fn connected(&self, settings: StreamSettings, width: i64, height: i64, platform: Option<&str>) {
        self.admitted(Some((settings, width, height)), platform, false);
    }

    /// Temporary assistance uses the shared TCP transport and has no
    /// media negotiation. A camera does not advertise a desktop stream.
    pub fn assistance_connected(&self, hello: Option<&crate::messages::Hello>) {
        self.admitted(hello.map(|h| (h.settings, h.width, h.height)), hello.and_then(|h| h.host_platform.as_deref()), true);
    }

    fn admitted(&self, video: Option<(StreamSettings, i64, i64)>, platform: Option<&str>, shared: bool) {
        self.update(true, |state| {
            let now = state.now();
            let report = &mut state.report;
            report.connected_ms.get_or_insert(now);
            report.result = "connected";
            report.peer_platform = ["windows", "macos", "ios", "android", "linux", "browser"].into_iter().find(|p| Some(*p) == platform);
            if let Some((settings, width, height)) = video {
                report.video(settings, width, height, VideoCodec::H264);
            }
            if shared {
                report.media_route = report.control_route.map(Control::shared_video);
            }
        })
    }

    pub(crate) fn video(&self, state: crate::messages::VideoStreamState, codec: VideoCodec) {
        self.update(false, |s| s.report.video(state.settings, state.width, state.height, codec));
    }

    pub fn first_frame(&self) {
        self.video_frame(false);
    }

    pub(crate) fn video_frame(&self, legacy: bool) {
        if let Some(stream) = &self.stream
            && !stream.first_frame.load(Ordering::Relaxed)
        {
            self.update(false, |state| {
                let now = state.now();
                state.report.first_frame_ms.get_or_insert(now);
                // A legacy video message has no media-path commit. Only a
                // delivered frame can resolve it, including after reconnect.
                if legacy && state.last_committed.is_none() {
                    state.report.media_route = state.report.control_route.map(Control::shared_video);
                }
                stream.first_frame.store(true, Ordering::Relaxed);
            });
        }
    }

    pub(crate) fn round_trip(&self, ms: f64) {
        if (0.0..=86_400_000.0).contains(&ms) {
            self.update(false, |state| state.report.round_trip_ms = Some(ms.round() as u32));
        }
    }

    pub(crate) fn media(&self, event: MediaPathObservation) {
        self.update(false, |s| s.media(event))
    }

    pub(crate) fn probe(&self, event: RelayPeerObservation, direct: bool) {
        self.update(false, |state| {
            let probe = Probe { at_ms: state.now(), peer_trace: event.peer_trace, reason: event.reason, status_only: event.status_only, round: event.round };
            let report = &mut state.report;
            if report.peer_observations.len() == 32 {
                report.peer_observations.pop_front();
                report.dropped_peer = report.dropped_peer.saturating_add(1);
            }
            report.peer_observations.push_back(probe);
            if state.direct != direct {
                state.direct = direct;
                if let Some(previous) = state.last_committed.filter(|event| event.path == 1) {
                    // An outer P2P / relay handoff preserves the inner DTLS
                    // stream. Do not repeat old liveness measurements.
                    state.media(MediaPathObservation { connection_id: previous.connection_id, phase: 7, path: 1, epoch: previous.epoch, ..Default::default() });
                }
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::account::AccountBridgeError;
    use serde_json::Value;

    #[derive(Default)]
    struct Fixture(Mutex<Vec<Value>>);
    impl AccountBridge for Fixture {
        fn request(&self, operation: &str, params: Value) -> Result<Value, AccountBridgeError> {
            assert_eq!(operation, "account.connectionReports.submit");
            self.0.lock().unwrap().push(params);
            Ok(json!({"ok": true}))
        }
    }

    #[tokio::test]
    async fn isolated_consent_lifetime_and_bounded_projection() {
        let kernel = Arc::new(Fixture::default());
        for invalid in ["", "invalid", &"A".repeat(32), &"0".repeat(31)] {
            ConnectionAttempt::start(kernel.clone(), invalid, Role::Host, Entry::Incoming).finish(Reason::Local).await;
        }
        assert!(kernel.0.lock().unwrap().is_empty());
        let revision = "b".repeat(32);
        let attempt = ConnectionAttempt::start(kernel.clone(), &revision, Role::Viewer, Entry::Id);
        let old = attempt.select(Control::Direct);
        let active = attempt.select(Control::Relay);
        old.round_trip(965.0);
        old.first_frame();
        active.connected(StreamSettings { longest_edge: 1920, frames_per_second: 60, megabits: 10 }, 1920, 1080, Some("private.name"));
        active.round_trip(15.8);
        active.round_trip(f64::NAN);
        active.first_frame();
        for epoch in 1..=70 {
            active.media(MediaPathObservation { connection_id: 333, epoch, path: 1, phase: 2, ..Default::default() });
            active.probe(RelayPeerObservation { state: "private.state", peer_trace: 444, reason: 11, status_only: false, round: ProbeRound::default() }, true);
        }
        active.probe(RelayPeerObservation { state: "relay", peer_trace: 444, reason: 14, status_only: true, round: ProbeRound::default() }, false);
        attempt.finish(Reason::Local).await;
        active.round_trip(34.0);
        let entries = kernel.0.lock().unwrap();
        let start = &entries.first().unwrap()["report"];
        let last = entries.last().unwrap();
        let end = &last["report"];
        assert_eq!(last["revision"], revision);
        assert_eq!(start["reportID"], end["reportID"]);
        assert!(valid_revision(end["reportID"].as_str().unwrap()));
        assert_eq!(start["result"], "connecting");
        assert_eq!(end["result"], "ended");
        assert_eq!(end["mediaRoute"], "punchedUDP");
        assert_eq!(end["roundTripMs"], 16);
        assert_eq!(end["videoKbps"], 10_000);
        assert_eq!(end["mediaTransitions"].as_array().unwrap().len(), 64);
        assert_eq!(end["mediaTransitions"][63]["phase"], 7);
        assert_eq!(end["mediaTransitions"][63]["directPeer"], false);
        assert_eq!(end["mediaTransitions"][62]["directPeer"], true);
        assert_eq!(end["mediaTransitions"][62]["relayedUDP"], true);
        assert_eq!(end["mediaTransitions"][62]["connectionID"], 333);
        assert_eq!(end["droppedMedia"], 8);
        assert_eq!(end["peerObservations"].as_array().unwrap().len(), 32);
        assert_eq!(end["droppedPeer"], 39);
        assert!(!end.to_string().contains("private"));
        assert!(end.to_string().len() < 48 * 1024);
    }

    #[tokio::test]
    async fn disruptions_keep_the_picture_before_adaptation() {
        let kernel = Arc::new(Fixture::default());
        let attempt = ConnectionAttempt::start(kernel.clone(), &"a".repeat(32), Role::Viewer, Entry::Id);
        let active = attempt.select(Control::Relay);
        active.connected(StreamSettings { longest_edge: 1920, frames_per_second: 60, megabits: 10 }, 1920, 1080, None);
        let stall = MediaPathObservation { connection_id: 42, phase: 1, path: 1, cause: Some(crate::media::cause::MEDIA_TIMEOUT), ..Default::default() };
        active.media(stall);
        active.video(
            crate::messages::VideoStreamState {
                settings: StreamSettings { longest_edge: 1280, frames_per_second: 30, megabits: 3 },
                width: 1280,
                height: 720,
                canvas_generation: None,
                canvas_binding: None,
            },
            VideoCodec::Hevc,
        );
        active.media(MediaPathObservation { phase: 2, ..stall });
        active.media(MediaPathObservation { phase: 6, cause: Some(crate::media::cause::NO_PONG), ..stall });
        attempt.finish(Reason::Local).await;
        let records = kernel.0.lock().unwrap();
        let end = &records.last().unwrap()["report"];
        let events = end["mediaTransitions"].as_array().unwrap();
        assert_eq!(events[0]["picture"], json!({"width":1920,"height":1080,"fps":60,"videoKbps":10000,"codec":"h264"}));
        assert!(events[1].get("picture").is_none());
        assert_eq!(events[2]["picture"]["videoKbps"], 3000);
        assert_eq!(end["codec"], "hevc");
        assert_eq!(end["width"], 1280);
    }

    #[tokio::test]
    async fn legacy_frames_resolve_the_current_route_without_inventing_a_commit() {
        let kernel = Arc::new(Fixture::default());
        let attempt = ConnectionAttempt::start(kernel.clone(), &"a".repeat(32), Role::Host, Entry::Incoming);
        let first = attempt.select(Control::Direct);
        first.connected(StreamSettings::new(1280, 30, 6), 320, 200, None);
        first.video_frame(true);
        let stream = attempt.stream.as_ref().unwrap();
        let start = stream.state.lock().unwrap().report.clone();
        assert_eq!(start.media_route, Some("directCompatibleTCP"));
        assert!(start.first_frame_ms.is_some());
        let next = attempt.select(Control::Tailnet);
        first.video_frame(true);
        assert_eq!(stream.state.lock().unwrap().report.media_route, Some("negotiating"));
        next.video_frame(true);
        assert_eq!(stream.state.lock().unwrap().report.media_route, Some("tailnetCompatibleTCP"));
        let relay = attempt.select(Control::Relay);
        relay.video_frame(true);
        attempt.finish(Reason::Local).await;
        let entries = kernel.0.lock().unwrap();
        let end = &entries.last().unwrap()["report"];
        assert_eq!(end["firstFrameMs"], start.first_frame_ms.unwrap());
        assert_eq!(end["mediaRoute"], "relayCompatibleTCP");
        assert!(end["mediaTransitions"].as_array().unwrap().is_empty());
    }

    #[tokio::test]
    async fn camera_records_the_admission_without_a_fabricated_video_format() {
        let kernel = Arc::new(Fixture::default());
        let attempt = ConnectionAttempt::start(kernel.clone(), &"c".repeat(32), Role::Host, Entry::Assist);
        attempt.select(Control::Relay).assistance_connected(None);
        attempt.finish(Reason::Local).await;
        let list = kernel.0.lock().unwrap();
        let report = &list.last().unwrap()["report"];
        assert_eq!(report["mediaRoute"], "relayCompatibleTCP");
        assert_eq!(report["result"], "ended");
        assert!(report["codec"].is_null() && report["width"].is_null());
    }

    #[tokio::test]
    async fn preflight_denial_and_unknown_errors_never_send_remote_text() {
        let kernel = Arc::new(Fixture::default());
        for (error, expected) in [(DeskError::Pairing("sensitive".into()), "denied"), (DeskError::Platform("sensitive".into()), "failed")] {
            let attempt = ConnectionAttempt::start(kernel.clone(), &"e".repeat(32), Role::Host, Entry::Incoming);
            attempt.finish(Reason::error(&error)).await;
            let list = kernel.0.lock().unwrap();
            let report = &list.last().unwrap()["report"];
            assert_eq!(report["result"], expected);
            assert!(!report.to_string().contains("sensitive"));
        }
    }
}
