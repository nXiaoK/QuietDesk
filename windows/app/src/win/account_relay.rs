use super::account::{Account, AccountSlot, Membership};
use quietdesk_core::account::{AccountBridge, AccountRelayRoute, SessionId};
use quietdesk_core::account_relay::AdditionalRelayHosts;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::outbound_proxy::{self, Scope};
use quietdesk_core::relay::{
    RelayCredential, RelayEndpoint, RelayHostConfig, RelayHostRegistration, RelayHostStatus, RelayPeerAssistMode, RelayPeerPathState, RelayTrust,
    RelayViewerBridge, RelayViewerConfig, inspect_relay_node,
};
use quietdesk_core::update::decode_base64_strict;
use serde::Deserialize;
use serde_json::{Value, json};
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::{mpsc, watch};
use tokio::time::Instant;
use uuid::Uuid;

fn transport(route: &AccountRelayRoute) -> Result<(RelayEndpoint, RelayTrust)> {
    Ok((RelayEndpoint::parse(&route.endpoint)?, RelayTrust::from_fingerprint(route.cert_sha256.as_deref())?))
}

fn same_node(first: &AccountRelayRoute, second: &AccountRelayRoute) -> bool {
    first.node == second.node && first.endpoint == second.endpoint && first.cert_sha256 == second.cert_sha256 && first.device_id == second.device_id
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Ticket {
    #[serde(flatten)]
    node: AccountRelayRoute,
    ticket: String,
    owner_key: Option<String>,
}

impl Ticket {
    fn owner_key(&self) -> Result<[u8; 32]> {
        self.owner_key
            .as_deref()
            .and_then(decode_base64_strict)
            .and_then(|raw| raw.try_into().ok())
            .ok_or_else(|| DeskError::invalid("账号内核返回的中继登记密钥无效"))
    }
}

async fn request_ticket(account: Account, operation: &'static str, params: Value) -> Result<Ticket> {
    let result = tokio::task::spawn_blocking(move || account.request(operation, params)).await.map_err(|_| DeskError::platform("无法调用账号内核"))?.map_err(
        |error| match error.code.as_str() {
            "capacity" => DeskError::RelayCapacity(error.message),
            "network" | "relay_unavailable" | "unavailable" | "helper_timeout" => DeskError::Network(error.message),
            _ => DeskError::invalid(error.message).with_access_problem(&error.code),
        },
    )?;
    serde_json::from_value(result).map_err(|_| DeskError::invalid("账号内核返回的中继票据无效"))
}

pub(super) async fn viewer_bridge(
    account: Account,
    route: &AccountRelayRoute,
    session: Option<&SessionId>,
    on_peer_path: impl Fn(RelayPeerPathState) + Send + Sync + 'static,
) -> Result<RelayViewerBridge> {
    let node = route.clone();
    let (endpoint, trust) = transport(&node)?;
    let params = session.map_or_else(|| json!({"uuid":node.device_id}), |id| json!({"session":id}));
    let credential = RelayCredential::viewer_ticket(move |purpose| {
        let (account, expected, mut params) = (account.clone(), node.clone(), params.clone());
        expected.select_ticket(&mut params);
        if let (Some(id), Some(op)) = (&expected.relay_attempt, purpose) {
            params["relayAttempt"] = json!(id);
            params["purpose"] = json!(op);
        }
        async move {
            let reply = request_ticket(account, "relay.viewerTicket", params).await?;
            if !same_node(&reply.node, &expected) {
                return Err(DeskError::invalid("账号中继线路已变化"));
            }
            Ok(reply.ticket)
        }
    });
    RelayViewerBridge::start_with_mux_hint(
        RelayViewerConfig {
            endpoint,
            credential,
            device_id: route.device_id,
            trust,
            // The host binds DTLS during its desktop session. The authenticated media offer enables the UDP lease.
            udp_enabled: route.udp != Some(false),
            peer_assist: RelayPeerAssistMode::Automatic,
            on_peer_path: Some(Arc::new(on_peer_path)),
        },
        route.mux1,
    )
    .await
}

pub(super) async fn host_relay_online(account: Account) -> Result<bool> {
    let reply = request_ticket(account, "relay.hostTicket", json!({})).await?;
    let (endpoint, trust) = transport(&reply.node)?;
    let credential = RelayCredential::ticket(move || {
        let ticket = reply.ticket.clone();
        async move { Ok(ticket) }
    });
    let status = inspect_relay_node(&endpoint, &credential, &trust, Some(reply.node.device_id)).await?;
    Ok(status.device_online == Some(true))
}

#[derive(Clone, PartialEq, Eq)]
struct RelayOwner {
    member: Membership,
    generation: u64,
    epoch: u64,
}

impl RelayOwner {
    fn current(account: &Account) -> Option<Self> {
        let state = account.current_snapshot()?;
        state.server.features.platform_relay.then_some(Self { member: state.membership()?, generation: state.helper_generation, epoch: state.relay_epoch })
    }
}

struct Registration {
    owner: RelayOwner,
    account: Account,
    node: AccountRelayRoute,
    generation: Uuid,
    native: Arc<RelayHostRegistration>,
    extras: AdditionalRelayHosts,
}

pub(super) struct PlatformRelay {
    current: Arc<Mutex<Option<Registration>>>,
    stop: watch::Sender<bool>,
}

impl PlatformRelay {
    pub fn start(slot: AccountSlot, port: u16) -> Self {
        let current = Arc::new(Mutex::new(None));
        let (stop, stop_rx) = watch::channel(false);
        tokio::spawn(reconcile(slot, port, current.clone(), stop_rx));
        Self { current, stop }
    }

    pub fn registration_for(&self, endpoint: SocketAddr) -> Option<Arc<RelayHostRegistration>> {
        let current = self.current.lock().unwrap();
        let entry = current.as_ref()?;
        if entry.native.owns_local_endpoint(endpoint) { Some(entry.native.clone()) } else { entry.extras.registration_for(endpoint) }
    }

    pub fn owns_endpoint(&self, node: &str, endpoint: SocketAddr) -> bool {
        self.current
            .lock()
            .unwrap()
            .as_ref()
            .is_some_and(|entry| if node == entry.node.node { entry.native.owns_local_endpoint(endpoint) } else { entry.extras.owns_endpoint(node, endpoint) })
    }

    pub fn device_id(&self) -> Option<Uuid> {
        self.current.lock().unwrap().as_ref().map(|entry| entry.native.device_id())
    }
}

impl Drop for PlatformRelay {
    fn drop(&mut self) {
        let _ = self.stop.send(true);
        if let Some(entry) = self.current.lock().unwrap().take() {
            entry.native.stop();
            tokio::spawn(publish(entry.account, entry.owner, entry.node.node, false));
        }
    }
}

async fn reconcile(slot: AccountSlot, port: u16, current: Arc<Mutex<Option<Registration>>>, mut stop: watch::Receiver<bool>) {
    let (events, mut states) = mpsc::unbounded_channel();
    let mut next_attempt = Instant::now();
    let mut clock = tokio::time::interval(Duration::from_secs(1));
    clock.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        tokio::select! {
            _ = stop.changed() => break,
            Some((generation, status)) = states.recv() => {
                let report = {
                    let entry = current.lock().unwrap();
                    entry.as_ref().filter(|entry| entry.generation == generation).map(|entry| {
                        (entry.account.clone(), entry.owner.clone(), entry.node.node.clone(), matches!(status, RelayHostStatus::Online))
                    })
                };
                if let Some((account, owner, node, online)) = report {
                    if let RelayHostStatus::Failed(error) = status {
                        log::warn!("account relay registration failed: {error}");
                        next_attempt = next_attempt.min(Instant::now() + Duration::from_secs(5));
                    }
                    publish(account, owner, node, online).await;
                }
            }
            _ = clock.tick() => {
                let context = slot.get().filter(|_| slot.sharing_on(port)).and_then(|account| {
                    let owner = RelayOwner::current(&account)?;
                    Some((account, owner))
                });
                let retired = {
                    let mut entry = current.lock().unwrap();
                    if entry.as_ref().is_some_and(|relay| context.as_ref().is_none_or(|(_, owner)| owner != &relay.owner)) {
                        entry.take()
                    } else {
                        None
                    }
                };
                if let Some(retired) = retired {
                    retire(retired).await;
                    next_attempt = Instant::now();
                }
                if let Some(entry) = current.lock().unwrap().as_ref() {
                    if let Some(state) = entry.account.current_snapshot() && state.server.features.client_route_switch && state.settings.account_direct {
                        entry.extras.prepare(&state.relay_requests);
                    } else {
                        entry.extras.clear();
                    }
                }
                if let Some((account, owner)) = context && Instant::now() >= next_attempt {
                    let reply = tokio::select! {
                        _ = stop.changed() => break,
                        result = request_ticket(account.clone(), "relay.hostTicket", json!({})) => result,
                    };
                    next_attempt = Instant::now() + Duration::from_secs(5);
                    let reply = match reply {
                        Ok(reply) => reply,
                        Err(error) => {
                            log::warn!("account relay ticket was unavailable: {error}");
                            continue;
                        }
                    };
                    if !slot.sharing_on(port) || RelayOwner::current(&account).as_ref() != Some(&owner) {
                        continue;
                    }
                    let mut unchanged = false;
                    let replaced = {
                        let mut entry = current.lock().unwrap();
                        if entry.as_ref().is_some_and(|registered| !registered.native.is_stopped() && same_node(&registered.node, &reply.node)) {
                            unchanged = true;
                            None
                        } else {
                            entry.take()
                        }
                    };
                    if let Some(replaced) = replaced {
                        retire(replaced).await;
                    }
                    if unchanged {
                        next_attempt = Instant::now() + Duration::from_secs(30);
                        continue;
                    }
                    match start_registration(account, owner, port, &events, reply) {
                        Ok(registration) => {
                            if *stop.borrow() {
                                registration.native.stop();
                                break;
                            }
                            *current.lock().unwrap() = Some(registration);
                            next_attempt = Instant::now() + Duration::from_secs(30);
                        }
                        Err(error) => log::warn!("account relay configuration could not be applied: {error}"),
                    }
                }
            }
        }
    }
    let retired = current.lock().unwrap().take();
    if let Some(retired) = retired {
        retire(retired).await;
    }
}

fn start_registration(
    account: Account,
    owner: RelayOwner,
    port: u16,
    events: &mpsc::UnboundedSender<(Uuid, RelayHostStatus)>,
    reply: Ticket,
) -> Result<Registration> {
    let owner_key = reply.owner_key()?;
    let node = reply.node;
    if node.device_id != owner.member.installation_id() {
        return Err(DeskError::invalid("账号中继目标已变化"));
    }
    let helper = account.bound_bridge(owner.generation).ok_or_else(|| DeskError::invalid("账号辅助进程已变化"))?;
    let extras = AdditionalRelayHosts::new(helper, &node, owner.epoch, port, RelayPeerAssistMode::Automatic);
    let (endpoint, trust) = transport(&node)?;
    let expected = node.clone();
    let provider_account = account.clone();
    let binding = owner.clone();
    let credential = RelayCredential::ticket(move || {
        let (account, expected, binding) = (provider_account.clone(), expected.clone(), binding.clone());
        async move {
            if RelayOwner::current(&account).as_ref() != Some(&binding) {
                return Err(DeskError::invalid("账号中继会话已失效"));
            }
            let reply = request_ticket(account.clone(), "relay.hostTicket", json!({})).await?;
            if RelayOwner::current(&account).as_ref() != Some(&binding) || !same_node(&reply.node, &expected) {
                return Err(DeskError::invalid("账号中继登记配置已变化"));
            }
            Ok(reply.ticket)
        }
    });
    let generation = Uuid::new_v4();
    let events = events.clone();
    let native = RelayHostRegistration::start(RelayHostConfig {
        endpoint,
        credential,
        device_id: node.device_id,
        owner_key,
        local_port: port,
        trust,
        peer_assist: RelayPeerAssistMode::Automatic,
        on_status: Some(Arc::new(move |status| {
            let _ = events.send((generation, status));
        })),
        on_peer_path: None,
    });
    Ok(Registration { owner, account, node, generation, native: Arc::new(native), extras })
}

async fn retire(entry: Registration) {
    entry.extras.clear();
    entry.native.stop();
    publish(entry.account, entry.owner, entry.node.node, false).await;
}

async fn publish(account: Account, owner: RelayOwner, node: String, online: bool) {
    let _ = tokio::task::spawn_blocking(move || {
        if RelayOwner::current(&account).as_ref() == Some(&owner)
            && let Some(helper) = account.bound_bridge(owner.generation)
            && let Err(error) = helper.request(
                "relay.hostStatus",
                json!({"node":node,"online":online,"relayEpoch":owner.epoch,
                "switchable":true,"idSwitch":true,"exchange":!outbound_proxy::required(Scope::Relay)}),
            )
        {
            log::warn!("account relay status could not be published: {error}");
        }
    })
    .await;
}

pub(super) fn path_label(path: RelayPeerPathState) -> &'static str {
    match path {
        RelayPeerPathState::Direct(_) => "平台中继 · 媒体直连",
        RelayPeerPathState::Checking => "平台中继 · 正在探测媒体直连",
        RelayPeerPathState::Relay | RelayPeerPathState::RelayFaster => "平台中继 · 媒体中转",
        RelayPeerPathState::Unreachable => "平台中继 · UDP 不可达",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn issued_ticket_preserves_the_go_relay_leaf_pin() {
        let reply: Ticket = serde_json::from_value(json!({
            "node": "rfixtureid",
            "endpoint": "tls://127.0.0.1:7443",
            "certSHA256": "44".repeat(32),
            "deviceID": Uuid::new_v4(),
            "ticket": "synthetic",
        }))
        .unwrap();
        let (_, trust) = transport(&reply.node).unwrap();
        assert!(matches!(trust, RelayTrust::Fingerprint(digest) if digest == [0x44; 32]));
    }
}
