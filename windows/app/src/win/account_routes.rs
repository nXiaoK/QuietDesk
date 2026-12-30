use super::account::{Account, Membership, unix_time};
use super::id_session::IdSession;
use super::route_history::{History, Reason};
use quietdesk_core::account::{
    AccountBridge, AccountCredential, AccountDevice, AccountRoute, DeviceId, ExchangeResult, RoutePlan, SessionId, resolve_public_direct,
};
use quietdesk_core::account_exchange::{request_account, request_account_unattended, request_code};
use quietdesk_core::account_relay::SharedRelay;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::outbound_proxy::{self, Scope};
use quietdesk_core::relay::{RelayPeerPathState, RelayViewerBridge};
use quietdesk_core::tls::{self, CredentialScope, SecureStream};
use quietdesk_core::traffic::Tool;
use quietdesk_core::unattended_password::{PIN_INVALID, PIN_LOCKED, PIN_REQUIRED};
use quietdesk_core::viewer::ViewerEnd;
use quietdesk_core::wire::Message;
use quietdesk_workspace_protocol::rpc::TransferPrice;
use serde_json::{Value, json};
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, Instant};
use tokio::net::TcpStream;
use tokio::sync::{oneshot, watch};
use uuid::Uuid;

pub(super) type PinPrompt<'a> = &'a (dyn Fn(bool, oneshot::Sender<String>) + Sync);

pub(super) struct ViewerTarget {
    pub(super) application_only: bool,
    account: Account,
    membership: Membership,
    nid: DeviceId,
    expected: Option<Uuid>,
    secret: Mutex<Option<String>>,
    trusted: Mutex<Option<(Uuid, AccountCredential)>>,
    cached: Mutex<Option<(Uuid, AccountRoute, AccountCredential, i64)>>,
    history: History<(Uuid, AccountRoute)>,
    proxy_fence: Arc<AtomicBool>,
    needs_secret: AtomicBool,
    handoff: Arc<Mutex<Option<IdTransfer>>>,
}

// The authenticated desktop grant never goes into a UI model or a reconnect
// cache. It moves once, between the two transports of the same session.
struct IdTransfer {
    session: IdSession,
    generation: u64,
    device: AccountDevice,
    credential: AccountCredential,
    until: Instant,
}

/// Retain the route for the wall lifetime without exposing credentials,
/// port mappings, file operations or a path to upgrade into a desktop.
pub(super) struct WallLease(ViewerToolsRoute);
impl WallLease {
    pub(super) async fn closed(&self) {
        self.0.closed().await
    }
}

pub(super) struct ViewerRoute {
    pub credential: AccountCredential,
    pub device: AccountDevice,
    account: Account,
    membership: Membership,
    route: AccountRoute,
    dial: Arc<Dial>,
    tools_owner: watch::Sender<()>,
    id_session: Option<IdSession>,
    switch_generation: Option<u64>,
    picker: Option<quietdesk_core::relay_choice::Picker>,
    handoff: Arc<Mutex<Option<IdTransfer>>>,
    started: i64,
    cutoff: i64,
    history: Option<History<(Uuid, AccountRoute)>>,
    pub selection: Option<Reason>,
}

enum AccountAttempt {
    Open(DeskError),
    Exchange(quietdesk_core::account_exchange::ViewerExchangeError),
}

struct Dial {
    endpoint: SocketAddr,
    shared: Option<SharedRelay>,
    relay: Option<Arc<RelayViewerBridge>>,
    path: Option<Arc<Mutex<Option<RelayPeerPathState>>>>,
}

impl Dial {
    async fn connect(&self, timeout: Duration) -> Result<TcpStream> {
        if let Some(relay) = &self.relay {
            return relay.connect_tcp().await;
        }
        if self.shared.is_some() && outbound_proxy::required(Scope::Relay) {
            return Err(no_route());
        }
        let tcp = if self.shared.is_none() {
            outbound_proxy::connect(Scope::Direct, &self.endpoint.ip().to_string(), self.endpoint.port(), timeout).await?
        } else {
            tokio::time::timeout(timeout, TcpStream::connect(self.endpoint)).await.map_err(|_| DeskError::Network("连接超时".into()))??
        };
        tcp.set_nodelay(true)?;
        Ok(tcp)
    }

    async fn trusted(&self, credential: &AccountCredential, application_only: bool) -> Result<(SecureStream, Message)> {
        let tcp = self.connect(Duration::from_secs(8)).await?;
        authenticate(tcp, credential, application_only).await
    }
}

async fn authenticate(tcp: TcpStream, credential: &AccountCredential, application_only: bool) -> Result<(SecureStream, Message)> {
    quietdesk_desktop_native::applications::open(tcp, &credential.key, Some(credential.id), application_only).await
}

impl ViewerTarget {
    pub fn new(
        account: Account,
        membership: Membership,
        nid: DeviceId,
        expected: Option<Uuid>,
        secret: Option<String>,
        trusted: Option<AccountCredential>,
    ) -> Self {
        Self {
            application_only: false,
            account,
            membership,
            nid,
            expected,
            secret: Mutex::new(secret),
            trusted: Mutex::new(expected.zip(trusted)),
            cached: Mutex::new(None),
            history: History::default(),
            proxy_fence: Arc::default(),
            needs_secret: AtomicBool::new(false),
            handoff: Arc::default(),
        }
    }

    pub(super) fn for_display_window(&self) -> Self {
        Self {
            application_only: self.application_only,
            account: self.account.clone(),
            membership: self.membership.clone(),
            nid: self.nid,
            expected: self.expected,
            secret: Mutex::new(None),
            trusted: Mutex::new(self.trusted.lock().unwrap().clone()),
            cached: Mutex::new(None),
            history: self.history.clone(),
            proxy_fence: self.proxy_fence.clone(),
            needs_secret: AtomicBool::new(false),
            handoff: Arc::default(),
        }
    }

    pub fn address(&self) -> String {
        quietdesk_core::account::account_address(self.nid)
    }

    pub fn take_secret_required(&self) -> bool {
        self.needs_secret.swap(false, Ordering::AcqRel)
    }

    fn secret_required(&self, message: String) -> DeskError {
        self.needs_secret.store(true, Ordering::Release);
        DeskError::Pairing(message)
    }

    pub(super) async fn connect(&self, prompt: Option<PinPrompt<'_>>) -> Result<(SecureStream, Message, ViewerRoute)> {
        // Previews never spend traffic. Tool connections use their own
        // route-scoped confirmation path in open_account_tools.
        let exchange = prompt.is_some()
            && !self.proxy_fence.load(Ordering::Acquire)
            && !outbound_proxy::required(Scope::Relay)
            && self.account.current_snapshot().is_some_and(|s| s.server.features.exchange_relay);
        let (plan, switch_generation) =
            self.route_plan_with_scope(json!({"nid": self.nid, "ticketRelay": true, "publicDirect": allows_public_direct(),"exchange":exchange})).await?;
        match plan {
            RoutePlan::Account { target, routes } => {
                let offered = offers_public_direct(&routes);
                match self.connect_account(target, routes, prompt).await {
                    Err(error) if offered && error.is_retryable() => {
                        // The kernel does not wait for a reconnecting line once it has the public address to offer.
                        match self.route_plan(json!({"nid": self.nid, "ticketRelay": true, "exchange":exchange})).await? {
                            RoutePlan::Account { target, routes } => self.connect_account(target, routes, prompt).await,
                            RoutePlan::Code { .. } => Err(error),
                        }
                    }
                    result => result,
                }
            }
            RoutePlan::Code { session, target, routes } => {
                let lease = IdSession::new(self.account.clone(), self.membership.clone(), session);
                let (stream, hello, mut connection) = self.connect_code(lease, target.nid, routes).await?;
                connection.switch_generation = switch_generation;
                Ok((stream, hello, connection))
            }
        }
    }

    pub(super) async fn connect_selected(
        &self,
        selection: quietdesk_core::relay_choice::Selection,
        prompt: PinPrompt<'_>,
    ) -> Result<(SecureStream, Message, ViewerRoute)> {
        let (target, routes) = match selection.into_plan() {
            RoutePlan::Code { session, target, routes } => {
                let mut transfer = self.handoff.lock().unwrap().take().ok_or_else(tools_ended)?;
                let [AccountRoute::Relay(route)] = routes.as_slice() else { return Err(no_route()) };
                if transfer.session.id() != &session
                    || transfer.device.nid != target.nid
                    || target.nid != self.nid
                    || transfer.device.uuid != route.device_id
                    || transfer.credential.scope != CredentialScope::Desktop
                {
                    return Err(tools_ended());
                }
                let current = || {
                    Instant::now() < transfer.until
                        && credential_current(&transfer.credential)
                        && self.account.current_snapshot().is_some_and(|s| s.helper_generation == transfer.generation)
                };
                if !current() || !transfer.session.handoff_valid() {
                    return Err(tools_ended());
                }
                let route = &routes[0];
                let dial = self.prepare(route, Some(&session)).await?;
                let (stream, hello) = dial.trusted(&transfer.credential, self.application_only).await?;
                if !current() || !transfer.session.handoff_valid() {
                    return Err(tools_ended());
                }
                transfer.session.begin("viewer", "relay").await?;
                if !current() || !transfer.session.handoff_valid() {
                    return Err(tools_ended());
                }
                let mut connection = self.connection(transfer.device, route.clone(), transfer.credential, dial, Some(transfer.session), 0);
                connection.switch_generation = Some(transfer.generation);
                return Ok((stream, hello, connection));
            }
            RoutePlan::Account { target, routes } => (target, routes),
        };
        let cutoff = self.peer_cutoff(target.uuid)?;
        if !self
            .cached
            .lock()
            .unwrap()
            .as_ref()
            .is_some_and(|(id, _, credential, prior)| *id == target.uuid && cutoff <= *prior && credential.scope == CredentialScope::Full)
        {
            return Err(tools_ended());
        }
        self.connect_account(target, routes, Some(prompt)).await
    }

    async fn route_plan(&self, params: Value) -> Result<RoutePlan> {
        self.route_plan_with_scope(params).await.map(|(plan, _)| plan)
    }

    async fn route_plan_with_scope(&self, params: Value) -> Result<(RoutePlan, Option<u64>)> {
        let state = self.account.current_snapshot().ok_or_else(tools_ended)?;
        if state.membership().as_ref() != Some(&self.membership) {
            return Err(DeskError::invalid("本机账号登录已失效"));
        }
        let account = self.account.clone();
        let response = tokio::task::spawn_blocking(move || account.request("account.routes", params))
            .await
            .map_err(|_| DeskError::platform("无法读取账号线路"))?
            .map_err(|error| DeskError::Network(error.message))?;
        let generation = (response["idSwitch"] == true).then_some(state.helper_generation);
        let plan = serde_json::from_value(response).map_err(|_| DeskError::invalid("账号线路计划无效"))?;
        Ok((plan, generation))
    }

    fn peer_cutoff(&self, uuid: Uuid) -> Result<i64> {
        if self.expected.is_some_and(|expected| expected != uuid) {
            return Err(DeskError::invalid("账号线路的目标与保存的设备不一致"));
        }
        self.account.peer_cutoff(&self.membership, uuid).ok_or_else(|| DeskError::invalid("此设备已被移出账号或本机登录已失效"))
    }

    /// The wall requests its own account grant, then the remote Mac must
    /// approve the wall role itself. Never open a desktop or an ID session here.
    pub(super) async fn open_wall(&self, english: bool) -> Result<(quietdesk_core::screen_wall::Viewer, WallLease)> {
        let uuid = self.expected.ok_or_else(tools_ended)?;
        let cutoff = self.peer_cutoff(uuid)?;
        let mut public = allows_public_direct();
        let (expected, credential, dial) = loop {
            let RoutePlan::Account { target, routes } = self
                .route_plan(json!({
                    "uuid": uuid, "ticketRelay":true, "publicDirect":public, "exchange":false,
                }))
                .await?
            else {
                return Err(no_route());
            };
            if target.uuid != uuid || target.nid != self.nid || !target.platform.eq_ignore_ascii_case("macos") {
                return Err(no_route());
            }
            let retry = public && offers_public_direct(&routes);
            let result = self
                .try_account_routes(uuid, routes, |route| async move {
                    if matches!(&route,AccountRoute::Relay(r) if r.exchange.is_some()) {
                        return Err(AccountAttempt::Open(no_route()));
                    }
                    let (credential, dial) = self.authorize_route(uuid, &route, None).await?;
                    Ok((credential, dial, ()))
                })
                .await;
            match result {
                Err(error) if retry && error.is_retryable() => public = false,
                Err(error) => return Err(error),
                Ok((route, credential, dial, (), _)) => {
                    let expected = if let AccountRoute::Relay(r) = route { Some(r.device_id) } else { None };
                    break (expected, credential, dial);
                }
            }
        };
        let dial = Arc::new(dial);
        let authorization = ViewerToolsRoute {
            charge: None,
            credential,
            owner: ToolsOwner::Account { account: self.account.clone(), member: self.membership.clone(), peer: uuid, cutoff, dial: dial.clone() },
        };
        let viewer = tokio::select! {
            biased;
            () = authorization.closed() => return Err(tools_ended()),
            viewer = async {
                let stream = dial.connect(Duration::from_secs(8)).await?;
                quietdesk_core::screen_wall::Viewer::open(stream,authorization.credential.id,&authorization.credential.key,expected,english).await
            } => viewer?,
        };
        if !authorization.active() {
            return Err(tools_ended());
        }
        Ok((viewer, WallLease(authorization)))
    }

    pub(super) async fn open_account_tools(&self, tool: Tool) -> Result<ViewerToolsRoute> {
        let exchange = !self.proxy_fence.load(Ordering::Acquire)
            && !outbound_proxy::required(Scope::Relay)
            && self.account.current_snapshot().is_some_and(|state| state.server.features.exchange_relay);
        let uuid = self.expected.ok_or_else(|| DeskError::invalid("请从账号设备列表选择设备"))?;
        let RoutePlan::Account { target, routes } = self
            .route_plan(json!({"uuid": uuid, "ticketRelay": true, "publicDirect": allows_public_direct(),"exchange":exchange,"tool":tool.request()}))
            .await?
        else {
            return Err(DeskError::invalid("账号设备线路计划无效"));
        };
        let cutoff = self.peer_cutoff(target.uuid)?;
        let offered = offers_public_direct(&routes);
        let (chosen, credential, dial) = match self.authorize_account(target.uuid, routes, tool).await {
            Err(error) if offered && error.is_retryable() => {
                let RoutePlan::Account { target: retried, routes } =
                    self.route_plan(json!({"uuid": uuid, "ticketRelay": true,"exchange":exchange,"tool":tool.request()})).await?
                else {
                    return Err(error);
                };
                if retried.uuid != target.uuid {
                    return Err(error);
                }
                self.authorize_account(target.uuid, routes, tool).await?
            }
            result => result?,
        };
        let route = ViewerToolsRoute {
            charge: self.tool_charge(&chosen),
            credential,
            owner: ToolsOwner::Account { account: self.account.clone(), member: self.membership.clone(), peer: target.uuid, cutoff, dial: Arc::new(dial) },
        };
        if !route.active() {
            return Err(tools_ended());
        }
        Ok(route)
    }

    async fn connect_account(
        &self,
        target: AccountDevice,
        routes: Vec<AccountRoute>,
        prompt: Option<PinPrompt<'_>>,
    ) -> Result<(SecureStream, Message, ViewerRoute)> {
        if target.nid != self.nid {
            return Err(DeskError::invalid("账号线路的目标设备 ID 不一致"));
        }
        let cutoff = self.peer_cutoff(target.uuid)?;
        self.secret.lock().unwrap().take();
        let cached = self.cached.lock().unwrap().take().filter(|(peer, route, credential, cached_cutoff)| {
            !matches!(route,AccountRoute::Relay(r) if r.exchange.is_some() || r.owned.is_some())
                && *peer == target.uuid
                && cutoff <= *cached_cutoff
                && credential.exp > unix_time()
                && route.reconnect_position(&routes).is_some()
        });
        let (route, credential, dial, (stream, hello, elapsed), selection) = self
            .try_account_routes(target.uuid, routes, |route| {
                let cached = cached.as_ref().filter(|(_, previous, _, _)| previous == &route).map(|(_, _, credential, _)| credential.clone());
                async move {
                    let started = Instant::now();
                    if let Some(credential) = cached {
                        let dial = self.prepare(&route, None).await.map_err(AccountAttempt::Open)?;
                        let tcp = dial.connect(Duration::from_secs(8)).await.map_err(AccountAttempt::Open)?;
                        match authenticate(tcp, &credential, self.application_only).await {
                            Ok((stream, hello)) => return Ok((credential, dial, (stream, hello, started.elapsed()))),
                            Err(DeskError::Pairing(_)) => {} // Renew the credential on the same route.
                            Err(error) => return Err(AccountAttempt::Open(error)),
                        }
                    }
                    let (credential, dial) = self.authorize_route(target.uuid, &route, prompt).await?;
                    let (stream, hello) = dial.trusted(&credential, self.application_only).await.map_err(AccountAttempt::Open)?;
                    Ok((credential, dial, (stream, hello, started.elapsed())))
                }
            })
            .await?;
        if self.account.peer_cutoff(&self.membership, target.uuid).is_none_or(|now| now > cutoff) {
            return Err(DeskError::invalid("账号状态在握手期间发生变化"));
        }
        self.history.connected(&(target.uuid, route.clone()), elapsed);
        *self.cached.lock().unwrap() = Some((target.uuid, route.clone(), credential.clone(), cutoff));
        let mut connection = self.connection(target, route, credential, dial, None, cutoff);
        connection.history = Some(self.history.clone());
        connection.selection = Some(selection);
        Ok((stream, hello, connection))
    }

    fn tool_charge(&self, route: &AccountRoute) -> Option<ToolCharge> {
        ToolCharge::for_route(&self.account, &self.membership, route)
    }

    async fn authorize_account(&self, target: Uuid, routes: Vec<AccountRoute>, tool: Tool) -> Result<(AccountRoute, AccountCredential, Dial)> {
        let (route, credential, dial, (), _) = self
            .try_account_routes(target, routes, |mut route| async move {
                if let AccountRoute::Relay(r) = &mut route
                    && r.owned.is_none()
                {
                    let mut quote = r.traffic.take().ok_or_else(|| AccountAttempt::Open(DeskError::invalid("缺少流量报价")))?;
                    quote.validate(r, tool).map_err(AccountAttempt::Open)?;
                    confirm_charge(
                        quote.grant.platform,
                        tool,
                        if tool == Tool::Port { None } else { Some(0) },
                        &quote.available,
                        &quote.platform_daily,
                        &quote.platform_remaining,
                        &quote.threshold,
                    )
                    .await
                    .map_err(AccountAttempt::Open)?;
                    quote.accept(true, quote.second).map_err(AccountAttempt::Open)?;
                    r.traffic = Some(quote);
                }
                let (credential, dial) = self.authorize_route(target, &route, None).await?;
                Ok((credential, dial, ()))
            })
            .await?;
        Ok((route, credential, dial))
    }

    pub(super) async fn verify_legacy_peer(&self, device: AccountDevice) -> std::result::Result<(), String> {
        use tokio::io::AsyncReadExt;
        use tokio::net::TcpListener;

        let old = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.map_err(|error| error.to_string())?;
        let address = old.local_addr().map_err(|error| error.to_string())?;
        let server = async {
            let (mut tcp, _) = old.accept().await?;
            let mut prefix = [0; 5];
            tcp.read_exact(&mut prefix).await?;
            if prefix != quietdesk_core::account_exchange::PREFIX {
                return Err(std::io::Error::other("legacy fixture: wrong prefix"));
            }
            let length = tcp.read_u16().await?;
            tcp.read_exact(&mut vec![0; length.into()]).await?;
            Ok::<_, std::io::Error>(())
        };
        let plan = vec![AccountRoute::Lan { host: address.ip(), port: address.port() }];
        let (result, served) = tokio::join!(self.connect_account(device, plan, None), server);
        served.map_err(|error| error.to_string())?;
        match result {
            Err(DeskError::Invalid(message)) if message.contains("版本不支持账号直连") => Ok(()),
            _ => Err("legacy host did not retain the account upgrade message".into()),
        }
    }

    async fn try_account_routes<T, F>(
        &self,
        target: Uuid,
        routes: Vec<AccountRoute>,
        mut attempt: impl FnMut(AccountRoute) -> F,
    ) -> Result<(AccountRoute, AccountCredential, Dial, T, Reason)>
    where
        F: Future<Output = std::result::Result<(AccountCredential, Dial, T), AccountAttempt>>,
    {
        if routes.iter().any(|route| matches!(route, AccountRoute::Relay(relay) if relay.device_id != target)) {
            return Err(DeskError::invalid("账号中继线路的目标设备不一致"));
        }
        let cutoff = self.peer_cutoff(target)?;
        let mut ordered =
            self.history.ranked_account_routes(&routes, self.proxy_fence.load(Ordering::Acquire), requires_proxy, |route| (target, route.clone()));
        if !prefer_lan_direct() {
            let (mut non_direct, direct): (Vec<_>, Vec<_>) =
                ordered.into_iter().partition(|((_, route), _)| !matches!(route, AccountRoute::Lan { .. } | AccountRoute::PublicDirect { .. }));
            non_direct.extend(direct);
            ordered = non_direct;
        }
        let mut failure = no_route();
        let mut old_host = !ordered.is_empty();
        let mut fallback = None;
        for ((_, route), reason) in ordered {
            if self.peer_cutoff(target)? > cutoff {
                return Err(DeskError::invalid("账号状态在线路切换期间发生变化"));
            }
            if requires_proxy(&route) {
                self.proxy_fence.store(true, Ordering::Release);
            } else if self.proxy_fence.load(Ordering::Acquire) {
                continue;
            }
            match attempt(route.clone()).await {
                Ok((credential, dial, result)) => return Ok((route, credential, dial, result, fallback.unwrap_or(reason))),
                Err(AccountAttempt::Exchange(error)) if error.retry_next_route() => {
                    // Whatever answers on a published public address need not be the host.
                    let closed = error.closed_after_prefix() && !matches!(route, AccountRoute::PublicDirect { .. });
                    old_host &= closed;
                    let reason = if closed { Reason::OldPeer } else { Reason::ConnectionFailed };
                    self.history.failed(&(target, route), reason);
                    fallback = Some(reason);
                    failure = DeskError::Network(error.to_string());
                }
                Err(AccountAttempt::Open(error)) if error.is_retryable() => {
                    old_host = false;
                    let reason = Reason::failed(&error);
                    self.history.failed(&(target, route), reason);
                    fallback = Some(reason);
                    failure = error;
                }
                Err(AccountAttempt::Open(error)) => return Err(error),
                Err(AccountAttempt::Exchange(error)) => return Err(DeskError::invalid(error.to_string())),
            }
        }
        if old_host {
            return Err(DeskError::invalid("对端版本不支持账号直连，请升级对端或改用配对码连接。"));
        }
        Err(failure)
    }

    async fn authorize_route(
        &self,
        target: Uuid,
        route: &AccountRoute,
        prompt: Option<PinPrompt<'_>>,
    ) -> std::result::Result<(AccountCredential, Dial), AccountAttempt> {
        let cutoff = self.peer_cutoff(target).map_err(AccountAttempt::Open)?;
        let mut pin = String::new();
        let mut retry: Option<Dial> = None;
        if matches!(route,AccountRoute::Relay(r) if r.exchange.is_some() && !r.traffic.as_ref().is_some_and(|quote|quote.approved())) && prompt.is_none() {
            return Err(AccountAttempt::Open(no_route()));
        }
        loop {
            let (dial, tcp) = if let Some(dial) = retry.take() {
                let tcp = dial.connect(Duration::from_secs(5)).await.map_err(AccountAttempt::Open)?;
                (dial, tcp)
            } else {
                self.open(route, None).await.map_err(AccountAttempt::Open)?
            };
            let result = if prompt.is_some() {
                request_account_unattended(tcp, &self.account, target, &pin).await
            } else {
                request_account(tcp, &self.account, target).await
            }
            .map_err(AccountAttempt::Exchange)?;
            match result {
                ExchangeResult::Approved { credential, host }
                    if host.uuid == target && credential.scope == CredentialScope::Full && credential.exp > unix_time() && !credential.persistent =>
                {
                    return Ok((credential, dial));
                }
                ExchangeResult::Approved { .. } => return Err(AccountAttempt::Open(DeskError::invalid("账号会话凭据无效"))),
                ExchangeResult::Rejected(rejection) => {
                    if let Some(ask) = prompt
                        && matches!(rejection.reason.as_str(), PIN_REQUIRED | PIN_INVALID)
                    {
                        // A shared-route handle is single-use. Reopen only the
                        // desktop circuit on a PIN challenge, keeping its meter.
                        if dial.shared.is_some() {
                            retry = Some(dial)
                        } else {
                            drop(dial)
                        }
                        let (reply, answer) = oneshot::channel();
                        ask(rejection.reason == PIN_INVALID, reply);
                        pin = answer.await.map_err(|_| AccountAttempt::Open(DeskError::invalid(super::localization::Message::pin_cancelled.text())))?;
                        if self.peer_cutoff(target).map_err(AccountAttempt::Open)? > cutoff {
                            return Err(AccountAttempt::Open(DeskError::invalid("账号状态在握手期间发生变化")));
                        }
                    } else if rejection.reason == PIN_LOCKED {
                        return Err(AccountAttempt::Open(DeskError::invalid(super::localization::Message::pin_locked.text())));
                    } else {
                        return Err(AccountAttempt::Open(DeskError::invalid(rejection.message).with_access_problem(&rejection.reason)));
                    }
                }
            }
        }
    }

    async fn connect_code(&self, mut session: IdSession, nid: DeviceId, routes: Vec<AccountRoute>) -> Result<(SecureStream, Message, ViewerRoute)> {
        if nid != self.nid {
            return Err(DeskError::invalid("账号线路的目标设备 ID 不一致"));
        }
        let secret = self.secret.lock().unwrap().take();
        let trusted = self.trusted.lock().unwrap().clone();
        if secret.is_none() && trusted.is_none() {
            return Err(self.secret_required("请输入被控端的验证码或固定密码。".into()));
        }
        let mut failure = no_route();
        let mut attempted_proxy = false;
        for route in routes {
            let proxied = requires_proxy(&route);
            if attempted_proxy && !proxied {
                continue;
            }
            attempted_proxy = proxied;
            let (dial, tcp) = match self.open(&route, Some(session.id())).await {
                Ok(result) => result,
                Err(error) => {
                    failure = error;
                    continue;
                }
            };
            let (credential, device, transport) = if let Some(secret) = &secret {
                let result = match request_code(tcp, &self.account, nid, secret, session.id()).await {
                    Ok(result) => result,
                    Err(error) if error.retry_next_route() => {
                        failure = DeskError::Network(error.to_string());
                        continue;
                    }
                    Err(error) => return Err(DeskError::invalid(error.to_string())),
                };
                match result {
                    ExchangeResult::Approved { credential, host }
                        if credential.scope == CredentialScope::Desktop && self.expected.is_none_or(|expected| expected == host.uuid) =>
                    {
                        let transport = dial.trusted(&credential, self.application_only).await?;
                        (credential, host, transport)
                    }
                    ExchangeResult::Approved { .. } => return Err(DeskError::invalid("对方返回的设备或会话权限不适用")),
                    ExchangeResult::Rejected(rejection) => {
                        session.set_result(match rejection.reason.as_str() {
                            "bad_secret" => "bad_secret",
                            "locked" => "locked",
                            "denied" => "denied",
                            _ => "failed",
                        });
                        let message = if rejection.reason == "locked" && rejection.retry_after > 0 {
                            let seconds = rejection.retry_after;
                            format!("对方因多次验证失败已暂时锁定，请在 {} 分 {} 秒后重试。", seconds / 60, seconds % 60)
                        } else {
                            rejection.message
                        };
                        return Err(DeskError::invalid(message).with_access_problem(&rejection.reason));
                    }
                }
            } else {
                let Some((expected, credential)) = trusted.as_ref() else {
                    return Err(self.secret_required("请重新输入被控端的验证码。".into()));
                };
                if let AccountRoute::Relay(relay) = &route
                    && relay.device_id != *expected
                {
                    return Err(self.secret_required("保存的设备与本次线路不一致，请重新输入验证码。".into()));
                }
                let transport = match authenticate(tcp, credential, self.application_only).await {
                    Ok(secure) => secure,
                    Err(error) => {
                        self.trusted.lock().unwrap().take();
                        return Err(self.secret_required(format!("无法使用已信任凭据连接，请重新输入验证码。{error}")));
                    }
                };
                let device = AccountDevice { uuid: *expected, nid, name: String::new(), platform: String::new() };
                (credential.clone(), device, transport)
            };
            if !session.valid() {
                return Err(DeskError::invalid("账号会话已结束"));
            }
            session.begin("viewer", session_route(&route)).await?;
            if credential.persistent {
                *self.trusted.lock().unwrap() = Some((device.uuid, credential.clone()));
            }
            return Ok((transport.0, transport.1, self.connection(device, route, credential, dial, Some(session), 0)));
        }
        Err(failure)
    }

    async fn open(&self, route: &AccountRoute, session: Option<&SessionId>) -> Result<(Dial, TcpStream)> {
        let dial = self.prepare(route, session).await?;
        let tcp = dial
            .connect(Duration::from_millis(if matches!(route, AccountRoute::Lan { .. } | AccountRoute::PublicDirect { .. }) { 1500 } else { 5000 }))
            .await?;
        Ok((dial, tcp))
    }

    async fn prepare(&self, route: &AccountRoute, session: Option<&SessionId>) -> Result<Dial> {
        match route {
            AccountRoute::Lan { host, port } if *port > 0 && !host.is_unspecified() && !host.is_multicast() => {
                Ok(Dial { endpoint: SocketAddr::new(*host, *port), shared: None, relay: None, path: None })
            }
            AccountRoute::PublicDirect { host, port } => {
                Ok(Dial { endpoint: resolve_public_direct(host, *port).await?, shared: None, relay: None, path: None })
            }
            AccountRoute::Relay(route) if route.exchange.is_some() => {
                let state = self
                    .account
                    .current_snapshot()
                    .filter(|s| s.membership().as_ref() == Some(&self.membership) && s.server.features.exchange_relay)
                    .ok_or_else(no_route)?;
                if self.proxy_fence.load(Ordering::Acquire) {
                    return Err(no_route());
                }
                let helper = self.account.bound_bridge(state.helper_generation).ok_or_else(no_route)?;
                let shared = SharedRelay::open(helper, route, self.expected.unwrap_or(route.device_id), session).await?;
                Ok(Dial { endpoint: shared.endpoint(), shared: Some(shared), relay: None, path: None })
            }
            AccountRoute::Relay(route) => {
                let path = Arc::new(Mutex::new(None));
                let observed = path.clone();
                let bridge = super::account_relay::viewer_bridge(self.account.clone(), route, session, move |state| {
                    *observed.lock().unwrap() = Some(state);
                })
                .await?;
                Ok(Dial { endpoint: (Ipv4Addr::LOCALHOST, bridge.local_port()).into(), shared: None, relay: Some(Arc::new(bridge)), path: Some(path) })
            }
            _ => Err(DeskError::invalid("账号线路地址无效")),
        }
    }

    fn connection(
        &self,
        device: AccountDevice,
        route: AccountRoute,
        credential: AccountCredential,
        dial: Dial,
        id_session: Option<IdSession>,
        cutoff: i64,
    ) -> ViewerRoute {
        ViewerRoute {
            credential,
            account: self.account.clone(),
            membership: self.membership.clone(),
            device,
            route,
            dial: Arc::new(dial),
            tools_owner: watch::channel(()).0,
            id_session,
            switch_generation: None,
            picker: None,
            handoff: self.handoff.clone(),
            started: unix_time(),
            cutoff,
            history: None,
            selection: None,
        }
    }
}

fn requires_proxy(route: &AccountRoute) -> bool {
    match route {
        AccountRoute::Lan { .. } | AccountRoute::PublicDirect { .. } => outbound_proxy::required(Scope::Direct),
        AccountRoute::Relay(_) => outbound_proxy::required(Scope::Relay),
    }
}

static PREFER_LAN_DIRECT: AtomicBool = AtomicBool::new(true);

pub(super) fn set_prefer_lan_direct(enabled: bool) {
    PREFER_LAN_DIRECT.store(enabled, Ordering::Release);
}

pub(super) fn prefer_lan_direct() -> bool {
    PREFER_LAN_DIRECT.load(Ordering::Acquire)
}

/// A viewer that must go through its outbound proxy or disabled direct preference does not ask for the host's public address.
fn allows_public_direct() -> bool {
    !outbound_proxy::required(Scope::Direct) && prefer_lan_direct()
}

fn offers_public_direct(routes: &[AccountRoute]) -> bool {
    routes.iter().any(|route| matches!(route, AccountRoute::PublicDirect { .. }))
}

fn no_route() -> DeskError {
    DeskError::Network("双方没有共同的可用线路".into())
}

fn session_route(route: &AccountRoute) -> &'static str {
    match route {
        AccountRoute::Lan { .. } => "lan",
        AccountRoute::PublicDirect { .. } => "publicDirect",
        AccountRoute::Relay(_) => "relay",
    }
}

impl ViewerRoute {
    pub(super) fn allows_pdf_print(&self) -> bool {
        self.id_session.is_none() && self.credential.scope == CredentialScope::Full
    }

    pub fn label(&self) -> String {
        let mut label = match &self.route {
            AccountRoute::Lan { .. } if self.proxied_direct() => "局域网直连 · 出站代理 · 代理端 DNS".into(),
            AccountRoute::Lan { .. } => "局域网直连".into(),
            AccountRoute::PublicDirect { .. } => "公网直连".into(),
            AccountRoute::Relay(route) if route.owned.is_some() => "自有中继 · 免费".into(),
            AccountRoute::Relay(route) if let Some(hint) = &route.exchange => hint.label(),
            AccountRoute::Relay(_) if self.proxied_relay() => "平台中继 · 出站代理 · 代理端 DNS".into(),
            AccountRoute::Relay(_) => {
                self.dial.path.as_ref().and_then(|path| *path.lock().unwrap()).map_or("平台中继", super::account_relay::path_label).into()
            }
        };
        if let Some(reason) = self.selection {
            label.push_str(" · ");
            label.push_str(reason.label());
        }
        label
    }

    pub(super) fn picker(&mut self, attempt: &quietdesk_core::reliability::Attempt) -> Option<quietdesk_core::relay_choice::Picker> {
        let AccountRoute::Relay(route) = &self.route else { return None };
        if !self.valid() || self.device.uuid != route.device_id {
            return None;
        }
        let state = self.account.current_snapshot()?;
        let generation = state.helper_generation;
        let session = match (&self.id_session, self.credential.scope) {
            (Some(active), CredentialScope::Desktop) if self.switch_generation == Some(generation) => Some(active.id().clone()),
            (None, CredentialScope::Full) => None,
            _ => return None,
        };
        let scope = session.clone();
        let account = self.account.clone();
        let member = self.membership.clone();
        let (id, nid, cutoff) = (self.device.uuid, self.device.nid, self.cutoff);
        let valid = move || {
            account.current_snapshot().is_some_and(|s| {
                s.helper_generation == generation
                    && s.membership().as_ref() == Some(&member)
                    && s.server.features.client_route_switch
                    && s.server.features.platform_relay
                    && if let Some(session) = &scope {
                        s.server.features.id_connect && !s.ended_sessions.iter().any(|ended| ended == session.as_str())
                    } else {
                        s.revocation_cutoff(id) <= cutoff
                            && s.devices.iter().any(|d| {
                                d.device.uuid == id
                                    && d.device.nid == nid
                                    && !d.local
                                    && d.relay_switchable
                                    && d.status == super::account::DeviceStatus::Connectable
                            })
                    }
            })
        };
        if !valid() {
            return None;
        }
        let picker =
            attempt.relay_picker_for_session(self.account.bound_bridge(generation)?, nid, route, state.server.features.exchange_relay, valid, session)?;
        if self.id_session.is_some() {
            self.picker = Some(picker.clone());
        }
        Some(picker)
    }

    pub(super) fn session_link(&self) -> quietdesk_desktop_native::session::Link {
        let mut link = quietdesk_desktop_native::session::Link::default();
        link.begin((&self.route).into());
        link.routing(self.proxied_direct() || self.proxied_relay(), self.selection);
        link.peer_direct(self.direct_media());
        link
    }

    pub(super) fn direct_media(&self) -> bool {
        self.dial.path.as_ref().is_some_and(|state| matches!(*state.lock().unwrap(), Some(RelayPeerPathState::Direct(_))))
    }

    pub fn valid(&self) -> bool {
        credential_current(&self.credential)
            && !(self.shared_relay() && self.proxied_relay())
            && if let Some(id) = &self.id_session {
                id.valid()
            } else {
                self.account.peer_cutoff(&self.membership, self.device.uuid).is_some_and(|current| current <= self.cutoff)
            }
    }

    pub(super) fn tools(&self) -> Option<ViewerToolsRoute> {
        (self.credential.scope == CredentialScope::Full && self.valid()).then(|| ViewerToolsRoute {
            credential: self.credential.clone(),
            charge: ToolCharge::for_route(&self.account, &self.membership, &self.route),
            owner: ToolsOwner::Viewer { dial: Arc::downgrade(&self.dial), ended: self.tools_owner.subscribe() },
        })
    }

    pub fn datagram_endpoint(&self) -> SocketAddr {
        self.dial.endpoint
    }

    pub(super) fn exchange_link(&self) -> Option<&SharedRelay> {
        self.dial.shared.as_ref()
    }

    pub(super) fn shared_relay(&self) -> bool {
        self.dial.shared.is_some()
    }

    pub(super) fn tcp_only_relay(&self) -> bool {
        self.proxied_relay() || self.dial.shared.as_ref().is_some_and(|s| !s.udp())
    }

    fn proxied_relay(&self) -> bool {
        matches!(self.route, AccountRoute::Relay(_)) && requires_proxy(&self.route)
    }

    pub(super) fn proxied_direct(&self) -> bool {
        matches!(self.route, AccountRoute::Lan { .. }) && requires_proxy(&self.route)
    }

    pub(super) fn diagnostic_control_route(&self) -> super::app::DiagnosticControlRoute {
        use super::app::DiagnosticControlRoute;
        match &self.route {
            AccountRoute::Lan { .. } | AccountRoute::PublicDirect { .. } => DiagnosticControlRoute::Direct,
            AccountRoute::Relay(_) => DiagnosticControlRoute::Relay,
        }
    }

    pub fn relay(&self) -> Option<Arc<RelayViewerBridge>> {
        self.dial.relay.clone()
    }

    pub fn revoked_result() -> ViewerEnd {
        DeskError::invalid("设备授权已撤销，或账号会话已结束").into()
    }

    pub fn observe(&self) -> Option<super::route_history::RoundTripObserver> {
        self.history.as_ref().map(|history| history.observe((self.device.uuid, self.route.clone())))
    }

    pub fn report(&mut self, end: &ViewerEnd) {
        if let Some(history) = &self.history {
            history.ended(&(self.device.uuid, self.route.clone()), end);
        }
        let result = if end.host_ended || end.local_stop { "ok" } else { "failed" };
        if let Some(generation) = self.switch_generation
            && !end.host_ended
            && (end.local_stop || end.retryable)
            && self.picker.as_ref().is_some_and(|picker| picker.switching())
            && self.valid()
            && let Some(session) = self.id_session.take()
        {
            *self.handoff.lock().unwrap() = Some(IdTransfer {
                session,
                generation,
                device: self.device.clone(),
                credential: self.credential.clone(),
                until: Instant::now() + Duration::from_secs(10),
            });
            return;
        }
        if let Some(id) = &mut self.id_session {
            id.set_result(result);
            return;
        }
        let route = session_route(&self.route).to_owned();
        let params = json!({"peer":self.device.uuid,"role":"viewer","mode":"account","route":route,
                            "startedAt":self.started,"endedAt":unix_time().max(self.started),"result":result,"reason":""});
        let account = self.account.clone();
        let membership = self.membership.clone();
        drop(tokio::task::spawn_blocking(move || {
            if account.snapshot().and_then(|state| state.membership()).as_ref() == Some(&membership) {
                let _ = account.request("account.session.report", params);
            }
        }));
    }
}

fn credential_current(credential: &AccountCredential) -> bool {
    credential.persistent || credential.exp > unix_time()
}

fn tools_ended() -> DeskError {
    DeskError::invalid("账号授权已结束，或此设备已被移出账号")
}

#[derive(Clone)]
enum ToolsOwner {
    Viewer { dial: Weak<Dial>, ended: watch::Receiver<()> },
    Account { dial: Arc<Dial>, account: Account, member: Membership, peer: Uuid, cutoff: i64 },
}

#[derive(Clone)]
pub struct ViewerToolsRoute {
    charge: Option<ToolCharge>,
    credential: AccountCredential,
    owner: ToolsOwner,
}

impl ViewerToolsRoute {
    pub(super) fn transfer_price(&self) -> Option<TransferPrice> {
        self.charge.as_ref().map(|charge| charge.price.clone())
    }

    pub(super) async fn confirm_traffic(&self, tool: Tool, estimate: Option<u64>) -> Result<()> {
        if let Some(charge) = &self.charge {
            charge.confirm(tool, estimate).await?;
        }
        if !self.active() {
            return Err(tools_ended());
        }
        Ok(())
    }

    pub(super) fn file_history_target(&self) -> Option<super::file_viewer::history::Target> {
        let ToolsOwner::Account { member, peer, .. } = &self.owner else { return None };
        Some(super::file_viewer::history::Target::Account { member: member.clone(), peer: *peer })
    }

    pub(super) fn active(&self) -> bool {
        credential_current(&self.credential)
            && match &self.owner {
                ToolsOwner::Viewer { ended, .. } => ended.has_changed().is_ok(),
                ToolsOwner::Account { account, member, peer, cutoff, .. } => account.peer_cutoff(member, *peer).is_some_and(|current| current <= *cutoff),
            }
    }

    pub(super) async fn closed(&self) {
        if let ToolsOwner::Viewer { ended, .. } = &self.owner {
            let _ = ended.clone().changed().await;
            return;
        }
        while self.active() {
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
    }

    pub(super) async fn connect_mapping(&self) -> Result<SecureStream> {
        self.connect(async |tcp, credential| tls::connect_trusted_port_mapping_on(tcp, credential.id, &credential.key, credential.scope).await).await
    }

    pub(super) async fn connect_files(&self) -> Result<SecureStream> {
        self.connect(async |tcp, credential| tls::connect_trusted_files_on(tcp, credential.id, &credential.key).await).await
    }

    async fn connect(&self, handshake: impl AsyncFnOnce(TcpStream, &AccountCredential) -> Result<SecureStream>) -> Result<SecureStream> {
        if !self.active() {
            return Err(tools_ended());
        }
        let dial = match &self.owner {
            ToolsOwner::Viewer { dial, .. } => dial.upgrade().ok_or_else(tools_ended)?,
            ToolsOwner::Account { dial, .. } => dial.clone(),
        };
        let stream = tokio::select! {
            biased;
            () = self.closed() => return Err(tools_ended()),
            result = async {
                let tcp = dial.connect(Duration::from_secs(8)).await?;
                handshake(tcp, &self.credential).await
            } => result?,
        };
        if !self.active() {
            return Err(tools_ended());
        }
        Ok(stream)
    }
}

#[derive(Clone)]
struct ToolCharge {
    account: Account,
    membership: Membership,
    price: TransferPrice,
}

impl ToolCharge {
    fn for_route(account: &Account, membership: &Membership, route: &AccountRoute) -> Option<Self> {
        let price = quietdesk_desktop_native::spending::transfer_price(route)?;
        Some(Self { account: account.clone(), membership: membership.clone(), price })
    }

    async fn confirm(&self, tool: Tool, estimate: Option<u64>) -> Result<()> {
        let account = self.account.clone();
        let member = self.membership.clone();
        let snapshot = tokio::task::spawn_blocking(move || {
            if account.current_snapshot().and_then(|s| s.membership()) != Some(member) {
                return Err(tools_ended());
            }
            account.request("account.relayHub", json!({"action":"read"})).map_err(|e| DeskError::invalid(e.message))
        })
        .await
        .map_err(|_| tools_ended())??;
        if snapshot["preferences"]["ownOnly"] != false || !self.price.platform && (snapshot["consume"] != true || snapshot["canConsume"] != true) {
            return Err(DeskError::invalid(if super::localization::english() {
                "Direct or personal relays only, or spending disabled."
            } else {
                "仅直连与自有节点，或已关闭互助消费"
            }));
        }
        let read = |name: &str| snapshot[name].as_str().ok_or_else(tools_ended);
        confirm_charge(
            self.price.platform,
            tool,
            estimate,
            read("available")?,
            read("platformDaily")?,
            read("platformRemaining")?,
            snapshot["preferences"]["threshold"].as_str().ok_or_else(tools_ended)?,
        )
        .await
    }
}

async fn confirm_charge(platform: bool, tool: Tool, estimate: Option<u64>, available: &str, daily: &str, remaining: &str, threshold: &str) -> Result<()> {
    use windows::Win32::UI::WindowsAndMessaging::{IDYES, MB_DEFBUTTON2, MB_ICONWARNING, MB_SETFOREGROUND, MB_YESNO, MessageBoxW};
    use windows::core::{PCWSTR, w};
    let number = |s: &str| s.parse::<u64>().map_err(|_| tools_ended());
    let limit = number(threshold)?;
    let en = super::localization::english();
    let text = |zh: &str, en_text: &str| if en { en_text.to_owned() } else { zh.to_owned() };
    let size = |b: u64| if b >= (1 << 30) { format!("{:.2} GB", b as f64 / (1u64 << 30) as f64) } else { format!("{:.2} MB", b as f64 / (1u64 << 20) as f64) };
    let wallet = size(number(available)?);
    let quota = if number(daily)? == 0 { text("不限额", "Unlimited") } else { size(number(remaining)?) };
    let what = if tool == Tool::Port { text("TCP 端口映射", "TCP port forwarding") } else { text("文件中心", "Files") };
    let route = if platform { text("平台日配额", "Platform quota") } else { text("互助流量 1∶1", "Shared traffic 1:1") };
    let expected = match estimate {
        Some(0) => text("浏览目录，实际传输前将单独确认", "Browse only. Transfers require a separate confirmation."),
        Some(bytes) => size(bytes),
        None => text("总量未知，按实际流量结算", "Unknown total. Charged for actual usage."),
    };
    let message = if en {
        format!("{what} · {route}\nBalance {wallet} · Platform {quota}\nEstimated usage {expected}\n\nContinue?")
    } else {
        format!("{what} · {route}\n互助余额 {wallet} · 平台剩余 {quota}\n预估消耗 {expected}\n\n是否继续？")
    };
    let limit_text = size(limit);
    let again =
        if en { format!("Usage may exceed {limit_text}. Confirm this transfer?") } else { format!("用量可能超过 {limit_text}，请再次确认。") };
    let confirmed = tokio::task::spawn_blocking(move || {
        let ask = |body: &str| unsafe {
            MessageBoxW(None, PCWSTR(super::util::wide(body).as_ptr()), w!("QuietDesk"), MB_YESNO | MB_ICONWARNING | MB_DEFBUTTON2 | MB_SETFOREGROUND) == IDYES
        };
        ask(&message) && (estimate.is_some_and(|bytes| bytes <= limit) || ask(&again))
    })
    .await
    .unwrap_or(false);
    if !confirmed {
        return Err(DeskError::invalid(text("已取消使用中继流量", "Relay traffic cancelled")));
    }
    Ok(())
}
