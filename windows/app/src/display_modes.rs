//! Selection over a snapshot of modes accepted by the display driver.
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Copy, Eq, PartialEq, Ord, PartialOrd)]
pub struct DisplayMode {
    pub width: u32,
    pub height: u32,
    pub refresh_hz: Option<u32>,
}

pub(crate) fn matching_mode(modes: &[DisplayMode], current: DisplayMode, edge: u32, fps: u32, fixed_layout: bool) -> Option<DisplayMode> {
    let aspect = f64::from(current.width) / f64::from(current.height);
    modes
        .iter()
        .copied()
        .filter(|mode| {
            let candidate_aspect = f64::from(mode.width) / f64::from(mode.height);
            (candidate_aspect / aspect - 1.).abs() < 0.01
                && mode.width.max(mode.height) >= edge
                && (!fixed_layout || (mode.width, mode.height) == (current.width, current.height))
                && mode.refresh_hz.is_some_and(|hz| hz >= fps)
        })
        .min_by_key(|mode| (mode.width.max(mode.height), *mode != current, mode.refresh_hz, *mode))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unavailable_output_has_no_candidate() {
        let current = DisplayMode { width: 3840, height: 2160, refresh_hz: Some(60) };
        assert_eq!(matching_mode(&[], current, 1920, 30, false), None);
    }

    #[test]
    fn mode_selection_keeps_physical_pixels_and_layout() {
        let desktop = DisplayMode { width: 3840, height: 2160, refresh_hz: Some(60) };
        let smaller = DisplayMode { width: 1920, height: 1080, refresh_hz: Some(60) };
        let unknown = DisplayMode { refresh_hz: None, ..smaller };
        let supported = [desktop, unknown, smaller];
        assert_eq!(matching_mode(&supported, desktop, 1920, 60, false), Some(smaller));
        assert_eq!(matching_mode(&supported, desktop, 1920, 60, true), Some(desktop));
        assert_eq!(matching_mode(&supported, desktop, 1920, 120, false), None);
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct DisplayEvents {
    pub mode: u64,
    pub device: u64,
}

impl DisplayEvents {
    /// One mode broadcast may acknowledge our write. Device events always fence ownership.
    pub fn allows_restore(self, live: Self) -> bool {
        live.device == self.device && live.mode.wrapping_sub(self.mode) <= 1
    }
}

/// Capture polls and paced video sends share a surface. Only the driver query
/// for orientation and scaling may be reused, never the live monitor bounds.
#[derive(Default)]
pub(crate) struct VideoMapping {
    verified: Option<(DisplayEvents, Instant)>,
}

impl VideoMapping {
    pub fn current(&mut self, now: Instant, events: impl Fn() -> DisplayEvents, check: impl FnOnce() -> bool) -> bool {
        let before = events();
        if self.verified.is_some_and(|(seen, until)| seen == before && now < until) {
            return true;
        }
        self.verified = None;
        if !check() || events() != before {
            return false;
        }
        // Also recheck periodically in case Windows missed a broadcast.
        self.verified = Some((before, now + Duration::from_millis(250)));
        true
    }
}

#[cfg(test)]
mod video_mapping_tests {
    use super::*;
    use std::cell::Cell;

    #[test]
    fn encoder_polls_and_datagram_batches_do_not_enumerate_modes_per_wake() {
        let mut mapping = VideoMapping::default();
        let events = || DisplayEvents { mode: 0, device: 0 };
        let start = Instant::now();
        let mut calls = 0;
        for ms in 0..1000 {
            for _ in 0..2 {
                assert!(mapping.current(start + Duration::from_millis(ms), events, || {
                    calls += 1;
                    true
                }));
            }
        }
        assert_eq!(calls, 4);
        assert!(!mapping.current(start + Duration::from_secs(1), events, || false));
    }

    #[test]
    fn mode_and_device_changes_invalidate_even_during_a_probe() {
        let mut mapping = VideoMapping::default();
        let now = Instant::now();
        let events = Cell::new(DisplayEvents { mode: 0, device: 0 });
        let read = || events.get();
        assert!(mapping.current(now, read, || true));
        events.set(DisplayEvents { mode: 1, device: 0 });
        assert!(!mapping.current(now, read, || false));
        assert!(mapping.current(now, read, || true));
        events.set(DisplayEvents { mode: 1, device: 1 });
        assert!(!mapping.current(now, read, || {
            events.set(DisplayEvents { mode: 2, device: 1 });
            true
        }));
        assert!(!mapping.current(now, read, || false));
    }
}

/// An absent target and an unreadable inventory require different recovery messages.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum LiveMode<S> {
    Present(S),
    Removed,
    Unavailable,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ModeOutcome {
    Applied,
    Restored,
    NeverApplied,
    Removed,
    Changed,
    RestoreFailed,
}

pub(crate) struct TemporaryMode<S> {
    pub original: S,
    pub target: S,
}

impl<S: PartialEq> TemporaryMode<S> {
    pub fn apply(&self, read: impl Fn() -> LiveMode<S>, write: impl FnOnce(&S) -> bool) -> ModeOutcome {
        if !matches!(read(), LiveMode::Present(live) if live == self.original) {
            return ModeOutcome::NeverApplied;
        }
        let accepted = write(&self.target);
        match read() {
            LiveMode::Present(live) if accepted && live == self.target => ModeOutcome::Applied,
            LiveMode::Present(live) if live == self.original && !accepted => ModeOutcome::NeverApplied,
            LiveMode::Removed => ModeOutcome::Removed,
            LiveMode::Present(_) => ModeOutcome::Changed,
            LiveMode::Unavailable => ModeOutcome::RestoreFailed,
        }
    }

    pub fn restore(&self, read: impl Fn() -> LiveMode<S>, write: impl FnOnce(&S) -> bool) -> ModeOutcome {
        match read() {
            LiveMode::Removed => return ModeOutcome::Removed,
            LiveMode::Unavailable => return ModeOutcome::RestoreFailed,
            LiveMode::Present(live) if live != self.target => return ModeOutcome::Changed,
            LiveMode::Present(_) => {}
        }
        let accepted = write(&self.original);
        match read() {
            LiveMode::Removed => ModeOutcome::Removed,
            LiveMode::Present(live) if accepted && live == self.original => ModeOutcome::Restored,
            _ => ModeOutcome::RestoreFailed,
        }
    }
}

#[cfg(test)]
mod transaction_tests {
    use super::*;
    use std::cell::Cell;

    #[test]
    fn stale_consent_and_failed_apply_never_run_cleanup() {
        let mode = TemporaryMode { original: 1, target: 2 };
        assert_eq!(mode.apply(|| LiveMode::Present(3), |_| panic!("stale write")), ModeOutcome::NeverApplied);
        assert_eq!(mode.apply(|| LiveMode::Present(1), |_| false), ModeOutcome::NeverApplied);
    }

    #[test]
    fn restore_only_writes_when_the_applied_mode_remains_owned() {
        let mode = TemporaryMode { original: 1, target: 2 };
        let live = Cell::new(1);
        let read = || LiveMode::Present(live.get());
        let write = |target: &i32| {
            live.set(*target);
            true
        };
        assert_eq!(mode.apply(read, write), ModeOutcome::Applied);
        assert_eq!(mode.restore(read, write), ModeOutcome::Restored);
        assert_eq!(mode.apply(read, write), ModeOutcome::Applied);
        live.set(3);
        assert_eq!(mode.restore(read, |_| panic!("overrode the local mode")), ModeOutcome::Changed);
    }

    #[test]
    fn a_round_trip_through_another_mode_or_a_replug_invalidates_ownership() {
        let before = DisplayEvents { mode: 5, device: 8 };
        assert!(before.allows_restore(DisplayEvents { mode: 6, device: 8 }));
        assert!(!before.allows_restore(DisplayEvents { mode: 7, device: 8 }));
        assert!(!before.allows_restore(DisplayEvents { mode: 6, device: 10 }));
    }

    #[test]
    fn unplug_and_rejected_restore_are_distinct() {
        let mode = TemporaryMode { original: 1, target: 2 };
        assert_eq!(mode.restore(|| LiveMode::Removed, |_| panic!("removed output write")), ModeOutcome::Removed);
        assert_eq!(mode.restore(|| LiveMode::Present(2), |_| false), ModeOutcome::RestoreFailed);
        assert_eq!(mode.restore(|| LiveMode::Unavailable, |_| panic!("unreadable output write")), ModeOutcome::RestoreFailed);
    }
}
