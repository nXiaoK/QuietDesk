//! Machine-level unattended sharing: a SYSTEM process in the console session
//! that follows the input desktop across sign-in, lock, UAC and user desktops.
//! Windows credentials are never stored or typed; Windows still signs the user in.
use std::cell::RefCell;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use windows::Win32::Foundation::HANDLE;
use windows::Win32::System::StationsAndDesktops::*;

mod reports;

static ACTIVE: AtomicBool = AtomicBool::new(false);

/// Whether this process is the unattended host. Every other process keeps the user-desktop rules.
pub fn active() -> bool {
    ACTIVE.load(Ordering::Acquire)
}

pub(super) fn activate() {
    ACTIVE.store(true, Ordering::Release);
}

const GENERIC_ALL: DESKTOP_ACCESS_FLAGS = DESKTOP_ACCESS_FLAGS(0x1000_0000);

struct Bound(HDESK, Vec<u16>);

impl Drop for Bound {
    fn drop(&mut self) {
        let _ = unsafe { CloseDesktop(self.0) };
    }
}

thread_local! {
    static BOUND: RefCell<Option<Bound>> = const { RefCell::new(None) };
    static MOVES: std::cell::Cell<u32> = const { std::cell::Cell::new(0) };
}

/// Changes each time the calling thread moves to another desktop. A screen device context
/// keeps reading the desktop it was opened on, which is blank once that desktop is left.
pub(super) fn desktop_moves() -> u32 {
    MOVES.get()
}

pub(super) fn desktop_name(desktop: HDESK) -> Option<Vec<u16>> {
    let mut name = [0u16; 64];
    unsafe { GetUserObjectInformationW(HANDLE(desktop.0), UOI_NAME, Some(name.as_mut_ptr().cast()), size_of_val(&name) as u32, None) }.ok()?;
    Some(name.into_iter().take_while(|unit| *unit != 0).collect())
}

/// Attaches the calling thread to the desktop that currently receives input.
/// Capture and input calls act on the thread's desktop, and the sign-in and
/// user desktops are different objects. Threads that own windows cannot move.
pub(super) fn follow_input_desktop() -> bool {
    if !active() {
        return true;
    }
    let Ok(desktop) = (unsafe { OpenInputDesktop(DESKTOP_CONTROL_FLAGS(0), false, GENERIC_ALL) }) else { return false };
    let next = Bound(desktop, desktop_name(desktop).unwrap_or_default());
    BOUND.with_borrow_mut(|bound| {
        if bound.as_ref().is_some_and(|current| !next.1.is_empty() && current.1 == next.1) {
            return true;
        }
        if unsafe { SetThreadDesktop(next.0) }.is_err() {
            return false;
        }
        // The previous handle is closed only after the thread has left it.
        *bound = Some(next);
        MOVES.set(MOVES.get().wrapping_add(1));
        true
    })
}

/// Ctrl and Alt as the peer currently holds them.
static CHORD: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(0);

/// Tracks the peer's keys and returns true when `key` completed Ctrl+Alt+Del and was
/// replaced by a secure attention request. Windows does not accept that chord as injected
/// input. Ctrl+Alt+End is accepted too, because a Windows peer cannot send Ctrl+Alt+Del.
pub(super) fn secure_attention(key: quietdesk_core::keymap::PcKey, down: bool) -> bool {
    use quietdesk_core::keymap::PcKey::{Scan, Virtual};
    if !active() {
        return false;
    }
    let modifier = match key {
        Scan { code: 0x1D, .. } | Virtual(0x11 | 0xA2 | 0xA3) => 1,
        Scan { code: 0x38, .. } | Virtual(0x12 | 0xA4 | 0xA5) => 2,
        Scan { code: 0x53 | 0x4F, extended: true } | Virtual(0x2E | 0x23) => {
            return down && CHORD.load(Ordering::Acquire) == 3 && super::unattended_service::request_secure_attention();
        }
        _ => return false,
    };
    if down {
        CHORD.fetch_or(modifier, Ordering::AcqRel);
    } else {
        CHORD.fetch_and(!modifier, Ordering::AcqRel);
    }
    false
}

static MACHINE_PROFILE: AtomicBool = AtomicBool::new(false);
pub(super) const HOST: &str = "--unattended-host";

/// Whether settings and account state live in the machine directory instead of a user profile.
pub(super) fn machine_profile() -> bool {
    MACHINE_PROFILE.load(Ordering::Acquire)
}

pub(super) use crate::unattended_install::unattended_state_directory as state_directory;

/// Points this process at the machine profile. Call before any other thread starts.
pub(super) fn enter_machine_profile() -> std::io::Result<()> {
    let root = state_directory().ok_or_else(|| std::io::Error::other("找不到管理员安装的无人值守程序目录"))?;
    // Only setup may create the ACL-protected root. Undo a partial first initialization.
    let roaming = root.join("Roaming");
    let local = root.join("Local");
    let ensure = |path: &std::path::Path| match std::fs::create_dir(path) {
        Ok(()) => Ok(true),
        Err(_) if path.is_dir() => Ok(false),
        Err(error) => Err(error),
    };
    let created = ensure(&roaming)?;
    if let Err(error) = ensure(&local) {
        if created {
            let _ = std::fs::remove_dir(roaming);
        }
        return Err(error);
    }
    for (variable, directory) in [("APPDATA", roaming), ("LOCALAPPDATA", local)] {
        // SAFETY: setup uses synchronous logging and neither entry point has started workers.
        unsafe { std::env::set_var(variable, directory) };
    }
    MACHINE_PROFILE.store(true, Ordering::Release);
    Ok(())
}

fn is_local_system() -> bool {
    use windows::Win32::Foundation::CloseHandle;
    use windows::Win32::Security::{GetTokenInformation, IsWellKnownSid, TOKEN_QUERY, TOKEN_USER, TokenUser, WinLocalSystemSid};
    use windows::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
    let mut token = HANDLE::default();
    if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) }.is_err() {
        return false;
    }
    let mut buffer = [0u64; 32];
    let mut returned = 0;
    let read = unsafe { GetTokenInformation(token, TokenUser, Some(buffer.as_mut_ptr().cast()), size_of_val(&buffer) as u32, &mut returned) };
    let _ = unsafe { CloseHandle(token) };
    read.is_ok() && unsafe { IsWellKnownSid((*buffer.as_ptr().cast::<TOKEN_USER>()).User.Sid, WinLocalSystemSid) }.as_bool()
}

const NOT_INSTALLED: u32 = 41;
const NOT_SYSTEM: u32 = 42;
const PROFILE_UNAVAILABLE: u32 = 43;

pub(super) fn refusal(code: u32) -> Option<&'static str> {
    match code {
        NOT_INSTALLED => Some("not an administrator-installed copy"),
        NOT_SYSTEM => Some("not LocalSystem"),
        PROFILE_UNAVAILABLE => Some("machine profile unavailable"),
        _ => None,
    }
}

#[test]
fn refusal_codes() {
    assert_eq!(refusal(41), Some("not an administrator-installed copy"));
    assert_eq!(refusal(42), Some("not LocalSystem"));
    assert_eq!(refusal(43), Some("machine profile unavailable"));
    assert_eq!(refusal(0), None);
    assert_eq!(refusal(1), None);
}

/// Runs the unattended host when the boot service started this process for it.
pub fn run_host_if_requested() -> bool {
    if std::env::args().nth(1).as_deref() != Some(HOST) {
        return false;
    }
    // Only the service's SYSTEM token and the administrator-installed copy may serve sign-in screens.
    if !crate::unattended_install::unattended_available() {
        std::process::exit(NOT_INSTALLED as i32);
    }
    if !is_local_system() {
        std::process::exit(NOT_SYSTEM as i32);
    }
    if enter_machine_profile().is_err() {
        std::process::exit(PROFILE_UNAVAILABLE as i32);
    }
    super::app::start_logging();
    let mut session = 0;
    match unsafe { windows::Win32::System::RemoteDesktop::ProcessIdToSessionId(std::process::id(), &mut session) } {
        Ok(()) => log::info!("unattended host session={session}"),
        Err(error) => log::warn!("unattended host session unknown: {error}"),
    }
    if let Some(report) = super::crash_report::recent().filter(|r| matches!(r.kind, "panic" | "nativeCrash")) {
        log::warn!(
            "previous {} version={} build={} stage={} reason={} site={:?}",
            report.kind,
            report.version,
            report.build,
            report.stage,
            report.reason,
            report.site
        );
    }
    activate();
    host();
    true
}

fn changed_error(previous: &mut Option<String>, next: Option<String>) -> bool {
    let changed = next.is_some() && *previous != next;
    *previous = next;
    changed
}

#[test]
fn report_changes_and_recurrence_after_success() {
    let mut last = None;
    assert!(changed_error(&mut last, Some("key".into())));
    assert!(!changed_error(&mut last, Some("key".into())));
    assert!(changed_error(&mut last, Some("helper".into())));
    assert!(!changed_error(&mut last, None));
    assert!(changed_error(&mut last, Some("helper".into())));
}

fn host() {
    use super::account::{AccountSlot, ShareState};
    use super::app::{HostActivity, HostNotice, network_runtime, serve_host_with_account};
    use super::settings::{Settings, local_device_id};
    use quietdesk_core::host::HostOptions;
    use std::sync::{Arc, Mutex};

    if let Err(error) = std::thread::Builder::new().name("host-power".into()).spawn(|| {
        let mut power = super::host_power::HostPower::default();
        loop {
            power.refresh(true, true);
            std::thread::sleep(Duration::from_secs(30));
        }
    }) {
        log::warn!("cannot monitor unattended host power: {error}");
    }

    let mut settings = Settings::load();
    let slot = AccountSlot::for_gui();
    slot.share_passwords().replace(&settings.share_passwords);
    let name = quietdesk_core::messages::device_display_name(&super::app::computer_name());
    let device = local_device_id();
    let activity = Arc::new(HostActivity::default());
    network_runtime().spawn(reports::serve(slot.clone(), activity.clone()));
    let mut last_error = None;
    loop {
        // The account helper restores the sign-in an administrator enrolled; without one nothing is offered.
        let failure = match settings.account_key() {
            Err(error) => Some(format!("account storage key unavailable: {error}")),
            Ok(mut key) => {
                let account = slot.start(key, name.clone(), device);
                key.fill(0);
                account.err().map(|error| format!("account helper start failed: {} ({})", error.message, error.code))
            }
        };
        if changed_error(&mut last_error, failure) {
            log::warn!("unattended host: {}", last_error.as_deref().unwrap());
        }
        if last_error.is_none() {
            let options = HostOptions {
                name: name.clone(),
                device_id: device,
                allow_control: true,
                clipboard: false,
                preferred: settings.preferred_host_quality(),
                limit: settings.quality_limit(),
                modifiers: settings.mac_modifiers,
                preferred_display: None,
            };
            let (_commands, queue) = tokio::sync::mpsc::unbounded_channel();
            let account = slot.clone();
            let notify = move |notice: HostNotice| match notice {
                HostNotice::Listening(listener) => {
                    if let Ok(address) = listener.local_addr() {
                        log::info!("unattended host listening port={}", address.port());
                        account.share(ShareState { sharing: true, port: address.port(), udp: false, lan: super::ui::local_addresses() });
                    }
                }
                HostNotice::Failed(reason) | HostNotice::Interrupted(reason) => log::warn!("unattended host stopped: {reason}"),
                // Every request for a local decision is dropped, which the session reads as a refusal.
                _ => {}
            };
            // The signed-in user's own listener keeps the configured port.
            network_runtime().block_on(serve_host_with_account(
                std::net::SocketAddr::from(([0; 4], 0)),
                None,
                Arc::new(Mutex::new(options)),
                queue,
                activity.clone(),
                slot.clone(),
                None,
                None,
                notify,
            ));
            slot.share(ShareState::default());
        }
        std::thread::sleep(Duration::from_secs(5));
    }
}

pub(super) const SETUP: &str = "--unattended-setup";
const REPORTS: &str = "connection-reports";
const ENABLE: &str = "enable";
const DISABLE: &str = "disable";

#[derive(serde::Serialize, serde::Deserialize)]
struct Request {
    link: String,
    pin: String,
}

type Outcome = std::result::Result<(), Box<dyn std::error::Error>>;

/// Runs the administrator half of turning unattended access on or off.
pub fn run_setup_if_requested() -> bool {
    let mut arguments = std::env::args().skip(1);
    if arguments.next().as_deref() != Some(SETUP) {
        return false;
    }
    // No cleanup thread before enter_machine_profile changes the environment. Only
    // this module logs setup events, never helper responses or request contents.
    super::app::start_file_logging(super::app::local_logs(), "quietdesk-unattended-setup", concat!(module_path!(), "=info"), false);
    let operation = arguments.next();
    log::info!(
        "unattended setup operation={}",
        match operation.as_deref() {
            Some(REPORTS) => REPORTS,
            Some(ENABLE) => ENABLE,
            Some(DISABLE) => DISABLE,
            _ => "unknown",
        }
    );
    let result = if !crate::unattended_install::unattended_available() {
        Err("not an administrator-installed copy")
    } else if !super::inject::is_process_elevated() {
        Err("administrator privileges required")
    } else if !matches!(
        crate::unattended_install::unattended_owner(),
        Ok(crate::unattended_install::Ownership::Current | crate::unattended_install::Ownership::Missing)
    ) {
        Err("check service ownership: another installation or inaccessible service")
    } else {
        match (operation.as_deref(), arguments.next()) {
            (Some(ENABLE), Some(request)) => enable(std::path::Path::new(&request)),
            (Some(DISABLE), None) => disable(),
            (Some(REPORTS), None) if crate::unattended_install::unattended_enabled() => reports::edit(),
            _ => Err("invalid operation or arguments"),
        }
    };
    match result {
        Err(error) => log::error!("unattended setup failed: {error}"),
        Ok(()) => log::info!("unattended setup succeeded"),
    }
    std::process::exit(i32::from(result.is_err()));
}

fn create_private_directory(path: &std::path::Path) -> Outcome {
    use windows::Win32::Foundation::{HLOCAL, LocalFree};
    use windows::Win32::Security::Authorization::{ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1};
    use windows::Win32::Security::{PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES};
    use windows::Win32::Storage::FileSystem::CreateDirectoryW;
    use windows::core::{PCWSTR, w};
    let name = super::util::wide(&path.to_string_lossy());
    let mut descriptor = PSECURITY_DESCRIPTOR::default();
    unsafe {
        // Program Files is readable by every user; this directory holds the machine's account sign-in.
        ConvertStringSecurityDescriptorToSecurityDescriptorW(w!("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"), SDDL_REVISION_1, &mut descriptor, None)?;
        let attributes =
            SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: descriptor.0, bInheritHandle: false.into() };
        let created = CreateDirectoryW(PCWSTR(name.as_ptr()), Some(&attributes));
        let _ = LocalFree(Some(HLOCAL(descriptor.0)));
        Ok(created?)
    }
}

// JSON errors may quote input and account messages can contain server-provided
// text. Only include the account code when it matches the identifier format.
fn setup_error(error: &(dyn std::error::Error + 'static)) -> String {
    if let Some(error) = error.downcast_ref::<std::io::Error>() {
        format!("I/O {:?} (OS code {:?})", error.kind(), error.raw_os_error())
    } else if let Some(error) = error.downcast_ref::<windows_service::Error>() {
        match error {
            windows_service::Error::Winapi(error) => format!("service OS code {:?}", error.raw_os_error()),
            _ => "service configuration error".into(),
        }
    } else if let Some(error) = error.downcast_ref::<windows::core::Error>() {
        format!("Windows HRESULT {:#x}", error.code().0)
    } else if let Some(error) = error.downcast_ref::<serde_json::Error>() {
        format!("JSON {:?}", error.classify())
    } else if let Some(error) = error.downcast_ref::<quietdesk_core::account::AccountBridgeError>() {
        let code = &error.code;
        if (1..=32).contains(&code.len()) && code.bytes().all(|byte| byte.is_ascii_lowercase() || byte == b'_') {
            format!("account helper error ({code})")
        } else {
            "account helper error".into()
        }
    } else {
        "local configuration error".into()
    }
}

#[test]
fn setup_does_not_log_dynamic_fields() {
    let mut error = quietdesk_core::account::AccountBridgeError { code: "private-link".into(), message: "123456".into() };
    assert_eq!(setup_error(&error), "account helper error");
    for code in ["network", "not_started", "a", &"a".repeat(32)] {
        error.code = code.into();
        assert_eq!(setup_error(&error), format!("account helper error ({code})"));
    }
    for code in ["network2", &"a".repeat(33), "", "Network", "网络", "network\n"] {
        error.code = code.into();
        assert_eq!(setup_error(&error), "account helper error");
    }
    let json = serde_json::from_str::<Request>(r#"{"link":123456}"#).err().unwrap();
    assert_eq!(setup_error(&json), "JSON Data");
    assert!(!setup_error(&std::io::Error::other("secret")).contains("secret"));
}

fn step<T, E: Into<Box<dyn std::error::Error>>>(stage: &'static str, result: Result<T, E>) -> Result<T, &'static str> {
    match result {
        Ok(value) => {
            log::info!("{stage} succeeded");
            Ok(value)
        }
        Err(error) => {
            log::warn!("{stage} failed: {}", setup_error(error.into().as_ref()));
            Err(stage)
        }
    }
}

// The helper executable lives under the profile and can remain mapped briefly
// after slot.stop(). Share one wait budget across cleanup and rollback.
const CLEANUP_WAIT: Duration = Duration::from_secs(9);

fn retry_cleanup(error: &std::io::Error, remaining: Duration) -> bool {
    use windows::Win32::Foundation::{ERROR_ACCESS_DENIED, ERROR_DIR_NOT_EMPTY, ERROR_LOCK_VIOLATION, ERROR_SHARING_VIOLATION, WIN32_ERROR};
    remaining >= Duration::from_millis(100)
        && matches!(
            error.raw_os_error().map(|code| WIN32_ERROR(code as u32)),
            Some(ERROR_ACCESS_DENIED | ERROR_DIR_NOT_EMPTY | ERROR_LOCK_VIOLATION | ERROR_SHARING_VIOLATION)
        )
}

#[test]
fn cleanup_only_retries_transient_windows_errors_with_time_left() {
    for code in [5, 32, 33, 145] {
        let error = std::io::Error::from_raw_os_error(code);
        assert!(retry_cleanup(&error, Duration::from_millis(100)));
        assert!(!retry_cleanup(&error, Duration::from_millis(99)));
        assert!(!retry_cleanup(&error, Duration::ZERO));
    }
    for code in [2, 3, 87, 112] {
        assert!(!retry_cleanup(&std::io::Error::from_raw_os_error(code), CLEANUP_WAIT));
    }
    assert!(!retry_cleanup(&std::io::Error::other("unknown"), CLEANUP_WAIT));
}

fn remove_machine_state(remaining: &mut Duration) -> Outcome {
    let mut retries = 0;
    let before = *remaining;
    let result = crate::unattended_install::remove_unattended_with_retry(|error| {
        if !retry_cleanup(error, *remaining) {
            return false;
        }
        let start = Instant::now();
        std::thread::sleep(Duration::from_millis(100));
        *remaining = remaining.saturating_sub(start.elapsed());
        retries += 1;
        true
    });
    if retries > 0 {
        log::info!("machine directory cleanup retries={retries} waited_ms={}", (before - *remaining).as_millis());
    }
    result
}

fn enable(request: &std::path::Path) -> Result<(), &'static str> {
    use super::account::AccountSlot;
    use quietdesk_core::account::AccountBridge;

    let bytes = std::fs::read(request);
    let _ = step("delete request", std::fs::remove_file(request));
    let Request { link, pin } = step("parse request JSON", serde_json::from_slice(&step("read request", bytes)?))?;
    // Validate again after elevation, before touching the installed profile.
    if !quietdesk_desktop_native::account::official_link(&link) {
        return Err("invalid account enrollment link");
    }
    let mut remaining = CLEANUP_WAIT;
    step("remove previous state", remove_machine_state(&mut remaining))?;
    step("create machine directory", create_private_directory(&state_directory().ok_or("missing installation directory")?))?;
    let enrolled = (|| -> Result<(), &'static str> {
        step("open machine profile", enter_machine_profile())?;
        let mut settings = super::settings::Settings::load();
        let slot = AccountSlot::for_gui();
        let mut key = step("obtain account storage key", settings.account_key())?;
        let name = quietdesk_core::messages::device_display_name(&super::app::computer_name());
        let account = slot.start(key, name, super::settings::local_device_id());
        key.fill(0);
        let account = step("start account helper", account)?;
        let enrolled = (|| -> Result<(), &'static str> {
            step("account enrollment request", account.request("account.login.link", serde_json::json!({ "link": link })))?;
            let deadline = Instant::now() + Duration::from_secs(60);
            let member = loop {
                if let Some(member) = account.snapshot().and_then(|state| state.membership()) {
                    break member;
                }
                if Instant::now() >= deadline {
                    return Err("account enrollment timed out");
                }
                std::thread::sleep(Duration::from_millis(250));
            };
            // The password replaces the local confirmation nobody is present to give.
            log::info!("account enrollment succeeded");
            step(
                "configure direct access",
                account.request("account.settings.set", serde_json::json!({ "accountDirect": true, "confirmAccountDirect": false })),
            )?;
            let sealed = super::share_password::seal(&pin, &super::share_password::scope(&member)).ok_or("无法保存无人值守密码")?;
            settings.share_passwords = [(super::share_password::scope(&member), sealed)].into_iter().collect();
            step("save password verifier", settings.save())
        })();
        if enrolled.is_err() {
            let _ = step("account logout", account.request("account.logout", serde_json::json!({})));
        }
        slot.stop();
        enrolled
    })();
    let installed = enrolled
        .and_then(|()| step("allow service Ctrl+Alt+Del", crate::unattended_install::allow_secure_attention()))
        .and_then(|()| step("register and start service", super::unattended_service::install()));
    if installed.is_err() {
        let _ = step("rollback machine state", remove_machine_state(&mut remaining));
    }
    installed
}

fn disable() -> Result<(), &'static str> {
    use quietdesk_core::account::AccountBridge;
    // Stop the host first; only one helper may hold the machine sign-in.
    let stopped = step("stop service", crate::unattended_install::pause_current_unattended())?;
    if state_directory().is_some_and(|state| state.is_dir()) && step("open machine profile", enter_machine_profile()).is_ok() {
        let slot = super::account::AccountSlot::for_gui();
        if let Ok(mut key) = step("obtain account storage key", super::settings::Settings::load().account_key()) {
            let name = quietdesk_core::messages::device_display_name(&super::app::computer_name());
            // Removing the device from the account is best effort; the local sign-in is deleted either way.
            if let Ok(account) = step("start account helper", slot.start(key, name, super::settings::local_device_id())) {
                let _ = step("account logout", account.request("account.logout", serde_json::json!({})));
            }
            key.fill(0);
            slot.stop();
        }
    }
    std::mem::forget(stopped);
    let mut remaining = CLEANUP_WAIT;
    step("remove service and machine state", remove_machine_state(&mut remaining))
}

fn run_elevated(window: windows::Win32::Foundation::HWND, parameters: &str) -> bool {
    use windows::Win32::Foundation::CloseHandle;
    use windows::Win32::System::Threading::{GetExitCodeProcess, WaitForSingleObject};
    use windows::Win32::UI::Shell::{SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW, ShellExecuteExW};
    use windows::Win32::UI::WindowsAndMessaging::SW_HIDE;
    use windows::core::{PCWSTR, w};
    let Some(executable) = crate::unattended_install::unattended_executable() else { return false };
    let file = super::util::wide(&executable.to_string_lossy());
    let parameters = super::util::wide(parameters);
    let mut info = SHELLEXECUTEINFOW {
        cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
        fMask: SEE_MASK_NOCLOSEPROCESS,
        hwnd: window,
        lpVerb: w!("runas"),
        lpFile: PCWSTR(file.as_ptr()),
        lpParameters: PCWSTR(parameters.as_ptr()),
        nShow: SW_HIDE.0,
        ..Default::default()
    };
    if unsafe { ShellExecuteExW(&mut info) }.is_err() || info.hProcess.is_invalid() {
        return false;
    }
    let mut code = 1;
    unsafe {
        // Enrollment, service registration and the first start are all bounded below this.
        let finished = WaitForSingleObject(info.hProcess, 150_000) == windows::Win32::Foundation::WAIT_OBJECT_0;
        let read = GetExitCodeProcess(info.hProcess, &mut code);
        let _ = CloseHandle(info.hProcess);
        finished && read.is_ok() && code == 0
    }
}

/// Asks an administrator to remove the boot service and the machine sign-in.
pub(super) fn request_disable(window: windows::Win32::Foundation::HWND) -> bool {
    run_elevated(window, &format!("{SETUP} {DISABLE}"))
}

/// Asks an administrator to enroll this computer with `link` and start the boot service.
pub(super) fn request_enable(window: windows::Win32::Foundation::HWND, link: &str, pin: &str) -> bool {
    use std::io::Write;
    if !quietdesk_desktop_native::account::official_link(link) {
        return false;
    }
    let Ok(directory) = super::account_helper::helper_root() else { return false };
    let path = directory.join(format!("unattended-{}.json", uuid::Uuid::new_v4()));
    let written = serde_json::to_vec(&Request { link: link.into(), pin: pin.into() }).ok().is_some_and(|mut request| {
        let written = std::fs::create_dir_all(&directory)
            .and_then(|()| std::fs::OpenOptions::new().write(true).create_new(true).open(&path))
            .and_then(|mut file| file.write_all(&request));
        request.fill(0);
        written.is_ok()
    });
    let enabled = written && run_elevated(window, &format!("{SETUP} {ENABLE} \"{}\"", path.display()));
    let _ = std::fs::remove_file(&path);
    enabled
}

pub(super) fn report_prompt(server: &str) -> String {
    use super::localization::english;
    if english() {
        format!(
            "Send reports for future connections to {}?\n\nAdmins can view and export records linked to this account and device for up to 14 days. These include successful and failed attempts, times, app version, role, route changes, P2P checks, video quality and error categories.\n\nNo raw logs, addresses, screen content, input, clipboard or passwords are sent. Disable to stop reporting and clear pending records.",
            server
        )
    } else {
        format!(
            "向 {} 上报此后每次连接的诊断记录？\n\n包括成功和失败的尝试、时间、版本、角色、线路切换、打洞探测、画面质量和错误分类。管理员可按账号和设备查看、导出，最多保留 14 天。\n\n不含原始日志、连接地址、屏幕、输入、剪贴板或密码。关闭后停止发送并清除待发记录。",
            server
        )
    }
}

pub(super) fn review_reports(window: windows::Win32::Foundation::HWND) -> bool {
    crate::unattended_install::unattended_enabled() && run_elevated(window, &format!("{SETUP} {REPORTS}"))
}
