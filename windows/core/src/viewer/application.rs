//! Scope and correlation for a viewer that can prove the rendered media stream.
use crate::error::{DeskError, Result};
use crate::remote_application::{ApplicationRequest as Request, ApplicationResponse as Reply, ApplicationSelection, RemoteApplication};
use std::time::Duration;
use tokio::time::Instant;
use uuid::Uuid;

#[derive(Default)]
pub(super) struct ApplicationViewer {
    pub(super) application_only: bool,
    list: Option<Uuid>,
    catalog: Vec<RemoteApplication>,
    pending: Option<(Uuid, Target)>,
    selection: Option<ApplicationSelection>,
    awaiting_frame: bool,
    pub(super) deadline: Option<Instant>,
}

#[derive(Clone, Copy, PartialEq)]
enum Target {
    Application,
    Window,
    Desktop,
}

#[derive(PartialEq, Debug)]
pub(super) enum Update {
    Ignore,
    Forward,
    Rebind,
}

impl ApplicationViewer {
    pub(super) fn require_selection(&mut self) {
        self.application_only = true;
        self.deadline = Some(Instant::now() + Duration::from_secs(15));
    }

    pub(super) fn access_granted(&mut self) {
        if self.needs_selection() && self.pending.is_none() {
            self.deadline = None;
        }
    }

    pub(super) fn needs_selection(&self) -> bool {
        self.application_only && self.selection.is_none()
    }

    pub(super) fn scoped(&self) -> bool {
        self.application_only || self.selection.is_some() || self.deadline.is_some()
    }

    pub(super) fn blocks_input(&self) -> bool {
        self.needs_selection() || self.deadline.is_some() || self.selection.as_ref().is_some_and(|s| !s.focused)
    }

    pub(super) fn epoch(&self) -> Option<Uuid> {
        self.selection.as_ref().map(|s| s.epoch)
    }

    pub(super) fn waiting(&self) -> bool {
        self.awaiting_frame
    }

    /// Local IDs are only selectors into the most recent live catalog. The host checks them again.
    pub(super) fn begin(&mut self, request: &Request, available: bool, may_launch: bool) -> std::result::Result<bool, Reply> {
        let id = match *request {
            Request::Dismiss { id } => {
                if self.list != Some(id) || self.pending.is_some() {
                    return Ok(false);
                }
                self.clear_catalog();
                return Ok(true);
            }
            Request::List { id } | Request::Select { id, .. } | Request::Desktop { id } => id,
        };
        if !available || self.deadline.is_some() {
            return Err(Reply::Failure { id, error: "请先恢复画面或等待当前操作完成".into() });
        }
        let target = match *request {
            Request::List { .. } => {
                self.clear_catalog();
                self.list = Some(id);
                return Ok(true);
            }
            Request::Select { application, window, activate, .. } => {
                let can_open = may_launch && activate == Some(true);
                let valid = self.catalog.iter().any(|item| {
                    item.id == application
                        && match window {
                            Some(id) => item.windows.iter().any(|w| w.id == id && (can_open || w.requires_restore != Some(true))),
                            None => can_open || item.windows.iter().any(|w| w.requires_restore != Some(true)),
                        }
                });
                if !valid {
                    return Err(Reply::Failure { id, error: "应用列表已过期，请刷新".into() });
                }
                if window.is_some() { Target::Window } else { Target::Application }
            }
            Request::Desktop { .. } if self.application_only => return Err(Reply::Failure { id, error: "仅应用模式不能切换到桌面".into() }),
            Request::Desktop { .. } if self.selection.is_some() => Target::Desktop,
            _ => return Ok(false),
        };
        self.pending = Some((id, target));
        self.deadline = Some(Instant::now() + Duration::from_secs(35));
        Ok(true)
    }

    pub(super) fn receive(&mut self, reply: &Reply) -> Result<Update> {
        match reply {
            Reply::Catalog { id, applications } if self.list == Some(*id) && self.pending.is_none() => {
                self.catalog.clone_from(applications);
            }
            Reply::Thumbnail { id, window, .. }
                if self.list == Some(*id) && self.pending.is_none() && self.catalog.iter().any(|a| a.windows.iter().any(|w| w.id == *window)) => {}
            Reply::Failure { id, .. } if self.pending.is_some_and(|p| p.0 == *id) => {
                self.pending = None;
                if !self.awaiting_frame {
                    self.deadline = None;
                }
            }
            Reply::Failure { id, .. } if self.list == Some(*id) => self.clear_catalog(),
            Reply::State { selection: None, .. } if self.application_only => return Err(DeskError::invalid("仅应用模式不能切换到桌面")),
            Reply::State { id, selection } => {
                if let Some(id) = id {
                    let Some((pending, target)) = self.pending else { return Ok(Update::Ignore) };
                    if *id != pending {
                        return Ok(Update::Ignore);
                    }
                    if (target == Target::Desktop) != selection.is_none()
                        || (target == Target::Window) != selection.as_ref().is_some_and(|s| s.window_title.is_some())
                    {
                        return Err(DeskError::invalid("远程应用切换回复不匹配"));
                    }
                    self.pending = None;
                    self.clear_catalog();
                } else {
                    let (Some(old), Some(next)) = (&self.selection, selection) else { return Ok(Update::Ignore) };
                    if old.epoch == next.epoch {
                        self.selection.clone_from(selection);
                        return Ok(Update::Forward);
                    }
                }
                self.selection.clone_from(selection);
                self.awaiting_frame = true;
                self.deadline = Some(Instant::now() + Duration::from_secs(35));
                return Ok(Update::Rebind);
            }
            _ => return Ok(Update::Ignore),
        }
        Ok(Update::Forward)
    }

    pub(super) fn presented(&mut self) -> bool {
        if !self.awaiting_frame || self.pending.is_some() {
            return false;
        }
        self.awaiting_frame = false;
        self.deadline = None;
        true
    }

    fn clear_catalog(&mut self) {
        self.list = None;
        self.catalog.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::remote_application::ApplicationWindow;

    #[test]
    fn application_only_disallows_desktop_and_requires_an_exact_presentation() {
        let mut viewer = ApplicationViewer::default();
        viewer.require_selection();
        assert!(viewer.deadline.is_some());
        viewer.access_granted();
        assert!(viewer.deadline.is_none());
        let id = Uuid::new_v4();
        assert!(viewer.needs_selection() && viewer.blocks_input() && viewer.scoped());
        assert!(viewer.begin(&Request::Desktop { id }, true, true).is_err());
        let application = Uuid::new_v4();
        let item = RemoteApplication { id: application, key: "a".repeat(32), name: "Editor".into(), windows: vec![] };
        assert!(viewer.begin(&Request::List { id }, true, true).unwrap());
        viewer.receive(&Reply::Catalog { id, applications: vec![item] }).unwrap();
        let id = Uuid::new_v4();
        assert!(viewer.begin(&Request::Select { id, application, window: None, activate: Some(true) }, true, true).unwrap());
        let selected = ApplicationSelection { epoch: Uuid::new_v4(), name: "Editor".into(), window_title: None, focused: true };
        assert_eq!(viewer.receive(&Reply::State { id: Some(id), selection: Some(selected) }).unwrap(), Update::Rebind);
        assert!(viewer.blocks_input() && viewer.presented() && !viewer.blocks_input());
        assert!(viewer.begin(&Request::Desktop { id }, true, true).is_err());
        assert!(viewer.receive(&Reply::State { id: None, selection: None }).is_err());
        assert!(viewer.scoped() && viewer.epoch().is_some());
    }

    #[test]
    fn scoped_viewer_tracks_focus_and_blocks_stale_selections() {
        let mut v = ApplicationViewer::default();
        let id = Uuid::new_v4();
        let application = Uuid::new_v4();
        let window = Uuid::new_v4();
        let select = Request::Select { id, application, window: Some(window), activate: Some(false) };
        assert!(v.begin(&select, true, true).is_err());
        let list = Uuid::new_v4();
        assert!(v.begin(&Request::List { id: list }, true, false).unwrap());
        let mut app = RemoteApplication { id: application, key: "f".repeat(32), name: "Editor".into(), windows: vec![] };
        let catalog = |app| Reply::Catalog { id: list, applications: vec![app] };
        v.receive(&catalog(app.clone())).unwrap();
        let closed = |activate| Request::Select { id, application, window: None, activate };
        assert!(v.begin(&closed(Some(true)), true, false).is_err());
        assert!(v.begin(&closed(None), true, true).is_err());
        assert!(v.begin(&closed(Some(false)), true, true).is_err());
        let minimized = Uuid::new_v4();
        app.windows.push(ApplicationWindow { id: minimized, title: "B".into(), requires_restore: Some(true) });
        v.receive(&catalog(app.clone())).unwrap();
        let restore = |activate| Request::Select { id, application, window: Some(minimized), activate: Some(activate) };
        assert!(v.begin(&restore(true), true, false).is_err());
        assert!(v.begin(&restore(false), true, true).is_err());
        assert!(v.begin(&closed(Some(true)), true, false).is_err());
        assert!(v.begin(&restore(true), true, true).unwrap());
        assert_eq!(v.receive(&Reply::Failure { id, error: "stale".into() }).unwrap(), Update::Forward);
        app.windows.push(ApplicationWindow { id: window, title: "A".into(), requires_restore: None });
        v.receive(&catalog(app)).unwrap();
        assert!(v.begin(&select, true, false).unwrap());
        assert!(v.blocks_input());
        let mut s = ApplicationSelection { epoch: Uuid::new_v4(), name: "Editor".into(), window_title: Some("A".into()), focused: true };
        let state = |id, selection| Reply::State { id, selection };
        assert_eq!(v.receive(&state(Some(list), Some(s.clone()))).unwrap(), Update::Ignore);
        assert_eq!(v.receive(&state(Some(id), Some(s.clone()))).unwrap(), Update::Rebind);
        assert!(v.blocks_input() && v.presented());
        assert_eq!(v.epoch(), Some(s.epoch));
        assert!(!v.blocks_input() && v.scoped());
        s.focused = false;
        assert_eq!(v.receive(&state(None, Some(s.clone()))).unwrap(), Update::Forward);
        assert!(v.blocks_input() && !v.presented());
        s.epoch = Uuid::new_v4();
        s.focused = true;
        assert_eq!(v.receive(&state(None, Some(s.clone()))).unwrap(), Update::Rebind);
        assert!(v.blocks_input() && v.presented());
        assert!(v.begin(&Request::Desktop { id: list }, true, true).unwrap());
        assert_eq!(v.receive(&state(Some(list), None)).unwrap(), Update::Rebind);
        assert!(v.blocks_input() && v.presented());
        assert!(!v.scoped());
        assert_eq!(v.receive(&state(None, Some(s))).unwrap(), Update::Ignore);
    }
}
