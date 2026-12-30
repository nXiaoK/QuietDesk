use super::relay::Relay;
use crate::account::Bridge;
use quietdesk_core::PairingKey;
use quietdesk_core::account::{
    AccountBridge, AccountBridgeError, AccountRoute, ExchangeResult, RoutePlan,
    resolve_public_direct,
};
use quietdesk_core::account_exchange::request_account_unattended;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::invitation::ConnectionInvitation;
use quietdesk_core::outbound_proxy::{self, Scope};
use quietdesk_core::tls::{self, CredentialScope, SecureStream};
use quietdesk_core::unattended_password::{self, PIN_INVALID, PIN_REQUIRED};
use quietdesk_core::{
    account::{AccountRelayRoute, DeviceId, SessionId},
    relay_choice::{Picker, Selection},
    reliability::Attempt,
};
use serde_json::json;
use std::cell::RefCell;
use std::net::SocketAddr;
use std::rc::Rc;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::net::TcpStream;
use uuid::Uuid;

pub enum Destination {
    Assistance(quietdesk_desktop_native::assistance::Endpoint),
    Identity(tokio::sync::Mutex<Box<super::identity::Identity>>),
    Paired {
        host: String,
        port: u16,
        key: PairingKey,
    },
    Account(Uuid),
    Relay {
        node: Box<super::relay::Node>,
        id: Uuid,
        key: PairingKey,
    },
}

impl Destination {
    pub fn paired(host: &str, port: u16, key: PairingKey) -> Result<Self> {
        let host = ConnectionInvitation::new(host.trim(), port, &key)?.address;
        Ok(Self::Paired { host, port, key })
    }

    pub fn invitation(text: &str) -> Result<Self> {
        let invite = ConnectionInvitation::parse(text)
            .ok_or_else(|| DeskError::invalid("无效的 QuietDesk 配对邀请"))?;
        Self::paired(
            &invite.address,
            invite.port,
            PairingKey::parse(&invite.code)?,
        )
    }
}

#[derive(Clone, Copy)]
pub(super) enum Intent {
    Desktop,
    Applications,
    Probe,
}

impl Intent {
    fn params(self, id: Uuid) -> serde_json::Value {
        match self {
            Self::Desktop | Self::Applications => {
                json!({"uuid":id,"ticketRelay":true,"publicDirect":!outbound_proxy::required(Scope::Direct),"exchange":!outbound_proxy::required(Scope::Relay)})
            }
            Self::Probe => json!({"uuid":id}),
        }
    }
}

// Read account state off the SDL thread. The workspace pipe serializes
// requests, so validate again after a potentially slow relay preparation
// instead of treating time spent in that queue as an account revocation.
struct PickerBridge {
    inner: Arc<dyn AccountBridge>,
    target: RelayTarget,
    revoked: AtomicBool,
}
impl PickerBridge {
    fn valid(&self) -> bool {
        !self.revoked.load(Ordering::Acquire)
            && self.target.expires.is_none_or(|exp| exp > unix_time())
    }
    fn check(&self) -> bool {
        let t = &self.target;
        if !self.valid()
            || self
                .inner
                .request("account.state", json!({}))
                .ok()
                .and_then(|s| switchable(&s, t.route.device_id, t.nid, t.session.as_ref()))
                != Some(t.access)
        {
            self.revoked.store(true, Ordering::Release);
            return false;
        }
        self.valid()
    }
}
impl AccountBridge for PickerBridge {
    fn request(
        &self,
        op: &str,
        params: serde_json::Value,
    ) -> std::result::Result<serde_json::Value, AccountBridgeError> {
        if matches!(op, "relay.nodes" | "relay.switch") && self.check() {
            let response = self.inner.request(op, params);
            if self.check() {
                return response;
            }
        }
        Err(AccountBridgeError {
            code: "invalid".into(),
            message: "Session scope expired".into(),
        })
    }
}

struct RelayTarget {
    nid: DeviceId,
    route: AccountRelayRoute,
    session: Option<SessionId>,
    expires: Option<i64>,
    access: SwitchAccess,
}

#[derive(PartialEq, Eq, Clone, Copy)]
struct SwitchAccess {
    epoch: u64,
    cutoff: i64,
    exchange: bool,
}

fn switchable(
    state: &serde_json::Value,
    device: Uuid,
    nid: DeviceId,
    session: Option<&SessionId>,
) -> Option<SwitchAccess> {
    let features = &state["server"]["features"];
    if state["phase"] != "loggedIn"
        || features["platformRelay"] != true
        || features["clientRouteSwitch"] != true
    {
        return None;
    }
    let key = device.to_string();
    if let Some(id) = session {
        // The workspace only vouches for the authenticated, started ID
        // session. Cross-account devices never enter the account directory.
        if state["switchSession"] != id.as_str() || features["idRelaySwitch"] != true {
            return None;
        }
    } else if !state["devices"].as_array()?.iter().any(|d| {
        d["uuid"] == key
            && d["nid"] == u32::from(nid)
            && d["self"] != true
            && d["status"] == "connectable"
            && d["relaySwitchable"] == true
    }) {
        return None;
    }
    Some(SwitchAccess {
        epoch: state["directoryEpoch"].as_u64()?,
        cutoff: state["peerCutoff"]
            .as_i64()
            .or_else(|| state["revokedAt"][&key].as_i64())
            .unwrap_or_else(|| {
                i64::from(
                    state["revoked"]
                        .as_array()
                        .is_some_and(|v| v.iter().any(|id| id == &key)),
                )
            }),
        exchange: features["exchangeRelay"] == true,
    })
}

pub struct Target {
    active: RefCell<Option<RelayTarget>>,
    handoff: RefCell<Option<super::identity::Lease>>,
    destination: Destination,
    bridge: Option<Arc<dyn AccountBridge>>,
    /// The host's unattended password, once known; reconnections reuse it.
    pin: RefCell<String>,
    ask_pin: bool,
    opened: std::time::Instant,
}

const DIRECTORY_SYNC: Duration = Duration::from_secs(8);

/// Asks for an unattended host's password; `None` if the user declined.
pub(crate) async fn ask_pin(again: bool) -> Option<String> {
    let text = if again {
        "无人值守密码不正确，请重新输入 6 位数字密码"
    } else {
        "此设备已开启无人值守，请输入它的 6 位数字密码"
    };
    // Closes the dialog if the connection is abandoned while it is open.
    struct Dialog(std::process::Child);
    impl Drop for Dialog {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let mut dialog = Dialog(
        std::process::Command::new("zenity")
            .args([
                "--entry",
                "--hide-text",
                "--title=QuietDesk",
                "--text",
                text,
            ])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .spawn()
            .ok()?,
    );
    let status = loop {
        match dialog.0.try_wait().ok()? {
            Some(status) => break status,
            None => tokio::time::sleep(Duration::from_millis(100)).await,
        }
    };
    let mut pin = String::new();
    std::io::Read::read_to_string(dialog.0.stdout.as_mut()?, &mut pin).ok()?;
    let pin = pin.trim().to_owned();
    (status.success() && unattended_password::valid(&pin)).then_some(pin)
}

impl Target {
    pub async fn open(destination: Destination) -> Result<Rc<Self>> {
        Self::open_with(destination, None).await
    }

    /// With `pin`, an unattended host is offered that password and the user is never asked.
    pub async fn open_with(destination: Destination, pin: Option<String>) -> Result<Rc<Self>> {
        let bridge = if matches!(
            destination,
            Destination::Account(_) | Destination::Identity(_)
        ) {
            let bridge =
                tokio::task::spawn_blocking(|| Bridge::open().map_err(|error| error.to_string()))
                    .await
                    .map_err(|error| DeskError::platform(error.to_string()))?
                    .map_err(DeskError::platform)?;
            Some(Arc::new(bridge))
        } else {
            None
        };
        Ok(Self::shared(
            destination,
            bridge.map(|value| value as Arc<dyn AccountBridge>),
            pin,
        ))
    }

    pub(super) fn shared(
        destination: Destination,
        bridge: Option<Arc<dyn AccountBridge>>,
        pin: Option<String>,
    ) -> Rc<Self> {
        Rc::new(Self {
            destination,
            bridge,
            active: Default::default(),
            handoff: Default::default(),
            ask_pin: pin.is_none(),
            opened: std::time::Instant::now(),
            pin: RefCell::new(pin.unwrap_or_default()),
        })
    }

    pub async fn report(&self) -> quietdesk_core::connection_report::ConnectionAttempt {
        use quietdesk_core::connection_report::{Entry, Role};
        let entry = match self.destination {
            Destination::Assistance(_) => Entry::Assist,
            Destination::Account(_) => Entry::Account,
            Destination::Identity(_) => Entry::Id,
            Destination::Paired { .. } => Entry::Manual,
            Destination::Relay { .. } => Entry::Relay,
        };
        crate::telemetry::begin(self.bridge.clone(), Role::Viewer, entry).await
    }

    pub fn link(&self, connection: &Connection) -> quietdesk_desktop_native::session::Link {
        use quietdesk_desktop_native::session::{Link, Path};
        let mut link = Link::default();
        if let Destination::Assistance(offer) = &self.destination {
            link.begin_assistance(offer);
        } else if let Some(relay) = &connection.relay {
            link.begin(relay.route());
            link.routing(outbound_proxy::required(Scope::Relay), None);
        } else {
            let proxy = outbound_proxy::required(Scope::Direct);
            let ip = if proxy {
                match &self.destination {
                    Destination::Paired { host, .. } => host.parse().ok(),
                    _ => None,
                }
            } else {
                connection.stream.get_ref().peer_addr().ok().map(|v| v.ip())
            };
            link.begin(Path::direct(ip).into());
            link.routing(proxy, None);
        }
        link
    }

    pub(super) fn picker(&self, attempt: &Attempt) -> Option<Picker> {
        let target = self.active.take()?;
        let kernel = self.bridge.clone()?;
        let scope = Arc::new(PickerBridge {
            inner: kernel,
            target,
            revoked: AtomicBool::new(false),
        });
        let active = scope.clone();
        let t = &scope.target;
        let picker = attempt.relay_picker_for_session(
            scope.clone(),
            t.nid,
            &t.route,
            t.access.exchange,
            move || active.valid(),
            t.session.clone(),
        )?;
        let weak = Arc::downgrade(&scope);
        tokio::spawn(async move {
            while let Some(check) = weak.upgrade() {
                if !tokio::task::spawn_blocking(move || check.check())
                    .await
                    .unwrap_or(false)
                {
                    break;
                }
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
        });
        Some(picker)
    }

    pub(super) fn handoff(&self, lease: super::identity::Lease) {
        self.handoff.replace(Some(lease));
    }

    async fn identity_picker(&self, connection: &Connection, nid: DeviceId) {
        let Some(lease) = &connection.lease else {
            return;
        };
        let Some((route, credential)) = &lease.switch else {
            return;
        };
        let Some(kernel) = self.bridge.clone() else {
            return;
        };
        if let Ok(state) = request(kernel, "account.state", json!({})).await
            && let Some(access) = switchable(&state, route.device_id, nid, Some(&lease.id))
        {
            self.active.replace(Some(RelayTarget {
                nid,
                route: route.clone(),
                session: Some(lease.id.clone()),
                expires: (!credential.persistent).then_some(credential.exp),
                access,
            }));
        }
    }
    pub(super) async fn connect_selected(
        &self,
        intent: Intent,
        choice: Option<Selection>,
    ) -> Result<Connection> {
        self.active.take();
        let Some(choice) = choice else {
            return self.connect(intent).await;
        };
        if let Destination::Identity(info) = &self.destination {
            let lease = self
                .handoff
                .take()
                .ok_or_else(|| DeskError::invalid("ID 会话已结束"))?;
            let nid = info.lock().await.nid;
            let connection = lease
                .reconnect(
                    choice.into_plan(),
                    nid,
                    matches!(intent, Intent::Applications),
                )
                .await?;
            self.identity_picker(&connection, nid).await;
            return Ok(connection);
        }
        let Destination::Account(id) = self.destination else {
            return Err(DeskError::invalid("当前连接无法切换中继"));
        };
        self.account(
            id,
            intent,
            self.bridge
                .as_ref()
                .ok_or_else(|| DeskError::invalid("账号已退出"))?,
            Some(choice),
        )
        .await
    }

    pub async fn connect(&self, intent: Intent) -> Result<Connection> {
        let apps = matches!(intent, Intent::Applications);
        match &self.destination {
            Destination::Assistance(offer) if matches!(intent, Intent::Desktop) => {
                let (stream, hello) = offer.connect().await?;
                Ok(Connection {
                    hello: Some(hello),
                    stream,
                    relay: None,
                    lease: None,
                })
            }
            Destination::Assistance(_) => Err(DeskError::invalid("Assistance cannot be probed")),
            Destination::Identity(info) => {
                if matches!(intent, Intent::Probe) {
                    return Err(DeskError::invalid("Cannot probe this ID"));
                }
                let source = self
                    .bridge
                    .as_ref()
                    .ok_or_else(|| DeskError::invalid("Sign in again."))?;
                let mut identity = info.lock().await;
                let connection = identity.connect(source.clone(), apps).await?;
                self.identity_picker(&connection, identity.nid).await;
                Ok(connection)
            }
            Destination::Paired { host, port, key } if apps => {
                let (stream, hello) =
                    quietdesk_desktop_native::applications::direct(host, *port, key).await?;
                Ok(Connection {
                    stream,
                    hello: Some(hello),
                    lease: None,
                    relay: None,
                })
            }
            Destination::Paired { host, port, key } => Ok(Connection {
                hello: None,
                lease: None,
                stream: tls::dial_device(host, *port, key, None).await?,
                relay: None,
            }),
            Destination::Relay { node, id, key } => {
                let (tcp, bridge) = node.connect(*id).await?;
                let relay = super::relay::Relay::manual(bridge);
                if apps {
                    let (stream, hello) =
                        quietdesk_desktop_native::applications::open(tcp, key, None, true).await?;
                    return Ok(Connection {
                        stream,
                        hello: Some(hello),
                        relay: Some(relay),
                        lease: None,
                    });
                }
                Ok(Connection {
                    stream: tls::connect_on(tcp, key).await?,
                    relay: Some(relay),
                    hello: None,
                    lease: None,
                })
            }
            Destination::Account(id) => {
                self.account(
                    *id,
                    intent,
                    self.bridge.as_ref().expect("account target has a bridge"),
                    None,
                )
                .await
            }
        }
    }

    async fn account(
        &self,
        id: Uuid,
        intent: Intent,
        bridge: &Arc<dyn AccountBridge>,
        selected: Option<Selection>,
    ) -> Result<Connection> {
        let choice = if let Some(selection) = selected {
            selection.into_plan()
        } else {
            let plan = loop {
                match request(bridge.clone(), "account.routes", intent.params(id)).await {
                    // A bridge that has just started still plans from the directory it saved last time.
                    Err(DeskError::Network(_)) if self.opened.elapsed() < DIRECTORY_SYNC => {
                        tokio::time::sleep(Duration::from_millis(500)).await
                    }
                    plan => break plan?,
                }
            };
            serde_json::from_value(plan).map_err(|_| DeskError::invalid("无效的同账号连接线路"))?
        };
        let RoutePlan::Account { target, routes } = choice else {
            return Err(DeskError::invalid("此设备需要通过其他方式认证"));
        };
        if target.uuid != id {
            return Err(DeskError::invalid("账号线路指向其他设备"));
        }

        let mut failure = DeskError::invalid("没有可用的同账号连接线路");
        for route in routes {
            let mut relay = None;
            let mut picker = None;
            let address = match route {
                AccountRoute::Lan { host, port } => SocketAddr::new(host, port),
                AccountRoute::PublicDirect { host, port } => {
                    if outbound_proxy::required(Scope::Direct) {
                        continue;
                    }
                    match resolve_public_direct(&host, port).await {
                        Ok(address) => address,
                        Err(error) => {
                            failure = error;
                            continue;
                        }
                    }
                }
                AccountRoute::Relay(node) if !matches!(intent, Intent::Probe) => {
                    if outbound_proxy::required(Scope::Relay) && node.exchange.is_some() {
                        continue;
                    }
                    let opened = match Relay::open(bridge.clone(), node.clone(), id).await {
                        Ok(value) => value,
                        Err(error) => {
                            failure = error;
                            continue;
                        }
                    };
                    if let Ok(state) = request(bridge.clone(), "account.state", json!({})).await
                        && let Some(access) = switchable(&state, id, target.nid, None)
                    {
                        picker = Some(RelayTarget {
                            nid: target.nid,
                            route: node,
                            session: None,
                            expires: None,
                            access,
                        });
                    }
                    let address = opened.endpoint();
                    relay = Some(opened);
                    address
                }
                AccountRoute::Relay(_) => continue,
            };
            // An unattended host turns the viewer away until it offers the right password.
            let credential = loop {
                let tcp = match dial(address, relay.is_some()).await {
                    Ok(value) => value,
                    Err(error) => break Err(error),
                };
                let pin = self.pin.borrow().clone();
                match request_account_unattended(tcp, bridge.as_ref(), id, &pin).await {
                    Ok(ExchangeResult::Approved { credential, host })
                        if host.uuid == id
                            && host.nid == target.nid
                            && credential.scope == CredentialScope::Full
                            && !credential.persistent
                            && credential.exp > unix_time() =>
                    {
                        break Ok(credential);
                    }
                    Ok(ExchangeResult::Approved { .. }) => {
                        return Err(DeskError::invalid("无效的同账号会话凭据"));
                    }
                    Ok(ExchangeResult::Rejected(error))
                        if self.ask_pin
                            && [PIN_REQUIRED, PIN_INVALID].contains(&&*error.reason) =>
                    {
                        self.pin.borrow_mut().clear();
                        match ask_pin(error.reason == PIN_INVALID).await {
                            Some(pin) => *self.pin.borrow_mut() = pin,
                            None => return Err(DeskError::invalid("未输入无人值守密码")),
                        }
                    }
                    Ok(ExchangeResult::Rejected(error)) => {
                        let message = match error.reason.as_str() {
                            PIN_REQUIRED => "此设备需要无人值守密码".into(),
                            PIN_INVALID => "无人值守密码不正确".into(),
                            unattended_password::PIN_LOCKED => {
                                "无人值守密码多次输错，已暂时锁定，请稍后再试".into()
                            }
                            _ if error.message.is_empty() => error.reason,
                            _ => error.message,
                        };
                        return Err(DeskError::invalid(message));
                    }
                    Err(error) if error.retry_next_route() => {
                        break Err(DeskError::Network(error.to_string()));
                    }
                    Err(error) => return Err(DeskError::invalid(error.to_string())),
                }
            };
            let credential = match credential {
                Ok(credential) => credential,
                Err(error) => {
                    failure = error;
                    continue;
                }
            };
            let tcp = dial(address, relay.is_some()).await?;
            self.active.replace(picker);
            if matches!(intent, Intent::Applications) {
                let (stream, hello) = quietdesk_desktop_native::applications::open(
                    tcp,
                    &credential.key,
                    Some(credential.id),
                    true,
                )
                .await?;
                return Ok(Connection {
                    stream,
                    relay,
                    hello: Some(hello),
                    lease: None,
                });
            }
            let stream = tls::connect_trusted_on(tcp, credential.id, &credential.key).await?;
            return Ok(Connection {
                stream,
                relay,
                hello: None,
                lease: None,
            });
        }
        Err(failure)
    }
}

pub(super) async fn dial(address: SocketAddr, relay: bool) -> Result<TcpStream> {
    let limit = Duration::from_secs(8);
    if relay {
        if !address.ip().is_loopback() {
            return Err(DeskError::invalid("Invalid local bridge"));
        }
        return Ok(tokio::time::timeout(limit, TcpStream::connect(address))
            .await
            .map_err(|_| DeskError::Network("中继本机连接超时".into()))??);
    }
    outbound_proxy::connect(
        Scope::Direct,
        &address.ip().to_string(),
        address.port(),
        limit,
    )
    .await
}

pub(super) async fn request(
    bridge: Arc<dyn AccountBridge>,
    operation: &'static str,
    params: serde_json::Value,
) -> Result<serde_json::Value> {
    tokio::task::spawn_blocking(move || bridge.request(operation, params))
        .await
        .map_err(|error| DeskError::platform(error.to_string()))?
        .map_err(|error| match error.code.as_str() {
            "no_route" => DeskError::Network(error.message),
            _ => DeskError::invalid(error.message),
        })
}

pub(super) fn unix_time() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}

pub(super) struct Connection {
    pub hello: Option<quietdesk_core::wire::Message>,
    pub lease: Option<super::identity::Lease>,
    pub stream: SecureStream,
    pub relay: Option<Relay>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn revocation_during_switch_discards_the_plan() {
        struct Revoke(std::sync::Mutex<serde_json::Value>);
        impl AccountBridge for Revoke {
            fn request(
                &self,
                op: &str,
                _: serde_json::Value,
            ) -> std::result::Result<serde_json::Value, AccountBridgeError> {
                let mut snapshot = self.0.lock().unwrap();
                match op {
                    "account.state" => Ok(snapshot.clone()),
                    "relay.switch" => {
                        snapshot["peerCutoff"] = json!(11);
                        Ok(json!({"mode":"account"}))
                    }
                    _ => panic!("unexpected request"),
                }
            }
        }
        let uuid = Uuid::new_v4();
        let nid = DeviceId::try_from(123456789).unwrap();
        let snapshot = json!({"phase":"loggedIn","directoryEpoch":1,"peerCutoff":10,
            "server":{"features":{"platformRelay":true,"clientRouteSwitch":true}},
            "devices":[{"uuid":uuid,"nid":nid,"status":"connectable","relaySwitchable":true}]});
        let target = RelayTarget {
            nid,
            session: None,
            expires: None,
            access: switchable(&snapshot, uuid, nid, None).unwrap(),
            route: serde_json::from_value(
                json!({"node":"ra","deviceID":uuid,"endpoint":"tls://relay.invalid:443"}),
            )
            .unwrap(),
        };
        let guard = PickerBridge {
            target,
            inner: Arc::new(Revoke(std::sync::Mutex::new(snapshot))),
            revoked: AtomicBool::new(false),
        };
        assert!(guard.valid());
        assert!(
            guard
                .request("relay.switch", json!({"uuid":uuid,"node":"rb"}))
                .is_err()
        );
        assert!(!guard.valid());
    }

    #[test]
    fn switching_requires_the_current_account_peer_and_capabilities() {
        let uuid = Uuid::new_v4();
        let nid = DeviceId::try_from(123456789).unwrap();
        let mut state = json!({"phase":"loggedIn","directoryEpoch":2,"server":{"features":{"platformRelay":true,"clientRouteSwitch":true}},"devices":[{"uuid":uuid,"nid":nid,"status":"connectable","relaySwitchable":true}]});
        let access = |s: &serde_json::Value| switchable(s, uuid, nid, None);
        assert!(switchable(&state, Uuid::new_v4(), nid, None).is_none());
        let before = access(&state).unwrap();
        state["peerCutoff"] = json!(1234);
        assert!(access(&state) != Some(before));
        state["peerCutoff"] = json!(0);
        state["directoryEpoch"] = json!(3);
        assert!(access(&state) != Some(before));
        state["phase"] = json!("suspended");
        assert!(access(&state).is_none());
        state["phase"] = json!("loggedIn");
        state["devices"][0]["status"] = json!("offline");
        assert!(access(&state).is_none());
        let session = SessionId::try_from("s_AAAAAAAAAAAAAAAAAAAAAA".to_owned()).unwrap();
        assert!(switchable(&state, uuid, nid, Some(&session)).is_none());
        state["switchSession"] = json!(session);
        assert!(switchable(&state, uuid, nid, Some(&session)).is_none());
        state["server"]["features"]["idRelaySwitch"] = json!(true);
        assert!(switchable(&state, uuid, nid, Some(&session)).is_some());
        state["devices"][0]["status"] = json!("connectable");
        state["server"]["features"]["clientRouteSwitch"] = json!(false);
        assert!(access(&state).is_none());
        assert!(switchable(&state, uuid, nid, Some(&session)).is_none());
    }
    #[test]
    fn probes_never_request_ticket_or_metered_routes() {
        let id = Uuid::new_v4();
        assert_eq!(Intent::Probe.params(id), json!({"uuid":id}));
        assert_eq!(
            Intent::Desktop.params(id),
            json!({"uuid":id, "ticketRelay":true, "publicDirect":true,"exchange":true})
        );
    }
}
