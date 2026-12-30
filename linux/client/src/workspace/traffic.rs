use super::*;
use quietdesk_workspace_protocol::traffic::{Effect, PlatformRoute, Traffic};
use rpc::{AvailableRelay, RelayCatalog};

fn routes(state: &Value) -> Vec<AvailableRelay> {
    let mut out: Vec<_> = state["exchangeInventory"]["nodes"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|n| {
            let id = n["id"].as_str()?.to_owned();
            if id.len() > 64 || !id.is_ascii() {
                return None;
            }
            Some(AvailableRelay {
                id,
                name: clean(&n["name"]),
                catalog: RelayCatalog::Exchange,
                platform: n["platform"].as_bool()?,
                enabled: n["disabled"] != true,
                region: None,
                state: None,
                registered: None,
                peers: vec![],
            })
        })
        .collect();
    for node in state["platformRelays"].as_array().into_iter().flatten() {
        if let Ok(route) = serde_json::from_value::<PlatformRoute>(node.clone()) {
            let peers = state["devices"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|p| p["self"] != true && p["relayNode"] == route.id)
                .map(|p| clean(&p["name"]))
                .collect();
            out.push(route.local(peers));
        }
    }
    out
}

impl Desk {
    pub fn traffic_view(&mut self) -> rpc::TrafficState {
        if self.account.context.owner.is_none() {
            return Traffic::disconnected();
        }
        let state = &self.account.state;
        let summary = &state["exchangeInventory"];
        let context = self.account.context.clone();
        let en = self.prefs.english();
        let mut view = self.traffic.view(
            summary["updated"].as_i64(),
            now(),
            if en {
                "Relay status unavailable. Refresh to retry."
            } else {
                "节点状态暂不可用，请刷新。"
            },
            move |op, params| context.request(op, params, en),
        );
        view.loading |= self.pending.is_some();
        view.options = routes(state);
        view.proxy =
            quietdesk_core::outbound_proxy::required(quietdesk_core::outbound_proxy::Scope::Relay);
        view.group = summary["group"].as_str().map(String::from);
        view.cached = (|| {
            Some(rpc::QuotaSummary {
                updated: summary["updated"].as_i64()?,
                available: summary["available"].as_str()?.into(),
                held: summary["held"].as_str()?.into(),
                consume: summary["consume"].as_bool()?,
                quality_first: summary["qualityFirst"].as_bool()?,
            })
        })();
        view
    }

    pub fn change_traffic(&mut self, op: rpc::Operation) -> Result<(), Failure> {
        let context = self.account.context.clone();
        let mut scope = json!(context.owner.as_ref().ok_or("stale")?);
        scope["directoryEpoch"] = self.account.state["directoryEpoch"].clone();
        let en = self.prefs.english();
        let effect = self.traffic.apply(
            op,
            &routes(&self.account.state),
            now(),
            en,
            move |method, mut params| {
                if method == "account.checkIn" {
                    params["scope"] = scope;
                }
                context.request(method, params, en)
            },
        )?;
        match effect {
            Effect::Updated => Ok(()),
            Effect::Copy(text) => self.copy(&text),
            Effect::Web(link) => self.submit(("account.webLink", json!(link)), Task::Web),
            Effect::Local(change) => {
                let method = match change.catalog {
                    RelayCatalog::Exchange => "relay.exchange.setEnabled",
                    RelayCatalog::Platform => "account.platformRelay.setEnabled",
                };
                self.submit(
                    (method, json!({"node":change.id,"enabled":change.enabled})),
                    Task::Update,
                )
            }
        }
    }
}

#[test]
fn relay_preferences_use_the_catalog_and_reported_status() {
    let state = json!({"exchangeInventory":{"nodes":[{"id":"r1","name":"One","platform":false,"disabled":true}]},
        "platformRelays":[{"id":"r1","name":"Two","state":"ready","enabled":true}],
        "devices":[{"name":"Home","relayNode":"r1"}]});
    let rows = routes(&state);
    assert_eq!(rows.len(), 2);
    assert!(!rows[0].enabled);
    assert!(rows[1].enabled && rows[1].platform);
    assert_eq!(rows[1].peers, ["Home"]);
}
