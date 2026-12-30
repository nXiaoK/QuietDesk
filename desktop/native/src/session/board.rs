//! Local previews exist only while the owner reviews a granted, committed
//! surface. Capture and UI run on different threads. Old samples cannot
//! restore a preview after blur, pause, a display change or revocation.
use quietdesk_core::{
    collaboration::{Point, SurfaceAction, SurfaceUpdate},
    messages::VideoStreamState,
    relay::base64_encode,
    session_permissions::{SessionPermission as Grant, SessionPermissionSnapshot},
    session_tools::HostToolCommand,
};
use quietdesk_workspace_protocol::{
    Stroke,
    rpc::{DrawingPoint, DrawingState},
};
use std::{
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use uuid::Uuid;

#[derive(Clone, Default)]
pub struct Board(Arc<Mutex<State>>);
impl std::fmt::Debug for Board {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Board").finish_non_exhaustive()
    }
}
#[derive(Default)]
struct State {
    reviewing: bool,
    snapshot: Option<SessionPermissionSnapshot>,
    stream: Option<VideoStreamState>,
    version: Uuid,
    last_capture: Option<Instant>,
    preview: Option<String>,
    lines: Vec<Vec<DrawingPoint>>,
    received: Vec<Vec<DrawingPoint>>,
    sequence: u64,
    count: usize,
    last: Option<Instant>,
}
impl State {
    fn invalidate(&mut self) {
        self.version = Uuid::new_v4();
        self.last_capture = None;
        self.preview = None;
    }
    fn clear(&mut self) {
        self.invalidate();
        self.lines.clear();
        self.received.clear();
        self.count = 0;
        self.last = None;
    }
    fn active(&self) -> bool {
        self.reviewing && self.snapshot.is_some() && self.stream.is_some()
    }
}
pub enum Edit {
    Mark(Stroke),
    Clear(String),
}
pub struct Exposure {
    board: Board,
    version: Uuid,
}
impl Exposure {
    pub fn jpeg(self, bytes: &[u8]) {
        if !(4..=128 * 1024).contains(&bytes.len())
            || !bytes.starts_with(&[0xff, 0xd8, 0xff])
            || !bytes.ends_with(&[0xff, 0xd9])
        {
            return;
        }
        self.publish(base64_encode(bytes));
    }
    pub fn bgra(self, pixels: &[u8], width: usize, height: usize) -> bool {
        let Ok(png) = crate::wall::png_preview(pixels, width, height, true) else {
            return false;
        };
        self.publish(png)
    }
    fn publish(self, encoded: String) -> bool {
        let mut s = self.board.0.lock().unwrap();
        if self.version == s.version && s.active() {
            s.preview = Some(encoded);
            return true;
        }
        false
    }
}

impl Board {
    pub fn review(&self, on: bool) {
        let mut s = self.0.lock().unwrap();
        if s.reviewing != on {
            s.reviewing = on;
            s.invalidate()
        }
    }
    pub fn permissions(&self, snapshot: Option<SessionPermissionSnapshot>) {
        let mut s = self.0.lock().unwrap();
        let allowed = snapshot.filter(|v| v.permissions().contains(Grant::VIEW | Grant::ANNOTATE));
        if s.snapshot != allowed {
            if s.snapshot
                .zip(allowed)
                .is_none_or(|(a, b)| a.session_id != b.session_id)
            {
                s.clear();
            } else {
                s.invalidate()
            }
            s.snapshot = allowed;
        }
    }
    pub fn bind(&self, stream: Option<VideoStreamState>) {
        let mut s = self.0.lock().unwrap();
        let stream = stream.filter(|v| {
            v.width > 0
                && v.height > 0
                && v.canvas_generation.is_some()
                && v.canvas_binding.is_some()
        });
        if s.stream != stream {
            s.clear();
            s.stream = stream;
        }
    }
    pub fn begin(&self, now: Instant) -> Option<Exposure> {
        let mut s = self.0.lock().unwrap();
        if !s.active()
            || s.last_capture
                .is_some_and(|at| now.saturating_duration_since(at) < Duration::from_millis(250))
        {
            return None;
        }
        s.last_capture = Some(now);
        Some(Exposure {
            version: s.version,
            board: self.clone(),
        })
    }
    pub fn received(&self, dots: Option<&[Point]>) {
        let mut s = self.0.lock().unwrap();
        let Some(dots) = dots else {
            s.received.clear();
            return;
        };
        if s.snapshot.is_none()
            || s.stream.is_none()
            || dots.is_empty()
            || dots.len() > 32
            || s.received.iter().map(Vec::len).sum::<usize>() + dots.len() > 4096
            || dots.iter().any(|p| p.x > 10000 || p.y > 10000)
        {
            return;
        }
        s.received.push(
            dots.iter()
                .map(|p| DrawingPoint { x: p.x, y: p.y })
                .collect(),
        );
    }
    pub fn view(&self) -> Option<DrawingState> {
        let s = self.0.lock().unwrap();
        if !s.active() {
            return None;
        }
        let stream = s.stream?;
        Some(DrawingState {
            token: Some(s.version.to_string()),
            width: stream.width as usize,
            height: stream.height as usize,
            pointing: false,
            pointers_available: false,
            label: String::new(),
            local: s.lines.clone(),
            remote: s.received.clone(),
            pointers: vec![],
            thumbnail: s.preview.clone(),
        })
    }

    pub fn update(&self, edit: Edit, send: impl FnOnce(Uuid, HostToolCommand) -> bool) -> bool {
        let mut s = self.0.lock().unwrap();
        if !s.active() || s.preview.is_none() {
            return false;
        }
        let (Some(grant), Some(surface)) = (s.snapshot, s.stream) else {
            return false;
        };
        let Some(id) = surface.canvas_binding else {
            return false;
        };
        let Some(generation) = surface.canvas_generation else {
            return false;
        };
        let point = match edit {
            Edit::Mark(v) => Some(v),
            Edit::Clear(token) if token == s.version.to_string() => None,
            Edit::Clear(_) => return false,
        };
        let now = Instant::now();
        let (action, points) = if let Some(v) = &point {
            if v.token != s.version.to_string()
                || v.x > 10_000
                || v.y > 10_000
                || s.count >= 4096
                || s.last
                    .is_some_and(|at| now.saturating_duration_since(at) < Duration::from_millis(17))
            {
                return false;
            }
            let sample = Point {
                id: 0,
                x: v.x,
                y: v.y,
                pressure: None,
                tilt_x: None,
                tilt_y: None,
            };
            (SurfaceAction::Points, vec![sample])
        } else {
            (SurfaceAction::Clear, vec![])
        };
        let Some(sequence) = s.sequence.checked_add(1) else {
            return false;
        };
        let update = SurfaceUpdate {
            sequence,
            revision: grant.revision,
            canvas: generation.get(),
            action,
            points,
        };
        if !send(grant.session_id, HostToolCommand::Annotate(id, update)) {
            return false;
        }
        s.sequence = sequence;
        if let Some(v) = point {
            if v.start || s.lines.is_empty() {
                s.lines.push(Vec::new())
            }
            if let Some(line) = s.lines.last_mut() {
                line.push(DrawingPoint { x: v.x, y: v.y })
            }
            s.last = Some(now);
            s.count += 1;
        } else {
            s.lines.clear();
            s.count = 0;
            s.last = None;
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::{
        media::MediaStreamId,
        messages::StreamSettings,
        session_permissions::{SessionPermissionBinding, SessionPermissionGate},
    };

    #[test]
    fn old_encoder_jobs_cannot_restore_the_board_after_focus_grant_or_stream_changes() {
        let b = Board::default();
        let id = Uuid::new_v4();
        let gate = SessionPermissionGate::new(
            SessionPermissionBinding {
                session_id: id,
                actor_id: "peer".into(),
                target_id: "owner".into(),
            },
            Grant::VIEW | Grant::ANNOTATE,
            None,
        );
        let video = |transport_epoch| {
            Some(VideoStreamState {
                width: 512,
                height: 320,
                settings: StreamSettings::new(1280, 30, 3),
                canvas_generation: std::num::NonZeroU32::new(transport_epoch),
                canvas_binding: Some(MediaStreamId {
                    session_id: id,
                    transport_epoch,
                    codec_epoch: 1,
                }),
            })
        };
        let now = Instant::now();
        let jpeg = [255, 216, 255, 224, 255, 217];
        b.permissions(Some(gate.snapshot()));
        b.bind(video(1));
        assert!(b.begin(now).is_none());
        b.review(true);
        let old_token = b.view().unwrap().token.unwrap();
        let old = b.begin(now).unwrap();
        assert!(b.begin(now + Duration::from_millis(120)).is_none());
        b.review(false);
        old.jpeg(&jpeg);
        assert!(b.view().is_none());
        b.review(true);
        assert!(b.view().unwrap().thumbnail.is_none());
        let old = b.begin(now).unwrap();
        b.bind(video(2));
        old.jpeg(&jpeg);
        assert!(b.view().unwrap().thumbnail.is_none());
        b.begin(now).unwrap().jpeg(&jpeg);
        let stroke = |token| {
            Edit::Mark(Stroke {
                token,
                x: 500,
                y: 7700,
                start: true,
            })
        };
        let changed = b.view().unwrap();
        assert!(changed.thumbnail.is_some());
        assert!(!b.update(Edit::Clear(old_token.clone()), |_, _| panic!()));
        assert!(!b.update(stroke(old_token), |_, _| panic!()));
        assert!(b.update(stroke(changed.token.unwrap()),|session,c|{
            session==id && matches!(c,HostToolCommand::Annotate(stream,data) if stream.transport_epoch==2 && data.canvas==2)
        }));
        assert_eq!(b.view().unwrap().local.len(), 1);
        let key = b.view().unwrap().token.unwrap();
        assert!(b.update(Edit::Clear(key), |_,cmd|matches!(cmd,HostToolCommand::Annotate(_,update) if update.action==SurfaceAction::Clear)));
        assert!(b.view().unwrap().local.is_empty());
        let stale = b.begin(now + Duration::from_secs(1)).unwrap();
        gate.set_grant(Grant::ANNOTATE, false);
        b.permissions(Some(gate.snapshot()));
        stale.jpeg(&jpeg);
        assert!(b.view().is_none());
        gate.set_grant(Grant::ANNOTATE, true);
        b.permissions(Some(gate.snapshot()));
        let renewed = b.view().unwrap();
        assert!(renewed.local.is_empty() && renewed.thumbnail.is_none());
        let bgra = [6, 10, 29, 255].repeat(16);
        assert!(!b.begin(now).unwrap().bgra(&bgra, 640, 480));
        let first = b.begin(now + Duration::from_secs(1)).unwrap();
        assert!(first.bgra(&bgra, 4, 4));
        let png = b.view().unwrap().thumbnail.unwrap();
        assert!(png.starts_with("iVBORw0KGgo"));
        assert!(!format!("{b:?}").contains(&png));
        let stale = b.begin(now + Duration::from_secs(2)).unwrap();
        b.review(false);
        b.review(true);
        assert!(!stale.bgra(&bgra, 4, 4));
        assert!(b.view().unwrap().thumbnail.is_none());
    }
}
