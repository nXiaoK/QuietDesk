//! Run the window, tray, event dispatch and host in a temporary profile in a
//! child test process. The viewer must keep the preview host responsive.
use super::{Duration, Ipv4Addr, PairingKey, input, isolated};
use crate::win::{settings, tray, ui};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::thread::sleep;
use std::time::Instant;
use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::PCWSTR;

const CHILD: &str = "QUIETDESK_WINDOW_HOST_FIXTURE";

pub(in crate::win::app) fn exercise() {
    isolated();
    assert_eq!(std::env::var("QUIETDESK_ISOLATED_INPUT_CHECK").as_deref(), Ok("1"));
    assert_eq!(std::env::var("QUIETDESK_ISOLATED_WINDOW_CHECK").as_deref(), Ok("1"));
    if !run_ui_child(None) {
        input::exercise(true);
    }
}

pub(super) fn run_ui_child(locale: Option<&str>) -> bool {
    if let Some(root) = std::env::var_os(CHILD) {
        let root = PathBuf::from(root);
        assert_eq!(root.parent(), Some(std::env::temp_dir().as_path()));
        assert!(root.file_name().unwrap().to_string_lossy().starts_with("qd-preview-host-"));
        for folder in ["APPDATA", "LOCALAPPDATA"] {
            assert_eq!(std::env::var_os(folder).unwrap(), root.join(folder));
        }
        if let Some(locale) = locale {
            crate::win::localization::initialize(locale);
        }
        ui::run();
        assert!(crate::win::crash_report::clean_test_exit(), "expected a clean exit marker and no background panic");
        return true;
    }
    false
}

pub(super) struct WindowHost {
    child: Child,
    root: PathBuf,
    pub(super) port: u16,
}

impl WindowHost {
    pub(super) fn launch(key: &PairingKey) -> Self {
        Self::launch_profile(key, false)
    }

    pub(super) fn launch_profile(key: &PairingKey, cadence: bool) -> Self {
        let mut host = Self::launch_ui(key, cadence, "win::app::isolated_remote_window_host");
        let port = host.port;
        let deadline = Instant::now() + Duration::from_secs(30);
        host.assert_background();
        host.send(ui::TEST_TOGGLE_SHARE, 0);
        while TcpStream::connect_timeout(&(Ipv4Addr::LOCALHOST, port).into(), Duration::from_millis(150)).is_err() {
            host.running();
            assert!(Instant::now() < deadline, "preview host did not open the listener");
            sleep(Duration::from_millis(100));
        }
        host
    }

    pub(super) fn launch_ui(key: &PairingKey, cadence: bool, child_test: &str) -> Self {
        let port = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap().local_addr().unwrap().port();
        let root = std::env::temp_dir().join(format!("qd-preview-host-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        let profile = root.join("APPDATA").join("QuietDesk");
        std::fs::create_dir_all(&profile).unwrap();
        std::fs::create_dir(root.join("LOCALAPPDATA")).unwrap();
        let data = serde_json::json!({"port":port,"hostCode":settings::protect(&key.code()).unwrap(),
            "allowControl":!cadence,"clipboard":false,"autoCheckUpdates":false,"autoInstallUpdates":false});
        std::fs::write(profile.join("settings.json"), serde_json::to_vec(&data).unwrap()).unwrap();
        let child = Command::new(std::env::current_exe().unwrap())
            .args(["--ignored", "--exact", child_test, "--test-threads=1"])
            .env(CHILD, &root)
            .env("QUIETDESK_CADENCE_HOST", if cadence { "1" } else { "0" })
            .env("APPDATA", root.join("APPDATA"))
            .env("LOCALAPPDATA", root.join("LOCALAPPDATA"))
            .stdout(Stdio::null())
            .spawn()
            .unwrap();
        let mut host = Self { child, root, port };
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            host.running();
            if host.window().is_some() {
                break;
            }
            assert!(Instant::now() < deadline, "preview host did not display its window");
            sleep(Duration::from_millis(50));
        }
        host
    }

    pub(super) fn stats(&self) -> Vec<String> {
        self.log_lines("host video stats ")
    }

    pub(super) fn log_lines(&self, marker: &str) -> Vec<String> {
        let mut lines = Vec::new();
        for file in std::fs::read_dir(self.root.join("LOCALAPPDATA/QuietDesk/logs")).unwrap() {
            let path = file.unwrap().path();
            if path.extension().is_some_and(|ext| ext == "log") {
                let bytes = std::fs::read(path).unwrap();
                let text = String::from_utf8_lossy(&bytes);
                // Ignore a partial line while the child is still writing.
                let text = text.rsplit_once('\n').map_or("", |(complete, _)| complete);
                lines.extend(text.lines().filter(|line| line.contains(marker)).map(str::to_owned));
            }
        }
        lines
    }

    pub(super) fn minimize(&mut self) {
        self.ping();
        self.assert_background();
    }

    pub(super) fn assert_background(&self) {
        unsafe extern "system" fn visit(hwnd: HWND, param: LPARAM) -> windows::core::BOOL {
            let mut pid = 0;
            unsafe {
                GetWindowThreadProcessId(hwnd, Some(&mut pid));
                (pid != param.0 as u32 || !IsWindowVisible(hwnd).as_bool() || IsIconic(hwnd).as_bool()).into()
            }
        }
        unsafe { EnumWindows(Some(visit), LPARAM(self.child.id() as isize)) }.expect("host still has a visible window");
    }

    fn running(&mut self) {
        if let Some(status) = self.child.try_wait().unwrap() {
            panic!("window host exited before Quit ({status})");
        }
    }

    pub(super) fn window(&self) -> Option<HWND> {
        let class = crate::win::util::wide(concat!(env!("QUIETDESK_WINDOWS_APP_ID"), ".Main"));
        unsafe {
            let window = FindWindowW(PCWSTR(class.as_ptr()), None).ok()?;
            let mut pid = 0;
            GetWindowThreadProcessId(window, Some(&mut pid));
            (pid == self.child.id() && !IsWindowVisible(window).as_bool()).then_some(window)
        }
    }

    pub(super) fn send(&mut self, message: u32, value: usize) {
        self.running();
        let window = self.window().expect("lost the preview host window");
        let ok = unsafe { SendMessageTimeoutW(window, message, WPARAM(value), LPARAM(0), SMTO_ABORTIFHUNG | SMTO_ERRORONEXIT, 5000, None) };
        assert_ne!(ok.0, 0, "preview host did not respond to a window message");
    }

    pub(super) fn ping(&mut self) {
        self.send(WM_NULL, 0);
    }

    pub(super) fn finish(mut self) {
        self.send(ui::TEST_TOGGLE_SHARE, 0);
        self.quit();
    }

    pub(super) fn quit(&mut self) {
        self.send(WM_SYSCOMMAND, tray::EXIT);
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            if let Some(status) = self.child.try_wait().unwrap() {
                assert!(status.success(), "preview host failed on Quit ({status})");
                break;
            }
            assert!(Instant::now() < deadline, "preview host did not quit");
            sleep(Duration::from_millis(50));
        }
    }
}

impl Drop for WindowHost {
    fn drop(&mut self) {
        if self.child.try_wait().ok().flatten().is_none() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
        let _ = std::fs::remove_dir_all(&self.root);
    }
}
