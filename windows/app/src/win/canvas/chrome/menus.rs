use super::*;

impl Popup {
    /// Snapshot menu state before TrackPopupMenu starts a nested event loop.
    /// A detached copy keeps all choices alive if the session closes.
    pub(super) fn copy_from(&self, target: &Self, first: u32) -> windows::core::Result<()> {
        unsafe {
            let count = u32::try_from(GetMenuItemCount(Some(self.0))).map_err(|_| windows::core::Error::from_thread())?;
            for i in first..count {
                let flags = GetMenuState(self.0, i, MF_BYPOSITION);
                if flags & MF_SEPARATOR.0 != 0 {
                    AppendMenuW(target.0, MF_SEPARATOR, 0, None)?;
                    continue;
                }
                let mut buf = [0u16; 768];
                GetMenuStringW(self.0, i, Some(&mut buf), MF_BYPOSITION);
                let id = GetMenuItemID(self.0, i as i32) as usize;
                let state = MENU_ITEM_FLAGS(flags & (MF_GRAYED.0 | MF_DISABLED.0 | MF_CHECKED.0));
                AppendMenuW(target.0, MF_STRING | state, id, PCWSTR(buf.as_ptr()))?;
            }
        }
        Ok(())
    }

    fn submenu(&self, label: L, child: &Self, enabled: bool) -> windows::core::Result<()> {
        unsafe {
            let copy = Self::new()?;
            child.copy_from(&copy, 0)?;
            let flags = if enabled { MF_POPUP } else { MF_POPUP | MF_GRAYED };
            AppendMenuW(self.0, flags, copy.0.0 as usize, label.wide())?;
            // The root owns the attached submenu from this point on.
            std::mem::forget(copy);
        }
        Ok(())
    }
}

impl Chrome {
    pub(super) fn sound_popup(&self) -> windows::core::Result<Popup> {
        unsafe {
            let root = Popup::new()?;
            let (enabled, playing) = self.audio.get();
            AppendMenuW(root.0, MF_STRING, MENU_REMOTE_AUDIO, L::playback_audio.wide())?;
            root.set_item(MENU_REMOTE_AUDIO, enabled, playing);
            root.submenu(L::bar_quality, &self.quality, self.connected.get())?;
            root.submenu(L::bar_input, &self.input, self.connected.get())?;
            AppendMenuW(root.0, MF_SEPARATOR, 0, None)?;
            AppendMenuW(root.0, MF_STRING, MENU_FULL_SCREEN, PCWSTR(wide(&self.fullscreen_menu_text()).as_ptr()))?;
            if self.full_screen {
                AppendMenuW(root.0, MF_STRING, MENU_PIN_TOOLBAR, L::pin_session_bar.wide())?;
                root.set_item(MENU_PIN_TOOLBAR, true, self.full_screen_pinned);
            }
            Ok(root)
        }
    }
}
