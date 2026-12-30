//! One process-wide request shared by concurrent hosts and viewers.
use std::sync::Mutex;
use windows::Win32::Media::{timeBeginPeriod, timeEndPeriod};
use windows::Win32::System::Threading::{
    GetCurrentProcess, PROCESS_POWER_THROTTLING_CURRENT_VERSION, PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION, PROCESS_POWER_THROTTLING_STATE,
    ProcessPowerThrottling, SetProcessInformation,
};

const PERIOD_MS: u32 = 1;

struct State {
    users: usize,
    period: bool,
    override_policy: bool,
}

static STATE: Mutex<State> = Mutex::new(State { users: 0, period: false, override_policy: false });

fn timer_policy(control: u32) -> bool {
    let policy = PROCESS_POWER_THROTTLING_STATE { Version: PROCESS_POWER_THROTTLING_CURRENT_VERSION, ControlMask: control, StateMask: 0 };
    // Older Windows versions may reject the timer-resolution flag.
    match unsafe { SetProcessInformation(GetCurrentProcess(), ProcessPowerThrottling, (&raw const policy).cast(), std::mem::size_of_val(&policy) as u32) } {
        Ok(()) => true,
        Err(error) => {
            log::warn!("SetProcessInformation timer policy control={control} failed: {error}");
            false
        }
    }
}

#[must_use]
pub(super) struct TimerResolution(());

impl TimerResolution {
    pub(super) fn acquire() -> Self {
        let mut state = STATE.lock().unwrap_or_else(|error| error.into_inner());
        if state.users == 0 {
            let result = unsafe { timeBeginPeriod(PERIOD_MS) };
            state.period = result == 0;
            if !state.period {
                log::warn!("timeBeginPeriod(1) failed: {result}");
            }
            state.override_policy = timer_policy(PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION);
            log::info!("session timer acquired timeBeginPeriod(1)={} timer_policy_override={}", state.period, state.override_policy);
        }
        state.users += 1;
        Self(())
    }
}

impl Drop for TimerResolution {
    fn drop(&mut self) {
        let mut state = STATE.lock().unwrap_or_else(|error| error.into_inner());
        state.users -= 1;
        if state.users == 0 {
            let restored = state.override_policy.then(|| timer_policy(0));
            let ended = state.period.then(|| {
                let result = unsafe { timeEndPeriod(PERIOD_MS) };
                if result != 0 {
                    log::warn!("timeEndPeriod(1) failed: {result}");
                }
                result == 0
            });
            log::info!("session timer released timer_policy_restored={restored:?} timeEndPeriod(1)={ended:?}");
        }
    }
}

#[cfg(test)]
pub(super) fn users() -> usize {
    STATE.lock().unwrap().users
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;
    use std::time::{Duration, Instant};

    #[test]
    fn nested_requests_keep_short_waits_until_the_last_release() {
        assert_eq!(users(), 0);
        let first = TimerResolution::acquire();
        assert_eq!(users(), 1);
        let second = TimerResolution::acquire();
        assert_eq!(users(), 2);
        std::thread::spawn(move || drop(first)).join().unwrap();
        assert_eq!(users(), 1);
        let (_sender, receiver) = mpsc::channel::<()>();
        let mut samples = [Duration::ZERO; 40];
        for sample in &mut samples {
            let start = Instant::now();
            let result = receiver.recv_timeout(Duration::from_millis(2));
            *sample = start.elapsed();
            assert_eq!(result, Err(mpsc::RecvTimeoutError::Timeout));
        }
        drop(second);
        assert_eq!(users(), 0);
        samples.sort_unstable();
        let median = (samples[19] + samples[20]) / 2;
        assert!(median < Duration::from_millis(8), "2 ms wait median: {median:?}");
    }
}
