use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use quietdesk_core::messages::{VideoCodec, VideoStreamState};
use serde::Serialize;
use windows::Win32::Foundation::HWND;
use windows::Win32::UI::WindowsAndMessaging::{IDOK, MB_ICONINFORMATION, MB_OK, MB_OKCANCEL, MessageBoxW};
use windows::core::{PCWSTR, w};

use super::util::wide;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
enum State {
    Connecting,
    Connected,
    Reconnecting,
    Ended,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
enum Failure {
    ConnectionFailed,
    Interrupted,
}

pub use quietdesk_core::connection_report::Control as ControlRoute;

#[derive(Clone, Copy)]
pub(super) struct DecodeTiming {
    pub queued: Instant,
    pub started: Instant,
    pub depth: usize,
}

#[derive(Clone, Copy)]
pub(super) struct FrameTiming {
    pub decode: Option<DecodeTiming>,
    pub converting: Instant,
    pub converted: Instant,
    pub published: Instant,
}

#[derive(Clone, Copy)]
pub(super) struct UploadTiming {
    pub frame: FrameTiming,
    pub started: Instant,
    pub finished: Instant,
}

#[derive(Default)]
struct Samples(Vec<u64>);

impl Samples {
    fn add(&mut self, elapsed: Duration) {
        if self.0.len() < 240 {
            self.0.push(elapsed.as_micros() as u64);
        }
    }

    fn finish(&mut self) -> Option<[f64; 2]> {
        if self.0.is_empty() {
            return None;
        }
        self.0.sort_unstable();
        let percentile = |percent: usize| self.0[(self.0.len() * percent).div_ceil(100) - 1] as f64 / 1000.0;
        let result = [percentile(50), percentile(95)];
        self.0.clear();
        Some(result)
    }
}

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DrawWindow {
    window_ms: u64,
    submitted: u64,
    superseded: u64,
    matched_frames: usize,
    button_samples: usize,
    queue_peak_frames: Option<usize>,
    queue: Option<[f64; 2]>,
    decode: Option<[f64; 2]>,
    convert: Option<[f64; 2]>,
    publish: Option<[f64; 2]>,
    wait_for_upload: Option<[f64; 2]>,
    upload: Option<[f64; 2]>,
    draw: Option<[f64; 2]>,
    end_draw: Option<[f64; 2]>,
    queue_to_submit: Option<[f64; 2]>,
    button_dispatch: Option<[f64; 2]>,
}

#[derive(Default)]
pub(super) struct DrawStats {
    since: Option<Instant>,
    submitted: u64,
    superseded: u64,
    queue_peak: Option<usize>,
    queue: Samples,
    decode: Samples,
    convert: Samples,
    publish: Samples,
    wait_for_upload: Samples,
    upload: Samples,
    draw: Samples,
    end_draw: Samples,
    queue_to_submit: Samples,
    button_dispatch: Samples,
}

impl DrawStats {
    pub(super) fn button(&mut self, delay: Duration) {
        self.button_dispatch.add(delay);
    }

    pub(super) fn record(
        &mut self,
        previous: Option<u64>,
        serial: u64,
        upload: Option<UploadTiming>,
        drawing: Instant,
        ending: Instant,
        now: Instant,
    ) -> Option<DrawWindow> {
        let elapsed = now.duration_since(*self.since.get_or_insert(now));
        self.submitted += 1;
        self.superseded += previous.map_or(0, |last| serial.saturating_sub(last).saturating_sub(1));
        if let Some(upload) = upload {
            let frame = upload.frame;
            if let Some(decode) = frame.decode {
                self.queue_peak = Some(self.queue_peak.unwrap_or_default().max(decode.depth));
                self.queue.add(decode.started.duration_since(decode.queued));
                self.decode.add(frame.converting.duration_since(decode.started));
                self.queue_to_submit.add(now.duration_since(decode.queued));
            }
            self.convert.add(frame.converted.duration_since(frame.converting));
            self.publish.add(frame.published.duration_since(frame.converted));
            self.wait_for_upload.add(upload.started.duration_since(frame.published));
            self.upload.add(upload.finished.duration_since(upload.started));
        }
        self.draw.add(ending.duration_since(drawing));
        self.end_draw.add(now.duration_since(ending));
        if elapsed < Duration::from_secs(1) {
            return None;
        }
        self.since = Some(now);
        let window = DrawWindow {
            window_ms: elapsed.as_millis() as u64,
            submitted: std::mem::take(&mut self.submitted),
            superseded: std::mem::take(&mut self.superseded),
            matched_frames: self.queue_to_submit.0.len(),
            button_samples: self.button_dispatch.0.len(),
            queue_peak_frames: self.queue_peak.take(),
            queue: self.queue.finish(),
            decode: self.decode.finish(),
            convert: self.convert.finish(),
            publish: self.publish.finish(),
            wait_for_upload: self.wait_for_upload.finish(),
            upload: self.upload.finish(),
            draw: self.draw.finish(),
            end_draw: self.end_draw.finish(),
            queue_to_submit: self.queue_to_submit.finish(),
            button_dispatch: self.button_dispatch.finish(),
        };
        log::info!(
            "viewer draw stats window_ms={} submitted={} superseded={} p50_p95_ms={}",
            window.window_ms,
            window.submitted,
            window.superseded,
            serde_json::to_string(&window).unwrap_or_default()
        );
        Some(window)
    }
}

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct Observation {
    state: Option<State>,
    failure: Option<Failure>,
    connected_milliseconds: Option<f64>,
    first_frame_milliseconds: Option<f64>,
    round_trip_milliseconds: Option<f64>,
    control_route: Option<ControlRoute>,
    route_selection: Option<super::route_history::Reason>,
    codec: Option<VideoCodec>,
    width: Option<i64>,
    height: Option<i64>,
    can_control: Option<bool>,
    live_settings: Option<bool>,
    remote_audio: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    draw_p50_p95_ms: Option<DrawWindow>,
}

static LATEST: Mutex<Option<Arc<Mutex<Observation>>>> = Mutex::new(None);

pub(super) struct Recording {
    started: Instant,
    observation: Arc<Mutex<Observation>>,
}

impl Recording {
    pub(super) fn begin() -> Self {
        let observation = Arc::new(Mutex::new(Observation { state: Some(State::Connecting), ..Default::default() }));
        *LATEST.lock().unwrap() = Some(observation.clone());
        Self { started: Instant::now(), observation }
    }

    pub(super) fn connected(&self, stream: VideoStreamState, control: bool, live_settings: bool, remote_audio: bool) {
        let mut value = self.observation.lock().unwrap();
        value.state = Some(State::Connected);
        value.connected_milliseconds.get_or_insert_with(|| self.elapsed());
        value.width = Some(stream.width);
        value.height = Some(stream.height);
        value.can_control = Some(control);
        value.live_settings = Some(live_settings);
        value.remote_audio = Some(remote_audio);
    }

    pub(super) fn stream(&self, stream: VideoStreamState) {
        let mut value = self.observation.lock().unwrap();
        value.width = Some(stream.width);
        value.height = Some(stream.height);
    }

    pub(super) fn frame(&self, width: usize, height: usize, codec: Option<VideoCodec>, window: Option<DrawWindow>) {
        let mut value = self.observation.lock().unwrap();
        if window.is_some() {
            value.draw_p50_p95_ms = window;
        }
        value.first_frame_milliseconds.get_or_insert_with(|| self.elapsed());
        value.codec = codec;
        value.width = Some(width as i64);
        value.height = Some(height as i64);
    }

    pub(super) fn control_route(&self, route: ControlRoute) {
        self.observation.lock().unwrap().control_route = Some(route);
    }

    pub(super) fn route_selection(&self, reason: Option<super::route_history::Reason>) {
        self.observation.lock().unwrap().route_selection = reason;
    }

    pub(super) fn round_trip(&self, milliseconds: f64) {
        if milliseconds.is_finite() && milliseconds >= 0.0 {
            self.observation.lock().unwrap().round_trip_milliseconds = Some(milliseconds);
        }
    }

    pub(super) fn reconnecting(&self) {
        self.transition(State::Reconnecting, true);
    }

    pub(super) fn ended(&self, failed: bool) {
        self.transition(State::Ended, failed);
    }

    fn transition(&self, state: State, failed: bool) {
        let mut value = self.observation.lock().unwrap();
        value.state = Some(state);
        if failed && value.failure.is_none() {
            value.failure = Some(if value.connected_milliseconds.is_some() { Failure::Interrupted } else { Failure::ConnectionFailed });
        }
    }

    fn elapsed(&self) -> f64 {
        self.started.elapsed().as_secs_f64() * 1000.0
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Export<'a> {
    schema_version: u8,
    platform: &'static str,
    environment: &'static str,
    gpu_utilization: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    latest_incident: Option<super::crash_report::Report>,
    #[serde(flatten)]
    observation: &'a Observation,
}

pub(super) fn preview(owner: HWND) {
    let latest = LATEST.lock().unwrap().clone();
    let report = match latest {
        Some(value) => report_json(&value.lock().unwrap()),
        None => report_json(&Observation::default()),
    };
    let Ok(report) = report else {
        message(owner, "无法生成诊断报告。");
        return;
    };
    let preview = wide(&format!("最近一次主控连接及本机异常记录（如有）。GPU 使用率未知。\n\n{report}\n\n确定后选择保存位置。导出的文件需单独删除。"));
    if unsafe { MessageBoxW(Some(owner), PCWSTR(preview.as_ptr()), w!("匿名诊断报告"), MB_OKCANCEL | MB_ICONINFORMATION) } != IDOK {
        return;
    }
    match super::util::save_destination(owner, w!("保存匿名诊断报告"), w!("QuietDesk-Diagnostics.json"), w!("json")) {
        Ok(path) => match save_new(&path, report.as_bytes()) {
            Ok(()) => message(owner, "报告已保存。可在文件资源管理器中打开所选位置并删除该报告。"),
            Err(_) => message(owner, "报告未保存。请选择新文件名并检查位置的写入权限和可用空间。"),
        },
        Err(error) if error.code().0 as u32 == 0x8007_04c7 => {}
        Err(_) => message(owner, "无法打开系统文件选择器。"),
    }
}

fn report_json(observation: &Observation) -> serde_json::Result<String> {
    struct OneLinePerField;
    impl serde_json::ser::Formatter for OneLinePerField {
        fn begin_object_key<Writer: Write + ?Sized>(&mut self, writer: &mut Writer, first: bool) -> std::io::Result<()> {
            writer.write_all(if first { b" " } else { b",\n  " })
        }
    }
    let mut bytes = Vec::new();
    let report = Export {
        schema_version: 1,
        platform: "windows",
        environment: "unknown",
        gpu_utilization: "unknown",
        latest_incident: super::crash_report::recent(),
        observation,
    };
    report.serialize(&mut serde_json::Serializer::with_formatter(&mut bytes, OneLinePerField))?;
    Ok(String::from_utf8(bytes).expect("JSON reports are UTF-8"))
}

fn save_new(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let staging = path.with_file_name(format!(".quietdesk-diagnostics-{}.tmp", uuid::Uuid::new_v4()));
    let mut file = OpenOptions::new().write(true).create_new(true).open(&staging).map_err(|error| error.to_string())?;
    let written = file.write_all(bytes).and_then(|_| file.sync_all());
    drop(file);
    let result = written.map_err(|error| error.to_string()).and_then(|_| super::update::move_file_atomic(&staging, path, false));
    if result.is_err() {
        let _ = fs::remove_file(&staging);
    }
    result
}

fn message(owner: HWND, text: &str) {
    unsafe { MessageBoxW(Some(owner), PCWSTR(wide(text).as_ptr()), w!("匿名诊断报告"), MB_OK | MB_ICONINFORMATION) };
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reports_matched_frame_stages_and_resets_without_inventing_legacy_samples() {
        let mut stats = DrawStats::default();
        let start = Instant::now();
        let at = |millis| start + Duration::from_millis(millis);
        let decode = DecodeTiming { queued: start, started: at(12), depth: 3 };
        let frame = FrameTiming { decode: Some(decode), converting: at(32), converted: at(35), published: at(41) };
        let timing = UploadTiming { frame, started: at(48), finished: at(51) };
        stats.button(Duration::from_millis(15));
        assert!(stats.record(None, 5, Some(timing), at(51), at(55), at(57)).is_none());
        let window = stats.record(Some(5), 7, None, at(1051), at(1055), at(1057)).unwrap();
        let report = report_json(&Observation { draw_p50_p95_ms: Some(window), ..Default::default() }).unwrap();
        let json: serde_json::Value = serde_json::from_str(&report).unwrap();
        let data = &json["drawP50P95Ms"];
        assert_eq!(data["submitted"], 2);
        assert_eq!(data["superseded"], 1);
        assert_eq!(data["matchedFrames"], 1);
        assert_eq!(data["buttonSamples"], 1);
        assert_eq!(data["queuePeakFrames"], 3);
        for (name, millis) in [
            ("queue", 12.0),
            ("decode", 20.0),
            ("convert", 3.0),
            ("publish", 6.0),
            ("waitForUpload", 7.0),
            ("upload", 3.0),
            ("draw", 4.0),
            ("endDraw", 2.0),
            ("queueToSubmit", 57.0),
            ("buttonDispatch", 15.0),
        ] {
            assert_eq!(data[name], serde_json::json!([millis, millis]), "{name}");
        }
        let legacy = UploadTiming { frame: FrameTiming { decode: None, ..frame }, ..timing };
        let next = stats.record(Some(7), 8, Some(legacy), at(2051), at(2055), at(2057)).unwrap();
        assert!(next.queue_peak_frames.is_none() && next.queue.is_none() && next.decode.is_none() && next.queue_to_submit.is_none());
        assert!(next.button_dispatch.is_none());
        assert_eq!(next.convert, Some([3.0; 2]));
    }

    #[test]
    fn timing_percentiles_are_bounded_and_use_nearest_rank() {
        let mut samples = Samples::default();
        for millis in (1..=240).rev() {
            samples.add(Duration::from_millis(millis));
        }
        samples.add(Duration::from_secs(12));
        assert_eq!(samples.finish(), Some([120.0, 228.0]));
        assert_eq!(samples.finish(), None);
    }

    #[test]
    fn saves_preview_bytes_and_refuses_to_replace_an_existing_report() {
        let directory = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        fs::create_dir(&directory).unwrap();
        let path = directory.join("diagnostics.json");
        let report = report_json(&Observation::default()).unwrap();
        assert!(save_new(&path, report.as_bytes()).is_ok());
        assert!(save_new(&path, b"changed").is_err());
        assert_eq!(fs::read(&path).unwrap(), report.as_bytes());
        assert_eq!(fs::read_dir(&directory).unwrap().count(), 1);
        fs::remove_file(path).unwrap();
        fs::remove_dir(directory).unwrap();
    }
}
