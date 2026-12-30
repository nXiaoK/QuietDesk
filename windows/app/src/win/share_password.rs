//! An extra check for same-account QDAX on an unlocked user desktop.
//! Windows sign-in, pairing codes and visitor IDs never use it.
use super::account::Membership;
use super::settings::{data_directory, protect, unprotect};
use quietdesk_core::unattended_password::{Attempts, Policy, VerifiedPeers};
use std::collections::BTreeMap;
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;
use uuid::Uuid;

pub(super) type Passwords = BTreeMap<String, String>;

pub(super) fn scope(member: &Membership) -> String {
    // DPAPI scopes the verifier to the Windows user. Separate the account and server, too.
    member.relay_scope().iter().map(|b| format!("{b:02x}")).collect()
}

pub(super) fn seal(pin: &str, owner: &str) -> Option<String> {
    let policy = Policy::new(pin, owner)?;
    let mut data = serde_json::to_vec(&policy).ok()?;
    let encrypted = std::str::from_utf8(&data).ok().and_then(|s| protect(s).ok());
    data.fill(0);
    encrypted
}

fn open_policy(encrypted: &str, owner: &str) -> Option<Policy> {
    let mut plain = unprotect(encrypted)?.into_bytes();
    let policy = serde_json::from_slice::<Policy>(&plain);
    plain.fill(0);
    policy.ok().filter(|policy| policy.account == owner)
}

// Keep receipts out of settings snapshots: a concurrent settings save must
// neither lose an approval nor restore a superseded PIN's list of devices.
fn receipts_path(owner: &str) -> Option<PathBuf> {
    let dir = data_directory();
    dir.is_absolute().then(|| dir.join(format!("verified-viewers-{owner}.dat")))
}

fn load_receipts(path: &Path) -> Option<VerifiedPeers> {
    const LIMIT: u64 = 64 * 1024;
    let mut stored = String::new();
    if fs::File::open(path).ok()?.take(LIMIT + 1).read_to_string(&mut stored).ok()? > LIMIT as usize {
        return None;
    }
    serde_json::from_str(&unprotect(&stored)?).ok()
}

fn save_receipts(path: &Path, peers: &VerifiedPeers) -> Option<()> {
    let sealed = protect(&serde_json::to_string(peers).ok()?).ok()?;
    let tmp = path.with_extension(format!("{}.tmp", Uuid::new_v4()));
    let mut file = fs::File::create_new(&tmp).ok()?;
    let written = file.write_all(sealed.as_bytes()).and_then(|_| file.sync_all());
    drop(file);
    if written.and_then(|_| fs::rename(&tmp, path)).is_err() {
        let _ = fs::remove_file(tmp);
        return None;
    }
    Some(())
}

#[derive(Default)]
pub(super) struct Registry(Mutex<Arc<Rules>>);

impl Registry {
    pub fn replace(&self, passwords: &Passwords) {
        let mut current = self.0.lock().unwrap();
        current.retired.store(true, Ordering::Release);
        *current = Arc::new(Rules { passwords: passwords.clone(), ..Rules::default() });
    }

    pub fn snapshot(&self) -> Arc<Rules> {
        self.0.lock().unwrap().clone()
    }
}

#[derive(Default)]
pub(super) struct Rules {
    passwords: Passwords,
    retired: AtomicBool,
    attempts: Mutex<Attempts>,
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Check {
    Continue,
    ConfirmLocally,
    Deny,
    Reject(&'static str),
}

impl Rules {
    pub fn current(&self) -> bool {
        !self.retired.load(Ordering::Acquire)
    }

    /// Whether this account has a password at all. The unattended host never shares without one.
    pub fn protects(&self, member: &Membership) -> bool {
        self.current() && self.passwords.contains_key(&scope(member))
    }

    pub async fn authorize(self: &Arc<Self>, member: &Membership, peer: Uuid, cutoff: i64, pin: Option<String>) -> Check {
        let owner = scope(member);
        if !self.current() || peer.is_nil() {
            return Check::Deny;
        }
        let Some(encrypted) = self.passwords.get(&owner) else {
            return if pin.is_some_and(|p| !p.is_empty()) { Check::Deny } else { Check::Continue };
        };
        let Some(pin) = pin else {
            // Older viewers cannot receive a PIN challenge. They always need a person.
            return Check::ConfirmLocally;
        };
        if encrypted.len() > 4096 || pin.len() > 6 {
            return Check::Deny;
        }
        let encrypted = encrypted.clone();
        let host = member.installation_id();
        let rules = self.clone();
        // Keep DPAPI and PBKDF2 off the network threads. Count failed attempts
        // across reconnects, independent of the viewer's IP or transport.
        tokio::task::spawn_blocking(move || {
            let mut digits = pin.into_bytes();
            let mut attempts = match rules.attempts.lock() {
                Ok(lock) if rules.current() => lock,
                _ => return Check::Deny,
            };
            let Some(policy) = open_policy(&encrypted, &owner) else { return Check::Deny };
            let verified =
                if digits.is_empty() { receipts_path(&owner).and_then(|path| load_receipts(&path)).unwrap_or_default() } else { VerifiedPeers::default() };
            let result = attempts.verify_for_device(std::str::from_utf8(&digits).unwrap_or_default(), peer, &policy, Instant::now(), host, cutoff, &verified);
            digits.fill(0);
            if !rules.current() {
                return Check::Deny;
            }
            result.map_or(Check::Continue, Check::Reject)
        })
        .await
        .unwrap_or(Check::Deny)
    }

    pub async fn remember_approved(self: Arc<Self>, member: Membership, peer: Uuid, cutoff: i64) {
        let saved = tokio::task::spawn_blocking(move || {
            let owner = scope(&member);
            let path = receipts_path(&owner)?;
            fs::create_dir_all(path.parent()?).ok()?;
            let lock = fs::OpenOptions::new().read(true).write(true).create(true).truncate(false).open(path.with_extension("lock")).ok()?;
            lock.try_lock().ok()?;
            let policy = open_policy(self.passwords.get(&owner)?, &owner)?;
            let mut peers = load_receipts(&path).unwrap_or_default();
            peers.remember(peer, &policy, member.installation_id(), cutoff);
            self.current().then_some(())?;
            save_receipts(&path, &peers)
        })
        .await;
        if !matches!(saved, Ok(Some(()))) {
            log::warn!("could not remember the verified viewer; a PIN may be required again");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::unattended_password::{PIN_INVALID, PIN_LOCKED, PIN_REQUIRED};

    #[tokio::test]
    async fn share_password_preserves_defaults_and_invalidates_old_rules() {
        let member = crate::win::account::verification_snapshot().membership().unwrap();
        let registry = Registry::default();
        let current = registry.snapshot();
        let peer = Uuid::new_v4();
        assert_eq!(current.authorize(&member, peer, 0, None).await, Check::Continue);
        assert_eq!(current.authorize(&member, peer, 0, Some(String::new())).await, Check::Continue);
        registry.replace(&Passwords::from([(scope(&member), "bad".repeat(1500))]));
        assert!(!current.current());
        assert_eq!(current.authorize(&member, peer, 0, None).await, Check::Deny);
        let protected = registry.snapshot();
        assert_eq!(protected.authorize(&member, peer, 0, None).await, Check::ConfirmLocally);
        assert_eq!(protected.authorize(&member, peer, 0, Some(String::new())).await, Check::Deny);
        let other = crate::win::account::verification_snapshot().membership().unwrap();
        assert_eq!(protected.authorize(&other, peer, 0, None).await, Check::Continue);
    }

    #[tokio::test]
    #[ignore = "isolated Windows DPAPI with random test data"]
    async fn share_password_native_verifier_scope_rotation_and_lockout() {
        assert_eq!(std::env::var("QUIETDESK_ISOLATED_DESKTOP_CHECK").as_deref(), Ok("1"));
        assert_ne!(env!("QUIETDESK_WINDOWS_APP_ID"), "QuietDesk.Windows");
        let member = crate::win::account::verification_snapshot().membership().unwrap();
        let other = crate::win::account::verification_snapshot().membership().unwrap();
        let owner = scope(&member);
        let n = Uuid::new_v4().as_u128() % 1_000_000;
        let pin = format!("{n:06}");
        let wrong = format!("{:06}", (n + 1) % 1_000_000);
        let mut settings = crate::win::settings::Settings::default();
        let sealed = seal(&pin, &owner).unwrap();
        settings.share_passwords.insert(owner.clone(), sealed.clone());
        let disk = serde_json::to_vec(&settings).unwrap();
        let restored: crate::win::settings::Settings = serde_json::from_slice(&disk).unwrap();
        let registry = Registry::default();
        registry.replace(&restored.share_passwords);
        let policy = registry.snapshot();
        let peer = Uuid::new_v4();
        assert_eq!(policy.authorize(&member, peer, 0, Some(String::new())).await, Check::Reject(PIN_REQUIRED));
        assert_eq!(policy.authorize(&member, peer, 0, Some(pin.clone())).await, Check::Continue);
        assert_eq!(policy.authorize(&member, peer, 0, Some(String::new())).await, Check::Reject(PIN_REQUIRED));
        policy.clone().remember_approved(member.clone(), peer, 0).await;
        registry.replace(&restored.share_passwords);
        let policy = registry.snapshot();
        assert_eq!(policy.authorize(&member, peer, 0, Some(String::new())).await, Check::Continue);
        assert_eq!(policy.authorize(&member, peer, 0, None).await, Check::ConfirmLocally);
        assert_eq!(policy.authorize(&member, peer, 1, Some(String::new())).await, Check::Reject(PIN_REQUIRED));
        assert_eq!(policy.authorize(&member, Uuid::new_v4(), 0, Some(String::new())).await, Check::Reject(PIN_REQUIRED));
        for _ in 0..5 {
            assert_eq!(policy.authorize(&member, peer, 0, Some(wrong.clone())).await, Check::Reject(PIN_INVALID));
        }
        assert_eq!(policy.authorize(&member, peer, 0, Some(pin.clone())).await, Check::Reject(PIN_LOCKED));
        assert_eq!(policy.authorize(&member, Uuid::new_v4(), 0, Some(pin.clone())).await, Check::Continue);
        registry.replace(&Passwords::from([(scope(&other), sealed), (owner.clone(), seal(&wrong, &owner).unwrap())]));
        assert!(!policy.current());
        let rotated = registry.snapshot();
        assert_eq!(rotated.authorize(&member, peer, 0, Some(String::new())).await, Check::Reject(PIN_REQUIRED));
        let path = receipts_path(&owner).unwrap();
        fs::remove_file(&path).unwrap();
        fs::remove_file(path.with_extension("lock")).unwrap();
        assert_eq!(rotated.authorize(&other, peer, 0, Some(pin.clone())).await, Check::Deny);
        assert_eq!(rotated.authorize(&member, peer, 0, Some(pin)).await, Check::Reject(PIN_INVALID));
        assert_eq!(rotated.authorize(&member, peer, 0, Some(wrong)).await, Check::Continue);
        registry.replace(&Passwords::default());
        assert!(!rotated.current());
    }
}
