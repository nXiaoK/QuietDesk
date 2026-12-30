//! Bounded local diagnostics. The report type contains only aggregate
//! measurements and the route class, never names, endpoints or session IDs.
use super::*;
use crate::desktop::metrics::{PathKind, Report};
use rpc::DiagnosticStep;
use serde::{Deserialize, Serialize};
use std::sync::mpsc::{Receiver, SyncSender, sync_channel};

const FILE: &str = "local-diagnostics.qdv";
const MAX: usize = 32;

#[derive(Clone, Serialize, Deserialize)]
struct Record {
    id: String,
    time: i64,
    owner: Option<Owner>,
    report: Report,
}
impl Record {
    fn short(&self, en: bool) -> String {
        let total = self.report.total();
        let path = label(self.report.path, en);
        let control = total
            .rtt()
            .map(|ms| format!(" · RTT {ms:.1} ms"))
            .unwrap_or_default();
        format!(
            "{path} · {:.1} s · {:.2} MB{control}",
            total.elapsed,
            total.bytes() as f64 / 1_048_576.
        )
    }
    fn title(&self, en: bool) -> String {
        let date = openssl::asn1::Asn1Time::from_unix(self.time)
            .map(|t| t.to_string())
            .unwrap_or_default();
        format!(
            "{} · {date}",
            if en { "Viewer session" } else { "主控会话" }
        )
    }
    fn detail(&self, en: bool) -> rpc::DiagnosticDetail {
        let report = &self.report;
        let mut start = 0.;
        let mut idle = 0.;
        let mut drops = 0;
        let mut previous = None;
        let mut active = vec![];
        let name = label(report.path, en);
        let timeline = report
            .samples
            .iter()
            .map(|p| {
                let from = start;
                start += p.elapsed;
                let fps = p.fps();
                if let Some(rate) = fps.filter(|v| *v > 0.) {
                    active.push(rate);
                    if previous.is_some_and(|last| last >= 4. && rate < last * 0.5) {
                        drops += 1
                    }
                    previous = Some(rate);
                } else {
                    idle += p.elapsed;
                    previous = None
                }
                rpc::TimelineSample {
                    start: from,
                    end: start,
                    path: name.into(),
                    fps,
                    low: None,
                    high: None,
                    rtt: p.rtt(),
                    udp: None,
                    loss: None,
                    throughput: p.mbps(),
                }
            })
            .collect();
        active.sort_by(f64::total_cmp);
        let low = active.get(active.len().saturating_sub(1) / 10).copied();
        let variation = (!active.is_empty()).then(|| {
            let mean = active.iter().sum::<f64>() / active.len() as f64;
            (active.iter().map(|v| (v - mean).powi(2)).sum::<f64>() / active.len() as f64).sqrt()
        });
        let total = report.total();
        let seconds = total.elapsed - idle;
        let overview = rpc::QualityMetrics {
            duration: total.elapsed,
            bytes: total.bytes().to_string(),
            frames: total.frames as usize,
            fps: (seconds > 0.).then(|| total.frames as f64 / seconds),
            rtt: total.rtt(),
            udp: None,
            loss: None,
            throughput: total.mbps(),
        };
        let paths = vec![rpc::Volume {
            name: name.into(),
            sent: total.sent.to_string(),
            received: total.received.to_string(),
        }];
        let context = if en {
            "Desktop application stream only, excluding TLS overhead and relay settlement. Idle means no decoded frames. A drop is a fall of more than half from an active interval of at least 4 fps."
        } else {
            "仅统计桌面应用数据，不含 TLS 开销和中继结算。静止表示采样期内无解码帧，骤降指前一活跃区间至少 4 帧/秒且当前帧率下降超过一半。"
        };
        rpc::DiagnosticDetail {
            id: self.id.clone(),
            name: self.title(en),
            context: context.into(),
            timeline,
            overview,
            variation,
            low,
            drops,
            idle,
            relayed: (total.bytes() > 0).then_some(if report.path == PathKind::Direct {
                0.
            } else {
                100.
            }),
            saved: None,
            paths,
            channels: vec![],
            segments: vec![],
        }
    }
}

fn label(path: PathKind, en: bool) -> &'static str {
    let (cn, english) = match path {
        PathKind::Direct => ("直连", "Direct"),
        PathKind::Manual => ("手动中继", "Manual relay"),
        PathKind::Relay => ("中继", "Relay"),
        PathKind::Owned => ("自有中继", "Private relay"),
        PathKind::Platform => ("平台中继", "Platform relay"),
        PathKind::Community => ("互助中继", "Community relay"),
    };
    if en { english } else { cn }
}

pub(super) struct Sink {
    tx: SyncSender<(Record, bool)>,
    owner: Option<Owner>,
    save: bool,
}
impl Sink {
    pub fn publish(&self, data: Value) {
        if let Ok(report) = serde_json::from_value::<Report>(data)
            && report.valid()
        {
            let _ = self.tx.try_send((
                Record {
                    id: token(),
                    time: now(),
                    owner: self.owner.clone(),
                    report,
                },
                self.save,
            ));
        }
    }
}
struct Export {
    reply: tokio::sync::oneshot::Receiver<Result<Option<PathBuf>, ()>>,
    worker: tokio::task::JoinHandle<()>,
}
impl Drop for Export {
    fn drop(&mut self) {
        self.worker.abort()
    }
}
pub(super) struct History {
    directory: PathBuf,
    rows: Vec<Record>,
    latest: Option<Record>,
    blocked: bool,
    tx: SyncSender<(Record, bool)>,
    rx: Receiver<(Record, bool)>,
    detail: Option<rpc::DiagnosticDetail>,
    preview: Option<String>,
    export: Option<Export>,
}
impl History {
    pub fn load(directory: PathBuf) -> Self {
        let store = private::load::<Vec<Record>>(&directory, FILE);
        let blocked = store.is_err();
        let mut rows = store.unwrap_or_default();
        rows.retain(|item| item.report.valid());
        let (tx, rx) = sync_channel(32);
        Self {
            directory,
            rows,
            blocked,
            tx,
            rx,
            latest: None,
            detail: None,
            preview: None,
            export: None,
        }
    }
    pub fn sink(&self, owner: Option<Owner>, save: bool) -> Sink {
        Sink {
            tx: self.tx.clone(),
            owner,
            save,
        }
    }
    pub fn leave(&mut self) {
        self.preview = None;
        self.detail = None;
        self.export = None;
    }
    fn persist(&mut self, rows: Vec<Record>) -> Result<(), Failure> {
        if self.blocked {
            return Err("failed".into());
        }
        private::save(&self.directory, FILE, &rows).map_err(|_| "failed")?;
        self.rows = rows;
        Ok(())
    }
    fn ingest(&mut self, owner: &Option<Owner>) -> Result<(), Failure> {
        if self.latest.as_ref().is_some_and(|r| &r.owner != owner) {
            self.latest = None
        }
        while let Ok((item, save)) = self.rx.try_recv() {
            if &item.owner != owner {
                continue;
            }
            self.latest = Some(item.clone());
            if save {
                let mut rows = self.rows.clone();
                rows.insert(0, item);
                rows.truncate(MAX);
                self.persist(rows)?;
            }
        }
        Ok(())
    }
    fn preview(&self, owner: &Option<Owner>) -> String {
        let last = self
            .latest
            .as_ref()
            .filter(|v| &v.owner == owner)
            .or_else(|| self.rows.iter().find(|r| &r.owner == owner));
        let data = json!({"client":"linux","version":crate::version().version,"applicationStream":last.map(|r|&r.report)});
        serde_json::to_string_pretty(&data).expect("aggregate values")
    }
    fn view(&self, owner: &Option<Owner>, en: bool) -> rpc::DiagnosticState {
        let reports = self
            .rows
            .iter()
            .filter(|r| &r.owner == owner)
            .map(|r| rpc::ReportItem {
                id: r.id.clone(),
                name: r.title(en),
                detail: r.short(en),
            })
            .collect();
        rpc::DiagnosticState {
            reports,
            addresses: None,
            preview: self.preview.clone(),
            detail: self.detail.clone(),
            saving: self.export.is_some(),
            incident: None,
            clearable: false,
            boot_reports: false,
            error: self.blocked.then(|| {
                if en {
                    "Local reports are unreadable."
                } else {
                    "无法读取本机诊断报告。"
                }
                .into()
            }),
        }
    }
    fn export(&mut self, id: Option<&str>, en: bool) -> Result<(), Failure> {
        let data = match (&self.preview, &self.detail) {
            (Some(visible), None) if id.is_none() => visible.clone(),
            (None, Some(detail)) if Some(detail.id.as_str()) == id => {
                serde_json::to_string_pretty(detail).map_err(|_| "failed")?
            }
            _ => return Err("stale".into()),
        };
        let (tx, reply) = tokio::sync::oneshot::channel();
        let worker = tokio::task::spawn_local(async move {
            let result = match files::picker::folder(en).await {
                Ok(Some(path)) => tokio::task::spawn_blocking(move || save_as_new(path, &data))
                    .await
                    .map_err(|_| ())
                    .and_then(|v| v.map(Some).map_err(|_| ())),
                Ok(None) => Ok(None),
                Err(_) => Err(()),
            };
            let _ = tx.send(result);
        });
        self.export = Some(Export { reply, worker });
        Ok(())
    }
}
fn save_as_new(folder: PathBuf, data: &str) -> std::io::Result<PathBuf> {
    use std::io::Write;
    let path = folder.join(format!("QuietDesk-{}-{}.json", now(), &token()[..8]));
    let mut file = OpenOptions::new()
        .mode(0o600)
        .create_new(true)
        .write(true)
        .open(&path)?;
    if let Err(error) = file
        .write_all(data.as_bytes())
        .and_then(|_| file.sync_all())
    {
        let _ = fs::remove_file(&path);
        return Err(error);
    }
    Ok(path)
}

impl Desk {
    pub fn tick_history(&mut self) {
        if self.history.ingest(&self.account.context.owner).is_err() {
            self.alert(self.t(
                "无法保存本机诊断报告。",
                "Cannot save the local diagnostic report.",
            ));
        }
        if let Some(job) = &mut self.history.export {
            match job.reply.try_recv() {
                Err(tokio::sync::oneshot::error::TryRecvError::Empty) => return,
                Ok(Ok(Some(file))) => {
                    self.message = Some(format!(
                        "{} · {}",
                        self.t("报告已保存", "Report saved"),
                        file.display()
                    ))
                }
                Ok(Ok(None)) => {}
                _ => {
                    self.warning = Some(
                        self.t("保存诊断报告失败。", "Could not save the report.")
                            .into(),
                    )
                }
            }
            self.history.export = None;
        }
    }
    pub fn history_view(&self) -> rpc::DiagnosticState {
        self.history
            .view(&self.account.context.owner, self.prefs.english())
    }
    pub fn change_history(&mut self, input: rpc::Operation) -> Result<(), Failure> {
        let rpc::Operation::Diagnostic(request) = input else {
            return Err("stale".into());
        };
        if self.history.export.is_some() {
            return Err("busy".into());
        }
        let owner = &self.account.context.owner;
        let en = self.prefs.english();
        let history = &mut self.history;
        let id = request.id.as_deref();
        let row = history
            .rows
            .iter()
            .find(|r| &r.owner == owner && Some(r.id.as_str()) == id);
        match request.step {
            DiagnosticStep::Preview | DiagnosticStep::Refresh
                if id.is_none() && history.detail.is_none() =>
            {
                history.preview = Some(history.preview(owner))
            }
            DiagnosticStep::List if id.is_none() => history.leave(),
            DiagnosticStep::Details if history.preview.is_none() => {
                history.detail = Some(row.ok_or("stale")?.detail(en))
            }
            DiagnosticStep::Remove | DiagnosticStep::Clear
                if history.preview.is_none() && history.detail.is_none() =>
            {
                if request.step == DiagnosticStep::Remove && row.is_none()
                    || request.step == DiagnosticStep::Clear && id.is_some()
                {
                    return Err("stale".into());
                }
                let keep = |r: &Record| &r.owner != owner || id.is_some_and(|key| r.id != key);
                history.persist(history.rows.iter().filter(|r| keep(r)).cloned().collect())?;
                if history.latest.as_ref().is_some_and(|r| !keep(r)) {
                    history.latest = None
                }
            }
            DiagnosticStep::Copy
                if history
                    .detail
                    .as_ref()
                    .is_some_and(|d| Some(d.id.as_str()) == id) =>
            {
                let summary = row.ok_or("stale")?.short(en);
                return self.copy(&summary);
            }
            DiagnosticStep::ExportJson => return history.export(id, en),
            _ => return Err("stale".into()),
        }
        self.scope = token();
        Ok(())
    }
}
#[cfg(test)]
mod tests;
