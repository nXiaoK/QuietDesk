//! Viewer UDP cooldown and proof of recovery while reliable video remains usable.
use std::collections::VecDeque;
use std::time::Duration;
use tokio::time::Instant;

const BACKOFF: [Duration; 4] = [Duration::from_secs(30), Duration::from_secs(60), Duration::from_secs(120), Duration::from_secs(300)];
const STABLE: Duration = Duration::from_secs(300);

#[derive(Clone, Copy)]
pub(super) enum Failure {
    Liveness,
    Interrupted,
    InvalidRecord,
    Other,
}

/// Match the Swift relay recovery window. Arrival bursts and older challenges
/// do not establish that a new media path can carry sustained traffic.
#[derive(Default)]
pub(super) struct Evidence(VecDeque<(Instant, Instant, bool)>);

impl Evidence {
    pub fn record(&mut self, sent: Instant, received: Instant, full: bool) {
        if let Some(&(previous, last, _)) = self.0.back() {
            if sent <= previous || received < last {
                return;
            }
            if received - last > Duration::from_millis(650) {
                self.0.clear();
            }
        }
        self.0.retain(|&(_, at, _)| received - at <= Duration::from_millis(1500));
        if self.0.len() == 32 {
            self.0.pop_front();
        }
        self.0.push_back((sent, received, full));
    }

    fn sustained(&self, now: Instant) -> bool {
        let (Some(first), Some(last)) = (self.0.front(), self.0.back()) else { return false };
        self.0.len() >= 3
            && now >= last.1
            && now - last.1 <= Duration::from_millis(450)
            && last.0 - first.0 >= Duration::from_millis(600)
            && last.1 - first.1 >= Duration::from_millis(600)
    }

    pub fn ready(&self, now: Instant) -> bool {
        self.sustained(now) && self.0.iter().filter(|sample| sample.2).take(2).count() == 2
    }

    pub fn small_only(&self, now: Instant) -> bool {
        self.sustained(now) && !self.0.iter().any(|sample| sample.2)
    }
}

#[derive(Default)]
pub(super) struct Recovery {
    failures: usize,
    next: Option<Instant>,
    selected: Option<Instant>,
    committed: Option<Instant>,
    regular: Option<Instant>,
    paused_at: Option<Instant>,
}

impl Recovery {
    pub fn deadline(&self) -> Option<Instant> {
        if self.paused_at.is_none() { self.next } else { None }
    }

    pub fn selected(&mut self, now: Instant) {
        self.next = None;
        self.regular = None;
        self.selected = Some(self.paused_at.unwrap_or(now));
    }

    pub fn relay_committed(&mut self, udp: bool, now: Instant) {
        if udp && self.selected.is_some() {
            self.committed.get_or_insert(now);
        } else if !udp && let Some(at) = &mut self.next {
            *at = (*at).max(now + Duration::from_secs(2));
        }
    }

    pub fn failed(&mut self, now: Instant, cause: Failure) {
        let now = self.paused_at.unwrap_or(now);
        if let Some(regular) = self.regular.take() {
            self.next = Some(regular.max(now + Duration::from_secs(5)));
            return;
        }
        if self.selected.take().is_some_and(|at| now.saturating_duration_since(at) >= STABLE) {
            self.failures = 0;
        }
        let step = self.failures.min(BACKOFF.len() - 1);
        self.failures = (self.failures + 1).min(BACKOFF.len());
        self.next = Some(now + BACKOFF[step]);
        if self.committed.take().is_some_and(|at| now.saturating_duration_since(at) >= Duration::from_secs(5)) {
            let seconds = match cause {
                Failure::Liveness => [5, 10, 20, 30][step],
                Failure::Interrupted => [15, 30, 60, 120][step],
                Failure::Other | Failure::InvalidRecord => return,
            };
            self.regular = self.next;
            self.next = Some(now + Duration::from_secs(seconds));
        }
    }

    pub fn pause(&mut self, paused: bool, now: Instant) {
        if paused {
            self.paused_at.get_or_insert(now);
        } else if let Some(start) = self.paused_at.take() {
            let freeze = |at: &mut Instant| *at += now.saturating_duration_since(start);
            self.next.iter_mut().for_each(freeze);
            self.selected.iter_mut().for_each(freeze);
            self.committed.iter_mut().for_each(freeze);
            self.regular.iter_mut().for_each(freeze);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn early_relay_checks_need_committed_playback_and_do_not_consume_two_retries() {
        let start = Instant::now();
        for (cause, seconds) in [(Failure::Liveness, 5), (Failure::Interrupted, 15), (Failure::Other, 30)] {
            let mut path = Recovery::default();
            path.selected(start);
            path.relay_committed(true, start);
            path.relay_committed(true, start + Duration::from_secs(7));
            let lost = start + Duration::from_secs(8);
            path.failed(lost, cause);
            assert_eq!(path.deadline(), Some(lost + Duration::from_secs(seconds)));
            path.pause(true, lost);
            path.pause(false, lost + Duration::from_secs(10));
            let check = lost + Duration::from_secs(seconds + 10);
            assert_eq!(path.deadline(), Some(check));
            path.failed(check + Duration::from_secs(1), Failure::Liveness);
            if seconds < 30 {
                assert_eq!(path.deadline(), Some(lost + Duration::from_secs(40)));
                assert_eq!(path.failures, 1);
            } else {
                assert_eq!(path.deadline(), Some(check + Duration::from_secs(61)));
            }
        }
    }

    #[test]
    fn stale_small_repeated_and_batched_echoes_cannot_displace_tcp() {
        let start = Instant::now();
        let at = |millis| start + Duration::from_millis(millis);
        let mut proof = Evidence::default();
        for t in [0, 200, 400, 600] {
            proof.record(at(t), at(800), true);
        }
        assert!(!proof.ready(at(800)));
        for t in [2000, 2200, 2400, 2600, 2800] {
            proof.record(at(t), at(t + 100), false);
        }
        proof.record(at(3000), at(3100), true);
        proof.record(at(3000), at(3200), true);
        assert!(!proof.ready(at(3200)));
        proof.record(at(3400), at(3500), true);
        assert!(proof.ready(at(3500)));
        assert!(!proof.ready(at(4000)));
        proof.record(at(4200), at(4300), true);
        assert!(!proof.ready(at(4300)));
    }

    #[test]
    fn a_closed_driver_while_paused_starts_its_cooldown_on_resume() {
        let start = Instant::now();
        let mut policy = Recovery::default();
        policy.selected(start);
        policy.pause(true, start);
        policy.failed(start + Duration::from_secs(10), Failure::Liveness);
        let resumed = start + Duration::from_secs(20);
        policy.pause(false, resumed);
        assert_eq!(policy.deadline(), Some(resumed + BACKOFF[0]));
    }

    #[test]
    fn repeated_loss_backs_off_and_five_minutes_of_active_delivery_resets_the_budget() {
        let mut now = Instant::now();
        let mut policy = Recovery::default();
        for delay in [30, 60, 120, 300, 300] {
            policy.failed(now, Failure::Liveness);
            assert_eq!(policy.deadline(), Some(now + Duration::from_secs(delay)));
            now = policy.deadline().unwrap();
            policy.selected(now);
            assert!(policy.deadline().is_none());
            now += Duration::from_secs(1);
        }
        policy.pause(true, now);
        now += STABLE;
        policy.pause(false, now);
        policy.failed(now, Failure::Liveness);
        assert_eq!(policy.deadline(), Some(now + BACKOFF[3]));
        policy.pause(true, now);
        assert!(policy.deadline().is_none());
        now += STABLE;
        policy.pause(false, now);
        assert_eq!(policy.deadline(), Some(now + BACKOFF[3]));
        now = policy.deadline().unwrap();
        policy.selected(now);
        now += STABLE;
        policy.failed(now, Failure::Liveness);
        assert_eq!(policy.deadline(), Some(now + BACKOFF[0]));
    }
}
