pub(crate) mod access;
pub(crate) mod attended;
pub(crate) mod files;
use attended::{Attended, Decision, Phase};
use quietdesk_core::account::AccountBridge;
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
    ffi::c_void,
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

pub(super) const DEFAULT_BIND: &str = "0.0.0.0:5908";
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

async fn action(ui: &Attended, status: &impl Fn() -> Option<DesktopWait>) -> Result<Decision> {
    let mut check = time::Instant::now();
    loop {
        if time::Instant::now() >= check {
            if status().is_some() {
                return Err("当前本地图形会话已不可用".into());
            }
            check = time::Instant::now() + CHECK_SESSION;
        }
        if let Some(signal) = ui.poll() {
            return Ok(signal);
        }
        time::sleep(TICK).await;
    }
}

pub fn run(args: &[&str]) -> Result<()> {
    let (mic, args) = match args {
        ["--session-microphone", rest @ ..] => (true, rest),
        _ => (false, args),
    };
    let bind = match args {
        [] => None,
        [address] => Some(address.parse::<SocketAddr>()?),
        _ => return Err("无效的共享命令。请参阅 quietdesk --help。".into()),
    };
    crate::workspace::open(Some((bind, mic)))
}

async fn run_attended(ui: &Attended, account: Option<Arc<dyn AccountBridge>>) -> Result<()> {
    let (address, wayland, microphone) = {
        let state = ui.read();
        (
            state.bind,
            state.wayland,
            state.session_mic.then(MicPanel::default),
        )
    };
    if ui.poll() == Some(Decision::Stop) {
        return Ok(());
    }
    let login = Login::open(wayland)?;
    if login.status().is_some() {
        return Err("当前本地图形会话已不可用".into());
    }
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
    share(
        address,
        ui,
        source,
        portal.as_ref(),
        microphone,
        || login.status(),
        account,
    )
    .await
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
    ui: &Attended,
    source: Source,
    portal: Option<&Arc<Portal>>,
    microphone: Option<MicPanel>,
    status: impl Fn() -> Option<DesktopWait>,
    account: Option<Arc<dyn AccountBridge>>,
) -> Result<()> {
    let key = PairingKey::generate()?;
    let listener = TcpListener::bind(address).await?;
    let acceptor = Arc::new(tls::Acceptor::new_with_files(
        &key,
        ui.read().files.open.clone(),
    )?);
    let presence = ui.read().access.as_ref().map(|a| a.advertise(address));
    let result = async {
        let mut source = Some(source);
        let mut notice = "";
        let mut switched = None;
        loop {
            let control = match &source {
                Some(Source::X11(screen)) => screen.supports_control(),
                Some(Source::Wayland(portal)) => portal.supports_control(),
                None => ui.read().control,
            };
            let accepted = if let Some(link) = switched.take() {
                link
            } else {
                ui.listening(&key, notice);
                let Some(link) = access::accept(&listener, &acceptor, ui, &key, control, &status).await?
                else { return Ok(()) };
                link
            };
            let source = match (source.take(), portal) {
                (Some(source), _) => source,
                (None, Some(portal)) => Source::Wayland(portal.clone()),
                (None, None) => Source::X11(Screen::open()?),
            };
            let (retiring, retired) = tokio::sync::oneshot::channel();
            let next = session(ui, accepted, source, portal, microphone.clone(), (&status, account.clone()), retiring);
            tokio::pin!(next);
            let again = tokio::select! {
                biased;
                next = &mut next => next?,
                // Leave a new relay connection queued while the old peer
                // retires. The background handler rejects desktop sockets.
                _ = retired => next.await?,
                () = access::background(&listener,&acceptor,ui) => unreachable!("background listener never completes"),
            };
            match again {
                Next::Stop => return Ok(()),
                Next::Listen(message) => notice = message,
                Next::Switch(visit) => {
                    switched = visit.resume(&listener, ui, &status).await;
                    if switched.is_none() {
                        if let Some(portal) = portal { portal.cancel(); return Ok(()) }
                        if ui.poll() == Some(Decision::Stop) || status().is_some() { return Ok(()) }
                        notice = SESSION_ENDED;
                    }
                }
            }
        }
    }
    .await;
    ui.files().close();
    if let Some(presence) = presence {
        presence.finish().await;
    }
    result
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

enum Next {
    Stop,
    Listen(&'static str),
    Switch(Box<access::Visit>),
}

/// Serve one viewer and distinguish a pending relay change from a new visit.
async fn session(
    ui: &Attended,
    accepted: access::Accepted,
    source: Source,
    portal: Option<&Arc<Portal>>,
    microphone: Option<MicPanel>,
    env: (
        &impl Fn() -> Option<DesktopWait>,
        Option<Arc<dyn AccountBridge>>,
    ),
    retiring: tokio::sync::oneshot::Sender<()>,
) -> Result<Next> {
    let (status, account) = env;
    let access::Accepted {
        stream,
        address: viewer,
        mut visit,
    } = accepted;
    let transport = if visit.as_ref().is_some_and(|v| v.relay) {
        Control::Relay
    } else {
        Control::Direct
    };
    let report = crate::telemetry::begin(account, Role::Host, Entry::Incoming).await;
    let can_control = match &source {
        Source::X11(screen) => screen.supports_control(),
        Source::Wayland(portal) => portal.supports_control(),
    };
    let resumed = visit.as_ref().is_some_and(|v| v.resumed());
    let decision = if let Some(visit) = &mut visit {
        if !visit.begin().await {
            return Ok(Next::Listen(SESSION_ENDED));
        }
        if !resumed && !ui.admitted(viewer, visit.label()) {
            report.finish(Reason::Local).await;
            return Ok(Next::Stop);
        }
        visit.decision
    } else {
        ui.request(viewer, can_control);
        // A viewer that gives up, or a request nobody answers, only ends this request.
        tokio::select! {
            biased;
            decision = action(ui, status) => decision?,
            () = viewer_left(&stream) => {
                report.finish(Reason::Remote).await;
                return Ok(Next::Listen(VIEWER_LEFT));
            }
            () = time::sleep(Duration::from_secs(60)) => {
                report.finish(Reason::Permission).await;
                return Ok(Next::Listen(APPROVAL_EXPIRED));
            }
        }
    };
    let allow_control = match decision {
        Decision::View => false,
        Decision::Control => can_control && ui.read().control,
        Decision::Deny => {
            report.finish(Reason::Permission).await;
            return Ok(Next::Listen("已拒绝本次来访。"));
        }
        _ => {
            report.finish(Reason::Permission).await;
            return Ok(Next::Stop);
        }
    };
    if status().is_some() {
        return Err("当前本地图形会话已不可用".into());
    }

    let allow_control = if let Some(portal) = portal {
        ui.phase(Phase::Portal);
        if !resumed {
            portal.start(allow_control);
        }
        let ready = time::timeout(Duration::from_secs(90), async {
            loop {
                if ui.poll() == Some(Decision::Stop)
                    || status().is_some()
                    || visit.as_ref().is_some_and(|v| !v.valid())
                {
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
            return Ok(Next::Stop);
        }
        allow_control && ui.read().control && portal.input_enabled()
    } else {
        allow_control
    };
    let monitor_source = match portal {
        Some(portal) => Source::Wayland(portal.clone()),
        None => Source::X11(Screen::open()?),
    };
    let mut size = monitor_source.size()?;
    let datagram = if transport == Control::Direct {
        stream.get_ref().local_addr().ok()
    } else {
        None
    };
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
    platform.attended = ui.bind_tools(commands.clone());
    let options = HostOptions {
        name,
        device_id: None,
        allow_control,
        clipboard: portal.is_none(),
        preferred: ui.read().quality,
        limit: StreamSettings::new(1920, 30, 8),
        modifiers: Default::default(),
        preferred_display: None,
    };
    ui.phase(if allow_control {
        Phase::Controlling
    } else {
        Phase::Viewing
    });
    let mut local_end = false;
    let monitor = async {
        let mut next_check = time::Instant::now();
        let mut last_mic = (0, MicStatus::Unavailable);
        loop {
            if visit.as_ref().is_some_and(|v| !v.valid()) {
                local_end = true;
                input_allowed.store(false, Ordering::Release);
                let _ = commands.send(HostCommand::End);
                break;
            }
            match ui.poll() {
                Some(Decision::Withdraw) => {
                    local_end = true;
                    input_allowed.store(false, Ordering::Release);
                    let _ = commands.send(HostCommand::AllowControl(false));
                }
                Some(Decision::Stop | Decision::Disconnect) => {
                    local_end = true;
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
                    ui.microphone(Some(microphone.clone()), state.0, state.1);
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
                    local_end = true;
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
        report: report.select(transport),
        datagram,
        ..Default::default()
    };
    let reason = tokio::select! {
        biased;
        () = monitor => unreachable!("monitor remains alive while the host cleans up"),
        reason = host::run_with_auxiliary(peer, incoming, &mut platform, options, command_queue, |event| {
            if event == HostEvent::ControlPermission(false) { ui.phase(Phase::Viewing); }
            if let HostEvent::Tool(event)=event {ui.observe_tools(&event)}
        }, connections) => reason,
    };
    let _ = retiring.send(());
    drop(platform);
    ui.microphone(None, 0, MicStatus::Unavailable);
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
    let signal = ui.poll();
    if !local_end
        && signal.is_none()
        && status().is_none()
        && matches!(&reason, quietdesk_core::error::DeskError::Network(text) if text != quietdesk_core::messages::HOST_ENDED_REASON)
        && let Some(visit) = visit.filter(|v| v.relay && v.valid())
    {
        return Ok(Next::Switch(Box::new(visit)));
    }
    // A portal session cannot be reused once cancelled.
    if let Some(portal) = portal {
        portal.cancel();
        return Ok(Next::Stop);
    }
    if signal == Some(Decision::Stop) || status().is_some() {
        return Ok(Next::Stop);
    }
    Ok(Next::Listen(SESSION_ENDED))
}
