//! A window needs a wake-up, not one Win32 message per incoming event.
//! All wake callbacks here must be asynchronous (PostMessage, never SendMessage).
use std::collections::VecDeque;
use std::sync::Mutex;

// Retain ordered changes while a consent dialog is open. If the UI stalls for
// longer than this budget we must end the session, never skip a revocation.
const CAPACITY: usize = 512;

pub(crate) struct Inbox<T>(Mutex<Pending<T>>);

struct Pending<T> {
    items: VecDeque<T>,
    posted: bool,
    overloaded: bool,
}

impl<T> Default for Inbox<T> {
    fn default() -> Self {
        Self(Mutex::new(Pending { items: VecDeque::new(), posted: false, overloaded: false }))
    }
}

#[derive(Debug)]
pub(crate) struct Overloaded;

impl<T> Inbox<T> {
    /// Only adjacent, self-contained snapshots may replace each other.
    /// Posting under the same lock prevents a rejected wake-up from stranding
    /// a concurrent sender. A window timer can recover a failed final post.
    pub(crate) fn send(&self, item: T, replaces: impl FnOnce(&T, &T) -> bool, reset: bool, wake: impl FnOnce() -> bool) {
        let mut queue = self.0.lock().unwrap();
        if !queue.overloaded {
            if reset {
                queue.items.clear();
            } else if queue.items.back().is_some_and(|last| replaces(last, &item)) {
                queue.items.pop_back();
            }
            if queue.items.len() == CAPACITY {
                // Hold pending approvals until the window releases the session.
                queue.overloaded = true;
            } else {
                queue.items.push_back(item);
            }
        }
        if !queue.posted {
            queue.posted = wake();
        }
    }

    pub(crate) fn stranded(&self) -> bool {
        let queue = self.0.lock().unwrap();
        !queue.posted && (queue.overloaded || !queue.items.is_empty())
    }

    pub(crate) fn take(&self) -> Result<VecDeque<T>, Overloaded> {
        let mut queue = self.0.lock().unwrap();
        queue.posted = false;
        if queue.overloaded {
            return Err(Overloaded);
        }
        Ok(std::mem::take(&mut queue.items))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    #[test]
    fn a_burst_has_one_wakeup_and_snapshots_do_not_cross_an_ordered_change() {
        let queue = Inbox::default();
        let posts = Cell::new(0);
        let send = |value| {
            queue.send(
                value,
                |a: &Option<i32>, b| a.is_some() && b.is_some(),
                false,
                || {
                    posts.set(posts.get() + 1);
                    true
                },
            )
        };
        for i in 0..20_000 {
            send(Some(i));
        }
        send(None);
        send(Some(45));
        send(Some(46));
        assert_eq!(queue.take().unwrap(), [Some(19_999), None, Some(46)]);
        assert_eq!(posts.get(), 1);
        send(None);
        assert_eq!(posts.get(), 2);
    }

    #[test]
    fn retry_discards_old_notices_and_recovers_a_rejected_wakeup() {
        let queue = Inbox::default();
        queue.send(1, |_, _| false, false, || false);
        assert!(queue.stranded());
        queue.send(2, |_, _| false, true, || true);
        assert!(!queue.stranded());
        queue.send(3, |_, _| false, false, || panic!("already posted"));
        assert_eq!(queue.take().unwrap(), [2, 3]);
        queue.send(4, |_, _| false, false, || false);
        assert!(queue.stranded());
        assert_eq!(queue.take().unwrap(), [4]);
        assert!(!queue.stranded());
    }

    #[test]
    fn an_unresponsive_window_cannot_lose_a_permission_change_silently() {
        let queue = Inbox::default();
        for value in 0..=CAPACITY * 10 {
            queue.send(value, |_, _| false, false, || true);
        }
        assert!(queue.take().is_err());
        assert_eq!(queue.0.lock().unwrap().items.len(), CAPACITY);
        queue.send(99, |_, _| false, true, || true);
        assert!(queue.take().is_err());
    }
}
