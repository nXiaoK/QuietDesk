//! Account route ownership and authenticated viewer dialing.

use crate::account_bridge::{self, Kernel, account_error};
use crate::account_session::{self, IDSession, RouteKind};
use quietdesk_core::account::{
    AccountBridge, AccountCredential, AccountRelayRoute, AccountRoute, DeviceId, ExchangeRejection,
    ExchangeResult, RoutePlan, SessionId,
};
use quietdesk_core::account_exchange;
use quietdesk_core::account_relay::SharedRelay;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::outbound_proxy::{self, Scope};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::relay::{
    RelayCredential, RelayEndpoint, RelayPeerAssistMode, RelayTrust, RelayViewerBridge,
    RelayViewerConfig,
};
use quietdesk_core::relay_choice::{Picker, Selection as ManualRelay};
use quietdesk_core::reliability::Attempt;
use quietdesk_core::route_history::{History, Reason, RoundTripObserver};
use quietdesk_core::tls::{self, CredentialScope, SecureStream};
use quietdesk_core::traffic::{Tool, TrafficGrant, TrafficQuote};
use quietdesk_core::unattended_password::{PIN_INVALID, PIN_REQUIRED};
use quietdesk_core::viewer::{ViewerEnd, read_viewer_hello};
use quietdesk_core::wire::Message;
use serde::Deserialize;
use serde_json::{Value, json};
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::net::TcpStream;
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedCredential {
    pub id: Uuid,
    pub code: String,
    pub account_id: Uuid,
    pub peer: Uuid,
}

// Files multiplexed inside the desktop use its control channel even if
// video is direct over UDP. Determine the cost from the authorized route.
fn file_charge(route: &AccountRoute) -> Option<&'static str> {
    match route {
        AccountRoute::Relay(r) if r.exchange.as_ref().is_some_and(|e| !e.platform) => {
            Some("mutual")
        }
        AccountRoute::Relay(r) if r.owned.is_none() => Some("platform"),
        _ => None,
    }
}

pub struct AuthorizedRoute {
    pub file_charge: Option<&'static str>,
    traffic: Option<Box<TrafficQuote>>,
    kernel: Arc<Kernel>,
    owner: (Uuid, u64),
    peer: Uuid,
    pub endpoint: SocketAddr,
    pub credential: AccountCredential,
    pub label: String,
    pub relay: Option<Arc<RelayViewerBridge>>,
    pub allow_udp: bool,
    pub saved: Option<Value>,
    audit_route: String,
    id_session: Option<IDSession>,
    selection: Option<Selection>,
    shared: Option<SharedRelay>,
}

impl AuthorizedRoute {
    pub fn exchange_link(&self) -> Option<&SharedRelay> {
        self.shared.as_ref()
    }

    pub fn shared_relay(&self) -> bool {
        self.shared.is_some()
    }

    pub fn proxied_direct(&self) -> bool {
        direct_route(&self.audit_route) && outbound_proxy::required(Scope::Direct)
    }

    pub async fn invalidated(&self) {
        if let Some(session) = &self.id_session {
            session.invalidated().await;
        } else {
            let cutoff = match &self.selection {
                Some(selection) => selection.cutoff,
                None => match self.kernel.peer_cutoff(self.owner, self.peer) {
                    Some(cutoff) => cutoff,
                    None => return,
                },
            };
            self.kernel
                .wait_removed(self.owner, self.peer, cutoff)
                .await;
        }
    }

    pub fn relay_picker(&self, nid: DeviceId, attempt: &Attempt) -> Option<Picker> {
        let selection = self.selection.as_ref()?;
        let AccountRoute::Relay(route) = &selection.route else {
            return None;
        };
        if self.id_session.is_some()
            || self.credential.scope != CredentialScope::Full
            || route.device_id != self.peer
        {
            return None;
        }
        let (owner, peer, cutoff) = (self.owner, self.peer, selection.cutoff);
        let state = self.kernel.states();
        let exchange = state.borrow().exchange_relay();
        let valid = move || {
            let current = state.borrow();
            current.may_switch(owner, nid, peer, cutoff) && (!exchange || current.exchange_relay())
        };
        if !valid() {
            return None;
        }
        attempt.relay_picker(self.kernel.clone(), nid, route, exchange, valid)
    }

    pub fn selection(&self) -> Option<&'static str> {
        self.selection
            .as_ref()
            .map(|selection| selection.reason.label())
    }

    pub fn diagnostic_route(&self) -> &'static str {
        match self.audit_route.as_str() {
            "lan" | PUBLIC_DIRECT => "direct",
            _ => "relay",
        }
    }

    pub fn round_trip_observer(&self) -> Option<RoundTripObserver> {
        self.selection
            .as_ref()
            .map(|selection| selection.history.observe(selection.route.clone()))
    }

    pub fn ended(&self, end: &ViewerEnd) {
        if let Some(selection) = &self.selection {
            selection.history.ended(&selection.route, end);
        }
    }

    pub fn report(&mut self, started_at: i64, result: &'static str) {
        if let Some(session) = &mut self.id_session {
            session.finish(result);
            return;
        }
        let kernel = self.kernel.clone();
        let owner = self.owner;
        let route = self.audit_route.clone();
        let peer = self.peer;
        crate::RUNTIME.spawn_blocking(move || {
            if kernel.states().borrow().owner() == Some(owner) {
                let _ = kernel.request("account.session.report", json!({
                    "peer": peer, "role": "viewer", "mode": "account", "route": route,
                    "startedAt": started_at, "endedAt": now().max(started_at), "result": result, "reason": ""
                }));
            }
        });
    }
}

pub struct FileRoute(AuthorizedRoute);

impl FileRoute {
    pub async fn quote(&self, bytes: Option<u64>) -> Result<Option<TrafficQuote>> {
        let Some(mut q) = self.0.traffic.as_deref().cloned() else {
            return Ok(None);
        };
        let state =
            account_session::call(&self.0.kernel, "account.relayHub", json!({"action":"read"}))
                .await?;
        if state["preferences"]["ownOnly"] != false
            || (!q.grant.platform && (state["consume"] != true || state["canConsume"] != true))
        {
            return Err(DeskError::invalid("仅直连与自有节点，或互助消费已关闭"));
        }
        let number = |v: &Value| {
            v.as_str()
                .and_then(|s| s.parse::<u64>().ok())
                .map(|v| v.to_string())
                .ok_or_else(|| DeskError::invalid("流量报价无效"))
        };
        q.available = number(&state["available"])?;
        q.platform_daily = number(&state["platformDaily"])?;
        q.platform_remaining = number(&state["platformRemaining"])?;
        q.threshold = number(&state["preferences"]["threshold"])?;
        q.grant.estimate = bytes.map_or_else(|| "-1".into(), |n| n.to_string());
        q.second = bytes.is_none_or(|n| q.exceeds(n));
        Ok(Some(q))
    }

    pub async fn connect(&self) -> Result<SecureStream> {
        let tcp = dial_route(
            self.0.endpoint,
            self.0.relay.as_deref(),
            direct_route(&self.0.audit_route),
        )
        .await?;
        tls::connect_trusted_files_on(tcp, self.0.credential.id, &self.0.credential.key).await
    }

    pub async fn invalidated(&self) {
        let mut states = self.0.kernel.states();
        let seconds = self.0.credential.exp.saturating_sub(now()).max(0) as u64;
        tokio::select! {
            _ = self.0.invalidated() => {}
            _ = states.wait_for(|state| state.owner() != Some(self.0.owner)) => {}
            _ = tokio::time::sleep(Duration::from_secs(seconds)) => {}
        }
    }
}

struct CachedGrant {
    route: AccountRoute,
    credential: AccountCredential,
}

struct Selection {
    route: AccountRoute,
    cutoff: i64,
    reason: Reason,
    history: History<AccountRoute>,
}

struct ViewerOwner {
    kernel: Arc<Kernel>,
    owner: (Uuid, u64),
    peer: Option<(Uuid, i64)>,
}

#[derive(Default)]
pub struct ViewerRoutes {
    owner: Mutex<Option<ViewerOwner>>,
    cached: Mutex<Option<CachedGrant>>,
    history: History<AccountRoute>,
    proxy_fence: AtomicBool,
}

impl ViewerRoutes {
    pub fn new(nid: DeviceId) -> Self {
        let viewer = Self::default();
        if let Ok(kernel) = account_bridge::active() {
            let owner = kernel.states().borrow().owner();
            if let Some(owner) = owner {
                let _ = viewer.bind(&kernel, owner, kernel.member(nid));
            }
        }
        viewer
    }

    fn allows_attempt(&self, route: &AccountRoute) -> bool {
        if requires_proxy(route) {
            self.proxy_fence.store(true, Ordering::Release);
            true
        } else {
            !self.proxy_fence.load(Ordering::Acquire)
        }
    }

    fn bind(
        &self,
        kernel: &Arc<Kernel>,
        owner: (Uuid, u64),
        peer: Option<Uuid>,
    ) -> Result<Option<i64>> {
        let mut binding = self.owner.lock().unwrap();
        let binding = binding.get_or_insert_with(|| ViewerOwner {
            kernel: kernel.clone(),
            owner,
            peer: None,
        });
        if !Arc::ptr_eq(&binding.kernel, kernel) || binding.owner != owner {
            return Err(invalidated());
        }
        if let Some((expected, cutoff)) = binding.peer {
            if peer != Some(expected)
                || kernel
                    .peer_cutoff(owner, expected)
                    .is_none_or(|value| value > cutoff)
            {
                return Err(invalidated());
            }
            return Ok(Some(cutoff));
        }
        let Some(peer) = peer else { return Ok(None) };
        let cutoff = kernel.peer_cutoff(owner, peer).ok_or_else(invalidated)?;
        binding.peer = Some((peer, cutoff));
        Ok(Some(cutoff))
    }

    fn ranked(&self, routes: &[AccountRoute]) -> Vec<(AccountRoute, Reason)> {
        self.history.ranked_account_routes(
            routes,
            self.proxy_fence.load(Ordering::Acquire),
            requires_proxy,
            Clone::clone,
        )
    }
}

fn invalidated() -> DeskError {
    DeskError::Pairing("设备已被移出账号，或此设备已退出登录".into())
}

pub fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}

struct RouteSocket {
    endpoint: SocketAddr,
    label: String,
    audit_route: String,
    shared: Option<SharedRelay>,
    relay: Option<Arc<RelayViewerBridge>>,
    allow_udp: bool,
}

async fn dial_route(
    endpoint: SocketAddr,
    relay: Option<&RelayViewerBridge>,
    direct: bool,
) -> Result<TcpStream> {
    if let Some(relay) = relay {
        return relay.connect_tcp().await;
    }
    if direct {
        return outbound_proxy::connect(
            Scope::Direct,
            &endpoint.ip().to_string(),
            endpoint.port(),
            Duration::from_millis(1500),
        )
        .await;
    }
    tokio::time::timeout(Duration::from_millis(1500), TcpStream::connect(endpoint))
        .await
        .map_err(|_| DeskError::Network("连接对端超时".into()))?
        .map_err(DeskError::from)
}

impl RouteSocket {
    async fn dial(&self) -> Result<TcpStream> {
        if self.shared.is_some() && outbound_proxy::required(Scope::Relay) {
            return Err(DeskError::Network("中继需要通过代理接入".into()));
        }
        dial_route(
            self.endpoint,
            self.relay.as_deref(),
            direct_route(&self.audit_route),
        )
        .await
    }

    async fn control(
        &self,
        credential: &AccountCredential,
        application_only: bool,
    ) -> Result<(SecureStream, Message)> {
        Self::authenticate(self.dial().await?, credential, application_only).await
    }

    async fn authenticate(
        tcp: TcpStream,
        credential: &AccountCredential,
        application_only: bool,
    ) -> Result<(SecureStream, Message)> {
        let mut stream = if application_only {
            tls::connect_application_on(tcp, &credential.key, Some(credential.id)).await?
        } else {
            tls::connect_trusted_on(tcp, credential.id, &credential.key).await?
        };
        let hello = read_viewer_hello(&mut stream, application_only).await?;
        Ok((stream, hello))
    }
}

fn requires_proxy(route: &AccountRoute) -> bool {
    match route {
        AccountRoute::Lan { .. } | AccountRoute::PublicDirect { .. } => {
            outbound_proxy::required(Scope::Direct)
        }
        AccountRoute::Relay(_) => outbound_proxy::required(Scope::Relay),
    }
}

const PUBLIC_DIRECT: &str = "publicDirect";

/// Whether the route dials the host's own address, on its network or the published public one.
fn direct_route(audit_route: &str) -> bool {
    audit_route == "lan" || audit_route == PUBLIC_DIRECT
}

async fn open(
    kernel: &Arc<Kernel>,
    route: &AccountRoute,
    session: Option<&SessionId>,
    allow_udp: bool,
) -> Result<RouteSocket> {
    match route {
        AccountRoute::Lan { host, port } => {
            if *port == 0 {
                return Err(DeskError::invalid("对端共享端口无效"));
            }
            Ok(RouteSocket {
                endpoint: SocketAddr::new(*host, *port),
                label: if requires_proxy(route) {
                    "局域网直连 · 出站代理 · 代理端 DNS"
                } else {
                    "局域网直连"
                }
                .into(),
                audit_route: "lan".into(),
                shared: None,
                relay: None,
                allow_udp: allow_udp && !requires_proxy(route),
            })
        }
        AccountRoute::PublicDirect { host, port } => Ok(RouteSocket {
            endpoint: quietdesk_core::account::resolve_public_direct(host, *port).await?,
            label: "公网直连".into(),
            audit_route: PUBLIC_DIRECT.into(),
            shared: None,
            relay: None,
            allow_udp,
        }),
        AccountRoute::Relay(route) => {
            if let Some(hint) = &route.exchange {
                if (session.is_none() && !route.traffic.as_ref().is_some_and(|q| q.approved()))
                    || hint.session.as_ref() != session
                {
                    return Err(DeskError::invalid("此会话不能使用共享中继"));
                }
                let link =
                    SharedRelay::open(kernel.clone(), route, route.device_id, session).await?;
                return Ok(RouteSocket {
                    endpoint: link.endpoint(),
                    label: hint.label(),
                    audit_route: "relay".into(),
                    allow_udp: allow_udp && link.udp(),
                    relay: None,
                    shared: Some(link),
                });
            }
            let params = session.map_or_else(
                || json!({"uuid": route.device_id}),
                |sid| json!({"session": sid}),
            );
            let relay = open_relay(kernel, route, params, allow_udp).await?;
            Ok(RouteSocket {
                endpoint: SocketAddr::from((Ipv4Addr::LOCALHOST, relay.local_port())),
                label: if route.owned.is_some() {
                    "自有中继 · 免费"
                } else if outbound_proxy::required(Scope::Relay) {
                    "平台中继 · 出站代理 · 代理端 DNS"
                } else {
                    "平台中继"
                }
                .into(),
                audit_route: "relay".into(),
                shared: None,
                relay: Some(Arc::new(relay)),
                allow_udp: allow_udp
                    && route.udp != Some(false)
                    && !outbound_proxy::required(Scope::Relay),
            })
        }
    }
}

async fn open_relay(
    kernel: &Arc<Kernel>,
    route: &AccountRelayRoute,
    params: Value,
    allow_udp: bool,
) -> Result<RelayViewerBridge> {
    let endpoint = RelayEndpoint::parse(&route.endpoint)?;
    let trust = RelayTrust::from_fingerprint(route.cert_sha256.as_deref())?;
    let kernel = kernel.clone();
    let expected = route.clone();
    let credential = RelayCredential::viewer_ticket(move |purpose| {
        let kernel = kernel.clone();
        let expected = expected.clone();
        let mut params = params.clone();
        expected.select_ticket(&mut params);
        if let (Some(id), Some(op)) = (&expected.relay_attempt, purpose) {
            params["relayAttempt"] = Value::from(id.clone());
            params["purpose"] = Value::from(op);
        }
        async move {
            let ticket = account_session::decode_ticket(
                account_session::call(&kernel, "relay.viewerTicket", params).await?,
            )?;
            if !account_session::same_relay(&ticket.route, &expected) {
                return Err(DeskError::invalid("平台中继线路已变化"));
            }
            Ok(ticket.ticket)
        }
    });
    RelayViewerBridge::start_with_mux_hint(
        RelayViewerConfig {
            endpoint,
            credential,
            device_id: route.device_id,
            trust,
            udp_enabled: allow_udp && route.udp != Some(false),
            peer_assist: RelayPeerAssistMode::On,
            on_peer_path: None,
        },
        route.mux1,
    )
    .await
}

#[derive(Clone, Copy)]
enum Destination {
    Viewer(DeviceId),
    Mapping(DeviceId),
    Files(Uuid),
}

struct Plan {
    nid: DeviceId,
    kernel: Arc<Kernel>,
    owner: (Uuid, u64),
    peer: Option<Uuid>,
    id_session: Option<IDSession>,
    routes: Vec<AccountRoute>,
    cutoff: Option<i64>,
}

/// The kernel does not wait for a reconnecting line once it has the host's public address to
/// offer. An attempt on such a plan that fails on the network is made once more on a plan without
/// the address, for which the kernel does wait.
fn retries_without_public_direct<T>(plan: &Plan) -> impl Fn(&Result<T>) -> bool + use<T> {
    let offered = plan
        .routes
        .iter()
        .any(|route| matches!(route, AccountRoute::PublicDirect { .. }));
    move |result| offered && matches!(result, Err(error) if error.is_retryable())
}

async fn get_plan(
    destination: Destination,
    viewer: Option<Arc<ViewerRoutes>>,
    public_direct: bool,
    selected: Option<ManualRelay>,
) -> Result<Plan> {
    tokio::task::spawn_blocking(move || {
        let kernel = account_bridge::active()?;
        kernel.refresh_state()?;
        let owner = kernel
            .states()
            .borrow()
            .owner()
            .ok_or_else(|| DeskError::invalid("尚未登录账号"))?;
        // A viewer that must go through its outbound proxy does not dial the host directly.
        let public_direct = public_direct && !outbound_proxy::required(Scope::Direct);
        let (nid, peer, mut params) = match destination {
            Destination::Viewer(nid) => {
                let peer = kernel.member(nid);
                let params = peer.map_or_else(
                    || json!({"nid": nid, "ticketRelay": true, "publicDirect": public_direct}),
                    |peer| json!({"uuid": peer, "ticketRelay": true, "publicDirect": public_direct}),
                );
                (Some(nid), peer, params)
            }
            Destination::Mapping(nid) => {
                let peer = kernel
                    .member(nid)
                    .ok_or_else(|| DeskError::invalid("设备 ID 会话不支持端口映射"))?;
                (
                    Some(nid),
                    Some(peer),
                    json!({"uuid": peer, "ticketRelay": true, "publicDirect": public_direct}),
                )
            }
            Destination::Files(peer) => {
                (None, Some(peer), json!({"uuid": peer, "ticketRelay": true, "publicDirect": public_direct}))
            }
        };
        if let Some(viewer) = &viewer {
            viewer.bind(&kernel, owner, peer)?;
            if !viewer.proxy_fence.load(Ordering::Acquire)
                && !outbound_proxy::required(Scope::Relay)
                && kernel.states().borrow().exchange_relay()
            {
                params["exchange"] = json!(true);
            }
        }
        if !matches!(destination, Destination::Viewer(_)) {
            let tool=if matches!(destination,Destination::Mapping(_)){Tool::Port}else{Tool::Files};
            params["tool"]=tool.request();
            params["exchange"]=json!(!outbound_proxy::required(Scope::Relay) && kernel.states().borrow().exchange_relay());
        }
        let route_plan: RoutePlan = if let Some(choice) = selected {
            let (Some(viewer), Destination::Viewer(nid), Some(peer)) = (&viewer, destination, peer) else {
                return Err(invalidated());
            };
            let cutoff = viewer.bind(&kernel, owner, Some(peer))?.ok_or_else(invalidated)?;
            let cached = viewer.cached.lock().unwrap();
            if !kernel.states().borrow().may_switch(owner, nid, peer, cutoff)
                || !cached.as_ref().is_some_and(|g| g.credential.scope == CredentialScope::Full)
            {
                return Err(invalidated());
            }
            let plan = choice.into_plan();
            let RoutePlan::Account { routes, .. } = &plan else { return Err(invalidated()) };
            let [AccountRoute::Relay(route)] = routes.as_slice() else { return Err(invalidated()) };
            if (route.owned.is_some() || route.exchange.is_some()) && params["exchange"] != true {
                return Err(invalidated());
            }
            plan
        } else {
            let payload = kernel.request("account.routes", params).map_err(account_error)?;
            serde_json::from_value(payload)
                .map_err(|_| DeskError::invalid("账号线路计划格式无效"))?
        };
        let (nid, peer, id_session, routes) = match route_plan {
            RoutePlan::Account { target, routes }
                if nid.is_none_or(|nid| nid == target.nid)
                    && peer.is_none_or(|peer| peer == target.uuid) =>
            {
                (target.nid, Some(target.uuid), None, routes)
            }
            RoutePlan::Code {
                target,
                session,
                routes,
            } if peer.is_none()
                && matches!(destination, Destination::Viewer(nid) if nid == target.nid) =>
            {
                (
                    target.nid,
                    None,
                    Some(IDSession::new(kernel.clone(), session, owner)),
                    routes,
                )
            }
            _ => return Err(DeskError::invalid("账号线路计划与目标不匹配")),
        };
        let cutoff = match &viewer {
            Some(viewer) => viewer.bind(&kernel, owner, peer)?,
            None => None,
        };
        Ok(Plan {
            nid,
            kernel,
            owner,
            peer,
            id_session,
            routes,
            cutoff,
        })
    })
    .await
    .map_err(|_| DeskError::platform("获取账号线路的线程中断"))?
}

fn rejection_message(rejection: &ExchangeRejection) -> String {
    match rejection.reason.as_str() {
        "bad_secret" => "验证码不正确，请向对方确认后重试。".into(),
        "locked" => {
            let minutes = rejection.retry_after.min(86_400).div_ceil(60).max(1);
            format!("对方因多次验证失败已暂时锁定，请在 {minutes} 分钟后重试。")
        }
        _ => rejection.message.clone(),
    }
}

fn rejection_result(rejection: &ExchangeRejection) -> &'static str {
    match rejection.reason.as_str() {
        "denied" => "denied",
        "locked" => "locked",
        _ => "failed",
    }
}

#[derive(Clone, Copy)]
pub struct ViewerTransport {
    pub allow_udp: bool,
    pub application_only: bool,
}

pub async fn viewer(
    nid: DeviceId,
    viewer: Arc<ViewerRoutes>,
    credentials: (Option<&str>, Option<&SavedCredential>),
    transport: ViewerTransport,
    mut selected: Option<ManualRelay>,
    waiting: impl Fn(),
    request_pin: impl Fn(bool) -> tokio::sync::oneshot::Receiver<String>,
) -> Result<(SecureStream, Message, AuthorizedRoute)> {
    let (secret, saved) = credentials;
    let manual = selected.is_some();
    let mut pin = String::new();
    let mut public_direct = true;
    loop {
        let plan = get_plan(
            Destination::Viewer(nid),
            Some(viewer.clone()),
            public_direct,
            selected.take(),
        )
        .await?;
        let retry = retries_without_public_direct(&plan);
        let result = if let (Some(peer), Some(cutoff)) = (plan.peer, plan.cutoff) {
            let kernel = plan.kernel.clone();
            let owner = plan.owner;
            let authorize_account = async {
                match connect_account(
                    plan,
                    &viewer,
                    peer,
                    cutoff,
                    transport,
                    &pin,
                    manual.then_some(&request_pin),
                )
                .await
                {
                    Ok(connected) => Ok(Some(connected)),
                    Err(AttemptError::Peer(reason))
                        if !manual
                            && matches!(reason.reason.as_str(), PIN_REQUIRED | PIN_INVALID) =>
                    {
                        pin = request_pin(reason.reason == PIN_INVALID)
                            .await
                            .map_err(|_| DeskError::Pairing("已取消连接".into()))?;
                        Ok(None)
                    }
                    Err(error) => Err(error.into_error()),
                }
            };
            match tokio::select! {
                biased;
                _ = kernel.wait_removed(owner, peer, cutoff) => return Err(invalidated()),
                result = authorize_account => result,
            } {
                Ok(None) => continue,
                Ok(Some(connected)) => return Ok(connected),
                Err(error) => Err(error),
            }
        } else {
            authorize(plan, Some(transport), secret, saved, &waiting, None)
                .await
                .and_then(|(route, connected)| {
                    let (stream, hello) =
                        connected.ok_or_else(|| DeskError::platform("账号连接尚未就绪"))?;
                    Ok((stream, hello, route))
                })
        };
        if !public_direct || !retry(&result) {
            return result;
        }
        public_direct = false;
    }
}

async fn connect_account(
    plan: Plan,
    viewer: &ViewerRoutes,
    peer: Uuid,
    cutoff: i64,
    transport: ViewerTransport,
    pin: &str,
    manual_pin: Option<&impl Fn(bool) -> tokio::sync::oneshot::Receiver<String>>,
) -> std::result::Result<(SecureStream, Message, AuthorizedRoute), AttemptError> {
    let Plan {
        nid,
        kernel,
        owner,
        routes,
        ..
    } = plan;
    if routes
        .iter()
        .any(|route| matches!(route, AccountRoute::Relay(relay) if relay.device_id != peer))
    {
        return Err(DeskError::invalid("账号中继线路的目标设备不一致").into());
    }
    let cached = viewer
        .cached
        .lock()
        .unwrap()
        .take()
        .filter(|grant| grant.credential.exp > now());
    let ordered = viewer.ranked(&routes);
    let mut old_peer = !ordered.is_empty();
    let mut failure = DeskError::Network("没有可用的账号线路".into());
    let mut fallback = None;
    for (route, reason) in ordered {
        if kernel
            .peer_cutoff(owner, peer)
            .is_none_or(|value| value > cutoff)
        {
            return Err(invalidated().into());
        }
        if !viewer.allows_attempt(&route) {
            continue;
        }

        let started = Instant::now();
        let attempt = async {
            // Activate only after binding a desktop to a current same-account member.
            let socket = if let AccountRoute::Relay(r) = &route
                && let Some(hint) = &r.exchange
            {
                let link = SharedRelay::open(kernel.clone(), r, peer, None).await?;
                RouteSocket {
                    endpoint: link.endpoint(),
                    label: hint.label(),
                    audit_route: "relay".into(),
                    allow_udp: transport.allow_udp && link.udp(),
                    relay: None,
                    shared: Some(link),
                }
            } else {
                open(&kernel, &route, None, transport.allow_udp).await?
            };
            if let Some(grant) = cached.as_ref().filter(|grant| grant.route == route) {
                let tcp = socket.dial().await?;
                match RouteSocket::authenticate(tcp, &grant.credential, transport.application_only)
                    .await
                {
                    Ok((stream, hello)) => {
                        return Ok((socket, grant.credential.clone(), stream, hello));
                    }
                    Err(DeskError::Pairing(_)) => {} // Renew an expired or discarded grant on the same endpoint.
                    Err(error) => return Err(error.into()),
                }
            }
            // A prepared choice is single-use. A PIN challenge must stay on
            // the already opened relay instead of obtaining an automatic plan.
            let mut answer = None;
            let (credential, _, _, _) = loop {
                let tcp = socket.dial().await?;
                let result = exchange(
                    &kernel,
                    tcp,
                    Some(peer),
                    nid,
                    None,
                    Some(answer.as_deref().unwrap_or(pin)),
                    &|| {},
                )
                .await;
                if let (Some(prompt), Err(AttemptError::Peer(reason))) = (manual_pin, &result)
                    && matches!(reason.reason.as_str(), PIN_REQUIRED | PIN_INVALID)
                {
                    answer = Some(
                        prompt(reason.reason == PIN_INVALID)
                            .await
                            .map_err(|_| DeskError::Pairing("已取消连接".into()))?,
                    );
                    continue;
                }
                break result?;
            };
            let (stream, hello) = socket
                .control(&credential, transport.application_only)
                .await?;
            Ok((socket, credential, stream, hello))
        }
        .await;

        let (socket, credential, stream, hello) = match attempt {
            Ok(connected) => connected,
            Err(AttemptError::Network(error, closed)) => {
                // Whatever answers on a published public address need not be the host.
                let closed = closed && !matches!(route, AccountRoute::PublicDirect { .. });
                old_peer &= closed;
                let reason = if closed {
                    Reason::OldPeer
                } else {
                    Reason::failed(&error)
                };
                viewer.history.failed(&route, reason);
                fallback = Some(reason);
                failure = error;
                continue;
            }
            Err(error) => return Err(error),
        };
        if kernel
            .peer_cutoff(owner, peer)
            .is_none_or(|value| value > cutoff)
        {
            return Err(invalidated().into());
        }
        viewer.history.connected(&route, started.elapsed());
        *viewer.cached.lock().unwrap() = Some(CachedGrant {
            route: route.clone(),
            credential: credential.clone(),
        });
        return Ok((
            stream,
            hello,
            AuthorizedRoute {
                file_charge: file_charge(&route),
                traffic: None,
                kernel,
                owner,
                peer,
                endpoint: socket.endpoint,
                credential,
                label: socket.label,
                relay: socket.relay,
                allow_udp: socket.allow_udp,
                saved: None,
                audit_route: socket.audit_route,
                id_session: None,
                selection: Some(Selection {
                    route,
                    cutoff,
                    reason: fallback.unwrap_or(reason),
                    history: viewer.history.clone(),
                }),
                shared: socket.shared,
            },
        ));
    }
    if old_peer {
        return Err(DeskError::Pairing(
            "对端版本不支持账号连接，请升级对端或改用配对码连接。".into(),
        )
        .into());
    }
    Err(failure.into())
}

enum ToolPrompt<'a> {
    Files(&'a Mutex<crate::account_files::Status>),
    Mapping(Option<&'a TrafficGrant>, &'a Mutex<Option<TrafficQuote>>),
}
impl ToolPrompt<'_> {
    async fn approve(&self, route: &mut AccountRelayRoute) -> Result<()> {
        if route.owned.is_some() {
            return Ok(());
        }
        let mut q = route
            .traffic
            .take()
            .ok_or_else(|| DeskError::invalid("缺少流量报价"))?;
        match self {
            Self::Files(status) => {
                q.validate(route, Tool::Files)?;
                let (first, second) = crate::account_files::confirm(status, (*q).clone()).await?;
                q.accept(first, second)?;
            }
            Self::Mapping(approval, pending) => {
                q.validate(route, Tool::Port)?;
                let mut expected = (*q).clone();
                expected.accept(true, true)?;
                if *approval != Some(&expected.grant) {
                    *pending.lock().unwrap() = Some(*q);
                    return Err(DeskError::invalid("请确认端口映射流量"));
                }
                *q = expected;
            }
        }
        route.traffic = Some(q);
        Ok(())
    }
}

async fn tools(destination: Destination, prompt: ToolPrompt<'_>) -> Result<AuthorizedRoute> {
    let plan = get_plan(destination, None, true, None).await?;
    let retry = retries_without_public_direct(&plan);
    let mut result = authorize(plan, None, None, None, || {}, Some(&prompt)).await;
    if retry(&result) {
        let plan = get_plan(destination, None, false, None).await?;
        result = authorize(plan, None, None, None, || {}, Some(&prompt)).await;
    }
    result.map(|(route, _)| route)
}

pub async fn mapping(
    nid: DeviceId,
    approval: Option<&TrafficGrant>,
    pending: &Mutex<Option<TrafficQuote>>,
) -> Result<AuthorizedRoute> {
    tools(
        Destination::Mapping(nid),
        ToolPrompt::Mapping(approval, pending),
    )
    .await
}

pub async fn files(peer: Uuid, status: &Mutex<crate::account_files::Status>) -> Result<FileRoute> {
    tools(Destination::Files(peer), ToolPrompt::Files(status))
        .await
        .map(FileRoute)
}

async fn authorize(
    plan: Plan,
    transport: Option<ViewerTransport>,
    secret: Option<&str>,
    saved: Option<&SavedCredential>,
    waiting: impl Fn(),
    prompt: Option<&ToolPrompt<'_>>,
) -> Result<(AuthorizedRoute, Option<(SecureStream, Message)>)> {
    let allow_udp = transport.is_some_and(|t| t.allow_udp);
    let application_only = transport.is_some_and(|t| t.application_only);
    let Plan {
        nid,
        kernel,
        owner,
        peer,
        mut id_session,
        routes,
        ..
    } = plan;
    let mut last_network_error = None;
    let mut closed_after_prefix = 0;
    let total = routes.len();
    let mut attempted_proxy = false;
    for mut route in routes {
        let proxied = requires_proxy(&route);
        if attempted_proxy && !proxied {
            continue;
        }
        attempted_proxy = proxied;
        if let (Some(prompt), AccountRoute::Relay(r)) = (prompt, &mut route) {
            prompt.approve(r).await?;
            if kernel.states().borrow().owner() != Some(owner) {
                return Err(DeskError::invalid("账号已更改"));
            }
        }
        let socket = match open(
            &kernel,
            &route,
            id_session.as_ref().map(|lease| &lease.id),
            allow_udp,
        )
        .await
        {
            Ok(socket) => socket,
            Err(error) => {
                last_network_error = Some(error);
                continue;
            }
        };
        let manual_trust = saved.filter(|saved| {
            saved.account_id == owner.0
                && id_session.is_some()
                && !matches!(&route, AccountRoute::Relay(target) if target.device_id != saved.peer)
        }).and_then(|saved| {
            PairingKey::parse(&saved.code).ok().map(|key| (saved.peer, AccountCredential {
                id: saved.id, key, scope: CredentialScope::Desktop, exp: 0, persistent: true,
            }))
        });
        let reused = if let Some((actual, credential)) = manual_trust {
            match socket.control(&credential, application_only).await {
                Ok(connected) => Some((credential, actual, Some(connected), false)),
                Err(_) if secret.is_none() => {
                    last_network_error = Some(DeskError::Pairing(
                        "已保存的授权不可用，请重新输入验证码".into(),
                    ));
                    continue;
                }
                Err(_) => None,
            }
        } else {
            None
        };
        let (credential, actual_peer, connected, remember) = if let Some(reused) = reused {
            reused
        } else {
            let tcp = match socket.dial().await {
                Ok(tcp) => tcp,
                Err(error) => {
                    last_network_error = Some(error);
                    continue;
                }
            };
            match exchange(
                &kernel,
                tcp,
                peer,
                nid,
                id_session.as_mut(),
                secret,
                &waiting,
            )
            .await
            {
                Ok(outcome) => outcome,
                Err(AttemptError::Network(error, closed)) => {
                    closed_after_prefix += usize::from(closed);
                    last_network_error = Some(error);
                    continue;
                }
                Err(error) => return Err(error.into_error()),
            }
        };
        if peer.is_some()
            && (!kernel.permits(owner.0, actual_peer)
                || kernel.states().borrow().owner() != Some(owner))
        {
            return Err(DeskError::Pairing(
                "设备已被移出账号，或此设备已退出登录".into(),
            ));
        }
        if matches!(&route, AccountRoute::Relay(relay) if relay.device_id != actual_peer) {
            return Err(DeskError::Pairing("账号握手返回了错误的目标设备".into()));
        }
        let connected = match (connected, transport) {
            (None, Some(_)) => Some(socket.control(&credential, application_only).await?),
            (connected, _) => connected,
        };
        if let Some(lease) = &mut id_session {
            if !id_relay_ready(socket.relay.is_some(), socket.shared.is_some()) {
                return Err(DeskError::invalid("设备 ID 会话缺少中继线路"));
            }
            lease.begin("viewer", RouteKind::Relay).await?;
        }
        let saved = remember.then(|| {
            json!({
                "event":"accountApprovalSaved", "id": credential.id, "code": credential.key.code(),
                "accountId": owner.0, "peer": actual_peer
            })
        });
        return Ok((
            AuthorizedRoute {
                file_charge: file_charge(&route),
                traffic: match route {
                    AccountRoute::Relay(r) => r.traffic,
                    _ => None,
                },
                kernel,
                owner,
                peer: actual_peer,
                endpoint: socket.endpoint,
                credential,
                label: socket.label,
                relay: socket.relay,
                allow_udp: socket.allow_udp,
                saved,
                audit_route: socket.audit_route,
                id_session,
                selection: None,
                shared: socket.shared,
            },
            connected,
        ));
    }
    if total > 0 && closed_after_prefix == total {
        return Err(DeskError::Pairing(
            "对端版本不支持账号连接，请升级对端或改用配对码连接。".into(),
        ));
    }
    Err(last_network_error.unwrap_or_else(|| DeskError::Network("没有可用的账号线路".into())))
}

enum AttemptError {
    Network(DeskError, bool),
    Rejected(DeskError),
    Peer(ExchangeRejection),
}

impl From<DeskError> for AttemptError {
    fn from(error: DeskError) -> Self {
        if error.is_retryable() {
            Self::Network(error, false)
        } else {
            Self::Rejected(error)
        }
    }
}

impl AttemptError {
    fn into_error(self) -> DeskError {
        match self {
            Self::Network(error, _) | Self::Rejected(error) => error,
            Self::Peer(reason) => {
                DeskError::Pairing(rejection_message(&reason)).with_access_problem(&reason.reason)
            }
        }
    }
}

async fn exchange(
    kernel: &Arc<Kernel>,
    tcp: TcpStream,
    peer: Option<Uuid>,
    nid: DeviceId,
    id_session: Option<&mut IDSession>,
    secret: Option<&str>,
    waiting: &impl Fn(),
) -> std::result::Result<
    (
        AccountCredential,
        Uuid,
        Option<(SecureStream, Message)>,
        bool,
    ),
    AttemptError,
> {
    let result = if let Some(lease) = &id_session {
        let secret = secret
            .filter(|value| !value.trim().is_empty())
            .ok_or_else(|| {
                AttemptError::Rejected(DeskError::Pairing("请输入对方提供的验证码".into()))
            })?;
        waiting();
        account_exchange::request_code(tcp, kernel.as_ref(), nid, secret, &lease.id).await
    } else if let Some(pin) = secret {
        account_exchange::request_account_unattended(
            tcp,
            kernel.as_ref(),
            peer.expect("same-account plan binds a device"),
            pin,
        )
        .await
    } else {
        account_exchange::request_account(
            tcp,
            kernel.as_ref(),
            peer.expect("same-account plan binds a device"),
        )
        .await
    };
    match result {
        Ok(ExchangeResult::Approved { credential, host })
            if host.nid == nid
                && peer.is_none_or(|uuid| uuid == host.uuid)
                && credential.scope
                    == if id_session.is_some() {
                        CredentialScope::Desktop
                    } else {
                        CredentialScope::Full
                    }
                && if credential.persistent {
                    id_session.is_some() && credential.exp == 0
                } else {
                    credential.exp > now()
                } =>
        {
            let persistent = credential.persistent;
            Ok((credential, host.uuid, None, persistent))
        }
        Ok(ExchangeResult::Approved { .. }) => Err(AttemptError::Rejected(DeskError::Pairing(
            "对端返回的账号会话凭据无效".into(),
        ))),
        Ok(ExchangeResult::Rejected(rejection)) => {
            if let Some(lease) = id_session {
                lease.finish(rejection_result(&rejection));
            }
            Err(AttemptError::Peer(rejection))
        }
        Err(error) if error.retry_next_route() => Err(AttemptError::Network(
            DeskError::Network(error.to_string()),
            error.closed_after_prefix(),
        )),
        Err(error) => Err(AttemptError::Rejected(DeskError::Pairing(
            error.to_string(),
        ))),
    }
}

// The two transports are mutually exclusive. A paid ID offer uses a
// loopback SharedRelay and must not also require a platform ticket.
fn id_relay_ready(platform: bool, exchange: bool) -> bool {
    platform ^ exchange
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn mapping_confirms_the_same_peer_node_and_policy_revision() {
        let id = Uuid::new_v4();
        let mut route:AccountRelayRoute=serde_json::from_value(json!({
            "deviceID":id,"node":"ruser","endpoint":"tls://relay.example:4310",
            "traffic":{"grant":{"purpose":"port","estimate":"-1","node":"ruser","target":id,"revision":8,"platform":true,"confirmed":false,"largeConfirmed":false},
            "available":"8000000","platformRemaining":"0","platformDaily":"0","threshold":"524288000","second":true}
        })).unwrap();
        let pending = Mutex::new(None);
        assert!(
            ToolPrompt::Mapping(None, &pending)
                .approve(&mut route)
                .await
                .is_err()
        );
        let mut q = pending.lock().unwrap().take().unwrap();
        route.traffic = Some(Box::new(q.clone()));
        q.accept(true, true).unwrap();
        let mut stale = q.grant.clone();
        stale.revision -= 1;
        assert!(
            ToolPrompt::Mapping(Some(&stale), &pending)
                .approve(&mut route.clone())
                .await
                .is_err()
        );
        ToolPrompt::Mapping(Some(&q.grant), &pending)
            .approve(&mut route)
            .await
            .unwrap();
        assert!(route.traffic.unwrap().approved());
    }

    #[test]
    fn id_accepts_one_authorized_relay_transport() {
        assert!(id_relay_ready(true, false));
        assert!(id_relay_ready(false, true));
        assert!(!id_relay_ready(false, false));
        assert!(!id_relay_ready(true, true));
    }

    #[tokio::test]
    async fn rejected_proxy_does_not_dial_the_device_or_release_the_route_fence() {
        struct ResetProxy;
        impl Drop for ResetProxy {
            fn drop(&mut self) {
                outbound_proxy::configure(&json!({}));
            }
        }

        let _routes = crate::TEST_PROXY_ROUTES.lock().await;
        let target = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let endpoint = target.local_addr().unwrap();
        let proxy = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let reset = ResetProxy;
        outbound_proxy::configure(&json!({
            "direct": {"protocol": "connect", "host": "127.0.0.1", "port": proxy.local_addr().unwrap().port()}
        }));
        let reject_connect = async {
            let (mut stream, _) = proxy.accept().await.unwrap();
            let mut request = vec![0; format!("CONNECT {endpoint} HTTP/1.1").len()];
            stream.read_exact(&mut request).await.unwrap();
            assert_eq!(request, format!("CONNECT {endpoint} HTTP/1.1").as_bytes());
            stream
                .write_all(b"HTTP/1.1 502 Bad Gateway\r\n\r\n")
                .await
                .unwrap();
        };
        let (result, ()) = tokio::join!(dial_route(endpoint, None, true), reject_connect);
        assert!(matches!(result, Err(error) if error.is_retryable()));
        assert!(
            tokio::time::timeout(Duration::from_millis(30), target.accept())
                .await
                .is_err()
        );

        let direct = AccountRoute::Lan {
            host: endpoint.ip(),
            port: endpoint.port(),
        };
        let backup = AccountRoute::Relay(AccountRelayRoute {
            node: "relay-1".into(),
            traffic: None,
            owned: None,
            selected_node: None,
            endpoint: "127.0.0.1:9443".into(),
            cert_sha256: None,
            device_id: Uuid::new_v4(),
            udp: None,
            mux1: false,
            relay_attempt: None,
            exchange: None,
        });
        let viewer = ViewerRoutes::default();
        let plan = [backup, direct];
        assert_eq!(viewer.ranked(&plan).len(), 2);
        assert!(viewer.allows_attempt(&plan[1]));
        assert!(!viewer.allows_attempt(&plan[0]));
        assert_eq!(
            viewer.ranked(&plan),
            vec![(plan[1].clone(), Reason::ConfiguredOrder)]
        );
        drop(reset);
        assert!(viewer.ranked(&plan).is_empty());
    }
}
