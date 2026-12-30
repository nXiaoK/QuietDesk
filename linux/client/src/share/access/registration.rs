use super::*;
use quietdesk_core::{
    account::AccountRelayRoute,
    account_relay::AdditionalRelayHosts,
    invitation::ConnectionInvitation,
    outbound_proxy::{self, Scope},
    relay::{
        RelayCredential, RelayEndpoint, RelayHostConfig, RelayHostRegistration, RelayHostStatus,
        RelayPeerAssistMode, RelayTrust,
    },
    update::decode_base64_strict,
};

pub(super) struct Link {
    pub registration: RelayHostRegistration,
    pub extras: AdditionalRelayHosts,
    node: String,
    epoch: u64,
    published: Option<bool>,
}
impl Drop for Link {
    fn drop(&mut self) {
        self.extras.clear();
        self.registration.stop();
    }
}
impl Link {
    pub(super) fn owns_endpoint(&self, node: &str, peer: SocketAddr) -> bool {
        if self.node == node {
            self.registration.owns_local_endpoint(peer)
        } else {
            self.extras.owns_endpoint(node, peer)
        }
    }

    async fn open(access: &Arc<Access>, port: u16, epoch: u64) -> Option<Self> {
        let response = access.call("relay.hostTicket", json!({})).await?;
        let key = response["ownerKey"]
            .as_str()
            .and_then(decode_base64_strict)?
            .try_into()
            .ok()?;
        let node: AccountRelayRoute = serde_json::from_value(response).ok()?;
        if node.device_id != access.owner.device {
            return None;
        }
        let endpoint = RelayEndpoint::parse(&node.endpoint).ok()?;
        let trust = RelayTrust::from_fingerprint(node.cert_sha256.as_deref()).ok()?;
        let expected = node.clone();
        let weak = Arc::downgrade(access);
        let credential = RelayCredential::ticket(move || {
            let access = weak.clone();
            let expected = expected.clone();
            async move {
                let stale = || DeskError::invalid("Relay registration expired");
                let access = access.upgrade().ok_or_else(stale)?;
                let value = access
                    .call("relay.hostTicket", json!({}))
                    .await
                    .ok_or_else(stale)?;
                let issued: AccountRelayRoute =
                    serde_json::from_value(value.clone()).map_err(|_| stale())?;
                if issued.device_id != expected.device_id
                    || issued.node != expected.node
                    || issued.endpoint != expected.endpoint
                    || issued.cert_sha256 != expected.cert_sha256
                {
                    return Err(stale());
                }
                value["ticket"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .ok_or_else(stale)
            }
        });
        let extras = AdditionalRelayHosts::new(
            access.bridge.clone(),
            &node,
            epoch,
            port,
            RelayPeerAssistMode::Off,
        );
        let registration = RelayHostRegistration::start(RelayHostConfig {
            endpoint,
            credential,
            trust,
            owner_key: key,
            device_id: node.device_id,
            local_port: port,
            peer_assist: RelayPeerAssistMode::Off,
            on_status: None,
            on_peer_path: None,
        });
        Some(Self {
            registration,
            extras,
            node: node.node,
            epoch,
            published: None,
        })
    }
}

pub(in crate::share) struct Presence {
    worker: tokio::task::JoinHandle<()>,
    access: Arc<Access>,
    port: u16,
}
impl Drop for Presence {
    fn drop(&mut self) {
        self.worker.abort();
        if let Ok(mut state) = self.access.state.lock() {
            state.active = false;
            state.tickets.clear();
            state.relay = None;
        }
    }
}
impl Presence {
    pub async fn finish(self) {
        let bridge = self.access.bridge.clone();
        let port = self.port;
        drop(self);
        let _ = tokio::task::spawn_blocking(move || {
            bridge.request(
                "account.host.set",
                json!({"sharing":false,"port":port,"udp":false,"lan":[]}),
            )
        })
        .await;
    }
}
impl Access {
    pub(in crate::share) fn advertise(self: &Arc<Self>, address: SocketAddr) -> Presence {
        let access = self.clone();
        let worker = tokio::spawn(async move { access.maintain(address).await });
        Presence {
            access: self.clone(),
            worker,
            port: address.port(),
        }
    }
    async fn maintain(self: Arc<Self>, address: SocketAddr) {
        let local = address.ip();
        let mut previous = None;
        let mut next_local = Instant::now();
        let mut next_relay = Instant::now();
        loop {
            if !self.valid() {
                break;
            }
            if Instant::now() >= next_local {
                let lan = if local.is_unspecified() {
                    ConnectionInvitation::local_addresses(None)
                        .into_iter()
                        .filter(|s| local.is_ipv6() || s.parse::<std::net::Ipv4Addr>().is_ok())
                        .take(16)
                        .collect::<Vec<_>>()
                } else if local.is_loopback() {
                    vec![]
                } else {
                    vec![local.to_string()]
                };
                let value = json!({"sharing":true,"port":address.port(),"udp":false,"lan":lan});
                if previous.as_ref() != Some(&value)
                    && self.call("account.host.set", value.clone()).await.is_some()
                {
                    previous = Some(value);
                }
                next_local =
                    Instant::now() + Duration::from_secs(if previous.is_some() { 15 } else { 2 });
            }
            if previous.is_some()
                && local.is_ipv4()
                && (local.is_unspecified() || local == std::net::Ipv4Addr::LOCALHOST)
            {
                let epoch = self
                    .state
                    .lock()
                    .ok()
                    .and_then(|s| s.relay.is_none().then_some(s.epoch.unwrap_or(0)));
                if let Some(epoch) = epoch
                    && Instant::now() >= next_relay
                {
                    if let Some(link) = Link::open(&self, address.port(), epoch).await
                        && let Ok(mut state) = self.state.lock()
                        && state.active
                        && state.epoch.unwrap_or(0) == epoch
                    {
                        state.relay = Some(link);
                    }
                    next_relay = Instant::now() + Duration::from_secs(4);
                }
                self.health().await;
            }
            time::sleep(Duration::from_millis(250)).await;
        }
    }

    async fn health(&self) {
        let changed = self.state.lock().ok().and_then(|s| {
            let link = s.relay.as_ref()?;
            let online = match link.registration.status() {
                RelayHostStatus::Online => true,
                RelayHostStatus::Connecting if link.published.is_none() => return None,
                _ => false,
            };
            (link.published != Some(online)).then(|| (link.node.clone(), link.epoch, online))
        });
        if let Some((node, epoch, online)) = changed {
            let params = json!({"node":node,"online":online,"relayEpoch":epoch,"switchable":true,"idSwitch":true,"exchange":!outbound_proxy::required(Scope::Relay)});
            let published = self.call("relay.hostStatus", params).await.is_some();
            if let Ok(mut state) = self.state.lock()
                && let Some(link) = &mut state.relay
                && link.node == node
                && link.epoch == epoch
            {
                if published && online {
                    link.published = Some(true)
                } else {
                    state.relay = None;
                }
            }
        }
    }
}
