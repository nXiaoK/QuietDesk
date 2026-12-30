//! Local mode consent and ownership are serialized by the capture worker.

use super::app::{HostNotice, MappingConsent};
use super::desktop_session::display_events;
use super::displays::ModeProposal;
use crate::display_modes::{DisplayEvents, LiveMode, ModeOutcome};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};
use tokio::sync::oneshot;

static DESKTOP_WRITER: Mutex<()> = Mutex::new(());
const CONSENT_WINDOW: Duration = Duration::from_secs(30);
const MODE_WINDOW: Duration = Duration::from_secs(30 * 60);

#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub(super) struct Fence {
    pub session: u64,
    pub approval: u64,
}

static HOST_GENERATION: Mutex<Fence> = Mutex::new(Fence { session: 0, approval: 0 });

impl Fence {
    pub fn start_session() {
        HOST_GENERATION.lock().unwrap().session += 1;
    }

    pub fn invalidate_approval() {
        HOST_GENERATION.lock().unwrap().approval += 1;
    }

    pub fn current() -> Self {
        *HOST_GENERATION.lock().unwrap()
    }
}

pub(super) type Notice = Arc<dyn Fn(HostNotice) + Send + Sync>;

pub(super) struct Request {
    pub approved_session: Fence,
    pub consent: MappingConsent,
    pub notify: Notice,
}

struct Pending {
    proposal: ModeProposal,
    approval: Approval,
}

struct Approval {
    request: Request,
    capture_revision: u64,
    events: DisplayEvents,
    expires: Instant,
    decision: oneshot::Receiver<bool>,
}

struct Active {
    proposal: ModeProposal,
    notify: Notice,
    fence: Fence,
    events: DisplayEvents,
    expires: Instant,
    _writer: MutexGuard<'static, ()>,
}

#[derive(Default)]
pub(super) struct Session {
    pending: Option<Pending>,
    active: Option<Active>,
    restoring: Option<Approval>,
}

impl Session {
    pub fn toggle(&mut self, request: Request, revision: u64, candidate: impl FnOnce() -> Option<ModeProposal>) {
        if let Some(active) = &self.active {
            if self.restoring.is_none() {
                self.restoring = Some(Approval::prompt(request, revision, display_events(), active.proposal.label(true), true));
            }
            return;
        }
        if self.pending.is_some() {
            return;
        }
        let events = display_events();
        let Some(proposal) = candidate() else {
            (request.notify)(HostNotice::ModeStatus("当前采集没有可安全切换的显示模式".into()));
            return;
        };
        let approval = Approval::prompt(request, revision, events, proposal.label(false), false);
        self.pending = Some(Pending { proposal, approval });
    }

    pub fn poll_delay(&self) -> Option<Duration> {
        if self.pending.is_some() || self.active.is_some() { Some(Duration::from_millis(250)) } else { None }
    }

    pub fn tick(&mut self, revision: u64, capture_eligible: bool, selected: Option<u32>) {
        if let Some(active) = &self.active {
            if let Some(outcome) = active.lost_ownership(Fence::current()) {
                self.restoring = None;
                self.active.take().unwrap().report(outcome);
            } else if active.expires <= Instant::now() || selected.is_some_and(|id| !active.proposal.is_for(id)) {
                self.release(true);
            } else if let Some(approval) = &mut self.restoring
                && let Some(allowed) = approval.settled(revision, capture_eligible)
            {
                let approval = self.restoring.take().unwrap();
                if allowed {
                    self.restore(true, Some(&approval));
                }
            }
        }
        let Some(pending) = &mut self.pending else { return };
        let Some(allowed) = pending.approval.settled(revision, capture_eligible) else { return };
        let Pending { proposal, approval } = self.pending.take().unwrap();
        if !allowed {
            report(&approval.request.notify, ModeOutcome::NeverApplied);
            return;
        }
        let Ok(writer) = DESKTOP_WRITER.try_lock() else {
            report(&approval.request.notify, ModeOutcome::NeverApplied);
            return;
        };
        let outcome = {
            let fence = HOST_GENERATION.lock().unwrap();
            if !approval.matches(*fence) {
                ModeOutcome::NeverApplied
            } else {
                proposal.change.apply(|| proposal.read(), |target| approval.matches(*fence) && proposal.write(target))
            }
        };
        let Request { approved_session, notify, consent } = approval.request;
        drop(consent);
        report(&notify, outcome);
        if outcome == ModeOutcome::Applied {
            self.active =
                Some(Active { proposal, notify, fence: approved_session, events: approval.events, expires: Instant::now() + MODE_WINDOW, _writer: writer });
        }
    }

    pub fn release(&mut self, desktop_ready: bool) {
        if let Some(pending) = self.pending.take() {
            report(&pending.approval.request.notify, ModeOutcome::NeverApplied);
        }
        self.restoring = None;
        self.restore(desktop_ready, None);
    }

    fn restore(&mut self, desktop_ready: bool, approval: Option<&Approval>) {
        let fence = HOST_GENERATION.lock().unwrap();
        if approval.is_some_and(|approval| !approval.matches(*fence)) {
            return;
        }
        let Some(active) = self.active.take() else { return };
        let outcome = if !desktop_ready {
            ModeOutcome::RestoreFailed
        } else if let Some(outcome) = active.lost_ownership(*fence) {
            outcome
        } else {
            let proposal = &active.proposal;
            proposal.change.restore(|| proposal.read(), |original| active.events.allows_restore(display_events()) && proposal.write(original))
        };
        drop(fence);
        active.report(outcome);
    }
}

impl Approval {
    fn prompt(request: Request, capture_revision: u64, events: DisplayEvents, label: String, restoring: bool) -> Self {
        let (reply, decision) = oneshot::channel();
        let expires = Instant::now() + CONSENT_WINDOW;
        (request.notify)(HostNotice::ModeApproval { label, restoring, reply });
        Self { request, capture_revision, events, expires, decision }
    }

    fn matches(&self, fence: Fence) -> bool {
        fence == self.request.approved_session && self.events == display_events() && self.expires > Instant::now()
    }

    fn settled(&mut self, revision: u64, capture_eligible: bool) -> Option<bool> {
        if !capture_eligible || self.capture_revision != revision || !self.matches(Fence::current()) {
            return Some(false);
        }
        match self.decision.try_recv() {
            Ok(allowed) => Some(allowed),
            Err(oneshot::error::TryRecvError::Empty) => None,
            Err(oneshot::error::TryRecvError::Closed) => Some(false),
        }
    }
}

impl Active {
    fn report(&self, outcome: ModeOutcome) {
        report(&self.notify, outcome);
    }

    fn lost_ownership(&self, fence: Fence) -> Option<ModeOutcome> {
        let live = self.proposal.read();
        if matches!(live, LiveMode::Removed) {
            return Some(ModeOutcome::Removed);
        }
        if fence.session != self.fence.session || !self.events.allows_restore(display_events()) {
            return Some(ModeOutcome::Changed);
        }
        match live {
            LiveMode::Present(live) if live == self.proposal.change.target => None,
            LiveMode::Present(_) => Some(ModeOutcome::Changed),
            LiveMode::Unavailable => Some(ModeOutcome::RestoreFailed),
            LiveMode::Removed => unreachable!(),
        }
    }
}

fn report(notify: &Notice, outcome: ModeOutcome) {
    let label = match outcome {
        ModeOutcome::Applied => "已临时匹配本机显示模式",
        ModeOutcome::Restored => "已恢复本机原显示模式",
        ModeOutcome::NeverApplied => "未应用临时显示模式",
        ModeOutcome::Removed => "显示器已断开，恢复已跳过",
        ModeOutcome::Changed => "显示设置或会话已变化，保留当前模式",
        ModeOutcome::RestoreFailed => "无法确认原显示模式已恢复，请检查 Windows 显示设置",
    };
    log::info!("{label}");
    notify(HostNotice::ModeStatus(label.into()));
}
