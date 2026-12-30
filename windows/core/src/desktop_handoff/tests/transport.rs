//! One ephemeral loopback TLS connection, two synthetic media sources. The
//! platform grant, decoder and display callbacks are local test fixtures.
use super::*;
use crate::PairingKey;
use crate::media::{DecodeReceipt, HostFrame, HostMedia, HostMediaEvent, MediaControl, MediaFeedback, MediaFrame, ViewerMedia, ViewerMediaEvent};
use crate::messages::VideoCodec;
use crate::session_permissions::SessionPermissionMirror;
use crate::tls::{self, SecureStream};
use crate::video::EncodedFrame;
use crate::wire::{Message, MessageKind, read_message};
use std::collections::VecDeque;
use tokio::io::AsyncWriteExt;
use tokio::net::TcpListener;
use tokio::time::{Instant as Time, timeout};

async fn transfer(from: &mut SecureStream, to: &mut SecureStream, message: Message) -> Message {
    from.write_all(&message.framed().unwrap()).await.unwrap();
    let received = read_message(to).await.unwrap().unwrap();
    assert_eq!(received.kind, message.kind);
    received
}

struct Pair {
    host: SecureStream,
    viewer: SecureStream,
    host_caps: SessionCapabilities,
    viewer_caps: SessionCapabilities,
    mirror: SessionPermissionMirror,
    display: ViewerHandoff,
    sender: HostMedia,
    receiver: ViewerMedia,
}

impl Pair {
    async fn new(lease: LocalLease) -> (Self, Handoff) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let key = PairingKey::generate().unwrap();
        let acceptor = tls::Acceptor::new(&key).unwrap();
        let (server, client) = tokio::join!(async { acceptor.accept(listener.accept().await.unwrap().0).await }, tls::connect("127.0.0.1", port, &key));
        drop(listener);
        let (mut host, mut viewer) = (server.unwrap(), client.unwrap());
        let caps = &[SessionCapability::SessionPermissions, SessionCapability::DesktopTransitionV1];
        let mut host_caps = SessionCapabilities::host(true, caps);
        let mut viewer_caps = SessionCapabilities::viewer(true, caps);
        let offer = transfer(&mut viewer, &mut host, viewer_caps.initial_offer().unwrap()).await;
        let reply = host_caps.receive(&offer.payload).unwrap().unwrap();
        let agreed = transfer(&mut host, &mut viewer, reply).await;
        viewer_caps.receive(&agreed.payload).unwrap();
        let wait = Duration::from_secs(10);
        let mut session = Handoff::new(&host_caps, lease.approval, lease.expires, wait).unwrap();
        let display = ViewerHandoff::new(&viewer_caps, session.state().stamp.session_id, lease.expires, wait).unwrap();
        let pair = Self {
            host,
            viewer,
            host_caps,
            viewer_caps,
            mirror: SessionPermissionMirror::default(),
            display,
            sender: HostMedia::default(),
            receiver: ViewerMedia::default(),
        };
        (pair, session)
    }

    async fn sync(&mut self, session: &mut Handoff, expected: Permission) -> Stamp {
        let state = session.state();
        let message = state.permissions.message(&self.host_caps).unwrap().unwrap();
        let received = transfer(&mut self.host, &mut self.viewer, message).await;
        self.display.receive(&received).unwrap();
        self.mirror.receive(&received, &self.viewer_caps).unwrap();
        let snapshot = self.mirror.snapshot().unwrap();
        assert_eq!(snapshot, state.permissions);
        assert_eq!(snapshot.permissions(), expected);
        state.stamp
    }

    async fn confirm(&mut self, session: &mut Handoff, observed: DisplayChange) -> Message {
        let challenge = session.request_confirmation().unwrap();
        assert!(session.request_confirmation().is_none());
        let message = transfer(&mut self.host, &mut self.viewer, challenge).await;
        let ViewerPhase::Confirm(request) = self.display.receive(&message).unwrap() else { panic!("display confirmation required") };
        assert_eq!(request.stamp(), session.state().stamp);
        assert_eq!(request.change(), observed);
        let reply = self.display.completed(request, observed).unwrap();
        assert!(self.display.completed(request, observed).is_none());
        transfer(&mut self.viewer, &mut self.host, reply).await
    }

    // The media control exchange remains independent of display confirmation.
    async fn exchange(&mut self, to_host: bool, message: Message) {
        let mut pending = VecDeque::from([(to_host, message)]);
        while let Some((to_host, outgoing)) = pending.pop_front() {
            if to_host {
                let incoming = transfer(&mut self.viewer, &mut self.host, outgoing).await;
                if incoming.kind == MessageKind::MediaFeedback {
                    let (_, replies) = self.sender.feedback(&MediaFeedback::decode(&incoming.payload).unwrap());
                    assert!(replies.is_empty());
                    continue;
                }
                let control = MediaControl::read(&incoming).unwrap();
                for event in self.sender.control(&control, false).unwrap() {
                    if let HostMediaEvent::Send(reply) = event {
                        pending.push_back((false, reply.message().unwrap()));
                    }
                }
            } else {
                let incoming = transfer(&mut self.host, &mut self.viewer, outgoing).await;
                let control = MediaControl::read(&incoming).unwrap();
                for event in self.receiver.control(&control, Time::now()).unwrap() {
                    if let ViewerMediaEvent::Send(reply) = event {
                        pending.push_back((true, reply));
                    }
                }
            }
        }
    }

    async fn open(&mut self, session: &mut Handoff, lease: LocalLease, sequence: u32) -> (Stamp, MediaFrameHeader) {
        let pending = session.state().stamp;
        let stream = self.sender.preparing().unwrap();
        assert!(session.attach(pending, lease, stream));
        let readonly = self.sync(session, Permission::VIEW).await;
        let ready = self.sender.prepared().unwrap();
        self.exchange(false, ready.message().unwrap()).await;
        let key = EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67, 0x42], pps: vec![0x68, 0xce], avcc: vec![0, 0, 0, 2, 0x65, 0x88] };
        let HostFrame::Media(message) = self.sender.frame(sequence, key).unwrap() else { panic!("expected a negotiated frame") };
        let header = MediaFrame::decode(&message.payload).unwrap().header;
        let ticket = session.enqueue(readonly, Action::Frame(header)).unwrap();
        let mut outgoing = None;
        assert!(session.perform(
            ticket,
            || Ok(lease),
            |_| {
                outgoing = Some(message);
                true
            }
        ));
        let frame = transfer(&mut self.host, &mut self.viewer, outgoing.unwrap()).await;
        let received_header = MediaFrame::decode(&frame.payload).unwrap().header;
        let mut decoded = false;
        for event in self.receiver.frame(&frame.payload, Time::now()).unwrap() {
            match event {
                ViewerMediaEvent::Video(packet, id, true) => {
                    assert_eq!((packet.sequence, id), (sequence, stream));
                    decoded = true;
                }
                ViewerMediaEvent::Send(message) => self.exchange(true, message).await,
                _ => panic!("unexpected frame event"),
            }
        }
        assert!(decoded);
        assert!(session.enqueue(readonly, Action::Input).is_none());
        for event in self.receiver.decoded(DecodeReceipt::Media(stream, sequence)).unwrap() {
            if let ViewerMediaEvent::Send(message) = event {
                self.exchange(true, message).await;
            }
        }
        assert_eq!(self.sender.committed_canvas(), Some(stream));
        assert_eq!(self.receiver.active(), Some(stream));
        assert!(self.display.committed(readonly, received_header));
        assert!(session.committed(readonly, header));
        let receipt = self.confirm(session, DisplayChange::Present(received_header)).await;
        assert!(session.enqueue(readonly, Action::Input).is_none());
        assert!(!self.display.allows_input(readonly, stream));
        assert!(session.acknowledge(&receipt, || Ok(lease)));
        assert!(!session.acknowledge(&receipt, || panic!("repeated receipt")));
        let active = self.sync(session, Permission::VIEW | Permission::INPUT).await;
        assert!(self.display.allows_input(active, stream));
        (active, header)
    }
}

#[tokio::test]
async fn one_tls_connection_mirrors_two_media_epochs_with_a_zero_permission_gap() {
    timeout(Duration::from_secs(10), async {
        let (_, old, _) = setup();
        let (mut pair, mut session) = Pair::new(old).await;
        let initial = pair.sync(&mut session, Permission::default()).await;
        pair.exchange(true, ViewerMedia::request().message().unwrap()).await;
        let (first, header) = pair.open(&mut session, old, 1).await;
        let stale = session.enqueue(first, Action::Input).unwrap();
        let (new, expected) = next(old, header);
        let mut recovery = vec![];
        assert!(session.begin_change(first, || {
            recovery = pair.sender.interrupted().1;
            recovery.len() == 1
        }));
        let blank = pair.sync(&mut session, Permission::default()).await;
        assert_eq!(pair.display.phase(), ViewerPhase::Clearing(blank));
        assert!(!pair.display.allows_input(first, header.stream));
        let receipt = pair.confirm(&mut session, DisplayChange::Clear).await;
        assert_eq!(session.state().phase, Phase::AwaitingClear);
        assert!(session.acknowledge(&receipt, || panic!("clearing does not attach a source")));
        pair.exchange(false, recovery.remove(0).message().unwrap()).await;
        let (second, second_header) = pair.open(&mut session, new, 2).await;
        assert_eq!(initial.session_id, second.session_id);
        assert_eq!(second_header, expected);
        assert!(!pair.display.allows_input(first, header.stream));
        assert!(!pair.display.allows_input(second, header.stream));
        assert!(!session.perform(stale, || panic!("old lease"), |_| panic!("old input")));
        let live = session.enqueue(second, Action::Input).unwrap();
        assert!(session.perform(live, || Ok(new), |action| action == Action::Input));
        session.stop(Stop::Revoked);
        let ended = pair.sync(&mut session, Permission::default()).await;
        assert_eq!(pair.display.phase(), ViewerPhase::Ended);
        assert!(session.enqueue(ended, Action::Input).is_none());
    })
    .await
    .expect("local media and policy exchange timed out");
}
