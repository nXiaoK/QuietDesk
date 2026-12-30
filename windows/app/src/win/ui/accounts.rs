use super::*;

impl Main {
    pub(super) fn ensure_account(&mut self) -> Option<Account> {
        if let Some(account) = self.account.get() {
            return Some(account);
        }
        let result = self.settings.account_key().map_err(|error| error.to_string()).and_then(|mut key| {
            let result = self
                .account
                .start(key, device_display_name(&computer_name()), self.local_identity.as_ref().map(|device| device.id))
                .map_err(|error| error.message);
            key.fill(0);
            result
        });
        match result {
            Ok(account) => Some(account),
            Err(error) => {
                self.account_ui.message = error;
                None
            }
        }
    }

    pub(super) fn refresh_account(&mut self) {
        let Some(account) = self.account.get() else {
            self.refresh_telemetry(None);
            return;
        };
        account.foreground(!self.window_is_minimized_or_hidden());
        if self.account_share.sharing {
            let lan = if self.settings.prefer_lan_direct { local_addresses() } else { Vec::new() };
            if lan != self.account_share.lan {
                self.account_share.lan = lan;
                self.account.share(self.account_share.clone());
            }
        }
        let account_reply = self.account_ui.poll();
        self.refresh_telemetry(Some(&account));
        if let Some((Action::IdReport(owner) | Action::Telemetry(owner), Err(error))) = &account_reply
            && account.snapshot().and_then(|state| state.membership()).as_ref() == Some(owner)
        {
            self.alert(&error.message);
        }
        if let Some((action, Ok(reply))) = account_reply {
            match action {
                Action::Update | Action::IdSetting | Action::Telemetry(_) => {}
                Action::IdLists { owner, updated } => {
                    if account.snapshot().and_then(|state| state.membership()).as_ref() == Some(&owner) {
                        match serde_json::from_value::<Lists>(reply) {
                            Ok(lists) => {
                                self.account_ui.id_lists = Some((owner, lists));
                                if updated {
                                    self.account_ui.id_message = "名单已更新".into();
                                }
                            }
                            Err(_) => self.account_ui.id_message = "无法读取账号内核返回的名单".into(),
                        }
                    }
                }
                Action::IdReport(owner) => {
                    if account.snapshot().and_then(|state| state.membership()).as_ref() == Some(&owner) {
                        self.account_ui.id_message = "举报已提交".into();
                        self.alert("举报已提交。");
                    }
                }
                Action::Probe(url) => {
                    self.account_ui.pin = reply["fingerprint"].as_str().filter(|_| reply["needsPin"] == true).map(|fingerprint| (url, fingerprint.to_owned()));
                    self.account_ui.message = if self.account_ui.pin.is_some() {
                        "请与管理员核对指纹，再选择「确认指纹」。".into()
                    } else {
                        "账号服务器已验证。".into()
                    };
                }
                Action::Web | Action::LineWeb(_) => {
                    if let Some(url) = reply["url"].as_str()
                        && let Some(snapshot) = account.snapshot()
                        && !matches!(action, Action::LineWeb(ref owner) if snapshot.membership().as_ref() != Some(owner))
                    {
                        let base = if snapshot.server.web_url.is_empty() { &snapshot.server.url } else { &snapshot.server.web_url };
                        if let Err(error) = crate::win::account_helper::open_auth(url, base) {
                            self.alert(&error);
                        }
                    }
                }
            }
        }
        let Some(state) = account.snapshot() else {
            self.account_ui.message = account.error().unwrap_or_else(|| "正在启动账号辅助程序…".into());
            return;
        };
        let member = state.membership();
        let configured = !state.server.url.is_empty();
        if self.settings.account_configured != configured {
            self.settings.account_configured = configured;
            self.save();
        }
        if let Some(ShareAccess::Account(expected)) = &self.requested_share
            && self.sharing.is_some()
            && (member.is_none() || member != *expected)
        {
            self.stop_sharing(L::sharing_account_ended.text());
        }
        let directory_member = member.clone().map(|member| (member, state.directory_epoch));
        self.directory.reconcile(&account, directory_member.filter(|_| state.server.features.address_book), state.server.reachable);
    }
}
