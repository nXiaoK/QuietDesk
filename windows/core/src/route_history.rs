use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::account::AccountRoute;
use crate::error::DeskError;
use crate::viewer::ViewerEnd;
use serde::Serialize;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Reason {
    ConfiguredOrder,
    ControlRoundTrip,
    ConnectionTime,
    Capacity,
    Offline,
    ConnectionFailed,
    Interrupted,
    OldPeer,
}

impl Reason {
    pub fn label(self) -> &'static str {
        match self {
            Self::ConfiguredOrder => "配置顺序",
            Self::ControlRoundTrip => "已测会话往返延迟",
            Self::ConnectionTime => "已测建连耗时",
            Self::Capacity => "其他线路容量已满",
            Self::Offline => "目标在其他中继离线",
            Self::ConnectionFailed => "其他线路连接失败",
            Self::Interrupted => "其他线路会话断开",
            Self::OldPeer => "其他线路未返回账号握手",
        }
    }

    pub fn failed(error: &DeskError) -> Self {
        match error {
            DeskError::RelayCapacity(_) => Self::Capacity,
            DeskError::RelayOffline(_) => Self::Offline,
            _ => Self::ConnectionFailed,
        }
    }
}

#[derive(Default)]
struct Observation {
    connected: Option<(Instant, Duration)>,
    round_trip: Option<(Instant, f64)>,
    failed: Option<(Instant, Reason)>,
}

pub type RoundTripObserver = Arc<dyn Fn(f64) + Send + Sync>;

pub struct History<K>(Arc<Mutex<Vec<(K, Observation)>>>);

impl<K> Clone for History<K> {
    fn clone(&self) -> Self {
        Self(self.0.clone())
    }
}

impl<K> Default for History<K> {
    fn default() -> Self {
        Self(Arc::default())
    }
}

const SAMPLE_AGE: Duration = Duration::from_secs(300);
const FAILURE_COOLDOWN: Duration = Duration::from_secs(30);

impl<K: Clone + PartialEq> History<K> {
    fn record(&self, key: &K, apply: impl FnOnce(&mut Observation)) {
        let mut history = self.0.lock().unwrap();
        let mut entry = history
            .iter()
            .position(|(candidate, _)| candidate == key)
            .map(|index| history.remove(index))
            .unwrap_or_else(|| (key.clone(), Observation::default()));
        apply(&mut entry.1);
        history.push(entry);
        if history.len() > 32 {
            history.remove(0);
        }
    }

    pub fn connected(&self, key: &K, elapsed: Duration) {
        self.record(key, |value| {
            value.failed = None;
            value.connected = Some((Instant::now(), elapsed));
        });
    }

    pub fn failed(&self, key: &K, reason: Reason) {
        self.record(key, |value| value.failed = Some((Instant::now(), reason)));
    }

    /// Rank endpoints inside each transport group in the order supplied by the account kernel.
    pub fn ranked_account_routes(
        &self,
        routes: &[AccountRoute],
        mut require_proxy: bool,
        is_proxied: impl Fn(&AccountRoute) -> bool,
        key: impl Fn(&AccountRoute) -> K,
    ) -> Vec<(K, Reason)> {
        let mut ranked = Vec::with_capacity(routes.len());
        let groups = routes.chunk_by(|left, right| match (left, right) {
            (AccountRoute::Lan { .. }, AccountRoute::Lan { .. }) | (AccountRoute::PublicDirect { .. }, AccountRoute::PublicDirect { .. }) => true,
            (AccountRoute::Relay(left), AccountRoute::Relay(right)) => {
                left.owned.is_some() == right.owned.is_some() && left.billing_class() == right.billing_class()
            }
            _ => false,
        });
        for group in groups {
            let proxied = is_proxied(&group[0]);
            if require_proxy && !proxied {
                continue;
            }
            require_proxy = proxied;
            ranked.extend(self.ranked(group.iter().map(&key)));
        }
        ranked
    }

    pub fn ranked(&self, candidates: impl IntoIterator<Item = K>) -> Vec<(K, Reason)> {
        let history = self.0.lock().unwrap();
        let mut scores: Vec<_> = candidates
            .into_iter()
            .map(|key| {
                let observed = history.iter().find(|(candidate, _)| *candidate == key).map(|(_, value)| value);
                let failed = observed.and_then(|value| value.failed).filter(|(at, _)| at.elapsed() < FAILURE_COOLDOWN);
                let rtt = observed.and_then(|value| value.round_trip).filter(|(at, _)| at.elapsed() < SAMPLE_AGE);
                let setup = observed.and_then(|value| value.connected).filter(|(at, _)| at.elapsed() < SAMPLE_AGE);
                let (kind, score, reason) = if let Some((_, millis)) = rtt {
                    (0, millis, Reason::ControlRoundTrip)
                } else if let Some((_, duration)) = setup {
                    (1, duration.as_secs_f64() * 1000.0, Reason::ConnectionTime)
                } else {
                    (2, 0.0, Reason::ConfiguredOrder)
                };
                (key, failed, kind, score, reason)
            })
            .collect();
        scores.sort_by(|a, b| a.2.cmp(&b.2).then_with(|| a.3.total_cmp(&b.3)));
        let mut earlier_failure = None;
        let single = scores.len() == 1;
        let mut ranked: Vec<_> = scores
            .into_iter()
            .map(|(key, failed, _, _, reason)| {
                let selection = if single { Reason::ConfiguredOrder } else { earlier_failure.unwrap_or(reason) };
                if let Some((_, reason)) = failed {
                    earlier_failure = Some(reason);
                }
                (key, selection, failed.is_some())
            })
            .collect();
        ranked.sort_by_key(|(_, _, failed)| *failed);
        ranked.into_iter().map(|(key, reason, _)| (key, reason)).collect()
    }

    pub fn observe(&self, key: K) -> RoundTripObserver
    where
        K: Send + Sync + 'static,
    {
        let history = self.clone();
        Arc::new(move |ms| {
            if ms.is_finite() && ms >= 0.0 {
                history.record(&key, |value| {
                    let smoothed = value.round_trip.filter(|(at, _)| at.elapsed() < SAMPLE_AGE).map_or(ms, |(_, last)| 0.8 * last + 0.2 * ms);
                    value.round_trip = Some((Instant::now(), smoothed));
                });
            }
        })
    }

    pub fn ended(&self, key: &K, end: &ViewerEnd) {
        if end.retryable && !end.host_ended && !end.local_stop {
            self.failed(key, Reason::Interrupted);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_measured_relay_keeps_its_place_behind_new_lan_routes() {
        let ip = std::net::Ipv4Addr::LOCALHOST.into();
        let lan_a = AccountRoute::Lan { host: ip, port: 1 };
        let lan_b = AccountRoute::Lan { host: ip, port: 2 };
        let relay = AccountRoute::Relay(crate::account::AccountRelayRoute {
            traffic: None,
            owned: None,
            selected_node: None,
            exchange: None,
            relay_attempt: None,
            mux1: false,
            node: "r1".into(),
            endpoint: "tls://127.0.0.1:7443".into(),
            cert_sha256: None,
            device_id: uuid::Uuid::nil(),
            udp: Some(true),
        });
        let history = History::default();
        history.connected(&relay, Duration::from_millis(1));
        history.connected(&lan_b, Duration::from_millis(5));
        let plan = [lan_a.clone(), lan_b.clone(), relay.clone()];
        let ranked = |proxy_required| {
            history
                .ranked_account_routes(&plan, proxy_required, |route| matches!(route, AccountRoute::Lan { .. }) && proxy_required, Clone::clone)
                .into_iter()
                .map(|(route, _)| route)
                .collect::<Vec<_>>()
        };
        assert_eq!(ranked(false), [lan_b.clone(), lan_a.clone(), relay]);
        assert_eq!(ranked(true), [lan_b, lan_a]);
    }
}
