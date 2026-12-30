use super::*;
use crate::win::account_ui::Action as AccountAction;
use wire::rpc::{AvailableRelay, LocalRelayChange, QuotaSummary, RelayCatalog, TrafficState};
use wire::traffic::{Effect, Request, Traffic};

fn request(account: Account, owner: Membership, generation: u64, directory_epoch: u64) -> impl Request {
    move |method, mut params| {
        let failed = t("节点请求失败，请刷新后核对权限和节点状态。", "Node request failed. Refresh and check permissions and relay status.");
        let Some(bridge) = account.bound_bridge(generation).filter(|_| account.current_snapshot().and_then(|s| s.membership()).as_ref() == Some(&owner)) else {
            return Err(failed.to_owned());
        };
        if method == "account.checkIn" {
            let mut scope = json!(owner);
            scope["directoryEpoch"] = json!(directory_epoch);
            params["scope"] = scope;
        }
        let result = bridge.request(method, params).map_err(|e| if english() { failed.to_string() } else { e.message });
        account.wake();
        result
    }
}

fn options(state: &Snapshot) -> Vec<AvailableRelay> {
    let mut out = Vec::new();
    if let Some(summary) = &state.exchange_inventory {
        for n in &summary.nodes {
            out.push(AvailableRelay {
                id: n.id.clone(),
                name: n.name.clone(),
                catalog: RelayCatalog::Exchange,
                platform: n.platform,
                enabled: !n.disabled,
                region: None,
                state: None,
                registered: None,
                peers: vec![],
            });
        }
    }
    for node in &state.platform_relays {
        let peers = state.devices.iter().filter(|d| !d.local && d.relay_node.as_ref() == Some(&node.id)).map(|d| d.device.name.clone()).collect();
        out.push(node.local(peers));
    }
    out
}

fn quota(state: &Snapshot) -> Option<QuotaSummary> {
    let s = state.exchange_inventory.as_ref()?;
    Some(QuotaSummary { updated: s.updated, consume: s.consume, quality_first: s.quality_first, available: s.available.clone(), held: s.held.clone() })
}

impl Panels {
    pub(super) fn lines(&mut self, main: &Main) -> TrafficState {
        let Some(account) = main.account.get() else {
            self.traffic = Traffic::default();
            return Traffic::disconnected();
        };
        let Some(state) = account.current_snapshot() else {
            self.traffic = Traffic::default();
            return Traffic::disconnected();
        };
        let live = state.membership();
        if self.owner != live || self.access_context.is_none_or(|c| c.1 != state.helper_generation) {
            self.open(main, Page::Lines);
        }
        let Some(owner) = live.filter(|m| Some(m) == self.owner.as_ref()) else { return Traffic::disconnected() };
        let summary = state.exchange_inventory.as_ref();
        let mut page = self.traffic.view(
            summary.map(|s| s.updated),
            unix_time(),
            t("节点列表暂不可用，请刷新。", "Relay list is unavailable. Refresh to try again."),
            request(account, owner, state.helper_generation, state.directory_epoch),
        );
        page.loading |= main.account_ui.dirty;
        page.proxy = quietdesk_core::outbound_proxy::required(quietdesk_core::outbound_proxy::Scope::Relay);
        page.options = options(&state);
        page.group = summary.map(|s| s.group.clone());
        page.cached = quota(&state);
        page
    }

    pub(super) fn change_lines(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        let account = main.account.get().ok_or("stale")?;
        let state = account.current_snapshot().ok_or("stale")?;
        let owner = state
            .membership()
            .filter(|m| Some(m) == self.owner.as_ref() && self.access_context.is_some_and(|c| c.1 == state.helper_generation))
            .ok_or("stale")?;
        if main.account_ui.dirty && !matches!(operation, Operation::HideDeployment) {
            return Err("busy".into());
        }
        let effect = self.traffic.apply(
            operation,
            &options(&state),
            unix_time(),
            english(),
            request(account.clone(), owner.clone(), state.helper_generation, state.directory_epoch),
        )?;
        match effect {
            Effect::Updated => {}
            Effect::Copy(text) => {
                clipboard::set_text(&text).map_err(|_| Failure::from("failed"))?;
                self.message = Some(t("已复制完整部署命令", "Deployment command copied").into());
            }
            Effect::Web(link) => main.account_ui.begin(account, "account.webLink", json!(link), AccountAction::LineWeb(owner)),
            Effect::Local(value) => {
                let op = match value.catalog {
                    RelayCatalog::Exchange => "relay.exchange.setEnabled",
                    RelayCatalog::Platform => "account.platformRelay.setEnabled",
                };
                main.account_ui.begin(account, op, json!({"node":value.id,"enabled":value.enabled}), AccountAction::Update);
            }
        }
        Ok(())
    }
}

pub(in crate::win::ui) fn verify_lines() -> Result<(), String> {
    let mut state = crate::win::account::verification_snapshot();
    if !options(&state).is_empty() || quota(&state).is_some() {
        return Err("unexpected inventory".into());
    }
    state.exchange_inventory = Some(
        serde_json::from_value(json!({"group":"test","updated":1,"consume":true,"qualityFirst":true,"available":"9007199254740993","held":"24576",
        "nodes":[{"id":"rtest","name":"test","platform":false},{"id":"roff","name":"off","platform":true,"disabled":true}]}))
        .map_err(|_| "invalid test inventory")?,
    );
    state.platform_relays =
        serde_json::from_value(json!([{"id":"rtest","name":"platform","state":"ready","enabled":false}])).map_err(|_| "invalid test platform")?;
    let live = options(&state);
    let accepts = |id: &str, enabled, catalog| {
        let op = Operation::LocalRelay(LocalRelayChange { id: id.into(), enabled, catalog });
        matches!(Traffic::default().apply(op, &live, 0, true, |_, _| unreachable!()), Ok(Effect::Local(_)))
    };
    if quota(&state).is_none_or(|q| q.available != "9007199254740993")
        || !accepts("roff", true, RelayCatalog::Exchange)
        || !accepts("rtest", false, RelayCatalog::Exchange)
        || accepts("rtest", true, RelayCatalog::Exchange)
        || !accepts("rtest", true, RelayCatalog::Platform)
        || accepts("missing", true, RelayCatalog::Platform)
        || !Traffic::disconnected().options.is_empty()
    {
        return Err("scoped relay controls did not match the live catalogs".into());
    }
    Ok(())
}

#[test]
fn scoped_account_line_actions() {
    verify_lines().unwrap();
}
