use super::{MobileHostInstance, trust};
use crate::account_bridge::{self, AccountState, Kernel};
use crate::account_session::{self, IDSession, RouteKind};
use quietdesk_core::DeskError;
use quietdesk_core::account::{
    AccountBridge, AccountBridgeError, AccountCredential, DecisionAction, ExchangeDecision,
    ExchangeMode, SessionId,
};
use quietdesk_core::account_exchange::{self, ExchangeError};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::tls::{Acceptor, CredentialScope};
use serde_json::{Value, json};
use std::collections::{HashMap, VecDeque};
use std::net::IpAddr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::net::TcpStream;
use tokio::sync::{oneshot, watch};
use tokio::time::Instant;
use uuid::Uuid;

const MAX_CREDENTIALS: usize = 256;
const MAX_LIFETIME_MS: u64 = 12 * 60 * 60 * 1000;

#[derive(Clone, Copy, Eq, PartialEq)]
pub(super) enum Choice {
    Deny,
    Allow,
    Trust,
}

#[derive(Default)]
pub(super) struct Accounts {
    entries: Mutex<HashMap<Uuid, Arc<Grant>>>,
    approvals: Mutex<HashMap<Uuid, oneshot::Sender<Choice>>>,
    store: Option<Arc<dyn trust::Store>>,
    changes: Mutex<trust::Changes>,
}

impl Accounts {
    pub(super) fn new(store: Option<Arc<dyn trust::Store>>) -> Self {
        Self {
            store,
            ..Self::default()
        }
    }

    pub(super) fn lookup(&self, id: Uuid) -> Option<Arc<Grant>> {
        self.entries
            .lock()
            .unwrap()
            .get(&id)
            .filter(|grant| grant.available())
            .cloned()
    }

    pub(super) fn has_store(&self) -> bool {
        self.store.is_some()
    }

    pub(super) fn lookup_trusted(&self, id: Uuid) -> Option<Arc<Grant>> {
        let store = self.store.as_ref()?;
        let kernel = account_bridge::active().ok()?;
        kernel.refresh_state().ok()?;
        let states = kernel.states();
        let (owner, epoch) = {
            let state = states.borrow();
            if !state.id_sharing() {
                return None;
            }
            (state.installation()?, state.owner()?)
        };
        let mut changes = self.changes.lock().unwrap();
        let record = trust::Record::load(store.as_ref(), id, &owner)?;
        let permission = Permission {
            states,
            peer: record.viewer,
            access: Access::Code {
                kernel,
                owner: epoch,
                offer: Offer::Trusted {
                    account: record.viewer_account,
                },
            },
        };
        let mut grant = Grant::new(&record.credential, record.name, permission, None).ok()?;
        grant.revoked = Some(changes.watch(id));
        Some(Arc::new(grant))
    }

    pub(super) fn revoke(&self, id: Uuid) -> bool {
        let Some((store, owner)) = self.store.as_ref().zip(
            account_bridge::active()
                .ok()
                .and_then(|kernel| kernel.states().borrow().installation()),
        ) else {
            return false;
        };
        let mut changes = self.changes.lock().unwrap();
        if trust::Record::load(store.as_ref(), id, &owner).is_none() {
            return false;
        }
        let removed = store.remove(id);
        changes.revoke(id);
        self.entries.lock().unwrap().remove(&id);
        removed
    }

    pub(super) fn prune(&self) {
        self.entries
            .lock()
            .unwrap()
            .retain(|_, grant| grant.available());
    }

    pub(super) fn decide(&self, id: Uuid, choice: Choice) -> bool {
        self.approvals
            .lock()
            .unwrap()
            .remove(&id)
            .is_some_and(|decision| decision.send(choice).is_ok())
    }
}

struct Permission {
    states: watch::Receiver<AccountState>,
    peer: Uuid,
    access: Access,
}

enum Access {
    Account {
        epoch: u64,
        cutoff: i64,
        listed: bool,
    },
    Code {
        kernel: Arc<Kernel>,
        owner: (Uuid, u64),
        offer: Offer,
    },
}

enum Offer {
    Issued {
        session: SessionId,
        route: RouteKind,
        used: AtomicBool,
    },
    Trusted {
        account: Uuid,
    },
}

impl Permission {
    fn new(states: watch::Receiver<AccountState>, peer: Uuid) -> Option<Self> {
        let (epoch, cutoff, listed) = {
            let state = states.borrow();
            (
                state.host_epoch()?,
                state.revocation_cutoff(peer),
                state.lists(peer),
            )
        };
        Some(Self {
            states,
            peer,
            access: Access::Account {
                epoch,
                cutoff,
                listed,
            },
        })
    }

    fn code(kernel: Arc<Kernel>, peer: Uuid, route: RouteKind, session: SessionId) -> Option<Self> {
        let states = kernel.states();
        let owner = states.borrow().owner()?;
        let permission = Self {
            states,
            peer,
            access: Access::Code {
                kernel,
                owner,
                offer: Offer::Issued {
                    session,
                    route,
                    used: AtomicBool::new(false),
                },
            },
        };
        let allowed = permission.valid_in(&permission.states.borrow());
        allowed.then_some(permission)
    }

    fn valid_in(&self, state: &AccountState) -> bool {
        match &self.access {
            Access::Account {
                epoch,
                cutoff,
                listed,
            } => {
                state.host_epoch() == Some(*epoch)
                    && state.revocation_cutoff(self.peer) <= *cutoff
                    && (!listed || state.lists(self.peer))
            }
            Access::Code { owner, offer, .. } => {
                state.owner() == Some(*owner)
                    && state.id_sharing()
                    && !matches!(offer, Offer::Issued { session, .. } if state.ended(session))
            }
        }
    }

    async fn invalidated(&self) {
        let mut states = self.states.clone();
        let _ = states.wait_for(|state| !self.valid_in(state)).await;
    }
}

pub(super) struct Grant {
    pub(super) id: Uuid,
    pub(super) acceptor: Acceptor,
    pub(super) scope: CredentialScope,
    pub(super) peer_name: String,
    permission: Permission,
    expiry: Option<Instant>,
    revoked: Option<Arc<watch::Sender<bool>>>,
}

impl Grant {
    fn new(
        credential: &AccountCredential,
        peer_name: String,
        permission: Permission,
        expiry: Option<Instant>,
    ) -> Result<Self, ExchangeError> {
        let id = credential.id;
        let acceptor = Acceptor::new_trusted_scoped(id, &credential.key, credential.scope)
            .map_err(|_| ExchangeError::InvalidReply)?;
        Ok(Self {
            id,
            acceptor,
            scope: credential.scope,
            peer_name,
            permission,
            expiry,
            revoked: None,
        })
    }

    pub(super) fn peer(&self) -> Uuid {
        self.permission.peer
    }

    pub(super) fn valid(&self) -> bool {
        self.expiry.is_none_or(|expiry| Instant::now() < expiry)
            && self
                .revoked
                .as_ref()
                .is_none_or(|revoked| !*revoked.borrow())
            && self.permission.valid_in(&self.permission.states.borrow())
    }

    fn available(&self) -> bool {
        self.valid()
            && !matches!(&self.permission.access,
                Access::Code { offer: Offer::Issued { used, .. }, .. } if used.load(Ordering::Acquire))
    }

    pub(super) fn is_id(&self) -> bool {
        matches!(self.permission.access, Access::Code { .. })
    }

    pub(super) fn is_trusted_reconnect(&self) -> bool {
        matches!(
            self.permission.access,
            Access::Code {
                offer: Offer::Trusted { .. },
                ..
            }
        )
    }

    pub(super) async fn begin_id(
        &self,
        route: Option<RouteKind>,
    ) -> quietdesk_core::error::Result<Option<IDSession>> {
        let Access::Code {
            kernel,
            owner,
            offer,
        } = &self.permission.access
        else {
            return Ok(None);
        };
        let route = route.ok_or_else(|| DeskError::invalid("设备 ID 会话缺少已授权线路"))?;
        let session = match offer {
            Offer::Issued {
                session,
                route: expected,
                used,
            } => {
                if route != *expected {
                    return Err(DeskError::invalid("设备 ID 会话线路与授权不匹配"));
                }
                if used.swap(true, Ordering::AcqRel) {
                    return Err(DeskError::invalid("本次设备 ID 授权已使用"));
                }
                session.clone()
            }
            Offer::Trusted { account } => {
                let reply = account_session::call(
                    kernel,
                    "session.claimTrusted",
                    json!({ "uuid": self.permission.peer, "accountID": account }),
                )
                .await?;
                let claim: TrustedClaim = serde_json::from_value(reply)
                    .map_err(|_| DeskError::invalid("来访会话标识无效"))?;
                claim.session
            }
        };
        let mut lease = IDSession::new(kernel.clone(), session, *owner);
        lease.begin("host", route).await?;
        Ok(Some(lease))
    }

    pub(super) async fn invalidated(&self) {
        tokio::select! {
            _ = async {
                match self.expiry {
                    Some(expiry) => tokio::time::sleep_until(expiry).await,
                    None => std::future::pending().await,
                }
            } => {},
            _ = self.permission.invalidated() => {},
            _ = async {
                match &self.revoked {
                    Some(signal) => { let _ = signal.subscribe().wait_for(|revoked| *revoked).await; }
                    None => std::future::pending().await,
                }
            } => {},
        }
    }
}

#[derive(serde::Deserialize)]
struct TrustedClaim {
    session: SessionId,
}

struct TimedBridge {
    kernel: Arc<Kernel>,
    step_started: Mutex<Instant>,
}

impl AccountBridge for TimedBridge {
    fn request(&self, operation: &str, params: Value) -> Result<Value, AccountBridgeError> {
        if operation == "qdax.host.step" {
            *self.step_started.lock().unwrap() = Instant::now();
        }
        self.kernel.request(operation, params)
    }
}

struct PendingApproval<'a> {
    instance: &'a MobileHostInstance,
    id: Uuid,
}

impl Drop for PendingApproval<'_> {
    fn drop(&mut self) {
        self.instance
            .accounts
            .approvals
            .lock()
            .unwrap()
            .remove(&self.id);
        self.instance
            .emit(json!({ "event": "accountApprovalDismissed", "id": self.id }));
    }
}

async fn confirm(
    instance: &MobileHostInstance,
    decision: &ExchangeDecision,
    permission: &Permission,
    can_trust: bool,
) -> Choice {
    let id = Uuid::new_v4();
    let (respond, answer) = oneshot::channel();
    instance
        .accounts
        .approvals
        .lock()
        .unwrap()
        .insert(id, respond);
    let _pending = PendingApproval { instance, id };
    let mut event = json!({
        "event": "accountApproval",
        "id": id,
        "viewerId": decision.peer.device.uuid,
        "deviceId": decision.peer.device.nid,
        "deviceName": decision.peer.device.name,
        "mode": decision.mode,
        "canTrust": can_trust,
        "account": decision.peer.account,
    });
    if let (
        Access::Code {
            offer: Offer::Issued { session, .. },
            ..
        },
        Some(account_id),
    ) = (&permission.access, decision.peer.account_id)
    {
        event["visitor"] = json!({
            "accountID": account_id,
            "deviceID": decision.peer.device.nid,
            "session": session,
        });
    }
    instance.emit(event);
    tokio::select! {
        reply = answer => reply.unwrap_or(Choice::Deny),
        _ = permission.invalidated() => Choice::Deny,
    }
}

struct Registration {
    instance: Arc<MobileHostInstance>,
    grant: Arc<Grant>,
    record: Option<trust::Record>,
    persisted: bool,
    registered: bool,
    authoritative: bool,
}

impl Registration {
    fn authorize(mut self) -> Result<Self, ExchangeError> {
        self.authoritative = true;
        let accounts = &self.instance.accounts;
        if !self.grant.valid() || *self.instance.stop_tx.borrow() {
            return Err(ExchangeError::InvalidReply);
        }
        if let Some(record) = &self.record {
            let store = accounts.store.as_ref().expect("trust storage was offered");
            let _changes = accounts.changes.lock().unwrap();
            if !record.save(store.as_ref()) {
                self.instance
                    .emit(json!({ "event": "accountTrustSaveFailed" }));
                return Err(ExchangeError::InvalidReply);
            }
            self.persisted = true;
        }
        let mut entries = accounts.entries.lock().unwrap();
        if entries.len() >= MAX_CREDENTIALS {
            return Err(ExchangeError::InvalidReply);
        }
        entries.insert(self.grant.id, self.grant.clone());
        drop(entries);
        self.registered = true;
        Ok(self)
    }

    fn complete(mut self) {
        self.registered = false;
        self.persisted = false;
        self.authoritative = false;
    }
}

impl Drop for Registration {
    fn drop(&mut self) {
        let accounts = &self.instance.accounts;
        if self.registered {
            accounts.entries.lock().unwrap().remove(&self.grant.id);
        }
        if self.persisted {
            let mut changes = accounts.changes.lock().unwrap();
            if !accounts
                .store
                .as_ref()
                .expect("saved credential")
                .remove(self.grant.id)
            {
                self.instance
                    .emit(json!({ "event": "accountTrustSaveFailed" }));
            }
            changes.revoke(self.grant.id);
        }
        if self.authoritative
            && let Access::Code {
                kernel,
                owner,
                offer: Offer::Issued { session, .. },
            } = &self.grant.permission.access
        {
            IDSession::new(kernel.clone(), session.clone(), *owner).finish("failed");
        }
    }
}

pub(super) async fn serve(
    instance: Arc<MobileHostInstance>,
    stream: TcpStream,
    route: Option<RouteKind>,
) {
    let Ok(kernel) = account_bridge::active() else {
        return;
    };
    let bridge = TimedBridge {
        kernel,
        step_started: Mutex::new(Instant::now()),
    };
    let exchange = account_exchange::serve_with_approval(
        stream,
        &bridge,
        |decision| async {
            let elapsed_from = *bridge.step_started.lock().unwrap();
            let Some(expiry) = decision
                .expires_in_ms
                .filter(|duration| (1..=MAX_LIFETIME_MS).contains(duration))
                .map(|duration| elapsed_from + Duration::from_millis(duration))
            else {
                return Err(ExchangeError::InvalidReply);
            };
            let _ = bridge.kernel.refresh_state();
            let peer = decision.peer.device.uuid;
            let (permission, binding) =
                match (decision.mode, decision.scope, decision.session.clone()) {
                    (ExchangeMode::Account, CredentialScope::Full, None) => {
                        (Permission::new(bridge.kernel.states(), peer), None)
                    }
                    (ExchangeMode::Code, CredentialScope::Desktop, Some(session)) => {
                        let Some((route, account)) = route.zip(decision.peer.account_id) else {
                            return Ok(None);
                        };
                        let owner = bridge.kernel.states().borrow().installation();
                        (
                            Permission::code(bridge.kernel.clone(), peer, route, session),
                            owner
                                .map(|owner| (owner, account))
                                .filter(|_| instance.accounts.has_store()),
                        )
                    }
                    _ => return Err(ExchangeError::InvalidReply),
                };
            let Some(permission) = permission else {
                return Ok(None);
            };
            let choice = if decision.action == DecisionAction::Confirm {
                confirm(&instance, &decision, &permission, binding.is_some()).await
            } else {
                Choice::Allow
            };
            if choice == Choice::Deny
                || expiry <= Instant::now()
                || !permission.valid_in(&permission.states.borrow())
            {
                return Ok(None);
            }
            let persistent = choice == Choice::Trust;
            let credential = AccountCredential {
                id: Uuid::new_v4(),
                key: PairingKey::generate().map_err(|_| ExchangeError::InvalidReply)?,
                scope: decision.scope,
                exp: if persistent { 0 } else { decision.exp },
                persistent,
            };
            let peer_name = decision.peer.device.name;
            let record = if persistent {
                let Some((owner, viewer_account)) = binding else {
                    return Ok(None);
                };
                Some(trust::Record {
                    owner,
                    viewer: peer,
                    viewer_account,
                    name: peer_name.clone(),
                    nid: decision.peer.device.nid,
                    credential: credential.clone(),
                })
            } else {
                None
            };
            let mut grant = Grant::new(&credential, peer_name, permission, Some(expiry))?;
            if persistent {
                grant.revoked = Some(instance.accounts.changes.lock().unwrap().watch(grant.id));
            }
            let registration = Registration {
                instance: instance.clone(),
                grant: Arc::new(grant),
                record,
                persisted: false,
                registered: false,
                authoritative: false,
            };
            Ok(Some((credential, registration)))
        },
        |registration| async {
            if registration.record.is_some() {
                tokio::task::spawn_blocking(move || registration.authorize())
                    .await
                    .map_err(|_| ExchangeError::InvalidReply)?
            } else {
                registration.authorize()
            }
        },
    )
    .await;
    if let Ok((_, Some(registration))) = exchange {
        registration.complete();
    }
}

#[derive(Default)]
pub(super) struct Admission {
    sources: HashMap<IpAddr, VecDeque<Instant>>,
}

impl Admission {
    pub(super) fn allow(&mut self, source: IpAddr, now: Instant) -> bool {
        let window = Duration::from_secs(10);
        self.sources.retain(|_, attempts| {
            while attempts
                .front()
                .is_some_and(|at| now.duration_since(*at) >= window)
            {
                attempts.pop_front();
            }
            !attempts.is_empty()
        });
        if self.sources.len() >= 256 && !self.sources.contains_key(&source) {
            return false;
        }
        let attempts = self.sources.entry(source).or_default();
        if attempts.len() >= 3 {
            return false;
        }
        attempts.push_back(now);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn account_exchange_limit_expires_per_source() {
        let mut admission = Admission::default();
        let source = "192.0.2.2".parse().unwrap();
        let other = "192.0.2.3".parse().unwrap();
        let now = Instant::now();
        for _ in 0..3 {
            assert!(admission.allow(source, now));
        }
        assert!(!admission.allow(source, now + Duration::from_secs(9)));
        assert!(admission.allow(other, now));
        assert!(admission.allow(source, now + Duration::from_secs(10)));
    }

    #[tokio::test]
    async fn missing_offline_peer_keeps_permission_until_expiry_or_explicit_revocation() {
        let account = Uuid::new_v4();
        let peer = Uuid::new_v4();
        let signed_in = |revoked| {
            serde_json::from_value::<AccountState>(json!({
                "rev": 2, "phase": "loggedIn", "account": { "id": account },
                "settings": { "accountDirect": true }, "revoked": revoked
            }))
            .unwrap()
        };
        let (updates, states) = watch::channel(signed_in(vec![]));
        let permission = Permission::new(states.clone(), peer).unwrap();
        assert!(permission.valid_in(&states.borrow()));

        let id = Uuid::new_v4();
        let expired = Grant {
            id,
            acceptor: Acceptor::new_trusted(id, &PairingKey::generate().unwrap()).unwrap(),
            scope: CredentialScope::Full,
            peer_name: "Synthetic offline peer".into(),
            permission,
            expiry: Some(Instant::now()),
            revoked: None,
        };
        assert!(!expired.valid());
        expired.invalidated().await;
        assert!(expired.permission.valid_in(&states.borrow()));

        updates.send(signed_in(vec![peer])).unwrap();
        expired.permission.invalidated().await;
        assert!(!expired.permission.valid_in(&states.borrow()));
    }

    #[tokio::test]
    async fn a_second_revocation_invalidates_a_grant_even_if_the_peer_rejoins_before_polling() {
        let account = Uuid::new_v4();
        let peer = Uuid::new_v4();
        let snapshot = |cutoff| {
            serde_json::from_value::<AccountState>(json!({
                "rev": cutoff, "phase": "loggedIn", "account": { "id": account },
                "devices": [{ "uuid": peer, "nid": 123456789 }],
                "settings": { "accountDirect": true },
                "revoked": [peer], "revokedAt": { (peer.to_string()): cutoff }
            }))
            .unwrap()
        };
        let (updates, states) = watch::channel(snapshot(100));
        let old = Permission::new(states.clone(), peer).unwrap();
        assert!(old.valid_in(&states.borrow()));
        updates.send(snapshot(200)).unwrap();
        old.invalidated().await;
        assert!(!old.valid_in(&states.borrow()));
        assert!(
            Permission::new(states.clone(), peer)
                .unwrap()
                .valid_in(&states.borrow())
        );
    }
}
