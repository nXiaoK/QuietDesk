//! Account-managed shared relays. The Go helper owns both the TLS and UDP
//! paths, verifies the target and receipts and renews one capped segment at a
//! time. Native applications keep authenticating the desktop on loopback.
mod hosts;
pub use hosts::AdditionalRelayHosts;

use crate::account::{AccountBridge, AccountRelayRoute, SessionId};
use crate::error::{DeskError, Result};
use crate::outbound_proxy::{self, Scope};
use serde::Deserialize;
use serde_json::json;
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::{Arc, Mutex};
use uuid::Uuid;

#[derive(Clone, Debug, Eq, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedRelayHint {
    pub session: Option<SessionId>,
    pub name: String,
    pub platform: bool,
    pub manual: bool,
    pub quality_first: bool,
    pub available: String,
    #[serde(rename = "viewerRTT")]
    pub viewer_rtt: u64,
    #[serde(rename = "hostRTT")]
    pub host_rtt: u64,
}

impl SharedRelayHint {
    pub fn valid(&self) -> bool {
        !self.name.is_empty()
            && self.name.chars().count() <= 64
            && !self.name.chars().any(char::is_control)
            && (1..=15_000_000).contains(&self.viewer_rtt)
            && (1..=15_000_000).contains(&self.host_rtt)
            && self.available.parse::<i64>().is_ok_and(|v| v >= 0)
    }

    pub fn label(&self) -> String {
        let mode = if self.manual {
            "手动选择"
        } else if self.quality_first {
            "质量优先"
        } else {
            "自有优先"
        };
        let price = if self.platform { "平台日配额" } else { "互助流量 1∶1" };
        let mut label = format!("{} · {price} · {mode} · 双端延迟 {} / {} ms", self.name, (self.viewer_rtt / 1000).max(1), (self.host_rtt / 1000).max(1));
        if !self.platform {
            label.push_str(&format!(" · 连接时可用 {} B", self.available));
        }
        label
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Started {
    handle: String,
    local_port: u16,
    udp: bool,
    #[serde(default)]
    last_budget: Option<bool>,
}

/// The helper counts acknowledged receipt payload only. The estimated
/// balance includes the unspent reservation. It is not a settlement record.
#[derive(Clone, Copy, Debug, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RelayUsage {
    pub platform: bool,
    pub used: u64,
    pub reserved: u64,
    pub remaining: Option<u64>,
    pub last_budget: bool,
}
impl RelayUsage {
    /// Decode stringified counters from a local helper, including live assistance.
    pub fn parse(state: &serde_json::Value, platform: bool) -> Option<Self> {
        let bytes = |value: &serde_json::Value| value.as_str()?.parse::<i64>().ok()?.try_into().ok();
        if state["platform"].as_bool()? != platform {
            return None;
        }
        let used = bytes(&state["used"])?;
        let reserved = bytes(&state["reserved"])?;
        let remaining = match state.get("remaining") {
            None => None,
            Some(v) => Some(bytes(v).filter(|r| *r >= reserved)?),
        };
        Some(Self { platform, used, reserved, remaining, last_budget: state["lastBudget"].as_bool()? })
    }
}

pub struct SharedRelay {
    platform: bool,
    bridge: Arc<dyn AccountBridge>,
    started: Started,
    assist: Arc<Mutex<bool>>,
}

/// Scoped to the local helper's single-use tunnel handle. A failed or
/// unsupported assist request must leave the authenticated relay in place.
pub struct ExchangePeer {
    bridge: Arc<dyn AccountBridge>,
    handle: String,
    assist: Arc<Mutex<bool>>,
}

fn peer_allowed() -> bool {
    !outbound_proxy::required(Scope::Direct) && !outbound_proxy::required(Scope::Relay)
}

impl ExchangePeer {
    /// Called only after the desktop DTLS path passes bilateral authentication.
    pub fn authorize(&self, secret: [u8; 32]) {
        let (bridge, handle, assist) = (self.bridge.clone(), self.handle.clone(), self.assist.clone());
        tokio::task::spawn_blocking(move || {
            let mut active = assist.lock().unwrap();
            if peer_allowed() {
                let params = json!({"handle":handle,"enabled":true,"automatic":true,"datagram":crate::relay::base64_encode(&secret)});
                *active = true;
                let _ = bridge.request("relay.exchange.assist", params);
            }
        });
    }
}

impl SharedRelay {
    /// Bind the one-use attempt to the same account or ID session that issued it.
    pub async fn open(bridge: Arc<dyn AccountBridge>, route: &AccountRelayRoute, peer: Uuid, session: Option<&SessionId>) -> Result<Self> {
        let invalid = || DeskError::Network("共享线路不可用，请刷新线路或改用其他节点".into());
        let Some(attempt) = route.relay_attempt.as_deref() else { return Err(invalid()) };
        if route.exchange.as_deref().and_then(|h| h.session.as_ref()) != session
            || peer != route.device_id
            || route.selected_node.as_ref() != Some(&route.node)
            || !route.exchange.as_deref().is_some_and(SharedRelayHint::valid)
            || !(16..=64).contains(&attempt.len())
            || outbound_proxy::required(Scope::Relay)
        {
            return Err(invalid());
        }
        let platform = route.exchange.as_ref().is_some_and(|h| h.platform);
        let mut request = json!({"uuid":peer,"node":route.node,"attempt":attempt,"session":session});
        if let Some(quote) = &route.traffic {
            if !quote.approved() || session.is_some() {
                return Err(invalid());
            }
            request["traffic"] = json!(quote.grant);
        }
        // Build the owner inside the blocking task. Cancellation of the
        // caller then drops any late success and closes its lease as well.
        tokio::task::spawn_blocking(move || {
            let reply = bridge.request("relay.exchange.start", request).map_err(|e| DeskError::Network(e.message))?;
            let started: Started = serde_json::from_value(reply).map_err(|_| invalid())?;
            let relay = Self { platform, bridge, started, assist: Arc::default() };
            if relay.started.local_port == 0 || !(16..=64).contains(&relay.started.handle.len()) || outbound_proxy::required(Scope::Relay) {
                return Err(invalid());
            }
            Ok(relay)
        })
        .await
        .map_err(|_| DeskError::platform("共享节点连接任务已结束"))?
    }

    /// Only poll the owning helper. There is no network request, new ticket
    /// or reservation. Dropping the session drops the observer too, including
    /// its ability to notify if a blocking call eventually completes.
    async fn last_budget(&self) -> bool {
        if self.started.last_budget == Some(true) {
            return true;
        }
        self.status().await.is_some_and(|s| s["lastBudget"] == true)
    }

    async fn status(&self) -> Option<serde_json::Value> {
        let bridge = self.bridge.clone();
        let params = json!({"handle": self.started.handle});
        let assist = self.assist.clone();
        tokio::task::spawn_blocking(move || {
            // The application can enable a mandatory proxy while a desktop is open.
            if !peer_allowed() {
                let mut active = assist.lock().unwrap();
                if *active && bridge.request("relay.exchange.assist", json!({"handle": params["handle"], "enabled":false})).is_ok() {
                    *active = false;
                }
            }
            bridge.request("relay.exchange.status", params).ok()
        })
        .await
        .ok()
        .flatten()
    }

    /// Keep sampling after the one-time last-segment warning. Race the entire
    /// monitor against the session so even a late helper reply is harmless.
    pub async fn with_usage<T>(link: Option<&Self>, session: impl Future<Output = T>, mut publish: impl FnMut(Option<RelayUsage>, bool)) -> T {
        let Some(link) = link.filter(|v| v.started.last_budget.is_some()) else { return session.await };
        let monitor = async {
            let mut warned = link.started.last_budget == Some(true);
            if warned {
                publish(None, true);
            }
            loop {
                let state = link.status().await;
                let notify = !warned && state.as_ref().is_some_and(|s| s["lastBudget"] == true);
                warned |= notify;
                publish(state.as_ref().and_then(|s| RelayUsage::parse(s, link.platform)), notify);
                tokio::time::sleep(std::time::Duration::from_secs(1)).await;
            }
        };
        tokio::select! {
            biased;
            result=session=>result,
            ()=monitor=>unreachable!(),
        }
    }

    pub async fn with_budget_warning<T>(link: Option<&Self>, session: impl Future<Output = T>, notify: impl FnOnce()) -> T {
        let Some(link) = link.filter(|v| v.started.last_budget.is_some()) else { return session.await };
        tokio::pin!(session);
        let watch = async {
            while !link.last_budget().await {
                tokio::time::sleep(std::time::Duration::from_secs(1)).await;
            }
        };
        tokio::select! {
            biased;
            result = &mut session => return result,
            () = watch => notify(),
        }
        session.await
    }

    pub fn peer(&self) -> Option<ExchangePeer> {
        (self.udp() && peer_allowed()).then(|| ExchangePeer { bridge: self.bridge.clone(), handle: self.started.handle.clone(), assist: self.assist.clone() })
    }

    pub fn endpoint(&self) -> SocketAddr {
        (Ipv4Addr::LOCALHOST, self.started.local_port).into()
    }
    pub fn udp(&self) -> bool {
        self.started.udp
    }
}

impl Drop for SharedRelay {
    fn drop(&mut self) {
        let bridge = self.bridge.clone();
        let handle = std::mem::take(&mut self.started.handle);
        if !handle.is_empty() {
            let _ = std::thread::Builder::new().name("quietdesk-shared-relay-close".into()).spawn(move || {
                let _ = bridge.request("relay.exchange.stop", json!({"handle":handle}));
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::account::{AccountBridgeError, AccountRoute};
    use crate::route_history::History;
    use serde_json::Value;
    use std::sync::mpsc;
    use std::time::Duration;

    struct Fixture {
        events: mpsc::Sender<&'static str>,
        delay: bool,
        port: u16,
    }
    impl AccountBridge for Fixture {
        fn request(&self, op: &str, params: Value) -> std::result::Result<Value, AccountBridgeError> {
            match op {
                "relay.exchange.start" => {
                    assert_eq!(params["node"], "rfixture");
                    assert_eq!(params["attempt"], "short-lived-attempt");
                    self.events.send("opened").unwrap();
                    if self.delay {
                        std::thread::sleep(Duration::from_millis(120));
                    }
                    Ok(json!({"localPort":self.port,"handle":"one-disposable-link","udp":true}))
                }
                "relay.exchange.assist" => {
                    assert_eq!(params["handle"], "one-disposable-link");
                    assert!(params["enabled"] == true && params["automatic"] == true);
                    assert!(params["datagram"] == crate::relay::base64_encode(&[3; 32]));
                    self.events.send("authorized").unwrap();
                    Ok(json!({"ok":true}))
                }
                "relay.exchange.status" => {
                    assert_eq!(params, json!({"handle":"one-disposable-link"}));
                    self.events.send("observed").unwrap();
                    Ok(json!({"lastBudget":true,"used":"9007199254740993","platform":false,"reserved":"90","remaining":"150"}))
                }
                "relay.exchange.stop" => {
                    assert_eq!(params, json!({"handle":"one-disposable-link"}));
                    self.events.send("closed").unwrap();
                    Ok(json!({"ok":true}))
                }
                _ => panic!("unexpected operation"),
            }
        }
    }

    fn route() -> AccountRelayRoute {
        serde_json::from_value(json!({
            "node":"rfixture","endpoint":"tls://relay.invalid:7443","deviceID":Uuid::new_v4(),
            "selectedNode":"rfixture","relayAttempt":"short-lived-attempt",
            "exchange":{"name":"fixture","platform":false,"manual":false,"qualityFirst":false,
            "available":"9007199254740993","viewerRTT":8000,"hostRTT":12000}
        }))
        .unwrap()
    }

    #[test]
    fn plan_metadata_is_transient_and_cannot_jump_preference_groups() {
        let r = route();
        let label = r.exchange.as_ref().unwrap().label();
        assert!(label.contains("9007199254740993 B") && label.contains("8 / 12 ms") && label.contains("1∶1"));
        let mut free = r.clone();
        free.exchange = None;
        free.selected_node = None;
        free.relay_attempt = None;
        let export = serde_json::to_value(&r).unwrap();
        assert!(export.get("exchange").is_none() && export.get("relayAttempt").is_none() && export.get("selectedNode").is_none());
        assert_ne!(free, r);
        let paid = AccountRoute::Relay(r);
        let local = AccountRoute::Relay(free);
        let h = History::default();
        h.connected(&paid, Duration::from_millis(1));
        let plan = [local.clone(), paid.clone()];
        let ranked = h.ranked_account_routes(&plan, false, |_| false, Clone::clone);
        assert_eq!(ranked[0].0, local);
        assert_eq!(ranked[1].0, paid);
    }

    #[test]
    fn usage_keeps_payload_exact_and_checks_authorized_budget_type() {
        let mut data = json!({"used":"9007199254740993","reserved":"90","lastBudget":false,"platform":true});
        assert!(RelayUsage::parse(&data, false).is_none());
        let unlimited = RelayUsage::parse(&data, true).unwrap();
        assert_eq!((unlimited.used, unlimited.remaining), (9007199254740993, None));
        for bad in [json!(40), json!("89"), json!("-1000"), json!("18446744073709551615")] {
            data["remaining"] = bad;
            assert!(RelayUsage::parse(&data, true).is_none());
        }
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn assist_requires_udp_and_an_authenticated_callback_on_the_same_tunnel() {
        let (tx, rx) = mpsc::channel();
        let r = route();
        let mut relay = SharedRelay::open(Arc::new(Fixture { events: tx, delay: false, port: 61000 }), &r, r.device_id, None).await.unwrap();
        assert_eq!(rx.try_recv().unwrap(), "opened");
        relay.started.udp = false;
        assert!(relay.peer().is_none());
        relay.started.udp = true;
        let peer = relay.peer().unwrap();
        assert!(rx.try_recv().is_err());
        peer.authorize([3; 32]);
        assert_eq!(rx.recv_timeout(Duration::from_secs(2)).unwrap(), "authorized");
        drop(relay);
        assert_eq!(rx.recv_timeout(Duration::from_secs(2)).unwrap(), "closed");
    }

    #[tokio::test]
    async fn usage_follows_renewals_after_warning_and_stops_with_the_session() {
        let (tx, rx) = mpsc::channel();
        let r = route();
        let mut active = SharedRelay::open(Arc::new(Fixture { events: tx, delay: false, port: 61000 }), &r, r.device_id, None).await.unwrap();
        active.started.last_budget = Some(true);
        let mut samples = Vec::new();
        let (signal, mut received) = tokio::sync::mpsc::unbounded_channel();
        let session = async {
            for _ in 0..3 {
                received.recv().await.unwrap();
            }
        };
        tokio::time::timeout(
            Duration::from_secs(4),
            SharedRelay::with_usage(Some(&active), session, |usage, notify| {
                samples.push((usage, notify));
                signal.send(()).unwrap();
            }),
        )
        .await
        .unwrap();
        assert_eq!(samples[0], (None, true));
        assert_eq!(samples[1], (Some(RelayUsage { used: 9007199254740993, reserved: 90, remaining: Some(150), platform: false, last_budget: true }), false));
        assert_eq!(samples[1], samples[2]);
        SharedRelay::with_usage(Some(&active), std::future::ready(()), |_, _| panic!("retired sample")).await;
        assert_eq!(rx.try_iter().collect::<Vec<_>>(), ["opened", "observed", "observed"]);
        drop(active);
        assert_eq!(rx.recv_timeout(Duration::from_secs(2)).unwrap(), "closed");
    }

    #[tokio::test]
    async fn budget_warning_cannot_outlive_or_replace_the_session() {
        let (tx, rx) = mpsc::channel();
        let fixture = Arc::new(Fixture { events: tx, delay: false, port: 61000 });
        let r = route();
        let mut active = SharedRelay::open(fixture, &r, r.device_id, None).await.unwrap();
        SharedRelay::with_budget_warning(Some(&active), tokio::task::yield_now(), || panic!("legacy helper alert")).await;
        active.started.last_budget = Some(false);
        let (notify, received) = tokio::sync::oneshot::channel();
        let result = tokio::time::timeout(
            Duration::from_secs(3),
            SharedRelay::with_budget_warning(
                Some(&active),
                async {
                    received.await.unwrap();
                    42
                },
                || notify.send(()).unwrap(),
            ),
        )
        .await
        .unwrap();
        assert_eq!(result, 42);
        active.started.last_budget = Some(true);
        let mut notified = false;
        SharedRelay::with_budget_warning(Some(&active), tokio::task::yield_now(), || notified = true).await;
        assert!(notified);
        SharedRelay::with_budget_warning(Some(&active), std::future::ready(()), || panic!("retired alert")).await;
        SharedRelay::with_budget_warning(None, std::future::ready(()), || panic!("unmetered alert")).await;
        assert_eq!(rx.try_iter().collect::<Vec<_>>(), ["opened", "observed"]);
        drop(active);
        assert_eq!(rx.recv_timeout(Duration::from_secs(2)).unwrap(), "closed");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn open_cancel_and_invalid_reply_release_once() {
        for (delay, port) in [(false, 43521), (false, 0), (true, 43521)] {
            let (tx, rx) = mpsc::channel();
            let bridge = Arc::new(Fixture { events: tx, delay, port });
            let r = route();
            let task = tokio::spawn(async move { SharedRelay::open(bridge, &r, r.device_id, None).await });
            assert_eq!(rx.recv_timeout(Duration::from_secs(3)).unwrap(), "opened");
            if delay {
                task.abort();
                let _ = task.await;
            } else {
                let result = task.await.unwrap();
                if port == 0 {
                    assert!(result.is_err());
                } else {
                    let relay = result.unwrap();
                    assert_eq!(relay.endpoint(), SocketAddr::from((Ipv4Addr::LOCALHOST, port)));
                    assert!(relay.udp());
                }
            }
            assert_eq!(rx.recv_timeout(Duration::from_secs(3)).unwrap(), "closed");
            assert!(rx.recv_timeout(Duration::from_secs(1)).is_err());
        }
    }

    #[tokio::test]
    async fn rejects_changed_destination_or_unusable_plan_before_reserving() {
        let (tx, rx) = mpsc::channel();
        let b = Arc::new(Fixture { events: tx, delay: false, port: 61000 });
        let mut r = route();
        assert!(SharedRelay::open(b.clone(), &r, Uuid::new_v4(), None).await.is_err());
        let id = SessionId::try_from("s_AAAAAAAAAAAAAAAAAAAAAA".to_string()).unwrap();
        assert!(SharedRelay::open(b.clone(), &r, r.device_id, Some(&id)).await.is_err());
        r.selected_node = None;
        assert!(SharedRelay::open(b.clone(), &r, r.device_id, None).await.is_err());
        r.selected_node = Some(r.node.clone());
        r.exchange.as_mut().unwrap().available = "-1".to_string();
        assert!(SharedRelay::open(b, &r, r.device_id, None).await.is_err());
        assert!(rx.try_recv().is_err());
    }
}
