use super::*;
use std::f64::consts::TAU;
use std::thread;

#[test]
fn output_hotplug_retries_only_a_live_render_stream_and_marks_stale_buffers() {
    let (_tx, pause) = watch::channel(AudioRunState { paused: false, revision: 1 });
    for code in [ERROR_NOT_FOUND.to_hresult(), AUDCLNT_E_DEVICE_INVALIDATED, AUDCLNT_E_RESOURCES_INVALIDATED] {
        let mut attempts = 0;
        let recovered = open_endpoint(eRender, true, &pause, || {
            attempts += 1;
            if attempts < 3 { Err(WinError::from_hresult(code)) } else { Ok("reconnected") }
        });
        assert_eq!(recovered.unwrap(), Some(("reconnected", true)));
        assert_eq!(attempts, 3);
    }
    assert_eq!(open_endpoint(eRender, true, &pause, || Ok(7)).unwrap(), Some((7, false)));
    for (flow, running, code) in [
        (eCapture, true, AUDCLNT_E_DEVICE_INVALIDATED),
        (eRender, false, ERROR_NOT_FOUND.to_hresult()),
        (eRender, true, AUDCLNT_E_UNSUPPORTED_FORMAT),
        (eRender, true, windows::Win32::Foundation::E_ACCESSDENIED),
    ] {
        let mut attempts = 0;
        let result = open_endpoint::<()>(flow, running, &pause, || {
            attempts += 1;
            Err(WinError::from_hresult(code))
        });
        assert_eq!(result.unwrap_err().code(), code);
        assert_eq!(attempts, 1);
    }
}

#[test]
fn output_hotplug_cancels_on_pause_revision_or_disconnect_and_bounds_retries() {
    for disconnect in [false, true] {
        let (tx, pause) = watch::channel(AudioRunState { paused: false, revision: 1 });
        let mut sender = Some(tx);
        let mut attempts = 0;
        let result = open_endpoint::<()>(eRender, true, &pause, || {
            attempts += 1;
            if disconnect {
                drop(sender.take());
            } else {
                sender.as_ref().unwrap().send_replace(AudioRunState { paused: true, revision: 2 });
            }
            Err(WinError::from_hresult(ERROR_NOT_FOUND.to_hresult()))
        });
        assert_eq!(result.unwrap(), None);
        assert_eq!(attempts, 1);
    }
    let (_tx, pause) = watch::channel(AudioRunState { paused: false, revision: 1 });
    let mut attempts = 0;
    let result = open_endpoint::<()>(eRender, true, &pause, || {
        attempts += 1;
        Err(WinError::from_hresult(AUDCLNT_E_DEVICE_INVALIDATED))
    });
    assert_eq!(result.unwrap_err().code(), AUDCLNT_E_DEVICE_INVALIDATED);
    assert_eq!(attempts, 51);
}

fn tone_packet(encoder: &mut AudioEncoder, start: usize, hz: &[f64]) -> AudioPacket {
    let mut frame = vec![0.0; FRAMES_PER_PACKET * hz.len()];
    for (i, stereo) in frame.chunks_exact_mut(hz.len()).enumerate() {
        for (sample, frequency) in stereo.iter_mut().zip(hz) {
            *sample = (0.35 * (TAU * frequency * (start + i) as f64 / SAMPLE_RATE as f64).sin()) as f32;
        }
    }
    encoder.encode(&frame).unwrap()
}

fn strength(pcm: &[f32], channels: usize, channel: usize, hz: f64) -> f64 {
    let (mut real, mut imag) = (0.0, 0.0);
    for (i, &sample) in pcm.iter().skip(channel).step_by(channels).enumerate() {
        let (sin, cos) = (TAU * hz * i as f64 / SAMPLE_RATE as f64).sin_cos();
        real += f64::from(sample) * cos;
        imag += f64::from(sample) * sin;
    }
    real.hypot(imag) * 2.0 / FRAMES_PER_PACKET as f64
}

fn verify_tones(
    packets: &mpsc::Sender<AudioPacket>,
    capture: &mut mpsc::Receiver<CaptureEvent>,
    encoder: &mut AudioEncoder,
    epoch: NonZeroU32,
    layout: AudioLayout,
    hz: &[f64],
    revision: u64,
) {
    let mut decoder = AudioPlayout::with_layout(epoch, layout).unwrap();
    let mut pcm = vec![0.0; FRAMES_PER_PACKET * hz.len()];
    let mut sent = 0;
    let mut matched = 0;
    let deadline = Instant::now() + Duration::from_secs(8);
    while Instant::now() < deadline && matched < 6 {
        let packet = tone_packet(encoder, sent * FRAMES_PER_PACKET, hz);
        sent += 1;
        let _ = packets.try_send(packet);
        thread::sleep(Duration::from_millis(20));
        while let Ok(event) = capture.try_recv() {
            let CaptureEvent::Packet(packet, id) = event else { panic!("unexpected capture event") };
            assert_eq!(id, revision);
            decoder.push(packet, 0);
            while decoder.next_into(0, &mut pcm).unwrap() {
                if hz.iter().enumerate().all(|(channel, &expected)| {
                    let signal = strength(&pcm, hz.len(), channel, expected);
                    signal > 0.04
                        && hz.iter().filter(|&&frequency| frequency != expected).all(|&frequency| signal > 4.0 * strength(&pcm, hz.len(), channel, frequency))
                }) {
                    matched += 1;
                }
            }
        }
    }
    assert!(matched >= 6, "channel tones {hz:?} missing from loopback after {sent} packets");
}

#[test]
#[ignore = "requires an isolated Wine prefix with a virtual render device"]
fn wasapi_virtual_stereo_roundtrip_pause_resume() {
    assert_eq!(std::env::var("QUIETDESK_ISOLATED_AUDIO_CHECK").as_deref(), Ok("1"));
    check_virtual_endpoint(AudioLayout::Surround51, AudioLayout::Stereo, &[450.0, 1_000.0], &[650.0, 1_350.0]);
}

#[test]
#[ignore = "requires an isolated Wine prefix with a matching virtual surround render device"]
fn wasapi_virtual_surround_roundtrip_pause_resume() {
    assert_eq!(std::env::var("QUIETDESK_ISOLATED_AUDIO_CHECK").as_deref(), Ok("1"));
    let (layout, count) = match std::env::var("QUIETDESK_ISOLATED_AUDIO_LAYOUT").as_deref() {
        Ok("51") => (AudioLayout::Surround51, 6),
        Ok("71") => (AudioLayout::Surround71, 8),
        _ => panic!("select the layout of the isolated endpoint"),
    };
    assert_eq!(output_layout(), layout, "WASAPI engine speaker mask");
    check_virtual_endpoint(
        layout,
        layout,
        &[400.0, 550.0, 700.0, 100.0, 850.0, 1_000.0, 1_150.0, 1_300.0][..count],
        &[450.0, 600.0, 750.0, 150.0, 900.0, 1_050.0, 1_200.0, 1_350.0][..count],
    );
}

fn check_virtual_endpoint(offered: AudioLayout, layout: AudioLayout, before: &[f64], after: &[f64]) {
    let epoch = NonZeroU32::MIN;
    let (capture_events, mut captured) = mpsc::channel(16);
    let (capture_pause, paused) = watch::channel(AudioRunState { paused: false, revision: 0 });
    let capture = thread::spawn(move || capture_worker(epoch, true, CaptureWorker { events: capture_events, paused }, CaptureSource::System, offered));
    let (packets, receiver) = mpsc::channel(5);
    let (play_events, mut played) = mpsc::channel(2);
    let (play_pause, paused) = watch::channel(AudioRunState { paused: false, revision: 0 });
    let playback = thread::spawn(move || playback_worker(epoch, PlaybackWorker { events: play_events, packets: receiver, paused }, layout));
    match captured.blocking_recv() {
        Some(CaptureEvent::Ready) => assert_eq!(layout, AudioLayout::Stereo),
        Some(CaptureEvent::SurroundReady(active)) => assert_eq!(active, layout),
        _ => panic!("capture startup: {:?}", capture.join()),
    }
    if !matches!(played.blocking_recv(), Some(PlaybackEvent::Ready)) {
        panic!("playback startup: {:?}", playback.join());
    }
    let mut encoder = AudioEncoder::with_layout(epoch, true, layout).unwrap();
    verify_tones(&packets, &mut captured, &mut encoder, epoch, layout, before, 0);
    capture_pause.send_replace(AudioRunState { paused: true, revision: 1 });
    play_pause.send_replace(AudioRunState { paused: true, revision: 1 });
    thread::sleep(Duration::from_millis(200));
    while captured.try_recv().is_ok() {}
    thread::sleep(Duration::from_millis(120));
    assert!(matches!(captured.try_recv(), Err(mpsc::error::TryRecvError::Empty)));
    play_pause.send_replace(AudioRunState { paused: false, revision: 2 });
    capture_pause.send_replace(AudioRunState { paused: false, revision: 2 });
    encoder.reset_after_pause().unwrap();
    verify_tones(&packets, &mut captured, &mut encoder, epoch, layout, after, 2);
    drop(capture_pause);
    drop(play_pause);
    capture.join().unwrap().unwrap();
    playback.join().unwrap().unwrap();
}
