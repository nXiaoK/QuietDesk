use quietdesk_core::capabilities::{SessionCapabilities, SessionCapability};
use quietdesk_core::session_permissions::{SessionPermission as Permission, SessionPermissionBinding, SessionPermissionGate, SessionPermissionMirror};
use quietdesk_core::wire::{Message, read_message};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};
use uuid::Uuid;

fn negotiate(local: &[SessionCapability]) -> (SessionCapabilities, SessionCapabilities) {
    let mut host = SessionCapabilities::host(true, local);
    let mut viewer = SessionCapabilities::viewer(true, local);
    let reply = host.receive(&viewer.initial_offer().unwrap().payload).unwrap().unwrap();
    viewer.receive(&reply.payload).unwrap();
    (host, viewer)
}

async fn golden(name: &str, outbound: &Message) -> Message {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../protocol/fixtures/rwp-18");
    let rust = root.join("rust").join(format!("{name}.bin"));
    if std::env::var("QUIETDESK_UPDATE_RWP18").is_ok_and(|names| names.split(',').any(|candidate| candidate == name)) {
        std::fs::write(&rust, outbound.framed().unwrap()).unwrap();
    }
    let rust_bytes = std::fs::read(rust).unwrap();
    let swift_bytes = std::fs::read(root.join("swift").join(format!("{name}.bin"))).unwrap();
    let own = read_message(&mut rust_bytes.as_slice()).await.unwrap().unwrap();
    let foreign = read_message(&mut swift_bytes.as_slice()).await.unwrap().unwrap();
    assert_eq!(own.kind, outbound.kind);
    assert_eq!(foreign.kind, outbound.kind);
    assert_eq!(own.read_json::<serde_json::Value>().unwrap(), outbound.read_json::<serde_json::Value>().unwrap());
    foreign
}

#[tokio::test]
async fn permissions_isolate_subject_and_session_and_cancel_late_work() {
    let (host, viewer) = negotiate(&[SessionCapability::SessionPermissions]);
    let owner =
        SessionPermissionBinding { session_id: "01020304-0506-4708-890a-0b0c0d0e0f10".parse().unwrap(), actor_id: "owner".into(), target_id: "host".into() };
    let guest = SessionPermissionBinding { session_id: Uuid::new_v4(), actor_id: "guest".into(), ..owner.clone() };
    let first = Arc::new(SessionPermissionGate::new(owner.clone(), Permission::VIEW | Permission::INPUT | Permission::FILES_TO_VIEWER, None));
    let second = SessionPermissionGate::new(guest.clone(), Permission::VIEW, None);
    assert!(second.authorize(Permission::VIEW, &owner).is_none());
    assert!(second.authorize(Permission::INPUT, &guest).is_none());
    let mut wrong_target = owner.clone();
    wrong_target.target_id = "other".into();
    assert!(first.authorize(Permission::VIEW, &wrong_target).is_none());
    let stale = first.authorize(Permission::INPUT, &owner).unwrap();
    let replacement = SessionPermissionGate::new(owner.clone(), Permission::VIEW | Permission::INPUT, None);
    assert!(replacement.perform(&stale, Permission::INPUT, || ()).is_none());
    let wrong_actor = SessionPermissionBinding { actor_id: "guest".into(), ..owner.clone() };
    assert!(first.authorize(Permission::INPUT, &wrong_actor).is_none());
    assert!(first.snapshot().message(&viewer).unwrap().is_none());
    let snapshot = golden("sessionPermissions", &first.snapshot().message(&host).unwrap().unwrap()).await;
    let mut mirror = SessionPermissionMirror::default();
    assert!(mirror.receive(&snapshot, &host).is_err());
    mirror.receive(&snapshot, &viewer).unwrap();
    assert_eq!(mirror.snapshot(), Some(first.snapshot()));
    assert!(first.snapshot().message(&SessionCapabilities::host(false, &[])).unwrap().is_none());
    let revoker = Arc::clone(&first);
    std::thread::spawn(move || revoker.replace(Permission::VIEW)).join().unwrap();
    assert!(first.perform(&stale, Permission::INPUT, || panic!("stale input executed")).is_none());
    let removed = mirror.receive(&first.snapshot().message(&host).unwrap().unwrap(), &viewer).unwrap();
    assert_eq!(removed, Permission::INPUT | Permission::FILES_TO_VIEWER);
    assert!(mirror.receive(&snapshot, &viewer).is_err());
    first.replace(Permission::VIEW | Permission::INPUT);
    assert!(first.perform(&stale, Permission::INPUT, || ()).is_none());
    let current = first.authorize(Permission::INPUT, &owner).unwrap();
    assert_eq!(first.perform(&current, Permission::INPUT, || "performed"), Some("performed"));
    assert!(first.perform(&current, Permission::FILES_TO_VIEWER, || ()).is_none());
    first.end();
    assert!(first.perform(&current, Permission::INPUT, || ()).is_none());
    assert!(second.authorize(Permission::VIEW, &guest).is_some());
    second.replace(Permission::VIEW | Permission::CLIPBOARD_TO_HOST | Permission::FILES_TO_VIEWER);
    let queued_chunk = second.authorize(Permission::FILES_TO_VIEWER, &guest).unwrap();
    assert!(second.authorize(Permission::FILES_TO_HOST, &guest).is_none());
    assert!(second.authorize(Permission::CLIPBOARD_TO_VIEWER, &guest).is_none());
    second.replace(Permission::VIEW | Permission::CLIPBOARD_TO_HOST);
    assert!(second.perform(&queued_chunk, Permission::FILES_TO_VIEWER, || ()).is_none());
    let permitted_text = second.authorize(Permission::CLIPBOARD_TO_HOST, &guest).unwrap();
    assert!(second.perform(&permitted_text, Permission::CLIPBOARD_TO_HOST, || ()).is_some());
    let expired = SessionPermissionGate::new(guest.clone(), Permission::VIEW, Some(Instant::now() - Duration::from_secs(1)));
    assert!(expired.authorize(Permission::VIEW, &guest).is_none());
}

#[tokio::test]
async fn chat_requires_current_bilateral_consent_and_deduplicates_on_resume() {
    use quietdesk_core::session_chat::{SessionChat, SessionChatEvent};
    let (host_caps, viewer_caps) = negotiate(&[SessionCapability::SessionPermissions, SessionCapability::TextChat]);
    let id = "01020304-0506-4708-890a-0b0c0d0e0f10".parse().unwrap();
    let mut host = SessionChat::new(id, &host_caps).unwrap();
    let mut viewer = SessionChat::new(id, &viewer_caps).unwrap();
    let now = Instant::now();
    let viewer_consent = viewer.set_consent(true).unwrap();
    assert!(viewer.send("premature", now).unwrap().is_none());
    host.receive(&viewer_consent, now).unwrap();
    viewer.receive(&host.set_consent(true).unwrap(), now).unwrap();
    assert!(viewer.send(&"雪".repeat(342), now).is_err());
    let first = viewer.send("SYNTHETIC 双向", now).unwrap().unwrap();
    let foreign = golden("textChat", &first).await;
    assert_eq!(host.receive(&foreign, now).unwrap(), Some(SessionChatEvent::Text("SYNTHETIC 双向".into())));
    assert!(viewer.send("rate", now).unwrap().is_none());
    let burst = viewer.send("burst", now + Duration::from_millis(100)).unwrap().unwrap();
    assert_eq!(host.receive(&burst, now + Duration::from_millis(5)).unwrap(), None);
    let late = viewer.send("late", now + Duration::from_secs(1)).unwrap().unwrap();
    viewer.receive(&host.set_consent(false).unwrap(), now).unwrap();
    host.set_consent(true).unwrap();
    assert_eq!(host.receive(&late, now + Duration::from_secs(1)).unwrap(), None);
    viewer.reset_consent();
    host.reset_consent();
    host.receive(&viewer.set_consent(true).unwrap(), now).unwrap();
    viewer.receive(&host.set_consent(true).unwrap(), now).unwrap();
    assert_eq!(host.receive(&first, now + Duration::from_secs(2)).unwrap(), None);
    let oversized = Message::new(first.kind, vec![b' '; quietdesk_core::wire::MAXIMUM_CONTROL_BYTES + 1]);
    assert!(host.receive(&oversized, now).is_err());
}

#[tokio::test]
async fn recording_denial_and_withdrawal_skip_the_writer() {
    use quietdesk_core::recording_consent::{RecordingConsent, RecordingConsentEvent as Event, RecordingRole};
    let (host_caps, viewer_caps) = negotiate(&[SessionCapability::SessionPermissions, SessionCapability::RecordingConsent]);
    let id = "01020304-0506-4708-890a-0b0c0d0e0f10".parse().unwrap();
    let mut host = RecordingConsent::new(id, RecordingRole::Host, &host_caps).unwrap();
    let mut viewer = RecordingConsent::new(id, RecordingRole::Viewer, &viewer_caps).unwrap();
    let now = Instant::now();
    let request = golden("recordingConsent", &viewer.request(false, now).unwrap().unwrap()).await;
    let Some(Event::Requested { ticket: denied, remote_audio: false }) = host.receive(&request, now).unwrap() else {
        panic!("expected video-only request");
    };
    let mut bytes = 0;
    macro_rules! sample {
        ($ticket:expr, $audio:expr) => {
            if let Some(ticket) = $ticket {
                viewer.write_sample(ticket, $audio, || bytes += 4);
            }
        };
    }
    sample!(viewer.ticket(), false);
    let denial = golden("recordingDecision", &host.decide(denied, false, now).unwrap().unwrap()).await;
    assert_eq!(viewer.receive(&denial, now).unwrap(), Some(Event::Decided(false)));
    sample!(viewer.ticket(), false);
    assert_eq!(bytes, 0);
    let Some(Event::Requested { ticket: next, .. }) = host.receive(&viewer.request(false, now).unwrap().unwrap(), now).unwrap() else {
        panic!("expected second request");
    };
    assert!(host.decide(denied, true, now).unwrap().is_none());
    let approval = host.decide(next, true, now).unwrap().unwrap();
    viewer.receive(&approval, now).unwrap();
    let old_ticket = viewer.ticket();
    sample!(old_ticket, false);
    sample!(old_ticket, true);
    assert_eq!(bytes, 4);
    let stop = golden("recordingStop", &host.stop().unwrap().unwrap()).await;
    assert_eq!(viewer.receive(&stop, now).unwrap(), Some(Event::Stopped));
    sample!(old_ticket, false);
    assert_eq!(bytes, 4);
    assert_eq!(viewer.receive(&approval, now).unwrap(), None);

    let Some(Event::Requested { ticket: third, .. }) = host.receive(&viewer.request(false, now).unwrap().unwrap(), now).unwrap() else {
        panic!("expected third request");
    };
    viewer.receive(&host.decide(third, true, now).unwrap().unwrap(), now).unwrap();
    sample!(old_ticket, false);
    sample!(viewer.ticket(), false);
    assert_eq!(bytes, 8);
    host.receive(&viewer.stop().unwrap().unwrap(), now).unwrap();
    let Some(Event::Requested { ticket: expiring, .. }) = host.receive(&viewer.request(false, now).unwrap().unwrap(), now).unwrap() else {
        panic!("expected pending request");
    };
    assert!(host.decide(expiring, true, now + Duration::from_secs(30)).unwrap().is_none());
    let in_flight = host.decide(expiring, true, now + Duration::from_secs(29)).unwrap().unwrap();
    assert_eq!(viewer.receive(&in_flight, now + Duration::from_secs(30)).unwrap(), None);
    assert!(viewer.ticket().is_none());
    let timeout_stop = viewer.expire(now + Duration::from_secs(30)).unwrap().unwrap();
    assert_eq!(host.receive(&timeout_stop, now + Duration::from_secs(31)).unwrap(), Some(Event::Stopped));
}

#[tokio::test]
async fn system_summary_preserves_partial_results_and_rejects_stale_replies() {
    use quietdesk_core::session_system_summary::{SessionSummaryFailure, SessionSystemSummary, SessionSystemSummaryQuery, SessionSystemSummaryRequest};
    let (host, viewer) = negotiate(&[SessionCapability::SessionPermissions, SessionCapability::SystemSummary]);
    let session_id = "01020304-0506-4708-890a-0b0c0d0e0f10".parse().unwrap();
    let id = "11020304-0506-4708-890a-0b0c0d0e0f10".parse().unwrap();
    let now = Instant::now();
    let mut query = SessionSystemSummaryQuery::new(session_id, &viewer).unwrap();
    let request = golden("systemSummary", &query.request(id, now).unwrap().unwrap()).await;
    assert!(query.request(Uuid::new_v4(), now).unwrap().is_none());
    let received = SessionSystemSummaryRequest::receive(&request, session_id, &host).unwrap();
    let summary = SessionSystemSummary { architecture: Some("arm64".into()), logical_processors: Some(8), ..Default::default() };
    let reply = golden("systemSummaryResult", &received.reply(Ok(summary.clone())).unwrap()).await;
    assert_eq!(query.receive(&reply, now).unwrap(), Some(Ok(summary.clone())));
    assert_eq!(query.receive(&reply, now).unwrap(), None);
    let request = query.request(Uuid::new_v4(), now).unwrap().unwrap();
    let received = SessionSystemSummaryRequest::receive(&request, session_id, &host).unwrap();
    assert_eq!(query.receive(&received.reply(Err(SessionSummaryFailure::Denied)).unwrap(), now).unwrap(), Some(Err(SessionSummaryFailure::Denied)));
    let request = query.request(Uuid::new_v4(), now).unwrap().unwrap();
    let received = SessionSystemSummaryRequest::receive(&request, session_id, &host).unwrap();
    assert_eq!(query.receive(&received.reply(Ok(summary)).unwrap(), now + Duration::from_secs(10)).unwrap(), None);
}

#[tokio::test]
async fn settings_preserve_custom_values_with_an_optional_preset_tag() {
    use quietdesk_core::messages::{StreamSettings, StreamSettingsRequest};
    use quietdesk_core::wire::MessageKind;
    let (host, viewer) = negotiate(&[SessionCapability::QualityPreset]);
    let legacy = SessionCapabilities::viewer(false, &[]);
    let custom = StreamSettings { longest_edge: 1920, frames_per_second: 30, megabits: 8 };
    let mut request = StreamSettingsRequest::new(custom);
    request.id = "01020304-0506-4708-890a-0b0c0d0e0f10".parse().unwrap();
    request.set_preset_id(Some("clearOffice"), &legacy);
    let legacy_message = Message::json(MessageKind::StreamSettingsRequest, &request).unwrap();
    assert!(legacy_message.read_json::<serde_json::Value>().unwrap().get("presetID").is_none());
    request.set_preset_id(Some("clearOffice"), &viewer);
    let foreign = golden("qualityPreset", &Message::json(MessageKind::StreamSettingsRequest, &request).unwrap()).await;
    let decoded: StreamSettingsRequest = foreign.read_json().unwrap();
    decoded.settings.validate_control_values().unwrap();
    assert_eq!(decoded.negotiated_preset_id(&host), Some("clearOffice"));
    assert_eq!(decoded.negotiated_preset_id(&legacy), None);
    assert_eq!(decoded.settings, custom);
}

#[tokio::test]
async fn power_outcome_reuses_the_action_and_preserves_legacy_failures() {
    use quietdesk_core::messages::{DesktopActionRequest, DesktopActionResult, DesktopPowerOutcome, RemoteDesktopAction};
    use quietdesk_core::wire::MessageKind;
    let (host, viewer) = negotiate(&[SessionCapability::PowerActionOutcome]);
    let legacy = SessionCapabilities::host(false, &[]);
    let request = DesktopActionRequest { id: "01020304-0506-4708-890a-0b0c0d0e0f10".parse().unwrap(), action: RemoteDesktopAction::RestartSystem };
    let binding = SessionPermissionBinding { session_id: request.id, actor_id: "guest".into(), target_id: "host".into() };
    let gate = SessionPermissionGate::new(binding.clone(), Permission::VIEW | Permission::POWER, None);
    assert!(gate.authorize(request.action.required_session_permissions(), &binding).is_none());
    let denial = DesktopActionResult::for_power_action(&request, DesktopPowerOutcome::Denied, Some("SYNTHETIC denied".into()), &host);
    let foreign = golden("powerActionOutcome", &Message::json(MessageKind::DesktopActionResult, &denial).unwrap()).await;
    let result: DesktopActionResult = foreign.read_json().unwrap();
    assert_eq!(result.negotiated_power_outcome(&request, &viewer), Some(DesktopPowerOutcome::Denied));
    let other = DesktopActionRequest { id: Uuid::new_v4(), ..request.clone() };
    assert_eq!(result.negotiated_power_outcome(&other, &viewer), None);
    let uncertain = DesktopActionResult::for_power_action(&request, DesktopPowerOutcome::Unconfirmed, None, &legacy);
    let legacy_message = Message::json(MessageKind::DesktopActionResult, &uncertain).unwrap();
    assert!(legacy_message.read_json::<serde_json::Value>().unwrap().get("powerOutcome").is_none());
    assert!(uncertain.error.is_some());
    let partial = DesktopActionResult::for_power_action(&request, DesktopPowerOutcome::Submitted, Some("SYNTHETIC incomplete".into()), &host);
    assert_eq!(partial.error.as_deref(), Some("SYNTHETIC incomplete"));
    assert_eq!(partial.negotiated_power_outcome(&request, &viewer), Some(DesktopPowerOutcome::Unconfirmed));
}
