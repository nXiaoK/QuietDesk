use super::account::{AccountSlot, Membership, Snapshot};
use super::route_history::{History, Reason, RoundTripObserver};
use openssl::{memcmp, sha::Sha256};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::relay::{
    RelayCredential, RelayEndpoint, RelayHostConfig, RelayHostRegistration, RelayNodeInspection, RelayPeerAssistMode, RelayTrust, RelayViewerBridge,
    RelayViewerConfig, inspect_relay_node, parse_access_key,
};
use quietdesk_core::tls;
use quietdesk_core::tls::SecureStream;
use quietdesk_core::wire::Message;
use quietdesk_desktop_native::local_relay::Node as LocalNode;
use serde::{Deserialize, Deserializer, Serialize};
use std::io;
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::net::{TcpListener, TcpStream};
use tokio::task::JoinHandle;
use uuid::Uuid;

const REFRESH: Duration = Duration::from_secs(1);

#[derive(Clone)]
pub(super) struct Node {
    pub id: String,
    pub name: String,
    pub endpoint: RelayEndpoint,
    access_key: [u8; 32],
    pin: Option<[u8; 32]>,
}

impl std::fmt::Debug for Node {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SyncedRelayNode").finish_non_exhaustive()
    }
}

impl PartialEq for Node {
    fn eq(&self, other: &Self) -> bool {
        self.same_transport(other)
    }
}

impl Node {
    fn from_local(node: &LocalNode) -> Option<Self> {
        if node.disabled {
            return None;
        }
        let RelayCredential::AccessKey(access_key) = node.credential() else {
            return None;
        };
        let pin = match node.trust().ok()? {
            RelayTrust::System => None,
            RelayTrust::Fingerprint(pin) => Some(pin),
            _ => return None,
        };
        Some(Self { id: node.id.clone(), name: node.name.clone(), endpoint: node.endpoint().ok()?, access_key, pin })
    }

    fn trust(&self) -> RelayTrust {
        self.pin.map_or(RelayTrust::System, RelayTrust::Fingerprint)
    }

    fn credential(&self) -> RelayCredential {
        RelayCredential::AccessKey(self.access_key)
    }

    fn same_transport(&self, other: &Self) -> bool {
        self.id == other.id && self.endpoint == other.endpoint && self.pin == other.pin && memcmp::eq(&self.access_key, &other.access_key)
    }
}

pub(super) fn decode_nodes<'de, D: Deserializer<'de>>(deserializer: D) -> std::result::Result<Vec<Node>, D::Error> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct RelayConfig {
        id: String,
        name: String,
        address: String,
        access_key: String,
        #[serde(default, rename = "certSHA256")]
        fingerprint: Option<String>,
    }
    let configs = Option::<Vec<serde_json::Value>>::deserialize(deserializer)?.unwrap_or_default();
    let mut nodes: Vec<Node> = Vec::new();
    for config in configs.into_iter().take(8) {
        let Ok(config) = serde_json::from_value::<RelayConfig>(config) else { continue };
        let Ok(endpoint) = RelayEndpoint::parse(&config.address) else { continue };
        let Ok(access_key) = parse_access_key(&config.access_key) else { continue };
        let pin = match RelayTrust::from_fingerprint(config.fingerprint.as_deref()) {
            Ok(RelayTrust::System) => None,
            Ok(RelayTrust::Fingerprint(digest)) => Some(digest),
            _ => continue,
        };
        if nodes.iter().any(|node| node.id == config.id || node.endpoint == endpoint) {
            continue;
        }
        nodes.push(Node { id: config.id, name: config.name, endpoint, access_key, pin });
    }
    Ok(nodes)
}

pub(super) fn scope_identity(server: &str, account: Uuid) -> [u8; 32] {
    let mut hash = Sha256::new();
    hash.update(server.as_bytes());
    hash.update(&[0]);
    hash.update(account.hyphenated().to_string().as_bytes());
    hash.finish()
}

pub(super) fn owner_key(storage_key: &[u8; 32]) -> [u8; 32] {
    let mut hash = Sha256::new();
    hash.update(b"QuietDesk Windows synced relay owner v1\0");
    hash.update(storage_key);
    hash.finish()
}

#[derive(Clone, Debug, Eq, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Reference {
    account: [u8; 32],
    node: String,
    pub device: Uuid,
}

impl Reference {
    pub fn new(account: [u8; 32], node: &Node, device: Uuid) -> Self {
        Self { account, node: node.id.clone(), device }
    }

    pub fn label(&self) -> String {
        format!("relay:{}", self.device.hyphenated())
    }

    pub fn for_device(&self, device: Uuid) -> Self {
        Self { device, ..self.clone() }
    }

    pub fn node<'a>(&self, member: &Membership, snapshot: &'a Snapshot) -> Option<&'a Node> {
        if member.relay_scope() != self.account {
            return None;
        }
        snapshot.relay_configs.iter().find(|node| node.id == self.node)
    }
}

#[derive(Clone)]
struct Selection {
    slot: AccountSlot,
    member: Membership,
    reference: Reference,
    node: Node,
}

fn unavailable() -> DeskError {
    DeskError::invalid("此中继节点已不可用，请重新选择节点。")
}

impl Selection {
    fn current(slot: AccountSlot, reference: Reference) -> Result<Self> {
        let snapshot = slot.get().and_then(|account| account.snapshot()).ok_or_else(unavailable)?;
        let member = snapshot.membership().ok_or_else(unavailable)?;
        let node = reference.node(&member, &snapshot).cloned().ok_or_else(unavailable)?;
        Ok(Self { slot, member, reference, node })
    }

    fn valid(&self) -> bool {
        self.slot.get().and_then(|account| account.snapshot()).is_some_and(|status| {
            status.membership().as_ref() == Some(&self.member) && status.relay_configs.iter().any(|current| self.node.same_transport(current))
        })
    }
}

pub(super) async fn probe(slot: AccountSlot, reference: Reference) -> Result<RelayNodeInspection> {
    let selected = Selection::current(slot, reference)?;
    let device = (!selected.reference.device.is_nil()).then_some(selected.reference.device);
    let result = inspect_relay_node(&selected.node.endpoint, &selected.node.credential(), &selected.node.trust(), device).await;
    if selected.valid() { result } else { Err(unavailable()) }
}

// A saved local target remains valid only while that exact entry is enabled.
// In particular, never look up an account node with the same ID or address.
struct LocalSelection {
    slot: AccountSlot,
    source: LocalNode,
}
impl LocalSelection {
    fn valid(&self) -> bool {
        !self.source.disabled && self.slot.local_relays().is_some_and(|s| s.nodes.contains(&self.source))
    }
}

#[derive(Clone)]
pub(super) struct Target {
    local: Option<Arc<LocalSelection>>,
    pub(super) application_only: bool,
    config: RelayViewerConfig,
    selected: Option<Selection>,
    alternatives: Vec<Node>,
    history: History<Node>,
}

impl Target {
    pub fn new(slot: AccountSlot, reference: Reference) -> Result<Self> {
        let selected = Selection::current(slot, reference)?;
        let config = Self::config(selected.node.endpoint.clone(), selected.node.credential(), selected.node.trust(), selected.reference.device);
        let alternatives = selected
            .slot
            .get()
            .and_then(|account| account.snapshot())
            .filter(|snapshot| snapshot.membership().as_ref() == Some(&selected.member))
            .map_or_else(Vec::new, |snapshot| snapshot.relay_configs.clone());
        Ok(Self { application_only: false, config, selected: Some(selected), local: None, alternatives, history: History::default() })
    }

    pub fn saved(slot: AccountSlot, node: &LocalNode, device: Uuid) -> Result<Self> {
        let local = Arc::new(LocalSelection { slot, source: node.clone() });
        if !local.valid() {
            return Err(DeskError::invalid("本机中继已更改或停用"));
        }
        let node = Node::from_local(node).filter(|_| !device.is_nil()).ok_or_else(unavailable)?;
        Ok(Self {
            application_only: false,
            local: Some(local),
            config: Self::config(node.endpoint.clone(), node.credential(), node.trust(), device),
            selected: None,
            alternatives: Vec::new(),
            history: History::default(),
        })
    }

    pub fn manual(address: &str, access_key: &str, fingerprint: &str, device: &str) -> Result<Self> {
        let endpoint = RelayEndpoint::parse(address.trim())?;
        let credential = RelayCredential::AccessKey(parse_access_key(access_key)?);
        let trust = RelayTrust::from_fingerprint(Some(fingerprint.trim()))?;
        let device =
            Uuid::parse_str(device.trim()).ok().filter(|device| !device.is_nil()).ok_or_else(|| DeskError::invalid("请输入被控端的中继设备标识（UUID）"))?;
        Ok(Self {
            application_only: false,
            local: None,
            config: Self::config(endpoint, credential, trust, device),
            selected: None,
            alternatives: Vec::new(),
            history: History::default(),
        })
    }

    fn config(endpoint: RelayEndpoint, credential: RelayCredential, trust: RelayTrust, device_id: Uuid) -> RelayViewerConfig {
        RelayViewerConfig { endpoint, credential, device_id, trust, udp_enabled: true, peer_assist: RelayPeerAssistMode::Automatic, on_peer_path: None }
    }

    pub fn label(&self) -> String {
        format!("relay:{}", self.config.device_id)
    }

    pub(super) async fn tools(&self) -> Result<Connection> {
        let selected = self.selected.as_ref().filter(|s| s.valid()).ok_or_else(unavailable)?.clone();
        let bridge = Arc::new(RelayViewerBridge::start(self.config.clone()).await?);
        if !selected.valid() {
            bridge.stop();
            return Err(unavailable());
        }
        Ok(Connection { local: None, selected: Some((selected.clone(), selected)), bridge, peer_direct: Default::default(), health: None, selection: None })
    }

    pub async fn connect(&self, key: &PairingKey) -> Result<(SecureStream, Message, Connection)> {
        let Some(anchor) = &self.selected else {
            if self.local.as_ref().is_some_and(|s| !s.valid()) {
                return Err(DeskError::invalid("本机中继已更改或停用"));
            }
            return Self::connect_candidate(self.config.clone(), None, self.local.clone(), None, key, self.application_only).await;
        };
        if !anchor.valid() {
            return Err(unavailable());
        }

        let nodes = std::iter::once(anchor.node.clone()).chain(self.alternatives.iter().filter(|node| *node != &anchor.node).cloned());
        let mut failure = unavailable();
        let mut fallback = None;
        for (node, reason) in self.history.ranked(nodes) {
            let selected = Selection { node: node.clone(), ..anchor.clone() };
            if !selected.valid() {
                continue;
            }
            let config = Self::config(node.endpoint.clone(), node.credential(), node.trust(), anchor.reference.device);
            let started = Instant::now();
            let selection = fallback.unwrap_or(reason);
            let health = Some((self.history.clone(), node.clone()));
            match Self::connect_candidate(config, Some((anchor.clone(), selected)), None, health, key, self.application_only).await {
                Ok((stream, hello, mut connection)) => {
                    self.history.connected(&node, started.elapsed());
                    connection.selection = Some(selection);
                    return Ok((stream, hello, connection));
                }
                Err(error) if error.is_retryable() => {
                    let reason = Reason::failed(&error);
                    self.history.failed(&node, reason);
                    fallback = Some(reason);
                    failure = error;
                }
                Err(error) => return Err(error),
            }
        }
        Err(failure)
    }

    async fn connect_candidate(
        mut config: RelayViewerConfig,
        selected: Option<(Selection, Selection)>,
        local: Option<Arc<LocalSelection>>,
        health: Option<(History<Node>, Node)>,
        key: &PairingKey,
        application_only: bool,
    ) -> Result<(SecureStream, Message, Connection)> {
        let peer_direct = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let current = peer_direct.clone();
        config.on_peer_path = Some(Arc::new(move |path| {
            current.store(matches!(path, quietdesk_core::relay::RelayPeerPathState::Direct(_)), std::sync::atomic::Ordering::Release);
        }));
        let bridge = Arc::new(RelayViewerBridge::start(config).await?);
        let connection = Connection { selected, local, bridge, peer_direct, health, selection: None };
        let connect = async {
            let tcp = connection.bridge.connect_tcp().await?;
            let (stream, hello) = quietdesk_desktop_native::applications::open(tcp, key, None, application_only).await?;
            if !connection.active() {
                return Err(unavailable());
            }
            Ok((stream, hello))
        };
        let (stream, hello) = tokio::select! {
            result = connect => result?,
            () = connection.withdrawn() => return Err(unavailable()),
        };
        Ok((stream, hello, connection))
    }
}

pub(super) struct Connection {
    local: Option<Arc<LocalSelection>>,
    selected: Option<(Selection, Selection)>,
    health: Option<(History<Node>, Node)>,
    pub selection: Option<Reason>,
    pub bridge: Arc<RelayViewerBridge>,
    peer_direct: Arc<std::sync::atomic::AtomicBool>,
}

impl Connection {
    pub(super) fn session_link(&self) -> quietdesk_desktop_native::session::Link {
        use quietdesk_desktop_native::session::{Link, Path};
        let mut link = Link::default();
        link.begin(if self.selected.is_some() { Path::Owned } else { Path::Manual }.into());
        link.routing(quietdesk_core::outbound_proxy::required(quietdesk_core::outbound_proxy::Scope::Relay), self.selection);
        link.peer_direct(self.direct_media());
        link
    }

    pub(super) fn direct_media(&self) -> bool {
        self.peer_direct.load(std::sync::atomic::Ordering::Acquire)
    }

    pub(super) fn active(&self) -> bool {
        self.local.as_ref().is_none_or(|s| s.valid()) && self.selected.as_ref().is_none_or(|(anchor, current)| anchor.valid() && current.valid())
    }

    pub fn observe(&self) -> Option<RoundTripObserver> {
        self.health.as_ref().map(|(history, node)| history.observe(node.clone()))
    }

    pub fn ended(&self, end: &quietdesk_core::viewer::ViewerEnd) {
        if let Some((history, node)) = &self.health {
            history.ended(node, end);
        }
    }

    pub async fn withdrawn(&self) {
        if self.local.is_none() && self.selected.is_none() {
            return std::future::pending().await;
        }
        while self.active() {
            tokio::time::sleep(REFRESH).await;
        }
        self.bridge.stop();
    }
}

struct Registration {
    member: Option<Membership>,
    node: Node,
    relay: Arc<RelayHostRegistration>,
}

impl Registration {
    fn valid(&self, slot: &AccountSlot) -> bool {
        match &self.member {
            Some(member) => {
                slot.synced_relay_enabled()
                    && slot
                        .get()
                        .and_then(|a| a.current_snapshot())
                        .is_some_and(|s| s.membership().as_ref() == Some(member) && s.relay_configs.contains(&self.node))
            }
            None => slot
                .local_relays()
                .is_some_and(|s| s.enabled && s.id == Some(self.relay.device_id()) && s.nodes.iter().filter_map(Node::from_local).any(|n| n == self.node)),
        }
    }
}

impl Drop for Registration {
    fn drop(&mut self) {
        self.relay.stop();
    }
}

pub(super) struct HostRelay {
    slot: AccountSlot,
    listener: TcpListener,
    active: Arc<Mutex<Vec<Registration>>>,
    task: JoinHandle<()>,
}

impl HostRelay {
    pub async fn open(slot: AccountSlot, device: Option<Uuid>, share_port: u16) -> io::Result<Self> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        let port = listener.local_addr()?.port();
        let active = Arc::new(Mutex::new(Vec::new()));
        let task = tokio::spawn(reconcile(slot.clone(), device, share_port, port, active.clone()));
        Ok(Self { slot, listener, active, task })
    }

    pub async fn accept(&self) -> io::Result<TcpStream> {
        Ok(self.listener.accept().await?.0)
    }

    pub fn registration_for(&self, peer: SocketAddr) -> Option<Arc<RelayHostRegistration>> {
        self.active.lock().unwrap().iter().find(|entry| entry.relay.owns_local_endpoint(peer) && entry.valid(&self.slot)).map(|entry| entry.relay.clone())
    }

    // Only the relay that carried the connection may disclose the local
    // registration ID. Ordinary account sessions retain their original ID.
    pub fn account_device_id(&self) -> Option<Uuid> {
        self.active.lock().unwrap().iter().find(|entry| entry.member.is_some() && entry.valid(&self.slot)).map(|entry| entry.relay.device_id())
    }
}

impl Drop for HostRelay {
    fn drop(&mut self) {
        self.task.abort();
        self.active.lock().unwrap().clear();
    }
}

async fn reconcile(slot: AccountSlot, device: Option<Uuid>, share_port: u16, port: u16, active: Arc<Mutex<Vec<Registration>>>) {
    let mut ticks = tokio::time::interval(REFRESH);
    ticks.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        ticks.tick().await;
        let mut registrations = active.lock().unwrap();
        if !slot.sharing_on(share_port) {
            registrations.clear();
            continue;
        }
        registrations.retain(|entry| entry.valid(&slot));
        let mut candidates = Vec::new();
        if let Some(store) = slot.local_relays().filter(|s| s.enabled)
            && let Some(id) = store.id
        {
            candidates.extend(store.nodes.iter().filter_map(Node::from_local).map(|n| (None, n, id, store.key)));
        }
        if slot.synced_relay_enabled()
            && let Some(device) = device.filter(|id| !id.is_nil())
            && let Some(account) = slot.get()
            && let Some(snapshot) = account.current_snapshot()
            && let Some(member) = snapshot.membership()
        {
            candidates.extend(snapshot.relay_configs.iter().cloned().map(|n| (Some(member.clone()), n, device, account.synced_relay_owner())));
        }
        for (member, node, device, owner_key) in candidates {
            if registrations.iter().any(|entry| entry.member == member && entry.node.id == node.id) {
                continue;
            }
            let relay = RelayHostRegistration::start(RelayHostConfig {
                endpoint: node.endpoint.clone(),
                credential: node.credential(),
                device_id: device,
                owner_key,
                local_port: port,
                trust: node.trust(),
                peer_assist: RelayPeerAssistMode::Automatic,
                on_status: None,
                on_peer_path: None,
            });
            let relay = Arc::new(relay);
            if member.is_none() {
                slot.observe_local_host(&node.id, &relay);
            }
            registrations.push(Registration { member, node, relay });
        }
    }
}

/// An invalid frame is a fixture failure, not evidence that the relay closed the circuit.
async fn check_circuit_closed(stream: &mut (impl tokio::io::AsyncRead + Unpin), phase: &str, limit: Duration) -> std::result::Result<(), String> {
    tokio::time::timeout(limit, async {
        loop {
            match quietdesk_core::wire::read_message(stream).await {
                Ok(Some(_)) => continue,
                Ok(None) | Err(DeskError::Network(_)) => return Ok(()),
                Err(error) => return Err(format!("invalid relay frame during {phase}: {error}")),
            }
        }
    })
    .await
    .map_err(|_| format!("relay circuit still open after {phase}"))?
}

/// Checks the signed account snapshot and native pairing path using disposable loopback services.
pub fn verify_relay_sync(manifest: &str, password: &str, mut control: impl FnMut(&str) -> std::result::Result<(), String>) -> std::result::Result<(), String> {
    use super::account::{Account, ShareState};
    use super::app::network_runtime;
    use quietdesk_core::account::AccountBridge;
    use quietdesk_core::messages::{Hello, StreamSettings};
    use quietdesk_core::wire::{self, MessageKind};
    use serde_json::json;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::task::JoinSet;

    // Each forced transport loss can consume the full relay/mux.rs RESUME_FOR
    // window. Keep both waits bounded inside the 130 s wincheck process limit.
    const RESUME_WINDOW: Duration = Duration::from_secs(30);
    const DISCONNECT_LIMIT: Duration = RESUME_WINDOW.saturating_add(Duration::from_secs(5));
    let transfer_limit = Duration::from_secs(55) + 2 * RESUME_WINDOW;

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Fixture {
        origin: String,
        fingerprint: String,
        username: String,
        endpoint: String,
        #[serde(rename = "certSHA256")]
        pin: String,
        alternative: String,
    }

    let fixture: Fixture = serde_json::from_str(manifest).map_err(|_| "invalid relay sync fixture manifest")?;
    let endpoint = RelayEndpoint::parse(&fixture.endpoint).map_err(|error| error.to_string())?;
    let alternate = RelayEndpoint::parse(&fixture.alternative).map_err(|error| error.to_string())?;
    if !fixture.origin.starts_with("https://127.0.0.1:") || endpoint.host != "127.0.0.1" || alternate.host != "127.0.0.1" {
        return Err("relay sync check requires isolated loopback services".into());
    }
    let pin = RelayTrust::from_fingerprint(Some(&fixture.pin)).map_err(|error| error.to_string())?;
    let root = std::env::temp_dir().join(format!("QuietDesk-RelaySyncCheck-{}", Uuid::new_v4()));
    let result = network_runtime().block_on(async {
        let device = Uuid::new_v4();
        let login = |role: &'static str, native_id| {
            let root = &root;
            let fixture = &fixture;
            async move {
                let key = *PairingKey::generate().map_err(|error| error.to_string())?.bytes();
                let account = Account::new_in(root.join(role), key, format!("Synthetic {role}"), "", true, ShareState::default(), native_id)
                    .map_err(|_| "could not start isolated account helper")?;
                account
                    .request("account.server.set", json!({"url":fixture.origin,"fingerprint":fixture.fingerprint}))
                    .map_err(|_| "could not pin fixture account service")?;
                account
                    .request("account.login.password", json!({"username":fixture.username,"password":password}))
                    .map_err(|_| "could not log in to fixture account")?;
                account.wake();
                let status = tokio::time::timeout(Duration::from_secs(25), async {
                    loop {
                        if let Some(status) = account.snapshot()
                            && status.membership().is_some()
                            && status.relay_configs.len() == 2
                        {
                            break status;
                        }
                        tokio::time::sleep(Duration::from_millis(100)).await;
                    }
                })
                .await;
                if let Ok(status) = status {
                    Ok::<_, String>((account, status))
                } else {
                    account.stop();
                    Err(format!("{role} did not receive the signed relay configuration"))
                }
            }
        };
        let (host, host_status) = login("host", Some(device)).await?;
        let (viewer, status) = match login("viewer", None).await {
            Ok(value) => value,
            Err(error) => {
                host.stop();
                return Err(error);
            }
        };
        let checked = async {
            let node = status.relay_configs.iter().find(|node| node.endpoint == endpoint).ok_or("missing primary signed relay")?;
            let other = status.relay_configs.iter().find(|node| node.endpoint == alternate).ok_or("missing alternative signed relay")?;
            let pin_matches = matches!((node.trust(), pin), (RelayTrust::Fingerprint(left), RelayTrust::Fingerprint(right)) if left == right);
            if node.endpoint != endpoint || !pin_matches {
                return Err("signed relay configuration did not match the fixture address and certificate".into());
            }
            let member = status.membership().ok_or("missing signed-in membership")?;
            let reference = Reference::new(member.relay_scope(), node, device);
            let alternative = Reference::new(member.relay_scope(), other, device);
            let viewer_slot = AccountSlot::fixture(viewer.clone());
            let host_slot = AccountSlot::fixture(host.clone());
            if probe(viewer_slot.clone(), reference.clone()).await.map_err(|error| error.to_string())?.device_online != Some(false) {
                return Err("relay reported a registration before native opt-in and sharing".into());
            }
            let mut incorrect_pin = node.pin.unwrap_or_default();
            incorrect_pin[0] ^= 1;
            if inspect_relay_node(&node.endpoint, &node.credential(), &RelayTrust::Fingerprint(incorrect_pin), Some(device)).await.is_ok() {
                return Err("relay accepted a different leaf certificate pin".into());
            }
            host_slot.set_synced_relay_enabled(true);
            let pairing = PairingKey::generate().map_err(|error| error.to_string())?;
            // Keep the real signed registration and paired transport while giving Wine a synthetic
            // desktop peer. The interactive host requires Windows WTS session information.
            let direct = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.map_err(|error| error.to_string())?;
            let port = direct.local_addr().map_err(|error| error.to_string())?.port();
            let relay = HostRelay::open(host_slot.clone(), Some(device), port).await.map_err(|error| error.to_string())?;
            let acceptor = tls::Acceptor::new(&pairing).map_err(|error| error.to_string())?;
            let hello_bytes = Arc::new(
                Message::json(
                    MessageKind::Hello,
                    &json!({
                        "version": wire::VERSION, "name": "Synthetic paired host", "deviceID": device,
                        "width": 1280, "height": 720, "canControl": false, "settings": StreamSettings::new(1280, 30, 3),
                    }),
                )
                .and_then(|hello| hello.framed())
                .map_err(|error| error.to_string())?,
            );
            let host_task = tokio::spawn(async move {
                let mut peers = JoinSet::new();
                loop {
                    tokio::select! {
                        result = relay.accept() => {
                            let Ok(tcp) = result else { break };
                            let (acceptor, hello) = (acceptor.clone(), hello_bytes.clone());
                            peers.spawn(async move {
                                let mut stream = acceptor.accept(tcp).await?;
                                stream.write_all(&hello).await?;
                                tokio::io::copy(&mut stream, &mut tokio::io::sink()).await?;
                                Ok::<_, DeskError>(())
                            });
                        }
                        Some(_) = peers.join_next(), if !peers.is_empty() => {}
                    }
                }
            });
            let transfer = async {
                host_slot.share(ShareState { sharing: true, port, udp: false, lan: Vec::new() });
                loop {
                    let state = probe(viewer_slot.clone(), reference.clone()).await.map_err(|error| error.to_string())?;
                    if state.device_online == Some(true)
                        && probe(viewer_slot.clone(), alternative.clone()).await.map_err(|error| error.to_string())?.device_online == Some(true)
                    {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(150)).await;
                }
                let host_device = loop {
                    if let Some(device) = viewer.snapshot().and_then(|snapshot| {
                        snapshot.devices.iter().find(|entry| entry.device.uuid == host_status.device.uuid).map(|entry| entry.device.clone())
                    }) {
                        break device;
                    }
                    tokio::time::sleep(Duration::from_millis(150)).await;
                };
                let personal = super::account_routes::ViewerTarget::new(viewer.clone(), member.clone(), host_device.nid, Some(host_device.uuid), None, None);
                personal.verify_legacy_peer(host_device).await?;
                let target = Target::new(viewer_slot.clone(), reference.clone()).map_err(|error| error.to_string())?;
                let access_only = RelayViewerBridge::start(target.config.clone()).await.map_err(|error| error.to_string())?;
                let raw = access_only.connect_tcp().await.map_err(|error| error.to_string())?;
                if quietdesk_core::account_exchange::request_account(raw, &viewer, host_status.device.uuid).await.is_ok() {
                    return Err("access-key relay accepted an account exchange".into());
                }
                drop(access_only);
                let bad_pairing = PairingKey::generate().map_err(|error| error.to_string())?;
                if target.connect(&bad_pairing).await.is_ok() {
                    return Err("relay access key bypassed Windows pairing-code admission".into());
                }
                let (mut stream, message, live) = target.connect(&pairing).await.map_err(|error| error.to_string())?;
                let hello: Hello = message.read_json().map_err(|error| error.to_string())?;
                if hello.device_id != Some(device) {
                    return Err("the paired stream did not enter the expected Windows host".into());
                }
                control("capacity")?;
                check_circuit_closed(&mut stream, "capacity", DISCONNECT_LIMIT).await?;
                drop(live);
                let capacity_trial = Target::new(viewer_slot.clone(), reference.clone()).map_err(|error| error.to_string())?;
                let (_, message, replacement) = capacity_trial.connect(&pairing).await.map_err(|error| error.to_string())?;
                let hello: Hello = message.read_json().map_err(|error| error.to_string())?;
                if hello.device_id != Some(device) || replacement.selection != Some(Reason::Capacity) {
                    return Err("primary capacity rejection did not switch to the same device".into());
                }
                drop(replacement);
                control("recovery")?;
                loop {
                    if probe(viewer_slot.clone(), reference.clone()).await.is_ok_and(|state| state.device_online == Some(true)) {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(150)).await;
                }
                let (mut stream, _, live) = target.connect(&pairing).await.map_err(|error| error.to_string())?;
                control("outage")?;
                check_circuit_closed(&mut stream, "outage", DISCONNECT_LIMIT).await?;
                live.ended(&DeskError::Network("fixture circuit interrupted".into()).into());
                drop(live);
                let (alternate_stream, message, alternate_route) = target.connect(&pairing).await.map_err(|error| error.to_string())?;
                let hello: Hello = message.read_json().map_err(|error| error.to_string())?;
                if hello.device_id != Some(device)
                    || alternate_route.health.as_ref().map(|(_, node)| node) != Some(other)
                    || alternate_route.selection != Some(Reason::Interrupted)
                {
                    return Err("outage did not select the authorized alternative for the same device".into());
                }
                drop((alternate_stream, alternate_route));
                control("recovery")?;
                loop {
                    if probe(viewer_slot.clone(), reference.clone()).await.is_ok_and(|state| state.device_online == Some(true)) {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(150)).await;
                }

                use quietdesk_core::outbound_proxy::{self, Scope};
                let proxy = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.map_err(|error| error.to_string())?;
                let proxy_port = proxy.local_addr().map_err(|error| error.to_string())?.port();
                outbound_proxy::configure(&json!({"relay":{"protocol":"connect","host":"127.0.0.1","port":proxy_port}}));
                if !outbound_proxy::required(Scope::Relay) {
                    return Err("fixture did not enable mandatory relay proxy".into());
                }
                let mut proxy_socket = {
                    let connect = target.connect(&pairing);
                    tokio::pin!(connect);
                    tokio::select! {
                        result = proxy.accept() => result.map_err(|error| error.to_string())?.0,
                        _ = &mut connect => return Err("mandatory relay proxy was bypassed".into()),
                    }
                };
                let mut remaining = Vec::new();
                proxy_socket.read_to_end(&mut remaining).await.map_err(|error| error.to_string())?;
                drop(proxy);
                if target.connect(&pairing).await.is_ok() {
                    return Err("required proxy failure reached the otherwise healthy relay".into());
                }
                outbound_proxy::configure(&json!({}));
                let fresh = Target::new(viewer_slot.clone(), reference).map_err(|error| error.to_string())?;
                let (mut stream, _, live) = fresh.connect(&pairing).await.map_err(|error| error.to_string())?;
                if live.health.as_ref().map(|(_, node)| node) != Some(node) {
                    return Err("primary relay did not recover after restart".into());
                }
                control("delete")?;
                live.withdrawn().await;
                if !matches!(target.connect(&pairing).await, Err(DeskError::Invalid(_))) {
                    return Err("old connection reference survived config deletion".into());
                }
                // The real relay must close the paired circuit after live removal.
                check_circuit_closed(&mut stream, "config deletion", Duration::from_secs(10)).await
            };
            let outcome = tokio::time::timeout(transfer_limit, transfer).await;
            host_task.abort();
            let _ = host_task.await;
            outcome.map_err(|_| "relay sync session or withdrawal timed out")?
        }
        .await;
        viewer.stop();
        host.stop();
        checked
    });
    let _ = super::account::remove_check_directory(root);
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[tokio::test]
    #[ignore = "requires a disposable loopback Go relay"]
    async fn local_registration_and_pairing_without_account() {
        use super::super::{account::ShareState, local_relays::Store};
        use quietdesk_core::{
            messages::StreamSettings,
            wire::{MessageKind, VERSION},
        };
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        tokio::time::timeout(Duration::from_secs(40), async {
            let root = std::path::PathBuf::from(std::env::var("QUIETDESK_ISOLATED_RELAY").unwrap());
            let access = std::fs::read_to_string(root.join("access.txt")).unwrap();
            let cert = quietdesk_core::relay::RelayNodeCertificate::from_bytes(&std::fs::read(root.join("test.pem")).unwrap()).unwrap();
            let pin = cert.fingerprint_sha256().replace(':', "");
            let node = LocalNode::parse(Uuid::new_v4().to_string(), "Test".into(), "tls://127.0.0.1:56564", &access, Some(&pin)).unwrap();
            let mut local = Store::default().update(vec![node.clone()], true, false).unwrap();
            let id = local.id.unwrap();
            let slot = AccountSlot::for_gui();
            slot.set_local_relays(local.clone());
            let port = 41414;
            slot.share(ShareState { sharing: true, port, ..Default::default() });
            let relay = HostRelay::open(slot.clone(), None, port).await.unwrap();
            while slot.local_host_online(&node.id) != Some(true) {
                tokio::time::sleep(Duration::from_millis(80)).await;
            }
            assert!(relay.account_device_id().is_none());
            assert!(node.inspect(Some(id)).await.unwrap().device_online == Some(true));
            let pairing = PairingKey::generate().unwrap();
            let listener = tls::Acceptor::new(&pairing).unwrap();
            let target = Target::saved(slot.clone(), &node, id).unwrap();
            assert!(target.selected.is_none() && target.alternatives.is_empty());
            let host = async {
                let tcp = relay.accept().await.unwrap();
                assert!(relay.registration_for(tcp.peer_addr().unwrap()).is_some());
                let mut stream = listener.accept(tcp).await.unwrap();
                let hello = Message::json(
                    MessageKind::Hello,
                    &json!({"version":VERSION,"name":"Synthetic paired host","deviceID":id,
                    "width":1280,"height":720,"canControl":false,"settings":StreamSettings::new(1280,30,3)}),
                )
                .unwrap()
                .framed()
                .unwrap();
                stream.write_all(&hello).await.unwrap();
                assert_eq!(stream.read_u8().await.unwrap(), 65);
                stream.write_u8(66).await.unwrap();
                stream.shutdown().await.unwrap();
            };
            let viewer = async {
                let (mut tcp, _, connection) = target.connect(&pairing).await.unwrap();
                assert!(connection.selected.is_none() && connection.active());
                tcp.write_u8(65).await.unwrap();
                assert_eq!(tcp.read_u8().await.unwrap(), 66);
            };
            tokio::join!(host, viewer);
            local.nodes[0].disabled = true;
            assert!(Target::saved(slot.clone(), &local.nodes[0], id).is_err());
            slot.set_local_relays(local);
            assert!(matches!(target.connect(&pairing).await, Err(DeskError::Invalid(_))));
            while node.inspect(Some(id)).await.unwrap().device_online != Some(false) {
                tokio::time::sleep(Duration::from_millis(80)).await;
            }
            assert_ne!(slot.local_host_online(&node.id), Some(true));
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn relay_sync_requires_disconnect_and_rejects_malformed_or_stalled_streams() {
        let limit = Duration::from_millis(50);
        check_circuit_closed(&mut tokio::io::empty(), "eof", limit).await.unwrap();
        let mut invalid = &[0u8; 4][..];
        assert!(check_circuit_closed(&mut invalid, "bad frame", limit).await.unwrap_err().contains("invalid relay frame"));
        let (mut client, _peer) = tokio::io::duplex(16);
        assert_eq!(check_circuit_closed(&mut client, "outage", limit).await.unwrap_err(), "relay circuit still open after outage");
    }

    #[tokio::test]
    async fn saved_target_rechecks_local_storage_before_every_reconnect() {
        let slot = AccountSlot::for_gui();
        let node = LocalNode::parse(Uuid::new_v4().to_string(), "A".into(), "tls://127.0.0.1:1", &"42".repeat(32), Some(&"11".repeat(32))).unwrap();
        let initial = super::super::local_relays::Store::default().update(vec![node.clone()], false, false).unwrap();
        let key = PairingKey::generate().unwrap();
        let device = Uuid::new_v4();
        slot.set_local_relays(initial.clone());
        let target = Target::saved(slot.clone(), &node, device).unwrap();
        for edit in 0..3 {
            let mut changed = initial.clone();
            match edit {
                0 => changed.nodes[0].disabled = true,
                1 => changed.nodes[0].pin = Some("99".repeat(32)),
                _ => changed.nodes.clear(),
            }
            slot.set_local_relays(changed);
            assert!(matches!(target.connect(&key).await, Err(DeskError::Invalid(_))));
        }
    }

    #[test]
    fn manual_relay_uses_the_supplied_leaf_pin_and_target_without_an_account() {
        let key = "73".repeat(32);
        let pin = "5a".repeat(32);
        let device = Uuid::new_v4();
        let address = "tls://127.0.0.1:19443";
        let target = Target::manual(address, &key, &pin, &device.to_string()).unwrap();
        assert!(target.selected.is_none());
        assert_eq!(target.config.device_id, device);
        assert!(matches!(target.config.trust, RelayTrust::Fingerprint(digest) if digest == [0x5a; 32]));
        assert!(Target::manual(address, &key, "incomplete", &device.to_string()).is_err());
        assert!(Target::manual(address, &key, &pin, &Uuid::nil().to_string()).is_err());
    }

    #[tokio::test]
    async fn manual_relay_rejects_a_different_leaf_before_sending_credentials() {
        use openssl::asn1::Asn1Time;
        use openssl::hash::MessageDigest;
        use openssl::pkey::PKey;
        use openssl::rsa::Rsa;
        use openssl::ssl::{SslAcceptor, SslMethod};
        use openssl::x509::{X509, X509NameBuilder};
        use std::io::Read;

        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let address = format!("tls://{}", listener.local_addr().unwrap());
        let key = PKey::from_rsa(Rsa::generate(2048).unwrap()).unwrap();
        let mut name = X509NameBuilder::new().unwrap();
        name.append_entry_by_text("CN", "SYNTHETIC").unwrap();
        let name = name.build();
        let mut cert = X509::builder().unwrap();
        cert.set_subject_name(&name).unwrap();
        cert.set_issuer_name(&name).unwrap();
        cert.set_pubkey(&key).unwrap();
        cert.set_not_before(&Asn1Time::days_from_now(0).unwrap()).unwrap();
        cert.set_not_after(&Asn1Time::days_from_now(1).unwrap()).unwrap();
        cert.sign(&key, MessageDigest::sha256()).unwrap();
        let mut acceptor = SslAcceptor::mozilla_intermediate_v5(SslMethod::tls()).unwrap();
        acceptor.set_private_key(&key).unwrap();
        acceptor.set_certificate(&cert.build()).unwrap();
        acceptor.set_num_tickets(0).unwrap();
        let acceptor = acceptor.build();

        let target = Target::manual(&address, &"73".repeat(32), &"5a".repeat(32), &Uuid::new_v4().to_string()).unwrap();
        let pairing = PairingKey::generate().unwrap();
        // The capability probe and the first circuit open independent TLS connections.
        let serve_once = || async {
            let (tcp, _) = listener.accept().await.unwrap();
            let tcp = tcp.into_std().unwrap();
            let acceptor = acceptor.clone();
            tokio::task::spawn_blocking(move || {
                tcp.set_nonblocking(false).unwrap();
                tcp.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
                let mut stream = acceptor.accept(tcp).unwrap();
                assert!(!matches!(stream.read(&mut [0]), Ok(n) if n > 0));
            })
            .await
            .unwrap();
        };
        let (result, (), ()) =
            tokio::time::timeout(Duration::from_secs(8), async { tokio::join!(target.connect(&pairing), serve_once(), serve_once()) }).await.unwrap();
        assert!(matches!(result, Err(DeskError::Pairing(reason)) if reason.contains("指纹")));
    }

    #[test]
    fn missing_config_field_and_invalid_pin_keep_relay_unavailable() {
        assert!(super::super::account::verification_snapshot().relay_configs.is_empty());
        #[derive(Deserialize)]
        struct Configs(#[serde(deserialize_with = "decode_nodes")] Vec<Node>);
        let key = "73".repeat(32);
        let configs: Configs = serde_json::from_value(json!([
            {"id":"invalid", "name":"Bad pin", "address":"tls://relay.example:443", "accessKey":key, "certSHA256":"malformed"},
            {"id":"valid", "name":"Public CA", "address":"tls://relay.example:443", "accessKey":key}
        ]))
        .unwrap();
        assert_eq!(configs.0.len(), 1);
        assert!(matches!(configs.0[0].trust(), RelayTrust::System));
        assert!(!format!("{:?}", configs.0).contains(&key));
    }

    #[test]
    fn saved_reference_rechecks_account_and_current_node_without_storing_access_key() {
        let mut status = super::super::account::verification_snapshot();
        let member = status.membership().unwrap();
        let node = Node {
            id: "rc_fixtureNode".into(),
            name: "Fixture".into(),
            endpoint: RelayEndpoint::parse("tls://relay.example:443").unwrap(),
            access_key: [0x73; 32],
            pin: Some([0x5a; 32]),
        };
        let reference = Reference::new(member.relay_scope(), &node, Uuid::new_v4());
        status.relay_configs.push(node);
        assert!(reference.node(&member, &status).is_some());
        let serialized = serde_json::to_value(&reference).unwrap();
        let fields = serialized.as_object().unwrap();
        assert_eq!(fields.len(), 3);
        assert!(fields.contains_key("account") && fields.contains_key("node") && fields.contains_key("device"));
        status.account.as_mut().unwrap().id = Uuid::new_v4();
        assert!(reference.node(&status.membership().unwrap(), &status).is_none());
        status.relay_configs.clear();
        assert!(reference.node(&member, &status).is_none());
    }
}
