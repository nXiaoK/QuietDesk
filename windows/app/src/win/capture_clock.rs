use std::time::{Duration, Instant};

pub(super) struct CaptureCadence {
    interval: Duration,
    due: Instant,
    retry_at: Instant,
}

impl CaptureCadence {
    pub(super) fn new(now: Instant, fps: u32) -> Self {
        Self { interval: Duration::from_secs_f64(1.0 / f64::from(fps)), due: now, retry_at: now }
    }

    pub(super) fn resume(&mut self, now: Instant) {
        self.due = now;
        self.retry_at = now;
    }

    pub(super) fn wait(&self, now: Instant) -> Duration {
        self.due.max(self.retry_at).saturating_duration_since(now)
    }

    pub(super) fn frame_wait(&self) -> Duration {
        self.interval.min(Duration::from_millis(50))
    }

    // A pointer notification can return immediately without a picture. Keep the
    // desktop slot due, but wait on the command channel before trying again.
    pub(super) fn defer_retry(&mut self, now: Instant) {
        self.retry_at = now + Duration::from_millis(2);
    }

    pub(super) fn take_slot(&mut self, now: Instant) -> bool {
        let Some(late) = now.checked_duration_since(self.due) else { return false };
        // Preserve cadence through small wake-up jitter and skip the backlog after a stall.
        self.due = if late <= self.interval / 4 { self.due + self.interval } else { now + self.interval };
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn idle_retries_preserve_the_slot_and_resume_clears_the_delay() {
        let now = Instant::now();
        let mut cadence = CaptureCadence::new(now, 60);
        let ms = Duration::from_millis;
        assert_eq!(cadence.frame_wait().as_millis(), 16);
        assert_eq!(CaptureCadence::new(now, 10).frame_wait(), ms(50));
        assert_eq!(cadence.wait(now + ms(16)), Duration::ZERO);
        cadence.defer_retry(now + ms(16));
        assert_eq!(cadence.wait(now + ms(17)), ms(1));
        assert_eq!(cadence.wait(now + ms(18)), Duration::ZERO);
        assert!(cadence.take_slot(now + ms(18)));
        assert_eq!(cadence.wait(now + ms(18)), cadence.interval);
        cadence.defer_retry(now + ms(40));
        cadence.resume(now + ms(41));
        assert_eq!(cadence.wait(now + ms(41)), Duration::ZERO);
    }

    #[test]
    fn cadence_does_not_compound_wake_jitter_or_replay_missed_slots() {
        let start = Instant::now();
        for fps in [60, 90, 120] {
            let mut cadence = CaptureCadence::new(start, fps);
            let interval = cadence.interval;
            let jitter = Duration::from_micros(350);
            for slot in 0..fps {
                let due = start + interval * slot;
                assert!(cadence.take_slot(due + jitter));
                assert!(!cadence.take_slot(due + jitter * 2));
                assert_eq!(cadence.wait(due + jitter), interval - jitter);
            }
            let resumed = start + Duration::from_secs(2);
            assert!(cadence.take_slot(resumed));
            assert!(!cadence.take_slot(resumed + jitter));
            assert!(cadence.take_slot(resumed + interval));
            cadence.resume(resumed);
            assert!(cadence.take_slot(resumed));
        }
    }
}
