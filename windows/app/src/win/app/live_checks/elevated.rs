//! Two independently launched processes on a disposable interactive desktop.
//! A loopback socket avoids sending window messages across integrity levels.
use super::*;
use quietdesk_core::input::{DoubleClick, ViewerInputTranslator};
use std::io::{Read, Write};
use std::net::{TcpListener as Listener, TcpStream};
use std::time::Instant;
use windows::Win32::Foundation::{HANDLE, HINSTANCE, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::{COLOR_WINDOW, GetSysColorBrush};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{PCWSTR, w};

const CLASS: PCWSTR = w!("QuietDesk.IsolatedElevationCheck");
const HIGH: PCWSTR = w!("QuietDesk lab elevated window");
const LOW: PCWSTR = w!("QuietDesk lab ordinary window");
const PORT: PCWSTR = w!("QuietDesk.IsolatedElevationPort");

fn foreground() -> String {
    unsafe {
        let current = GetForegroundWindow();
        let role = if Some(current) == FindWindowW(CLASS, HIGH).ok() {
            "elevated"
        } else if Some(current) == FindWindowW(CLASS, LOW).ok() {
            "ordinary"
        } else {
            "other"
        };
        format!("{role} {current:?}")
    }
}

fn check_environment(elevated: bool) {
    isolated();
    assert_eq!(std::env::var("QUIETDESK_ISOLATED_INPUT_CHECK").as_deref(), Ok("1"));
    assert_eq!(
        crate::win::inject::is_process_elevated(),
        elevated,
        "requires {} process; foreground={}",
        if elevated { "an elevated" } else { "a non-elevated" },
        foreground()
    );
    assert_eq!(crate::win::displays::outputs().unwrap().len(), 1, "requires one isolated display");
}

unsafe extern "system" fn procedure(hwnd: HWND, msg: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    unsafe { DefWindowProcW(hwnd, msg, w, l) }
}

struct Window {
    hwnd: HWND,
    buttons: u32,
    keys: u32,
}

impl Window {
    fn open(high: bool) -> Self {
        unsafe {
            let instance = HINSTANCE(GetModuleHandleW(None).unwrap().0);
            let class = WNDCLASSW {
                lpfnWndProc: Some(procedure),
                hInstance: instance,
                lpszClassName: CLASS,
                hbrBackground: GetSysColorBrush(COLOR_WINDOW),
                ..Default::default()
            };
            assert_ne!(RegisterClassW(&class), 0);
            let (w, h) = (GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN));
            let (x, y, width, height) = if high { (w / 4, h / 4, w / 2, h / 2) } else { (0, 0, w / 5, h / 5) };
            let hwnd = CreateWindowExW(
                WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
                CLASS,
                if high { HIGH } else { LOW },
                WS_POPUP | WS_VISIBLE,
                x,
                y,
                width,
                height,
                None,
                None,
                Some(instance),
                None,
            )
            .unwrap();
            Self { hwnd, buttons: 0, keys: 0 }
        }
    }

    fn pump(&mut self) {
        unsafe {
            let mut m = MSG::default();
            while PeekMessageW(&mut m, Some(self.hwnd), 0, 0, PM_REMOVE).as_bool() {
                match m.message {
                    WM_LBUTTONDOWN | WM_RBUTTONDOWN | WM_MBUTTONDOWN | WM_XBUTTONDOWN => self.buttons += 1,
                    WM_KEYDOWN | WM_SYSKEYDOWN => self.keys += 1,
                    _ => {}
                }
                DispatchMessageW(&m);
            }
        }
    }
}

impl Drop for Window {
    fn drop(&mut self) {
        unsafe {
            let _ = DestroyWindow(self.hwnd);
        }
    }
}

fn center(hwnd: HWND) -> (i32, i32) {
    let mut r = RECT::default();
    unsafe {
        GetWindowRect(hwnd, &mut r).unwrap();
    }
    ((r.left + r.right) / 2, (r.top + r.bottom) / 2)
}

fn click(x: i32, y: i32) {
    // Never accept an arbitrary elevated click outside the two fixture windows.
    unsafe {
        let target = WindowFromPoint(POINT { x, y });
        assert!(
            [LOW, HIGH].iter().any(|title| FindWindowW(CLASS, *title).ok() == Some(target)) && center(target) == (x, y),
            "unexpected click target at {x},{y}; foreground={}",
            foreground()
        );
        SetCursorPos(x, y).unwrap();
        let pair = [MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP]
            .map(|flags| INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: MOUSEINPUT { dwFlags: flags, ..Default::default() } } });
        assert_eq!(SendInput(&pair, size_of::<INPUT>() as i32), 2, "fixture click; foreground={}", foreground());
    }
}

#[test]
#[ignore = "elevated half of the isolated Windows input check"]
fn elevated_window_fixture() {
    check_environment(true);
    let server = Listener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    server.set_nonblocking(true).unwrap();
    let mut window = Window::open(true);
    let port = server.local_addr().unwrap().port();
    unsafe {
        SetPropW(window.hwnd, PORT, Some(HANDLE(port as usize as *mut _))).unwrap();
    }
    println!("QD_ELEVATED_FIXTURE ready");
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(300) {
        window.pump();
        match server.accept() {
            Ok((mut stream, _)) => {
                stream.set_nonblocking(false).unwrap();
                stream.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
                let mut request = [0; 9];
                if stream.read_exact(&mut request).is_err() {
                    continue;
                }
                if request[0] == 1 {
                    click(i32::from_le_bytes(request[1..5].try_into().unwrap()), i32::from_le_bytes(request[5..].try_into().unwrap()));
                }
                window.pump();
                let mut reply = [0; 9];
                reply[0] = u8::from(unsafe { GetForegroundWindow() } == window.hwnd);
                reply[1..5].copy_from_slice(&window.buttons.to_le_bytes());
                reply[5..].copy_from_slice(&window.keys.to_le_bytes());
                let _ = stream.write_all(&reply);
                if request[0] == 2 {
                    break;
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => std::thread::sleep(Duration::from_millis(5)),
            Err(e) => panic!("fixture accept: {e}; foreground={}", foreground()),
        }
    }
    println!("QD_ELEVATED_FIXTURE done");
}

struct Lab {
    window: Window,
    high: HWND,
    port: u16,
    phase: &'static str,
}

impl Lab {
    fn fail(&self, reason: impl std::fmt::Display) -> ! {
        panic!("{}: {reason}; foreground={}", self.phase, foreground())
    }

    fn request(&self, cmd: u8, (x, y): (i32, i32)) -> (bool, u32, u32) {
        let exchange = || -> std::io::Result<_> {
            let mut stream = TcpStream::connect_timeout(&SocketAddr::from((Ipv4Addr::LOCALHOST, self.port)), Duration::from_secs(2))?;
            stream.set_read_timeout(Some(Duration::from_secs(2)))?;
            let mut data = [0; 9];
            data[0] = cmd;
            data[1..5].copy_from_slice(&x.to_le_bytes());
            data[5..].copy_from_slice(&y.to_le_bytes());
            stream.write_all(&data)?;
            stream.read_exact(&mut data)?;
            Ok((data[0] != 0, u32::from_le_bytes(data[1..5].try_into().unwrap()), u32::from_le_bytes(data[5..].try_into().unwrap())))
        };
        exchange().unwrap_or_else(|e| self.fail(e))
    }

    async fn focus(&mut self, high: bool) {
        let target = if high { self.high } else { self.window.hwnd };
        let previous = self.window.buttons;
        let baseline = self.request(0, (0, 0)).1;
        self.request(1, center(target));
        let start = Instant::now();
        loop {
            self.window.pump();
            let (active, buttons, _) = self.request(0, (0, 0));
            if unsafe { GetForegroundWindow() } == target && active == high && (if high { buttons > baseline } else { self.window.buttons > previous }) {
                return;
            }
            if start.elapsed() > Duration::from_secs(4) {
                self.fail("fixture click did not activate target");
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
    }

    async fn observe(&mut self, monitor: &mut Monitor, until: Instant, expected: bool) {
        loop {
            self.window.pump();
            while let Ok(signal) = monitor.signals.try_recv() {
                match signal {
                    Signal::Blocked if expected => return,
                    Signal::Blocked | Signal::Failure(_) | Signal::Retry(_) | Signal::Released | Signal::PictureRetired => {
                        self.fail(format!("unexpected {signal:?}"))
                    }
                    _ => {}
                }
            }
            if monitor.signals.is_closed() {
                self.fail("session ended");
            }
            if Instant::now() >= until {
                if expected {
                    self.fail("missing input block notice");
                }
                return;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }
}

#[test]
#[ignore = "non-elevated half of the isolated Windows input check"]
fn blocked_input_on_an_elevated_window_reaches_the_viewer() {
    check_environment(false);
    let start = Instant::now();
    let (high, port) = loop {
        if let Ok(hwnd) = unsafe { FindWindowW(CLASS, HIGH) } {
            let port = unsafe { GetPropW(hwnd, PORT) }.0 as usize as u16;
            if port != 0 {
                break (hwnd, port);
            }
        }
        assert!(start.elapsed() < Duration::from_secs(60), "elevated fixture not ready in 60s; foreground={}", foreground());
        std::thread::sleep(Duration::from_millis(50));
    };
    let mut lab = Lab { window: Window::open(false), high, port, phase: "setup" };
    let key = PairingKey::generate().unwrap();
    let runtime = network_runtime();
    runtime.block_on(async {
        let (send, signals) = mpsc::unbounded_channel();
        let mut monitor = Monitor { signals, current: None };
        let (host, listener) = listen_with_control(0, key.clone(), &send, true);
        let Signal::Listening(port) = monitor.wait(&format!("listener foreground={}", foreground()), |s| matches!(s, Signal::Listening(_))).await else {
            unreachable!()
        };
        let (commands, queue) = mpsc::unbounded_channel();
        let session = runtime.spawn(run_viewer(
            (Ipv4Addr::LOCALHOST.to_string(), port),
            key,
            SETTINGS,
            false,
            queue,
            Arc::new(Mutex::new(Frame::default())),
            Arc::new(View(send)),
        ));
        monitor.wait(&format!("first frame foreground={}", foreground()), |s| matches!(s, Signal::Frame(_))).await;
        let mut input = ViewerInputTranslator::new(Default::default(), DoubleClick { interval: Duration::from_millis(300), distance: 2 });
        let mut remote = |lab: &Lab, target: HWND, press: bool| {
            let (px, py) = center(target);
            let x = f64::from(px) / f64::from(unsafe { GetSystemMetrics(SM_CXSCREEN) } - 1);
            let y = f64::from(py) / f64::from(unsafe { GetSystemMetrics(SM_CYSCREEN) } - 1);
            let submit = |event| commands.send(ViewerCommand::Input(event).into()).unwrap_or_else(|e| lab.fail(e));
            submit(input.pointer_move(x, y));
            if press {
                for down in [true, false] {
                    submit(input.button(0, down, x, y, start.elapsed(), (px, py)));
                }
            }
        };
        let low = lab.window.hwnd;
        let seconds = Duration::from_secs;
        lab.phase = "control";
        lab.focus(false).await;
        let before = lab.window.buttons;
        remote(&lab, low, true);
        lab.observe(&mut monitor, Instant::now() + seconds(3), false).await;
        if lab.window.buttons != before + 1 {
            lab.fail("ordinary click missing");
        }
        println!("QD_ELEVATED phase=control");
        lab.phase = "click_blocked";
        let before = lab.request(0, (0, 0));
        remote(&lab, high, true);
        lab.observe(&mut monitor, Instant::now() + seconds(5), true).await;
        let first = Instant::now();
        if lab.request(0, (0, 0)) != before {
            lab.fail("elevated window accepted click");
        }
        println!("QD_ELEVATED phase=click_blocked");
        lab.phase = "limited";
        remote(&lab, high, true);
        remote(&lab, high, true);
        lab.observe(&mut monitor, first + seconds(10), false).await;
        if lab.request(0, (0, 0)) != before {
            lab.fail("elevated window accepted repeated clicks");
        }
        println!("QD_ELEVATED phase=limited");
        lab.phase = "foreground_blocked";
        lab.focus(true).await;
        remote(&lab, low, false);
        lab.observe(&mut monitor, Instant::now() + seconds(5), true).await;
        let second = Instant::now();
        println!("QD_ELEVATED phase=foreground_blocked");
        lab.phase = "recovered";
        lab.focus(false).await;
        lab.observe(&mut monitor, second + seconds(10), false).await;
        let before = lab.window.buttons;
        remote(&lab, low, true);
        lab.observe(&mut monitor, Instant::now() + seconds(3), false).await;
        if lab.window.buttons != before + 1 {
            lab.fail("ordinary click did not recover");
        }
        println!("QD_ELEVATED phase=recovered");
        lab.request(2, (0, 0));
        commands.send(ViewerCommand::Disconnect.into()).unwrap();
        assert!(timeout(seconds(5), session).await.unwrap().unwrap().local_stop);
        drop(host);
        timeout(seconds(5), listener).await.unwrap().unwrap();
    });
}

/// Run separately with QUIETDESK_NOTICE_LANGUAGE=zh-CN and =en.
/// The application language is selected once per process.
#[test]
#[ignore = "requires an isolated, interactive Windows preview desktop"]
fn viewer_window_shows_the_input_block_notice() {
    isolated();
    let language = std::env::var("QUIETDESK_NOTICE_LANGUAGE").unwrap_or_else(|_| "zh-CN".into());
    assert!(matches!(language.as_str(), "zh-CN" | "en"));
    crate::win::localization::initialize(&language);
    assert_eq!(crate::win::localization::english(), language == "en");
    crate::win::canvas::show_input_notice_preview();
}
