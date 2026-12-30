use crate::capabilities::{SessionCapabilities, SessionCapability};
use crate::error::{DeskError, Result};
use crate::wire::{Message, MessageKind};
use serde::{Deserialize, Serialize};
use std::ops::BitOr;
use std::sync::Mutex;
use std::time::Instant;
use uuid::Uuid;

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct SessionPermission(u32);

impl SessionPermission {
    pub const VIEW: Self = Self(1 << 0);
    pub const INPUT: Self = Self(1 << 1);
    pub const CLIPBOARD_TO_HOST: Self = Self(1 << 2);
    pub const CLIPBOARD_TO_VIEWER: Self = Self(1 << 3);
    pub const FILES_TO_HOST: Self = Self(1 << 4);
    pub const FILES_TO_VIEWER: Self = Self(1 << 5);
    pub const RECORDING: Self = Self(1 << 6);
    pub const CHAT: Self = Self(1 << 7);
    pub const SYSTEM_SUMMARY: Self = Self(1 << 8);
    pub const POWER: Self = Self(1 << 9);
    pub const ANNOTATE: Self = Self(1 << 10);
    pub const PEN: Self = Self(1 << 11);
    pub const TOUCH: Self = Self(1 << 12);
    pub const TALK_TO_HOST: Self = Self(1 << 13);
    pub const TALK_TO_VIEWER: Self = Self(1 << 14);
    pub const SCREENSHOT: Self = Self(1 << 15);

    pub const fn union(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }

    pub fn contains(self, other: Self) -> bool {
        self.0 & other.0 == other.0
    }

    pub fn is_empty(self) -> bool {
        self.0 == 0
    }

    pub(crate) fn removing(self, other: Self) -> Self {
        Self(self.0 & !other.0)
    }
}

impl BitOr for SessionPermission {
    type Output = Self;

    fn bitor(self, rhs: Self) -> Self {
        self.union(rhs)
    }
}

/// Values come from authenticated admission and are kept off the wire.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SessionPermissionBinding {
    pub session_id: Uuid,
    pub actor_id: String,
    pub target_id: String,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionPermissionSnapshot {
    #[serde(rename = "sessionID")]
    pub session_id: Uuid,
    pub revision: u64,
    grants: u32,
}

impl SessionPermissionSnapshot {
    pub fn permissions(self) -> SessionPermission {
        SessionPermission(self.grants)
    }

    pub fn message(self, capabilities: &SessionCapabilities) -> Result<Option<Message>> {
        if !capabilities.is_host() || !capabilities.supports(SessionCapability::SessionPermissions) {
            return Ok(None);
        }
        Message::json(MessageKind::SessionPermissions, &self).map(Some)
    }
}

/// Own one mirror per authenticated control connection.
#[derive(Default)]
pub struct SessionPermissionMirror {
    snapshot: Option<SessionPermissionSnapshot>,
}

impl SessionPermissionMirror {
    pub fn snapshot(&self) -> Option<SessionPermissionSnapshot> {
        self.snapshot
    }

    pub fn receive(&mut self, message: &Message, capabilities: &SessionCapabilities) -> Result<SessionPermission> {
        if message.kind != MessageKind::SessionPermissions || !capabilities.is_viewer() || !capabilities.supports(SessionCapability::SessionPermissions) {
            return Err(DeskError::invalid("会话未协商权限快照"));
        }
        let incoming: SessionPermissionSnapshot = message.read_json()?;
        let removed = if let Some(current) = self.snapshot {
            if incoming.session_id != current.session_id || incoming.revision <= current.revision {
                return Err(DeskError::invalid("权限快照已过期"));
            }
            current.permissions().removing(incoming.permissions())
        } else {
            if incoming.revision == 0 {
                return Err(DeskError::invalid("无效的权限快照版本"));
            }
            SessionPermission::default()
        };
        self.snapshot = Some(incoming);
        Ok(removed)
    }
}

#[derive(Debug)]
pub struct SessionPermissionTicket {
    gate_id: Uuid,
    revision: u64,
    required: SessionPermission,
}

impl SessionPermissionTicket {
    pub fn revision(&self) -> u64 {
        self.revision
    }
}

struct Policy {
    snapshot: SessionPermissionSnapshot,
    ended: bool,
    deadline: Option<Instant>,
}

impl Policy {
    fn update(&mut self, permissions: SessionPermission) -> SessionPermission {
        let previous = self.snapshot.permissions();
        if previous != permissions {
            self.snapshot.revision += 1;
            self.snapshot.grants = permissions.0;
        }
        previous.removing(permissions)
    }
}

/// The effect closure commits one bounded operation under the same lock as policy updates.
/// The closure must not reenter this gate. Deferred work must return with its original ticket.
pub struct SessionPermissionGate {
    gate_id: Uuid,
    binding: SessionPermissionBinding,
    policy: Mutex<Policy>,
}

impl SessionPermissionGate {
    pub fn new(binding: SessionPermissionBinding, permissions: SessionPermission, deadline: Option<Instant>) -> Self {
        let snapshot = SessionPermissionSnapshot { session_id: binding.session_id, revision: 1, grants: permissions.0 };
        Self { gate_id: Uuid::new_v4(), binding, policy: Mutex::new(Policy { snapshot, ended: false, deadline }) }
    }

    fn active(&self, policy: &Policy) -> bool {
        !policy.ended && policy.deadline.is_none_or(|deadline| Instant::now() < deadline)
    }

    pub fn renew(&self, deadline: Instant) -> bool {
        let mut policy = self.policy.lock().unwrap();
        if !self.active(&policy) || deadline <= Instant::now() {
            return false;
        }
        if let Some(current) = policy.deadline.as_mut() {
            *current = (*current).max(deadline);
            return true;
        }
        false
    }

    pub fn snapshot(&self) -> SessionPermissionSnapshot {
        let policy = self.policy.lock().unwrap();
        let mut snapshot = policy.snapshot;
        if !self.active(&policy) && snapshot.grants != 0 {
            snapshot.revision += 1;
            snapshot.grants = 0;
        }
        snapshot
    }

    pub fn replace(&self, permissions: SessionPermission) -> SessionPermission {
        let mut policy = self.policy.lock().unwrap();
        let next = if self.active(&policy) { permissions } else { SessionPermission::default() };
        policy.update(next)
    }

    pub fn set_grant(&self, grant: SessionPermission, allowed: bool) {
        self.replace_grants(grant, if allowed { grant } else { SessionPermission::default() });
    }

    pub fn replace_grants(&self, managed: SessionPermission, grants: SessionPermission) {
        let mut policy = self.policy.lock().unwrap();
        if self.active(&policy) {
            let previous = policy.snapshot.permissions();
            policy.update(previous.removing(managed) | SessionPermission(grants.0 & managed.0));
        }
    }

    pub fn end(&self) -> SessionPermission {
        let mut policy = self.policy.lock().unwrap();
        policy.ended = true;
        policy.update(SessionPermission::default())
    }

    pub fn authorize(&self, required: SessionPermission, binding: &SessionPermissionBinding) -> Option<SessionPermissionTicket> {
        let policy = self.policy.lock().unwrap();
        (self.active(&policy) && self.binding == *binding && !required.is_empty() && policy.snapshot.permissions().contains(required))
            .then(|| SessionPermissionTicket { gate_id: self.gate_id, revision: policy.snapshot.revision, required })
    }

    /// None means the effect was skipped. A returned Result retains the effect's own failure.
    pub fn perform<T>(&self, ticket: &SessionPermissionTicket, required: SessionPermission, effect: impl FnOnce() -> T) -> Option<T> {
        let policy = self.policy.lock().unwrap();
        (self.active(&policy) && self.gate_id == ticket.gate_id && policy.snapshot.revision == ticket.revision && ticket.required == required).then(effect)
    }
}
