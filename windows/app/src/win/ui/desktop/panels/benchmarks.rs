use super::*;
use quietdesk_desktop_native::benchmark::{Plan, direct};

#[derive(Clone, PartialEq)]
enum Target {
    Device(String, u16),
    Node(RelayReference, Box<account_synced_relay::Node>),
}

pub(super) struct Benchmark {
    plan: Plan,
    destinations: Vec<Target>,
}

impl Benchmark {
    fn snapshot(main: &Main, focus: Option<usize>) -> Self {
        let mut destinations = vec![];
        let mut labels = vec![];
        let mut selected = None;
        let active = main.account_relay_state();
        for (index, record) in main.settings.connections.iter().enumerate() {
            if !Panels::paired_file_record(main, record) {
                continue;
            }
            if let Some(reference) = &record.synced_relay {
                let Some((_, snapshot)) = &active else {
                    continue;
                };
                let Some(node) = snapshot.membership().and_then(|member| reference.node(&member, snapshot)) else {
                    continue;
                };
                labels.push((format!("{} · {}", record.display_name(), node.name), true));
                destinations.push(Target::Node(reference.clone(), Box::new(node.clone())));
            } else {
                labels.push((format!("{} · {}", record.display_name(), record.endpoint_label()), false));
                destinations.push(Target::Device(record.address.clone(), record.port));
            }
            if focus == Some(index) {
                selected = Some(destinations.len() - 1);
            }
        }
        if let Some((member, snapshot)) = active {
            for node in &snapshot.relay_configs {
                let reference = RelayReference::new(member.relay_scope(), node, Uuid::nil());
                labels.push((node.name.clone(), true));
                destinations.push(Target::Node(reference, Box::new(node.clone())));
            }
        }
        Self { plan: Plan::new(labels, selected), destinations }
    }
}

impl Panels {
    pub(super) fn plan(&mut self, main: &Main, focus: Option<usize>) {
        self.benchmark = Some(Benchmark::snapshot(main, focus));
        self.token = Uuid::new_v4().to_string();
    }

    pub(super) fn bench_view(&mut self, main: &Main) -> rpc::BenchmarkState {
        self.benchmark.get_or_insert_with(|| Benchmark::snapshot(main, None)).plan.view(english())
    }

    pub(super) fn bench_action(&mut self, main: &Main, operation: Operation) -> Result<(), Failure> {
        let Operation::BenchmarkAction(input) = operation else {
            return Err("stale".into());
        };
        let bench = self.benchmark.as_mut().ok_or("stale")?;
        if input.step == rpc::BenchmarkStep::Reload {
            if bench.plan.running() {
                return Err("busy".into());
            }
            self.plan(main, None);
            return Ok(());
        }
        if input.step == rpc::BenchmarkStep::Start && Benchmark::snapshot(main, None).destinations != bench.destinations {
            return Err(Failure::field("target", t("设备或节点已变化，请刷新线路。", "Devices or nodes changed. Refresh routes.")));
        }
        let slot = main.account.clone();
        let targets = bench.destinations.clone();
        bench.plan.apply(input, &main.runtime, move |i| {
            let target = targets.get(i).cloned();
            let slot = slot.clone();
            async move {
                match target? {
                    Target::Device(host, port) => direct(&host, port).await,
                    Target::Node(reference, expected) => {
                        let snapshot = slot.get()?.current_snapshot()?;
                        if reference.node(&snapshot.membership()?, &snapshot) != Some(&expected) {
                            return None;
                        }
                        let response = account_synced_relay::probe(slot, reference).await.ok()?;
                        (response.device_online != Some(false)).then_some(response.latency_ms)
                    }
                }
            }
        })
    }
}
