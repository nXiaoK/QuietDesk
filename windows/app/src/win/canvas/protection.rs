use super::*;
use quietdesk_core::messages::SessionEffectsResult;
use quietdesk_desktop_native::session::protection::{Effect, Protection};
use windows::Win32::Graphics::Gdi::ClientToScreen;

const EFFECT: usize = 410;
const LOCK: usize = 126;

impl Canvas {
    fn protection_allowed(&self) -> bool {
        self.current_generation()
            && self.connected
            && self.can_control
            && !self.closing
            && !self.handoff_withdrawn
            && !self.view_only
            && !self.paused
            && self.pending_pause.is_none()
            && !self.apps.bound()
            && !self.apps.catalog.blocks_input()
            && self.extension_tools.snapshot.is_none_or(|s| s.permissions().contains(SessionPermission::INPUT | SessionPermission::VIEW))
    }

    pub(super) fn effects_result(&mut self, reply: SessionEffectsResult) {
        if !self.chrome.protection.apply(&reply) {
            return;
        }
        let en = crate::win::localization::english();
        let message = match reply.error.as_deref() {
            Some(error) if !error.is_empty() => {
                if en {
                    L::privacy_failed.text()
                } else {
                    error
                }
            }
            _ => self.chrome.protection.shield().title(en),
        };
        self.set_status(message);
        self.chrome.update_identity();
        request_paint(self.window);
    }
}

fn menu(state: Protection, enabled: bool, can_lock: bool) -> windows::core::Result<Popup> {
    let en = crate::win::localization::english();
    unsafe {
        let menu = Popup::new()?;
        AppendMenuW(menu.0, MF_STRING | MF_GRAYED, 0, PCWSTR(wide(state.shield().title(en)).as_ptr()))?;
        AppendMenuW(menu.0, MF_SEPARATOR, 0, None)?;
        for (i, effect) in Effect::ALL.into_iter().enumerate() {
            let mut flags = MF_STRING;
            if !state.enabled(effect, enabled) {
                flags |= MF_GRAYED;
            }
            if state.checked(effect) {
                flags |= MF_CHECKED;
            }
            AppendMenuW(menu.0, flags, EFFECT + i, PCWSTR(wide(effect.title(en)).as_ptr()))?;
        }
        AppendMenuW(menu.0, MF_SEPARATOR, 0, None)?;
        AppendMenuW(menu.0, if can_lock { MF_STRING } else { MF_STRING | MF_GRAYED }, LOCK, L::lock_remote.wide())?;
        Ok(menu)
    }
}

/// TrackPopupMenu dispatches arbitrary native events. Do not hold a canvas
/// borrow across it. Refetch the window, grants and generation afterwards.
pub(super) unsafe fn show(window: HWND, mut anchor: POINT) {
    unsafe {
        let original = GetWindowLongPtrW(window, GWLP_USERDATA) as *mut Canvas;
        let (popup, mailbox, generation, observed) = {
            let Some(c) = original.as_mut() else { return };
            c.chrome.close_network_popover();
            if c.owns_input() {
                c.release();
            }
            c.stop_talk();
            let state = c.chrome.protection;
            let enabled = c.protection_allowed();
            let Ok(popup) = menu(state, enabled, enabled && c.tool_unavailable(LOCK).is_none()) else { return };
            (popup, c.mailbox.clone(), c.generation, state)
        };
        let _ = ClientToScreen(window, &mut anchor);
        let id = TrackPopupMenu(popup.0, TPM_RETURNCMD | TPM_NONOTIFY, anchor.x, anchor.y, None, window, None).0 as usize;
        let current = GetWindowLongPtrW(window, GWLP_USERDATA) as *mut Canvas;
        if current != original || id == 0 {
            return;
        }
        let Some(c) = current.as_mut() else { return };
        if !Arc::ptr_eq(&mailbox, &c.mailbox) || c.generation != generation || !c.protection_allowed() {
            return;
        }
        if id == LOCK {
            if c.tool_unavailable(LOCK).is_none() {
                tools::command(window, current, LOCK);
            }
            return;
        }
        if let Some(effect) = id.checked_sub(EFFECT).and_then(|idx| Effect::ALL.get(idx)).copied()
            && c.chrome.protection.checked(effect) == observed.checked(effect)
            && let Some(request) = c.chrome.protection.request(effect, true)
        {
            c.send(request);
            c.chrome.update_identity();
            c.set_status(c.chrome.protection.shield().title(crate::win::localization::english()));
            c.draw();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn connection_alone_does_not_enable_a_privacy_change() {
        let pop = menu(Protection::default(), true, false).unwrap();
        unsafe {
            assert_eq!(GetMenuItemCount(Some(pop.0)), 8);
            for id in (EFFECT..EFFECT + 4).chain([LOCK]) {
                let flags = GetMenuState(pop.0, id as u32, MF_BYCOMMAND);
                assert_ne!(flags, u32::MAX);
                assert_ne!(flags & MF_GRAYED.0, 0);
                assert_eq!(flags & MF_CHECKED.0, 0);
            }
        }
    }
}
