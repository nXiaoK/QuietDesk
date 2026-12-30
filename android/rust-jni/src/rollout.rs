//! Android policy validation delegates to the shared update verifier, including
//! domain separation and the same bucket calculation as the desktop clients.
use quietdesk_core::update::{
    UpdatePublicKey, decode_base64_strict,
    rollout::{Channel, Platform, Policy},
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Request {
    channel: Channel,
    seed: String,
    current_version: String,
    current_build: u64,
    fresh: Option<String>,
    cached: Option<String>,
    sequence: u64,
    #[serde(rename = "payloadSHA256")]
    payload_sha256: String,
}

impl Request {
    fn evaluate(&self, keys: &[UpdatePublicKey], now: u64) -> Option<Value> {
        let seed: [u8; 32] = decode_base64_strict(&self.seed)?.try_into().ok()?;
        let verify = |encoded: &str| {
            let bytes = decode_base64_strict(encoded)?;
            let policy = Policy::verify(&bytes, keys, Platform::Android, self.channel).ok()?;
            (policy.issued_at..policy.expires_at)
                .contains(&now)
                .then_some(policy)
        };
        // Only a valid response may advance the high-water mark. A signed
        // conflict stops this check instead of silently using the cache.
        let (policy, cached) = if let Some(policy) = self.fresh.as_deref().and_then(verify)
            && policy
                .accepts_revision(self.sequence, &self.payload_sha256)
                .ok()?
        {
            (policy, false)
        } else {
            let policy = verify(self.cached.as_deref()?)?;
            if policy.sequence != self.sequence || policy.payload_sha256 != self.payload_sha256 {
                return None;
            }
            (policy, true)
        };
        let target = policy
            .select(now, &seed, &self.current_version, self.current_build)
            .ok()?;
        Some(json!({
            "ok": true,
            "cached": cached,
            "sequence": policy.sequence,
            "payloadSHA256": policy.payload_sha256,
            "issuedAt": policy.issued_at,
            "expiresAt": policy.expires_at,
            "paused": policy.paused,
            "target": target,
        }))
    }
}

pub(super) fn select(input: &str) -> String {
    let evaluate = || {
        let request = serde_json::from_str::<Request>(input).ok()?;
        let config =
            serde_json::from_str::<super::BuiltinFeedConfig>(super::BUILTIN_UPDATE_FEED_JSON)
                .ok()?;
        let now = SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_secs();
        request.evaluate(&config.public_keys, now)
    };
    evaluate()
        .unwrap_or_else(|| json!({"ok": false}))
        .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use openssl::{pkey::PKey, sign::Signer};
    use quietdesk_core::{relay::base64_encode, update::sha256_hex};

    #[test]
    fn cache_requires_valid_signature_exact_sequence_payload_and_expiry() {
        let key = PKey::generate_ed25519().unwrap();
        let keys = [UpdatePublicKey {
            id: "test".into(),
            key: base64_encode(&key.raw_public_key().unwrap()),
        }];
        let signed = |seq: u64, paused: bool| {
            let payload = serde_json::to_vec(&json!({
                "schema": 1, "platform": "android", "channel": "stable",
                "sequence": seq, "issuedAt": 100, "expiresAt": 200, "paused": paused,
                "percent": 100, "blocked": [], "candidate": {
                    "version": "0.8.6", "build": 274, "manifestSHA256": "a".repeat(64),
                }
            }))
            .unwrap();
            let signature = Signer::new_without_digest(&key)
                .unwrap()
                .sign_oneshot_to_vec(&[&b"QuietDesk-rollout-policy-v1\n"[..], &payload].concat())
                .unwrap();
            let envelope = json!({
                "format": 1, "keyID": "test", "signature": base64_encode(&signature),
                "payload": base64_encode(&payload),
            });
            (
                base64_encode(envelope.to_string().as_bytes()),
                sha256_hex(&payload),
            )
        };

        let (body, hash) = signed(12, false);
        let mut request: Request = serde_json::from_value(json!({
            "channel": "stable", "seed": base64_encode(&[42; 32]),
            "currentVersion": "0.8.5", "currentBuild": 273,
            "fresh": body, "sequence": 0, "payloadSHA256": "",
        }))
        .unwrap();
        let initial = request.evaluate(&keys, 100).unwrap();
        assert_eq!(initial["sequence"], 12);
        assert_eq!(initial["issuedAt"], 100);
        assert_eq!(initial["expiresAt"], 200);
        assert_eq!(initial["payloadSHA256"], hash);
        assert_eq!(initial["target"]["version"], "0.8.6");
        request.sequence = 12;
        request.payload_sha256 = hash;
        request.fresh = Some(signed(12, true).0);
        request.cached = Some(body.clone());
        assert!(request.evaluate(&keys, 100).is_none());
        request.fresh = Some(body.clone());
        assert_eq!(request.evaluate(&keys, 100).unwrap()["cached"], false);
        for invalid in [None, Some("malformed".into()), Some(signed(11, false).0)] {
            request.fresh = invalid;
            request.cached = None;
            assert!(request.evaluate(&keys, 100).is_none());
            request.cached = Some(body.clone());
            assert_eq!(request.evaluate(&keys, 100).unwrap()["cached"], true);
            assert!(request.evaluate(&keys, 99).is_none());
            assert!(request.evaluate(&keys, 200).is_none());
            assert!(request.evaluate(&[], 100).is_none());
        }
        request.fresh = Some(signed(13, true).0);
        let pause = request.evaluate(&keys, 199).unwrap();
        assert_eq!(pause["cached"], false);
        assert_eq!(pause["paused"], true);
        assert!(pause["target"].is_null());
        request.channel = Channel::Beta;
        assert!(request.evaluate(&keys, 199).is_none());
    }
}
