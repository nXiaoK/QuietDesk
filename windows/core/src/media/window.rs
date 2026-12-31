//! Negotiated capture credits and the encoded-byte budget shared by the video queues.
use super::MediaControl;
use std::time::Duration;
use tokio::time::Instant;

pub const LEGACY_FRAMES: usize = 3;
pub const STATIC_FRAMES: usize = 6;
pub const MAX_DYNAMIC_FRAMES: usize = 24;
pub const MAX_BUFFERED_BYTES: usize = 32 * 1024 * 1024;

/// Cap new capture credits from the uncongested delivery time. Using the
/// inflated RTT to grant more credits would feed a growing network queue.
#[derive(Default)]
pub(crate) struct DeliveryWindow {
    baseline: Option<(Duration, Instant)>,
    last: Option<Instant>,
    delayed: u8,
    held: Option<(Duration, Instant)>,
}

impl DeliveryWindow {
    pub fn observe(&mut self, elapsed: Duration, now: Instant) {
        if elapsed >= Duration::from_secs(5) || self.last.is_some_and(|last| now < last) {
            return;
        }
        if self.last.is_some_and(|last| now - last > Duration::from_millis(500)) {
            *self = Self::default();
        }
        self.last = Some(now);
        if let Some((floor, since)) = self.baseline
            && now - since <= Duration::from_secs(15)
            && elapsed > floor
        {
            self.delayed = if elapsed - floor >= Duration::from_millis(50) { self.delayed.saturating_add(1) } else { 0 };
            if self.delayed >= 3 {
                self.held = Some((floor, now + Duration::from_secs(1)));
            }
        } else {
            self.baseline = Some((elapsed, now));
            self.delayed = 0;
        }
    }

    pub fn cap(&self, credits: usize, fps: i64, now: Instant) -> usize {
        let Some((baseline, _)) = self.held.filter(|(_, until)| *until > now) else { return credits };
        let allowance = (baseline.as_secs_f64() * fps.clamp(1, 240) as f64).ceil() as usize + 2;
        credits.min(allowance.max(LEGACY_FRAMES))
    }
}

#[derive(Clone, Copy, Default)]
pub(crate) struct CaptureLimits {
    pub dynamic: bool,
    advertised: Option<usize>,
}

impl CaptureLimits {
    pub fn from_request(request: &MediaControl) -> Self {
        Self {
            dynamic: request.dynamic_frame_window == Some(true),
            advertised: request.receive_frame_window.map(|value| value.clamp(1, STATIC_FRAMES as i64) as usize),
        }
    }

    pub fn credits(self, fps: i64, rtt: Option<Duration>) -> usize {
        if !self.dynamic {
            return self.advertised.map_or(LEGACY_FRAMES, |value| value.min(if fps >= 60 { STATIC_FRAMES } else { 4 }));
        }
        let fps = fps.clamp(1, 240);
        let baseline = if fps > 60 {
            8
        } else if fps == 60 {
            STATIC_FRAMES
        } else {
            4
        };
        let seconds = rtt.unwrap_or_default().as_secs_f64().min(1.0);
        baseline.max((fps as f64 * seconds * 1.5).ceil() as usize + 3).min(MAX_DYNAMIC_FRAMES)
    }
}

#[derive(Default)]
pub(crate) struct RoundTrips {
    control: Option<(Instant, Duration)>,
    udp: Option<Duration>,
}

impl RoundTrips {
    pub fn record_control(&mut self, now: Instant, milliseconds: f64) {
        if let Ok(duration) = Duration::try_from_secs_f64(milliseconds / 1000.0)
            && !duration.is_zero()
        {
            self.control = Some((now, duration));
        }
    }

    pub fn effective(&mut self, now: Instant, active_udp: bool, measured_udp: Option<Duration>) -> Option<Duration> {
        if let Some(measurement) = measured_udp {
            self.udp = Some(measurement);
        }
        let ctrl = self.control.filter(|(at, _)| now.duration_since(*at) <= Duration::from_secs(15)).map(|(_, value)| value);
        if active_udp { ctrl.max(self.udp) } else { ctrl.or(self.udp) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sustained_delivery_growth_limits_only_new_credits_and_expires_after_silence() {
        let mut window = DeliveryWindow::default();
        let start = Instant::now();
        let at = |ms| start + Duration::from_millis(ms);
        for (t, ms) in [(0, 32), (16, 140), (32, 33), (48, 120), (64, 150)] {
            window.observe(Duration::from_millis(ms), at(t));
        }
        assert_eq!(window.cap(20, 60, at(65)), 20);
        window.observe(Duration::from_millis(160), at(80));
        assert_eq!(window.cap(20, 60, at(81)), 4);
        assert_eq!(window.cap(2, 60, at(82)), 2);
        assert_eq!(window.cap(20, 60, at(1100)), 20);
        for i in 0..6 {
            window.observe(Duration::from_millis(180), at(1150 + i * 16));
        }
        assert_eq!(window.cap(20, 60, at(1300)), 20);
    }

    #[test]
    fn capture_credits_follow_the_first_request_and_measured_round_trip() {
        let mut request = crate::media::ViewerMedia::request();
        assert_eq!(CaptureLimits::from_request(&request).credits(60, None), 3);
        request.receive_frame_window = Some(i64::MAX);
        let fixed = CaptureLimits::from_request(&request);
        assert_eq!((fixed.credits(30, None), fixed.credits(60, Some(Duration::from_secs(1)))), (4, 6));
        request.dynamic_frame_window = Some(true);
        let dynamic = CaptureLimits::from_request(&request);
        for (fps, ms, expected) in [(30, 0, 4), (60, 0, 6), (120, 0, 8), (60, 50, 8), (60, 200, 21), (60, 250, 24), (240, 2000, 24)] {
            assert_eq!(dynamic.credits(fps, Some(Duration::from_millis(ms))), expected);
        }
    }

    #[test]
    fn only_recent_control_measurements_and_observed_datagram_round_trips_set_the_target() {
        let now = Instant::now();
        let mut rtt = RoundTrips::default();
        assert_eq!(rtt.effective(now, true, None), None);
        rtt.record_control(now, 100.0);
        let udp = Duration::from_millis(150);
        assert_eq!(rtt.effective(now, true, Some(udp)), Some(udp));
        assert_eq!(rtt.effective(now, false, None), Some(Duration::from_millis(100)));
        rtt.record_control(now, f64::NAN);
        assert_eq!(rtt.effective(now + Duration::from_secs(16), false, None), Some(udp));
    }
}
