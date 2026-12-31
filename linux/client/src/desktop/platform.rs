use super::{Shared, native::*, playback};
use crate::session_microphone::Microphone;
use quietdesk_core::audio_session::AudioPlayback;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::media::{DecodeReceipt, MediaStreamId};
use quietdesk_core::messages::{StreamSettings, VideoCodec};
use quietdesk_core::reliability::ViewerControl;
use quietdesk_core::video::VideoPacket;
use quietdesk_core::viewer::{
    DecoderCapability, ViewerCommand, ViewerEvent, ViewerPlatform, ViewerVideoCapabilities,
};
use std::ffi::{CString, c_void};
use std::num::NonZeroU32;
use std::ptr::{self, NonNull};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use tokio::sync::{mpsc, watch};

pub struct Frame {
    pub stream: Option<MediaStreamId>,
    pub pixels: Vec<u8>,
    pub width: i32,
    pub height: i32,
    pub stride: i32,
    pub decoder: &'static str,
}

struct Decoder {
    handle: NonNull<c_void>,
    codec: VideoCodec,
}

impl Decoder {
    fn open(codec: VideoCodec, hardware: bool) -> Result<Self> {
        Self::bounded(
            codec,
            hardware,
            StreamSettings::NATIVE_LONGEST_EDGE as i32,
            StreamSettings::MAXIMUM_PIXELS as i64,
        )
    }
    fn bounded(codec: VideoCodec, hardware: bool, edge: i32, pixels: i64) -> Result<Self> {
        let handle = unsafe {
            qd_decoder_new(
                i32::from(codec == VideoCodec::Hevc),
                i32::from(hardware),
                edge,
                pixels,
            )
        };
        let handle =
            NonNull::new(handle).ok_or_else(|| DeskError::platform("无法初始化视频解码"))?;
        Ok(Self { handle, codec })
    }

    fn device(&self) -> bool {
        unsafe { qd_decoder_using_device(self.handle.as_ptr()) != 0 }
    }

    fn decode(
        &mut self,
        bytes: &[u8],
        sequence: u32,
        mut output: impl FnMut(u32, Frame),
    ) -> Result<()> {
        let handle = self.handle.as_ptr();
        let length =
            i32::try_from(bytes.len()).map_err(|_| DeskError::invalid("视频数据包过大"))?;
        let status =
            unsafe { qd_decoder_send(handle, bytes.as_ptr(), length, i64::from(sequence)) };
        if status < 0 {
            return Err(DeskError::platform(format!("无法解码视频帧（{status}）")));
        }
        loop {
            let mut picture = Picture {
                pixels: ptr::null(),
                width: 0,
                height: 0,
                stride: 0,
                hardware: 0,
                sequence: 0,
            };
            let status = unsafe { qd_decoder_receive(handle, &mut picture) };
            match status {
                0 => return Ok(()),
                1 => {
                    // The adapter guarantees a valid RGBA plane until the next decoder call.
                    let size = picture.stride as usize * picture.height as usize;
                    let pixels =
                        unsafe { std::slice::from_raw_parts(picture.pixels, size) }.to_vec();
                    let decoder = match (self.codec, picture.hardware != 0) {
                        (VideoCodec::H264, true) => "H.264 · VA-API",
                        (VideoCodec::Hevc, true) => "HEVC · VA-API",
                        (VideoCodec::H264, false) => "H.264 · 软件解码",
                        (VideoCodec::Hevc, false) => "HEVC · 软件解码",
                        (VideoCodec::Av1 | VideoCodec::Unknown, _) => {
                            return Err(DeskError::invalid("未知的视频编码"));
                        }
                    };
                    output(
                        picture.sequence as u32,
                        Frame {
                            stream: None,
                            pixels,
                            width: picture.width,
                            height: picture.height,
                            stride: picture.stride,
                            decoder,
                        },
                    );
                }
                _ => {
                    return Err(DeskError::platform(format!(
                        "解码器未能生成可用的画面（{status}）"
                    )));
                }
            }
        }
    }
}

impl Drop for Decoder {
    fn drop(&mut self) {
        unsafe { qd_decoder_free(self.handle.as_ptr()) }
    }
}

pub struct Platform {
    view: Shared,
    acks: mpsc::UnboundedSender<DecodeReceipt>,
    commands: mpsc::UnboundedSender<ViewerControl>,
    audio_output: Option<watch::Receiver<Option<CString>>>,
    allow_hardware: Arc<AtomicBool>,
    decoder: Option<Decoder>,
    receiving: Option<MediaStreamId>,
    committed: Option<MediaStreamId>,
    staged: Option<Arc<Frame>>,
    hevc_failed: bool,
    pub(super) microphone: Option<Microphone>,
    pub(super) view_only: bool,
}

impl Platform {
    pub fn new(
        view: Shared,
        acks: mpsc::UnboundedSender<DecodeReceipt>,
        commands: mpsc::UnboundedSender<ViewerControl>,
        audio_output: Option<watch::Receiver<Option<CString>>>,
        allow_hardware: Arc<AtomicBool>,
    ) -> Self {
        Self {
            view,
            acks,
            commands,
            audio_output,
            allow_hardware,
            decoder: None,
            receiving: None,
            committed: None,
            staged: None,
            hevc_failed: false,
            microphone: None,
            view_only: false,
        }
    }

    fn decode(&mut self, packet: VideoPacket, stream: Option<MediaStreamId>) -> Result<()> {
        if self.hevc_failed && packet.codec == VideoCodec::Hevc {
            return Ok(());
        }
        let bytes = packet.annex_b()?;
        if self
            .decoder
            .as_ref()
            .is_none_or(|decoder| decoder.codec != packet.codec)
        {
            let hardware = self.allow_hardware.load(Ordering::Relaxed);
            self.decoder = Some(Decoder::open(packet.codec, hardware)?);
        }
        let make_receipt = |sequence| {
            stream.map_or(DecodeReceipt::Legacy(sequence), |id| {
                DecodeReceipt::Media(id, sequence)
            })
        };
        loop {
            let decoder = self.decoder.as_mut().expect("decoder initialized");
            let result = decoder.decode(&bytes, packet.sequence, |sequence, mut frame| {
                frame.stream = stream;
                let frame = Arc::new(frame);
                if let Some(meter) = &mut self.view.lock().unwrap().meter {
                    meter.frame();
                }
                if stream.is_none() || stream == self.committed {
                    self.view.lock().unwrap().frame = Some(frame);
                } else {
                    self.staged = Some(frame);
                }
                let _ = self.acks.send(make_receipt(sequence));
            });
            if result.is_ok() {
                return result;
            }
            if decoder.device() {
                self.allow_hardware.store(false, Ordering::Relaxed);
                if packet.is_key_frame() {
                    self.decoder = Some(Decoder::open(packet.codec, false)?);
                    continue;
                }
            } else if packet.codec == VideoCodec::Hevc {
                self.hevc_failed = true;
                let _ = self.acks.send(DecodeReceipt::HevcFailed);
                return Ok(());
            }
            self.decoder = None;
            self.staged = None;
            let _ = self
                .commands
                .send(ViewerCommand::DecoderFailed(make_receipt(packet.sequence)).into());
            return Ok(());
        }
    }
}

impl ViewerPlatform for Platform {
    fn datagram_meter(&self) -> Option<quietdesk_core::viewer::DatagramMeter> {
        self.view
            .lock()
            .unwrap()
            .meter
            .as_ref()
            .map(super::metrics::Meter::datagram_meter)
    }

    fn session_capabilities(&self) -> &[quietdesk_core::capabilities::SessionCapability] {
        use quietdesk_core::capabilities::SessionCapability::*;
        if self.microphone.is_some() {
            &[
                SessionPermissions,
                TextChat,
                Annotation,
                IndependentAnnotations,
                SystemSummary,
                RecordingConsent,
                RemoteApplication,
                ApplicationOnly,
                SessionMicrophone,
            ]
        } else {
            &[
                SessionPermissions,
                TextChat,
                Annotation,
                IndependentAnnotations,
                SystemSummary,
                RecordingConsent,
                RemoteApplication,
                ApplicationOnly,
            ]
        }
    }
    fn requests_presentation_binding(&self) -> bool {
        true
    }
    fn collaboration_negotiated(
        &mut self,
        capabilities: &quietdesk_core::capabilities::SessionCapabilities,
    ) {
        let mut view = self.view.lock().unwrap();
        view.applications.capabilities(capabilities);
        if capabilities
            .supports(quietdesk_core::capabilities::SessionCapability::IndependentAnnotations)
        {
            view.board.independent_layers();
        }
        view.access.negotiated = capabilities
            .supports(quietdesk_core::capabilities::SessionCapability::SessionPermissions);
    }
    fn remote_application(
        &mut self,
        reply: &quietdesk_core::remote_application::ApplicationResponse,
        waiting: bool,
    ) {
        let mut view = self.view.lock().unwrap();
        view.applications.response(reply, waiting);
        view.tools.text.clear();
        if waiting {
            view.frame = None;
            self.staged = None;
            self.committed = None;
        }
    }
    fn remote_application_ready(&mut self) {
        self.view.lock().unwrap().applications.ready();
    }

    fn session_microphone(&mut self, peer: &quietdesk_core::peer::PeerHandle, body: Option<&[u8]>) {
        if let Some(microphone) = &mut self.microphone {
            microphone.update(peer, body);
        }
    }

    fn video_capabilities(&self) -> ViewerVideoCapabilities {
        ViewerVideoCapabilities {
            decoders: [VideoCodec::H264, VideoCodec::Hevc]
                .into_iter()
                .filter(|codec| unsafe {
                    qd_decoder_available(i32::from(*codec == VideoCodec::Hevc)) != 0
                })
                .map(|codec| DecoderCapability {
                    codec,
                    maximum_frame_rate: 30,
                    maximum_megabits: 20,
                })
                .collect(),
            main10_pq: false,
            display_refresh_hz: None,
        }
    }

    fn open_recording(
        &mut self,
        track: quietdesk_core::session_recording::RecordingTrack,
    ) -> Result<quietdesk_core::session_recording::RecordingWriter> {
        quietdesk_desktop_native::recording::open(track)
    }

    fn supports_audio_playback(&self) -> bool {
        self.audio_output.is_some()
    }

    fn start_audio_playback(&mut self, epoch: NonZeroU32, paused: bool) -> Result<AudioPlayback> {
        let output = self
            .audio_output
            .clone()
            .ok_or_else(|| DeskError::platform("系统声音不可用"))?;
        Ok(playback::start(epoch, paused, output))
    }

    fn collects_link_metrics(&self) -> bool {
        true
    }
    fn link_metrics(&mut self, metrics: quietdesk_core::viewer::LinkMetrics) {
        self.view
            .lock()
            .unwrap()
            .link
            .sample(std::time::Instant::now(), metrics);
    }

    fn video(&mut self, packet: VideoPacket) -> Result<()> {
        self.decode(packet, None)
    }

    fn media_receiving(&mut self, stream: Option<MediaStreamId>) {
        if self.receiving != stream {
            self.receiving = stream;
            self.decoder = None;
            self.staged = None;
        }
    }

    fn media_video(
        &mut self,
        packet: VideoPacket,
        stream: MediaStreamId,
        _first_in_stream: bool,
    ) -> Result<()> {
        self.decode(packet, Some(stream))
    }

    fn media_committed(&mut self, stream: MediaStreamId) -> Result<()> {
        self.committed = Some(stream);
        self.view.lock().unwrap().frame = self.staged.take();
        Ok(())
    }

    fn effect_reply(&mut self, reply: quietdesk_core::messages::SessionEffectsResult) {
        let mut view = self.view.lock().unwrap();
        if view.controls.protection.apply(&reply) {
            view.status = if reply.error.is_some() {
                view.text(
                    "权限或远端状态不允许更改隐私设置",
                    "Host could not apply privacy settings",
                )
            } else {
                view.controls
                    .protection
                    .shield()
                    .title(view.controls.english)
            }
            .into();
        }
    }
    fn quality_selection(
        &mut self,
        _: StreamSettings,
        _: Option<quietdesk_core::viewer::VideoScenario>,
        applied: bool,
    ) {
        let mut view = self.view.lock().unwrap();
        if std::mem::take(&mut view.controls.changing_quality) {
            view.status = if applied {
                view.text("画质设置已确认", "Quality settings confirmed")
            } else {
                view.text("未能切换画质", "Quality change failed")
            }
            .into();
        }
    }
    fn event(&mut self, event: ViewerEvent) {
        let mut view = self.view.lock().unwrap();
        view.observe(&event);
        view.board.observe(&event);
        let en = view.controls.english;
        if let ViewerEvent::Tool(tool) = &event {
            view.capture.observe(tool, en);
            view.observe_tools(tool);
        }
        let watch = self.view_only || view.controls.watch;
        match event {
            ViewerEvent::Connected {
                application_only,
                name,
                can_control,
                remote_audio,
                type_text,
                ..
            } => {
                view.applications
                    .connected(application_only, can_control, watch);
                view.connected = true;
                if let Some(meter) = &mut view.meter {
                    meter.connected = true;
                }
                view.host = name;
                view.can_control = can_control && !self.view_only;
                view.remote_audio = remote_audio;
                view.type_text = type_text;
                view.status.clear();
            }
            ViewerEvent::RoundTrip(ms) => {
                view.link.round_trip(std::time::Instant::now(), ms);
                if let Some(meter) = &mut view.meter {
                    meter.rtt(ms)
                }
            }
            ViewerEvent::Control(can_control) => {
                if !can_control {
                    view.tools.text.clear()
                }
                view.applications.input(can_control, watch);
                view.can_control = can_control && !self.view_only;
            }
            ViewerEvent::Tool(quietdesk_core::session_tools::SessionToolEvent::Permissions {
                snapshot,
                ..
            }) => {
                view.grants(snapshot);
                if let Some(command) = view.applications.permission(snapshot.permissions()) {
                    let _ = self.commands.send(command.into());
                }
            }
            ViewerEvent::TypeTextResult(result) => view.typing_result(&result),
            ViewerEvent::ClipboardText(text) if view.clipboard_allowed(false) => {
                view.clipboard = Some(text);
                view.status = view
                    .text(
                        "已收到远端文本 · 在工具中确认复制或按 Ctrl+Alt+Shift+5",
                        "Received remote text · Confirm in Tools or press Ctrl+Alt+Shift+5",
                    )
                    .into();
            }
            ViewerEvent::ClipboardStatus(status) => view.status = status,
            ViewerEvent::Audio {
                enabled,
                pending,
                error,
            } => {
                view.audio_enabled = enabled;
                view.audio_pending = pending;
                view.status = error.unwrap_or_default();
            }
            _ => {}
        }
    }
}

impl Frame {
    pub(super) fn preview(&self, limit: usize) -> Result<String> {
        let invalid = || DeskError::invalid("Invalid preview dimensions");
        if self.width < 2 || self.height < 2 || self.stride <= 0 || !(2..=480).contains(&limit) {
            return Err(invalid());
        }
        let (w, h, stride) = (
            self.width as usize,
            self.height as usize,
            self.stride as usize,
        );
        if w > StreamSettings::NATIVE_LONGEST_EDGE as usize
            || h > StreamSettings::NATIVE_LONGEST_EDGE as usize
            || stride < w * 4
            || stride.checked_mul(h) != Some(self.pixels.len())
        {
            return Err(invalid());
        }
        let edge = w.max(h);
        let scale = edge.min(limit);
        let (x_size, y_size) = ((w * scale / edge).max(2), (h * scale / edge).max(2));
        let mut pixels = Vec::with_capacity(x_size * y_size * 4);
        for row in 0..y_size {
            let start = row * h / y_size * stride;
            for col in 0..x_size {
                let p = start + col * w / x_size * 4;
                pixels.extend_from_slice(&self.pixels[p..p + 4]);
            }
        }
        quietdesk_desktop_native::wall::png_preview(&pixels, x_size, y_size, false)
    }
}
fn wall_frame(
    decoder: &mut Decoder,
    packet: VideoPacket,
    width: i32,
    height: i32,
) -> Result<Option<String>> {
    let mut result = None;
    decoder.decode(&packet.annex_b()?, packet.sequence, |_, frame| {
        result = Some(if frame.width != width || frame.height != height {
            Err(DeskError::invalid("Invalid screen wall frame"))
        } else {
            frame.preview(480)
        })
    })?;
    result.transpose()
}
pub(crate) async fn watch_wall(
    output: &quietdesk_desktop_native::wall::Output,
    viewer: quietdesk_core::screen_wall::Viewer,
) -> Result<()> {
    let edge = quietdesk_core::screen_wall::SETTINGS.longest_edge as i32;
    let mut decoder = Decoder::bounded(VideoCodec::H264, false, edge, i64::from(edge).pow(2))?;
    let (width, height) = (viewer.width as i32, viewer.height as i32);
    output
        .stream(viewer, |packet| {
            wall_frame(&mut decoder, packet, width, height)
        })
        .await
}
#[cfg(test)]
pub(super) fn check_wall_picture(packet: VideoPacket) {
    let mut decoder = Decoder::bounded(VideoCodec::H264, false, 480, 480 * 480).unwrap();
    let output = wall_frame(&mut decoder, packet.clone(), 32, 24)
        .unwrap()
        .unwrap();
    assert!(output.starts_with("iVBOR"));
    assert!(wall_frame(&mut decoder, packet, 24, 32).is_err());
    let frame = Frame {
        stream: None,
        pixels: vec![0xff; 64],
        width: 3,
        height: 2,
        stride: 32,
        decoder: "test",
    };
    assert!(frame.preview(480).is_ok());
    assert!(Frame { stride: 8, ..frame }.preview(480).is_err());
}

fn camera_frame(jpeg: &[u8], (w, h): (u16, u16)) -> Result<Frame> {
    unsafe extern "C" {
        fn qd_decode_camera(
            data: *const u8,
            length: i32,
            width: i32,
            height: i32,
            pixels: *mut u8,
            stride: i32,
        ) -> i32;
    }
    let invalid = || DeskError::invalid("Invalid camera image");
    if !(1..=640).contains(&w) || !(1..=640).contains(&h) || jpeg.len() > 96 * 1024 {
        return Err(invalid());
    }
    let (width, height) = (i32::from(w), i32::from(h));
    let stride = (width * 4 + 31) & !31;
    let mut pixels = vec![0u8; (stride * height) as usize + 64];
    if unsafe {
        qd_decode_camera(
            jpeg.as_ptr(),
            jpeg.len() as i32,
            width,
            height,
            pixels.as_mut_ptr(),
            stride,
        )
    } == 0
    {
        return Err(invalid());
    }
    pixels.truncate((stride * height) as usize);
    Ok(Frame {
        stream: None,
        pixels,
        width,
        height,
        stride,
        decoder: "JPEG",
    })
}
impl quietdesk_core::viewer::assistance::Platform for Platform {
    fn camera(&mut self, jpeg: &[u8], size: (u16, u16)) -> Result<()> {
        let frame = camera_frame(jpeg, size)?;
        let mut view = self.view.lock().unwrap();
        view.frame = Some(Arc::new(frame));
        if let Some(meter) = &mut view.meter {
            meter.frame();
        }
        Ok(())
    }
    fn assistance_state(&mut self, viewing: bool, control: bool, camera: bool) {
        let mut view = self.view.lock().unwrap();
        view.assist = Some(quietdesk_desktop_native::assistance::Media {
            viewing,
            control,
            camera,
        });
        view.can_control = viewing && control && !self.view_only;
        if !viewing {
            view.frame = None;
        }
    }
}
#[test]
fn bounded_camera_jpeg_decodes_rgba_only_at_the_announced_size() {
    let data = openssl::base64::decode_block(
        include_str!("../../../../protocol/fixtures/assist-camera.b64").trim(),
    )
    .unwrap();
    let frame = camera_frame(&data, (16, 12)).unwrap();
    assert!(frame.pixels[2] > frame.pixels[0] && frame.pixels[3] == 255);
    assert!(camera_frame(&data, (15, 12)).is_err());
    assert!(camera_frame(&data, (65535, 65535)).is_err());
    assert!(camera_frame(&data[..2], (16, 12)).is_err());
}
