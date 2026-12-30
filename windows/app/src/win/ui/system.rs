use super::*;

impl Main {
    pub(super) fn window_is_minimized_or_hidden(&self) -> bool {
        !self.desktop.as_ref().is_some_and(|workspace| workspace.visible)
    }

    pub(super) fn finish_for_update_restart(&mut self) {
        self.requested_share = None;
        self.refresh_host_power();
        self.share_recovery = None;
        self.sharing = None;
        unsafe {
            let _ = KillTimer(Some(self.window), TIMER_UPDATE_TICK);
            PostQuitMessage(0);
        }
    }

    pub(super) fn update_context(&self) -> crate::win::update::WindowUpdateContext {
        crate::win::update::WindowUpdateContext {
            has_host_connection: self.host_activity.connected(),
            viewer_count: self.viewers.len(),
            has_blocking_prompt: self.transfer_active || self.modal_prompt_open.load(Ordering::Acquire),
            is_sharing_enabled: self.requested_share.is_some(),
            window_minimized_or_hidden: self.window_is_minimized_or_hidden(),
        }
    }

    pub(super) fn trigger_manual_install(&mut self) {
        if self.host_activity.connected() {
            return self.alert("这台电脑正被远程控制。为避免远端失联，请先停止共享或等待会话结束后安装更新。");
        }
        if !self.updater.authorized(false) {
            self.updater.verify_install(self.window, WM_UPDATE_EVENT, false);
            return;
        }
        if !self.viewers.is_empty() || !self.settings.auto_install_updates {
            let mut prompt = String::from("QuietDesk 将退出、安装更新并自动重新启动。");
            if !self.viewers.is_empty() {
                prompt.push_str("\n当前打开的远程控制窗口将会断开。");
            }
            if self.requested_share.is_some() {
                prompt.push_str("\n重启后会自动恢复本机共享。");
            }
            self.modal_prompt_open.store(true, Ordering::Release);
            let choice =
                unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(&prompt).as_ptr()), w!("安装更新并重新启动"), MB_OKCANCEL | MB_ICONQUESTION) };
            self.modal_prompt_open.store(false, Ordering::Release);
            if choice != IDOK {
                self.updater.defer_manual_install();
                return;
            }
        }
        let mut ctx = self.update_context();
        ctx.window_minimized_or_hidden = false;
        match self.updater.execute_install(false, ctx, &self.host_activity) {
            Ok(true) => self.finish_for_update_restart(),
            Ok(false) => {}
            Err(err) => {
                self.alert(&err);
            }
        }
    }

    pub(super) fn run_update_action(&mut self) {
        if !self.updater.config.enabled() {
            return;
        }
        use crate::win::update::UpdaterState;
        match self.updater.state {
            UpdaterState::Checking | UpdaterState::Downloading | UpdaterState::Verifying => {
                self.updater.cancel();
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
                }
            }
            UpdaterState::Idle | UpdaterState::UpToDate | UpdaterState::Failed => {
                self.updater.start_check(self.window, WM_UPDATE_EVENT, true);
            }
            UpdaterState::Installing => {}
        }
    }

    pub(super) fn tick_updater(&mut self) {
        let ctx = self.update_context();
        if self.updater.tick(self.window, WM_UPDATE_EVENT, &self.settings, ctx, &self.host_activity) {
            self.finish_for_update_restart();
        }
    }

    pub(super) fn save(&self) {
        if let Err(error) = self.settings.save() {
            self.alert(&error.to_string());
        }
    }

    pub(super) fn startup_hint(&self) -> &'static str {
        match self.startup {
            Startup::AllUsers => L::login_all,
            Startup::OtherCopy => L::login_other,
            Startup::Unavailable => L::login_unavailable,
            _ => L::login_hint,
        }
        .text()
    }

    pub(super) fn refresh_startup(&mut self) {
        self.startup = Startup::current();
    }

    pub(super) fn set_startup(&mut self, enabled: bool) {
        let result = startup::set(enabled);
        self.refresh_startup();
        if let Err(error) = result {
            let message = if english() { "Could not change Windows startup" } else { "无法更改 Windows 登录自启" };
            self.alert(&format!("{message} · {error}"));
        } else if !enabled && self.requested_share.is_some() && self.sharing.is_none() {
            self.stop_sharing(L::not_sharing.text());
        } else {
            self.remember_login_sharing();
        }
    }

    pub(super) fn remember_login_sharing(&mut self) {
        if self.startup == Startup::Unavailable && self.requested_share.is_some() {
            return;
        }
        let saved = if self.startup.enabled() && self.account_share.sharing {
            self.local_identity.as_ref().and_then(|device| self.requested_share.as_ref()?.for_login(device.id))
        } else {
            None
        };
        let consent = &mut self.settings.login_sharing;
        if *consent != saved {
            *consent = saved;
            self.save();
        }
    }

    pub(super) fn show_displays(&mut self, displays: Vec<RemoteDisplayInfo>, selected: Option<u32>) {
        self.displays = displays;
        self.active_display = selected;
    }

    pub(super) fn refresh_displays(&mut self) {
        match displays::available(self.active_display.or(self.settings.shared_display)) {
            Ok(displays) => self.show_displays(displays, self.active_display),
            Err(error) => {
                self.show_displays(Vec::new(), None);
                self.set_host_status(&format!("无法读取显示器：{error}"));
            }
        }
    }

    pub(super) fn select_shared_display(&mut self, selected: Option<u32>) {
        self.refresh_displays();
        if self.displays.is_empty() || selected.is_some_and(|id| !self.displays.iter().any(|display| display.id == id)) {
            return self.alert("所选显示器当前不可用，请重新选择共享显示器。");
        }
        if let Some(sharing) = &self.sharing {
            if sharing.send(HostCommand::SelectDisplay(selected)).is_err() {
                self.alert("共享已结束，无法切换显示器。");
            }
        } else {
            self.settings.shared_display = selected;
            self.save();
        }
    }

    pub(super) fn saved_host_key(&self) -> Option<PairingKey> {
        self.settings.host_code.as_deref().and_then(unprotect).and_then(|code| PairingKey::parse(&code).ok())
    }

    pub(super) fn host_key(&mut self) -> Option<PairingKey> {
        if let Some(key) = self.saved_host_key() {
            return Some(key);
        }
        if self.settings.host_code.is_some() {
            // A stored code that cannot be read is not replaced silently: other machines still hold it.
            self.alert("已保存的配对码无法读取（可能来自其他 Windows 账户）。点“重新生成”可换用新的配对码。");
            return None;
        }
        self.new_host_key()
    }

    pub(super) fn new_host_key(&mut self) -> Option<PairingKey> {
        let created = PairingKey::generate().and_then(|key| Ok((protect(&key.code())?, key)));
        match created {
            Ok((stored, key)) => {
                self.settings.host_code = Some(stored);
                self.save();
                Some(key)
            }
            Err(error) => {
                self.alert(&error.to_string());
                None
            }
        }
    }
}
