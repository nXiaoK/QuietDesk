use std::sync::atomic::{AtomicBool, Ordering};

/// A one-shot local choice, shared with the workspace so it can be withdrawn during sharing.
pub(super) struct EndLock {
    armed: AtomicBool,
    started: AtomicBool,
}

impl EndLock {
    pub(super) fn new() -> Self {
        Self { armed: AtomicBool::new(true), started: AtomicBool::new(false) }
    }

    pub(super) fn cancel(&self) {
        self.armed.store(false, Ordering::Relaxed);
    }

    pub(super) fn is_armed(&self) -> bool {
        self.armed.load(Ordering::Relaxed)
    }

    pub(super) fn stream_started(&self) {
        self.started.store(true, Ordering::Relaxed);
    }

    pub(super) fn take_request(&self) -> bool {
        self.armed.swap(false, Ordering::Relaxed) && self.started.load(Ordering::Relaxed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cancelling_after_activation_prevents_a_lock_request() {
        let choice = EndLock::new();
        choice.stream_started();
        choice.cancel();
        assert!(!choice.take_request());
    }

    #[test]
    fn a_failed_stream_cannot_leave_consent_for_another_session() {
        let choice = EndLock::new();
        assert!(!choice.take_request());
        choice.stream_started();
        assert!(!choice.take_request());
    }

    #[test]
    fn simultaneous_ends_can_only_take_the_request_once() {
        let choice = EndLock::new();
        choice.stream_started();
        let barrier = std::sync::Barrier::new(2);
        std::thread::scope(|scope| {
            let close = || {
                barrier.wait();
                choice.take_request()
            };
            let first = scope.spawn(close);
            let second = scope.spawn(close);
            assert_ne!(first.join().unwrap(), second.join().unwrap());
        });
        assert!(!choice.is_armed());
    }
}
