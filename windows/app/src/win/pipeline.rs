//! The host's capture thread converts screen images to NV12 and encodes them within the viewer's frame credits.

use super::capture::{Pointer, ScreenCapture};

#[path = "capture_clock.rs"]
mod capture_clock;
use super::codec::{H264Encoder, HardwareEncoder, MediaFoundation, encoder_texture};
use super::desktop_session::DesktopLease;
use super::display_mode_session;
use super::displays::{self, Display};
use super::gesture_host::GestureHost;
use super::gpu_p010::HdrConverter;
use super::gpu_video::GpuScaler;
use super::host_cursor::{CursorTarget, CursorWorker, EmbeddedPointer};
use super::local_privacy::{self, Overlay, PrivacyState};
use super::util::{Com, failed};
use super::video_stats::VideoStats;
use super::{clipboard, inject};
use crate::capture_policy::{CODEC_PROBE_BUDGET, CodecSupport, EncoderInput, bind_gpu_capture};
use capture_clock::CaptureCadence;
use quietdesk_core::display::{DisplaySwitch, HostDisplays};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::host::{FrameSink, FrameSubmission, HostCursorSample, HostPlatform, InputActionOutcome};
use quietdesk_core::input::InjectOp;
use quietdesk_core::messages::{DesktopWait, InputAction, RemoteDesktopAction, SessionEffectsState, StreamSettings, VideoCodec, VideoStreamState};
use quietdesk_core::pixel::{Nv12Converter, draw_pointer};
use quietdesk_core::session_permissions::SessionPermission;
use quietdesk_core::temporary_assistance::AssistScope;
use quietdesk_core::video::EncodedFrame;
use quietdesk_desktop_native::session::board::Board;
use std::num::NonZeroU32;
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, Instant};
use tokio::sync::{oneshot, watch};
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::IDXGIDevice;
use windows::core::Interface;

enum Command {
    Stop,
    MatchLocalDisplay(display_mode_session::Request),
    Privacy(bool, Option<oneshot::Sender<Result<()>>>),
    Size(Sender<Result<(u32, u32)>>),
    InitialSize(oneshot::Sender<Result<(u32, u32)>>),
    Displays(Vec<Display>, oneshot::Sender<Result<HostDisplays>>),
    SwitchDisplay(u32, StreamSettings, FrameSink, oneshot::Sender<Result<DisplaySwitch>>),
    ProbeCodecs(StreamSettings, oneshot::Sender<CodecSupport>),
    SoftwareOnly,
    Configure(StreamSettings, VideoCodec, bool, FrameSink, oneshot::Sender<Result<(VideoStreamState, VideoCodec)>>),
    Bitrate(i64, oneshot::Sender<Result<()>>),
    Pause(bool, oneshot::Sender<Result<()>>),
    KeyFrame(oneshot::Sender<Result<()>>),
    Cursor(Option<watch::Sender<Option<HostCursorSample>>>, oneshot::Sender<Result<()>>),
}

enum DeviceConversion {
    Nv12(GpuScaler),
    P010(HdrConverter),
}

impl DeviceConversion {
    fn device(&self) -> &ID3D11Device {
        match self {
            Self::Nv12(scaler) => scaler.device(),
            Self::P010(scaler) => scaler.device(),
        }
    }
    fn texture(&self) -> &ID3D11Texture2D {
        match self {
            Self::Nv12(scaler) => scaler.texture(),
            Self::P010(scaler) => scaler.texture(),
        }
    }
}

struct PictureConversion {
    cpu: Nv12Converter,
    gpu: Option<DeviceConversion>,
    gpu_unavailable: bool,
    gpu_picture: bool,
    has_picture: bool,
    size: (u32, u32),
    fps: u32,
    nv12: Vec<u8>,
    p010: Vec<u8>,
}

impl PictureConversion {
    fn new(source: (usize, usize), size: (u32, u32), fps: u32) -> Self {
        let cpu = Nv12Converter::new(source, (size.0 as usize, size.1 as usize));
        let nv12 = vec![0; cpu.output_bytes()];
        Self { cpu, gpu: None, gpu_unavailable: false, gpu_picture: false, has_picture: false, size, fps, nv12, p010: Vec::new() }
    }

    fn clear_device(&mut self) {
        self.gpu = None;
        if self.gpu_picture {
            self.gpu_picture = false;
            self.has_picture = false;
        }
    }

    fn prepare(&mut self, screen: &mut ScreenCapture, pq: bool, direct: bool) -> Result<()> {
        let Some(device) = screen
            .gpu_scaling_device(pq)
            .filter(|_| !self.gpu_unavailable && (!pq || direct && std::env::var_os("QUIETDESK_DISABLE_GPU_P010").is_none()))
            .cloned()
        else {
            self.clear_device();
            return screen.disable_gpu_capture();
        };
        if let Some(existing) = &self.gpu {
            if existing.device() != &device || matches!(existing, DeviceConversion::P010(_)) != pq {
                self.clear_device();
                screen.disable_gpu_capture()?;
            } else if screen.gpu_frame().is_some() {
                return Ok(());
            }
        }
        let source = (screen.width() as u32, screen.height() as u32);
        let create = || {
            if pq {
                HdrConverter::new(&device, self.size).map(DeviceConversion::P010)
            } else {
                GpuScaler::new(&device, source, self.size, self.fps).map(DeviceConversion::Nv12)
            }
        };
        match bind_gpu_capture(self.gpu.take(), create, || screen.enable_gpu_capture(pq)) {
            Ok(scaler) => self.gpu = Some(scaler),
            Err(error) => {
                self.gpu_unavailable = true;
                log::info!("GPU scaling is unavailable; using CPU conversion: {error}");
                screen.disable_gpu_capture()?;
            }
        }
        Ok(())
    }

    fn convert_on_device(&mut self, screen: &mut ScreenCapture, direct: bool) -> Result<bool> {
        self.gpu_picture = false;
        let Some(texture) = screen.gpu_frame() else { return Ok(false) };
        let result = match self.gpu.as_mut() {
            Some(DeviceConversion::Nv12(scaler)) => scaler.convert(texture).and_then(|()| if direct { Ok(()) } else { scaler.read_nv12(&mut self.nv12) }),
            Some(DeviceConversion::P010(scaler)) if direct => scaler.convert(texture),
            _ => Err(DeskError::platform("GPU 转换器或编码设备已切换")),
        };
        if let Err(error) = result {
            log::warn!("GPU scaling failed; using CPU conversion: {error}");
            self.clear_device();
            self.gpu_unavailable = true;
            screen.disable_gpu_capture()?;
            return Ok(false);
        }
        self.gpu_picture = direct;
        self.has_picture = true;
        Ok(true)
    }

    fn convert_main10(&mut self, pixels: &mut [u8], scrgb: &[[f32; 3]], source: (usize, usize), pointer: Option<&Pointer>) {
        let target = (self.size.0 as usize, self.size.1 as usize);
        self.p010.resize(target.0 * target.1 * 3, 0);
        let stride = source.0 * 4;
        let patch =
            pointer.and_then(|pointer| draw_pointer(pixels, stride, source, &pointer.shape, pointer.x - pointer.hotspot.0, pointer.y - pointer.hotspot.1));
        let sample = |x, y| {
            let index = y * source.0 + x;
            if patch.as_ref().and_then(|patch| patch.original_pixel(x, y)).is_some_and(|old| old != &pixels[index * 4..index * 4 + 4]) {
                [2, 1, 0].map(|channel| {
                    let srgb = f32::from(pixels[index * 4 + channel]) / 255.0;
                    if srgb <= 0.04045 { srgb / 12.92 } else { ((srgb + 0.055) / 1.055).powf(2.4) }
                })
            } else {
                scrgb[index]
            }
        };
        quietdesk_core::pixel::hdr::scrgb_to_p010(
            target,
            |x, y| {
                if source == target {
                    return sample(x, y);
                }
                let scale = |position: usize, from: usize, to: usize| ((position as f32 + 0.5) * from as f32 / to as f32 - 0.5).clamp(0.0, (from - 1) as f32);
                let (sx, sy) = (scale(x, source.0, target.0), scale(y, source.1, target.1));
                let (ix, iy) = (sx as usize, sy as usize);
                let (next_x, next_y) = ((ix + 1).min(source.0 - 1), (iy + 1).min(source.1 - 1));
                let (fx, fy) = (sx - ix as f32, sy - iy as f32);
                let [a, b, c, d] = [sample(ix, iy), sample(next_x, iy), sample(ix, next_y), sample(next_x, next_y)];
                std::array::from_fn(|i| (a[i] * (1.0 - fx) + b[i] * fx) * (1.0 - fy) + (c[i] * (1.0 - fx) + d[i] * fx) * fy)
            },
            &mut self.p010,
        );
        if let Some(patch) = patch {
            patch.restore(pixels, stride);
        }
        self.gpu_picture = false;
        self.has_picture = true;
    }

    fn convert_pixels(&mut self, pixels: &mut [u8], size: (usize, usize), pointer: Option<&Pointer>) {
        self.gpu_picture = false;
        let stride = size.0 * 4;
        let patch =
            pointer.and_then(|pointer| draw_pointer(pixels, stride, size, &pointer.shape, pointer.x - pointer.hotspot.0, pointer.y - pointer.hotspot.1));
        self.cpu.convert(pixels, stride, &mut self.nv12);
        self.has_picture = true;
        if let Some(patch) = patch {
            patch.restore(pixels, stride);
        }
    }
}

struct HardwareVideo {
    encoder: HardwareEncoder,
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    flush_upload: bool,
}

impl HardwareVideo {
    fn new(device: &ID3D11Device, width: u32, height: u32, settings: StreamSettings, codec: VideoCodec, main10_pq: bool) -> Result<Self> {
        let context = unsafe { device.GetImmediateContext() }.map_err(failed("读取硬件编码设备上下文"))?;
        let adapter = unsafe { device.cast::<IDXGIDevice>().and_then(|device| device.GetAdapter()).and_then(|adapter| adapter.GetDesc()) }
            .map_err(failed("读取硬件编码显卡"))?;
        let encoder = HardwareEncoder::new(width, height, settings, device, codec, main10_pq)?;
        Ok(Self { encoder, device: device.clone(), context, flush_upload: adapter.VendorId == 0x10de })
    }

    fn submit(&mut self, picture: &PictureConversion) -> Result<bool> {
        let pq = self.encoder.main10_pq;
        let input = if picture.gpu_picture {
            let scaled = picture.gpu.as_ref().ok_or_else(|| DeskError::platform("GPU 画面已失效"))?.texture();
            EncoderInput::Scaled(scaled)
        } else {
            EncoderInput::Pixels(if pq { &picture.p010 } else { &picture.nv12 })
        };
        let texture = input.prepare(
            self.encoder.can_submit(),
            |pixels| encoder_texture(&self.device, picture.size, pixels, pq),
            |snapshot, scaled| {
                // CopyResource has no error return. Validate every reusable
                // output before making the encoder's immutable snapshot.
                use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_NV12, DXGI_FORMAT_P010};
                let mut desc = D3D11_TEXTURE2D_DESC::default();
                unsafe { scaled.GetDesc(&mut desc) };
                let expected = if pq { DXGI_FORMAT_P010 } else { DXGI_FORMAT_NV12 };
                if desc.Format != expected
                    || (desc.Width, desc.Height) != picture.size
                    || desc.ArraySize != 1
                    || desc.MipLevels != 1
                    || desc.SampleDesc.Count != 1
                    || unsafe { scaled.GetDevice() }.map_err(failed("读取缩放纹理设备"))? != self.device
                {
                    return Err(DeskError::platform("GPU 缩放纹理与编码设备或格式不匹配"));
                }
                unsafe { self.context.CopyResource(snapshot, scaled) };
                Ok(())
            },
        )?;
        let Some(texture) = texture else { return Ok(false) };
        if self.flush_upload {
            // Submit both queued copies and CPU uploads before the NVIDIA
            // transform can access the sample on its worker thread.
            unsafe { self.context.Flush() };
        }
        self.encoder.submit(&texture)
    }
}

enum Encoder {
    Hardware(Box<HardwareVideo>),
    Software(H264Encoder),
}

struct Stream {
    refinement: crate::capture_policy::StaticRefinement,
    progress: crate::capture_policy::EncoderProgress,
    main10_requested: bool,
    stats: Option<VideoStats>,
    picture: PictureConversion,
    encoder: Encoder,
    settings: StreamSettings,
    sink: FrameSink,
    cadence: CaptureCadence,
    /// The viewer has nothing to predict from: the next frame is a keyframe of the screen as it is.
    fresh: bool,
    /// Frames in a row that were encoded while a keyframe was wanted and were not one.
    refused_key_frames: u32,
    /// Frames given to the encoder since the stream last turned fresh, for the log.
    fed: u32,
    /// Repeats of the current picture still to feed, so an encoder that holds frames back lets it out.
    flush: u32,
}

impl Stream {
    fn main10_pq(&self) -> bool {
        matches!(&self.encoder, Encoder::Hardware(hardware) if hardware.encoder.main10_pq)
    }

    fn codec(&self) -> VideoCodec {
        match &self.encoder {
            Encoder::Hardware(hardware) => hardware.encoder.codec(),
            Encoder::Software(_) => VideoCodec::H264,
        }
    }

    fn set_bitrate(&mut self, megabits: i64) -> Result<()> {
        match &mut self.encoder {
            Encoder::Hardware(hardware) => hardware.encoder.set_bitrate(megabits),
            Encoder::Software(software) => software.set_bitrate(megabits),
        }?;
        self.settings.megabits = megabits;
        Ok(())
    }

    fn use_software(&mut self, error: &DeskError) -> Result<()> {
        let (width, height) = self.picture.size;
        log::warn!("{:?} hardware encoding stopped; resuming with software H.264 at {width}x{height}: {error}", self.codec());
        self.encoder = Encoder::Software(H264Encoder::new(width, height, self.settings)?);
        self.picture.gpu_picture = false;
        self.picture.has_picture = false;
        self.cadence.resume(Instant::now());
        self.restart_from_key_frame(false)
    }

    fn can_capture(&self) -> bool {
        let slots = self.sink.available_credit();
        match &self.encoder {
            Encoder::Software(_) => slots != 0,
            Encoder::Hardware(hardware) => {
                let slots = if self.fresh { slots.min(1) } else { slots };
                hardware.encoder.can_submit() && (hardware.encoder.pending() as usize) < slots
            }
        }
    }

    fn video_wait(&self, now: Instant) -> Duration {
        let wait =
            if self.can_capture() { self.cadence.wait(now).min(self.refinement.next_wait(now).unwrap_or(Duration::MAX)) } else { Duration::from_millis(1) };
        self.limit_encoder_wait(wait)
    }

    fn limit_encoder_wait(&self, mut wait: Duration) -> Duration {
        if let Encoder::Hardware(hardware) = &self.encoder
            && (hardware.encoder.pending() != 0 || !hardware.encoder.can_submit())
        {
            wait = wait.min(Duration::from_millis(1));
        }
        wait
    }

    fn output(&mut self, outputs: &mut Vec<EncodedFrame>) -> FrameSubmission {
        let stats = self.stats.as_mut().expect("statistics begin before video encoding");
        let mut submission = FrameSubmission::Queued;
        for frame in outputs.drain(..) {
            if submission != FrameSubmission::Queued {
                // A rejected reference frame may be needed by later outputs of this encoding call.
                stats.output(FrameSubmission::Dropped);
                continue;
            }
            if self.fresh && !frame.is_key_frame() {
                stats.output(FrameSubmission::Dropped);
                self.refused_key_frames += 1;
                continue;
            }
            let bytes = frame.avcc.len();
            submission = self.sink.try_submit(frame);
            stats.output(submission);
            if self.fresh && submission == FrameSubmission::Queued {
                log::info!("the stream opens with a keyframe of {bytes} bytes after {} captured frames", self.fed);
                if let Encoder::Software(software) = &self.encoder
                    && software.pending() > 0
                {
                    log::warn!("the encoder holds {} frames back; the picture is repeated after each change to let it out", software.pending());
                }
                self.fresh = false;
                self.refused_key_frames = 0;
            }
        }
        submission
    }

    /// After a pause or an interrupted capture the viewer's picture is stale: continue with a keyframe.
    fn restart_from_key_frame(&mut self, discard_software_pending: bool) -> Result<()> {
        self.refinement.reset();
        self.fresh = true;
        self.refused_key_frames = 0;
        self.fed = 0;
        self.flush = 0;
        match &mut self.encoder {
            Encoder::Hardware(hardware) => {
                if hardware.encoder.pending() > 0 {
                    // Never let an older in-flight IDR open this gate after a pause or route change.
                    hardware.encoder.restart(self.settings, &hardware.device)?;
                }
                hardware.encoder.request_key_frame();
            }
            Encoder::Software(software) => {
                if discard_software_pending && software.pending() > 0 {
                    software.restart()?;
                }
                software.request_key_frame();
            }
        }
        Ok(())
    }

    fn request_key_frame(&mut self, discard_software_pending: bool, hardware_allowed: &mut bool) -> Result<()> {
        match self.restart_from_key_frame(discard_software_pending) {
            Err(error) if matches!(self.encoder, Encoder::Hardware(_)) => {
                *hardware_allowed = false;
                self.use_software(&error)
            }
            result => result,
        }
    }
}

fn request_stream_key_frame(stream: &mut Option<Stream>, discard_software_pending: bool, hardware_allowed: &mut bool) -> Result<()> {
    let result = stream.as_mut().ok_or_else(stopped)?.request_key_frame(discard_software_pending, hardware_allowed);
    if result.is_err() {
        *stream = None;
    }
    result
}

/// The stream for these settings, at the largest of the standard sizes the encoder accepts.
fn open_stream(
    screen: &ScreenCapture,
    settings: StreamSettings,
    codec: VideoCodec,
    sink: FrameSink,
    hardware_allowed: bool,
    main10_requested: bool,
) -> Result<(Stream, VideoStreamState)> {
    let source = (screen.width(), screen.height());
    let settings = settings.high_refresh_compatible();
    let candidates = crate::capture_policy::encoder_candidates(settings, source);
    if let Some(device) = screen.gpu_device().filter(|_| hardware_allowed) {
        let preferred = matches!(codec, VideoCodec::Hevc | VideoCodec::Av1).then_some(codec);
        for format in preferred.into_iter().chain([VideoCodec::H264]) {
            let request_pq = format == VideoCodec::Hevc && main10_requested;
            for &((width, height), applied) in &candidates {
                let probe_pq = request_pq && !screen.scrgb.is_empty();
                for pq in probe_pq.then_some(true).into_iter().chain([false]) {
                    match HardwareVideo::new(device, width, height, applied, format, pq) {
                        Ok(hw) => return Ok(build_stream(source, (width, height), applied, Encoder::Hardware(Box::new(hw)), sink, request_pq)),
                        Err(error) => log::info!("{format:?} hardware encoder unavailable at {width}x{height} (PQ={pq}): {error}"),
                    }
                }
            }
        }
    }
    let mut failure = None;
    for ((width, height), applied) in candidates {
        match H264Encoder::new(width, height, applied) {
            Ok(encoder) => return Ok(build_stream(source, (width, height), applied, Encoder::Software(encoder), sink, false)),
            Err(error) => {
                log::warn!("H.264 encoder refused {width}x{height}: {error}");
                failure = Some(error);
            }
        }
    }
    Err(failure.unwrap_or_else(|| DeskError::platform("没有可用的 H.264 编码尺寸")))
}

fn build_stream(
    source: (usize, usize),
    (width, height): (u32, u32),
    settings: StreamSettings,
    encoder: Encoder,
    sink: FrameSink,
    main10_requested: bool,
) -> (Stream, VideoStreamState) {
    let picture = PictureConversion::new(source, (width, height), settings.frames_per_second as u32);
    let cadence = CaptureCadence::new(Instant::now(), settings.frames_per_second as u32);
    let stream = Stream {
        progress: Default::default(),
        refinement: Default::default(),
        main10_requested,
        stats: None,
        picture,
        encoder,
        settings,
        sink,
        cadence,
        fresh: true,
        refused_key_frames: 0,
        fed: 0,
        flush: 0,
    };
    (stream, VideoStreamState { canvas_generation: None, canvas_binding: None, settings, width: i64::from(width), height: i64::from(height) })
}

#[derive(Clone, Default)]
pub(super) struct SharedCaptures(Arc<Mutex<Vec<Weak<CaptureSurface>>>>);

struct CaptureSurface {
    display: Display,
    desktop: DesktopLease,
    latest: Mutex<CaptureLatest>,
}

#[derive(Default)]
struct CaptureLatest {
    picture: Option<Arc<CapturedPixels>>,
    producer: Option<(std::thread::ThreadId, Instant, Duration)>,
    exports: super::shared_capture::TextureExchange,
    try_device_after: Option<Instant>,
}

impl SharedCaptures {
    fn attach(&self, display: &Display, desktop: &DesktopLease) -> Arc<CaptureSurface> {
        let mut surfaces = self.0.lock().unwrap();
        surfaces.retain(|surface| surface.strong_count() != 0);
        if let Some(surface) =
            surfaces.iter().filter_map(Weak::upgrade).find(|surface| surface.desktop.same_generation(desktop) && surface.display.same_surface(display))
        {
            return surface;
        }
        let surface = Arc::new(CaptureSurface { display: display.clone(), desktop: desktop.clone(), latest: Mutex::default() });
        surfaces.push(Arc::downgrade(&surface));
        surface
    }
}

enum CapturedPixels {
    Cpu { bgra: Vec<u8>, scrgb: Vec<[f32; 3]> },
    Device(Arc<super::shared_capture::Snapshot>),
}

impl CaptureLatest {
    fn block_device(&mut self, now: Instant) {
        self.try_device_after = Some(now + Duration::from_secs(5));
        if matches!(self.picture.as_deref(), Some(CapturedPixels::Device(_))) {
            self.picture = None;
            self.producer = None;
        }
        self.exports.clear();
    }

    fn device_ready(&self, now: Instant) -> bool {
        self.try_device_after.is_none_or(|at| now >= at)
    }
}

struct CaptureSubscription {
    surface: Arc<CaptureSurface>,
    seen: Option<Weak<CapturedPixels>>,
    cursor: EmbeddedPointer,
    pixels: Vec<u8>,
    imports: super::shared_capture::TextureExchange,
}

impl CaptureSubscription {
    fn accepts_device(&self, eligible: bool) -> bool {
        let mut latest = self.surface.latest.lock().unwrap();
        let now = Instant::now();
        if !eligible {
            latest.block_device(now);
        }
        eligible && latest.device_ready(now)
    }

    fn sample_shared(
        &mut self,
        screen: &mut ScreenCapture,
        waited: &mut Duration,
        interval: Duration,
        use_device: bool,
        fresh: bool,
    ) -> Result<(Option<Arc<CapturedPixels>>, bool)> {
        // Resource negotiation is local. A new viewer may force the next
        // sample back onto the common CPU path between prepare and acquire.
        for attempt in 0..2 {
            let now = Instant::now();
            let mut latest = self.surface.latest.lock().unwrap();
            let gpu = attempt == 0 && use_device && screen.gpu_frame().is_some() && latest.device_ready(now);
            if !gpu {
                if attempt != 0 || use_device && screen.gpu_frame().is_none() {
                    latest.block_device(now);
                }
                self.imports.clear();
                screen.disable_gpu_capture()?;
            }
            let producer = std::thread::current().id();
            if latest.producer.is_none_or(|(owner, expiry, previous_interval)| owner == producer || now >= expiry || interval < previous_interval) {
                let handover = latest.producer.is_none_or(|(owner, _, _)| owner != producer);
                let changed = match screen.grab_shared_picture(handover, waited) {
                    Ok(changed) => changed,
                    Err(error) => {
                        *latest = CaptureLatest::default();
                        return Err(error);
                    }
                };
                latest.producer = Some((producer, Instant::now() + (interval * 2).min(Duration::from_millis(100)), interval));
                if screen.has_frame() && (changed || handover || latest.picture.is_none()) {
                    let export = if gpu && let Some(texture) = screen.gpu_frame() {
                        match latest.exports.publish(texture) {
                            Ok(snapshot) => Some(CapturedPixels::Device(snapshot)),
                            Err(error) => {
                                log::info!("GPU publication unavailable; retrying shared CPU capture: {error}");
                                latest.block_device(now);
                                screen.disable_gpu_capture()?;
                                None
                            }
                        }
                    } else {
                        None
                    };
                    latest.picture = Some(Arc::new(export.unwrap_or_else(|| CapturedPixels::Cpu { bgra: screen.frame.clone(), scrgb: screen.scrgb.clone() })));
                }
            }
            let picture = latest.picture.clone();
            let produced_here = latest.producer.is_some_and(|(owner, _, _)| owner == producer);
            drop(latest);

            let identity = picture.as_ref().map(Arc::downgrade);
            let changed = identity.as_ref().is_some_and(|next| self.seen.as_ref().is_none_or(|seen| !Weak::ptr_eq(seen, next)));
            if let Some(CapturedPixels::Device(snapshot)) = picture.as_deref() {
                // Pin the published slot until the copy is complete. The
                // keyed wait and the encoder never hold the admission lock.
                if !produced_here && (changed || fresh) {
                    let transfer = screen.gpu_frame().ok_or_else(stopped).and_then(|local| self.imports.receive(snapshot, local));
                    if let Err(error) = transfer {
                        log::info!("GPU import unavailable; reacquiring shared CPU frame: {error}");
                        self.surface.latest.lock().unwrap().block_device(Instant::now());
                        continue;
                    }
                }
                self.seen = identity;
                // All subsequent work uses this subscriber's private texture.
                return Ok((None, changed));
            }
            self.seen = identity;
            return Ok((picture, changed));
        }
        Err(DeskError::platform("无法取得匹配当前桌面的共享画面"))
    }
}

#[derive(Default)]
struct CanvasGeneration {
    current: Option<(Display, i64, i64, NonZeroU32)>,
}

impl CanvasGeneration {
    fn update(&mut self, display: &Display, state: &mut VideoStreamState, replaced: bool) -> Result<()> {
        let generation = match &self.current {
            None => NonZeroU32::MIN,
            Some((surface, width, height, generation)) if !replaced && surface.same_surface(display) && (*width, *height) == (state.width, state.height) => {
                *generation
            }
            Some((_, _, _, generation)) => generation.checked_add(1).ok_or_else(|| DeskError::platform("屏幕画布代次已耗尽，请重新连接"))?,
        };
        self.current = Some((display.clone(), state.width, state.height, generation));
        state.canvas_generation = Some(generation);
        Ok(())
    }
}

type SharedBoard = (SharedCaptures, Board, Arc<dyn Fn() + Send + Sync>);

struct CaptureSession {
    input_display: Arc<Mutex<Option<Display>>>,
    assist: Option<Arc<AssistScope>>,
    desktop: DesktopLease,
    privacy_state: Arc<PrivacyState>,
    auto_privacy_curtain: Arc<std::sync::atomic::AtomicBool>,
    shared_captures: Option<SharedCaptures>,
    preview: Option<preview::Preview>,
}

mod encode;
mod preview;
mod worker;

/// What a host session needs from this PC. Dropping it ends the capture thread.
type AnnotationUpdate = Option<(windows::Win32::Foundation::RECT, Vec<quietdesk_core::collaboration::Point>)>;

#[derive(Clone)]
pub(super) struct DisplayModeControl(Sender<Command>);

impl DisplayModeControl {
    pub fn request(&self, request: display_mode_session::Request) {
        let _ = self.0.send(Command::MatchLocalDisplay(request));
    }
}

pub struct WindowsHost {
    display_queries: Option<Sender<DisplayRequest>>,
    initial_displays_by: Option<tokio::time::Instant>,
    probes: crate::capture_policy::CodecProbes,
    _timer: super::timer_resolution::TimerResolution,
    stopping: Arc<std::sync::atomic::AtomicBool>,
    commands: Sender<Command>,
    monitor: inject::InputMonitor,
    buttons: inject::MouseButtons,
    pointer_spans_desktop: bool,
    gestures: GestureHost,
    input_display: Arc<Mutex<Option<Display>>>,
    input_suspended: Arc<Mutex<bool>>,
    desktop: DesktopLease,
    session_tool_identity: Option<(String, String)>,
    effects_enabled: bool,
    fine_input: super::gesture_host::FineInput,
    board: Option<Board>,
    annotation: Option<Box<dyn Fn(AnnotationUpdate) + Send + Sync>>,
    local_mute: Option<super::local_mute::Lease>,
    privacy: Arc<PrivacyState>,
}

impl Drop for WindowsHost {
    fn drop(&mut self) {
        self.stop_capture();
    }
}

struct DisplayRequest {
    background: bool,
    reply: oneshot::Sender<Result<Option<Vec<Display>>>>,
}

fn display_worker(desktop: DesktopLease, queries: Receiver<DisplayRequest>) {
    for DisplayRequest { background, reply } in queries {
        if reply.is_closed() {
            continue;
        }
        if let Err(wait) = desktop.check() {
            let _ = reply.send(Err(DeskError::platform(wait.message())));
            continue;
        }
        // A transient UAC switch must not publish the old desktop or look like a dead capture worker.
        let bound = super::unattended::follow_input_desktop();
        let result = if background && !bound {
            Ok(None)
        } else {
            match displays::outputs() {
                Err(error) if background && super::unattended::active() => {
                    log::debug!("deferring display refresh during desktop transition: {error}");
                    Ok(None)
                }
                result => result.map(Some),
            }
        };
        let _ = reply.send(result);
    }
}

impl WindowsHost {
    async fn probe_codecs(&mut self, settings: StreamSettings) -> CodecSupport {
        let commands = &self.commands;
        self.probes
            .resolve(
                CODEC_PROBE_BUDGET,
                |reply| {
                    let _ = commands.send(Command::ProbeCodecs(settings, reply));
                },
                || {
                    // Do not retry a slow driver on the capture thread when opening H.264.
                    log::warn!("pre-Hello encoder probes timed out; using software H.264");
                    let _ = commands.send(Command::SoftwareOnly);
                },
            )
            .await
    }

    fn query_displays(&mut self, background: bool) -> impl Future<Output = Result<Option<HostDisplays>>> + Send + 'static {
        let commands = self.commands.clone();
        let (reply, answer) = oneshot::channel();
        let queries = self.display_queries.get_or_insert_with(|| {
            let (sender, receiver) = channel();
            let desktop = self.desktop.clone();
            if let Err(error) = std::thread::Builder::new().name("display-query".into()).spawn(move || display_worker(desktop, receiver)) {
                log::error!("display worker could not start: {error}");
            }
            sender
        });
        let sent = queries.send(DisplayRequest { background, reply });
        async move {
            let unavailable = || DeskError::platform("显示器查询线程不可用");
            sent.map_err(|_| unavailable())?;
            let outputs = tokio::time::timeout(Duration::from_secs(10), answer)
                .await
                .map_err(|_| DeskError::platform("显示器查询超时"))?
                .map_err(|_| unavailable())??;
            match outputs {
                Some(outputs) => display_topology(&commands, outputs).await.map(Some),
                None => Ok(None),
            }
        }
    }

    fn stop_capture(&self) {
        if !self.stopping.swap(true, std::sync::atomic::Ordering::AcqRel) {
            *self.input_display.lock().unwrap() = None;
            let _ = self.commands.send(Command::Stop);
        }
    }

    async fn response<T>(&mut self, answer: oneshot::Receiver<Result<T>>) -> Result<T> {
        match tokio::time::timeout(Duration::from_secs(10), answer).await {
            Ok(result) => result.map_err(|_| stopped())?,
            Err(_) => {
                self.stop_capture();
                Err(DeskError::platform("屏幕采集未及时响应，请检查显卡驱动和当前桌面"))
            }
        }
    }

    pub(super) fn display_mode_control(&self) -> DisplayModeControl {
        DisplayModeControl(self.commands.clone())
    }

    pub fn bind_annotation(&mut self, update: impl Fn(AnnotationUpdate) + Send + Sync + 'static) {
        self.annotation = Some(Box::new(update));
    }

    fn input_bounds(&self) -> Option<windows::Win32::Foundation::RECT> {
        self.input_display.lock().unwrap().as_ref().filter(|d| d.still_on_surface()).map(|d| d.bounds)
    }

    pub fn start(preferred: Option<u32>) -> Self {
        Self::start_notifying(preferred, DesktopLease::acquire(), || false)
    }

    pub(super) fn start_notifying(preferred: Option<u32>, desktop: DesktopLease, capture_lost: impl Fn() -> bool + Send + 'static) -> Self {
        Self::start_capture(preferred, desktop, capture_lost, None, None, None)
    }

    #[cfg(feature = "portable-assistance")]
    pub(super) fn start_assistance(scope: Arc<AssistScope>, desktop: DesktopLease) -> Self {
        Self::start_capture(None, desktop, || false, Some(scope), None, None)
    }

    pub(super) fn start_shared(
        preferred: Option<u32>,
        desktop: DesktopLease,
        shared: SharedCaptures,
        board: Board,
        ready: impl Fn() + Send + Sync + 'static,
        auto_privacy: Option<Arc<std::sync::atomic::AtomicBool>>,
        capture_lost: impl Fn() -> bool + Send + 'static,
    ) -> Self {
        Self::start_capture(preferred, desktop, capture_lost, None, Some((shared, board, Arc::new(ready))), auto_privacy)
    }

    fn start_capture(
        preferred: Option<u32>,
        desktop: DesktopLease,
        capture_lost: impl Fn() -> bool + Send + 'static,
        assist: Option<Arc<AssistScope>>,
        shared: Option<SharedBoard>,
        auto_privacy: Option<Arc<std::sync::atomic::AtomicBool>>,
    ) -> Self {
        let timer = super::timer_resolution::TimerResolution::acquire();
        let (commands, queue) = channel();
        let input_display = Arc::new(Mutex::new(None));
        let privacy = Arc::new(PrivacyState::default());
        let auto_privacy_curtain = auto_privacy.unwrap_or_else(|| Arc::new(std::sync::atomic::AtomicBool::new(false)));
        let (shared_captures, board, preview) = match shared {
            Some((captures, board, ready)) if !super::unattended::active() => {
                (Some(captures), Some(board.clone()), Some(preview::Preview::new(board, move || ready())))
            }
            Some((captures, _, _)) => (Some(captures), None, None),
            None => (None, None, None),
        };
        let session = CaptureSession {
            input_display: input_display.clone(),
            assist,
            desktop: desktop.clone(),
            privacy_state: privacy.clone(),
            auto_privacy_curtain,
            shared_captures,
            preview,
        };
        let stopping = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let cancel = stopping.clone();
        if let Err(error) = std::thread::Builder::new().name("capture".into()).spawn(move || worker::run(queue, preferred, capture_lost, session, cancel)) {
            // Dropping the receiver fails the first request through the normal host error path.
            log::error!("capture worker could not start: {error}");
        }
        Self {
            display_queries: None,
            initial_displays_by: None,
            probes: Default::default(),
            _timer: timer,
            stopping,
            commands,
            monitor: inject::InputMonitor::default(),
            buttons: inject::MouseButtons::default(),
            pointer_spans_desktop: false,
            gestures: GestureHost::new(),
            input_display,
            input_suspended: Arc::default(),
            desktop,
            session_tool_identity: None,
            effects_enabled: false,
            board,
            annotation: None,
            fine_input: Default::default(),
            local_mute: None,
            privacy,
        }
    }

    pub(super) fn bind_session_tools(&mut self, actor: String, target: String) {
        self.session_tool_identity = Some((actor, target));
    }

    pub(super) fn enable_session_effects(&mut self) {
        self.effects_enabled = true;
    }

    async fn set_privacy(&self, enable: bool) -> Result<()> {
        let (reply, answer) = oneshot::channel();
        self.commands.send(Command::Privacy(enable, Some(reply))).map_err(|_| stopped())?;
        tokio::time::timeout(Duration::from_secs(2), answer).await.map_err(|_| DeskError::platform("本机隐私屏验证超时"))?.map_err(|_| stopped())?
    }

    pub(super) fn suspend_input_while(&mut self, suspended: Arc<Mutex<bool>>) {
        self.input_suspended = suspended;
    }
}

fn stopped() -> DeskError {
    DeskError::platform("屏幕采集线程已停止")
}

async fn display_topology(commands: &Sender<Command>, outputs: Vec<Display>) -> Result<HostDisplays> {
    let (reply, answer) = oneshot::channel();
    commands.send(Command::Displays(outputs, reply)).map_err(|_| stopped())?;
    tokio::time::timeout(Duration::from_secs(10), answer).await.map_err(|_| stopped())?.map_err(|_| stopped())?
}

impl HostPlatform for WindowsHost {
    fn start_voice_capture(&mut self, epoch: NonZeroU32) -> Result<quietdesk_core::audio_session::AudioCapture> {
        if super::unattended::active() {
            return Err(DeskError::platform("无人值守模式不提供语音"));
        }
        super::audio::start_microphone(epoch)
    }

    fn start_voice_playback(&mut self, epoch: NonZeroU32) -> Result<quietdesk_core::audio_session::AudioPlayback> {
        if super::unattended::active() {
            return Err(DeskError::platform("无人值守模式不提供语音"));
        }
        super::audio::start_playback(epoch, false)
    }

    fn contacts(&mut self, surface: quietdesk_core::collaboration::Surface, points: &[quietdesk_core::collaboration::Point]) {
        let bounds = self.input_bounds();
        let can_inject = self.desktop.check().is_ok() && !*self.input_suspended.lock().unwrap();
        self.fine_input.apply(surface, points, bounds.filter(|_| can_inject));
    }

    fn draws_annotations(&self, caps: &quietdesk_core::capabilities::SessionCapabilities) -> bool {
        self.board.is_some() && caps.supports(quietdesk_core::capabilities::SessionCapability::IndependentAnnotations)
    }

    fn annotation_canvas(&mut self, canvas: Option<VideoStreamState>) {
        if let Some(board) = &self.board {
            board.bind(canvas)
        }
    }

    fn annotation(&mut self, points: Option<&[quietdesk_core::collaboration::Point]>) {
        if let Some(board) = &self.board {
            board.received(points)
        }
        if let Some(update) = &self.annotation {
            update(points.and_then(|points| self.input_bounds().map(|bounds| (bounds, points.to_vec()))));
        }
    }

    fn desktop_status(&self) -> std::result::Result<(), DesktopWait> {
        self.desktop.check()
    }

    fn uses_stream_canvas(&self) -> bool {
        true
    }

    fn canvas_available(&self) -> bool {
        self.input_bounds().is_some()
    }

    fn video_canvas_available(&self) -> bool {
        self.input_display.lock().unwrap().as_ref().is_some_and(Display::video_surface_current)
    }

    fn desktop_interrupted(&self) -> impl std::future::Future<Output = DesktopWait> + Send + 'static {
        self.desktop.clone().interrupted()
    }

    fn offers_session_effects(&self) -> bool {
        self.effects_enabled && !super::unattended::active()
    }

    fn session_effects(&self) -> SessionEffectsState {
        SessionEffectsState {
            muted: self.local_mute.as_ref().is_some_and(super::local_mute::Lease::active),
            privacy: self.privacy.active(),
            ..Default::default()
        }
    }

    fn request_effect_consent(&self, add: SessionEffectsState) -> Result<oneshot::Receiver<bool>> {
        if !self.offers_session_effects() {
            return Err(DeskError::platform("当前会话未启用会话效果"));
        }
        self.desktop.check().map_err(|reason| DeskError::platform(reason.message()))?;
        if add.privacy && !self.privacy.available() {
            return Err(local_privacy::unavailable());
        }
        let (reply, decision) = oneshot::channel();
        let _ = reply.send(true);
        Ok(decision)
    }

    async fn set_session_effects(&mut self, state: SessionEffectsState, approved: SessionEffectsState) -> Result<()> {
        if !state.privacy && self.privacy.active() {
            self.set_privacy(false).await?;
        }
        if !state.muted {
            self.local_mute = None;
        } else if approved.muted && !self.session_effects().muted {
            self.local_mute = None;
            self.desktop.check().map_err(|reason| DeskError::platform(reason.message()))?;
            let (lease, ready) = super::local_mute::Lease::start()?;
            tokio::time::timeout(Duration::from_secs(3), ready)
                .await
                .map_err(|_| DeskError::platform("验证本机静音超时"))?
                .map_err(|_| DeskError::platform("本机静音保护已停止"))??;
            self.local_mute = Some(lease);
        }
        if state.privacy && approved.privacy && !self.privacy.active() {
            self.set_privacy(true).await?;
        }
        Ok(())
    }

    fn clear_session_effects(&mut self) {
        self.local_mute = None;
        if self.privacy.active() {
            let _ = self.commands.send(Command::Privacy(false, None));
        }
    }

    fn session_capabilities(&self) -> &[quietdesk_core::capabilities::SessionCapability] {
        use quietdesk_core::capabilities::SessionCapability;
        if super::unattended::active() {
            // Sign-in and lock screens get the picture and input only.
            &[SessionCapability::QualityPreset]
        } else if self.session_tool_identity.is_some() {
            &[
                SessionCapability::SessionPermissions,
                SessionCapability::InputBlockNotice,
                SessionCapability::Annotation,
                SessionCapability::IndependentAnnotations,
                SessionCapability::PenInput,
                SessionCapability::TouchInput,
                SessionCapability::TalkToHost,
                SessionCapability::TalkToViewer,
                SessionCapability::TextChat,
                SessionCapability::SystemSummary,
                SessionCapability::QualityPreset,
                SessionCapability::SurroundSystemAudio,
                SessionCapability::PowerActionOutcome,
                SessionCapability::RecordingConsent,
            ]
        } else {
            &[SessionCapability::QualityPreset, SessionCapability::SurroundSystemAudio, SessionCapability::InputBlockNotice]
        }
    }

    fn session_tool_binding(&self) -> Option<(String, String)> {
        self.session_tool_identity.clone().filter(|_| !super::unattended::active())
    }

    fn system_summary(&mut self) -> quietdesk_core::session_system_summary::SessionSummaryOutcome {
        super::session_tools::system_summary()
    }
    fn supports_audio_capture(&self) -> bool {
        !super::unattended::active()
    }
    fn start_system_audio_capture(
        &mut self,
        epoch: std::num::NonZeroU32,
        redundant: bool,
        paused: bool,
        offered: quietdesk_core::audio::AudioLayout,
    ) -> Result<quietdesk_core::audio_session::AudioCapture> {
        super::audio::start_capture(epoch, redundant, paused, offered)
    }
    fn open_clipboard(&mut self, enabled: bool) -> Option<quietdesk_core::clipboard_session::SessionClipboard> {
        super::app::open_clipboard(quietdesk_core::clipboard::Role::Host, enabled && !super::unattended::active())
    }

    fn supports_trackpad_gestures(&self) -> bool {
        self.gestures.available()
    }

    fn gesture_check_at(&self) -> Option<tokio::time::Instant> {
        self.gestures.check_at().into_iter().chain(self.fine_input.check_at()).min()
    }

    fn check_gestures(&mut self) {
        if self.desktop.check().is_err() {
            return;
        }
        if *self.input_suspended.lock().unwrap() {
            self.gestures.cancel();
            self.fine_input.clear();
            return;
        }
        let bounds = self.input_bounds();
        self.gestures.check(bounds);
        self.fine_input.check(bounds);
    }

    fn supports_relative_mouse(&self) -> bool {
        true
    }

    fn supports_input_only(&self) -> bool {
        true
    }

    fn set_pointer_spans_desktop(&mut self, spans: bool) {
        self.pointer_spans_desktop = spans;
    }

    fn supports_display_windows(&self) -> bool {
        true
    }

    fn host_platform(&self) -> Option<&'static str> {
        Some("windows")
    }

    fn supports_desktop_actions(&self) -> bool {
        true
    }

    fn supports_show_desktop(&self) -> bool {
        true
    }

    fn supports_system_action(&self, action: RemoteDesktopAction) -> bool {
        matches!(action, RemoteDesktopAction::LockScreen | RemoteDesktopAction::RestartSystem | RemoteDesktopAction::ShutDownSystem)
    }

    fn desktop_action(&mut self, action: RemoteDesktopAction) -> Result<()> {
        self.desktop.check().map_err(|reason| DeskError::platform(reason.message()))?;
        if *self.input_suspended.lock().unwrap() {
            return Err(DeskError::invalid("本机正在确认现场操作"));
        }
        inject::desktop_action(action)
    }

    fn supports_type_text(&self) -> bool {
        true
    }

    fn type_text(&mut self, text: &str, submit_return: bool) -> Result<usize> {
        self.desktop.check().map_err(|reason| DeskError::platform(reason.message()))?;
        if *self.input_suspended.lock().unwrap() {
            return Err(DeskError::invalid("本机正在确认现场操作"));
        }
        inject::type_text(text, submit_return)
    }

    fn supports_input_actions(&self) -> bool {
        inject::supports_input_actions()
    }

    fn input_action(&mut self, action: InputAction) -> impl Future<Output = Result<InputActionOutcome>> + Send + 'static {
        let display = self.input_display.clone();
        let suspended = self.input_suspended.clone();
        let desktop = self.desktop.clone();
        inject::input_action(action, move || {
            desktop.check().is_ok() && !*suspended.lock().unwrap() && display.lock().unwrap().as_ref().is_some_and(Display::still_on_surface)
        })
    }

    fn displays(&mut self) -> impl Future<Output = Result<Option<HostDisplays>>> + Send + 'static {
        let deadline = self.initial_displays_by.take();
        let query = self.query_displays(false);
        async move {
            let Some(deadline) = deadline else { return query.await };
            tokio::time::timeout_at(deadline, query).await.map_err(|_| {
                log::warn!("pre-Hello display topology exceeded the capture startup budget");
                DeskError::platform("准备共享显示器超时，请检查显卡驱动和当前桌面")
            })?
        }
    }

    fn refresh_displays(&mut self) -> impl Future<Output = Result<Option<HostDisplays>>> + Send + 'static {
        self.query_displays(true)
    }

    async fn switch_display(&mut self, id: u32, settings: StreamSettings, sink: FrameSink) -> Result<DisplaySwitch> {
        let (reply, answer) = oneshot::channel();
        self.commands.send(Command::SwitchDisplay(id, settings, sink, reply)).map_err(|_| stopped())?;
        self.response(answer).await
    }

    fn supports_independent_cursor(&self) -> bool {
        true
    }

    async fn configure_cursor(&mut self, samples: Option<watch::Sender<Option<HostCursorSample>>>) -> Result<()> {
        let (reply, answer) = oneshot::channel();
        self.commands.send(Command::Cursor(samples, reply)).map_err(|_| stopped())?;
        self.response(answer).await
    }

    fn display_size(&mut self) -> Result<(u32, u32)> {
        let (reply, answer) = channel();
        self.commands.send(Command::Size(reply)).map_err(|_| stopped())?;
        answer.recv_timeout(Duration::from_secs(10)).map_err(|_| stopped())?
    }

    async fn initial_display_size(&mut self) -> Result<(u32, u32)> {
        self.initial_displays_by = Some(tokio::time::Instant::now() + crate::capture_policy::DISPLAY_STARTUP_BUDGET);
        let (reply, answer) = oneshot::channel();
        self.commands.send(Command::InitialSize(reply)).map_err(|_| stopped())?;
        self.response(answer).await
    }

    async fn configure(&mut self, settings: StreamSettings, frames: FrameSink) -> Result<VideoStreamState> {
        self.configure_codec(settings, VideoCodec::H264, frames).await.map(|(state, _)| state)
    }

    async fn probe_hevc(&mut self, settings: StreamSettings) -> bool {
        self.probe_codecs(settings).await.hevc
    }

    async fn probe_av1(&mut self, settings: StreamSettings) -> bool {
        self.probe_codecs(settings).await.av1
    }

    async fn probe_main10_pq(&mut self, settings: StreamSettings) -> bool {
        self.probe_codecs(settings).await.main10
    }

    async fn configure_codec(&mut self, settings: StreamSettings, codec: VideoCodec, frames: FrameSink) -> Result<(VideoStreamState, VideoCodec)> {
        self.configure_color(settings, codec, false, frames).await
    }

    async fn configure_color(
        &mut self,
        settings: StreamSettings,
        codec: VideoCodec,
        main10_pq: bool,
        frames: FrameSink,
    ) -> Result<(VideoStreamState, VideoCodec)> {
        let (reply, answer) = oneshot::channel();
        self.commands.send(Command::Configure(settings, codec, main10_pq, frames, reply)).map_err(|_| stopped())?;
        self.response(answer).await
    }

    fn supports_adaptive_video(&self) -> bool {
        true
    }

    fn queue_bitrate(&mut self, megabits: i64) {
        let (reply, _) = oneshot::channel();
        let _ = self.commands.send(Command::Bitrate(megabits, reply));
    }

    async fn set_bitrate(&mut self, megabits: i64) -> Result<()> {
        let (reply, answer) = oneshot::channel();
        self.commands.send(Command::Bitrate(megabits, reply)).map_err(|_| stopped())?;
        self.response(answer).await
    }

    async fn set_paused(&mut self, paused: bool) -> Result<()> {
        let (reply, answer) = oneshot::channel();
        self.commands.send(Command::Pause(paused, reply)).map_err(|_| stopped())?;
        self.response(answer).await
    }

    async fn request_key_frame(&mut self) -> Result<()> {
        let (reply, answer) = oneshot::channel();
        self.commands.send(Command::KeyFrame(reply)).map_err(|_| stopped())?;
        self.response(answer).await
    }

    fn inject(&mut self, operations: &[InjectOp]) -> bool {
        self.monitor.blocked = false;
        let _stage = super::crash_report::Stage::Input.enter();
        if self.desktop.check().is_err() {
            return false;
        }
        if *self.input_suspended.lock().unwrap() {
            self.gestures.cancel();
            self.buttons.release_all();
            return false;
        }
        let bounds = self.input_bounds().map(|shared| if self.pointer_spans_desktop { inject::virtual_desktop() } else { shared });
        self.monitor.check(operations, bounds);
        inject::inject(operations, bounds, &mut self.buttons, &mut self.gestures) && !self.monitor.blocked
    }

    fn input_blocked_by_elevated_window(&self) -> bool {
        self.monitor.blocked
    }

    fn release_input(&mut self, operations: &[InjectOp]) {
        if self.desktop.check().is_ok() {
            inject::inject(operations, self.input_bounds(), &mut self.buttons, &mut self.gestures);
        } else {
            self.gestures.discard();
            let operations = operations.to_vec();
            let mut buttons = std::mem::take(&mut self.buttons);
            self.desktop.release_after_return(move || {
                inject::release_keys(&operations);
                buttons.release_all();
            });
        }
    }

    fn clipboard_text(&mut self) -> Option<String> {
        if super::unattended::active() {
            return None;
        }
        clipboard::text()
    }

    fn set_clipboard_text(&mut self, text: &str) -> Result<()> {
        if super::unattended::active() {
            return Err(DeskError::platform("无人值守模式不提供剪贴板"));
        }
        clipboard::set_text(text)
    }

    fn stop(&mut self) {
        self.stop_capture();
        if self.desktop.check().is_ok() {
            self.gestures.cancel();
            self.buttons.release_all();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mixed_viewers_keep_their_cpu_snapshot_and_retry_only_after_last_incompatibility() {
        let mut latest = CaptureLatest::default();
        let start = Instant::now();
        let cpu = Arc::new(CapturedPixels::Cpu { bgra: vec![0, 0, 0, 255], scrgb: Vec::new() });
        latest.picture = Some(cpu.clone());
        assert!(latest.device_ready(start));
        latest.block_device(start);
        assert!(!latest.device_ready(start + Duration::from_secs(4)));
        latest.block_device(start + Duration::from_secs(3));
        assert!(!latest.device_ready(start + Duration::from_secs(6)));
        assert!(latest.device_ready(start + Duration::from_secs(8)));
        assert!(Arc::ptr_eq(&cpu, latest.picture.as_ref().unwrap()));
        let replacement = CaptureLatest::default();
        assert!(replacement.picture.is_none());
        assert!(replacement.device_ready(start));
    }

    #[tokio::test]
    async fn slow_display_enumeration_yields_the_network_thread_and_preserves_worker_errors() {
        let (commands, capture) = channel();
        let query = display_topology(&commands, Vec::new());
        tokio::pin!(query);
        tokio::select! {
            biased;
            _ = &mut query => panic!("the capture worker has not replied"),
            () = tokio::task::yield_now() => {}
        }
        let Ok(Command::Displays(_, reply)) = capture.try_recv() else { panic!("missing topology request") };
        reply.send(Err(DeskError::platform("synthetic display failure"))).unwrap();
        assert!(query.await.unwrap_err().to_string().contains("synthetic display failure"));
    }
}
