//! Viewer security controls. A local request is never evidence that a
//! curtain, display dimming, or a remote audio change actually took effect.
use quietdesk_core::{
    messages::{SessionEffectsRequest, SessionEffectsResult, SessionEffectsState},
    viewer::{ViewerCommand, ViewerEvent},
};
use uuid::Uuid;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Shield {
    #[default]
    Disconnected,
    Encrypted,
    Pending,
    Dimmed,
    Private,
}

impl Shield {
    pub fn title(self, en: bool) -> &'static str {
        let (zh, english) = match self {
            Self::Disconnected => ("尚未建立安全连接", "No secure session"),
            Self::Encrypted => ("连接已加密", "Encrypted connection"),
            Self::Pending => ("正在确认隐私设置", "Awaiting confirmation"),
            Self::Dimmed => ("内建屏幕已调暗", "Built-in display dimmed"),
            Self::Private => ("隐私屏已开启", "Privacy screen on"),
        };
        if en { english } else { zh }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Effect {
    Privacy,
    Mute,
    Dim,
    Lock,
}

impl Effect {
    pub const ALL: [Self; 4] = [Self::Privacy, Self::Mute, Self::Dim, Self::Lock];
    pub fn title(self, en: bool) -> &'static str {
        let (zh, english) = match self {
            Self::Privacy => ("开启被控端隐私屏", "Remote privacy screen"),
            Self::Mute => ("静音被控端扬声器", "Mute host speakers"),
            Self::Dim => ("调暗内建屏幕", "Dim built-in display"),
            Self::Lock => ("断开时锁定被控端", "Lock host on disconnect"),
        };
        if en { english } else { zh }
    }
    fn field(self, state: &mut SessionEffectsState) -> &mut bool {
        match self {
            Self::Privacy => &mut state.privacy,
            Self::Mute => &mut state.muted,
            Self::Dim => &mut state.dim_built_in_display,
            Self::Lock => &mut state.lock_on_disconnect,
        }
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Protection {
    authenticated: bool,
    available: bool,
    lock: bool,
    dim: bool,
    confirmed: SessionEffectsState,
    pending: Option<Uuid>,
}

impl Protection {
    pub fn connected(&mut self, event: &ViewerEvent) {
        if let ViewerEvent::Connected {
            application_only,
            session_effects,
            session_lock,
            display_dimming,
            built_in_display_dimmable,
            ..
        } = event
        {
            *self = Self {
                authenticated: true,
                available: *session_effects && !application_only,
                lock: *session_lock,
                dim: *display_dimming && *built_in_display_dimmable,
                ..Self::default()
            };
        }
    }

    pub fn shield(&self) -> Shield {
        if !self.authenticated {
            Shield::Disconnected
        } else if self.pending.is_some() {
            Shield::Pending
        } else if self.confirmed.privacy {
            Shield::Private
        } else if self.confirmed.dim_built_in_display {
            Shield::Dimmed
        } else {
            Shield::Encrypted
        }
    }

    pub fn checked(&self, effect: Effect) -> bool {
        let mut state = self.confirmed;
        *effect.field(&mut state)
    }

    pub fn enabled(&self, effect: Effect, authorized: bool) -> bool {
        self.authenticated
            && self.available
            && authorized
            && self.pending.is_none()
            && match effect {
                Effect::Lock => self.lock,
                Effect::Dim => self.dim || self.confirmed.dim_built_in_display,
                _ => true,
            }
    }

    pub fn request(&mut self, effect: Effect, authorized: bool) -> Option<ViewerCommand> {
        if !self.enabled(effect, authorized) {
            return None;
        }
        let id = Uuid::new_v4();
        let mut state = self.confirmed;
        let flag = effect.field(&mut state);
        *flag = !*flag;
        self.pending = Some(id);
        Some(ViewerCommand::RequestEffects(SessionEffectsRequest {
            id,
            state,
        }))
    }

    /// An unsolicited update reflects the actual remote state. Only a matching
    /// decision can dismiss a pending review. Disconnect resets the whole model.
    pub fn apply(&mut self, reply: &SessionEffectsResult) -> bool {
        if !self.authenticated || !self.available {
            return false;
        }
        if let Some(id) = reply.id {
            if self.pending != Some(id) {
                return false;
            }
            self.pending = None;
        }
        self.confirmed = reply.state;
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn protection_is_not_a_prediction_and_pending_does_not_swallow_revocation() {
        let mut card = Protection::default();
        assert_eq!(card.shield(), Shield::Disconnected);
        assert!(card.request(Effect::Privacy, true).is_none());
        card = Protection {
            authenticated: true,
            available: true,
            lock: true,
            ..Default::default()
        };
        assert_eq!(card.shield(), Shield::Encrypted);
        assert!(card.request(Effect::Dim, true).is_none());
        assert!(card.request(Effect::Lock, false).is_none());
        let Some(ViewerCommand::RequestEffects(req)) = card.request(Effect::Privacy, true) else {
            panic!()
        };
        assert_eq!(card.shield(), Shield::Pending);
        assert!(req.state.privacy && !card.checked(Effect::Privacy));
        assert!(card.request(Effect::Mute, true).is_none());
        let mut result = SessionEffectsResult {
            id: Some(Uuid::new_v4()),
            state: req.state,
            error: None,
        };
        assert!(!card.apply(&result));
        result.id = Some(req.id);
        assert!(card.apply(&result));
        assert_eq!(card.shield(), Shield::Private);
        let Some(ViewerCommand::RequestEffects(second)) = card.request(Effect::Mute, true) else {
            panic!()
        };
        assert!(second.state.muted && second.state.privacy);
        assert!(!card.apply(&result));
        result.id = None;
        result.state = Default::default();
        assert!(card.apply(&result));
        assert_eq!(card.shield(), Shield::Pending);
        assert!(!card.checked(Effect::Privacy));
        result.id = Some(second.id);
        result.error = Some("Declined".into());
        assert!(card.apply(&result));
        assert_eq!(card.shield(), Shield::Encrypted);
        assert!(!card.checked(Effect::Mute));
        assert!(!Protection::default().apply(&result));
    }
}
