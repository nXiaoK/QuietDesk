//! Dedicated, capability-bound routes for file and TCP tools. A viewer's
//! desktop channel cannot be substituted for either service.
use super::*;
use crate::desktop::relay::{Node, Relay};
use quietdesk_core::PairingKey;
use quietdesk_core::account::{
    AccountCredential, AccountRoute, ExchangeResult, RoutePlan, resolve_public_direct,
};
use quietdesk_core::account_exchange::request_account_unattended;
use quietdesk_core::error::{DeskError, Result as CoreResult};
use quietdesk_core::invitation::ConnectionInvitation;
use quietdesk_core::outbound_proxy::{self, Scope};
use quietdesk_core::tls::{self, CredentialScope, SecureStream};
use quietdesk_core::traffic::Tool;
use quietdesk_core::unattended_password::{PIN_INVALID, PIN_REQUIRED};
use quietdesk_desktop_native::spending::{self, Approval};
use tokio::net::TcpStream;

#[derive(Clone)]
pub(super) struct Peer {
    pub id: String,
    pub name: String,
    target: Target,
}

#[derive(Clone)]
enum Target {
    Direct(ConnectionInvitation),
    Synced {
        owner: Owner,
        node: Box<Node>,
        id: Uuid,
        key: PairingKey,
    },
    Account {
        context: Context,
        uuid: Uuid,
        nid: quietdesk_core::account::DeviceId,
        cutoff: i64,
    },
}

#[derive(Clone)]
pub(super) struct Route {
    pub peer: Peer,
    pub platform: Option<bool>,
    pub price: Option<rpc::TransferPrice>,
    host: String,
    port: u16,
    key: PairingKey,
    trusted: Option<(Uuid, CredentialScope, i64)>,
    _lease: Option<Arc<Relay>>,
}

fn ended() -> DeskError {
    DeskError::invalid("Tool authorization expired")
}

pub(super) fn cutoff(state: &Value, id: Uuid) -> i64 {
    let key = id.to_string();
    state["revokedAt"][&key].as_i64().unwrap_or_else(|| {
        i64::from(
            state["revoked"]
                .as_array()
                .is_some_and(|a| a.iter().any(|v| *v == key)),
        )
    })
}

impl Peer {
    pub fn synced(owner: Owner, node: Box<Node>, id: Uuid, key: PairingKey) -> Self {
        Self {
            id: token(),
            name: format!("{} · {}", node.name, id),
            target: Target::Synced {
                owner,
                node,
                id,
                key,
            },
        }
    }
    pub fn saved(record: &records::Saved) -> Option<Self> {
        let mut p = Self::paired(record.target("", true).ok()?);
        p.id = record.id.clone();
        p.name = record.name.clone();
        Some(p)
    }
    pub fn account_id(&self) -> Option<(Uuid, i64)> {
        match &self.target {
            Target::Account { uuid, cutoff, .. } => Some((*uuid, *cutoff)),
            _ => None,
        }
    }
    pub fn paired(invite: ConnectionInvitation) -> Self {
        Self {
            id: token(),
            name: format!("{}:{}", invite.address, invite.port),
            target: Target::Direct(invite),
        }
    }

    pub fn valid(&self, inventory: &Inventory) -> bool {
        match &self.target {
            Target::Direct(_) => true,
            Target::Synced { owner, node, .. } => {
                Some(owner) == inventory.context.owner.as_ref()
                    && relays::synced(&inventory.state).contains(node)
            }
            Target::Account {
                context,
                uuid,
                cutoff: since,
                nid,
            } => {
                context.owner.is_some()
                    && context.owner == inventory.context.owner
                    && cutoff(&inventory.state, *uuid) <= *since
                    && inventory
                        .peers()
                        .any(|p| peer_id(p) == Some(*uuid) && device_id(p) == Some(nid.grouped()))
            }
        }
    }

    pub async fn open(self, tool: Tool, approval: Approval, en: bool) -> CoreResult<Route> {
        self.authorize(Some(tool), approval, en).await
    }
    pub async fn open_wall(
        self,
        en: bool,
    ) -> CoreResult<(quietdesk_core::screen_wall::Viewer, Route)> {
        let (peer, _) = self.account_id().ok_or_else(ended)?;
        let route = self.authorize(None, Approval::default(), en).await?;
        let expected = route._lease.as_ref().map(|_| peer);
        let (id, _, _) = route.trusted.ok_or_else(ended)?;
        let tcp = connect(&route.host, route.port, expected.is_some()).await?;
        let viewer =
            quietdesk_core::screen_wall::Viewer::open(tcp, id, &route.key, expected, en).await?;
        if route.expired() {
            return Err(ended());
        }
        Ok((viewer, route))
    }
    async fn authorize(
        self,
        tool: Option<Tool>,
        approval: Approval,
        en: bool,
    ) -> CoreResult<Route> {
        let Target::Account {
            context, uuid, nid, ..
        } = &self.target
        else {
            if tool.is_none() {
                return Err(ended());
            }
            if let Target::Synced { node, id, key, .. } = &self.target {
                let bridge = node.bridge(*id).await?;
                let port = bridge.local_port();
                return Ok(Route {
                    host: "127.0.0.1".into(),
                    port,
                    key: key.clone(),
                    trusted: None,
                    _lease: Some(Arc::new(Relay::manual(bridge))),
                    platform: None,
                    price: None,
                    peer: self,
                });
            }
            let Target::Direct(direct) = &self.target else {
                unreachable!()
            };
            let route = Route {
                host: direct.address.clone(),
                port: direct.port,
                key: PairingKey::parse(&direct.code)?,
                trusted: None,
                _lease: None,
                platform: None,
                price: None,
                peer: self,
            };
            return Ok(route);
        };
        let uuid = *uuid;
        let bridge = context.bridge.clone().ok_or_else(ended)?;
        let exchange = tool.is_some() && !outbound_proxy::required(Scope::Relay);
        let mut params = json!({"uuid":uuid,"ticketRelay":true,"publicDirect":!outbound_proxy::required(Scope::Direct),"exchange":exchange});
        if let Some(purpose) = tool {
            params["tool"] = purpose.request();
        }
        let value = call(context.clone(), "account.routes", params, en).await?;
        let RoutePlan::Account { target, routes } =
            serde_json::from_value(value).map_err(|_| ended())?
        else {
            return Err(ended());
        };
        if target.uuid != uuid
            || target.nid != *nid
            || tool.is_none() && !target.platform.eq_ignore_ascii_case("macos")
        {
            return Err(ended());
        }
        let mut failed = ended();
        for route in routes {
            let mut lease = None;
            let mut platform = None;
            let mut price = None;
            let address = match route {
                AccountRoute::Lan { host, port } => std::net::SocketAddr::new(host, port),
                AccountRoute::PublicDirect { host, port } => {
                    if outbound_proxy::required(Scope::Direct) {
                        continue;
                    }
                    match resolve_public_direct(&host, port).await {
                        Ok(addr) => addr,
                        Err(e) => {
                            failed = e;
                            continue;
                        }
                    }
                }
                AccountRoute::Relay(mut r) => {
                    if !exchange && r.exchange.is_some() {
                        continue;
                    }
                    if r.device_id != uuid {
                        return Err(ended());
                    }
                    if tool.is_none() {
                        if r.traffic.is_some() || r.exchange.is_some() {
                            return Err(ended());
                        }
                    } else if r.owned.is_none() {
                        let tool = tool.ok_or_else(ended)?;
                        let mut quote = r.traffic.take().ok_or_else(ended)?;
                        quote.validate(&r, tool)?;
                        platform = Some(quote.grant.platform);
                        price = Some(rpc::TransferPrice {
                            platform: quote.grant.platform,
                            available: Some(quote.available.clone()),
                            remaining: Some(quote.platform_remaining.clone()),
                            threshold: Some(quote.threshold.clone()),
                        });
                        approval
                            .confirm(spending::initial(
                                &quote,
                                (tool == Tool::Files).then_some(0),
                            ))
                            .await?;
                        quote.accept(true, quote.second)?;
                        r.traffic = Some(quote);
                    } else if r.traffic.is_some() || r.exchange.is_some() {
                        return Err(ended());
                    }
                    let relay = match Relay::open(bridge.clone(), r, uuid).await {
                        Ok(opened) => opened,
                        Err(e) => {
                            failed = e;
                            continue;
                        }
                    };
                    let addr = relay.endpoint();
                    lease = Some(Arc::new(relay));
                    addr
                }
            };
            let mut pin = String::new();
            let credential = loop {
                let tcp = match connect(&address.ip().to_string(), address.port(), lease.is_some())
                    .await
                {
                    Ok(stream) => stream,
                    Err(e) => {
                        failed = e;
                        break None;
                    }
                };
                match request_account_unattended(tcp, bridge.as_ref(), uuid, &pin).await {
                    Ok(ExchangeResult::Approved { credential, host })
                        if host.uuid == uuid
                            && host.nid == target.nid
                            && credential.scope == CredentialScope::Full
                            && !credential.persistent
                            && credential.exp > now() =>
                    {
                        break Some(credential);
                    }
                    Ok(ExchangeResult::Rejected(error))
                        if matches!(error.reason.as_str(), PIN_REQUIRED | PIN_INVALID) =>
                    {
                        pin = crate::desktop::ask_pin(error.reason == PIN_INVALID)
                            .await
                            .ok_or_else(ended)?;
                    }
                    Ok(ExchangeResult::Rejected(error)) => {
                        return Err(DeskError::invalid(error.message));
                    }
                    Err(e) if e.retry_next_route() => {
                        failed = DeskError::Network(e.to_string());
                        break None;
                    }
                    _ => return Err(ended()),
                }
            };
            let Some(AccountCredential {
                id,
                key,
                scope,
                exp,
                ..
            }) = credential
            else {
                continue;
            };
            return Ok(Route {
                peer: self,
                host: address.ip().to_string(),
                port: address.port(),
                trusted: Some((id, scope, exp)),
                key,
                _lease: lease,
                platform,
                price,
            });
        }
        Err(failed)
    }
}

async fn call(context: Context, op: &'static str, params: Value, en: bool) -> CoreResult<Value> {
    tokio::task::spawn_blocking(move || context.request(op, params, en))
        .await
        .map_err(|_| ended())?
        .map_err(DeskError::invalid)
}

async fn connect(host: &str, port: u16, relay: bool) -> CoreResult<TcpStream> {
    let limit = Duration::from_secs(8);
    if relay {
        let addr: std::net::IpAddr = host.parse().map_err(|_| ended())?;
        if !addr.is_loopback() {
            return Err(ended());
        }
        Ok(
            tokio::time::timeout(limit, TcpStream::connect((addr, port)))
                .await
                .map_err(|_| ended())??,
        )
    } else {
        outbound_proxy::connect(Scope::Direct, host, port, limit).await
    }
}

impl Route {
    pub fn expired(&self) -> bool {
        self.trusted.is_some_and(|(_, _, exp)| exp <= now())
    }
    pub fn binding(&self, owner: Option<&Owner>) -> CoreResult<files::Identity> {
        match &self.peer.target {
            Target::Synced {
                owner: current,
                node,
                id,
                ..
            } if Some(current) == owner => {
                let identity = format!(
                    "QuietDesk relay files v1\0{}\0{}\0{}",
                    node.address,
                    node.pin.as_deref().unwrap_or_default(),
                    id
                );
                let tag = quietdesk_core::relay::hmac_sha256(self.key.bytes(), identity.as_bytes());
                Ok(files::Identity::Paired {
                    owner: owner.cloned(),
                    tag,
                })
            }
            Target::Direct(invite) => {
                let identity = format!(
                    "QuietDesk local files v1\0{}\0{}",
                    invite.address.to_lowercase(),
                    invite.port
                );
                let tag = quietdesk_core::relay::hmac_sha256(self.key.bytes(), identity.as_bytes());
                Ok(files::Identity::Paired {
                    owner: owner.cloned(),
                    tag,
                })
            }
            Target::Account {
                context,
                uuid,
                cutoff,
                ..
            } if context.owner.as_ref() == owner => Ok(files::Identity::Account {
                owner: context.owner.clone().ok_or_else(ended)?,
                target: *uuid,
                cutoff: *cutoff,
            }),
            _ => Err(ended()),
        }
    }
    pub async fn confirm_files(&self, bytes: u64, approval: &Approval, en: bool) -> CoreResult<()> {
        let Some(platform) = self.platform else {
            return Ok(());
        };
        let Target::Account { context, .. } = &self.peer.target else {
            return Err(ended());
        };
        let hub = call(
            context.clone(),
            "account.relayHub",
            json!({"action":"read"}),
            en,
        )
        .await?;
        approval
            .confirm(spending::refresh(&hub, platform, Some(bytes))?)
            .await
    }
    pub fn valid(&self, inventory: &Inventory) -> bool {
        self.peer.valid(inventory) && self.trusted.is_none_or(|(_, _, exp)| exp > now())
    }
    pub async fn stream(&self, tool: Tool) -> CoreResult<SecureStream> {
        if self.trusted.is_some_and(|(_, _, exp)| exp <= now()) {
            return Err(ended());
        }
        let tcp = connect(&self.host, self.port, self._lease.is_some()).await?;
        match (tool, self.trusted) {
            (Tool::Port, Some((id, scope, _))) => {
                tls::connect_trusted_port_mapping_on(tcp, id, &self.key, scope).await
            }
            (Tool::Port, None) => tls::connect_port_mapping_on(tcp, &self.key).await,
            (Tool::Files, Some((id, _, _))) => {
                tls::connect_trusted_files_on(tcp, id, &self.key).await
            }
            (Tool::Files, None) => tls::connect_files_on(tcp, &self.key).await,
        }
    }
}

impl Desk {
    pub fn tool_peers(&self) -> Vec<Peer> {
        self.account
            .peers()
            .filter(|p| can_connect(p))
            .filter_map(|peer| {
                let uuid = peer_id(peer)?;
                let target = Target::Account {
                    context: self.account.context.clone(),
                    uuid,
                    nid: quietdesk_core::account::DeviceId::parse(&device_id(peer)?).ok()?,
                    cutoff: cutoff(&self.account.state, uuid),
                };
                Some(Peer {
                    id: self.identity(uuid),
                    name: self.display_name(uuid, peer),
                    target,
                })
            })
            .chain(self.records.items().filter_map(Peer::saved))
            .collect()
    }
}
