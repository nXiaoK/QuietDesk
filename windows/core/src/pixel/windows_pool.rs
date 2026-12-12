use std::ffi::c_void;
use std::panic::{RefUnwindSafe, catch_unwind};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use windows_sys::Win32::System::Threading::{
    CloseThreadpoolWork, CreateThreadpoolWork, PTP_CALLBACK_INSTANCE, PTP_WORK, SubmitThreadpoolWork, WaitForThreadpoolWorkCallbacks,
};

struct Batch<'frame> {
    drain: &'frame (dyn Fn() + Sync + RefUnwindSafe),
    failed: AtomicBool,
}

unsafe extern "system" fn run(_: PTP_CALLBACK_INSTANCE, context: *mut c_void, _: PTP_WORK) {
    let batch = unsafe { &*context.cast::<Batch<'_>>() };
    if catch_unwind(batch.drain).is_err() {
        batch.failed.store(true, Ordering::Release);
    }
}

struct Pending(PTP_WORK);

impl Drop for Pending {
    fn drop(&mut self) {
        unsafe {
            WaitForThreadpoolWorkCallbacks(self.0, 1);
            CloseThreadpoolWork(self.0);
        }
    }
}

pub(super) fn for_each<Bands: ExactSizeIterator + Send>(bands: Bands, convert: impl Fn(Bands::Item) + Sync + RefUnwindSafe) {
    let workers = bands.len();
    let available = Mutex::new(bands);
    let drain = || loop {
        let next = available.lock().unwrap().next();
        let Some(band) = next else { return };
        convert(band);
    };
    let batch = Batch { drain: &drain, failed: AtomicBool::new(false) };
    let work = unsafe { CreateThreadpoolWork(Some(run), std::ptr::from_ref(&batch).cast_mut().cast(), std::ptr::null()) };
    if work == 0 {
        return drain();
    }
    let pending = Pending(work);
    for _ in 1..workers {
        unsafe { SubmitThreadpoolWork(work) };
    }
    drain();
    drop(pending);
    assert!(!batch.failed.load(Ordering::Acquire), "a pixel conversion worker panicked");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn callback_records_a_panic_without_unwinding_across_the_system_boundary() {
        let batch = Batch { drain: &|| panic!("failed band"), failed: AtomicBool::new(false) };
        unsafe { run(0, std::ptr::from_ref(&batch).cast_mut().cast(), 0) };
        assert!(batch.failed.load(Ordering::Acquire));
    }
}
