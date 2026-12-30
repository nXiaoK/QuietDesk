use super::*;
use crate::wire::{Message, MessageKind};
use ViewerPhase::*;

const CAPS: &[SessionCapability] = &[SessionCapability::SessionPermissions, SessionCapability::DesktopTransitionV1];

fn agreed(caps: &[SessionCapability]) -> SessionCapabilities {
    let mut host = SessionCapabilities::host(true, CAPS);
    let mut viewer = SessionCapabilities::viewer(true, caps);
    let offer = viewer.initial_offer().unwrap();
    let reply = host.receive(&offer.payload).unwrap().unwrap();
    viewer.receive(&reply.payload).unwrap();
    viewer
}

fn viewer(session_id: Uuid) -> ViewerHandoff {
    ViewerHandoff::new(&agreed(CAPS), session_id, Instant::now() + Duration::from_secs(60), Duration::from_secs(15)).unwrap()
}

fn snapshot(id: Uuid, revision: u64, grants: u32) -> Message {
    Message::json(MessageKind::SessionPermissions, &serde_json::json!({"sessionID":id, "revision":revision, "grants":grants})).unwrap()
}

fn open() -> (Handoff, LocalLease, MediaFrameHeader, ViewerHandoff, Message) {
    let (mut session, lease, frame) = setup();
    let start = session.state().stamp;
    let mut display = viewer(start.session_id);
    assert_eq!(display.receive(&snapshot(start.session_id, 1, 0)).unwrap(), AwaitingSource(1));
    assert!(session.request_confirmation().is_none());
    assert!(session.attach(start, lease, frame.stream));
    let stamp = session.state().stamp;
    assert_eq!(display.receive(&snapshot(stamp.session_id, 2, 1)).unwrap(), ViewOnly(stamp));
    let ticket = session.enqueue(stamp, Action::Frame(frame)).unwrap();
    assert!(session.perform(ticket, || Ok(lease), |_| true));
    assert!(session.request_confirmation().is_none());
    assert!(session.committed(stamp, frame));
    let request = session.request_confirmation().unwrap();
    assert!(session.request_confirmation().is_none());
    (session, lease, frame, display, request)
}

fn confirm(viewer: &mut ViewerHandoff, request: &Message, frame: MediaFrameHeader) -> Message {
    let ViewOnly(stamp) = viewer.phase() else { panic!() };
    assert!(viewer.committed(stamp, frame));
    let Confirm(work) = viewer.receive(request).unwrap() else { panic!() };
    assert_eq!(work.stamp(), stamp);
    assert!(viewer.completed(work, DisplayChange::Clear).is_none());
    assert!(viewer.completed(work, DisplayChange::Present(MediaFrameHeader { is_idr: false, ..frame })).is_none());
    let reply = viewer.completed(work, DisplayChange::Present(frame)).unwrap();
    assert!(viewer.completed(work, DisplayChange::Present(frame)).is_none());
    assert!(!viewer.allows_input(stamp, frame.stream));
    reply
}

#[test]
fn viewer_needs_both_agreements_a_session_and_live_deadlines() {
    let id = Uuid::new_v4();
    let duration = Duration::from_secs(10);
    let expires = Instant::now() + duration;
    for caps in [host(), SessionCapabilities::viewer(true, CAPS), agreed(&[]), agreed(&CAPS[..1]), agreed(&CAPS[1..])] {
        assert!(ViewerHandoff::new(&caps, id, expires, duration).is_none());
    }
    let caps = agreed(CAPS);
    assert!(ViewerHandoff::new(&caps, Uuid::nil(), expires, duration).is_none());
    assert!(ViewerHandoff::new(&caps, id, Instant::now(), duration).is_none());
    assert!(ViewerHandoff::new(&caps, id, expires, Duration::ZERO).is_none());
    assert!(ViewerHandoff::new(&caps, id, expires, Duration::MAX).is_none());
    let short = ViewerHandoff::new(&caps, id, expires, duration * 2).unwrap();
    assert_eq!(short.deadline(), Some(expires));
}

#[test]
fn viewer_fails_closed_on_foreign_skipped_or_early_permissions() {
    let id = Uuid::new_v4();
    for steps in [
        vec![snapshot(id, 2, 0)],
        vec![snapshot(id, 1, 1)],
        vec![snapshot(Uuid::new_v4(), 1, 0)],
        vec![snapshot(id, 1, 0), snapshot(id, 1, 1)],
        vec![snapshot(id, 1, 0), snapshot(id, 3, 1)],
        vec![snapshot(id, 1, 0), snapshot(id, 2, 3)],
        vec![snapshot(id, 1, 0), snapshot(id, 2, 1 | (1 << 15))],
        vec![snapshot(id, 1, 0), snapshot(id, 2, 1), snapshot(id, 3, 3)],
    ] {
        let mut display = viewer(id);
        for step in &steps[..steps.len() - 1] {
            display.receive(step).unwrap();
        }
        assert!(display.receive(steps.last().unwrap()).is_err());
        assert_eq!(display.phase(), Ended);
        assert!(display.deadline().is_none());
        assert!(display.receive(&snapshot(id, 1, 0)).is_err());
    }
}

#[test]
fn early_reversed_and_malformed_requests_never_trigger_display_work() {
    let (mut host, _, frame, mut display, request) = open();
    assert!(display.receive(&request).is_err());
    let stamp = host.state().stamp;
    assert!(!display.committed(stamp, frame));
    let mut invalid = Vec::new();
    for size in 0..=82 {
        if size == request.payload.len() {
            continue;
        }
        let mut corrupt = request.clone();
        corrupt.payload.resize(size, 0);
        invalid.push(corrupt);
    }
    for op in [0, 2, 3, 4, 5, 255] {
        let mut corrupt = request.clone();
        corrupt.payload[0] = op;
        invalid.push(corrupt);
    }
    for range in [1..17, 17..25, 25..33, 33..49, 49..65, 65..69, 69..73, 73..81] {
        let mut corrupt = request.clone();
        corrupt.payload[range].fill(0);
        invalid.push(corrupt);
    }
    for offset in [1, 24, 32, 49, 68, 72, 80] {
        let mut stale = request.clone();
        stale.payload[offset] ^= 2;
        invalid.push(stale);
    }
    for invalid in invalid {
        let mut display = viewer(stamp.session_id);
        display.receive(&snapshot(stamp.session_id, 1, 0)).unwrap();
        display.receive(&snapshot(stamp.session_id, 2, 1)).unwrap();
        assert!(display.committed(stamp, frame));
        assert!(display.receive(&invalid).is_err());
        assert_eq!(display.phase(), Ended);
    }
    assert!(!host.acknowledge(&request, || panic!("reflected request")));
    at(&mut host, Phase::Ended(Stop::Protocol), Permission::default());
}

#[test]
fn well_formed_stale_receipts_cannot_consume_the_live_request_or_trigger_a_lookup() {
    let (mut host, lease, frame, mut display, request) = open();
    let reply = confirm(&mut display, &request, frame);
    for offset in [1, 24, 32, 33, 49, 68, 72] {
        let mut stale = reply.clone();
        stale.payload[offset] ^= if offset == 24 { 3 } else { 4 };
        assert!(!host.acknowledge(&stale, || panic!("wrong request")));
        at(&mut host, Phase::AwaitingPresentation(frame), Permission::VIEW);
    }
    assert!(host.acknowledge(&reply, || Ok(lease)));
    assert!(!host.acknowledge(&reply, || panic!("replay")));
    let stamp = at(&mut host, Phase::Interactive, REQUIRED);
    assert!(host.begin_change(stamp, || true));
    let clearing = host.request_confirmation().unwrap();
    assert!(!host.acknowledge(&reply, || panic!("stale presentation")));
    let blank = at(&mut host, Phase::AwaitingClear, Permission::default());
    display.receive(&snapshot(stamp.session_id, 3, 3)).unwrap();
    assert_eq!(display.receive(&snapshot(stamp.session_id, 4, 0)).unwrap(), Clearing(blank));
    let Confirm(clear) = display.receive(&clearing).unwrap() else { panic!() };
    assert!(display.completed(clear, DisplayChange::Present(frame)).is_none());
    let cleared = display.completed(clear, DisplayChange::Clear).unwrap();
    assert!(host.acknowledge(&cleared, || panic!("clear lookup")));
    assert!(!host.acknowledge(&cleared, || panic!("second clear")));
    let second = Stamp { surface_epoch: 2, revision: 5, ..stamp };
    assert_eq!(display.receive(&snapshot(stamp.session_id, 5, 1)).unwrap(), ViewOnly(second));
    assert!(!display.committed(second, frame));
    let (_, fresh) = next(lease, frame);
    assert!(!display.committed(second, MediaFrameHeader { stream: MediaStreamId { session_id: Uuid::new_v4(), ..fresh.stream }, ..fresh }));
    assert!(display.committed(second, fresh));
    assert!(display.completed(clear, DisplayChange::Clear).is_none());
    assert!(display.receive(&request).is_err());
    assert_eq!(display.phase(), Ended);
}

#[test]
fn deadline_cancellation_and_local_revocation_take_precedence_over_valid_replies() {
    for reason in [Stop::TimedOut, Stop::Cancelled, Stop::Revoked] {
        let (mut host, _, frame, mut display, request) = open();
        let reply = confirm(&mut display, &request, frame);
        match reason {
            Stop::TimedOut => host.wait_until = Some(Instant::now()),
            Stop::Cancelled => host.stop(reason),
            _ => {}
        }
        assert!(!host.acknowledge(&reply, || {
            assert_eq!(reason, Stop::Revoked);
            Err(Stop::Revoked)
        }));
        at(&mut host, Phase::Ended(reason), Permission::default());
    }
    let (mut host, _, frame, mut display, request) = open();
    let stamp = host.state().stamp;
    assert!(display.committed(stamp, frame));
    let Confirm(work) = display.receive(&request).unwrap() else { panic!() };
    display.stop();
    assert!(display.completed(work, DisplayChange::Present(frame)).is_none());
    assert_eq!(display.phase(), Ended);
}
