//! The QDR1 sequence space, QDP1 agent and bounded early packets belong to
//! exactly one lease. TCP signalling, credentials and cancellation stay with each role.
use super::desktop::{self, PeerGrant, Subscription};
use super::sockets::RelaySockets;
use super::{LeaseKey, PeerAction, RelayCandidate, RelayDatagram, RelayPeerAgent, RelayPeerAssistMode, RelayPeerPathState, RelayReplayWindow};
use crate::error::{DeskError, Result};
use std::collections::VecDeque;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;
use tokio::time::Instant;

type PathHandler = Arc<dyn Fn(RelayPeerPathState) + Send + Sync>;

#[derive(Clone, Copy, Default)]
pub(super) struct PeerSupport {
    enabled: bool,
    probe: Option<u16>,
}

impl PeerSupport {
    pub fn negotiated(message: &super::RelayMessage, endpoint: &super::RelayEndpoint, mode: RelayPeerAssistMode) -> Self {
        if message.assist != Some(true) || mode == RelayPeerAssistMode::Off {
            return Self::default();
        }
        // The advertised ports may be private container ports. Only apply
        // the validated offset to the configured public service port.
        let probe = message.udp_port.zip(message.probe_udp_port).and_then(|(main, aux)| {
            if main == 0 || aux == 0 || main == aux {
                return None;
            }
            u16::try_from(i32::from(endpoint.port) + i32::from(aux) - i32::from(main)).ok().filter(|p| *p > 0)
        });
        Self { enabled: true, probe }
    }
}

#[derive(Default)]
struct MappingRefresh {
    checking: bool,
    failed: bool,
    last: Option<Instant>,
}

impl MappingRefresh {
    fn observe(&mut self, state: RelayPeerPathState, now: Instant) -> bool {
        match state {
            RelayPeerPathState::Checking => {
                self.checking = true;
                if self.failed && self.last.is_none_or(|last| now.duration_since(last) >= Duration::from_secs(30)) {
                    self.failed = false;
                    self.last = Some(now);
                    return true;
                }
            }
            RelayPeerPathState::Relay | RelayPeerPathState::Unreachable => {
                self.failed = self.checking;
                self.checking = false;
            }
            RelayPeerPathState::Direct(_) | RelayPeerPathState::RelayFaster => {
                self.checking = false;
                self.failed = false;
            }
        }
        false
    }
}

pub(super) struct DatagramLease {
    pub reporter: super::diagnostics::Reporter,
    pub socket: RelaySockets,
    retries: std::vec::IntoIter<u64>,
    first_hello: Vec<u8>,
    support: PeerSupport,
    refresh: MappingRefresh,
    pub announce_at: Instant,
    side: u8,
    id: [u8; 16],
    key: LeaseKey,
    sequence: u64,
    replay: RelayReplayWindow,
    pub registered: bool,
    started: Instant,
    agent: Option<RelayPeerAgent>,
    node_candidates: Vec<RelayCandidate>,
    desktop_candidates: Vec<RelayCandidate>,
    pub desktop: Option<Subscription>,
    early: VecDeque<Vec<u8>>,
    on_path: Option<PathHandler>,
}

impl DatagramLease {
    pub fn new(socket: RelaySockets, side: u8, id: [u8; 16], key: LeaseKey, on_path: Option<PathHandler>) -> Self {
        let started = Instant::now();
        Self {
            reporter: super::diagnostics::Reporter::new(id, side),
            socket,
            retries: Vec::new().into_iter(),
            first_hello: Vec::new(),
            support: PeerSupport::default(),
            refresh: MappingRefresh::default(),
            announce_at: started,
            side,
            id,
            key,
            sequence: 0,
            replay: RelayReplayWindow::default(),
            registered: false,
            started,
            agent: None,
            node_candidates: Vec::new(),
            desktop_candidates: Vec::new(),
            desktop: None,
            early: VecDeque::new(),
            on_path,
        }
    }

    pub async fn register(&mut self, first: &[u8], support: PeerSupport) -> Result<()> {
        self.support = support;
        self.started = Instant::now();
        let mut delays = Vec::new();
        if self.socket.count() > 1 {
            // Try both families before the DTLS retransmission timer fires.
            // Only duplicate a ClientHello, never established media or input.
            if crate::datagram_transport::initial_hello(first) {
                self.first_hello = first.to_vec();
            }
            delays.extend([150, 400, 800, 1200, 1700, 2250, 2850, 3500]);
        } else if self.side == 1 {
            delays.extend([150, 400, 800]);
        }
        self.retries = delays.into_iter();
        self.schedule();
        self.send_relay(first.to_vec()).await?;
        self.observe_mappings().await;
        Ok(())
    }

    fn schedule(&mut self) {
        self.announce_at = if !self.registered
            && let Some(ms) = self.retries.next()
        {
            self.started + Duration::from_millis(ms)
        } else {
            self.first_hello.clear();
            Instant::now() + Duration::from_secs(15)
        };
    }

    pub async fn announce(&mut self) {
        if !self.registered {
            self.socket.advance();
        }
        if self.send_relay(self.first_hello.clone()).await.is_ok() && !self.registered {
            self.observe_mappings().await;
        }
        self.schedule();
    }

    pub fn checking_peers(&self) -> bool {
        self.agent.is_some()
    }

    pub fn enable(&mut self, grant: PeerGrant, mode: RelayPeerAssistMode, loopback: bool) -> bool {
        if mode == RelayPeerAssistMode::Off || self.agent.is_some() {
            return false;
        }
        let desktop = grant.subscribe(self.id);
        // Only the selected desktop that authenticated this DTLS peer can
        // consume its diagnostics. Keep the existing UI observer independent.
        self.reporter.report = grant.report.clone();
        self.reporter.authorized(self.support.enabled || desktop.is_some(), Instant::now());
        if !self.support.enabled && desktop.is_none() {
            return false;
        }
        let Ok(agent) = RelayPeerAgent::new(self.side, self.id, grant.secret, mode, loopback) else { return false };
        self.agent = Some(agent);
        self.desktop = desktop;
        true
    }

    pub fn publish(&mut self) -> Option<Vec<RelayCandidate>> {
        self.agent.as_ref()?;
        let local = self.socket.local_candidates();
        if let Some(desktop) = &mut self.desktop {
            desktop.publish(&local);
        }
        self.support.enabled.then_some(local)
    }

    pub async fn start_checks(&mut self) {
        self.apply_candidates().await;
        while let Some(packet) = self.early.pop_front() {
            self.peer_packet(&packet, None).await;
        }
    }

    pub async fn update_candidates(&mut self, candidates: Vec<RelayCandidate>) {
        if !self.support.enabled {
            return;
        }
        self.node_candidates = candidates.into_iter().take(super::MAX_PEER_CANDIDATES).filter(|c| self.socket.supports(c)).collect();
        self.apply_candidates().await;
    }

    pub async fn update_desktop(&mut self, candidates: Vec<RelayCandidate>) {
        self.desktop_candidates = candidates.into_iter().filter(|c| self.socket.supports(c)).collect();
        self.apply_candidates().await;
    }

    async fn apply_candidates(&mut self) {
        if let Some(agent) = &mut self.agent {
            let merged = desktop::merged(&self.node_candidates, &self.desktop_candidates);
            let actions = agent.update_candidates(&merged, self.started.elapsed().as_secs_f64());
            self.dispatch(actions).await;
        }
    }

    pub async fn network_changed(&mut self) {
        self.refresh = MappingRefresh::default();
        self.refresh_mapping().await;
        if let Some(agent) = &mut self.agent {
            let actions = agent.network_changed(self.started.elapsed().as_secs_f64());
            self.dispatch(actions).await;
        }
    }

    pub async fn tick(&mut self) {
        if let Some(agent) = &mut self.agent {
            self.reporter.waiting(Instant::now(), !agent.has_candidates());
            let actions = agent.tick(self.started.elapsed().as_secs_f64());
            self.dispatch(actions).await;
        }
    }

    pub async fn check_media_recovery(&mut self, recovery: &super::MediaRecovery) {
        use super::RecoveryAction;
        if let Some(agent) = &mut self.agent {
            let now = self.started.elapsed().as_secs_f64();
            match recovery.poll(Instant::now(), agent.selected().is_some(), agent.can_release_video(now)) {
                RecoveryAction::Release => {
                    let actions = agent.direct_media_failed(now);
                    self.dispatch(actions).await;
                }
                RecoveryAction::ReportMissingReply => self.reporter.missing_relay_reply(),
                RecoveryAction::Keep => {}
            }
        }
    }

    async fn dispatch(&mut self, actions: Vec<PeerAction>) {
        for action in actions {
            match action {
                PeerAction::SendDirect(packet, addr) => {
                    if self.socket.send_to(&packet, addr).await.is_ok() && RelayPeerAgent::is_direct_check(&packet) {
                        self.reporter.sent_check();
                    }
                }
                PeerAction::SendViaRelay(packet) => {
                    let _ = self.send_relay(packet).await;
                }
                PeerAction::StateChanged(state) => {
                    if let Some(agent) = &self.agent {
                        self.reporter.transition(state, agent.round());
                    }
                    if self.refresh.observe(state, Instant::now()) {
                        self.refresh_mapping().await;
                    }
                    if let Some(callback) = &self.on_path {
                        callback(state);
                    }
                }
            }
        }
    }

    fn encode(&mut self, payload: Vec<u8>) -> Result<Vec<u8>> {
        self.sequence = self.sequence.checked_add(1).ok_or_else(|| DeskError::Network("中继 UDP 序号已耗尽".into()))?;
        let packet = RelayDatagram { side: self.side, downstream: false, sequence: self.sequence, id: self.id, payload };
        packet.encode_for(&self.key)
    }

    async fn refresh_mapping(&mut self) {
        if self.send_relay(Vec::new()).await.is_ok() {
            self.observe_mappings().await;
        }
    }

    async fn observe_mappings(&mut self) {
        let Some(port) = self.support.probe else { return };
        let Ok(packet) = self.encode(Vec::new()) else { return };
        let address = self.socket.current();
        let _ = self.socket.send_to(&packet, SocketAddr::new(address.ip(), port)).await;
        // The other family shares the main listener's replay window. Confirm
        // the active mapping first, otherwise an early alternate can claim it.
        if self.registered
            && let Some(other) = self.socket.other_family()
            && let Ok(binding) = self.encode(Vec::new())
        {
            let _ = self.socket.send_to(&binding, other).await;
        }
    }

    async fn send_relay(&mut self, payload: Vec<u8>) -> Result<()> {
        let packet = self.encode(payload)?;
        self.socket.send_relay(&packet).await?;
        Ok(())
    }

    pub async fn send_media(&mut self, inner: &[u8]) {
        if let Some(agent) = &mut self.agent
            && let Some((packet, target)) = agent.seal_data(inner)
        {
            if self.socket.send_to(&packet, target).await.is_ok() {
                return;
            }
            let actions = agent.direct_send_failed(self.started.elapsed().as_secs_f64());
            self.dispatch(actions).await;
        }
        let _ = self.send_relay(inner.to_vec()).await;
    }

    pub async fn receive(&mut self, raw: &[u8], source: SocketAddr) -> Option<Vec<u8>> {
        if RelayPeerAgent::is_peer_packet(raw) {
            return self.peer_packet(raw, Some(source)).await;
        }
        if !raw.starts_with(b"QDR1") && !RelayDatagram::is_short(raw) {
            return None;
        }
        let datagram = RelayDatagram::decode(raw, &self.key).ok()?;
        if datagram.side != self.side || !datagram.downstream || datagram.id != self.id || !self.replay.accept(datagram.sequence) || datagram.payload.is_empty()
        {
            return None;
        }
        if !self.registered {
            self.registered = true;
            self.socket.confirm(source);
            self.schedule();
            if self.support.probe.is_some() {
                self.observe_mappings().await;
            }
        }
        if !RelayPeerAgent::is_peer_packet(&datagram.payload) {
            return Some(datagram.payload);
        }
        if self.agent.is_none() && self.early.len() < 16 {
            self.early.push_back(datagram.payload);
        } else {
            self.peer_packet(&datagram.payload, None).await;
        }
        None
    }

    async fn peer_packet(&mut self, raw: &[u8], source: Option<SocketAddr>) -> Option<Vec<u8>> {
        let (payload, actions) = self.agent.as_mut()?.receive(raw, source, self.started.elapsed().as_secs_f64());
        self.dispatch(actions).await;
        payload
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::relay::{RelayEndpoint, RelayMessage, RelayOp, RelayPeerAssistMode::*};

    #[test]
    fn auxiliary_observation_requires_consent_and_safe_relative_port() {
        let mut message = RelayMessage::new(RelayOp::DatagramReady);
        let endpoint = RelayEndpoint { host: "localhost".into(), port: 24500 };
        message.udp_port = Some(7443);
        message.probe_udp_port = Some(7444);
        assert!(!PeerSupport::negotiated(&message, &endpoint, On).enabled);
        message.assist = Some(true);
        assert_eq!(PeerSupport::negotiated(&message, &endpoint, Off).probe, None);
        assert_eq!(PeerSupport::negotiated(&message, &endpoint, Automatic).probe, Some(24501));
        for (base, aux, expected) in [(7443, 7442, Some(24499)), (65535, 1, None), (1, 65535, None), (0, 1, None), (1, 0, None), (5, 5, None), (24501, 1, None)]
        {
            message.udp_port = Some(base);
            message.probe_udp_port = Some(aux);
            let result = PeerSupport::negotiated(&message, &endpoint, On);
            assert!(result.enabled);
            assert_eq!(result.probe, expected);
        }
        message.probe_udp_port = None;
        assert_eq!(PeerSupport::negotiated(&message, &endpoint, On).probe, None);
    }

    #[test]
    fn refresh_only_after_an_unsuccessful_round_and_not_on_every_notification() {
        use RelayPeerPathState::*;
        let mut refresh = MappingRefresh::default();
        let start = Instant::now();
        let mut observe = |state, t| refresh.observe(state, start + Duration::from_secs(t));
        assert!(!observe(Checking, 0));
        assert!(!observe(Unreachable, 5));
        assert!(observe(Checking, 10));
        assert!(!observe(Relay, 15));
        assert!(!observe(Checking, 20));
        assert!(!observe(Unreachable, 25));
        assert!(observe(Checking, 40));
        assert!(!observe(RelayFaster, 41));
        assert!(!observe(Checking, 80));
    }
}
