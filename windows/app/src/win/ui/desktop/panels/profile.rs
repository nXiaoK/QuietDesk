use super::*;
use crate::win::account_ui::{Action as AccountAction, LoginIdentity};
use crate::win::session_notes::{Note, Scope};
use quietdesk_core::account::AccountBridge;
use quietdesk_desktop_native::account as checked;
use rpc::{AccountStep, NoteStep};
use std::sync::mpsc::{Receiver, TryRecvError, channel};

mod actions;

#[derive(Default)]
pub(super) struct Profile {
    identity: Option<LoginIdentity>,
    pending: Option<Receiver<Result<ReplyData, String>>>,
    enrollment: Option<(String, i64, String)>,
    reveal: bool,
    approval: Option<(String, rpc::OptionName)>,
    notes: Vec<(String, Note)>,
    group: Uuid,
}

enum ReplyData {
    Enrollment(String, i64),
    Approval(String, String),
    Notes(Vec<Note>),
}

impl Profile {
    pub(super) fn hide_enrollment(&mut self) {
        self.reveal = false;
        self.enrollment = None;
    }

    fn accept(&mut self, reply: ReplyData) {
        match reply {
            ReplyData::Enrollment(link, expiry) => {
                if self.reveal && checked::official_link(&link) {
                    self.enrollment = Some((link, expiry, Uuid::new_v4().to_string()));
                }
            }
            ReplyData::Approval(code, name) => self.approval = Some((code, rpc::OptionName { id: Uuid::new_v4().to_string(), name })),
            ReplyData::Notes(notes) => self.notes = notes.into_iter().map(|note| (Uuid::new_v4().to_string(), note)).collect(),
        }
    }
}

pub(super) fn qr_bits(text: &str) -> Option<String> {
    let matrix = QrMatrix::encode_bytes(text.as_bytes()).ok()?;
    let mut bits = String::with_capacity(matrix.size().pow(2));
    for y in 0..matrix.size() {
        for x in 0..matrix.size() {
            bits.push(if matrix.get(x, y) { '1' } else { '0' });
        }
    }
    Some(bits)
}

impl Panels {
    fn profile_request(&mut self, main: &Main, work: impl FnOnce(Account, Arc<Snapshot>) -> Result<ReplyData, String> + Send + 'static) -> Result<(), Failure> {
        let identity = self.profile.identity.clone().ok_or("stale")?;
        let account = main.account.get().ok_or("stale")?;
        let (tx, rx) = channel();
        thread::Builder::new()
            .name("quietdesk-profile".into())
            .spawn(move || {
                let result = account
                    .current_snapshot()
                    .filter(|state| state.membership().is_some() && LoginIdentity::from(state) == identity)
                    .ok_or_else(|| t("账号已变化", "Account changed").to_string())
                    .and_then(|state| work(account, state));
                let _ = tx.send(result);
            })
            .map_err(|_| "failed")?;
        self.profile.pending = Some(rx);
        Ok(())
    }

    pub(super) fn account(&mut self, main: &Main) -> rpc::AccountState {
        let mut result = rpc::AccountState {
            busy: main.account_ui.dirty,
            unavailable: false,
            login: None,
            profile: None,
            notices: vec![],
            error: None,
            status: (!main.account_ui.message.is_empty()).then(|| main.account_ui.message.clone()),
        };
        let Some(state) = main.account.get().and_then(|a| a.current_snapshot()) else {
            if self.profile.identity.is_some() {
                self.profile = Profile::default();
                self.token = Uuid::new_v4().to_string();
            }
            result.unavailable = true;
            return result;
        };
        let identity = LoginIdentity::from(&state);
        if self.profile.identity.as_ref() != Some(&identity) {
            self.profile = Profile { identity: Some(identity), group: Uuid::new_v4(), ..Profile::default() };
            self.owner = state.membership();
            self.token = Uuid::new_v4().to_string();
            self.problem = None;
            self.message = None;
        }
        if let Some(rx) = &self.profile.pending {
            match rx.try_recv() {
                Err(TryRecvError::Empty) => {}
                reply => {
                    self.profile.pending = None;
                    match reply {
                        Ok(Ok(data)) => self.profile.accept(data),
                        Ok(Err(error)) => self.problem = Some(error),
                        Err(_) => self.problem = Some(t("操作中断", "Interrupted").into()),
                    }
                }
            }
        }
        result.busy |= self.profile.pending.is_some();
        result.notices = state.notices.iter().flatten().map(|notice| rpc::OptionName { id: notice.id.clone(), name: notice.text.clone() }).collect();
        if let Some(profile) = state.account.as_ref().filter(|_| matches!(state.phase, Phase::LoggedIn | Phase::Suspended)) {
            let name = if profile.name.is_empty() { &profile.username } else { &profile.name };
            result.status = result.status.or_else(|| (!state.server.name.is_empty()).then(|| state.server.name.clone()));
            result.profile = Some(self.signed_in(main, &state, name));
        } else {
            result.error = state.login.error.as_ref().map(|error| error.message.clone());
            result.login = Some(self.login(&state));
        }
        result
    }

    fn login(&self, state: &Snapshot) -> rpc::AccountLogin {
        let pending = state.phase == Phase::LoggingIn;
        let server = &state.server;
        let web = checked::official_origin(&server.web_url);
        rpc::AccountLogin {
            url: checked::OFFICIAL_ORIGIN.into(),
            configured: true,
            pending,
            register: web && matches!(server.registration.as_str(), "open" | "invite"),
            forgot: web,
            verify: checked::web_allowed(&server.web_url, &state.login.web_url),
            message: pending.then(|| state.login.message.clone()),
            expires: (pending && state.login.expiry > 0).then_some(state.login.expiry),
            code: (pending && state.login.stage == "deviceCode").then(|| state.login.code.clone()),
            hint: (server.features.mail_configured == Some(false)).then(|| t("服务器未配置邮件。", "Email is not configured on this server.").into()),
        }
    }

    fn account_groups(&self, main: &Main) -> Vec<(Uuid, String)> {
        let mut rows = main.directory.group_choices().into_iter().filter_map(|(key, name)| Some((Uuid::parse_str(&key).ok()?, name))).collect::<Vec<_>>();
        for item in main.directory.view["drafts"].as_object().into_iter().flat_map(|map| map.values()) {
            if item["ref"]["kind"] == "group"
                && let Some(id) = item["ref"]["id"].as_str().and_then(|id| Uuid::parse_str(id).ok())
                && !rows.iter().any(|(key, _)| *key == id)
            {
                rows.push((id, t("待同步分组", "Pending group").into()));
            }
        }
        rows.sort_by(|a, b| a.1.cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
        rows.push((self.profile.group, t("新建分组", "New group").into()));
        rows
    }

    fn signed_in(&mut self, main: &Main, state: &Snapshot, name: &str) -> rpc::AccountProfile {
        let live = self.owner.is_some();
        let mut profile = rpc::AccountProfile {
            name: name.into(),
            device: state.device.name.clone(),
            server: state.server.url.clone(),
            nid: (state.device.nid > 0).then(|| state.device.nid.to_string()),
            suspended: state.phase == Phase::Suspended,
            online: state.server.reachable,
            direct: None,
            devices: vec![],
            telemetry: vec![],
            enrollment: None,
            approval: None,
            notes: None,
            book: None,
        };
        if !live {
            return profile;
        }
        profile.direct = Some(rpc::AccountDirect { enabled: state.settings.account_direct, confirm: state.settings.confirm_account_direct });
        if let Some((link, expiry, key)) = &self.profile.enrollment
            && *expiry > unix_time()
        {
            profile.enrollment = Some(rpc::EnrollmentQR { key: key.clone(), qr: qr_bits(link), expires: *expiry });
        } else {
            self.profile.enrollment = None;
        }
        profile.approval = self.profile.approval.as_ref().map(|(_, prompt)| prompt.clone());
        profile.devices = state
            .devices
            .iter()
            .map(|peer| {
                let local = peer.local || peer.device.uuid == state.device.uuid;
                rpc::AccountDevice {
                    id: peer.device.uuid.to_string(),
                    name: peer.device.name.clone(),
                    nid: peer.device.nid.to_string(),
                    platform: peer.device.platform.clone(),
                    local,
                    inspect: (!local && peer.represented_by.is_none()).then(|| peer_id(state, peer)),
                }
            })
            .collect();
        if main.directory.available() {
            if main.directory.entry("group", self.profile.group).is_object() || main.directory.draft("group", self.profile.group).is_object() {
                self.profile.group = Uuid::new_v4();
            }
            let entries = self
                .account_groups(main)
                .into_iter()
                .map(|(id, title)| rpc::AccountGroup { id: id.to_string(), entry: Self::book_record(main, id, true, &title) })
                .collect();
            profile.book = Some(rpc::AccountBook {
                entries,
                busy: main.directory.busy(),
                issue: (!main.directory.issue.is_empty()).then(|| main.directory.issue.clone()),
            });
        }
        profile.telemetry = telemetry(state);
        if Scope::from(state).is_some() {
            profile.notes = Some(self.profile.notes.iter().map(|(id, note)| note.workspace(id.clone())).collect());
        }
        profile
    }
}

fn telemetry(state: &Snapshot) -> Vec<rpc::TelemetrySetting> {
    [
        (rpc::AccountSharing::Incidents, state.server.features.client_incidents, !state.telemetry_revision.is_empty()),
        (rpc::AccountSharing::Connections, state.server.features.connection_reports, !state.connection_report_revision.is_empty()),
    ]
    .into_iter()
    .filter(|(_, supported, enabled)| *enabled || *supported)
    .map(|(kind, _, enabled)| rpc::TelemetrySetting { kind, enabled, can_enable: true })
    .collect()
}

#[test]
fn blur_also_discards_an_enrollment_that_returns_late() {
    let field = |bytes: &[u8]| quietdesk_core::relay::base64_encode(bytes).trim_end_matches('=').replace('+', "-").replace('/', "_");
    let link = format!("quietdesk://enroll?s={}&t={}", field(checked::OFFICIAL_ORIGIN.as_bytes()), field(&[0u8; 32]));
    let expiry = unix_time() + 60;
    assert!(checked::official_link(&link));
    let mut profile = Profile { reveal: true, ..Profile::default() };
    profile.hide_enrollment();
    profile.accept(ReplyData::Enrollment(link.clone(), expiry));
    assert!(profile.enrollment.is_none());
    profile.reveal = true;
    profile.accept(ReplyData::Enrollment("fixture".into(), expiry));
    assert!(profile.enrollment.is_none());
    profile.accept(ReplyData::Enrollment(link.clone(), expiry));
    assert!(profile.enrollment.as_ref().is_some_and(|(actual, until, _)| actual == &link && *until == expiry));
    profile.hide_enrollment();
    assert!(profile.enrollment.is_none());
}
