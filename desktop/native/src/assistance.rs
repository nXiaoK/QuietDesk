//! Shared Windows/Linux temporary-assistance controller. Only the native
//! viewer sees a loopback port and the ephemeral TLS key. The UI cannot
//! supply an invite ID, relay endpoint, permission or session credential.
use quietdesk_core::{account::AccountBridge, qr::QrMatrix};
use quietdesk_workspace_protocol::rpc::{AssistRequest, AssistState, AssistStep, Failure};
use std::{
    sync::Arc,
    time::{Duration, Instant},
};
use tokio::sync::{oneshot, watch};
use uuid::Uuid;
mod monitor;
pub use monitor::Endpoint;

/// Tie every device request, including retry and close, to the account
/// and directory generation that owned the workspace page.
pub struct Account {
    pub bridge: Arc<dyn AccountBridge>,
    pub server: String,
    pub account: Uuid,
    pub device: Uuid,
    pub generation: u64,
}

impl AccountBridge for Account {
    fn request(
        &self,
        op: &str,
        params: serde_json::Value,
    ) -> Result<serde_json::Value, quietdesk_core::account::AccountBridgeError> {
        let s = self
            .bridge
            .request("account.state", serde_json::json!({}))?;
        if s["phase"] != "loggedIn"
            || s["account"]["id"] != self.account.to_string()
            || s["device"]["uuid"] != self.device.to_string()
            || s["server"]["url"] != self.server
            || s["directoryEpoch"] != self.generation
            || s["server"]["features"]["temporaryAssist"] != true
        {
            return Err(quietdesk_core::account::AccountBridgeError {
                code: "not_allowed".into(),
                message: "Account changed".into(),
            });
        }
        self.bridge.request(op, params)
    }
}

const PREFIX: &str = "quietdesk-assist:";
fn normalize(code: &str) -> Option<String> {
    let text = code.trim();
    if !text.is_ascii() || text.len() > 80 {
        return None;
    }
    let clean = text
        .strip_prefix(PREFIX)
        .map(str::to_owned)
        .unwrap_or_else(|| text.replace([' ', '-'], "").to_ascii_uppercase());
    (clean.len() == 16
        && clean
            .bytes()
            .all(|c| b"23456789ABCDEFGHJKLMNPQRSTUVWXYZ".contains(&c)))
    .then_some(clean)
}

#[derive(Default, Clone, Copy, PartialEq, Eq)]
pub struct Media {
    pub viewing: bool,
    pub control: bool,
    pub camera: bool,
}
#[derive(Default, Clone, Copy, PartialEq, Eq)]
enum Phase {
    #[default]
    Idle,
    Connecting,
    Waiting,
    Confirming,
    Opening,
    Live,
    Ended,
    Failed,
    Refused,
    Revoked,
    Expired,
    Invalid,
    Unavailable,
}
impl Phase {
    fn active(self) -> bool {
        matches!(
            self,
            Self::Connecting | Self::Waiting | Self::Confirming | Self::Opening | Self::Live
        )
    }
    fn status(self, en: bool, media: Media) -> String {
        let (zh, english) = match self {
            Self::Idle => (
                "领取求助者提供的协助码，或生成邀请。",
                "Claim a code from the requester or generate an invitation.",
            ),
            Self::Connecting => ("正在连接账号服务…", "Connecting to the account service…"),
            Self::Waiting => (
                "等待求助者领取邀请",
                "Waiting for the requester to claim the invitation",
            ),
            Self::Confirming => (
                "等待求助者在现场同意",
                "Waiting for consent on the remote device",
            ),
            Self::Opening => ("正在建立加密会话…", "Opening an encrypted session…"),
            Self::Live if media.camera => ("现场摄像协助已连接", "Field camera connected"),
            Self::Live if media.control => {
                ("键鼠控制已获批准", "Keyboard and mouse control granted")
            }
            Self::Live => ("仅观看", "View only"),
            Self::Ended => ("协助已结束", "Assistance ended"),
            Self::Failed => (
                "无法建立协助，请检查账号服务与中继状态。",
                "Cannot open assistance. Check the account service and relay.",
            ),
            Self::Refused => ("求助者已拒绝邀请", "The requester declined the invitation"),
            Self::Revoked => ("邀请已撤回", "The invitation was revoked"),
            Self::Expired => ("协助授权已过期", "Assistance expired"),
            Self::Invalid => (
                "协助码已失效或已被领取。",
                "This code has expired or has already been claimed.",
            ),
            Self::Unavailable => (
                "请登录并确认账号服务已开启临时协助。",
                "Sign in and check that the service allows temporary assistance.",
            ),
        };
        if en { english } else { zh }.into()
    }
}
/// A receipt can cross the private viewer pipe, never the workspace RPC.
#[derive(Clone, Debug, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub struct Receipt {
    pub session: Uuid,
    pub name: Option<String>,
    pub usage: quietdesk_core::account_relay::RelayUsage,
}

impl Receipt {
    fn from_helper(session: Uuid, raw: Option<&serde_json::Value>) -> Option<Self> {
        let raw = raw?;
        if session.is_nil() || raw["session"].as_str()?.parse::<Uuid>().ok()? != session {
            return None;
        }
        let state = &raw["usage"];
        Some(Self {
            session,
            name: raw["name"]
                .as_str()
                .filter(|name| name.chars().count() <= 64 && !name.chars().any(char::is_control))
                .map(str::to_owned),
            usage: quietdesk_core::account_relay::RelayUsage::parse(
                state,
                state["platform"].as_bool()?,
            )?,
        })
    }
}

struct Progress {
    receipt: Option<Receipt>,
    phase: Phase,
    code: Option<String>,
    until: Option<Instant>,
}
struct Run {
    id: String,
    status: watch::Receiver<Progress>,
    endpoint: oneshot::Receiver<Endpoint>,
    _stop: oneshot::Sender<()>,
    presented: bool,
    reveal: Option<Instant>,
}

#[derive(Default)]
pub struct Controller {
    run: Option<Run>,
    phase: Phase,
    media: Media,
}
pub enum Effect {
    None,
    Copy(String),
    Focus,
    Stop,
}
pub enum Update {
    Unchanged,
    Stop,
    Open(Endpoint),
}

impl Controller {
    pub fn receipt(&self) -> Option<Receipt> {
        let run = self.run.as_ref().filter(|run| run.presented)?;
        let status = run.status.borrow();
        if !status.phase.active() || status.until.is_none_or(|time| time <= Instant::now()) {
            return None;
        }
        status.receipt.clone()
    }

    pub fn active(&self) -> bool {
        self.run.is_some()
    }
    pub fn blur(&mut self) {
        if let Some(run) = &mut self.run {
            run.reveal = None;
        }
    }
    pub fn stop(&mut self) {
        self.run = None;
        self.phase = Phase::Ended;
        self.media = Media::default();
    }
    pub fn update(&mut self, available: bool, picture: Option<Media>) -> Update {
        let Some(run) = self.run.as_mut() else {
            return Update::Unchanged;
        };
        let (mut phase, deadline) = {
            let status = run.status.borrow();
            (status.phase, status.until)
        };
        if !available {
            phase = Phase::Unavailable;
        } else if deadline.is_some_and(|end| end <= Instant::now()) {
            phase = Phase::Expired;
        } else if phase.active()
            && (run.status.has_changed().is_err() || run.presented && picture.is_none())
        {
            phase = Phase::Ended;
        }
        if !phase.active() {
            self.stop();
            self.phase = phase;
            return Update::Stop;
        }
        self.phase = phase;
        if phase != Phase::Waiting {
            run.reveal = None;
        }
        if run.presented {
            self.media = picture.unwrap_or_default();
            if self.media.viewing || self.media.camera {
                self.phase = Phase::Live;
            }
        } else if deadline.is_some()
            && let Ok(endpoint) = run.endpoint.try_recv()
        {
            run.presented = true;
            return Update::Open(endpoint);
        }
        Update::Unchanged
    }

    fn invitation(&self) -> Option<String> {
        let status = self.run.as_ref()?.status.borrow();
        if status.phase != Phase::Waiting {
            return None;
        }
        status.code.clone()
    }
    pub fn view(&self, available: bool, focused: bool, en: bool) -> AssistState {
        let code = self.invitation().filter(|_| available);
        let qr = code
            .as_deref()
            .filter(|_| {
                focused
                    && self
                        .run
                        .as_ref()
                        .and_then(|r| r.reveal)
                        .is_some_and(|start| start.elapsed() < Duration::from_secs(60))
            })
            .and_then(|code| QrMatrix::encode_bytes(format!("{PREFIX}{code}").as_bytes()).ok())
            .map(|matrix| {
                let n = matrix.size();
                (0..n * n)
                    .map(|k| if matrix.get(k % n, k / n) { '1' } else { '0' })
                    .collect()
            });
        let status = if available {
            self.phase
        } else {
            Phase::Unavailable
        }
        .status(en, self.media);
        AssistState {
            available,
            status,
            current: self.run.as_ref().map(|r| r.id.clone()),
            invitation: code.is_some(),
            qr,
            viewing: self.media.viewing,
            control: self.media.control,
            camera: self.media.camera,
        }
    }
    pub fn action(
        &mut self,
        input: AssistRequest,
        account: Option<Account>,
        focused: bool,
        en: bool,
    ) -> Result<Effect, Failure> {
        if self.run.as_ref().map(|r| &r.id) != input.current.as_ref() {
            return Err("stale".into());
        }
        if input.step == AssistStep::Stop && self.active() {
            self.stop();
            return Ok(Effect::Stop);
        }
        if input.step == AssistStep::Hide {
            self.blur();
            return Ok(Effect::None);
        }
        let account = account.filter(|_| focused).ok_or("stale")?;
        match input.step {
            AssistStep::Create | AssistStep::Claim if !self.active() => {
                let claim = if input.step == AssistStep::Claim {
                    Some(input.code.as_deref().and_then(normalize).ok_or_else(|| {
                        Failure::field(
                            "code",
                            if en {
                                "Enter a valid 16-character invitation code."
                            } else {
                                "请输入有效的 16 位协助码。"
                            },
                        )
                    })?)
                } else {
                    None
                };
                self.run = Some(monitor::start(Arc::new(account), claim)?);
                self.phase = Phase::Connecting;
            }
            AssistStep::Copy => return Ok(Effect::Copy(self.invitation().ok_or("stale")?)),
            AssistStep::Reveal if self.invitation().is_some() => {
                self.run.as_mut().ok_or("stale")?.reveal = Some(Instant::now());
            }
            AssistStep::Present if self.media.viewing || self.media.camera => {
                return Ok(Effect::Focus);
            }
            _ => return Err("stale".into()),
        }
        Ok(Effect::None)
    }
}

#[cfg(test)]
mod tests;
