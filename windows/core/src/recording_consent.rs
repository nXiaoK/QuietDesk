use crate::capabilities::{SessionCapabilities, SessionCapability};
use crate::error::{DeskError, Result};
use crate::wire::{Message, MessageKind};
use serde::{Deserialize, Serialize};
use std::time::{Duration, Instant};
use uuid::Uuid;

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Packet {
    #[serde(rename = "sessionID")]
    session_id: Uuid,
    request: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    remote_audio: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    allowed: Option<bool>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum RecordingRole {
    Viewer,
    Host,
}

#[derive(Debug, PartialEq, Eq)]
pub enum RecordingConsentEvent {
    Requested { ticket: RecordingTicket, remote_audio: bool },
    Decided(bool),
    Stopped,
}

struct Request {
    number: u64,
    remote_audio: bool,
    deadline: Instant,
    approved: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct RecordingTicket {
    session_id: Uuid,
    request: u64,
}

pub struct RecordingConsent {
    session_id: Uuid,
    role: RecordingRole,
    last_request: u64,
    current: Option<Request>,
}

impl RecordingConsent {
    pub fn new(session_id: Uuid, role: RecordingRole, capabilities: &SessionCapabilities) -> Option<Self> {
        let role_matches = match role {
            RecordingRole::Host => capabilities.is_host(),
            RecordingRole::Viewer => capabilities.is_viewer(),
        };
        (role_matches && capabilities.supports(SessionCapability::RecordingConsent) && capabilities.supports(SessionCapability::SessionPermissions))
            .then_some(Self { session_id, role, last_request: 0, current: None })
    }

    pub fn request(&mut self, remote_audio: bool, now: Instant) -> Result<Option<Message>> {
        if self.role != RecordingRole::Viewer || self.current.is_some() {
            return Ok(None);
        }
        let number = self.last_request + 1;
        let message = self.message(MessageKind::RecordingRequest, number, Some(remote_audio), None)?;
        self.last_request = number;
        self.begin(number, remote_audio, now);
        Ok(Some(message))
    }

    pub fn decide(&mut self, ticket: RecordingTicket, allow: bool, now: Instant) -> Result<Option<Message>> {
        let Some(current) = &self.current else { return Ok(None) };
        if self.role != RecordingRole::Host || current.approved || now >= current.deadline || ticket != self.token(current.number) {
            return Ok(None);
        }
        let message = self.message(MessageKind::RecordingDecision, current.number, None, Some(allow))?;
        self.resolve(allow);
        Ok(Some(message))
    }

    pub fn stop(&mut self) -> Result<Option<Message>> {
        self.current.take().map(|current| self.message(MessageKind::RecordingStop, current.number, None, None)).transpose()
    }

    pub fn invalidate(&mut self) {
        self.current = None;
    }

    pub fn deadline(&self) -> Option<Instant> {
        self.current.as_ref().filter(|current| !current.approved).map(|current| current.deadline)
    }

    /// Send the returned stop on the control connection when the pending timer fires.
    pub fn expire(&mut self, now: Instant) -> Result<Option<Message>> {
        if self.current.as_ref().is_some_and(|current| !current.approved && now >= current.deadline) { self.stop() } else { Ok(None) }
    }

    pub fn ticket(&self) -> Option<RecordingTicket> {
        let current = self.current.as_ref()?;
        (self.role == RecordingRole::Viewer && current.approved).then_some(self.token(current.number))
    }

    /// Commit on the same serial owner as receive/stop. None skips the write.
    pub fn write_sample<T>(&self, ticket: RecordingTicket, remote_audio: bool, write: impl FnOnce() -> T) -> Option<T> {
        let current = self.current.as_ref()?;
        (self.role == RecordingRole::Viewer && current.approved && ticket == self.token(current.number) && (!remote_audio || current.remote_audio)).then(write)
    }

    pub fn receive(&mut self, message: &Message, now: Instant) -> Result<Option<RecordingConsentEvent>> {
        let packet: Packet = message.read_json()?;
        if packet.session_id != self.session_id {
            return Err(DeskError::invalid("录制会话不匹配"));
        }
        match (message.kind, self.role, packet.remote_audio, packet.allowed) {
            (MessageKind::RecordingRequest, RecordingRole::Host, Some(audio), None) => {
                if packet.request <= self.last_request {
                    return Ok(None);
                }
                self.last_request = packet.request;
                if self.current.is_some() {
                    return Ok(None);
                }
                self.begin(packet.request, audio, now);
                Ok(Some(RecordingConsentEvent::Requested { ticket: self.token(packet.request), remote_audio: audio }))
            }
            (MessageKind::RecordingDecision, RecordingRole::Viewer, None, Some(allowed)) => {
                if !self.current.as_ref().is_some_and(|current| current.number == packet.request && !current.approved && now < current.deadline) {
                    return Ok(None);
                }
                self.resolve(allowed);
                Ok(Some(RecordingConsentEvent::Decided(allowed)))
            }
            (MessageKind::RecordingStop, _, None, None) => {
                if !self.current.as_ref().is_some_and(|current| current.number == packet.request) {
                    return Ok(None);
                }
                self.invalidate();
                Ok(Some(RecordingConsentEvent::Stopped))
            }
            _ => Err(DeskError::invalid("录制消息方向或字段无效")),
        }
    }

    fn token(&self, request: u64) -> RecordingTicket {
        RecordingTicket { session_id: self.session_id, request }
    }

    fn begin(&mut self, number: u64, remote_audio: bool, now: Instant) {
        self.current = Some(Request { number, remote_audio, deadline: now + Duration::from_secs(30), approved: false });
    }

    fn resolve(&mut self, allowed: bool) {
        if allowed {
            self.current.as_mut().unwrap().approved = true;
        } else {
            self.invalidate();
        }
    }

    fn message(&self, kind: MessageKind, request: u64, remote_audio: Option<bool>, allowed: Option<bool>) -> Result<Message> {
        Message::json(kind, &Packet { session_id: self.session_id, request, remote_audio, allowed })
    }
}
