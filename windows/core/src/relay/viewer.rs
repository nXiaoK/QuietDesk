//! Local viewer bridge, TCP tunnel setup, and replaceable UDP leases.
use super::{
    LeaseKey, MAX_DATAGRAM_PAYLOAD, PeerGrant, RelayCredential, RelayEndpoint, RelayLink, RelayMessage, RelayOp, RelayPeerAssistMode, RelayPeerPathState,
    RelayStream, RelayTrust, bound_loopback_tcp, desktop, read_relay_message_into, sockets, udp, write_relay_message,
};
use super::{PeerObserver, budget, inspect_relay_node, known_mux_key, mux, mux_support_key, remember_mux_support};
use crate::error::{DeskError, Result};
use crate::outbound_proxy::{self, Scope};
use std::collections::HashMap;
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::net::{TcpListener, TcpStream, UdpSocket};
use tokio::sync::{mpsc, oneshot, watch};
use tokio::task::JoinSet;
use uuid::Uuid;

#[derive(Clone)]
pub struct RelayViewerConfig {
    pub endpoint: RelayEndpoint,
    pub credential: RelayCredential,
    pub device_id: Uuid,
    pub trust: RelayTrust,
    pub udp_enabled: bool,
    pub peer_assist: RelayPeerAssistMode,
    pub on_peer_path: Option<Arc<dyn Fn(RelayPeerPathState) + Send + Sync>>,
}

enum LeaseSignal {
    EnableAssist(PeerGrant),
    NetworkChanged,
}

type ViewerSetups = Mutex<HashMap<SocketAddr, oneshot::Sender<Result<()>>>>;

struct ViewerSetup<'a> {
    address: SocketAddr,
    pending: &'a ViewerSetups,
}

impl Drop for ViewerSetup<'_> {
    fn drop(&mut self) {
        self.pending.lock().unwrap().remove(&self.address);
    }
}

/// Nodes confirmed for tickets recently; each confirmation costs one TLS handshake before the bridge opens.
static TICKET_SUPPORT: Mutex<Vec<(String, std::time::Instant)>> = Mutex::new(Vec::new());
const TICKET_SUPPORT_TTL: Duration = Duration::from_secs(600);

fn ticket_support_key(endpoint: &RelayEndpoint, trust: &RelayTrust) -> Option<String> {
    // Explicit leaf certificates always require a fresh ticket capability check.
    (!matches!(trust, RelayTrust::Certificate(_))).then(|| mux_support_key(endpoint, trust))
}

fn ticket_support_known(endpoint: &RelayEndpoint, trust: &RelayTrust) -> bool {
    let Some(key) = ticket_support_key(endpoint, trust) else { return false };
    let mut known = TICKET_SUPPORT.lock().unwrap();
    known.retain(|(_, confirmed)| confirmed.elapsed() < TICKET_SUPPORT_TTL);
    known.iter().any(|(entry, _)| *entry == key)
}

fn remember_ticket_support(endpoint: &RelayEndpoint, trust: &RelayTrust) {
    let Some(key) = ticket_support_key(endpoint, trust) else { return };
    let mut known = TICKET_SUPPORT.lock().unwrap();
    known.retain(|(entry, _)| *entry != key);
    if known.len() >= 32 {
        known.remove(0);
    }
    known.push((key, std::time::Instant::now()));
}

fn forget_ticket_support(endpoint: &RelayEndpoint, trust: &RelayTrust) {
    if let Some(key) = ticket_support_key(endpoint, trust) {
        TICKET_SUPPORT.lock().unwrap().retain(|(entry, _)| *entry != key);
    }
}

pub struct RelayViewerBridge {
    pub(crate) peer_control: bool,
    local_port: u16,
    signal_tx: mpsc::UnboundedSender<LeaseSignal>,
    stop_tx: watch::Sender<bool>,
    last_error: Arc<Mutex<Option<String>>>,
    setups: Arc<ViewerSetups>,
    budget: budget::RelayBudget,
    link: RelayLink,
}

impl RelayViewerBridge {
    pub async fn start(config: RelayViewerConfig) -> Result<Self> {
        Self::start_with_mux_hint(config, false).await
    }

    pub async fn start_with_mux_hint(mut config: RelayViewerConfig, mux_hint: bool) -> Result<Self> {
        let budget = budget::RelayBudget::observe(&mut config);
        let link = RelayLink::default();
        if config.credential.uses_ticket() && !ticket_support_known(&config.endpoint, &config.trust) {
            let prepared = if mux_hint { mux::MuxClient::negotiate(&config.endpoint, &config.trust, &config.credential, true).await? } else { None };
            if let Some(session) = prepared {
                remember_mux_support(&config.endpoint, &config.trust);
                *link.session.lock().await = Some(session);
            } else {
                inspect_relay_node(&config.endpoint, &config.credential, &config.trust, None).await?;
            }
            remember_ticket_support(&config.endpoint, &config.trust);
        } else if !config.credential.uses_ticket() && known_mux_key(&config.endpoint, &config.trust).is_none() {
            // No reply an access-key viewer otherwise sees lists capabilities; this bridge's first circuits do not wait for the answer.
            let probe = config.clone();
            tokio::spawn(async move {
                let _ = inspect_relay_node(&probe.endpoint, &probe.credential, &probe.trust, None).await;
            });
        }
        let mut bound_pair = None;
        for _ in 0..4 {
            let tcp = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
            let port = tcp.local_addr()?.port();
            if !config.udp_enabled || outbound_proxy::required(Scope::Relay) {
                bound_pair = Some((tcp, None, port));
                break;
            }
            if let Ok(udp) = UdpSocket::bind((Ipv4Addr::LOCALHOST, port)).await {
                crate::datagram_transport::tune_media_socket((&udp).into());
                bound_pair = Some((tcp, Some(udp), port));
                break;
            }
        }
        let Some((tcp_listener, udp_socket, local_port)) = bound_pair else {
            return Err(DeskError::Network("无法绑定本机回环中继桥接端口".into()));
        };

        let peer_control = udp_socket.is_some() && config.peer_assist != RelayPeerAssistMode::Off;
        let (signal_tx, signal_rx) = mpsc::unbounded_channel();
        let (stop_tx, mut stop_rx) = watch::channel(false);
        let last_error = Arc::new(Mutex::new(None));
        let setups = Arc::new(ViewerSetups::default());
        let cfg_tcp = config.clone();
        let err_tcp = last_error.clone();
        let pending = setups.clone();
        let link_tcp = link.clone();
        tokio::spawn(async move {
            let mut forwarders = JoinSet::new();
            // The session dials control first; a circuit opened while one is live is video, bulk or a mapping.
            let mut light = None;
            loop {
                tokio::select! {
                    _ = stop_rx.changed() => {
                        if *stop_rx.borrow() { break; }
                    }
                    accepted = tcp_listener.accept() => {
                        let Ok((local_stream, address)) = accepted else { break };
                        let setup = pending.lock().unwrap().remove(&address);
                        let _ = local_stream.set_nodelay(true);
                        if forwarders.len() >= 16 {
                            if let Some(setup) = setup {
                                let _ = setup.send(Err(DeskError::Network("中继桥接连接过多".into())));
                            }
                            continue;
                        }
                        let c = cfg_tcp.clone();
                        let e = err_tcp.clone();
                        let link = link_tcp.clone();
                        let bulk = light.is_some();
                        let task = forwarders.spawn(async move {
                            forward_viewer_tcp(local_stream, &c, &link, bulk, setup, &e).await;
                        });
                        if !bulk {
                            light = Some(task.id());
                        }
                    }
                    Some(done) = forwarders.join_next_with_id(), if !forwarders.is_empty() => {
                        let id = match done {
                            Ok((id, ())) => id,
                            Err(error) => error.id(),
                        };
                        if light == Some(id) {
                            light = None;
                        }
                    }
                }
            }
            forwarders.abort_all();
        });

        if let Some(local_udp) = udp_socket {
            let mut stop_udp = stop_tx.subscribe();
            let err_udp = last_error.clone();
            let link_udp = link.clone();
            tokio::spawn(async move {
                // Cancellation must also interrupt DNS, ticket acquisition, signaling writes and backoff.
                tokio::select! {
                    biased;
                    _ = stop_udp.changed() => {}
                    _ = serve_viewer_udp(&local_udp, &config, &link_udp, signal_rx, &err_udp) => {
                        // Keep the loopback port reserved on a permanent rejection until this bridge closes.
                        let _ = stop_udp.changed().await;
                    }
                }
            });
        }

        Ok(Self { peer_control, local_port, signal_tx, stop_tx, last_error, setups, budget, link })
    }

    /// The relay still carries TCP when only probes have gone direct.
    pub fn video_limit(&self, committed_udp: bool) -> Option<i64> {
        self.budget.limit(committed_udp)
    }

    pub fn local_port(&self) -> u16 {
        self.local_port
    }

    /// Opens a connection at the same loopback port and returns the upstream circuit's setup result.
    pub async fn connect_tcp(&self) -> Result<TcpStream> {
        let socket = bound_loopback_tcp()?;
        let address = socket.local_addr()?;
        let (reply, ready) = oneshot::channel();
        self.setups.lock().unwrap().insert(address, reply);
        let _setup = ViewerSetup { address, pending: &self.setups };
        let stopped = || DeskError::Network("中继桥接已关闭".into());
        let mut stop = self.stop_tx.subscribe();
        tokio::select! {
            _ = stop.wait_for(|stopped| *stopped) => Err(stopped()),
            result = async {
                let tcp = socket.connect(SocketAddr::from((Ipv4Addr::LOCALHOST, self.local_port))).await?;
                ready.await.map_err(|_| stopped())??;
                Ok(tcp)
            } => result,
        }
    }

    pub fn last_error(&self) -> Option<String> {
        self.last_error.lock().unwrap().clone()
    }

    /// Subscribe only after this bridge was chosen by the connection attempt.
    /// Passing None detaches the viewer before a reconnect.
    pub fn observe_peer(&self, observer: Option<PeerObserver>) {
        self.link.peer_monitor.observe(observer);
    }

    pub fn enable_peer_assist(&self, secret: [u8; 32]) {
        self.authorize(secret.into());
    }

    pub(crate) fn media_recovery(&self) -> super::MediaRecovery {
        self.link.media_recovery.clone()
    }

    pub(crate) fn authorize(&self, grant: PeerGrant) {
        let _ = self.signal_tx.send(LeaseSignal::EnableAssist(grant));
    }

    pub fn notify_network_changed(&self) {
        self.link.network_changed();
        let _ = self.signal_tx.send(LeaseSignal::NetworkChanged);
    }

    pub fn stop(&self) {
        let _ = self.stop_tx.send(true);
    }
}

impl Drop for RelayViewerBridge {
    fn drop(&mut self) {
        self.stop();
    }
}

impl RelayViewerConfig {
    fn request_error(&self, code: Option<&str>) -> DeskError {
        let message = RelayMessage::error_description(code);
        match code {
            Some("offline") => DeskError::RelayOffline(message),
            Some("capacity") => DeskError::RelayCapacity(message),
            Some("timeout" | "storage") => DeskError::Network(message),
            _ => {
                forget_ticket_support(&self.endpoint, &self.trust);
                self.credential.rejection(code)
            }
        }
    }
}

async fn open_viewer_tcp(cfg: &RelayViewerConfig, link: &RelayLink, bulk: bool) -> Result<RelayStream> {
    let mut req = RelayMessage::new(RelayOp::Connect);
    req.device_id = Some(cfg.device_id.hyphenated().to_string());
    req.bulk = bulk.then_some(true);
    let link = &if bulk { link.bulk() } else { link.clone() };
    let (remote, reply) = cfg.credential.open_on(link, &cfg.endpoint, &cfg.trust, req, Duration::from_secs(12)).await?;
    match reply.op {
        RelayOp::Ready => Ok(remote),
        RelayOp::Error => Err(cfg.request_error(reply.error.as_deref())),
        _ => Err(DeskError::invalid("中继连接握手返回意外状态")),
    }
}

async fn forward_viewer_tcp(
    mut local: TcpStream,
    cfg: &RelayViewerConfig,
    link: &RelayLink,
    bulk: bool,
    mut setup: Option<oneshot::Sender<Result<()>>>,
    last_error: &Mutex<Option<String>>,
) {
    let opening = open_viewer_tcp(cfg, link, bulk);
    let result = if let Some(waiter) = &mut setup {
        tokio::select! {
            _ = waiter.closed() => return,
            result = opening => result,
        }
    } else {
        opening.await
    };
    match result {
        Ok(mut remote) => {
            if setup.is_none_or(|reply| reply.send(Ok(())).is_ok()) {
                let _ = tokio::io::copy_bidirectional(&mut local, &mut remote).await;
            }
        }
        Err(err) => {
            *last_error.lock().unwrap() = Some(err.to_string());
            if let Some(setup) = setup {
                let _ = setup.send(Err(err));
            }
        }
    }
}

// The authenticated desktop session outlives individual node leases. Never carry
// a lease key, endpoint, relay or peer sequence window across a lease boundary.
#[derive(Default)]
struct ViewerUdpState {
    grant: Option<PeerGrant>,
    received: bool,
}

async fn serve_viewer_udp(
    local_udp: &UdpSocket,
    cfg: &RelayViewerConfig,
    link: &RelayLink,
    mut signals: mpsc::UnboundedReceiver<LeaseSignal>,
    last_error: &Mutex<Option<String>>,
) {
    let mut state = ViewerUdpState::default();
    let mut backoff_ms = 250;
    loop {
        state.received = false;
        link.media_recovery.poll(tokio::time::Instant::now(), false, false);
        let Err(error) = run_viewer_udp_lease(local_udp, cfg, link, &mut signals, &mut state).await else { return };
        *last_error.lock().unwrap() = Some(error.to_string());
        if let Some(callback) = &cfg.on_peer_path {
            callback(RelayPeerPathState::Relay);
        }
        if !matches!(error, DeskError::Network(_) | DeskError::RelayOffline(_) | DeskError::RelayCapacity(_)) {
            return;
        }
        if state.received {
            backoff_ms = 250;
        }
        tokio::time::sleep(Duration::from_millis(backoff_ms)).await;
        backoff_ms = (backoff_ms * 2).min(8_000);
    }
}

async fn run_viewer_udp_lease(
    local_udp: &UdpSocket,
    cfg: &RelayViewerConfig,
    link: &RelayLink,
    signal_rx: &mut mpsc::UnboundedReceiver<LeaseSignal>,
    state: &mut ViewerUdpState,
) -> Result<()> {
    let mut local_buf = [0u8; 2048];
    // No allocation, reconnect or ticket refresh without a new local datagram.
    let (first_len, mut client_addr) = loop {
        tokio::select! {
            signal = signal_rx.recv() => match signal {
                Some(LeaseSignal::EnableAssist(grant)) => state.grant = Some(grant),
                Some(LeaseSignal::NetworkChanged) => {}
                None => return Ok(()),
            },
            first = local_udp.recv_from(&mut local_buf) => {
                if first.as_ref().is_err_and(sockets::transient) { continue; }
                let (n, addr) = first?;
                if (1..=MAX_DATAGRAM_PAYLOAD).contains(&n) {
                    break (n, addr);
                }
            }
        }
    };
    if !cfg.udp_enabled || outbound_proxy::required(Scope::Relay) {
        return Ok(());
    }
    let net_udp = sockets::RelaySockets::open(&cfg.endpoint, cfg.peer_assist != RelayPeerAssistMode::Off).await?;

    let mut req = RelayMessage::new(RelayOp::Datagram);
    req.device_id = Some(cfg.device_id.hyphenated().to_string());
    if cfg.peer_assist != RelayPeerAssistMode::Off {
        req.assist = Some(true);
    }
    let (mut tls, ready) = cfg.credential.open_on(link, &cfg.endpoint, &cfg.trust, req, Duration::from_secs(10)).await?;
    if ready.op == RelayOp::Error {
        return Err(cfg.request_error(ready.error.as_deref()));
    }
    if ready.op != RelayOp::DatagramReady {
        return Err(DeskError::invalid("中继未返回 datagramReady"));
    }
    cfg.credential.require_capability(&ready)?;
    let support = udp::PeerSupport::negotiated(&ready, &cfg.endpoint, cfg.peer_assist);
    let Some(id_vec) = ready.datagram_id.filter(|v| v.len() == 16) else {
        return Err(DeskError::invalid("中继 datagramID 无效"));
    };
    let Some(key_vec) = ready.datagram_key.filter(|v| v.len() == 32) else {
        return Err(DeskError::invalid("中继 datagramKey 无效"));
    };
    let mut lease_id = [0u8; 16];
    lease_id.copy_from_slice(&id_vec);
    let mut lease_key = [0u8; 32];
    lease_key.copy_from_slice(&key_vec);
    let lease_key = LeaseKey { key: lease_key, short: ready.capabilities.as_deref().is_some_and(|caps| caps.iter().any(|cap| cap == "udp2")) };

    let mut lease = udp::DatagramLease::new(net_udp, 0, lease_id, lease_key, cfg.on_peer_path.clone());
    lease.reporter.begin(link.peer_monitor.clone(), cfg.peer_assist);
    let mut resume = state.grant.clone().map(LeaseSignal::EnableAssist);
    lease.register(&local_buf[..first_len], support).await?;

    let mut heartbeat = tokio::time::interval(Duration::from_secs(15));
    heartbeat.tick().await;
    let mut peer_tick = tokio::time::interval(Duration::from_millis(50));
    let mut net_buf = vec![0u8; 65536];

    let mut partial = Vec::new();
    loop {
        tokio::select! {
            maybe_sig = async {
                if resume.is_some() { resume.take() } else { signal_rx.recv().await }
            } => {
                if outbound_proxy::required(Scope::Relay) { return Ok(()); }
                let starting = match maybe_sig {
                    Some(LeaseSignal::EnableAssist(grant)) => {
                        state.grant = Some(grant.clone());
                        if !lease.enable(grant, cfg.peer_assist, cfg.endpoint.is_loopback()) { continue; }
                        true
                    }
                    Some(LeaseSignal::NetworkChanged) => {
                        lease.network_changed().await;
                        false
                    }
                    None => break,
                };
                if let Some(candidates) = lease.publish() {
                    let mut msg = RelayMessage::new(RelayOp::Assist);
                    msg.datagram_id = Some(lease_id.to_vec());
                    msg.candidates = Some(candidates);
                    write_relay_message(&mut tls, &msg).await?;
                }
                if starting { lease.start_checks().await; }
            }
            local_pkt = local_udp.recv_from(&mut local_buf) => {
                if local_pkt.as_ref().is_err_and(sockets::transient) { continue; }
                let (n, src) = local_pkt?;
                let inner = &local_buf[..n];
                if inner.is_empty() || inner.len() > MAX_DATAGRAM_PAYLOAD {
                    continue;
                }
                client_addr = src;
                lease.send_media(inner).await;
            }
            candidates = desktop::Subscription::next(&mut lease.desktop) => lease.update_desktop(candidates).await,
            net_pkt = lease.socket.recv_from(&mut net_buf) => {
                let (n, src) = net_pkt?;
                if let Some(inner) = lease.receive(&net_buf[..n], src).await {
                    let _ = local_udp.send_to(&inner, client_addr).await;
                }
                state.received = lease.registered;
            }
            ctrl_msg = read_relay_message_into(&mut tls, &mut partial, Duration::from_secs(60)) => {
                let msg = ctrl_msg?;
                match msg.op {
                    RelayOp::PeerCandidates => {
                        if msg.datagram_id.as_deref() == Some(&lease_id[..])
                            && let Some(cands) = msg.candidates
                        {
                            lease.update_candidates(cands).await;
                        }
                    }
                    RelayOp::DatagramClosed => return Err(DeskError::Network("中继 UDP 租约已关闭".into())),
                    RelayOp::Error => return Err(cfg.request_error(msg.error.as_deref())),
                    RelayOp::Ping => {
                        write_relay_message(&mut tls, &RelayMessage::new(RelayOp::Pong)).await?;
                    }
                    RelayOp::Pong => {}
                    _ => {}
                }
            }
            _ = heartbeat.tick() => {
                write_relay_message(&mut tls, &RelayMessage::new(RelayOp::Ping)).await?;
            }
            _ = tokio::time::sleep_until(lease.announce_at) => lease.announce().await,
            _ = peer_tick.tick(), if lease.checking_peers() => {
                lease.tick().await;
                lease.check_media_recovery(&link.media_recovery).await;
            }
        }
    }
    Ok(())
}
