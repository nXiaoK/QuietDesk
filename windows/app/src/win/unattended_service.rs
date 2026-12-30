//! The boot service behind unattended sharing. It runs as LocalSystem, holds no
//! connection itself, and keeps one unattended host alive in the session shown
//! on the physical console, including before anyone has signed in.
use super::unattended::HOST;
use super::util::wide;
use std::time::{Duration, Instant};
use windows::Win32::Foundation::{CloseHandle, HANDLE, WAIT_OBJECT_0};
use windows::Win32::Security::{
    DuplicateTokenEx, SecurityImpersonation, SetTokenInformation, TOKEN_ADJUST_DEFAULT, TOKEN_ADJUST_SESSIONID, TOKEN_ALL_ACCESS, TOKEN_ASSIGN_PRIMARY,
    TOKEN_DUPLICATE, TOKEN_QUERY, TokenPrimary, TokenSessionId,
};
use windows::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE, JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
    SetInformationJobObject, TerminateJobObject,
};
use windows::Win32::System::RemoteDesktop::WTSGetActiveConsoleSessionId;
use windows::Win32::System::Threading::{
    CREATE_NO_WINDOW, CREATE_SUSPENDED, CreateProcessAsUserW, GetCurrentProcess, OpenProcessToken, PROCESS_INFORMATION, ResumeThread, STARTUPINFOW,
    WaitForSingleObject,
};
use windows::core::{PCWSTR, PWSTR};
use windows_service::service::{
    ServiceAccess, ServiceAction, ServiceActionType, ServiceControl, ServiceControlAccept, ServiceExitCode, ServiceFailureActions, ServiceFailureResetPeriod,
    ServiceState, ServiceStatus, ServiceType,
};
use windows_service::service_control_handler::{self, ServiceControlHandlerResult};
use windows_service::service_manager::{ServiceManager, ServiceManagerAccess};
use windows_service::{define_windows_service, service_dispatcher};

use crate::unattended_install::UNATTENDED_SERVICE as SERVICE_NAME;
pub(super) const SERVICE: &str = "--unattended-service";
const NO_CONSOLE: u32 = u32::MAX;

define_windows_service!(service_entry, service_main);

/// Hands the process to the service control manager when it was started as the boot service.
pub fn run_service_if_requested() -> bool {
    if std::env::args().nth(1).as_deref() != Some(SERVICE) {
        return false;
    }
    if crate::unattended_install::unattended_available() {
        if let Some(root) = crate::unattended_install::unattended_state_directory().filter(|root| root.is_dir()) {
            // Hold the existing private root against deletion while the logger creates its children.
            use std::os::windows::fs::OpenOptionsExt;
            use windows::Win32::Storage::FileSystem::{FILE_FLAG_BACKUP_SEMANTICS, FILE_SHARE_READ, FILE_SHARE_WRITE};
            if let Ok(_root) =
                std::fs::OpenOptions::new().read(true).share_mode((FILE_SHARE_READ | FILE_SHARE_WRITE).0).custom_flags(FILE_FLAG_BACKUP_SEMANTICS.0).open(&root)
            {
                super::app::start_file_logging(super::app::log_directory(&root.join("Local")), "quietdesk-unattended-service", "info", true);
                log::info!("unattended service starting {} (build {})", env!("QUIETDESK_VERSION"), env!("QUIETDESK_BUILD_NUMBER"));
            }
        }
        if let Err(error) = service_dispatcher::start(SERVICE_NAME, service_entry) {
            log::error!("unattended service dispatcher failed: {error}");
        }
    }
    true
}

fn service_main(_: Vec<std::ffi::OsString>) {
    if let Err(error) = serve() {
        log::error!("unattended service stopped: {error}");
    }
}

/// The host and every helper it starts end with this handle.
struct Host {
    process: HANDLE,
    job: HANDLE,
    session: u32,
    started: Instant,
}

impl Host {
    fn start(session: u32) -> windows::core::Result<Self> {
        let executable =
            crate::unattended_install::unattended_executable().ok_or_else(|| windows::core::Error::from(windows::Win32::Foundation::E_ACCESSDENIED))?;
        let directory = executable.parent().map(|parent| wide(&parent.to_string_lossy()));
        let mut command = wide(&format!("\"{}\" {HOST}", executable.display()));
        let mut desktop = wide("winsta0\\default");
        unsafe {
            let mut own = HANDLE::default();
            OpenProcessToken(
                GetCurrentProcess(),
                TOKEN_DUPLICATE | TOKEN_ASSIGN_PRIMARY | TOKEN_QUERY | TOKEN_ADJUST_SESSIONID | TOKEN_ADJUST_DEFAULT,
                &mut own,
            )?;
            let mut token = HANDLE::default();
            let duplicated = DuplicateTokenEx(own, TOKEN_ALL_ACCESS, None, SecurityImpersonation, TokenPrimary, &mut token);
            let _ = CloseHandle(own);
            duplicated?;
            // A copy of the service's own token, moved to the console session. No user token is used.
            let moved = SetTokenInformation(token, TokenSessionId, std::ptr::from_ref(&session).cast(), size_of::<u32>() as u32);
            let job = moved.and_then(|()| CreateJobObjectW(None, PCWSTR::null()));
            let Ok(job) = job else {
                let _ = CloseHandle(token);
                return Err(job.unwrap_err());
            };
            let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
            limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            let startup = STARTUPINFOW { cb: size_of::<STARTUPINFOW>() as u32, lpDesktop: PWSTR(desktop.as_mut_ptr()), ..Default::default() };
            let mut created = PROCESS_INFORMATION::default();
            let result = SetInformationJobObject(job, JobObjectExtendedLimitInformation, std::ptr::from_ref(&limits).cast(), size_of_val(&limits) as u32)
                .and_then(|()| {
                    CreateProcessAsUserW(
                        Some(token),
                        PCWSTR::null(),
                        Some(PWSTR(command.as_mut_ptr())),
                        None,
                        None,
                        false,
                        CREATE_SUSPENDED | CREATE_NO_WINDOW,
                        None,
                        directory.as_ref().map_or(PCWSTR::null(), |directory| PCWSTR(directory.as_ptr())),
                        &startup,
                        &mut created,
                    )
                });
            let _ = CloseHandle(token);
            if let Err(error) = result {
                let _ = CloseHandle(job);
                return Err(error);
            }
            let host = Self { process: created.hProcess, job, session, started: Instant::now() };
            let assigned = AssignProcessToJobObject(job, created.hProcess);
            if assigned.is_ok() {
                ResumeThread(created.hThread);
            }
            let _ = CloseHandle(created.hThread);
            // Dropping `host` ends a process that could not be placed in the job.
            assigned.map(|()| host)
        }
    }

    fn running(&self) -> bool {
        unsafe { WaitForSingleObject(self.process, 0) != WAIT_OBJECT_0 }
    }

    fn finish(self, refusals: &mut Refusals) {
        let requested = self.running();
        if requested {
            unsafe {
                let _ = TerminateJobObject(self.job, 0);
                if WaitForSingleObject(self.process, 1000) != WAIT_OBJECT_0 {
                    log::warn!("unattended host session={} service termination pending", self.session);
                    return;
                }
            }
        }
        let mut code = 0;
        if let Err(error) = unsafe { windows::Win32::System::Threading::GetExitCodeProcess(self.process, &mut code) } {
            log::warn!("unattended host exit code unavailable: {error}");
            return;
        }
        let reason = super::unattended::refusal(code);
        if refusals.record(reason) {
            log::info!(
                "unattended host exited session={} code={code} runtime_ms={} service_requested={requested} reason={} consecutive_refusals={}",
                self.session,
                self.started.elapsed().as_millis(),
                reason.unwrap_or("other"),
                refusals.count
            );
        }
    }
}

#[derive(Default)]
struct Refusals {
    last: Option<&'static str>,
    count: u64,
}

impl Refusals {
    fn record(&mut self, reason: Option<&'static str>) -> bool {
        if self.last != reason || reason.is_none() {
            self.count = 0;
        }
        self.last = reason;
        if reason.is_some() {
            self.count += 1;
        }
        self.count <= 1 || self.count.is_multiple_of(20)
    }
}

#[test]
fn repeated_refusals() {
    let mut refusals = Refusals::default();
    for n in 1..=41 {
        assert_eq!(refusals.record(Some("profile")), matches!(n, 1 | 20 | 40));
    }
    assert!(refusals.record(Some("token")));
    assert!(refusals.record(None));
    assert!(refusals.record(Some("token")));
    assert!(refusals.record(None));
    assert!(refusals.record(None));
}

impl Drop for Host {
    fn drop(&mut self) {
        unsafe {
            let _ = TerminateJobObject(self.job, 0);
            let _ = windows::Win32::System::Threading::TerminateProcess(self.process, 0);
            let _ = CloseHandle(self.process);
            let _ = CloseHandle(self.job);
        }
    }
}

const SECURE_ATTENTION: PCWSTR = windows::core::w!("Global\\QuietDeskUnattendedSecureAttention");

/// Asks the boot service for Ctrl+Alt+Del. Windows ignores the request of a process outside
/// session 0, which is where the host runs.
pub(super) fn request_secure_attention() -> bool {
    use windows::Win32::System::Threading::{EVENT_MODIFY_STATE, OpenEventW, SetEvent};
    let Ok(event) = (unsafe { OpenEventW(EVENT_MODIFY_STATE, false, SECURE_ATTENTION) }) else { return false };
    let signalled = unsafe { SetEvent(event) }.is_ok();
    let _ = unsafe { CloseHandle(event) };
    signalled
}

/// Sends Ctrl+Alt+Del to the console session each time the host asks.
fn serve_secure_attention() {
    use windows::Win32::Foundation::{ERROR_ALREADY_EXISTS, GetLastError, HLOCAL, LocalFree};
    use windows::Win32::Security::Authorization::{ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1};
    use windows::Win32::Security::{PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES};
    use windows::Win32::System::LibraryLoader::{GetProcAddress, LOAD_LIBRARY_SEARCH_SYSTEM32, LoadLibraryExW};
    use windows::Win32::System::Threading::{CreateEventW, INFINITE};
    use windows::core::{s, w};
    // sas.dll is absent from some Windows editions.
    let Ok(library) = (unsafe { LoadLibraryExW(w!("sas.dll"), None, LOAD_LIBRARY_SEARCH_SYSTEM32) }) else {
        log::warn!("Ctrl+Alt+Del unavailable: sas.dll missing or inaccessible");
        return;
    };
    let Some(send) = (unsafe { GetProcAddress(library, s!("SendSAS")) }) else {
        log::warn!("Ctrl+Alt+Del unavailable: SendSAS missing");
        return;
    };
    let send: unsafe extern "system" fn(i32) = unsafe { std::mem::transmute(send) };
    let mut descriptor = PSECURITY_DESCRIPTOR::default();
    // Only LocalSystem, which the host runs as, may signal the event.
    if unsafe { ConvertStringSecurityDescriptorToSecurityDescriptorW(w!("D:P(A;;GA;;;SY)"), SDDL_REVISION_1, &mut descriptor, None) }.is_err() {
        log::warn!("secure attention event security descriptor failed");
        return;
    }
    let attributes = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: descriptor.0, bInheritHandle: false.into() };
    let event = unsafe { CreateEventW(Some(&attributes), false, false, SECURE_ATTENTION) };
    // An event that already existed was not created with this access list.
    let foreign = unsafe { GetLastError() } == ERROR_ALREADY_EXISTS;
    let _ = unsafe { LocalFree(Some(HLOCAL(descriptor.0))) };
    let Ok(event) = event else {
        log::warn!("secure attention event creation failed");
        return;
    };
    if foreign {
        log::warn!("unattended secure attention event already exists");
        return;
    }
    log::info!("Ctrl+Alt+Del channel ready");
    while unsafe { WaitForSingleObject(event, INFINITE) } == WAIT_OBJECT_0 {
        // FALSE: the caller is a service, not an application of the signed-in user.
        log::info!("forwarding Ctrl+Alt+Del via SendSAS");
        unsafe { send(0) };
    }
}

fn serve() -> windows_service::Result<()> {
    let (stop, stopped) = std::sync::mpsc::sync_channel(1);
    let status = service_control_handler::register(SERVICE_NAME, move |control| match control {
        ServiceControl::Stop | ServiceControl::Shutdown => {
            log::info!("unattended service received {control:?}");
            let _ = stop.try_send(());
            ServiceControlHandlerResult::NoError
        }
        ServiceControl::Interrogate => ServiceControlHandlerResult::NoError,
        _ => ServiceControlHandlerResult::NotImplemented,
    })?;
    let mut state = ServiceStatus {
        service_type: ServiceType::OWN_PROCESS,
        current_state: ServiceState::Running,
        controls_accepted: ServiceControlAccept::STOP | ServiceControlAccept::SHUTDOWN,
        exit_code: ServiceExitCode::Win32(0),
        checkpoint: 0,
        wait_hint: Duration::default(),
        process_id: None,
    };
    status.set_service_status(state.clone())?;
    match reconcile_recovery() {
        Ok(true) => log::info!("updated service recovery: restart after 5/30/60 seconds, reset after 3600 seconds"),
        Ok(false) => log::info!("service recovery verified: restart after 5/30/60 seconds, reset after 3600 seconds"),
        Err(error) => log::warn!("could not verify or update service recovery: {error}"),
    }
    std::thread::spawn(serve_secure_attention);
    let mut host: Option<Host> = None;
    let mut previous_session = None;
    let mut refusals = Refusals::default();
    let mut next_start = Instant::now();
    while stopped.recv_timeout(Duration::from_millis(500)).is_err() {
        // The host cannot leave its session. A new console session gets a new host,
        // and the viewer reconnects through the account as it would after a restart.
        let session = unsafe { WTSGetActiveConsoleSessionId() };
        if host.as_ref().is_some_and(|host| host.session != session || !host.running()) {
            host.take().unwrap().finish(&mut refusals);
        }
        if previous_session != Some(session) {
            log::info!("console session changed from {previous_session:?} to {session}");
            previous_session = Some(session);
            refusals = Refusals::default();
        }
        // A retry that lives through the restart interval has recovered. Report
        // its launch even when short-lived, identical refusals were suppressed.
        if refusals.count != 0 && host.is_some() && Instant::now() >= next_start {
            log::info!("unattended host running after retry session={session}");
            refusals = Refusals::default();
        }
        if host.is_none() && session != NO_CONSOLE && Instant::now() >= next_start {
            next_start = Instant::now() + Duration::from_secs(3);
            match Host::start(session) {
                Ok(started) => {
                    // Sample retries along with the corresponding repeated refusal.
                    if refusals.count == 0 {
                        log::info!("started unattended host session={session}");
                    }
                    host = Some(started);
                }
                Err(error) => log::warn!("unattended host could not start in session {session}: {error}"),
            }
        }
    }
    if let Some(host) = host {
        host.finish(&mut refusals);
    }
    log::info!("unattended service stopped");
    state.current_state = ServiceState::Stopped;
    state.controls_accepted = ServiceControlAccept::empty();
    status.set_service_status(state)
}

/// Registers the boot service for this installed copy and starts it. Requires an administrator.
pub(super) fn install() -> std::result::Result<(), Box<dyn std::error::Error>> {
    use windows_service::service::{ServiceErrorControl, ServiceInfo, ServiceStartType};
    let manager = ServiceManager::local_computer(None::<&str>, ServiceManagerAccess::CONNECT | ServiceManagerAccess::CREATE_SERVICE)?;
    let service = manager.create_service(
        &ServiceInfo {
            name: SERVICE_NAME.into(),
            display_name: "QuietDesk Unattended Access".into(),
            service_type: ServiceType::OWN_PROCESS,
            start_type: ServiceStartType::AutoStart,
            error_control: ServiceErrorControl::Normal,
            executable_path: crate::unattended_install::unattended_executable().ok_or("missing installation directory")?,
            launch_arguments: vec![SERVICE.into()],
            dependencies: vec![],
            // LocalSystem: the only account that may start a process on the sign-in desktop.
            account_name: None,
            account_password: None,
        },
        ServiceAccess::CHANGE_CONFIG | ServiceAccess::START | ServiceAccess::QUERY_STATUS,
    )?;
    service.set_description("Lets devices of the enrolled QuietDesk account reach this computer before a user signs in.")?;
    service.update_failure_actions(recovery_policy())?;
    Ok(service.start::<&str>(&[])?)
}

// SCM repeats the final action for all subsequent failures.
fn recovery_policy() -> ServiceFailureActions {
    ServiceFailureActions {
        reset_period: ServiceFailureResetPeriod::After(Duration::from_secs(3600)),
        reboot_msg: None,
        command: None,
        actions: Some(
            [5, 30, 60].into_iter().map(|seconds| ServiceAction { action_type: ServiceActionType::Restart, delay: Duration::from_secs(seconds) }).collect(),
        ),
    }
}

fn reconcile_recovery() -> windows_service::Result<bool> {
    let manager = ServiceManager::local_computer(None::<&str>, ServiceManagerAccess::CONNECT)?;
    let service = manager.open_service(SERVICE_NAME, ServiceAccess::QUERY_CONFIG | ServiceAccess::CHANGE_CONFIG | ServiceAccess::START)?;
    let current = service.get_failure_actions()?;
    let expected = recovery_policy();
    // None leaves any unrelated command and reboot message untouched.
    if current.reset_period == expected.reset_period && current.actions == expected.actions {
        return Ok(false);
    }
    service.update_failure_actions(expected)?;
    Ok(true)
}

#[test]
fn recovery_keeps_restarting() {
    let policy = recovery_policy();
    assert_eq!(policy.reset_period, ServiceFailureResetPeriod::After(Duration::from_secs(3600)));
    let actions = policy.actions.unwrap();
    assert!(actions.iter().all(|action| action.action_type == ServiceActionType::Restart));
    assert_eq!(actions.iter().map(|action| action.delay.as_millis()).collect::<Vec<_>>(), [5000, 30000, 60000]);
}
