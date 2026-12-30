use super::*;

impl Main {
    pub(super) fn refresh_host_power(&mut self) {
        self.host_power.refresh(self.requested_share.is_some(), self.settings.prevent_sleep_on_external_power);
    }

    pub(super) fn stop_sharing(&mut self, status: &str) {
        self.requested_share = None;
        self.share_recovery = None;
        self.clear_listener(status);
        self.remember_login_sharing();
    }

    pub(super) fn sharing_interrupted(&mut self, reason: &str) {
        let Some(recovery) = &mut self.share_recovery else {
            return self.stop_sharing(&format!("共享未开启：{reason}"));
        };
        let seconds = recovery.defer(Instant::now()).as_secs();
        log::info!("host listener will retry in {seconds}s");
        let status = if english() { format!("Retrying in {seconds}s · {reason}") } else { format!("{seconds} 秒后自动重试 · {reason}") };
        self.clear_listener(&status);
    }

    pub(super) fn clear_listener(&mut self, status: &str) {
        self.sharing = None;
        self.listener_options = None;
        self.refresh_host_power();
        self.notices = Arc::default();
        self.viewer_name = None;
        self.file_grants.clear();
        self.host_effects = Default::default();
        self.account_share = ShareState::default();
        self.account.share(self.account_share.clone());
        self.active_display = None;
        self.refresh_displays();
        let keep_lock = self.requested_share.is_some() && self.end_lock.as_ref().is_some_and(|lock| lock.is_armed());
        if !keep_lock {
            self.end_lock = None;
            self.lock_next = false;
        }
        self.participants.clear();
        self.host_input_pending = false;
        self.annotations.clear();
        self.talk_pressed = None;
        self.session_status.clear();
        self.extension_tools = Default::default();
        self.set_host_status(status);
        self.updater.observe_remote_sessions(self.host_activity.connected(), self.viewers.len());
    }

    pub(super) fn set_host_status(&mut self, status: &str) {
        self.host_status = status.to_owned();
    }

    pub(super) fn set_control_enabled(&mut self, enabled: bool) {
        self.settings.allow_control = enabled;
        if let Some(sharing) = &self.sharing {
            if !enabled
                && self.host_activity.connected()
                && let Some(choice) = self.end_lock.take()
            {
                choice.cancel();
                self.lock_next = false;
            }
            let _ = sharing.send(HostCommand::AllowControl(enabled));
        }
        self.save();
    }

    pub(super) fn apply_quality_limit(&mut self, index: usize) {
        self.settings.quality_limit = index;
        self.settings.quality_limit_chosen = true;
        if let Some(options) = &self.listener_options {
            let mut options = options.lock().unwrap();
            options.preferred = self.settings.preferred_host_quality();
            options.limit = self.settings.quality_limit();
        }
        self.save();
    }

    pub(super) fn toggle_sharing(&mut self) {
        if self.requested_share.is_some() {
            return self.stop_sharing(L::not_sharing.text());
        }
        let lock_next_session = self.lock_next;
        if lock_next_session && self.host_activity.connected() {
            return self.alert("请在当前会话结束后，再为下一次会话选择结束锁屏。");
        }
        if !self.shared_display_available() {
            return self.alert("上次选择的显示器已不可用，请重新选择后再开启共享。");
        }
        let member = self.account.get().and_then(|account| account.snapshot()).and_then(|state| state.membership());
        let (access, key) = if self.settings.host_code.is_none() && member.is_some() {
            (ShareAccess::Account(member), None)
        } else {
            let Some(key) = self.host_key() else { return };
            (ShareAccess::Pairing, Some(key))
        };
        self.save();
        self.requested_share = Some(access);
        self.end_lock = lock_next_session.then(|| Arc::new(crate::win::session_effects::EndLock::new()));
        self.start_listener(key);
    }

    pub(super) fn shared_display_available(&mut self) -> bool {
        let Some(id) = self.settings.shared_display else { return true };
        self.refresh_displays();
        self.displays.iter().any(|display| display.id == id)
    }

    fn login_restore_blocked(&mut self, reason: L) {
        match reason {
            L::sharing_desktop_wait | L::login_unavailable if self.sharing.is_none() => self.set_host_status(reason.text()),
            L::sharing_desktop_wait | L::login_unavailable => self.clear_listener(reason.text()),
            L::sharing_login_changed => {
                // Consent or identity changed outside this window. Do not
                // overwrite a more recent choice with our stale settings.
                self.requested_share = None;
                self.share_recovery = None;
                self.clear_listener(reason.text());
                self.refresh_startup();
            }
            _ => self.stop_sharing(reason.text()),
        }
    }

    pub(super) fn resume_sharing(&mut self) {
        if self.sharing.as_ref().is_some_and(UnboundedSender::is_closed) {
            // A terminal policy decision may already be queued before its window message is delivered.
            self.drain_host_notices();
            if self.sharing.is_some() {
                log::warn!("host listener worker exited unexpectedly");
                self.sharing_interrupted(L::listener_interrupted.text());
            }
            return;
        }
        if self.sharing.is_some() {
            return;
        }
        let Some(access) = &mut self.requested_share else { return };
        let snapshot = self.account.get().and_then(|account| account.current_snapshot());
        match access.account_ready(snapshot.as_deref()) {
            Err(reason) => return self.stop_sharing(reason.text()),
            Ok(false) => return self.set_host_status(L::sharing_account_wait.text()),
            Ok(true) => {}
        }
        if self.share_recovery.as_ref().is_some_and(|recovery| Instant::now() < recovery.next_attempt) {
            return;
        }
        if !self.shared_display_available() {
            return self.set_host_status(L::sharing_display_wait.text());
        }
        if let Some(login) = self.share_recovery.as_mut().and_then(|recovery| recovery.login.as_mut())
            && let Err(reason) = login.prepare(&self.account)
        {
            return self.login_restore_blocked(reason);
        }
        let key = if self.requested_share == Some(ShareAccess::Pairing) {
            // Restoring must never create a new pairing code or switch to a different authorization mode.
            let Some(key) = self.saved_host_key() else { return self.stop_sharing(L::code_unreadable.text()) };
            Some(key)
        } else {
            None
        };
        self.start_listener(key);
    }

    pub(super) fn start_listener(&mut self, key: Option<PairingKey>) {
        let port = self.settings.port;
        let (preferred, limit) = (self.settings.preferred_host_quality(), self.settings.quality_limit());
        #[cfg(test)]
        let (preferred, limit) = if std::env::var("QUIETDESK_CADENCE_HOST").as_deref() == Ok("1") {
            let quality = quietdesk_core::messages::StreamSettings::new(1280, 60, 8);
            (quality, quality)
        } else {
            (preferred, limit)
        };
        let options = HostOptions {
            name: computer_name(),
            device_id: self.local_identity.as_ref().map(|device| device.id),
            allow_control: self.settings.allow_control,
            clipboard: self.settings.clipboard,
            preferred,
            limit,
            modifiers: self.settings.mac_modifiers,
            preferred_display: self.settings.shared_display,
        };
        let (commands, queue) = unbounded_channel();
        self.notices = Arc::default();
        // A retiring listener must never keep an approval or an input
        // suspension alive, or wake a later listener using this same HWND.
        let (notices, window) = (Arc::downgrade(&self.notices), self.window.0 as isize);
        let notify = move |notice: HostNotice| {
            let Some(notices) = notices.upgrade() else { return };
            notices.send(
                notice,
                |previous, next| {
                    matches!(
                        (previous, next),
                        (HostNotice::Participants { .. }, HostNotice::Participants { .. })
                            | (HostNotice::BoardChanged(_), HostNotice::BoardChanged(_))
                            | (HostNotice::Session(HostEvent::Streaming(_)), HostNotice::Session(HostEvent::Streaming(_)))
                            | (HostNotice::Session(HostEvent::RoundTrip(_)), HostNotice::Session(HostEvent::RoundTrip(_)))
                    )
                },
                false,
                || unsafe { PostMessageW(Some(HWND(window as _)), WM_HOST_NOTICE, WPARAM(0), LPARAM(0)).is_ok() },
            );
        };
        // The isolated window integration test uses a real GUI listener.
        let address = if cfg!(test) { [127, 0, 0, 1] } else { [0; 4] };
        let options = Arc::new(Mutex::new(options));
        self.listener_options = Some(options.clone());
        self.runtime.spawn(serve_host_with_account(
            std::net::SocketAddr::from((address, port)),
            key,
            options,
            queue,
            self.host_activity.clone(),
            self.account.clone(),
            self.end_lock.clone(),
            self.share_recovery.as_ref().and_then(|recovery| recovery.login.clone()),
            notify,
        ));
        self.sharing = Some(commands);
        self.refresh_host_power();
        self.set_host_status(L::starting_share.text());
    }

    pub(super) fn talk_key(&mut self, down: bool, repeated: bool) -> bool {
        use quietdesk_core::{session_permissions::SessionPermission, session_tools::HostToolCommand};
        if down {
            let Some(snapshot) = self.extension_tools.snapshot.filter(|snapshot| snapshot.permissions().contains(SessionPermission::TALK_TO_VIEWER)) else {
                return false;
            };
            if !repeated
                && self.talk_pressed.is_none()
                && let Some(sharing) = &self.sharing
                && sharing.send(HostCommand::Tool(snapshot.session_id, HostToolCommand::TalkPressed(true))).is_ok()
            {
                self.talk_pressed = Some(snapshot.session_id);
            }
            true
        } else if let Some(id) = self.talk_pressed.take() {
            if let Some(sharing) = &self.sharing {
                let _ = sharing.send(HostCommand::Tool(id, HostToolCommand::TalkPressed(false)));
            }
            true
        } else {
            false
        }
    }

    pub(super) fn drain_host_notices(&mut self) {
        let source = Arc::downgrade(&self.notices);
        let Ok(notices) = self.notices.take() else {
            self.stop_sharing(L::inbox_overflow.text());
            return self.alert(L::inbox_overflow.text());
        };
        for notice in notices {
            if !source.ptr_eq(&Arc::downgrade(&self.notices)) {
                break;
            }
            self.host_notice(notice);
        }
    }

    pub(super) fn host_notice(&mut self, notice: HostNotice) {
        if self.sharing.is_none() {
            return;
        }
        match notice {
            HostNotice::Approval(request) => self.show_connection_approval(request),
            HostNotice::AccountApproval(request) => self.show_account_approval(request),
            HostNotice::SessionNoteOffer(id, offer) => {
                self.note_offers.retain(|_, offer| !offer.approve.is_closed());
                if !offer.approve.is_closed() {
                    self.note_offers.insert(id, offer);
                }
            }
            HostNotice::SessionNoteResult(id, scope, result) => {
                if self.account.get().is_some_and(|account| scope.current(&account)) {
                    match result {
                        Ok(()) => {
                            self.note_offers.remove(&id);
                            self.update_session_status("已允许此设备在会话成功结束后投递一条留言。".into());
                        }
                        Err(error) => self.update_session_status(format!("无法授权会后留言：{error}")),
                    }
                }
            }
            HostNotice::MappingApproval { target, consent: _consent, reply } => {
                if !reply.is_closed() {
                    let host = target.host().parse::<std::net::IpAddr>().expect("validated mapping IP");
                    let address = std::net::SocketAddr::new(host, target.port());
                    let body = wide(&format!("同账号设备请求将 TCP 端口映射到本机 {address}。"));
                    let config = TASKDIALOGCONFIG {
                        cbSize: std::mem::size_of::<TASKDIALOGCONFIG>() as u32,
                        hwndParent: self.window,
                        dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_CALLBACK_TIMER,
                        dwCommonButtons: TDCBF_YES_BUTTON | TDCBF_NO_BUTTON,
                        pszWindowTitle: w!("QuietDesk · TCP 端口映射"),
                        pszMainInstruction: w!("允许此端口映射？"),
                        pszContent: PCWSTR(body.as_ptr()),
                        nDefaultButton: IDNO.0,
                        pfCallback: Some(connection_approval_event),
                        lpCallbackData: std::ptr::from_ref(&reply) as isize,
                        ..Default::default()
                    };
                    let mut button = 0;
                    self.modal_prompt_open.store(true, Ordering::Release);
                    let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), None, None) };
                    self.modal_prompt_open.store(false, Ordering::Release);
                    let _ = reply.send(result.is_ok() && button == IDYES.0);
                }
            }
            HostNotice::DistributionApproval { request, peer, consent: _consent, reply } => {
                self.modal_prompt_open.store(true, Ordering::Release);
                let grant = crate::win::file_viewer::approve(self.window, request, peer, reply);
                self.modal_prompt_open.store(false, Ordering::Release);
                if let Some(grant) = grant {
                    self.file_grants.push(grant);
                }
            }
            HostNotice::UnattendedDistribution { request, peer, reply } => {
                if let Some(grant) = crate::win::file_viewer::approve_unattended(request, peer, reply) {
                    self.file_grants.push(grant);
                }
            }
            HostNotice::ModeApproval { label, restoring, reply } => self.show_display_mode_approval(&label, restoring, reply),
            HostNotice::ModeStatus(status) => self.update_session_status(status),
            HostNotice::DirectFiles(open) => self.extension_tools.direct_files = open,
            HostNotice::Listening(listener) => {
                if let Some(login) = self.share_recovery.as_ref().and_then(|recovery| recovery.login.as_ref())
                    && let Err(reason) = login.check(&self.account)
                {
                    return self.login_restore_blocked(reason);
                }
                self.share_recovery = Some(ShareRecovery::ready());
                self.refresh_host_power();
                log::info!("host listener ready");
                let port = listener.local_addr().map_or(self.settings.port, |a| a.port());
                let lan = if self.settings.prefer_lan_direct { local_addresses() } else { Vec::new() };
                self.account_share = ShareState { sharing: true, port, udp: false, lan };
                self.account.share(self.account_share.clone());
                self.remember_login_sharing();
                let status = if english() {
                    format!("Waiting on port {port}. Allow access if Windows Firewall prompts you.")
                } else {
                    format!("等待连接 · 端口 {port}（首次共享时请在防火墙提示中允许访问）")
                };
                self.set_host_status(&status);
            }
            HostNotice::MediaSocket(active, socket) => {
                self.account_share.udp = active && socket.local_addr().is_ok_and(|addr| addr.port() == self.account_share.port);
                self.account.share(self.account_share.clone());
            }
            HostNotice::Failed(reason) => self.stop_sharing(&format!("共享未开启：{reason}")),
            HostNotice::Interrupted(reason) => self.sharing_interrupted(&reason),
            HostNotice::BoardChanged(owner) => {
                if self.extension_tools.owner == Some(owner) {
                    self.service_workspace();
                }
            }
            HostNotice::Connected(owner, board, suspended) => {
                self.viewer_name = None;
                self.extension_tools = Default::default();
                self.extension_tools.owner = Some(owner);
                self.extension_tools.board = Some(board);
                self.extension_tools.input_suspended = Some(suspended);
                self.update_session_status(L::viewers_ready.text().into());
                self.updater.observe_remote_sessions(self.host_activity.connected(), self.viewers.len());
            }
            HostNotice::Participants { viewers, input_pending } => {
                self.participants = viewers;
                self.host_input_pending = input_pending;
            }
            HostNotice::Session(HostEvent::ViewerIdentity(device)) => {
                self.viewer_name = Some(device.name);
            }
            HostNotice::Annotation(id, Some((bounds, points))) => {
                if self.annotations.get(&id).is_some_and(|overlay| overlay.bounds() != bounds) {
                    self.annotations.remove(&id);
                }
                match self.annotations.entry(id) {
                    std::collections::btree_map::Entry::Occupied(mut entry) => entry.get_mut().add(points),
                    std::collections::btree_map::Entry::Vacant(entry) => match crate::win::annotation::Overlay::open(bounds) {
                        Ok(overlay) => entry.insert(overlay).add(points),
                        Err(error) => self.update_session_status(format!("本机无法显示标注：{error}")),
                    },
                }
            }
            HostNotice::Annotation(id, None) => {
                self.annotations.remove(&id);
            }
            HostNotice::DisplayError(reason) => self.set_host_status(&format!("无法读取显示器：{reason}")),
            HostNotice::Session(HostEvent::Streaming(stream)) => {
                self.update_session_status(format!("正在共享 · {} × {} · {}", stream.width, stream.height, stream.settings.summary()));
            }
            HostNotice::Session(HostEvent::Displays { displays, selected, error }) => {
                self.show_displays(displays, Some(selected));
                if let Some(error) = error {
                    self.update_session_status(format!("显示器切换失败：{error}"));
                }
            }
            HostNotice::Session(HostEvent::Effects(effects)) => {
                self.host_effects = effects;
            }
            HostNotice::Session(HostEvent::LocalDisplaySelected(preference)) => {
                self.settings.shared_display = preference;
                if self.participants.is_empty() {
                    self.active_display = None;
                }
                self.save();
                self.refresh_displays();
            }
            HostNotice::Session(HostEvent::Tool(event)) => {
                if let Some(status) = self.extension_tools.apply(event) {
                    self.update_session_status(status);
                }
            }
            HostNotice::Session(HostEvent::ClipboardStatus(status)) => self.update_session_status(status),
            HostNotice::Session(HostEvent::Paused(true)) => self.update_session_status("控制端已暂停画面，连接保持".into()),
            HostNotice::Session(_) => {}
            HostNotice::Ended(reason) => {
                self.talk_pressed = None;
                self.host_effects = Default::default();
                if self.end_lock.as_ref().is_some_and(|choice| !choice.is_armed()) {
                    self.lock_next = false;
                    self.end_lock = None;
                }
                self.viewer_name = None;
                self.extension_tools = Default::default();
                self.active_display = None;
                self.refresh_displays();
                self.set_host_status(&format!("等待重新连接 · {reason}"));
                self.updater.observe_remote_sessions(self.host_activity.connected(), self.viewers.len());
            }
        }
    }

    pub(super) fn confirm_direct_files(&self, expired: &dyn Fn() -> bool) -> bool {
        let consent = LocalHardwareConsent { expired };
        let config = TASKDIALOGCONFIG {
            cbSize: size_of::<TASKDIALOGCONFIG>() as u32,
            hwndParent: self.window,
            dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_CALLBACK_TIMER,
            dwCommonButtons: TDCBF_YES_BUTTON | TDCBF_NO_BUTTON,
            pszWindowTitle: w!("QuietDesk · 文件传输"),
            pszMainInstruction: w!("允许持配对码的设备在本次会话传输文件？"),
            pszContent: w!("对方可在“接收文件”目录中上传、下载文件，会话结束或收回后失效。
请用本机的键盘或鼠标确认；远程输入无法同意。"),
            nDefaultButton: IDNO.0,
            pfCallback: Some(local_hardware_approval_event),
            lpCallbackData: std::ptr::from_ref(&consent) as isize,
            ..Default::default()
        };
        let mut button = 0;
        self.modal_prompt_open.store(true, Ordering::Release);
        let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), None, None) };
        self.modal_prompt_open.store(false, Ordering::Release);
        result.is_ok() && button == IDYES.0
    }

    pub(super) fn show_display_mode_approval(&self, label: &str, restoring: bool, reply: tokio::sync::oneshot::Sender<bool>) {
        if reply.is_closed() || DesktopLease::acquire().initial_status().is_err() {
            return;
        }
        let text = if restoring { wide(label) } else { wide(&format!("{label}。最多 30 分钟，会影响使用此显示器的所有会话。")) };
        let consent = LocalHardwareConsent { expired: &|| reply.is_closed() };
        let config = TASKDIALOGCONFIG {
            cbSize: size_of::<TASKDIALOGCONFIG>() as u32,
            hwndParent: self.window,
            dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_CALLBACK_TIMER,
            dwCommonButtons: TDCBF_YES_BUTTON | TDCBF_NO_BUTTON,
            pszWindowTitle: w!("QuietDesk · 本机显示模式"),
            pszMainInstruction: if restoring { w!("恢复原显示模式？") } else { w!("临时更改正在共享的显示器？") },
            pszContent: PCWSTR(text.as_ptr()),
            nDefaultButton: IDNO.0,
            pfCallback: Some(local_hardware_approval_event),
            lpCallbackData: std::ptr::from_ref(&consent) as isize,
            ..Default::default()
        };
        let mut button = 0;
        self.modal_prompt_open.store(true, Ordering::Release);
        let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), None, None) };
        self.modal_prompt_open.store(false, Ordering::Release);
        let _ = reply.send(result.is_ok() && button == IDYES.0);
    }

    pub(super) fn show_connection_approval(&self, request: ConnectionApproval) {
        if request.reply.is_closed() {
            return;
        }
        let address = request.address.map_or_else(|| L::unknown_source.text().into(), |address| address.ip().to_string());
        let body = wide(&if crate::win::localization::english() {
            format!(
                "Controller: {} ({address})\nComparison code: {}\n\nCompare the code with the controller’s screen. Approval lets this device connect directly next time.",
                request.name, request.comparison_code
            )
        } else {
            format!(
                "控制端：{}（{address}）\n核对数字：{}\n\n请和控制端核对屏幕上显示的数字。同意后，此设备下次可直接连接。",
                request.name, request.comparison_code
            )
        });
        let buttons = [
            TASKDIALOG_BUTTON { nButtonID: IDYES.0, pszButtonText: L::approve.wide() },
            TASKDIALOG_BUTTON { nButtonID: IDNO.0, pszButtonText: L::deny.wide() },
        ];
        let config = TASKDIALOGCONFIG {
            cbSize: std::mem::size_of::<TASKDIALOGCONFIG>() as u32,
            hwndParent: self.window,
            dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_CALLBACK_TIMER,
            cButtons: buttons.len() as u32,
            pButtons: buttons.as_ptr(),
            pszWindowTitle: L::connection_request.wide(),
            pszMainInstruction: L::approve_prompt.wide(),
            pszContent: PCWSTR(body.as_ptr()),
            nDefaultButton: IDNO.0,
            pfCallback: Some(connection_approval_event),
            lpCallbackData: std::ptr::from_ref(&request.reply) as isize,
            ..Default::default()
        };
        let mut button = 0;
        self.modal_prompt_open.store(true, Ordering::Release);
        let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), None, None) };
        self.modal_prompt_open.store(false, Ordering::Release);
        let _ = request.reply.send(result.is_ok() && button == IDYES.0);
    }

    pub(super) fn current_offer(&self, id: Uuid) -> Option<&crate::win::session_notes::Offer> {
        self.note_offers.get(&id).filter(|offer| !offer.approve.is_closed() && self.account.get().is_some_and(|a| offer.scope.current(&a)))
    }

    pub(super) fn approve_note(&self, id: Uuid) {
        let Some(offer) = self.current_offer(id) else {
            return;
        };
        let Some(_guard) = crate::win::app::acquire_local_consent(&offer.input_suspended) else {
            return;
        };
        let expired = || self.current_offer(id).is_none();
        let consent = LocalHardwareConsent { expired: &expired };
        let prompt = wide(&format!("允许 {} 在本次会话成功结束后向本机投递一条留言？", offer.label));
        let config = TASKDIALOGCONFIG {
            cbSize: size_of::<TASKDIALOGCONFIG>() as u32,
            hwndParent: self.window,
            dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_CALLBACK_TIMER,
            dwCommonButtons: TDCBF_YES_BUTTON | TDCBF_NO_BUTTON,
            pszWindowTitle: w!("QuietDesk · 会后留言"),
            pszMainInstruction: PCWSTR(prompt.as_ptr()),
            nDefaultButton: IDNO.0,
            pfCallback: Some(local_hardware_approval_event),
            lpCallbackData: std::ptr::from_ref(&consent) as isize,
            ..Default::default()
        };
        let mut button = 0;
        self.modal_prompt_open.store(true, Ordering::Release);
        let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), None, None) };
        self.modal_prompt_open.store(false, Ordering::Release);
        if result.is_ok() && button == IDYES.0 && !expired() {
            let _ = offer.approve.try_send(());
        }
    }

    pub(super) fn update_session_status(&mut self, text: String) {
        self.session_status = text;
    }
}
