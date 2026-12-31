use super::*;
use quietdesk_core::display::RemoteDisplayInfo;
use quietdesk_core::video::EncodedFrame;

#[test]
fn cpu_readback_validates_the_entire_image_and_keeps_the_published_lease() {
    let mut frame = Frame { width: 2, height: 2, bgra: Arc::new(vec![1; 16]), ..Frame::default() };
    let pixels = frame.pixels().unwrap();
    assert!(Arc::ptr_eq(&pixels, &frame.bgra));
    frame.width = 4;
    assert!(frame.pixels().is_none());
    frame.width = usize::MAX;
    assert!(frame.pixels().is_none());
    frame.bgra = Arc::default();
    assert_eq!(&*pixels, &[1; 16]);
}

#[test]
fn pointer_scale_follows_desktop_coordinates_not_the_current_stream_resolution() {
    let mut screen = RemoteDisplayInfo::new(7, "Retina", 3840, 2160, true);
    let legacy = DisplayGeometry::selected(&[screen.clone()], Some(7), 1);
    screen.bounds = Some(quietdesk_core::display::RemoteDisplayBounds { x: -1920, y: 0, width: 1920, height: 1080 });
    let desktop = DisplayGeometry::selected(&[screen], Some(7), 2);
    for video in [(1280, 720), (2560, 1440), (3840, 2160)] {
        assert_eq!(DisplayGeometry::pointer_size(desktop, video), (1920.0, 1080.0));
        assert_eq!(DisplayGeometry::pointer_size(legacy, video), (video.0 as f64, video.1 as f64));
    }
    assert_eq!(DisplayGeometry::pointer_size(None, (800, 600)), (800.0, 600.0));
}

#[test]
fn an_upload_does_not_lock_publication_or_let_a_later_decode_overwrite_its_pixels() {
    use quietdesk_core::pixel::{Nv12Color, Plane};
    let visible = Mutex::new(Frame::default());
    let mut output = Frame { width: 2, height: 2, bgra: Arc::new(vec![42; 16]), ..Frame::default() };
    let original = output.bgra.as_ptr();
    visible.lock().unwrap().present(&mut output);
    let upload = visible.lock().unwrap().for_upload(None).unwrap();
    assert_eq!(upload.bgra.as_ptr(), original);
    assert!(visible.try_lock().unwrap().for_upload(Some(upload.serial)).is_none());
    let picture = || Picture {
        sample_time: None,
        luma: Plane { data: &[16; 4], stride: 2 },
        chroma: Plane { data: &[128; 2], stride: 2 },
        width: 2,
        height: 2,
        color: Nv12Color::Bt709,
        main10_pq: false,
    };
    output.update(picture());
    visible.try_lock().unwrap().present(&mut output);
    output.update(picture());
    assert_eq!(upload.bgra.as_slice(), &[42; 16]);
    assert_eq!(&output.bgra[..4], &[0, 0, 0, 255]);
    let reusable = output.bgra.as_ptr();
    output.update(picture());
    assert_eq!(reusable, output.bgra.as_ptr());
    assert_eq!(visible.lock().unwrap().serial, 2);
}

struct Silent;
impl ViewerSink for Silent {
    fn event(&self, _: ViewerEvent) {}
    fn retry(&self, _: RetryStatus) {}
    fn frame_ready(&self, _: Option<MediaStreamId>) {}
}

#[test]
fn replacing_a_decode_stream_releases_old_packets_and_keeps_the_last_picture_until_commit() {
    let packet =
        |sequence, len| VideoPacket::h264(sequence, EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![0; len] });
    let size = packet(1, 9).encoded_len();
    let queue = Arc::new(DecodeQueue::new(4 * size));
    let mut viewer = WindowsViewer {
        packets: queue.clone(),
        frame: Arc::default(),
        hevc_decodable: false,
        main10_pq: false,
        av1_decodable: false,
        sink: Arc::new(Silent),
        display: None,
        media_display: None,
        bound_display_stream: None,
        temporary: None,
        observe_round_trip: None,
        display_window: None,
        relay: None,
        shared_relay: false,
        exchange_peer: None,
        pdf_print: false,
    };
    let stream = MediaStreamId { session_id: Default::default(), transport_epoch: 1, codec_epoch: 1 };
    viewer.media_receiving(Some(stream));
    viewer.media_video(packet(1, 9), stream, true).unwrap();
    let in_flight = queue.recv().unwrap();
    viewer.video(packet(2, 9)).unwrap();
    viewer.media_committed(stream).unwrap();
    viewer.media_video(packet(3, 9), stream, false).unwrap();
    viewer.media_video(packet(4, 9), stream, false).unwrap();
    assert!(viewer.media_video(packet(5, 9), stream, false).is_err());

    let next = MediaStreamId { codec_epoch: 2, ..stream };
    viewer.media_receiving(None);
    viewer.media_receiving(Some(next));
    viewer.media_video(packet(6, 9 + size), next, true).unwrap();
    // The retired packet already inside the decoder still occupies memory.
    assert!(viewer.video(packet(7, 9)).is_err());
    let DecodeCommand::Packet { receipt: DecodeReceipt::Media(retired, 1), .. } = &in_flight else { panic!("expected an in-flight old keyframe") };
    let retired = *retired;
    assert!(queue.while_current(retired, || unreachable!("retired decodes cannot publish or acknowledge")).is_none());
    drop(in_flight);
    assert!(matches!(queue.recv(), Some(DecodeCommand::Packet { receipt: DecodeReceipt::Legacy(2), depth: 1, .. })));
    assert!(matches!(queue.recv(), Some(DecodeCommand::Packet { receipt: DecodeReceipt::Media(id, 6), first: true, depth: 2, .. }) if id == next));

    let frame = viewer.frame.clone();
    *frame.lock().unwrap() = Frame { stream: Some(stream), serial: 1, ..Frame::default() };
    let mut candidate = Some(next);
    let mut opening = Frame { stream: Some(next), ..Frame::default() };
    assert!(!present_opening(&queue, &frame, &mut candidate, &mut opening, retired).unwrap());
    {
        let visible = frame.lock().unwrap();
        assert_eq!((visible.stream, visible.serial), (Some(stream), 1));
    }
    viewer.media_committed(next).unwrap();
    let Some(DecodeCommand::Commit(committed)) = queue.recv() else { panic!("expected the current stream's commit") };
    assert!(present_opening(&queue, &frame, &mut candidate, &mut opening, committed).unwrap());
    let visible = frame.lock().unwrap();
    assert_eq!((visible.stream, visible.serial), (Some(next), 2));
    drop(visible);
    viewer.host_ended();
    assert!(queue.while_open(|| panic!("legacy publication after host end")).is_none());
    assert!(queue.while_current(next, || panic!("negotiated publication after host end")).is_none());
    let visible = frame.lock().unwrap();
    assert!(visible.stream.is_none() && visible.bgra.is_empty() && visible.for_upload(None).is_none());
}

#[test]
fn a_late_packet_keeps_the_screen_that_opened_its_stream() {
    let queue = Arc::new(DecodeQueue::new(window::MAX_BUFFERED_BYTES));
    let mut viewer = WindowsViewer {
        packets: queue.clone(),
        frame: Arc::default(),
        hevc_decodable: false,
        main10_pq: false,
        av1_decodable: false,
        sink: Arc::new(Silent),
        display: None,
        media_display: None,
        bound_display_stream: None,
        temporary: None,
        observe_round_trip: None,
        display_window: None,
        relay: None,
        shared_relay: false,
        exchange_peer: None,
        pdf_print: false,
    };
    let displays = vec![RemoteDisplayInfo::new(8, "左", 1920, 1080, true), RemoteDisplayInfo::new(9, "右", 1920, 1080, false)];
    let selection = |id, revision| ViewerEvent::Displays { canvas: None, displays: displays.clone(), selected: Some(id), pending: None, error: None, revision };
    let packet = |sequence| VideoPacket::h264(sequence, EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![] });
    let first = MediaStreamId { session_id: Default::default(), transport_epoch: 1, codec_epoch: 1 };
    viewer.media_receiving(Some(first));
    viewer.event(selection(8, 0));
    viewer.media_video(packet(1), first, true).unwrap();
    viewer.event(selection(9, 1));
    viewer.media_video(packet(2), first, false).unwrap();
    for expected in [8, 8] {
        let DecodeCommand::Packet { display, .. } = queue.recv().unwrap() else { panic!("expected a packet") };
        assert_eq!(display.unwrap().id, expected);
    }
    let next = MediaStreamId { codec_epoch: 2, ..first };
    viewer.media_receiving(Some(next));
    viewer.media_video(packet(3), next, true).unwrap();
    let DecodeCommand::Packet { display, .. } = queue.recv().unwrap() else { panic!("expected the opening keyframe") };
    assert_eq!(display.unwrap().id, 9);
    let canvas = quietdesk_core::messages::VideoStreamState {
        settings: StreamSettings::new(1920, 30, 5),
        width: 1920,
        height: 1080,
        canvas_generation: std::num::NonZeroU32::new(1),
        canvas_binding: Some(next),
    };
    viewer.event(ViewerEvent::Displays { canvas: Some(canvas), displays, selected: Some(8), pending: None, error: None, revision: 2 });
    viewer.media_video(packet(4), next, false).unwrap();
    let DecodeCommand::Packet { display, .. } = queue.recv().unwrap() else { panic!("expected a frame after the delayed binding") };
    let display = display.unwrap();
    assert_eq!((display.id, display.revision), (8, 2));
}
