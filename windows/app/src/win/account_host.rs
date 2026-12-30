use super::account::{Account, AccountSlot, Membership, Snapshot};
use super::account_id_ui::PendingVisitor;
use super::approved_connections::{ApprovedConnections, IdOrigin};
use super::desktop_session::DesktopLease;
use super::id_session::IdSession;
use super::share_password::{Check, Rules};
use quietdesk_core::PairingKey;
use quietdesk_core::account::{AccountBridge, AccountBridgeError, AccountCredential, DecisionAction, ExchangeMode, SessionId};
use quietdesk_core::account_exchange::{self, UnattendedAnswer};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::tls::CredentialScope;
use serde_json::{Value, json};
use std::collections::{HashMap, VecDeque};
use std::net::IpAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::net::TcpStream;
use tokio::sync::oneshot;
use tokio::time::Instant;
use uuid::Uuid;

const MAX_GRANT_MS: u64 = 12 * 60 * 60 * 1000;

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum ApprovalChoice {
    Deny,
    Allow,
    Trust,
}

pub struct Approval {
    pub name: String,
    pub nid: String,
    pub account: Option<String>,
    pub(super) visitor: Option<PendingVisitor>,
    pub reply: oneshot::Sender<ApprovalChoice>,
}

impl std::fmt::Debug for Approval {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AccountApproval").finish_non_exhaustive()
    }
}

#[derive(Clone)]
pub(super) enum GrantOrigin {
    Manual,
    Account,
    Code(SessionId, String),
    TrustedId(IdOrigin),
}

impl GrantOrigin {
    pub(super) fn note_label(&self) -> Option<String> {
        match self {
            Self::Code(_, label) => Some(label.clone()),
            Self::TrustedId(origin) => Some(format!("已信任设备 · {}", origin.peer)),
            _ => None,
        }
    }
}

struct Grant {
    credential: AccountCredential,
    account: Account,
    membership: Membership,
    peer: Uuid,
    cutoff: i64,
    epoch: u64,
    deadline: Instant,
    desktop: Option<DesktopLease>,
    password_rules: Option<Arc<Rules>>,
    /// The viewer proved the unattended password and nobody here confirmed the connection.
    unattended: bool,
    claimed: bool,
    origin: GrantOrigin,
}

struct PendingGrant<'a> {
    grants: &'a Mutex<Vec<Grant>>,
    id: Option<Uuid>,
    store: Option<ApprovedConnections>,
    failure: Option<IdSession>,
}

impl Drop for PendingGrant<'_> {
    fn drop(&mut self) {
        if let Some(id) = self.id {
            self.grants.lock().unwrap().retain(|grant| grant.credential.id != id);
            if let Some(store) = &self.store
                && let Err(error) = store.revoke(id)
            {
                log::warn!("could not discard unissued ID approval: {error}");
            }
        }
    }
}

struct TimedBridge<'a> {
    account: &'a Account,
    host_step: Mutex<Instant>,
}

impl AccountBridge for TimedBridge<'_> {
    fn request(&self, operation: &str, params: Value) -> std::result::Result<Value, AccountBridgeError> {
        if operation == "qdax.host.step" {
            *self.host_step.lock().unwrap() = Instant::now();
        }
        self.account.request(operation, params)
    }
}

#[derive(Clone)]
pub(super) struct Host {
    slot: AccountSlot,
    grants: Arc<Mutex<Vec<Grant>>>,
    attempts: Arc<Mutex<HashMap<IpAddr, VecDeque<Instant>>>>,
}

impl Host {
    pub fn new(slot: AccountSlot) -> Self {
        Self { slot, grants: Arc::default(), attempts: Arc::default() }
    }

    pub fn lookup(&self, id: Uuid) -> Option<(PairingKey, GrantOrigin, bool, CredentialScope)> {
        let grants = self.grants.lock().unwrap();
        grants
            .iter()
            .find(|grant| grant.credential.id == id)
            .filter(|grant| valid(grant))
            .map(|grant| (grant.credential.key.clone(), grant.origin.clone(), grant.credential.persistent, grant.credential.scope))
    }

    /// Whether the unattended password stood in for the person at this PC when `id` was issued.
    /// Never on the boot host: it offers the screen and input only, so nothing is approved there.
    pub(super) fn unattended(&self, id: Uuid) -> bool {
        !super::unattended::active() && self.grants.lock().unwrap().iter().any(|grant| grant.credential.id == id && grant.unattended && valid(grant))
    }

    pub(super) fn file_sender_namespace(&self, id: Uuid) -> Option<Uuid> {
        let grants = self.grants.lock().unwrap();
        let grant = grants.iter().find(|grant| {
            grant.credential.id == id && grant.credential.scope == CredentialScope::Full && matches!(grant.origin, GrantOrigin::Account) && valid(grant)
        })?;
        let mut hash = openssl::sha::Sha256::new();
        hash.update(&grant.membership.relay_scope());
        hash.update(grant.peer.as_bytes());
        Some(Uuid::from_bytes(hash.finish()[..16].try_into().expect("SHA-256 output length")))
    }

    pub(super) fn file_peer(&self, id: Uuid) -> Option<Uuid> {
        self.grants
            .lock()
            .unwrap()
            .iter()
            .find(|grant| grant.credential.id == id && grant.credential.scope == CredentialScope::Full && valid(grant))
            .map(|grant| grant.peer)
    }

    pub async fn id_session(&self, credential: Uuid, origin: GrantOrigin, route: &'static str) -> Result<Option<IdSession>> {
        match origin {
            GrantOrigin::Manual | GrantOrigin::Account => Ok(None),
            GrantOrigin::Code(id, _) => {
                // Auxiliary sockets may still use this credential, but a new
                // desktop needs a fresh offer or a one-time handoff.
                {
                    let mut grants = self.grants.lock().unwrap();
                    let item = grants
                        .iter_mut()
                        .find(|g| g.credential.id == credential && valid(g) && matches!(&g.origin, GrantOrigin::Code(session, _) if session == &id))
                        .ok_or_else(|| DeskError::invalid("账号授权已结束"))?;
                    if std::mem::replace(&mut item.claimed, true) {
                        return Err(DeskError::invalid("账号会话未授权切换"));
                    }
                }
                let account = self.slot.get().ok_or_else(|| DeskError::invalid("本机未登录账号"))?;
                let member = account.snapshot().and_then(|s| s.membership()).ok_or_else(|| DeskError::invalid("本机未登录账号"))?;
                let mut session = IdSession::new(account, member, id);
                session.begin("host", route).await?;
                Ok(Some(session))
            }
            GrantOrigin::TrustedId(origin) => {
                let account = self.slot.get().ok_or_else(|| DeskError::invalid("本机未登录账号"))?;
                if !account.snapshot().is_some_and(|s| s.membership().as_ref() == Some(&origin.local) && code_allowed(&s)) {
                    return Err(DeskError::invalid("设备 ID 连接已关闭或登录状态发生变化"));
                }
                let bridge = account.clone();
                let reply = tokio::task::spawn_blocking(move || bridge.request("session.claimTrusted", json!({"uuid":origin.peer,"accountID":origin.account})))
                    .await
                    .map_err(|_| DeskError::platform("无法认领来访会话"))?
                    .map_err(|error| DeskError::invalid(error.message))?;
                let id = serde_json::from_value(reply["session"].clone()).map_err(|_| DeskError::invalid("来访会话标识无效"))?;
                let mut session = IdSession::new(account, origin.local, id);
                session.begin("host", route).await?;
                Ok(Some(session))
            }
        }
    }

    pub fn may_keep_code(&self) -> bool {
        self.slot.get().and_then(|account| account.snapshot()).is_some_and(|state| code_allowed(&state))
    }

    fn admit(&self, source: IpAddr) -> bool {
        let now = Instant::now();
        let window = Duration::from_secs(10);
        let mut sources = self.attempts.lock().unwrap();
        sources.retain(|_, attempts| {
            attempts.retain(|time| now.duration_since(*time) < window);
            !attempts.is_empty()
        });
        if sources.len() >= 128 && !sources.contains_key(&source) {
            return false;
        }
        let attempts = sources.entry(source).or_default();
        if attempts.len() >= 3 {
            return false;
        }
        attempts.push_back(now);
        true
    }

    pub async fn exchange(&self, tcp: TcpStream, store: Option<ApprovedConnections>, desktop: Option<DesktopLease>, notify: impl Fn(Approval)) -> Result<()> {
        if let Some(lease) = &desktop {
            lease.check().map_err(|wait| DeskError::invalid(wait.message()))?;
        }
        if !self.admit(tcp.peer_addr()?.ip()) {
            return Err(DeskError::invalid("账号连接请求过于频繁"));
        }
        let account = self.slot.get().ok_or_else(|| DeskError::invalid("本机未登录账号"))?;
        let state = account.snapshot().ok_or_else(|| DeskError::invalid("本机未登录账号"))?;
        let membership = state.membership().ok_or_else(|| DeskError::invalid("本机未登录账号"))?;
        let epoch = account.host_epoch();
        let mut pending = PendingGrant { grants: &self.grants, id: None, store: None, failure: None };
        let issuance = &mut pending;
        let callback_account = account.clone();
        let bridge = TimedBridge { account: &account, host_step: Mutex::new(Instant::now()) };
        let exchange_clock = &bridge.host_step;
        let rules = self.slot.share_passwords().snapshot();
        let mut verified = None;
        let receipt = &mut verified;
        let exchanged = account_exchange::serve_unattended(tcp, &bridge, |mut decision| async move {
            let Some(ms) = decision.expires_in_ms.filter(|ms| (1..=MAX_GRANT_MS).contains(ms)) else {
                return UnattendedAnswer::Deny;
            };
            let deadline = *exchange_clock.lock().unwrap() + Duration::from_millis(ms);
            let peer = decision.peer.device.uuid;
            let (origin, id_origin) = match (decision.mode, decision.scope) {
                (ExchangeMode::Account, CredentialScope::Full) if decision.peer.same_account => (GrantOrigin::Account, None),
                (ExchangeMode::Code, CredentialScope::Desktop) => {
                    let (Some(session), Some(peer_account)) = (decision.session.clone(), decision.peer.account_id) else {
                        return UnattendedAnswer::Deny;
                    };
                    let name = quietdesk_core::messages::device_display_name(&decision.peer.device.name);
                    let label = format!("{name} · {}", decision.peer.device.nid.grouped());
                    (GrantOrigin::Code(session, label), Some(IdOrigin { peer, account: peer_account, local: membership.clone() }))
                }
                _ => return UnattendedAnswer::Deny,
            };
            // Nobody is present at the unattended host. Only the account's own devices
            // may connect, and the password stands in for the local confirmation.
            let unattended = super::unattended::active();
            if unattended && (!matches!(origin, GrantOrigin::Account) || !rules.protects(&membership) || decision.unattended_pin.is_none()) {
                return UnattendedAnswer::Deny;
            }
            let mut confirm = decision.action == DecisionAction::Confirm && !unattended;
            let mut by_password = false;
            let password_rules = if matches!(origin, GrantOrigin::Account) {
                by_password = rules.protects(&membership) && decision.unattended_pin.is_some();
                let cutoff = state.revocation_cutoff(peer);
                match rules.authorize(&membership, peer, cutoff, decision.unattended_pin.take()).await {
                    Check::Continue if by_password => *receipt = Some((rules.clone(), membership.clone(), peer, cutoff)),
                    Check::Continue => {}
                    Check::ConfirmLocally if unattended => return UnattendedAnswer::Deny,
                    Check::ConfirmLocally => confirm = true,
                    Check::Reject(reason) => return UnattendedAnswer::Reject(reason),
                    Check::Deny => return UnattendedAnswer::Deny,
                }
                Some(rules)
            } else {
                None
            };
            let choice = if confirm {
                let (reply, answer) = oneshot::channel();
                notify(Approval {
                    name: decision.peer.device.name.clone(),
                    nid: decision.peer.device.nid.grouped(),
                    account: id_origin.as_ref().map(|_| decision.peer.account.clone()),
                    visitor: match &origin {
                        GrantOrigin::Code(session, _) => Some(PendingVisitor { owner: membership.clone(), session: session.clone() }),
                        _ => None,
                    },
                    reply,
                });
                tokio::time::timeout(account_exchange::CONFIRM_TIMEOUT, answer).await.ok().and_then(|reply| reply.ok()).unwrap_or(ApprovalChoice::Deny)
            } else {
                ApprovalChoice::Allow
            };
            if choice == ApprovalChoice::Deny {
                return UnattendedAnswer::Deny;
            }
            let (id, key, persistent) = if choice == ApprovalChoice::Trust {
                let (Some(store), Some(id_origin)) = (store, id_origin) else { return UnattendedAnswer::Deny };
                match store.issue_id(&decision.peer.device.name, id_origin) {
                    Ok(grant) => {
                        issuance.id = Some(grant.id);
                        issuance.store = Some(store);
                        (grant.id, grant.key, true)
                    }
                    Err(error) => {
                        log::warn!("could not persist ID approval: {error}");
                        return UnattendedAnswer::Deny;
                    }
                }
            } else {
                let Ok(key) = PairingKey::generate() else { return UnattendedAnswer::Deny };
                (Uuid::new_v4(), key, false)
            };
            let grant = Grant {
                credential: AccountCredential { id, key, scope: decision.scope, exp: if persistent { 0 } else { decision.exp }, persistent },
                account: callback_account.clone(),
                membership: membership.clone(),
                peer,
                cutoff: state.revocation_cutoff(peer),
                epoch,
                deadline,
                desktop,
                password_rules,
                unattended: by_password && !confirm,
                claimed: false,
                origin,
            };
            let mut grants = self.grants.lock().unwrap();
            grants.retain(valid);
            if !valid(&grant) || grants.len() >= 128 {
                return UnattendedAnswer::Deny;
            }
            if let GrantOrigin::Code(session, _) = &grant.origin {
                issuance.failure = Some(IdSession::new(callback_account, membership, session.clone()));
            }
            let credential = grant.credential.clone();
            issuance.id = Some(credential.id);
            grants.push(grant);
            UnattendedAnswer::Allow(credential)
        })
        .await;
        if matches!(exchanged, Ok(account_exchange::HostExchangeResult::Approved)) {
            if let Some(id) = pending.id.take()
                && let Some((_, origin, _, _)) = self.lookup(id)
                && matches!(origin, GrantOrigin::Account)
                && let Some((rules, member, peer, cutoff)) = verified
            {
                rules.remember_approved(member, peer, cutoff).await;
            }
            if let Some(session) = pending.failure.take() {
                session.disarm();
            }
        }
        exchanged.map(|_| ()).map_err(|_| DeskError::invalid("账号握手失败"))
    }
}

fn valid(grant: &Grant) -> bool {
    grant.deadline > Instant::now()
        && grant.password_rules.as_ref().is_none_or(|rules| rules.current())
        && grant.desktop.as_ref().is_none_or(|desktop| desktop.check().is_ok())
        && grant.account.snapshot().is_some_and(|state| {
            if state.membership().as_ref() != Some(&grant.membership) {
                return false;
            }
            match &grant.origin {
                GrantOrigin::Account => {
                    grant.epoch == grant.account.host_epoch()
                        && state.settings.account_direct
                        && state.id_connect.as_ref().is_none_or(|id| id.permission != "none")
                        && state.revocation_cutoff(grant.peer) <= grant.cutoff
                }
                GrantOrigin::Code(id, _) => code_allowed(&state) && !state.ended_sessions.iter().any(|ended| ended == id.as_str()),
                GrantOrigin::Manual | GrantOrigin::TrustedId(_) => false,
            }
        })
}

fn code_allowed(state: &Snapshot) -> bool {
    state.server.features.id_connect && state.id_connect.as_ref().is_some_and(|id| id.available)
}
