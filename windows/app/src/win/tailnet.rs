//! The privately embedded Tailscale process and its per-attempt loopback bridges.
use super::settings::{TailnetSource, parse_tailnet_address};
use super::util::wide;
use quietdesk_core::PairingKey;
use quietdesk_core::error::{DeskError, Result as DeskResult};
pub(super) use quietdesk_core::tailnet::normalized_control_url;
use quietdesk_core::tailnet::{embedded_host, ordered_sources};
use quietdesk_core::tls::{self, SecureStream};
use quietdesk_core::viewer::read_initial_hello;
use quietdesk_core::wire::Message;
use serde::Deserialize;
use serde_json::json;
use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::Ipv4Addr;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock, mpsc};
use std::thread;
use std::time::{Duration, Instant};
use tokio::net::TcpListener;
use tokio::sync::oneshot;
use uuid::Uuid;
use windows::Win32::UI::Shell::ShellExecuteW;
use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;
use windows::core::{PCWSTR, w};

type Answer<T> = std::result::Result<T, String>;
type Reply<T> = oneshot::Sender<Answer<T>>;

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Status {
    id: u64,
    pub state: Option<String>,
    pub ip: Option<Ipv4Addr>,
    #[serde(rename = "authURL")]
    pub auth_url: Option<String>,
    peer_path: Option<String>,
    peer_relay: Option<String>,
    #[serde(default)]
    peer_found: bool,
    #[serde(default)]
    peer_online: bool,
    #[serde(default)]
    self_match: bool,
    #[serde(default)]
    bridge_routes: BTreeMap<u16, PeerRoute>,
    port: Option<u16>,
    #[serde(default)]
    udp: bool,
    error: Option<String>,
}

impl Status {
    fn running(&self) -> bool {
        self.state.as_deref() == Some("Running")
    }

    fn peer_route(&self) -> PeerRoute {
        PeerRoute { path: self.peer_path.clone().unwrap_or_default(), relay: self.peer_relay.clone() }
    }
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq)]
pub struct PeerRoute {
    pub path: String,
    pub relay: Option<String>,
}

impl PeerRoute {
    fn summary(&self) -> Option<String> {
        match self.path.as_str() {
            "direct" => Some("P2P 直连".into()),
            "derp" => {
                let relay = self
                    .relay
                    .as_deref()
                    .filter(|region| !region.is_empty() && region.len() <= 32 && region.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')));
                Some(relay.map_or_else(|| "DERP 中继".into(), |region| format!("DERP 中继 ({region})")))
            }
            _ => None,
        }
    }

    pub fn label(&self, source: TailnetSource) -> String {
        self.summary().map_or_else(|| source.title().into(), |path| format!("{} · {path}", source.title()))
    }
}

pub(super) struct Executable(PathBuf);
impl Drop for Executable {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

pub(super) fn helper_root() -> io::Result<PathBuf> {
    std::env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .map(|p| p.join("QuietDesk"))
        .ok_or_else(|| io::Error::other("缺少本地用户目录"))
}

pub(super) fn spawn_helper(root: &Path, configure: impl FnOnce(&mut Command)) -> io::Result<(Child, Executable)> {
    fs::create_dir_all(root)?;
    let path = root.join(format!("QuietDeskTailnet-{}.exe", Uuid::new_v4()));
    let mut image = File::create_new(&path)?;
    let executable = Executable(path);
    image.write_all(include_bytes!(concat!(env!("OUT_DIR"), "/QuietDeskTailnet.exe")))?;
    drop(image);
    let mut command = Command::new(&executable.0);
    configure(&mut command);
    let child = command
        .creation_flags(0x0800_0000) // CREATE_NO_WINDOW
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    Ok((child, executable))
}

struct Process {
    child: Child,
    input: Option<ChildStdin>,
    output: mpsc::Receiver<Status>,
    sequence: u64,
    _executable: Executable,
}

impl Process {
    fn start(control_url: &str) -> io::Result<Self> {
        Self::start_in(&helper_root()?, control_url)
    }

    fn start_in(root: &Path, control_url: &str) -> io::Result<Self> {
        let (mut child, executable) = spawn_helper(root, |command| {
            command.arg("--state-dir").arg(root.join("Tailscale"));
            if !control_url.is_empty() {
                command.arg("--control-url").arg(control_url);
            }
        })?;
        let input = child.stdin.take().expect("stdin is piped");
        let mut output = BufReader::new(child.stdout.take().expect("stdout is piped"));
        let (send, receive) = mpsc::channel();
        let reader = thread::Builder::new().name("tailnet-response".into()).spawn(move || {
            loop {
                let mut line = Vec::new();
                if (&mut output).take(16_385).read_until(b'\n', &mut line).is_err() || line.last() != Some(&b'\n') {
                    break;
                }
                let Ok(response) = serde_json::from_slice(&line) else { break };
                if send.send(response).is_err() {
                    break;
                }
            }
        });
        if let Err(error) = reader {
            let _ = child.kill();
            let _ = child.wait();
            return Err(error);
        }
        Ok(Self { child, input: Some(input), output: receive, sequence: 0, _executable: executable })
    }

    fn call(&mut self, op: &str, port: u16, host: Option<Ipv4Addr>, udp: bool) -> io::Result<Status> {
        self.sequence += 1;
        let mut request = json!({"id": self.sequence, "op": op});
        if matches!(op, "open" | "share" | "close") {
            request["port"] = json!(port);
        }
        if op == "share" {
            request["udp"] = json!(udp);
        }
        if let Some(host) = host {
            request["host"] = json!(host);
        }
        writeln!(self.input.as_mut().expect("stdin remains open until shutdown"), "{request}")?;
        let response = self.output.recv_timeout(Duration::from_secs(20)).map_err(|_| io::Error::other("内置 Tailscale 进程没有响应"))?;
        if response.id != self.sequence {
            return Err(io::Error::other("内置 Tailscale 进程响应顺序错误"));
        }
        Ok(response)
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        self.input.take();
        let deadline = std::time::Instant::now() + Duration::from_secs(1);
        while std::time::Instant::now() < deadline {
            match self.child.try_wait() {
                Ok(Some(_)) => return,
                Ok(None) => thread::sleep(Duration::from_millis(20)),
                Err(_) => break,
            }
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[derive(Default, Clone)]
struct SharedSockets {
    tcp: Option<Arc<TcpListener>>,
    udp: Option<Arc<std::net::UdpSocket>>,
}

impl SharedSockets {
    fn ports(&self) -> (u16, bool) {
        let port = self.tcp.as_ref().and_then(|listener| listener.local_addr().ok()).map_or(0, |a| a.port());
        let udp = self.udp.as_ref().and_then(|s| s.local_addr().ok()).is_some_and(|a| a.port() == port);
        (port, udp)
    }
}

enum Request {
    Status { login: bool, reply: Reply<Status> },
    Logout(Reply<Status>),
    Share(SharedSockets),
    Lookup { ip: Ipv4Addr, reply: Reply<Status> },
    Open { ip: Ipv4Addr, port: u16, client: Client, source: TailnetSource, control_url: Option<String>, reply: Reply<Bridge> },
    Route { port: u16, generation: u64, reply: Reply<PeerRoute> },
    Close { port: u16, generation: u64, retired: Option<oneshot::Sender<()>> },
    Shutdown,
}

#[derive(Clone)]
struct Client(mpsc::Sender<Request>);

/// The UI owns the process lifetime even when a viewer is retrying.
struct Owner {
    client: Client,
    stopping: Arc<AtomicBool>,
    worker: Option<thread::JoinHandle<()>>,
}

impl Owner {
    fn start(control_url: String) -> Answer<Self> {
        let (send, receive) = mpsc::channel();
        let stopping = Arc::new(AtomicBool::new(false));
        let shutdown = stopping.clone();
        let worker = thread::Builder::new()
            .name("tailnet".into())
            .spawn(move || Worker { control_url, ..Worker::default() }.run(receive, &shutdown))
            .map_err(|e| e.to_string())?;
        Ok(Self { client: Client(send), stopping, worker: Some(worker) })
    }

    fn stop(&mut self) -> Option<thread::JoinHandle<()>> {
        let worker = self.worker.take()?;
        self.stopping.store(true, Ordering::Release);
        let _ = self.client.0.send(Request::Shutdown);
        Some(worker)
    }
}

impl Drop for Owner {
    fn drop(&mut self) {
        if let Some(worker) = self.stop() {
            let _ = worker.join();
        }
    }
}

impl Client {
    fn status(&self, login: bool) -> oneshot::Receiver<Answer<Status>> {
        let (reply, receive) = oneshot::channel();
        let _ = self.0.send(Request::Status { login, reply });
        receive
    }

    fn logout(&self) -> oneshot::Receiver<Answer<Status>> {
        let (reply, receive) = oneshot::channel();
        let _ = self.0.send(Request::Logout(reply));
        receive
    }

    fn share(&self, sockets: SharedSockets) {
        let _ = self.0.send(Request::Share(sockets));
    }

    async fn lookup(&self, ip: Ipv4Addr) -> Option<Status> {
        let (reply, receive) = oneshot::channel();
        let _ = self.0.send(Request::Lookup { ip, reply });
        receive.await.ok()?.ok()
    }

    async fn bridge(&self, ip: Ipv4Addr, port: u16, source: TailnetSource, control_url: Option<String>) -> DeskResult<Bridge> {
        let (reply, receive) = oneshot::channel();
        let _ = self.0.send(Request::Open { ip, port, client: self.clone(), source, control_url, reply });
        receive.await.map_err(|_| DeskError::invalid("内置 Tailscale 已关闭"))?.map_err(DeskError::platform)
    }
}

#[derive(Default)]
struct Worker {
    control_url: String,
    helper: Option<Process>,
    generation: u64,
    desired: SharedSockets,
    exposed: (u16, bool),
    running: bool,
}

impl Worker {
    fn exchange(&mut self, op: &str, port: u16, ip: Option<Ipv4Addr>, udp: bool) -> Answer<Status> {
        if self.helper.is_none() {
            self.helper = Some(Process::start(&self.control_url).map_err(|e| format!("无法启动内置 Tailscale：{e}"))?);
            self.generation += 1;
            self.exposed = (0, false);
        }
        self.helper.as_mut().unwrap().call(op, port, ip, udp).map_err(|error| {
            self.helper = None;
            self.exposed = (0, false);
            self.running = false;
            format!("Tailscale 通信中断：{error}")
        })
    }

    fn call(&mut self, op: &str, port: u16, ip: Option<Ipv4Addr>) -> Answer<Status> {
        let mut status = self.exchange(op, port, ip, false)?;
        if let Some(error) = status.error.take() {
            return Err(error);
        }
        Ok(status)
    }

    fn apply_share(&mut self) -> Answer<()> {
        let (port, udp) = self.desired.ports();
        if (port, udp) == self.exposed {
            return Ok(());
        }
        let status = self.exchange("share", port, None, udp)?;
        self.exposed = (status.port.unwrap_or(0), status.udp);
        // A failed UDP upgrade can leave the existing TCP service healthy.
        if (self.exposed.0 != 0 && self.exposed.0 != port) || (self.exposed.1 && !udp) {
            self.helper = None;
            self.exposed = (0, false);
            self.running = false;
            return Err("已关闭未能撤销共享的 Tailscale 进程".into());
        }
        status.error.map_or(Ok(()), Err)
    }

    fn status(&mut self, login: bool) -> Answer<Status> {
        let mut status = self.call(if login { "login" } else { "status" }, 0, None)?;
        self.running = status.running();
        self.exposed = (status.port.unwrap_or(0), status.udp);
        if self.running {
            if let Err(error) = self.apply_share() {
                if self.helper.is_none() {
                    return Err(error);
                }
                status.error = Some(error);
            }
            status.port = Some(self.exposed.0);
            status.udp = self.exposed.1;
        }
        Ok(status)
    }

    fn lookup(&mut self, ip: Ipv4Addr) -> Answer<Status> {
        if self.helper.is_none() {
            self.status(false)?;
        }
        self.call("lookup", 0, Some(ip))
    }

    fn run(mut self, receive: mpsc::Receiver<Request>, stopping: &AtomicBool) {
        for request in receive {
            if stopping.load(Ordering::Acquire) {
                break;
            }
            match request {
                Request::Status { login, reply } => {
                    let _ = reply.send(self.status(login));
                }
                Request::Share(listener) => {
                    // Reserve the old loopback sockets until forwarding stops or the helper exits.
                    let old_sockets = std::mem::replace(&mut self.desired, listener);
                    if self.running {
                        let _ = self.apply_share();
                    }
                    drop(old_sockets);
                }
                Request::Logout(reply) => {
                    let result = self.call("logout", 0, None);
                    self.generation += 1;
                    self.exposed = (0, false);
                    self.running = false;
                    if result.is_err() {
                        self.helper = None;
                    }
                    let _ = reply.send(result);
                }
                Request::Lookup { ip, reply } => {
                    if !reply.is_closed() {
                        let _ = reply.send(self.lookup(ip));
                    }
                }
                Request::Open { ip, port, client, source, control_url, reply } => {
                    if reply.is_closed() {
                        continue;
                    }
                    let result = self.call("open", port, Some(ip)).and_then(|s| {
                        let port = s.port.filter(|p| *p > 0).ok_or("Tailscale 未返回本地连接端口")?;
                        Ok(Bridge { client, port, generation: self.generation, source, control_url })
                    });
                    let _ = reply.send(result);
                }
                Request::Route { port, generation, reply } => {
                    if !reply.is_closed() {
                        let result = if self.helper.is_some() && generation == self.generation {
                            self.status(false).map(|mut s| s.bridge_routes.remove(&port).unwrap_or_default())
                        } else {
                            Ok(PeerRoute::default())
                        };
                        let _ = reply.send(result);
                    }
                }
                Request::Close { port, generation, retired } => {
                    if self.helper.is_some() && generation == self.generation {
                        let _ = self.call("close", port, None);
                    }
                    if let Some(retired) = retired {
                        let _ = retired.send(());
                    }
                }
                Request::Shutdown => break,
            }
        }
    }
}

pub(super) struct Bridge {
    client: Client,
    port: u16,
    generation: u64,
    pub source: TailnetSource,
    pub control_url: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TailnetRoute {
    pub source: TailnetSource,
    pub control_url: Option<String>,
    pub peer: PeerRoute,
}

impl Bridge {
    pub fn route(&self, peer: PeerRoute) -> TailnetRoute {
        TailnetRoute { source: self.source, control_url: self.control_url.clone(), peer }
    }

    pub async fn peer_route(&self) -> PeerRoute {
        let (reply, receive) = oneshot::channel();
        let _ = self.client.0.send(Request::Route { port: self.port, generation: self.generation, reply });
        receive.await.ok().and_then(|route| route.ok()).unwrap_or_default()
    }

    async fn retire(mut self) {
        let (retired, notice) = oneshot::channel();
        self.request_close(Some(retired));
        // A stalled helper must not prevent the independent node from accepting the fallback.
        let _ = tokio::time::timeout(Duration::from_millis(500), notice).await;
    }

    fn request_close(&mut self, retired: Option<oneshot::Sender<()>>) {
        let port = std::mem::take(&mut self.port);
        if port != 0 {
            let _ = self.client.0.send(Request::Close { port, generation: self.generation, retired });
        }
    }
}

impl Drop for Bridge {
    fn drop(&mut self) {
        self.request_close(None);
    }
}

#[derive(Clone, Default)]
struct Nodes {
    official: Option<Client>,
    custom: Option<(Client, String)>,
}

#[derive(Clone, Default)]
pub(super) struct Router(Arc<RwLock<Nodes>>);

impl Router {
    fn has_nodes(&self) -> bool {
        let nodes = self.0.read().unwrap();
        nodes.official.is_some() || nodes.custom.is_some()
    }

    fn share(&self, sockets: &SharedSockets) {
        let nodes = self.0.read().unwrap();
        if let Some(client) = &nodes.official {
            client.share(sockets.clone());
        }
        if let Some((client, _)) = &nodes.custom {
            client.share(sockets.clone());
        }
    }

    async fn candidates(&self, ip: Ipv4Addr, preferred: Option<TailnetSource>, prior_control_url: Option<&str>) -> DeskResult<Vec<Candidate>> {
        let Nodes { official, custom } = self.0.read().unwrap().clone();
        let lookup = |client: Option<Client>| async move {
            match client {
                Some(client) => client.lookup(ip).await,
                None => None,
            }
        };
        let (official_match, custom_match) = tokio::join!(lookup(official.clone()), lookup(custom.as_ref().map(|(client, _)| client.clone())));
        let preferred = preferred.filter(|source| {
            *source == TailnetSource::Official
                || prior_control_url
                    .is_none_or(|prior| custom.as_ref().is_some_and(|(_, current)| normalized_control_url(prior).is_ok_and(|prior| prior == *current)))
        });
        let found = |status: &Option<Status>| status.as_ref().filter(|status| status.running() && status.peer_found).map(|status| status.peer_online);
        let ordered = ordered_sources(found(&official_match), found(&custom_match), preferred);
        let running = |status: &Option<Status>| status.as_ref().is_some_and(Status::running);

        if ordered.is_empty() {
            if [&official_match, &custom_match].into_iter().flatten().any(|status| status.self_match) {
                return Err(DeskError::invalid("不能连接本机自身的 Tailscale 地址，请输入被控端地址"));
            }
            if !running(&official_match) && !running(&custom_match) {
                return Err(DeskError::Network("请先在“网络与线路 → Tailscale”完成登录".into()));
            }
            let checked = match (running(&official_match), running(&custom_match)) {
                (true, true) => "官方 Tailscale 与自建 Tailscale",
                (true, false) => TailnetSource::Official.title(),
                _ => TailnetSource::Custom.title(),
            };
            return Err(DeskError::Network(format!("在已连接的{checked}中未找到 {ip}，请检查两端登录状态与访问规则")));
        }

        Ok(ordered
            .into_iter()
            .map(|source| {
                let (client, control_url, status) = match source {
                    TailnetSource::Official => (official.clone().unwrap(), None, official_match.as_ref().unwrap()),
                    TailnetSource::Custom => {
                        let (client, url) = custom.clone().unwrap();
                        (client, Some(url), custom_match.as_ref().unwrap())
                    }
                };
                Candidate { source, client, control_url, peer: status.peer_route() }
            })
            .collect())
    }
}

struct Candidate {
    source: TailnetSource,
    client: Client,
    control_url: Option<String>,
    peer: PeerRoute,
}

pub(super) struct ViewerConnection {
    pub stream: SecureStream,
    pub initial_hello: Option<Message>,
    pub route: ViewerRoute,
}

pub(super) enum ViewerRoute {
    Direct,
    Tailnet(Bridge, PeerRoute),
    Account(Box<super::account_routes::ViewerRoute>),
    SelfHostedRelay(Box<super::account_synced_relay::Connection>),
}

/// Preserve the entered host for history and allocate forwarding sockets for each TLS attempt.
pub struct ViewerTarget(Endpoint);

enum Endpoint {
    Direct(String, u16),
    Account(Box<super::account_routes::ViewerTarget>),
    SelfHostedRelay(Box<super::account_synced_relay::Target>),
    Embedded { address: Ipv4Addr, port: u16, router: Router, preference: Mutex<RoutePreference> },
}

#[derive(Clone)]
struct RoutePreference {
    source: Option<TailnetSource>,
    control_url: Option<String>,
}

impl From<(String, u16)> for ViewerTarget {
    fn from((address, port): (String, u16)) -> Self {
        Self(Endpoint::Direct(address, port))
    }
}

impl ViewerTarget {
    pub(super) fn for_display_window(&self) -> Self {
        Self(match &self.0 {
            Endpoint::Direct(address, port) => Endpoint::Direct(address.clone(), *port),
            Endpoint::Account(target) => Endpoint::Account(Box::new(target.for_display_window())),
            Endpoint::SelfHostedRelay(target) => Endpoint::SelfHostedRelay(target.clone()),
            Endpoint::Embedded { address, port, router, preference } => {
                Endpoint::Embedded { address: *address, port: *port, router: router.clone(), preference: Mutex::new(preference.lock().unwrap().clone()) }
            }
        })
    }

    pub(super) fn account(target: super::account_routes::ViewerTarget) -> Self {
        Self(Endpoint::Account(Box::new(target)))
    }

    pub(super) fn relayed(target: super::account_synced_relay::Target) -> Self {
        Self(Endpoint::SelfHostedRelay(Box::new(target)))
    }

    pub(super) fn embedded_host(address: &str) -> Option<&str> {
        embedded_host(address).map(|(host, _)| host)
    }

    pub(super) fn parse(
        address: &str,
        port: u16,
        preferred_source: Option<TailnetSource>,
        preferred_control_url: Option<&str>,
        router: Option<&Router>,
    ) -> DeskResult<Self> {
        let Some((host, explicit_source)) = parse_tailnet_address(address).map_err(DeskError::invalid)? else {
            return Ok(Self(Endpoint::Direct(address.to_owned(), port)));
        };
        let router = router.filter(|router| router.has_nodes()).ok_or_else(|| DeskError::invalid("请先在“网络与线路 → Tailscale”完成登录"))?;
        Ok(Self(Endpoint::Embedded {
            address: host.parse().expect("the parsed Tailnet address is an IPv4 address"),
            port,
            router: router.clone(),
            preference: Mutex::new(RoutePreference {
                source: explicit_source.or(preferred_source),
                control_url: if explicit_source.is_some() { None } else { preferred_control_url.map(str::to_owned) },
            }),
        }))
    }

    pub(super) fn address_label(&self) -> String {
        match &self.0 {
            Endpoint::Direct(host, _) => host.clone(),
            Endpoint::Account(target) => target.address(),
            Endpoint::SelfHostedRelay(target) => target.label(),
            Endpoint::Embedded { address, .. } => format!("tailscale:{address}"),
        }
    }

    pub(super) fn is_team(&self) -> bool {
        matches!(&self.0, Endpoint::Account(target) if target.is_team())
    }

    pub(super) fn take_secret_required(&self) -> bool {
        if let Endpoint::Account(target) = &self.0 { target.take_secret_required() } else { false }
    }

    pub(super) async fn connect_prepared(
        &self,
        key: Option<&PairingKey>,
        prompt: Option<super::account_routes::PinPrompt<'_>>,
    ) -> DeskResult<ViewerConnection> {
        if let Endpoint::Account(target) = &self.0 {
            let (stream, hello, account) = target.connect(prompt).await?;
            return Ok(ViewerConnection { stream, initial_hello: Some(hello), route: ViewerRoute::Account(Box::new(account)) });
        }
        let key = key.ok_or_else(|| DeskError::invalid("连接需要配对码"))?;
        let (address, port, router, preference) = match &self.0 {
            Endpoint::Direct(host, port) => {
                return Ok(ViewerConnection { stream: tls::dial_device(host, *port, key, None).await?, initial_hello: None, route: ViewerRoute::Direct });
            }
            Endpoint::SelfHostedRelay(target) => {
                let (stream, hello, route) = target.connect(key).await?;
                return Ok(ViewerConnection { stream, initial_hello: Some(hello), route: ViewerRoute::SelfHostedRelay(Box::new(route)) });
            }
            Endpoint::Embedded { address, port, router, preference } => (*address, *port, router, preference),
            Endpoint::Account(_) => unreachable!("handled above"),
        };
        let preferred = preference.lock().unwrap().clone();
        let candidates = router.candidates(address, preferred.source, preferred.control_url.as_deref()).await?;
        let mut last_error = None;
        let mut candidates = candidates.into_iter().peekable();
        while let Some(candidate) = candidates.next() {
            let bridge = match candidate.client.bridge(address, port, candidate.source, candidate.control_url).await {
                Ok(bridge) => bridge,
                Err(error) => {
                    last_error = Some(error);
                    continue;
                }
            };
            let attempt: DeskResult<_> = async {
                let mut stream = tls::connect("127.0.0.1", bridge.port, key).await?;
                let hello = read_initial_hello(&mut stream).await?;
                Ok((stream, hello))
            }
            .await;
            match attempt {
                Ok((stream, hello)) => {
                    *preference.lock().unwrap() = RoutePreference { source: Some(bridge.source), control_url: bridge.control_url.clone() };
                    return Ok(ViewerConnection { stream, initial_hello: Some(hello), route: ViewerRoute::Tailnet(bridge, candidate.peer) });
                }
                Err(error) => {
                    last_error = Some(error);
                    if candidates.peek().is_some() {
                        bridge.retire().await;
                    }
                }
            }
        }
        Err(last_error.expect("a successful lookup returns at least one candidate"))
    }
}

fn valid_auth_url(raw: &str, control_url: &str) -> Answer<String> {
    quietdesk_core::tailnet::valid_auth_url(raw, control_url).map_err(str::to_owned)
}

pub(super) fn open_auth(raw: &str, control_url: &str) -> Answer<()> {
    let url = valid_auth_url(raw, control_url)?;
    let result = unsafe { ShellExecuteW(None, w!("open"), PCWSTR(wide(&url).as_ptr()), PCWSTR::null(), PCWSTR::null(), SW_SHOWNORMAL) };
    if (result.0 as isize) <= 32 {
        return Err("无法打开浏览器登录 Tailscale".into());
    }
    Ok(())
}

enum Action {
    Poll,
    Login,
    Logout,
}

struct NodePanel {
    owner: Option<Owner>,
    retiring: Option<thread::JoinHandle<()>>,
    pending: Option<(Action, oneshot::Receiver<Answer<Status>>)>,
    login_deadline: Option<Instant>,
    next_poll: Instant,
    queued_login: bool,
    enabled: bool,
    running: bool,
    address: String,
    text: String,
}

impl Default for NodePanel {
    fn default() -> Self {
        Self {
            owner: None,
            retiring: None,
            pending: None,
            login_deadline: None,
            next_poll: Instant::now(),
            queued_login: false,
            enabled: false,
            running: false,
            address: String::new(),
            text: "未启用".into(),
        }
    }
}

impl NodePanel {
    fn start(&mut self, control_url: &str, shared: &SharedSockets, login: bool) -> bool {
        if matches!(self.pending, Some((Action::Logout, _))) {
            return false;
        }
        let previously_enabled = self.enabled;
        self.enabled = true;
        if self.retiring.as_ref().is_some_and(|worker| !worker.is_finished()) {
            self.queued_login |= login;
            self.text = "正在切换节点…".into();
            return true;
        }
        if let Some(worker) = self.retiring.take() {
            let _ = worker.join();
        }
        if self.owner.is_none() {
            let owner = match Owner::start(control_url.to_owned()) {
                Ok(owner) => owner,
                Err(error) => {
                    if login {
                        self.enabled = previously_enabled;
                    }
                    self.text = format!("启动失败：{error}");
                    self.next_poll = Instant::now() + Duration::from_secs(4);
                    return false;
                }
            };
            owner.client.share(shared.clone());
            self.owner = Some(owner);
        }
        let client = &self.owner.as_ref().unwrap().client;
        self.pending = Some((if login { Action::Login } else { Action::Poll }, client.status(login)));
        self.login_deadline = login.then(|| Instant::now() + Duration::from_secs(90));
        self.text = if login { "正在请求网页登录…" } else { "正在读取节点状态…" }.into();
        true
    }

    fn stop(&mut self, message: &str) {
        if let Some(mut owner) = self.owner.take() {
            self.retiring = owner.stop();
        }
        self.pending = None;
        self.login_deadline = None;
        self.queued_login = false;
        self.enabled = false;
        self.running = false;
        self.address.clear();
        self.text = message.into();
    }

    fn logout(&mut self) {
        if self.can_logout()
            && let Some(owner) = &self.owner
        {
            self.pending = Some((Action::Logout, owner.client.logout()));
            self.login_deadline = None;
            self.text = "正在退出 Tailscale…".into();
        }
    }

    fn routing_client(&self) -> Option<Client> {
        if matches!(self.pending, Some((Action::Logout, _))) { None } else { self.owner.as_ref().map(|owner| owner.client.clone()) }
    }

    fn can_login(&self) -> bool {
        !self.running && !self.queued_login && !matches!(self.pending, Some((Action::Login | Action::Logout, _)))
    }

    fn can_disable(&self) -> bool {
        self.enabled && !matches!(self.pending, Some((Action::Logout, _)))
    }

    fn can_logout(&self) -> bool {
        self.owner.is_some() && !matches!(self.pending, Some((Action::Logout, _)))
    }

    fn update_status(&mut self, status: Status, control_url: &str, now: Instant) {
        self.running = status.running();
        self.address = status.ip.filter(|_| self.running).map(|ip| format!("tailscale:{ip}")).unwrap_or_default();
        self.text = match status.state.as_deref() {
            Some("Running") if self.address.is_empty() => "已加入网络，等待 IPv4 地址".into(),
            Some("Running") => status.port.filter(|p| *p != 0).map_or_else(
                || "已加入网络 · 本机未通过 Tailscale 共享".into(),
                |p| format!("已加入网络 · 本机共享端口 {p}（{}）", if status.udp { "TCP / UDP" } else { "TCP" }),
            ),
            Some("NeedsLogin") => "等待登录 Tailscale".into(),
            Some("NeedsMachineAuth") => "等待 tailnet 管理员批准此设备".into(),
            Some("Starting") => "正在连接 Tailscale…".into(),
            Some("Stopped") => "节点已停止".into(),
            _ => "等待节点就绪".into(),
        };
        if self.running
            && let Some(path) = status.peer_route().summary()
        {
            self.text.push_str(&format!(" · {path}"));
        }
        if let Some(error) = status.error {
            self.text.push_str(&format!(" · {error}"));
        }
        if self.running || self.login_deadline.is_some_and(|t| t <= now) {
            self.login_deadline = None;
        }
        if self.login_deadline.is_some()
            && let Some(url) = status.auth_url.filter(|s| !s.is_empty())
        {
            self.login_deadline = None;
            self.text = open_auth(&url, control_url).map_or_else(|e| e, |_| "请在浏览器完成登录".into());
        }
    }

    fn tick(&mut self, control_url: &str, shared: &SharedSockets) -> bool {
        let now = Instant::now();
        if let Some((action, mut pending)) = self.pending.take() {
            let result = match pending.try_recv() {
                Ok(result) => result,
                Err(oneshot::error::TryRecvError::Empty) => {
                    self.pending = Some((action, pending));
                    return false;
                }
                Err(oneshot::error::TryRecvError::Closed) => Err("内置 Tailscale 已停止".into()),
            };
            match result {
                Ok(_) if matches!(action, Action::Logout) => {
                    self.stop("已退出 Tailscale");
                    return true;
                }
                Ok(status) => self.update_status(status, control_url, now),
                Err(error) => {
                    self.address.clear();
                    self.text = format!("Tailscale：{error}");
                    self.running = false;
                }
            }
            self.next_poll = now + Duration::from_secs(if self.login_deadline.is_some() { 1 } else { 4 });
        } else if self.retiring.as_ref().is_some_and(|worker| worker.is_finished()) {
            if let Some(worker) = self.retiring.take() {
                let _ = worker.join();
            }
            if self.enabled {
                let login = std::mem::take(&mut self.queued_login);
                self.start(control_url, shared, login);
            }
        } else if self.enabled && self.retiring.is_none() && now >= self.next_poll {
            if let Some(owner) = &self.owner {
                self.pending = Some((Action::Poll, owner.client.status(false)));
            } else {
                self.start(control_url, shared, false);
            }
        }
        false
    }
}

#[derive(Default)]
pub(super) struct Panel {
    official: NodePanel,
    custom: NodePanel,
    custom_control_url: String,
    shared: SharedSockets,
    router: Router,
}

impl Panel {
    fn node(&self, source: TailnetSource) -> &NodePanel {
        match source {
            TailnetSource::Official => &self.official,
            TailnetSource::Custom => &self.custom,
        }
    }

    fn node_mut(&mut self, source: TailnetSource) -> &mut NodePanel {
        match source {
            TailnetSource::Official => &mut self.official,
            TailnetSource::Custom => &mut self.custom,
        }
    }

    fn refresh_router(&self) {
        *self.router.0.write().unwrap() =
            Nodes { official: self.official.routing_client(), custom: self.custom.routing_client().map(|client| (client, self.custom_control_url.clone())) };
    }

    fn start(&mut self, source: TailnetSource, login: bool) -> bool {
        let started = match source {
            TailnetSource::Official => self.official.start("", &self.shared, login),
            TailnetSource::Custom if !self.custom_control_url.is_empty() => self.custom.start(&self.custom_control_url, &self.shared, login),
            TailnetSource::Custom => false,
        };
        self.refresh_router();
        started
    }

    pub fn restore(&mut self, source: TailnetSource) -> bool {
        self.start(source, false)
    }

    pub fn login(&mut self, source: TailnetSource) -> bool {
        self.start(source, true)
    }

    pub fn disable(&mut self, source: TailnetSource) {
        if self.can_disable(source) {
            self.node_mut(source).stop("未启用");
            self.refresh_router();
        }
    }

    pub fn logout(&mut self, source: TailnetSource) {
        self.node_mut(source).logout();
        self.refresh_router();
    }

    pub fn set_custom_control_url(&mut self, raw_value: &str) -> Result<String, &'static str> {
        let normalized = normalized_control_url(raw_value)?;
        if self.custom_control_url != normalized {
            if matches!(self.custom.pending, Some((Action::Logout, _))) {
                return Err("请等待自建节点退出账号后再修改控制服务器地址");
            }
            let enabled = self.custom.enabled;
            self.custom.stop(if normalized.is_empty() { "请先配置控制服务器地址" } else { "未启用" });
            self.custom_control_url.clone_from(&normalized);
            if enabled && !normalized.is_empty() {
                self.restore(TailnetSource::Custom);
            }
            self.refresh_router();
        }
        Ok(normalized)
    }

    pub fn share(&mut self, listener: Option<Arc<TcpListener>>) {
        self.shared = SharedSockets { tcp: listener, udp: None };
        self.router.share(&self.shared);
    }

    pub fn media_socket(&mut self, active: bool, socket: Arc<std::net::UdpSocket>) {
        if active {
            self.shared.udp = Some(socket);
        } else if self.shared.udp.as_ref().is_some_and(|old| Arc::ptr_eq(old, &socket)) {
            self.shared.udp = None;
        } else {
            return;
        }
        self.router.share(&self.shared);
    }

    pub fn router(&self) -> &Router {
        &self.router
    }

    pub fn address(&self, source: TailnetSource) -> &str {
        &self.node(source).address
    }

    pub fn status_line(&self, source: TailnetSource) -> &str {
        &self.node(source).text
    }

    pub fn can_login(&self, source: TailnetSource) -> bool {
        (source == TailnetSource::Official || !self.custom_control_url.is_empty()) && self.node(source).can_login()
    }

    pub fn can_disable(&self, source: TailnetSource) -> bool {
        self.node(source).can_disable()
    }

    pub fn can_logout(&self, source: TailnetSource) -> bool {
        self.node(source).can_logout()
    }

    /// Returns the nodes that confirmed logout, when their persisted settings can be cleared.
    pub fn tick(&mut self) -> Vec<TailnetSource> {
        let mut logged_out = Vec::new();
        if self.official.tick("", &self.shared) {
            logged_out.push(TailnetSource::Official);
        }
        if self.custom.tick(&self.custom_control_url, &self.shared) {
            logged_out.push(TailnetSource::Custom);
        }
        self.refresh_router();
        logged_out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::messages::{Hello, StreamSettings};
    use quietdesk_core::wire::{self, MessageKind};
    use tokio::io::AsyncWriteExt;

    const TARGET: u16 = 49_151;
    const CUSTOM_URL: &str = "https://headscale.example.test:8443/coord";

    #[test]
    fn bundled_helper_answers_over_stdio_and_cleans_up_without_enrollment() {
        let root = std::env::temp_dir().join(format!("quietdesk-tailnet-check-{}", Uuid::new_v4()));
        for control in ["", CUSTOM_URL] {
            let mut process = Process::start_in(&root, control).unwrap();
            let image = process._executable.0.clone();
            // A malformed request is rejected before either node enrolls or contacts a server.
            writeln!(process.input.as_mut().unwrap(), "{{\"id\":0}}").unwrap();
            let response = process.output.recv_timeout(Duration::from_secs(15)).unwrap();
            assert_eq!(response.id, 0);
            assert!(response.error.is_some());
            drop(process);
            assert!(!image.exists());
            assert!(!root.join("Tailscale").exists());
        }
        fs::remove_dir(&root).unwrap();
    }

    fn mock_router() -> (Router, mpsc::Receiver<Request>, mpsc::Receiver<Request>) {
        let (official, official_requests) = mpsc::channel();
        let (custom, custom_requests) = mpsc::channel();
        let nodes = Nodes { official: Some(Client(official)), custom: Some((Client(custom), CUSTOM_URL.into())) };
        (Router(Arc::new(RwLock::new(nodes))), official_requests, custom_requests)
    }

    fn next_request(requests: &mpsc::Receiver<Request>) -> Request {
        requests.recv_timeout(Duration::from_secs(8)).expect("request reaches mock helper")
    }

    fn lookup(requests: &mpsc::Receiver<Request>, found: bool, path: &str) {
        let Request::Lookup { ip, reply } = next_request(requests) else { panic!("expected lookup") };
        assert_eq!(ip.octets(), [100, 64, 0, 12]);
        let status = Status { state: Some("Running".into()), peer_found: found, peer_online: found, peer_path: Some(path.into()), ..Status::default() };
        assert!(reply.send(Ok(status)).is_ok());
    }

    fn open(requests: &mpsc::Receiver<Request>, local_port: u16, expected: TailnetSource) {
        let Request::Open { ip, port, client, source, control_url, reply } = next_request(requests) else { panic!("expected open") };
        assert_eq!((ip.octets(), port, source), ([100, 64, 0, 12], TARGET, expected));
        assert!(reply.send(Ok(Bridge { client, port: local_port, generation: 1, source, control_url })).is_ok());
    }

    fn close(requests: &mpsc::Receiver<Request>, expected: u16, retire_socket: impl FnOnce()) {
        let Request::Close { port, generation, retired } = next_request(requests) else { panic!("expected close") };
        assert_eq!((port, generation), (expected, 1));
        retire_socket();
        if let Some(retired) = retired {
            retired.send(()).unwrap();
        }
    }

    #[tokio::test]
    async fn lookup_uses_the_unique_peer_even_with_another_saved_preference() {
        let (router, official, custom) = mock_router();
        let nodes = thread::spawn(move || {
            let Request::Lookup { ip, reply } = next_request(&official) else { panic!("expected official lookup") };
            // The second lookup must reach its node even while the first is still unanswered.
            lookup(&custom, true, "derp");
            assert_eq!(ip.octets(), [100, 64, 0, 12]);
            assert!(reply.send(Ok(Status { state: Some("Running".into()), ..Status::default() })).is_ok());
        });
        let candidates = router.candidates(Ipv4Addr::new(100, 64, 0, 12), Some(TailnetSource::Official), None).await.unwrap();
        assert_eq!(candidates.len(), 1);
        assert_eq!(candidates[0].source, TailnetSource::Custom);
        assert_eq!(candidates[0].control_url.as_deref(), Some(CUSTOM_URL));
        assert_eq!(candidates[0].peer.path, "derp");
        nodes.join().unwrap();
    }

    #[tokio::test]
    async fn a_failed_hello_on_the_preferred_node_closes_its_bridge_and_routes_to_the_other_node() {
        use TailnetSource::{Custom, Official};
        let (router, official, custom) = mock_router();
        let target = ViewerTarget::parse("HEADSCALE:100.64.0.12", TARGET, None, None, Some(&router)).unwrap();
        assert_eq!(target.address_label(), "tailscale:100.64.0.12");
        let initial = Arc::new(TcpListener::bind(("127.0.0.1", 0)).await.unwrap());
        let fallback = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let initial_port = initial.local_addr().unwrap().port();
        let fallback_port = fallback.local_addr().unwrap().port();
        let first_bridge = initial.clone();
        let first = thread::spawn(move || {
            lookup(&custom, true, "derp");
            open(&custom, initial_port, Custom);
            close(&custom, initial_port, || drop(first_bridge));
        });
        let second = thread::spawn(move || {
            lookup(&official, true, "direct");
            open(&official, fallback_port, Official);
            let Request::Route { port, generation, reply } = next_request(&official) else { panic!("expected bridge route query") };
            assert_eq!((port, generation), (fallback_port, 1));
            let report =
                serde_json::from_value::<Status>(json!({"id":5,"bridgeRoutes":{(fallback_port.to_string()):{"path":"derp","relay":"test-1"}}})).unwrap();
            assert!(reply.send(Ok(report.bridge_routes[&port].clone())).is_ok());
            close(&official, fallback_port, || {});
        });
        let key = PairingKey::from_bytes([42; 32]);
        let acceptor = tls::Acceptor::new(&key).unwrap();
        let host = async {
            let tcp = initial.accept().await.unwrap().0;
            drop(initial);
            // The first route completes authenticated TLS, but closes without the host's Hello.
            drop(acceptor.accept(tcp).await.unwrap());
            let tcp = fallback.accept().await.unwrap().0;
            assert!(tokio::net::TcpStream::connect(("127.0.0.1", initial_port)).await.is_err());
            let mut stream = acceptor.accept(tcp).await.unwrap();
            let hello = Message::json(
                MessageKind::Hello,
                &json!({
                    "version": wire::VERSION,
                    "name": "Loopback",
                    "width": 1920,
                    "height": 1080,
                    "settings": StreamSettings::new(1920, 30, 10),
                    "canControl": false
                }),
            )
            .unwrap();
            stream.write_all(&hello.framed().unwrap()).await.unwrap();
        };
        let (connected, ()) =
            tokio::time::timeout(Duration::from_secs(10), async { tokio::join!(target.connect_prepared(Some(&key), None), host) }).await.unwrap();
        let connection = connected.unwrap();
        let hello: Hello = connection.initial_hello.unwrap().read_json().unwrap();
        assert_eq!(hello.name, "Loopback");
        let ViewerRoute::Tailnet(bridge, initial_route) = connection.route else {
            panic!("expected the selected Tailnet bridge");
        };
        assert_eq!(bridge.source, Official);
        assert_eq!(bridge.control_url, None);
        assert_eq!(initial_route.label(Official), "官方 Tailscale · P2P 直连");
        assert_eq!(bridge.peer_route().await.label(Official), "官方 Tailscale · DERP 中继 (test-1)");
        drop(bridge);
        first.join().unwrap();
        second.join().unwrap();
    }

    #[tokio::test]
    async fn sharing_gives_both_nodes_the_same_live_loopback_target() {
        let (router, official, custom) = mock_router();
        let mut panel = Panel { router, ..Panel::default() };
        let listener = Arc::new(TcpListener::bind(("127.0.0.1", 0)).await.unwrap());
        let tcp_port = listener.local_addr().unwrap().port();
        panel.share(Some(listener.clone()));
        for requests in [&official, &custom] {
            let Request::Share(sockets) = next_request(requests) else { panic!("expected TCP sharing") };
            assert_eq!(sockets.ports(), (tcp_port, false));
            assert!(Arc::ptr_eq(sockets.tcp.as_ref().unwrap(), &listener));
        }
        let udp = Arc::new(std::net::UdpSocket::bind(("127.0.0.1", tcp_port)).unwrap());
        panel.media_socket(true, udp.clone());
        for requests in [&official, &custom] {
            let Request::Share(sockets) = next_request(requests) else { panic!("expected UDP upgrade") };
            assert_eq!(sockets.ports(), (tcp_port, true));
            assert!(Arc::ptr_eq(sockets.udp.as_ref().unwrap(), &udp));
        }
        panel.media_socket(false, udp);
        panel.share(None);
        for requests in [&official, &custom] {
            for expected in [(tcp_port, false), (0, false)] {
                let Request::Share(sockets) = next_request(requests) else { panic!("expected sharing withdrawal") };
                assert_eq!(sockets.ports(), expected);
            }
        }
    }

    #[test]
    fn login_links_must_belong_to_the_selected_control_plane() {
        assert!(valid_auth_url("https://login.tailscale.com/a/example", "").is_ok());
        assert!(valid_auth_url("https://controlplane.tailscale.com/a/example", "").is_ok());
        assert!(valid_auth_url("https://HEADSCALE.example.test:8443/login", CUSTOM_URL).is_ok());
        assert!(valid_auth_url("https://headscale.example.test/login", CUSTOM_URL).is_err());
        assert!(valid_auth_url("https://login.tailscale.com.evil.example/a/test", "").is_err());
        assert!(valid_auth_url("file:///C:/test", CUSTOM_URL).is_err());
    }
}
