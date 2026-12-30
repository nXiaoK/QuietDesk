use super::super::codec::{H264Encoder, MediaFoundation};
use super::super::desktop_session::DesktopLease;
use super::window_capture::{SelectedWindow, WindowCapture, WindowFrame};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::host::{FrameSink, FrameSubmission, HostPlatform};
use quietdesk_core::input::InjectOp;
use quietdesk_core::messages::{DesktopWait, StreamSettings, VideoStreamState};
use quietdesk_core::pixel::Nv12Converter;
use quietdesk_core::session_permissions::SessionPermission;
use quietdesk_core::temporary_assistance::AssistScope;
use std::cell::RefCell;
use std::future::{Future, ready};
use std::time::{Duration, Instant};

pub(super) struct WindowHost<'a> {
    target: &'a SelectedWindow,
    desktop: DesktopLease,
    stream: &'a RefCell<Option<WindowStream>>,
}

pub(super) struct WindowStream {
    encoder: H264Encoder,
    _media: MediaFoundation,
    capture: WindowCapture,
    sink: FrameSink,
    output_size: (usize, usize),
    picture: Option<((usize, usize), Nv12Converter)>,
    pixels: Vec<u8>,
    nv12: Vec<u8>,
    paused: bool,
    fresh: bool,
    repeat: u32,
    next_frame: Instant,
    first_frame_deadline: Instant,
    interval: Duration,
}

impl<'a> WindowHost<'a> {
    pub(super) fn new(target: &'a SelectedWindow, desktop: DesktopLease, stream: &'a RefCell<Option<WindowStream>>) -> Self {
        Self { target, desktop, stream }
    }
    fn configure_stream(&mut self, settings: StreamSettings, sink: FrameSink) -> Result<VideoStreamState> {
        let (width, height) = self.display_size()?;
        let (width, height) = settings.dimensions(width, height);
        let mut stream = self.stream.borrow_mut();
        let media = MediaFoundation::start()?;
        let encoder = H264Encoder::new(width, height, settings)?;
        let capture = WindowCapture::open(self.target)?;
        let now = Instant::now();
        *stream = Some(WindowStream {
            encoder,
            _media: media,
            capture,
            sink,
            output_size: (width as usize, height as usize),
            picture: None,
            pixels: Vec::new(),
            nv12: Vec::new(),
            paused: false,
            fresh: true,
            repeat: 0,
            next_frame: now,
            first_frame_deadline: now + Duration::from_secs(5),
            interval: Duration::from_secs_f64(1.0 / settings.frames_per_second as f64),
        });
        Ok(VideoStreamState { settings, width: i64::from(width), height: i64::from(height), canvas_generation: None, canvas_binding: None })
    }
}

impl HostPlatform for WindowHost<'_> {
    fn desktop_status(&self) -> std::result::Result<(), DesktopWait> {
        self.desktop.check()
    }

    fn desktop_interrupted(&self) -> impl Future<Output = DesktopWait> + Send + 'static {
        self.desktop.clone().interrupted()
    }

    fn host_platform(&self) -> Option<&'static str> {
        Some("windows")
    }

    fn display_size(&mut self) -> Result<(u32, u32)> {
        let size = self.target.size()?;
        Ok((size.Width as u32, size.Height as u32))
    }

    fn configure(&mut self, settings: StreamSettings, sink: FrameSink) -> impl Future<Output = Result<VideoStreamState>> + Send {
        ready(self.configure_stream(settings, sink))
    }

    fn request_key_frame(&mut self) -> impl Future<Output = Result<()>> + Send {
        ready(self.stream.borrow_mut().as_mut().map_or(Ok(()), WindowStream::restart))
    }

    fn set_paused(&mut self, paused: bool) -> impl Future<Output = Result<()>> + Send {
        ready(self.stream.borrow_mut().as_mut().map_or(Ok(()), |stream| {
            stream.paused = paused;
            if paused { Ok(()) } else { stream.restart() }
        }))
    }

    fn inject(&mut self, _: &[InjectOp]) -> bool {
        false
    }

    fn clipboard_text(&mut self) -> Option<String> {
        None
    }

    fn set_clipboard_text(&mut self, _: &str) -> Result<()> {
        Err(DeskError::invalid("临时协助无法访问剪贴板"))
    }

    fn stop(&mut self) {
        self.stream.borrow_mut().take();
    }
}

impl WindowStream {
    fn restart(&mut self) -> Result<()> {
        self.fresh = true;
        let pending = self.encoder.pending();
        self.repeat = if self.picture.is_some() { pending + 1 } else { 0 };
        if pending == 0 {
            self.encoder.request_key_frame();
            Ok(())
        } else {
            self.encoder.restart()
        }
    }

    fn tick(&mut self, target: &SelectedWindow, scope: &AssistScope) -> Result<()> {
        let now = Instant::now();
        if self.paused || now < self.next_frame || !self.sink.has_credit() {
            return Ok(());
        }
        self.next_frame = now + self.interval;
        let read = scope.perform(SessionPermission::VIEW, || self.capture.grab(&mut self.pixels)).ok_or_else(|| DeskError::invalid("临时协助授权已结束"))??;
        let changed = match read {
            WindowFrame::Pixels(size) => {
                if self.picture.as_ref().is_none_or(|(previous, _)| *previous != size) {
                    let convert = Nv12Converter::new(size, self.output_size);
                    self.nv12.resize(convert.output_bytes(), 0);
                    self.picture = Some((size, convert));
                    self.restart()?;
                }
                let (_, convert) = self.picture.as_ref().unwrap();
                convert.convert(&self.pixels, size.0 * 4, &mut self.nv12);
                true
            }
            WindowFrame::Resized => {
                self.picture = None;
                self.repeat = 0;
                self.first_frame_deadline = now + Duration::from_secs(5);
                return Ok(());
            }
            WindowFrame::Idle if self.picture.is_none() && now >= self.first_frame_deadline => {
                return Err(DeskError::platform("无法读取所选窗口的画面，协助已结束。"));
            }
            WindowFrame::Idle if self.repeat > 0 => false,
            WindowFrame::Idle => return Ok(()),
        };
        let mut output = Vec::new();
        let started = Instant::now();
        self.encoder.encode(&self.nv12, &mut output)?;
        self.repeat = if changed {
            let opening = if self.fresh && output.is_empty() { 4 } else { 0 };
            self.encoder.pending().max(opening)
        } else {
            self.repeat.saturating_sub(1)
        };
        self.sink.record_encode_time(started.elapsed());
        target.check()?;
        for frame in output {
            if self.fresh && !frame.is_key_frame() {
                continue;
            }
            match self.sink.try_submit(frame) {
                FrameSubmission::Queued => self.fresh = false,
                FrameSubmission::Dropped => {
                    self.restart()?;
                    break;
                }
                FrameSubmission::Closed => return Err(DeskError::platform("协助已结束。")),
            }
        }
        Ok(())
    }

    pub(super) async fn drive(stream: &RefCell<Option<Self>>, target: &SelectedWindow, scope: &AssistScope) -> DeskError {
        let mut cadence = tokio::time::interval(Duration::from_millis(10));
        cadence.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            cadence.tick().await;
            if let Some(stream) = stream.borrow_mut().as_mut()
                && let Err(error) = stream.tick(target, scope)
            {
                return error;
            }
        }
    }
}
