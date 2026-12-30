//! Opt-in Windows acceptance tool for a separately provisioned IddCx package.

fn with_device<D>(
    create: impl FnOnce() -> Result<D, String>,
    wait_until_started: impl FnOnce(&D) -> Result<(), String>,
    hold_until_released: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    let device = create()?;
    wait_until_started(&device)?;
    hold_until_released()
}

#[cfg(windows)]
pub(super) use native::run;

#[cfg(windows)]
mod native {
    use super::with_device;
    use std::ffi::c_void;
    use std::io::IsTerminal;
    use std::sync::mpsc::{self, Receiver, Sender};
    use std::time::{Duration, Instant};
    use windows::Win32::Devices::DeviceAndDriverInstallation::{
        CM_Get_DevNode_Status, CM_LOCATE_DEVNODE_NORMAL, CM_Locate_DevNodeW, CR_SUCCESS, DN_DRIVER_LOADED, DN_STARTED,
    };
    use windows::Win32::Devices::Enumeration::Pnp::{
        HSWDEVICE, SW_DEVICE_CREATE_INFO, SWDeviceCapabilitiesDriverRequired, SWDeviceCapabilitiesRemovable, SWDeviceLifetimeHandle, SwDeviceClose,
        SwDeviceCreate, SwDeviceGetLifetime,
    };
    use windows::Win32::System::RemoteDesktop::{ProcessIdToSessionId, WTSGetActiveConsoleSessionId};
    use windows::Win32::UI::Shell::IsUserAnAdmin;
    use windows::core::{HRESULT, PCWSTR, w};

    const START_LIMIT: Duration = Duration::from_secs(15);
    const LEASE_LIMIT: Duration = Duration::from_secs(30 * 60);
    type Creation = Result<Vec<u16>, String>;

    pub(crate) fn run() -> Result<(), String> {
        let mut session = 0;
        unsafe { ProcessIdToSessionId(std::process::id(), &mut session) }.map_err(|error| error.to_string())?;
        if session == 0 || session != unsafe { WTSGetActiveConsoleSessionId() } || !unsafe { IsUserAnAdmin() }.as_bool() || !std::io::stdin().is_terminal() {
            return Err("Run this acceptance command in an elevated terminal on the local interactive desktop.".into());
        }
        with_device(Device::create, Device::wait_until_started, || {
            println!("Windows started the software device. Check Windows Display Settings and quietdesk-wincheck displays for actual outputs.");
            println!("Press Enter to release the device. This lease expires in 30 minutes.");
            let (released, release) = mpsc::channel();
            std::thread::Builder::new()
                .spawn(move || {
                    let result = std::io::stdin().read_line(&mut String::new()).map_err(|error| error.to_string());
                    let _ = released.send(result);
                })
                .map_err(|error| error.to_string())?;
            let deadline = Instant::now() + LEASE_LIMIT;
            while Instant::now() < deadline && session == unsafe { WTSGetActiveConsoleSessionId() } {
                match release.recv_timeout(Duration::from_secs(1)) {
                    Ok(result) => return result.map(|_| ()),
                    Err(mpsc::RecvTimeoutError::Disconnected) => return Err("The console reader stopped.".into()),
                    Err(mpsc::RecvTimeoutError::Timeout) => {}
                }
            }
            Ok(())
        })?;
        println!("Requested removal of the temporary device.");
        Ok(())
    }

    struct Device {
        handle: HSWDEVICE,
        _callback_context: Box<Sender<Creation>>,
        created: Receiver<Creation>,
    }

    impl Device {
        fn create() -> Result<Self, String> {
            let (sender, created) = mpsc::channel();
            let callback_context = Box::new(sender);
            let info = SW_DEVICE_CREATE_INFO {
                cbSize: std::mem::size_of::<SW_DEVICE_CREATE_INFO>() as u32,
                pszInstanceId: w!("TemporaryDisplay"),
                pszzHardwareIds: w!("QuietDesk\\TemporaryDisplay\0"),
                CapabilityFlags: (SWDeviceCapabilitiesDriverRequired.0 | SWDeviceCapabilitiesRemovable.0) as u32,
                pszDeviceDescription: w!("QuietDesk Temporary Display"),
                ..Default::default()
            };
            let handle = unsafe {
                SwDeviceCreate(w!("QuietDesk"), w!("HTREE\\ROOT\\0"), &info, None, Some(device_created), Some(std::ptr::from_ref(&*callback_context).cast()))
            }
            .map_err(|error| format!("Cannot acquire the temporary device. Check for another owning console: {error}"))?;
            Ok(Self { handle, _callback_context: callback_context, created })
        }

        fn wait_until_started(&self) -> Result<(), String> {
            let deadline = Instant::now() + START_LIMIT;
            let instance = self.created.recv_timeout(START_LIMIT).map_err(|error| format!("PnP enumeration: {error}"))??;
            if unsafe { SwDeviceGetLifetime(self.handle) }.map_err(|error| error.to_string())? != SWDeviceLifetimeHandle {
                return Err("The existing PnP instance has a persistent lifetime. Inspect it locally before retrying.".into());
            }
            while Instant::now() < deadline {
                let mut node = 0;
                if unsafe { CM_Locate_DevNodeW(&mut node, PCWSTR(instance.as_ptr()), CM_LOCATE_DEVNODE_NORMAL) } == CR_SUCCESS {
                    let mut status = Default::default();
                    let mut problem = Default::default();
                    if unsafe { CM_Get_DevNode_Status(&mut status, &mut problem, node, 0) } == CR_SUCCESS && status.contains(DN_DRIVER_LOADED | DN_STARTED) {
                        return Ok(());
                    }
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            Err("The matching driver did not start. Check the signed package and Device Manager.".into())
        }
    }

    impl Drop for Device {
        fn drop(&mut self) {
            unsafe { SwDeviceClose(self.handle) };
        }
    }

    unsafe extern "system" fn device_created(_: HSWDEVICE, result: HRESULT, context: *const c_void, instance: PCWSTR) {
        // SwDeviceClose synchronizes with this callback before Device frees the sender.
        let sender = unsafe { &*context.cast::<Sender<Creation>>() };
        let creation = result.ok().map_err(|error| error.to_string()).and_then(|()| {
            if instance.is_null() {
                return Err("PnP did not return a device instance ID.".into());
            }
            let mut id = unsafe { instance.as_wide() }.to_vec();
            id.push(0);
            Ok(id)
        });
        let _ = sender.send(creation);
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::fs::File;
    use std::path::{Path, PathBuf};
    use std::process::{Command, Stdio};
    use std::sync::{Mutex, mpsc};
    use std::time::Duration;

    // A child can inherit another test’s open file until exec closes it.
    static PROCESS_BOUNDARY: Mutex<()> = Mutex::new(());

    // Each file lock stands in for a process-owned device.
    struct Fixture(PathBuf);

    impl Fixture {
        fn new(name: &str) -> Self {
            let path = std::env::temp_dir().join(format!("quietdesk-rwp43-{}-{name}", std::process::id()));
            File::create_new(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }

    fn create(path: &Path) -> Result<File, String> {
        let file = File::options().read(true).write(true).open(path).map_err(|error| error.to_string())?;
        file.try_lock().map_err(|error| error.to_string())?;
        Ok(file)
    }

    #[test]
    fn competing_console_cannot_acquire_and_release_allows_retry() {
        let _process_boundary = PROCESS_BOUNDARY.lock().unwrap();
        let fixture = Fixture::new("competing");
        let owner_path = fixture.0.clone();
        let (ready, started) = mpsc::channel();
        let (revoke, released) = mpsc::channel();
        let owner = std::thread::spawn(move || {
            with_device(
                || create(&owner_path),
                |_| Ok(()),
                || {
                    ready.send(()).unwrap();
                    released.recv_timeout(Duration::from_secs(5)).unwrap();
                    Ok(())
                },
            )
        });
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(with_device(|| create(&fixture.0), |_| panic!("second device started"), || unreachable!()).is_err());
        revoke.send(()).unwrap();
        owner.join().unwrap().unwrap();
        with_device(|| create(&fixture.0), |_| Ok(()), || Ok(())).unwrap();
    }

    #[test]
    fn failed_driver_start_closes_device_before_retry() {
        let _process_boundary = PROCESS_BOUNDARY.lock().unwrap();
        let fixture = Fixture::new("startup");
        let result = with_device(|| create(&fixture.0), |_| Err("missing backend".into()), || panic!("reported a missing driver as started"));
        assert_eq!(result.unwrap_err(), "missing backend");
        with_device(|| create(&fixture.0), |_| Ok(()), || Ok(())).unwrap();
    }

    #[test]
    fn synthetic_process_exit_releases_exclusive_device() {
        let _process_boundary = PROCESS_BOUNDARY.lock().unwrap();
        use std::io::{BufRead, BufReader};
        let fixture = Fixture::new("exit");
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", concat!(module_path!(), "::synthetic_device_child").split_once("::").unwrap().1, "--include-ignored", "--nocapture"])
            .env("QUIETDESK_RWP43_SYNTHETIC_DEVICE", &fixture.0)
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let (ready, started) = mpsc::channel();
        let stdout = child.stdout.take().unwrap();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if line == "SYNTHETIC_DEVICE_STARTED" {
                    let _ = ready.send(());
                    break;
                }
            }
        });
        let observed = started.recv_timeout(Duration::from_secs(5));
        let concurrent = create(&fixture.0);
        child.kill().unwrap();
        child.wait().unwrap();
        observed.unwrap();
        assert!(concurrent.is_err());
        with_device(|| create(&fixture.0), |_| Ok(()), || Ok(())).unwrap();
    }

    #[test]
    #[ignore = "child process of synthetic_process_exit_releases_exclusive_device"]
    fn synthetic_device_child() {
        let path = PathBuf::from(std::env::var_os("QUIETDESK_RWP43_SYNTHETIC_DEVICE").unwrap());
        with_device(
            || create(&path),
            |_| Ok(()),
            || {
                println!("SYNTHETIC_DEVICE_STARTED");
                std::thread::park_timeout(Duration::from_secs(10));
                Ok(())
            },
        )
        .unwrap();
    }
}
