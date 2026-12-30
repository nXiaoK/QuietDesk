//! Session identifiers stay in the native account scope. Incoming
//! message bodies are withheld until a successful, explicit open.
use super::*;
use quietdesk_core::account::SessionId;
use quietdesk_desktop_native::account::note_action;

#[derive(Default)]
pub(super) struct Notes {
    epoch: Option<u64>,
    rows: Vec<(SessionId, rpc::SessionNote)>,
}
fn epoch(state: &Value) -> Option<u64> {
    (state["server"]["features"]["sessionNotes"] == true).then_some(())?;
    membership(state)?;
    state["directoryEpoch"].as_u64()
}
impl Notes {
    pub fn view(&self, state: &Value) -> Option<Vec<rpc::SessionNote>> {
        let current = epoch(state)?;
        Some(if self.epoch == Some(current) {
            self.rows.iter().map(|(_, n)| n.clone()).collect()
        } else {
            vec![]
        })
    }
    fn parse(epoch: u64, data: &Value) -> Option<Self> {
        let mut rows = vec![];
        for note in data["notes"].as_array().into_iter().flatten() {
            let session = SessionId::try_from(note["session"].as_str()?.to_owned()).ok()?;
            let incoming = match note["direction"].as_str()? {
                "incoming" => true,
                "outgoing" => false,
                _ => return None,
            };
            let status = serde_json::from_value::<rpc::NoteStatus>(note["state"].clone()).ok()?;
            let nid = note["deviceNid"]
                .as_u64()
                .filter(|v| (100_000_000..=999_999_999).contains(v))?;
            let device = format!("{} · {nid}", clean(&note["deviceName"]));
            let message = if !incoming || status == rpc::NoteStatus::Delivered {
                note["body"]
                    .as_str()
                    .filter(|s| !s.is_empty() && s.len() <= 2048)
                    .map(str::to_owned)
            } else {
                None
            };
            rows.push((
                session,
                rpc::SessionNote {
                    id: token(),
                    incoming,
                    device,
                    status,
                    message,
                },
            ));
        }
        Some(Self {
            epoch: Some(epoch),
            rows,
        })
    }
    fn request(
        &self,
        input: &rpc::NoteChange,
        state: &Value,
        en: bool,
    ) -> Result<(Value, u64), Failure> {
        let current = epoch(state).ok_or("stale")?;
        let owner = membership(state).ok_or("stale")?;
        let item = self
            .rows
            .iter()
            .find(|(_, n)| Some(&n.id) == input.id.as_ref() && self.epoch == Some(current));
        let (action, body) = note_action(item.map(|r| &r.1), input, en)?;
        let session = item.map(|v| v.0.as_str()).unwrap_or_default();
        let payload = json!({"server":owner.server,"account":owner.account,"device":owner.device,"directoryEpoch":current,"request":{"action":action,"session":session,"body":body}});
        Ok((payload, current))
    }
}
impl Desk {
    pub fn note_request(&mut self, input: rpc::NoteChange) -> Result<(), Failure> {
        let (payload, current) =
            self.profile
                .notes
                .request(&input, &self.account.state, self.prefs.english())?;
        self.submit(
            ("account.sessionNotes", payload),
            Task::Notes(current, input.step != rpc::NoteStep::List),
        )
    }
    pub fn note_reply(&mut self, current: u64, refresh: bool, data: &Value) -> bool {
        if epoch(&self.account.state) != Some(current) || self.page != Page::Account {
            return false;
        }
        if refresh {
            self.profile.notes = Notes::default();
            return self
                .note_request(rpc::NoteChange {
                    step: rpc::NoteStep::List,
                    id: None,
                    body: None,
                })
                .is_ok();
        }
        let Some(notes) = Notes::parse(current, data) else {
            return false;
        };
        self.profile.notes = notes;
        true
    }
}
#[test]
fn opening_a_note_never_carries_over_to_another_login() {
    let mut state = json!({"phase":"loggedIn","server":{"url":"https://example.invalid","features":{"sessionNotes":true}},
        "account":{"id":token()},"device":{"uuid":token()},"directoryEpoch":17});
    let data = json!({"notes":[{"session":"s_AAAAAAAAAAAAAAAAAAAAAA","deviceName":"Test","deviceNid":123456789,
        "state":"pending","direction":"incoming","body":"synthetic, not opened"}]});
    let notes = Notes::parse(17, &data).unwrap();
    let row = notes.view(&state).unwrap().remove(0);
    assert!(row.message.is_none());
    let request = rpc::NoteChange {
        step: rpc::NoteStep::Open,
        id: Some(row.id),
        body: None,
    };
    let (payload, _) = notes.request(&request, &state, true).ok().unwrap();
    assert_eq!(payload["request"]["session"], data["notes"][0]["session"]);
    state["directoryEpoch"] = json!(18);
    assert!(notes.view(&state).unwrap().is_empty());
    assert!(notes.request(&request, &state, true).is_err());
}
