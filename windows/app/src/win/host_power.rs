use windows::Win32::Foundation::{CloseHandle, HANDLE};
use windows::Win32::System::Power::{
    GetSystemPowerStatus, PowerClearRequest, PowerCreateRequest, PowerRequestSystemRequired, PowerSetRequest, SYSTEM_POWER_STATUS,
};
use windows::Win32::System::SystemServices::POWER_REQUEST_CONTEXT_VERSION;
use windows::Win32::System::Threading::{POWER_REQUEST_CONTEXT_SIMPLE_STRING, REASON_CONTEXT, REASON_CONTEXT_0};
use windows::core::PWSTR;

#[derive(Default)]
pub(super) struct HostPower {
    request: Option<HANDLE>,
}

impl HostPower {
    pub(super) fn refresh(&mut self, sharing: bool, enabled: bool) {
        let mut status = SYSTEM_POWER_STATUS::default();
        if let Err(error) = unsafe { GetSystemPowerStatus(&mut status) } {
            log::warn!("cannot read power status: {error}");
            if sharing && enabled {
                return;
            }
            status.ACLineStatus = 255;
        }
        let ac = status.ACLineStatus;
        let required = crate::sleep_policy::prevent_idle_sleep(sharing, enabled, ac);
        if required == self.request.is_some() {
            return;
        }
        let transition = if required {
            match create_request() {
                Ok(handle) => self.request = Some(handle),
                Err(error) => {
                    log::warn!("cannot request system wakefulness: {error}");
                    return;
                }
            }
            "held"
        } else {
            self.clear();
            "cleared"
        };
        log::info!("host system power request {transition} sharing={sharing} enabled={enabled} ACLineStatus={ac}");
    }

    fn clear(&mut self) {
        if let Some(handle) = self.request.take() {
            unsafe {
                if let Err(error) = PowerClearRequest(handle, PowerRequestSystemRequired) {
                    log::warn!("PowerClearRequest failed: {error}");
                }
                let _ = CloseHandle(handle);
            }
        }
    }
}

impl Drop for HostPower {
    fn drop(&mut self) {
        self.clear();
    }
}

fn create_request() -> windows::core::Result<HANDLE> {
    let mut reason = super::util::wide(if super::localization::english() { "QuietDesk is sharing this PC" } else { "QuietDesk 正在共享这台电脑" });
    let context = REASON_CONTEXT {
        Version: POWER_REQUEST_CONTEXT_VERSION,
        Flags: POWER_REQUEST_CONTEXT_SIMPLE_STRING,
        Reason: REASON_CONTEXT_0 { SimpleReasonString: PWSTR(reason.as_mut_ptr()) },
    };
    unsafe {
        let handle = PowerCreateRequest(&context)?;
        if let Err(error) = PowerSetRequest(handle, PowerRequestSystemRequired) {
            let _ = CloseHandle(handle);
            return Err(error);
        }
        Ok(handle)
    }
}
