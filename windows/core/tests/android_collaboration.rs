//! Run the Android viewer's shared session path against an authenticated synthetic peer.
use quietdesk_core::PairingKey;
use quietdesk_core::audio::{AudioControl, AudioEncoder, INTERLEAVED_SAMPLES};
use quietdesk_core::capabilities::{SessionCapabilities, SessionCapability};
use quietdesk_core::collaboration::{Effect, Packet, Point, Surface, SurfaceAction, SurfaceUpdate, TalkAction, TalkControl};
use quietdesk_core::display::{DisplayControl, RemoteDisplayInfo};
use quietdesk_core::error::Result;
use quietdesk_core::media::{DecodeReceipt, MediaStreamId};
use quietdesk_core::messages::{StreamSettings, VideoStreamState};
use quietdesk_core::peer::{self, PeerEvent, PeerHandle};
use quietdesk_core::session_permissions::{SessionPermission, SessionPermissionBinding, SessionPermissionGate};
use quietdesk_core::session_tools::SessionToolEvent;
use quietdesk_core::tls::{self, Acceptor};
use quietdesk_core::video::VideoPacket;
use quietdesk_core::viewer::{self, CollaborationCommand, ViewerCommand, ViewerEvent, ViewerPlatform};
use quietdesk_core::wire::{Message, MessageKind};
use std::num::NonZeroU32;
use std::sync::{Arc, atomic::AtomicBool};
use std::time::{Duration, Instant};
use tokio::net::TcpListener;
use tokio::sync::{Semaphore, mpsc};
use uuid::Uuid;

const CAPS: &[SessionCapability] = &[
    SessionCapability::SessionPermissions,
    SessionCapability::Annotation,
    SessionCapability::PenInput,
    SessionCapability::TouchInput,
    SessionCapability::TalkToHost,
    SessionCapability::TalkToViewer,
];

enum Notice {
    PresentedState,
    Grants(u64),
    Effects(Vec<Effect>),
}

struct Platform(mpsc::UnboundedSender<Notice>);

impl ViewerPlatform for Platform {
    fn manages_collaboration(&self) -> bool {
        true
    }

    fn session_capabilities(&self) -> &[SessionCapability] {
        CAPS
    }

    fn supports_audio_playback(&self) -> bool {
        true
    }

    fn event(&mut self, event: ViewerEvent) {
        if let ViewerEvent::Tool(SessionToolEvent::Permissions { snapshot, .. }) = event {
            self.0.send(Notice::Grants(snapshot.revision)).unwrap();
        }
    }

    fn collaboration_canvas(&mut self, _: Option<VideoStreamState>) {
        self.0.send(Notice::PresentedState).unwrap();
    }

    fn collaboration_effects(&mut self, effects: Vec<Effect>) {
        if !effects.is_empty() {
            self.0.send(Notice::Effects(effects)).unwrap();
        }
    }

    fn video(&mut self, _: VideoPacket) -> Result<()> {
        unreachable!()
    }

    fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
        unreachable!()
    }
}

struct Host {
    peer: PeerHandle,
    incoming: mpsc::Receiver<PeerEvent>,
    capabilities: SessionCapabilities,
    gate: SessionPermissionGate,
    settings: StreamSettings,
}

impl Host {
    async fn next(&mut self, kind: MessageKind) -> Message {
        loop {
            match self.incoming.recv().await.unwrap() {
                PeerEvent::Message(message) if message.kind == kind => return message,
                PeerEvent::Message(_) | PeerEvent::RoundTrip(_) => {}
                _ => panic!("unexpected peer event before {kind:?}"),
            }
        }
    }

    fn grants(&self, grants: SessionPermission) {
        self.gate.replace(grants);
        self.peer.send(&self.gate.snapshot().message(&self.capabilities).unwrap().unwrap()).unwrap();
    }

    fn declare(&self, canvas: u32, stream: MediaStreamId) {
        let state = DisplayControl::State {
            displays: vec![RemoteDisplayInfo::new(canvas, "Synthetic display", 1280, 720, true)],
            selected: canvas,
            video_state: Some(VideoStreamState {
                canvas_generation: NonZeroU32::new(canvas),
                canvas_binding: Some(stream),
                settings: self.settings,
                width: 1280,
                height: 720,
            }),
        };
        self.peer.send(&state.message().unwrap()).unwrap();
    }
}

async fn exchange<F, Fut>(host_capabilities: &[SessionCapability], scenario: F)
where
    F: FnOnce(Host, mpsc::UnboundedSender<ViewerCommand>, mpsc::UnboundedReceiver<Notice>) -> Fut,
    Fut: Future<Output = ()>,
{
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let key = PairingKey::generate().unwrap();
    let acceptor = Acceptor::new(&key).unwrap();
    let connection = async {
        let (mut tcp, _) = listener.accept().await.unwrap();
        assert_eq!(quietdesk_core::pairing_approval::classify(&mut tcp).await.unwrap(), quietdesk_core::pairing_approval::Incoming::Legacy);
        acceptor.accept(tcp).await.unwrap()
    };
    let (server, client) = tokio::join!(connection, tls::connect("127.0.0.1", port, &key));
    let (peer, incoming) = peer::spawn(server, Default::default());
    let (viewer, from_host) = peer::spawn(client.unwrap(), Default::default());
    let (input, commands) = mpsc::unbounded_channel();
    let (_decoder, acknowledgements) = mpsc::unbounded_channel::<DecodeReceipt>();
    let (notices, events) = mpsc::unbounded_channel();
    let mut platform = Platform(notices);
    let settings = StreamSettings::new(1280, 30, 8);
    let fixture =
        async {
            let mut host = Host {
                peer,
                incoming,
                settings,
                capabilities: SessionCapabilities::host(true, host_capabilities),
                gate: SessionPermissionGate::new(
                    SessionPermissionBinding { session_id: Uuid::new_v4(), actor_id: "synthetic Android viewer".into(), target_id: "synthetic host".into() },
                    SessionPermission::default(),
                    None,
                ),
            };
            host.peer.send(&Message::json(MessageKind::Hello, &serde_json::json!({
            "version": 1, "name": "Synthetic peer", "width": 1280, "height": 720, "settings": settings,
            "canControl": true, "remoteAudioV1": true, "capabilityNegotiationV1": true, "displaySwitchingV1": true, "controlStatusUpdates": true,
        })).unwrap()).unwrap();
            let offer = host.next(MessageKind::CapabilityOffer).await;
            host.peer.send(&host.capabilities.receive(&offer.payload).unwrap().unwrap()).unwrap();
            scenario(host, input.clone(), events).await;
            input.send(ViewerCommand::Disconnect).unwrap();
        };
    let (end, ()) = tokio::time::timeout(Duration::from_secs(6), async {
        tokio::join!(viewer::run(viewer, from_host, &mut platform, settings, commands, acknowledgements), fixture)
    })
    .await
    .unwrap();
    assert!(end.local_stop, "{}", end.reason);
}

fn send(input: &mpsc::UnboundedSender<ViewerCommand>, command: CollaborationCommand) {
    input.send(ViewerCommand::Collaboration(command)).unwrap();
}

fn point() -> Point {
    Point { id: 0, x: 2000, y: 3000, pressure: None, tilt_x: None, tilt_y: None }
}

async fn confirm_revision(events: &mut mpsc::UnboundedReceiver<Notice>) -> u64 {
    match events.recv().await.unwrap() {
        Notice::Grants(revision) => revision,
        _ => panic!("expected grants"),
    }
}

#[tokio::test]
async fn annotation_and_touch_require_the_matching_presented_canvas_and_separate_grants() {
    exchange(CAPS, |mut host, input, mut events| async move {
        use SessionPermission as Grant;
        let stream = MediaStreamId { session_id: Uuid::new_v4(), transport_epoch: 1, codec_epoch: 1 };
        let next = MediaStreamId { codec_epoch: 2, ..stream };
        host.grants(Grant::VIEW | Grant::ANNOTATE | Grant::TOUCH);
        let revision = confirm_revision(&mut events).await;
        host.declare(1, stream);
        assert!(matches!(events.recv().await, Some(Notice::PresentedState)));
        send(&input, CollaborationCommand::AnnotationConsent(true));
        let issue = |surface, canvas, revision| {
            send(
                &input,
                CollaborationCommand::Surface {
                    surface,
                    canvas,
                    revision,
                    action: if surface == Surface::Annotation { SurfaceAction::Points } else { SurfaceAction::Begin },
                    points: vec![point()],
                },
            )
        };
        send(&input, CollaborationCommand::Presented(Some((stream, 720, 1280))));
        issue(Surface::Annotation, 1, revision);
        send(&input, CollaborationCommand::Presented(Some((stream, 1280, 720))));
        issue(Surface::Annotation, 1, revision);
        let msg = host.next(MessageKind::AnnotationUpdate).await;
        let Packet::Surface(_, update) = Packet::decode(&msg).unwrap() else { unreachable!() };
        assert_eq!((update.sequence, update.canvas), (1, 1));

        host.peer
            .send(
                &Packet::Surface(Surface::Annotation, SurfaceUpdate { revision, sequence: 1, canvas: 1, action: SurfaceAction::Points, points: vec![point()] })
                    .message()
                    .unwrap(),
            )
            .unwrap();
        assert!(matches!(events.recv().await, Some(Notice::Effects(effects)) if effects == vec![Effect::Draw(vec![point()])]));

        issue(Surface::Touch, 1, revision);
        assert!(tokio::time::timeout(Duration::from_millis(100), host.next(MessageKind::TouchUpdate)).await.is_err());
        host.declare(2, next);
        assert!(matches!(events.recv().await, Some(Notice::PresentedState)));
        assert!(matches!(events.recv().await, Some(Notice::Effects(effects)) if effects == vec![Effect::Clear]));
        issue(Surface::Annotation, 2, revision);
        assert!(tokio::time::timeout(Duration::from_millis(100), host.next(MessageKind::AnnotationUpdate)).await.is_err());

        host.grants(Grant::VIEW | Grant::ANNOTATE | Grant::INPUT | Grant::TOUCH);
        let revision = confirm_revision(&mut events).await;
        send(&input, CollaborationCommand::Presented(Some((next, 1280, 720))));
        issue(Surface::Annotation, 1, revision);
        issue(Surface::Annotation, 2, revision);
        let Packet::Surface(_, update) = Packet::decode(&host.next(MessageKind::AnnotationUpdate).await).unwrap() else { unreachable!() };
        assert_eq!((update.sequence, update.canvas), (2, 2));
        issue(Surface::Touch, 2, revision);
        let Packet::Surface(_, update) = Packet::decode(&host.next(MessageKind::TouchUpdate).await).unwrap() else { unreachable!() };
        assert_eq!(update.action, SurfaceAction::Begin);
    })
    .await;
}

#[tokio::test]
async fn both_voice_directions_work_without_canvas_and_revocation_clears_capture() {
    exchange(CAPS, |mut host, input, mut events| async move {
        use SessionPermission as Grant;
        host.grants(Grant::VIEW | Grant::TALK_TO_HOST | Grant::TALK_TO_VIEWER);
        let revision = confirm_revision(&mut events).await;
        let epoch = NonZeroU32::new(1).unwrap();
        let live = Arc::new(AtomicBool::new(true));
        let mut encoder = AudioEncoder::new(epoch, false).unwrap();

        send(&input, CollaborationCommand::TalkStart { revision, epoch: epoch.get(), live: live.clone() });
        assert!(matches!(
            Packet::decode(&host.next(MessageKind::TalkControl).await).unwrap(),
            Packet::TalkControl(TalkControl { action: TalkAction::Start, .. })
        ));
        input.send(ViewerCommand::RemoteAudio(true)).unwrap();
        assert!(matches!(AudioControl::read(&host.next(MessageKind::AudioControl).await).unwrap(), AudioControl::Request { enabled: true, .. }));
        let sample = encoder.encode(&[0.0; INTERLEAVED_SAMPLES]).unwrap();
        send(
            &input,
            CollaborationCommand::TalkSample {
                packet: sample.clone(),
                captured: Instant::now(),
                _slot: Arc::new(Semaphore::new(1)).acquire_owned().await.unwrap(),
            },
        );
        assert!(matches!(Packet::decode(&host.next(MessageKind::TalkFrame).await).unwrap(), Packet::TalkFrame { packet, .. } if packet.has_session_duration()));

        send(&input, CollaborationCommand::Listen(true));
        // The outbound request confirms that local listen consent was applied first.
        send(&input, CollaborationCommand::TalkStop(epoch.get()));
        host.next(MessageKind::TalkControl).await;
        host.peer.send(&Packet::TalkControl(TalkControl { revision, epoch: epoch.get(), action: TalkAction::Start }).message().unwrap()).unwrap();
        assert!(matches!(events.recv().await, Some(Notice::Effects(effects)) if effects == vec![Effect::StartTalk(epoch.get())]));
        host.peer.send(&Packet::TalkFrame { revision, packet: sample }.message().unwrap()).unwrap();
        assert!(matches!(events.recv().await, Some(Notice::Effects(effects)) if matches!(&effects[..], [Effect::Play(_)])));

        let live = Arc::new(AtomicBool::new(true));
        send(&input, CollaborationCommand::TalkStart { revision, epoch: 2, live: live.clone() });
        host.next(MessageKind::TalkControl).await;
        host.grants(Grant::VIEW);
        confirm_revision(&mut events).await;
        assert!(matches!(events.recv().await, Some(Notice::Effects(effects)) if effects == vec![Effect::StopTalk]));
        assert!(matches!(
            Packet::decode(&host.next(MessageKind::TalkControl).await).unwrap(),
            Packet::TalkControl(TalkControl { epoch: 2, action: TalkAction::Stop, .. })
        ));
        assert!(!live.load(std::sync::atomic::Ordering::Acquire));
    })
    .await;
}

#[tokio::test]
async fn a_touch_only_peer_cannot_rebind_a_new_canvas_to_the_presented_stream() {
    use SessionCapability as Cap;
    exchange(&[Cap::SessionPermissions, Cap::TouchInput], |mut host, input, mut events| async move {
        use SessionPermission as Grant;
        let stream = MediaStreamId { session_id: Uuid::new_v4(), transport_epoch: 1, codec_epoch: 1 };
        let next = MediaStreamId { codec_epoch: 2, ..stream };
        host.grants(Grant::VIEW | Grant::INPUT | Grant::TOUCH);
        let revision = confirm_revision(&mut events).await;
        host.declare(1, stream);
        assert!(matches!(events.recv().await, Some(Notice::PresentedState)));
        send(&input, CollaborationCommand::Presented(Some((stream, 1280, 720))));
        host.declare(2, stream);
        host.declare(2, next);
        assert!(matches!(events.recv().await, Some(Notice::PresentedState)));
        assert!(tokio::time::timeout(Duration::from_millis(100), events.recv()).await.is_err());
        send(&input, CollaborationCommand::Presented(Some((next, 1280, 720))));
        send(&input, CollaborationCommand::Surface { surface: Surface::Touch, canvas: 2, revision, action: SurfaceAction::Begin, points: vec![point()] });
        let Packet::Surface(_, update) = Packet::decode(&host.next(MessageKind::TouchUpdate).await).unwrap() else { unreachable!() };
        assert_eq!((update.sequence, update.canvas), (1, 2));
    })
    .await;
}
