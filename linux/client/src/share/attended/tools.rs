//! Only the attended desktop has a local owner able to review requests.
//! Every UI decision is tied to that visit, the current grants and the
//! outstanding recording ticket. The service has no such channel.
use super::*;
use crate::session_chat::Chat;
use quietdesk_core::{
    session_permissions::{SessionPermission as Grant, SessionPermissionSnapshot},
    session_recording::RecordingStatus as Recording,
    session_tools::{HostToolCommand as Command, SessionToolEvent as Event},
};
use quietdesk_desktop_native::session::board::Edit;
use quietdesk_workspace_protocol::rpc::{self, HostGrant, Operation, SessionStep};
use tokio::sync::mpsc::UnboundedSender;

#[derive(Clone)]
pub(in crate::share) struct Local {
    pub visitor: String,
    pub board: quietdesk_desktop_native::session::board::Board,
    pub reviewing: Arc<AtomicBool>,
}

pub(super) struct Tools {
    local: Local,
    commands: UnboundedSender<HostCommand>,
    key: Uuid,
    snapshot: Option<SessionPermissionSnapshot>,
    chat: Chat,
    summary: bool,
    annotation: bool,
    recording: bool,
    status: Option<Recording>,
    notice: Option<String>,
}
impl Drop for Tools {
    fn drop(&mut self) {
        self.local.board.review(false);
        self.local.reviewing.store(false, Ordering::Release)
    }
}

impl Tools {
    fn next(&mut self) {
        self.key = Uuid::new_v4();
    }
    fn reviewing(&self) -> bool {
        self.local.reviewing.load(Ordering::Acquire)
    }
    fn review(&mut self, open: bool) {
        self.local.reviewing.store(open, Ordering::Release);
        self.local.board.review(open);
        self.next();
    }
    fn observe(&mut self, event: &Event) {
        self.chat.observe(event);
        match event {
            Event::Permissions {
                snapshot,
                summary,
                recording,
                annotation,
                ..
            } => {
                if self
                    .snapshot
                    .is_some_and(|s| s.session_id != snapshot.session_id)
                {
                    self.status = None;
                    self.notice = None;
                    self.review(false);
                }
                self.snapshot = Some(*snapshot);
                self.summary = *summary;
                self.annotation = *annotation;
                self.local
                    .board
                    .permissions(annotation.then_some(*snapshot));
                self.recording = *recording;
                self.next();
            }
            Event::Recording(status) => {
                self.status = Some(status.clone());
                self.next();
            }
            Event::Status(message) => {
                self.notice = Some(
                    message
                        .chars()
                        .filter(|c| !c.is_control())
                        .take(180)
                        .collect(),
                )
            }
            Event::LocalChatConsent(_) => self.next(),
            Event::Closed => {
                self.snapshot = None;
                self.status = None;
                self.review(false);
            }
            _ => {}
        }
    }
    fn grants(&self) -> Vec<rpc::GrantState> {
        let Some(snapshot) = self.snapshot else {
            return vec![];
        };
        let granted = snapshot.permissions();
        let mut list = vec![];
        let mut add = |grant, enabled| list.push(rpc::GrantState { grant, enabled });
        if self.chat.available {
            add(HostGrant::Chat, self.chat.local)
        }
        add(HostGrant::Screenshot, granted.contains(Grant::SCREENSHOT));
        if self.annotation {
            add(HostGrant::Annotation, granted.contains(Grant::ANNOTATE))
        }
        if self.summary {
            add(HostGrant::Summary, granted.contains(Grant::SYSTEM_SUMMARY))
        }
        if self.recording {
            add(HostGrant::Recording, granted.contains(Grant::RECORDING))
        }
        list
    }

    fn action(&mut self, op: Operation) -> bool {
        let Some(s) = self.snapshot else { return false };
        if !self.reviewing() {
            return false;
        }
        let key = self.key.to_string();
        let cmd = match op {
            Operation::ChangeGrant(change)
                if change.key == key
                    && self
                        .grants()
                        .iter()
                        .any(|g| g.grant == change.grant && g.enabled != change.enabled) =>
            {
                let enabled = change.enabled;
                match change.grant {
                    HostGrant::Annotation => Command::AllowAnnotation(enabled),
                    HostGrant::Screenshot => Command::AllowScreenshot(enabled),
                    HostGrant::Summary => Command::AllowSummary(enabled),
                    HostGrant::Recording => Command::AllowRecording(enabled),
                    HostGrant::Chat => Command::ChatConsent(enabled),
                    _ => return false,
                }
            }
            Operation::HostSession(request) if request.key == key => match request.step {
                SessionStep::ClearDrawing => {
                    let Some(token) = request.id else {
                        return false;
                    };
                    return self.local.board.update(Edit::Clear(token), |id, command| {
                        self.commands.send(HostCommand::Tool(id, command)).is_ok()
                    });
                }
                SessionStep::Back => {
                    self.review(false);
                    return true;
                }
                SessionStep::SendChat if self.chat.ready() => {
                    let Some(text) = request
                        .text
                        .filter(|v| !v.trim().is_empty() && v.len() <= 1024 && !v.contains('\0'))
                    else {
                        return false;
                    };
                    Command::ChatText(text)
                }
                SessionStep::ApproveRecording | SessionStep::DenyRecording => {
                    let Some(Recording::Requested { ticket, .. }) = self.status else {
                        return false;
                    };
                    let approve = request.step == SessionStep::ApproveRecording;
                    if approve && !s.permissions().contains(Grant::VIEW | Grant::RECORDING) {
                        return false;
                    }
                    Command::DecideRecording(ticket, approve)
                }
                SessionStep::StopRecording if matches!(self.status, Some(Recording::Approved)) => {
                    Command::StopRecording
                }
                _ => return false,
            },
            _ => return false,
        };
        if self
            .commands
            .send(HostCommand::Tool(s.session_id, cmd))
            .is_err()
        {
            return false;
        }
        self.notice = None;
        self.next();
        true
    }
}
impl Attended {
    pub(in crate::share) fn bind_tools(
        &self,
        commands: UnboundedSender<HostCommand>,
    ) -> Option<Local> {
        let mut s = self.0.borrow_mut();
        let local = Local {
            board: Default::default(),
            visitor: s.visitor.as_ref()?.id.clone(),
            reviewing: Arc::new(AtomicBool::new(false)),
        };
        s.tools = Some(Tools {
            local: local.clone(),
            commands,
            key: Uuid::new_v4(),
            snapshot: None,
            chat: Default::default(),
            summary: false,
            annotation: false,
            recording: false,
            status: None,
            notice: None,
        });
        Some(local)
    }
    pub(in crate::share) fn observe_tools(&self, event: &Event) {
        let mut s = self.0.borrow_mut();
        if s.serving()
            && let Some(tools) = &mut s.tools
        {
            tools.observe(event)
        }
    }
    pub fn change_tools(&self, op: Operation) -> bool {
        let mut s = self.0.borrow_mut();
        if !s.serving() || s.signal.is_some() {
            return false;
        }
        let Some(tools) = s.tools.as_mut() else {
            return false;
        };
        if let Operation::ChangeViewer(change) = &op {
            if change.id == tools.local.visitor
                && change.step == rpc::ViewerStep::Tools
                && tools.snapshot.is_some()
            {
                tools.review(true);
                return true;
            }
            return false;
        }
        tools.action(op)
    }
    pub fn draw(&self, stroke: quietdesk_workspace_protocol::Stroke) -> bool {
        let s = self.read();
        if !s.offers_tools() || s.signal.is_some() {
            return false;
        }
        let Some(t) = s.tools.as_ref().filter(|t| t.reviewing()) else {
            return false;
        };
        t.local.board.update(Edit::Mark(stroke), |id, command| {
            t.commands.send(HostCommand::Tool(id, command)).is_ok()
        })
    }
    pub fn close_tools(&self) {
        if let Some(t) = self.0.borrow_mut().tools.as_mut()
            && t.reviewing()
        {
            t.review(false)
        }
    }
}
impl State {
    pub fn offers_tools(&self) -> bool {
        self.serving()
            && self.tools.as_ref().is_some_and(|t| {
                t.snapshot.is_some()
                    && self
                        .visitor
                        .as_ref()
                        .is_some_and(|v| v.id == t.local.visitor)
            })
    }
    pub fn recording_request(&self) -> Option<Uuid> {
        let t = self.tools.as_ref()?;
        (self.offers_tools() && matches!(t.status, Some(Recording::Requested { .. })))
            .then_some(t.key)
    }
    pub fn tool_panel(&self, en: bool) -> Option<rpc::HostSession> {
        let user = self.visitor.as_ref()?;
        let t = self
            .tools
            .as_ref()
            .filter(|t| self.offers_tools() && t.reviewing())?;
        let audio = match t.status {
            Some(Recording::Requested { remote_audio, .. }) => Some(remote_audio),
            _ => None,
        };
        let hint = if en {
            "Remote input is suspended while this panel is open."
        } else {
            "审核期间已暂停远端输入，关闭面板后恢复。"
        };
        Some(rpc::HostSession {
            key: t.key.to_string(),
            name: user
                .label
                .clone()
                .unwrap_or_else(|| user.address.ip().to_string()),
            ended: false,
            status: Some(t.notice.clone().unwrap_or_else(|| hint.into())),
            grants: t.grants(),
            messages: t
                .chat
                .lines
                .iter()
                .map(|(incoming, text)| rpc::ChatLine {
                    incoming: *incoming,
                    text: text.clone(),
                })
                .collect(),
            chat_ready: t.chat.ready(),
            can_match: false,
            can_restore: false,
            can_note: false,
            reverse: None,
            camera: None,
            serial: None,
            print: None,
            drawing: t.local.board.view(),
            talk: None,
            recording_requested: audio.is_some(),
            recording_active: matches!(t.status, Some(Recording::Approved)),
            recording_audio: audio,
        })
    }
}

#[cfg(test)]
pub(super) mod tests;
