mod native;
mod platform;
pub mod unattended;

use crate::{
    Result,
    session_microphone::{Action as MicAction, Microphone, Panel as MicPanel, Status as MicStatus},
};
use native::*;
use platform::{Platform, Portal, Screen, Source};
use quietdesk_core::{
    PairingKey,
    connection_report::{Control, Entry, Reason, Role},
    host::{self, HostCommand, HostConnections, HostEvent, HostOptions},
    messages::{DesktopWait, StreamSettings},
    peer, tls,
};
use std::{
    ffi::{CString, c_void},
    net::SocketAddr,
    ptr::NonNull,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio::{
    io::Interest,
    net::TcpListener,
    sync::{mpsc, watch},
    task::JoinSet,
    time,
};

const TICK: Duration = Duration::from_millis(25);
const CHECK_SESSION: Duration = Duration::from_millis(100);
const PENDING_HANDSHAKES: usize = 32;
const UNPAIRED_TIMEOUT: Duration = Duration::from_secs(5);

struct Login(NonNull<c_void>);

impl Login {
    fn open(wayland: bool) -> Result<Self> {
        NonNull::new(unsafe { qd_login_open(i32::from(wayland)) })
            .map(Self)
            .ok_or_else(|| "共享需要已解锁且处于活动状态的本地图形登录".into())
    }

    fn status(&self) -> Option<DesktopWait> {
        match unsafe { qd_login_status(self.0.as_ptr()) } {
            0 => None,
            1 => Some(DesktopWait::SignedOut),
            2 => Some(DesktopWait::SessionChanged),
            3 => Some(DesktopWait::Locked),
            _ => Some(DesktopWait::Unavailable),
        }
    }
}

impl Drop for Login {
    fn drop(&mut self) {
        unsafe { qd_login_free(self.0.as_ptr()) }
    }
}

struct Panel(NonNull<c_void>);

impl Panel {
    fn open(wayland: bool) -> Result<Self> {
        NonNull::new(unsafe { qd_panel_open(i32::from(wayland)) })
            .map(Self)
            .ok_or_else(|| "无法打开本机共享面板".into())
    }

    fn poll(&self) -> i32 {
        unsafe { qd_panel_poll(self.0.as_ptr()) }
    }

    fn show(&self, state: i32, details: &str, can_control: bool) {
        let details = CString::new(details).expect("locally generated sharing panel text");
        unsafe {
            qd_panel_state(
                self.0.as_ptr(),
                state,
                details.as_ptr(),
                i32::from(can_control),
            )
        }
    }

    fn microphone(&self, status: MicStatus) {
        let label = match status {
            MicStatus::Unavailable => "",
            MicStatus::Ready => "会话麦克风已关闭",
            MicStatus::Pending => "主控端请求共享麦克风给本机应用。请确认后再批准。",
            MicStatus::Starting => "正在开启 QuietDesk Session Microphone",
            MicStatus::Live => {
                "会话麦克风已开启。请在本机应用中选择 QuietDesk Session Microphone 作为输入。"
            }
            MicStatus::Muted => "主控端已将会话麦克风静音",
            MicStatus::Stopped => "会话麦克风已停止",
            MicStatus::Failed => "PipeWire 会话麦克风已停止",
            MicStatus::SourceBusy => "其他 QuietDesk 会话正在使用此麦克风",
        };
        let label = CString::new(label).unwrap();
        unsafe {
            qd_panel_microphone(
                self.0.as_ptr(),
                label.as_ptr(),
                i32::from(status == MicStatus::Pending),
                i32::from(status.in_use()),
            );
        }
    }
}

impl Drop for Panel {
    fn drop(&mut self) {
        unsafe { qd_panel_free(self.0.as_ptr()) }
    }
}

async fn action(panel: &Panel, status: &impl Fn() -> Option<DesktopWait>) -> Result<i32> {
    let mut session_check = time::Instant::now();
    loop {
        if time::Instant::now() >= session_check {
            if status().is_some() {
                return Err("当前本地图形会话已不可用".into());
            }
            session_check = time::Instant::now() + CHECK_SESSION;
        }
        let action = panel.poll();
        if action != 0 {
            return Ok(action);
        }
        time::sleep(TICK).await;
    }
}

pub fn run(args: &[&str]) -> Result<()> {
    let (microphone, args) = match args {
        ["--session-microphone", rest @ ..] => (Some(MicPanel::default()), rest),
        _ => (None, args),
    };
    let bind = match args {
        [] => None,
        [bind] => Some(*bind),
        _ => return Err("无效的共享命令。请参阅 quietdesk --help。".into()),
    };
    let address: SocketAddr = bind.unwrap_or("0.0.0.0:9999").parse()?;
    let wayland = std::env::var_os("XDG_SESSION_TYPE").is_some_and(|value| value == "wayland")
        || std::env::var_os("WAYLAND_DISPLAY").is_some();
    let login = Login::open(wayland)?;
    let portal = wayland.then(|| Arc::new(Portal::open()));
    let source = if let Some(portal) = &portal {
        if let Some(error) = portal.status() {
            return Err(error.into());
        }
        Source::Wayland(portal.clone())
    } else {
        let source = Source::X11(Screen::open()?);
        source.size()?;
        source
    };
    let panel = Panel::open(wayland)?;
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?
        .block_on(share(
            address,
            &panel,
            source,
            portal.as_ref(),
            microphone,
            || login.status(),
        ))
}

/// Handshakes run side by side so a connection that never speaks cannot hold up a real viewer.
async fn authenticated_connection(
    listener: &TcpListener,
    acceptor: &Arc<tls::Acceptor>,
) -> Result<(tls::SecureStream, SocketAddr)> {
    let mut handshakes = JoinSet::new();
    loop {
        tokio::select! {
            accepted = listener.accept(), if handshakes.len() < PENDING_HANDSHAKES => {
                let (tcp, address) = accepted?;
                let acceptor = acceptor.clone();
                handshakes.spawn(async move {
                    let stream = time::timeout(UNPAIRED_TIMEOUT, acceptor.accept(tcp)).await;
                    stream.ok().and_then(|stream| stream.ok()).map(|stream| (stream, address))
                });
            }
            Some(finished) = handshakes.join_next() => {
                if let Ok(Some(connection)) = finished {
                    return Ok(connection);
                }
            }
        }
    }
}

/// Closes connections that arrive while the single viewer slot is taken, so they fail at once
/// instead of waiting in the backlog until the session ends.
async fn refuse_connections(listener: &TcpListener) {
    loop {
        if listener.accept().await.is_err() {
            time::sleep(CHECK_SESSION).await;
        }
    }
}

async fn share(
    address: SocketAddr,
    panel: &Panel,
    source: Source,
    portal: Option<&Arc<Portal>>,
    microphone: Option<MicPanel>,
    status: impl Fn() -> Option<DesktopWait>,
) -> Result<()> {
    if action(panel, &status).await? != 1 || status().is_some() {
        return Ok(());
    }
    let key = PairingKey::generate()?;
    let listener = TcpListener::bind(address).await?;
    let acceptor = Arc::new(tls::Acceptor::new(&key)?);
    let waiting = format!(
        "端口 {}\n配对码（停止共享前有效）\n{}",
        listener.local_addr()?.port(),
        key.code()
    );
    let mut source = Some(source);
    let mut notice = "";
    // The pairing code stays valid until the user stops sharing, so a viewer that lost its
    // connection can come back; every connection still needs a fresh local approval.
    loop {
        panel.show(1, &format!("{waiting}{notice}"), false);
        let (stream, viewer) = tokio::select! {
            biased;
            action = action(panel, &status) => { action?; return Ok(()); }
            result = authenticated_connection(&listener, &acceptor) => result?,
        };
        let source = match (source.take(), portal) {
            (Some(source), _) => source,
            (None, Some(portal)) => Source::Wayland(portal.clone()),
            (None, None) => Source::X11(Screen::open()?),
        };
        let again: Option<&str> = tokio::select! {
            biased;
            next = session(panel, stream, viewer, source, portal, microphone.clone(), &status) => next?,
            () = refuse_connections(&listener) => unreachable!("refusing connections never completes"),
        };
        let Some(next) = again else {
            return Ok(());
        };
        notice = next;
    }
}

const SESSION_ENDED: &str = "\n上一次连接已结束，主控端可用同一配对码重新连接。";
const VIEWER_LEFT: &str = "\n主控端在批准前已离开，可用同一配对码重新连接。";
const APPROVAL_EXPIRED: &str =
    "\n上一次请求 60 秒内未批准，已自动拒绝。主控端可用同一配对码重新连接。";

/// Resolves once the peer closed its side of a connection nobody reads from yet.
async fn viewer_left(stream: &tls::SecureStream) {
    loop {
        match stream.get_ref().ready(Interest::READABLE).await {
            Ok(ready) if !ready.is_read_closed() => time::sleep(CHECK_SESSION).await,
            _ => return,
        }
    }
}

/// Serves one viewer. Returns the notice to show while waiting for the next connection, or
/// `None` once sharing should stop.
async fn session(
    panel: &Panel,
    stream: tls::SecureStream,
    viewer: SocketAddr,
    source: Source,
    portal: Option<&Arc<Portal>>,
    microphone: Option<MicPanel>,
    status: &impl Fn() -> Option<DesktopWait>,
) -> Result<Option<&'static str>> {
    let report = crate::telemetry::begin(None, Role::Host, Entry::Incoming).await;
    let can_control = match &source {
        Source::X11(screen) => screen.supports_control(),
        Source::Wayland(portal) => portal.supports_control(),
    };
    panel.show(
        2,
        &format!("已通过配对的主控端 {} 请求观看此桌面。", viewer.ip()),
        can_control,
    );
    // A viewer that gives up, or a request nobody answers, only ends this request.
    let decision = tokio::select! {
        biased;
        decision = action(panel, status) => decision?,
        () = viewer_left(&stream) => {
            report.finish(Reason::Remote).await;
            return Ok(Some(VIEWER_LEFT));
        }
        () = time::sleep(Duration::from_secs(60)) => {
            report.finish(Reason::Permission).await;
            return Ok(Some(APPROVAL_EXPIRED));
        }
    };
    let allow_control = match decision {
        2 => false,
        3 if can_control => true,
        _ => {
            report.finish(Reason::Permission).await;
            return Ok(None);
        }
    };
    if status().is_some() {
        return Err("当前本地图形会话已不可用".into());
    }

    let allow_control = if let Some(portal) = portal {
        panel.show(
            6,
            "请在系统对话框中选择共享内容。关闭此面板即可取消。",
            false,
        );
        portal.start(allow_control);
        let ready = time::timeout(Duration::from_secs(90), async {
            loop {
                if panel.poll() == 5 || status().is_some() {
                    return Ok::<_, Box<dyn std::error::Error>>(false);
                }
                if let Some(error) = portal.status() {
                    return Err(error.into());
                }
                if source.size().is_ok() {
                    return Ok(true);
                }
                time::sleep(TICK).await;
            }
        })
        .await
        .map_err(|_| "选择屏幕或启动 PipeWire 超时")??;
        if !ready {
            report.finish(Reason::Local).await;
            return Ok(None);
        }
        portal.input_enabled()
    } else {
        allow_control
    };
    let monitor_source = match portal {
        Some(portal) => Source::Wayland(portal.clone()),
        None => Source::X11(Screen::open()?),
    };
    let mut size = monitor_source.size()?;
    let (peer, incoming) = peer::spawn(stream, peer::PeerConfig::default());
    let retiring_peer = peer.clone();
    let (commands, command_queue) = mpsc::unbounded_channel();
    let (desktop, desktop_status) = watch::channel(None);
    let input_allowed = Arc::new(AtomicBool::new(allow_control));
    let name = if portal.is_some() {
        "QuietDesk Wayland"
    } else {
        "QuietDesk X11"
    }
    .into();
    let mut platform = Platform::new(source, desktop_status, input_allowed.clone());
    platform.microphone = microphone.clone().map(Microphone::receiver);
    let options = HostOptions {
        name,
        device_id: None,
        allow_control,
        clipboard: portal.is_none(),
        preferred: StreamSettings::new(1280, 15, 3),
        limit: StreamSettings::new(1920, 30, 8),
        modifiers: Default::default(),
        preferred_display: None,
    };
    let detail = format!(
        "主控端地址：{}。关闭或最小化此面板会停止共享。",
        viewer.ip()
    );
    panel.show(if allow_control { 4 } else { 3 }, &detail, false);
    let monitor = async {
        let mut next_check = time::Instant::now();
        let mut last_mic = (0, MicStatus::Unavailable);
        loop {
            match panel.poll() {
                action @ (6 | 7) => {
                    if let Some(microphone) = &microphone {
                        microphone.lock().unwrap().action = Some((
                            last_mic.0,
                            if action == 6 {
                                MicAction::Accept
                            } else {
                                MicAction::Stop
                            },
                        ));
                    }
                }
                4 => {
                    input_allowed.store(false, Ordering::Release);
                    let _ = commands.send(HostCommand::AllowControl(false));
                }
                5 => {
                    input_allowed.store(false, Ordering::Release);
                    let _ = commands.send(HostCommand::End);
                    break;
                }
                _ => {}
            }
            if let Some(microphone) = &microphone {
                let state = {
                    let mic = microphone.lock().unwrap();
                    (mic.id, mic.status)
                };
                if state != last_mic {
                    panel.microphone(state.1);
                    last_mic = state;
                }
            }
            let portal_failure = portal.and_then(|portal| portal.status());
            if portal_failure.is_some() || time::Instant::now() >= next_check {
                let mut wait = status();
                if let Some(error) = portal_failure {
                    eprintln!("QuietDesk: {error}");
                    wait = wait.or(Some(DesktopWait::Unavailable));
                }
                if wait.is_none() {
                    match monitor_source.size() {
                        Ok(current) if current != size => {
                            if portal.is_some() {
                                wait = Some(DesktopWait::Unavailable);
                            } else {
                                size = current;
                                let _ = commands.send(HostCommand::RefreshDisplays);
                            }
                        }
                        Ok(_) => {}
                        Err(_) => wait = Some(DesktopWait::Unavailable),
                    }
                }
                if wait.is_some() {
                    input_allowed.store(false, Ordering::Release);
                    let _ = desktop.send(wait);
                    if let Some(portal) = portal {
                        portal.cancel();
                    }
                    break;
                }
                next_check = time::Instant::now() + CHECK_SESSION;
            }
            time::sleep(TICK).await;
        }
        std::future::pending::<()>().await;
    };
    let connections = HostConnections {
        report: report.select(Control::Direct),
        ..Default::default()
    };
    let reason = tokio::select! {
        biased;
        () = monitor => unreachable!("monitor remains alive while the host cleans up"),
        reason = host::run_with_auxiliary(peer, incoming, &mut platform, options, command_queue, |event| {
            if event == HostEvent::ControlPermission(false) { panel.show(3, &detail, false); }
        }, connections) => reason,
    };
    drop(platform);
    panel.microphone(MicStatus::Unavailable);
    if let Some(portal) = portal {
        portal.cancel();
    }
    // This short-lived runtime must give the shared peer time to send its termination notice.
    if time::timeout(Duration::from_millis(250), retiring_peer.finished())
        .await
        .is_err()
    {
        retiring_peer.abort();
    }
    let outcome = if matches!(&reason, quietdesk_core::error::DeskError::Network(text) if text == quietdesk_core::messages::HOST_ENDED_REASON)
    {
        Reason::Local
    } else {
        Reason::error(&reason)
    };
    report.finish(outcome).await;
    eprintln!("QuietDesk 共享会话已结束：{reason}");
    if panel.poll() == 5 || status().is_some() {
        return Ok(None);
    }
    // A portal session cannot be reused once cancelled, so Wayland sharing still ends here.
    if portal.is_some() {
        panel.show(5, "连接已结束。请重新打开面板开始共享。", false);
        let _ = action(panel, status).await;
        return Ok(None);
    }
    Ok(Some(SESSION_ENDED))
}
