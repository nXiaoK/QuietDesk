//! Endpoint measurements use only host-selected targets. A WebView can choose
//! rows, but can never supply an address, credential, timeout or sampling rate.
use quietdesk_core::outbound_proxy::{self, Scope};
use quietdesk_workspace_protocol::rpc::*;
use std::future::Future;
use std::time::Duration;
use tokio::runtime::Handle;
use tokio::sync::watch;
use tokio::task::JoinHandle;
use tokio::time::{Instant, sleep_until, timeout_at};
use uuid::Uuid;

const DURATIONS: [usize; 3] = [15, 30, 60];

pub async fn direct(host: &str, port: u16) -> Option<f64> {
    let start = Instant::now();
    let _stream = outbound_proxy::connect(Scope::Direct, host, port, Duration::from_secs(4))
        .await
        .ok()?;
    Some(start.elapsed().as_secs_f64() * 1000.0)
}

struct Active {
    task: JoinHandle<()>,
    updates: watch::Receiver<Vec<BenchmarkRoute>>,
    skip: watch::Sender<String>,
}
impl Drop for Active {
    fn drop(&mut self) {
        self.task.abort();
    }
}

pub struct Plan {
    rows: Vec<BenchmarkRoute>,
    seconds: usize,
    active: Option<Active>,
}

fn initial(id: String, name: String, relay: bool, selected: bool) -> BenchmarkRoute {
    BenchmarkRoute {
        id,
        name,
        relay,
        selected,
        phase: BenchmarkPhase::Ready,
        elapsed: None,
        duration: None,
        note: None,
        rtt: None,
        fps: None,
        mbps: None,
        jitter: None,
        attempts: None,
        replies: None,
        connectable: false,
    }
}

impl Plan {
    pub fn new(labels: impl IntoIterator<Item = (String, bool)>, selected: Option<usize>) -> Self {
        let rows = labels
            .into_iter()
            .enumerate()
            .map(|(i, (name, relay))| {
                initial(Uuid::new_v4().to_string(), name, relay, selected == Some(i))
            })
            .collect();
        Self {
            rows,
            seconds: DURATIONS[0],
            active: None,
        }
    }

    fn poll(&mut self) {
        if let Some(active) = self.active.as_mut() {
            self.rows = active.updates.borrow_and_update().clone();
            if active.task.is_finished() {
                self.rows = active.updates.borrow_and_update().clone();
                self.active = None;
                for row in &mut self.rows {
                    if row.phase == BenchmarkPhase::Measuring {
                        row.phase = BenchmarkPhase::Failed;
                    }
                }
            }
        }
    }

    pub fn running(&mut self) -> bool {
        self.poll();
        self.active.is_some()
    }

    pub fn view(&mut self, english: bool) -> BenchmarkState {
        let running = self.running();
        let finished = self
            .rows
            .iter()
            .filter(|r| matches!(r.phase, BenchmarkPhase::Completed | BenchmarkPhase::Failed))
            .count();
        let title = if english {
            "Saved devices and your own relays"
        } else {
            "已保存的设备与自有节点"
        };
        let hint = if self.rows.is_empty() {
            if english {
                "Save a direct connection or register a private relay first."
            } else {
                "请先保存直连设备或添加自有节点。"
            }
        } else if english {
            "One sample every 5 s. Direct tests time the TCP connection. Relay tests include TLS and node verification. Times include any required proxy. These tests do not open a desktop session."
        } else {
            "每 5 秒采样一次。直连测量 TCP 建连时间，中继包含 TLS 与节点认证，用时均包含已配置的代理。测试不会开启桌面会话。"
        };
        BenchmarkState {
            kind: BenchmarkKind::Reachability,
            title: title.into(),
            target: None,
            targets: vec![],
            running,
            durations: DURATIONS.to_vec(),
            duration: self.seconds,
            finished,
            routes: self.rows.clone(),
            notes: vec![hint.into()],
            telemetry: None,
            recommendation: None,
            error: None,
            archive: None,
        }
    }

    pub fn apply<F, Fut>(
        &mut self,
        request: BenchmarkRequest,
        runtime: &Handle,
        test: F,
    ) -> Result<(), Failure>
    where
        F: Fn(usize) -> Fut + Sync + Send + 'static,
        Fut: Future<Output = Option<f64>> + Send,
    {
        use BenchmarkStep::*;
        if self.running() {
            match request.step {
                Stop => {
                    self.active = None;
                    for row in &mut self.rows {
                        if row.selected
                            && matches!(
                                row.phase,
                                BenchmarkPhase::Measuring | BenchmarkPhase::Ready
                            )
                        {
                            row.phase = BenchmarkPhase::Skipped;
                        }
                    }
                }
                Skip => {
                    let row = self
                        .rows
                        .iter()
                        .find(|r| r.phase == BenchmarkPhase::Measuring)
                        .ok_or("stale")?;
                    if request.id.as_deref() != Some(&row.id) {
                        return Err("stale".into());
                    }
                    self.active
                        .as_ref()
                        .ok_or("stale")?
                        .skip
                        .send_replace(row.id.clone());
                }
                _ => return Err("busy".into()),
            }
            return Ok(());
        }
        match request.step {
            Duration => {
                self.seconds = request
                    .value
                    .filter(|v| DURATIONS.contains(v))
                    .ok_or("stale")?
            }
            SelectAll | Direct | Relay => {
                for row in &mut self.rows {
                    row.selected =
                        request.step == SelectAll || row.relay == (request.step == Relay);
                }
            }
            Select => {
                let row = self
                    .rows
                    .iter_mut()
                    .find(|r| Some(&r.id) == request.id.as_ref())
                    .ok_or("stale")?;
                row.selected = request.selected.ok_or("stale")?;
            }
            Start if self.rows.iter().any(|r| r.selected) => {
                for row in &mut self.rows {
                    *row = initial(row.id.clone(), row.name.clone(), row.relay, row.selected);
                }
                let seconds = self.seconds;
                let mut rows = self.rows.clone();
                let (send, updates) = watch::channel(rows.clone());
                let (skip, mut command) = watch::channel(String::new());
                let task = runtime.spawn(async move {
                    for i in 0..rows.len() {
                        if !rows[i].selected {
                            continue;
                        }
                        rows[i].phase = BenchmarkPhase::Measuring;
                        rows[i].duration = Some(seconds as f64);
                        send.send_replace(rows.clone());
                        let start = Instant::now();
                        let mut samples = Samples::default();
                        let id = rows[i].id.clone();
                        for step in 0..(seconds / 5) {
                            let next =
                                start + std::time::Duration::from_secs((step as u64 + 1) * 5);
                            let measure = async {
                                samples.record(timeout_at(next, test(i)).await.ok().flatten());
                                samples.write(&mut rows[i]);
                                rows[i].elapsed =
                                    Some(start.elapsed().as_secs_f64().min(seconds as f64));
                                send.send_replace(rows.clone());
                                sleep_until(next).await;
                            };
                            tokio::select! {
                                _ = command.wait_for(|key| *key == id) => {
                                    rows[i].phase = BenchmarkPhase::Skipped;
                                    break;
                                }
                                _ = measure => {}
                            }
                            rows[i].elapsed =
                                Some(start.elapsed().as_secs_f64().min(seconds as f64));
                            send.send_replace(rows.clone());
                        }
                        if rows[i].phase == BenchmarkPhase::Measuring {
                            rows[i].phase = if samples.count == 0 {
                                BenchmarkPhase::Failed
                            } else {
                                BenchmarkPhase::Completed
                            };
                        }
                        send.send_replace(rows.clone());
                    }
                });
                self.active = Some(Active {
                    task,
                    updates,
                    skip,
                });
            }
            _ => return Err("stale".into()),
        }
        Ok(())
    }
}

#[derive(Default)]
struct Samples {
    tries: usize,
    count: usize,
    sum: f64,
    last: f64,
    variation: f64,
}

impl Samples {
    fn record(&mut self, sample: Option<f64>) {
        self.tries += 1;
        if let Some(value) = sample.filter(|v| v.is_finite() && *v >= 0.0) {
            if self.count > 0 {
                self.variation += (value - self.last).abs();
            }
            self.last = value;
            self.sum += value;
            self.count += 1;
        }
    }
    fn write(&self, row: &mut BenchmarkRoute) {
        row.attempts = Some(self.tries);
        row.replies = Some(self.count);
        row.rtt = (self.count > 0).then(|| self.sum / self.count as f64);
        row.jitter = (self.count >= 2).then(|| self.variation / (self.count - 1) as f64);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn action(step: BenchmarkStep) -> BenchmarkRequest {
        BenchmarkRequest {
            step,
            id: None,
            value: None,
            selected: None,
            revision: None,
        }
    }

    #[tokio::test]
    async fn measurements_require_selected_rows_and_skip_is_bound_to_the_visible_route() {
        let mut plan = Plan::new([("A".into(), false), ("B".into(), true)], None);
        let rt = Handle::current();
        let never = |_| std::future::pending::<Option<f64>>();
        assert!(
            plan.apply(action(BenchmarkStep::Start), &rt, never)
                .is_err()
        );
        assert!(
            plan.apply(action(BenchmarkStep::SelectAll), &rt, never)
                .is_ok()
        );
        assert!(plan.apply(action(BenchmarkStep::Start), &rt, never).is_ok());
        tokio::task::yield_now().await;
        let view = plan.view(true);
        let mut skip = action(BenchmarkStep::Skip);
        skip.id = Some(view.routes[1].id.clone());
        assert!(plan.apply(skip.clone(), &rt, never).is_err());
        skip.id = Some(view.routes[0].id.clone());
        assert!(plan.apply(skip.clone(), &rt, never).is_ok());
        tokio::task::yield_now().await;
        assert!(plan.apply(skip, &rt, never).is_err());
        assert!(plan.view(true).routes[0].phase == BenchmarkPhase::Skipped);
        assert!(plan.apply(action(BenchmarkStep::Stop), &rt, never).is_ok());
        assert!(!plan.running());
    }

    #[tokio::test]
    #[ignore = "requires a loopback listener and a full 15 second sampling window"]
    async fn measures_only_the_selected_endpoint() {
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let mut plan = Plan::new([("A".into(), false), ("B".into(), true)], Some(0));
        let result = plan.apply(
            action(BenchmarkStep::Start),
            &Handle::current(),
            move |index| async move {
                assert_eq!(index, 0);
                direct("127.0.0.1", port).await
            },
        );
        assert!(result.is_ok());
        tokio::time::timeout(Duration::from_secs(22), async {
            for _ in 0..3 {
                let _ = listener.accept().await.unwrap();
            }
            while plan.running() {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        })
        .await
        .unwrap();
        let view = plan.view(true);
        assert_eq!(view.finished, 1);
        assert_eq!(view.routes[0].replies, Some(3));
        assert!(view.routes[0].rtt.is_some() && view.routes[0].jitter.is_some());
        assert!(view.routes[1].attempts.is_none());
    }

    #[test]
    fn failures_do_not_become_zero_millisecond_measurements() {
        let mut samples = Samples::default();
        let mut row = initial("fixture".into(), "Device".into(), false, true);
        samples.record(None);
        samples.write(&mut row);
        assert!(row.rtt.is_none() && row.jitter.is_none());
        for ms in [7., 6., 10., f64::NAN, -1.] {
            samples.record(Some(ms));
        }
        samples.write(&mut row);
        assert_eq!((row.attempts, row.replies), (Some(6), Some(3)));
        assert_eq!(row.rtt, Some(23. / 3.));
        assert_eq!(row.jitter, Some(2.5));
        assert!(row.fps.is_none() && row.mbps.is_none());
    }
}
