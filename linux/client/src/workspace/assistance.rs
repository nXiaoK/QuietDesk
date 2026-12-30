use super::*;
use quietdesk_desktop_native::assistance::{Account, Controller, Effect, Update};

#[derive(Default)]
pub(super) struct Assistance {
    pub controller: Controller,
    window: Option<String>,
    epoch: Option<u64>,
}
impl Desk {
    pub fn assist_account(&self) -> Option<Account> {
        let state = &self.account.state;
        if state["server"]["features"]["temporaryAssist"] != true {
            return None;
        }
        let owner = self.account.context.owner.as_ref()?;
        Some(Account {
            bridge: self.account.context.bridge.clone()?,
            server: owner.server.clone(),
            account: owner.account.parse().ok()?,
            device: owner.device,
            generation: state["directoryEpoch"].as_u64()?,
        })
    }
    pub fn assist_view(&self) -> rpc::AssistState {
        self.assist.controller.view(
            self.assist_account().is_some(),
            self.focused,
            self.prefs.english(),
        )
    }
    pub fn end_assist(&mut self) {
        if let Some(id) = self.assist.window.take() {
            let _ = Viewer::action(&mut self.viewers, &id, true);
        }
        self.assist = Default::default();
    }
    pub fn change_assist(&mut self, op: rpc::Operation) -> Result<(), Failure> {
        let rpc::Operation::AssistAction(input) = op else {
            return Err("stale".into());
        };
        let account = self.assist_account();
        if !self.assist.controller.active() {
            self.assist.epoch = account.as_ref().map(|a| a.generation);
        }
        match self
            .assist
            .controller
            .action(input, account, self.focused, self.prefs.english())?
        {
            Effect::Copy(code) => self.copy(&code)?,
            Effect::Focus => Viewer::action(
                &mut self.viewers,
                self.assist.window.as_deref().ok_or("stale")?,
                false,
            )?,
            Effect::Stop => self.end_assist(),
            Effect::None => {}
        };
        Ok(())
    }

    pub fn tick_assist(&mut self) {
        if !self.assist.controller.active() {
            return;
        }
        let live = self
            .assist_account()
            .is_some_and(|a| Some(a.generation) == self.assist.epoch)
            && self.page == Page::Assistance;
        let picture = self
            .assist
            .window
            .as_ref()
            .and_then(|id| self.viewers.iter().find(|v| &v.id == id))
            .and_then(Viewer::assistance);
        match self.assist.controller.update(live, picture) {
            Update::Unchanged => {
                if let Some(receipt) = self.assist.controller.receipt()
                    && let Some(id) = &self.assist.window
                    && let Some(viewer) = self.viewers.iter_mut().find(|v| &v.id == id)
                {
                    viewer.refresh_assistance(receipt);
                }
            }
            Update::Stop => {
                if let Some(id) = self.assist.window.take() {
                    let _ = Viewer::action(&mut self.viewers, &id, true);
                }
            }
            Update::Open(endpoint) => {
                let title = self.t("临时协助", "Temporary assistance").to_owned();
                let watch = !endpoint.allow_control;
                if self
                    .start_viewer(Endpoint::Assistance(endpoint), watch.into(), title, None)
                    .is_err()
                {
                    self.end_assist();
                    self.warning = Some(
                        self.t(
                            "无法启动协助窗口。",
                            "Could not open the assistance window.",
                        )
                        .into(),
                    );
                    return;
                }
                self.assist.window = self.viewers.last().map(|v| v.id.clone());
            }
        }
    }
}
