use crate::media::{MediaControl, MediaPath, MediaStreamId};
use crate::messages::{Hello, StreamSettings, VideoCodec};
use serde::Deserialize;
use std::time::Duration;
use tokio::time::Instant;

#[derive(Clone, Copy, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DecoderCapability {
    pub codec: VideoCodec,
    pub maximum_frame_rate: i64,
    pub maximum_megabits: i64,
}

/// Each decoder entry describes a 4:2:0 path. Display cadence is measured independently.
#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ViewerVideoCapabilities {
    pub decoders: Vec<DecoderCapability>,
    #[serde(default)]
    pub main10_pq: bool,
    pub display_refresh_hz: Option<i64>,
}

impl Default for ViewerVideoCapabilities {
    fn default() -> Self {
        Self {
            decoders: vec![DecoderCapability { codec: VideoCodec::H264, maximum_frame_rate: 60, maximum_megabits: 100 }],
            main10_pq: false,
            display_refresh_hz: None,
        }
    }
}

/// The professional scenarios shared with the Apple viewer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VideoScenario {
    ClearOffice,
    HighRefresh,
    DesignGradient,
}

impl VideoScenario {
    pub fn id(self) -> &'static str {
        match self {
            Self::ClearOffice => "clearOffice",
            Self::HighRefresh => "highRefresh",
            Self::DesignGradient => "designGradient",
        }
    }

    fn ceiling(self) -> StreamSettings {
        match self {
            Self::ClearOffice => StreamSettings::new(2560, 30, 12),
            Self::HighRefresh => StreamSettings::new(2560, 120, 30),
            Self::DesignGradient => StreamSettings::new(3840, 60, 60),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Selection {
    pub settings: StreamSettings,
    pub codec: VideoCodec,
    pub main10_pq: bool,
}

impl ViewerVideoCapabilities {
    pub(super) fn select(&self, hello: &Hello, preferred: StreamSettings, advanced_allowed: bool, scenario: Option<VideoScenario>) -> Option<Selection> {
        let codecs = if matches!(scenario, Some(VideoScenario::ClearOffice | VideoScenario::DesignGradient)) {
            [VideoCodec::Hevc, VideoCodec::Av1, VideoCodec::H264]
        } else {
            [VideoCodec::Av1, VideoCodec::Hevc, VideoCodec::H264]
        };
        let mut choices = codecs
            .into_iter()
            .filter_map(|codec| self.select_codec(hello, scenario.map_or(preferred, VideoScenario::ceiling), advanced_allowed, codec, scenario));
        let first = choices.next()?;
        if scenario == Some(VideoScenario::HighRefresh) {
            // Preserve codec preference among paths with the same cadence.
            Some(choices.fold(first, |best, next| if next.settings.frames_per_second > best.settings.frames_per_second { next } else { best }))
        } else {
            Some(first)
        }
    }

    pub(super) fn select_codec(
        &self,
        hello: &Hello,
        preferred: StreamSettings,
        advanced_allowed: bool,
        codec: VideoCodec,
        scenario: Option<VideoScenario>,
    ) -> Option<Selection> {
        let offered = match codec {
            VideoCodec::Av1 => hello.av1_video_v1,
            VideoCodec::Hevc => hello.hevc_video_v1,
            VideoCodec::H264 => Some(true),
            VideoCodec::Unknown => None,
        };
        if offered != Some(true) || (codec != VideoCodec::H264 && (!advanced_allowed || hello.live_settings != Some(true))) {
            return None;
        }
        let decoder = self.decoders.iter().find(|decoder| decoder.codec == codec && decoder.maximum_frame_rate >= 10 && decoder.maximum_megabits >= 1)?;
        let extended = hello.extended_video_settings == Some(true);
        let refresh = if extended && hello.high_refresh_video_settings == Some(true) {
            if hello.higher_frame_rate_video_v1 == Some(true) { 240 } else { 60 }
        } else {
            30
        };
        let display = self.display_refresh_hz.filter(|hz| *hz >= 10).unwrap_or(60);
        let limit = StreamSettings::new(
            if extended { StreamSettings::NATIVE_LONGEST_EDGE } else { 3840 },
            refresh.min(display).min(decoder.maximum_frame_rate),
            (if refresh >= 60 {
                100
            } else if extended {
                30
            } else {
                12
            })
            .min(decoder.maximum_megabits),
        );
        let preferred = hello.maximum_video_settings.map_or(preferred, |maximum| preferred.limited_to(&maximum));
        let mut settings = preferred.limited_to(&limit);
        if !extended {
            settings.megabits = StreamSettings::LEGACY_BIT_RATES.into_iter().rev().find(|rate| *rate <= settings.megabits).unwrap_or(1);
        }
        if scenario == Some(VideoScenario::HighRefresh) && settings.frames_per_second <= 60 {
            settings.longest_edge = settings.longest_edge.min(1920);
        }
        let main10_pq = matches!(scenario, None | Some(VideoScenario::DesignGradient))
            && codec == VideoCodec::Hevc
            && self.main10_pq
            && hello.main10_encode_color_v1.as_ref() == Some(&crate::messages::VideoColorProfile::main10_pq());
        Some(Selection { settings, codec, main10_pq })
    }
}

const SAMPLE_WINDOW: Duration = Duration::from_secs(1);
const BASE_RECOVERY_HOLD: Duration = Duration::from_secs(8);
const MAX_RECOVERY_HOLD: Duration = Duration::from_secs(64);
const PROBATION: Duration = Duration::from_secs(15);

#[derive(Default)]
struct Window {
    bytes: usize,
    frames: u32,
    sustained_queue_ms: [f64; 3],
    delivery_ms: Option<f64>,
    encode_ms: Option<f64>,
    repair: bool,
}

struct Sample {
    duration: Duration,
    frames: u32,
    megabits: f64,
    delivery_ms: Option<f64>,
    rtt_growth_ms: Option<f64>,
    encode_ms: Option<f64>,
    repair: bool,
}

/// A request is a suggestion until confirmed. The chosen ceiling survives changes to the actual stream.
struct BitratePolicy {
    ceiling: i64,
    host_ceiling: Option<i64>,
    last_change: Instant,
    healthy: Duration,
    congested: Duration,
    recovery_hold: Duration,
    upgraded_at: Option<Instant>,
}

impl BitratePolicy {
    fn new(ceiling: i64, now: Instant) -> Self {
        Self {
            ceiling,
            host_ceiling: None,
            last_change: now,
            healthy: Duration::ZERO,
            congested: Duration::ZERO,
            recovery_hold: BASE_RECOVERY_HOLD,
            upgraded_at: None,
        }
    }

    fn reset_evidence(&mut self) {
        self.healthy = Duration::ZERO;
        self.congested = Duration::ZERO;
    }

    fn reset_backoff(&mut self) {
        self.recovery_hold = BASE_RECOVERY_HOLD;
        self.upgraded_at = None;
    }

    fn choose(&mut self, ceiling: i64, now: Instant) {
        self.ceiling = ceiling;
        self.last_change = now;
        self.reset_evidence();
        self.reset_backoff();
    }

    fn confirm(&mut self, requested: i64, previous: i64, applied: i64, automatic: bool, succeeded: bool, now: Instant) {
        self.last_change = now;
        self.reset_evidence();
        if !succeeded {
            if automatic && requested > previous {
                self.recovery_hold = (self.recovery_hold * 2).min(MAX_RECOVERY_HOLD);
            }
            return;
        }
        if applied < requested || self.host_ceiling.is_some_and(|ceiling| applied > ceiling) {
            self.host_ceiling = Some(applied);
        }
        if automatic && applied > previous {
            self.upgraded_at = Some(now);
        } else if automatic && applied < previous && self.upgraded_at.take().is_some_and(|at| now - at < PROBATION) {
            self.recovery_hold = (self.recovery_hold * 2).min(MAX_RECOVERY_HOLD);
        }
    }

    fn suggest(&mut self, applied: StreamSettings, sample: Sample, now: Instant) -> Option<i64> {
        if self.upgraded_at.is_some_and(|at| now - at >= PROBATION) {
            self.upgraded_at = None;
            self.recovery_hold = BASE_RECOVERY_HOLD;
        }
        // A few accepted predicted frames show the encoder has work. Silence and isolated loss
        // do not tell us that the target bitrate is filling the connection.
        if sample.frames < 3 || sample.duration > SAMPLE_WINDOW * 3 {
            self.reset_evidence();
            return None;
        }
        let current = applied.megabits as f64;
        let delivery = sample.delivery_ms.unwrap_or(0.0);
        let rtt_growth = sample.rtt_growth_ms.unwrap_or(0.0);
        let encode_budget_ms = 1_000.0 / applied.frames_per_second as f64;
        // Require delivery growth and a sustained shortfall in both bytes and
        // received pictures. A static screen or a slow encoder alone is normal.
        if now - self.last_change >= SAMPLE_WINDOW / 2
            && (SAMPLE_WINDOW / 2..=SAMPLE_WINDOW * 3 / 2).contains(&sample.duration)
            && sample.frames >= 6
            && f64::from(sample.frames) < applied.frames_per_second as f64 * sample.duration.as_secs_f64() * 0.65
            && sample.encode_ms.is_none_or(|ms| ms < encode_budget_ms * 1.1)
            && delivery >= 75.0
            && sample.megabits > 0.0
            && sample.megabits < current * 0.65
        {
            self.reset_evidence();
            let floor = current / 4.0;
            let target = (sample.megabits * 0.90).max(floor);
            let mut choices = StreamSettings::BIT_RATES.into_iter().filter(|&rate| rate < applied.megabits && rate as f64 >= floor);
            return choices.clone().rfind(|&rate| rate as f64 <= target).or_else(|| choices.next());
        }
        let saturated = sample.megabits <= current * 0.9;
        let congested = delivery >= 150.0 || rtt_growth >= 90.0 && (delivery >= 80.0 || sample.repair && saturated);
        if congested {
            self.congested += sample.duration;
            self.healthy = Duration::ZERO;
            let severe = delivery >= 500.0;
            if now - self.last_change < SAMPLE_WINDOW || (!severe && self.congested < SAMPLE_WINDOW * 2) {
                return None;
            }
            let target = if severe { current * 0.5 } else { current * 0.75 };
            // Use observed throughput to converge faster on a sustained narrow link.
            let target = target.min((sample.megabits * 1.25).ceil()).max(1.0);
            return StreamSettings::BIT_RATES.into_iter().rfind(|&rate| rate < applied.megabits && rate as f64 <= target);
        }

        self.congested = Duration::ZERO;
        let healthy = (sample.delivery_ms.is_some() || sample.rtt_growth_ms.is_some())
            && delivery < 70.0
            && rtt_growth < 50.0
            && sample.megabits >= current * 0.55
            && sample.encode_ms.is_none_or(|ms| ms < encode_budget_ms);
        if !healthy {
            self.healthy = Duration::ZERO;
            return None;
        }
        self.healthy += sample.duration;
        if self.healthy < self.recovery_hold || now - self.last_change < self.recovery_hold {
            return None;
        }
        let ceiling = self.ceiling.min(self.host_ceiling.unwrap_or(self.ceiling));
        StreamSettings::BIT_RATES.into_iter().find(|&rate| rate > applied.megabits && rate <= ceiling)
    }
}

pub(super) struct AdaptiveQuality {
    policy: BitratePolicy,
    rejected_limit: Option<i64>,
    stream: Option<MediaStreamId>,
    committed_path: Option<MediaPath>,
    window: Window,
    started: Instant,
    control_rtt_ms: Option<(f64, Instant)>,
    rtt_floor_ms: Option<(f64, Instant)>,
}

impl AdaptiveQuality {
    pub(super) fn new(ceiling: i64, now: Instant) -> Self {
        Self {
            policy: BitratePolicy::new(ceiling, now),
            rejected_limit: None,
            stream: None,
            committed_path: None,
            window: Window::default(),
            started: now,
            control_rtt_ms: None,
            rtt_floor_ms: None,
        }
    }

    pub(super) fn use_stream(&mut self, route: Option<(MediaStreamId, MediaPath)>, now: Instant) {
        let stream = route.map(|(stream, _)| stream);
        if stream != self.stream {
            if let Some((_, path)) = route
                && self.committed_path.replace(path).is_some_and(|previous| previous != path)
            {
                self.policy.reset_backoff();
            }
            self.stream = stream;
            self.window = Window::default();
            self.started = now;
            self.control_rtt_ms = None;
            self.rtt_floor_ms = None;
            self.policy.reset_evidence();
        }
    }

    pub(super) fn deadline(&self) -> Option<Instant> {
        self.stream.map(|_| self.started + SAMPLE_WINDOW)
    }

    pub(super) fn received(&mut self, stream: MediaStreamId, bytes: usize) {
        if self.stream == Some(stream) {
            self.window.bytes += bytes;
            self.window.frames += 1;
        }
    }

    pub(super) fn host_stats(&mut self, stats: &MediaControl) {
        if self.stream.is_some_and(|stream| stats.session_id == Some(stream.session_id)) {
            if stats.encode_idle != Some(true) {
                self.window.encode_ms = stats.encode_milliseconds;
            }
            if let Some(delivery_ms) = stats.delivery_milliseconds {
                self.window.delivery_ms = Some(self.window.delivery_ms.map_or(delivery_ms, |value| value.max(delivery_ms)));
            }
        }
    }

    pub(super) fn control_round_trip(&mut self, milliseconds: f64, now: Instant) {
        if self.stream.is_some() && milliseconds.is_finite() && milliseconds > 0.0 {
            self.control_rtt_ms = Some((milliseconds, now));
        }
    }

    pub(super) fn original_delay(&mut self, stream: MediaStreamId, delay: Duration) {
        if self.stream != Some(stream) || self.committed_path != Some(MediaPath::Udp) {
            return;
        }
        // At least three delayed predicted frames within this sample. The
        // third largest caps the effect of one isolated burst or outlier.
        let mut value = delay.as_secs_f64() * 1000.0;
        for slot in &mut self.window.sustained_queue_ms {
            if value > *slot {
                std::mem::swap(slot, &mut value);
            }
        }
        let floor = self.window.sustained_queue_ms[2];
        if floor >= 75.0 {
            self.window.delivery_ms = Some(self.window.delivery_ms.unwrap_or_default().max(floor));
        }
    }

    pub(super) fn repair_requested(&mut self, stream: MediaStreamId) {
        if self.stream == Some(stream) {
            self.window.repair = true;
        }
    }

    pub(super) fn record_limit_result(&mut self, limit: Option<i64>, requested: i64, accepted: bool) {
        self.rejected_limit = limit.filter(|&cap| !accepted && cap == requested);
    }

    pub(super) fn limited_suggestion(&mut self, current: i64, suggested: Option<i64>, limit: Option<i64>) -> Option<i64> {
        if self.rejected_limit != limit {
            self.rejected_limit = None;
        }
        let Some(cap) = limit else { return suggested };
        let next = suggested.unwrap_or(current).min(cap);
        (next != current && self.rejected_limit != Some(next)).then_some(next)
    }

    pub(super) fn choose(&mut self, megabits: i64, now: Instant) {
        self.rejected_limit = None;
        self.policy.choose(megabits, now);
        self.window = Window::default();
        self.started = now;
    }

    pub(super) fn confirm(&mut self, requested: i64, previous: i64, applied: i64, automatic: bool, succeeded: bool, now: Instant) {
        self.policy.confirm(requested, previous, applied, automatic, succeeded, now);
        self.window = Window::default();
        self.started = now;
    }

    pub(super) fn sample(&mut self, settings: StreamSettings, udp_rtt: Option<Duration>, ready_to_request: bool, now: Instant) -> Option<i64> {
        let started = self.started;
        let duration = now - started;
        self.started = now;
        let measured = std::mem::take(&mut self.window);
        let control_rtt = self.control_rtt_ms.take().filter(|&(_, at)| at >= started).map(|(value, _)| value);
        let rtt_ms = udp_rtt.map(|time| time.as_secs_f64() * 1_000.0).or(control_rtt);
        let rtt_growth_ms = rtt_ms.map(|rtt| {
            let floor = self.rtt_floor_ms.get_or_insert((rtt, now));
            if rtt < floor.0 || now - floor.1 > Duration::from_secs(30) {
                *floor = (rtt, now);
            }
            (rtt - floor.0).max(0.0)
        });
        if !ready_to_request {
            self.policy.reset_evidence();
            return None;
        }
        let sample = Sample {
            duration,
            frames: measured.frames,
            megabits: measured.bytes as f64 * 0.000_008 / duration.as_secs_f64(),
            delivery_ms: measured.delivery_ms,
            rtt_growth_ms,
            encode_ms: measured.encode_ms,
            repair: measured.repair,
        };
        self.policy.suggest(settings, sample, now)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use uuid::Uuid;

    #[test]
    fn only_sustained_original_delays_from_the_committed_udp_stream_contribute() {
        let now = Instant::now();
        let stream = MediaStreamId { session_id: Uuid::new_v4(), transport_epoch: 1, codec_epoch: 1 };
        let other = MediaStreamId { codec_epoch: 2, ..stream };
        let mut quality = AdaptiveQuality::new(12, now);
        quality.use_stream(Some((stream, MediaPath::Udp)), now);
        for ms in [500, 90, 12] {
            quality.original_delay(stream, Duration::from_millis(ms));
        }
        quality.original_delay(other, Duration::from_millis(130));
        assert_eq!(quality.window.delivery_ms, None);
        quality.original_delay(stream, Duration::from_millis(130));
        assert_eq!(quality.window.delivery_ms, Some(90.0));
        quality.use_stream(Some((other, MediaPath::Tcp)), now);
        for _ in 0..4 {
            quality.original_delay(other, Duration::from_millis(400));
        }
        assert_eq!(quality.window.delivery_ms, None);
    }

    fn traffic(delivery_ms: Option<f64>, megabits: f64) -> Sample {
        Sample { duration: SAMPLE_WINDOW, frames: 40, megabits, delivery_ms, rtt_growth_ms: Some(5.0), encode_ms: None, repair: false }
    }

    #[test]
    fn ticket_ceiling_clamps_only_the_current_request_and_does_not_loop_on_rejection() {
        let mut quality = AdaptiveQuality::new(30, Instant::now());
        assert_eq!(quality.limited_suggestion(15, None, Some(6)), Some(6));
        assert_eq!(quality.limited_suggestion(6, Some(8), Some(6)), None);
        assert_eq!(quality.limited_suggestion(6, Some(3), Some(6)), Some(3));
        quality.record_limit_result(Some(6), 6, false);
        assert_eq!(quality.limited_suggestion(15, None, Some(6)), None);
        assert_eq!(quality.limited_suggestion(15, Some(5), Some(6)), Some(5));
        assert_eq!(quality.limited_suggestion(15, None, Some(8)), Some(8));
        assert_eq!(quality.limited_suggestion(15, Some(20), None), Some(20));
        assert_eq!(quality.policy.ceiling, 30);
    }

    #[test]
    fn quality_selection_matches_the_paired_golden_vectors() {
        #[derive(Deserialize)]
        struct Case {
            name: String,
            viewer: ViewerVideoCapabilities,
            advertised: serde_json::Map<String, serde_json::Value>,
            user: StreamSettings,
            settings: Option<StreamSettings>,
            codec: Option<VideoCodec>,
        }
        let cases: Vec<Case> = serde_json::from_str(include_str!("../../../../protocol/fixtures/rwp-10/selections.json")).unwrap();
        for case in cases {
            let mut hello = serde_json::json!({"version":1,"name":"host","width":1280,"height":720,"canControl":false,"liveSettings":true,
                "settings":StreamSettings::new(1920,30,8)});
            hello.as_object_mut().unwrap().extend(case.advertised);
            let hello: Hello = serde_json::from_value(hello).unwrap();
            hello.validate().unwrap();
            let want = case.settings.zip(case.codec).map(|(settings, codec)| Selection { settings, codec, main10_pq: false });
            assert_eq!(case.viewer.select(&hello, case.user, true, None), want, "{}", case.name);
        }
    }

    #[test]
    fn delivery_collapse_trims_in_place_only_with_corroborating_evidence() {
        let start = Instant::now();
        let settings = StreamSettings::new(1920, 60, 12);
        let mut policy = BitratePolicy::new(12, start);
        let sample = |ms, frames, mbps, encode| Sample { frames, encode_ms: Some(encode), ..traffic(Some(ms), mbps) };
        for observation in [sample(100.0, 3, 4.0, 1.0), sample(100.0, 20, 4.0, 30.0), sample(100.0, 20, 9.0, 1.0), sample(10.0, 20, 4.0, 1.0)] {
            assert_eq!(policy.suggest(settings, observation, start + SAMPLE_WINDOW), None);
        }
        assert_eq!(policy.suggest(settings, sample(100.0, 20, 4.0, 2.0), start + SAMPLE_WINDOW), Some(3));
        assert_eq!(policy.ceiling, 12);
    }

    #[test]
    fn cuts_after_sustained_delivery_delay_and_recovers_inside_the_chosen_ceiling() {
        let start = Instant::now();
        let mut policy = BitratePolicy::new(12, start);
        let at = |second| start + Duration::from_secs(second);
        let original = StreamSettings::new(1920, 60, 12);
        assert_eq!(policy.suggest(original, traffic(Some(190.0), 4.0), at(1)), None);
        assert_eq!(policy.suggest(original, traffic(Some(210.0), 4.0), at(2)), Some(5));
        policy.confirm(5, 12, 5, true, true, at(2));
        let reduced = StreamSettings { megabits: 5, ..original };
        for second in 3..10 {
            assert_eq!(policy.suggest(reduced, traffic(Some(12.0), 4.0), at(second)), None);
        }
        assert_eq!(policy.suggest(reduced, traffic(Some(12.0), 4.0), at(10)), Some(6));
        policy.confirm(6, 5, 6, true, true, at(10));
        let raised = StreamSettings { megabits: 6, ..original };
        assert_eq!(policy.suggest(raised, traffic(Some(600.0), 3.0), at(11)), Some(3));
        policy.confirm(3, 6, 3, true, true, at(11));
        assert_eq!(policy.recovery_hold, BASE_RECOVERY_HOLD * 2);
    }

    #[test]
    fn repairs_jitter_and_a_quiet_screen_do_not_lower_quality() {
        let start = Instant::now();
        let mut policy = BitratePolicy::new(12, start);
        let settings = StreamSettings::new(1920, 60, 12);
        for second in 1..20 {
            let mut sample = traffic(Some(35.0), 10.0);
            sample.repair = second % 2 == 1;
            sample.rtt_growth_ms = Some(if sample.repair { 15.0 } else { 120.0 });
            assert_eq!(policy.suggest(settings, sample, start + Duration::from_secs(second)), None);
        }
        let idle = Sample { duration: SAMPLE_WINDOW, frames: 0, megabits: 0.0, delivery_ms: Some(600.0), rtt_growth_ms: None, encode_ms: None, repair: true };
        assert_eq!(policy.suggest(settings, idle, start + Duration::from_secs(20)), None);
    }

    #[test]
    fn a_control_rtt_spike_only_counts_in_its_own_window() {
        let start = Instant::now();
        let peer = Uuid::new_v4();
        let stream = MediaStreamId { session_id: peer, transport_epoch: 1, codec_epoch: 1 };
        let settings = StreamSettings::new(1920, 60, 12);
        let mut quality = AdaptiveQuality::new(settings.megabits, start);
        quality.use_stream(Some((stream, MediaPath::Tcp)), start);

        for second in 1..=3 {
            let end = start + SAMPLE_WINDOW * second;
            for _ in 0..5 {
                quality.received(stream, 30_000);
            }
            quality.host_stats(&MediaControl::stats(peer, None, Some(85.0)));
            if second <= 2 {
                quality.control_round_trip(if second == 1 { 20.0 } else { 200.0 }, end - Duration::from_millis(100));
            }
            assert_eq!(quality.sample(settings, None, true, end), None);
        }
    }

    #[test]
    fn a_host_clamp_bounds_upgrades_and_a_new_route_discards_old_evidence() {
        let start = Instant::now();
        let mut quality = AdaptiveQuality::new(20, start);
        let peer = Uuid::new_v4();
        let a = MediaStreamId { session_id: peer, transport_epoch: 1, codec_epoch: 1 };
        let b = MediaStreamId { transport_epoch: 2, ..a };
        quality.use_stream(Some((a, MediaPath::Udp)), start);
        quality.received(a, 1_500_000);
        quality.host_stats(&MediaControl::stats(peer, None, Some(900.0)));
        let switched = start + SAMPLE_WINDOW;
        quality.policy.recovery_hold = BASE_RECOVERY_HOLD * 2;
        quality.use_stream(None, switched);
        assert_eq!(quality.deadline(), None);
        quality.use_stream(Some((b, MediaPath::Udp)), switched);
        assert_eq!(quality.policy.recovery_hold, BASE_RECOVERY_HOLD * 2);
        let current = StreamSettings::new(1920, 60, 12);
        assert_eq!(quality.sample(current, None, true, switched + SAMPLE_WINDOW), None);
        let c = MediaStreamId { transport_epoch: 3, ..b };
        quality.use_stream(Some((c, MediaPath::Tcp)), switched + SAMPLE_WINDOW);
        assert_eq!(quality.policy.recovery_hold, BASE_RECOVERY_HOLD);
        quality.confirm(20, 12, 12, false, true, switched + SAMPLE_WINDOW);
        for second in 2..=10 {
            let at = switched + SAMPLE_WINDOW * second;
            assert_eq!(quality.policy.suggest(current, traffic(Some(10.0), 11.0), at), None);
        }
        let now = switched + SAMPLE_WINDOW * 15;
        quality.choose(5, now);
        // An older automatic request may already be on the wire when the user makes a new choice.
        quality.confirm(12, 12, 12, true, true, now + SAMPLE_WINDOW);
        assert_eq!(quality.policy.ceiling, 5);
        assert_eq!(quality.policy.host_ceiling, Some(12));
    }
}
