use crate::account_bridge::Installation;
use quietdesk_core::account::{AccountCredential, DeviceId};
use quietdesk_core::tls::CredentialScope;
use serde::{Deserialize, Serialize};
use std::sync::Weak;
use tokio::sync::watch;
use uuid::Uuid;

pub(super) mod jni;

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Record {
    pub owner: Installation,
    pub viewer: Uuid,
    pub viewer_account: Uuid,
    pub name: String,
    pub nid: DeviceId,
    pub credential: AccountCredential,
}

impl Record {
    pub fn load(store: &dyn Store, id: Uuid, owner: &Installation) -> Option<Self> {
        let mut raw = store.load(id)?;
        let record = Self::decode(&raw, id, owner);
        raw.fill(0);
        record
    }

    pub fn save(&self, store: &dyn Store) -> bool {
        let Ok(mut raw) = serde_json::to_vec(self) else {
            return false;
        };
        let saved = store.save(self.credential.id, &raw);
        raw.fill(0);
        saved
    }

    fn decode(raw: &[u8], id: Uuid, owner: &Installation) -> Option<Self> {
        let entry: Self = serde_json::from_slice(raw).ok()?;
        (entry.owner == *owner
            && entry.credential.id == id
            && entry.credential.scope == CredentialScope::Desktop
            && entry.credential.persistent
            && entry.credential.exp == 0)
            .then_some(entry)
    }
}

pub(super) trait Store: Send + Sync {
    fn load(&self, id: Uuid) -> Option<Vec<u8>>;
    fn save(&self, id: Uuid, data: &[u8]) -> bool;
    fn remove(&self, id: Uuid) -> bool;
}

#[derive(Default)]
pub(super) struct Changes {
    entries: std::collections::HashMap<Uuid, Weak<watch::Sender<bool>>>,
}

impl Changes {
    pub fn watch(&mut self, id: Uuid) -> std::sync::Arc<watch::Sender<bool>> {
        self.entries.retain(|_, signal| signal.strong_count() != 0);
        if let Some(sender) = self.entries.get(&id).and_then(Weak::upgrade) {
            return sender;
        }
        let sender = std::sync::Arc::new(watch::Sender::new(false));
        self.entries.insert(id, std::sync::Arc::downgrade(&sender));
        sender
    }

    pub fn revoke(&mut self, id: Uuid) {
        if let Some(sender) = self.entries.remove(&id).and_then(|signal| signal.upgrade()) {
            sender.send_replace(true);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::account_bridge::AccountState;
    use quietdesk_core::pairing::PairingKey;
    use serde_json::json;

    fn snapshot() -> AccountState {
        serde_json::from_value(json!({
            "rev": 1, "phase": "loggedIn", "account": { "id": Uuid::new_v4() },
            "device": { "uuid": Uuid::new_v4() }, "server": { "url": "https://localhost" }
        }))
        .unwrap()
    }

    #[test]
    fn persisted_record_is_desktop_only_and_bound_to_the_enrolled_installation() {
        let owner = snapshot().installation().unwrap();
        let id = Uuid::new_v4();
        let mut record = Record {
            owner: owner.clone(),
            viewer: Uuid::new_v4(),
            viewer_account: Uuid::new_v4(),
            name: "Synthetic viewer".into(),
            nid: DeviceId::try_from(123456789).unwrap(),
            credential: AccountCredential {
                id,
                key: PairingKey::generate().unwrap(),
                scope: CredentialScope::Desktop,
                exp: 0,
                persistent: true,
            },
        };
        let encoded = serde_json::to_vec(&record).unwrap();
        assert_eq!(
            Record::decode(&encoded, id, &owner).unwrap().credential,
            record.credential
        );
        assert!(Record::decode(&encoded, Uuid::new_v4(), &owner).is_none());
        assert!(Record::decode(&encoded, id, &snapshot().installation().unwrap()).is_none());

        record.credential.scope = CredentialScope::Full;
        assert!(Record::decode(&serde_json::to_vec(&record).unwrap(), id, &owner).is_none());
    }

    #[tokio::test]
    async fn revocation_wakes_every_live_connection_using_the_credential() {
        let id = Uuid::new_v4();
        let mut changes = Changes::default();
        let first = changes.watch(id);
        let retry = changes.watch(id);
        let other = changes.watch(Uuid::new_v4());
        let mut connected = first.subscribe();
        changes.revoke(id);
        connected.wait_for(|revoked| *revoked).await.unwrap();
        assert!(*retry.borrow());
        assert!(!*other.borrow());
    }
}
