use super::*;
use crate::messages::InputKind;
use crate::peer::{self, PeerConfig};
use crate::video::EncodedFrame;
use serde_json::json;
use tokio::time::timeout;

struct Output {
    pictures: usize,
    camera: usize,
    events: mpsc::UnboundedSender<(bool, bool, bool)>,
    receipt: mpsc::UnboundedSender<DecodeReceipt>,
}
impl ViewerPlatform for Output {
    fn event(&mut self, event: ViewerEvent) {
        if let ViewerEvent::Connected { device_id, session_lock, remote_audio, clipboard_sync, desktop_actions, .. } = event {
            assert!(device_id.is_none() && !session_lock && !remote_audio && !clipboard_sync && !desktop_actions);
        }
    }
    fn video(&mut self, packet: VideoPacket) -> Result<()> {
        self.pictures += 1;
        self.receipt.send(DecodeReceipt::Legacy(packet.sequence)).unwrap();
        Ok(())
    }
    fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
        panic!("no media extension")
    }
}
impl Platform for Output {
    fn assistance_state(&mut self, viewing: bool, control: bool, camera: bool) {
        self.events.send((viewing, control, camera)).unwrap();
    }
    fn camera(&mut self, _: &[u8], size: (u16, u16)) -> Result<()> {
        assert_eq!(size, (16, 12));
        self.camera += 1;
        Ok(())
    }
}
async fn next(rx: &mut mpsc::Receiver<PeerEvent>) -> Message {
    loop {
        match rx.recv().await.unwrap() {
            PeerEvent::Message(m) => return m,
            PeerEvent::RoundTrip(_) => {}
            _ => panic!("early end"),
        }
    }
}
fn jpeg() -> Vec<u8> {
    // Synthetic one-component JPEG header exercises only the dimension
    // guard. The platform decoders have separate, complete image tests.
    vec![255, 216, 255, 192, 0, 11, 8, 0, 12, 0, 16, 1, 1, 0x11, 0, 255, 218, 0, 2, 255, 217]
}
#[test]
fn rejects_overlarge_truncated_and_repeated_frame_headers() {
    let mut bytes = jpeg();
    assert_eq!(jpeg_size(&bytes), Some((16, 12)));
    assert!(jpeg_size(&bytes[0..9]).is_none());
    bytes[9] = 3;
    assert!(jpeg_size(&bytes).is_none());
    bytes = jpeg();
    bytes.splice(15..15, jpeg()[2..15].iter().copied());
    assert!(jpeg_size(&bytes).is_none());
    assert!(jpeg_size(&[255, 216, 255, 224, 0, 0, 255, 217]).is_none());
}

async fn exercise(control: bool, camera: bool, foreign: bool) {
    let (left, right) = tokio::io::duplex(8192);
    let (host, mut requests) = peer::spawn(left, PeerConfig::default());
    let (peer, incoming) = peer::spawn(right, PeerConfig::default());
    let (input, commands) = mpsc::unbounded_channel();
    let (receipt, receipts) = mpsc::unbounded_channel();
    let (events, mut state) = mpsc::unbounded_channel();
    let session = Uuid::new_v4();
    let settings = StreamSettings::new(1280, 15, 3);
    let mut output = Output { pictures: 0, camera: 0, events, receipt };
    let scope = Scope { session, allow_control: control };
    let viewer = run(scope, Attempt::new(settings, commands), peer, incoming, &mut output, receipts);
    let remote = async {
        let hello = json!({"version":1,"name":"synthetic","width":640,"height":480,"settings":settings,
            "canControl":true,"clipboardSync":true,"remoteAudioV1":true,"deviceID":Uuid::new_v4(),"capabilityNegotiationV1":true});
        let send = |m: &Message| host.send(m).unwrap();
        send(&Message::json(MessageKind::Hello, &hello).unwrap());
        let offer = next(&mut requests).await;
        let mut caps = vec![SessionCapability::SessionPermissions];
        if camera {
            caps.push(SessionCapability::LocalCamera);
        }
        let mut caps = SessionCapabilities::host(true, &caps);
        send(&caps.receive(&offer.payload).unwrap().unwrap());
        let picture = VideoPacket::h264(7, EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![103], pps: vec![104], avcc: vec![0, 0, 0, 1, 101] });
        let video = Message::new(MessageKind::Video, picture.encode().unwrap());
        send(&video);
        let permissions = |revision: u64, grants: u32| {
            let id = if foreign { Uuid::new_v4() } else { session };
            send(&Message::json(MessageKind::SessionPermissions, &json!({"sessionID":id,"revision":revision,"grants":grants})).unwrap())
        };
        permissions(1, 3);
        if foreign {
            assert_eq!(state.recv().await, Some((false, false, false)));
            return;
        }
        let authorized = control && !camera;
        assert_eq!(state.recv().await, Some((false, authorized, camera)));
        send(&video);
        if camera {
            let source = Uuid::new_v4();
            send(&Message::json(MessageKind::CameraControl, &json!({"action":"started","id":source})).unwrap());
            assert_eq!(next(&mut requests).await.kind, MessageKind::CameraControl);
            for id in [Uuid::new_v4(), source] {
                let mut payload = id.as_bytes().to_vec();
                payload.extend(jpeg());
                send(&Message::new(MessageKind::CameraJpeg, payload));
            }
            assert_eq!(next(&mut requests).await.kind, MessageKind::CameraControl);
        } else {
            assert_eq!(next(&mut requests).await.kind, MessageKind::Acknowledgement);
        }
        assert_eq!(state.recv().await, Some((true, authorized, camera)));
        input.send(ViewerCommand::SendClipboard("must not cross".into())).unwrap();
        input.send(ViewerCommand::Input(RemoteInput::new(InputKind::Down))).unwrap();
        if authorized {
            assert_eq!(next(&mut requests).await.kind, MessageKind::Input);
        } else {
            assert!(timeout(Duration::from_millis(60), next(&mut requests)).await.is_err());
        }
        permissions(2, 1);
        if authorized {
            assert_eq!(next(&mut requests).await.kind, MessageKind::ReleaseInput);
        }
        assert_eq!(state.recv().await, Some((true, false, camera)));
        input.send(ViewerCommand::Input(RemoteInput::new(InputKind::Down))).unwrap();
        assert!(timeout(Duration::from_millis(60), next(&mut requests)).await.is_err());
        permissions(3, 0);
        assert_eq!(state.recv().await, Some((false, false, false)));
    };
    let (end, ()) = timeout(Duration::from_secs(4), async { tokio::join!(viewer, remote) }).await.unwrap();
    assert!(!end.retryable && end.host_ended);
    assert_eq!(output.pictures, usize::from(!foreign && !camera));
    assert_eq!(output.camera, usize::from(!foreign && camera));
}
#[tokio::test]
async fn requires_both_the_invitation_and_the_matching_live_permission() {
    for (control, camera, foreign) in [(true, false, true), (true, false, false), (false, false, false), (true, true, false)] {
        exercise(control, camera, foreign).await;
    }
}
