//! A node selection belongs to one account connection or active ID session. Resolve it
//! on the signed-in account helper while the previous picture remains live.
//! UI code gets labels and opaque keys, never a transport or credentials.
use crate::{
    account::{AccountBridge, AccountDevice, AccountRelayRoute, AccountRoute, AccountTarget, DeviceId, RoutePlan, SessionId},
    outbound_proxy::{self, Scope},
    relay::{RelayEndpoint, RelayTrust},
    reliability::{Attempt, AttemptProgress},
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    sync::{Arc, Mutex, Weak},
};
use uuid::Uuid;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Charge {
    Standard,
    Owned,
    Platform,
    Mutual(u64),
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Choice {
    pub key: String,
    pub name: String,
    pub region: String,
    pub charge: Charge,
    pub favorite: bool,
    pub preferred_region: bool,
    pub current: bool,
}
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Phase {
    #[default]
    Idle,
    Loading,
    Ready,
    Preparing,
    Switching,
    Failed,
}
#[derive(Default, Clone)]
pub struct Menu {
    pub phase: Phase,
    pub options: Vec<Choice>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Node {
    id: String,
    name: String,
    #[serde(default)]
    region: String,
    #[serde(default)]
    exchange: bool,
    billing: Option<String>,
    available: Option<String>,
    #[serde(default)]
    favorite: bool,
    #[serde(default)]
    preferred_region: bool,
}

fn valid_id(id: &str) -> bool {
    (2..=16).contains(&id.len()) && id.starts_with('r') && id.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
}
fn clean(text: &str) -> bool {
    text.len() <= 512 && !text.chars().any(|c| c.is_control() || matches!(c,'\u{2028}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
}

fn choices(value: Value, current: &str, exchange: bool) -> Option<Vec<Choice>> {
    let list = value.get("nodes")?.as_array()?;
    if list.len() > 64 {
        return None;
    }
    let mut seen = HashSet::new();
    list.iter()
        .map(|v| {
            let node: Node = serde_json::from_value(v.clone()).ok()?;
            if !valid_id(&node.id) || !seen.insert(node.id.clone()) || !clean(&node.name) || !clean(&node.region) || node.exchange && !exchange {
                return None;
            }
            let charge = match (node.exchange, node.billing.as_deref(), node.available.as_deref()) {
                (false, None, None) => Charge::Standard,
                (true, Some("owned"), None) => Charge::Owned,
                (true, Some("platform"), None) => Charge::Platform,
                (true, Some("mutual"), Some(available)) => Charge::Mutual(u64::try_from(available.parse::<i64>().ok()?).ok()?),
                _ => return None,
            };
            let key = if node.exchange { format!("exchange/{}", node.id) } else { node.id };
            Some(Choice {
                current: key == current,
                key,
                name: node.name,
                region: node.region,
                charge,
                favorite: node.favorite,
                preferred_region: node.preferred_region,
            })
        })
        .collect()
}

/// Consumed by the next dial only. No Clone, Serialize or Debug.
pub struct Selection {
    session: Option<SessionId>,
    target: AccountDevice,
    route: AccountRelayRoute,
}

impl Selection {
    pub(crate) fn session_bound(&self) -> bool {
        self.session.is_some()
    }

    pub fn into_plan(self) -> RoutePlan {
        let routes = vec![AccountRoute::Relay(self.route)];
        if let Some(session) = self.session {
            let AccountDevice { nid, name, platform, .. } = self.target;
            RoutePlan::Code { session, target: AccountTarget { nid, name, platform }, routes }
        } else {
            RoutePlan::Account { target: self.target, routes }
        }
    }
    fn parse(value: Value, uuid: Uuid, nid: DeviceId, choice: &Choice, expected: Option<&SessionId>) -> Option<Self> {
        if !value["nextStage"].is_null() || expected.is_none() && !value["session"].is_null() {
            return None;
        }
        // AccountTarget intentionally omits a UUID on ordinary code offers.
        // A handoff, however, must bind the target and route to the same peer.
        if expected.is_some() && (value["idSwitch"] != true || value["target"]["uuid"] != json!(uuid)) {
            return None;
        }
        let (target, mut routes) = match serde_json::from_value::<RoutePlan>(value).ok()? {
            RoutePlan::Account { target, routes } if expected.is_none() => (target, routes),
            RoutePlan::Code { session, target, routes } if Some(&session) == expected => {
                (AccountDevice { uuid, nid: target.nid, name: target.name, platform: target.platform }, routes)
            }
            _ => return None,
        };
        if target.uuid != uuid || target.nid != nid || routes.len() != 1 {
            return None;
        }
        let AccountRoute::Relay(route) = routes.pop()? else { return None };
        let id = choice.key.strip_prefix("exchange/").unwrap_or(&choice.key);
        if route.device_id != uuid || route.node != id || route.selected_node.as_deref() != Some(id) || route.traffic.is_some() {
            return None;
        }
        RelayEndpoint::parse(&route.endpoint).ok()?;
        RelayTrust::from_fingerprint(route.cert_sha256.as_deref()).ok()?;
        match (&route.owned, &route.exchange, choice.charge) {
            (None, None, Charge::Standard) => {}
            (Some(own), None, Charge::Owned) if own.generation > 0 && !own.boot.is_empty() => {}
            (None, Some(hint), Charge::Platform | Charge::Mutual(_))
                if hint.manual
                    && hint.valid()
                    && hint.session.as_ref() == expected
                    && hint.platform == matches!(choice.charge, Charge::Platform)
                    && route.relay_attempt.as_ref().is_some_and(|v| (16..=64).contains(&v.len())) => {}
            _ => return None,
        }
        Some(Self { session: expected.cloned(), target, route })
    }
}

struct Target {
    session: Option<SessionId>,
    uuid: Uuid,
    nid: DeviceId,
    current: String,
    bridge: Arc<dyn AccountBridge>,
    exchange: bool,
    valid: Box<dyn Fn() -> bool + Send + Sync>,
    progress: Weak<AttemptProgress>,
    runtime: tokio::runtime::Handle,
}
impl Target {
    fn active(&self) -> Option<Arc<AttemptProgress>> {
        let p = self.progress.upgrade()?;
        (p.hello.get().is_some() && p.end.get().is_none() && (self.valid)()).then_some(p)
    }
    fn permits_exchange(&self) -> bool {
        self.exchange && !outbound_proxy::required(Scope::Relay)
    }
}
#[derive(Default)]
struct State {
    menu: Menu,
    epoch: u64,
}
/// The owner can cancel up to the instant the supervisor commits the
/// handoff. A response from a previous login or a hidden window cannot
/// tear down an attended connection.
pub(crate) struct Prepared {
    selection: Selection,
    target: Arc<Target>,
    owner: Weak<Mutex<State>>,
    epoch: u64,
}
impl Prepared {
    pub(crate) fn claim(self, idle: bool) -> Option<Selection> {
        let owner = self.owner.upgrade()?;
        let active = !idle
            && self.target.active().is_some()
            && (self.selection.route.owned.is_none() && self.selection.route.exchange.is_none() || self.target.permits_exchange());
        let mut state = owner.lock().ok()?;
        if state.epoch != self.epoch {
            return None;
        }
        state.menu.phase = if active { Phase::Switching } else { Phase::Failed };
        active.then_some(self.selection)
    }
}
#[derive(Clone)]
pub struct Picker {
    target: Arc<Target>,
    state: Arc<Mutex<State>>,
}

impl Attempt {
    pub fn relay_picker(
        &self,
        bridge: Arc<dyn AccountBridge>,
        nid: DeviceId,
        route: &AccountRelayRoute,
        exchange: bool,
        valid: impl Fn() -> bool + Send + Sync + 'static,
    ) -> Option<Picker> {
        self.relay_picker_for_session(bridge, nid, route, exchange, valid, None)
    }

    pub fn relay_picker_for_session(
        &self,
        bridge: Arc<dyn AccountBridge>,
        nid: DeviceId,
        route: &AccountRelayRoute,
        exchange: bool,
        valid: impl Fn() -> bool + Send + Sync + 'static,
        session: Option<SessionId>,
    ) -> Option<Picker> {
        if !self.progress.switchable
            || route.device_id.is_nil()
            || !valid_id(&route.node)
            || route.exchange.as_ref().is_some_and(|e| e.session != session)
            || route.traffic.is_some()
        {
            return None;
        }
        let current = if route.exchange.is_some() || route.owned.is_some() { format!("exchange/{}", route.node) } else { route.node.clone() };
        Some(Picker {
            target: Arc::new(Target {
                session,
                uuid: route.device_id,
                nid,
                current,
                bridge,
                exchange,
                valid: Box::new(valid),
                progress: Arc::downgrade(&self.progress),
                runtime: tokio::runtime::Handle::try_current().ok()?,
            }),
            state: Default::default(),
        })
    }
}

impl Picker {
    /// Unlike the live menu, this survives the old transport's shutdown and
    /// allows its owner to transfer an ID lease only after a committed switch.
    pub fn switching(&self) -> bool {
        self.state.lock().is_ok_and(|s| s.menu.phase == Phase::Switching)
    }

    pub fn phase(&self) -> Option<Phase> {
        self.target.active()?;
        Some(self.state.lock().ok()?.menu.phase)
    }

    pub fn menu(&self) -> Option<Menu> {
        self.target.active()?;
        Some(self.state.lock().ok()?.menu.clone())
    }

    pub fn refresh(&self) -> bool {
        self.begin(None)
    }
    pub fn select(&self, key: &str) -> bool {
        self.begin(Some(key))
    }
    pub fn cancel(&self) -> bool {
        let Ok(mut state) = self.state.lock() else { return false };
        if !matches!(state.menu.phase, Phase::Loading | Phase::Preparing) {
            return false;
        }
        state.epoch = state.epoch.wrapping_add(1);
        state.menu.phase = if state.menu.options.is_empty() { Phase::Idle } else { Phase::Ready };
        true
    }

    fn begin(&self, key: Option<&str>) -> bool {
        if self.target.active().is_none() {
            return false;
        }
        let Ok(mut state) = self.state.lock() else { return false };
        if !matches!(state.menu.phase, Phase::Idle | Phase::Ready | Phase::Failed) {
            return false;
        }
        let choice = if let Some(key) = key {
            let Some(c) = state.menu.options.iter().find(|c| c.key == key && !c.current).cloned() else { return false };
            if !matches!(c.charge, Charge::Standard) && !self.target.permits_exchange() {
                return false;
            }
            state.menu.phase = Phase::Preparing;
            Some(c)
        } else {
            state.menu.phase = Phase::Loading;
            None
        };
        state.epoch = state.epoch.wrapping_add(1);
        let epoch = state.epoch;
        let owner = Arc::downgrade(&self.state);
        let target = self.target.clone();
        self.target.runtime.spawn_blocking(move || {
            let Some(owner) = owner.upgrade() else { return };
            if target.active().is_none() || owner.lock().map_or(true, |s| s.epoch != epoch) {
                return;
            }
            let (op, mut params) = if let Some(c) = &choice {
                let exchange = c.charge != Charge::Standard;
                ("relay.switch", json!({"uuid":target.uuid,"node":c.key.strip_prefix("exchange/").unwrap_or(&c.key),"exchange":exchange}))
            } else {
                ("relay.nodes", json!({"uuid":target.uuid,"exchange":target.permits_exchange()}))
            };
            if let Some(session) = &target.session {
                params["session"] = json!(session);
            }
            let reply = target.bridge.request(op, params).ok();
            let Some(progress) = target.active() else { return };
            let Ok(mut state) = owner.lock() else { return };
            if epoch != state.epoch {
                return;
            }
            state.menu.phase = Phase::Failed;
            if let Some(c) = choice {
                if c.charge != Charge::Standard && !target.permits_exchange() {
                    return;
                }
                if let Some(selection) = reply.and_then(|v| Selection::parse(v, target.uuid, target.nid, &c, target.session.as_ref()))
                    && let Ok(mut next) = progress.next.lock()
                {
                    *next = Some(Prepared { selection, target, owner: Arc::downgrade(&owner), epoch });
                    state.menu.phase = Phase::Preparing;
                    progress.chosen.notify_one();
                }
            } else if let Some(options) = reply.and_then(|v| choices(v, &target.current, target.permits_exchange())) {
                state.menu.options = options;
                state.menu.phase = Phase::Ready;
            }
        });
        true
    }
}

#[cfg(test)]
mod tests;
