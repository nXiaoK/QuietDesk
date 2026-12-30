//! A transient chat log belongs to a single negotiated session. Never include
//! its text in diagnostics, window status or saved connection history.
use quietdesk_core::{
    session_chat::SessionChatEvent as ChatEvent, session_permissions::SessionPermission as Grant,
    session_tools::SessionToolEvent as Event,
};
use std::collections::VecDeque;
use uuid::Uuid;

#[derive(Default)]
pub(crate) struct Chat {
    session: Option<Uuid>,
    pub available: bool,
    pub local: bool,
    pub peer: bool,
    pub lines: VecDeque<(bool, String)>,
    pub unread: bool,
    pub draft: String,
    pending: Option<String>,
}
impl Chat {
    fn push(&mut self, other: bool, text: &str) {
        if !self.available || !self.local || text.len() > 1024 {
            return;
        }
        if self.lines.len() == 100 {
            self.lines.pop_front();
        }
        self.lines.push_back((other, text.into()));
        self.unread |= other;
    }
    pub fn observe(&mut self, event: &Event) {
        match event {
            Event::Permissions { snapshot, chat, .. } => {
                if !*chat || !snapshot.permissions().contains(Grant::CHAT | Grant::VIEW) {
                    *self = Self::default();
                } else if self.session != Some(snapshot.session_id) {
                    *self = Self {
                        available: true,
                        session: Some(snapshot.session_id),
                        ..Self::default()
                    };
                }
            }
            Event::Closed => *self = Self::default(),
            Event::LocalChatConsent(on) if self.available => {
                self.local = *on;
                if !on {
                    self.lines.clear();
                    self.unread = false;
                    self.draft.clear();
                    self.pending = None
                }
            }
            Event::Chat(ChatEvent::PeerConsent(on)) if self.available => {
                self.peer = *on;
                if !on {
                    self.pending = None;
                }
            }
            Event::Chat(ChatEvent::Text(text)) if self.peer => self.push(true, text),
            Event::ChatSent(text) => {
                if self.pending.take().as_deref() == Some(text) && self.draft == *text {
                    self.draft.clear()
                }
                self.push(false, text);
            }
            Event::Status(_) => self.pending = None,
            _ => {}
        }
    }
    pub fn ready(&self) -> bool {
        self.available && self.local && self.peer
    }
    pub fn can_send(&self) -> bool {
        self.ready()
            && self.pending.is_none()
            && !self.draft.trim().is_empty()
            && self.draft.len() <= 1024
    }
    pub fn submit(&mut self) -> Option<String> {
        if !self.can_send() {
            return None;
        }
        self.pending = Some(self.draft.clone());
        self.pending.clone()
    }
}
