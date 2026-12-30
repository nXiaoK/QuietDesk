//! Run one scenario per test process on an isolated Windows desktop.
use super::*;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::Instant;
use window::WindowHost;
use windows::Win32::Foundation::{COLORREF, RECT};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::w;

const QUALITY: StreamSettings = StreamSettings::new(1280, 60, 8);
pub(super) static INDEPENDENT: AtomicBool = AtomicBool::new(false);

#[derive(Clone, Copy, PartialEq)]
enum Scenario {
    Active,
    Minimized,
    Static,
    FirstChange,
    LowerRate,
    Pointer,
}

impl Scenario {
    fn animated(self) -> bool {
        matches!(self, Self::Active | Self::Minimized | Self::LowerRate)
    }

    fn quality(self) -> StreamSettings {
        if self == Self::LowerRate { StreamSettings::new(1280, 30, 8) } else { QUALITY }
    }

    fn name(self) -> &'static str {
        match self {
            Self::Active => "in_process",
            Self::Minimized => "minimized_window_host",
            Self::Static => "static_desktop",
            Self::FirstChange => "first_change_after_idle",
            Self::LowerRate => "lower_target_rate",
            Self::Pointer => "pointer_motion",
        }
    }
}

static LOG: StatsLog = StatsLog(Mutex::new(Vec::new()));

struct StatsLog(Mutex<Vec<String>>);

impl log::Log for StatsLog {
    fn enabled(&self, metadata: &log::Metadata) -> bool {
        metadata.level() == log::Level::Info
    }

    fn log(&self, record: &log::Record) {
        if self.enabled(record.metadata()) {
            let line = record.args().to_string();
            if line.starts_with("host video stats ") {
                self.0.lock().unwrap().push(line);
            }
        }
    }

    fn flush(&self) {}
}

fn stats(host: Option<&WindowHost>) -> Vec<String> {
    host.map_or_else(|| LOG.0.lock().unwrap().clone(), WindowHost::stats)
}

fn paint(animated: bool, redraw: std::sync::mpsc::Receiver<()>, painted: std::sync::mpsc::Sender<Instant>) {
    unsafe {
        let width = GetSystemMetrics(SM_CXVIRTUALSCREEN);
        let height = GetSystemMetrics(SM_CYVIRTUALSCREEN);
        let hwnd = CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW,
            w!("STATIC"),
            w!(""),
            WS_POPUP | WS_VISIBLE,
            GetSystemMetrics(SM_XVIRTUALSCREEN),
            GetSystemMetrics(SM_YVIRTUALSCREEN),
            width,
            height,
            None,
            None,
            None,
            None,
        )
        .unwrap();
        let rect = RECT { left: 0, top: 0, right: width, bottom: height };
        let brush = HBRUSH(GetStockObject(DC_BRUSH).0);
        let mut msg = MSG::default();
        let mut first = true;
        let mut shade = 0;
        loop {
            while PeekMessageW(&mut msg, None, 0, 0, PM_REMOVE).as_bool() {
                DispatchMessageW(&msg);
            }
            if !first {
                match redraw.recv_timeout(Duration::from_millis(4)) {
                    Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
                    Err(_) if !animated => continue,
                    _ => {}
                }
            }
            let dc = GetDC(Some(hwnd));
            SetDCBrushColor(dc, COLORREF(0x604020 + shade * 0x010101));
            let start = Instant::now();
            assert_ne!(FillRect(dc, &rect, brush), 0);
            ReleaseDC(Some(hwnd), dc);
            if first || !animated {
                let _ = painted.send(start);
            }
            first = false;
            shade = (shade + if animated { 1 } else { 64 }) % 128;
        }
        DestroyWindow(hwnd).unwrap();
    }
}

fn wait_median() -> f64 {
    let (_sender, receiver) = std::sync::mpsc::channel::<()>();
    let mut samples = [Duration::ZERO; 60];
    for sample in &mut samples {
        let start = Instant::now();
        let result = receiver.recv_timeout(Duration::from_millis(2));
        *sample = start.elapsed();
        assert_eq!(result, Err(std::sync::mpsc::RecvTimeoutError::Timeout));
    }
    samples.sort_unstable();
    (samples[29] + samples[30]).as_secs_f64() * 500.0
}

fn report(scenario: Scenario, extra: &str, lines: &[String], seconds: f64, frames: u64, active: f64, released: f64) {
    println!();
    for line in lines {
        println!("QD_CADENCE_RAW {line}");
    }
    assert!(lines.len() >= 2);
    let rows: Vec<_> =
        lines.iter().map(|line| line.split_whitespace().filter_map(|pair| pair.split_once('=')).collect::<std::collections::HashMap<_, _>>()).collect();
    let sum = |key: &str| rows.iter().map(|row| row[key].parse::<u64>().unwrap()).sum::<u64>();
    let elapsed = sum("window_ms") as f64 / 1000.0;
    let rate = |key: &str| sum(key) as f64 / elapsed;
    let mean = |value: &str, calls: &str| {
        let count = sum(calls);
        if count == 0 {
            return "na".to_owned();
        }
        let total: f64 = rows.iter().filter(|row| row[calls] != "0").map(|row| row[value].parse::<f64>().unwrap() * row[calls].parse::<f64>().unwrap()).sum();
        format!("{:.3}", total / count as f64)
    };
    let target = scenario.quality().frames_per_second;
    let cpu: Vec<_> = rows.iter().filter_map(|row| row["process_cpu_ms_per_s"].parse::<f64>().ok()).collect();
    let cpu = if cpu.is_empty() { "na".to_owned() } else { format!("{:.3}", cpu.iter().sum::<f64>() / cpu.len() as f64) };
    for row in &rows {
        assert_eq!(row["target_fps"].parse::<i64>().unwrap(), target);
    }
    if scenario.animated() || scenario == Scenario::Static {
        assert!(sum("wake_calls") > 0);
    }
    let late = mean("wake_late_avg_ms", "wake_calls");
    let max = rows.iter().filter(|row| row["wake_calls"] != "0").map(|row| row["wake_late_max_ms"].parse::<f64>().unwrap()).fold(0.0, f64::max);
    let source = if rows.iter().all(|row| row["source"] == rows[0]["source"]) { rows[0]["source"] } else { "mixed" };
    println!(
        concat!(
            "QD_CADENCE scenario={} target_fps={} seconds={:.3} viewer_fps={:.3} host_windows={} source={} ",
            "capture_fps={:.3} changed_fps={:.3} queued_fps={:.3} wake_calls_per_s={:.3} wake_late_avg_ms={} wake_late_max_ms={:.3} ",
            "capture_avg_ms={} convert_avg_ms={} encode_avg_ms={} process_wait_2ms_p50_ms={:.3} released_wait_2ms_p50_ms={:.3} coalesced_per_s={:.3} cpu_ms_per_s={}{}"
        ),
        scenario.name(),
        target,
        seconds,
        frames as f64 / seconds,
        lines.len(),
        source,
        rate("capture_calls"),
        rate("changed"),
        rate("queued"),
        rate("wake_calls"),
        late,
        max,
        mean("capture_avg_ms", "capture_calls"),
        mean("convert_avg_ms", "convert_calls"),
        mean("encode_avg_ms", "encode_calls"),
        active,
        released,
        rate("dxgi_coalesced"),
        cpu,
        extra
    );
    assert!(rate("queued") <= target as f64 + 2.0);
    match scenario {
        Scenario::Static => {
            assert!(rate("changed") <= 3.0);
            assert!(rate("capture_calls") <= 120.0);
        }
        Scenario::Pointer => assert!(rate("capture_calls") <= 600.0),
        _ => {}
    }
    if scenario.animated() {
        assert!(frames > 0);
        assert!(late.parse::<f64>().unwrap() <= 3.0, "average wake lateness: {late} ms");
        assert!(active <= 6.0, "2 ms wait median: {active} ms");
        if cfg!(not(debug_assertions)) {
            if scenario == Scenario::LowerRate {
                assert!(rate("changed") >= 27.0);
            } else {
                assert!(rate("changed") >= 55.0);
                assert!(rate("dxgi_coalesced") <= 5.0);
            }
        }
    }
}

fn move_pointer(start: Instant, duration: Duration) {
    unsafe {
        let mut original = windows::Win32::Foundation::POINT::default();
        GetCursorPos(&mut original).unwrap();
        let mut x = 100;
        while start.elapsed() < duration {
            SetCursorPos(x, 100).unwrap();
            x = 300 - x;
            thread::sleep(Duration::from_millis(2));
        }
        SetCursorPos(original.x, original.y).unwrap();
    }
}

fn exercise(scenario: Scenario) {
    isolated();
    if scenario == Scenario::Pointer {
        assert_eq!(std::env::var("QUIETDESK_ISOLATED_INPUT_CHECK").as_deref(), Ok("1"));
    }
    let quality = scenario.quality();
    let runtime = network_runtime();
    runtime.block_on(async {
        let key = PairingKey::generate().unwrap();
        let (send, signals) = mpsc::unbounded_channel();
        let mut monitor = Monitor { signals, current: None };
        let mut child = None;
        let mut local = None;
        let port = if scenario == Scenario::Minimized {
            assert_eq!(std::env::var("QUIETDESK_ISOLATED_INPUT_CHECK").as_deref(), Ok("1"));
            assert_eq!(std::env::var("QUIETDESK_ISOLATED_WINDOW_CHECK").as_deref(), Ok("1"));
            let host = WindowHost::launch_profile(&key, true);
            let port = host.port;
            child = Some(host);
            port
        } else {
            log::set_logger(&LOG).unwrap();
            log::set_max_level(log::LevelFilter::Info);
            local = Some(listen_with_settings(0, key.clone(), &send, false, quality));
            let Signal::Listening(port) = monitor.wait("listener", |s| matches!(s, Signal::Listening(_))).await else { unreachable!() };
            port
        };
        let (redraw, rx) = std::sync::mpsc::channel();
        let (ready, started) = std::sync::mpsc::channel();
        let painter = thread::spawn(move || paint(scenario.animated(), rx, ready));
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        let (commands, queue) = mpsc::unbounded_channel();
        let frame = Arc::new(Mutex::new(Frame::default()));
        let viewer = runtime.spawn(run_viewer((Ipv4Addr::LOCALHOST.to_string(), port), key, quality, false, queue, frame.clone(), Arc::new(View(send))));
        monitor.wait("first picture", |s| matches!(s, Signal::Frame(_))).await;
        if let Some(host) = &mut child {
            host.minimize();
            thread::sleep(Duration::from_secs(8));
            host.assert_background();
        }
        thread::sleep(Duration::from_secs(2));
        let skip = stats(child.as_ref()).len();
        let before = frame.lock().unwrap().serial;
        let start = Instant::now();
        let duration = Duration::from_secs(if scenario.animated() { 6 } else { 4 });
        let pointer = (scenario == Scenario::Pointer).then(|| thread::spawn(move || move_pointer(start, duration)));
        let active = wait_median();
        let mut extra = String::new();
        if scenario == Scenario::FirstChange {
            let mut samples = [Duration::ZERO; 10];
            for sample in &mut samples {
                thread::sleep(Duration::from_secs(1));
                let serial = frame.lock().unwrap().serial;
                redraw.send(()).unwrap();
                let painted = started.recv_timeout(Duration::from_secs(5)).unwrap();
                while frame.lock().unwrap().serial == serial {
                    monitor.wait("picture after idle", |s| matches!(s, Signal::Frame(_))).await;
                }
                *sample = painted.elapsed();
            }
            samples.sort_unstable();
            extra = format!(
                " idle_to_picture_p50_ms={:.3} idle_to_picture_max_ms={:.3}",
                (samples[4] + samples[5]).as_secs_f64() * 500.0,
                samples[9].as_secs_f64() * 1000.0
            );
        } else if let Some(pointer) = pointer {
            pointer.join().unwrap();
            extra = format!(" independent_cursor={}", INDEPENDENT.load(Ordering::Relaxed));
        } else {
            thread::sleep(duration.saturating_sub(start.elapsed()));
        }
        let frames = frame.lock().unwrap().serial - before;
        let seconds = start.elapsed().as_secs_f64();
        let lines = stats(child.as_ref());
        drop(redraw);
        painter.join().unwrap();
        commands.send(ViewerCommand::Disconnect.into()).unwrap();
        assert!(timeout(Duration::from_secs(8), viewer).await.unwrap().unwrap().local_stop);
        if let Some((host, listener)) = local {
            monitor.wait("host release", |s| matches!(s, Signal::Released)).await;
            drop(host);
            timeout(Duration::from_secs(6), listener).await.unwrap().unwrap();
        }
        if let Some(host) = child {
            host.assert_background();
            host.finish();
        }
        let released = wait_median();
        report(scenario, &extra, &lines[skip..], seconds, frames, active, released);
    });
}

#[test]
#[ignore = "requires an isolated interactive Windows preview desktop and its own test process"]
fn host_capture_keeps_the_requested_cadence() {
    exercise(Scenario::Active);
    assert_eq!(crate::win::timer_resolution::users(), 0);
}

#[test]
#[ignore = "requires an isolated interactive Windows preview desktop and its own test process"]
fn minimized_window_host_keeps_the_requested_cadence() {
    exercise(Scenario::Minimized);
}

#[test]
#[ignore = "requires an isolated interactive Windows preview desktop and its own test process"]
fn static_desktop_does_not_spin() {
    exercise(Scenario::Static);
}

#[test]
#[ignore = "requires an isolated interactive Windows preview desktop and its own test process"]
fn first_change_after_idle_arrives_promptly() {
    exercise(Scenario::FirstChange);
}

#[test]
#[ignore = "requires an isolated interactive Windows preview desktop and its own test process"]
fn lower_target_rate_is_not_exceeded() {
    exercise(Scenario::LowerRate);
}

#[test]
#[ignore = "requires an isolated interactive Windows preview desktop and its own test process"]
fn pointer_motion_does_not_spin() {
    exercise(Scenario::Pointer);
}
