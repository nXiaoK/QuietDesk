//! View-only tiles share no desktop control object. Each tile keeps at most
//! one bounded preview and owns the only receiving end of its cancellation signal.
use quietdesk_core::error::{DeskError, Result as NativeResult};
use quietdesk_core::relay::base64_encode;
use quietdesk_core::screen_wall::{MAX_DEVICES, SETTINGS, Viewer};
use quietdesk_core::video::VideoPacket;
use quietdesk_workspace_protocol::rpc::*;
use std::time::{Duration, Instant};
use tokio::sync::watch;
use uuid::Uuid;

enum Preview {
    Waiting,
    Frame {
        name: String,
        image: String,
        at: Instant,
    },
    Ended(String),
}

pub struct Output(watch::Sender<Preview>);

impl Output {
    /// Runs on the platform's decoder thread. Losing focus, removing a tile or
    /// replacing a scope drops its receiver and cancels even a pending handshake.
    pub async fn run(&self, work: impl Future<Output = NativeResult<()>>, english: bool) {
        let end = tokio::select! {
            biased;
            () = self.0.closed() => return,
            result = work => result.err().map(|error|error.to_string()).unwrap_or_else(||if english{"Viewing ended".into()} else {"观看已结束".into()}),
        };
        self.0.send_replace(Preview::Ended(end));
    }

    pub async fn stream(
        &self,
        mut viewer: Viewer,
        mut decode: impl FnMut(VideoPacket) -> NativeResult<Option<String>>,
    ) -> NativeResult<()> {
        let mut decoded = false;
        let start = Instant::now();
        loop {
            let packet = if decoded {
                viewer.next_frame().await?
            } else {
                tokio::time::timeout_at(
                    (start + Duration::from_secs(12)).into(),
                    viewer.next_frame(),
                )
                .await
                .map_err(|_| DeskError::invalid("未能解码首帧"))??
            };
            if let Some(image) = decode(packet)? {
                if image.is_empty() || image.len() > 174_764 {
                    return Err(DeskError::invalid("屏幕墙缩略图过大"));
                }
                decoded = true;
                self.0.send_replace(Preview::Frame {
                    name: viewer.name.clone(),
                    image,
                    at: Instant::now(),
                });
            } else if !decoded && start.elapsed() > Duration::from_secs(12) {
                return Err(DeskError::invalid("未能解码首帧"));
            }
            viewer.acknowledge().await?;
        }
    }
}

/// Both native decoders produce tightly packed 32-bit pixels. Compress locally,
/// downsampling only when a noisy image would exceed the per-tile IPC budget.
pub fn png_preview(pixels: &[u8], width: usize, height: usize, bgra: bool) -> NativeResult<String> {
    let invalid = || DeskError::invalid("屏幕墙画面尺寸或编码无效");
    let limit = SETTINGS.longest_edge as usize;
    if !(2..=limit).contains(&width)
        || !(2..=limit).contains(&height)
        || width * height * 4 != pixels.len()
    {
        return Err(invalid());
    }
    for divisor in [1, 2, 3] {
        let (w, h) = ((width / divisor).max(1), (height / divisor).max(1));
        let mut rgb = Vec::with_capacity(w * h * 3);
        for y in 0..h {
            for x in 0..w {
                let start = (y * height / h * width + x * width / w) * 4;
                let p = &pixels[start..start + 3];
                if bgra {
                    rgb.extend_from_slice(&[p[2], p[1], p[0]]);
                } else {
                    rgb.extend_from_slice(p);
                }
            }
        }
        let mut out = Vec::new();
        let mut encoder = png::Encoder::new(&mut out, w as u32, h as u32);
        encoder.set_color(png::ColorType::Rgb);
        encoder.set_compression(png::Compression::Fast);
        let mut writer = encoder.write_header().map_err(|_| invalid())?;
        writer.write_image_data(&rgb).map_err(|_| invalid())?;
        writer.finish().map_err(|_| invalid())?;
        if out.len() <= 128 * 1024 {
            return Ok(base64_encode(&out));
        }
    }
    Err(invalid())
}

struct Tile {
    id: String,
    peer: String,
    name: String,
    receiver: Option<watch::Receiver<Preview>>,
}
impl Tile {
    fn active(&self) -> bool {
        self.receiver.as_ref().is_some_and(|rx| {
            !matches!(*rx.borrow(), Preview::Ended(_)) && rx.has_changed().is_ok()
        })
    }
    fn stop(&mut self) {
        self.receiver = None;
    }
    fn start(&mut self) -> Output {
        let (sender, receiver) = watch::channel(Preview::Waiting);
        self.receiver = Some(receiver);
        Output(sender)
    }

    fn projection(&self, enabled: bool, english: bool) -> WallTile {
        let mut value = WallTile {
            id: self.id.clone(),
            name: self.name.clone(),
            active: self.active(),
            image: None,
            last_frame: None,
            control: enabled,
            retry: false,
            status: if english {
                "Paused · fresh approval required"
            } else {
                "已暂停 · 需重新授权"
            }
            .into(),
        };
        value.retry = !value.active && enabled;
        if let Some(receiver) = &self.receiver {
            match &*receiver.borrow() {
                Preview::Waiting if value.active => {
                    value.status = if english {
                        "Waiting for approval"
                    } else {
                        "等待对方同意观看"
                    }
                    .into()
                }
                Preview::Frame { name, image, at } if value.active && enabled => {
                    value.name = name.clone();
                    value.image = Some(image.clone());
                    value.status = match (english, at.elapsed() >= Duration::from_secs(5)) {
                        (true, true) => "Image stale",
                        (true, false) => "Online · View only",
                        (false, true) => "画面未更新",
                        (false, false) => "在线 · 仅观看",
                    }
                    .into();
                }
                Preview::Ended(reason) => value.status = reason.clone(),
                _ => {}
            }
        }
        value
    }
}

#[derive(Default)]
pub struct Grid {
    rows: Vec<Tile>,
}

pub enum Effect {
    None,
    Start(String, Output),
    Control(String),
}

impl Grid {
    pub fn pause(&mut self) {
        for tile in &mut self.rows {
            tile.stop();
        }
    }

    pub fn view(
        &mut self,
        mut devices: Vec<WallDevice>,
        focused: bool,
        english: bool,
    ) -> WallState {
        self.rows
            .retain(|row| devices.iter().any(|d| d.id == row.peer));
        let tiles = self
            .rows
            .iter_mut()
            .map(|row| {
                let peer = devices
                    .iter_mut()
                    .find(|d| d.id == row.peer)
                    .expect("retained live peer");
                peer.watching = true;
                let enabled = focused && peer.enabled;
                if !enabled {
                    row.stop();
                }
                row.projection(enabled, english)
            })
            .collect();
        for d in &mut devices {
            d.enabled &= focused && !d.watching && self.rows.len() < MAX_DEVICES;
        }
        WallState {
            limit: MAX_DEVICES,
            edge: SETTINGS.longest_edge as usize,
            fps: SETTINGS.frames_per_second as usize,
            focused,
            devices,
            tiles,
            error: None,
        }
    }

    pub fn apply(
        &mut self,
        input: WallRequest,
        devices: &[WallDevice],
        focused: bool,
    ) -> Result<Effect, Failure> {
        use WallStep::*;
        if input.step == Pause {
            self.pause();
            return Ok(Effect::None);
        }
        let id = input.id.ok_or("stale")?;
        if input.step == Add {
            let peer = devices
                .iter()
                .find(|p| p.id == id && p.enabled)
                .ok_or("stale")?;
            if !focused
                || self.rows.len() >= MAX_DEVICES
                || self.rows.iter().any(|row| row.peer == id)
            {
                return Err("stale".into());
            }
            let mut tile = Tile {
                id: Uuid::new_v4().to_string(),
                peer: id.clone(),
                name: peer.name.clone(),
                receiver: None,
            };
            let tx = tile.start();
            self.rows.push(tile);
            return Ok(Effect::Start(id, tx));
        }
        let index = self
            .rows
            .iter()
            .position(|row| row.id == id)
            .ok_or("stale")?;
        if input.step == Remove {
            self.rows.remove(index);
            return Ok(Effect::None);
        }
        let tile = &mut self.rows[index];
        if !focused || !devices.iter().any(|d| d.id == tile.peer && d.enabled) {
            return Err("stale".into());
        }
        match input.step {
            Retry if !tile.active() => Ok(Effect::Start(tile.peer.clone(), tile.start())),
            Control => {
                tile.stop();
                Ok(Effect::Control(tile.peer.clone()))
            }
            _ => Err("stale".into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn device(id: usize) -> WallDevice {
        WallDevice {
            id: id.to_string(),
            name: "Fixture".into(),
            platform: "macOS".into(),
            nid: "example".into(),
            enabled: true,
            watching: false,
        }
    }
    fn request(step: WallStep, id: &str) -> WallRequest {
        WallRequest {
            step,
            id: Some(id.into()),
        }
    }

    #[tokio::test]
    async fn pause_and_control_dispose_the_stream_before_returning() {
        use WallStep::*;
        let devices = vec![device(1)];
        let mut grid = Grid::default();
        assert!(grid.apply(request(Add, "1"), &devices, false).is_err());
        let Ok(Effect::Start(_, output)) = grid.apply(request(Add, "1"), &devices, true) else {
            panic!()
        };
        output.0.send_replace(Preview::Frame {
            name: "view".into(),
            image: "test".into(),
            at: Instant::now(),
        });
        let live = grid.view(devices.clone(), true, false);
        assert!(live.tiles[0].image.is_some() && live.devices[0].watching);
        assert!(grid.apply(request(Add, "1"), &devices, true).is_err());
        let before = &live.tiles[0].id;
        assert!(grid.apply(request(Retry, before), &devices, true).is_err());
        assert!(
            grid.view(devices.clone(), false, false).tiles[0]
                .image
                .is_none()
        );
        assert!(output.0.is_closed());
        tokio::time::timeout(
            Duration::from_secs(1),
            output.run(std::future::pending(), true),
        )
        .await
        .unwrap();
        let Ok(Effect::Start(_, output)) = grid.apply(request(Retry, before), &devices, true)
        else {
            panic!()
        };
        assert!(
            matches!(grid.apply(request(Control,before),&devices,true), Ok(Effect::Control(id)) if id=="1")
        );
        assert!(output.0.is_closed());
        assert!(grid.view(vec![], true, false).tiles.is_empty());
    }

    #[test]
    fn tile_cap_and_image_budgets() {
        let devices = (0..=MAX_DEVICES).map(device).collect::<Vec<_>>();
        let mut grid = Grid::default();
        for peer in &devices[..MAX_DEVICES] {
            assert!(
                grid.apply(request(WallStep::Add, &peer.id), &devices, true)
                    .is_ok()
            );
        }
        assert!(
            grid.apply(
                request(WallStep::Add, &MAX_DEVICES.to_string()),
                &devices,
                true
            )
            .is_err()
        );
        assert!(png_preview(&[0; 16], usize::MAX, 2, true).is_err());
        let pixels = (0..480 * 480 * 4)
            .scan(7u32, |seed, _| {
                *seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                Some((*seed >> 24) as u8)
            })
            .collect::<Vec<_>>();
        let encoded = png_preview(&pixels, 480, 480, false).unwrap();
        assert!(encoded.starts_with("iVBOR") && encoded.len() <= 174_764);
        assert_eq!(
            png_preview(&[11, 7, 3, 255].repeat(4), 2, 2, true).unwrap(),
            png_preview(&[3, 7, 11, 255].repeat(4), 2, 2, false).unwrap()
        );
    }
}
