use super::*;
use quietdesk_core::messages::StreamSettings;
use rpc::QualityPrefs;

const EDGES: [usize; 2] = [1280, 1920];
const FPS: [usize; 3] = [10, 15, 30];
const RATES: [usize; 7] = [1, 2, 3, 4, 5, 6, 8];

pub(super) fn parse(input: &QualityPrefs, en: bool) -> Result<StreamSettings, Failure> {
    let field = |key| {
        Failure::field(
            key,
            if en {
                "Choose a supported quality setting."
            } else {
                "请选择支持的画质参数。"
            },
        )
    };
    let settings = match input.preset.as_str() {
        "standard" => StreamSettings::new(1920, 30, 8),
        "economy" => StreamSettings::new(1280, 10, 1),
        "smooth" => StreamSettings::new(1280, 30, 5),
        "custom" => StreamSettings::new(
            input
                .edge
                .filter(|n| EDGES.contains(n))
                .ok_or_else(|| field("edge"))? as i64,
            input
                .fps
                .filter(|n| FPS.contains(n))
                .ok_or_else(|| field("fps"))? as i64,
            input
                .bitrate
                .filter(|n| RATES.contains(n))
                .ok_or_else(|| field("bitrate"))? as i64,
        ),
        _ => return Err(field("preset")),
    };
    settings
        .validate_control_values()
        .map_err(|_| field("preset"))?;
    Ok(settings)
}
fn values(preset: &str, settings: StreamSettings) -> QualityPrefs {
    QualityPrefs {
        preset: preset.to_owned(),
        edge: Some(settings.longest_edge as usize),
        fps: Some(settings.frames_per_second as usize),
        bitrate: Some(settings.megabits as usize),
    }
}

impl Preferences {
    pub fn viewer_quality(&self) -> StreamSettings {
        self.quality
            .as_ref()
            .and_then(|q| parse(q, false).ok())
            .unwrap_or(StreamSettings::new(1920, 30, 8))
    }
    pub fn host_quality(&self) -> StreamSettings {
        match self.quality.as_ref() {
            Some(q) if q.preset != "standard" => self.viewer_quality(),
            _ => StreamSettings::new(1280, 15, 3),
        }
    }
}

impl Desk {
    pub fn quality_view(&self) -> rpc::QualityState {
        let choices = [
            (
                "standard",
                self.t(
                    "默认 · 主控 1080p / 共享 720p",
                    "Default · view 1080p / share 720p",
                ),
            ),
            (
                "economy",
                self.t(
                    "省流量 · 720p / 10 fps / 1 Mbps",
                    "Economy · 720p / 10 fps / 1 Mbps",
                ),
            ),
            (
                "smooth",
                self.t(
                    "流畅 · 720p / 30 fps / 5 Mbps",
                    "Smooth · 720p / 30 fps / 5 Mbps",
                ),
            ),
            ("custom", self.t("自定义", "Custom")),
        ];
        let preset = self
            .prefs
            .quality
            .as_ref()
            .map_or("standard", |v| v.preset.as_str());
        let (background, editable, hint) = self.background_view();
        rpc::QualityState {
            quality: values(preset, self.prefs.viewer_quality()),
            presets: choices
                .into_iter()
                .map(|(id, label)| rpc::OptionName {
                    id: id.into(),
                    name: label.into(),
                })
                .collect(),
            edges: EDGES.to_vec(),
            frame_rates: FPS.to_vec(),
            bitrates: RATES.to_vec(),
            native_edge: None,
            background,
            editable,
            needs_approval: false,
            hint: Some(hint),
        }
    }
    pub fn change_quality(&mut self, op: rpc::Operation) -> Result<(), Failure> {
        match op {
            rpc::Operation::SetBackground(input) => self.save_background(input),
            rpc::Operation::SetQuality(input) => {
                let stream = parse(&input, self.prefs.english())?;
                let mut prefs = self.prefs.clone();
                prefs.quality = Some(values(&input.preset, stream));
                self.apply_preferences(prefs)?;
                self.host.live.quality(self.prefs.host_quality());
                Ok(())
            }
            _ => Err("stale".into()),
        }
    }
}

#[test]
fn quality_defaults_are_preserved_and_bad_limits_are_not_silently_clamped() {
    let mut prefs = Preferences::default();
    assert_eq!(prefs.host_quality(), StreamSettings::new(1280, 15, 3));
    assert_eq!(prefs.viewer_quality(), StreamSettings::new(1920, 30, 8));
    let custom = StreamSettings::new(1280, 30, 3);
    prefs.quality = Some(values("custom", custom));
    let saved: Preferences = serde_json::from_value(json!(prefs)).unwrap();
    assert_eq!(saved.viewer_quality(), custom);
    assert_eq!(saved.host_quality(), custom);
    for (stream, field) in [
        (StreamSettings::new(1, 10, 1), "edge"),
        (StreamSettings::new(1920, 60, 2), "fps"),
        (StreamSettings::new(1920, 30, 500), "bitrate"),
    ] {
        assert!(
            parse(&values("custom", stream), true)
                .is_err_and(|e| e.field.as_deref() == Some(field))
        );
    }
}
