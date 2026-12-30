//! Per-lease peer observations. A relay-only policy or a missing credential
//! never counts as a failed direct round. No addresses or wire IDs are exported.
use super::{RelayPeerAssistMode, RelayPeerPathState};
use serde::Serialize;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::time::Instant;

#[derive(Default, Clone, Copy, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Round {
    pub targets: u32,
    #[serde(rename = "targetsIPv6")]
    pub targets_ipv6: u32,
    pub checks_issued: u32,
    pub checks_sent: u32,
    pub checks_received: u32,
    pub direct_replies: u32,
    pub relay_replies: u32,
    pub nomination: bool,
    // Sent as the reason code, not an additional reporting field.
    #[serde(skip)]
    pub video_probe_failed: bool,
}

// Keep aligned with Swift RelayPeerProbeReason.
#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Reason {
    NotStarted = 1,
    Disabled = 2,
    WaitingForAuthorization = 3,
    NotNegotiated = 4,
    NoCandidates = 5,
    SendFailed = 6,
    NoReply = 7,
    IncomingChecksOnly = 8,
    NoNomination = 9,
    NominationUnconfirmed = 10,
    Direct = 11,
    RelayFaster = 12,
    DirectLost = 14,
    VideoProbeFailed = 15,
    RelayReplyMissing = 16,
}

impl Round {
    fn reason(self, path: RelayPeerPathState) -> Reason {
        match path {
            RelayPeerPathState::Direct(_) => Reason::Direct,
            RelayPeerPathState::RelayFaster => Reason::RelayFaster,
            _ if self.video_probe_failed => Reason::VideoProbeFailed,
            _ if self.targets == 0 => Reason::NoCandidates,
            _ if self.checks_issued > 0 && self.checks_sent == 0 && self.direct_replies == 0 => Reason::SendFailed,
            _ if self.nomination => Reason::NominationUnconfirmed,
            _ if self.direct_replies > 0 => Reason::NoNomination,
            _ if self.checks_received > 0 => Reason::IncomingChecksOnly,
            _ if self.checks_issued == 0 => Reason::NotStarted,
            _ => Reason::NoReply,
        }
    }
}

#[derive(Clone, Copy, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RelayPeerObservation {
    pub state: &'static str,
    pub peer_trace: u32,
    pub status_only: bool,
    pub reason: u8,
    #[serde(flatten)]
    pub(crate) round: Round,
}

pub type PeerObserver = Arc<dyn Fn(RelayPeerObservation) + Send + Sync>;

#[derive(Clone, Default)]
pub(super) struct Monitor(Arc<Mutex<Option<PeerObserver>>>);

impl Monitor {
    pub fn observe(&self, handler: Option<PeerObserver>) {
        *self.0.lock().unwrap() = handler;
    }
}

pub(super) struct Reporter {
    pub report: crate::connection_report::ConnectionReport,
    trace: u32,
    side: u8,
    monitor: Monitor,
    state: RelayPeerPathState,
    waiting_since: Option<Instant>,
    sent: u32,
}

impl Reporter {
    pub fn new(id: [u8; 16], side: u8) -> Self {
        let mut hash = openssl::sha::Sha256::new();
        hash.update(b"QuietDesk peer trace v1/");
        hash.update(&id);
        let trace = (u32::from_be_bytes(hash.finish()[..4].try_into().unwrap()) & i32::MAX as u32).max(1);
        Self { report: Default::default(), trace, side, monitor: Monitor::default(), state: RelayPeerPathState::Relay, waiting_since: None, sent: 0 }
    }

    fn emit(&self, reason: Reason, round: Option<Round>) {
        let entry = RelayPeerObservation {
            state: self.state.label(),
            peer_trace: self.trace,
            status_only: round.is_none(),
            reason: reason as u8,
            round: round.unwrap_or_default(),
        };
        self.report.probe(entry, matches!(self.state, RelayPeerPathState::Direct(_)));
        log::info!("peer side={} {entry:?}", self.side);
        let handler = self.monitor.0.lock().unwrap().clone();
        if let Some(handler) = handler {
            handler(entry)
        }
    }

    pub fn begin(&mut self, monitor: Monitor, mode: RelayPeerAssistMode) {
        self.monitor = monitor;
        self.emit(if mode == RelayPeerAssistMode::Off { Reason::Disabled } else { Reason::WaitingForAuthorization }, None);
    }

    pub fn authorized(&mut self, supported: bool, now: Instant) {
        self.waiting_since = supported.then_some(now);
        self.emit(if supported { Reason::NotStarted } else { Reason::NotNegotiated }, None);
    }

    pub fn waiting(&mut self, now: Instant, no_candidates: bool) {
        if self.waiting_since.is_some_and(|start| now.saturating_duration_since(start) >= Duration::from_secs(5)) {
            self.waiting_since = None;
            if no_candidates {
                self.emit(Reason::NoCandidates, None);
            }
        }
    }

    pub fn sent_check(&mut self) {
        if self.state == RelayPeerPathState::Checking {
            self.sent = self.sent.saturating_add(1);
        }
    }

    pub fn missing_relay_reply(&self) {
        if self.side == 0 && matches!(self.state, RelayPeerPathState::Direct(_)) {
            self.emit(Reason::RelayReplyMissing, None);
        }
    }

    pub fn transition(&mut self, next: RelayPeerPathState, mut round: Round) {
        let previous = std::mem::replace(&mut self.state, next);
        self.waiting_since = None;
        if next == RelayPeerPathState::Checking {
            self.sent = 0;
            self.emit(Reason::NotStarted, None);
        } else if previous == RelayPeerPathState::Checking {
            round.checks_sent = self.sent;
            self.emit(round.reason(next), Some(round));
        } else {
            let reason = match next {
                RelayPeerPathState::Direct(_) => Reason::Direct,
                RelayPeerPathState::RelayFaster => Reason::RelayFaster,
                _ => Reason::DirectLost,
            };
            self.emit(reason, None);
        }
    }
}

impl Drop for Reporter {
    fn drop(&mut self) {
        let was_direct = matches!(self.state, RelayPeerPathState::Direct(_));
        if was_direct || self.state == RelayPeerPathState::Checking {
            self.state = RelayPeerPathState::Relay;
            self.emit(if was_direct { Reason::DirectLost } else { Reason::NotStarted }, None);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::relay::RelayCandidateKind;

    #[test]
    fn gates_and_confirmed_paths_are_scoped_and_previous_observers_can_detach() {
        let monitor = Monitor::default();
        let events = Arc::new(Mutex::new(Vec::new()));
        let saved = events.clone();
        monitor.observe(Some(Arc::new(move |entry| saved.lock().unwrap().push(entry))));
        let now = Instant::now();
        let mut trace = Reporter::new([3; 16], 0);
        trace.begin(monitor.clone(), RelayPeerAssistMode::On);
        trace.missing_relay_reply();
        trace.authorized(true, now);
        trace.waiting(now + Duration::from_secs(5), true);
        trace.waiting(now + Duration::from_secs(10), true);
        trace.transition(RelayPeerPathState::Checking, Round::default());
        trace.sent_check();
        trace.transition(RelayPeerPathState::Direct(RelayCandidateKind::Srflx), Round { targets: 1, nomination: true, ..Round::default() });
        trace.missing_relay_reply();
        drop(trace);
        monitor.observe(None);
        let mut next = Reporter::new([5; 16], 0);
        next.begin(monitor, RelayPeerAssistMode::Off);
        let events = events.lock().unwrap();
        assert_eq!(events.iter().map(|entry| entry.reason).collect::<Vec<_>>(), [3, 1, 5, 1, 11, 16, 14]);
        assert!(events.iter().all(|entry| entry.peer_trace == 1326419176));
        assert_eq!(events[4].round.checks_sent, 1);
        assert!(!events[4].status_only);
        assert!(events[5].status_only);
        assert_eq!(events[5].state, events[4].state);
        assert_eq!(events[6].state, "relay");
        let json = serde_json::to_value(events[4]).unwrap();
        assert_eq!(json["checksSent"], 1);
        assert_eq!(json["targetsIPv6"], 0);
        assert!(json.get("address").is_none() && json.get("leaseID").is_none());
    }

    #[test]
    fn round_reasons_agree_with_apple_for_send_loss_one_way_and_failed_nomination() {
        let failed = RelayPeerPathState::Unreachable;
        let mut round = Round { targets: 2, checks_issued: 1, ..Round::default() };
        assert_eq!(round.reason(failed), Reason::SendFailed);
        round.checks_sent = 1;
        assert_eq!(round.reason(failed), Reason::NoReply);
        round.checks_received = 1;
        assert_eq!(round.reason(failed), Reason::IncomingChecksOnly);
        round.direct_replies = 1;
        assert_eq!(round.reason(failed), Reason::NoNomination);
        round.nomination = true;
        assert_eq!(round.reason(failed), Reason::NominationUnconfirmed);
        assert_eq!(round.reason(RelayPeerPathState::RelayFaster), Reason::RelayFaster);
        round.nomination = false;
        round.video_probe_failed = true;
        assert_eq!(round.reason(RelayPeerPathState::Relay), Reason::VideoProbeFailed);
        assert!(serde_json::to_value(round).unwrap().get("videoProbeFailed").is_none());
    }
}
