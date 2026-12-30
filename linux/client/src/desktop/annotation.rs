use super::*;
use quietdesk_core::{
    collaboration::{Point, Surface, SurfaceAction, SurfaceUpdate},
    media::MediaStreamId,
    session_permissions::SessionPermission as Grant,
    session_tools::SessionToolEvent,
    viewer::ViewerEvent,
};
#[derive(Clone, Copy)]
#[repr(C)]
pub(super) struct Dot {
    pub x: u16,
    pub y: u16,
    pub local: u16,
}

#[derive(Default)]
pub(super) struct Board {
    pub marking: bool,
    pub dots: Arc<Vec<Dot>>,
    supported: bool,
    independent: bool,
    binding: Option<(u32, MediaStreamId)>,
    generation: u64,
    down: bool,
    last: Option<Instant>,
    sequence: u64,
}
impl Board {
    pub fn independent_layers(&mut self) {
        self.independent = true
    }
    pub fn can_clear(&self) -> bool {
        self.dots.iter().any(|d| !self.independent || d.local == 1)
    }
    pub fn stop(&mut self) {
        self.down = false;
        self.marking = false;
        self.last = None
    }
    fn reset(&mut self) {
        self.stop();
        self.dots = Default::default()
    }
    pub fn observe(&mut self, event: &ViewerEvent) {
        if let ViewerEvent::Connected { host_platform, .. } = event {
            // Mac and Linux have independent drawing layers. Legacy Windows hosts echo marks.
            self.independent = matches!(host_platform.as_deref(), Some("macos" | "linux"));
        }
        match event {
            ViewerEvent::Connected { stream, .. } | ViewerEvent::Stream { stream, .. } => {
                let next = stream
                    .canvas_generation
                    .zip(stream.canvas_binding)
                    .map(|(canvas, id)| (canvas.get(), id));
                if self.binding != next {
                    self.reset();
                    self.binding = next;
                }
            }
            ViewerEvent::Tool(SessionToolEvent::Permissions {
                annotation,
                snapshot,
                ..
            }) => {
                self.supported = *annotation
                    && snapshot
                        .permissions()
                        .contains(Grant::VIEW | Grant::ANNOTATE);
                if !self.supported {
                    self.reset()
                }
            }
            ViewerEvent::Displays {
                pending, revision, ..
            } => {
                if pending.is_some() {
                    self.stop()
                }
                if *revision != self.generation {
                    self.generation = *revision;
                    self.reset()
                }
            }
            ViewerEvent::Paused { paused: true, .. } => self.stop(),
            ViewerEvent::Annotation {
                stream,
                generation,
                points,
            } if self.supported && self.binding == Some((*generation, *stream)) => match points {
                Some(points)
                    if self.dots.iter().filter(|d| d.local == 0).count() + points.len() <= 4096 =>
                {
                    Arc::make_mut(&mut self.dots).extend(points.iter().map(|p| Dot {
                        x: p.x,
                        y: p.y,
                        local: 0,
                    }));
                }
                None => Arc::make_mut(&mut self.dots).retain(|d| d.local == 1),
                _ => {}
            },
            _ => {}
        }
    }
}
impl View {
    pub(super) fn can_mark(&self) -> bool {
        self.desktop_target()
            && !self.controls.paused
            && self.controls.pending.is_none()
            && self.board.supported
            && self
                .board
                .binding
                .is_some_and(|(_, s)| self.frame.as_ref().and_then(|f| f.stream) == Some(s))
    }
    pub(super) fn mark(
        &mut self,
        stream: Option<MediaStreamId>,
        event: Option<&Event>,
    ) -> Option<ViewerCommand> {
        let (canvas, id) = self.board.binding?;
        if !self.can_mark() || Some(id) != stream {
            return None;
        }
        let (action, points) = if let Some(input) = event {
            if !self.board.marking {
                return None;
            }
            if input.kind == 5 && input.code == 0 {
                self.board.down = input.down != 0 && input.inside != 0;
            }
            if !self.board.down
                || input.inside == 0
                || !(input.kind == 4 || input.kind == 5 && input.code == 0)
            {
                return None;
            }
            if self
                .board
                .last
                .is_some_and(|time| time.elapsed() < Duration::from_millis(18))
            {
                return None;
            }
            let coordinate = |v: f64| (v.clamp(0., 1.) * 10_000.).round() as u16;
            let point = Point {
                id: 0,
                x: coordinate(input.nx),
                y: coordinate(input.ny),
                pressure: None,
                tilt_x: None,
                tilt_y: None,
            };
            self.board.last = Some(Instant::now());
            (SurfaceAction::Points, vec![point])
        } else {
            (SurfaceAction::Clear, vec![])
        };
        let revision = self.access.snapshot?.revision;
        self.board.sequence = self.board.sequence.checked_add(1)?;
        if self.board.independent {
            let dots = Arc::make_mut(&mut self.board.dots);
            if action == SurfaceAction::Clear {
                dots.retain(|d| d.local == 0)
            } else if dots.iter().filter(|d| d.local == 1).count() < 4096 {
                dots.extend(points.iter().map(|p| Dot {
                    x: p.x,
                    y: p.y,
                    local: 1,
                }));
            } else {
                return None;
            }
        }
        Some(ViewerCommand::Surface(
            Surface::Annotation,
            SurfaceUpdate {
                canvas,
                revision,
                sequence: self.board.sequence,
                action,
                points,
            },
            id,
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::share::attended::{Attended, Phase, annotation_fixture};
    use quietdesk_workspace_protocol::{
        Stroke,
        rpc::{self, HostGrant, Operation},
    };
    use tokio::time::{sleep, timeout};
    async fn wait(condition: impl Fn() -> bool, what: &str) {
        timeout(Duration::from_secs(6), async {
            while !condition() {
                sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .unwrap_or_else(|_| panic!("timed out waiting for {what}"));
    }

    #[tokio::test]
    #[ignore = "requires a disposable Xvfb screen for the Linux native host and decoder"]
    async fn isolated_live_annotation_board() {
        assert_eq!(
            std::env::var("QUIETDESK_ISOLATED_X11_CHECK").as_deref(),
            Ok("1")
        );
        let addr = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap();
        let ui = Attended::new(addr, false, true);
        let view = Arc::new(Mutex::new(View::new(0, String::new())));
        let (tx, rx) = mpsc::unbounded_channel();
        let host = annotation_fixture(&ui, addr);
        let viewer = async {
            wait(|| ui.read().key.is_some(), "host key").await;
            let key = ui.read().key.clone().unwrap();
            let target = Destination::paired("127.0.0.1", addr.port(), key).unwrap();
            session(target, &view, tx.clone(), rx, None, None, None)
                .await
                .unwrap();
        };
        let exercise = async {
            wait(|| ui.read().prompt.is_some(), "host prompt").await;
            let id = ui.read().prompt.as_ref().unwrap().id.clone();
            assert!(ui.answer(rpc::VisitAnswer {
                id: id.clone(),
                choice: rpc::PromptChoice::View
            }));
            wait(|| ui.read().offers_tools(), "negotiated tools").await;
            let open = || {
                ui.change_tools(Operation::ChangeViewer(rpc::ViewerChange {
                    id: id.clone(),
                    step: rpc::ViewerStep::Tools,
                    expected_owner: None,
                }))
            };
            let panel = || ui.read().tool_panel(true).unwrap();
            let allow = |enabled: bool| {
                ui.change_tools(Operation::ChangeGrant(rpc::HostGrantRequest {
                    key: panel().key,
                    grant: HostGrant::Annotation,
                    enabled,
                }))
            };
            assert!(open() && panel().drawing.is_none());
            assert!(allow(true));
            wait(|| view.lock().unwrap().frame.is_some(), "desktop picture").await;
            wait(|| view.lock().unwrap().can_mark(), "negotiated canvas").await;
            wait(
                || panel().drawing.is_some_and(|b| b.thumbnail.is_some()),
                "real thumbnail",
            )
            .await;
            let board = panel().drawing.unwrap();
            let image = board.thumbnail.unwrap();
            let raw = quietdesk_core::update::decode_base64_strict(&image).unwrap();
            assert!(
                raw.starts_with(&[255, 216, 255])
                    && raw.len() <= 128 * 1024
                    && board.width > 0
                    && board.height > 0
            );
            let stroke = || Stroke {
                token: board.token.clone().unwrap(),
                x: 2300,
                y: 4100,
                start: true,
            };
            assert!(ui.draw(stroke()));
            wait(
                || !view.lock().unwrap().board.dots.is_empty(),
                "host mark in viewer",
            )
            .await;
            {
                let mut v = view.lock().unwrap();
                assert!(!v.can_control);
                assert_eq!(v.board.dots[0].x, 2300);
                v.board.marking = true;
                let stream = v.frame.as_ref().unwrap().stream;
                let mut event: Event = unsafe { std::mem::zeroed() };
                event.kind = 5;
                event.down = 1;
                event.inside = 1;
                event.nx = 0.46;
                event.ny = 0.88;
                let result = v.mark(stream, Some(&event)).unwrap();
                tx.send(result.into()).unwrap();
            }
            wait(
                || panel().drawing.is_some_and(|v| !v.remote.is_empty()),
                "returned viewer mark",
            )
            .await;
            let after = panel().drawing.unwrap();
            assert_eq!(after.remote[0][0].x, 4600);
            assert_eq!(after.local[0][0].y, 4100);
            {
                let v = view.lock().unwrap();
                assert!(v.board.independent);
                assert_eq!(v.board.dots.len(), 2);
                assert_eq!(v.board.dots[1].x, 4600);
            }
            ui.close_tools();
            assert!(!ui.draw(stroke()) && ui.read().tool_panel(true).is_none());
            assert!(open());
            wait(
                || panel().drawing.is_some_and(|b| b.thumbnail.is_some()),
                "renewed preview",
            )
            .await;
            assert!(!ui.draw(stroke()));
            assert!(allow(false));
            wait(|| !view.lock().unwrap().can_mark(), "revocation").await;
            assert!(panel().drawing.is_none() && view.lock().unwrap().board.dots.is_empty());
            tx.send(ViewerCommand::Disconnect.into()).unwrap();
            wait(|| ui.read().phase == Phase::Listening, "end").await;
            ui.stop();
        };
        let (result, (), ()) = timeout(Duration::from_secs(32), async {
            tokio::join!(host, viewer, exercise)
        })
        .await
        .unwrap();
        result.unwrap();
    }
}
