use crate::capabilities::{SessionCapabilities, SessionCapability};
use crate::error::{DeskError, Result};
use crate::wire::{MAXIMUM_CONTROL_BYTES, Message, MessageKind};
use serde::{Deserialize, Serialize};
use std::time::{Duration, Instant};
use uuid::Uuid;

#[derive(Debug, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Packet {
    #[serde(rename = "sessionID")]
    session_id: Uuid,
    sequence: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    consent: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    recipient_consent: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    text: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SessionChatEvent {
    PeerConsent(bool),
    Text(String),
}

/// Keep one instance on the serial owner of an authenticated conversation.
pub struct SessionChat {
    session_id: Uuid,
    sent: u64,
    received: u64,
    local_consent: Option<u64>,
    peer_consent: Option<u64>,
    last_sent: Option<Instant>,
    last_received: Option<Instant>,
}

impl SessionChat {
    pub fn new(session_id: Uuid, capabilities: &SessionCapabilities) -> Option<Self> {
        [SessionCapability::TextChat, SessionCapability::SessionPermissions].into_iter().all(|cap| capabilities.supports(cap)).then_some(Self {
            session_id,
            sent: 0,
            received: 0,
            local_consent: None,
            peer_consent: None,
            last_sent: None,
            last_received: None,
        })
    }

    pub fn reset_consent(&mut self) {
        self.local_consent = None;
        self.peer_consent = None;
    }

    pub fn set_consent(&mut self, allows: bool) -> Result<Message> {
        let packet = Packet { session_id: self.session_id, sequence: self.sent + 1, consent: Some(allows), ..Packet::default() };
        let message = self.encode(&packet)?;
        self.local_consent = allows.then_some(self.sent);
        Ok(message)
    }

    pub fn send(&mut self, text: &str, now: Instant) -> Result<Option<Message>> {
        let Some(recipient_consent) = self.peer_consent else { return Ok(None) };
        if self.local_consent.is_none() || !Self::ready(self.last_sent, now) {
            return Ok(None);
        }
        Self::check_text(text)?;
        let packet = Packet {
            session_id: self.session_id,
            sequence: self.sent + 1,
            recipient_consent: Some(recipient_consent),
            text: Some(text.to_owned()),
            ..Packet::default()
        };
        let message = self.encode(&packet)?;
        self.last_sent = Some(now);
        Ok(Some(message))
    }

    pub fn receive(&mut self, message: &Message, now: Instant) -> Result<Option<SessionChatEvent>> {
        if message.kind != MessageKind::SessionChat {
            return Err(DeskError::invalid("聊天消息类型无效"));
        }
        let packet: Packet = message.read_json()?;
        if packet.session_id != self.session_id {
            return Err(DeskError::invalid("聊天会话不匹配"));
        }
        if packet.sequence <= self.received {
            return Ok(None);
        }
        match (packet.consent, packet.recipient_consent, packet.text) {
            (Some(allows), None, None) => {
                self.peer_consent = allows.then_some(packet.sequence);
                self.received = packet.sequence;
                Ok(Some(SessionChatEvent::PeerConsent(allows)))
            }
            (None, Some(recipient_consent), Some(text)) => {
                Self::check_text(&text)?;
                self.received = packet.sequence;
                let deliver = self.local_consent == Some(recipient_consent) && self.peer_consent.is_some() && Self::ready(self.last_received, now);
                if deliver {
                    self.last_received = Some(now);
                }
                Ok(deliver.then_some(SessionChatEvent::Text(text)))
            }
            _ => Err(DeskError::invalid("聊天消息字段无效")),
        }
    }

    fn check_text(text: &str) -> Result<()> {
        if !(1..=1024).contains(&text.len()) {
            return Err(DeskError::invalid("聊天文本长度无效"));
        }
        Ok(())
    }

    fn ready(last: Option<Instant>, now: Instant) -> bool {
        last.is_none_or(|last| now.saturating_duration_since(last) >= Duration::from_millis(100))
    }

    fn encode(&mut self, packet: &Packet) -> Result<Message> {
        let message = Message::json(MessageKind::SessionChat, packet)?;
        if message.payload.len() > MAXIMUM_CONTROL_BYTES {
            return Err(DeskError::invalid("聊天消息过大"));
        }
        self.sent = packet.sequence;
        Ok(message)
    }
}
