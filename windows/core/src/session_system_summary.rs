use crate::capabilities::{SessionCapabilities, SessionCapability};
use crate::error::{DeskError, Result};
use crate::wire::{Message, MessageKind};
use serde::{Deserialize, Serialize};
use std::time::{Duration, Instant};
use uuid::Uuid;

#[derive(Clone, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionSystemSummary {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub os_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub architecture: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hardware_model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub logical_processors: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub memory_mib: Option<u32>,
}

impl SessionSystemSummary {
    fn validate(&self) -> Result<()> {
        let labels = [&self.os_version, &self.architecture, &self.hardware_model];
        if (labels.iter().all(|label| label.is_none()) && self.logical_processors.is_none() && self.memory_mib.is_none())
            || self.logical_processors == Some(0)
            || self.memory_mib == Some(0)
            || labels.into_iter().flatten().any(|label| label.is_empty() || label.len() > 128 || label.chars().any(invalid_label_character))
        {
            return Err(DeskError::invalid("系统摘要字段无效"));
        }
        Ok(())
    }
}

fn invalid_label_character(c: char) -> bool {
    c.is_control() || matches!(c, '\u{061c}' | '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}')
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionSummaryFailure {
    Denied,
    Unavailable,
}

pub type SessionSummaryOutcome = std::result::Result<SessionSystemSummary, SessionSummaryFailure>;

#[derive(Deserialize, Serialize)]
struct Reply {
    #[serde(rename = "sessionID")]
    session_id: Uuid,
    id: Uuid,
    #[serde(skip_serializing_if = "Option::is_none")]
    summary: Option<SessionSystemSummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    failure: Option<SessionSummaryFailure>,
}

#[derive(Debug, Deserialize, Serialize)]
pub struct SessionSystemSummaryRequest {
    #[serde(rename = "sessionID")]
    session_id: Uuid,
    pub id: Uuid,
}

impl SessionSystemSummaryRequest {
    pub fn receive(message: &Message, session_id: Uuid, capabilities: &SessionCapabilities) -> Result<Self> {
        if message.kind != MessageKind::SessionSystemSummaryRequest || !capabilities.is_host() || !enabled(capabilities) {
            return Err(DeskError::invalid("会话未协商系统摘要"));
        }
        let request: Self = message.read_json()?;
        if request.session_id != session_id {
            return Err(DeskError::invalid("系统摘要会话不匹配"));
        }
        Ok(request)
    }

    pub fn reply(&self, outcome: SessionSummaryOutcome) -> Result<Message> {
        let (summary, failure) = match outcome {
            Ok(summary) => (Some(summary), None),
            Err(failure) => (None, Some(failure)),
        };
        Message::json(MessageKind::SessionSystemSummaryResult, &Reply { session_id: self.session_id, id: self.id, summary, failure })
    }
}

fn enabled(capabilities: &SessionCapabilities) -> bool {
    [SessionCapability::SessionPermissions, SessionCapability::SystemSummary].into_iter().all(|cap| capabilities.supports(cap))
}

/// One outstanding viewer request per control connection.
pub struct SessionSystemSummaryQuery {
    session_id: Uuid,
    pending: Option<(Uuid, Instant)>,
}

impl SessionSystemSummaryQuery {
    pub fn new(session_id: Uuid, capabilities: &SessionCapabilities) -> Option<Self> {
        (capabilities.is_viewer() && enabled(capabilities)).then_some(Self { session_id, pending: None })
    }

    pub fn request(&mut self, id: Uuid, now: Instant) -> Result<Option<Message>> {
        self.expire(now);
        if self.pending.is_some() {
            return Ok(None);
        }
        let message = Message::json(MessageKind::SessionSystemSummaryRequest, &SessionSystemSummaryRequest { session_id: self.session_id, id })?;
        self.pending = Some((id, now + Duration::from_secs(10)));
        Ok(Some(message))
    }

    pub fn deadline(&self) -> Option<Instant> {
        self.pending.map(|(_, deadline)| deadline)
    }

    pub fn cancel(&mut self) {
        self.pending = None;
    }

    pub fn expire(&mut self, now: Instant) -> bool {
        let expired = self.pending.is_some_and(|(_, deadline)| now >= deadline);
        if expired {
            self.cancel();
        }
        expired
    }

    pub fn receive(&mut self, message: &Message, now: Instant) -> Result<Option<SessionSummaryOutcome>> {
        if message.kind != MessageKind::SessionSystemSummaryResult {
            return Err(DeskError::invalid("系统摘要回复类型无效"));
        }
        let reply: Reply = message.read_json()?;
        if reply.session_id != self.session_id {
            return Err(DeskError::invalid("系统摘要会话不匹配"));
        }
        self.expire(now);
        if self.pending.is_none_or(|(id, _)| id != reply.id) {
            return Ok(None);
        }
        let outcome = match (reply.summary, reply.failure) {
            (Some(summary), None) => {
                summary.validate()?;
                Ok(summary)
            }
            (None, Some(failure)) => Err(failure),
            _ => return Err(DeskError::invalid("系统摘要回复字段无效")),
        };
        self.cancel();
        Ok(Some(outcome))
    }
}
