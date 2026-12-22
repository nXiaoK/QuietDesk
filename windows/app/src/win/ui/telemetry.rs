use super::*;
use quietdesk_core::account::AccountBridge;

impl Main {
    pub(super) fn refresh_telemetry(&self, account: Option<&Account>) {
        let state = account.and_then(Account::current_snapshot).filter(|s| s.membership().is_some());
        let supported = state.as_ref().is_some_and(|s| s.server.features.client_incidents);
        let revision = state.as_ref().map_or("", |s| &s.telemetry_revision);
        self.show_telemetry(TELEMETRY, TELEMETRY_STATUS, supported, !revision.is_empty(), L::telemetry_wait, L::telemetry_off);
        self.show_telemetry(
            CONNECTION_REPORTS,
            CONNECTION_REPORTS_STATUS,
            state.as_ref().is_some_and(|s| s.server.features.connection_reports),
            state.as_ref().is_some_and(|s| !s.connection_report_revision.is_empty()),
            L::connection_reports_wait,
            L::connection_reports_off,
        );
        let reachable = supported && state.as_ref().is_some_and(|s| s.server.reachable);
        if let Some(account) = account
            && let Some(incident) = crate::win::crash_report::observe_consent(revision, reachable && !self.account_ui.dirty)
        {
            let account = account.clone();
            let payload = json!({"revision":revision,"incident":incident});
            // One bounded attempt per incident. The bridge rechecks consent,
            // membership and the server feature before sending anything.
            let _ = std::thread::Builder::new().name("quietdesk-incident".into()).spawn(move || {
                let _ = account.request("account.telemetry.send", payload);
            });
        } else if account.is_none() {
            crate::win::crash_report::observe_consent("", false);
        }
    }

    fn show_telemetry(&self, id: usize, status: usize, supported: bool, enabled: bool, waiting: L, disabled: L) {
        self.message(id, BM_SETCHECK, usize::from(enabled), 0);
        let _ = unsafe { EnableWindow(self.item(id), (enabled || supported) && !self.account_ui.dirty) };
        let message = if !supported {
            waiting
        } else if enabled {
            L::telemetry_on
        } else {
            disabled
        };
        self.set_text(status, message.text());
    }

    pub(super) fn toggle_telemetry(&mut self, id: usize) {
        let Some(account) = self.account.get() else {
            self.refresh_telemetry(None);
            return;
        };
        let Some(state) = account.current_snapshot() else {
            self.refresh_telemetry(None);
            return;
        };
        let Some(owner) = state.membership() else {
            self.refresh_telemetry(None);
            return;
        };
        let Some(profile) = state.account.as_ref() else { return };
        let (operation, revision, supported) = match id {
            TELEMETRY => ("account.telemetry.set", &state.telemetry_revision, state.server.features.client_incidents),
            CONNECTION_REPORTS => ("account.connectionReports.set", &state.connection_report_revision, state.server.features.connection_reports),
            _ => return,
        };
        let enable = revision.is_empty();
        self.message(id, BM_SETCHECK, usize::from(!enable), 0);
        if self.account_ui.dirty || enable && !supported {
            return;
        }
        if enable {
            let Some(_consent) = self.host_activity.begin_account_consent() else {
                return self.alert(L::telemetry_busy.text());
            };
            if DesktopLease::acquire().initial_status().is_err() {
                return self.alert(L::telemetry_local.text());
            }
            let prompt = if id == CONNECTION_REPORTS {
                if english() {
                    format!(
                        "Send reports for future connections to {}?\n\nAdmins can view and export records linked to this account and device for up to 14 days. These include successful and failed attempts, times, app version, role, route changes, P2P checks, video quality and error categories.\n\nNo raw logs, addresses, screen content, input, clipboard or passwords are sent. Disable to stop reporting and clear pending records.",
                        state.server.url
                    )
                } else {
                    format!(
                        "向 {} 上报此后每次连接的诊断记录？\n\n包括成功和失败的尝试、时间、版本、角色、线路切换、打洞探测、画面质量和错误分类。管理员可按账号和设备查看、导出，最多保留 14 天。\n\n不含原始日志、连接地址、屏幕、输入、剪贴板或密码。关闭后停止发送并清除待发记录。",
                        state.server.url
                    )
                }
            } else if english() {
                format!(
                    "Enable failure reports on this device for {}?\n\nFuture connection failures and the last incident after a restart may send version, build, architecture, role, stage, error category and a numeric code location to the signed-in account server. The server authenticates this device and keeps daily counts for 14 days. No raw logs, screen content, clipboard, keys or connection targets are sent. You can turn this off at any time.",
                    state.server.url
                )
            } else {
                format!(
                    "允许本设备向 {} 发送故障统计？\n\n只发送今后的连接故障及重启后发现的最近一次异常。字段包括版本、构建号、架构、角色、阶段、错误分类和代码位置编号。\n\n服务器会验证设备身份，按日汇总并保留 14 天。不上传原始日志、屏幕、剪贴板、按键或连接地址。可随时关闭。",
                    state.server.url
                )
            };
            if !self.confirm_account_action(&prompt) {
                return;
            }
        }
        let params = json!({"enabled":enable,"server":state.server.url,"accountID":profile.id,"deviceUUID":state.device.uuid,"revision":revision});
        self.account_ui.begin(account, operation, params, Action::Telemetry(owner));
        let _ = unsafe { EnableWindow(self.item(id), false) };
    }
}
