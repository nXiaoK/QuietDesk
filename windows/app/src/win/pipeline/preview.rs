//! Read the already selected session surface only while its local board is in use.
//! Capture never waits for PNG compression, including on noisy 4K desktops.
use super::{CaptureSubscription, Instant, ScreenCapture, Weak};
use quietdesk_desktop_native::session::board::{Board, Exposure};
use std::sync::{
    Arc,
    mpsc::{SyncSender, sync_channel},
};

struct Image {
    width: usize,
    height: usize,
    bgra: Vec<u8>,
}

impl Image {
    fn fit(source: &[u8], width: usize, height: usize) -> Option<Self> {
        if width.min(height) < 2 || width.checked_mul(height)?.checked_mul(4)? != source.len() {
            return None;
        }
        let edge = width.max(height);
        let w = (width.checked_mul(edge.min(384))? / edge).max(2);
        let h = (height.checked_mul(edge.min(384))? / edge).max(2);
        let mut bgra = Vec::with_capacity(w * h * 4);
        for y in 0..h {
            let row = (y * height / h) * width;
            for x in 0..w {
                let offset = (row + x * width / w) * 4;
                bgra.extend_from_slice(&source[offset..offset + 4]);
            }
        }
        Some(Self { width: w, height: h, bgra })
    }
}

pub(super) struct Preview {
    board: Board,
    ready: Arc<dyn Fn() + Send + Sync>,
    worker: Option<SyncSender<(Exposure, Image)>>,
}

impl Preview {
    pub(super) fn new(board: Board, ready: impl Fn() + Send + Sync + 'static) -> Self {
        Self { board, ready: Arc::new(ready), worker: None }
    }

    pub(super) fn sample(&mut self, screen: &mut ScreenCapture, shared: Option<&CaptureSubscription>) {
        let Some(ticket) = self.board.begin(Instant::now()) else { return };
        let (width, height) = (screen.width(), screen.height());
        // A shared subscriber may not be the producer. Do not fall back to its
        // stale private picture if a producer superseded the selected frame.
        let image = if let Some(seen) = shared.and_then(|s| s.seen.as_ref()) {
            Weak::upgrade(seen).and_then(|p| match p.as_ref() {
                super::CapturedPixels::Cpu { bgra, .. } => Image::fit(bgra, width, height),
                super::CapturedPixels::Device(_) => screen.board_pixels().and_then(|pixels| Image::fit(pixels, width, height)),
            })
        } else {
            screen.board_pixels().and_then(|pixels| Image::fit(pixels, width, height))
        };
        if let Some(image) = image {
            self.submit(ticket, image);
        }
    }

    fn submit(&mut self, ticket: Exposure, image: Image) {
        if self.worker.is_none() {
            let ready = self.ready.clone();
            let (sender, rx) = sync_channel::<(Exposure, Image)>(1);
            if std::thread::Builder::new()
                .name("annotation-preview".into())
                .spawn(move || {
                    while let Ok((ticket, image)) = rx.recv() {
                        if ticket.bgra(&image.bgra, image.width, image.height) {
                            ready();
                        }
                    }
                })
                .is_err()
            {
                return;
            }
            self.worker = Some(sender);
        }
        if let Some(sender) = &self.worker {
            let _ = sender.try_send((ticket, image));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::{
        media::MediaStreamId,
        messages::{StreamSettings, VideoStreamState},
        session_permissions::{SessionPermission as Grant, SessionPermissionBinding, SessionPermissionGate},
    };
    use std::time::Duration;
    use uuid::Uuid;

    #[test]
    fn board_uses_a_bounded_copy_of_current_bgra_rows() {
        assert!(Image::fit(&[], usize::MAX, 2).is_none());
        assert!(Image::fit(&[0; 8], 2, 2).is_none());
        let mut pixels = [3, 77, 15, 255].repeat(1280 * 720);
        pixels[4 * 360 * 1280..4 * 360 * 1280 + 4].copy_from_slice(&[9, 8, 7, 255]);
        let reduced = Image::fit(&pixels, 1280, 720).unwrap();
        assert_eq!((reduced.width, reduced.height), (384, 216));
        assert_eq!(&reduced.bgra[4 * 108 * 384..4 * 108 * 384 + 4], &[9, 8, 7, 255]);
        assert_eq!(Image::fit(&pixels, 720, 1280).unwrap().width, 216);
    }

    #[test]
    fn review_only_publishes_the_selected_visitors_live_frames() {
        let id = Uuid::new_v4();
        let gate = SessionPermissionGate::new(
            SessionPermissionBinding { session_id: id, actor_id: "peer".into(), target_id: "host".into() },
            Grant::VIEW | Grant::ANNOTATE,
            None,
        );
        let board = Board::default();
        let other = Board::default();
        let (tx, rx) = sync_channel(4);
        let mut preview = Preview::new(board.clone(), move || {
            let _ = tx.try_send(());
        });
        let stream = VideoStreamState {
            width: 640,
            height: 360,
            settings: StreamSettings::new(1280, 30, 3),
            canvas_generation: std::num::NonZeroU32::new(1),
            canvas_binding: Some(MediaStreamId { session_id: id, transport_epoch: 1, codec_epoch: 1 }),
        };
        for b in [&board, &other] {
            b.permissions(Some(gate.snapshot()));
            b.bind(Some(stream));
        }
        let now = Instant::now();
        board.review(true);
        assert!(other.begin(now).is_none());
        let image = || Image::fit(&[3, 77, 15, 255].repeat(640 * 360), 640, 360).unwrap();
        preview.submit(board.begin(now).unwrap(), image());
        rx.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(board.view().unwrap().thumbnail.unwrap().starts_with("iVBORw0KGgo"));
        let old = board.begin(now + Duration::from_secs(1)).unwrap();
        board.review(false);
        other.review(true);
        preview.submit(old, image());
        drop(preview);
        assert!(matches!(rx.recv_timeout(Duration::from_secs(5)), Err(std::sync::mpsc::RecvTimeoutError::Disconnected)));
        assert!(board.view().is_none() && other.view().unwrap().thumbnail.is_none());
    }
}
