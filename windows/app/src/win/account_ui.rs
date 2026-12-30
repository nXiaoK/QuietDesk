use super::account::{Account, Membership, Phase, Snapshot};
use quietdesk_core::account::{AccountBridge, AccountBridgeError};
use serde_json::Value;
use std::sync::mpsc;
use std::thread;
use uuid::Uuid;

type IdChoices = (&'static str, &'static [(&'static str, &'static str)]);

pub(super) const ID_CHOICES: [IdChoices; 4] = [
    ("permission", &[("all", "同账号直连，其他人凭验证码"), ("confirm", "其他人验证后仍需本机同意"), ("accountOnly", "仅同账号设备"), ("none", "全部禁止")]),
    ("verify", &[("temp", "仅临时验证码"), ("fixed", "仅固定密码"), ("both", "两者皆可")]),
    ("codeStyle", &[("digits6", "6 位数字"), ("alnum6", "6 位字母数字"), ("alnum8", "8 位字母数字")]),
    ("rotate", &[("manual", "手动"), ("afterSession", "每次远控结束后"), ("hourly", "每小时"), ("12h", "每 12 小时"), ("daily", "每日")]),
];

#[derive(Clone, Debug)]
pub(super) enum Action {
    Update,
    Telemetry(Membership),
    IdSetting,
    IdLists { owner: Membership, updated: bool },
    IdReport(Membership),
    Probe(String),
    Web,
    LineWeb(Membership),
}

impl Action {
    fn is_id(&self) -> bool {
        matches!(self, Self::IdSetting | Self::IdLists { .. } | Self::IdReport(_))
    }
}

type Done = (Action, Result<Value, AccountBridgeError>);

pub(super) struct Ui {
    queue: mpsc::Sender<Done>,
    result: mpsc::Receiver<Done>,
    pub dirty: bool,
    pub pin: Option<(String, String)>,
    pub message: String,
    pub id_message: String,
    pub id_lists: Option<(Membership, super::account_id_ui::Lists)>,
}

impl Default for Ui {
    fn default() -> Self {
        let (queue, result) = mpsc::channel();
        Self { queue, result, dirty: false, pin: None, message: String::new(), id_message: String::new(), id_lists: None }
    }
}

#[derive(Clone, PartialEq)]
pub(super) struct LoginIdentity {
    server: String,
    device: Uuid,
    user: Option<Uuid>,
    epoch: u64,
    helper: u64,
    phase: Phase,
}

impl LoginIdentity {
    pub(super) fn from(snapshot: &Snapshot) -> Self {
        Self {
            server: snapshot.server.url.clone(),
            device: snapshot.device.uuid,
            user: snapshot.account.as_ref().map(|user| user.id),
            epoch: snapshot.directory_epoch,
            helper: snapshot.helper_generation,
            phase: snapshot.phase,
        }
    }
}

impl Ui {
    pub fn begin(&mut self, account: Account, operation: &'static str, params: Value, action: Action) {
        self.begin_scoped(account, operation, params, action, None);
    }

    pub(super) fn begin_scoped(&mut self, account: Account, operation: &'static str, params: Value, action: Action, identity: Option<LoginIdentity>) {
        if self.dirty {
            return;
        }
        self.dirty = true;
        let id_action = action.is_id();
        if id_action {
            self.id_message = "正在更新设备 ID 设置…".into();
        } else {
            self.message = "正在处理账号请求…".into();
        }
        let queue = self.queue.clone();
        if thread::Builder::new()
            .name("quietdesk-account-command".into())
            .spawn(move || {
                let owner = match &action {
                    Action::IdLists { owner, .. } | Action::IdReport(owner) | Action::Telemetry(owner) | Action::LineWeb(owner) => Some(owner),
                    _ => None,
                };
                let response = if identity.is_some() && account.current_snapshot().map(|state| LoginIdentity::from(&state)) != identity
                    || owner.is_some() && account.snapshot().and_then(|state| state.membership()).as_ref() != owner
                {
                    Err(AccountBridgeError { code: "not_logged_in".into(), message: "本机账号会话已更换".into() })
                } else {
                    account.request(operation, params)
                };
                let _ = queue.send((action, response));
                account.wake();
            })
            .is_err()
        {
            let target = if id_action { &mut self.id_message } else { &mut self.message };
            *target = "无法启动账号请求线程".into();
            self.dirty = false;
        }
    }

    pub fn poll(&mut self) -> Option<Done> {
        let reply = self.result.try_recv().ok()?;
        self.dirty = false;
        let target = if reply.0.is_id() { &mut self.id_message } else { &mut self.message };
        *target = reply.1.as_ref().err().map(|error| error.message.clone()).unwrap_or_default();
        Some(reply)
    }
}

#[test]
fn account_commands_are_scoped_to_the_installation_helper_and_directory_even_while_logged_out() {
    let initial = Snapshot::default();
    let expected = LoginIdentity::from(&initial);
    let mut current = initial.clone();
    current.server.url = "https://other.invalid".into();
    assert!(LoginIdentity::from(&current) != expected);
    current = initial.clone();
    current.device.uuid = Uuid::new_v4();
    assert!(LoginIdentity::from(&current) != expected);
    current = initial.clone();
    current.phase = Phase::LoggingIn;
    assert!(LoginIdentity::from(&current) != expected);
    current = initial.clone();
    current.directory_epoch += 1;
    assert!(LoginIdentity::from(&current) != expected);
    current = initial.clone();
    current.helper_generation += 1;
    assert!(LoginIdentity::from(&current) != expected);
    current = initial;
    current.rev += 1;
    assert!(LoginIdentity::from(&current) == expected);
}
