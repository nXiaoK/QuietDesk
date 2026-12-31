mod access;
mod annotation;
mod applications;
mod capture;
pub(crate) mod child;
mod chrome;
pub(crate) mod identity;
pub(crate) mod metrics;
mod native;
mod platform;
pub(crate) use platform::watch_wall;
mod playback;
pub(crate) mod relay;
mod target;
mod tools;
pub(crate) use target::ask_pin;

use self::native::*;
use self::platform::{Frame, Platform};
use crate::session_microphone::{
    Action as MicAction, Microphone, Panel as MicPanel, Status as MicStatus,
};
use quietdesk_core::PairingKey;
use quietdesk_core::account::AccountBridge;
use quietdesk_core::connection_report::{Control, Reason};
use quietdesk_core::error::{DeskError, Result as CoreResult};
use quietdesk_core::input::{DoubleClick, PcKeyEvent, ViewerInputTranslator};
use quietdesk_core::keymap::PcModifierMapping;
use quietdesk_core::messages::{StreamSettings, TypeTextRequest};
use quietdesk_core::peer::{self, PeerConfig};
use quietdesk_core::reliability::{self, RetryStatus, ViewerControl};
use quietdesk_core::viewer::{ViewerCommand, ViewerEnd};
use quietdesk_core::wire::MAXIMUM_CLIPBOARD_BYTES;
use serde_json::json;
use std::ffi::{CStr, CString, c_char, c_void};
use std::io::{self, Write};
use std::ptr::{self, NonNull};
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, watch};

use target::{Destination, Intent, Target};

const HELP_EN: &str = "Ctrl+Alt+Shift+0   Remote applications
Ctrl+Alt+Shift+1   Show shortcuts
Ctrl+Alt+Shift+2   Fit window / Actual pixels
Ctrl+Alt+Shift+3   Remote sound
Ctrl+Alt+Shift+4   Confirm sending local clipboard text
Ctrl+Alt+Shift+5   Request text / Confirm copying received text
Ctrl+Alt+Shift+6   Choose output device
Ctrl+Alt+Shift+7   Request or stop session microphone
Ctrl+Alt+Shift+8   Mute or resume microphone

Only a focused picture with control permission receives input.
Closing the window disconnects and stops retries.";
const HELP: &str = "Ctrl+Alt+Shift+0   切换远程应用
Ctrl+Alt+Shift+1   查看快捷键
Ctrl+Alt+Shift+2   切换适应窗口／实际像素
Ctrl+Alt+Shift+3   切换远端声音
Ctrl+Alt+Shift+4   确认发送本机剪贴板文本
Ctrl+Alt+Shift+5   请求远端文本／确认复制收到的文本
Ctrl+Alt+Shift+6   选择声音输出
Ctrl+Alt+Shift+7   请求或停止会话麦克风（如已配置）
Ctrl+Alt+Shift+8   静音或恢复会话麦克风

仅当远程画面获得焦点且对方允许控制时转发键鼠。
关闭会话窗口会断开连接并停止自动重试。";

struct View {
    picker: Option<quietdesk_core::relay_choice::Picker>,
    board: annotation::Board,
    tools: tools::Tools,
    capture: capture::Capture,
    controls: chrome::Controls,
    access: access::Access,
    applications: quietdesk_desktop_native::applications::Catalog,
    assist: Option<quietdesk_desktop_native::assistance::Media>,
    finished: bool,
    meter: Option<metrics::Meter>,
    generation: u64,
    connected: bool,
    can_control: bool,
    host: String,
    link: quietdesk_desktop_native::session::Link,
    status: String,
    budget_until: Option<Instant>,
    frame: Option<Arc<Frame>>,
    clipboard: Option<String>,
    remote_audio: bool,
    type_text: bool,
    audio_enabled: bool,
    audio_pending: bool,
    microphone: MicPanel,
}

impl View {
    fn new(generation: u64, status: String) -> Self {
        Self {
            picker: None,
            board: Default::default(),
            tools: Default::default(),
            capture: Default::default(),
            controls: Default::default(),
            access: Default::default(),
            applications: Default::default(),
            generation,
            status,
            budget_until: None,
            assist: None,
            finished: false,
            meter: None,
            connected: false,
            can_control: false,
            host: String::new(),
            link: Default::default(),
            frame: None,
            clipboard: None,
            remote_audio: false,
            type_text: false,
            audio_enabled: false,
            audio_pending: false,
            microphone: Default::default(),
        }
    }
}

type Shared = Arc<Mutex<View>>;

pub fn run(args: &[&str]) -> crate::Result<()> {
    let (microphone_source, args) = match args {
        ["--microphone-source", serial, rest @ ..] => {
            let serial = serial.parse::<u64>()?;
            if serial == 0 {
                return Err("请选择非零的 PipeWire 输入源 object.serial".into());
            }
            (Some(CString::new(serial.to_string())?), rest)
        }
        _ => (None, args),
    };
    let destination = match args {
        ["--workspace-session"] if microphone_source.is_none() => return child::open(),
        ["--terminal-menu"] => prompt()?,
        ["address", host, port] => {
            let code = crate::secret(&mut crate::secret_input()?, 256)?;
            Destination::paired(host, port.parse()?, PairingKey::parse(&code)?)?
        }
        ["invite"] => Destination::invitation(&crate::secret(&mut crate::secret_input()?, 512)?)?,
        ["account", id] => Destination::Account(id.parse()?),
        _ => return Err("无效的连接命令。请参阅 quietdesk --help。".into()),
    };
    present(destination, microphone_source, None, None)
}

fn present(
    destination: Destination,
    microphone_source: Option<CString>,
    options: Option<child::Options>,
    signals: Option<Arc<child::Signals>>,
) -> crate::Result<()> {
    if unsafe { qd_decoder_available(0) } == 0 {
        return Err("当前安装的 FFmpeg 无法解码 H.264".into());
    }
    let window = Window::open()?;
    let video_backend = c_string(unsafe { qd_backend() }).unwrap_or_else(|| "unknown".into());
    let audio_backend = c_string(unsafe { qd_audio_backend() });
    let (output, selection) = watch::channel(None);
    let selection = audio_backend.as_ref().map(|_| selection);
    let state = Arc::new(Mutex::new(View::new(0, "正在连接".into())));
    let (commands, controls) = mpsc::unbounded_channel();
    let english = options.as_ref().is_some_and(|v| v.english);
    {
        let mut view = state.lock().unwrap();
        view.controls.english = english;
        view.controls.workspace = signals.is_some();
        if english {
            view.status = "Connecting…".into()
        }
        unsafe { qd_language(window.0.as_ptr(), i32::from(english)) }
    }
    let temporary = matches!(&destination, Destination::Assistance(_));
    let worker = thread::Builder::new()
        .name("quietdesk-session".into())
        .spawn({
            let state = state.clone();
            let commands = commands.clone();
            move || {
                let result = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .map_err(DeskError::from)
                    .and_then(|runtime| {
                        runtime.block_on(session(
                            destination,
                            &state,
                            commands,
                            controls,
                            selection,
                            microphone_source,
                            options,
                        ))
                    });
                let mut view = state.lock().unwrap();
                let status = match result {
                    Ok(end) if english => format!("Disconnected · {}", end.reason),
                    Err(error) if english => format!("Disconnected · {error}"),
                    Ok(end) => format!("已断开连接 · {}", end.reason),
                    Err(error) => format!("已断开连接 · {error}"),
                };
                view.reset(status);
                view.finished = temporary;
            }
        })?;
    let result = window.interact(
        &state,
        &commands,
        &output,
        (&video_backend, audio_backend.as_deref(), english),
        signals.as_deref(),
    );
    let _ = commands.send(ViewerCommand::Disconnect.into());
    worker.join().map_err(|_| "会话任务意外停止")?;
    result?;
    Ok(())
}

/// Checks that the account device `id` admits this one with the unattended password on stdin.
pub fn probe(id: &str) -> crate::Result<()> {
    let id = id.parse()?;
    let pin = crate::secret(&mut crate::secret_input()?, 16)?;
    let hello: quietdesk_core::messages::Hello = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?
        .block_on(async {
            let target = Target::open_with(Destination::Account(id), Some(pin)).await?;
            let mut connection = target.connect(Intent::Probe).await?;
            quietdesk_core::viewer::read_initial_hello(&mut connection.stream)
                .await?
                .read_json()
        })?;
    println!(
        "{}",
        serde_json::json!({"name": hello.name, "width": hello.width, "height": hello.height})
    );
    Ok(())
}

async fn session(
    destination: Destination,
    state: &Shared,
    commands: mpsc::UnboundedSender<ViewerControl>,
    controls: mpsc::UnboundedReceiver<ViewerControl>,
    selection: Option<watch::Receiver<Option<CString>>>,
    microphone_source: Option<CString>,
    options: Option<child::Options>,
) -> CoreResult<ViewerEnd> {
    let workspace = options.is_some();
    let intent = if options.as_ref().is_some_and(|o| o.application_only) {
        Intent::Applications
    } else {
        Intent::Desktop
    };
    let quality = options
        .as_ref()
        .and_then(|o| o.quality)
        .unwrap_or(StreamSettings::new(1920, 30, 8));
    let view_only = options.as_ref().is_some_and(|o| o.view_only);
    let assisted = match &destination {
        Destination::Assistance(offer) => Some(quietdesk_core::viewer::assistance::Scope {
            session: offer.session,
            allow_control: offer.allow_control && !view_only,
        }),
        _ => None,
    };
    let auto_reconnect = assisted.is_none() && options.as_ref().is_none_or(|o| o.auto_reconnect);
    let target = if let Some(options) = options {
        Target::shared(destination, Some(options.channel), None)
    } else {
        Target::open(destination).await?
    };
    let report = target.report().await;
    let hardware = Arc::new(AtomicBool::new(
        std::env::var_os("QUIETDESK_SOFTWARE_DECODE").is_none(),
    ));
    let mut generation = 0;
    let end = reliability::run_switchable(
        quality,
        auto_reconnect,
        controls,
        |retry| {
            let mut view = state.lock().unwrap();
            let status = retry_status(retry, view.controls.english);
            view.reset(status);
        },
        |plan| {
            let target = target.clone();
            async move { target.connect_selected(intent, plan).await }
        },
        |connection, attempt| {
            let link = target.link(&connection);
            let control = if connection.relay.is_some() || assisted.is_some() {
                Control::Relay
            } else {
                Control::Direct
            };
            let mut attempt = attempt.with_report(report.select(control));
            // Only the authenticated direct desktop peer owns this UDP port.
            // A TCP proxy, remote application, assistance scope or bridge cannot
            // be used to infer the address of the remote media endpoint.
            if control == Control::Direct
                && matches!(intent, Intent::Desktop)
                && !quietdesk_core::outbound_proxy::required(
                    quietdesk_core::outbound_proxy::Scope::Direct,
                )
                && let Ok(endpoint) = connection.stream.get_ref().peer_addr()
            {
                attempt = attempt.with_datagrams(endpoint);
            }
            generation += 1;
            let target = target.clone();
            let picker = target.picker(&attempt);
            {
                let mut view = state.lock().unwrap();
                view.generation = generation;
                view.picker = picker.clone();
            }
            let commands = commands.clone();
            let selection = selection.clone();
            let hardware = hardware.clone();
            let microphone_source = microphone_source.clone();
            async move {
                // Keep the same account circuit alive for the whole session.
                let (stream, relay, hello, lease) = (
                    connection.stream,
                    connection.relay,
                    connection.hello,
                    connection.lease,
                );
                let path = link.path().expect("a connected target has a route").into();
                let (stream, meter) = metrics::Meter::attach(stream, path);
                {
                    let mut view = state.lock().unwrap();
                    view.link = link;
                    if assisted.is_some() {
                        view.assist = Some(Default::default());
                    }
                    view.meter = Some(meter);
                }
                let (peer, incoming) =
                    peer::spawn_with_initial_message(stream, PeerConfig::default(), hello);
                let (ack, acknowledgements) = mpsc::unbounded_channel();
                let mut platform = Platform::new(state.clone(), ack, commands, selection, hardware);
                platform.view_only = view_only;
                if let Some(serial) = microphone_source {
                    platform.microphone = Some(Microphone::sender(
                        state.lock().unwrap().microphone.clone(),
                        serial,
                    ));
                }
                let active = match relay.as_ref() {
                    Some(relay::Relay::Shared(link, ..)) => Some(link),
                    _ => None,
                };
                let run = async {
                    if let Some(scope) = assisted {
                        quietdesk_core::viewer::assistance::run(
                            scope,
                            attempt,
                            peer.clone(),
                            incoming,
                            &mut platform,
                            acknowledgements,
                        )
                        .await
                    } else {
                        attempt
                            .run(peer.clone(), incoming, &mut platform, acknowledgements)
                            .await
                    }
                };
                let end = quietdesk_core::account_relay::SharedRelay::with_usage(
                    active,
                    run,
                    |usage, warning| {
                        let mut view = state.lock().unwrap();
                        view.link.usage(usage, warning);
                        if warning {
                            view.budget_until = Some(Instant::now() + Duration::from_secs(6));
                        }
                    },
                )
                .await;
                if let Some(mut session) = lease {
                    if !end.host_ended && picker.as_ref().is_some_and(|p| p.switching()) {
                        target.handoff(session);
                    } else {
                        session.complete(end.host_ended || end.local_stop);
                    }
                }
                drop(platform);
                let meter = {
                    let mut view = state.lock().unwrap();
                    let mut meter = view.meter.take();
                    if let (Some(meter), Some(path)) = (&mut meter, view.link.path()) {
                        meter.report.path = path.into();
                    }
                    let status = view.text("已断开连接", "Disconnected").into();
                    view.reset(status);
                    meter
                };
                peer.finished().await;
                if workspace && let Some(report) = meter.and_then(metrics::Meter::finish) {
                    child::diagnostic(report)
                }
                end
            }
        },
    )
    .await;
    report.finish(Reason::viewer(&end)).await;
    Ok(end)
}

fn retry_status(retry: RetryStatus, english: bool) -> String {
    match retry {
        RetryStatus::Waiting {
            attempt, reason, ..
        } if english => format!("Retry {attempt} · {reason}"),
        RetryStatus::Switching { fallback } => match (english, fallback) {
            (true, false) => "Switching relay…",
            (true, true) => "Relay unavailable · Trying automatic routing…",
            (false, false) => "正在切换中继…",
            (false, true) => "节点不可用，正在自动选路…",
        }
        .into(),
        RetryStatus::Connecting { attempt } if english => format!("Connecting · Attempt {attempt}"),
        RetryStatus::Deferred { reason } if english => format!("Return to reconnect · {reason}"),
        RetryStatus::Waiting {
            attempt, reason, ..
        } => {
            format!("正在重连（第 {attempt} 次） · {reason}")
        }
        RetryStatus::Connecting { attempt } => format!("正在连接（第 {attempt} 次）"),
        RetryStatus::Deferred { reason } => format!("窗口获得焦点后重连 · {reason}"),
    }
}

fn prompt() -> crate::Result<Destination> {
    println!("QuietDesk\n  1  地址与配对码\n  2  配对邀请\n  3  我的账号设备");
    match line("连接方式：")?.as_str() {
        "1" => {
            let host = line("地址：")?;
            let port = line("端口：")?.parse()?;
            let code = hidden_line("配对码：", 256)?;
            Ok(Destination::paired(&host, port, PairingKey::parse(&code)?)?)
        }
        "2" => Ok(Destination::invitation(&hidden_line("配对邀请: ", 512)?)?),
        "3" => {
            let snapshot = crate::account::Bridge::open()?.request("account.state", json!({}))?;
            if snapshot["phase"] != "loggedIn" {
                return Err("请先通过 quietdesk account login 登录，再选择设备。".into());
            }
            if let Some(devices) = snapshot["devices"].as_array() {
                for device in devices {
                    if !device["representedBy"].is_null() {
                        continue;
                    }
                    if let Some(uuid) = device["uuid"]
                        .as_str()
                        .and_then(|uuid| uuid.parse::<uuid::Uuid>().ok())
                    {
                        println!(
                            "  {uuid}  {}",
                            clean(device["name"].as_str().unwrap_or(""), 80)
                        );
                    }
                }
            }
            Ok(Destination::Account(line("设备 UUID：")?.parse()?))
        }
        _ => Err("请选择 1、2 或 3。".into()),
    }
}

fn line(prompt: &str) -> crate::Result<String> {
    print!("{prompt}");
    io::stdout().flush()?;
    Ok(crate::secret(&mut io::stdin().lock(), 512)?.trim().into())
}

fn hidden_line(prompt: &str, limit: u64) -> crate::Result<String> {
    use std::io::IsTerminal;
    use std::process::{Command, Stdio};

    struct Restore(String);
    impl Drop for Restore {
        fn drop(&mut self) {
            let _ = Command::new("stty").arg(&self.0).status();
        }
    }

    print!("{prompt}");
    io::stdout().flush()?;
    if !io::stdin().is_terminal() {
        return crate::secret(&mut io::stdin().lock(), limit);
    }
    let saved = Command::new("stty")
        .arg("-g")
        .stdin(Stdio::inherit())
        .output()?;
    if !saved.status.success() {
        return Err("无法读取终端设置".into());
    }
    let restore = Restore(String::from_utf8(saved.stdout)?.trim().into());
    // In the short no-echo prompt, Ctrl+C produces a byte instead of terminating before restoration.
    if !Command::new("stty")
        .args(["-echo", "-isig"])
        .status()?
        .success()
    {
        return Err("无法隐藏终端输入".into());
    }
    let value = crate::secret(&mut io::stdin().lock(), limit);
    drop(restore);
    println!();
    value
}

struct Window(NonNull<c_void>);

impl Window {
    fn open() -> CoreResult<Self> {
        NonNull::new(unsafe { qd_window_new() })
            .map(Self)
            .ok_or_else(error)
    }

    fn dialog(&self, title: &str, text: &str, action: Option<&str>) -> CoreResult<bool> {
        let title = CString::new(title).expect("dialog title");
        let text = CString::new(text).expect("dialog text");
        let action = action.map(|text| CString::new(text).expect("dialog action"));
        match unsafe {
            qd_dialog(
                self.0.as_ptr(),
                title.as_ptr(),
                text.as_ptr(),
                action.as_ref().map_or(ptr::null(), |it| it.as_ptr()),
            )
        } {
            -1 => Err(error()),
            accepted => Ok(accepted == 1),
        }
    }

    fn interact(
        &self,
        shared: &Shared,
        commands: &mpsc::UnboundedSender<ViewerControl>,
        output: &watch::Sender<Option<CString>>,
        (backend, audio, english): (&str, Option<&str>, bool),
        signals: Option<&child::Signals>,
    ) -> CoreResult<()> {
        let handle = self.0.as_ptr();
        let send = |command: ViewerCommand| {
            let _ = commands.send(command.into());
        };
        let start = Instant::now();
        let mut input = ViewerInputTranslator::new(
            PcModifierMapping::Standard,
            DoubleClick {
                interval: Duration::from_millis(500),
                distance: 4,
            },
        );
        let mut drawer = applications::Drawer::default();
        let mut presented = None;
        let mut seen_generation = 0;
        let mut bar = chrome::Chrome::default();
        let mut picker = capture::Picker::default();
        let mut installed: Option<Arc<Frame>> = None;
        let mut dots: Option<Arc<Vec<annotation::Dot>>> = None;
        let mut focused = false;
        let mut had_control = false;
        let mut dirty = true;
        let mut actual = false;

        let mut published = None;
        let mut next_update = Instant::now();
        'window: loop {
            if let Some(signals) = signals {
                if signals.close() {
                    break 'window;
                }
                if signals.focus() {
                    unsafe { qd_window_activate(handle) };
                }
            }
            if let Some(command) = picker.poll(shared) {
                send(command)
            }
            let (generation, connected, can_control, frame, new_dots, marking) = {
                let mut view = shared.lock().unwrap();
                if let Some(parent) = signals {
                    parent.refresh_balance(&mut view);
                }
                if drawer.refresh(&mut view, english) {
                    bar.invalidate();
                    dirty = true;
                }
                if !view.can_mark() {
                    view.board.stop();
                }
                if view.finished {
                    break 'window;
                }
                if signals.is_some() && Instant::now() >= next_update {
                    next_update = Instant::now() + Duration::from_millis(150);
                    child::publish(&view, &mut published, english);
                }
                (
                    view.generation,
                    view.connected,
                    view.input_allowed(),
                    view.frame.clone(),
                    (view.can_mark() && !view.board.dots.is_empty())
                        .then(|| view.board.dots.clone()),
                    view.board.marking,
                )
            };
            if let Some(parent) = signals {
                parent.answer_preview(connected, frame.as_deref());
            }
            if generation != seen_generation {
                bar.close();
            }
            dirty |= bar.update(handle, shared, backend, audio, actual)?;
            dirty |= unsafe {
                qd_toolbar(
                    handle,
                    i32::from(bar.pinned),
                    i32::from(bar.showing() || !connected),
                )
            } != 0;
            let can_control = can_control && !bar.showing();
            if generation != seen_generation || (had_control && !can_control) {
                input.release_all();
                if had_control {
                    send(ViewerCommand::ReleaseInput);
                }
                if seen_generation != generation {
                    presented = None;
                }
                seen_generation = generation;
            }
            had_control = can_control;
            match (&installed, &frame) {
                (Some(previous), Some(next)) if Arc::ptr_eq(previous, next) => {}
                (_, Some(frame)) => {
                    if unsafe {
                        qd_window_upload(
                            handle,
                            frame.pixels.as_ptr(),
                            frame.width,
                            frame.height,
                            frame.stride,
                        )
                    } < 0
                    {
                        return Err(error());
                    }
                    installed = Some(frame.clone());
                    dirty = true;
                }
                (Some(_), None) => {
                    unsafe { qd_window_clear(handle) };
                    installed = None;
                    dirty = true;
                }
                (None, None) => {}
            }
            if !match (&dots, &new_dots) {
                (None, None) => true,
                (Some(old), Some(new)) => Arc::ptr_eq(old, new),
                _ => false,
            } {
                dots = new_dots;
                dirty = true;
            }
            if dirty {
                let marks = dots.as_deref().map_or(&[][..], Vec::as_slice);
                if drawer.with_list(|list| unsafe {
                    qd_window_draw(
                        handle,
                        bar.sidebar(),
                        list,
                        marks.as_ptr(),
                        marks.len() as i32,
                    )
                }) < 0
                {
                    return Err(error());
                }
                let declared = frame.as_ref().and_then(|frame| {
                    frame
                        .stream
                        .map(|id| (id, i64::from(frame.width), i64::from(frame.height)))
                });
                if presented != declared {
                    send(ViewerCommand::Collaboration(
                        quietdesk_core::viewer::CollaborationCommand::Presented(declared),
                    ));
                    presented = declared;
                }
                dirty = false;
            }

            let mut event = Event::default();
            let mut pending_move = None;
            let mut composed = String::new();
            for _ in 0..256 {
                if unsafe { qd_window_poll(handle, &mut event, bar.flags) } == 0 {
                    break;
                }
                let (x, y) = (event.nx, event.ny);
                if event.kind != 4
                    && let Some(movement) = pending_move.take()
                {
                    let view = shared.lock().unwrap();
                    if !bar.showing()
                        && matches!(event.kind, 3 | 5 | 6)
                        && view.generation == generation
                        && view.input_allowed()
                    {
                        send(ViewerCommand::FlushPointer(Box::new(movement)));
                    }
                }
                match event.kind {
                    1 => break 'window,
                    2 => {
                        focused = false;
                        shared.lock().unwrap().board.stop();
                        input.release_all();
                        send(ViewerCommand::ReleaseInput);
                        let _ = commands.send(ViewerControl::Idle(true));
                    }
                    9 => {
                        focused = true;
                        let _ = commands.send(ViewerControl::Idle(false));
                    }
                    12 => {
                        input.release_all();
                        send(ViewerCommand::ReleaseInput);
                        let mut view = shared.lock().unwrap();
                        if let Some(command) = drawer.click(&mut view, event.code) {
                            send(command);
                        }
                        dirty = true;
                        break;
                    }
                    16 => {
                        shared.lock().unwrap().board.stop();
                        bar.invalidate();
                        break;
                    }
                    4 | 5 if marking && focused && !bar.showing() => {
                        let mut v = shared.lock().unwrap();
                        if v.generation == generation
                            && let Some(command) =
                                v.mark(frame.as_ref().and_then(|f| f.stream), Some(&event))
                        {
                            send(command)
                        }
                    }
                    15 => {
                        let mut v = shared.lock().unwrap();
                        if v.generation == generation
                            && let Some(command) = bar.edit_event(&mut v, &event)
                        {
                            send(command)
                        }
                        dirty = true;
                        break;
                    }
                    7 | 13 | 14 => {
                        use chrome::Action;
                        let action = if event.kind == 7 {
                            Action::Shortcut(event.code)
                        } else {
                            bar.event(&event)
                        };
                        input.release_all();
                        send(ViewerCommand::ReleaseInput);
                        let t = |zh, eng| if english { eng } else { zh };
                        bar.invalidate();
                        dirty = true;
                        match action {
                            Action::Nothing | Action::Dismiss => {}
                            Action::Shortcut(1) => {
                                if let Err(error) = self.dialog(
                                    t("会话快捷键", "Session shortcuts"),
                                    if english { HELP_EN } else { HELP },
                                    None,
                                ) {
                                    shared.lock().unwrap().status = error.to_string()
                                }
                            }
                            Action::Shortcut(2) => {
                                unsafe { qd_zoom(handle) };
                                actual = !actual;
                            }
                            Action::Shortcut(9) => break 'window,
                            Action::Shortcut(10) => {
                                if let Some(command) = drawer.toggle(&mut shared.lock().unwrap()) {
                                    send(command)
                                }
                            }
                            Action::Shortcut(code) if connected => {
                                if let Err(error) =
                                    self.action(code, shared, generation, output, &send)
                                {
                                    let mut view = shared.lock().unwrap();
                                    if view.generation == generation {
                                        view.status = error.to_string()
                                    }
                                }
                            }
                            Action::Mark => {
                                let mut v = shared.lock().unwrap();
                                if v.generation == generation && v.can_mark() {
                                    if v.board.marking {
                                        v.board.stop()
                                    } else {
                                        v.board.marking = true
                                    }
                                }
                            }
                            Action::ClearMarks => {
                                let mut v = shared.lock().unwrap();
                                if v.generation == generation
                                    && let Some(c) =
                                        v.mark(frame.as_ref().and_then(|f| f.stream), None)
                                {
                                    send(c)
                                }
                            }
                            Action::Workspace { mapping } => {
                                let view = shared.lock().unwrap();
                                if view.generation == generation && signals.is_some() {
                                    child::publish(&view, &mut published, english);
                                    child::open_tool(&view, mapping)
                                }
                            }
                            Action::Tool(tool) => {
                                let mut v = shared.lock().unwrap();
                                if v.generation == generation
                                    && let Some(c) = v.tool_action(tool)
                                {
                                    send(c)
                                }
                            }
                            Action::Capture(op) => {
                                let mut v = shared.lock().unwrap();
                                if v.generation == generation
                                    && let Some(command) =
                                        picker.start(&mut v, op, installed.as_ref())
                                {
                                    send(command)
                                }
                            }
                            Action::PinToolbar => {
                                bar.pinned = !bar.pinned;
                                bar.resized();
                            }
                            Action::FullScreen => {
                                if unsafe { qd_fullscreen(handle, i32::from(!bar.full)) } == 0 {
                                    bar.full = !bar.full;
                                    bar.resized();
                                } else {
                                    shared.lock().unwrap().status = error().to_string()
                                }
                            }
                            Action::Lock => {
                                let target = {
                                    let v = shared.lock().unwrap();
                                    if !v.can_lock() || v.generation != generation {
                                        break;
                                    }
                                    v.dialog_target()
                                };
                                if self.dialog(t("锁定被控端","Lock host"),t("确认立即锁定被控端？会话可能断开。","Lock the remote device now? This may disconnect your session."),Some(t("锁定","Lock")))?{
                                    let v=shared.lock().unwrap();
                                    if v.dialog_target()==target && v.can_lock() {
                                        send(ViewerCommand::DesktopAction(quietdesk_core::messages::RemoteDesktopAction::LockScreen))
                                    }
                                }
                            }
                            _ => {
                                let mut view = shared.lock().unwrap();
                                if view.generation == generation
                                    && let Some(c) = view.control_command(action)
                                {
                                    send(c)
                                }
                            }
                        }
                        // A modal can outlive a connection. Refresh state before accepting input again.
                        break;
                    }
                    8 => {
                        bar.resized();
                        dirty = true;
                        break;
                    }
                    10 => {
                        bar.resized();
                        installed = None;
                        unsafe { qd_window_clear(handle) };
                        dirty = true;
                    }
                    11 => {
                        let text = unsafe { CStr::from_ptr(event.text.as_ptr()) };
                        composed.push_str(&text.to_string_lossy());
                    }
                    _ if focused && can_control && frame.is_some() => {
                        let view = shared.lock().unwrap();
                        if view.generation != generation || !view.input_allowed() {
                            break;
                        }
                        let inside = event.inside != 0;
                        let remote = match event.kind {
                            3 => input.key(
                                PcKeyEvent {
                                    scan_code: (event.code & 0xff) as u16,
                                    extended: event.code & 0x100 != 0,
                                    virtual_key: if event.code & 0x10000 != 0 {
                                        (event.code & 0xff) as u16
                                    } else {
                                        0
                                    },
                                    down: event.down != 0,
                                    repeat: event.repeat != 0,
                                },
                                event.caps != 0,
                            ),
                            4 if inside || !input.pressed_buttons().is_empty() => {
                                pending_move = Some(input.pointer_move(x, y));
                                None
                            }
                            5 if (event.down != 0 && inside)
                                || (event.down == 0
                                    && input
                                        .pressed_buttons()
                                        .contains(&i64::from(event.code))) =>
                            {
                                Some(input.button(
                                    i64::from(event.code),
                                    event.down != 0,
                                    x,
                                    y,
                                    start.elapsed(),
                                    (event.x, event.y),
                                ))
                            }
                            6 if inside => Some(input.wheel(event.dy, event.dx, x, y)),
                            _ => None,
                        };
                        if let Some(remote) = remote {
                            send(ViewerCommand::Input(remote));
                        }
                    }
                    _ => {}
                }
            }
            // Hosts without simulated typing keep the old behaviour: composed text is not sent.
            // Text the request would refuse, such as an emoji joined by U+200D, is dropped here
            // because a refused request ends the whole session.
            let composed = composed.replace("\r\n", "\n").replace('\r', "\n");
            if TypeTextRequest::validate_text(&composed).is_ok()
                && !bar.showing()
                && focused
                && frame.is_some()
            {
                let view = shared.lock().unwrap();
                if view.generation == generation && view.input_allowed() && view.type_text {
                    send(ViewerCommand::TypeText {
                        text: composed,
                        submit_return: false,
                    });
                }
            }
            if !bar.showing()
                && let Some(movement) = pending_move
            {
                let view = shared.lock().unwrap();
                if view.generation == generation && view.input_allowed() {
                    send(ViewerCommand::Input(movement));
                }
            }
            thread::sleep(Duration::from_millis(8));
        }
        Ok(())
    }

    fn action(
        &self,
        action: i32,
        shared: &Shared,
        generation: u64,
        output: &watch::Sender<Option<CString>>,
        send: &impl Fn(ViewerCommand),
    ) -> CoreResult<()> {
        let en = shared.lock().unwrap().controls.english;
        let t = |zh, english| if en { english } else { zh };
        let target = {
            let view = shared.lock().unwrap();
            if view.generation != generation || !view.desktop_target() {
                return Ok(());
            }
            view.dialog_target()
        };
        let active = |view: &View| {
            view.dialog_target() == target
                && match action {
                    4 => view.clipboard_allowed(true),
                    5 => view.clipboard_allowed(false),
                    _ => view.desktop_target(),
                }
        };
        match action {
            3 => {
                let mut view = shared.lock().unwrap();
                if active(&view) && view.remote_audio && !view.audio_pending {
                    view.audio_pending = true;
                    send(ViewerCommand::RemoteAudio(!view.audio_enabled));
                }
            }
            4 => {
                {
                    let view = shared.lock().unwrap();
                    if !active(&view) {
                        return Ok(());
                    }
                }
                if !self.dialog(
                    t("发送剪贴板文本", "Send clipboard text"),
                    t(
                        "是否读取本机剪贴板并将文本发送到此远程会话？",
                        "Read local clipboard text and send it to this session?",
                    ),
                    Some(t("发送文本", "Send text")),
                )? {
                    return Ok(());
                }
                // Confirm that the original authorized session survived the dialog before reading.
                if !active(&shared.lock().unwrap()) {
                    return Ok(());
                }
                let text = owned_string(unsafe { qd_clipboard_read() }).ok_or_else(error)?;
                if text.is_empty() || text.len() > MAXIMUM_CLIPBOARD_BYTES {
                    return Err(DeskError::invalid(t(
                        "剪贴板文本必须为 1 字节至 1 MiB",
                        "Clipboard text must be 1 byte to 1 MiB",
                    )));
                }
                let view = shared.lock().unwrap();
                if active(&view) {
                    send(ViewerCommand::SendClipboard(text));
                }
            }
            5 => {
                let text = {
                    let mut view = shared.lock().unwrap();
                    if !active(&view) {
                        return Ok(());
                    }
                    let text = view.clipboard.take();
                    if text.is_none() {
                        view.status =
                            t("正在请求远端剪贴板文本", "Requesting remote clipboard text").into();
                        send(ViewerCommand::RequestClipboard);
                    } else {
                        view.status.clear();
                    }
                    text
                };
                if let Some(text) = text
                    && self.dialog(
                        t("接收剪贴板文本", "Receive clipboard text"),
                        t(
                            "是否用收到的远端文本替换本机剪贴板？",
                            "Replace your local clipboard with text from this session?",
                        ),
                        Some(t("复制文本", "Copy text")),
                    )?
                {
                    let text = CString::new(text).map_err(|_| {
                        DeskError::invalid(t(
                            "远端剪贴板文本含有空字符",
                            "The clipboard text includes a null character",
                        ))
                    })?;
                    let view = shared.lock().unwrap();
                    if active(&view) && unsafe { qd_clipboard_write(text.as_ptr()) } < 0 {
                        return Err(error());
                    }
                }
            }
            6 => {
                if !shared.lock().unwrap().remote_audio {
                    return Ok(());
                }
                let mut selected = 0;
                let name = owned_string(unsafe { qd_audio_choose(self.0.as_ptr(), &mut selected) });
                if selected < 0 {
                    return Err(error());
                }
                if selected > 0 && active(&shared.lock().unwrap()) {
                    output.send_replace(name.and_then(|name| CString::new(name).ok()));
                }
            }
            7 => {
                let view = shared.lock().unwrap();
                let mut mic = view.microphone.lock().unwrap();
                if active(&view) && mic.status != MicStatus::Unavailable {
                    mic.action = Some((
                        mic.id,
                        if mic.status.in_use() {
                            MicAction::Stop
                        } else {
                            MicAction::Request
                        },
                    ));
                }
            }
            8 => {
                let view = shared.lock().unwrap();
                let mut mic = view.microphone.lock().unwrap();
                if active(&view) && matches!(mic.status, MicStatus::Live | MicStatus::Muted) {
                    mic.action = Some((mic.id, MicAction::ToggleMute));
                }
            }
            _ => {}
        }
        Ok(())
    }
}

impl Drop for Window {
    fn drop(&mut self) {
        unsafe { qd_window_free(self.0.as_ptr()) }
    }
}

fn c_string(text: *const c_char) -> Option<String> {
    (!text.is_null()).then(|| {
        unsafe { CStr::from_ptr(text) }
            .to_string_lossy()
            .into_owned()
    })
}

fn owned_string(text: *mut c_char) -> Option<String> {
    let value = c_string(text);
    unsafe { qd_string_free(text) };
    value
}

fn clean(text: &str, limit: usize) -> String {
    text.chars()
        .filter(|ch| !ch.is_control())
        .take(limit)
        .collect()
}

#[cfg(test)]
mod tests;
