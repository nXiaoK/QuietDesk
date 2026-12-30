use super::desktop_gate::{DesktopState, Notifications};
use crate::display_modes::DisplayEvents;
use quietdesk_core::messages::DesktopWait;
use std::cell::Cell;
use std::mem::{size_of, size_of_val};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::sync_channel;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};
use tokio::sync::watch;
use windows::Win32::Foundation::{HANDLE, HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::RemoteDesktop::*;
use windows::Win32::System::StationsAndDesktops::*;
use windows::Win32::System::Threading::{GetCurrentProcessId, GetCurrentThreadId};
use windows::Win32::UI::Accessibility::{HWINEVENTHOOK, SetWinEventHook, UnhookWinEvent};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{PCWSTR, PWSTR, w};

struct Monitor {
    session: u32,
    state: watch::Sender<DesktopState>,
    releases: Mutex<Vec<Box<dyn FnOnce() + Send>>>,
}

static MONITOR: OnceLock<Monitor> = OnceLock::new();
static STARTED: OnceLock<()> = OnceLock::new();
static MODE_EVENTS: AtomicU64 = AtomicU64::new(0);
static DEVICE_EVENTS: AtomicU64 = AtomicU64::new(0);

/// A negative edge only. Recovery always goes through the normal Windows
/// notifications, snapshot and live desktop checks, even in a preview.
#[cfg(test)]
pub(super) fn invalidate_for_test() {
    MONITOR.get().expect("a running preview session").observe(Some(DesktopWait::Unavailable));
}

pub(super) fn display_events() -> DisplayEvents {
    DisplayEvents { mode: MODE_EVENTS.load(Ordering::Acquire), device: DEVICE_EVENTS.load(Ordering::Acquire) }
}
thread_local! {
    static NOTIFICATIONS: Cell<Notifications> = const { Cell::new(Notifications::Inactive) };
    static LOGON: Cell<Option<i64>> = const { Cell::new(None) };
    static ENDING: Cell<bool> = const { Cell::new(false) };
}

#[derive(Clone)]
pub(super) struct DesktopLease(Result<u64, DesktopWait>);

impl DesktopLease {
    pub(super) fn acquire() -> Self {
        STARTED.get_or_init(|| {
            let mut session = 0;
            if unsafe { ProcessIdToSessionId(GetCurrentProcessId(), &mut session) }.is_err() || session == 0 {
                return;
            }
            let (state, _) = watch::channel(DesktopState::new());
            let monitor = MONITOR.get_or_init(|| Monitor { session, state, releases: Mutex::default() });
            let (ready, started) = sync_channel(1);
            if std::thread::Builder::new().name("desktop-session".into()).spawn(move || monitor.run(ready)).is_ok() {
                let _ = started.recv_timeout(Duration::from_secs(2));
            }
        });
        Self(MONITOR.get().ok_or(DesktopWait::Unavailable).and_then(|monitor| {
            let generation = monitor.state.borrow().authorize()?;
            if !monitor.releases.lock().unwrap().is_empty() {
                return Err(DesktopWait::Unavailable);
            }
            DesktopState::verify_live(&monitor.state, generation, || monitor.live_desktop())?;
            Ok(generation)
        }))
    }

    pub(super) fn same_generation(&self, other: &Self) -> bool {
        self.0.is_ok() && self.0 == other.0
    }

    pub(super) fn initial_status(&self) -> Result<(), DesktopWait> {
        self.0.map(drop)
    }

    pub(super) fn release_after_return(&self, release: impl FnOnce() + Send + 'static) {
        if self.0.is_ok()
            && let Some(monitor) = MONITOR.get()
        {
            monitor.releases.lock().unwrap().push(Box::new(release));
        }
    }

    pub(super) async fn interrupted(self) -> DesktopWait {
        let Some(monitor) = MONITOR.get() else { return DesktopWait::Unavailable };
        let mut changes = monitor.state.subscribe();
        loop {
            if let Err(reason) = self.check() {
                return reason;
            }
            // Protected-desktop events may be inaccessible to a normal user process.
            let _ = tokio::time::timeout(Duration::from_millis(100), changes.changed()).await;
        }
    }

    pub(super) fn check(&self) -> Result<(), DesktopWait> {
        let generation = self.0?;
        let monitor = MONITOR.get().expect("a lease belongs to a running monitor");
        DesktopState::verify_live(&monitor.state, generation, || monitor.live_desktop())
    }
}

impl Monitor {
    fn observe(&self, reason: Option<DesktopWait>) {
        self.state.send_if_modified(|state| state.observe(reason));
    }

    fn returned(&self, reason: DesktopWait) {
        if super::unattended::active() {
            return self.refresh();
        }
        self.state.send_if_modified(|state| state.interrupt_if_active(reason));
        self.refresh();
    }

    fn live_desktop(&self) -> Result<(), DesktopWait> {
        if unsafe { WTSGetActiveConsoleSessionId() } != self.session {
            return Err(DesktopWait::SessionChanged);
        }
        let desktop = unsafe { OpenInputDesktop(DESKTOP_CONTROL_FLAGS(0), false, DESKTOP_READOBJECTS) }
            .map_err(|error| if error.code() == windows::Win32::Foundation::E_ACCESSDENIED { DesktopWait::Protected } else { DesktopWait::Unavailable })?;
        let default = is_default(desktop);
        let _ = unsafe { CloseDesktop(desktop) };
        if super::unattended::active() {
            // The unattended host runs as SYSTEM and follows whichever desktop has input.
            return Ok(());
        }
        if default? && is_default(unsafe { GetThreadDesktop(GetCurrentThreadId()) }.map_err(|_| DesktopWait::Unavailable)?)? {
            Ok(())
        } else {
            Err(DesktopWait::Protected)
        }
    }

    fn snapshot(&self) -> Result<(), DesktopWait> {
        if unsafe { WTSGetActiveConsoleSessionId() } != self.session {
            return Err(DesktopWait::SessionChanged);
        }
        let mut buffer = PWSTR::null();
        let mut bytes = 0;
        unsafe { WTSQuerySessionInformationW(None, self.session, WTSSessionInfoEx, &mut buffer, &mut bytes) }.map_err(|_| DesktopWait::Unavailable)?;
        let info = if !buffer.is_null() && bytes as usize >= size_of::<WTSINFOEXW>() {
            let info = unsafe { buffer.0.cast::<WTSINFOEXW>().read_unaligned() };
            if info.Level == 1 { Some(unsafe { info.Data.WTSInfoExLevel1 }) } else { None }
        } else {
            None
        };
        unsafe { WTSFreeMemory(buffer.0.cast()) };
        let info = info.ok_or(DesktopWait::Unavailable)?;
        if super::unattended::active() {
            // The console shows the sign-in screen as a connected session without a user.
            return if info.SessionId == self.session && (info.SessionState == WTSActive || info.SessionState == WTSConnected) {
                self.live_desktop()
            } else {
                Err(DesktopWait::SessionChanged)
            };
        }
        if info.SessionId != self.session || info.SessionState != WTSActive {
            return Err(DesktopWait::SessionChanged);
        }
        if info.LogonTime <= 0 || info.UserName[0] == 0 {
            return Err(DesktopWait::SignedOut);
        }
        if LOGON.with(|logon| {
            logon.get().unwrap_or_else(|| {
                logon.set(Some(info.LogonTime));
                info.LogonTime
            })
        }) != info.LogonTime
        {
            self.releases.lock().unwrap().clear();
            return Err(DesktopWait::SessionChanged);
        }
        match info.SessionFlags as u32 {
            WTS_SESSIONSTATE_LOCK => Err(DesktopWait::Locked),
            WTS_SESSIONSTATE_UNLOCK => self.live_desktop(),
            _ => Err(DesktopWait::Unavailable),
        }
    }

    fn refresh(&self) {
        if NOTIFICATIONS.get().registered() && !ENDING.get() {
            let reason = self.snapshot().err();
            if reason.is_none() {
                for release in self.releases.lock().unwrap().drain(..) {
                    release();
                }
            }
            self.observe(reason);
        }
    }

    fn run(&self, ready: std::sync::mpsc::SyncSender<()>) {
        let initialized = unsafe {
            (|| -> windows::core::Result<_> {
                let instance = GetModuleHandleW(None)?.into();
                let class = w!("QuietDeskDesktopSession");
                let window_class = WNDCLASSW { lpfnWndProc: Some(window_proc), hInstance: instance, lpszClassName: class, ..Default::default() };
                if RegisterClassW(&window_class) == 0 {
                    return Err(windows::core::Error::from_thread());
                }
                CreateWindowExW(WINDOW_EX_STYLE(0), class, PCWSTR::null(), WINDOW_STYLE(0), 0, 0, 0, 0, None, None, Some(instance), None)
            })()
        };
        let Ok(window) = initialized else { return };
        let hook = unsafe { SetWinEventHook(EVENT_SYSTEM_DESKTOPSWITCH, EVENT_SYSTEM_DESKTOPSWITCH, None, Some(desktop_switch), 0, 0, WINEVENT_OUTOFCONTEXT) };
        if !hook.is_invalid() && unsafe { SetTimer(Some(window), 1, 250, None) } != 0 {
            // WTS may still be starting. Keep pumping messages and tell the
            // caller about the first attempt without blocking the UI on retries.
            NOTIFICATIONS.set(Notifications::start(Instant::now()));
            let mut msg = MSG::default();
            let mut initial = Some(ready);
            loop {
                let current = NOTIFICATIONS.get();
                if !current.registered() && !ENDING.get() {
                    let next = current.poll(Instant::now(), || unsafe { WTSRegisterSessionNotification(window, NOTIFY_FOR_THIS_SESSION) }.is_ok());
                    NOTIFICATIONS.set(next);
                    if next.registered() {
                        self.refresh();
                    }
                }
                if let Some(ready) = initial.take() {
                    let _ = ready.send(());
                }
                if unsafe { GetMessageW(&mut msg, None, 0, 0) }.0 <= 0 {
                    break;
                }
                unsafe { DispatchMessageW(&msg) };
            }
        }
        let registered = NOTIFICATIONS.replace(Notifications::Inactive).registered();
        self.observe(Some(DesktopWait::Unavailable));
        if !hook.is_invalid() {
            let _ = unsafe { UnhookWinEvent(hook) };
        }
        if registered {
            let _ = unsafe { WTSUnRegisterSessionNotification(window) };
        }
        let _ = unsafe { DestroyWindow(window) };
    }
}

fn is_default(desktop: HDESK) -> Result<bool, DesktopWait> {
    let mut name = [0u16; 32];
    unsafe { GetUserObjectInformationW(HANDLE(desktop.0), UOI_NAME, Some(name.as_mut_ptr().cast()), size_of_val(&name) as u32, None) }
        .map_err(|_| DesktopWait::Unavailable)?;
    Ok(name.into_iter().take_while(|unit| *unit != 0).eq("Default".encode_utf16()))
}

unsafe extern "system" fn desktop_switch(_: HWINEVENTHOOK, _: u32, _: HWND, _: i32, _: i32, _: u32, _: u32) {
    if let Some(monitor) = MONITOR.get()
        && !ENDING.get()
        && !super::unattended::active()
    {
        // An out-of-context notification can arrive after the desktop has switched back.
        monitor.returned(DesktopWait::Protected);
    }
}

unsafe extern "system" fn window_proc(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if let Some(monitor) = MONITOR.get() {
        match message {
            WM_DISPLAYCHANGE => {
                MODE_EVENTS.fetch_add(1, Ordering::AcqRel);
            }
            WM_DEVICECHANGE => {
                DEVICE_EVENTS.fetch_add(1, Ordering::AcqRel);
            }
            WM_WTSSESSION_CHANGE if lparam.0 == monitor.session as isize && !ENDING.get() => {
                match wparam.0 as u32 {
                    WTS_SESSION_LOCK | WTS_SESSION_LOGOFF if super::unattended::active() => monitor.refresh(),
                    WTS_SESSION_LOCK => monitor.observe(Some(DesktopWait::Locked)),
                    WTS_SESSION_LOGOFF => monitor.observe(Some(DesktopWait::SignedOut)),
                    WTS_CONSOLE_DISCONNECT | WTS_REMOTE_DISCONNECT => monitor.observe(Some(DesktopWait::SessionChanged)),
                    WTS_SESSION_UNLOCK => monitor.returned(DesktopWait::Locked),
                    WTS_SESSION_LOGON | WTS_CONSOLE_CONNECT | WTS_REMOTE_CONNECT => monitor.returned(DesktopWait::SessionChanged),
                    _ => {}
                }
                return LRESULT(0);
            }
            WM_TIMER if wparam.0 == 1 => {
                if monitor.state.borrow().authorize().is_err() || !monitor.releases.lock().unwrap().is_empty() {
                    monitor.refresh();
                }
                return LRESULT(0);
            }
            WM_QUERYENDSESSION if super::unattended::active() && lparam.0 as u32 & ENDSESSION_LOGOFF != 0 => {
                // A user signing out returns the console to the sign-in screen.
                return LRESULT(1);
            }
            WM_QUERYENDSESSION => {
                ENDING.set(true);
                let reason = if lparam.0 as u32 & ENDSESSION_LOGOFF != 0 { DesktopWait::SignedOut } else { DesktopWait::SystemEnding };
                monitor.observe(Some(reason));
                return LRESULT(1);
            }
            WM_ENDSESSION if wparam.0 == 0 => {
                ENDING.set(false);
                monitor.refresh();
                return LRESULT(0);
            }
            WM_POWERBROADCAST if wparam.0 as u32 == PBT_APMSUSPEND => {
                ENDING.set(true);
                monitor.observe(Some(DesktopWait::Suspended));
                return LRESULT(1);
            }
            WM_POWERBROADCAST if wparam.0 as u32 == PBT_APMRESUMEAUTOMATIC => {
                monitor.observe(Some(DesktopWait::Resumed));
                ENDING.set(false);
                monitor.refresh();
                return LRESULT(1);
            }
            _ => {}
        }
    }
    unsafe { DefWindowProcW(window, message, wparam, lparam) }
}
