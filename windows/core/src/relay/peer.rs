//! Authenticated QDP1 state machine. All I/O and timers are driven by the lease.
use super::{
    DATAGRAM_OVERHEAD, MAX_DATAGRAM_PAYLOAD, MAX_PEER_CANDIDATES, RelayCandidate, RelayCandidateKind, RelayPeerAssistMode, RelayPeerPathState,
    RelayReplayWindow, diagnostics, hkdf_sha256_32, hmac_sha256,
};
use crate::error::{DeskError, Result};
use openssl::{memcmp, rand::rand_bytes};
use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};

mod candidates;
mod path_quality;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
enum QdpKind {
    Data = 0,
    Check = 1,
    CheckAck = 2,
    Nominate = 3,
    NominateAck = 4,
    Release = 5,
    Attempt = 6,
    VideoProbe = 7,
}

impl QdpKind {
    fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::Data),
            1 => Some(Self::Check),
            2 => Some(Self::CheckAck),
            3 => Some(Self::Nominate),
            4 => Some(Self::NominateAck),
            5 => Some(Self::Release),
            6 => Some(Self::Attempt),
            7 => Some(Self::VideoProbe),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PeerAction {
    SendDirect(Vec<u8>, SocketAddr),
    SendViaRelay(Vec<u8>),
    StateChanged(RelayPeerPathState),
}

#[derive(Clone, Debug)]
struct RemoteEntry {
    addr: SocketAddr,
    kind: RelayCandidateKind,
    due_s: f64,
    sent: u32,
    rtt_s: Option<f64>,
    last_reply_s: f64,
}

#[derive(Clone, Copy, Debug)]
struct PendingProbe {
    target: Option<SocketAddr>,
    sent_s: f64,
    keepalive: bool,
}

#[derive(Clone, Copy, Debug)]
enum PeerPhase {
    Idle { next_s: Option<f64> },
    ExpiredHostPath { addr: SocketAddr, notify_after_s: f64 },
    Checking { started_s: f64, first_ok_s: Option<f64> },
    VerifyingVideo { target: SocketAddr, kind: RelayCandidateKind, tx_id: u64, started_s: f64, next_send_s: f64 },
    Nominating { target: SocketAddr, kind: RelayCandidateKind, tx_id: u64, started_s: f64, next_send_s: f64, can_retry: bool },
    Direct { since_s: f64 },
}

pub struct RelayPeerAgent {
    round: diagnostics::Round,
    side: u8,
    mode: RelayPeerAssistMode,
    state: RelayPeerPathState,
    selected: Option<SocketAddr>,
    lease_id: [u8; 16],
    send_key: [u8; 32],
    recv_key: [u8; 32],
    allow_loopback: bool,
    phase: PeerPhase,
    remotes: Vec<RemoteEntry>,
    cursor: usize,
    pending: HashMap<u64, PendingProbe>,
    quality: path_quality::PathQuality,
    failures: usize,
    video_failures: u8,
    video_probe_offer: Option<u64>,
    video_probe_supported: bool,
    host_checks_until_s: f64,
    last_direct_recv_s: f64,
    last_direct_check_recv_s: f64,
    last_attempt_sent_s: f64,
    last_keepalive_s: f64,
    last_renominate_s: f64,
    candidates_changed_s: Option<f64>,
    direct_seq: u64,
    relay_seq: u64,
    direct_replay: RelayReplayWindow,
    relay_replay: RelayReplayWindow,
}

impl RelayPeerAgent {
    const RENOMINATE_S: f64 = 1.0;

    pub(super) fn has_candidates(&self) -> bool {
        !self.remotes.is_empty()
    }

    pub(super) fn round(&self) -> diagnostics::Round {
        self.round
    }

    pub(super) fn is_direct_check(packet: &[u8]) -> bool {
        packet.get(5) == Some(&(QdpKind::Check as u8))
    }

    pub fn is_peer_packet(data: &[u8]) -> bool {
        data.starts_with(b"QDP1")
    }

    pub fn new(side: u8, lease_id: [u8; 16], secret: [u8; 32], mode: RelayPeerAssistMode, allow_loopback: bool) -> Result<Self> {
        if side > 1 {
            return Err(DeskError::invalid("QDP1 side 无效"));
        }
        let viewer_key = hkdf_sha256_32(&secret, &lease_id, b"QuietDesk peer path v1 viewer");
        let host_key = hkdf_sha256_32(&secret, &lease_id, b"QuietDesk peer path v1 host");
        let (send_key, recv_key) = if side == 0 { (viewer_key, host_key) } else { (host_key, viewer_key) };
        Ok(Self {
            side,
            mode,
            state: RelayPeerPathState::Relay,
            round: Default::default(),
            selected: None,
            lease_id,
            send_key,
            recv_key,
            allow_loopback,
            phase: PeerPhase::Idle { next_s: None },
            remotes: Vec::new(),
            cursor: 0,
            pending: HashMap::new(),
            quality: Default::default(),
            failures: 0,
            video_failures: 0,
            video_probe_offer: None,
            video_probe_supported: false,
            host_checks_until_s: 0.0,
            last_direct_recv_s: 0.0,
            last_direct_check_recv_s: -1e9,
            last_attempt_sent_s: -1e9,
            last_keepalive_s: 0.0,
            last_renominate_s: 0.0,
            candidates_changed_s: None,
            direct_seq: 0,
            relay_seq: 0,
            direct_replay: RelayReplayWindow::default(),
            relay_replay: RelayReplayWindow::default(),
        })
    }

    pub fn state(&self) -> RelayPeerPathState {
        self.state
    }

    pub fn selected(&self) -> Option<SocketAddr> {
        self.selected
    }

    pub fn update_candidates(&mut self, candidates: &[RelayCandidate], now_s: f64) -> Vec<PeerAction> {
        let mut merged = candidates::signalled(candidates, now_s, self.allow_loopback);
        let signalled = !merged.is_empty();
        for learned in &self.remotes {
            if learned.kind == RelayCandidateKind::Prflx && !merged.iter().any(|r| r.addr == learned.addr) && merged.len() < candidates::MAX_REMOTES {
                merged.push(learned.clone());
            }
        }
        let mut same_set = merged.len() == self.remotes.len();
        for remote in &mut merged {
            if let Some(known) = self.remotes.iter().find(|old| old.addr == remote.addr) {
                *remote = RemoteEntry { kind: remote.kind, ..known.clone() };
            } else {
                same_set = false;
            }
        }
        if same_set {
            for remote in &mut self.remotes {
                if let Some(updated) = merged.iter().find(|r| r.addr == remote.addr) {
                    remote.kind = updated.kind;
                }
            }
            // A validated host challenge can arrive before the first signalling message.
            if signalled && self.side == 0 && self.mode != RelayPeerAssistMode::Off && matches!(self.phase, PeerPhase::Idle { next_s: None }) {
                return self.start_attempt(now_s);
            }
            return Vec::new();
        }
        if !self.remotes.is_empty() {
            self.candidates_changed_s = Some(now_s);
        }
        self.remotes = merged;
        self.cursor = 0;
        if self.mode == RelayPeerAssistMode::Off {
            return Vec::new();
        }
        if self.side == 1 {
            return self.begin_host_checks(now_s);
        }
        match self.phase {
            PeerPhase::Direct { .. } => return Vec::new(),
            PeerPhase::Idle { next_s: Some(until) } if self.state == RelayPeerPathState::Relay && now_s < until => return Vec::new(),
            PeerPhase::Checking { started_s, first_ok_s } if !self.remotes.is_empty() => {
                let retained = self.remotes.iter().any(|r| r.rtt_s.is_some());
                self.phase = PeerPhase::Checking { started_s, first_ok_s: first_ok_s.filter(|_| retained) };
                return Vec::new();
            }
            PeerPhase::Nominating { target, .. } | PeerPhase::VerifyingVideo { target, .. } if self.remotes.iter().any(|r| r.addr == target) => {
                return Vec::new();
            }
            _ => {}
        }
        self.failures = 0;
        self.start_attempt(now_s)
    }

    pub fn network_changed(&mut self, now_s: f64) -> Vec<PeerAction> {
        self.failures = 0;
        self.video_failures = 0;
        if self.side == 0 && self.mode != RelayPeerAssistMode::Off && matches!(self.phase, PeerPhase::Idle { .. }) {
            self.phase = PeerPhase::Idle { next_s: Some(now_s + 0.5) };
        }
        Vec::new()
    }

    pub fn seal_data(&mut self, payload: &[u8]) -> Option<(Vec<u8>, SocketAddr)> {
        let target = self.selected?;
        if self.mode == RelayPeerAssistMode::Off {
            return None;
        }
        let pkt = self.seal(QdpKind::Data, payload, false)?;
        Some((pkt, target))
    }

    pub(super) fn can_release_video(&self, now_s: f64) -> bool {
        self.side == 0 && self.selected.is_some() && matches!(self.phase, PeerPhase::Direct { .. }) && self.quality.recent_relay(now_s).is_some()
    }

    pub(super) fn direct_media_failed(&mut self, now_s: f64) -> Vec<PeerAction> {
        if !self.can_release_video(now_s) {
            return Vec::new();
        }
        let selected = self.selected.take();
        let mut actions = self.release_notice(selected);
        // Negotiate only after a video outage. Older peers ignore QDP1
        // kind 7 and still participate in ordinary checks and nominations.
        if !self.video_probe_supported {
            let tx_id = self.next_tx_id();
            self.video_probe_offer = Some(tx_id);
            if let Some(packet) = self.seal(QdpKind::VideoProbe, &tx_id.to_be_bytes(), true) {
                actions.push(PeerAction::SendViaRelay(packet));
            }
        }
        if matches!(self.phase,PeerPhase::Direct{since_s} if now_s - since_s >= 300.0) {
            self.video_failures = 0;
        }
        self.pending.clear();
        actions.extend(self.hold_after_video_failure(now_s));
        actions
    }

    fn hold_after_video_failure(&mut self, now_s: f64) -> Vec<PeerAction> {
        self.video_failures = (self.video_failures + 1).min(3);
        let backoff = [60.0, 120.0, 300.0][usize::from(self.video_failures - 1)];
        self.phase = PeerPhase::Idle { next_s: Some(now_s + backoff) };
        self.set_state(RelayPeerPathState::Relay)
    }

    fn receive_video_probe(&mut self, payload: &[u8], source: Option<SocketAddr>, now_s: f64) -> Vec<PeerAction> {
        if self.mode == RelayPeerAssistMode::Off {
            return Vec::new();
        }
        // The short capability echo stays on the authenticated relay. A
        // full-size echo requires a verified direct address on the host.
        let Some(source) = source else {
            let Ok(bytes) = <[u8; 8]>::try_from(payload) else { return Vec::new() };
            if self.side == 1 {
                self.video_probe_supported = true;
                return self.seal(QdpKind::VideoProbe, payload, true).map(PeerAction::SendViaRelay).into_iter().collect();
            }
            if Some(u64::from_be_bytes(bytes)) == self.video_probe_offer {
                self.video_probe_supported = true;
                self.video_probe_offer = None;
            }
            return Vec::new();
        };
        if !self.video_probe_supported || payload.len() != MAX_DATAGRAM_PAYLOAD {
            return Vec::new();
        }
        if self.side == 1 && self.verified(source) {
            return self.seal(QdpKind::VideoProbe, payload, false).map(|p| PeerAction::SendDirect(p, source)).into_iter().collect();
        }
        if self.side == 0
            && let PeerPhase::VerifyingVideo { target, kind, tx_id, started_s, .. } = self.phase
            && source == target
            && now_s < started_s + 1.0
            && payload[..8] == tx_id.to_be_bytes()
        {
            return self.nominate(target, kind, now_s);
        }
        Vec::new()
    }

    fn fastest_reply(&self, exclude: Option<SocketAddr>, since_s: f64) -> Option<&RemoteEntry> {
        self.remotes
            .iter()
            .filter(|r| Some(r.addr) != exclude && r.last_reply_s >= since_s)
            .filter_map(|r| r.rtt_s.map(|rtt| (r, rtt)))
            .min_by(|a, b| a.1.total_cmp(&b.1))
            .map(|(r, _)| r)
    }

    fn nominate(&mut self, target: SocketAddr, kind: RelayCandidateKind, now_s: f64) -> Vec<PeerAction> {
        let can_retry = matches!(self.phase, PeerPhase::Checking { .. });
        self.round.nomination = true;
        self.phase = PeerPhase::Nominating { target, kind, tx_id: self.next_tx_id(), started_s: now_s, next_send_s: now_s, can_retry };
        self.viewer_tick(now_s)
    }

    pub fn direct_send_failed(&mut self, now_s: f64) -> Vec<PeerAction> {
        let Some(addr) = self.selected else { return Vec::new() };
        if self.side == 1 {
            return self.expire_host_path(addr, now_s);
        }
        if let PeerPhase::Direct { since_s } = self.phase {
            return self.lost(now_s, since_s);
        }
        Vec::new()
    }

    pub fn receive(&mut self, packet: &[u8], source_addr: Option<SocketAddr>, now_s: f64) -> (Option<Vec<u8>>, Vec<PeerAction>) {
        let normalized_src = match source_addr {
            Some(sa) => {
                if Some(sa) == self.selected {
                    Some(sa)
                } else {
                    let ip_txt = match sa.ip() {
                        IpAddr::V6(v6) => v6.to_ipv4_mapped().map(IpAddr::V4).unwrap_or(IpAddr::V6(v6)).to_string(),
                        IpAddr::V4(v4) => v4.to_string(),
                    };
                    let Some(ip) = RelayCandidate::canonical_ip(&ip_txt, self.allow_loopback) else {
                        return (None, Vec::new());
                    };
                    if sa.port() == 0 {
                        return (None, Vec::new());
                    }
                    Some(SocketAddr::new(ip, sa.port()))
                }
            }
            None => None,
        };

        let Some((kind, payload)) = self.open(packet, normalized_src.is_none()) else {
            return (None, Vec::new());
        };
        if let Some(src) = normalized_src
            && Some(src) == self.selected
        {
            self.last_direct_recv_s = now_s;
        }

        match kind {
            QdpKind::VideoProbe => (None, self.receive_video_probe(&payload, normalized_src, now_s)),
            QdpKind::Data => {
                if normalized_src.is_none() {
                    (None, Vec::new())
                } else {
                    (Some(payload), Vec::new())
                }
            }
            QdpKind::Check => {
                if self.mode == RelayPeerAssistMode::Off || payload.len() != 8 {
                    return (None, Vec::new());
                }
                if let Some(src) = normalized_src {
                    self.last_direct_check_recv_s = now_s;
                    if self.state == RelayPeerPathState::Checking {
                        self.round.checks_received = self.round.checks_received.saturating_add(1);
                    }
                    if !self.verified(src) && !self.pending.values().any(|p| p.target == Some(src)) {
                        return (None, self.send_check(Some(src), now_s, false));
                    }
                    // Old viewers may only send checks. Wait for two renewals, then
                    // release this stale nomination once, without selecting a path.
                    if let PeerPhase::ExpiredHostPath { addr, notify_after_s } = self.phase
                        && src == addr
                        && now_s >= notify_after_s
                        && self.verified(src)
                    {
                        self.phase = PeerPhase::Idle { next_s: None };
                        return (None, self.release_notice(Some(src)));
                    }
                }
                let Some(reply) = self.seal(QdpKind::CheckAck, &payload, normalized_src.is_none()) else {
                    return (None, Vec::new());
                };
                let act = match normalized_src {
                    Some(src) => PeerAction::SendDirect(reply, src),
                    None => PeerAction::SendViaRelay(reply),
                };
                (None, vec![act])
            }
            QdpKind::CheckAck => {
                if payload.len() != 8 {
                    return (None, Vec::new());
                }
                let tx_id = u64::from_be_bytes(payload.try_into().unwrap());
                let Some(entry) = self.pending.remove(&tx_id) else {
                    return (None, Vec::new());
                };
                let rtt = (now_s - entry.sent_s).max(0.0005);
                let Some(target) = entry.target else {
                    if normalized_src.is_none() {
                        if self.state == RelayPeerPathState::Checking {
                            self.round.relay_replies = self.round.relay_replies.saturating_add(1);
                        }
                        self.quality.record(false, Some(rtt), now_s);
                    }
                    return (None, Vec::new());
                };
                if normalized_src.is_none() {
                    return (None, Vec::new());
                }
                self.last_direct_check_recv_s = now_s;
                if entry.keepalive {
                    if Some(target) == self.selected {
                        self.quality.record(true, Some(rtt), now_s);
                        self.last_direct_recv_s = now_s;
                    }
                } else if let Some(idx) = self.index_for_verified(target, now_s) {
                    if self.state == RelayPeerPathState::Checking {
                        self.round.direct_replies = self.round.direct_replies.saturating_add(1);
                    }
                    self.remotes[idx].rtt_s = Some(self.remotes[idx].rtt_s.map_or(rtt, |old| old.min(rtt)));
                    self.remotes[idx].last_reply_s = now_s;
                    if let PeerPhase::Checking { started_s, first_ok_s: None } = self.phase {
                        self.phase = PeerPhase::Checking { started_s, first_ok_s: Some(now_s) };
                    }
                }
                (None, Vec::new())
            }
            QdpKind::Nominate => {
                let Some(src) = normalized_src else { return (None, Vec::new()) };
                if self.side != 1 || self.mode == RelayPeerAssistMode::Off || payload.len() != 8 {
                    return (None, Vec::new());
                }
                self.round.nomination = true;
                if !self.verified(src) {
                    if !self.pending.values().any(|p| p.target == Some(src)) {
                        return (None, self.send_check(Some(src), now_s, false));
                    }
                    return (None, Vec::new());
                }
                let mut actions = Vec::new();
                if self.selected != Some(src) {
                    self.selected = Some(src);
                    self.phase = PeerPhase::Direct { since_s: now_s };
                    let kind = self.remotes.iter().find(|r| r.addr == src).map(|r| r.kind).unwrap_or(RelayCandidateKind::Prflx);
                    actions.extend(self.set_state(RelayPeerPathState::Direct(kind)));
                }
                self.last_direct_recv_s = now_s;
                if let Some(reply) = self.seal(QdpKind::NominateAck, &payload, false) {
                    actions.push(PeerAction::SendDirect(reply, src));
                }
                (None, actions)
            }
            QdpKind::NominateAck => {
                if self.side != 0 || normalized_src.is_none() || payload.len() != 8 {
                    return (None, Vec::new());
                }
                let rx_id = u64::from_be_bytes(payload.try_into().unwrap());
                if let PeerPhase::Nominating { target, kind, tx_id, .. } = self.phase
                    && rx_id == tx_id
                {
                    self.selected = Some(target);
                    self.phase = PeerPhase::Direct { since_s: now_s };
                    self.last_direct_recv_s = now_s;
                    self.last_keepalive_s = now_s;
                    self.last_renominate_s = now_s;
                    self.quality.selected(self.remotes.iter().find(|r| r.addr == target).and_then(|r| r.rtt_s));
                    return (None, self.set_state(RelayPeerPathState::Direct(kind)));
                }
                (None, Vec::new())
            }
            QdpKind::Release => {
                if self.side == 1 {
                    self.pending.clear();
                    self.selected = None;
                    self.phase = PeerPhase::Idle { next_s: None };
                    self.host_checks_until_s = 0.0;
                    return (None, self.set_state(RelayPeerPathState::Relay));
                }
                if self.selected.is_some() {
                    return (None, self.fail(now_s));
                }
                (None, Vec::new())
            }
            QdpKind::Attempt => {
                if self.side != 1 || normalized_src.is_some() || self.mode == RelayPeerAssistMode::Off {
                    return (None, Vec::new());
                }
                if matches!(self.phase, PeerPhase::ExpiredHostPath { .. }) {
                    self.phase = PeerPhase::Idle { next_s: None };
                }
                (None, self.begin_host_checks(now_s))
            }
        }
    }

    pub fn tick(&mut self, now_s: f64) -> Vec<PeerAction> {
        self.pending.retain(|_, p| {
            let fresh = now_s - p.sent_s <= 1.0;
            if !fresh && p.keepalive && self.side == 0 {
                self.quality.record(p.target.is_some(), None, now_s);
            }
            fresh
        });
        if self.mode == RelayPeerAssistMode::Off {
            return Vec::new();
        }
        if self.side == 0 { self.viewer_tick(now_s) } else { self.host_tick(now_s) }
    }

    fn viewer_tick(&mut self, now_s: f64) -> Vec<PeerAction> {
        match self.phase {
            PeerPhase::ExpiredHostPath { .. } => Vec::new(),
            PeerPhase::Idle { next_s } => {
                if let Some(at) = next_s
                    && now_s >= at
                {
                    return self.start_attempt(now_s);
                }
                Vec::new()
            }
            PeerPhase::Checking { started_s, first_ok_s } => {
                let mut actions = self.due_check(now_s);
                if first_ok_s.is_none() && self.last_direct_check_recv_s < started_s && now_s - self.last_attempt_sent_s >= 0.5 && now_s - started_s < 4.0 {
                    self.last_attempt_sent_s = now_s;
                    if let Some(pkt) = self.seal(QdpKind::Attempt, &[], true) {
                        actions.push(PeerAction::SendViaRelay(pkt));
                    }
                }
                if self.quality.due(now_s, true) {
                    actions.extend(self.send_check(None, now_s, true));
                }
                if let Some(first_ok) = first_ok_s
                    && let Some(best) = self.fastest_reply(None, f64::NEG_INFINITY)
                {
                    let settled = self.remotes.iter().all(|r| r.rtt_s.is_some());
                    match self.quality.choice(self.mode, best, settled, first_ok, now_s) {
                        path_quality::Choice::Wait => return actions,
                        path_quality::Choice::PreferRelay => actions.extend(self.prefer_relay(now_s)),
                        path_quality::Choice::Nominate => {
                            let target = best.addr;
                            let kind = best.kind;
                            // A network notification can shorten the hold, but does not prove delivery.
                            if self.video_probe_supported {
                                self.phase = PeerPhase::VerifyingVideo { target, kind, tx_id: self.next_tx_id(), started_s: now_s, next_send_s: now_s };
                                actions.extend(self.viewer_tick(now_s));
                            } else {
                                actions.extend(self.nominate(target, kind, now_s));
                            }
                        }
                    }
                    return actions;
                }
                if now_s - started_s >= 5.0 {
                    actions.extend(self.fail(now_s));
                }
                actions
            }
            PeerPhase::VerifyingVideo { target, kind, tx_id, started_s, next_send_s } => {
                if now_s >= started_s + 1.0 {
                    self.round.video_probe_failed = true;
                    return self.hold_after_video_failure(now_s);
                }
                if now_s < next_send_s {
                    return Vec::new();
                }
                self.phase = PeerPhase::VerifyingVideo { target, kind, tx_id, started_s, next_send_s: now_s + 0.25 };
                let mut bytes = [0; MAX_DATAGRAM_PAYLOAD];
                bytes[..8].copy_from_slice(&tx_id.to_be_bytes());
                self.seal(QdpKind::VideoProbe, &bytes, false).map(|p| PeerAction::SendDirect(p, target)).into_iter().collect()
            }
            PeerPhase::Nominating { target, kind, tx_id, started_s, next_send_s, can_retry } => {
                if now_s - started_s >= 1.0 {
                    // A check can succeed before the host verifies the reverse mapping.
                    // Only retry once. A video probe authorizes its own address only.
                    if can_retry
                        && !self.video_probe_supported
                        && let Some(other) = self.fastest_reply(Some(target), now_s - 3.0)
                        && matches!(self.quality.choice(self.mode, other, true, started_s, now_s), path_quality::Choice::Nominate)
                    {
                        return self.nominate(other.addr, other.kind, now_s);
                    }
                    return self.fail(now_s);
                }
                if now_s < next_send_s {
                    return Vec::new();
                }
                self.phase = PeerPhase::Nominating { target, kind, tx_id, started_s, next_send_s: now_s + 0.1, can_retry };
                self.seal(QdpKind::Nominate, &tx_id.to_be_bytes(), false).map(|pkt| vec![PeerAction::SendDirect(pkt, target)]).unwrap_or_default()
            }
            PeerPhase::Direct { since_s } => {
                let Some(sel) = self.selected else {
                    return self.fail(now_s);
                };
                if now_s - self.last_direct_recv_s > 0.8 {
                    return self.lost(now_s, since_s);
                }
                let mut actions = Vec::new();
                if now_s - self.last_keepalive_s >= 0.25 {
                    self.last_keepalive_s = now_s;
                    actions.extend(self.send_check(Some(sel), now_s, true));
                }
                let degraded = self.mode == RelayPeerAssistMode::Automatic && self.quality.degraded(now_s);
                // A one-way outage can expire the host's selection while the viewer
                // still receives video. Checks alone never authorize the host to resume.
                if !degraded && now_s - self.last_renominate_s >= Self::RENOMINATE_S {
                    self.last_renominate_s = now_s;
                    let tx_id = self.next_tx_id();
                    if let Some(pkt) = self.seal(QdpKind::Nominate, &tx_id.to_be_bytes(), false) {
                        actions.push(PeerAction::SendDirect(pkt, sel));
                    }
                }
                // A direct renewal immediately after the relay check can displace
                // its return path on a shared UDP mapping. Send the probe last.
                if self.quality.due(now_s, false) {
                    actions.extend(self.send_check(None, now_s, true));
                }
                if degraded {
                    actions.extend(self.release_notice(self.selected));
                    actions.extend(self.prefer_relay(now_s));
                }
                actions
            }
        }
    }

    fn begin_host_checks(&mut self, now_s: f64) -> Vec<PeerAction> {
        if now_s >= self.host_checks_until_s {
            self.reschedule(now_s);
        }
        self.host_checks_until_s = now_s + 5.0;
        let mut actions = if self.selected.is_none() { self.set_state(RelayPeerPathState::Checking) } else { Vec::new() };
        actions.extend(self.host_tick(now_s));
        actions
    }

    fn expire_host_path(&mut self, addr: SocketAddr, now_s: f64) -> Vec<PeerAction> {
        self.selected = None;
        self.phase = PeerPhase::ExpiredHostPath { addr, notify_after_s: now_s + 2.0 * Self::RENOMINATE_S };
        self.set_state(RelayPeerPathState::Relay)
    }

    fn host_tick(&mut self, now_s: f64) -> Vec<PeerAction> {
        let mut actions = Vec::new();
        if let Some(sel) = self.selected {
            if now_s - self.last_direct_recv_s > 0.8 {
                actions.extend(self.expire_host_path(sel, now_s));
            } else if now_s - self.last_keepalive_s >= 0.25 {
                self.last_keepalive_s = now_s;
                actions.extend(self.send_check(Some(sel), now_s, true));
            }
        } else if now_s < self.host_checks_until_s {
            actions.extend(self.due_check(now_s));
        } else if self.state == RelayPeerPathState::Checking {
            actions.extend(self.set_state(RelayPeerPathState::Relay));
        }
        actions
    }

    fn start_attempt(&mut self, now_s: f64) -> Vec<PeerAction> {
        if self.remotes.is_empty() {
            self.phase = PeerPhase::Idle { next_s: None };
            return Vec::new();
        }
        self.reschedule(now_s);
        self.pending.clear();
        self.selected = None;
        self.quality = Default::default();
        self.phase = PeerPhase::Checking { started_s: now_s, first_ok_s: None };
        self.last_attempt_sent_s = now_s;
        let mut actions = self.seal(QdpKind::Attempt, &[], true).map(|pkt| vec![PeerAction::SendViaRelay(pkt)]).unwrap_or_default();
        actions.extend(self.set_state(RelayPeerPathState::Checking));
        actions.extend(self.viewer_tick(now_s));
        actions
    }

    fn fail(&mut self, now_s: f64) -> Vec<PeerAction> {
        self.selected = None;
        self.failures += 1;
        const RETRIES: [f64; 4] = [30.0, 60.0, 120.0, 300.0];
        let backoff = RETRIES[(self.failures - 1).min(RETRIES.len() - 1)];
        self.phase = PeerPhase::Idle { next_s: Some(now_s + backoff) };
        self.set_state(RelayPeerPathState::Unreachable)
    }

    fn prefer_relay(&mut self, now_s: f64) -> Vec<PeerAction> {
        self.selected = None;
        self.phase = PeerPhase::Idle { next_s: Some(now_s + 60.0) };
        self.set_state(RelayPeerPathState::RelayFaster)
    }

    fn release_notice(&mut self, target: Option<SocketAddr>) -> Vec<PeerAction> {
        let mut actions = Vec::new();
        if let Some(pkt) = self.seal(QdpKind::Release, &[], true) {
            actions.push(PeerAction::SendViaRelay(pkt));
        }
        if let Some(sel) = target
            && let Some(pkt) = self.seal(QdpKind::Release, &[], false)
        {
            actions.push(PeerAction::SendDirect(pkt, sel));
        }
        actions
    }

    fn lost(&mut self, now_s: f64, since_s: f64) -> Vec<PeerAction> {
        let mut actions = self.release_notice(self.selected);
        if now_s - since_s >= 300.0 {
            self.failures = 0;
        }
        if self.candidates_changed_s.take().is_some_and(|changed| now_s - changed < 10.0) {
            self.selected = None;
            self.phase = PeerPhase::Idle { next_s: Some(now_s + 1.0) };
            actions.extend(self.set_state(RelayPeerPathState::Unreachable));
            return actions;
        }
        actions.extend(self.fail(now_s));
        actions
    }

    fn reschedule(&mut self, now_s: f64) {
        for r in &mut self.remotes {
            r.due_s = now_s;
            r.sent = 0;
            r.rtt_s = None;
        }
        self.cursor = 0;
    }

    fn due_check(&mut self, now_s: f64) -> Vec<PeerAction> {
        if self.remotes.is_empty() {
            return Vec::new();
        }
        let interval = (0.05 * self.remotes.len() as f64).max(0.1);
        let limit = (5.0 / interval).ceil() as u32;
        for pass in 0..2 {
            for offset in 0..self.remotes.len() {
                let idx = (self.cursor + offset) % self.remotes.len();
                if (pass == 0) == self.remotes[idx].rtt_s.is_none() && self.remotes[idx].due_s <= now_s && self.remotes[idx].sent < limit {
                    let target = self.remotes[idx].addr;
                    self.remotes[idx].due_s = now_s + interval;
                    self.remotes[idx].sent += 1;
                    self.cursor = (idx + 1) % self.remotes.len();
                    return self.send_check(Some(target), now_s, false);
                }
            }
        }
        Vec::new()
    }

    fn send_check(&mut self, target: Option<SocketAddr>, now_s: f64, keepalive: bool) -> Vec<PeerAction> {
        let tx_id = self.next_tx_id();
        let Some(pkt) = self.seal(QdpKind::Check, &tx_id.to_be_bytes(), target.is_none()) else {
            return Vec::new();
        };
        if self.pending.len() >= 128
            && let Some((&oldest_id, _)) = self.pending.iter().min_by(|a, b| a.1.sent_s.partial_cmp(&b.1.sent_s).unwrap())
        {
            self.pending.remove(&oldest_id);
        }
        if target.is_some() && !keepalive && self.state == RelayPeerPathState::Checking {
            self.round.checks_issued = self.round.checks_issued.saturating_add(1);
        }
        self.pending.insert(tx_id, PendingProbe { target, sent_s: now_s, keepalive });
        match target {
            Some(addr) => vec![PeerAction::SendDirect(pkt, addr)],
            None => vec![PeerAction::SendViaRelay(pkt)],
        }
    }

    fn verified(&self, addr: SocketAddr) -> bool {
        self.selected == Some(addr) || self.remotes.iter().any(|r| r.addr == addr && r.rtt_s.is_some())
    }

    fn index_for_verified(&mut self, addr: SocketAddr, now_s: f64) -> Option<usize> {
        if let Some(pos) = self.remotes.iter().position(|r| r.addr == addr) {
            return Some(pos);
        }
        if self.remotes.len() == candidates::MAX_REMOTES {
            let (oldest, _) = self
                .remotes
                .iter()
                .enumerate()
                .filter(|(_, r)| r.kind == RelayCandidateKind::Prflx && self.selected != Some(r.addr))
                .min_by(|(_, a), (_, b)| a.last_reply_s.total_cmp(&b.last_reply_s))?;
            self.remotes.remove(oldest);
        }
        self.remotes.push(RemoteEntry::new(addr, RelayCandidateKind::Prflx, now_s));
        Some(self.remotes.len() - 1)
    }

    fn set_state(&mut self, next: RelayPeerPathState) -> Vec<PeerAction> {
        if self.state == next {
            return Vec::new();
        }
        if next == RelayPeerPathState::Checking {
            self.round = Default::default();
        } else if self.state == RelayPeerPathState::Checking {
            self.round.targets = self.remotes.len() as u32;
            self.round.targets_ipv6 = self.remotes.iter().filter(|entry| entry.addr.is_ipv6()).count() as u32;
        }
        self.state = next;
        vec![PeerAction::StateChanged(next)]
    }

    fn next_tx_id(&self) -> u64 {
        loop {
            let mut bytes = [0u8; 8];
            let _ = rand_bytes(&mut bytes);
            let id = u64::from_be_bytes(bytes);
            if id != 0 && !self.pending.contains_key(&id) {
                return id;
            }
        }
    }

    fn seal(&mut self, kind: QdpKind, payload: &[u8], via_relay: bool) -> Option<Vec<u8>> {
        if payload.len() > MAX_DATAGRAM_PAYLOAD {
            return None;
        }
        let seq = if via_relay {
            self.relay_seq = self.relay_seq.checked_add(1)?;
            self.relay_seq
        } else {
            self.direct_seq = self.direct_seq.checked_add(1)?;
            self.direct_seq
        };
        let mut out = Vec::with_capacity(DATAGRAM_OVERHEAD + payload.len());
        out.extend_from_slice(b"QDP1");
        out.push(self.side);
        out.push((kind as u8) | if via_relay { 0x80 } else { 0 });
        out.extend_from_slice(&seq.to_be_bytes());
        out.extend_from_slice(&self.lease_id);
        out.extend_from_slice(&(payload.len() as u16).to_be_bytes());
        out.extend_from_slice(payload);
        let tag = hmac_sha256(&self.send_key, &out);
        out.extend_from_slice(&tag);
        Some(out)
    }

    fn open(&mut self, data: &[u8], via_relay: bool) -> Option<(QdpKind, Vec<u8>)> {
        if data.len() < DATAGRAM_OVERHEAD || data.len() > DATAGRAM_OVERHEAD + MAX_DATAGRAM_PAYLOAD || !Self::is_peer_packet(data) {
            return None;
        }
        let body = &data[..data.len() - 32];
        let expected = hmac_sha256(&self.recv_key, body);
        if !memcmp::eq(&expected, &data[data.len() - 32..]) {
            return None;
        }
        let sender = body[4];
        let flags = body[5];
        let seq = u64::from_be_bytes(body[6..14].try_into().ok()?);
        let lease = &body[14..30];
        let len = u16::from_be_bytes([body[30], body[31]]) as usize;
        if sender != 1 - self.side || lease != self.lease_id || len != body.len() - 32 || ((flags & 0x80) != 0) != via_relay {
            return None;
        }
        let kind = QdpKind::from_u8(flags & 0x7F)?;
        let fresh = if via_relay { self.relay_replay.accept(seq) } else { self.direct_replay.accept(seq) };
        if !fresh {
            return None;
        }
        Some((kind, body[32..].to_vec()))
    }
}
