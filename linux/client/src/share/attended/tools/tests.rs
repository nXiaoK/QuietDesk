use super::*;
use quietdesk_core::{
    capabilities::SessionCapabilities,
    recording_consent::{RecordingConsent, RecordingConsentEvent, RecordingRole},
    session_chat::{SessionChat, SessionChatEvent},
    session_permissions::SessionPermissionMirror,
    session_system_summary::SessionSystemSummaryQuery,
    session_tools::INTERACTIVE_CAPABILITIES,
    tls::SecureStream,
    wire::{Message, MessageKind as Kind, read_message},
};
use std::time::Instant;
use tokio::io::AsyncWriteExt;

async fn send(stream: &mut SecureStream, message: Message) {
    stream.write_all(&message.framed().unwrap()).await.unwrap();
}
async fn next(stream: &mut SecureStream, kind: Kind) -> Message {
    time::timeout(Duration::from_secs(3), async {
        loop {
            let m = read_message(stream).await.unwrap().unwrap();
            if m.kind == kind {
                return m;
            }
            if m.kind == Kind::Video {
                let packet = quietdesk_core::video::VideoPacket::decode(&m.payload).unwrap();
                send(
                    stream,
                    Message::new(
                        Kind::Acknowledgement,
                        packet.sequence.to_be_bytes().to_vec(),
                    ),
                )
                .await
            }
        }
    })
    .await
    .unwrap_or_else(|_| panic!("missing {kind:?}"))
}
fn step(key: &str, action: SessionStep, text: Option<&str>) -> Operation {
    Operation::HostSession(rpc::HostSessionRequest {
        key: key.into(),
        step: action,
        id: None,
        text: text.map(str::to_owned),
        enabled: None,
    })
}
fn toggle(key: &str, grant: HostGrant, enabled: bool) -> Operation {
    Operation::ChangeGrant(rpc::HostGrantRequest {
        key: key.into(),
        grant,
        enabled,
    })
}

pub(in crate::share::attended) async fn tools_check(
    ui: &Attended,
    id: &str,
    stream: &mut SecureStream,
) {
    let mut caps = SessionCapabilities::viewer(true, INTERACTIVE_CAPABILITIES);
    send(stream, caps.initial_offer().unwrap()).await;
    caps.receive(&next(stream, Kind::CapabilityOffer).await.payload)
        .unwrap();
    let mut mirror = SessionPermissionMirror::default();
    mirror
        .receive(&next(stream, Kind::SessionPermissions).await, &caps)
        .unwrap();
    let session = mirror.snapshot().unwrap();
    assert!(!session.permissions().contains(Grant::SCREENSHOT));
    let open = |id: &str| {
        Operation::ChangeViewer(rpc::ViewerChange {
            id: id.into(),
            step: rpc::ViewerStep::Tools,
            expected_owner: None,
        })
    };
    assert!(!ui.change_tools(open("stale")));
    assert!(ui.change_tools(open(id)));
    let panel = || ui.read().tool_panel(true).unwrap();
    let first = panel().key;
    assert!(ui.change_tools(toggle(&first, HostGrant::Screenshot, true)));
    assert!(!ui.change_tools(toggle(&first, HostGrant::Summary, true)));
    mirror
        .receive(&next(stream, Kind::SessionPermissions).await, &caps)
        .unwrap();
    assert!(
        mirror
            .snapshot()
            .unwrap()
            .permissions()
            .contains(Grant::SCREENSHOT)
    );
    assert!(ui.change_tools(toggle(&panel().key, HostGrant::Summary, true)));
    mirror
        .receive(&next(stream, Kind::SessionPermissions).await, &caps)
        .unwrap();
    let mut query = SessionSystemSummaryQuery::new(session.session_id, &caps).unwrap();
    send(
        stream,
        query
            .request(Uuid::new_v4(), Instant::now())
            .unwrap()
            .unwrap(),
    )
    .await;
    let info = query
        .receive(
            &next(stream, Kind::SessionSystemSummaryResult).await,
            Instant::now(),
        )
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(info.os_version.as_deref(), Some("Linux"));
    assert!(info.architecture.is_some() && info.hardware_model.is_none());
    let mut chat = SessionChat::new(session.session_id, &caps).unwrap();
    assert!(ui.change_tools(toggle(&panel().key, HostGrant::Chat, true)));
    let approval = chat
        .receive(&next(stream, Kind::SessionChat).await, Instant::now())
        .unwrap();
    assert_eq!(approval, Some(SessionChatEvent::PeerConsent(true)));
    send(stream, chat.set_consent(true).unwrap()).await;
    send(stream, chat.send("hello", Instant::now()).unwrap().unwrap()).await;
    time::timeout(Duration::from_secs(2), async {
        while panel().messages.is_empty() {
            time::sleep(TICK).await
        }
    })
    .await
    .expect("viewer chat not delivered");
    assert!(panel().chat_ready && panel().messages[0].incoming);
    assert!(ui.change_tools(step(&panel().key, SessionStep::SendChat, Some("accepted"))));
    let event = chat
        .receive(&next(stream, Kind::SessionChat).await, Instant::now())
        .unwrap();
    assert_eq!(event, Some(SessionChatEvent::Text("accepted".into())));
    // The real viewer only offers recording once a picture has been presented.
    // The host must decline a request made during negotiation.
    let picture = next(stream, Kind::Video).await;
    let sequence = quietdesk_core::video::VideoPacket::decode(&picture.payload)
        .unwrap()
        .sequence;
    send(
        stream,
        Message::new(Kind::Acknowledgement, sequence.to_be_bytes().to_vec()),
    )
    .await;
    let mut recording =
        RecordingConsent::new(session.session_id, RecordingRole::Viewer, &caps).unwrap();
    let mut old = String::new();
    for accept in [false, true] {
        send(
            stream,
            recording.request(false, Instant::now()).unwrap().unwrap(),
        )
        .await;
        time::timeout(Duration::from_secs(2), async {
            while !panel().recording_requested {
                time::sleep(TICK).await
            }
        })
        .await
        .expect("recording request not received");
        assert!(!ui.change_tools(step(&old, SessionStep::ApproveRecording, None)));
        old = panel().key;
        assert!(ui.change_tools(step(
            &old,
            if accept {
                SessionStep::ApproveRecording
            } else {
                SessionStep::DenyRecording
            },
            None
        )));
        assert!(!ui.change_tools(step(&old, SessionStep::ApproveRecording, None)));
        let decision = recording
            .receive(&next(stream, Kind::RecordingDecision).await, Instant::now())
            .unwrap();
        assert_eq!(decision, Some(RecordingConsentEvent::Decided(accept)));
    }
    assert!(panel().recording_active);
    assert!(ui.change_tools(step(&panel().key, SessionStep::StopRecording, None)));
    recording
        .receive(&next(stream, Kind::RecordingStop).await, Instant::now())
        .unwrap();
    let last = panel().key;
    assert!(ui.change_tools(step(&last, SessionStep::Back, None)));
    assert!(!ui.change_tools(toggle(&last, HostGrant::Screenshot, true)));
    assert!(ui.read().tool_panel(true).is_none());
    assert!(!ui.read().tools.as_ref().unwrap().reviewing());
}
