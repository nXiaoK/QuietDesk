//! Loopback only. Route clicks, drags, wheel events and arrow keys to a
//! disposable foreground window. Check video between live quality changes.
use super::*;
use quietdesk_core::input::{DoubleClick, PcKeyEvent, ViewerInputTranslator};
use windows::Win32::Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Input::KeyboardAndMouse::VK_LEFT;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::w;

struct Preview(HWND);

#[derive(Debug, Default)]
struct Received {
    // Left down/up, wheel, left arrow down/up. Pointer moves may coalesce.
    reliable: [usize; 5],
    drags: usize,
}

unsafe extern "system" fn test_window(window: HWND, message: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    unsafe { DefWindowProcW(window, message, w, l) }
}

impl Preview {
    fn open() -> Self {
        let displays = crate::win::displays::outputs().unwrap();
        assert_eq!(displays.len(), 1, "requires a single virtual display");
        let r = displays[0].bounds;
        unsafe {
            let instance = HINSTANCE(GetModuleHandleW(None).unwrap().0);
            let class = w!("QuietDesk.IsolatedInputTest");
            let spec = WNDCLASSW { lpfnWndProc: Some(test_window), hInstance: instance, lpszClassName: class, ..Default::default() };
            assert_ne!(RegisterClassW(&spec), 0);
            let window = CreateWindowExW(
                WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
                class,
                w!("QuietDesk preview"),
                WS_POPUP | WS_VISIBLE,
                r.left,
                r.top,
                r.right - r.left,
                r.bottom - r.top,
                None,
                None,
                Some(instance),
                None,
            )
            .unwrap();
            let _ = SetForegroundWindow(window);
            Self(window)
        }
    }

    fn poll(&self, counts: &mut Received) {
        unsafe {
            let mut message = MSG::default();
            while PeekMessageW(&mut message, Some(self.0), 0, 0, PM_REMOVE).as_bool() {
                match message.message {
                    WM_LBUTTONDOWN => counts.reliable[0] += 1,
                    WM_LBUTTONUP => counts.reliable[1] += 1,
                    WM_MOUSEWHEEL => counts.reliable[2] += 1,
                    WM_KEYDOWN if message.wParam.0 == usize::from(VK_LEFT.0) => counts.reliable[3] += 1,
                    WM_KEYUP if message.wParam.0 == usize::from(VK_LEFT.0) => counts.reliable[4] += 1,
                    WM_MOUSEMOVE if message.wParam.0 & 1 != 0 => counts.drags += 1,
                    _ => {}
                }
                DispatchMessageW(&message);
            }
            assert_eq!(GetForegroundWindow(), self.0, "lost the test window");
        }
    }

    fn repaint(&self, dark: bool) {
        unsafe {
            let mut rect = RECT::default();
            GetClientRect(self.0, &mut rect).unwrap();
            let dc = GetDC(Some(self.0));
            let brush = GetSysColorBrush(if dark { COLOR_WINDOWTEXT } else { COLOR_WINDOW });
            let painted = FillRect(dc, &rect, brush);
            ReleaseDC(Some(self.0), dc);
            assert_ne!(painted, 0);
        }
    }
}

impl Drop for Preview {
    fn drop(&mut self) {
        unsafe {
            let _ = DestroyWindow(self.0);
            if let Ok(module) = GetModuleHandleW(None) {
                let _ = UnregisterClassW(w!("QuietDesk.IsolatedInputTest"), Some(HINSTANCE(module.0)));
            }
        }
    }
}

pub(in crate::win::app) fn exercise(separate_host: bool) {
    isolated();
    assert_eq!(std::env::var("QUIETDESK_ISOLATED_INPUT_CHECK").as_deref(), Ok("1"));
    let key = PairingKey::generate().unwrap();
    let mut window = separate_host.then(|| super::window::WindowHost::launch(&key));
    let preview = Preview::open();
    let mut counts = Received::default();
    preview.poll(&mut counts);
    let runtime = network_runtime();
    runtime.block_on(async {
        let (send, signals) = mpsc::unbounded_channel();
        let mut monitor = Monitor { signals, current: None };
        let mut local = None;
        let port = if let Some(gui) = window.as_ref() {
            gui.port
        } else {
            local = Some(listen_with_control(0, key.clone(), &send, true));
            let Signal::Listening(port) = monitor.wait("listener", |s| matches!(s, Signal::Listening(_))).await else { unreachable!() };
            port
        };
        let frame = Arc::new(Mutex::new(Frame::default()));
        for _ in 0..2 {
            monitor.current = None;
            let (commands, queue) = mpsc::unbounded_channel();
            let session = runtime.spawn(run_viewer(
                (Ipv4Addr::LOCALHOST.to_string(), port),
                key.clone(),
                SETTINGS,
                false,
                queue,
                frame.clone(),
                Arc::new(View(send.clone())),
            ));
            monitor.wait("opening picture", |s| matches!(s, Signal::Frame(_))).await;
            let mut input = ViewerInputTranslator::new(Default::default(), DoubleClick { interval: Duration::from_millis(300), distance: 2 });
            for round in 0..6 {
                let target = counts.reliable.map(|n| n + 10);
                let drags = counts.drags;
                for step in 0..10 {
                    preview.poll(&mut counts);
                    let x = 0.4 + f64::from(step) * 0.02;
                    let event_time = Duration::from_millis((round * 10 + step as u64) * 25);
                    let arrow = |down| PcKeyEvent { scan_code: 0x4b, extended: true, virtual_key: VK_LEFT.0, down, repeat: false };
                    commands.send(ViewerCommand::Input(input.pointer_move(x, 0.5)).into()).unwrap();
                    commands.send(ViewerCommand::Input(input.button(0, true, x, 0.5, event_time, (step * 10, 0))).into()).unwrap();
                    commands.send(ViewerCommand::Input(input.pointer_move(x, 0.53)).into()).unwrap();
                    if step == 0 {
                        // Wait to observe a real drag before releasing, even on a slow VM.
                        timeout(Duration::from_secs(4), async {
                            while counts.drags == drags {
                                preview.poll(&mut counts);
                                tokio::time::sleep(Duration::from_millis(10)).await;
                            }
                        })
                        .await
                        .expect("no drag delivered");
                    }
                    preview.poll(&mut counts);
                    for event in [
                        input.button(0, false, x, 0.53, event_time, (step * 10, 0)),
                        input.wheel(if step % 2 == 0 { 1.0 } else { -1.0 }, 0., x, 0.53),
                        input.key(arrow(true), false).unwrap(),
                        input.key(arrow(false), false).unwrap(),
                    ] {
                        commands.send(ViewerCommand::Input(event).into()).unwrap();
                    }
                    tokio::time::sleep(Duration::from_millis(25)).await;
                }
                timeout(Duration::from_secs(4), async {
                    loop {
                        preview.poll(&mut counts);
                        if counts.reliable == target {
                            break;
                        }
                        tokio::time::sleep(Duration::from_millis(10)).await;
                    }
                })
                .await
                .unwrap_or_else(|_| panic!("expected {target:?}, received {counts:?}"));
                let quality = if round % 2 == 0 { StreamSettings::new(1280, 15, 2) } else { SETTINGS };
                commands.send(ViewerCommand::Quality(quality).into()).unwrap();
                monitor.wait("quality acknowledged", |s| matches!(s, Signal::Settings(value) if *value == quality)).await;
                let serial = frame.lock().unwrap().serial;
                preview.repaint(round % 2 == 0);
                monitor.wait("picture after input", |s| matches!(s, Signal::Frame(_)) && frame.lock().unwrap().serial > serial).await;
                if let Some(gui) = window.as_mut() {
                    gui.ping();
                }
            }
            commands.send(ViewerCommand::Disconnect.into()).unwrap();
            assert!(timeout(Duration::from_secs(5), session).await.unwrap().unwrap().local_stop);
            if let Some(gui) = window.as_mut() {
                tokio::time::sleep(Duration::from_millis(500)).await;
                gui.ping();
            } else {
                monitor.wait("release", |s| matches!(s, Signal::Released)).await;
            }
        }
        assert_eq!(counts.reliable, [120; 5]);
        assert!(counts.drags >= 12);
        if let Some((host, listener)) = local {
            drop(host);
            timeout(Duration::from_secs(5), listener).await.unwrap().unwrap();
        }
    });
    if let Some(gui) = window {
        gui.finish();
    }
}
