//! Sender-side headroom for a platform relay's per-direction ticket quota.
//! This local hint may only lower the chosen quality. The relay still authenticates and meters every lease.
use super::{MAX_RELAY_TICKET_BYTES, RelayCredential, RelayPeerPathState, RelayViewerConfig, base64_decode};
use crate::messages::StreamSettings;
use serde::Deserialize;
use std::sync::{Arc, Mutex};

#[derive(Default, Clone)]
pub(super) struct RelayBudget(Arc<Mutex<Observation>>);

#[derive(Default)]
struct Observation {
    rate: Option<i64>,
    direct: bool,
}

impl RelayBudget {
    pub fn observe(config: &mut RelayViewerConfig) -> Self {
        let budget = Self::default();
        if let RelayCredential::Ticket(provider) = config.credential.clone() {
            let observer = budget.clone();
            config.credential = RelayCredential::Ticket(Arc::new(move |op| {
                let observer = observer.clone();
                let fetch = provider(op);
                Box::pin(async move {
                    let ticket = fetch.await?;
                    observer.0.lock().unwrap().rate = ticket_megabits(&ticket);
                    Ok(ticket)
                })
            }));
            let previous = config.on_peer_path.take();
            let observer = budget.clone();
            config.on_peer_path = Some(Arc::new(move |state| {
                observer.0.lock().unwrap().direct = matches!(state, RelayPeerPathState::Direct(_));
                if let Some(handler) = &previous {
                    handler(state);
                }
            }));
        }
        budget
    }

    pub fn limit(&self, committed_udp: bool) -> Option<i64> {
        let observation = self.0.lock().unwrap();
        if committed_udp && observation.direct { None } else { observation.rate }
    }
}

fn ticket_megabits(ticket: &str) -> Option<i64> {
    #[derive(Deserialize)]
    struct Claims {
        v: i64,
        kbps: i64,
    }
    if ticket.len() > MAX_RELAY_TICKET_BYTES {
        return None;
    }
    let (body, signature) = ticket.strip_prefix("QDT1.")?.split_once('.')?;
    let valid = |b: u8| b.is_ascii_alphanumeric() || b == b'-' || b == b'_';
    if signature.len() != 86 || !signature.bytes().all(valid) || !body.bytes().all(valid) || body.len() % 4 == 1 {
        return None;
    }
    let mut encoded = body.replace('-', "+").replace('_', "/");
    encoded.push_str(&"==="[..(4 - body.len() % 4) % 4]);
    let claims: Claims = serde_json::from_slice(&base64_decode(&encoded)?).ok()?;
    if claims.v != 1 || claims.kbps <= 0 {
        return None;
    }
    // The Rust encoder settings only negotiate whole Mbps. Keep the legacy 1 Mbps floor.
    let usable = claims.kbps.saturating_mul(78) / 100_000;
    Some(StreamSettings::BIT_RATES.into_iter().rfind(|&rate| rate <= usable).unwrap_or(1))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::relay::base64_encode;
    use crate::relay::{RelayCandidateKind, RelayEndpoint, RelayMessage, RelayOp, RelayPeerAssistMode, RelayTrust};

    fn ticket(kbps: i64) -> String {
        let payload = format!(r#"{{"v":1,"kbps":{kbps},"unused":true}}"#);
        let body = base64_encode(payload.as_bytes()).trim_end_matches('=').replace('+', "-").replace('/', "_");
        format!("QDT1.{body}.{}", "a".repeat(86))
    }

    #[test]
    fn quota_is_only_a_bounded_video_hint() {
        for (kbps, expected) in [(-1, None), (0, None), (1000, Some(1)), (4000, Some(3)), (8000, Some(6)), (i64::MAX, Some(100))] {
            assert_eq!(ticket_megabits(&ticket(kbps)), expected);
        }
        for invalid in [ticket(8000).replace("QDT1", "QDT2"), ticket(8000) + ".", ticket(8000) + &"x".repeat(1024), "QDT1...".into()] {
            assert_eq!(ticket_megabits(&invalid), None);
        }
    }

    #[tokio::test]
    async fn renewed_ticket_follows_only_the_committed_video_route() {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let mut config = RelayViewerConfig {
            endpoint: RelayEndpoint::parse("tls://127.0.0.1:7443").unwrap(),
            device_id: uuid::Uuid::new_v4(),
            credential: RelayCredential::viewer_ticket(|purpose| async move { Ok(ticket(if purpose == Some("connect") { 8_000 } else { 4_000 })) }),
            trust: RelayTrust::System,
            udp_enabled: true,
            peer_assist: RelayPeerAssistMode::Automatic,
            on_peer_path: Some(Arc::new(move |state| tx.send(state).unwrap())),
        };
        let budget = RelayBudget::observe(&mut config);
        let path = config.on_peer_path.as_ref().unwrap();
        assert_eq!(budget.limit(false), None);
        config.credential.authorize(&mut RelayMessage::new(RelayOp::Connect)).await.unwrap();
        assert_eq!(budget.limit(true), Some(6));
        path(RelayPeerPathState::Direct(RelayCandidateKind::Srflx));
        assert_eq!(budget.limit(true), None);
        assert_eq!(budget.limit(false), Some(6));
        config.credential.authorize(&mut RelayMessage::new(RelayOp::Datagram)).await.unwrap();
        assert_eq!(budget.limit(true), None);
        path(RelayPeerPathState::Relay);
        assert_eq!(budget.limit(true), Some(3));
        assert!(matches!(rx.try_recv(), Ok(RelayPeerPathState::Direct(_))));
        assert_eq!(rx.try_recv(), Ok(RelayPeerPathState::Relay));
    }
}
