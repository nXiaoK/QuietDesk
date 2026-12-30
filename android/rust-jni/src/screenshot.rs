use quietdesk_core::media::MediaStreamId;
use quietdesk_core::messages::{SessionUnlockOutcome, VideoStreamState};
use quietdesk_core::session_permissions::{SessionPermission, SessionPermissionSnapshot};
use quietdesk_core::viewer::ViewerEvent;

fn binding(state: VideoStreamState) -> Option<(MediaStreamId, u32, i64, i64)> {
    Some((
        state.canvas_binding?,
        state.canvas_generation?.get(),
        state.width,
        state.height,
    ))
}

#[derive(Default)]
pub(super) struct Screenshot {
    revision: u64,
    desktop_host: bool,
    permission: Option<SessionPermissionSnapshot>,
    screen_locked: bool,
    paused: bool,
    display: Option<(u32, u64)>,
    canvas: Option<(MediaStreamId, u32, i64, i64)>,
    receiving: Option<MediaStreamId>,
    committed: Option<MediaStreamId>,
}

fn desktop(platform: Option<&str>) -> bool {
    matches!(platform, Some("macos" | "windows" | "linux"))
}

impl Screenshot {
    fn invalidate(&mut self) {
        self.revision += 1;
    }

    pub(super) fn source_changed(&mut self) {
        self.canvas = None;
        self.invalidate();
    }

    pub(super) fn reset(&mut self) {
        *self = Self {
            revision: self.revision + 1,
            ..Self::default()
        };
    }

    pub(super) fn permission(&mut self, snapshot: Option<SessionPermissionSnapshot>) {
        if self.permission != snapshot {
            self.permission = snapshot;
            self.invalidate();
        }
    }

    pub(super) fn receiving(&mut self, stream: Option<MediaStreamId>) {
        if self.receiving != stream {
            self.receiving = stream;
            self.committed = None;
            self.invalidate();
        }
    }

    pub(super) fn observe(&mut self, event: &ViewerEvent) {
        match event {
            ViewerEvent::Connected {
                host_platform,
                screen_locked,
                ..
            } => {
                self.reset();
                self.desktop_host = desktop(host_platform.as_deref());
                self.screen_locked = *screen_locked;
            }
            ViewerEvent::Displays {
                selected,
                pending,
                revision,
                canvas,
                ..
            } => {
                let display = if pending.is_none() {
                    selected.map(|id| (id, *revision))
                } else {
                    None
                };
                let canvas = canvas.and_then(binding);
                if self.display != display || self.canvas != canvas {
                    self.display = display;
                    self.canvas = canvas;
                    self.invalidate();
                }
            }
            ViewerEvent::Stream { stream, .. }
                if binding(*stream).is_some() && self.canvas != binding(*stream) =>
            {
                self.canvas = None;
                self.invalidate();
            }
            ViewerEvent::MediaCommitted(stream) if self.receiving == Some(*stream) => {
                self.committed = Some(*stream);
            }
            ViewerEvent::Paused { paused, .. } if self.paused != *paused => {
                self.paused = *paused;
                self.invalidate();
            }
            ViewerEvent::SessionUnlock(result)
                if self.screen_locked
                    && matches!(
                        result.outcome,
                        SessionUnlockOutcome::Unlocked | SessionUnlockOutcome::NotLocked
                    ) =>
            {
                self.screen_locked = false;
                self.invalidate();
            }
            _ => {}
        }
    }

    pub(super) fn token(&self, stream: MediaStreamId, width: i64, height: i64) -> u64 {
        let required = SessionPermission::VIEW | SessionPermission::SCREENSHOT;
        if self.desktop_host
            && !self.screen_locked
            && !self.paused
            && self
                .permission
                .is_some_and(|snapshot| snapshot.permissions().contains(required))
            && self.display.is_some()
            && self.committed == Some(stream)
            && self
                .canvas
                .is_some_and(|canvas| (canvas.0, canvas.2, canvas.3) == (stream, width, height))
        {
            self.revision
        } else {
            0
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::messages::StreamSettings;
    use std::num::NonZeroU32;
    use uuid::Uuid;

    fn permission(revision: u64, screenshot: bool) -> Option<SessionPermissionSnapshot> {
        Some(
            serde_json::from_value(serde_json::json!({
                "sessionID": Uuid::from_u128(1),
                "revision": revision,
                "grants": if screenshot { 1 | (1 << 15) } else { 1 },
            }))
            .unwrap(),
        )
    }

    fn canvas(stream: MediaStreamId, selected: u32, pending: Option<u32>) -> ViewerEvent {
        ViewerEvent::Displays {
            canvas: Some(VideoStreamState {
                canvas_binding: Some(stream),
                canvas_generation: NonZeroU32::new(stream.codec_epoch),
                width: 1280,
                height: 720,
                settings: StreamSettings::new(1280, 30, 8),
            }),
            displays: Vec::new(),
            selected: Some(selected),
            pending,
            error: None,
            revision: 1,
        }
    }

    #[test]
    fn only_desktop_hosts_with_display_binding_are_candidates() {
        for name in ["macos", "windows", "linux"] {
            assert!(desktop(Some(name)));
        }
        for name in [None, Some("android"), Some(""), Some("other")] {
            assert!(!desktop(name));
        }
    }

    #[test]
    fn picker_token_expires_on_revocation_display_change_lock_and_reconnect() {
        let stream = MediaStreamId {
            session_id: Uuid::from_u128(2),
            transport_epoch: 1,
            codec_epoch: 1,
        };
        let mut state = Screenshot {
            desktop_host: true,
            ..Screenshot::default()
        };
        state.receiving(Some(stream));
        state.observe(&canvas(stream, 1, None));
        assert_eq!(state.token(stream, 1280, 720), 0);
        state.permission(permission(1, true));
        assert_eq!(state.token(stream, 1280, 720), 0);
        state.observe(&ViewerEvent::MediaCommitted(stream));
        let first = state.token(stream, 1280, 720);
        assert_ne!(first, 0);
        state.screen_locked = true;
        assert_eq!(state.token(stream, 1280, 720), 0);
        state.screen_locked = false;
        state.desktop_host = false;
        assert_eq!(state.token(stream, 1280, 720), 0);
        state.desktop_host = true;
        assert_eq!(state.token(stream, 1278, 720), 0);
        state.source_changed();
        assert_eq!(state.token(stream, 1280, 720), 0);
        state.observe(&canvas(stream, 1, None));
        assert_ne!(state.token(stream, 1280, 720), first);
        assert_ne!(state.token(stream, 1280, 720), 0);

        state.permission(permission(2, false));
        assert_eq!(state.token(stream, 1280, 720), 0);
        state.permission(permission(3, true));
        assert_ne!(state.token(stream, 1280, 720), first);

        let before_switch = state.token(stream, 1280, 720);
        state.observe(&canvas(stream, 1, Some(2)));
        assert_eq!(state.token(stream, 1280, 720), 0);
        state.observe(&canvas(stream, 1, None));
        assert_ne!(state.token(stream, 1280, 720), before_switch);
        state.reset();
        assert_eq!(state.token(stream, 1280, 720), 0);
    }
}
