use super::*;
use quietdesk_desktop_native::account as checked;
use rpc::{AccountSharing, AccountStep as Step, Operation};
use std::ffi::{CString, c_char};
use std::sync::mpsc::{self, Receiver, TryRecvError};

unsafe extern "C" {
    fn qd_open_resource(address: *const c_char, folder: i32) -> i32;
    fn qd_copy_text(value: *const c_char);
}

#[derive(Default)]
pub(super) struct Profile {
    pub notes: notes::Notes,
    pub identity: identity::Policy,
    pin: Option<rpc::ServerIdentity>,
    enrollment: Option<(String, i64, String)>,
    approval: Option<(String, rpc::OptionName)>,
    reveal: bool,
}
impl Profile {
    pub fn blur(&mut self) {
        self.reveal = false;
        self.identity.blur();
        self.enrollment = None;
    }
}
pub(super) enum Task {
    Roster,
    Report,
    Notes(u64, bool),
    Update,
    Probe(String),
    Enrollment,
    Lookup(String),
    Web,
    ReportSetting(bool),
    Logout,
}
pub(super) struct Pending {
    scope: String,
    task: Task,
    reply: Receiver<Result<Value, String>>,
}

fn text(v: &Value) -> String {
    v.as_str().unwrap_or_default().into()
}

pub(super) fn qr(link: &str) -> Option<String> {
    let matrix = quietdesk_core::qr::QrMatrix::encode_bytes(link.as_bytes()).ok()?;
    let mut bits = String::with_capacity(matrix.size().pow(2));
    for y in 0..matrix.size() {
        for x in 0..matrix.size() {
            bits.push(if matrix.get(x, y) { '1' } else { '0' });
        }
    }
    Some(bits)
}

fn telemetry(state: &Value) -> Vec<rpc::TelemetrySetting> {
    [
        (
            AccountSharing::Connections,
            "connectionReports",
            "connectionReportRevision",
        ),
        (
            AccountSharing::Incidents,
            "clientIncidents",
            "telemetryRevision",
        ),
    ]
    .into_iter()
    .filter_map(|(kind, feature, field)| {
        let enabled = state[field]
            .as_str()
            .is_some_and(quietdesk_core::connection_report::valid_revision);
        let can_enable = state["server"]["features"][feature] == true;
        (enabled || can_enable).then_some(rpc::TelemetrySetting {
            kind,
            enabled,
            can_enable,
        })
    })
    .collect()
}

pub fn resource(text: &str, folder: bool) -> Result<(), Failure> {
    let value = CString::new(text).map_err(|_| "stale")?;
    if unsafe { qd_open_resource(value.as_ptr(), i32::from(folder)) } == 0 {
        return Err("failed".into());
    }
    Ok(())
}

fn web_allowed(origin: &str, url: &str) -> bool {
    let origin = origin.trim_end_matches('/');
    !url.contains(['\\', '\r', '\n', '\0'])
        && checked::server(origin, true).is_ok()
        && url
            .strip_prefix(origin)
            .is_some_and(|rest| rest.starts_with('/') && !rest.starts_with("//"))
}

impl Desk {
    pub fn copy(&mut self, value: &str) -> Result<(), Failure> {
        if !self.focused || value.is_empty() {
            return Err("stale".into());
        }
        let value = CString::new(value).map_err(|_| "stale")?;
        unsafe { qd_copy_text(value.as_ptr()) };
        self.message = Some(self.t("已复制", "Copied").into());
        Ok(())
    }

    fn web(&self, url: &str) -> Result<(), Failure> {
        let origin = text(&self.account.state["server"]["webURL"]);
        if !web_allowed(&origin, url) {
            return Err("stale".into());
        }
        resource(url, false)
    }

    pub fn submit(&mut self, (name, params): checked::Request, task: Task) -> Result<(), Failure> {
        if self.pending.is_some() {
            return Err("busy".into());
        }
        let context = self.account.context.clone();
        if context.bridge.is_none() {
            return Err("offline".into());
        }
        let en = self.prefs.english();
        let (tx, reply) = mpsc::channel();
        std::thread::Builder::new()
            .name("workspace-account".into())
            .spawn(move || {
                let result = context.request(name, params, en);
                let _ = tx.send(result);
            })
            .map_err(|_| "failed")?;
        self.pending = Some(Pending {
            scope: self.scope.clone(),
            task,
            reply,
        });
        Ok(())
    }

    pub fn poll_task(&mut self) -> bool {
        if self
            .profile
            .enrollment
            .as_ref()
            .is_some_and(|v| v.1 <= now())
        {
            self.profile.blur();
            return true;
        }
        let Some(pending) = &self.pending else {
            return false;
        };
        let result = match pending.reply.try_recv() {
            Err(TryRecvError::Empty) => return false,
            Err(TryRecvError::Disconnected) => Err(self
                .t("账号操作已中断", "Account operation interrupted")
                .into()),
            Ok(reply) => reply,
        };
        let pending = self.pending.take().unwrap();
        self.account.refresh();
        if result.is_ok()
            && let Some(bridge) = &self.account.context.bridge
        {
            match pending.task {
                Task::Logout => {
                    let _ = bridge.set_reporting_hint(false);
                }
                Task::ReportSetting(value) => {
                    let _ = bridge.set_reporting_hint(value);
                }
                _ => {}
            }
        }
        if self.scope == pending.scope {
            match result {
                Err(error) => self.warning = Some(error),
                Ok(value) => {
                    if !self.complete(pending.task, &value) {
                        self.warning = Some(
                            self.t(
                                "返回信息已失效，请刷新。",
                                "The response expired. Please refresh.",
                            )
                            .into(),
                        );
                    }
                }
            }
        }
        true
    }

    fn complete(&mut self, task: Task, data: &Value) -> bool {
        match task {
            Task::Roster => return self.profile.identity.load(data),
            Task::Report => self.message = Some(self.t("举报已提交。", "Report submitted.").into()),
            Task::Notes(epoch, refresh) => return self.note_reply(epoch, refresh, data),
            Task::Web => return self.web(&text(&data["url"])).is_ok(),
            Task::Probe(url) if data["needsPin"] == true => {
                let fingerprint = text(&data["fingerprint"]);
                if fingerprint.is_empty() {
                    return false;
                }
                self.profile.pin = Some(rpc::ServerIdentity { url, fingerprint });
                self.scope = token();
            }
            Task::Enrollment if self.profile.reveal && self.focused => {
                let link = text(&data["link"]);
                let expiry = data["expiresAt"].as_i64().unwrap_or(0);
                if expiry <= now() || checked::link(&link, true).is_err() {
                    return false;
                }
                self.profile.enrollment = Some((link, expiry, token()));
            }
            Task::Lookup(code) => {
                let name = ["name", "platform", "model", "ip"]
                    .into_iter()
                    .map(|k| clean(&data["device"][k]))
                    .filter(|s| !s.is_empty())
                    .collect::<Vec<_>>()
                    .join(" · ");
                if name.is_empty() {
                    return false;
                }
                self.profile.approval = Some((code, rpc::OptionName { id: token(), name }));
            }
            _ => {}
        }
        true
    }

    fn login_view(&self) -> rpc::AccountLogin {
        let s = &self.account.state;
        let server = &s["server"];
        let login = &s["login"];
        let url = text(&server["url"]);
        let pending = s["phase"] == "loggingIn";
        let web = !text(&server["webURL"]).is_empty();
        rpc::AccountLogin {
            configured: !url.is_empty(),
            can_clear: !url.is_empty(),
            url,
            pending,
            verify: web && !text(&login["webURL"]).is_empty(),
            register: web && matches!(server["registration"].as_str(), Some("open" | "invite")),
            forgot: web,
            code: (pending && login["stage"] == "deviceCode").then(|| clean(&login["userCode"])),
            message: pending.then(|| clean(&login["message"])),
            expires: login["expiresAt"].as_i64().filter(|v| *v > 0),
            pin: self.profile.pin.clone(),
            hint: None,
        }
    }

    pub fn account_view(&self) -> rpc::AccountState {
        let state = &self.account.state;
        let profile =
            matches!(state["phase"].as_str(), Some("loggedIn" | "suspended")).then(|| {
                let local = &state["device"];
                let devices = state["devices"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|p| {
                        let id = peer_id(p)?;
                        let me = p["self"] == true || p["uuid"] == local["uuid"];
                        Some(rpc::AccountDevice {
                            id: id.to_string(),
                            name: clean(&p["name"]),
                            nid: device_id(p).unwrap_or_default(),
                            platform: clean(&p["platform"]),
                            local: me,
                            inspect: (!me && p["representedBy"].is_null())
                                .then(|| self.identity(id)),
                        })
                    })
                    .collect();
                rpc::AccountProfile {
                    name: self.account.name().unwrap_or_default(),
                    server: text(&state["server"]["url"]),
                    device: clean(&local["name"]),
                    nid: device_id(local),
                    suspended: state["phase"] == "suspended",
                    online: state["server"]["reachable"] == true,
                    direct: None,
                    devices,
                    telemetry: telemetry(state),
                    enrollment: self
                        .profile
                        .enrollment
                        .as_ref()
                        .map(|(link, expires, key)| rpc::EnrollmentQR {
                            key: key.clone(),
                            expires: *expires,
                            qr: qr(link),
                        }),
                    approval: self.profile.approval.as_ref().map(|(_, p)| p.clone()),
                    book: self.book.profile(self.prefs.english()),
                    notes: self.profile.notes.view(state),
                }
            });
        let notices = state["notices"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|n| {
                Some(rpc::OptionName {
                    id: n["id"].as_str()?.into(),
                    name: clean(&n["text"]),
                })
            })
            .collect();
        rpc::AccountState {
            busy: self.pending.is_some() || self.account.waiting,
            unavailable: self.account.disconnected,
            login: profile.is_none().then(|| self.login_view()),
            profile,
            notices,
            error: state["login"]["error"]["message"]
                .as_str()
                .filter(|s| !s.is_empty())
                .map(|s| {
                    if self.prefs.english() {
                        "Sign-in failed. Check your credentials.".into()
                    } else {
                        s.into()
                    }
                }),
            status: None,
        }
    }

    fn login_action(&mut self, operation: Operation) -> Result<(), Failure> {
        let login = self.login_view();
        if let Operation::AccountAction(ref input) = operation {
            let web = text(&self.account.state["server"]["webURL"]);
            let origin = web.trim_end_matches('/');
            match input.step {
                Step::CancelLogin if login.pending => {
                    return self.submit(("account.login.cancel", json!({})), Task::Update);
                }
                Step::Verify if login.verify => {
                    return self.web(&text(&self.account.state["login"]["webURL"]));
                }
                Step::Register if login.register && !login.pending && login.pin.is_none() => {
                    return self.web(&format!("{origin}/register"));
                }
                Step::Forgot if login.forgot && !login.pending && login.pin.is_none() => {
                    return self.web(&format!("{origin}/forgot"));
                }
                Step::Reject if login.pin.is_some() => {
                    self.profile.pin = None;
                    self.scope = token();
                    return Ok(());
                }
                Step::Trust if !login.pending => {
                    let pin = self.profile.pin.take().ok_or("stale")?;
                    return self.submit(
                        (
                            "account.server.set",
                            json!({"url":pin.url,"fingerprint":pin.fingerprint}),
                        ),
                        Task::Probe(pin.url),
                    );
                }
                _ => {}
            }
        }
        if login.pending || login.pin.is_some() {
            return Err("busy".into());
        }
        let en = self.prefs.english();
        let command = match operation {
            Operation::SetAccountServer(input) => {
                let url = checked::server(&input.url, en)?;
                return self.submit(("account.server.set", json!({"url":url})), Task::Probe(url));
            }
            Operation::AccountAction(input)
                if input.step == Step::ClearServer && login.can_clear =>
            {
                ("account.server.clear", json!({}))
            }
            Operation::AccountAction(input)
                if input.step == Step::DeviceCode && login.configured =>
            {
                ("account.login.deviceCode", json!({}))
            }
            Operation::SignIn(input) if login.configured => checked::sign_in(input, en)?,
            Operation::SignInLink(input) => checked::link(&input.link, en)?,
            _ => return Err("stale".into()),
        };
        self.submit(command, Task::Update)
    }

    pub fn change_account(&mut self, operation: Operation) -> Result<(), Failure> {
        let state = &self.account.state;
        let en = self.prefs.english();
        let command = match operation {
            Operation::AccountAction(input) if input.step == Step::Retry => {
                self.account.refresh();
                return Ok(());
            }
            Operation::AccountAction(input) if input.step == Step::DismissNotice => {
                let id = input.id.ok_or("stale")?;
                if !state["notices"]
                    .as_array()
                    .is_some_and(|items| items.iter().any(|v| v["id"] == id))
                {
                    return Err("stale".into());
                }
                ("account.notices.dismiss", json!({"id":id}))
            }
            _ if matches!(state["phase"].as_str(), Some("loggedOut" | "loggingIn")) => {
                return self.login_action(operation);
            }
            Operation::AccountAction(input) if input.step == Step::Logout => {
                return self.submit(("account.logout", json!({})), Task::Logout);
            }
            Operation::AccountAction(input)
                if input.step == Step::CopyId && device_id(&state["device"]).is_some() =>
            {
                return self.copy(&state["device"]["nid"].to_string());
            }
            Operation::AccountAction(input) if input.step == Step::Web => {
                return self.submit(("account.webLink", json!({})), Task::Web);
            }
            _ if self.account.context.owner.is_none() => return Err("stale".into()),
            Operation::SessionNote(input) => return self.note_request(input),
            Operation::EditBook(input) => {
                return self.book.edit(&self.account.context, None, input, en);
            }
            Operation::AccountAction(input) => match input.step {
                Step::SyncBook => {
                    return self.book.sync(
                        &self.account.context,
                        state["server"]["reachable"] == true,
                        en,
                    );
                }
                Step::CreateEnrollment if self.focused => {
                    self.profile.reveal = true;
                    self.profile.enrollment = None;
                    return self.submit(("account.enroll.createLink", json!({})), Task::Enrollment);
                }
                Step::HideEnrollment => {
                    self.profile.blur();
                    return Ok(());
                }
                Step::CopyEnrollment => {
                    let (link, _, _) = self
                        .profile
                        .enrollment
                        .as_ref()
                        .filter(|(_, expires, key)| {
                            *expires > now() && Some(key) == input.id.as_ref()
                        })
                        .ok_or("stale")?;
                    return self.copy(&link.clone());
                }
                _ => return Err("stale".into()),
            },
            Operation::LookupEnrollment(input) if self.profile.approval.is_none() => {
                let code = checked::enrollment_code(&input.code, en)?;
                return self.submit(
                    ("account.enroll.lookup", json!({"userCode":code})),
                    Task::Lookup(code),
                );
            }
            Operation::AuthorizeEnrollment(input) => {
                let (code, _) = self
                    .profile
                    .approval
                    .as_ref()
                    .filter(|(_, v)| v.id == input.id)
                    .ok_or("stale")?;
                let params = json!({"userCode":code,"approve":input.approve});
                self.profile.approval = None;
                ("account.enroll.approve", params)
            }
            Operation::AccountDevice(input) => {
                let peer = state["devices"]
                    .as_array()
                    .and_then(|d| d.iter().find(|p| p["uuid"] == input.id))
                    .ok_or("stale")?;
                checked::change_device(
                    input,
                    peer["self"] == true || peer["uuid"] == state["device"]["uuid"],
                    en,
                )?
            }
            Operation::SetTelemetry(input) => {
                if !telemetry(state).iter().any(|v| {
                    v.kind == input.kind
                        && v.enabled != input.enabled
                        && (!input.enabled || v.can_enable)
                }) {
                    return Err("stale".into());
                }
                let (method, field, task) = match input.kind {
                    AccountSharing::Connections => (
                        "account.connectionReports.set",
                        "connectionReportRevision",
                        Task::ReportSetting(input.enabled),
                    ),
                    AccountSharing::Incidents => {
                        ("account.telemetry.set", "telemetryRevision", Task::Update)
                    }
                };
                let params = json!({"enabled":input.enabled,"server":state["server"]["url"],"accountID":state["account"]["id"],
                    "deviceUUID":state["device"]["uuid"],"revision":text(&state[field])});
                return self.submit((method, params), task);
            }
            _ => return Err("stale".into()),
        };
        self.submit(command, Task::Update)
    }
}

#[test]
fn web_actions_are_pinned_to_the_account_origin() {
    let origin = "https://console.example";
    assert!(web_allowed(origin, "https://console.example/login"));
    for url in [
        "file:///etc/passwd",
        "https://console.example@other.test/",
        "https://console.example.evil.test/",
        "https://console.example//example.net",
    ] {
        assert!(!web_allowed(origin, url));
    }
}
