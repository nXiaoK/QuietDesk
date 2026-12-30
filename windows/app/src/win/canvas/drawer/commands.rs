use super::*;
use quietdesk_core::session_recording::RecordingStatus;

impl Drawer {
    pub(in crate::win::canvas) fn observe(&self, event: &SessionToolEvent) {
        self.chat.event(event);
        if matches!(event, SessionToolEvent::Chat(quietdesk_core::session_chat::SessionChatEvent::Text(_))) && self.active.get() != Some(Tab::Chat) {
            self.unread.set(true);
        }
        if matches!(event, SessionToolEvent::LocalChatConsent(false) | SessionToolEvent::Closed)
            || matches!(event,SessionToolEvent::Permissions{snapshot,..} if !snapshot.permissions().contains(SessionPermission::CHAT))
        {
            self.unread.set(false);
        }
    }
    pub(in crate::win::canvas) fn composing(&self, h: HWND) -> bool {
        h == self.chat.input
    }
    pub(in crate::win::canvas) fn toggle(&self) {
        if self.active.get().is_some() {
            if !self.required.get() {
                self.active.set(None);
            }
        } else {
            self.active.set(Some(if self.application_only.get() { Tab::Devices } else { Tab::Chat }));
        }
    }
    pub(in crate::win::canvas) fn applications(&self, visible: bool, required: bool, only: bool) -> bool {
        self.application_only.set(only);
        self.required.set(required && visible);
        let changed = self.picker.replace(visible) != visible;
        if visible {
            self.active.set(Some(Tab::Devices));
        }
        changed
    }
    pub(in crate::win::canvas) fn focused(&self, h: HWND) -> bool {
        self.tabs.contains(&h) || self.buttons.iter().any(|b| b.hwnd == h) || [self.chat.input, self.chat.history, self.note].contains(&h)
    }
}

impl Canvas {
    pub(in crate::win::canvas) fn update_drawer(&self) {
        let drawer = &self.chrome.drawer;
        let active = drawer.active.get();
        if active == Some(Tab::Chat) {
            drawer.unread.set(false);
        }
        self.chrome.update_drawer_badge();
        let Some(tab) = active else { return };
        self.refresh_tools();
        let grants = &self.extension_tools;
        let connected = self.connected && self.current_generation() && !self.closing;
        let desktop = connected && !self.apps.bound();
        let chat = desktop && grants.chat && grants.allowed(SessionPermission::CHAT);
        let compose = chat && grants.local_chat && grants.peer_chat;
        drawer.update(CONSENT, chat, grants.local_chat, Some(if grants.local_chat { L::chat_stop } else { L::chat_start }.text()));
        drawer.update(SEND, compose, false, None);
        enabled(drawer.chat.input, compose);
        drawer.chat.messages(&grants.messages);
        drawer.update(FILES, desktop && !self.launch.temporary(), false, None);
        drawer.update(APPS, connected && self.apps.catalog.available(), false, None);
        drawer.update(BACK, connected && !drawer.required.get(), false, None);
        drawer.update(SUMMARY, desktop && grants.summary && grants.allowed(SessionPermission::SYSTEM_SUMMARY), false, None);
        drawer.update(SYSTEM, desktop && tools::DESKTOP.iter().any(|(id, _, _)| *id != 126 && self.tool_unavailable(*id).is_none()), false, None);
        drawer.update(MENU_SCREENSHOT, self.screenshot_available(), false, None);
        let start = desktop && grants.can_start_recording() && !self.paused && self.pending_pause.is_none();
        drawer.update(RECORD, start, false, None);
        drawer.update(RECORD_AUDIO, start && self.audio_playing && !self.audio_pending, false, None);
        let waiting = matches!(grants.recording_status, Some(RecordingStatus::Waiting));
        drawer.update(
            STOP_RECORD,
            connected && grants.can_stop_recording(),
            false,
            Some(if waiting { L::drawer_cancel_record } else { L::drawer_stop_record }.text()),
        );
        let text = if !connected {
            L::drawer_rejoin.text().into()
        } else {
            match tab {
                Tab::Chat => if !chat {
                    L::drawer_empty
                } else if !grants.local_chat {
                    L::chat_closed
                } else if !grants.peer_chat {
                    L::chat_waiting
                } else {
                    L::chat_hint
                }
                .text()
                .into(),
                Tab::Files => L::drawer_files_help.text().into(),
                Tab::Capture => grants.recording_description(),
                Tab::Devices => grants
                    .system_description()
                    .unwrap_or_else(|| if drawer.application_only.get() { L::drawer_apps_only } else { L::drawer_granted }.text().into()),
            }
        };
        title(drawer.note, &drawer.note_text, &text);
    }

    pub(in crate::win::canvas) fn dismiss_drawer(&mut self) {
        if self.apps.catalog.visible() {
            self.choose_application(true);
        } else {
            self.chrome.drawer.active.set(None);
            self.chrome.focus_drawer_button();
            unsafe {
                self.layout_chrome();
                self.draw();
            }
        }
    }

    fn start_drawer(&mut self, tab: Option<Tab>) {
        if !self.current_generation() || !self.connected || self.closing || self.launch.temporary() {
            return;
        }
        self.chrome.close_network_popover();
        unsafe {
            self.release();
        }
        if self.apps.catalog.visible() {
            self.choose_application(true);
            if self.apps.catalog.visible() {
                return;
            }
        }
        if let Some(tab) = tab {
            if !self.chrome.drawer.tab_enabled(tab) {
                return;
            }
            self.chrome.drawer.active.set(Some(tab));
        } else {
            self.chrome.drawer.toggle();
        }
        self.update_input_menu();
        unsafe {
            self.layout_chrome();
            self.draw();
        }
    }

    pub(in crate::win::canvas) fn send_chat(&mut self) {
        let drawer = &self.chrome.drawer;
        let grants = &self.extension_tools;
        if drawer.active.get() != Some(Tab::Chat)
            || !self.current_generation()
            || !self.connected
            || self.closing
            || self.apps.bound()
            || !grants.local_chat
            || !grants.peer_chat
            || !grants.allowed(SessionPermission::CHAT)
        {
            return;
        }
        if let Some(text) = drawer.chat.submit() {
            self.send(ViewerCommand::Tool(SessionToolCommand::ChatText(text)));
            let _ = unsafe { SetFocus(Some(drawer.chat.input)) };
        } else if drawer.chat.sending.borrow().is_none() {
            self.set_status(L::chat_size.text());
        }
    }

    pub(in crate::win::canvas) fn file_center(&mut self) {
        if self.launch.temporary() || self.apps.bound() {
            return;
        }
        unsafe {
            self.release();
        }
        self.mailbox.records.lock().unwrap().pending.push_back(RecordUpdate::Files);
        self.mailbox.records_ready();
    }

    fn record_enabled(&self, remote_audio: bool) -> bool {
        self.current_generation()
            && self.connected
            && !self.closing
            && !self.apps.bound()
            && !self.paused
            && self.pending_pause.is_none()
            && self.extension_tools.can_start_recording()
            && (!remote_audio || self.audio_playing && !self.audio_pending)
    }
}

/// Do not retain a pointer into a viewer while a native save panel is
/// pumping events. Both the authenticated generation and grant must match.
unsafe fn record(window: HWND, raw: *mut Canvas, remote_audio: bool) {
    let (generation, mailbox, grant) = unsafe {
        let c = &mut *raw;
        if !c.record_enabled(remote_audio) {
            return;
        }
        c.release();
        (c.generation, c.mailbox.clone(), c.extension_tools.snapshot)
    };
    let result = crate::win::util::save_destination(window, L::drawer_record_title.wide(), w!("QuietDesk-Recording.mp4"), w!("mp4"));
    let current = unsafe { GetWindowLongPtrW(window, GWLP_USERDATA) } as *mut Canvas;
    if current != raw {
        return;
    }
    let c = unsafe { &mut *current };
    if !Arc::ptr_eq(&mailbox, &c.mailbox) || generation != c.generation || grant != c.extension_tools.snapshot || !c.record_enabled(remote_audio) {
        return;
    }
    match result {
        Ok(path) => c.send(ViewerCommand::Tool(SessionToolCommand::StartRecording { path, remote_audio })),
        Err(e) if e.code().0 as u32 == 0x8007_04c7 => {}
        Err(_) => c.set_status(L::drawer_record_error.text()),
    }
}

pub(in crate::win::canvas) unsafe fn command(window: HWND, raw: *mut Canvas, id: usize, origin: HWND) -> bool {
    let c = unsafe { &mut *raw };
    if id == TOOL_MORE {
        c.start_drawer(None);
        return true;
    }
    if let Some(i) = id.checked_sub(TAB).filter(|i| *i < 4) {
        if c.chrome.drawer.active.get().is_some() && c.chrome.drawer.tabs[i] == origin {
            c.start_drawer(Some(Tab::ALL[i]));
        }
        return true;
    }
    if matches!(id, COMPOSER | HISTORY | NOTE) {
        return true;
    }
    let d = &c.chrome.drawer;
    let Some(b) = d.buttons.iter().find(|b| b.id == id) else { return false };
    // Commands generated by a keyboard shortcut are validated by their
    // original handler, independently from the visible drawer page.
    if origin == HWND::default() {
        return false;
    }
    if !c.current_generation()
        || c.closing
        || !c.connected
        || !b.visible.get()
        || b.hwnd != origin
        || d.active.get() != Some(b.tab)
        || !unsafe { IsWindowEnabled(origin) }.as_bool()
    {
        return true;
    }
    match id {
        CONSENT if c.extension_tools.chat && c.extension_tools.allowed(SessionPermission::CHAT) => {
            c.send(ViewerCommand::Tool(SessionToolCommand::ChatConsent(!c.extension_tools.local_chat)));
        }
        SEND => c.send_chat(),
        FILES => c.file_center(),
        SUMMARY if c.extension_tools.allowed(SessionPermission::SYSTEM_SUMMARY) => c.send(ViewerCommand::Tool(SessionToolCommand::Summary)),
        APPS => c.toggle_applications(),
        BACK => c.choose_application(true),
        RECORD | RECORD_AUDIO => unsafe { record(window, raw, id == RECORD_AUDIO) },
        STOP_RECORD if c.extension_tools.can_stop_recording() => c.send(ViewerCommand::Tool(SessionToolCommand::StopRecording)),
        _ => return false,
    }
    true
}
