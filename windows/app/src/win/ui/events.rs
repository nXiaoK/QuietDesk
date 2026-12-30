use super::*;

impl Main {
    pub(super) fn dispatch_event(&mut self, message: u32, wparam: WPARAM, lparam: LPARAM) {
        match message {
            desktop::WM_WORKSPACE => self.service_workspace(),
            tray::REOPEN => {
                self.reopen_workspace();
            }
            #[cfg(test)]
            TEST_TOGGLE_SHARE => self.toggle_sharing(),
            WM_HOST_NOTICE => self.drain_host_notices(),
            WM_POWERBROADCAST => self.refresh_host_power(),
            WM_UPDATE_EVENT => {
                let events = std::mem::take(&mut *self.updater.events.lock().unwrap());
                let mut should_save = false;
                let mut immediate_install = false;
                for event in events {
                    let (save, install_now) = self.updater.handle_worker_event(event, &mut self.settings);
                    should_save |= save;
                    immediate_install |= install_now;
                }
                if should_save {
                    self.save();
                }
                if immediate_install {
                    self.trigger_manual_install();
                } else {
                    self.tick_updater();
                }
            }
            WM_TIMER if wparam.0 == TIMER_UPDATE_TICK => self.tick_updater(),
            WM_TIMER if wparam.0 == TIMER_WORKSPACE_TICK => {
                self.service_workspace();
                if self.notices.stranded() {
                    self.drain_host_notices();
                }
                self.refresh_account();
                self.resume_sharing();
            }
            WM_DISPLAYCHANGE => {
                self.refresh_displays();
                if let Some(sharing) = &self.sharing {
                    let _ = sharing.send(HostCommand::RefreshDisplays);
                }
            }
            WM_CANVAS_RECORDS => self.remember_viewer_updates(wparam.0),
            WM_ID_SECRET_REQUIRED => {
                if let Some((nid, mode)) = self
                    .viewers
                    .iter()
                    .find(|(viewer, _)| viewer.window.0 as usize == wparam.0)
                    .and_then(|(viewer, history)| Some((history.as_ref()?.account.as_ref()?.1, viewer.mode)))
                {
                    self.request_workspace_id(nid, mode);
                }
            }
            WM_CANVAS_OPEN_DISPLAY => {
                if let Some((source, _)) = self.viewers.iter().find(|(viewer, _)| viewer.window.0 as usize == wparam.0)
                    && let Ok(id) = u32::try_from(lparam.0)
                {
                    match unsafe { canvas::open_display_window(source.window, id, &self.settings, self.auto_reconnect.subscribe()) } {
                        Ok(Some(window)) => {
                            self.viewers.push((window, None));
                            self.updater.observe_remote_sessions(self.host_activity.connected(), self.viewers.len());
                        }
                        Ok(None) => {}
                        Err(error) => {
                            let message = wide(&format!("无法打开显示器窗口：{error}"));
                            unsafe { MessageBoxW(Some(self.window), PCWSTR(message.as_ptr()), w!("显示器"), MB_OK | MB_ICONWARNING) };
                        }
                    }
                }
            }
            WM_CANVAS_CLOSED => {
                self.remember_viewer_updates(wparam.0);
                self.viewers.retain(|(viewer, _)| viewer.window.0 as usize != wparam.0);
                self.updater.observe_remote_sessions(self.host_activity.connected(), self.viewers.len());
            }
            WM_CAPS_PREFERENCE => {
                self.settings.caps_forwarding = wparam.0 != 0;
                self.save();
            }
            WM_HUD_PREFERENCE => {
                self.settings.show_network_hud = wparam.0 != 0;
                self.save();
            }
            _ => {}
        }
    }

    pub(super) fn sync_viewer_preferences(&self) {
        for (viewer, _) in &self.viewers {
            viewer.apply_preferences(&self.settings);
        }
    }

    pub(super) fn apply_settings_actions(&mut self, actions: impl IntoIterator<Item = SettingsAction>) {
        for action in actions {
            match action {
                SettingsAction::ToggleNetworkHud => {
                    self.settings.show_network_hud = !self.settings.show_network_hud;
                    self.save();
                    self.sync_viewer_preferences();
                }
                SettingsAction::ToggleClipboardSync => {
                    self.settings.clipboard = !self.settings.clipboard;
                    if let Some(sharing) = &self.sharing {
                        let _ = sharing.send(HostCommand::Clipboard(self.settings.clipboard));
                    }
                    self.save();
                    self.sync_viewer_preferences();
                }
                SettingsAction::OpenReceiveDir => match crate::win::clipboard_session::received_files_directory() {
                    Ok(dir) => {
                        if let Err(err) = std::fs::create_dir_all(&dir) {
                            self.alert(&format!("无法创建接收文件目录：{err}"));
                        } else {
                            let dir_wide = wide(&dir.display().to_string());
                            let res = unsafe {
                                windows::Win32::UI::Shell::ShellExecuteW(
                                    Some(self.window),
                                    w!("open"),
                                    PCWSTR(dir_wide.as_ptr()),
                                    PCWSTR::null(),
                                    PCWSTR::null(),
                                    SW_SHOWNORMAL,
                                )
                            };
                            if res.0 as isize <= 32 {
                                self.alert("无法在资源管理器中打开接收文件目录。");
                            }
                        }
                    }
                    Err(err) => self.alert(&err.to_string()),
                },
                SettingsAction::ToggleAutoCheckUpdates => {
                    if !self.updater.config.enabled() {
                        self.alert(&self.updater.status_text);
                    } else {
                        let enabled = !self.settings.auto_check_updates;
                        self.settings.auto_check_updates = enabled;
                        if !enabled && self.settings.auto_install_updates {
                            self.settings.auto_install_updates = false;
                        }
                        self.save();
                    }
                }
                SettingsAction::ToggleAutoInstallUpdates => {
                    if !self.updater.config.enabled() {
                        self.alert(&self.updater.status_text);
                    } else {
                        let enabled = !self.settings.auto_install_updates;
                        self.settings.auto_install_updates = enabled;
                        if enabled && !self.settings.auto_check_updates {
                            self.settings.auto_check_updates = true;
                        }
                        self.save();
                        if enabled && self.updater.manifest.is_none() && !self.updater.busy() && !self.host_activity.connected() && self.viewers.is_empty() {
                            self.updater.start_check(self.window, WM_UPDATE_EVENT, false);
                        }
                        self.tick_updater();
                    }
                }
                SettingsAction::TogglePreventSleep => {
                    self.settings.prevent_sleep_on_external_power = !self.settings.prevent_sleep_on_external_power;
                    self.refresh_host_power();
                    self.save();
                }
                SettingsAction::ToggleAutoShare => {
                    self.settings.auto_share = !self.settings.auto_share;
                    self.save();
                    if self.settings.auto_share && self.requested_share.is_none() && DesktopLease::acquire().initial_status().is_ok() {
                        let member = self.account.get().and_then(|a| a.snapshot()).and_then(|s| s.membership());
                        if self.settings.host_code.is_none() && member.is_some() {
                            self.requested_share = Some(ShareAccess::Account(member));
                            self.start_listener(None);
                        } else if let Some(key) = self.saved_host_key() {
                            self.requested_share = Some(ShareAccess::Pairing);
                            self.start_listener(Some(key));
                        }
                    }
                }
                SettingsAction::TogglePrivacyCurtain => {
                    self.settings.privacy_curtain = !self.settings.privacy_curtain;
                    self.host_activity.set_privacy_curtain(self.settings.privacy_curtain);
                    self.save();
                }
                SettingsAction::ToggleLockOnDisconnect => {
                    self.settings.lock_on_disconnect = !self.settings.lock_on_disconnect;
                    self.host_activity.set_lock_on_disconnect(self.settings.lock_on_disconnect);
                    self.save();
                }
                SettingsAction::SetShortcut(idx, chord) => {
                    if self.settings.shortcuts.set(idx, chord).is_ok() {
                        self.save();
                        self.sync_viewer_preferences();
                    }
                }
                SettingsAction::ResetShortcuts => {
                    self.settings.shortcuts = Default::default();
                    self.save();
                    self.sync_viewer_preferences();
                }
                SettingsAction::ToggleForwardSystemShortcuts => {
                    self.settings.forward_system_shortcuts = !self.settings.forward_system_shortcuts;
                    self.save();
                    self.sync_viewer_preferences();
                }
                SettingsAction::ToggleCapsForwarding => {
                    self.settings.caps_forwarding = !self.settings.caps_forwarding;
                    self.save();
                    self.sync_viewer_preferences();
                }
                SettingsAction::TogglePreferLanDirect => {
                    self.settings.prefer_lan_direct = !self.settings.prefer_lan_direct;
                    crate::win::account_routes::set_prefer_lan_direct(self.settings.prefer_lan_direct);
                    if self.account_share.sharing {
                        self.account_share.lan = if self.settings.prefer_lan_direct { local_addresses() } else { Vec::new() };
                        self.account.share(self.account_share.clone());
                    }
                    self.save();
                }
            }
        }
    }

    pub(super) fn remember_viewer_updates(&mut self, window: usize) {
        let Some((viewer, _)) = self.viewers.iter().find(|(viewer, _)| viewer.window.0 as usize == window) else { return };
        for update in viewer.take_record_updates() {
            match update {
                RecordUpdate::Mapping(route) => {
                    let name = self
                        .viewers
                        .iter()
                        .find(|(viewer, _)| viewer.window.0 as usize == window)
                        .and_then(|(_, h)| h.as_ref())
                        .map(|h| h.connection.name.clone())
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(|| "当前会话".into());
                    self.session_workspace(Some(*route), name);
                }
                RecordUpdate::Files => self.session_workspace(None, String::new()),
                RecordUpdate::Connected(host) => self.remember_viewer(window, host),
                RecordUpdate::Quality { peer, scenario } => self.remember_video_preset(window, peer, scenario.map(|scenario| scenario.id().to_owned())),
            }
        }
    }

    pub(super) fn remember_video_preset(&mut self, window: usize, peer: Uuid, preset: Option<String>) {
        let Some(history) = self.viewers.iter_mut().find_map(|(viewer, history)| (viewer.window.0 as usize == window).then_some(history.as_mut()).flatten())
        else {
            return;
        };
        if !history.confirmed || history.connection.device_id != Some(peer) {
            return;
        }
        let Some(index) = self.settings.connections.iter().position(|record| same_saved_record(record, &history.connection)) else {
            return;
        };
        let record = &mut self.settings.connections[index];
        if record.video_preset_id == preset {
            return;
        }
        let previous = std::mem::replace(&mut record.video_preset_id, preset.clone());
        if let Err(error) = self.settings.save() {
            self.settings.connections[index].video_preset_id = previous;
            self.alert(&error.to_string());
            return;
        }
        history.connection.video_preset_id = preset;
    }

    pub(super) fn remember_viewer(&mut self, window: usize, host: canvas::ConnectedHost) {
        let Some(history) = self.viewers.iter_mut().find_map(|(viewer, history)| (viewer.window.0 as usize == window).then_some(history.as_mut()).flatten())
        else {
            return;
        };
        if let Some((member, _, remember)) = history.account.as_ref() {
            if *remember
                && !history.confirmed
                && let Some(account) = host.account
            {
                if !account.device.name.is_empty() {
                    history.connection.name = account.device.name;
                }
                let peer = account.device.uuid;
                history.connection.device_id = Some(peer);
                let trust = if let Some(credential) = account.trust.as_ref() {
                    match SavedIdTrust::store(member.clone(), peer, credential) {
                        Ok(trust) => Some(trust),
                        Err(error) => {
                            self.alert(&error.to_string());
                            return;
                        }
                    }
                } else {
                    self.settings
                        .connections
                        .iter()
                        .find(|known| known.address == history.connection.address && known.device_id == Some(peer))
                        .and_then(|known| known.id_trust.as_ref())
                        .filter(|trust| trust.matches(member, peer))
                        .cloned()
                };
                history.connection.id_trust = trust;
                let previous = self.settings.connections.clone();
                self.settings.remember(history.connection.clone());
                if let Err(error) = self.settings.save() {
                    self.settings.connections = previous;
                    self.alert(&error.to_string());
                    return;
                }
                history.confirmed = true;
            }
            return;
        }
        let mut connection = history.connection.clone();
        if history.confirmed && connection.device_id == host.id {
            return;
        }

        let known = if history.confirmed { Some(&history.connection) } else { history.previous.as_ref() };
        let index = known.and_then(|known| self.settings.connections.iter().position(|record| same_saved_record(record, known)));
        // QuietDesk must not recreate a device the user removed during an existing session.
        if history.confirmed && index.is_none() {
            return;
        }
        connection.name = host.name;
        connection.device_id = host.id;
        connection.video_preset_id = None;

        let previous_records = self.settings.connections.clone();
        if let Some(index) = index
            && host.id.is_some()
            && self.settings.connections[index].device_id == host.id
        {
            let known = self.settings.connections.remove(index);
            connection.video_preset_id = known.video_preset_id;
            connection.details = known.details;
        }
        self.settings.remember(connection);
        if let Err(error) = self.settings.save() {
            self.settings.connections = previous_records;
            self.alert(&error.to_string());
            return;
        }
        history.confirmed = true;
        history.connection = self.settings.connections[0].clone();
        history.previous = None;
    }
}
