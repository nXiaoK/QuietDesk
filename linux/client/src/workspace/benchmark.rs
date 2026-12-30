//! Reachability measurements are selected from current native records.
use super::*;
use crate::desktop::relay::Node;
use quietdesk_core::account::{AccountRoute, RoutePlan};
use quietdesk_desktop_native::benchmark::{Plan, direct};
use rpc::BenchmarkStep;
use tokio::runtime::Handle;

#[derive(Clone, PartialEq)]
enum Address {
    Saved {
        host: String,
        port: u16,
    },
    Account {
        peer: Uuid,
        nid: String,
        cutoff: i64,
    },
    Relay(Node),
}
impl Address {
    async fn sample(&self, context: Context, en: bool) -> Option<f64> {
        match self {
            Self::Saved { host, port } => direct(host, *port).await,
            Self::Relay(node) => node.inspect(None).await.ok().map(|info| info.latency_ms),
            Self::Account { peer, nid, .. } => {
                let id = *peer;
                let result = tokio::task::spawn_blocking(move || {
                    context.request("account.routes", json!({"uuid":id}), en)
                })
                .await
                .ok()?
                .ok()?;
                let RoutePlan::Account { target, routes } = serde_json::from_value(result).ok()?
                else {
                    return None;
                };
                if target.uuid != id || target.nid.grouped() != *nid {
                    return None;
                }
                for route in routes {
                    if let AccountRoute::Lan { host, port } = route
                        && let Some(ms) = direct(&host.to_string(), port).await
                    {
                        return Some(ms);
                    }
                }
                None
            }
        }
    }
}

pub(super) struct Test {
    targets: Vec<Address>,
    plan: Plan,
}
impl Desk {
    fn measurement_targets(&self) -> Vec<(String, String, Address)> {
        let mut items = vec![];
        for rec in self.records.items() {
            if let Ok(link) = rec.target("", true) {
                let address = Address::Saved {
                    host: link.address,
                    port: link.port,
                };
                items.push((rec.id.clone(), rec.name.clone(), address));
            }
        }
        for peer in self.account.peers().filter(|p| can_connect(p)) {
            if let (Some(uuid), Some(nid)) = (peer_id(peer), device_id(peer)) {
                let key = self.identity(uuid);
                let name = format!("{} · LAN", self.display_name(uuid, peer));
                items.push((
                    key,
                    name,
                    Address::Account {
                        peer: uuid,
                        nid,
                        cutoff: tools::cutoff(&self.account.state, uuid),
                    },
                ));
            }
        }
        for node in self.relays.available() {
            items.push((
                node.id.clone(),
                node.name.clone(),
                Address::Relay(node.clone()),
            ));
        }
        items
    }
    pub fn measure_device(&mut self, id: &str) -> Result<(), Failure> {
        let rows = self.measurement_targets();
        let focus = rows
            .iter()
            .position(|r| r.0 == id && !matches!(r.2, Address::Relay(_)))
            .ok_or("stale")?;
        self.open(Page::Benchmark);
        self.benchmark = Some(Test::new(rows, Some(focus)));
        Ok(())
    }
    pub fn benchmark_view(&mut self) -> rpc::BenchmarkState {
        let en = self.prefs.english();
        if self.benchmark.is_none() {
            self.benchmark = Some(Test::new(self.measurement_targets(), None))
        }
        let mut view = self.benchmark.as_mut().unwrap().plan.view(en);
        view.title = self
            .t(
                "设备与自有节点可达性",
                "Device and owned relay reachability",
            )
            .into();
        view.notes.push(self.t("账号设备仅测试已授权的局域网直连，不会申请收费中继。","Account devices use authorized LAN routes only. These checks never request a metered relay.").into());
        view
    }
    pub fn refresh_measurements(&mut self) {
        if self
            .benchmark
            .as_ref()
            .is_some_and(|b| !b.matches(&self.measurement_targets()))
        {
            self.benchmark = None;
            self.scope = token();
            self.warning = Some(
                self.t(
                    "设备或节点已变化，请重新选择测量线路。",
                    "Devices or relays changed. Select routes again.",
                )
                .into(),
            );
        }
    }
    pub fn change_benchmark(&mut self, op: rpc::Operation) -> Result<(), Failure> {
        let rpc::Operation::BenchmarkAction(input) = op else {
            return Err("stale".into());
        };
        if input.step == BenchmarkStep::Start {
            self.refresh_measurements();
        }
        let bench = self.benchmark.as_mut().ok_or("stale")?;
        if input.step == BenchmarkStep::Reload {
            if bench.plan.running() {
                return Err("busy".into());
            }
            self.benchmark = None;
            self.scope = token();
            return Ok(());
        }
        let targets = bench.targets.clone();
        let context = self.account.context.clone();
        let en = self.prefs.english();
        bench.plan.apply(input, &Handle::current(), move |i| {
            let ctx = context.clone();
            let target = targets.get(i).cloned();
            async move { target?.sample(ctx, en).await }
        })
    }
}
impl Test {
    fn new(rows: Vec<(String, String, Address)>, focus: Option<usize>) -> Self {
        let plan = Plan::new(
            rows.iter()
                .map(|(_, label, addr)| (label.clone(), matches!(addr, Address::Relay(_)))),
            focus,
        );
        let targets = rows.into_iter().map(|r| r.2).collect();
        Self { targets, plan }
    }
    fn matches(&self, rows: &[(String, String, Address)]) -> bool {
        self.targets.iter().eq(rows.iter().map(|r| &r.2))
    }
}
#[tokio::test]
async fn saved_address_is_measured_and_invalidated_if_the_port_changes() {
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
        .await
        .unwrap();
    let address = Address::Saved {
        host: "127.0.0.1".into(),
        port: listener.local_addr().unwrap().port(),
    };
    let item = |a: Address| ("one".to_owned(), "Saved".to_owned(), a);
    let mut bench = Test::new(vec![item(address.clone())], Some(0));
    assert!(bench.plan.view(true).routes[0].selected);
    assert!(address.sample(Context::default(), true).await.is_some());
    assert!(!bench.matches(&[item(Address::Saved {
        host: "127.0.0.1".into(),
        port: 0
    })]));
    assert!(bench.matches(&[item(address)]));
}
