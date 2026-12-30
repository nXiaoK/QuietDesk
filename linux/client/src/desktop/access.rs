//! Session-local grants and dialog identity shared by shortcuts and controls.
use super::*;
use quietdesk_core::session_permissions::{SessionPermission as Grant, SessionPermissionSnapshot};

#[derive(Default)]
pub(super) struct Access {
    pub negotiated: bool,
    pub snapshot: Option<SessionPermissionSnapshot>,
}

impl View {
    pub(super) fn permits(&self, needed: Grant) -> bool {
        self.access.snapshot.map_or(!self.access.negotiated, |s| {
            s.permissions().contains(needed)
        })
    }
    pub(super) fn desktop_target(&self) -> bool {
        self.connected
            && self.assist.is_none()
            && !self.applications.only()
            && !self.applications.visible()
            && self.applications.selection().is_none()
    }
    pub(super) fn clipboard_allowed(&self, to_host: bool) -> bool {
        self.desktop_target()
            && self.permits(if to_host {
                Grant::CLIPBOARD_TO_HOST
            } else {
                Grant::CLIPBOARD_TO_VIEWER
            })
    }
    pub(super) fn grants(&mut self, snapshot: SessionPermissionSnapshot) {
        self.access.snapshot = Some(snapshot);
        if !self.clipboard_allowed(false) {
            self.clipboard = None;
        }
    }
    pub(super) fn dialog_target(&self) -> (u64, u64, Option<(uuid::Uuid, u64)>) {
        (
            self.generation,
            self.applications.revision(),
            self.access.snapshot.map(|v| (v.session_id, v.revision)),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::session_permissions::{SessionPermissionBinding, SessionPermissionGate};

    #[test]
    fn directions_require_current_consent_and_dialogs_cannot_cross_a_regrant() {
        let mut view = View::new(1, String::new());
        view.connected = true;
        assert!(view.clipboard_allowed(true) && view.clipboard_allowed(false));
        view.access.negotiated = true;
        assert!(!view.clipboard_allowed(true) && !view.clipboard_allowed(false));
        let gate = SessionPermissionGate::new(
            SessionPermissionBinding {
                session_id: uuid::Uuid::new_v4(),
                actor_id: "viewer".into(),
                target_id: "host".into(),
            },
            Grant::VIEW | Grant::CLIPBOARD_TO_VIEWER,
            None,
        );
        view.grants(gate.snapshot());
        assert!(view.clipboard_allowed(false) && !view.clipboard_allowed(true));
        let original = view.dialog_target();
        view.clipboard = Some("synthetic".into());
        gate.replace(Grant::VIEW | Grant::CLIPBOARD_TO_HOST);
        view.grants(gate.snapshot());
        assert!(
            view.clipboard_allowed(true)
                && !view.clipboard_allowed(false)
                && view.clipboard.is_none()
        );
        gate.replace(Grant::VIEW | Grant::CLIPBOARD_TO_VIEWER);
        view.grants(gate.snapshot());
        assert_ne!(original, view.dialog_target());
        view.assist = Some(Default::default());
        assert!(!view.clipboard_allowed(false));
    }
}
