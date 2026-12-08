use super::account::{Account, LineLease, Membership, unix_time};
use super::id_session::IdSession;
use super::route_history::{History, Reason};
use quietdesk_core::account::{
    AccountBridge, AccountCredential, AccountDevice, AccountRoute, DeviceId, ExchangeResult, RoutePlan, SessionId, TeamDeviceReference, TeamRoutePlan,
    resolve_public_direct,
};
use quietdesk_core::account_exchange::{request_account, request_account_unattended, request_code, request_team};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::outbound_proxy::{self, Scope};
use quietdesk_core::relay::{RelayPeerPathState, RelayViewerBridge};
use quietdesk_core::tls::{self, CredentialScope, SecureStream};
use quietdesk_core::unattended_password::{PIN_INVALID, PIN_LOCKED, PIN_REQUIRED};
use quietdesk_core::viewer::{ViewerEnd, read_initial_hello};
use quietdesk_core::wire::Message;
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
    account: Account,
    membership: Membership,
    nid: Option<DeviceId>,
    team: Option<TeamDeviceReference>,
    expected: Option<Uuid>,
    secret: Mutex<Option<String>>,
    trusted: Mutex<Option<(Uuid, AccountCredential)>>,
    cached: Mutex<Option<(Uuid, AccountRoute, AccountCredential, i64)>>,
    history: History<(Uuid, AccountRoute)>,
    proxy_fence: Arc<AtomicBool>,
    needs_secret: AtomicBool,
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
    started: i64,
    cutoff: i64,
    team_epoch: Option<u64>,
    history: Option<History<(Uuid, AccountRoute)>>,
    pub selection: Option<Reason>,
}

enum AccountAttempt {
    Open(DeskError),
    Exchange(quietdesk_core::account_exchange::ViewerExchangeError),
}

struct Dial {
    endpoint: SocketAddr,
    line: Option<LineLease>,
    relay: Option<Arc<RelayViewerBridge>>,
    path: Option<Arc<Mutex<Option<RelayPeerPathState>>>>,
}

impl Dial {
    async fn connect(&self, timeout: Duration) -> Result<TcpStream> {
        if let Some(relay) = &self.relay {
            return relay.connect_tcp().await;
        }
        let tcp = if self.line.is_none() {
            outbound_proxy::connect(Scope::Direct, &self.endpoint.ip().to_string(), self.endpoint.port(), timeout).await?
        } else {
            tokio::time::timeout(timeout, TcpStream::connect(self.endpoint)).await.map_err(|_| DeskError::Network("连接超时".into()))??
        };
        tcp.set_nodelay(true)?;
        Ok(tcp)
    }

    async fn trusted(&self, credential: &AccountCredential) -> Result<(SecureStream, Message)> {
        let tcp = self.connect(Duration::from_secs(8)).await?;
        authenticate(tcp, credential).await
    }
}

async fn authenticate(tcp: TcpStream, credential: &AccountCredential) -> Result<(SecureStream, Message)> {
    let mut stream = tls::connect_trusted_on(tcp, credential.id, &credential.key).await?;
    let hello = read_initial_hello(&mut stream).await?;
    Ok((stream, hello))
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
            account,
            membership,
            nid: Some(nid),
            team: None,
            expected,
            secret: Mutex::new(secret),
            trusted: Mutex::new(expected.zip(trusted)),
            cached: Mutex::new(None),
            history: History::default(),
            proxy_fence: Arc::default(),
            needs_secret: AtomicBool::new(false),
        }
    }

    pub fn team(account: Account, membership: Membership, team: TeamDeviceReference) -> Self {
        Self {
            account,
            membership,
            nid: None,
            team: Some(team),
            expected: None,
            secret: Mutex::new(None),
            trusted: Mutex::new(None),
            cached: Mutex::new(None),
            history: History::default(),
            proxy_fence: Arc::default(),
            needs_secret: AtomicBool::new(false),
        }
    }

    pub(super) fn for_display_window(&self) -> Self {
        Self {
            account: self.account.clone(),
            membership: self.membership.clone(),
            nid: self.nid,
            team: self.team,
            expected: self.expected,
            secret: Mutex::new(None),
            trusted: Mutex::new(self.trusted.lock().unwrap().clone()),
            cached: Mutex::new(None),
            history: self.history.clone(),
            proxy_fence: self.proxy_fence.clone(),
            needs_secret: AtomicBool::new(false),
        }
    }

    pub fn is_team(&self) -> bool {
        self.team.is_some()
    }

    pub fn address(&self) -> String {
        if let Some(team) = self.team {
            format!("organization:{}/{}", team.organization_id, team.machine_id)
        } else {
            quietdesk_core::account::account_address(self.nid.expect("personal target has a device ID"))
        }
    }

    pub fn take_secret_required(&self) -> bool {
        self.needs_secret.swap(false, Ordering::AcqRel)
    }

    fn secret_required(&self, message: String) -> DeskError {
        self.needs_secret.store(true, Ordering::Release);
        DeskError::Pairing(message)
    }

    pub(super) async fn connect(&self, prompt: Option<PinPrompt<'_>>) -> Result<(SecureStream, Message, ViewerRoute)> {
        if let Some(team) = self.team {
            return self.connect_team(team).await;
        }
        match self.route_plan(json!({"nid": self.nid, "ticketRelay": true, "publicDirect": allows_public_direct()})).await? {
            RoutePlan::Account { target, routes } => {
                let offered = offers_public_direct(&routes);
                match self.connect_account(target, routes, prompt).await {
                    Err(error) if offered && error.is_retryable() => {
                        // The kernel does not wait for a reconnecting line once it has the public address to offer.
                        match self.route_plan(json!({"nid": self.nid, "ticketRelay": true})).await? {
                            RoutePlan::Account { target, routes } => self.connect_account(target, routes, prompt).await,
                            RoutePlan::Code { .. } => Err(error),
                        }
                    }
                    result => result,
                }
            }
            RoutePlan::Code { session, target, routes } => {
                let lease = IdSession::new(self.account.clone(), self.membership.clone(), session);
                self.connect_code(lease, target.nid, routes).await
            }
        }
    }

    async fn connect_team(&self, team: TeamDeviceReference) -> Result<(SecureStream, Message, ViewerRoute)> {
        let current = || {
            self.account.snapshot().is_some_and(|state| state.directory_epoch == team.directory_epoch && state.membership().as_ref() == Some(&self.membership))
        };
        if !current() {
            return Err(DeskError::invalid("团队会话登录已失效"));
        }
        let account = self.account.clone();
        let reply = tokio::task::spawn_blocking(move || account.request("account.organization.route", json!(team)))
            .await
            .map_err(|_| DeskError::platform("无法读取团队线路"))?
            .map_err(|error| DeskError::Network(error.message))?;
        let TeamRoutePlan { target, routes } = serde_json::from_value(reply).map_err(|_| DeskError::invalid("团队线路计划无效"))?;
        let mut failure = no_route();
        let mut attempted_proxy = false;
        for route in routes {
            let proxied = requires_proxy(&route);
            if attempted_proxy && !proxied {
                continue;
            }
            attempted_proxy = proxied;
            let (dial, tcp) = match self.open(&route, None).await {
                Ok(result) => result,
                Err(error) => {
                    failure = error;
                    continue;
                }
            };
            let credential = match request_team(tcp, Arc::new(self.account.clone()), team, target.uuid).await {
                Ok(ExchangeResult::Approved { credential, host })
                    if host.uuid == target.uuid
                        && host.nid == target.nid
                        && credential.scope == CredentialScope::Desktop
                        && !credential.persistent
                        && credential.exp > unix_time() =>
                {
                    credential
                }
                Ok(ExchangeResult::Approved { .. }) => return Err(DeskError::invalid("团队会话凭据无效")),
                Ok(ExchangeResult::Rejected(rejection)) => return Err(DeskError::invalid(rejection.message).with_access_problem(&rejection.reason)),
                Err(error) if error.retry_next_route() => {
                    failure = DeskError::Network(error.to_string());
                    continue;
                }
                Err(error) => return Err(DeskError::invalid(error.to_string())),
            };
            let (stream, hello) = dial.trusted(&credential).await?;
            if !current() {
                return Err(DeskError::invalid("团队会话登录已失效"));
            }
            return Ok((stream, hello, self.connection(target, route, credential, dial, None, 0)));
        }
        Err(failure)
    }

    async fn route_plan(&self, params: Value) -> Result<RoutePlan> {
        let state = self.account.snapshot().and_then(|state| state.membership());
        if state.as_ref() != Some(&self.membership) {
            return Err(DeskError::invalid("本机账号登录已失效"));
        }
        let account = self.account.clone();
        let response = tokio::task::spawn_blocking(move || account.request("account.routes", params))
            .await
            .map_err(|_| DeskError::platform("无法读取账号线路"))?
            .map_err(|error| DeskError::Network(error.message))?;
        serde_json::from_value(response).map_err(|_| DeskError::invalid("账号线路计划无效"))
    }

    fn peer_cutoff(&self, uuid: Uuid) -> Result<i64> {
        if self.expected.is_some_and(|expected| expected != uuid) {
            return Err(DeskError::invalid("账号线路的目标与保存的设备不一致"));
        }
        self.account.peer_cutoff(&self.membership, uuid).ok_or_else(|| DeskError::invalid("此设备已被移出账号或本机登录已失效"))
    }

    pub(super) async fn open_account_tools(&self) -> Result<ViewerToolsRoute> {
        let uuid = self.expected.ok_or_else(|| DeskError::invalid("请从账号设备列表选择设备"))?;
        let RoutePlan::Account { target, routes } = self.route_plan(json!({"uuid": uuid, "ticketRelay": true, "publicDirect": allows_public_direct()})).await?
        else {
            return Err(DeskError::invalid("账号设备线路计划无效"));
        };
        let cutoff = self.peer_cutoff(target.uuid)?;
        let offered = offers_public_direct(&routes);
        let (_, credential, dial) = match self.authorize_account(target.uuid, routes).await {
            Err(error) if offered && error.is_retryable() => {
                let RoutePlan::Account { target: retried, routes } = self.route_plan(json!({"uuid": uuid, "ticketRelay": true})).await? else {
                    return Err(error);
                };
                if retried.uuid != target.uuid {
                    return Err(error);
                }
                self.authorize_account(target.uuid, routes).await?
            }
            result => result?,
        };
        let route = ViewerToolsRoute {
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
        if Some(target.nid) != self.nid {
            return Err(DeskError::invalid("账号线路的目标设备 ID 不一致"));
        }
        let cutoff = self.peer_cutoff(target.uuid)?;
        self.secret.lock().unwrap().take();
        let cached = self.cached.lock().unwrap().take().filter(|(peer, route, credential, cached_cutoff)| {
            *peer == target.uuid && cutoff <= *cached_cutoff && credential.exp > unix_time() && route.reconnect_position(&routes).is_some()
        });
        let (route, credential, dial, (stream, hello, elapsed), selection) = self
            .try_account_routes(target.uuid, routes, |route| {
                let cached = cached.as_ref().filter(|(_, previous, _, _)| previous == &route).map(|(_, _, credential, _)| credential.clone());
                async move {
                    let started = Instant::now();
                    if let Some(credential) = cached {
                        let dial = self.prepare(&route, None).await.map_err(AccountAttempt::Open)?;
                        let tcp = dial.connect(Duration::from_secs(8)).await.map_err(AccountAttempt::Open)?;
                        match authenticate(tcp, &credential).await {
                            Ok((stream, hello)) => return Ok((credential, dial, (stream, hello, started.elapsed()))),
                            Err(DeskError::Pairing(_)) => {} // Renew the credential on the same route.
                            Err(error) => return Err(AccountAttempt::Open(error)),
                        }
                    }
                    let (credential, dial) = self.authorize_route(target.uuid, &route, prompt).await?;
                    let (stream, hello) = dial.trusted(&credential).await.map_err(AccountAttempt::Open)?;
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

    async fn authorize_account(&self, target: Uuid, routes: Vec<AccountRoute>) -> Result<(AccountRoute, AccountCredential, Dial)> {
        let (route, credential, dial, (), _) = self
            .try_account_routes(target, routes, |route| async move {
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
        let ordered = self.history.ranked_account_routes(&routes, self.proxy_fence.load(Ordering::Acquire), requires_proxy, |route| (target, route.clone()));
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
        loop {
            let (dial, tcp) = self.open(route, None).await.map_err(AccountAttempt::Open)?;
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
                    drop(dial);
                    if let Some(ask) = prompt
                        && matches!(rejection.reason.as_str(), PIN_REQUIRED | PIN_INVALID)
                    {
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
        if Some(nid) != self.nid {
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
                        let transport = dial.trusted(&credential).await?;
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
                let transport = match authenticate(tcp, credential).await {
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
                Ok(Dial { endpoint: SocketAddr::new(*host, *port), line: None, relay: None, path: None })
            }
            AccountRoute::PublicDirect { host, port } => Ok(Dial { endpoint: resolve_public_direct(host, *port).await?, line: None, relay: None, path: None }),
            AccountRoute::Line { line, ip, port } if *port > 0 => {
                let (account, line, ip, port, session) = (self.account.clone(), line.clone(), *ip, *port, session.cloned());
                let lease = tokio::task::spawn_blocking(move || account.line_open(&line, ip, port, session.as_ref().map(SessionId::as_str)))
                    .await
                    .map_err(|_| DeskError::platform("无法打开账号线路"))?
                    .map_err(|error| match error.code.as_str() {
                        "line" | "no_route" | "unavailable" | "timeout" => DeskError::Network(error.message),
                        _ => DeskError::invalid(error.message),
                    })?;
                Ok(Dial { endpoint: (Ipv4Addr::LOCALHOST, lease.port).into(), line: Some(lease), relay: None, path: None })
            }
            AccountRoute::Relay(route) => {
                let path = Arc::new(Mutex::new(None));
                let observed = path.clone();
                let bridge = super::account_relay::viewer_bridge(self.account.clone(), route, session, move |state| {
                    *observed.lock().unwrap() = Some(state);
                })
                .await?;
                Ok(Dial { endpoint: (Ipv4Addr::LOCALHOST, bridge.local_port()).into(), line: None, relay: Some(Arc::new(bridge)), path: Some(path) })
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
            started: unix_time(),
            cutoff,
            team_epoch: self.team.map(|team| team.directory_epoch),
            history: None,
            selection: None,
        }
    }
}

fn requires_proxy(route: &AccountRoute) -> bool {
    match route {
        AccountRoute::Lan { .. } | AccountRoute::PublicDirect { .. } => outbound_proxy::required(Scope::Direct),
        AccountRoute::Relay(_) => outbound_proxy::required(Scope::Relay),
        AccountRoute::Line { .. } => false,
    }
}

/// A viewer that must go through its outbound proxy does not ask for the host's public address.
fn allows_public_direct() -> bool {
    !outbound_proxy::required(Scope::Direct)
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
        AccountRoute::Line { .. } => "line",
        AccountRoute::Relay(_) => "relay",
    }
}

impl ViewerRoute {
    pub(super) fn allows_pdf_print(&self) -> bool {
        self.team_epoch.is_none() && self.id_session.is_none() && self.credential.scope == CredentialScope::Full
    }

    pub fn label(&self) -> String {
        let mut label = match &self.route {
            AccountRoute::Lan { .. } if self.proxied_direct() => "局域网直连 · 出站代理 · 代理端 DNS".into(),
            AccountRoute::Lan { .. } => "局域网直连".into(),
            AccountRoute::PublicDirect { .. } => "公网直连".into(),
            AccountRoute::Line { line, .. } => self
                .account
                .snapshot()
                .and_then(|snapshot| snapshot.lines.iter().find(|item| item.id == *line).map(|item| item.name.clone()))
                .unwrap_or_else(|| if line == "platform" || line.starts_with("pf_") { "公共网络".into() } else { "账号线路".into() }),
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

    pub async fn observed_label(&self) -> String {
        let mut label = self.label();
        if let Some(lease) = &self.dial.line
            && let Some(path) = lease.path().await
        {
            label.push_str(" · ");
            label.push_str(path);
        }
        label
    }

    pub fn valid(&self) -> bool {
        credential_current(&self.credential)
            && if let Some(epoch) = self.team_epoch {
                self.account.snapshot().is_some_and(|state| state.directory_epoch == epoch && state.membership().as_ref() == Some(&self.membership))
            } else if let Some(id) = &self.id_session {
                id.valid()
            } else {
                self.account.peer_cutoff(&self.membership, self.device.uuid).is_some_and(|current| current <= self.cutoff)
            }
    }

    pub(super) fn tools(&self) -> Option<ViewerToolsRoute> {
        (self.credential.scope == CredentialScope::Full && self.valid()).then(|| ViewerToolsRoute {
            credential: self.credential.clone(),
            owner: ToolsOwner::Viewer { dial: Arc::downgrade(&self.dial), ended: self.tools_owner.subscribe() },
        })
    }

    pub fn datagram_endpoint(&self) -> SocketAddr {
        self.dial.endpoint
    }

    pub(super) fn proxied_relay(&self) -> bool {
        matches!(self.route, AccountRoute::Relay(_)) && requires_proxy(&self.route)
    }

    pub(super) fn proxied_direct(&self) -> bool {
        matches!(self.route, AccountRoute::Lan { .. }) && requires_proxy(&self.route)
    }

    pub(super) fn diagnostic_control_route(&self) -> super::app::DiagnosticControlRoute {
        use super::app::DiagnosticControlRoute;
        match &self.route {
            AccountRoute::Lan { .. } | AccountRoute::PublicDirect { .. } => DiagnosticControlRoute::Direct,
            AccountRoute::Line { .. } => DiagnosticControlRoute::Tailnet,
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
        if self.team_epoch.is_some() {
            return;
        }
        let result = if end.host_ended || end.local_stop { "ok" } else { "failed" };
        if let Some(id) = &mut self.id_session {
            id.set_result(result);
            return;
        }
        let route = match &self.route {
            AccountRoute::Line { line, .. } => format!("line:{line}"),
            _ => session_route(&self.route).into(),
        };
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
    credential: AccountCredential,
    owner: ToolsOwner,
}

impl ViewerToolsRoute {
    pub(super) fn file_history_target(&self) -> Option<super::file_viewer::history::Target> {
        let ToolsOwner::Account { member, peer, .. } = &self.owner else { return None };
        Some(super::file_viewer::history::Target { member: member.clone(), peer: *peer })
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
