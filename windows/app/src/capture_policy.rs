//! Capture decisions independent of COM and Win32. Count only samples submitted
//! to an encoder, never idle desktop ticks, pause time, or withheld frame credit.
use quietdesk_core::messages::StreamSettings;
use std::time::{Duration, Instant};

// The viewer waits 30 seconds from TLS readiness. ID authorization can use 10
// seconds before capture starts. Reserve time for scheduling and Hello delivery.
pub(crate) const DISPLAY_STARTUP_BUDGET: Duration = Duration::from_secs(14);
pub(crate) const CODEC_PROBE_BUDGET: Duration = Duration::from_secs(3);

/// A GDI display can have no DXGI output, or its adapter can reject D3D11.
/// Retain the selected adapter for an independent probe even in those cases.
pub(crate) fn gdi_encoding_device<A, D>(
    monitor_adapter: Option<A>,
    mut create: impl FnMut(Option<&A>) -> Option<D>,
    adapter_of: impl FnOnce(&D) -> Option<A>,
) -> (Option<D>, Option<A>) {
    if let Some(adapter) = monitor_adapter
        && let Some(device) = create(Some(&adapter))
    {
        return (Some(device), Some(adapter));
    }
    let device = create(None);
    let adapter = device.as_ref().and_then(adapter_of);
    (device, adapter)
}

/// The scaler belongs to the video stream, but its input texture belongs to the
/// capture source. Drawing the cursor into the desktop releases only the latter.
pub(crate) fn bind_gpu_capture<S, E>(cached: Option<S>, create: impl FnOnce() -> Result<S, E>, bind: impl FnOnce() -> Result<(), E>) -> Result<S, E> {
    let scaler = match cached {
        Some(scaler) => scaler,
        None => create()?,
    };
    bind()?;
    Ok(scaler)
}

/// A transform may keep an input sample after reporting its encoded output.
/// Only the scaler's output is reusable. Each submitted snapshot belongs to
/// the sample until Media Foundation releases it, even across encoder resets.
pub(crate) enum EncoderInput<'a, T> {
    Scaled(&'a T),
    Pixels(&'a [u8]),
}

impl<T> EncoderInput<'_, T> {
    pub(crate) fn prepare<E>(
        self,
        ready: bool,
        allocate: impl FnOnce(Option<&[u8]>) -> Result<T, E>,
        copy: impl FnOnce(&T, &T) -> Result<(), E>,
    ) -> Result<Option<T>, E> {
        if !ready {
            return Ok(None);
        }
        match self {
            Self::Pixels(pixels) => allocate(Some(pixels)).map(Some),
            Self::Scaled(source) => {
                let snapshot = allocate(None)?;
                copy(&snapshot, source)?;
                Ok(Some(snapshot))
            }
        }
    }
}

#[derive(Debug, Copy, Clone, Default, PartialEq, Eq)]
pub(crate) struct CodecSupport {
    pub(crate) hevc: bool,
    pub(crate) main10: bool,
    pub(crate) av1: bool,
}

/// Resolve the full offer once. A timeout must not leave earlier codecs advertised
/// if the capture thread has switched to software encoding.
#[derive(Default)]
pub(crate) struct CodecProbes(Option<CodecSupport>);

impl CodecProbes {
    pub(crate) async fn resolve(
        &mut self,
        budget: Duration,
        start: impl FnOnce(tokio::sync::oneshot::Sender<CodecSupport>),
        on_timeout: impl FnOnce(),
    ) -> CodecSupport {
        if let Some(support) = self.0 {
            return support;
        }
        let (reply, answer) = tokio::sync::oneshot::channel();
        start(reply);
        let support = match tokio::time::timeout(budget, answer).await {
            Ok(result) => result.unwrap_or_default(),
            Err(_) => {
                on_timeout();
                CodecSupport::default()
            }
        };
        self.0 = Some(support);
        support
    }
}

pub(crate) fn hardware_quality_vs_speed(width: u32, height: u32, rate: u32) -> u32 {
    let pixels_per_sec = (u64::from(width) * u64::from(height)).saturating_mul(u64::from(rate));
    if pixels_per_sec > 1920 * 1080 * 60 { 33 } else { 50 }
}

/// Keep the requested native setting when a smaller edge yields the same pixels.
pub(crate) fn encoder_candidates(settings: StreamSettings, source: (usize, usize)) -> Vec<((u32, u32), StreamSettings)> {
    let mut candidates = Vec::new();
    for edge in std::iter::once(settings.longest_edge).chain([3840, 2560, 1920, 1280].into_iter().filter(|edge| *edge < settings.longest_edge)) {
        let applied = StreamSettings { longest_edge: edge, ..settings };
        let size = applied.dimensions(source.0 as u32, source.1 as u32);
        if !candidates.iter().any(|(previous, _)| *previous == size) {
            candidates.push((size, applied));
        }
    }
    candidates
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Progress {
    Continue,
    Restart,
    Stop,
}

#[derive(Default)]
pub(crate) struct EncoderProgress {
    unanswered: u8,
    retried: bool,
}

impl EncoderProgress {
    pub(crate) fn submitted(&mut self, usable_output: bool, refused_idrs: u32) -> Progress {
        if usable_output {
            *self = Self::default();
            return Progress::Continue;
        }
        self.unanswered = self.unanswered.saturating_add(1);
        if self.unanswered < 12 && refused_idrs < 3 {
            return Progress::Continue;
        }
        self.unanswered = 0;
        if std::mem::replace(&mut self.retried, true) { Progress::Stop } else { Progress::Restart }
    }
}

/// Repeated DXGI errors on an unchanged desktop shouldn't force every new
/// stream through the same driver. A new desktop session gets a new policy.
#[derive(Default)]
pub(crate) struct Recovery {
    fault: Option<(u32, Instant)>,
    fallback: Option<(u32, Instant)>,
    last_rebind: Option<(u32, Instant)>,
    probe_at: Option<Instant>,
}

impl Recovery {
    const COOLDOWN: Duration = Duration::from_secs(30);

    pub(crate) fn lost(&mut self, display: u32, now: Instant) {
        if self.fault.is_some_and(|(id, at)| id == display && now.saturating_duration_since(at) < Duration::from_secs(5)) {
            self.fallback = Some((display, now + Self::COOLDOWN));
        }
        self.fault = Some((display, now));
    }

    pub(crate) fn prefer_gdi(&self, display: u32, now: Instant) -> bool {
        self.fallback.is_some_and(|(id, until)| id == display && now < until)
    }

    /// A lost duplication interface need not retire a healthy encoder. Bound
    /// immediate reopens even if the replacement fails on its very next frame.
    pub(crate) fn begin_rebind(&mut self, display: u32, now: Instant) -> bool {
        if self.last_rebind.is_some_and(|(id, at)| id == display && now.saturating_duration_since(at) < Duration::from_secs(2)) {
            return false;
        }
        self.last_rebind = Some((display, now));
        true
    }

    pub(crate) fn gdi_started(&mut self, display: u32, now: Instant) {
        self.probe_at = Some(match self.fallback {
            Some((id, until)) if display == id && now < until => until,
            _ => now + Self::COOLDOWN,
        });
    }

    /// Run only on an active, eligible GDI stream. An unsuccessful probe
    /// leaves the working source in place for the entire next cooldown.
    pub(crate) fn begin_probe(&mut self, now: Instant) -> bool {
        if self.probe_at.is_none_or(|due| now < due) {
            return false;
        }
        self.probe_at = Some(now + Self::COOLDOWN);
        true
    }
}

/// Media Foundation timestamps are measured in 100 ns units.
pub(crate) struct SampleClock {
    pub(crate) frame_duration: i64,
    last_submitted: Option<(Instant, i64)>,
    next_floor: i64,
}

impl SampleClock {
    pub(crate) fn new(rate: u32) -> Self {
        Self { frame_duration: 10_000_000 / i64::from(rate), last_submitted: None, next_floor: 0 }
    }

    pub(crate) fn first_frame(&self) -> bool {
        self.last_submitted.is_none() && self.next_floor == 0
    }

    pub(crate) fn submit(&mut self, now: Instant) -> i64 {
        let time = match self.last_submitted {
            None => self.next_floor,
            Some((at, prev)) => {
                let elapsed = now.saturating_duration_since(at).as_nanos().min(i64::MAX as u128) as i64 / 100;
                // Below 7 fps the nominal duration itself exceeds the credit cap.
                let max_step = (self.frame_duration * 8).min(1_500_000).max(self.frame_duration);
                prev.saturating_add(elapsed.clamp(self.frame_duration, max_step))
            }
        };
        self.last_submitted = Some((now, time));
        time
    }

    pub(crate) fn finish_probe(&mut self) {
        if let Some((_, time)) = self.last_submitted.take() {
            self.next_floor = time.saturating_add(self.frame_duration);
        }
    }
}

#[derive(Default)]
pub(crate) struct StaticRefinement {
    remaining: usize,
    due_at: Option<Instant>,
}

impl StaticRefinement {
    const DELAYS: [Duration; 3] = [Duration::from_millis(200), Duration::from_millis(250), Duration::from_millis(450)];

    pub(crate) fn note_change(&mut self, now: Instant) {
        self.remaining = Self::DELAYS.len();
        self.due_at = Some(now + Self::DELAYS[0]);
    }

    pub(crate) fn reset(&mut self) {
        *self = Self::default();
    }

    pub(crate) fn next_wait(&self, now: Instant) -> Option<Duration> {
        self.due_at.map(|due| due.saturating_duration_since(now))
    }

    pub(crate) fn poll_due(&mut self, now: Instant, pipeline_idle: bool) -> bool {
        if self.next_wait(now) != Some(Duration::ZERO) {
            return false;
        }
        if !pipeline_idle {
            self.due_at = Some(now + Duration::from_millis(50));
            return false;
        }
        self.remaining -= 1;
        self.due_at = Self::DELAYS.get(Self::DELAYS.len() - self.remaining).map(|delay| now + *delay);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retained_encoder_inputs_survive_later_frames_and_scaler_replacement() {
        use std::cell::Cell;
        use std::rc::Rc;

        // A transform can return all output credits but still retain an older
        // sample. In particular, picture six must not overwrite picture one.
        let mut scaler = Rc::new(Cell::new(0));
        let mut retained = Vec::new();
        for frame in 1..=12 {
            if frame == 7 {
                scaler = Rc::new(Cell::new(0));
            }
            scaler.set(frame);
            let input = EncoderInput::Scaled(&scaler)
                .prepare(
                    true,
                    |pixels| {
                        assert!(pixels.is_none());
                        Ok::<_, ()>(Rc::new(Cell::new(0)))
                    },
                    |snapshot, source| {
                        snapshot.set(source.get());
                        Ok(())
                    },
                )
                .unwrap()
                .unwrap();
            // Simulate the sample retaining a COM reference after submission.
            retained.push(input.clone());
            drop(input);
        }
        scaler.set(99);
        assert_eq!(retained.iter().map(|frame| frame.get()).collect::<Vec<_>>(), (1..=12).collect::<Vec<_>>());
        assert!(retained.iter().all(|frame| Rc::strong_count(frame) == 1));
    }

    #[test]
    fn hardware_input_skips_full_queues_and_never_publishes_failed_copies() {
        let input = || EncoderInput::Scaled(&7);
        assert_eq!(input().prepare::<()>(false, |_| panic!("allocated without credit"), |_, _| panic!("copied without credit")), Ok(None));
        assert_eq!(input().prepare(true, |_| Err("allocation"), |_, _| panic!("copied without a texture")), Err("allocation"));
        assert_eq!(input().prepare(true, |_| Ok(1), |_, _| Err("device mismatch")), Err("device mismatch"));
        let upload = EncoderInput::Pixels(&[16, 128]);
        assert_eq!(upload.prepare::<()>(true, |bytes| Ok(bytes.unwrap().to_vec()), |_, _| panic!("copied CPU upload")), Ok(Some(vec![16, 128])));
    }

    #[test]
    fn switching_back_to_an_independent_cursor_rebinds_capture_even_with_a_cached_scaler() {
        let mut bindings = 0;
        let mut bind = || {
            bindings += 1;
            Ok::<_, ()>(())
        };
        let scaler = bind_gpu_capture(None, || Ok(17), &mut bind).unwrap();
        let scaler = bind_gpu_capture(Some(scaler), || panic!("unnecessary scaler rebuild"), &mut bind).unwrap();
        assert_eq!((bindings, scaler), (2, 17));
        assert!(bind_gpu_capture(Some(scaler), || Ok(23), || Err(())).is_err());
        assert!(bind_gpu_capture::<u32, _>(None, || Err(()), || panic!("bound a texture without a scaler")).is_err());
    }

    #[test]
    fn gdi_probe_follows_the_opened_adapter_even_after_fallback() {
        for monitor in [None, Some(1), Some(2)] {
            let (device, probe) = gdi_encoding_device(
                monitor,
                |adapter| match adapter {
                    Some(&1) => None,
                    Some(&id) => Some((id, "monitor")),
                    None => Some((3, "default")),
                },
                |device| Some(device.0),
            );
            let expected = if monitor == Some(2) { (2, "monitor") } else { (3, "default") };
            assert_eq!(device, Some(expected));
            assert_eq!(probe, Some(expected.0));
        }
        // A failed optional lookup preserves a usable H.264 device. GDI can
        // also run entirely without GPU support.
        assert_eq!(gdi_encoding_device(None::<u8>, |_| Some(7), |_| None), (Some(7), None));
        assert_eq!(gdi_encoding_device(Some(1), |_| None::<u8>, |_| panic!()), (None, None));
    }

    #[test]
    fn initial_display_and_codec_deadlines_fit_after_id_authorization() {
        let authorization = Duration::from_secs(10);
        let viewer_deadline = Duration::from_secs(30);
        assert!(authorization + DISPLAY_STARTUP_BUDGET + CODEC_PROBE_BUDGET < viewer_deadline);
    }

    #[tokio::test]
    async fn a_stalled_probe_falls_back_once_and_late_results_cannot_change_hello() {
        let mut probes = CodecProbes::default();
        let mut stalled = None;
        let mut fallback = false;
        let result = probes.resolve(Duration::from_millis(10), |tx| stalled = Some(tx), || fallback = true).await;
        assert!(fallback);
        assert_eq!(result, CodecSupport::default());
        assert!(stalled.unwrap().send(CodecSupport { hevc: true, main10: true, av1: true }).is_err());
        assert_eq!(probes.resolve(CODEC_PROBE_BUDGET, |_| panic!(), || panic!()).await, result);
    }

    #[tokio::test]
    async fn a_successful_probe_is_reused_for_every_codec_in_hello() {
        let mut probes = CodecProbes::default();
        let support = CodecSupport { hevc: true, main10: false, av1: true };
        assert_eq!(probes.resolve(CODEC_PROBE_BUDGET, |tx| tx.send(support).unwrap(), || panic!()).await, support);
        assert_eq!(probes.resolve(CODEC_PROBE_BUDGET, |_| panic!(), || panic!()).await, support);
    }

    #[test]
    fn hardware_speed_changes_above_full_hd_at_sixty_fps() {
        assert_eq!(hardware_quality_vs_speed(1280, 720, 60), 50);
        assert_eq!(hardware_quality_vs_speed(1920, 1080, 60), 50);
        assert_eq!(hardware_quality_vs_speed(1920, 1080, 61), 33);
        assert_eq!(hardware_quality_vs_speed(2560, 1440, 60), 33);
        assert_eq!(hardware_quality_vs_speed(3840, 2160, 15), 50);
        assert_eq!(hardware_quality_vs_speed(3840, 2160, 30), 33);
        assert_eq!(hardware_quality_vs_speed(3840, 2160, 60), 33);
    }

    #[test]
    fn encoder_sizes_keep_native_and_never_upscale_or_repeat() {
        let native = StreamSettings::new(8192, 60, 100);
        let candidates = encoder_candidates(native, (3840, 2160));
        assert_eq!(candidates[0], ((3840, 2160), native));
        assert_eq!(candidates.iter().map(|(size, _)| *size).collect::<Vec<_>>(), [(3840, 2160), (2560, 1440), (1920, 1080), (1280, 720)]);
        let capped = StreamSettings::new(1920, 60, 20);
        assert_eq!(encoder_candidates(capped, (2160, 3840))[0], ((1080, 1920), capped));
        assert_eq!(encoder_candidates(native, (1024, 768)), [((1024, 768), native)]);
    }

    #[test]
    fn sample_clock_bounds_elapsed_time_and_excludes_probe_latency() {
        let at = Instant::now();
        let mut clock = SampleClock::new(60);
        assert!(clock.first_frame());
        assert_eq!(clock.submit(at), 0);
        clock.finish_probe();
        assert!(!clock.first_frame());
        let now = at + Duration::from_secs(2);
        assert_eq!(clock.submit(now), 166_666);
        assert_eq!(clock.submit(now), 333_332);
        assert_eq!(clock.submit(now + Duration::from_millis(100)), 1_333_332);
        assert_eq!(clock.submit(now + Duration::from_secs(1)), 2_666_660);
        for (rate, step) in [(30, 1_500_000), (1, 10_000_000)] {
            let mut clock = SampleClock::new(rate);
            assert_eq!(clock.submit(at), 0);
            assert_eq!(clock.submit(now), step);
        }
    }

    #[test]
    fn refinement_defers_motion_and_backpressure_then_stops() {
        let start = Instant::now();
        let at = |ms| start + Duration::from_millis(ms);
        let mut state = StaticRefinement::default();
        assert_eq!(state.next_wait(start), None);
        state.note_change(start);
        state.note_change(at(100));
        assert_eq!(state.next_wait(at(200)), Some(Duration::from_millis(100)));
        assert!(!state.poll_due(at(299), true));
        assert!(!state.poll_due(at(300), false));
        assert!(!state.poll_due(at(349), true));
        for ms in [350, 600, 1050] {
            assert!(!state.poll_due(at(ms - 1), true));
            assert!(state.poll_due(at(ms), true));
        }
        assert_eq!(state.next_wait(at(1050)), None);
        assert!(!state.poll_due(at(2000), true));
        state.note_change(at(2100));
        state.reset();
        assert!(!state.poll_due(at(2500), true));
    }

    #[test]
    fn stalled_software_transform_has_one_retry_then_stops() {
        let mut watch = EncoderProgress::default();
        for last in [Progress::Restart, Progress::Stop] {
            for _ in 1..12 {
                assert_eq!(watch.submitted(false, 0), Progress::Continue);
            }
            assert_eq!(watch.submitted(false, 0), last);
        }
    }

    #[test]
    fn queued_idr_restores_the_recovery_budget() {
        let mut watch = EncoderProgress::default();
        assert_eq!(watch.submitted(false, 3), Progress::Restart);
        assert_eq!(watch.submitted(true, 0), Progress::Continue);
        assert_eq!(watch.submitted(false, 3), Progress::Restart);
    }

    #[test]
    fn periodic_access_loss_can_rebind_without_entering_gdi() {
        let mut recovery = Recovery::default();
        let start = Instant::now();
        // Two successive intervals straddle the five-second fallback threshold.
        for ms in [0, 5011, 10008] {
            let now = start + Duration::from_millis(ms);
            assert!(recovery.begin_rebind(7, now));
            assert!(!recovery.begin_rebind(7, now + Duration::from_millis(50)));
            assert!(!recovery.prefer_gdi(7, now));
        }
        assert!(recovery.begin_rebind(8, start + Duration::from_millis(10009)));
    }

    #[test]
    fn failed_reopens_retry_on_the_live_gdi_stream_after_cooldown() {
        let start = Instant::now();
        let mut recovery = Recovery::default();
        for ms in [0, 5011, 10008] {
            let now = start + Duration::from_millis(ms);
            assert!(recovery.begin_rebind(7, now));
            recovery.lost(7, now);
        }
        let failed = start + Duration::from_millis(10008);
        assert!(recovery.prefer_gdi(7, failed));
        recovery.gdi_started(7, failed + Duration::from_millis(200));
        for seconds in [30, 60] {
            let due = failed + Duration::from_secs(seconds);
            assert!(!recovery.begin_probe(due - Duration::from_millis(1)));
            assert!(recovery.begin_probe(due));
            assert!(!recovery.begin_probe(due + Duration::from_millis(1)));
        }
    }

    #[test]
    fn initial_gdi_and_switched_display_get_their_own_retry_deadline() {
        let mut recovery = Recovery::default();
        let start = Instant::now();
        assert!(!recovery.begin_probe(start));
        recovery.gdi_started(7, start);
        recovery.gdi_started(8, start + Duration::from_secs(10));
        assert!(!recovery.begin_probe(start + Duration::from_secs(30)));
        assert!(recovery.begin_probe(start + Duration::from_secs(40)));
    }

    #[test]
    fn driver_fallback_is_scoped_to_the_same_display_and_expires() {
        let start = Instant::now();
        let mut policy = Recovery::default();
        policy.lost(7, start);
        policy.lost(5, start);
        assert!(!policy.prefer_gdi(5, start));
        policy.lost(5, start + Duration::from_secs(8));
        assert!(!policy.prefer_gdi(5, start + Duration::from_secs(9)));
        policy.lost(5, start + Duration::from_secs(9));
        assert!(policy.prefer_gdi(5, start + Duration::from_secs(9)));
        assert!(!policy.prefer_gdi(7, start + Duration::from_secs(9)));
        assert!(!policy.prefer_gdi(5, start + Duration::from_secs(39)));
    }
}
