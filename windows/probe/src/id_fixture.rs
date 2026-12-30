use crate::account_fixture::scoped_request;
use crate::emit;
use quietdesk_core::PairingKey;
use quietdesk_core::account::{
    AccountBridge, AccountBridgeError, AccountCredential, AccountRelayRoute, AccountRoute, DecisionAction, ExchangeMode, ExchangeResult, RoutePlan, SessionId,
};
use quietdesk_core::account_exchange;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::pairing_approval::{self, Incoming};
use quietdesk_core::relay::{
    RelayCredential, RelayEndpoint, RelayHostConfig, RelayHostRegistration, RelayHostStatus, RelayPeerAssistMode, RelayTrust, RelayViewerBridge,
    RelayViewerConfig,
};
use quietdesk_core::tls::{self, CredentialScope};
use quietdesk_core::update::decode_base64_strict;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use uuid::Uuid;

#[derive(Clone, Copy)]
struct Kernel {
    port: u16,
    peer: &'static str,
}

impl AccountBridge for Kernel {
    fn request(&self, op: &str, params: Value) -> std::result::Result<Value, AccountBridgeError> {
        scoped_request(self.port, self.peer, op, params)
            .map_err(|_| AccountBridgeError { code: "fixture".into(), message: "ID fixture request failed".into() })?
    }
}

impl Kernel {
    fn call(self, op: &str, params: Value) -> Result<Value> {
        self.request(op, params).map_err(|err| DeskError::invalid(format!("ID fixture operation {op} failed: {}", err.code)))
    }
}

pub async fn run(role: &str) -> Result<()> {
    let port = std::env::var("QUIETDESK_REAL_ACCOUNT_BRIDGE")
        .ok()
        .and_then(|value| value.parse().ok())
        .ok_or_else(|| DeskError::invalid("Missing real ID fixture bridge"))?;
    tokio::time::timeout(Duration::from_secs(130), async {
        match role {
            "id-viewer" => viewer(Kernel { port, peer: "rust" }, "swift").await,
            "id-rust-viewer" => viewer(Kernel { port, peer: "rustviewer" }, "rust").await,
            "id-lock-host" => host(Kernel { port, peer: "rustlock" }).await,
            _ => host(Kernel { port, peer: "rust" }).await,
        }
    })
    .await
    .map_err(|_| DeskError::invalid("ID fixture timed out"))?
}

fn bound_ticket(kernel: Kernel, op: &'static str, params: Value, expected: &AccountRelayRoute) -> Result<String> {
    let response = kernel.call(op, params)?;
    let route: AccountRelayRoute = serde_json::from_value(response.clone()).map_err(|_| DeskError::invalid("Invalid ID relay ticket path"))?;
    if route.node != expected.node || route.endpoint != expected.endpoint || route.cert_sha256 != expected.cert_sha256 || route.device_id != expected.device_id
    {
        return Err(DeskError::invalid("ID fixture relay path changed"));
    }
    response["ticket"].as_str().map(str::to_owned).ok_or_else(|| DeskError::invalid("ID fixture ticket absent"))
}

struct Issuance {
    credential: AccountCredential,
    session: Option<SessionId>,
    peer: Option<(Uuid, Uuid)>,
}

async fn host(kernel: Kernel) -> Result<()> {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    let local_port = listener.local_addr()?.port();
    kernel.call("account.host.set", json!({"sharing":true,"port":local_port,"udp":false,"lan":[]}))?;
    let reply = kernel.call("relay.hostTicket", json!({}))?;
    let owner_key = reply["ownerKey"]
        .as_str()
        .and_then(decode_base64_strict)
        .and_then(|bytes| bytes.try_into().ok())
        .ok_or_else(|| DeskError::invalid("ID fixture owner key invalid"))?;
    let route: AccountRelayRoute = serde_json::from_value(reply).map_err(|_| DeskError::invalid("ID fixture host ticket invalid"))?;
    let expected = route.clone();
    let registration = RelayHostRegistration::start(RelayHostConfig {
        endpoint: RelayEndpoint::parse(&route.endpoint)?,
        credential: RelayCredential::ticket(move || {
            let expected = expected.clone();
            async move { bound_ticket(kernel, "relay.hostTicket", json!({}), &expected) }
        }),
        device_id: route.device_id,
        owner_key,
        local_port,
        trust: RelayTrust::from_fingerprint(route.cert_sha256.as_deref())?,
        peer_assist: RelayPeerAssistMode::Off,
        on_status: None,
        on_peer_path: None,
    });
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            match registration.status() {
                RelayHostStatus::Online => return Ok(()),
                RelayHostStatus::Failed(error) => return Err(DeskError::Network(error)),
                RelayHostStatus::Connecting => tokio::time::sleep(Duration::from_millis(30)).await,
            }
        }
    })
    .await
    .map_err(|_| DeskError::invalid("Rust host did not register with the ticket relay"))??;
    kernel.call("relay.hostStatus", json!({"node":route.node,"online":true}))?;
    emit(json!({"event":"id-host-ready"}));
    let grants = Mutex::new(HashMap::<Uuid, Issuance>::new());
    loop {
        let (mut tcp, endpoint) = listener.accept().await?;
        if !registration.owns_local_endpoint(endpoint) {
            return Err(DeskError::invalid("Rust host received an unowned relay endpoint"));
        }
        match pairing_approval::classify(&mut tcp).await? {
            Incoming::Exchange => {
                let mut issued = None;
                account_exchange::serve(tcp, &kernel, |decision| {
                    let issued = &mut issued;
                    async move {
                        if (decision.mode == ExchangeMode::Code) != (decision.scope == CredentialScope::Desktop) {
                            return Err(account_exchange::ExchangeError::InvalidReply);
                        }
                        let persistent = decision.mode == ExchangeMode::Code && decision.action == DecisionAction::Confirm;
                        let credential = AccountCredential {
                            id: Uuid::new_v4(),
                            key: PairingKey::generate().map_err(|_| account_exchange::ExchangeError::InvalidReply)?,
                            scope: decision.scope,
                            exp: if persistent { 0 } else { decision.exp },
                            persistent,
                        };
                        let peer = decision.peer.account_id.map(|account| (decision.peer.device.uuid, account));
                        *issued = Some(Issuance { credential: credential.clone(), session: decision.session, peer });
                        Ok(Some(credential))
                    }
                })
                .await
                .map_err(|error| DeskError::invalid(error.to_string()))?;
                if let Some(issued) = issued {
                    grants.lock().unwrap().insert(issued.credential.id, issued);
                }
            }
            Incoming::Trusted(id) => {
                let (key, mut session, peer) = {
                    let mut grants = grants.lock().unwrap();
                    let grant = grants.get_mut(&id).ok_or_else(|| DeskError::invalid("Rust host did not issue the selected test grant"))?;
                    (grant.credential.key.clone(), grant.session.take(), grant.peer)
                };
                let (role, mut tls) = tls::Acceptor::new_trusted(id, &key)?.accept_role(tcp).await?;
                if role.is_some() {
                    return Err(DeskError::invalid("Expected a trusted Rust control connection"));
                }
                if session.is_none()
                    && let Some((viewer, account)) = peer
                {
                    let claim = kernel.call("session.claimTrusted", json!({"uuid":viewer,"accountID":account}))?;
                    session =
                        Some(serde_json::from_value(claim["session"].clone()).map_err(|_| DeskError::invalid("Rust host did not claim trusted reconnect"))?);
                }
                if let Some(session) = &session {
                    kernel.call("session.begin", json!({"session":session,"role":"host","route":"relay"}))?;
                }
                tls.write_all(b"qd!").await?;
                if let Some(session) = session {
                    let mut ack = [0];
                    tls.read_exact(&mut ack).await?;
                    if !matches!(ack, [1] | [2]) {
                        return Err(DeskError::invalid("Invalid interop acknowledgement"));
                    }
                    kernel.call("session.end", json!({"session":session,"result":"ok","seconds":1}))?;
                    if ack == [2] {
                        tls.write_all(&[2]).await?;
                    }
                }
            }
            _ => return Err(DeskError::invalid("Unexpected Rust ID fixture transport")),
        }
    }
}

async fn viewer(kernel: Kernel, target_peer: &'static str) -> Result<()> {
    let host = Kernel { port: kernel.port, peer: target_peer }.call("account.state", json!({}))?;
    let nid = host["device"]["nid"].clone();
    let secret =
        host["idConnect"]["code"].as_str().filter(|code| !code.is_empty()).ok_or_else(|| DeskError::invalid("ID fixture host has no temporary code"))?;
    let started = Instant::now();
    let plan = kernel.call("account.routes", json!({"nid":nid,"ticketRelay":true}))?;
    let RoutePlan::Code { session, target, routes } = serde_json::from_value(plan).map_err(|_| DeskError::invalid("Invalid Rust ID route plan"))? else {
        return Err(DeskError::invalid("Rust viewer expected a cross-account route"));
    };
    let Some(AccountRoute::Relay(route)) = routes.into_iter().next() else {
        return Err(DeskError::invalid("Rust viewer expected a ticket relay"));
    };
    let expected = route.clone();
    let sid = session.clone();
    let bridge = RelayViewerBridge::start(RelayViewerConfig {
        endpoint: RelayEndpoint::parse(&route.endpoint)?,
        credential: RelayCredential::ticket(move || {
            let (expected, sid) = (expected.clone(), sid.clone());
            async move { bound_ticket(kernel, "relay.viewerTicket", json!({"session":sid}), &expected) }
        }),
        device_id: route.device_id,
        trust: RelayTrust::from_fingerprint(route.cert_sha256.as_deref())?,
        udp_enabled: false,
        peer_assist: RelayPeerAssistMode::Off,
        on_peer_path: None,
    })
    .await?;
    let result = account_exchange::request_code(bridge.connect_tcp().await?, &kernel, target.nid, secret, &session)
        .await
        .map_err(|error| DeskError::invalid(error.to_string()))?;
    let ExchangeResult::Approved { credential, host } = result else {
        return Err(DeskError::invalid("Rust ID viewer was rejected by the host"));
    };
    if host.uuid != route.device_id || credential.scope != CredentialScope::Desktop || credential.persistent {
        return Err(DeskError::invalid("Rust viewer accepted the wrong ID credential scope"));
    }
    let tcp = bridge.connect_tcp().await?;
    let mut tls = tls::connect_trusted_on(tcp, credential.id, &credential.key).await?;
    let mut marker = [0; 3];
    tls.read_exact(&mut marker).await?;
    if &marker != b"qd!" {
        return Err(DeskError::invalid("Rust viewer did not receive the trusted host's marker"));
    }
    let control_millis = started.elapsed().as_millis();
    kernel.call("session.begin", json!({"session":session,"role":"viewer","route":"relay"}))?;
    let ack = if target_peer == "rust" { 2 } else { 1 };
    tls.write_all(&[ack]).await?;
    let mut receipt = [0];
    tls.read_exact(&mut receipt).await?;
    if receipt != [2] {
        return Err(DeskError::invalid("The host did not confirm the authorized session end"));
    }
    emit(json!({"event":"id-viewer-checked","controlMillis":control_millis}));
    Ok(())
}
