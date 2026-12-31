//! A native window on an isolated test desktop. Its normal runtime stays
//! parked. A separate loopback-only TLS pair carries two synthetic H.264
//! sources and the display exchange. No desktop capture, input or clipboard.
mod link;
use super::*;
use link::Link;
use quietdesk_core::capabilities::{SessionCapabilities, SessionCapability};
use quietdesk_core::desktop_handoff::{Action, Approval, DisplayChange, DisplayRequest, Handoff, LocalLease, Stamp, Stop, ViewerHandoff, ViewerPhase};
use quietdesk_core::media::MediaFrameHeader;
use uuid::Uuid;
use windows::Win32::System::Ole::{OleInitialize, OleUninitialize};

#[test]
#[ignore = "requires a physical D3D11 video processor and Media Foundation H.264 decoder"]
fn gpu_decoder_preserves_held_picture_and_readback_during_pool_reuse() {
    use crate::win::codec::{DecodedPicture, MediaFoundation, VideoDecoder};
    use quietdesk_core::video::VideoPacket;
    let _com = crate::win::util::Com::enter();
    let _mf = MediaFoundation::start().unwrap();
    let mut decoder = VideoDecoder::gpu(VideoCodec::H264, None).unwrap();
    let mut held = Vec::new();
    for luma in [32, 208] {
        let packet = VideoPacket::h264(1, link::synthetic(luma));
        let data = packet.decoder_bytes().unwrap();
        let before = held.len();
        for _ in 0..3 {
            decoder
                .decode_media(&data, &packet.sps, |picture| {
                    let DecodedPicture::Texture { surface, size, .. } = picture else { panic!("GPU did not produce a texture") };
                    assert_eq!(size, (link::WIDTH, link::HEIGHT));
                    if held.len() == before {
                        held.push(surface);
                    }
                })
                .unwrap();
            if held.len() > before {
                break;
            }
        }
        assert!(held.len() > before);
    }
    for (frame, expected) in held.iter().zip([19, 224]) {
        let image = frame.readback((link::WIDTH, link::HEIGHT)).unwrap();
        assert!(image[0..3].iter().all(|v| v.abs_diff(expected) < 20));
        assert!(frame.readback((link::WIDTH / 2, link::HEIGHT)).is_err());
    }
    held[0].disable();
    assert!(!held[1].usable());
}

struct Pair {
    host: Handoff,
    viewer: ViewerHandoff,
    caps: SessionCapabilities,
    link: Link,
}

impl Pair {
    fn sync(&mut self) -> Stamp {
        let state = self.host.state();
        let snapshot = state.permissions.message(&self.caps).unwrap().unwrap();
        self.viewer.receive(&self.link.transfer(false, snapshot)).unwrap();
        state.stamp
    }

    fn request(&mut self) -> DisplayRequest {
        let request = self.host.request_confirmation().unwrap();
        let request = self.link.transfer(false, request);
        let ViewerPhase::Confirm(work) = self.viewer.receive(&request).unwrap() else { panic!("missing display work") };
        work
    }

    fn confirm(&mut self, work: DisplayRequest, observed: DisplayChange, lease: Option<LocalLease>) {
        let reply = self.viewer.completed(work, observed).expect("paint did not match the request");
        let reply = self.link.transfer(true, reply);
        assert!(self.host.acknowledge(&reply, || Ok(lease.expect("no lookup while clearing"))));
    }
}

fn open_pair(lease: LocalLease) -> Pair {
    let both = &[SessionCapability::SessionPermissions, SessionCapability::DesktopTransitionV1];
    let mut caps = SessionCapabilities::host(true, both);
    let mut peer = SessionCapabilities::viewer(true, both);
    let mut link = Link::connect();
    let offer = link.transfer(true, peer.initial_offer().unwrap());
    let reply = caps.receive(&offer.payload).unwrap().unwrap();
    peer.receive(&link.transfer(false, reply).payload).unwrap();
    let wait = Duration::from_secs(25);
    let mut host = Handoff::new(&caps, lease.approval, lease.expires, wait).unwrap();
    let viewer = ViewerHandoff::new(&peer, host.state().stamp.session_id, lease.expires, wait).unwrap();
    let mut pair = Pair { host, viewer, caps, link };
    pair.sync();
    pair
}

unsafe fn present(
    pair: &mut Pair,
    canvas: *mut Canvas,
    lease: LocalLease,
    stream: MediaStreamId,
    luma: u8,
    frame: quietdesk_core::video::EncodedFrame,
) -> Stamp {
    let pending = pair.host.state().stamp;
    assert!(pair.host.attach(pending, lease, stream));
    let view = pair.sync();
    let (message, header) = pair.link.opening(frame);
    assert_eq!(header, MediaFrameHeader { stream, frame_id: 1, is_idr: true });
    let ticket = pair.host.enqueue(view, Action::Frame(header)).unwrap();
    let mut outgoing = None;
    assert!(pair.host.perform(
        ticket,
        || Ok(lease),
        |_| {
            outgoing = Some(message);
            true
        }
    ));
    let received = pair.link.deliver(outgoing.unwrap());
    assert!(pair.host.committed(view, header));
    assert!(pair.viewer.committed(view, received));
    let work = pair.request();
    let mailbox = unsafe { (*canvas).mailbox.clone() };
    let serial = {
        let frame = mailbox.frame.lock().unwrap();
        assert_eq!((frame.width, frame.height), (link::WIDTH, link::HEIGHT));
        assert_eq!(frame.stream, Some(received.stream));
        assert_eq!(frame.codec, Some(VideoCodec::H264));
        assert_eq!(frame.serial, 1, "each new decoder begins at the same counter");
        let pixels = frame.pixels().expect("the committed image must also be readable");
        let center = &pixels[(frame.height / 2 * frame.width + frame.width / 2) * 4..][..3];
        assert!(center.iter().all(|value| value.abs_diff(luma) < 32), "old pixels after the switch");
        frame.serial
    };
    // A completed draw of the placeholder has uploaded the bitmap, but the
    // viewer has not displayed it. It must remain ineligible for a receipt.
    unsafe {
        (*canvas).displays.pending = true;
        assert!((*canvas).draw());
        assert_eq!((*canvas).uploaded_serial, Some(serial));
        assert!((*canvas).bitmap.is_some());
        assert!((*canvas).presented_serial.is_none() && (*canvas).presented_stream.is_none());
        assert!(pair.host.enqueue(view, Action::Input).is_none());
        assert!(!pair.viewer.allows_input(view, stream));
        (*canvas).displays.pending = false;
        assert!((*canvas).draw());
        assert_eq!((*canvas).presented_serial, Some(serial));
        assert_eq!((*canvas).presented_stream, Some(stream));
        assert!((*canvas).presented_at.is_some());
        println!("synthetic Y={luma} texture={} dxgi={}", mailbox.frame.lock().unwrap().texture.is_some(), (*canvas).gpu_target.is_some());
    }
    pair.confirm(work, DisplayChange::Present(received), Some(lease));
    let live = pair.sync();
    assert!(pair.viewer.allows_input(live, stream));
    live
}

#[test]
#[ignore = "requires an isolated Windows preview desktop with Direct2D"]
fn direct2d_requires_two_successful_pictures_and_a_clear_in_the_same_window() {
    verify_transition(link::encode, false);
}

#[test]
#[ignore = "requires isolated Direct2D and an H.264 decoder, no local encoder"]
fn direct2d_preencoded_transition_uses_gpu_or_its_compatible_fallback() {
    verify_transition(link::synthetic, true);
}

fn verify_transition(encode: fn(u8) -> quietdesk_core::video::EncodedFrame, prefer_gpu: bool) {
    assert_ne!(env!("QUIETDESK_WINDOWS_APP_ID"), "QuietDesk.Windows");
    assert_eq!(std::env::var("QUIETDESK_ISOLATED_DESKTOP_CHECK").as_deref(), Ok("1"));
    let grants = SessionPermission::VIEW | SessionPermission::INPUT;
    let approval = Approval {
        controller: Uuid::new_v4(),
        machine: Uuid::new_v4(),
        machine_version: 1,
        boot: Uuid::new_v4(),
        user: Uuid::new_v4(),
        grant: Uuid::new_v4(),
        initial_grants: grants,
        continued_grants: grants,
    };
    let old = LocalLease { approval, source: Uuid::new_v4(), expires: Instant::now() + Duration::from_secs(60) };
    let new = LocalLease { source: Uuid::new_v4(), ..old };
    unsafe {
        OleInitialize(None).unwrap();
        let runtime = tokio::runtime::Builder::new_current_thread().build().unwrap();
        let (_change, reconnect) = watch::channel(false);
        let viewer =
            open(runtime.handle(), HWND::default(), ViewerLaunch::ordinary(("127.0.0.1".into(), 1).into(), None, None), &Settings::default(), None, reconnect)
                .unwrap();
        let window = viewer.window;
        let canvas = GetWindowLongPtrW(window, GWLP_USERDATA) as *mut Canvas;
        assert!(!canvas.is_null());
        (*canvas).connected = true;
        let mailbox = (*canvas).mailbox.clone();
        let mut pair = open_pair(old);
        let initial = pair.link.prepare(mailbox.frame.clone(), None, prefer_gpu);
        let first = present(&mut pair, canvas, old, initial, 32, encode(32));
        let stale = pair.host.enqueue(first, Action::Input).unwrap();
        let pixels = Arc::downgrade(&mailbox.frame.lock().unwrap().bgra);
        let old_texture = mailbox.frame.lock().unwrap().texture.as_ref().map(Arc::downgrade);
        let mut recovery = None;
        assert!(pair.host.begin_change(first, || {
            recovery = Some(pair.link.switch());
            *mailbox.frame.lock().unwrap() = Frame::default();
            true
        }));
        let blank = pair.sync();
        assert_eq!(pair.viewer.phase(), ViewerPhase::Clearing(blank));
        assert!(!pair.viewer.allows_input(first, initial));
        let clear = pair.request();
        assert!(!pair.host.attach(blank, new, MediaStreamId { transport_epoch: 2, codec_epoch: 2, ..initial }));
        assert!(pixels.upgrade().is_none());
        assert!((*canvas).bitmap.is_some(), "the CPU release alone did not clear the window");
        (*canvas).discard_picture();
        assert!(old_texture.is_none_or(|surface| surface.upgrade().is_none()));
        assert!((*canvas).draw());
        assert!((*canvas).bitmap.is_none() && (*canvas).presented_at.is_none());
        assert!((*canvas).presented_stream.is_none() && (*canvas).drawn_stream.is_none());
        assert!((*canvas).uploaded_serial.is_none() && (*canvas).presented_serial.is_none());
        pair.confirm(clear, DisplayChange::Clear, None);
        let fresh = pair.link.prepare(mailbox.frame.clone(), recovery, prefer_gpu);
        assert!(fresh.session_id == initial.session_id && fresh.transport_epoch > initial.transport_epoch && fresh.codec_epoch > initial.codec_epoch);
        let second = present(&mut pair, canvas, new, fresh, 208, encode(208));
        assert_eq!(first.session_id, second.session_id);
        assert_eq!(canvas, GetWindowLongPtrW(window, GWLP_USERDATA) as *mut Canvas);
        assert!(!pair.viewer.allows_input(first, fresh));
        assert!(!pair.viewer.allows_input(second, initial));
        assert!(!pair.host.perform(stale, || panic!("stale lookup"), |_| panic!("stale input")));
        pair.host.stop(Stop::Cancelled);
        pair.link.retire();
        *mailbox.frame.lock().unwrap() = Frame::default();
        pair.sync();
        assert_eq!(pair.viewer.phase(), ViewerPhase::Ended);
        mailbox.host_ended();
        assert!((*canvas).draw() && (*canvas).bitmap.is_none());
        DestroyWindow(window).unwrap();
        OleUninitialize();
    }
}
