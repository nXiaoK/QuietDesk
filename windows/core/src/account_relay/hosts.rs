//! Ephemeral host registrations requested by another device in this account.
//! A primary registration owns its workers. They cannot migrate to a new
//! device, listener, relay epoch or account process.
use crate::account::{AccountBridge, AccountRelayRoute};
use crate::error::{DeskError, Result};
use crate::relay::{RelayCredential, RelayEndpoint, RelayHostConfig, RelayHostRegistration, RelayHostStatus, RelayPeerAssistMode, RelayTrust, base64_decode};
use serde::Deserialize;
use serde_json::json;
use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::watch;
use uuid::Uuid;

type Registration = Arc<Mutex<Option<Arc<RelayHostRegistration>>>>;
struct Worker {
    // Dropping the only sender cancels ticket acquisition or the status loop.
    _lifetime: watch::Sender<()>,
    live: Registration,
    task: tokio::task::JoinHandle<()>,
}
impl Drop for Worker {
    fn drop(&mut self) {
        if let Some(host) = self.live.lock().unwrap().take() {
            host.stop();
        }
    }
}

#[derive(Clone)]
struct Binding {
    kernel: Arc<dyn AccountBridge>,
    device: Uuid,
    epoch: u64,
    port: u16,
    assist: RelayPeerAssistMode,
}
pub struct AdditionalRelayHosts {
    binding: Binding,
    primary: String,
    workers: Mutex<HashMap<String, Worker>>,
}

impl AdditionalRelayHosts {
    pub fn new(kernel: Arc<dyn AccountBridge>, primary: &AccountRelayRoute, epoch: u64, port: u16, assist: RelayPeerAssistMode) -> Self {
        Self { binding: Binding { kernel, device: primary.device_id, epoch, port, assist }, primary: primary.node.clone(), workers: Mutex::default() }
    }

    pub fn clear(&self) {
        self.workers.lock().unwrap().clear();
    }

    pub fn registration_for(&self, endpoint: SocketAddr) -> Option<Arc<RelayHostRegistration>> {
        self.workers.lock().unwrap().values().find_map(|worker| worker.live.lock().unwrap().as_ref().filter(|host| host.owns_local_endpoint(endpoint)).cloned())
    }

    pub fn owns_endpoint(&self, node: &str, endpoint: SocketAddr) -> bool {
        self.workers.lock().unwrap().get(node).is_some_and(|worker| worker.live.lock().unwrap().as_ref().is_some_and(|host| host.owns_local_endpoint(endpoint)))
    }

    // Requests disappear as soon as the helper receives our online status.
    // Keep those active circuits until the native relay reports it is idle.
    pub fn prepare(&self, requests: &[String]) {
        let mut workers = self.workers.lock().unwrap();
        workers.retain(|_, worker| !worker.task.is_finished());
        for node in requests {
            if workers.len() >= 8 {
                break;
            }
            if node == &self.primary
                || workers.contains_key(node)
                || !(2..=16).contains(&node.len())
                || !node.starts_with('r')
                || !node.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
            {
                continue;
            }
            let (lifetime, mut stop) = watch::channel(());
            let live = Registration::default();
            let (current, binding, id) = (live.clone(), self.binding.clone(), node.clone());
            let task = tokio::spawn(async move {
                tokio::select! {
                    biased;
                    _=stop.changed()=>{},
                    _=serve(&binding,&id,&current)=>{},
                }
                if let Some(registration) = current.lock().unwrap().take() {
                    registration.stop();
                }
                let _ = binding.publish(&id, false).await;
            });
            workers.insert(node.clone(), Worker { _lifetime: lifetime, live, task });
        }
    }
}

#[derive(Deserialize)]
struct Ticket {
    #[serde(flatten)]
    route: AccountRelayRoute,
    #[serde(rename = "ownerKey")]
    owner_key: String,
    ticket: String,
}

impl Binding {
    async fn ticket(&self, node: &str) -> Result<Ticket> {
        let kernel = self.kernel.clone();
        let params = json!({"node":node});
        let reply = tokio::task::spawn_blocking(move || kernel.request("relay.extraHostTicket", params))
            .await
            .map_err(|_| DeskError::platform("无法请求备用中继登记"))?
            .map_err(|e| DeskError::Network(e.message))?;
        let ticket: Ticket = serde_json::from_value(reply).map_err(|_| DeskError::invalid("备用中继凭据无效"))?;
        if ticket.route.device_id != self.device || ticket.route.node != node || ticket.ticket.is_empty() {
            return Err(DeskError::invalid("备用中继或账号已变化"));
        }
        Ok(ticket)
    }
    async fn publish(&self, node: &str, online: bool) -> bool {
        let kernel = self.kernel.clone();
        let params = json!({"node":node,"relayEpoch":self.epoch,"online":online});
        tokio::task::spawn_blocking(move || kernel.request("relay.extraHostStatus", params)).await.is_ok_and(|result| result.is_ok())
    }
}

async fn serve(binding: &Binding, node: &str, live: &Registration) -> Result<()> {
    let ticket = binding.ticket(node).await?;
    let endpoint = RelayEndpoint::parse(&ticket.route.endpoint)?;
    let trust = RelayTrust::from_fingerprint(ticket.route.cert_sha256.as_deref())?;
    let owner_key = base64_decode(&ticket.owner_key).and_then(|data| data.try_into().ok()).ok_or_else(|| DeskError::invalid("备用中继归属密钥无效"))?;
    let owner = binding.clone();
    let expected = ticket.route;
    let credential = RelayCredential::ticket(move || {
        let (owner, expected) = (owner.clone(), expected.clone());
        async move {
            let issued = owner.ticket(&expected.node).await?;
            if issued.route != expected {
                return Err(DeskError::invalid("备用中继线路已变化"));
            }
            Ok(issued.ticket)
        }
    });
    let (status, mut changes) = watch::channel(RelayHostStatus::Connecting);
    let registration = Arc::new(RelayHostRegistration::start(RelayHostConfig {
        endpoint,
        credential,
        device_id: binding.device,
        owner_key,
        local_port: binding.port,
        trust,
        peer_assist: binding.assist,
        on_status: Some(Arc::new(move |s| {
            status.send_replace(s);
        })),
        on_peer_path: None,
    }));
    *live.lock().unwrap() = Some(registration.clone());
    let mut idle = tokio::time::interval(Duration::from_secs(60));
    idle.tick().await;
    loop {
        tokio::select! {
            update=changes.changed()=>{
                if update.is_err(){return Ok(())}
                let online=matches!(*changes.borrow_and_update(),RelayHostStatus::Online);
                if online && !binding.publish(node,true).await {return Ok(())}
            }
            _=idle.tick()=>{
                if registration.stop_if_idle(Duration::from_secs(20)).await {return Ok(())}
            }
        }
    }
}
