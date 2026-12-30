//! Optional peerAssistV1 on the authenticated desktop control stream. The
//! desktop owns the channel. An individual UDP lease retains only a weak
//! reference and may consume host addresses matching its own datagram ID.
use super::{MAX_PEER_CANDIDATES, RelayCandidate, RelayCandidateKind};
use crate::media::{MediaControl, MediaOperation};
use crate::peer::PeerHandle;
use std::sync::{Arc, Weak};
use tokio::sync::watch;
use uuid::Uuid;

#[derive(Clone, PartialEq)]
struct Publication {
    lease: [u8; 16],
    candidates: Vec<RelayCandidate>,
}

struct Channel {
    session: Uuid,
    peer: PeerHandle,
    remote: watch::Sender<Option<Publication>>,
}

#[derive(Default)]
pub(crate) struct DesktopCandidates {
    requested: Option<bool>,
    channel: Option<Arc<Channel>>,
}

impl DesktopCandidates {
    pub fn request(&mut self, message: &mut MediaControl, enabled: bool) {
        let advertised = enabled.then_some(true);
        message.relay_routing = advertised;
        message.peer_assist_v1 = advertised;
        self.requested = Some(enabled);
    }

    pub fn accept_request(&mut self, message: &MediaControl, enabled: bool) {
        self.requested.get_or_insert(enabled && message.relay_routing == Some(true) && message.peer_assist_v1 == Some(true));
    }

    pub fn offer(&mut self, message: &mut MediaControl, peer: &PeerHandle) {
        let advertised = (self.requested == Some(true)).then_some(true);
        message.relay_routing = advertised;
        message.peer_assist_v1 = advertised;
        self.accept_offer(message, peer);
    }

    pub fn accept_offer(&mut self, message: &MediaControl, peer: &PeerHandle) {
        if self.channel.is_some()
            || self.requested != Some(true)
            || message.peer_assist_v1 != Some(true)
            || message.relay_routing != Some(true)
            || message.path.as_deref() == Some("tcp")
        {
            return;
        }
        if let Some(session) = message.session_id {
            self.channel = Some(Arc::new(Channel { session, peer: peer.clone(), remote: watch::channel(None).0 }));
        }
    }

    pub fn receive(&self, message: MediaControl) {
        let Some(channel) = &self.channel else { return };
        if message.operation != MediaOperation::PeerCandidates || message.session_id != Some(channel.session) {
            return;
        }
        let Some(lease) = message.peer_datagram_id.as_deref().and_then(|bytes| bytes.try_into().ok()) else { return };
        let Some(candidates) = message.peer_candidates else { return };
        let value = Some(Publication { lease, candidates });
        // Bound memory and coalesce repeat notifications, including those
        // arriving just before the local DTLS challenge is complete.
        channel.remote.send_if_modified(|last| {
            if *last == value {
                return false;
            }
            *last = value;
            true
        });
    }

    pub fn grant(&self, secret: [u8; 32]) -> PeerGrant {
        PeerGrant { secret, report: Default::default(), channel: self.channel.as_ref().map(Arc::downgrade).unwrap_or_default() }
    }
}

/// Opaque authorization for one verified desktop. Never serialize this value.
#[derive(Clone)]
pub struct PeerGrant {
    pub(crate) report: crate::connection_report::ConnectionReport,
    pub(crate) secret: [u8; 32],
    channel: Weak<Channel>,
}

impl From<[u8; 32]> for PeerGrant {
    fn from(secret: [u8; 32]) -> Self {
        Self { secret, report: Default::default(), channel: Weak::new() }
    }
}

impl PeerGrant {
    pub(crate) fn with_report(mut self, report: &crate::connection_report::ConnectionReport) -> Self {
        self.report = report.clone();
        self
    }

    pub(crate) fn subscribe(&self, lease: [u8; 16]) -> Option<Subscription> {
        let channel = self.channel.upgrade()?;
        let mut remote = channel.remote.subscribe();
        remote.mark_changed();
        Some(Subscription { channel: self.channel.clone(), lease, remote, last_sent: None })
    }
}

pub(crate) struct Subscription {
    channel: Weak<Channel>,
    lease: [u8; 16],
    remote: watch::Receiver<Option<Publication>>,
    last_sent: Option<Vec<RelayCandidate>>,
}

impl Subscription {
    pub fn publish(&mut self, local: &[RelayCandidate]) {
        if self.last_sent.as_deref() == Some(local) {
            return;
        }
        let Some(channel) = self.channel.upgrade() else {
            return;
        };
        if let Ok(message) = MediaControl::peer_candidates(channel.session, self.lease, local.to_vec()).message()
            && channel.peer.send(&message).is_ok()
        {
            self.last_sent = Some(local.to_vec());
        }
    }

    pub async fn next(slot: &mut Option<Self>) -> Vec<RelayCandidate> {
        loop {
            let Some(this) = slot else {
                return std::future::pending().await;
            };
            if this.remote.changed().await.is_err() {
                *slot = None;
                continue;
            }
            if let Some(update) = this.remote.borrow_and_update().as_ref()
                && update.lease == this.lease
            {
                return update.candidates.clone();
            }
        }
    }
}

pub(super) fn merged(node: &[RelayCandidate], desktop: &[RelayCandidate]) -> Vec<RelayCandidate> {
    let mut ordered = Vec::new();
    let inputs = node.iter().filter(|c| c.kind == RelayCandidateKind::Srflx).chain(desktop).chain(node.iter().filter(|c| c.kind == RelayCandidateKind::Host));
    for candidate in inputs {
        if !ordered.iter().any(|seen: &RelayCandidate| seen.address == candidate.address && seen.port == candidate.port) {
            ordered.push(candidate.clone());
            if ordered.len() == MAX_PEER_CANDIDATES {
                break;
            }
        }
    }
    ordered
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::{HostMedia, HostMediaEvent, ViewerMedia};
    use crate::peer::{self, PeerConfig, PeerEvent};
    use crate::wire::{Message, MessageKind};
    use std::time::Duration;
    use tokio::time::timeout;

    fn address(host: &str, port: u16) -> RelayCandidate {
        RelayCandidate { kind: RelayCandidateKind::Host, address: host.into(), port }
    }

    fn offer(request: &MediaControl) -> MediaControl {
        let mut media = HostMedia::default();
        media.set_udp_available(true);
        let HostMediaEvent::Send(offer) = media.control(request, false).unwrap().remove(0) else { panic!() };
        *offer
    }

    #[test]
    fn desktop_wire_accepts_apple_fields_and_rejects_unrelated_or_unusable_addresses() {
        let json=br#"{"operation":"peerCandidates","sessionID":"C14EA5BD-CCCC-4111-BBBB-ABBABBAABBAA","peerDatagramID":"AQEBAQEBAQEBAQEBAQEBAQ==","peerCandidates":[{"kind":"host","address":"192.168.1.60","port":4890}]}"#;
        let control = MediaControl::read(&Message::new(MessageKind::MediaControl, json.to_vec())).unwrap();
        let valid = address("192.168.1.60", 4890);
        assert_eq!(control.peer_datagram_id, Some(vec![1; 16]));
        assert_eq!(control.peer_candidates, Some(vec![valid.clone()]));
        assert_eq!(MediaControl::read(&control.message().unwrap()).unwrap(), control);
        for values in [
            vec![address("::ffff:192.168.1.1", 5000)],
            vec![address("::1", 5000)],
            vec![address("fe80::4%en0", 5000)],
            vec![address("127.0.0.1", 5000)],
            vec![address("example.test", 6000)],
            vec![address("192.168.1.4", 0)],
            vec![RelayCandidate { kind: RelayCandidateKind::Srflx, ..valid.clone() }],
            vec![valid.clone(); 9],
        ] {
            assert!(MediaControl { peer_candidates: Some(values), ..control.clone() }.message().is_err());
        }
        assert!(MediaControl { peer_datagram_id: Some(vec![0; 15]), ..control.clone() }.message().is_err());
        assert!(MediaControl { operation: MediaOperation::Request, ..control.clone() }.message().is_err());
        assert!(MediaControl { peer_assist_v1: Some(true), ..control }.message().is_err());
    }

    #[tokio::test]
    async fn candidates_are_scoped_to_negotiated_session_and_lease_and_can_arrive_before_dtls() {
        let (a, b) = tokio::io::duplex(65536);
        let (sender, _outbound) = peer::spawn(a, PeerConfig::default());
        let (receiver, mut incoming) = peer::spawn(b, PeerConfig::default());
        let mut viewer = DesktopCandidates::default();
        let mut host = DesktopCandidates::default();
        let mut request = ViewerMedia::request();
        viewer.request(&mut request, true);
        host.accept_request(&request, true);
        let mut reply = offer(&request);
        host.offer(&mut reply, &receiver);
        viewer.accept_offer(&reply, &sender);
        let id = [3; 16];
        let local = vec![address("192.168.1.15", 5000), address("2001:db8::7", 5444)];
        let mut publishing = viewer.grant([9; 32]).subscribe(id).unwrap();
        publishing.publish(&local);
        publishing.publish(&local);
        async fn next_message(incoming: &mut tokio::sync::mpsc::Receiver<PeerEvent>) -> Message {
            loop {
                match incoming.recv().await.unwrap() {
                    PeerEvent::RoundTrip(_) => continue,
                    PeerEvent::Message(message) => return message,
                    _ => panic!("unexpected desktop event"),
                }
            }
        }
        let first = timeout(Duration::from_secs(1), next_message(&mut incoming)).await.unwrap();
        let publication = MediaControl::read(&first).unwrap();
        assert_eq!(publication.session_id, reply.session_id);
        assert_eq!(publication.peer_datagram_id, Some(id.to_vec()));
        assert!(timeout(Duration::from_millis(50), next_message(&mut incoming)).await.is_err());
        host.receive(publication.clone());
        let grant = host.grant([9; 32]);
        let mut channel = grant.subscribe(id);
        assert_eq!(timeout(Duration::from_secs(1), Subscription::next(&mut channel)).await.unwrap(), local);
        host.receive(MediaControl { session_id: Some(Uuid::new_v4()), peer_candidates: Some(Vec::new()), ..publication.clone() });
        host.receive(MediaControl { peer_datagram_id: Some(vec![8; 16]), ..publication.clone() });
        assert!(timeout(Duration::from_millis(50), Subscription::next(&mut channel)).await.is_err());
        host.receive(MediaControl { peer_candidates: Some(Vec::new()), ..publication });
        assert!(timeout(Duration::from_secs(1), Subscription::next(&mut channel)).await.unwrap().is_empty());
        drop(host);
        assert!(grant.subscribe(id).is_none(), "a retired desktop should not be retained by a lease");
    }

    #[tokio::test]
    async fn no_candidate_exchange_when_either_side_disabled_legacy_or_reliable_only() {
        let (a, _) = tokio::io::duplex(64);
        let (peer, _) = peer::spawn(a, PeerConfig::default());
        for (send, receive) in [(true, false), (false, true), (false, false)] {
            let mut viewer = DesktopCandidates::default();
            let mut host = DesktopCandidates::default();
            let mut request = ViewerMedia::request();
            viewer.request(&mut request, send);
            host.accept_request(&request, receive);
            let mut reply = offer(&request);
            host.offer(&mut reply, &peer);
            viewer.accept_offer(&reply, &peer);
            assert!(reply.peer_assist_v1.is_none());
            assert!(host.channel.is_none() && viewer.channel.is_none());
        }
        let mut viewer = DesktopCandidates::default();
        let mut request = ViewerMedia::request();
        viewer.request(&mut request, true);
        let mut legacy = offer(&request);
        viewer.accept_offer(&legacy, &peer);
        assert!(viewer.channel.is_none());
        legacy.relay_routing = Some(true);
        legacy.peer_assist_v1 = Some(true);
        legacy.path = Some("tcp".into());
        viewer.accept_offer(&legacy, &peer);
        assert!(viewer.channel.is_none());
    }

    #[test]
    fn control_candidates_never_displace_node_observations_or_duplicate_a_port() {
        let node = RelayCandidate { kind: RelayCandidateKind::Srflx, ..address("203.0.113.7", 4111) };
        let mut extra = vec![address(&node.address, node.port)];
        extra.extend((1..=7).map(|i| address("2001:db8::4", 5000 + i)));
        let ordered = merged(&[address("192.168.1.1", 5300), node.clone()], &extra);
        assert_eq!(ordered.len(), 8);
        assert_eq!(ordered[0], node);
        assert_eq!(ordered[7].port, 5007);
    }
}
