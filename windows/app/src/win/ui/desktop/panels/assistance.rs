use super::*;
use quietdesk_core::{reliability::ViewerControl, viewer::ViewerCommand};
use quietdesk_desktop_native::assistance::{Account as Identity, Controller, Effect, Media, Update};

#[derive(Default)]
pub(super) struct Assistance {
    pub controller: Controller,
    window: Option<Window>,
}
struct Window {
    id: String,
    state: Arc<Mutex<Media>>,
    stop: UnboundedSender<ViewerControl>,
}
impl Drop for Window {
    fn drop(&mut self) {
        let _ = self.stop.send(ViewerCommand::Disconnect.into());
    }
}
impl Panels {
    fn assistance_account(&self, main: &Main) -> Option<Identity> {
        let account = main.account.get()?;
        let state = account.current_snapshot()?;
        let (generation, helper, ..) = self.access_context?;
        if !state.server.features.temporary_assist
            || state.helper_generation != helper
            || state.directory_epoch != generation
            || state.membership().as_ref() != self.owner.as_ref()
        {
            return None;
        }
        Some(Identity {
            bridge: account.bound_bridge(helper)?,
            server: state.server.url.clone(),
            account: state.account.as_ref()?.id,
            device: state.device.uuid,
            generation,
        })
    }
    pub(super) fn assistance_view(&self, main: &Main) -> rpc::AssistState {
        self.assist.controller.view(self.assistance_account(main).is_some(), self.focused, english())
    }
    pub(super) fn change_assistance(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        let Operation::AssistAction(input) = operation else { return Err("stale".into()) };
        let identity = self.assistance_account(main);
        match self.assist.controller.action(input, identity, self.focused, english())? {
            Effect::None => {}
            Effect::Focus => main.viewer_action(&self.assist.window.as_ref().ok_or("stale")?.id, false)?,
            Effect::Stop => self.assist.window = None,
            Effect::Copy(code) => clipboard::set_text(&code).map_err(|_| Failure::from("failed"))?,
        }
        Ok(())
    }
    pub(in crate::win::ui) fn tick_assistance(&mut self, main: &mut Main) {
        if !self.assist.controller.active() {
            return;
        }
        let available = self.page == Some(Page::Assistance) && self.assistance_account(main).is_some();
        let media = self
            .assist
            .window
            .as_ref()
            .filter(|entry| !entry.stop.is_closed() && main.viewers.iter().any(|(v, _)| v.workspace_id == entry.id))
            .and_then(|entry| entry.state.lock().ok().map(|s| *s));
        match self.assist.controller.update(available, media) {
            Update::Unchanged => {
                if let Some(receipt) = self.assist.controller.receipt()
                    && let Some(entry) = &self.assist.window
                    && let Some((view, _)) = main.viewers.iter().find(|(view, _)| view.workspace_id == entry.id)
                {
                    view.assistance_receipt(&receipt);
                }
            }
            Update::Stop => self.assist.window = None,
            Update::Open(endpoint) => {
                let view_only = !endpoint.allow_control;
                let state = Arc::new(Mutex::new(Media::default()));
                let target = ViewerTarget::assistance(endpoint, state.clone());
                let launch = ViewerLaunch::ordinary(target, None, None).with_preferences(view_only, &main.account, ReportEntry::Assist);
                match canvas::open(&main.runtime, main.window, launch, &main.settings, None, main.auto_reconnect.subscribe()) {
                    Ok(mut window) => {
                        let Some(stop) = window.assist_stop.take() else {
                            self.assist.controller.stop();
                            return;
                        };
                        self.assist.window = Some(Window { id: window.workspace_id.clone(), state, stop });
                        main.viewers.push((window, None));
                    }
                    Err(_) => {
                        self.assist.controller.stop();
                        self.problem = Some(t("无法打开协助窗口。", "Could not open the assistance window.").into());
                    }
                }
            }
        }
    }
}

#[test]
fn dismissing_the_page_cancels_only_its_own_native_window() {
    let (send, mut receive) = unbounded_channel();
    let mut panels = Panels::default();
    panels.assist.window = Some(Window { id: "first".into(), state: Arc::default(), stop: send });
    panels.hide_codes();
    assert!(receive.try_recv().is_err());
    panels.dismiss();
    assert!(matches!(receive.try_recv(), Ok(ViewerControl::Session { command: ViewerCommand::Disconnect, .. })));
    assert!(receive.is_closed());
    assert!(panels.assist.window.is_none() && !panels.assist.controller.active());
}
