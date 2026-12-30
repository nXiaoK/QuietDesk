use super::*;
use crate::win::session_tools::{Choice, HostChoice, ToolView};
use quietdesk_core::session_permissions::SessionPermission;
use quietdesk_core::session_recording::RecordingStatus;
use quietdesk_desktop_native::session::board::Edit;
use rpc::{HostGrant, SessionStep};

pub(in crate::win::ui::desktop::panels) struct SessionTools {
    revision: Uuid,
    session: Option<Uuid>,
    owner: Option<Uuid>,
    choices: Vec<(&'static str, Choice)>,
}

pub(in crate::win::ui::desktop::panels) struct Review {
    owner: Uuid,
    board: quietdesk_desktop_native::session::board::Board,
    _block: crate::win::app::MappingConsent,
}
impl Review {
    pub(super) fn begin(owner: Uuid, view: &ToolView) -> Option<Self> {
        if view.owner != Some(owner) {
            return None;
        }
        let board = view.board.clone()?;
        let block = crate::win::app::acquire_local_consent(view.input_suspended.as_ref()?)?;
        board.review(true);
        Some(Self { owner, board, _block: block })
    }
}
impl Drop for Review {
    fn drop(&mut self) {
        self.board.review(false)
    }
}

impl SessionTools {
    fn matches(&self, owner: Option<Uuid>, session: Option<Uuid>, choices: &[(&str, Choice)]) -> bool {
        self.owner == owner && self.session == session && self.choices == choices
    }
}

fn consent(choice: Choice, view: &ToolView) -> Option<rpc::GrantState> {
    let (grant, enabled) = match choice {
        Choice::AllowDirectFiles(next) => (HostGrant::Files, !next),
        Choice::ChatConsent(next) => (HostGrant::Chat, !next),
        Choice::Summary => (HostGrant::Summary, view.allowed(SessionPermission::SYSTEM_SUMMARY)),
        Choice::AllowAnnotation(next) => (HostGrant::Annotation, !next),
        Choice::AllowPen(next) => (HostGrant::Pen, !next),
        Choice::AllowTouch(next) => (HostGrant::Touch, !next),
        Choice::AllowTalkToHost(next) => (HostGrant::Listen, !next),
        Choice::AllowTalkToViewer(next) => (HostGrant::Speak, !next),
        Choice::AllowRecording(next) => (HostGrant::Recording, !next),
        Choice::AllowScreenshot(next) => (HostGrant::Screenshot, !next),
        _ => return None,
    };
    Some(rpc::GrantState { grant, enabled })
}

impl Panels {
    pub(super) fn session_tools(&mut self, main: &Main) -> Option<rpc::HostSession> {
        let review = self.review.as_ref()?;
        let peer = review.owner;
        let view = &main.extension_tools;
        let owner = view.owner;
        let session = view.snapshot.map(|snapshot| snapshot.session_id);
        if main.sharing.is_none() || owner != Some(peer) || !main.participants.iter().any(|p| p.id == peer) {
            self.tools = None;
            self.review = None;
            return None;
        }
        let choices = view.host_choices();
        if !self.tools.as_ref().is_some_and(|p| p.matches(owner, session, &choices)) {
            self.tools = Some(SessionTools { revision: Uuid::new_v4(), session, owner, choices });
        }
        let tools = self.tools.as_ref()?;
        let name = main.participants.iter().find(|p| p.id == peer)?.name.clone();
        let grants = tools.choices.iter().filter_map(|(_, choice)| consent(*choice, view)).collect();
        let recording_audio = if let Some(RecordingStatus::Requested { remote_audio, .. }) = &view.recording_status { Some(*remote_audio) } else { None };
        let messages = if view.local_chat && view.allowed(SessionPermission::CHAT) {
            view.messages.iter().map(|(incoming, text)| rpc::ChatLine { incoming: *incoming, text: text.clone() }).collect()
        } else {
            vec![]
        };
        Some(rpc::HostSession {
            key: tools.revision.to_string(),
            name,
            ended: false,
            status: Some(
                t("审核期间已暂停远端输入，关闭面板后恢复。", "Remote input is paused while you review this session. Close this panel to resume.").into(),
            ),
            grants,
            messages,
            chat_ready: tools.choices.iter().any(|(_, c)| *c == Choice::ChatText),
            can_match: false,
            can_restore: false,
            can_note: false,
            reverse: None,
            camera: None,
            serial: None,
            print: None,
            drawing: review.board.view(),
            talk: None,
            recording_requested: recording_audio.is_some(),
            recording_active: matches!(view.recording_status, Some(RecordingStatus::Approved)),
            recording_audio,
        })
    }

    pub(in crate::win::ui::desktop) fn draw(&self, main: &Main, edit: Edit) -> bool {
        let (Some(review), Some(sharing), Some(snapshot)) = (&self.review, &main.sharing, main.extension_tools.snapshot) else { return false };
        if !self.focused || Some(review.owner) != main.extension_tools.owner || !main.participants.iter().any(|p| p.id == review.owner) {
            return false;
        }
        review.board.update(edit, |id, cmd| id == snapshot.session_id && sharing.send(HostCommand::Tool(id, cmd)).is_ok())
    }

    pub(super) fn run_tool(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        let tools = self.tools.as_ref().ok_or("stale")?;
        let view = &main.extension_tools;
        if !tools.matches(view.owner, view.snapshot.map(|s| s.session_id), &view.host_choices())
            || self.review.as_ref().map(|r| r.owner) != view.owner
            || !main.participants.iter().any(|p| Some(p.id) == view.owner)
        {
            return Err("stale".into());
        }
        let mut message = None;
        let revision = tools.revision.to_string();
        let choice = match operation {
            Operation::ChangeGrant(input) if input.key == revision => tools
                .choices
                .iter()
                .map(|(_, choice)| *choice)
                .find(|choice| consent(*choice, view).is_some_and(|c| c.grant == input.grant && c.enabled != input.enabled))
                .ok_or("stale")?,
            Operation::HostSession(input) if input.key == revision => match input.step {
                SessionStep::Back => {
                    self.review = None;
                    self.tools = None;
                    return Ok(());
                }
                SessionStep::ClearDrawing => {
                    return if self.draw(main, Edit::Clear(input.id.ok_or("stale")?)) { Ok(()) } else { Err("stale".into()) };
                }
                SessionStep::SendChat => {
                    message = Some(
                        input
                            .text
                            .filter(|s| !s.trim().is_empty() && s.len() <= 4096)
                            .ok_or_else(|| Failure::field("text", t("请检查消息内容和长度。", "Check the message and its length.")))?,
                    );
                    Choice::ChatText
                }
                SessionStep::ApproveRecording | SessionStep::DenyRecording => {
                    let accepted = input.step == SessionStep::ApproveRecording;
                    tools.choices.iter().map(|(_, c)| *c).find(|c| matches!(c,Choice::DecideRecording(_,yes) if *yes==accepted)).ok_or("stale")?
                }
                SessionStep::StopRecording => Choice::StopRecording,
                _ => return Err("stale".into()),
            },
            _ => return Err("stale".into()),
        };
        if !tools.choices.iter().any(|(_, c)| *c == choice) {
            return Err("stale".into());
        }
        let command = view.host_action(choice, message).ok_or("stale")?;
        let sharing = main.sharing.as_ref().ok_or("stale")?;
        let action = match command {
            HostChoice::DirectFiles(false) => HostCommand::AllowDirectFiles(None),
            HostChoice::DirectFiles(true) => {
                let owner = tools.owner.ok_or("stale")?;
                if !main.confirm_direct_files(&|| sharing.is_closed()) {
                    return Ok(());
                }
                HostCommand::AllowDirectFiles(Some(owner))
            }
            HostChoice::Tool(command) => HostCommand::Tool(tools.session.ok_or("stale")?, command),
        };
        sharing.send(action).map_err(|_| "stale")?;
        self.tools = None;
        Ok(())
    }
}

#[test]
fn host_commands_expire_on_target_or_grant_change() {
    let session = Some(Uuid::new_v4());
    let owner = Some(Uuid::new_v4());
    let choices = vec![("files", Choice::AllowDirectFiles(true))];
    let state = SessionTools { revision: Uuid::new_v4(), session, owner, choices: choices.clone() };
    assert!(state.matches(owner, session, &choices));
    assert!(!state.matches(None, session, &choices));
    assert!(!state.matches(Some(Uuid::new_v4()), session, &choices));
    assert!(!state.matches(owner, Some(Uuid::new_v4()), &choices));
    assert!(!state.matches(owner, session, &[("files", Choice::AllowDirectFiles(false))]));
}

#[test]
fn local_review_cannot_cross_owners_and_always_releases_input_on_blur() {
    let mut view = ToolView::default();
    let owner = Uuid::new_v4();
    let block = std::sync::Arc::new(std::sync::Mutex::new(false));
    view.owner = Some(owner);
    view.board = Some(Default::default());
    view.input_suspended = Some(block.clone());
    assert!(Review::begin(Uuid::new_v4(), &view).is_none());
    assert!(!*block.lock().unwrap());
    let mut panels = Panels { review: Some(Review::begin(owner, &view).unwrap()), ..Default::default() };
    assert!(*block.lock().unwrap());
    assert!(Review::begin(owner, &view).is_none());
    panels.hide_codes();
    assert!(panels.review.is_none() && !*block.lock().unwrap());
    panels.review = Some(Review::begin(owner, &view).unwrap());
    panels.dismiss();
    assert!(!*block.lock().unwrap());
}
