//! Synthetic sources only. These tests never open or access a Windows desktop.
use super::*;

fn approval() -> Approval {
    Approval {
        controller: Uuid::new_v4(),
        machine: Uuid::new_v4(),
        machine_version: 7,
        boot: Uuid::new_v4(),
        user: Uuid::new_v4(),
        grant: Uuid::new_v4(),
        initial_grants: Permission::VIEW | Permission::INPUT,
        continued_grants: Permission::VIEW | Permission::INPUT,
    }
}

fn host() -> SessionCapabilities {
    let caps = &[SessionCapability::SessionPermissions, SessionCapability::DesktopTransitionV1];
    let mut host = SessionCapabilities::host(true, caps);
    let viewer = SessionCapabilities::viewer(true, caps);
    host.receive(&viewer.initial_offer().unwrap().payload).unwrap();
    host
}

fn setup() -> (Handoff, LocalLease, MediaFrameHeader) {
    let approval = approval();
    let expires = Instant::now() + Duration::from_secs(60);
    let lease = LocalLease { approval, source: Uuid::new_v4(), expires };
    let handoff = Handoff::new(&host(), approval, expires, Duration::from_secs(15)).unwrap();
    let stream = MediaStreamId { session_id: Uuid::new_v4(), transport_epoch: 1, codec_epoch: 1 };
    (handoff, lease, MediaFrameHeader { stream, frame_id: 1, is_idr: true })
}

fn next(lease: LocalLease, header: MediaFrameHeader) -> (LocalLease, MediaFrameHeader) {
    let stream = MediaStreamId { transport_epoch: 2, codec_epoch: 2, ..header.stream };
    (LocalLease { source: Uuid::new_v4(), ..lease }, MediaFrameHeader { stream, ..header })
}

fn at(session: &mut Handoff, phase: Phase, expected: Permission) -> Stamp {
    let state = session.state();
    assert_eq!(state.phase, phase);
    assert_eq!(state.permissions.permissions(), expected);
    state.stamp
}

fn start(session: &mut Handoff, lease: LocalLease, header: MediaFrameHeader) -> Stamp {
    let pending = at(session, Phase::AwaitingLease, Permission::default());
    assert!(session.attach(pending, lease, header.stream));
    let view = at(session, Phase::AwaitingKeyframe, Permission::VIEW);
    let keyframe = session.enqueue(view, Action::Frame(header)).unwrap();
    assert!(session.perform(keyframe, || Ok(lease), |_| true));
    assert!(session.committed(view, header));
    assert!(session.presented(view, header, || Ok(lease)));
    at(session, Phase::Interactive, Permission::VIEW | Permission::INPUT)
}

fn retire(session: &mut Handoff, stamp: Stamp) -> Stamp {
    assert!(session.begin_change(stamp, || true));
    let pause = at(session, Phase::AwaitingClear, Permission::default());
    assert!(session.cleared(pause));
    at(session, Phase::AwaitingLease, Permission::default())
}

#[test]
fn requires_local_identity_fresh_authorization_and_negotiated_host_permissions() {
    let approval = approval();
    let future = Instant::now() + Duration::from_secs(60);
    let timeout = Duration::from_secs(10);
    let pending = SessionCapabilities::host(true, &[SessionCapability::SessionPermissions]);
    let mut old = pending.clone();
    old.receive(&[]).unwrap();
    let mut wrong_side = SessionCapabilities::viewer(true, &[SessionCapability::SessionPermissions]);
    let mut other_host = pending.clone();
    let reply = other_host.receive(&wrong_side.initial_offer().unwrap().payload).unwrap().unwrap();
    wrong_side.receive(&reply.payload).unwrap();
    for caps in [&pending, &old, &wrong_side, &other_host] {
        assert!(Handoff::new(caps, approval, future, timeout).is_none());
    }
    assert!(Handoff::new(&host(), approval, Instant::now(), timeout).is_none());
    assert!(Handoff::new(&host(), approval, future, Duration::ZERO).is_none());
    assert!(Handoff::new(&host(), Approval { user: Uuid::nil(), ..approval }, future, timeout).is_none());
    assert!(Handoff::new(&host(), Approval { machine_version: 0, ..approval }, future, timeout).is_none());
    for incomplete in [Permission::default(), Permission::VIEW, Permission::INPUT] {
        assert!(Handoff::new(&host(), Approval { initial_grants: incomplete, ..approval }, future, timeout).is_none());
        assert!(Handoff::new(&host(), Approval { continued_grants: incomplete, ..approval }, future, timeout).is_none());
    }
}

#[test]
fn first_frame_requires_successful_delivery_commit_and_exact_presentation_before_input() {
    let (mut session, lease, header) = setup();
    let empty = at(&mut session, Phase::AwaitingLease, Permission::default());
    assert!(session.enqueue(empty, Action::Frame(header)).is_none());
    assert!(session.attach(empty, lease, header.stream));
    let view = at(&mut session, Phase::AwaitingKeyframe, Permission::VIEW);
    assert!(session.enqueue(view, Action::Input).is_none());
    assert!(session.enqueue(view, Action::Frame(MediaFrameHeader { is_idr: false, ..header })).is_none());
    assert!(session.enqueue(view, Action::Frame(MediaFrameHeader { frame_id: 2, ..header })).is_none());
    let failed = session.enqueue(view, Action::Frame(header)).unwrap();
    assert!(!session.perform(failed, || Ok(lease), |_| false));
    assert!(!session.committed(view, header));
    let ticket = session.enqueue(view, Action::Frame(header)).unwrap();
    assert!(session.perform(ticket, || Ok(lease), |_| true));
    at(&mut session, Phase::AwaitingCommit(header), Permission::VIEW);
    assert!(!session.presented(view, header, || panic!("early receipt")));
    let unrelated = MediaFrameHeader { frame_id: 2, ..header };
    assert!(!session.committed(view, unrelated));
    assert!(session.committed(view, header));
    assert!(session.enqueue(view, Action::Input).is_none());
    assert!(!session.presented(view, unrelated, || panic!("wrong frame")));
    assert!(session.presented(view, header, || Ok(lease)));
    assert!(session.enqueue(view, Action::Input).is_none());
    let ready = at(&mut session, Phase::Interactive, Permission::VIEW | Permission::INPUT);
    let input = session.enqueue(ready, Action::Input).unwrap();
    assert!(session.perform(input, || Ok(lease), |action| action == Action::Input));
}

#[test]
fn clear_requires_ack_and_fresh_media_then_stale_queue_items_cannot_follow() {
    let (mut session, old, header) = setup();
    let first = start(&mut session, old, header);
    let stale_frame = session.enqueue(first, Action::Frame(header)).unwrap();
    let stale_input = session.enqueue(first, Action::Input).unwrap();
    let (new, second_header) = next(old, header);
    assert!(session.begin_change(first, || true));
    let clearing = at(&mut session, Phase::AwaitingClear, Permission::default());
    assert!(!session.cleared(first));
    assert!(!session.attach(clearing, new, second_header.stream));
    assert!(session.enqueue(clearing, Action::Input).is_none());
    assert!(session.cleared(clearing));
    assert!(!session.cleared(clearing));
    assert!(!session.attach(clearing, new, second_header.stream));
    let pending = session.state().stamp;
    assert!(!session.attach(pending, new, header.stream));
    assert!(!session.attach(pending, new, MediaStreamId { codec_epoch: 1, ..second_header.stream }));
    assert!(!session.attach(pending, new, MediaStreamId { session_id: Uuid::new_v4(), ..second_header.stream }));
    let second = start(&mut session, new, second_header);
    assert_eq!(first.session_id, second.session_id);
    assert_eq!(first.surface_epoch + 1, second.surface_epoch);
    assert!(first.revision < clearing.revision && clearing.revision < second.revision);
    assert!(session.enqueue(second, Action::Frame(header)).is_none());
    for stale in [stale_frame, stale_input] {
        assert!(!session.perform(stale, || panic!("stale check"), |_| panic!("stale effect")));
    }
    assert!(!session.presented(first, header, || panic!("replayed acknowledgement")));
    assert!(!session.begin_change(second, || panic!("second transition")));
    let fresh = session.enqueue(second, Action::Input).unwrap();
    assert!(session.perform(fresh, || Ok(new), |_| true));
}

#[test]
fn binding_changes_or_reusing_the_retired_source_cannot_expose_even_one_frame() {
    for change in 0..7 {
        let (mut session, old, header) = setup();
        let first = start(&mut session, old, header);
        let empty = retire(&mut session, first);
        let (mut new, frame) = next(old, header);
        match change {
            0 => new.approval.controller = Uuid::new_v4(),
            1 => new.approval.machine = Uuid::new_v4(),
            2 => new.approval.machine_version += 1,
            3 => new.approval.boot = Uuid::new_v4(),
            4 => new.approval.user = Uuid::new_v4(),
            5 => new.approval.grant = Uuid::new_v4(),
            _ => new.source = old.source,
        }
        assert!(!session.attach(empty, new, frame.stream));
        let ended = at(&mut session, Phase::Ended(Stop::WrongSource), Permission::default());
        assert!(session.enqueue(ended, Action::Frame(frame)).is_none());
        assert!(!session.attach(ended, next(old, header).0, frame.stream));
    }
}

#[test]
fn stop_is_terminal_even_with_the_same_binding_and_permissions_after_reconnecting() {
    for reason in [
        Stop::Cancelled,
        Stop::Disconnected,
        Stop::Revoked,
        Stop::Interrupted(DesktopWait::Protected),
        Stop::Interrupted(DesktopWait::Unavailable),
        Stop::Interrupted(DesktopWait::Locked),
        Stop::Interrupted(DesktopWait::SignedOut),
        Stop::Interrupted(DesktopWait::SessionChanged),
        Stop::Interrupted(DesktopWait::Suspended),
    ] {
        let (mut session, lease, header) = setup();
        let active = start(&mut session, lease, header);
        let ticket = session.enqueue(active, Action::Input).unwrap();
        session.stop(reason);
        session.stop(Stop::Revoked);
        assert!(session.deadline().is_none());
        let end = at(&mut session, Phase::Ended(reason), Permission::default());
        assert!(!session.attach(end, lease, header.stream));
        assert!(!session.begin_change(active, || panic!("ended")));
        let mut replacement = Handoff::new(&host(), lease.approval, lease.expires, Duration::from_secs(15)).unwrap();
        let other = start(&mut replacement, lease, header);
        assert_ne!(other.session_id, active.session_id);
        assert!(!replacement.perform(ticket, || panic!("stale"), |_| panic!("ticket crossed connections")));
    }
}

#[test]
fn final_local_revalidation_can_stop_input_and_cannot_extend_the_lease() {
    let (mut session, lease, header) = setup();
    let stamp = start(&mut session, lease, header);
    let ticket = session.enqueue(stamp, Action::Input).unwrap();
    assert!(!session.perform(ticket, || Err(Stop::Revoked), |_| panic!("revoked")));
    at(&mut session, Phase::Ended(Stop::Revoked), Permission::default());

    let (mut session, lease, header) = setup();
    let stamp = start(&mut session, lease, header);
    let ticket = session.enqueue(stamp, Action::Input).unwrap();
    let expired = LocalLease { expires: Instant::now(), ..lease };
    assert!(!session.perform(ticket, || Ok(expired), |_| panic!("expired")));
    at(&mut session, Phase::Ended(Stop::Expired), Permission::default());
}

#[test]
fn late_timer_cleanup_failure_and_revocation_during_the_gap_are_fail_closed() {
    let (mut session, lease, header) = setup();
    let active = start(&mut session, lease, header);
    assert!(!session.begin_change(active, || false));
    at(&mut session, Phase::Ended(Stop::CleanupFailed), Permission::default());

    for stopped in [Stop::Revoked, Stop::TimedOut] {
        let (mut session, lease, header) = setup();
        let active = start(&mut session, lease, header);
        assert!(session.begin_change(active, || true));
        let blank = session.state().stamp;
        if stopped == Stop::TimedOut {
            session.wait_until = Some(Instant::now());
        } else {
            session.stop(stopped);
        }
        assert!(!session.cleared(blank));
        at(&mut session, Phase::Ended(stopped), Permission::default());
    }
}

#[test]
fn extra_grants_are_never_enabled_and_receipts_cannot_overrule_a_lost_local_lease() {
    let (mut session, lease, header) = setup();
    let empty = session.state().stamp;
    assert!(session.attach(empty, lease, header.stream));
    let view = session.state().stamp;
    let ticket = session.enqueue(view, Action::Frame(header)).unwrap();
    assert!(session.perform(ticket, || Ok(lease), |_| true));
    assert!(session.committed(view, header));
    assert!(!session.presented(view, header, || Err(Stop::Interrupted(DesktopWait::Unavailable))));
    at(&mut session, Phase::Ended(Stop::Interrupted(DesktopWait::Unavailable)), Permission::default());

    let approval = Approval {
        initial_grants: REQUIRED | Permission::RECORDING | Permission::CLIPBOARD_TO_VIEWER,
        continued_grants: REQUIRED | Permission::SCREENSHOT | Permission::POWER,
        ..lease.approval
    };
    let lease = LocalLease { approval, ..lease };
    let mut session = Handoff::new(&host(), approval, lease.expires, Duration::from_secs(10)).unwrap();
    let active = start(&mut session, lease, header);
    retire(&mut session, active);
    let (new, frame) = next(lease, header);
    start(&mut session, new, frame);
}

mod receipts;
mod transport;
