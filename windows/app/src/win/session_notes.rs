use super::account::{Account, Membership, Snapshot};
use quietdesk_core::account::SessionId;
use quietdesk_core::messages::device_display_name;
use serde::Deserialize;
use serde_json::{Value, json};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Scope {
    pub(super) member: Membership,
    epoch: u64,
    helper_generation: u64,
}

impl Scope {
    pub(super) fn from(state: &Snapshot) -> Option<Self> {
        state.server.features.session_notes.then_some(())?;
        Some(Self { member: state.membership()?, epoch: state.directory_epoch, helper_generation: state.helper_generation })
    }

    pub(super) fn current(&self, account: &Account) -> bool {
        account.current_snapshot().and_then(|state| Self::from(&state)).as_ref() == Some(self)
    }

    fn params(&self, action: &str, session: Option<&SessionId>, body: &str) -> Value {
        let mut params = serde_json::to_value(&self.member).expect("serializable membership");
        params["directoryEpoch"] = json!(self.epoch);
        params["request"] = json!({"action": action, "session": session.map_or("", SessionId::as_str), "body": body});
        params
    }

    pub(super) fn allow(&self, account: &Account, session: &SessionId) -> Result<(), String> {
        account.request_session_notes(self.helper_generation, self.params("allow", Some(session), "")).map(|_| ()).map_err(|error| error.message)
    }
}

#[derive(Clone, Debug)]
pub struct Offer {
    pub(super) label: String,
    pub(super) scope: Scope,
    pub(super) approve: tokio::sync::mpsc::Sender<()>,
    pub(super) input_suspended: std::sync::Arc<std::sync::Mutex<bool>>,
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Note {
    session: SessionId,
    device_name: String,
    device_nid: u32,
    direction: Direction,
    state: State,
    #[serde(default)]
    body: String,
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Direction {
    Incoming,
    Outgoing,
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "lowercase")]
enum State {
    Allowed,
    Pending,
    Delivered,
}

impl Note {
    pub(super) fn workspace(&self, id: String) -> quietdesk_workspace_protocol::rpc::SessionNote {
        use quietdesk_workspace_protocol::rpc::{NoteStatus, SessionNote};
        let incoming = matches!(self.direction, Direction::Incoming);
        let status = match self.state {
            State::Allowed => NoteStatus::Allowed,
            State::Pending => NoteStatus::Pending,
            State::Delivered => NoteStatus::Delivered,
        };
        SessionNote {
            id,
            device: format!("{} · {}", device_display_name(&self.device_name), self.device_nid),
            incoming,
            status,
            message: (!incoming || status == NoteStatus::Delivered).then(|| self.body.clone()),
        }
    }
}

#[derive(Deserialize)]
struct Response {
    #[serde(default)]
    notes: Vec<Note>,
}

impl Scope {
    pub(super) fn request(&self, account: &Account, action: &str, note: Option<&Note>, body: &str) -> Result<Vec<Note>, String> {
        if !self.current(account) {
            return Err("账号状态已变化".into());
        }
        let params = self.params(action, note.map(|n| &n.session), body);
        let reply = account.request_session_notes(self.helper_generation, params).map_err(|error| error.message)?;
        let result: Response = serde_json::from_value(reply).map_err(|_| "无法读取会后留言。".to_string())?;
        if !self.current(account) {
            return Err("账号状态已变化".into());
        }
        Ok(result.notes)
    }
}

#[cfg(test)]
mod tests {
    use super::super::account::{Phase, Profile};
    use super::*;
    use uuid::Uuid;

    #[test]
    fn notes_bind_to_login_and_helper_and_require_open_for_incoming_body() {
        let mut snapshot = Snapshot::default();
        snapshot.phase = Phase::LoggedIn;
        snapshot.server.url = "https://fixture.invalid".into();
        snapshot.account = Some(Profile { id: Uuid::from_u128(1), username: "fixture".into(), name: "Fixture".into() });
        snapshot.device.uuid = Uuid::from_u128(2);
        snapshot.directory_epoch = 42;
        snapshot.helper_generation = 7;
        assert!(Scope::from(&snapshot).is_none());
        snapshot.server.features.session_notes = true;
        let scope = Scope::from(&snapshot).unwrap();
        snapshot.directory_epoch += 1;
        assert_ne!(Scope::from(&snapshot), Some(scope.clone()));
        snapshot.directory_epoch -= 1;
        snapshot.helper_generation += 1;
        assert_ne!(Scope::from(&snapshot), Some(scope.clone()));

        let mut note: Note = serde_json::from_value(json!({
            "session":"s_AAAAAAAAAAAAAAAAAAAAAA", "deviceName":"Fixture", "deviceNid":123456789,
            "direction":"incoming", "state":"pending", "body":"synthetic bytes"
        }))
        .unwrap();
        let pending = note.workspace("test".into());
        assert!(pending.incoming && pending.message.is_none() && pending.status == quietdesk_workspace_protocol::rpc::NoteStatus::Pending);
        let params = scope.params("open", Some(&note.session), "");
        assert_eq!(params["account"], Uuid::from_u128(1).to_string());
        assert_eq!(params["device"], Uuid::from_u128(2).to_string());
        assert_eq!(params["server"], "https://fixture.invalid");
        assert_eq!(params["directoryEpoch"], 42);
        assert_eq!(params["request"]["session"], note.session.as_str());

        note.state = State::Delivered;
        let delivered = note.workspace("test".into());
        assert_eq!(delivered.message.as_deref(), Some("synthetic bytes"));
        assert!(delivered.status == quietdesk_workspace_protocol::rpc::NoteStatus::Delivered);
    }
}
