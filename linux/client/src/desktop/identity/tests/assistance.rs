use super::*;
use quietdesk_core::{
    temporary_assistance::AssistHostRoute,
    wire::{Message, read_message},
};
use quietdesk_desktop_native::assistance::*;
use quietdesk_workspace_protocol::rpc::{AssistRequest, AssistStep};

#[tokio::test]
#[ignore = "requires disposable Go accounts and a private TLS relay"]
async fn isolated_temporary_assistance() {
    let root = std::path::PathBuf::from(std::env::var("QUIETDESK_ISOLATED_ID").unwrap());
    let data: Value =
        serde_json::from_slice(&fs::read(root.join("fixture.json")).unwrap()).unwrap();
    assert!(
        data["origin"]
            .as_str()
            .unwrap()
            .starts_with("https://127.0.0.1:")
    );
    timeout(Duration::from_secs(60), async {
        let tech = login(&root, "viewer", &data).await;
        let host = login(&root, "host", &data).await;
        let state = call(&tech, "account.state", json!({}));
        assert!(state["server"]["features"]["temporaryAssist"] == true);
        let account = || Account {
            bridge: tech.clone(),
            account: state["account"]["id"].as_str().unwrap().parse().unwrap(),
            device: state["device"]["uuid"].as_str().unwrap().parse().unwrap(),
            server: state["server"]["url"].as_str().unwrap().into(),
            generation: state["directoryEpoch"].as_u64().unwrap(),
        };
        for camera in [false, true] {
            let mut desk = Controller::default();
            let handle = call(&host, "assist.guest.open", json!({}));
            let request = |payload: Value| {
                call(
                    &host,
                    "assist.guest.request",
                    json!({"handle":handle["handle"],"request":payload}),
                )
            };
            let create = call(&host, "assist.invitation.new", json!({}));
            let invitation = request(create.clone());
            let invite = &invitation["invite"];
            assert!(invitation["state"] == "waiting");
            let claim = AssistRequest {
                step: AssistStep::Claim,
                current: None,
                code: Some(create["code"].as_str().unwrap().into()),
            };
            assert!(desk.action(claim, Some(account()), true, true).is_ok());
            loop {
                assert!(matches!(desk.update(true, None), Update::Unchanged));
                if desk.view(true, true, true).status.contains("consent") {
                    break;
                }
                sleep(Duration::from_millis(20)).await;
            }
            let pre = request(json!({"invite":invite,"action":"status"}));
            assert!(pre["handoff"].is_null() && pre["state"] == "confirmation");
            let approved = request(json!({"invite":invite,"action":"decide","decision":"view"}));
            assert!(approved["state"] == "approved");
            let h = request(json!({"invite":invite,"action":"handoff"}));
            let route: AssistHostRoute = serde_json::from_value(h["handoff"].clone()).unwrap();
            let session = route.session;
            let listener = route.register().await.unwrap();
            let endpoint = loop {
                match desk.update(true, None) {
                    Update::Unchanged => sleep(Duration::from_millis(25)).await,
                    Update::Open(ep) => break ep,
                    Update::Stop => panic!("Handoff unavailable"),
                }
            };
            assert_eq!(session, endpoint.session);
            assert!(!endpoint.allow_control);
            let state = Arc::new(std::sync::Mutex::new(crate::desktop::View::new(
                0,
                String::new(),
            )));
            let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
            let native = crate::desktop::session(
                crate::desktop::Destination::Assistance(endpoint),
                &state,
                tx.clone(),
                rx,
                None,
                None,
                None,
            );
            let take = async {
                let mut stream = listener.accept().await.unwrap();
                exercise(&mut stream, camera, session).await;
                let live = state.lock().unwrap().assist;
                assert!(live.is_some_and(|v| v.viewing && !v.control && v.camera == camera));
                if camera {
                    let view = state.lock().unwrap();
                    let frame = view.frame.as_ref().unwrap();
                    assert_eq!((frame.width, frame.height), (16, 12));
                    assert!(frame.pixels[2] > frame.pixels[0]);
                } else {
                    crate::desktop::tests::assert_picture(&state);
                }
                desk.update(true, live);
                let snapshot = desk.view(true, true, true);
                let document = serde_json::to_string(&snapshot).unwrap();
                for secret in [
                    &h["handoff"]["password"],
                    &h["handoff"]["relay"]["ticket"],
                    invite,
                    &create["code"],
                ] {
                    assert!(!document.contains(secret.as_str().unwrap()));
                }
                assert!(snapshot.viewing && !snapshot.control && !snapshot.invitation);
                request(json!({"invite":invite,"action":"close"}));
                loop {
                    if matches!(desk.update(true, live), Update::Stop) {
                        break;
                    }
                    sleep(Duration::from_millis(30)).await;
                }
                assert!(!desk.active());
                let _ = tx.send(quietdesk_core::viewer::ViewerCommand::Disconnect.into());
            };
            let ((), end) = tokio::join!(take, native);
            assert!(!end.unwrap().retryable);
            assert!(state.lock().unwrap().frame.is_none());
            call(&host, "assist.guest.close", handle);
        }
    })
    .await
    .unwrap();
}

use quietdesk_core::tls::SecureStream;

async fn dispatch(stream: &mut SecureStream, message: Message) {
    stream.write_all(&message.framed().unwrap()).await.unwrap();
}
async fn reply(stream: &mut SecureStream, expected: MessageKind) -> Message {
    loop {
        let message = read_message(stream).await.unwrap().unwrap();
        if message.kind == MessageKind::Ping {
            dispatch(stream, Message::new(MessageKind::Pong, message.payload)).await;
        } else {
            assert_eq!(message.kind, expected);
            return message;
        }
    }
}
async fn exercise(stream: &mut SecureStream, camera: bool, session: Uuid) {
    use quietdesk_core::capabilities::{SessionCapabilities, SessionCapability};
    let hello = json!({"version":1,"name":"Test host","width":32,"height":24,"canControl":true,
        "settings":{"megabits":3,"longestEdge":1280,"framesPerSecond":15},"capabilityNegotiationV1":true});
    dispatch(stream, Message::json(MessageKind::Hello, &hello).unwrap()).await;
    let offer = reply(stream, MessageKind::CapabilityOffer).await;
    let mut caps = vec![SessionCapability::SessionPermissions];
    if camera {
        caps.push(SessionCapability::LocalCamera);
    }
    let mut capabilities = SessionCapabilities::host(true, &caps);
    dispatch(
        stream,
        capabilities.receive(&offer.payload).unwrap().unwrap(),
    )
    .await;
    // Neither the hello nor a broad peer snapshot may override "view" from the service.
    dispatch(
        stream,
        Message::json(
            MessageKind::SessionPermissions,
            &json!({"sessionID":session,"revision":1,"grants":3}),
        )
        .unwrap(),
    )
    .await;
    if camera {
        let id = Uuid::new_v4();
        dispatch(
            stream,
            Message::json(
                MessageKind::CameraControl,
                &json!({"action":"started","id":id}),
            )
            .unwrap(),
        )
        .await;
        reply(stream, MessageKind::CameraControl).await;
        let mut bytes = id.as_bytes().to_vec();
        bytes.extend(
            openssl::base64::decode_block(
                include_str!("../../../../../../protocol/fixtures/assist-camera.b64").trim(),
            )
            .unwrap(),
        );
        dispatch(stream, Message::new(MessageKind::CameraJpeg, bytes)).await;
        reply(stream, MessageKind::CameraControl).await;
    } else {
        let video = crate::desktop::tests::red_picture(13).encode().unwrap();
        dispatch(stream, Message::new(MessageKind::Video, video)).await;
        assert_eq!(
            reply(stream, MessageKind::Acknowledgement).await.payload,
            13u32.to_be_bytes()
        );
    }
}
