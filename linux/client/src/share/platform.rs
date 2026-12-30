use super::native::*;
use crate::session_microphone::{self, Microphone};
use quietdesk_core::{
    DeskError,
    display::{DisplaySwitch, HostDisplays, RemoteDisplayInfo},
    host::{FrameSink, FrameSubmission, HostPlatform},
    input::{InjectOp, MouseButton},
    keymap::{PcKey, pc},
    messages::{DesktopWait, StreamSettings, VideoStreamState},
    video::H264FrameAssembler,
};
use std::{
    collections::BTreeSet,
    ffi::{CStr, CString, c_void},
    num::NonZeroU32,
    ptr::{self, NonNull},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::{sync::watch, task::JoinHandle};

type Result<T> = std::result::Result<T, DeskError>;
const DISPLAY_ID: u32 = 1;
const KEY_PRESS: u8 = 2;
const BUTTON_PRESS: u8 = 4;
const MOTION_NOTIFY: u8 = 6;

pub struct Screen(NonNull<c_void>);

// An XCB connection can be moved between threads. This handle has one owner.
unsafe impl Send for Screen {}

impl Screen {
    pub fn open() -> Result<Self> {
        NonNull::new(unsafe { qd_screen_open() })
            .map(Self)
            .ok_or_else(|| DeskError::platform("No supported X11 display is available"))
    }

    fn size(&self) -> u32 {
        unsafe { qd_screen_size(self.0.as_ptr()) }
    }

    pub fn supports_control(&self) -> bool {
        unsafe { qd_screen_control(self.0.as_ptr()) != 0 }
    }

    fn send(&self, kind: u8, detail: u8, x: i16, y: i16) -> bool {
        unsafe { qd_screen_input(self.0.as_ptr(), kind, detail, x, y) != 0 }
    }
}

impl Drop for Screen {
    fn drop(&mut self) {
        unsafe { qd_screen_free(self.0.as_ptr()) }
    }
}

pub struct Portal(NonNull<c_void>, AtomicBool);

// The GTK thread owns D-Bus and pipeline lifecycle. The capture worker only
// pulls from the appsink, which supports cross-thread pulls. The main Arc
// outlives the capture worker and the pipeline is immutable after creation.
unsafe impl Send for Portal {}
unsafe impl Sync for Portal {}

impl Portal {
    pub fn open() -> Self {
        Self(
            NonNull::new(unsafe { qd_portal_open() }).expect("GLib allocation"),
            AtomicBool::new(false),
        )
    }

    pub fn status(&self) -> Option<&'static str> {
        if self.1.load(Ordering::Acquire) {
            return Some("The PipeWire capture format changed or encoding failed");
        }
        let message = unsafe { qd_portal_poll(self.0.as_ptr()) };
        if message.is_null() {
            None
        } else {
            // The portal adapter returns only static error strings.
            Some(
                unsafe { CStr::from_ptr(message) }
                    .to_str()
                    .expect("portal error text"),
            )
        }
    }

    pub fn supports_control(&self) -> bool {
        unsafe { qd_portal_control(self.0.as_ptr()) != 0 }
    }

    pub fn input_enabled(&self) -> bool {
        unsafe { qd_portal_input_enabled(self.0.as_ptr()) != 0 }
    }

    pub fn start(&self, control: bool) {
        unsafe { qd_portal_start(self.0.as_ptr(), i32::from(control)) }
    }

    pub fn cancel(&self) {
        unsafe { qd_portal_cancel(self.0.as_ptr()) }
    }
}

impl Drop for Portal {
    fn drop(&mut self) {
        unsafe { qd_portal_free(self.0.as_ptr()) }
    }
}

pub enum Source {
    X11(Screen),
    Wayland(Arc<Portal>),
}

impl Source {
    pub fn size(&self) -> Result<u32> {
        let size = match self {
            Self::X11(screen) => screen.size(),
            Self::Wayland(portal) => unsafe { qd_portal_size(portal.0.as_ptr()) },
        };
        let (width, height) = dimensions(size);
        if width < 2
            || height < 2
            || width > 8192
            || height > 8192
            || (width as usize) * (height as usize) > StreamSettings::MAXIMUM_PIXELS
        {
            return Err(DeskError::platform(
                "No supported capture size is available",
            ));
        }
        Ok(size)
    }

    fn send(&self, kind: u8, detail: u8, x: f64, y: f64, canvas: (u32, u32)) -> bool {
        match self {
            Self::X11(screen) => screen.send(
                kind,
                detail,
                (x * f64::from(canvas.0.saturating_sub(1))).round() as i16,
                (y * f64::from(canvas.1.saturating_sub(1))).round() as i16,
            ),
            Self::Wayland(portal) => unsafe {
                qd_portal_input(portal.0.as_ptr(), kind, detail, x, y) != 0
            },
        }
    }

    pub fn name(&self) -> &'static str {
        match self {
            Self::X11(_) => "X11 desktop",
            Self::Wayland(_) => "Wayland portal source",
        }
    }
}

fn dimensions(size: u32) -> (u32, u32) {
    (size >> 16, size & 0xffff)
}

struct Encoder(NonNull<c_void>);

impl Drop for Encoder {
    fn drop(&mut self) {
        unsafe { qd_encoder_free(self.0.as_ptr()) }
    }
}

#[derive(Default)]
struct CaptureSignals {
    stop: AtomicBool,
    key: AtomicBool,
    paused: AtomicBool,
}

struct Capture {
    signals: Arc<CaptureSignals>,
    task: JoinHandle<()>,
}

impl Drop for Capture {
    fn drop(&mut self) {
        self.signals.stop.store(true, Ordering::Release);
    }
}

pub struct Platform {
    pub(super) attended: Option<super::attended::tools::Local>,
    source: Source,
    desktop: watch::Receiver<Option<DesktopWait>>,
    input_allowed: Arc<AtomicBool>,
    pressed: BTreeSet<(u8, u8)>,
    wheel: (i32, i32),
    capture: Option<Capture>,
    canvas: Option<u32>,
    generation: u32,
    paused: bool,
    pub(super) microphone: Option<Microphone>,
    /// The unattended service has no GTK thread to reach the clipboard through.
    pub(super) clipboard: bool,
}

const IDLE_INTERVAL: Duration = Duration::from_millis(66);

impl Platform {
    pub fn new(
        source: Source,
        desktop: watch::Receiver<Option<DesktopWait>>,
        input_allowed: Arc<AtomicBool>,
    ) -> Self {
        Self {
            source,
            attended: None,
            desktop,
            input_allowed,
            pressed: BTreeSet::new(),
            wheel: (0, 0),
            capture: None,
            canvas: None,
            generation: 0,
            paused: false,
            microphone: None,
            clipboard: true,
        }
    }

    /// Text clipboard access follows the keyboard and mouse permission of an X11 session. The
    /// workspace owns the GTK main context on the thread that also runs the host session.
    fn shares_clipboard(&self) -> bool {
        self.clipboard
            && matches!(self.source, Source::X11(_))
            && self.input_allowed.load(Ordering::Acquire)
    }

    fn press(&mut self, kind: u8, detail: u8, down: bool) -> bool {
        let key = (kind, detail);
        if !down && !self.pressed.contains(&key) {
            return true;
        }
        if !self
            .source
            .send(kind + u8::from(!down), detail, 0.0, 0.0, (0, 0))
        {
            return false;
        }
        if down {
            self.pressed.insert(key);
        } else {
            self.pressed.remove(&key);
        }
        true
    }

    fn scroll(&mut self, vertical: i32, horizontal: i32) -> bool {
        let vertical = vertical.clamp(-1200, 1200) + self.wheel.0;
        let horizontal = horizontal.clamp(-1200, 1200) + self.wheel.1;
        self.wheel = (vertical % 120, horizontal % 120);
        [(vertical, 4, 5), (horizontal, 7, 6)]
            .into_iter()
            .all(|(units, up, down)| {
                let button = if units >= 0 { up } else { down };
                (0..(units / 120).abs()).all(|_| {
                    self.press(BUTTON_PRESS, button, true)
                        && self.press(BUTTON_PRESS, button, false)
                })
            })
    }
}

fn keycode(key: PcKey) -> Option<u8> {
    // Xorg's evdev layout uses the Linux input key code plus eight.
    let evdev = match key {
        PcKey::Scan {
            code,
            extended: false,
        } => code,
        PcKey::Scan {
            code,
            extended: true,
        } => match code {
            0x1c => 96,
            0x1d => 97,
            0x20 => 113,
            0x2e => 114,
            0x30 => 115,
            0x35 => 98,
            0x38 => 100,
            0x45 => 69,
            0x47 => 102,
            0x48 => 103,
            0x49 => 104,
            0x4b => 105,
            0x4d => 106,
            0x4f => 107,
            0x50 => 108,
            0x51 => 109,
            0x52 => 110,
            0x53 => 111,
            0x5b => 125,
            0x5c => 126,
            0x5d => 127,
            _ => return None,
        },
        PcKey::Virtual(pc::VK_PAUSE) => 119,
        PcKey::Virtual(pc::VK_SNAPSHOT) => 99,
        _ => return None,
    };
    u8::try_from(evdev + 8).ok()
}

impl HostPlatform for Platform {
    fn draws_annotations(&self, _: &quietdesk_core::capabilities::SessionCapabilities) -> bool {
        self.attended.is_some()
    }
    fn annotation_canvas(&mut self, canvas: Option<VideoStreamState>) {
        if let Some(local) = &self.attended {
            local.board.bind(canvas)
        }
    }
    fn annotation(&mut self, points: Option<&[quietdesk_core::collaboration::Point]>) {
        if let Some(local) = &self.attended {
            local.board.received(points)
        }
    }
    fn session_tool_binding(&self) -> Option<(String, String)> {
        self.attended
            .as_ref()
            .map(|v| (v.visitor.clone(), "linux-host".into()))
    }

    fn system_summary(&mut self) -> quietdesk_core::session_system_summary::SessionSummaryOutcome {
        use quietdesk_core::session_system_summary::{SessionSummaryFailure, SessionSystemSummary};
        if self.attended.is_none() {
            return Err(SessionSummaryFailure::Denied);
        }
        let memory_mib = std::fs::read_to_string("/proc/meminfo")
            .ok()
            .and_then(|data| {
                let amount = data
                    .lines()
                    .find_map(|line| line.strip_prefix("MemTotal:"))?;
                let mut fields = amount.split_whitespace();
                let kib = fields.next()?.parse::<u64>().ok()?;
                (fields.next() == Some("kB"))
                    .then_some(kib / 1024)
                    .filter(|n| *n > 0)?
                    .try_into()
                    .ok()
            });
        Ok(SessionSystemSummary {
            os_version: Some("Linux".into()),
            architecture: Some(std::env::consts::ARCH.into()),
            hardware_model: None,
            logical_processors: std::thread::available_parallelism()
                .ok()
                .and_then(|v| v.get().try_into().ok()),
            memory_mib,
        })
    }
    fn recording_accepts_remote_audio(&self) -> bool {
        false
    }
    fn session_capabilities(&self) -> &[quietdesk_core::capabilities::SessionCapability] {
        if self.attended.is_some() {
            use quietdesk_core::capabilities::SessionCapability::*;
            const FEATURES: &[quietdesk_core::capabilities::SessionCapability] = &[
                SessionMicrophone,
                SessionPermissions,
                Annotation,
                TextChat,
                SystemSummary,
                QualityPreset,
                RecordingConsent,
            ];
            return &FEATURES[usize::from(self.microphone.is_none())..];
        }
        if self.microphone.is_some() {
            session_microphone::CAPABILITIES
        } else {
            &[]
        }
    }

    fn session_microphone(&mut self, peer: &quietdesk_core::peer::PeerHandle, body: Option<&[u8]>) {
        if let Some(microphone) = &mut self.microphone {
            microphone.update(peer, body);
        }
    }

    fn host_platform(&self) -> Option<&'static str> {
        Some("linux")
    }

    fn desktop_status(&self) -> std::result::Result<(), DesktopWait> {
        self.desktop.borrow().map_or(Ok(()), Err)
    }

    fn desktop_interrupted(&self) -> impl Future<Output = DesktopWait> + Send + 'static {
        let mut desktop = self.desktop.clone();
        async move {
            match desktop.wait_for(Option::is_some).await {
                Ok(reason) => reason.unwrap_or(DesktopWait::Unavailable),
                Err(_) => DesktopWait::Unavailable,
            }
        }
    }

    fn uses_stream_canvas(&self) -> bool {
        true
    }

    fn canvas_available(&self) -> bool {
        self.source.size().ok() == self.canvas
    }

    fn display_size(&mut self) -> Result<(u32, u32)> {
        self.source.size().map(dimensions)
    }

    fn displays(&mut self) -> impl Future<Output = Result<Option<HostDisplays>>> + Send + 'static {
        std::future::ready(self.source.size().map(|size| {
            let (width, height) = dimensions(size);
            Some(HostDisplays {
                displays: vec![RemoteDisplayInfo::new(
                    DISPLAY_ID,
                    self.source.name(),
                    width,
                    height,
                    true,
                )],
                selected_display_id: DISPLAY_ID,
                needs_restart: self.canvas.is_some_and(|canvas| canvas != size),
            })
        }))
    }

    async fn switch_display(
        &mut self,
        _id: u32,
        settings: StreamSettings,
        frames: FrameSink,
    ) -> Result<DisplaySwitch> {
        self.configure(settings, frames)
            .await
            .map(DisplaySwitch::Applied)
    }

    async fn configure(
        &mut self,
        settings: StreamSettings,
        frames: FrameSink,
    ) -> Result<VideoStreamState> {
        if let Some(mut capture) = self.capture.take() {
            capture.signals.stop.store(true, Ordering::Release);
            (&mut capture.task)
                .await
                .map_err(|_| DeskError::platform("Capture worker stopped"))?;
        }
        let size = self.source.size()?;
        let (source_width, source_height) = dimensions(size);
        let (width, height) = settings.dimensions(source_width, source_height);
        let signals = Arc::new(CaptureSignals {
            stop: false.into(),
            key: true.into(),
            paused: self.paused.into(),
        });
        let worker = signals.clone();
        let desktop = self.desktop.clone();
        let (opened, ready) = tokio::sync::oneshot::channel();
        let portal = match &self.source {
            Source::X11(_) => None,
            Source::Wayland(portal) => Some(portal.clone()),
        };
        let local_board = self.attended.as_ref().map(|local| local.board.clone());
        let task = tokio::task::spawn_blocking(move || {
            let native = NonNull::new(unsafe {
                qd_encoder_open(
                    size,
                    width as i32,
                    height as i32,
                    settings.frames_per_second as i32,
                    settings.megabits as i32,
                    i32::from(portal.is_some()),
                )
            })
            .map(Encoder);
            if opened.send(native.is_some()).is_err() {
                return;
            }
            let Some(encoder) = native else {
                return;
            };
            let mut preview = Vec::new();
            let mut assembler = H264FrameAssembler::default();
            let interval = Duration::from_secs_f64(1.0 / settings.frames_per_second as f64);
            // After a second without changes the screen is polled less often until it changes.
            let idle_after = settings.frames_per_second;
            let mut unchanged = 0;
            while !worker.stop.load(Ordering::Acquire) && desktop.borrow().is_none() {
                let started = Instant::now();
                if !worker.paused.load(Ordering::Acquire)
                    && let Some(ticket) = local_board.as_ref().and_then(|b| b.begin(started))
                {
                    preview.resize(128 * 1024, 0u8);
                    let len = unsafe {
                        qd_encoder_preview(
                            encoder.0.as_ptr(),
                            preview.as_mut_ptr(),
                            preview.len() as i32,
                        )
                    };
                    if let Some(bytes) = preview.get(..len as usize) {
                        ticket.jpeg(bytes)
                    }
                    preview.fill(0);
                }
                if !worker.paused.load(Ordering::Acquire) && frames.has_credit() {
                    let key = worker.key.swap(false, Ordering::AcqRel);
                    let mut bytes = ptr::null();
                    let len = unsafe {
                        match &portal {
                            Some(portal) => qd_portal_frame(
                                portal.0.as_ptr(),
                                encoder.0.as_ptr(),
                                size,
                                i32::from(key),
                                &mut bytes,
                            ),
                            None => {
                                qd_encoder_frame(encoder.0.as_ptr(), i32::from(key), &mut bytes)
                            }
                        }
                    };
                    if len < 0 {
                        if let Some(portal) = &portal {
                            portal.1.store(true, Ordering::Release);
                        }
                        return;
                    }
                    unchanged = if len > 0 { 0 } else { unchanged + 1 };
                    if len > 0 {
                        let bytes = unsafe { std::slice::from_raw_parts(bytes, len as usize) };
                        let Ok(Some(frame)) = assembler.assemble(bytes) else {
                            return;
                        };
                        if worker.stop.load(Ordering::Acquire) || desktop.borrow().is_some() {
                            return;
                        }
                        frames.record_encode_time(started.elapsed());
                        match frames.try_submit(frame) {
                            FrameSubmission::Queued => {}
                            FrameSubmission::Closed => return,
                            FrameSubmission::Dropped => worker.key.store(true, Ordering::Release),
                        }
                    } else if key {
                        worker.key.store(true, Ordering::Release);
                    }
                }
                let interval = if portal.is_none() && unchanged > idle_after {
                    interval.max(IDLE_INTERVAL)
                } else {
                    interval
                };
                std::thread::sleep(interval.saturating_sub(started.elapsed()));
            }
        });
        self.capture = Some(Capture { signals, task });
        if ready.await != Ok(true) {
            return Err(DeskError::platform("H.264 capture is unavailable"));
        }
        self.canvas = Some(size);
        self.generation = self.generation.wrapping_add(1).max(1);
        Ok(VideoStreamState {
            settings,
            width: width.into(),
            height: height.into(),
            canvas_generation: NonZeroU32::new(self.generation),
            canvas_binding: None,
        })
    }

    async fn request_key_frame(&mut self) -> Result<()> {
        if let Some(capture) = &self.capture {
            capture.signals.key.store(true, Ordering::Release);
        }
        Ok(())
    }

    async fn set_paused(&mut self, paused: bool) -> Result<()> {
        self.paused = paused;
        if let Some(capture) = &self.capture {
            if !paused {
                capture.signals.key.store(true, Ordering::Release);
            }
            capture.signals.paused.store(paused, Ordering::Release);
        }
        Ok(())
    }

    fn inject(&mut self, operations: &[InjectOp]) -> bool {
        if self
            .attended
            .as_ref()
            .is_some_and(|v| v.reviewing.load(Ordering::Acquire))
        {
            self.release_input(&[]);
            return true;
        }
        if !self.input_allowed.load(Ordering::Acquire) || self.desktop_status().is_err() {
            return false;
        }
        let Some(canvas) = self.canvas else {
            return false;
        };
        if self.source.size().ok() != Some(canvas) {
            return false;
        }
        let size = dimensions(canvas);
        operations.iter().all(|operation| match *operation {
            InjectOp::Key { key, down } => {
                keycode(key).is_none_or(|code| self.press(KEY_PRESS, code, down))
            }
            InjectOp::Move { x, y } => {
                self.source
                    .send(MOTION_NOTIFY, 0, x.clamp(0.0, 1.0), y.clamp(0.0, 1.0), size)
            }
            InjectOp::Button { button, down } => self.press(
                BUTTON_PRESS,
                match button {
                    MouseButton::Left => 1,
                    MouseButton::Middle => 2,
                    MouseButton::Right => 3,
                    MouseButton::X1 => 8,
                    MouseButton::X2 => 9,
                },
                down,
            ),
            InjectOp::Wheel {
                vertical,
                horizontal,
            } => self.scroll(vertical, horizontal),
            _ => true,
        })
    }

    fn release_input(&mut self, _operations: &[InjectOp]) {
        for (kind, detail) in std::mem::take(&mut self.pressed) {
            self.source.send(kind + 1, detail, 0.0, 0.0, (0, 0));
        }
        self.wheel = (0, 0);
    }

    fn clipboard_text(&mut self) -> Option<String> {
        if !self.shares_clipboard() {
            return None;
        }
        let text = NonNull::new(unsafe { qd_gtk_clipboard_read() })?;
        let copy = unsafe { CStr::from_ptr(text.as_ptr()) }
            .to_str()
            .ok()
            .map(str::to_owned);
        unsafe { qd_gtk_clipboard_free(text.as_ptr()) };
        copy
    }

    fn set_clipboard_text(&mut self, text: &str) -> Result<()> {
        if !self.shares_clipboard() {
            return Err(DeskError::platform("Clipboard sharing is unavailable"));
        }
        let text = CString::new(text)
            .map_err(|_| DeskError::invalid("Clipboard text contains a NUL character"))?;
        unsafe { qd_copy_text(text.as_ptr()) };
        Ok(())
    }

    fn stop(&mut self) {
        self.microphone.take();
        self.capture = None;
    }
}
