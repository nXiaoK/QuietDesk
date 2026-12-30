//! Local authorization for one planned change of desktop source on an already
//! authenticated control connection. No connection, desktop or OS privileges
//! are obtained here. Neither an OS desktop notification nor a peer message is
//! a local approval. Ordinary hosts still end on every desktop interruption.
mod transition;
pub use transition::{DisplayChange, DisplayRequest, ViewerHandoff, ViewerPhase};

use crate::capabilities::{SessionCapabilities, SessionCapability};
use crate::media::{MediaFrameHeader, MediaStreamId};
use crate::messages::DesktopWait;
use crate::session_permissions::{
    SessionPermission as Permission, SessionPermissionBinding, SessionPermissionGate, SessionPermissionSnapshot, SessionPermissionTicket,
};
use std::time::{Duration, Instant};
use uuid::Uuid;

const REQUIRED: Permission = Permission::VIEW.union(Permission::INPUT);

fn next_stream(previous: Option<MediaStreamId>, stream: MediaStreamId) -> bool {
    !stream.session_id.is_nil()
        && stream.transport_epoch > 0
        && stream.codec_epoch > 0
        && previous
            .is_none_or(|old| old.session_id == stream.session_id && old.transport_epoch < stream.transport_epoch && old.codec_epoch < stream.codec_epoch)
}

/// Supplied only by local authenticated admission. The user identifier is an
/// opaque local reference, never a user name or Windows credential.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Approval {
    pub controller: Uuid,
    pub machine: Uuid,
    pub machine_version: i64,
    pub boot: Uuid,
    pub user: Uuid,
    pub grant: Uuid,
    pub initial_grants: Permission,
    pub continued_grants: Permission,
}

/// Each source must independently confirm approval, the local desktop lease
/// and its expiry. These types deliberately have no wire decoder.
#[derive(Clone, Copy)]
pub struct LocalLease {
    pub approval: Approval,
    pub source: Uuid,
    pub expires: Instant,
}

/// Return this value with every queued item, including display receipts.
/// A permissions revision alone is not unique across connections.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Stamp {
    pub session_id: Uuid,
    pub surface_epoch: u64,
    pub revision: u64,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Stop {
    Interrupted(DesktopWait),
    Revoked,
    Disconnected,
    Cancelled,
    Expired,
    TimedOut,
    WrongSource,
    CleanupFailed,
    Protocol,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Phase {
    AwaitingLease,
    AwaitingKeyframe,
    AwaitingCommit(MediaFrameHeader),
    AwaitingPresentation(MediaFrameHeader),
    Interactive,
    AwaitingClear,
    Ended(Stop),
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct State {
    pub phase: Phase,
    pub stamp: Stamp,
    pub permissions: SessionPermissionSnapshot,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Action {
    Frame(MediaFrameHeader),
    Input,
}

impl Action {
    fn permission(self) -> Permission {
        match self {
            Self::Frame(_) => Permission::VIEW,
            Self::Input => REQUIRED,
        }
    }
}

/// Non-cloneable. The original action and permission cannot be substituted
/// between queue admission and the bounded operation that consumes it.
pub struct Ticket {
    stamp: Stamp,
    action: Action,
    permission: SessionPermissionTicket,
}

/// One owner serializes changes, revocation, and bounded effects. The owner
/// must retire the old source and clear both queues on entry to AwaitingClear.
/// Never carry a Handoff through a reconnect, including a resumed relay route.
pub struct Handoff {
    approval: Approval,
    binding: SessionPermissionBinding,
    permissions: SessionPermissionGate,
    expires: Instant,
    wait_limit: Duration,
    wait_until: Option<Instant>,
    phase: Phase,
    epoch: u64,
    lease: Option<LocalLease>,
    stream: Option<MediaStreamId>,
    retired: Option<Uuid>,
    pending: Option<DisplayRequest>,
}

impl Handoff {
    /// Authenticate and negotiate the dedicated admission path first. This
    /// constructor creates a fresh connection identity with zero permissions.
    pub fn new(capabilities: &SessionCapabilities, approval: Approval, expires: Instant, wait_limit: Duration) -> Option<Self> {
        let now = Instant::now();
        if !capabilities.is_host()
            || !capabilities.supports(SessionCapability::SessionPermissions)
            || !capabilities.supports(SessionCapability::DesktopTransitionV1)
            || expires <= now
            || wait_limit.is_zero()
            || approval.machine_version <= 0
            || !approval.initial_grants.contains(REQUIRED)
            || !approval.continued_grants.contains(REQUIRED)
            || [approval.controller, approval.machine, approval.boot, approval.user, approval.grant].iter().any(Uuid::is_nil)
        {
            return None;
        }
        let binding =
            SessionPermissionBinding { session_id: Uuid::new_v4(), actor_id: approval.controller.to_string(), target_id: approval.machine.to_string() };
        Some(Self {
            approval,
            permissions: SessionPermissionGate::new(binding.clone(), Permission::default(), Some(expires)),
            binding,
            expires,
            wait_limit,
            wait_until: Some(now.checked_add(wait_limit)?.min(expires)),
            phase: Phase::AwaitingLease,
            epoch: 1,
            lease: None,
            stream: None,
            retired: None,
            pending: None,
        })
    }

    /// Schedule a local timeout here. Also enforce it synchronously on every
    /// operation, even if a timer callback cannot run in time.
    pub fn deadline(&self) -> Option<Instant> {
        if matches!(self.phase, Phase::Ended(_)) {
            return None;
        }
        let expires = self.lease.map_or(self.expires, |lease| lease.expires.min(self.expires));
        Some(self.wait_until.map_or(expires, |until| until.min(expires)))
    }

    fn expire(&mut self) {
        let now = Instant::now();
        if now >= self.expires || self.lease.is_some_and(|lease| now >= lease.expires) {
            self.stop(Stop::Expired);
        } else if self.wait_until.is_some_and(|until| now >= until) {
            self.stop(Stop::TimedOut);
        }
    }

    pub fn state(&mut self) -> State {
        self.expire();
        let permissions = self.permissions.snapshot();
        let stamp = Stamp { session_id: permissions.session_id, revision: permissions.revision, surface_epoch: self.epoch };
        State { phase: self.phase, stamp, permissions }
    }

    pub fn stop(&mut self, reason: Stop) {
        if !matches!(self.phase, Phase::Ended(_)) {
            self.permissions.end();
            self.pending = None;
            self.lease = None;
            self.stream = None;
            self.wait_until = None;
            self.phase = Phase::Ended(reason);
        }
    }

    /// The second source must supply a fresh lease for the same local approval.
    /// Media session IDs are distinct from permission session IDs in QuietDesk.
    pub fn attach(&mut self, stamp: Stamp, lease: LocalLease, stream: MediaStreamId) -> bool {
        if self.state().stamp != stamp || self.phase != Phase::AwaitingLease {
            return false;
        }
        if self.approval != lease.approval || lease.source.is_nil() || Some(lease.source) == self.retired {
            self.stop(Stop::WrongSource);
            return false;
        }
        if Instant::now() >= lease.expires {
            self.stop(Stop::Expired);
            return false;
        }
        if !next_stream(self.stream, stream) {
            return false;
        }
        self.stream = Some(stream);
        self.lease = Some(lease);
        self.permissions.replace(Permission::VIEW);
        self.phase = Phase::AwaitingKeyframe;
        true
    }

    pub fn enqueue(&mut self, stamp: Stamp, action: Action) -> Option<Ticket> {
        if self.state().stamp != stamp {
            return None;
        }
        match action {
            Action::Frame(frame) if self.stream == Some(frame.stream) && frame.frame_id != 0 => match self.phase {
                Phase::AwaitingKeyframe if frame.is_idr && frame.frame_id == 1 => {}
                Phase::Interactive => {}
                _ => return None,
            },
            Action::Input if self.phase == Phase::Interactive => {}
            _ => return None,
        }
        let permission = self.permissions.authorize(action.permission(), &self.binding)?;
        Some(Ticket { stamp, action, permission })
    }

    /// Check local approval again before an individual write or delivery. A
    /// failed operation cannot arm the first-frame acknowledgement. Deferred
    /// work must hold a ticket until the last cancellable point.
    pub fn perform(&mut self, ticket: Ticket, verify: impl FnOnce() -> Result<LocalLease, Stop>, effect: impl FnOnce(Action) -> bool) -> bool {
        if self.state().stamp != ticket.stamp {
            return false;
        }
        if !matches!(self.phase, Phase::AwaitingKeyframe | Phase::Interactive) || !self.revalidate(verify()) {
            return false;
        }
        if self.permissions.perform(&ticket.permission, ticket.action.permission(), || effect(ticket.action)) != Some(true) {
            return false;
        }
        if self.phase == Phase::AwaitingKeyframe
            && let Action::Frame(header) = ticket.action
        {
            self.phase = Phase::AwaitingCommit(header);
        }
        true
    }

    fn revalidate(&mut self, result: Result<LocalLease, Stop>) -> bool {
        let Some(current) = self.lease else { return false };
        let valid = match result {
            Ok(lease) => lease,
            Err(reason) => {
                self.stop(reason);
                return false;
            }
        };
        if valid.approval != self.approval || valid.source != current.source {
            self.stop(Stop::WrongSource);
            return false;
        }
        self.lease = Some(LocalLease { expires: current.expires.min(valid.expires), ..current });
        self.expire();
        self.lease.is_some()
    }

    /// Only the local media transaction can confirm commit. Neither a send
    /// completion nor a viewer decoder-ready event is a commitment.
    pub fn committed(&mut self, stamp: Stamp, frame: MediaFrameHeader) -> bool {
        if self.state().stamp != stamp || self.phase != Phase::AwaitingCommit(frame) {
            return false;
        }
        self.phase = Phase::AwaitingPresentation(frame);
        true
    }

    /// The viewer must have presented this exact keyframe and the local lease
    /// must still be valid. Stale receipts cannot trigger an OS lookup.
    fn presented(&mut self, stamp: Stamp, frame: MediaFrameHeader, verify: impl FnOnce() -> Result<LocalLease, Stop>) -> bool {
        if self.state().stamp != stamp || self.phase != Phase::AwaitingPresentation(frame) || !self.revalidate(verify()) {
            return false;
        }
        self.permissions.replace(REQUIRED);
        self.phase = Phase::Interactive;
        self.wait_until = None;
        true
    }

    /// A planned transition first removes all rights. OS interruptions,
    /// cancellation, approval loss and unknown desktops must call stop instead.
    pub fn begin_change(&mut self, stamp: Stamp, retire_source: impl FnOnce() -> bool) -> bool {
        if self.state().stamp != stamp || self.phase != Phase::Interactive || self.epoch != 1 {
            return false;
        }
        self.permissions.replace(Permission::default());
        self.retired = self.lease.take().map(|lease| lease.source);
        self.phase = Phase::AwaitingClear;
        self.wait_until = Some(Instant::now().checked_add(self.wait_limit).unwrap_or(self.expires).min(self.expires));
        if !retire_source() {
            self.stop(Stop::CleanupFailed);
            return false;
        }
        self.expire();
        self.phase == Phase::AwaitingClear
    }

    fn cleared(&mut self, stamp: Stamp) -> bool {
        if self.state().stamp != stamp || self.phase != Phase::AwaitingClear {
            return false;
        }
        // Only now issue a new epoch. Even a callback scheduled during the
        // zero-permission gap cannot attach the replacement desktop.
        self.epoch = 2;
        self.phase = Phase::AwaitingLease;
        true
    }
}

#[cfg(test)]
mod tests;
