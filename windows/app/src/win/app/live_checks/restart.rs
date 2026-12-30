//! Destructive check. Only a new boot observed outside this process proves success.
use super::*;
use quietdesk_core::messages::{DesktopPowerOutcome, RemoteDesktopAction};
use std::io::{Write, stdout};
use std::time::{Instant, SystemTime, UNIX_EPOCH};
use windows::Win32::Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Shutdown::{ShutdownBlockReasonCreate, ShutdownBlockReasonDestroy};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::w;

struct Blocker(HWND);

unsafe extern "system" fn refuse_shutdown(window: HWND, message: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    match message {
        WM_QUERYENDSESSION | WM_CLOSE => LRESULT(0),
        _ => unsafe { DefWindowProcW(window, message, w, l) },
    }
}

impl Blocker {
    fn open() -> Self {
        unsafe {
            let instance = HINSTANCE(GetModuleHandleW(None).unwrap().0);
            let class = w!("QuietDesk.IsolatedRestartTest");
            let spec = WNDCLASSW { lpfnWndProc: Some(refuse_shutdown), hInstance: instance, lpszClassName: class, ..Default::default() };
            assert_ne!(RegisterClassW(&spec), 0);
            let window = Self(
                CreateWindowExW(
                    Default::default(),
                    class,
                    w!("QuietDesk isolated restart check"),
                    WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                    CW_USEDEFAULT,
                    CW_USEDEFAULT,
                    480,
                    240,
                    None,
                    None,
                    Some(instance),
                    None,
                )
                .unwrap(),
            );
            ShutdownBlockReasonCreate(window.0, w!("QuietDesk test document has unsaved changes")).unwrap();
            window
        }
    }

    fn poll(&self) {
        unsafe {
            let mut message = MSG::default();
            while PeekMessageW(&mut message, Some(self.0), 0, 0, PM_REMOVE).as_bool() {
                DispatchMessageW(&message);
            }
        }
    }
}

impl Drop for Blocker {
    fn drop(&mut self) {
        unsafe {
            let _ = ShutdownBlockReasonDestroy(self.0);
            let _ = DestroyWindow(self.0);
        }
    }
}

#[test]
#[ignore = "really restarts the isolated Windows VM and may discard unsaved work"]
fn remote_restart_overrides_a_window_that_refuses_to_close() {
    assert_eq!(std::env::var("QUIETDESK_ISOLATED_RESTART_CHECK").as_deref(), Ok("1"));
    isolated();
    let blocker = Blocker::open();
    let runtime = network_runtime();
    runtime.block_on(async {
        let key = PairingKey::generate().unwrap();
        let (send, signals) = mpsc::unbounded_channel();
        let mut monitor = Monitor { signals, current: None };
        let (_host, _listener) = listen_with_control(0, key.clone(), &send, true);
        let Signal::Listening(port) = monitor.wait("listener", |s| matches!(s, Signal::Listening(_))).await else { unreachable!() };
        let (commands, queue) = mpsc::unbounded_channel();
        let _viewer = runtime.spawn(run_viewer(
            (Ipv4Addr::LOCALHOST.to_string(), port),
            key,
            SETTINGS,
            false,
            queue,
            Arc::new(Mutex::new(Frame::default())),
            Arc::new(View(send)),
        ));
        monitor.wait("opening picture", |s| matches!(s, Signal::Frame(_))).await;
        blocker.poll();
        let unix_ms = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis();
        writeln!(stdout(), "QD_RESTART phase=requested unix_ms={unix_ms}").unwrap();
        stdout().flush().unwrap();
        let deadline = Instant::now() + Duration::from_secs(90);
        commands.send(ViewerCommand::DesktopAction(RemoteDesktopAction::RestartSystem).into()).unwrap();
        // Disconnect or an unconfirmed result can precede shutdown. Keep servicing
        // WM_QUERYENDSESSION so Windows sees an explicit veto rather than a hang.
        while Instant::now() < deadline {
            blocker.poll();
            while let Ok(signal) = monitor.signals.try_recv() {
                if let Signal::DesktopAction(result) = signal {
                    writeln!(stdout(), "QD_RESTART result={result:?}").unwrap();
                    stdout().flush().unwrap();
                    match result.power_outcome() {
                        Some(DesktopPowerOutcome::Denied | DesktopPowerOutcome::Failed) => panic!("restart rejected: {result:?}"),
                        None if result.error.is_some() => panic!("restart failed: {result:?}"),
                        _ => {}
                    }
                }
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        writeln!(stdout(), "QD_RESTART phase=not_restarted").unwrap();
        stdout().flush().unwrap();
        panic!("still running 90 seconds after remote restart");
    });
}
