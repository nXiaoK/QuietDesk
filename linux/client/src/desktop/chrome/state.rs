use super::*;
use quietdesk_core::{
    display::RemoteDisplayInfo,
    messages::{InputKind, RemoteInput},
    viewer::ViewerEvent,
};
use quietdesk_desktop_native::session::protection::Protection;

#[derive(Default)]
pub(in crate::desktop) struct Controls {
    pub protection: Protection,
    pub english: bool,
    pub workspace: bool,
    pub watch: bool,
    pub lock: bool,
    pub input_actions: bool,
    pub paused: bool,
    pub displays: Vec<RemoteDisplayInfo>,
    pub selected: Option<u32>,
    pub pending: Option<u32>,
    pub revision: u64,
    pub quality: Option<StreamSettings>,
    pub live_quality: bool,
    pub changing_quality: bool,
}

impl View {
    pub(in crate::desktop) fn text(&self, zh: &'static str, en: &'static str) -> &'static str {
        if self.controls.english { en } else { zh }
    }
    pub(in crate::desktop) fn reset(&mut self, status: String) {
        let previous = std::mem::replace(self, View::new(self.generation, status));
        self.controls.english = previous.controls.english;
        self.controls.workspace = previous.controls.workspace;
        self.controls.watch = previous.controls.watch;
    }
    pub(in crate::desktop) fn observe(&mut self, event: &ViewerEvent) {
        let state = &mut self.controls;
        state.protection.connected(event);
        match event {
            ViewerEvent::Connected {
                input_actions,
                lock_screen_action,
                live_settings,
                stream,
                ..
            } => {
                state.input_actions = *input_actions;
                state.lock = *lock_screen_action;
                state.live_quality = *live_settings;
                state.quality = Some(stream.settings);
            }
            ViewerEvent::Stream { stream, error } => {
                state.quality = Some(stream.settings);
                if let Some(message) = error {
                    self.status = message.clone()
                }
            }
            ViewerEvent::Paused { paused, error } => {
                state.paused = *paused;
                if let Some(message) = error {
                    self.status = message.clone()
                }
            }
            ViewerEvent::Displays {
                displays,
                revision,
                selected,
                pending,
                error,
                ..
            } => {
                if *revision != state.revision && state.selected.is_some() && error.is_none() {
                    // Coordinates must never be interpreted on a previous display.
                    self.frame = None;
                }
                state.revision = *revision;
                state.displays.clone_from(displays);
                state.selected = *selected;
                state.pending = *pending;
                self.status = if let Some(message) = error {
                    message.clone()
                } else if pending.is_some() {
                    self.text("正在切换显示器…", "Switching displays…").into()
                } else {
                    String::new()
                };
            }
            ViewerEvent::DesktopAction(result) => {
                self.status = result.error.clone().unwrap_or_else(|| {
                    self.text("被控端已确认操作", "Host confirmed the action")
                        .into()
                });
            }
            ViewerEvent::InputActionTimeout => {
                self.status = self
                    .text("未能确认远端输入状态", "Remote input did not respond")
                    .into()
            }
            _ => {}
        }
    }
    pub(in crate::desktop) fn control_command(&mut self, action: Action) -> Option<ViewerCommand> {
        if !self.connected {
            return None;
        }
        match action {
            Action::OpenRoute => {
                use quietdesk_core::relay_choice::Phase;
                let picker = self.picker.as_ref()?;
                if matches!(picker.phase(), Some(Phase::Idle | Phase::Failed)) {
                    picker.refresh();
                }
                None
            }
            Action::LoadRelays => {
                self.picker.as_ref()?.refresh();
                None
            }
            Action::CancelRelay => {
                self.picker.as_ref()?.cancel();
                None
            }
            Action::SelectRelay(raw) => {
                let key = std::str::from_utf8(&raw).ok()?.trim_end_matches('\0');
                self.picker.as_ref()?.select(key);
                None
            }
            Action::Watch if self.can_control => {
                self.controls.watch = !self.controls.watch;
                self.tools.text.clear();
                self.applications
                    .input(self.can_control, self.controls.watch);
                Some(ViewerCommand::ReleaseInput)
            }
            Action::SwitchInput if self.input_allowed() && self.controls.input_actions => Some(
                ViewerCommand::Input(RemoteInput::new(InputKind::SwitchInputSource)),
            ),
            Action::Quality(i) if self.controls.live_quality && !self.controls.changing_quality => {
                let settings = QUALITIES.get(i)?.2;
                self.controls.changing_quality = true;
                Some(ViewerCommand::Quality(settings))
            }
            Action::Display(id, rev)
                if self.desktop_target()
                    && self.controls.revision == rev
                    && self.controls.pending.is_none()
                    && self.controls.selected != Some(id)
                    && self.controls.displays.len() > 1
                    && self.controls.displays.iter().any(|v| v.id == id) =>
            {
                self.controls.pending = Some(id);
                Some(ViewerCommand::SelectDisplay(id))
            }
            Action::Protect(effect) => {
                let enabled = self.can_protect();
                self.controls.protection.request(effect, enabled)
            }
            _ => None,
        }
    }
    pub(super) fn can_protect(&self) -> bool {
        self.desktop_target() && self.input_allowed() && self.permits(Grant::VIEW)
    }
    pub(in crate::desktop) fn can_lock(&self) -> bool {
        self.can_protect() && self.controls.lock && self.permits(Grant::POWER)
    }
}
pub(super) const QUALITIES: [(&str, &str, StreamSettings); 5] = [
    ("省流", "Economy", StreamSettings::new(1280, 30, 3)),
    ("流畅", "Smooth", StreamSettings::new(1920, 30, 8)),
    ("均衡", "Balanced", StreamSettings::new(1920, 60, 12)),
    ("高清", "HD", StreamSettings::new(2560, 60, 20)),
    (
        "原画",
        "Original",
        StreamSettings::new(StreamSettings::NATIVE_LONGEST_EDGE, 60, 80),
    ),
];
