//! Linux desktops use the existing TCP session on the relay's local port.
//! Registration tickets, traffic measurements and renewals stay in the helper.
use super::target::request;
use quietdesk_core::account::AccountBridge;
use quietdesk_core::account::AccountRelayRoute;
use quietdesk_core::account_relay::SharedRelay;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::relay::{
    RelayCredential, RelayEndpoint, RelayPeerAssistMode, RelayTrust, RelayViewerBridge,
    RelayViewerConfig,
};
use quietdesk_desktop_native::session::{Path, Route};
use serde_json::json;
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;
use uuid::Uuid;

pub(crate) enum Relay {
    Bridge(Box<RelayViewerBridge>, Route),
    Shared(SharedRelay, Route),
}

impl Relay {
    pub async fn open(
        kernel: Arc<dyn AccountBridge>,
        route: AccountRelayRoute,
        target: Uuid,
    ) -> Result<Self> {
        Self::open_for(kernel, route, target, None).await
    }
    pub(super) async fn open_for(
        kernel: Arc<dyn AccountBridge>,
        route: AccountRelayRoute,
        target: Uuid,
        session: Option<quietdesk_core::account::SessionId>,
    ) -> Result<Self> {
        if route.device_id != target {
            return Err(DeskError::invalid("中继目标已变化"));
        }
        let description = Route::from(&route);
        if route.exchange.is_some() {
            let active = SharedRelay::open(kernel, &route, target, session.as_ref()).await?;
            return Ok(Self::Shared(active, description));
        }
        let endpoint = RelayEndpoint::parse(&route.endpoint)?;
        let trust = RelayTrust::from_fingerprint(route.cert_sha256.as_deref())?;
        let mux = route.mux1;

        let credential = RelayCredential::viewer_ticket(move |purpose| {
            let kernel = kernel.clone();
            let route = route.clone();
            let session = session.clone();
            async move {
                let mut params =
                    session.map_or_else(|| json!({"uuid":target}), |id| json!({"session":id}));
                route.select_ticket(&mut params);
                if let (Some(attempt), Some(op)) = (&route.relay_attempt, purpose) {
                    params["relayAttempt"] = json!(attempt);
                    params["purpose"] = json!(op);
                }
                let response = request(kernel, "relay.viewerTicket", params).await?;
                let issued: AccountRelayRoute = serde_json::from_value(response.clone())
                    .map_err(|_| DeskError::invalid("账号中继票据无效"))?;
                if issued.device_id != target
                    || route.node != issued.node
                    || route.endpoint != issued.endpoint
                    || route.cert_sha256 != issued.cert_sha256
                {
                    return Err(DeskError::invalid("账号中继线路已变化"));
                }
                response["ticket"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .ok_or_else(|| DeskError::invalid("缺少账号中继票据"))
            }
        });
        let config = RelayViewerConfig {
            endpoint,
            trust,
            credential,
            device_id: target,
            udp_enabled: false,
            peer_assist: RelayPeerAssistMode::Off,
            on_peer_path: None,
        };
        let platform = RelayViewerBridge::start_with_mux_hint(config, mux).await?;
        Ok(Self::Bridge(Box::new(platform), description))
    }
    pub fn endpoint(&self) -> SocketAddr {
        match self {
            Self::Shared(active, ..) => active.endpoint(),
            Self::Bridge(bridge, _) => (Ipv4Addr::LOCALHOST, bridge.local_port()).into(),
        }
    }
    pub fn manual(bridge: RelayViewerBridge) -> Self {
        Self::Bridge(Box::new(bridge), Path::Manual.into())
    }
    pub fn route(&self) -> Route {
        let (Self::Bridge(_, route) | Self::Shared(_, route)) = self;
        route.clone()
    }
}

use quietdesk_core::relay::{RelayNodeInspection, inspect_relay_node, parse_access_key};

/// Only serialized over the inherited viewer channel or into a private local
/// store. No access keys are ever projected into a workbench document.
#[derive(Clone, serde::Deserialize, serde::Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub(crate) struct Node {
    pub id: String,
    pub name: String,
    pub address: String,
    pub pin: Option<String>,
    access: [u8; 32],
}
impl Node {
    pub fn parse(
        id: String,
        name: String,
        address: &str,
        access: &str,
        pin: Option<&str>,
    ) -> Result<Self> {
        let endpoint = RelayEndpoint::parse(address)?;
        let pin = pin.map(str::trim).filter(|s| !s.is_empty());
        RelayTrust::from_fingerprint(pin)?;
        Ok(Self {
            id,
            name,
            address: endpoint.address(),
            pin: pin.map(str::to_string),
            access: parse_access_key(access)?,
        })
    }
    pub fn rename(&self, name: String) -> Self {
        Self {
            name,
            ..self.clone()
        }
    }
    pub fn credential(&self) -> RelayCredential {
        RelayCredential::AccessKey(self.access)
    }
    pub fn trust(&self) -> Result<RelayTrust> {
        RelayTrust::from_fingerprint(self.pin.as_deref())
    }
    pub fn endpoint(&self) -> Result<RelayEndpoint> {
        RelayEndpoint::parse(&self.address)
    }
    pub async fn inspect(&self, id: Option<Uuid>) -> Result<RelayNodeInspection> {
        inspect_relay_node(&self.endpoint()?, &self.credential(), &self.trust()?, id).await
    }
    pub async fn connect(&self, id: Uuid) -> Result<(tokio::net::TcpStream, Relay)> {
        let relay = self.bridge(id).await?;
        let stream = relay.connect_tcp().await?;
        Ok((stream, Relay::manual(relay)))
    }
    pub async fn bridge(&self, id: Uuid) -> Result<RelayViewerBridge> {
        if id.is_nil() {
            return Err(DeskError::invalid("Invalid relay device"));
        }
        let config = RelayViewerConfig {
            endpoint: self.endpoint()?,
            credential: self.credential(),
            trust: self.trust()?,
            device_id: id,
            udp_enabled: false,
            peer_assist: RelayPeerAssistMode::Off,
            on_peer_path: None,
        };
        RelayViewerBridge::start(config).await
    }
}
