use super::*;
use crate::session_microphone::Status;
use crate::share::attended::{Attended, Phase};
use quietdesk_core::invitation::ConnectionInvitation;
use rpc::{Operation, PairStep, ViewerStep};
use std::net::{IpAddr, SocketAddr};

pub(super) struct Host {
    pub live: Attended,
    pub known_prompt: Option<String>,
    record: Option<uuid::Uuid>,
    pub addresses: Vec<String>,
    code: Option<Instant>,
    qr: Option<(Instant, String, String)>,
    last_error: Option<String>,
}

impl Host {
    pub fn new(bind: SocketAddr, mic: bool, control: bool) -> Self {
        Self {
            live: Attended::new(bind, mic, control),
            known_prompt: None,
            record: None,
            addresses: vec![],
            code: None,
            qr: None,
            last_error: None,
        }
    }
    pub fn refresh(&mut self) {
        let addr = self.live.read().bind;
        self.addresses = if addr.ip().is_unspecified() {
            ConnectionInvitation::local_addresses(None)
                .into_iter()
                .filter(|s| addr.is_ipv6() || s.parse::<std::net::Ipv4Addr>().is_ok())
                .collect()
        } else {
            vec![addr.ip().to_string()]
        };
    }
    pub fn redact(&mut self) {
        self.live.close_tools();
        self.code = None;
        self.qr = None;
    }
    pub fn expire(&mut self) {
        let limit = Duration::from_secs(60);
        if self.code.is_some_and(|start| start.elapsed() >= limit) {
            self.code = None;
        }
        if self.qr.as_ref().is_some_and(|q| q.0.elapsed() >= limit) {
            self.qr = None;
        }
        if !self.live.read().active() {
            self.redact();
        }
    }
    pub fn visitor(&self) -> Option<wire::tray::Participant> {
        let active = self.live.read();
        if !active.serving() {
            return None;
        }
        let v = active.visitor.as_ref()?;
        Some(wire::tray::Participant {
            id: v.id.clone(),
            name: v
                .label
                .clone()
                .unwrap_or_else(|| v.address.ip().to_string()),
            controls: active.phase == Phase::Controlling,
        })
    }
}

impl Desk {
    pub fn check_sharing(&mut self, pipe: &mut Pipe) -> crate::Result<bool> {
        self.host.expire();
        let request = self.host.live.read().recording_request();
        let updated = request != self.host.record;
        self.host.record = request;
        if updated && request.is_some() {
            self.alert(self.t(
                "收到录制申请，请在本机共享的来访者工具中确认。",
                "Review a recording request in Sharing → Visitor tools.",
            ));
            pipe.show()?;
        }
        let distribution = self.host.live.files().poll();
        if distribution {
            if self.page != Page::Files {
                self.alert(self.t(
                    "有批量分发请求，请在文件中心处理。",
                    "Review an incoming distribution in Files.",
                ));
            }
            pipe.show()?;
        }
        let id = self.host.live.read().prompt.as_ref().map(|v| v.id.clone());
        let changed = id != self.host.known_prompt;
        if changed {
            self.host.known_prompt = id;
            if self.host.known_prompt.is_some() {
                pipe.show()?;
            }
        }
        let error = self.host.live.read().error.clone();
        if error != self.host.last_error {
            self.host.last_error = error.clone();
            if let Some(error) = error
                && self.page != Page::Sharing
            {
                self.alert(&error);
                pipe.show()?;
            }
        }
        Ok(changed || distribution || updated)
    }

    pub fn sharing(&self) -> wire::Sharing {
        let s = self.host.live.read();
        wire::Sharing {
            active: s.active(),
            working: matches!(s.phase, Phase::Preparing | Phase::Stopping),
            port: Some(s.bind.port()),
            addresses: self.host.addresses.clone(),
            viewers: self
                .host
                .visitor()
                .map(|v| {
                    format!(
                        "{} · {}",
                        v.name,
                        if v.controls {
                            self.t("控制中", "Controlling")
                        } else {
                            self.t("仅观看", "Viewing")
                        }
                    )
                })
                .into_iter()
                .collect(),
            capture: None,
            control: None,
            prompt: s.prompt.clone(),
        }
    }

    pub fn host_view(&self) -> rpc::HostState {
        let s = self.host.live.read();
        let status = match s.phase {
            Phase::Idle => self.t(
                "每次来访都需要你批准。",
                "Each visit requires your approval.",
            ),
            Phase::Preparing => self.t("正在检查当前桌面和监听端口", "Checking desktop and port"),
            Phase::Listening if !s.notice.is_empty() => {
                self.t(s.notice.trim(), "Waiting for another paired device")
            }
            Phase::Listening => self.t("等待配对连接", "Waiting for a paired device"),
            Phase::Approval => self.t("等待你确认来访请求", "Waiting for your approval"),
            Phase::Portal => self.t(
                "请在系统对话框中选择共享屏幕。",
                "Choose a screen in the system dialog.",
            ),
            Phase::Viewing => self.t("来访者仅可观看", "Viewer connected without input"),
            Phase::Controlling => self.t("来访者正在控制本机", "Viewer has control"),
            Phase::Stopping => self.t("正在停止共享", "Stopping sharing"),
        };
        let microphone = match s.mic {
            Status::Unavailable => None,
            Status::Ready => Some(self.t("会话麦克风未开启", "Session microphone is off")),
            Status::Pending => Some(self.t("等待麦克风授权", "Microphone permission pending")),
            Status::Starting => Some(self.t("正在启动会话麦克风", "Starting session microphone")),
            Status::Live => Some(self.t(
                "会话麦克风已开启，在本机应用选择 QuietDesk Session Microphone。",
                "Select QuietDesk Session Microphone in local apps.",
            )),
            Status::Muted => Some(self.t("会话麦克风已静音", "Session microphone muted")),
            Status::Stopped => Some(self.t("会话麦克风已停止", "Session microphone stopped")),
            Status::Failed => {
                Some(self.t("PipeWire 麦克风不可用", "PipeWire microphone unavailable"))
            }
            Status::SourceBusy => Some(self.t(
                "麦克风已被其他会话使用",
                "Microphone in use by another session",
            )),
        }
        .map(String::from);
        let mic_session = (s.mic != Status::Pending)
            .then(|| s.mic_id.clone())
            .flatten();
        let qr = self.host.qr.as_ref().filter(|_| self.focused && s.active());
        let endpoints = self
            .host
            .addresses
            .iter()
            .filter_map(|v| {
                let address = v.parse::<IpAddr>().ok()?;
                Some(rpc::ShareAddress {
                    address: v.clone(),
                    label: SocketAddr::new(address, s.bind.port()).to_string(),
                })
            })
            .collect();
        let visitors = self
            .host
            .visitor()
            .map(|v| rpc::LiveVisitor {
                id: v.id,
                name: v.name,
                status: status.into(),
                controls: v.controls,
                can_change: v.controls,
                tools: s.offers_tools(),
                note: false,
                display: false,
            })
            .into_iter()
            .collect();
        rpc::HostState {
            status: status.into(),
            alert: s.error.clone(),
            locked: s.running(),
            can_stop: s.running(),
            displays: vec![],
            changing_display: false,
            settings: rpc::HostOptions {
                port: s.bind.port(),
                bind: Some(s.bind.ip().to_string()),
                display: None,
                control: s.control,
                session_mic: Some(s.session_mic),
                lock_next: None,
            },
            password_needed: false,
            lock_armed: false,
            badge: self.id_badge(),
            pairing: rpc::SharingCode {
                available: s.active(),
                can_restore: false,
                endpoints,
                qr_address: qr.map(|v| v.1.clone()),
                qr: qr.map(|v| v.2.clone()),
            },
            visitors,
            trusted: vec![],
            can_present: false,
            presenting: false,
            audience: 0,
            maximum: 0,
            endpoint: None,
            applications: None,
            tools: self
                .focused
                .then(|| s.tool_panel(self.prefs.english()))
                .flatten(),
            desktop_share: Some(rpc::DesktopShare {
                wayland: s.wayland,
                microphone,
                mic_session,
                code: s
                    .key
                    .as_ref()
                    .filter(|_| self.host.code.is_some() && self.focused)
                    .map(|key| key.code()),
            }),
        }
    }

    pub fn start_sharing(&mut self) -> Result<(), Failure> {
        self.host.redact();
        self.host.refresh();
        let account = self
            .account
            .context
            .bridge
            .clone()
            .map(|b| b as Arc<dyn AccountBridge>);
        let access = account
            .as_ref()
            .and_then(|b| crate::share::access::Access::new(b.clone(), &self.account.state));
        self.host.live.quality(self.prefs.host_quality());
        if !self.host.live.start(account, self.prefs.english(), access) {
            return Err("busy".into());
        }
        Ok(())
    }

    pub fn change_sharing(&mut self, op: Operation) -> Result<(), Failure> {
        if matches!(&op, Operation::ChangeGrant(_) | Operation::HostSession(_))
            || matches!(&op,Operation::ChangeViewer(v) if v.step==ViewerStep::Tools)
        {
            return if self.focused && self.host.live.change_tools(op) {
                Ok(())
            } else {
                Err("stale".into())
            };
        }
        match op {
            Operation::ConfigureHost(settings) => {
                let value = settings.settings;
                let ip = value
                    .bind
                    .as_deref()
                    .unwrap_or_default()
                    .trim()
                    .parse::<IpAddr>()
                    .ok()
                    .filter(|ip| !ip.is_multicast())
                    .ok_or_else(|| {
                        Failure::field(
                            "bind",
                            self.t("请输入本机 IP 地址。", "Enter a local IP address."),
                        )
                    })?;
                if value.port == 0 {
                    return Err(Failure::field(
                        "port",
                        self.t("端口范围为 1 到 65535。", "Use a port from 1 to 65535."),
                    ));
                }
                let bind = SocketAddr::new(ip, value.port);
                let microphone = value.session_mic.ok_or("stale")?;
                {
                    let old = self.host.live.read();
                    if old.running()
                        && (old.bind != bind || old.session_mic != microphone || settings.start)
                    {
                        return Err("stale".into());
                    }
                }
                let mut prefs = self.prefs.clone();
                prefs.control = value.control;
                prefs.port = bind.port();
                prefs.bind = ip;
                prefs.session_mic = microphone;
                self.apply_preferences(prefs)?;
                self.host.live.configure(bind, microphone, value.control);
                self.host.refresh();
                if settings.start {
                    self.start_sharing()?;
                }
            }
            Operation::EndHost if self.host.live.read().running() => {
                self.host.live.stop();
                self.host.redact();
            }
            Operation::RevealPairing(value) if self.host.live.read().active() && self.focused => {
                self.host.code = value.enabled.then(Instant::now);
            }
            Operation::SetPairing(input) => {
                if input.step == PairStep::HideQr {
                    self.host.qr = None;
                    return Ok(());
                }
                if !self.focused || input.secret.is_some() {
                    return Err("stale".into());
                }
                let (key, port) = {
                    let s = self.host.live.read();
                    (s.key.clone().ok_or("stale")?, s.bind.port())
                };
                if input.step == PairStep::Copy {
                    return self.copy(&key.code());
                }
                let address = input
                    .address
                    .filter(|s| self.host.addresses.contains(s))
                    .ok_or("stale")?;
                if input.port != Some(port) {
                    return Err("stale".into());
                }
                let link = ConnectionInvitation::new(&address, port, &key)
                    .map_err(|_| "stale")?
                    .text();
                match input.step {
                    PairStep::CopyInvite => self.copy(&link)?,
                    PairStep::ShowQr => {
                        self.host.qr =
                            Some((Instant::now(), address, profile::qr(&link).ok_or("failed")?))
                    }
                    _ => return Err("stale".into()),
                }
            }
            Operation::ChangeViewer(request) => {
                let withdraw = match request.step {
                    ViewerStep::Disconnect => false,
                    ViewerStep::Withdraw
                        if request.expected_owner.as_ref() == Some(&request.id) =>
                    {
                        true
                    }
                    _ => return Err("stale".into()),
                };
                if !self.host.live.visitor(&request.id, withdraw) {
                    return Err("stale".into());
                }
            }
            _ => return Err("stale".into()),
        }
        Ok(())
    }
}
