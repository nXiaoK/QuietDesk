use super::*;

impl Main {
    pub(super) fn command(&mut self, id: usize, notification: u32) {
        let checked = |main: &Self, id: usize| main.message(id, BM_GETCHECK, 0, 0) == 1;
        let chosen = |main: &Self, id: usize| main.message(id, CB_GETCURSEL, 0, 0).max(0) as usize;
        match (id, notification) {
            (OPEN_SETTINGS_WINDOW, BN_CLICKED) => self.open_settings(crate::win::settings_window::SettingsTab::General),
            (CYCLE_DEVICE, BN_CLICKED) => {
                let len = self.settings.connections.len();
                if len > 0 {
                    let next = self.selected().map_or(0, |idx| (idx + 1) % len);
                    self.open_device(next);
                }
            }
            (CONNECT_QUICK_SELECTED, BN_CLICKED) => {
                if self.selected().is_some() {
                    self.connect_selected();
                } else if let Some(index) = self.table_selection()
                    && self.open_device(index)
                {
                    self.connect_selected();
                }
            }
            (NAV_ACCOUNT, BN_CLICKED) => {
                self.workspace.navigate(NAV_ACCOUNT);
                self.ensure_account();
                self.refresh_account();
            }
            (
                ACCOUNT_PROBE
                | ACCOUNT_PIN
                | ACCOUNT_LOGIN
                | ACCOUNT_LINK_LOGIN
                | ACCOUNT_CODE_LOGIN
                | ACCOUNT_CANCEL_LOGIN
                | ACCOUNT_RENAME
                | ACCOUNT_REMOVE
                | ACCOUNT_ENROLL
                | ACCOUNT_LOOKUP
                | ACCOUNT_WEB
                | ACCOUNT_LOGOUT
                | ACCOUNT_DIRECT
                | ACCOUNT_CONFIRM_DIRECT
                | ACCOUNT_CONNECT
                | ACCOUNT_BOOK_EDIT
                | ACCOUNT_BOOK_GROUPS
                | ACCOUNT_TEAM
                | ACCOUNT_REGISTER
                | ACCOUNT_RESET
                | ACCOUNT_FILES
                | ACCOUNT_NOTES
                | ACCOUNT_MAPPING,
                BN_CLICKED,
            ) => self.account_command(id),
            (TAB_ID_SHARING, BN_CLICKED) => {
                self.workspace.navigate(TAB_ID_SHARING);
                self.refresh_account();
            }
            (TAB_ACCOUNT_LINES, BN_CLICKED) => {
                self.workspace.navigate(TAB_ACCOUNT_LINES);
                self.refresh_account();
            }
            (id, BN_CLICKED) if id == LINE_WEB || id == LINE_PREV || id == LINE_NEXT || account_lines::command(id).is_some() => self.line_command(id),
            (LINE_PUBLIC_MODE, CBN_SELCHANGE) => self.line_command(LINE_PUBLIC_MODE),
            (HOME_ID, BN_CLICKED) => {
                if self.account.get().and_then(|account| account.snapshot()).is_some_and(|state| state.phase == Phase::LoggedIn) {
                    self.show_id_connection(None);
                } else {
                    self.command(NAV_ACCOUNT, BN_CLICKED);
                }
            }
            (HOME_SHARE, BN_CLICKED) => {
                if self.requested_share.is_some() {
                    self.stop_sharing(L::not_sharing.text());
                } else {
                    self.workspace.select(Page::Sharing);
                    let _ = unsafe { SetFocus(Some(self.item(SHARE))) };
                }
            }
            (ID_OPEN, BN_CLICKED) => self.show_id_connection(None),
            (ID_CANCEL, BN_CLICKED) => {
                self.set_text(ID_SECRET, "");
                self.workspace.select(Page::Devices);
            }
            (ID_CONNECT, BN_CLICKED) => self.connect_by_id(),
            (ID_POLICY_INFO, BN_CLICKED) => self.show_id_policy(),
            (ID_LIST_BACK, BN_CLICKED) => self.workspace.select(Page::IdSharing),
            (ID_MANAGE_LISTS | ID_LIST_REFRESH | ID_LIST_ADD | ID_LIST_REMOVE | ID_VISIT_BLOCK | ID_VISIT_REPORT, BN_CLICKED)
            | (ID_LIST_MODE | ID_ROSTER_GROUP, CBN_SELCHANGE) => self.id_roster_command(id),
            (ID_ROSTER, LBN_SELCHANGE) => {
                if let Some(state) = self.account.get().and_then(|account| account.snapshot())
                    && let Some(settings) = &state.id_connect
                {
                    self.refresh_id_roster(&state, settings);
                }
            }
            (ID_COPY_NID | ID_TOGGLE_CODE | ID_COPY_CODE | ID_REFRESH | ID_SET_FIXED | ID_CLEAR_FIXED | ID_LOCK_AFTER, BN_CLICKED) => self.id_setting(id),
            (ID_PERMISSION | ID_VERIFY | ID_STYLE | ID_ROTATE, CBN_SELCHANGE) => self.id_setting(id),
            (ACCOUNT_MINE, LBN_DBLCLK) => self.account_command(ACCOUNT_CONNECT),
            (ACCOUNT_MINE | ACCOUNT_DEVICES, LBN_SELCHANGE) => self.refresh_account_connect(),
            (NEW_CONNECTION | NEW_CONNECTION_PAGE, BN_CLICKED) => self.new_connection(),
            (CONTINUE_CONNECTION, BN_CLICKED) => self.show_connection_form(),
            (CANCEL_CONNECTION, BN_CLICKED) => {
                self.reset_draft();
                self.workspace.select(if self.selected().is_some() { Page::Detail } else { Page::Devices });
            }
            (SYSTEM_CLIENT, BN_CLICKED) => {
                self.modal_prompt_open.store(true, Ordering::Release);
                let result = crate::win::system_client::show(self.window);
                self.modal_prompt_open.store(false, Ordering::Release);
                if result.is_err() {
                    self.alert("无法打开外部协议连接窗口。");
                }
            }
            (MANUAL_RELAY, BN_CLICKED) => {
                self.modal_prompt_open.store(true, Ordering::Release);
                let result = relay_dialog::manual(self.window);
                self.modal_prompt_open.store(false, Ordering::Release);
                match result {
                    Ok(Some((target, key))) => {
                        let target = ViewerTarget::relayed(target);
                        match canvas::open(
                            &self.runtime,
                            self.window,
                            ViewerLaunch::ordinary(target, Some(key), None).with_preferences(
                                self.settings.default_view_only,
                                &self.account,
                                ReportEntry::Relay,
                            ),
                            &self.settings,
                            self.local_identity.clone(),
                            self.auto_reconnect.subscribe(),
                        ) {
                            Ok(window) => self.viewers.push((window, None)),
                            Err(error) => self.alert(&format!("无法打开远程窗口：{error}")),
                        }
                    }
                    Ok(None) => self.set_text(DEVICE_DETAIL, "已取消手动中继连接。"),
                    Err(error) => self.alert(&format!("无法打开手动中继窗口：{error}")),
                }
            }
            (LAN_DISCOVER, BN_CLICKED) => {
                self.discover_lan();
            }
            (LAN_WAKE, BN_CLICKED) => {
                self.modal_prompt_open.store(true, Ordering::Release);
                let result = crate::win::lan_tools::wake(self.window);
                self.modal_prompt_open.store(false, Ordering::Release);
                match result {
                    Ok(Some(message)) => self.set_text(DEVICE_DETAIL, message),
                    Ok(None) => self.set_text(DEVICE_DETAIL, "已取消局域网唤醒。"),
                    Err(error) => self.alert(&error),
                }
            }
            (OUTBOUND_PROXY, BN_CLICKED) => {
                self.modal_prompt_open.store(true, Ordering::Release);
                let result = crate::win::outbound_proxy::edit(self.window, &mut self.settings);
                self.modal_prompt_open.store(false, Ordering::Release);
                match result {
                    Ok(true) => self.alert("代理设置已保存。退出并重新打开 QuietDesk 后生效。"),
                    Ok(false) => {}
                    Err(error) => self.alert(&error),
                }
            }
            (DIRECT_MODE | TAILNET_MODE, BN_CLICKED) => self.select_connection_mode(id == TAILNET_MODE),
            (SYNCED_RELAY_MODE | OPEN_SYNCED_RELAY, BN_CLICKED) => self.show_synced_relay(),
            (ADDRESS | PORT | CODE, EN_CHANGE) => {
                self.on_connection_field_changed(id);
                if id == ADDRESS {
                    self.update_destination(&self.text(ADDRESS));
                }
            }
            (SEARCH_DEVICES, EN_CHANGE) => self.refresh_device_list(),
            (RECENT_SCOPE | ALL_SCOPE, BN_CLICKED) => {
                self.workspace.set_all_records(id == ALL_SCOPE);
                self.set_text(SEARCH_DEVICES, "");
                self.refresh_device_list();
            }
            (DETAIL_CONNECT, BN_CLICKED) => self.connect_selected(),
            (DETAIL_CONNECT_VIEW_ONLY, BN_CLICKED) => self.connect_selected_with_mode(true),
            (DETAIL_EDIT, BN_CLICKED) => {
                if let Some(index) = self.selected() {
                    self.edit_record(&self.settings.connections[index]);
                }
            }
            (DETAIL_MENU, BN_CLICKED) => self.device_menu(),
            (DETAIL_OPTIONS | DETAIL_DISPLAY | DETAIL_TRANSPORT, BN_CLICKED) => {
                let options = match id {
                    DETAIL_TRANSPORT => DetailOptions::Transport,
                    DETAIL_OPTIONS if self.workspace.detail_options() != DetailOptions::Overview => DetailOptions::Overview,
                    _ => DetailOptions::Display,
                };
                self.workspace.set_detail_options(options);
                self.refresh_device_heading();
            }
            (NEW_OPTIONS | DRAFT_DISPLAY, BN_CLICKED) => self.workspace.select(Page::DraftDisplay),
            (DRAFT_TRANSPORT, BN_CLICKED) => self.workspace.select(Page::DraftTransport),
            (RETURN_CONNECTION, BN_CLICKED) => self.show_connection_form(),
            (DETAIL_SETTINGS, BN_CLICKED) => self.workspace.select(Page::Defaults),
            (DETAIL_READY, BN_CLICKED) => self.device_readiness(),
            (MANAGE_RECORDS | FINISH_MANAGING, BN_CLICKED) => {
                self.workspace.select(if id == MANAGE_RECORDS { Page::ManageRecords } else { Page::Devices });
                self.refresh_device_list();
            }
            (DIAGNOSTIC_EXPORT, BN_CLICKED) => crate::win::diagnostic_export::preview(self.window),
            (BOOT_REPORTS, BN_CLICKED) => {
                let Some(_consent) = self.host_activity.begin_account_consent() else {
                    return self.alert(L::telemetry_busy.text());
                };
                if DesktopLease::acquire().initial_status().is_err() {
                    return self.alert(L::telemetry_local.text());
                }
                if !crate::win::unattended::review_reports(self.window) {
                    self.alert(L::boot_reports_failed.text());
                }
            }
            (id @ (TELEMETRY | CONNECTION_REPORTS), BN_CLICKED) => self.toggle_telemetry(id),
            (CLEAR_INCIDENT, BN_CLICKED) => {
                crate::win::crash_report::clear();
                self.refresh_incident();
            }
            (PRIVACY_SHARING, BN_CLICKED) => self.workspace.select(Page::Sharing),
            (APP_LANGUAGE, BN_CLICKED) => self.choose_language(),
            (ABOUT, BN_CLICKED) => {
                let version = &self.updater.config.current_version;
                let build = self.updater.config.current_build;
                let description =
                    if english() { format!("QuietDesk\nVersion {version} (Build {build})") } else { format!("QuietDesk\n版本 {version}（Build {build}）") };
                self.modal_prompt_open.store(true, Ordering::Release);
                unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(&description).as_ptr()), L::about_title.wide(), MB_OK | MB_ICONINFORMATION) };
                self.modal_prompt_open.store(false, Ordering::Release);
            }
            (NAV_DEVICES, BN_CLICKED) => {
                let has_entry = unsafe { GetWindowTextLengthW(self.item(ADDRESS)) != 0 || GetWindowTextLengthW(self.item(CODE)) != 0 };
                self.workspace.set_draft_available(has_entry || self.text(PORT) != self.settings.port.to_string());
                self.workspace.navigate(id);
                if self.host_code_visible {
                    self.host_code_visible = false;
                    self.refresh_host_code();
                }
                self.refresh_device_list();
            }
            (
                NAV_SHARING | NAV_NETWORK | NAV_SETTINGS | TAB_SHARING | TAB_HOST_QUALITY | TAB_BACKGROUND | TAB_KEYBOARD | TAB_DEFAULTS | TAB_PRIVACY
                | TAB_UPDATES | TAB_TAILSCALE,
                BN_CLICKED,
            ) => {
                self.workspace.navigate(id);
                if self.managed_install && self.workspace.page() == Page::Updates {
                    self.refresh_update_controls();
                }
                if self.host_code_visible && self.workspace.page() != Page::Sharing {
                    self.host_code_visible = false;
                    self.refresh_host_code();
                }
            }
            (CONNECT, BN_CLICKED) => self.connect(),
            (TAILSCALE_LOGIN | HEADSCALE_LOGIN, BN_CLICKED) => {
                let source = if id == TAILSCALE_LOGIN { TailnetSource::Official } else { TailnetSource::Custom };
                if self.tailnet.login(source) {
                    self.set_tailnet_enabled(source, true);
                }
                self.refresh_tailnet_controls();
            }
            (TAILSCALE_DISABLE | HEADSCALE_DISABLE, BN_CLICKED) => {
                let source = if id == TAILSCALE_DISABLE { TailnetSource::Official } else { TailnetSource::Custom };
                self.tailnet.disable(source);
                self.set_tailnet_enabled(source, false);
                self.refresh_tailnet_controls();
            }
            (TAILSCALE_LOGOUT | HEADSCALE_LOGOUT, BN_CLICKED) => {
                let source = if id == TAILSCALE_LOGOUT { TailnetSource::Official } else { TailnetSource::Custom };
                self.tailnet.logout(source);
                self.refresh_tailnet_controls();
            }
            (TAILSCALE_COPY | HEADSCALE_COPY, BN_CLICKED) => {
                let source = if id == TAILSCALE_COPY { TailnetSource::Official } else { TailnetSource::Custom };
                let address = self.tailnet.address(source);
                if !address.is_empty()
                    && let Err(error) = clipboard::set_text(address)
                {
                    self.alert(&format!("无法复制地址：{error}"));
                }
            }
            (HEADSCALE_SAVE, BN_CLICKED) => {
                match self.tailnet.set_custom_control_url(&self.text(HEADSCALE_URL)) {
                    Ok(url) => {
                        self.set_text(HEADSCALE_URL, &url);
                        if url.is_empty() {
                            self.settings.headscale_enabled = false;
                        }
                        self.settings.headscale_control_url = url;
                        self.save();
                    }
                    Err(error) => self.alert(error),
                }
                self.refresh_tailnet_controls();
            }
            (SHARED_DISPLAY | SHARING_DISPLAY, CBN_SELCHANGE) => {
                let choices = shared_display_choices(&self.displays, self.active_display, self.settings.shared_display);
                if let Ok(index) = usize::try_from(self.message(id, CB_GETCURSEL, 0, 0))
                    && let Some(choice) = choices.get(index)
                {
                    self.select_shared_display(choice.id);
                }
            }
            (LOGIN_START, BN_CLICKED) => self.set_startup(checked(self, id)),
            (SHARE_PASSWORD, BN_CLICKED) => self.edit_share_password(),
            (AUTO_RECONNECT | DRAFT_RECONNECT, BN_CLICKED) => {
                let enabled = checked(self, id);
                self.settings.auto_reconnect = enabled;
                self.message(if id == AUTO_RECONNECT { DRAFT_RECONNECT } else { AUTO_RECONNECT }, BM_SETCHECK, usize::from(enabled), 0);
                self.auto_reconnect.send_replace(enabled);
                self.refresh_device_heading();
                self.save();
            }
            (RECENT, LBN_SELCHANGE | LBN_DBLCLK) => {
                if let Ok(index) = usize::try_from(self.message(RECENT, LB_GETCURSEL, 0, 0))
                    && self.open_device(index)
                    && notification == LBN_DBLCLK
                {
                    self.connect_selected();
                }
            }
            (DEVICE_TABLE | OPEN_DEVICE, BN_CLICKED) => {
                let index = self.table_selection();
                if let Some(index) = index
                    && self.open_device(index)
                {
                    let _ = unsafe { SetFocus(Some(self.item(DETAIL_CONNECT))) };
                }
            }
            (FORGET, BN_CLICKED) => {
                let index = if self.workspace.page() == Page::ManageRecords { self.table_selection() } else { self.selected() };
                if let Some(index) = index {
                    self.forget_record(index);
                }
            }
            (SHARE, BN_CLICKED) => self.toggle_sharing(),
            (HOST_LOCK_NEXT, BN_CLICKED) if self.requested_share.is_some() => {
                if let Some(choice) = self.end_lock.take() {
                    choice.cancel();
                }
                self.message(HOST_LOCK_NEXT, BM_SETCHECK, 0, 0);
                let _ = unsafe { EnableWindow(self.item(HOST_LOCK_NEXT), false) };
            }
            (HOST_SHOW_CODE, BN_CLICKED) => {
                self.host_code_visible = !self.host_code_visible;
                self.refresh_host_code();
            }
            (HOST_CODE_INFO, BN_CLICKED) => {
                self.alert("配对码会以当前 Windows 账户的加密保护存储。请只与受信任的设备共享配对码。重新生成后，其他设备需使用新配对码。");
            }
            (HOST_QR_CODE, BN_CLICKED) => self.show_qr_code(),
            (AUTHORIZED_DEVICES, BN_CLICKED) => self.show_authorized_devices(),
            (HOST_SESSION_TOOLS, BN_CLICKED) => {
                if !self.participants.is_empty() && !self.participant_menu() {
                    return;
                }
                let view = self.extension_tools.clone();
                let sharing = self.sharing.clone();
                self.modal_prompt_open.store(true, Ordering::Release);
                let command = view.host_command(self.window);
                self.modal_prompt_open.store(false, Ordering::Release);
                match (command, sharing) {
                    (Some(crate::win::session_tools::HostChoice::DirectFiles(false)), Some(sharing)) => {
                        let _ = sharing.send(HostCommand::AllowDirectFiles(None));
                    }
                    (Some(crate::win::session_tools::HostChoice::DirectFiles(true)), Some(sharing)) => {
                        // A viewer holding input control reaches the list above, so only a local keyboard or mouse opens files.
                        if let Some(owner) = view.owner
                            && self.confirm_direct_files(&|| sharing.is_closed())
                        {
                            let _ = sharing.send(HostCommand::AllowDirectFiles(Some(owner)));
                        }
                    }
                    (Some(crate::win::session_tools::HostChoice::Tool(command)), Some(sharing)) => {
                        if let Some(snapshot) = view.snapshot {
                            let _ = sharing.send(HostCommand::Tool(snapshot.session_id, command));
                        }
                    }
                    _ => {}
                }
            }
            (COPY_CODE, BN_CLICKED) => {
                if let Some(code) = self.settings.host_code.as_deref().and_then(unprotect)
                    && let Err(error) = clipboard::set_text(&code)
                {
                    self.alert(&error.to_string());
                }
            }
            (NEW_CODE, BN_CLICKED) => {
                if self.requested_share.is_some() {
                    return self.alert("请先停止共享，再重新生成配对码");
                }
                self.modal_prompt_open.store(true, Ordering::Release);
                let confirm = unsafe {
                    MessageBoxW(
                        Some(self.window),
                        w!("重新生成后，原配对码立即失效，其他设备需要改用新的配对码。继续吗？"),
                        w!("QuietDesk"),
                        MB_OKCANCEL | MB_ICONQUESTION,
                    )
                };
                self.modal_prompt_open.store(false, Ordering::Release);
                if confirm == IDOK {
                    self.new_host_key();
                }
            }
            (RESTART_AS_ADMIN, BN_CLICKED) => {
                if !inject::is_process_elevated() {
                    match inject::restart_as_administrator(self.window) {
                        Ok(()) => unsafe { PostQuitMessage(0) },
                        Err(error) => self.set_text(HOST_PRIVILEGE, &error),
                    }
                }
            }
            (ALLOW_CONTROL, BN_CLICKED) => {
                self.settings.allow_control = checked(self, id);
                self.refresh_home_access();
                if let Some(sharing) = &self.sharing {
                    if !self.settings.allow_control
                        && self.host_activity.connected()
                        && let Some(choice) = self.end_lock.take()
                    {
                        choice.cancel();
                        self.message(HOST_LOCK_NEXT, BM_SETCHECK, 0, 0);
                        let _ = unsafe { EnableWindow(self.item(HOST_LOCK_NEXT), false) };
                    }
                    let _ = sharing.send(HostCommand::AllowControl(self.settings.allow_control));
                }
                self.save();
            }
            (ALLOW_CLIPBOARD, BN_CLICKED) => {
                self.settings.clipboard = checked(self, id);
                self.save();
                if let Some(sharing) = &self.sharing {
                    let _ = sharing.send(HostCommand::Clipboard(self.settings.clipboard));
                }
                self.sync_settings_window();
            }
            (VIEWER_QUALITY | DRAFT_QUALITY, CBN_SELCHANGE) => {
                self.settings.viewer_quality = chosen(self, id);
                self.message(if id == VIEWER_QUALITY { DRAFT_QUALITY } else { VIEWER_QUALITY }, CB_SETCURSEL, self.settings.viewer_quality, 0);
                self.refresh_device_heading();
                self.save();
            }
            (QUALITY_LIMIT, CBN_SELCHANGE) => {
                self.settings.quality_limit = chosen(self, id);
                self.settings.quality_limit_chosen = true;
                if let Some(options) = &self.listener_options {
                    let mut options = options.lock().unwrap();
                    options.preferred = self.settings.preferred_host_quality();
                    options.limit = self.settings.quality_limit();
                }
                self.save();
            }
            (PC_MODIFIERS, CBN_SELCHANGE) => {
                self.settings.pc_modifiers = if chosen(self, id) == 0 { PcModifierMapping::Standard } else { PcModifierMapping::ControlAsCommand };
                self.save();
            }
            (MAC_MODIFIERS, CBN_SELCHANGE) => {
                self.settings.mac_modifiers = if chosen(self, id) == 0 { MacModifierMapping::CommandAsControl } else { MacModifierMapping::Standard };
                self.save();
            }
            (MACHINE_ID, EN_CHANGE) if self.managed_install => self.refresh_machine_controls(),
            (MACHINE_UNATTENDED, BN_CLICKED) if self.workspace.refresh_unattended() => {
                self.configure_unattended();
                self.workspace.refresh_unattended();
            }
            (MACHINE_DISABLE | MACHINE_RESERVE | MACHINE_DEVICE | MACHINE_LOOKUP | MACHINE_CONFIRM | MACHINE_REVOKE, BN_CLICKED) if self.managed_install => {
                self.machine_command(id)
            }
            (UPDATE_ACTION, BN_CLICKED) if self.managed_install => self.refresh_update_controls(),
            (UPDATE_ACTION, BN_CLICKED) => {
                use crate::win::update::UpdaterState;
                match self.updater.state {
                    UpdaterState::Checking | UpdaterState::Downloading | UpdaterState::Verifying => {
                        self.updater.cancel();
                        self.refresh_update_controls();
                    }
                    UpdaterState::Ready => self.trigger_manual_install(),
                    UpdaterState::Available => {
                        if let Some(url) = self.updater.manual_release_url.clone() {
                            if let Err(err) = crate::win::update::open_verified_release_url(&url) {
                                self.alert(&err);
                            }
                        } else {
                            let immediate = !self.host_activity.connected();
                            self.updater.start_download_and_stage(self.window, WM_UPDATE_EVENT, false, immediate);
                            self.refresh_update_controls();
                        }
                    }
                    UpdaterState::Idle | UpdaterState::UpToDate | UpdaterState::Failed => {
                        self.updater.start_check(self.window, WM_UPDATE_EVENT, true);
                        self.refresh_update_controls();
                    }
                    UpdaterState::Installing => {}
                }
            }
            (UPDATE_NOTES, BN_CLICKED) => self.show_update_notes(),
            (AUTO_CHECK_UPDATES, BN_CLICKED) => {
                let enabled = checked(self, id);
                self.settings.auto_check_updates = enabled;
                if !enabled && self.settings.auto_install_updates {
                    self.settings.auto_install_updates = false;
                }
                self.save();
                self.refresh_update_controls();
            }
            (AUTO_INSTALL_UPDATES, BN_CLICKED) => {
                let enabled = checked(self, id);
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
            _ => {}
        }
    }
}
