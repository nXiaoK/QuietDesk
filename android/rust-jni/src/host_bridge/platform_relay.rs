use super::MobileHostInstance;
use crate::account_bridge::{self, Kernel};
use crate::account_session::{self, RelayTicket};
use quietdesk_core::account_relay::AdditionalRelayHosts;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::outbound_proxy::{self, Scope};
use quietdesk_core::relay::{
    self, RelayCredential, RelayEndpoint, RelayHostConfig, RelayHostRegistration, RelayHostStatus,
    RelayPeerAssistMode, RelayTrust,
};
use serde_json::json;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::watch;

pub(super) struct Bindings {
    primary: Arc<RelayHostRegistration>,
    extras: Arc<AdditionalRelayHosts>,
}
impl Bindings {
    pub(super) fn registration_for(
        &self,
        peer: std::net::SocketAddr,
    ) -> Option<Arc<RelayHostRegistration>> {
        if self.primary.owns_local_endpoint(peer) {
            Some(self.primary.clone())
        } else {
            self.extras.registration_for(peer)
        }
    }
    pub(super) fn stop(&self) {
        self.extras.clear();
        self.primary.stop();
    }
}

async fn ticket(kernel: &Arc<Kernel>) -> Result<RelayTicket> {
    account_session::decode_ticket(
        account_session::call(kernel, "relay.hostTicket", json!({})).await?,
    )
}

fn registration(
    kernel: Arc<Kernel>,
    issued: RelayTicket,
    status: watch::Sender<RelayHostStatus>,
    local_port: u16,
) -> Result<RelayHostRegistration> {
    let endpoint = RelayEndpoint::parse(&issued.route.endpoint)?;
    let trust = RelayTrust::from_fingerprint(issued.route.cert_sha256.as_deref())?;
    let owner_key: [u8; 32] = issued
        .owner_key
        .as_deref()
        .and_then(relay::base64_decode)
        .and_then(|key| key.try_into().ok())
        .ok_or_else(|| DeskError::invalid("账号中继归属密钥无效"))?;
    let device_id = issued.route.device_id;
    let expected = issued.route;
    let credential = RelayCredential::ticket(move || {
        let kernel = kernel.clone();
        let expected = expected.clone();
        async move {
            let issued = ticket(&kernel).await?;
            if !account_session::same_relay(&issued.route, &expected) {
                return Err(DeskError::invalid("平台中继线路已变化"));
            }
            Ok(issued.ticket)
        }
    });
    Ok(RelayHostRegistration::start(RelayHostConfig {
        endpoint,
        credential,
        device_id,
        owner_key,
        local_port,
        trust,
        peer_assist: RelayPeerAssistMode::On,
        on_status: Some(Arc::new(move |value| {
            status.send_replace(value);
        })),
        on_peer_path: None,
    }))
}

pub(super) async fn run(instance: Arc<MobileHostInstance>, local_port: u16) {
    let mut stop = instance.stop_tx.subscribe();
    let mut poll = tokio::time::interval(Duration::from_secs(2));
    loop {
        tokio::select! {
            _ = stop.wait_for(|value| *value) => return,
            _ = poll.tick() => {}
        }
        let Ok(kernel) = account_bridge::active() else {
            continue;
        };
        let mut states = kernel.states();
        let (owner, relay_epoch) = {
            let state = states.borrow_and_update();
            if !state.platform_relay() {
                continue;
            }
            (state.owner(), state.relay_epoch)
        };
        let issued = tokio::select! {
            _ = stop.wait_for(|value| *value) => return,
            result = ticket(&kernel) => match result {
                Ok(ticket) => ticket,
                Err(_) => continue,
            },
        };
        {
            let state = states.borrow();
            if state.owner() != owner || !state.platform_relay() || state.relay_epoch != relay_epoch
            {
                continue;
            }
        }
        let node = issued.route.node.clone();
        let installed = issued.route.clone();
        let (status, mut changes) = watch::channel(RelayHostStatus::Connecting);
        let Ok(registration) = registration(kernel.clone(), issued, status, local_port) else {
            continue;
        };
        let relay = Arc::new(registration);
        let extras = Arc::new(AdditionalRelayHosts::new(
            kernel.clone(),
            &installed,
            relay_epoch,
            local_port,
            RelayPeerAssistMode::On,
        ));
        *instance.platform_relay.lock().unwrap() = Some(Bindings {
            primary: relay.clone(),
            extras: extras.clone(),
        });
        let mut reported = None;
        let mut refresh = tokio::time::interval(Duration::from_secs(38));
        refresh.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        refresh.tick().await;
        loop {
            let online = *changes.borrow_and_update() == RelayHostStatus::Online;
            let valid = {
                let state = states.borrow_and_update();
                state.owner() == owner && state.platform_relay() && state.relay_epoch == relay_epoch
            };
            if !valid || *stop.borrow() {
                break;
            }
            if let Some(requests) = states.borrow().relay_requests(installed.device_id) {
                extras.prepare(requests);
            } else {
                extras.clear();
            }
            if reported != Some(online)
                && account_session::call(
                    &kernel,
                    "relay.hostStatus",
                    json!({"node": node, "relayEpoch": relay_epoch, "online": online,"switchable":true,"exchange":!outbound_proxy::required(Scope::Relay)}),
                )
                .await
                .is_ok()
            {
                reported = Some(online);
            }
            tokio::select! {
                _ = stop.wait_for(|value| *value) => break,
                updated = states.changed() => if updated.is_err() { break; } else { continue; },
                changed = changes.changed() => if changed.is_err() { break; } else { continue; },
                _ = refresh.tick(), if !online => {}
            }
            // Drop the watch guard before awaiting the kernel and keep shutdown cancellable.
            let next = tokio::select! {
                _ = stop.wait_for(|value| *value) => break,
                result = ticket(&kernel) => result,
            };
            if let Ok(next) = next
                && !account_session::same_relay(&installed, &next.route)
            {
                break;
            }
        }
        extras.clear();
        relay.stop();
        instance.platform_relay.lock().unwrap().take();
        let _ = account_session::call(
            &kernel,
            "relay.hostStatus",
            json!({"node": node, "relayEpoch": relay_epoch, "online": false}),
        )
        .await;
    }
}
