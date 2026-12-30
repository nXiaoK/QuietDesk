//! Cross-account IDs use a distinct, desktop-only grant. Never upgrade
//! this session into a file, tunnel or same-account authorization.
use super::{
    relay::Relay,
    target::{self, Connection},
};
use quietdesk_core::{
    account::{
        AccountBridge, AccountCredential, AccountRelayRoute, AccountRoute, DeviceId,
        ExchangeResult, RoutePlan, SessionId, resolve_public_direct,
    },
    account_exchange::request_code,
    error::{DeskError, Result},
    outbound_proxy::{self, Scope},
    tls::CredentialScope,
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{net::SocketAddr, sync::Arc, time::Instant};
use uuid::Uuid;

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Identity {
    pub nid: DeviceId,
    pub secret: String,
    pub expected: Option<Uuid>,
    pub trusted: Option<AccountCredential>,
}
pub(super) struct Lease {
    bridge: Arc<dyn AccountBridge>,
    pub(super) id: SessionId,
    pub(super) switch: Option<(AccountRelayRoute, AccountCredential)>,
    result: Option<&'static str>,
    start: Option<Instant>,
}
impl Lease {
    fn new(bridge: Arc<dyn AccountBridge>, id: SessionId) -> Self {
        Self {
            bridge,
            id,
            switch: None,
            result: Some("failed"),
            start: None,
        }
    }
    async fn begin(&mut self, path: &str) -> Result<()> {
        target::request(
            self.bridge.clone(),
            "session.begin",
            json!({"session":self.id,"role":"viewer","route":path}),
        )
        .await?;
        self.start = Some(Instant::now());
        Ok(())
    }
    pub fn complete(&mut self, ok: bool) {
        self.result = Some(if ok { "ok" } else { "failed" });
    }

    // A committed change keeps the original authenticated desktop grant.
    // Never request another code or turn a desktop grant into full access.
    pub(super) async fn reconnect(
        mut self,
        plan: RoutePlan,
        nid: DeviceId,
        apps: bool,
    ) -> Result<Connection> {
        let RoutePlan::Code {
            session,
            target,
            mut routes,
        } = plan
        else {
            return Err(invalid());
        };
        let (original, credential) = self.switch.take().ok_or_else(invalid)?;
        let Some(AccountRoute::Relay(route)) = routes.pop() else {
            return Err(invalid());
        };
        if !routes.is_empty()
            || session != self.id
            || target.nid != nid
            || route.device_id != original.device_id
            || credential.scope != CredentialScope::Desktop
            || (!credential.persistent && credential.exp <= target::unix_time())
        {
            return Err(invalid());
        }
        let path = Path::open(AccountRoute::Relay(route.clone()), &self).await?;
        let (stream, hello) = quietdesk_desktop_native::applications::open(
            path.stream().await?,
            &credential.key,
            Some(credential.id),
            apps,
        )
        .await?;
        self.switch = Some((route, credential));
        Ok(Connection {
            stream,
            relay: path.relay,
            hello: Some(hello),
            lease: Some(self),
        })
    }
}
impl Drop for Lease {
    fn drop(&mut self) {
        let Some(result) = self.result.take() else {
            return;
        };
        let seconds = self.start.map_or(0, |start| start.elapsed().as_secs());
        let params = json!({"session":self.id,"result":result,"seconds":seconds});
        let bridge = self.bridge.clone();
        // The owning workspace also closes this exact ID on child exit.
        tokio::task::spawn_blocking(move || {
            let _ = bridge.request("session.end", params);
        });
    }
}

struct Path {
    address: SocketAddr,
    relay: Option<Relay>,
    kind: &'static str,
    host: Option<Uuid>,
}
impl Path {
    async fn open(route: AccountRoute, lease: &Lease) -> Result<Self> {
        match route {
            AccountRoute::Lan { host, port }
                if port != 0 && !host.is_unspecified() && !host.is_multicast() =>
            {
                Ok(Self {
                    address: SocketAddr::new(host, port),
                    relay: None,
                    kind: "lan",
                    host: None,
                })
            }
            AccountRoute::PublicDirect { host, port }
                if !outbound_proxy::required(Scope::Direct) =>
            {
                Ok(Self {
                    address: resolve_public_direct(&host, port).await?,
                    relay: None,
                    kind: "publicDirect",
                    host: None,
                })
            }
            AccountRoute::Relay(r)
                if !r.device_id.is_nil()
                    && r.traffic.is_none()
                    && !(r.exchange.is_some() && outbound_proxy::required(Scope::Relay)) =>
            {
                let host = r.device_id;
                let relay =
                    Relay::open_for(lease.bridge.clone(), r, host, Some(lease.id.clone())).await?;
                Ok(Self {
                    address: relay.endpoint(),
                    relay: Some(relay),
                    kind: "relay",
                    host: Some(host),
                })
            }
            _ => Err(invalid()),
        }
    }
    async fn stream(&self) -> Result<tokio::net::TcpStream> {
        target::dial(self.address, self.relay.is_some()).await
    }
}
fn invalid() -> DeskError {
    DeskError::invalid("ID 会话、目标或权限已变化，请重新连接。")
}
fn needs_code() -> DeskError {
    DeskError::invalid("请输入对方的验证码或固定密码。")
}

impl Identity {
    pub fn validate(&self) -> Result<()> {
        if self.expected.is_some_and(|id| id.is_nil())
            || self.secret.len() > 256
            || self.secret.contains(char::is_control)
        {
            return Err(invalid());
        }
        if self.secret.is_empty() {
            let credential = self.trusted.as_ref().ok_or_else(needs_code)?;
            if self.expected.is_none()
                || !credential.persistent
                || credential.scope != CredentialScope::Desktop
            {
                return Err(invalid());
            }
        }
        Ok(())
    }
    pub(super) async fn connect(
        &mut self,
        bridge: Arc<dyn AccountBridge>,
        apps: bool,
    ) -> Result<Connection> {
        self.validate()?;
        let query = json!({"nid":self.nid,"ticketRelay":true,"exchange":!outbound_proxy::required(Scope::Relay),"publicDirect":!outbound_proxy::required(Scope::Direct)});
        // Registration may be visible to the relay slightly before its first
        // host heartbeat reaches the directory. Retry that offer once, never
        // the credential exchange or an explicit host rejection.
        let reply = match target::request(bridge.clone(), "account.routes", query.clone()).await {
            Err(DeskError::Network(_)) => {
                tokio::time::sleep(std::time::Duration::from_millis(450)).await;
                target::request(bridge.clone(), "account.routes", query).await?
            }
            value => value?,
        };
        let can_switch = reply["idSwitch"] == true;
        let RoutePlan::Code {
            session,
            target,
            routes,
        } = serde_json::from_value(reply).map_err(|_| invalid())?
        else {
            return Err(invalid());
        };
        let mut lease = Lease::new(bridge.clone(), session);
        if target.nid != self.nid {
            return Err(invalid());
        }
        let mut failure = DeskError::invalid("没有可用的跨账号线路。");
        let mut attempted_proxy = false;
        for route in routes {
            let switch_route = match &route {
                AccountRoute::Relay(r) if can_switch => Some(r.clone()),
                _ => None,
            };
            let proxied = outbound_proxy::required(if matches!(route, AccountRoute::Relay(_)) {
                Scope::Relay
            } else {
                Scope::Direct
            });
            if attempted_proxy && !proxied {
                continue;
            }
            attempted_proxy = proxied;
            let path = match Path::open(route, &lease).await {
                Ok(p) => p,
                Err(e) => {
                    failure = e;
                    continue;
                }
            };
            if self
                .expected
                .is_some_and(|id| path.host.is_some_and(|peer| peer != id))
            {
                return Err(invalid());
            }
            let tcp = match path.stream().await {
                Ok(tcp) => tcp,
                Err(e) => {
                    failure = e;
                    continue;
                }
            };
            let (tcp, cred) = if !self.secret.is_empty() {
                let reply =
                    match request_code(tcp, bridge.as_ref(), self.nid, &self.secret, &lease.id)
                        .await
                    {
                        Ok(v) => v,
                        Err(e) if e.retry_next_route() => {
                            failure = DeskError::Network(e.to_string());
                            continue;
                        }
                        Err(e) => return Err(DeskError::invalid(e.to_string())),
                    };
                self.secret.clear();
                match reply {
                    ExchangeResult::Approved { credential, host }
                        if !host.uuid.is_nil()
                            && host.nid == self.nid
                            && self.expected.is_none_or(|peer| peer == host.uuid)
                            && path.host.is_none_or(|id| id == host.uuid)
                            && credential.scope == CredentialScope::Desktop
                            && (credential.persistent || credential.exp > target::unix_time()) =>
                    {
                        self.expected = Some(host.uuid);
                        (path.stream().await?, credential)
                    }
                    ExchangeResult::Approved { .. } => return Err(invalid()),
                    ExchangeResult::Rejected(reason) => {
                        lease.result = Some(match reason.reason.as_str() {
                            "bad_secret" => "bad_secret",
                            "denied" => "denied",
                            "locked" => "locked",
                            _ => "failed",
                        });
                        let why = if reason.reason == "locked" && reason.retry_after > 0 {
                            format!("对方已暂时锁定验证，请在 {} 秒后重试。", reason.retry_after)
                        } else if reason.message.is_empty() {
                            "对方拒绝访问。".into()
                        } else {
                            reason.message
                        };
                        return Err(DeskError::invalid(why).with_access_problem(&reason.reason));
                    }
                }
            } else {
                (tcp, self.trusted.clone().ok_or_else(needs_code)?)
            };
            let (stream, hello) =
                quietdesk_desktop_native::applications::open(tcp, &cred.key, Some(cred.id), apps)
                    .await?;
            lease.begin(path.kind).await?;
            if let Some(route) = switch_route {
                lease.switch = Some((route, cred.clone()));
            }
            if cred.persistent {
                self.trusted = Some(cred)
            }
            return Ok(Connection {
                stream,
                relay: path.relay,
                hello: Some(hello),
                lease: Some(lease),
            });
        }
        Err(failure)
    }
}
#[cfg(test)]
mod tests;
