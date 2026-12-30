use std::path::{Path, PathBuf};
use windows::Win32::Foundation::ERROR_SERVICE_DOES_NOT_EXIST;
use windows_service::service::{Service, ServiceAccess, ServiceState};
use windows_service::service_manager::{ServiceManager, ServiceManagerAccess};

fn program_files() -> Option<std::path::PathBuf> {
    use std::os::windows::ffi::OsStringExt;
    use windows::Win32::System::Com::CoTaskMemFree;
    use windows::Win32::UI::Shell::{FOLDERID_ProgramFiles, KF_FLAG_DEFAULT, SHGetKnownFolderPath};

    unsafe {
        let path = SHGetKnownFolderPath(&FOLDERID_ProgramFiles, KF_FLAG_DEFAULT, None).ok()?;
        let directory = std::path::PathBuf::from(std::ffi::OsString::from_wide(path.as_wide()));
        CoTaskMemFree(Some(path.0.cast()));
        Some(directory)
    }
}

pub const UNATTENDED_SERVICE: &str = "QuietDeskUnattended";
const UNATTENDED_STATE: &str = "UnattendedState";

fn installed_image(root: &Path) -> PathBuf {
    root.join("QuietDesk").join("QuietDesk.exe")
}

fn is_installed_image(root: &Path, exe: &Path) -> bool {
    exe == installed_image(root)
}

/// Only pass this known-folder path to elevated launches and SCM. The spelling
/// returned by current_exe may itself be a link outside Program Files.
pub(crate) fn unattended_executable() -> Option<PathBuf> {
    let root = program_files()?;
    // Resolve the known folder and running image independently so a junction
    // redirecting the application directory outside Program Files fails closed.
    let exe = std::env::current_exe().and_then(std::fs::canonicalize).ok()?;
    is_installed_image(&root.canonicalize().ok()?, &exe).then(|| installed_image(&root))
}

pub(crate) fn unattended_available() -> bool {
    unattended_executable().is_some()
}

pub(crate) fn unattended_state_directory() -> Option<PathBuf> {
    Some(unattended_executable()?.parent()?.join(UNATTENDED_STATE))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Ownership {
    Current,
    Other,
    Missing,
}

fn ownership(command: Option<&str>, exe: &Path) -> Ownership {
    let Some(command) = command.map(str::trim).filter(|s| !s.is_empty()) else { return Ownership::Missing };
    let Some(expected) = exe.to_str() else { return Ownership::Other };
    let matches = if let Some(quoted) = command.strip_prefix('"') {
        quoted.split_once('"').is_some_and(|(path, rest)| path.eq_ignore_ascii_case(expected) && (rest.is_empty() || rest.starts_with(char::is_whitespace)))
    } else {
        command.get(..expected.len()).is_some_and(|prefix| prefix.eq_ignore_ascii_case(expected))
            && (command.len() == expected.len() || command[expected.len()..].starts_with(char::is_whitespace))
    };
    if matches { Ownership::Current } else { Ownership::Other }
}

fn service_owner(service: &Service, exe: &Path) -> windows_service::Result<Ownership> {
    let config = service.query_config()?;
    // A registered service with an unreadable or empty command is never ours.
    Ok(if ownership(config.executable_path.to_str(), exe) == Ownership::Current { Ownership::Current } else { Ownership::Other })
}

fn unattended_service(access: ServiceAccess, exe: &Path) -> windows_service::Result<(Ownership, Option<Service>)> {
    match ServiceManager::local_computer(None::<&str>, ServiceManagerAccess::CONNECT)?.open_service(UNATTENDED_SERVICE, access | ServiceAccess::QUERY_CONFIG) {
        Ok(service) => {
            let owner = service_owner(&service, exe)?;
            Ok((owner, (owner == Ownership::Current).then_some(service)))
        }
        Err(windows_service::Error::Winapi(error)) if error.raw_os_error() == Some(ERROR_SERVICE_DOES_NOT_EXIST.0 as i32) => Ok((Ownership::Missing, None)),
        Err(error) => Err(error),
    }
}

fn missing_path() -> windows_service::Error {
    windows_service::Error::Winapi(std::io::ErrorKind::NotFound.into())
}

pub(crate) fn unattended_owner() -> windows_service::Result<Ownership> {
    Ok(unattended_service(ServiceAccess::QUERY_CONFIG, &unattended_executable().ok_or_else(missing_path)?)?.0)
}

pub fn unattended_enabled() -> bool {
    matches!(unattended_owner(), Ok(Ownership::Current))
}

fn stop_unattended(service: &Service) -> windows_service::Result<bool> {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
    let mut was_running = false;
    loop {
        match service.query_status()?.current_state {
            ServiceState::Stopped => return Ok(was_running),
            ServiceState::StopPending => {}
            _ => {
                was_running = true;
                // The service may finish stopping between the query and this request.
                let _ = service.stop();
            }
        }
        if std::time::Instant::now() >= deadline {
            return Err(windows_service::Error::Winapi(std::io::Error::from(std::io::ErrorKind::TimedOut)));
        }
        std::thread::sleep(std::time::Duration::from_millis(200));
    }
}

/// Keeps the unattended host out of the installed files while setup replaces them.
pub struct UnattendedPause(Option<(Service, PathBuf)>);

pub(crate) fn pause_current_unattended() -> windows_service::Result<UnattendedPause> {
    pause_target(unattended_executable().ok_or_else(missing_path)?)
}

fn pause_target(exe: PathBuf) -> windows_service::Result<UnattendedPause> {
    let (_, Some(service)) = unattended_service(ServiceAccess::QUERY_STATUS | ServiceAccess::STOP | ServiceAccess::START, &exe)? else {
        return Ok(UnattendedPause(None));
    };
    Ok(UnattendedPause(stop_unattended(&service)?.then_some((service, exe))))
}

impl Drop for UnattendedPause {
    fn drop(&mut self) {
        if let Some((service, exe)) = &self.0 {
            if !matches!(service_owner(service, exe), Ok(Ownership::Current)) {
                return;
            }
            // A failed start is retried by Windows at the next boot.
            let _ = service.start::<&str>(&[]);
        }
    }
}

mod secure_attention {
    use windows::Win32::Foundation::{ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND};
    use windows::Win32::System::Registry::{HKEY_LOCAL_MACHINE, REG_DWORD, RRF_RT_REG_DWORD, RegDeleteKeyValueW, RegGetValueW, RegSetKeyValueW};
    use windows::core::{PCWSTR, w};

    const KEY: PCWSTR = w!("SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Policies\\System");
    const NAME: PCWSTR = w!("SoftwareSASGeneration");
    /// The policy bit that lets services request Ctrl+Alt+Del.
    const SERVICES: u32 = 1;
    /// Holds the policy value from before unattended access changed it; empty when it was not set.
    const PREVIOUS: &str = "secure-attention-policy";

    fn read() -> std::io::Result<Option<u32>> {
        let mut value = 0u32;
        let mut size = size_of::<u32>() as u32;
        let status = unsafe { RegGetValueW(HKEY_LOCAL_MACHINE, KEY, NAME, RRF_RT_REG_DWORD, None, Some((&raw mut value).cast()), Some(&mut size)) };
        if matches!(status, ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND) {
            return Ok(None);
        }
        status.ok()?;
        Ok(Some(value))
    }

    fn write(value: u32) -> std::io::Result<()> {
        Ok(unsafe { RegSetKeyValueW(HKEY_LOCAL_MACHINE, KEY, NAME, REG_DWORD.0, Some((&raw const value).cast()), size_of::<u32>() as u32) }.ok()?)
    }

    /// Windows ignores a service's Ctrl+Alt+Del request unless this policy allows it.
    pub fn allow(state: &std::path::Path) -> std::io::Result<()> {
        let previous = read()?;
        if previous.is_some_and(|value| value & SERVICES != 0) {
            return Ok(());
        }
        std::fs::write(state.join(PREVIOUS), previous.map(|value| value.to_string()).unwrap_or_default())?;
        write(previous.unwrap_or(0) | SERVICES)
    }

    /// Puts the policy back unless someone changed it after `allow`.
    pub fn restore(state: &std::path::Path) -> std::io::Result<()> {
        let Ok(previous) = std::fs::read_to_string(state.join(PREVIOUS)) else { return Ok(()) };
        let previous = previous.parse::<u32>().ok();
        if read()? != Some(previous.unwrap_or(0) | SERVICES) {
            return Ok(());
        }
        match previous {
            Some(value) => write(value),
            None => Ok(unsafe { RegDeleteKeyValueW(HKEY_LOCAL_MACHINE, KEY, NAME) }.ok()?),
        }
    }
}

/// Lets the unattended host request Ctrl+Alt+Del. Requires an administrator.
pub(crate) fn allow_secure_attention() -> std::io::Result<()> {
    secure_attention::allow(&unattended_state_directory().ok_or(std::io::ErrorKind::NotFound)?)
}

pub(crate) fn remove_unattended_with_retry(retry: impl FnMut(&std::io::Error) -> bool) -> Result<(), Box<dyn std::error::Error>> {
    remove_target(&unattended_executable().ok_or_else(missing_path)?, retry)
}

fn remove_target(exe: &Path, mut retry: impl FnMut(&std::io::Error) -> bool) -> Result<(), Box<dyn std::error::Error>> {
    let (owner, service) = unattended_service(ServiceAccess::QUERY_STATUS | ServiceAccess::STOP | ServiceAccess::DELETE, exe)?;
    if owner == Ownership::Other {
        return Ok(());
    }
    if let Some(service) = service {
        stop_unattended(&service)?;
        service.delete()?;
    }
    let state = exe.parent().ok_or_else(missing_path)?.join(UNATTENDED_STATE);
    secure_attention::restore(&state)?;
    loop {
        // Recheck the entry on every attempt. Never repeat service or policy changes.
        let result = match std::fs::symlink_metadata(&state) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(error),
            // A link is removed without following it.
            Ok(metadata) if !metadata.file_type().is_dir() => std::fs::remove_file(&state),
            Ok(_) => std::fs::remove_dir_all(&state),
        };
        match result {
            Err(error) if retry(&error) => continue,
            other => return Ok(other?),
        }
    }
}

#[test]
fn unattended_installation_paths() {
    let root = Path::new(r"C:\Program Files");
    assert!(is_installed_image(root, &root.join(r"QuietDesk\QuietDesk.exe")));
    for path in
        [r"C:\Users\a\AppData\Local\Programs\QuietDesk\QuietDesk.exe", r"D:\QuietDesk\QuietDesk.exe", r"QuietDesk2\QuietDesk.exe", r"QuietDesk\Other.exe"]
    {
        assert!(!is_installed_image(root, &root.join(path)));
    }
}

#[test]
fn unattended_registration_matches_only_the_exact_image() {
    let exe = Path::new(r"C:\Program Files\QuietDesk\QuietDesk.exe");
    for command in [
        r#""C:\Program Files\QuietDesk\QuietDesk.exe" --unattended-service"#,
        r"c:\program files\QUIETDESK\quietdesk.exe",
        r"C:\Program Files\QuietDesk\QuietDesk.exe --unattended-service",
    ] {
        assert_eq!(ownership(Some(command), exe), Ownership::Current);
    }
    for command in [
        r#""C:\Program Files\Other App\Other.exe" --unattended-service"#,
        r"C:\Program Files\QuietDesk\QuietDesk.exe.bak",
        r#""C:\Program Files\QuietDesk\QuietDesk.exe other.exe""#,
    ] {
        assert_eq!(ownership(Some(command), exe), Ownership::Other);
    }
    for command in [None, Some("")] {
        assert_eq!(ownership(command, exe), Ownership::Missing);
    }
}
