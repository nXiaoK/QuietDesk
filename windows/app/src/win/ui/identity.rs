use super::*;

impl Main {
    pub(super) fn run_id_list_command(&mut self, owner: &Membership, operation: &'static str, params: serde_json::Value, updated: bool) {
        if let Some(account) = self.account.get() {
            self.account_ui.begin(account, operation, params, Action::IdLists { owner: owner.clone(), updated });
        }
    }

    pub(super) fn report_id_visitor(&mut self, owner: &Membership, id: &SessionId, name: &str) {
        if self.account_ui.dirty
            || !self
                .account
                .get()
                .and_then(|account| account.snapshot())
                .is_some_and(|state| state.membership().as_ref() == Some(owner) && state.server.features.reports)
        {
            return;
        }
        self.modal_prompt_open.store(true, Ordering::Release);
        let choice = account_id_ui::pick_option(self.window, w!("QuietDesk · 设备 ID"), w!("选择举报原因"), &REPORT_REASONS.map(|(_, label)| label));
        self.modal_prompt_open.store(false, Ordering::Release);
        if let Some(choice) = choice {
            let (reason, label) = REPORT_REASONS[choice];
            if self.confirm_account_action(&format!("以「{label}」为由举报「{name}」的本次来访吗？"))
                && let Some(account) = self.account.get()
            {
                self.account_ui.begin(account, "report.submit", json!({"session":id,"reason":reason}), Action::IdReport(owner.clone()));
            }
        }
    }

    pub(super) fn confirm_account_action(&self, text: &str) -> bool {
        self.modal_prompt_open.store(true, Ordering::Release);
        let decision =
            unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(text).as_ptr()), w!("QuietDesk · 账号"), MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2) };
        self.modal_prompt_open.store(false, Ordering::Release);
        decision == IDYES
    }
}
