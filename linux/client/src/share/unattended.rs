//! Unattended X11 sharing: a system service that follows the screen of the first seat, from the
//! login screen into a user's desktop, and admits devices of its own account that know the
//! six-digit unattended password.

use super::{
    DEFAULT_BIND,
    native::*,
    platform::{Platform, Screen, Source},
};
use crate::{Result, account::Bridge};
use quietdesk_core::{
    PairingKey,
    account::{AccountBridge, AccountCredential, ExchangeDecision, ExchangeMode},
    account_exchange::{self, HostExchangeResult, UnattendedAnswer},
    connection_report::{Control, Entry, Reason, Role},
    host::{self, HostCommand, HostConnections, HostOptions},
    messages::{DesktopWait, StreamSettings},
    pairing_approval::{self, Incoming},
    peer,
    tls::{self, ChannelRole, CredentialScope},
    unattended_password::{self, Attempts, Policy},
};
use serde::Deserialize;
use serde_json::json;
use std::{
    collections::{HashMap, VecDeque},
    ffi::{CStr, CString, c_char},
    fs,
    io::{IsTerminal, Write},
    net::{IpAddr, SocketAddr, UdpSocket},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    process::Command,
    sync::{Arc, Mutex, atomic::AtomicBool},
    time::{Duration, Instant},
};
use tokio::{
    net::{TcpListener, TcpStream},
    sync::{mpsc, watch},
    task::JoinSet,
    time,
};
use uuid::Uuid;

const SERVICE: &str = "quietdesk-unattended.service";
const GDM_CONFIGURATION: &str = "/etc/gdm3/custom.conf";
const PINNED_DISPLAY: &str = "QUIETDESK_UNATTENDED_DISPLAY";
const CHECK_SEAT: Duration = Duration::from_millis(250);
const SEAT_TIMEOUT: Duration = Duration::from_secs(10);
const STARTUP_CHECK: Duration = Duration::from_secs(1);
const CHECK_ACCOUNT: Duration = Duration::from_secs(2);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(30);
const PENDING_CONNECTIONS: usize = 16;
const MAX_GRANT_MS: u64 = 12 * 60 * 60 * 1000;

pub const USAGE: &str = "\
  sudo quietdesk unattended account login USERNAME
  sudo quietdesk unattended account status
  sudo quietdesk unattended account telemetry [status|on https://desk.xiaok.eu.org|off]
  sudo quietdesk unattended account telemetry connections [status|on https://desk.xiaok.eu.org|off]
  sudo quietdesk unattended account logout
  sudo quietdesk unattended enable [--x11] [IP:PORT]
  sudo quietdesk unattended password
  sudo quietdesk unattended status
  sudo quietdesk unattended disable

Unattended sharing signs this computer in to your account as a system service. It starts at
boot, follows the login screen and the signed-in X11 desktop, and lets your other devices view
and control it with the six-digit password given to enable, without approval on this computer.";

fn directory() -> PathBuf {
    std::env::var_os("QUIETDESK_UNATTENDED_DIR")
        .map_or_else(|| "/var/lib/quietdesk/unattended".into(), PathBuf::from)
}

fn stored_bind(directory: &Path) -> Result<SocketAddr> {
    let bind = fs::read_to_string(directory.join("bind")).unwrap_or_else(|_| DEFAULT_BIND.into());
    Ok(bind.trim().parse()?)
}

fn stored_policy(directory: &Path) -> Option<Policy> {
    serde_json::from_slice(&fs::read(directory.join("password.json")).ok()?).ok()
}

fn host_name() -> String {
    fs::read_to_string("/proc/sys/kernel/hostname")
        .ok()
        .map(|name| name.trim().to_owned())
        .filter(|name| !name.is_empty())
        .unwrap_or_else(|| "QuietDesk Linux".into())
}

fn open_account(directory: &Path) -> Result<Bridge> {
    // The account offers a device to viewers only when it says it can host an account exchange.
    let bridge = Bridge::open_at(directory.join("account"), &host_name(), &["host", "qdax1"])?;
    // The bridge holds the account lock. Handle a legacy verifier before any
    // new sign-in can give an unrelated identity the same account UUID.
    if let Some(policy) = stored_policy(directory)
        && policy.account.parse::<Uuid>().is_ok()
    {
        let state = AccountState::read(&bridge)?;
        migrate_policy(directory, policy, &state)?;
    }
    Ok(bridge)
}

fn migrate_policy(directory: &Path, mut policy: Policy, state: &AccountState) -> Result<()> {
    let previous = directory.join(format!("password-pre-official-{}.json", Uuid::new_v4()));
    fs::rename(directory.join("password.json"), previous)?;
    if let Some(owner) = state.account.as_ref()
        && matches!(state.phase.as_str(), "loggedIn" | "suspended")
        && owner.id == policy.account
        && let Some(scope) = state.scope()
    {
        policy.account = scope;
        write_policy(directory, &policy)?;
    } else {
        eprintln!(
            "已隔离原无人值守密码。登录官方账号后，请运行 sudo quietdesk unattended password 重新设置。"
        );
    }
    Ok(())
}

#[derive(Deserialize)]
struct AccountServer {
    url: String,
}

#[derive(Deserialize)]
struct AccountDevice {
    uuid: Uuid,
}

#[derive(Deserialize)]
struct AccountState {
    phase: String,
    server: AccountServer,
    device: AccountDevice,
    account: Option<AccountOwner>,
    #[serde(default)]
    revoked: Vec<Uuid>,
}

#[derive(Deserialize)]
struct AccountOwner {
    id: String,
    username: String,
}

impl AccountState {
    fn read(bridge: &Bridge) -> Result<Self> {
        Ok(serde_json::from_value(
            bridge.request("account.state", json!({}))?,
        )?)
    }

    fn scope(&self) -> Option<String> {
        let id = self.account.as_ref()?.id.parse::<Uuid>().ok()?;
        let origin = quietdesk_core::account::OFFICIAL_ORIGIN;
        (quietdesk_core::account::official_origin(&self.server.url)
            && !id.is_nil()
            && !self.device.uuid.is_nil())
        .then(|| format!("{origin}/{id}/{}", self.device.uuid))
    }

    fn active_scope(&self) -> Option<String> {
        if self.phase == "loggedIn" {
            self.scope()
        } else {
            None
        }
    }
}

struct Grant {
    key: PairingKey,
    peer: Uuid,
    deadline: Instant,
}

/// What the service shares with its connection handlers.
struct Host {
    bridge: Arc<Bridge>,
    /// The password of the signed-in account; `None` while signed out or without one.
    policy: Mutex<Option<Policy>>,
    grants: Mutex<HashMap<Uuid, Grant>>,
    attempts: Mutex<Attempts>,
    sources: Mutex<HashMap<IpAddr, VecDeque<Instant>>>,
}

impl Host {
    fn live(&self, grant: Uuid) -> bool {
        self.grants
            .lock()
            .unwrap()
            .get(&grant)
            .is_some_and(|grant| grant.deadline > Instant::now())
    }

    /// At most three exchanges per source in ten seconds.
    fn admit(&self, source: IpAddr) -> bool {
        let now = Instant::now();
        let mut sources = self.sources.lock().unwrap();
        sources.retain(|_, attempts| {
            attempts.retain(|time| now.duration_since(*time) < Duration::from_secs(10));
            !attempts.is_empty()
        });
        if sources.len() >= 128 && !sources.contains_key(&source) {
            return false;
        }
        let attempts = sources.entry(source).or_default();
        if attempts.len() >= 3 {
            return false;
        }
        attempts.push_back(now);
        true
    }

    async fn decide(self: &Arc<Self>, decision: ExchangeDecision) -> UnattendedAnswer {
        let peer = decision.peer.device.uuid;
        let policy = self.policy.lock().unwrap().clone();
        let (Some(policy), Some(ms), ExchangeMode::Account, CredentialScope::Full, true) = (
            policy,
            decision
                .expires_in_ms
                .filter(|ms| (1..=MAX_GRANT_MS).contains(ms)),
            decision.mode,
            decision.scope,
            decision.peer.same_account,
        ) else {
            return UnattendedAnswer::Deny;
        };
        let granted = Instant::now();
        let Some(pin) = decision.unattended_pin else {
            eprintln!(
                "QuietDesk 无人值守：{} 的客户端不支持输入无人值守密码，已拒绝",
                decision.peer.device.name
            );
            return UnattendedAnswer::Deny;
        };
        let host = self.clone();
        let verdict = tokio::task::spawn_blocking(move || {
            host.attempts
                .lock()
                .unwrap()
                .verify(&pin, peer, &policy, Instant::now())
        })
        .await;
        match verdict {
            Ok(None) => {}
            Ok(Some(reason)) => {
                if reason != unattended_password::PIN_REQUIRED {
                    eprintln!(
                        "QuietDesk 无人值守：{} 的无人值守密码未通过（{reason}）",
                        decision.peer.device.name
                    );
                }
                return UnattendedAnswer::Reject(reason);
            }
            Err(_) => return UnattendedAnswer::Deny,
        }
        let Ok(key) = PairingKey::generate() else {
            return UnattendedAnswer::Deny;
        };
        let id = Uuid::new_v4();
        // The password stands in for the confirmation an attended host would ask for.
        self.grants.lock().unwrap().insert(
            id,
            Grant {
                key: key.clone(),
                peer,
                deadline: granted + Duration::from_millis(ms),
            },
        );
        UnattendedAnswer::Allow(AccountCredential {
            id,
            key,
            scope: CredentialScope::Full,
            exp: decision.exp,
            persistent: false,
        })
    }

    /// Runs the account exchange with a viewer; a grant is kept only if the viewer was told of it.
    async fn exchange(self: Arc<Self>, tcp: TcpStream, source: IpAddr) {
        if !self.admit(source) {
            return;
        }
        let issued = Mutex::new(None);
        let result =
            account_exchange::serve_unattended(tcp, self.bridge.as_ref(), |decision| async {
                let answer = self.decide(decision).await;
                if let UnattendedAnswer::Allow(credential) = &answer {
                    *issued.lock().unwrap() = Some(credential.id);
                }
                answer
            })
            .await;
        if !matches!(result, Ok(HostExchangeResult::Approved))
            && let Some(id) = issued.into_inner().unwrap()
        {
            self.grants.lock().unwrap().remove(&id);
        }
    }

    /// A viewer's control connection under a grant from an earlier exchange.
    async fn control(self: Arc<Self>, tcp: TcpStream, id: Uuid) -> Option<tls::SecureStream> {
        let key = {
            let grants = self.grants.lock().unwrap();
            let grant = grants
                .get(&id)
                .filter(|grant| grant.deadline > Instant::now())?;
            grant.key.clone()
        };
        let acceptor = tls::Acceptor::new_trusted_scoped(id, &key, CredentialScope::Full).ok()?;
        match acceptor.accept_channel(tcp).await.ok()? {
            (ChannelRole::Control, stream) if self.live(id) => Some(stream),
            _ => None,
        }
    }

    /// Keeps the account's view of this host current, and drops grants the account no longer backs.
    async fn follow_account(self: Arc<Self>, directory: PathBuf, bound: SocketAddr) {
        let mut announced = None;
        let mut owner = None;
        loop {
            let state = AccountState::read(&self.bridge).ok();
            let current = state.as_ref().and_then(AccountState::active_scope);
            let policy = stored_policy(&directory)
                .filter(|policy| Some(&policy.account) == current.as_ref());
            {
                let mut grants = self.grants.lock().unwrap();
                if current != owner || policy.is_none() {
                    grants.clear();
                }
                let now = Instant::now();
                let revoked = state.map(|state| state.revoked).unwrap_or_default();
                grants.retain(|_, grant| grant.deadline > now && !revoked.contains(&grant.peer));
            }
            if current != owner {
                match &current {
                    Some(_) if policy.is_some() => {
                        eprintln!("QuietDesk 无人值守：账号已登录，本机可被同账号设备连接")
                    }
                    Some(_) => eprintln!("QuietDesk 无人值守：账号已登录，但尚未设置无人值守密码"),
                    None => eprintln!(
                        "QuietDesk 无人值守：未登录账号。请运行 sudo quietdesk unattended account login 用户名"
                    ),
                }
                owner = current;
            }
            let sharing = policy.is_some();
            *self.policy.lock().unwrap() = policy;
            let status = (
                sharing,
                match bound.ip() {
                    _ if !sharing => Vec::new(),
                    ip if ip.is_unspecified() => addresses(),
                    // The service answers on this address only.
                    ip => vec![ip.to_canonical().to_string()],
                },
            );
            if announced.as_ref() != Some(&status) {
                let sent = self.bridge.request(
                    "account.host.set",
                    json!({"sharing": status.0, "port": bound.port(), "udp": false, "lan": status.1}),
                );
                announced = sent.is_ok().then_some(status);
            }
            time::sleep(CHECK_ACCOUNT).await;
        }
    }
}

/// The addresses other devices on this network reach this computer by.
fn addresses() -> Vec<String> {
    // Connecting a datagram socket only selects a route; nothing is sent.
    ["192.0.2.1:9", "[2001:db8::1]:9"]
        .into_iter()
        .filter_map(|probe| {
            let probe: SocketAddr = probe.parse().ok()?;
            let socket = UdpSocket::bind(if probe.is_ipv4() {
                "0.0.0.0:0"
            } else {
                "[::]:0"
            })
            .ok()?;
            socket.connect(probe).ok()?;
            let ip = socket.local_addr().ok()?.ip();
            (!ip.is_loopback() && !ip.is_unspecified()).then(|| ip.to_string())
        })
        .collect()
}

fn display_name(value: &str) -> Option<&str> {
    let digits = value.strip_prefix(':')?;
    let (number, screen) = digits.split_once('.').unwrap_or((digits, "0"));
    let numeric = |text: &str| !text.is_empty() && text.bytes().all(|byte| byte.is_ascii_digit());
    (numeric(number) && numeric(screen)).then(|| &value[..=number.len()])
}

#[derive(Clone, Debug, Default, PartialEq)]
struct Process {
    /// Belongs to the login session shown on the seat.
    in_session: bool,
    /// Runs as the user of that session.
    owned: bool,
    display: Option<String>,
    authority: Option<String>,
    /// The cookie file of an X server, with the display its command line names.
    server: Option<(Option<String>, String)>,
}

fn process(in_session: bool, owned: bool, environment: &[u8], arguments: &[u8]) -> Process {
    let variable = |name: &str| {
        environment
            .split(|byte| *byte == 0)
            .filter_map(|entry| std::str::from_utf8(entry).ok())
            .find_map(|entry| entry.strip_prefix(name)?.strip_prefix('='))
            .filter(|value| !value.is_empty())
    };
    let arguments: Vec<&str> = arguments
        .split(|byte| *byte == 0)
        .filter_map(|argument| std::str::from_utf8(argument).ok())
        .collect();
    let program = arguments
        .first()
        .map_or("", |path| path.rsplit('/').next().unwrap_or(""));
    let server = matches!(program, "Xorg" | "X" | "Xorg.bin" | "Xorg.wrap")
        .then(|| {
            let cookie = arguments
                .iter()
                .position(|argument| *argument == "-auth")
                .and_then(|index| arguments.get(index + 1))?;
            let display = arguments
                .iter()
                .skip(1)
                .find_map(|argument| display_name(argument));
            Some((display.map(str::to_owned), (*cookie).to_owned()))
        })
        .flatten();
    Process {
        in_session,
        owned,
        display: variable("DISPLAY")
            .and_then(display_name)
            .map(str::to_owned),
        authority: variable("XAUTHORITY").map(str::to_owned),
        server,
    }
}

/// The display of a session and the cookie file that opens it. logind does not always record
/// the display, so the session's own processes are the fallback.
fn locate(registered: Option<&str>, processes: &[Process]) -> Option<(String, Option<String>)> {
    let display = registered
        .and_then(display_name)
        .map(str::to_owned)
        .or_else(|| {
            let most_common = |belongs: fn(&Process) -> bool| {
                let mut counts = HashMap::<&str, usize>::new();
                for process in processes.iter().filter(|process| belongs(process)) {
                    if let Some(display) = &process.display {
                        *counts.entry(display).or_default() += 1;
                    }
                }
                counts
                    .into_iter()
                    .max_by_key(|(display, count)| (*count, std::cmp::Reverse(*display)))
                    .map(|(display, _)| display.to_owned())
            };
            most_common(|process| process.in_session)
                .or_else(|| most_common(|process| process.owned))
        })?;
    // The server's own cookie file is authoritative; a client's XAUTHORITY is the fallback.
    let server = processes.iter().find_map(|process| {
        let (named, cookie) = process.server.as_ref()?;
        (named.as_deref() == Some(&display) || (named.is_none() && process.in_session))
            .then(|| cookie.clone())
    });
    let client = |belongs: fn(&Process) -> bool| {
        processes
            .iter()
            .filter(|process| belongs(process) && process.display.as_deref() == Some(&display))
            .find_map(|process| process.authority.clone())
    };
    let authority = server
        .or_else(|| client(|process| process.in_session))
        .or_else(|| client(|process| process.owned));
    Some((display, authority))
}

#[derive(Debug, PartialEq)]
enum Seat {
    X11 {
        session: String,
        uid: u32,
        registered: Option<String>,
    },
    Empty,
    NotX11,
}

fn seat() -> Seat {
    if std::env::var_os(PINNED_DISPLAY).is_some() {
        return Seat::X11 {
            session: String::new(),
            uid: 0,
            registered: None,
        };
    }
    let mut session = [0 as c_char; 128];
    let mut display = [0 as c_char; 64];
    let mut uid = 0;
    let state = unsafe {
        qd_seat_session(
            session.as_mut_ptr(),
            session.len(),
            display.as_mut_ptr(),
            display.len(),
            &mut uid,
        )
    };
    let text = |buffer: &[c_char]| {
        unsafe { CStr::from_ptr(buffer.as_ptr()) }
            .to_string_lossy()
            .into_owned()
    };
    match state {
        0 => Seat::X11 {
            session: text(&session),
            uid,
            registered: Some(text(&display)).filter(|display| !display.is_empty()),
        },
        2 => Seat::NotX11,
        _ => Seat::Empty,
    }
}

fn processes(session: &str, uid: u32) -> Vec<Process> {
    let session = CString::new(session).unwrap_or_default();
    let Ok(entries) = fs::read_dir("/proc") else {
        return Vec::new();
    };
    entries
        .flatten()
        .filter_map(|entry| {
            let pid: i32 = entry.file_name().to_str()?.parse().ok()?;
            let path = entry.path();
            let owned = entry.metadata().ok()?.uid() == uid;
            let in_session = unsafe { qd_pid_in_session(pid, session.as_ptr()) } != 0;
            let trusted = owned || in_session || entry.metadata().ok()?.uid() == 0;
            // Any user can name a process Xorg, so only root's and the session's own count.
            let arguments = if trusted {
                fs::read(path.join("cmdline")).unwrap_or_default()
            } else {
                Vec::new()
            };
            let environment = if owned || in_session {
                fs::read(path.join("environ")).unwrap_or_default()
            } else {
                Vec::new()
            };
            let process = process(in_session, owned, &environment, &arguments);
            (process.display.is_some() || process.server.is_some()).then_some(process)
        })
        .collect()
}

/// Points new screen connections at the display on the seat and returns its session.
fn aim() -> std::result::Result<String, &'static str> {
    let (session, target) = match seat() {
        Seat::Empty => return Err("当前没有图形登录界面或桌面"),
        Seat::NotX11 => {
            return Err(
                "当前屏幕是 Wayland 会话。无人值守仅支持 X11，请运行 sudo quietdesk unattended enable --x11 后重启",
            );
        }
        Seat::X11 {
            session,
            uid,
            registered,
        } => {
            let target = match std::env::var(PINNED_DISPLAY) {
                Ok(pinned) => display_name(&pinned)
                    .map(|display| (display.to_owned(), std::env::var("XAUTHORITY").ok())),
                Err(_) => locate(registered.as_deref(), &processes(&session, uid)),
            };
            (session, target)
        }
    };
    let (display, authority) = target.ok_or("无法确定当前 X11 显示")?;
    let display = CString::new(display).map_err(|_| "无法确定当前 X11 显示")?;
    let authority =
        CString::new(authority.unwrap_or_default()).map_err(|_| "无法确定当前 X11 显示")?;
    unsafe { qd_screen_target(display.as_ptr(), authority.as_ptr()) };
    Ok(session)
}

fn shown_session() -> Option<String> {
    match seat() {
        Seat::X11 { session, .. } => Some(session),
        _ => None,
    }
}

async fn session(
    stream: tls::SecureStream,
    viewer: SocketAddr,
    host: &Host,
    grant: Uuid,
) -> Result<()> {
    let report =
        crate::telemetry::begin(Some(host.bridge.clone()), Role::Host, Entry::Unattended).await;
    // A login in progress briefly leaves the seat without a usable display.
    let deadline = time::Instant::now() + SEAT_TIMEOUT;
    let (shown, screen) = loop {
        match aim().and_then(|shown| {
            Screen::open()
                .map(|screen| (shown, screen))
                .map_err(|_| "无法连接当前 X11 显示")
        }) {
            Ok(ready) => break ready,
            Err(error) if time::Instant::now() >= deadline => return Err(error.into()),
            Err(_) => time::sleep(CHECK_SEAT).await,
        }
    };
    let allow_control = screen.supports_control();
    let source = Source::X11(screen);
    let monitor_source = Source::X11(Screen::open()?);
    let mut size = monitor_source.size()?;
    let datagram = stream.get_ref().local_addr().ok();
    let (peer, incoming) = peer::spawn(stream, peer::PeerConfig::default());
    let retiring_peer = peer.clone();
    let (commands, command_queue) = mpsc::unbounded_channel();
    let (desktop, desktop_status) = watch::channel(None);
    let mut platform = Platform::new(
        source,
        desktop_status,
        Arc::new(AtomicBool::new(allow_control)),
    );
    platform.clipboard = false;
    let options = HostOptions {
        name: host_name(),
        device_id: None,
        allow_control,
        clipboard: false,
        preferred: StreamSettings::new(1280, 15, 3),
        limit: StreamSettings::new(1920, 30, 8),
        modifiers: Default::default(),
        preferred_display: None,
    };
    eprintln!("QuietDesk 无人值守：{} 已连接", viewer.ip());
    let monitor = async {
        loop {
            time::sleep(CHECK_SEAT).await;
            // A login or logout moves the seat to another session, often on another display.
            let wait = if shown_session().as_ref() != Some(&shown) {
                // No ending notice: viewers treat one as final, and this one should reconnect.
                return DesktopWait::SessionChanged.message();
            } else if !host.live(grant) {
                return "此设备的连接授权已失效";
            } else {
                match monitor_source.size() {
                    Ok(current) if current != size => {
                        size = current;
                        let _ = commands.send(HostCommand::RefreshDisplays);
                        None
                    }
                    Ok(_) => None,
                    Err(_) => Some(DesktopWait::Unavailable),
                }
            };
            if wait.is_some() {
                let _ = desktop.send(wait);
                break;
            }
        }
        std::future::pending::<&str>().await
    };
    let connections = HostConnections {
        report: report.select(Control::Direct),
        datagram,
        ..Default::default()
    };
    let (reason, outcome) = tokio::select! {
        biased;
        reason = monitor => {
            retiring_peer.abort();
            (reason.to_owned(), if host.live(grant) { Reason::Unavailable } else { Reason::Permission })
        }
        reason = host::run_with_auxiliary(peer, incoming, &mut platform, options, command_queue, |_| {}, connections) => {
            (reason.to_string(), Reason::error(&reason))
        },
    };
    drop(platform);
    if time::timeout(Duration::from_millis(250), retiring_peer.finished())
        .await
        .is_err()
    {
        retiring_peer.abort();
    }
    report.finish(outcome).await;
    eprintln!("QuietDesk 无人值守：{} 的会话已结束：{reason}", viewer.ip());
    Ok(())
}

/// The next control connection a viewer opened under a grant. Exchanges are served along the way.
async fn granted_connection(
    listener: &TcpListener,
    host: &Arc<Host>,
) -> Result<(tls::SecureStream, SocketAddr, Uuid)> {
    let mut pending = JoinSet::new();
    loop {
        tokio::select! {
            accepted = listener.accept(), if pending.len() < PENDING_CONNECTIONS => {
                let (mut tcp, address) = accepted?;
                let host = host.clone();
                pending.spawn(async move {
                    time::timeout(HANDSHAKE_TIMEOUT, async {
                        match pairing_approval::classify(&mut tcp).await.ok()? {
                            Incoming::Exchange => {
                                host.exchange(tcp, address.ip()).await;
                                None
                            }
                            Incoming::Trusted(id) => {
                                host.control(tcp, id).await.map(|stream| (stream, address, id))
                            }
                            // There is no pairing code and nobody to approve a request.
                            Incoming::Legacy | Incoming::Approval => None,
                        }
                    })
                    .await
                    .ok()
                    .flatten()
                });
            }
            Some(finished) = pending.join_next() => {
                if let Ok(Some(connection)) = finished {
                    return Ok(connection);
                }
            }
        }
    }
}

fn serve() -> Result<()> {
    let directory = directory();
    let address = stored_bind(&directory)?;
    let bridge = open_account(&directory)?;
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?
        .block_on(async {
            let listener = TcpListener::bind(address).await?;
            let bound = listener.local_addr()?;
            eprintln!("QuietDesk 无人值守：正在监听 {}", listener.local_addr()?);
            let host = Arc::new(Host {
                bridge: Arc::new(bridge),
                policy: Mutex::default(),
                grants: Mutex::default(),
                attempts: Mutex::default(),
                sources: Mutex::default(),
            });
            let following = tokio::spawn(host.clone().follow_account(directory, bound));
            let served = async {
                loop {
                    let (stream, viewer, grant) = granted_connection(&listener, &host).await?;
                    tokio::select! {
                        biased;
                        result = session(stream, viewer, &host, grant) => {
                            if let Err(error) = result {
                                eprintln!("QuietDesk 无人值守：{error}");
                            }
                        }
                        () = super::refuse_connections(&listener) => unreachable!("refusing connections never completes"),
                    }
                }
            };
            tokio::select! {
                result = served => result,
                _ = following => Err("账号状态同步已停止".into()),
            }
        })
}

/// Reads the six-digit password without echoing it on a terminal.
fn read_pin() -> Result<String> {
    let stdin = std::io::stdin();
    let terminal = stdin.is_terminal();
    if terminal {
        eprint!("设置 6 位数字无人值守密码：");
        let _ = Command::new("stty").arg("-echo").status();
    }
    let pin = crate::secret(&mut stdin.lock(), 16);
    if terminal {
        let _ = Command::new("stty").arg("echo").status();
        eprintln!();
    }
    let pin = pin?;
    if !unattended_password::valid(&pin) {
        return Err("无人值守密码必须是 6 位数字".into());
    }
    Ok(pin)
}

/// Runs `action` on the service's account, which only one process can hold open.
fn with_account<T>(directory: &Path, action: impl FnOnce(&Bridge) -> Result<T>) -> Result<T> {
    let running = installed() && systemctl(&["--quiet", "is-active", SERVICE])?;
    if running {
        systemctl(&["stop", SERVICE])?;
    }
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(directory)?;
    let result = open_account(directory).and_then(|bridge| action(&bridge));
    if running && !systemctl(&["start", SERVICE])? {
        return Err(format!("无法重新启动 {SERVICE}").into());
    }
    result
}

/// Whether this is the installed system service; the checks run their own as an ordinary user.
fn installed() -> bool {
    std::env::var_os("QUIETDESK_UNATTENDED_DIR").is_none()
}

fn require_root() -> Result<()> {
    if installed() && fs::metadata("/proc/self")?.uid() != 0 {
        return Err("此命令需要 root 权限，请使用 sudo 运行。".into());
    }
    Ok(())
}

fn systemctl(arguments: &[&str]) -> Result<bool> {
    Ok(Command::new("systemctl")
        .args(arguments)
        .status()
        .map_err(|error| format!("无法运行 systemctl：{error}"))?
        .success())
}

/// GDM's configuration with its login screen and sessions moved to X11, or `None` if it already is.
fn gdm_on_x11(configuration: &str) -> Option<String> {
    const SETTING: &str = "WaylandEnable=false";
    let active = |line: &str| line.trim_start().starts_with("WaylandEnable");
    let commented = |line: &str| {
        line.trim_start()
            .strip_prefix('#')
            .is_some_and(|rest| rest.trim_start().starts_with("WaylandEnable"))
    };
    let mut lines: Vec<&str> = configuration.lines().collect();
    if lines.iter().any(|line| active(line)) {
        // GDM reads the last assignment, so every active one is set.
        if lines
            .iter()
            .all(|line| !active(line) || line.trim() == SETTING)
        {
            return None;
        }
        for line in lines.iter_mut().filter(|line| active(line)) {
            *line = SETTING;
        }
    } else if let Some(index) = lines.iter().position(|line| commented(line)) {
        lines[index] = SETTING;
    } else if let Some(index) = lines.iter().position(|line| line.trim() == "[daemon]") {
        lines.insert(index + 1, SETTING);
    } else {
        lines.extend(["[daemon]", SETTING]);
    }
    Some(lines.join("\n") + "\n")
}

fn enable(arguments: &[&str]) -> Result<()> {
    let (x11, arguments) = match arguments {
        ["--x11", rest @ ..] => (true, rest),
        _ => (false, arguments),
    };
    let bind: Option<SocketAddr> = match arguments {
        [] => None,
        [bind] => Some(bind.parse()?),
        _ => return Err("无效的无人值守命令。请参阅 quietdesk --help。".into()),
    };
    require_root()?;
    let directory = directory();
    save_password(&directory)?;
    if let Some(bind) = bind {
        fs::write(directory.join("bind"), format!("{bind}\n"))?;
    }
    start(&directory, x11)
}

/// Replaces the unattended password with one read from standard input.
fn save_password(directory: &Path) -> Result<()> {
    // Asked for before the service stops, so that abandoning the prompt leaves it running.
    let pin = read_pin()?;
    // The service is stopped while the password changes: it comes back without the grants the
    // old one admitted, and cannot admit another with it in between.
    with_account(directory, |bridge| {
        let state = AccountState::read(bridge)?;
        let scope = state
            .active_scope()
            .ok_or("本机尚未登录账号。请先运行 sudo quietdesk unattended account login 用户名。")?;
        println!("账号 {}", state.account.as_ref().ok_or("未登录")?.username);
        let policy = Policy::new(&pin, &scope).ok_or("无法保存无人值守密码")?;
        write_policy(directory, &policy)?;
        // Left by the pairing-code version of this service.
        let _ = fs::remove_file(directory.join("key"));
        Ok(())
    })
}

fn write_policy(directory: &Path, policy: &Policy) -> Result<()> {
    let temporary = directory.join("password.json.tmp");
    let _ = fs::remove_file(&temporary);
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temporary)?;
    file.write_all(&serde_json::to_vec(policy)?)?;
    file.sync_all()?;
    fs::rename(temporary, directory.join("password.json"))?;
    Ok(())
}

fn start(directory: &Path, x11: bool) -> Result<()> {
    let mut restart_needed = false;
    if x11 {
        match fs::read_to_string(GDM_CONFIGURATION) {
            Ok(configuration) => {
                if let Some(updated) = gdm_on_x11(&configuration) {
                    fs::write(GDM_CONFIGURATION, updated)?;
                    restart_needed = true;
                }
            }
            Err(_) => {
                eprintln!("未找到 {GDM_CONFIGURATION}。请在所用的显示管理器中选择 X11 会话。")
            }
        }
    }
    if !systemctl(&["enable", SERVICE])? || !systemctl(&["restart", SERVICE])? {
        return Err(format!("无法启动 {SERVICE}").into());
    }
    // systemd reports the start before the service has bound its port.
    std::thread::sleep(STARTUP_CHECK);
    if !systemctl(&["--quiet", "is-active", SERVICE])? {
        return Err(format!(
            "{SERVICE} 启动后退出，监听地址可能已被占用。请查看 journalctl -u {SERVICE}。"
        )
        .into());
    }
    println!("无人值守已开启，开机后自动运行。同账号设备输入无人值守密码即可查看并控制本机。");
    println!("监听地址 {}", stored_bind(directory)?);
    if restart_needed {
        println!("已将 GDM 切换到 X11，重启后生效。");
    } else if seat() == Seat::NotX11 {
        println!(
            "当前屏幕是 Wayland 会话，无法无人值守共享。请运行 sudo quietdesk unattended enable --x11 后重启。"
        );
    }
    Ok(())
}

pub fn run(arguments: &[&str]) -> Result<()> {
    match arguments {
        ["run"] => serve(),
        ["enable", rest @ ..] => enable(rest),
        ["password"] => {
            require_root()?;
            save_password(&directory())?;
            println!("无人值守密码已更新，此前的连接授权已失效。");
            Ok(())
        }
        ["account", "telemetry", ..] => {
            require_root()?;
            // Never interrupt a running desktop session to change diagnostics.
            crate::account_command(&arguments[1..], &open_account(&directory())?)
        }
        ["account", "login", _] | ["account", "status" | "logout"] => {
            require_root()?;
            with_account(&directory(), |bridge| {
                crate::account_command(&arguments[1..], bridge)
            })
        }
        ["status"] => {
            require_root()?;
            let active = systemctl(&["--quiet", "is-active", SERVICE])?;
            println!(
                "{}",
                if active {
                    "无人值守正在运行"
                } else {
                    "无人值守未运行"
                }
            );
            let directory = directory();
            println!("监听地址 {}", stored_bind(&directory)?);
            println!(
                "{}",
                if stored_policy(&directory).is_some() {
                    "已设置无人值守密码"
                } else {
                    "尚未设置无人值守密码"
                }
            );
            match seat() {
                Seat::X11 { .. } => println!("当前屏幕可共享（X11）"),
                Seat::NotX11 => println!("当前屏幕是 Wayland 会话，无法共享"),
                Seat::Empty => println!("当前没有图形登录界面或桌面"),
            }
            Ok(())
        }
        ["disable"] => {
            require_root()?;
            systemctl(&["disable", "--now", SERVICE])?;
            let directory = directory();
            for name in ["password.json", "key"] {
                if let Err(error) = fs::remove_file(directory.join(name))
                    && error.kind() != std::io::ErrorKind::NotFound
                {
                    return Err(format!("无人值守已停止，但未能作废无人值守密码：{error}").into());
                }
            }
            println!("无人值守已关闭，无人值守密码已作废。本机仍登录着账号。");
            Ok(())
        }
        _ => Err("无效的无人值守命令。请参阅 quietdesk --help。".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn legacy_password_never_binds_to_a_new_login_or_another_origin() {
        let account = Uuid::new_v4().to_string();
        let device = Uuid::new_v4();
        let origin = quietdesk_core::account::OFFICIAL_ORIGIN;
        let policy = Policy::new("123456", &account).unwrap();
        for (phase, url, restore) in [
            ("loggedIn", origin, true),
            ("suspended", origin, true),
            ("loggedIn", "https://other.invalid", false),
            ("loggedOut", origin, false),
        ] {
            let directory = std::env::temp_dir().join(Uuid::new_v4().to_string());
            fs::create_dir(&directory).unwrap();
            let state: AccountState = serde_json::from_value(json!({
                "phase": phase, "server":{"url":url}, "device":{"uuid":device},
                "account":{"id":account,"username":"fixture"}
            }))
            .unwrap();
            write_policy(&directory, &policy).unwrap();
            let previous = fs::read(directory.join("password.json")).unwrap();
            migrate_policy(&directory, policy.clone(), &state).unwrap();
            assert_eq!(
                stored_policy(&directory).map(|p| p.account),
                restore.then(|| format!("{origin}/{account}/{device}"))
            );
            assert_eq!(
                state.active_scope().is_some(),
                restore && phase == "loggedIn"
            );
            assert!(fs::read_dir(&directory).unwrap().flatten().any(|file| {
                file.file_name()
                    .to_string_lossy()
                    .starts_with("password-pre-official-")
                    && fs::read(file.path()).unwrap() == previous
            }));
            fs::remove_dir_all(&directory).unwrap();
        }
    }

    #[test]
    fn default_port_matches_desktop_and_preserves_an_explicit_listener() {
        let directory = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        fs::create_dir(&directory).unwrap();
        assert_eq!(stored_bind(&directory).unwrap().port(), 5908);
        fs::write(directory.join("bind"), "127.0.0.1:9957\n").unwrap();
        assert_eq!(
            stored_bind(&directory).unwrap().to_string(),
            "127.0.0.1:9957"
        );
        fs::remove_file(directory.join("bind")).unwrap();
        fs::remove_dir(directory).unwrap();
    }

    fn client(in_session: bool, owned: bool, display: &str, authority: &str) -> Process {
        let environment = format!("HOME=/x\0DISPLAY={display}\0XAUTHORITY={authority}\0");
        process(in_session, owned, environment.as_bytes(), b"gnome-shell\0")
    }

    #[test]
    fn display_names_drop_the_screen_and_reject_remote_displays() {
        assert_eq!(display_name(":0"), Some(":0"));
        assert_eq!(display_name(":12.0"), Some(":12"));
        for invalid in ["", ":", "host:0", ":0.", ":a", "unix:0"] {
            assert_eq!(display_name(invalid), None, "{invalid}");
        }
    }

    #[test]
    fn a_gdm_session_without_a_registered_display_is_found_through_its_processes() {
        let server = process(
            true,
            true,
            b"",
            b"/usr/lib/xorg/Xorg\0vt2\0-displayfd\x003\0-auth\0/run/user/1000/gdm/Xauthority\0-nolisten\0tcp\0",
        );
        assert_eq!(
            server.server,
            Some((None, "/run/user/1000/gdm/Xauthority".into()))
        );
        let other_login = client(false, true, ":7", "/home/u/.Xauthority-other");
        let processes = [
            other_login,
            server,
            client(true, true, ":1", "/tmp/client"),
            client(false, true, ":1", "/tmp/late"),
        ];
        assert_eq!(
            locate(None, &processes),
            Some((":1".into(), Some("/run/user/1000/gdm/Xauthority".into())))
        );
    }

    #[test]
    fn a_lightdm_server_outside_the_session_is_matched_by_its_display() {
        let server = process(
            false,
            false,
            b"",
            b"/usr/lib/xorg/Xorg\0-core\0:0\0-seat\0seat0\0-auth\0/var/run/lightdm/root/:0\0vt7\0",
        );
        let elsewhere = process(
            false,
            false,
            b"",
            b"/usr/lib/xorg/Xorg\0:5\0-auth\0/elsewhere\0",
        );
        let processes = [
            elsewhere,
            server,
            client(false, true, ":0", "/var/lib/lightdm/.Xauthority"),
        ];
        assert_eq!(
            locate(Some(":0"), &processes),
            Some((":0".into(), Some("/var/run/lightdm/root/:0".into())))
        );
    }

    #[test]
    fn a_client_cookie_is_used_only_for_the_shown_display() {
        let processes = [
            client(false, true, ":3", "/wrong"),
            client(false, true, ":0", "/right"),
        ];
        assert_eq!(
            locate(Some(":0.0"), &processes),
            Some((":0".into(), Some("/right".into())))
        );
        assert_eq!(locate(Some(":9"), &processes), Some((":9".into(), None)));
        assert_eq!(locate(None, &[]), None);
    }

    #[test]
    fn gdm_is_moved_to_x11_once() {
        let stock = "[daemon]\n# Uncomment the line below to force the login screen to use Xorg\n#WaylandEnable=false\n\n[security]\n";
        let updated = gdm_on_x11(stock).unwrap();
        assert_eq!(
            updated,
            "[daemon]\n# Uncomment the line below to force the login screen to use Xorg\nWaylandEnable=false\n\n[security]\n"
        );
        assert_eq!(gdm_on_x11(&updated), None);
        assert_eq!(
            gdm_on_x11("[daemon]\nWaylandEnable=true\n").unwrap(),
            "[daemon]\nWaylandEnable=false\n"
        );
        assert_eq!(
            gdm_on_x11("[daemon]\nAutomaticLogin=u\n").unwrap(),
            "[daemon]\nWaylandEnable=false\nAutomaticLogin=u\n"
        );
        assert_eq!(gdm_on_x11("").unwrap(), "[daemon]\nWaylandEnable=false\n");
        assert_eq!(
            gdm_on_x11("[daemon]\n#WaylandEnable=false\nWaylandEnable=true\n").unwrap(),
            "[daemon]\n#WaylandEnable=false\nWaylandEnable=false\n"
        );
    }
}
