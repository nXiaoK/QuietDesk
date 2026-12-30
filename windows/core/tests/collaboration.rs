use quietdesk_core::audio::AudioPacket;
use quietdesk_core::capabilities::{SessionCapabilities, SessionCapability as Cap};
use quietdesk_core::collaboration::{Access, Effect, Packet, Point, Receiver, Surface, SurfaceAction, SurfaceUpdate, TalkAction, TalkControl};
use quietdesk_core::session_permissions::{SessionPermission as Grant, SessionPermissionBinding, SessionPermissionGate};
use quietdesk_core::wire::{Message, MessageKind};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use uuid::Uuid;

const FEATURES: &[Cap] = &[Cap::SessionPermissions, Cap::Annotation, Cap::PenInput, Cap::TouchInput, Cap::TalkToHost, Cap::TalkToViewer];
type Samples = BTreeMap<String, Vec<u8>>;

fn fixtures() -> Samples {
    use Surface::*;
    use SurfaceAction::*;
    let offer = SessionCapabilities::viewer(true, FEATURES).initial_offer().unwrap();
    let point = Point { id: 0, x: 2500, y: 7500, pressure: None, tilt_x: None, tilt_y: None };
    let second = Point { id: 1, x: 10000, y: 0, ..point };
    let pen = Point { pressure: Some(8000), tilt_x: Some(-3000), tilt_y: Some(2000), ..point };
    let update =
        |kind, sequence, action, points, revision| Packet::Surface(kind, SurfaceUpdate { revision, sequence, canvas: 1, action, points }).message().unwrap();
    let control = |epoch, action| Packet::TalkControl(TalkControl { revision: 1, epoch, action }).message().unwrap();
    let frame = |epoch: u32, sequence: u64| {
        let mut raw = vec![1, 0, 2, 0];
        raw.extend(epoch.to_be_bytes());
        raw.extend(sequence.to_be_bytes());
        raw.extend([0xfc, 0xff, 0xfe]);
        let packet = AudioPacket::read(&raw).unwrap();
        assert!(packet.has_session_duration());
        Packet::TalkFrame { revision: 1, packet }.message().unwrap()
    };
    [
        ("offer", offer),
        ("draw", update(Annotation, 1, Points, vec![point.clone()], 1)),
        ("drawFast", update(Annotation, 2, Points, vec![point.clone()], 1)),
        ("clear", update(Annotation, 3, Clear, vec![], 1)),
        ("oldCanvas", update(Annotation, 4, Points, vec![point.clone()], 1)),
        (
            "badPoint",
            Message::new(
                MessageKind::AnnotationUpdate,
                br#"{"revision":1,"sequence":5,"canvas":2,"action":"points","points":[{"id":0,"x":10001,"y":0}]}"#.to_vec(),
            ),
        ),
        (
            "tooMany",
            Message::json(
                MessageKind::AnnotationUpdate,
                &SurfaceUpdate { revision: 1, sequence: 5, canvas: 2, action: Points, points: vec![point.clone(); 33] },
            )
            .unwrap(),
        ),
        ("penBegin", update(Pen, 1, Begin, vec![pen.clone()], 1)),
        ("penUpdate", update(Pen, 2, Update, vec![pen.clone()], 1)),
        ("penAgain", update(Pen, 3, Begin, vec![pen.clone()], 1)),
        ("penEnd", update(Pen, 4, End, vec![], 1)),
        ("touchBegin", update(Touch, 1, Begin, vec![point, second.clone()], 1)),
        ("touchUpdate", update(Touch, 2, Update, vec![second], 1)),
        ("touchEnd", update(Touch, 3, End, vec![], 1)),
        ("start", control(1, TalkAction::Start)),
        ("frame", frame(1, 1)),
        ("stop", control(1, TalkAction::Stop)),
        ("lateFrame", frame(1, 2)),
        ("newStart", control(2, TalkAction::Start)),
        ("newFrame", frame(2, 1)),
        ("staleRevision", update(Pen, 5, Begin, vec![pen.clone()], 1)),
        ("newRevision", update(Pen, 5, Begin, vec![pen], 2)),
    ]
    .into_iter()
    .map(|(key, message)| (key.to_owned(), message.framed().unwrap()))
    .collect()
}

fn check(samples: Samples) {
    let message = |key: &str| {
        let bytes = &samples[key];
        assert_eq!(u32::from_be_bytes(bytes[..4].try_into().unwrap()) as usize, bytes.len() - 4);
        Message::new(MessageKind::from_number(bytes[4]).unwrap(), bytes[5..].to_vec())
    };
    assert!(SessionCapabilities::viewer(false, FEATURES).initial_offer().is_none());
    let offer = message("offer");
    assert_eq!(offer.kind, MessageKind::CapabilityOffer);
    let mut host = SessionCapabilities::host(true, FEATURES);
    let response = host.receive(&offer.payload).unwrap().unwrap();
    assert_eq!(host.negotiated().collect::<Vec<_>>(), FEATURES);
    let mut viewer = SessionCapabilities::viewer(true, &[Cap::SessionPermissions, Cap::TalkToHost, Cap::PenInput]);
    viewer.receive(&response.payload).unwrap();
    let viewer_access = Access::new(&viewer);
    assert_eq!(viewer_access.required_permission(MessageKind::TalkFrame, true), Some(Grant::VIEW | Grant::TALK_TO_HOST));
    assert_eq!(viewer_access.required_permission(MessageKind::TalkFrame, false), None);
    assert_eq!(viewer_access.required_permission(MessageKind::PenUpdate, false), None);
    let mut unimplemented = SessionCapabilities::host(true, &[Cap::SessionPermissions]);
    unimplemented.receive(&offer.payload).unwrap();
    assert_eq!(Access::new(&unimplemented).required_permission(MessageKind::AnnotationUpdate, false), None);

    let all = Grant::VIEW | Grant::INPUT | Grant::ANNOTATE | Grant::PEN | Grant::TOUCH | Grant::TALK_TO_HOST;
    let gate = SessionPermissionGate::new(
        SessionPermissionBinding { session_id: Uuid::nil(), actor_id: "fixture-viewer".into(), target_id: "fixture-host".into() },
        all,
        None,
    );
    let mut receiver = Receiver::new(Access::new(&host));
    assert!(receiver.configure(Some(gate.snapshot()), Grant::VIEW | Grant::ANNOTATE, 1).is_empty());
    let receive = |receiver: &mut Receiver, key, now| {
        assert!(receiver.expire(now).is_empty());
        receiver.receive(&message(key), now)
    };
    let expect = |receiver: &mut Receiver, key, now, effects: &[&str]| {
        assert_eq!(labels(receive(receiver, key, now).unwrap()), effects, "{key}");
    };
    expect(&mut receiver, "penBegin", 0, &[]);
    expect(&mut receiver, "touchBegin", 0, &[]);
    expect(&mut receiver, "start", 0, &[]);
    expect(&mut receiver, "draw", 0, &["draw"]);
    expect(&mut receiver, "drawFast", 1, &[]);
    expect(&mut receiver, "clear", 2, &["clear"]);
    expect(&mut receiver, "clear", 3, &[]);
    expect(&mut receiver, "draw", 30, &[]);
    assert!(receiver.configure(Some(gate.snapshot()), all, 2).is_empty());
    expect(&mut receiver, "oldCanvas", 31, &[]);
    assert!(receive(&mut receiver, "badPoint", 32).is_err());
    assert!(receive(&mut receiver, "tooMany", 32).is_err());
    assert!(receiver.configure(Some(gate.snapshot()), all, 1).is_empty());
    expect(&mut receiver, "penBegin", 40, &["pen:1"]);
    expect(&mut receiver, "touchBegin", 40, &["touch:2"]);
    expect(&mut receiver, "touchUpdate", 50, &["touch:1"]);
    expect(&mut receiver, "touchEnd", 51, &["touch:0"]);
    assert_eq!(labels(receiver.expire(340)), ["pen:0"]);
    expect(&mut receiver, "penUpdate", 341, &[]);
    expect(&mut receiver, "penAgain", 342, &["pen:1"]);
    expect(&mut receiver, "penEnd", 343, &["pen:0"]);
    expect(&mut receiver, "start", 350, &["start:1"]);
    expect(&mut receiver, "frame", 351, &["play:1"]);
    expect(&mut receiver, "frame", 369, &[]);
    expect(&mut receiver, "stop", 370, &["stop"]);
    expect(&mut receiver, "lateFrame", 371, &[]);
    expect(&mut receiver, "start", 372, &[]);
    expect(&mut receiver, "newStart", 410, &["start:2"]);
    expect(&mut receiver, "stop", 411, &[]);
    expect(&mut receiver, "newFrame", 412, &["play:1"]);
    gate.set_grant(Grant::TALK_TO_HOST, false);
    assert_eq!(labels(receiver.configure(Some(gate.snapshot()), all, 1)), ["stop"]);
    expect(&mut receiver, "newFrame", 500, &[]);
    expect(&mut receiver, "staleRevision", 501, &[]);
    expect(&mut receiver, "newRevision", 502, &["pen:1"]);
    assert_eq!(labels(receiver.configure(None, Grant::default(), 0)), ["pen:0"]);

    let mut reverse_caps = SessionCapabilities::viewer(true, FEATURES);
    reverse_caps.receive(&response.payload).unwrap();
    let reverse_access = Access::new(&reverse_caps);
    let voice = Grant::VIEW | Grant::TALK_TO_VIEWER;
    assert_eq!(reverse_access.required_permission(MessageKind::TalkFrame, false), Some(voice));
    let mut reverse = Receiver::new(reverse_access);
    let reverse_gate = SessionPermissionGate::new(
        SessionPermissionBinding { session_id: Uuid::nil(), actor_id: "fixture-viewer".into(), target_id: "fixture-host".into() },
        voice,
        None,
    );
    reverse.configure(Some(reverse_gate.snapshot()), all | voice, 1);
    expect(&mut reverse, "penBegin", 0, &[]);
    expect(&mut reverse, "start", 0, &["start:1"]);
    expect(&mut reverse, "frame", 1, &["play:1"]);
    assert_eq!(labels(reverse.expire(751)), ["stop"]);
    expect(&mut reverse, "lateFrame", 752, &[]);
    expect(&mut reverse, "newStart", 800, &["start:2"]);
    reverse_gate.set_grant(Grant::ANNOTATE, true);
    assert!(reverse.configure(Some(reverse_gate.snapshot()), voice, 1).is_empty());
    expect(&mut reverse, "newFrame", 801, &[]);
    let mut stop = message("stop");
    stop.payload = br#"{"revision":1,"epoch":2,"action":"stop"}"#.to_vec();
    assert_eq!(labels(reverse.receive(&stop, 802).unwrap()), ["stop"]);
}

fn labels(effects: Vec<Effect>) -> Vec<String> {
    effects
        .into_iter()
        .map(|effect| match effect {
            Effect::Draw(_) => "draw".to_owned(),
            Effect::Clear => "clear".to_owned(),
            Effect::Contacts(surface, points) => format!("{surface:?}:{}", points.len()).to_ascii_lowercase(),
            Effect::StartTalk(epoch) => format!("start:{epoch}"),
            Effect::Play(packet) => {
                assert!(packet.has_session_duration());
                format!("play:{}", packet.sequence())
            }
            Effect::StopTalk => "stop".to_owned(),
        })
        .collect()
}

#[test]
fn collaboration_interop() {
    let samples = fixtures();
    check(samples.clone());
    let committed = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../protocol/fixtures/rwp-33");
    let directory = std::env::var_os("RWP33_FIXTURES").map_or(committed, PathBuf::from);
    if std::env::var_os("RWP33_EMIT").is_some() {
        std::fs::write(directory.join("rust.json"), serde_json::to_vec(&samples).unwrap()).unwrap();
    } else {
        let foreign = std::fs::read(directory.join("swift.json")).unwrap();
        check(serde_json::from_slice(&foreign).unwrap());
        println!("Rust accepted Swift frames and passed collaboration lifecycle checks");
    }
}

#[test]
fn video_canvas_state_preserves_legacy_json_and_binds_exact_media_epochs() {
    use quietdesk_core::media::MediaStreamId;
    use quietdesk_core::messages::VideoStreamState;
    use serde_json::{Value, json};

    let legacy = json!({ "settings": {"longestEdge": 1920, "framesPerSecond": 30, "megabits": 8}, "width": 1920, "height": 1080 });
    let legacy_state: VideoStreamState = serde_json::from_value(legacy.clone()).unwrap();
    assert_eq!(serde_json::to_value(legacy_state).unwrap(), legacy);
    let mut bound = legacy;
    bound["canvasGeneration"] = json!(42);
    bound["canvasBinding"] = json!({"sessionID": "168B7134-4B82-4F10-A3B8-5066A2CD9667", "transportEpoch": 2, "codecEpoch": 3});
    let state: VideoStreamState = serde_json::from_value(bound.clone()).unwrap();
    state.validate().unwrap();
    assert_eq!(state.canvas_generation.unwrap().get(), 42);
    assert_eq!(
        state.canvas_binding.unwrap(),
        MediaStreamId { session_id: "168b7134-4b82-4f10-a3b8-5066a2cd9667".parse().unwrap(), transport_epoch: 2, codec_epoch: 3 }
    );
    assert_eq!(serde_json::from_value::<VideoStreamState>(serde_json::to_value(state).unwrap()).unwrap(), state);
    if let Some(directory) = std::env::var_os("RWP33_FIXTURES").map(PathBuf::from) {
        if std::env::var_os("RWP33_EMIT").is_some() {
            std::fs::write(directory.join("rust-canvas.json"), serde_json::to_vec(&state).unwrap()).unwrap();
        } else {
            let foreign = std::fs::read(directory.join("swift-canvas.json")).unwrap();
            let foreign: VideoStreamState = serde_json::from_slice(&foreign).unwrap();
            foreign.validate().unwrap();
            assert_eq!(foreign.canvas_generation, state.canvas_generation);
            assert_eq!(foreign.canvas_binding, state.canvas_binding);
        }
    }
    bound["canvasGeneration"] = json!(0);
    assert!(serde_json::from_value::<VideoStreamState>(bound.clone()).is_err());
    bound["canvasGeneration"] = Value::Null;
    assert!(serde_json::from_value::<VideoStreamState>(bound).unwrap().validate().is_err());
}

#[tokio::test]
async fn mac_collaboration_over_tls_when_requested() {
    use quietdesk_core::pairing::PairingKey;
    use quietdesk_core::peer::{self, PeerConfig, PeerEvent};
    use quietdesk_core::session_permissions::SessionPermissionMirror;
    use quietdesk_core::tls;
    use std::time::Duration;

    let Some(port) = std::env::var_os("RWP34_TLS_PORT") else { return };
    let port = port.to_str().unwrap().parse().unwrap();
    tokio::time::timeout(Duration::from_secs(8), async {
        let stream = tls::connect("127.0.0.1", port, &PairingKey::from_bytes([0x23; 32])).await.unwrap();
        let (peer, mut incoming) = peer::spawn(stream, PeerConfig::default());
        let mut capabilities = SessionCapabilities::viewer(true, FEATURES);
        peer.send(&capabilities.initial_offer().unwrap()).unwrap();
        let mut mirror = SessionPermissionMirror::default();
        let grants = Grant::VIEW | Grant::ANNOTATE | Grant::TALK_TO_HOST;
        let snapshot = loop {
            match incoming.recv().await.unwrap() {
                PeerEvent::Message(message) if message.kind == MessageKind::CapabilityOffer => {
                    capabilities.receive(&message.payload).unwrap();
                }
                PeerEvent::Message(message) if message.kind == MessageKind::SessionPermissions => {
                    mirror.receive(&message, &capabilities).unwrap();
                    let snapshot = mirror.snapshot().unwrap();
                    if snapshot.permissions().contains(grants) {
                        assert!(!snapshot.permissions().contains(Grant::INPUT));
                        break snapshot;
                    }
                }
                PeerEvent::Closed(error) => panic!("{error}"),
                _ => {}
            }
        };
        let mut receiver = Receiver::new(Access::new(&capabilities));
        receiver.configure(Some(snapshot), grants, 1);
        let penless = Point { id: 0, x: 2500, y: 7500, pressure: None, tilt_x: None, tilt_y: None };
        let annotation = |sequence, action, points| {
            Packet::Surface(Surface::Annotation, SurfaceUpdate { revision: snapshot.revision, sequence, canvas: 1, action, points }).message().unwrap()
        };
        peer.send(&annotation(1, SurfaceAction::Points, vec![penless])).unwrap();
        loop {
            match incoming.recv().await.unwrap() {
                PeerEvent::Message(message) if message.kind == MessageKind::AnnotationUpdate => {
                    let effects = receiver.receive(&message, 1).unwrap();
                    assert!(matches!(&effects[..], [Effect::Draw(points)] if points[0].x == 4321));
                    break;
                }
                PeerEvent::Closed(error) => panic!("{error}"),
                _ => {}
            }
        }
        peer.send(&annotation(2, SurfaceAction::Clear, vec![])).unwrap();
        let control = |action| Packet::TalkControl(TalkControl { revision: snapshot.revision, epoch: 1, action }).message().unwrap();
        peer.send(&control(TalkAction::Start)).unwrap();
        for sequence in 1_u64..=3 {
            let mut raw = vec![1, 0, 2, 0];
            raw.extend(1_u32.to_be_bytes());
            raw.extend(sequence.to_be_bytes());
            raw.extend([0xfc, 0xff, 0xfe]);
            let frame = Packet::TalkFrame { revision: snapshot.revision, packet: AudioPacket::read(&raw).unwrap() }.message().unwrap();
            peer.send(&frame).unwrap();
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        peer.send(&control(TalkAction::Stop)).unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
    })
    .await
    .unwrap();
}
