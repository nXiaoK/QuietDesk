//! Host registration, reconnects, retained routes and per-desktop authorization.
use super::{
    LeaseKey, MAX_DATAGRAM_PAYLOAD, PeerGrant, RelayCandidate, RelayCredential, RelayEndpoint, RelayLink, RelayMessage, RelayOp, RelayPeerAssistMode,
    RelayPeerPathState, RelayStream, RelayTrust, bound_loopback_tcp, desktop, read_relay_message_into, sockets, udp, write_relay_message,
};
use crate::error::{DeskError, Result};
use crate::outbound_proxy::{self, Scope};
use std::collections::{HashMap, HashSet};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::net::{UdpSocket, lookup_host};
use tokio::sync::{mpsc, watch};
use tokio::task::JoinSet;
use uuid::Uuid;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RelayHostStatus {
    Connecting,
    Online,
    Failed(String),
}

#[derive(Clone)]
pub struct RelayHostConfig {
    pub endpoint: RelayEndpoint,
    pub credential: RelayCredential,
    pub device_id: Uuid,
    pub owner_key: [u8; 32],
    pub local_port: u16,
    pub trust: RelayTrust,
    pub peer_assist: RelayPeerAssistMode,
    pub on_status: Option<Arc<dyn Fn(RelayHostStatus) + Send + Sync>>,
    pub on_peer_path: Option<Arc<dyn Fn(RelayPeerPathState) + Send + Sync>>,
}

enum HostControlSignal {
    Retire { grace: Duration, stop: watch::Sender<bool>, answer: tokio::sync::oneshot::Sender<bool> },
    EnableAssist { peer: Option<SocketAddr>, secret: PeerGrant },
    SendAssist { lease_id: [u8; 16], candidates: Vec<RelayCandidate> },
    LeaseEnded([u8; 16]),
}

enum HostLeaseSignal {
    EnableAssist(PeerGrant),
    PeerCandidates(Vec<RelayCandidate>),
    Close,
}

pub struct RelayHostRegistration {
    device_id: Uuid,
    assist_enabled: bool,
    ctrl_tx: mpsc::UnboundedSender<HostControlSignal>,
    stop_tx: watch::Sender<bool>,
    status: Arc<Mutex<RelayHostStatus>>,
    local_endpoints: Arc<Mutex<HashSet<SocketAddr>>>,
}

impl RelayHostRegistration {
    pub fn start(config: RelayHostConfig) -> Self {
        let device_id = config.device_id;
        let assist_enabled = config.peer_assist != RelayPeerAssistMode::Off;
        let (ctrl_tx, mut ctrl_rx) = mpsc::unbounded_channel();
        let (stop_tx, mut stop_rx) = watch::channel(false);
        let status = Arc::new(Mutex::new(RelayHostStatus::Connecting));
        let status_ref = status.clone();
        let ctrl_sender = ctrl_tx.clone();
        let local_endpoints = Arc::new(Mutex::new(HashSet::new()));
        let forward_endpoints = local_endpoints.clone();

        tokio::spawn(async move {
            let mut backoff_ms: u64 = 1_000;
            let mut routes = HostRoutes::default();
            let link = RelayLink::default();
            let mut route = RouteWatch::new(&config.endpoint);
            loop {
                if *stop_rx.borrow() {
                    break;
                }
                report_host_status(&status_ref, config.on_status.as_ref(), RelayHostStatus::Connecting);
                let run_res = run_host_registration_once(
                    &config,
                    &link,
                    &ctrl_sender,
                    &mut ctrl_rx,
                    &mut stop_rx,
                    &status_ref,
                    &forward_endpoints,
                    &mut routes,
                    &mut route,
                )
                .await;
                if *stop_rx.borrow() {
                    break;
                }
                if routes.registered_at.take().is_some_and(|at| at.elapsed() >= Duration::from_secs(30)) {
                    backoff_ms = 1_000;
                }
                if let Err(err) = run_res {
                    report_host_status(&status_ref, config.on_status.as_ref(), RelayHostStatus::Failed(err.to_string()));
                    if config.credential.uses_ticket() && matches!(err, DeskError::Invalid(_)) {
                        break;
                    }
                }
                let retry = tokio::time::sleep(Duration::from_millis(backoff_ms));
                tokio::pin!(retry);
                loop {
                    let expiry = routes.retained_until;
                    tokio::select! {
                        _ = stop_rx.changed() => {
                            if *stop_rx.borrow() { break; }
                        }
                        _ = &mut retry => break,
                        // A new network is the moment to retry, not the end of the backoff.
                        _ = route.changed() => { backoff_ms = 500; break; }
                        _ = async { tokio::time::sleep_until(expiry.unwrap()).await }, if expiry.is_some() => routes.close(),
                    }
                }
                backoff_ms = (backoff_ms * 2).min(15_000);
            }
            routes.close();
        });

        Self { device_id, assist_enabled, ctrl_tx, stop_tx, status, local_endpoints }
    }

    pub fn device_id(&self) -> Uuid {
        self.device_id
    }

    pub fn status(&self) -> RelayHostStatus {
        self.status.lock().unwrap().clone()
    }

    pub fn is_stopped(&self) -> bool {
        self.ctrl_tx.is_closed()
    }

    /// Checks the peer address of an accepted local TCP stream against this registration's live forwards.
    pub fn owns_local_endpoint(&self, address: SocketAddr) -> bool {
        self.local_endpoints.lock().unwrap().contains(&address)
    }

    /// Compatibility for a single active lease. Never cache this credential
    /// for a future desktop or broadcast it to unrelated viewers.
    pub fn enable_peer_assist(&self, secret: [u8; 32]) {
        let _ = self.ctrl_tx.send(HostControlSignal::EnableAssist { peer: None, secret: secret.into() });
    }

    pub fn assist_observer(&self) -> Option<crate::host::RelayAssistObserver> {
        if !self.assist_enabled || outbound_proxy::required(Scope::Relay) {
            return None;
        }
        let sender = self.ctrl_tx.clone();
        Some(Arc::new(move |peer, grant| {
            if peer.ip().is_loopback() && peer.port() != 0 && !outbound_proxy::required(Scope::Relay) {
                let _ = sender.send(HostControlSignal::EnableAssist { peer: Some(peer), secret: grant });
            }
        }))
    }

    /// Decide on the registration task so that a circuit in its handshake
    /// and a retained UDP lease both protect this registration from expiry.
    pub async fn stop_if_idle(&self, grace: Duration) -> bool {
        let (answer, rx) = tokio::sync::oneshot::channel();
        if self.ctrl_tx.send(HostControlSignal::Retire { grace, stop: self.stop_tx.clone(), answer }).is_err() {
            return true;
        }
        tokio::time::timeout(Duration::from_secs(2), rx).await.ok().and_then(std::result::Result::ok).unwrap_or_else(|| self.is_stopped())
    }

    pub fn stop(&self) {
        let _ = self.stop_tx.send(true);
    }
}

impl Drop for RelayHostRegistration {
    fn drop(&mut self) {
        self.stop();
    }
}

fn report_host_status(slot: &Mutex<RelayHostStatus>, cb: Option<&Arc<dyn Fn(RelayHostStatus) + Send + Sync>>, next: RelayHostStatus) {
    let mut guard = slot.lock().unwrap();
    if *guard == next {
        return;
    }
    *guard = next.clone();
    drop(guard);
    if let Some(f) = cb {
        f(next);
    }
}

struct HostLeaseControl {
    local: SocketAddr,
    tx: mpsc::UnboundedSender<HostLeaseSignal>,
}

struct HostLease {
    id: [u8; 16],
    key: LeaseKey,
    support: udp::PeerSupport,
    desktop: UdpSocket,
}

impl HostLease {
    async fn open(port: u16, id: [u8; 16], key: LeaseKey, support: udp::PeerSupport) -> Result<Self> {
        let desktop = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        crate::datagram_transport::tune_media_socket((&desktop).into());
        desktop.connect((Ipv4Addr::LOCALHOST, port)).await?;
        Ok(Self { id, key, support, desktop })
    }
}

/// Forwards that may outlive one registration when the node advertises `retain`.
#[derive(Default)]
struct HostRoutes {
    tcp_circuits: JoinSet<()>,
    udp_leases: HashMap<[u8; 16], HostLeaseControl>,
    retained_until: Option<tokio::time::Instant>,
    registered_at: Option<tokio::time::Instant>,
}

impl HostRoutes {
    fn close(&mut self) {
        self.retained_until = None;
        self.tcp_circuits.abort_all();
        for (_, lease) in self.udp_leases.drain() {
            let _ = lease.tx.send(HostLeaseSignal::Close);
        }
    }
}

const RELAY_HOST_RETAIN_GRACE: Duration = Duration::from_secs(30);

/// Notices that the system now reaches the node from another local address, as after a move
/// between Wi-Fi and cellular. Connecting a UDP socket only asks for the route and sends nothing.
struct RouteWatch {
    host: String,
    port: u16,
    poll: tokio::time::Interval,
    /// The local IPv4 and IPv6 addresses last seen, since the connection may use either family.
    local: Option<[Option<IpAddr>; 2]>,
}

impl RouteWatch {
    fn new(endpoint: &RelayEndpoint) -> Self {
        let mut poll = tokio::time::interval(Duration::from_secs(2));
        poll.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        Self { host: endpoint.host.clone(), port: endpoint.port, poll, local: None }
    }

    async fn local_addresses(&self) -> [Option<IpAddr>; 2] {
        let probe = async {
            let mut local = [None; 2];
            // A name the proxy is to resolve must not reach the system resolver.
            let targets: Vec<SocketAddr> = match self.host.parse::<IpAddr>() {
                Ok(ip) => vec![(ip, self.port).into()],
                Err(_) if outbound_proxy::required(Scope::Relay) => Vec::new(),
                Err(_) => lookup_host((self.host.as_str(), self.port)).await.map(Iterator::collect).unwrap_or_default(),
            };
            for address in targets {
                let family = usize::from(address.is_ipv6());
                if local[family].is_none() {
                    local[family] = sockets::source_for(address);
                }
            }
            local
        };
        tokio::time::timeout(Duration::from_secs(1), probe).await.unwrap_or_default()
    }

    /// Resolves when the local addresses that reach the node change and some route remains.
    async fn changed(&mut self) {
        loop {
            self.poll.tick().await;
            let now = self.local_addresses().await;
            if self.observe(now) {
                return;
            }
        }
    }

    fn observe(&mut self, now: [Option<IpAddr>; 2]) -> bool {
        let before = self.local.replace(now);
        // Losing one family while the other remains may have taken the connection with it.
        before.is_some_and(|before| before != now) && now.iter().any(Option::is_some)
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_host_registration_once(
    cfg: &RelayHostConfig,
    link: &RelayLink,
    ctrl_sender: &mpsc::UnboundedSender<HostControlSignal>,
    ctrl_rx: &mut mpsc::UnboundedReceiver<HostControlSignal>,
    stop_rx: &mut watch::Receiver<bool>,
    status_slot: &Mutex<RelayHostStatus>,
    local_endpoints: &Arc<Mutex<HashSet<SocketAddr>>>,
    routes: &mut HostRoutes,
    route: &mut RouteWatch,
) -> Result<()> {
    let mut reg_msg = RelayMessage::new(RelayOp::Register);
    reg_msg.device_id = Some(cfg.device_id.hyphenated().to_string());
    reg_msg.owner_key = Some(cfg.owner_key.to_vec());
    if cfg.peer_assist != RelayPeerAssistMode::Off {
        reg_msg.assist = Some(true);
    }
    let (mut tls, reply) = tokio::select! {
        _ = stop_rx.changed() => return Ok(()),
        reply = cfg.credential.open_on(link, &cfg.endpoint, &cfg.trust, reg_msg, Duration::from_secs(12)) => reply?,
    };
    if reply.op == RelayOp::Error {
        return Err(cfg.credential.rejection(reply.error.as_deref()));
    }
    if reply.op != RelayOp::Registered {
        return Err(DeskError::invalid("中继注册响应无效"));
    }
    cfg.credential.require_capability(&reply)?;
    let retains = reply.capabilities.as_deref().is_some_and(|caps| caps.iter().any(|cap| cap == "retain"));
    let short_datagrams = reply.capabilities.as_deref().is_some_and(|caps| caps.iter().any(|cap| cap == "udp2"));
    let Some(registration) = reply.registration.filter(|s| s.len() == 64) else {
        return Err(DeskError::invalid("中继注册令牌无效"));
    };

    if *stop_rx.borrow() {
        return Ok(());
    }
    report_host_status(status_slot, cfg.on_status.as_ref(), RelayHostStatus::Online);

    // A node without `retain` already dropped whatever the previous registration carried.
    if !retains {
        routes.close();
    }
    routes.retained_until = None;
    routes.registered_at = Some(tokio::time::Instant::now());
    let HostRoutes { tcp_circuits, udp_leases, .. } = &mut *routes;
    let mut heartbeat = tokio::time::interval(Duration::from_secs(5));
    heartbeat.tick().await;
    let mut last_received = tokio::time::Instant::now();
    let mut idle_since = last_received;
    let mut partial = Vec::new();
    // A session watches its own transport and resumes it; only then does the stream end.
    let watched = matches!(tls, RelayStream::Tls(_));
    // After the route changes, the node must answer a ping by this time or the connection is redialed.
    let mut answer_by: Option<tokio::time::Instant> = None;

    let outcome: Result<()> = loop {
        tokio::select! {
            _ = stop_rx.changed() => {
                if *stop_rx.borrow() { break Ok(()); }
            }
            _ = route.changed() => {
                link.network_changed();
                if watched {
                    if let Err(e) = write_relay_message(&mut tls, &RelayMessage::new(RelayOp::Ping)).await {
                        break Err(e);
                    }
                    answer_by = Some(tokio::time::Instant::now() + Duration::from_secs(3));
                }
            }
            _ = async { tokio::time::sleep_until(answer_by.unwrap()).await }, if answer_by.is_some() => {
                break Err(DeskError::Network("中继登记连接无响应".into()));
            }
            Some(_) = tcp_circuits.join_next(), if !tcp_circuits.is_empty() => { idle_since=tokio::time::Instant::now(); }
            maybe_sig = ctrl_rx.recv() => {
                match maybe_sig {
                    Some(HostControlSignal::Retire {grace,stop,answer}) => {
                        let idle=tcp_circuits.is_empty() && udp_leases.is_empty() && idle_since.elapsed()>=grace;
                        if answer.send(idle).is_ok() && idle {
                            stop.send_replace(true);
                            break Ok(());
                        }
                    }
                    Some(HostControlSignal::EnableAssist {peer,secret}) => {
                        let lease=match peer {
                            Some(peer)=>udp_leases.values().find(|lease| lease.local==peer),
                            None if udp_leases.len()==1=>udp_leases.values().next(),
                            None=>None,
                        };
                        if let Some(lease)=lease {
                            let _=lease.tx.send(HostLeaseSignal::EnableAssist(secret));
                        }
                    }
                    Some(HostControlSignal::SendAssist { lease_id, candidates }) => {
                        let mut assist_msg = RelayMessage::new(RelayOp::Assist);
                        assist_msg.datagram_id = Some(lease_id.to_vec());
                        assist_msg.candidates = Some(candidates);
                        let _ = write_relay_message(&mut tls, &assist_msg).await;
                    }
                    Some(HostControlSignal::LeaseEnded(id)) => {
                        udp_leases.remove(&id);
                        idle_since=tokio::time::Instant::now();
                    }
                    None => break Ok(()),
                }
            }
            _ = heartbeat.tick() => {
                if watched && last_received.elapsed() > Duration::from_secs(12) {
                    break Err(DeskError::Network("中继登记连接无响应".into()));
                }
                if let Err(e) = write_relay_message(&mut tls, &RelayMessage::new(RelayOp::Ping)).await {
                    break Err(e);
                }
            }
            incoming_msg = read_relay_message_into(&mut tls, &mut partial, Duration::from_secs(50)) => {
                let msg = match incoming_msg {
                    Ok(m) => m,
                    Err(e) => break Err(e),
                };
                last_received = tokio::time::Instant::now();
                answer_by = None;
                match msg.op {
                    RelayOp::Pong => {}
                    RelayOp::Ping => {
                        let _ = write_relay_message(&mut tls, &RelayMessage::new(RelayOp::Pong)).await;
                    }
                    RelayOp::Incoming => {
                        if let Some(circuit_id) = msg.circuit_id.filter(|s| s.len() == 64)
                            && tcp_circuits.len() < 16
                        {
                            let c = cfg.clone();
                            let reg_tok = registration.clone();
                            let local_endpoints = local_endpoints.clone();
                            let link = if msg.bulk == Some(true) { link.bulk() } else { link.clone() };
                            tcp_circuits.spawn(async move {
                                let _ = forward_host_tcp(c, &link, reg_tok, circuit_id, &local_endpoints).await;
                            });
                        }
                    }
                    RelayOp::IncomingDatagram if !outbound_proxy::required(Scope::Relay) => {
                        let support = udp::PeerSupport::negotiated(&msg, &cfg.endpoint, cfg.peer_assist);
                        if let (Some(id_vec), Some(key_vec), Some(_udp_port)) = (
                            msg.datagram_id.filter(|v| v.len() == 16),
                            msg.datagram_key.filter(|v| v.len() == 32),
                            msg.udp_port.filter(|p| (1..=65_535).contains(p)),
                        ) && udp_leases.len() < 4
                        {
                            let mut lease_id = [0u8; 16];
                            lease_id.copy_from_slice(&id_vec);
                            if let std::collections::hash_map::Entry::Vacant(e) = udp_leases.entry(lease_id) {
                                let mut lease_key = [0u8; 32];
                                lease_key.copy_from_slice(&key_vec);
                                let lease_key = LeaseKey { key: lease_key, short: short_datagrams };
                                let Ok(route)=HostLease::open(cfg.local_port, lease_id, lease_key, support).await else {continue};
                                let Ok(local)=route.desktop.local_addr() else { continue };
                                let (lease_tx, lease_rx) = mpsc::unbounded_channel();
                                e.insert(HostLeaseControl {local,tx:lease_tx});
                                let c = cfg.clone();
                                let back_tx = ctrl_sender.clone();
                                let stop_sub = stop_rx.clone();
                                tokio::spawn(async move {
                                    let _ = run_host_udp_lease(c, route, lease_rx, back_tx.clone(), stop_sub).await;
                                    let _ = back_tx.send(HostControlSignal::LeaseEnded(lease_id));
                                });
                            }
                        }
                    }
                    RelayOp::PeerCandidates => {
                        if let (Some(id_vec), Some(cands)) = (msg.datagram_id.filter(|v| v.len() == 16), msg.candidates) {
                            let mut lease_id = [0u8; 16];
                            lease_id.copy_from_slice(&id_vec);
                            if let Some(lease) = udp_leases.get(&lease_id) {
                                let _ = lease.tx.send(HostLeaseSignal::PeerCandidates(cands));
                            }
                        }
                    }
                    RelayOp::DatagramClosed => {
                        if let Some(id_vec) = msg.datagram_id.filter(|v| v.len() == 16) {
                            let mut lease_id = [0u8; 16];
                            lease_id.copy_from_slice(&id_vec);
                            if let Some(lease) = udp_leases.remove(&lease_id) {
                                idle_since=tokio::time::Instant::now();
                                let _ = lease.tx.send(HostLeaseSignal::Close);
                            }
                        }
                    }
                    RelayOp::Error => {
                        break Err(cfg.credential.rejection(msg.error.as_deref()));
                    }
                    _ => {}
                }
            }
        }
    };

    let transient = matches!(outcome, Err(DeskError::Network(_)));
    if retains && transient && !*stop_rx.borrow() && !(routes.tcp_circuits.is_empty() && routes.udp_leases.is_empty()) {
        routes.retained_until = Some(tokio::time::Instant::now() + RELAY_HOST_RETAIN_GRACE);
    } else {
        routes.close();
    }
    outcome
}

struct LocalCircuit<'a> {
    address: SocketAddr,
    endpoints: &'a Mutex<HashSet<SocketAddr>>,
}

impl Drop for LocalCircuit<'_> {
    fn drop(&mut self) {
        self.endpoints.lock().unwrap().remove(&self.address);
    }
}

async fn forward_host_tcp(
    cfg: RelayHostConfig,
    link: &RelayLink,
    registration: String,
    circuit_id: String,
    local_endpoints: &Mutex<HashSet<SocketAddr>>,
) -> Result<()> {
    let mut accept = RelayMessage::new(RelayOp::Accept);
    accept.device_id = Some(cfg.device_id.hyphenated().to_string());
    accept.registration = Some(registration);
    accept.circuit_id = Some(circuit_id);
    let (mut remote, reply) = cfg.credential.open_on(link, &cfg.endpoint, &cfg.trust, accept, Duration::from_secs(12)).await?;
    if reply.op != RelayOp::Ready {
        if cfg.credential.uses_ticket() && reply.op == RelayOp::Error {
            return Err(cfg.credential.rejection(reply.error.as_deref()));
        }
        return Err(DeskError::Network("中继电路握手未就绪".into()));
    }
    let socket = bound_loopback_tcp()?;
    let address = socket.local_addr()?;
    local_endpoints.lock().unwrap().insert(address);
    let _circuit = LocalCircuit { address, endpoints: local_endpoints };
    let mut local = socket.connect(SocketAddr::from((Ipv4Addr::LOCALHOST, cfg.local_port))).await?;
    let _ = local.set_nodelay(true);
    let _ = tokio::io::copy_bidirectional(&mut local, &mut remote).await;
    Ok(())
}

async fn run_host_udp_lease(
    cfg: RelayHostConfig,
    route: HostLease,
    mut lease_rx: mpsc::UnboundedReceiver<HostLeaseSignal>,
    ctrl_tx: mpsc::UnboundedSender<HostControlSignal>,
    mut stop_rx: watch::Receiver<bool>,
) -> Result<()> {
    let net_udp = sockets::RelaySockets::open(&cfg.endpoint, cfg.peer_assist != RelayPeerAssistMode::Off).await?;

    let HostLease { id: lease_id, key: lease_key, support, desktop: local_udp } = route;
    let mut lease = udp::DatagramLease::new(net_udp, 1, lease_id, lease_key, cfg.on_peer_path.clone());
    lease.reporter.begin(Default::default(), cfg.peer_assist);
    lease.register(&[], support).await?;
    let mut peer_tick = tokio::time::interval(Duration::from_millis(50));
    let mut local_buf = [0u8; 2048];
    let mut net_buf = vec![0u8; 65536];

    loop {
        tokio::select! {
            _ = stop_rx.changed() => {
                if *stop_rx.borrow() { break; }
            }
            maybe_sig = lease_rx.recv() => {
                match maybe_sig {
                    Some(HostLeaseSignal::EnableAssist(secret)) => {
                        if lease.enable(secret, cfg.peer_assist, cfg.endpoint.is_loopback()) {
                            if let Some(candidates) = lease.publish() {
                                let _ = ctrl_tx.send(HostControlSignal::SendAssist { lease_id, candidates });
                            }
                            lease.start_checks().await;
                        }
                    }
                    Some(HostLeaseSignal::PeerCandidates(cands)) => lease.update_candidates(cands).await,
                    Some(HostLeaseSignal::Close) | None => break,
                }
            }
            local_pkt = local_udp.recv(&mut local_buf) => {
                let n = match local_pkt {
                    Ok(n) => n,
                    Err(e) if sockets::transient(&e) => continue,
                    Err(_) => break,
                };
                let inner = &local_buf[..n];
                if inner.is_empty() || inner.len() > MAX_DATAGRAM_PAYLOAD {
                    continue;
                }
                lease.send_media(inner).await;
            }
            candidates = desktop::Subscription::next(&mut lease.desktop) => lease.update_desktop(candidates).await,
            net_pkt = lease.socket.recv_from(&mut net_buf) => {
                let Ok((n, src)) = net_pkt else { break };
                if let Some(inner) = lease.receive(&net_buf[..n], src).await {
                    let _ = local_udp.send(&inner).await;
                }
            }
            _ = tokio::time::sleep_until(lease.announce_at) => lease.announce().await,
            _ = peer_tick.tick(), if lease.checking_peers() => lease.tick().await,
        }
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    use crate::relay::RelayDatagram;
    use std::net::Ipv6Addr;
    use tokio::time::Instant;
    #[tokio::test]
    async fn host_binding_retries_loss_with_fresh_sequences_until_verified_downlink() {
        for short in [false, true] {
            let node = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            let desktop = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            let cfg = RelayHostConfig {
                endpoint: RelayEndpoint::parse(&format!("tls://{}", node.local_addr().unwrap())).unwrap(),
                device_id: Uuid::new_v4(),
                owner_key: [2; 32],
                credential: RelayCredential::AccessKey([1; 32]),
                trust: RelayTrust::System,
                local_port: desktop.local_addr().unwrap().port(),
                peer_assist: RelayPeerAssistMode::Off,
                on_status: None,
                on_peer_path: None,
            };
            let (_lease, lease_rx) = mpsc::unbounded_channel();
            let (tx, _ctrl) = mpsc::unbounded_channel();
            let (stop, rx) = watch::channel(false);
            let key = LeaseKey { key: [3; 32], short };
            let id = [4; 16];
            let route = HostLease::open(cfg.local_port, id, key, Default::default()).await.unwrap();
            let task = tokio::spawn(run_host_udp_lease(cfg, route, lease_rx, tx, rx));
            let mut buf = [0; 2048];
            let mut binding = None;
            let deadline = Instant::now() + Duration::from_secs(3);
            for sequence in 1..=if short { 2 } else { 4 } {
                let (n, src) = tokio::time::timeout_at(deadline, node.recv_from(&mut buf)).await.unwrap().unwrap();
                assert_eq!(*binding.get_or_insert(src), src);
                assert_eq!(RelayDatagram::is_short(&buf[..n]), short);
                let packet = RelayDatagram::decode(&buf[..n], &key).unwrap();
                assert_eq!(packet, RelayDatagram { side: 1, downstream: false, sequence, id, payload: vec![] });
                if sequence == 1 {
                    node.send_to(b"QDR1invalid", src).await.unwrap();
                } else if short {
                    let reply = RelayDatagram { side: 1, downstream: true, sequence: 1, id, payload: vec![42] };
                    node.send_to(&reply.encode_for(&key).unwrap(), src).await.unwrap();
                    assert_eq!(tokio::time::timeout_at(deadline, desktop.recv(&mut buf)).await.unwrap().unwrap(), 1);
                    assert_eq!(buf[0], 42);
                }
            }
            assert!(tokio::time::timeout(Duration::from_millis(750), node.recv_from(&mut buf)).await.is_err());
            stop.send(true).unwrap();
            task.await.unwrap().unwrap();
        }
    }

    #[tokio::test]
    async fn route_watch_reports_only_a_route_from_another_address() {
        let mut watch = RouteWatch::new(&RelayEndpoint { host: "127.0.0.1".into(), port: 9 });
        assert_eq!(watch.local_addresses().await, [Some(IpAddr::V4(Ipv4Addr::LOCALHOST)), None]);
        let wifi = Some(IpAddr::V4(Ipv4Addr::new(192, 168, 1, 20)));
        let cellular = Some(IpAddr::V4(Ipv4Addr::new(10, 40, 3, 7)));
        let v6 = Some(IpAddr::V6(Ipv6Addr::new(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1)));
        // The first observation is the baseline, and with no route left there is nothing to redial.
        assert!(!watch.observe([wifi, v6]));
        assert!(!watch.observe([wifi, v6]));
        assert!(!watch.observe([None, None]));
        assert!(watch.observe([wifi, v6]));
        // Either family may carry the connection, so a change or loss in one is enough.
        assert!(watch.observe([cellular, v6]));
        assert!(watch.observe([None, v6]));
        assert!(!watch.observe([None, v6]));
        assert!(watch.observe([cellular, v6]));
    }
}
