use super::{MobileHostInstance, trust};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::pairing_approval::{self, APPROVAL_TIMEOUT, Grant};
use quietdesk_core::tls;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::sync::{Arc, Mutex};
use tokio::net::TcpStream;
use tokio::sync::{oneshot, watch};
use uuid::Uuid;

#[derive(Deserialize, Serialize)]
struct Record {
    manual_pairing: ManualPairing,
}

#[derive(Deserialize, Serialize)]
struct ManualPairing {
    name: String,
    key: [u8; 32],
}

pub(super) struct Pairings {
    store: Option<Arc<dyn trust::Store>>,
    pending: Mutex<Option<(Uuid, oneshot::Sender<bool>)>>,
    changes: Mutex<trust::Changes>,
}

impl Pairings {
    pub fn new(store: Option<Arc<dyn trust::Store>>) -> Self {
        Self {
            store,
            pending: Mutex::default(),
            changes: Mutex::default(),
        }
    }

    pub fn available(&self) -> bool {
        self.store.is_some()
    }

    pub fn decide(&self, id: Uuid, allow: bool) -> bool {
        let mut pending = self.pending.lock().unwrap();
        pending
            .take_if(|(current, _)| *current == id)
            .is_some_and(|(_, reply)| reply.send(allow).is_ok())
    }

    pub fn revoke(&self, id: Uuid) -> bool {
        let mut changes = self.changes.lock().unwrap();
        let Some(store) = self.store.as_deref() else {
            return false;
        };
        if load(store, id).is_none() || !store.remove(id) {
            return false;
        }
        changes.revoke(id);
        true
    }

    pub fn acceptor(&self, id: Uuid) -> Option<(tls::Acceptor, Arc<watch::Sender<bool>>)> {
        let mut changes = self.changes.lock().unwrap();
        let record = load(self.store.as_deref()?, id)?;
        let acceptor =
            tls::Acceptor::new_trusted(id, &PairingKey::from_bytes(record.manual_pairing.key))
                .ok()?;
        Some((acceptor, changes.watch(id)))
    }

    fn save(&self, id: Uuid, name: String) -> Result<Grant> {
        let key = PairingKey::generate()?;
        let record = Record {
            manual_pairing: ManualPairing {
                name,
                key: *key.bytes(),
            },
        };
        let _changes = self.changes.lock().unwrap();
        let mut raw =
            serde_json::to_vec(&record).map_err(|err| DeskError::platform(err.to_string()))?;
        let saved = self
            .store
            .as_ref()
            .is_some_and(|store| store.save(id, &raw));
        raw.fill(0);
        if !saved {
            return Err(DeskError::platform("无法保存传统连接授权"));
        }
        Ok(Grant { id, key })
    }
}

fn load(store: &dyn trust::Store, id: Uuid) -> Option<Record> {
    let mut raw = store.load(id)?;
    let record = serde_json::from_slice(&raw).ok();
    raw.fill(0);
    record
}

pub(super) async fn serve(instance: Arc<MobileHostInstance>, stream: TcpStream, host_name: String) {
    let Ok(mut request) = pairing_approval::accept(stream, &host_name).await else {
        return;
    };
    let id = Uuid::new_v4();
    let (reply, decision) = oneshot::channel();
    *instance.pairings.pending.lock().unwrap() = Some((id, reply));
    instance.emit(json!({
        "event": "pairingApproval", "id": id,
        "name": request.display_name(), "code": request.comparison_code(),
    }));
    let allowed = tokio::select! {
        biased;
        _ = request.disconnected() => None,
        answer = decision => answer.ok(),
        _ = tokio::time::sleep(APPROVAL_TIMEOUT) => Some(false),
    };
    instance.pairings.pending.lock().unwrap().take();
    instance.emit(json!({"event": "pairingApprovalDismissed", "id": id}));
    let Some(allowed) = allowed else { return };
    let grant = if allowed {
        let name = request.display_name().to_owned();
        let host = instance.clone();
        match tokio::task::spawn_blocking(move || host.pairings.save(id, name)).await {
            Ok(Ok(grant)) => Some(grant),
            _ => {
                instance.emit(json!({"event": "pairingTrustSaveFailed"}));
                None
            }
        }
    } else {
        None
    };
    if request.finish(grant.as_ref()).await.is_err() && grant.is_some() {
        let _ = tokio::task::spawn_blocking(move || instance.pairings.revoke(id)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::super::{host_command_json, host_poll_events_json, start_host, stop_host};
    use super::*;
    use serde_json::Value;
    use std::{collections::HashMap, time::Duration};
    use tokio::io::AsyncReadExt;

    #[derive(Default)]
    struct Credentials(Arc<Mutex<HashMap<Uuid, Vec<u8>>>>);

    impl trust::Store for Credentials {
        fn load(&self, id: Uuid) -> Option<Vec<u8>> {
            self.0.lock().unwrap().get(&id).cloned()
        }

        fn save(&self, id: Uuid, data: &[u8]) -> bool {
            self.0.lock().unwrap().insert(id, data.to_vec());
            true
        }

        fn remove(&self, id: Uuid) -> bool {
            self.0.lock().unwrap().remove(&id).is_some()
        }
    }

    async fn event(handle: u64, name: &str) -> Value {
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let events: Vec<Value> =
                    serde_json::from_str(&host_poll_events_json(handle)).unwrap();
                if let Some(event) = events.into_iter().find(|event| event["event"] == name) {
                    return event;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect(name)
    }

    #[test]
    fn android_listener_denies_pairs_reconnects_and_revokes() {
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let credentials = Credentials::default();
        let stored = credentials.0.clone();
        let config = json!({"deviceName":"Synthetic Android host", "port": 0});
        let response: Value = serde_json::from_str(&start_host(
            &runtime,
            &config.to_string(),
            Some(Box::new(credentials)),
        ))
        .unwrap();
        assert_eq!(response["ok"], true);
        let handle = response["handle"].as_u64().unwrap();
        let port = response["localPort"].as_u64().unwrap() as u16;
        runtime.block_on(async {
            for allow in [false, true] {
                let (send, code) = oneshot::channel();
                let request = tokio::spawn(pairing_approval::request(
                    "127.0.0.1",
                    port,
                    "Synthetic viewer",
                    |value| {
                        let _ = send.send(value);
                    },
                ));
                let prompt = event(handle, "pairingApproval").await;
                assert_eq!(prompt["code"], code.await.unwrap());
                let cmd = json!({"cmd":"decidePairing","id":prompt["id"],"allow":allow});
                let reply: Value =
                    serde_json::from_str(&host_command_json(handle, &cmd.to_string())).unwrap();
                assert_eq!(reply["ok"], true);
                let result = request.await.unwrap();
                if !allow {
                    let denial = result.expect_err("host denied the pairing request");
                    assert_eq!(
                        denial.access_problem().map(|problem| problem.code()),
                        Some("denied"),
                        "expected explicit pairing denial, got {denial:?}"
                    );
                    assert!(!denial.is_retryable());
                    assert!(stored.lock().unwrap().is_empty());
                    continue;
                }
                let grant = result.unwrap();
                assert!(stored.lock().unwrap().contains_key(&grant.id));
                let mut control = tls::connect_trusted("127.0.0.1", port, grant.id, &grant.key)
                    .await
                    .unwrap();
                event(handle, "viewerConnected").await;
                let hello: quietdesk_core::messages::Hello =
                    quietdesk_core::viewer::read_initial_hello(&mut control)
                        .await
                        .unwrap()
                        .read_json()
                        .unwrap();
                assert_eq!(hello.relay_transport_v1, Some(true));
                assert_eq!(hello.relay_device_id, None);
                let cmd = json!({"cmd":"revokePairing","id":grant.id});
                let reply: Value =
                    serde_json::from_str(&host_command_json(handle, &cmd.to_string())).unwrap();
                assert_eq!(reply["ok"], true);
                tokio::time::timeout(Duration::from_secs(5), async {
                    let _ = control.read_to_end(&mut Vec::new()).await;
                })
                .await
                .expect("revoked connection stayed open");
                assert!(!stored.lock().unwrap().contains_key(&grant.id));
                assert!(
                    tls::connect_trusted("127.0.0.1", port, grant.id, &grant.key)
                        .await
                        .is_err()
                );
            }
        });
        stop_host(handle);
    }
}
