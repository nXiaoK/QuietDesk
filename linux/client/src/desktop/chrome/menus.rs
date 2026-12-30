use super::*;

pub(super) struct Menu {
    pub title: String,
    pub rows: Vec<Row>,
}
pub(super) struct Row {
    pub label: String,
    pub detail: String,
    pub icon: i32,
    pub action: Action,
    pub enabled: bool,
    pub strong: bool,
}
impl Menu {
    pub(super) fn new(title: &str) -> Self {
        Self {
            title: title.into(),
            rows: vec![],
        }
    }
    pub(super) fn row(&mut self, label: &str, icon: i32, action: Action, enabled: bool) {
        self.rows.push(Row {
            label: label.into(),
            detail: String::new(),
            icon,
            action,
            enabled,
            strong: false,
        });
    }
    pub(super) fn toggle(&mut self, label: &str, action: Action, on: bool, enabled: bool) {
        self.row(label, if on { 9 } else { 0 }, action, enabled);
    }
    pub(super) fn relays(&mut self, menu: &quietdesk_core::relay_choice::Menu, en: bool) {
        use quietdesk_core::relay_choice::Phase;
        use quietdesk_desktop_native::session::relays::{action, description};
        let phase = menu.phase;
        let cancel = matches!(phase, Phase::Loading | Phase::Preparing);
        let title = if phase == Phase::Ready {
            if en {
                "Refresh relays"
            } else {
                "刷新可用节点"
            }
        } else {
            action(phase, en)
        };
        self.row(
            title,
            0,
            if cancel {
                Action::CancelRelay
            } else {
                Action::LoadRelays
            },
            phase != Phase::Switching,
        );
        if phase != Phase::Ready {
            return;
        }
        if !menu.options.iter().any(|item| !item.current) {
            self.title(if en {
                "No other relays available"
            } else {
                "暂无其他可用节点"
            });
            return;
        }
        self.title(if en {
            "This session only. Video will pause briefly."
        } else {
            "仅本次会话生效，切换时画面会短暂中断。"
        });
        for item in &menu.options {
            let (label, detail) = description(item, en);
            let mut key = [0; 25];
            let Some(raw) = key.get_mut(..item.key.len()) else {
                continue;
            };
            raw.copy_from_slice(item.key.as_bytes());
            self.rows.push(Row {
                label,
                detail,
                icon: if item.current { 9 } else { 0 },
                action: Action::SelectRelay(key),
                enabled: !item.current,
                strong: false,
            });
        }
    }

    fn detail(&mut self, label: &str, value: &str) {
        if !value.is_empty() {
            self.rows.push(Row {
                label: label.into(),
                detail: value.into(),
                icon: 0,
                action: Action::Nothing,
                enabled: true,
                strong: false,
            });
        }
    }
    pub(super) fn title(&mut self, label: &str) {
        self.rows.push(Row {
            label: label.into(),
            detail: String::new(),
            icon: 0,
            action: Action::Nothing,
            enabled: true,
            strong: true,
        })
    }
}
fn limits(s: StreamSettings, en: bool) -> String {
    if en && s.longest_edge == StreamSettings::NATIVE_LONGEST_EDGE {
        format!("Native / {} fps / {} Mbps", s.frames_per_second, s.megabits)
    } else {
        s.summary()
    }
}

impl Chrome {
    pub(super) fn menu(&self, panel: Panel, v: &View, d: &Device<'_>, summary: &Summary) -> Menu {
        use Action::*;
        let en = v.controls.english;
        let t = |zh, english| if en { english } else { zh };
        let state = &v.controls;
        let protection = state.protection;
        let desktop = v.desktop_target();
        match panel {
            Panel::Security => {
                let mut m = Menu::new(protection.shield().title(en));
                for effect in Effect::ALL {
                    m.toggle(
                        effect.title(en),
                        Protect(effect),
                        protection.checked(effect),
                        protection.enabled(effect, v.can_protect()),
                    );
                }
                m.row(
                    t("立即锁定被控端…", "Lock host now…"),
                    4,
                    Lock,
                    v.can_lock(),
                );
                m
            }
            Panel::Displays => {
                let mut m = Menu::new(t("显示器", "Displays"));
                for (i, display) in state.displays.iter().enumerate() {
                    let mut name = clean(&display.name, 60);
                    if name.is_empty() {
                        name = format!("{} {}", t("显示器", "Display"), i + 1);
                    }
                    let label = format!("{name} · {} × {}", display.width, display.height);
                    m.toggle(
                        &label,
                        Display(display.id, state.revision),
                        Some(display.id) == state.selected,
                        desktop && state.pending.is_none(),
                    );
                }
                m
            }
            Panel::Route => {
                let mut m = Menu::new(t("实时线路与用量", "Connection & usage"));
                if summary.warning {
                    m.title(t("已进入最后一段额度", "Last available quota segment"))
                }
                m.detail(t("线路", "Route"), &summary.name);
                m.detail(t("用量", "Usage"), &summary.charge);
                if let Some(picker) = &v.picker
                    && let Some(menu) = picker.menu()
                {
                    m.relays(&menu, en)
                }
                for (k, value) in &summary.details {
                    m.detail(k, value)
                }
                if summary.reserved_estimate {
                    m.title(t(
                        "余额估算含预留未用额度",
                        "Balance includes unused reservations",
                    ))
                }
                if let Some(f) = &v.frame {
                    m.detail(t("画面", "Picture"), &format!("{} × {}", f.width, f.height));
                    let decoder = if en {
                        f.decoder
                            .replace("软件解码", "software")
                            .replace("现场摄像", "camera")
                    } else {
                        f.decoder.into()
                    };
                    m.detail(t("解码", "Decoder"), &decoder);
                }
                m.detail(t("窗口系统", "Window system"), d.video);
                if v.audio_enabled
                    && let Some(audio) = d.audio
                {
                    m.detail(t("声音输出", "Audio output"), audio)
                }
                m
            }
            Panel::Sound => {
                let mut m = Menu::new(t("声音与控制", "Sound & control"));
                let audio = desktop && v.remote_audio && d.audio.is_some() && !v.audio_pending;
                m.toggle(
                    if v.audio_pending {
                        t("正在切换远端声音…", "Changing remote sound…")
                    } else {
                        t("播放远端系统声音", "Play remote system sound")
                    },
                    Shortcut(3),
                    v.audio_enabled,
                    audio,
                );
                m.row(
                    t("选择声音输出…", "Choose output device…"),
                    5,
                    Shortcut(6),
                    audio,
                );
                let mic = v.microphone.lock().unwrap().status;
                let label = if mic.in_use() {
                    t("停止会话麦克风", "Stop session microphone")
                } else {
                    t("请求会话麦克风", "Request session microphone")
                };
                m.row(
                    label,
                    6,
                    Shortcut(7),
                    desktop && mic != MicStatus::Unavailable,
                );
                m.toggle(
                    t("静音本机麦克风", "Mute local microphone"),
                    Shortcut(8),
                    mic == MicStatus::Muted,
                    desktop && matches!(mic, MicStatus::Live | MicStatus::Muted),
                );
                if mic != MicStatus::Unavailable {
                    let s = if en {
                        match mic {
                            MicStatus::Live => "Sending microphone sound",
                            MicStatus::Muted => "Microphone muted",
                            MicStatus::Pending => "Waiting for host approval",
                            MicStatus::Starting => "Starting microphone…",
                            MicStatus::Failed => "PipeWire microphone unavailable",
                            MicStatus::SourceBusy => "Microphone in use",
                            _ => "Microphone off",
                        }
                    } else {
                        mic.viewer_label().split(" · ").next().unwrap_or_default()
                    };
                    m.title(s);
                }
                m.row(
                    t("画质与编码", "Quality & video"),
                    16,
                    Toggle(Panel::Quality),
                    v.connected,
                );
                m.toggle(
                    t("仅观看", "View only"),
                    Watch,
                    state.watch || !v.can_control,
                    v.connected && v.can_control,
                );
                m.row(
                    t("切换远端输入法", "Switch remote input source"),
                    0,
                    SwitchInput,
                    v.input_allowed() && state.input_actions,
                );
                m.toggle(
                    t("显示实际像素", "Actual pixels"),
                    Shortcut(2),
                    d.actual,
                    true,
                );
                m.toggle(t("全屏", "Full screen"), FullScreen, d.full, true);
                m.toggle(
                    t("全屏固定顶栏", "Pin toolbar in full screen"),
                    PinToolbar,
                    self.pinned,
                    true,
                );
                m.row(t("查看快捷键", "Shortcuts"), 0, Shortcut(1), true);
                m
            }
            Panel::Quality => {
                let mut m = Menu::new(t("画质与编码", "Quality & video"));
                if let Some(s) = state.quality {
                    m.detail(t("已协商", "Negotiated"), &limits(s, en))
                }
                if state.changing_quality {
                    m.title(t("等待画质确认…", "Waiting for the host…"))
                }
                for (i, (zh, english, s)) in QUALITIES.iter().enumerate() {
                    m.toggle(
                        &format!("{} · {}", t(zh, english), limits(*s, en)),
                        Quality(i),
                        state.quality == Some(*s),
                        state.live_quality && !state.changing_quality,
                    );
                }
                m.row(
                    t("返回声音与控制", "Back to sound & control"),
                    0,
                    Toggle(Panel::Sound),
                    true,
                );
                m
            }
            Panel::Tools => self.tool_rows(v),
        }
    }
}
