//! The QDR1 sequence space, QDP1 agent and bounded early packets belong to
//! exactly one lease. TCP signalling, credentials and cancellation stay with each role.
use super::{LeaseKey, PeerAction, RelayCandidate, RelayDatagram, RelayPeerAgent, RelayPeerAssistMode, RelayPeerPathState, RelayReplayWindow};
use crate::error::{DeskError, Result};
use std::collections::VecDeque;
use std::net::SocketAddr;
use std::sync::Arc;
use tokio::net::UdpSocket;
use tokio::time::Instant;

type PathHandler = Arc<dyn Fn(RelayPeerPathState) + Send + Sync>;

pub(super) struct DatagramLease {
    pub socket: UdpSocket,
    relay: SocketAddr,
    side: u8,
    id: [u8; 16],
    key: LeaseKey,
    sequence: u64,
    replay: RelayReplayWindow,
    pub registered: bool,
    started: Instant,
    agent: Option<RelayPeerAgent>,
    candidates: Vec<RelayCandidate>,
    early: VecDeque<Vec<u8>>,
    on_path: Option<PathHandler>,
}

impl DatagramLease {
    pub fn new(socket: UdpSocket, relay: SocketAddr, side: u8, id: [u8; 16], key: LeaseKey, on_path: Option<PathHandler>) -> Self {
        Self {
            socket,
            relay,
            side,
            id,
            key,
            sequence: 0,
            replay: RelayReplayWindow::default(),
            registered: false,
            started: Instant::now(),
            agent: None,
            candidates: Vec::new(),
            early: VecDeque::new(),
            on_path,
        }
    }

    pub fn checking_peers(&self) -> bool {
        self.agent.is_some()
    }

    pub fn enable(&mut self, secret: [u8; 32], mode: RelayPeerAssistMode, loopback: bool) -> bool {
        if mode == RelayPeerAssistMode::Off || self.agent.is_some() {
            return false;
        }
        self.agent = RelayPeerAgent::new(self.side, self.id, secret, mode, loopback).ok();
        self.agent.is_some()
    }

    pub async fn start_checks(&mut self) {
        if !self.candidates.is_empty()
            && let Some(agent) = &mut self.agent
        {
            let actions = agent.update_candidates(&self.candidates, self.started.elapsed().as_secs_f64());
            self.dispatch(actions).await;
        }
        while let Some(packet) = self.early.pop_front() {
            self.peer_packet(&packet, None).await;
        }
    }

    pub async fn update_candidates(&mut self, candidates: Vec<RelayCandidate>) {
        self.candidates = candidates;
        if let Some(agent) = &mut self.agent {
            let actions = agent.update_candidates(&self.candidates, self.started.elapsed().as_secs_f64());
            self.dispatch(actions).await;
        }
    }

    pub async fn network_changed(&mut self) {
        if let Some(agent) = &mut self.agent {
            let actions = agent.network_changed(self.started.elapsed().as_secs_f64());
            self.dispatch(actions).await;
        }
    }

    pub async fn tick(&mut self) {
        if let Some(agent) = &mut self.agent {
            let actions = agent.tick(self.started.elapsed().as_secs_f64());
            self.dispatch(actions).await;
        }
    }

    async fn dispatch(&mut self, actions: Vec<PeerAction>) {
        for action in actions {
            match action {
                PeerAction::SendDirect(packet, addr) => {
                    let _ = self.socket.send_to(&packet, addr).await;
                }
                PeerAction::SendViaRelay(packet) => {
                    let _ = self.send_relay(packet).await;
                }
                PeerAction::StateChanged(state) => {
                    if let Some(callback) = &self.on_path {
                        callback(state);
                    }
                }
            }
        }
    }

    pub async fn send_relay(&mut self, payload: Vec<u8>) -> Result<()> {
        self.sequence = self.sequence.checked_add(1).ok_or_else(|| DeskError::Network("中继 UDP 序号已耗尽".into()))?;
        let packet = RelayDatagram { side: self.side, downstream: false, sequence: self.sequence, id: self.id, payload };
        self.socket.send_to(&packet.encode_for(&self.key)?, self.relay).await?;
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
        self.registered = true;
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
