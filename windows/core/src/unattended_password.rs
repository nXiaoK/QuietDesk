//! The six-digit password an unattended host accepts from devices of its own account. Mirrors
//! `Sources/QuietDesk/UnattendedPassword.swift`: only a salted PBKDF2 verifier is kept, and failed
//! attempts lock the password out.

use openssl::{hash::MessageDigest, memcmp, pkcs5::pbkdf2_hmac, rand::rand_bytes};
use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, VecDeque},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

pub const PIN_REQUIRED: &str = "unattended_pin_required";
pub const PIN_INVALID: &str = "unattended_pin_invalid";
pub const PIN_LOCKED: &str = "unattended_pin_locked";

const ITERATIONS: usize = 600_000;
const WINDOW: Duration = Duration::from_secs(300);
const PEER_FAILURES: usize = 5;
const TOTAL_FAILURES: usize = 12;
const TRACKED_PEERS: usize = 64;
// Never let an idle receipt outlive the account kernel's retained revocations.
const MAX_IDLE: u64 = 30 * 24 * 60 * 60;

fn unix_seconds() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs()
}

pub fn valid(pin: &str) -> bool {
    pin.len() == 6 && pin.bytes().all(|digit| digit.is_ascii_digit())
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Policy {
    #[serde(with = "bytes")]
    salt: [u8; 32],
    #[serde(with = "bytes")]
    verifier: [u8; 32],
    /// The account this password was set under; it does not carry over to another account.
    pub account: String,
}

impl Policy {
    pub fn new(pin: &str, account: &str) -> Option<Self> {
        if !valid(pin) {
            return None;
        }
        let mut salt = [0; 32];
        rand_bytes(&mut salt).ok()?;
        Some(Self { salt, verifier: derive(pin, &salt)?, account: account.into() })
    }

    fn matches(&self, pin: &str) -> bool {
        valid(pin) && derive(pin, &self.salt).is_some_and(|derived| memcmp::eq(&derived, &self.verifier))
    }
}

fn derive(pin: &str, salt: &[u8; 32]) -> Option<[u8; 32]> {
    let mut derived = [0; 32];
    pbkdf2_hmac(pin.as_bytes(), salt, ITERATIONS, MessageDigest::sha256(), &mut derived).ok()?;
    Some(derived)
}

/// A receipt for an already authenticated same-account device. This does not
/// authenticate a connection or store a session key. The host seals the file
/// with DPAPI. The policy's fresh random salt identifies each PIN rotation.
#[derive(Clone, Default, Serialize, Deserialize)]
pub struct VerifiedPeers {
    account: String,
    host: Uuid,
    #[serde(with = "bytes")]
    salt: [u8; 32],
    viewers: VecDeque<(Uuid, i64, u64)>,
}

impl VerifiedPeers {
    fn applies(&self, policy: &Policy, host: Uuid) -> bool {
        !host.is_nil() && self.host == host && self.account == policy.account && self.salt == policy.salt && self.viewers.len() <= TRACKED_PEERS
    }

    fn accepts(&self, peer: Uuid, cutoff: i64) -> bool {
        let now = unix_seconds();
        self.viewers.iter().any(|&(id, mark, last)| id == peer && mark == cutoff && last != 0 && now.checked_sub(last).is_some_and(|age| age < MAX_IDLE))
    }

    /// Refresh only after an approved exchange that proved the PIN or reused a valid receipt.
    pub fn remember(&mut self, peer: Uuid, policy: &Policy, host: Uuid, cutoff: i64) {
        if peer.is_nil() || host.is_nil() || peer == host || cutoff < 0 {
            return;
        }
        if !self.applies(policy, host) {
            *self = Self { account: policy.account.clone(), host, salt: policy.salt, viewers: VecDeque::new() };
        }
        self.viewers.retain(|(id, _, _)| *id != peer);
        self.viewers.push_front((peer, cutoff, unix_seconds()));
        self.viewers.truncate(TRACKED_PEERS);
    }
}

/// Failed attempts, by viewer and in total.
#[derive(Default)]
pub struct Attempts {
    peers: HashMap<Uuid, VecDeque<Instant>>,
    total: VecDeque<Instant>,
}

impl Attempts {
    /// The signed device identity and revocation cutoff come from the verified
    /// account exchange. Never skip local lockouts or ignore an explicit bad PIN.
    #[allow(clippy::too_many_arguments)]
    pub fn verify_for_device(
        &mut self,
        pin: &str,
        peer: Uuid,
        policy: &Policy,
        now: Instant,
        host: Uuid,
        cutoff: i64,
        verified: &VerifiedPeers,
    ) -> Option<&'static str> {
        let result = self.verify(pin, peer, policy, now);
        if result == Some(PIN_REQUIRED) && !peer.is_nil() && peer != host && cutoff >= 0 && verified.applies(policy, host) && verified.accepts(peer, cutoff) {
            return None;
        }
        result
    }

    /// `None` admits the viewer; otherwise the `unattended_pin_*` reason to refuse it with.
    pub fn verify(&mut self, pin: &str, peer: Uuid, policy: &Policy, now: Instant) -> Option<&'static str> {
        let recent = |time: &Instant| now.duration_since(*time) < WINDOW;
        self.total.retain(recent);
        self.peers.retain(|_, failures| {
            failures.retain(recent);
            !failures.is_empty()
        });
        if self.total.len() >= TOTAL_FAILURES || self.peers.get(&peer).is_some_and(|failures| failures.len() >= PEER_FAILURES) {
            return Some(PIN_LOCKED);
        }
        if pin.is_empty() {
            return Some(PIN_REQUIRED);
        }
        if policy.matches(pin) {
            self.peers.remove(&peer);
            return None;
        }
        self.total.push_back(now);
        if self.peers.len() < TRACKED_PEERS || self.peers.contains_key(&peer) {
            self.peers.entry(peer).or_default().push_back(now);
        }
        Some(PIN_INVALID)
    }
}

mod bytes {
    use serde::{Deserialize, de::Error as _};

    pub fn serialize<S: serde::Serializer>(bytes: &[u8; 32], serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&openssl::base64::encode_block(bytes))
    }

    pub fn deserialize<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<[u8; 32], D::Error> {
        crate::update::decode_base64_strict(&String::deserialize(deserializer)?)
            .and_then(|bytes| bytes.try_into().ok())
            .ok_or_else(|| D::Error::custom("invalid unattended password"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_six_digits_are_a_password() {
        assert!(valid("012345"));
        for pin in ["", "12345", "1234567", "12345a", "１２３４５６", " 12345"] {
            assert!(!valid(pin), "{pin}");
            assert!(Policy::new(pin, "account").is_none());
        }
    }

    #[test]
    fn the_stored_policy_verifies_only_its_password() {
        let policy = Policy::new("246810", "account").unwrap();
        let stored = serde_json::to_string(&policy).unwrap();
        assert!(!stored.contains("246810"));
        let policy: Policy = serde_json::from_str(&stored).unwrap();
        let (peer, now) = (Uuid::new_v4(), Instant::now());
        let mut attempts = Attempts::default();
        assert_eq!(attempts.verify("", peer, &policy, now), Some(PIN_REQUIRED));
        assert_eq!(attempts.verify("246811", peer, &policy, now), Some(PIN_INVALID));
        assert_eq!(attempts.verify("246810", peer, &policy, now), None);
    }

    #[test]
    fn only_the_same_verified_peer_policy_and_host_can_reconnect() {
        let mut attempts = Attempts::default();
        let pin = format!("{:06}", Uuid::new_v4().as_u128() % 1_000_000);
        let policy = Policy::new(&pin, "one").unwrap();
        let (host, peer, now) = (Uuid::new_v4(), Uuid::new_v4(), Instant::now());
        let mut verified = VerifiedPeers::default();
        assert_eq!(attempts.verify_for_device("", peer, &policy, now, host, 0, &verified), Some(PIN_REQUIRED));
        assert_eq!(attempts.verify_for_device(&pin, peer, &policy, now, host, 0, &verified), None);
        // The exchange has not completed yet.
        assert_eq!(attempts.verify_for_device("", peer, &policy, now, host, 0, &verified), Some(PIN_REQUIRED));
        verified.remember(peer, &policy, host, 0);
        let disk = serde_json::to_vec(&verified).unwrap();
        let mut verified: VerifiedPeers = serde_json::from_slice(&disk).unwrap();
        let mut restarted = Attempts::default();
        assert_eq!(restarted.verify_for_device("", peer, &policy, now, host, 0, &verified), None);
        assert_eq!(restarted.verify_for_device("", peer, &policy, now, host, 7, &verified), Some(PIN_REQUIRED));
        assert_eq!(restarted.verify_for_device("", Uuid::new_v4(), &policy, now, host, 0, &verified), Some(PIN_REQUIRED));
        assert_eq!(restarted.verify_for_device("", peer, &policy, now, Uuid::new_v4(), 0, &verified), Some(PIN_REQUIRED));
        for stale in [unix_seconds() - MAX_IDLE, u64::MAX, 0] {
            verified.viewers.front_mut().unwrap().2 = stale;
            assert_eq!(restarted.verify_for_device("", peer, &policy, now, host, 0, &verified), Some(PIN_REQUIRED));
        }
        verified.remember(peer, &policy, host, 0);
        let mut other = policy.clone();
        other.account = "two".into();
        assert_eq!(restarted.verify_for_device("", peer, &other, now, host, 0, &verified), Some(PIN_REQUIRED));
        let reset = Policy::new(&pin, "one").unwrap();
        assert_eq!(restarted.verify_for_device("", peer, &reset, now, host, 0, &verified), Some(PIN_REQUIRED));
        for _ in 0..PEER_FAILURES {
            assert_eq!(restarted.verify_for_device("invalid", peer, &policy, now, host, 0, &verified), Some(PIN_INVALID));
        }
        assert_eq!(restarted.verify_for_device("", peer, &policy, now, host, 0, &verified), Some(PIN_LOCKED));
    }

    #[test]
    fn remembered_peers_are_bounded_and_revocation_marks_are_replaced() {
        let mut attempts = Attempts::default();
        let policy = Policy::new("135790", "owner").unwrap();
        let (host, peer, now) = (Uuid::new_v4(), Uuid::new_v4(), Instant::now());
        let mut verified = VerifiedPeers::default();
        verified.remember(peer, &policy, host, 0);
        verified.remember(peer, &policy, host, 10);
        assert_eq!(attempts.verify_for_device("", peer, &policy, now, host, 0, &verified), Some(PIN_REQUIRED));
        assert_eq!(attempts.verify_for_device("", peer, &policy, now, host, 10, &verified), None);
        for _ in 0..TRACKED_PEERS {
            verified.remember(Uuid::new_v4(), &policy, host, 0);
        }
        assert_eq!(verified.viewers.len(), TRACKED_PEERS);
        assert_eq!(attempts.verify_for_device("", peer, &policy, now, host, 10, &verified), Some(PIN_REQUIRED));
    }

    #[test]
    fn repeated_failures_lock_the_viewer_and_then_everyone() {
        let policy = Policy::new("246810", "account").unwrap();
        let (peer, now) = (Uuid::new_v4(), Instant::now());
        let mut attempts = Attempts::default();
        for _ in 0..PEER_FAILURES {
            assert_eq!(attempts.verify("000000", peer, &policy, now), Some(PIN_INVALID));
        }
        assert_eq!(attempts.verify("246810", peer, &policy, now), Some(PIN_LOCKED));
        let other = Uuid::new_v4();
        assert_eq!(attempts.verify("246810", other, &policy, now), None);
        assert_eq!(attempts.verify("246810", peer, &policy, now + WINDOW), None);

        let mut attempts = Attempts::default();
        for _ in 0..TOTAL_FAILURES {
            assert_eq!(attempts.verify("000000", Uuid::new_v4(), &policy, now), Some(PIN_INVALID));
        }
        assert_eq!(attempts.verify("246810", other, &policy, now), Some(PIN_LOCKED));
        assert_eq!(attempts.verify("246810", other, &policy, now + WINDOW), None);
    }
}
