//! H.264, HEVC and AV1 through Windows Media Foundation transforms.

use super::gpu_viewer::{DecoderDevice, Surface};
use super::util::failed;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::messages::{StreamSettings, VideoCodec};
use quietdesk_core::pixel::{Nv12Color, Plane};
use quietdesk_core::video::{EncodedFrame, FrameAssembler, h264_sps_is_display_p3};
use std::mem::ManuallyDrop;
use windows::Win32::Foundation::{E_INVALIDARG, S_OK};
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance, CoTaskMemFree};
use windows::Win32::System::Variant::VARIANT;
use windows::core::{GUID, HRESULT, Interface};

#[path = "codec_hardware.rs"]
mod hardware;
pub(super) use hardware::{HardwareEncoder, encoder_texture};

/// Media Foundation for the current process, shut down when dropped.
pub struct MediaFoundation;

impl MediaFoundation {
    pub fn start() -> Result<Self> {
        unsafe { MFStartup(MF_VERSION, MFSTARTUP_FULL) }.map_err(failed("启动 Media Foundation"))?;
        // Stopping the platform after every session leaves some of its work queue handles behind, so the
        // first start holds a reference of its own and later sessions only add to it.
        static KEPT: std::sync::Once = std::sync::Once::new();
        KEPT.call_once(|| {
            let _ = unsafe { MFStartup(MF_VERSION, MFSTARTUP_FULL) };
        });
        Ok(Self)
    }
}

impl Drop for MediaFoundation {
    fn drop(&mut self) {
        let _ = unsafe { MFShutdown() };
    }
}

fn pack(high: u32, low: u32) -> u64 {
    u64::from(high) << 32 | u64::from(low)
}

unsafe fn video_type(subtype: &GUID) -> windows::core::Result<IMFMediaType> {
    unsafe {
        let media_type = MFCreateMediaType()?;
        media_type.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
        media_type.SetGUID(&MF_MT_SUBTYPE, subtype)?;
        Ok(media_type)
    }
}

unsafe fn sample_with(bytes: &[u8], time: i64, duration: i64) -> windows::core::Result<IMFSample> {
    unsafe {
        let buffer = MFCreateMemoryBuffer(bytes.len() as u32)?;
        let mut data = std::ptr::null_mut();
        buffer.Lock(&mut data, None, None)?;
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), data, bytes.len());
        buffer.Unlock()?;
        buffer.SetCurrentLength(bytes.len() as u32)?;
        let sample = MFCreateSample()?;
        sample.AddBuffer(&buffer)?;
        sample.SetSampleTime(time)?;
        sample.SetSampleDuration(duration)?;
        Ok(sample)
    }
}

const MAXIMUM_OUTPUT_BYTES: u32 = 128 * 1024 * 1024;

/// One `ProcessOutput` call. `Ok(None)` means the transform wants more input.
unsafe fn take_output(transform: &IMFTransform, stream: u32) -> windows::core::Result<Option<IMFSample>> {
    unsafe {
        let info = transform.GetOutputStreamInfo(stream)?;
        let provides = info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES.0) as u32 != 0;
        let own = if provides {
            None
        } else {
            let sample = MFCreateSample()?;
            let capacity = info.cbSize.max(1 << 16);
            if capacity > MAXIMUM_OUTPUT_BYTES {
                return Err(E_INVALIDARG.into());
            }
            let buffer = if info.cbAlignment != 0 { MFCreateAlignedMemoryBuffer(capacity, info.cbAlignment)? } else { MFCreateMemoryBuffer(capacity)? };
            sample.AddBuffer(&buffer)?;
            Some(sample)
        };
        let mut output = MFT_OUTPUT_DATA_BUFFER { dwStreamID: stream, pSample: ManuallyDrop::new(own), dwStatus: 0, pEvents: ManuallyDrop::new(None) };
        let mut status = 0;
        let result = transform.ProcessOutput(0, std::slice::from_mut(&mut output), &mut status);
        let sample = ManuallyDrop::take(&mut output.pSample);
        ManuallyDrop::drop(&mut output.pEvents);
        let no_sample = MFT_OUTPUT_DATA_BUFFER_NO_SAMPLE.0 as u32;
        match result {
            Ok(()) if output.dwStatus & no_sample == no_sample => Ok(None),
            Ok(()) => Ok(sample),
            Err(error) if error.code() == MF_E_TRANSFORM_NEED_MORE_INPUT => Ok(None),
            Err(error) => Err(error),
        }
    }
}

fn valid_output_range(data: *const u8, capacity: u32, length: u32) -> bool {
    length == 0 || (!data.is_null() && length <= capacity && length <= MAXIMUM_OUTPUT_BYTES && data.addr().checked_add(length as usize).is_some())
}

/// Keep the buffer locked for the entire borrow, including callbacks and error paths.
struct LockedOutput {
    buffer: IMFMediaBuffer,
    data: *const u8,
    length: u32,
}

impl LockedOutput {
    fn new(sample: &IMFSample) -> windows::core::Result<Self> {
        unsafe {
            // A transform can provide its own buffers. Bound the copy before joining them,
            // then check the actual region reported by Lock before constructing a slice.
            if sample.GetTotalLength()? > MAXIMUM_OUTPUT_BYTES {
                return Err(E_INVALIDARG.into());
            }
            let buffer = sample.ConvertToContiguousBuffer()?;
            let (mut data, mut capacity, mut length) = (std::ptr::null_mut(), 0, 0);
            buffer.Lock(&mut data, Some(&mut capacity), Some(&mut length))?;
            let locked = Self { buffer, data, length };
            if !valid_output_range(data, capacity, length) {
                return Err(E_INVALIDARG.into());
            }
            Ok(locked)
        }
    }

    fn bytes(&self) -> &[u8] {
        if self.length == 0 { &[] } else { unsafe { std::slice::from_raw_parts(self.data, self.length as usize) } }
    }
}

impl Drop for LockedOutput {
    fn drop(&mut self) {
        let _ = unsafe { self.buffer.Unlock() };
    }
}

fn encoder_rate(settings: StreamSettings) -> (u32, u32) {
    (settings.frames_per_second.clamp(1, 60) as u32, (settings.megabits.clamp(1, 100) * 1_000_000) as u32)
}

fn encoder_options(rate: u32, bits: u32) -> [(&'static str, &'static GUID, VARIANT); 6] {
    [
        ("low latency", &CODECAPI_AVLowLatencyMode, VARIANT::from(true)),
        ("constant bit rate", &CODECAPI_AVEncCommonRateControlMode, VARIANT::from(eAVEncCommonRateControlMode_CBR.0 as u32)),
        ("bit rate", &CODECAPI_AVEncCommonMeanBitRate, VARIANT::from(bits)),
        ("buffer size", &CODECAPI_AVEncCommonBufferSize, VARIANT::from((bits / 1_000_000) * 39_062)),
        ("no B frames", &CODECAPI_AVEncMPVDefaultBPictureCount, VARIANT::from(0u32)),
        ("keyframe distance", &CODECAPI_AVEncMPVGOPSize, VARIANT::from(rate * 3600)),
    ]
}

fn codec_option(control: &ICodecAPI, name: &GUID, value: &VARIANT) -> HRESULT {
    unsafe { (control.vtable().SetValue)(control.as_raw(), name, value) }
}

fn set_encoder_bitrate(control: &ICodecAPI, megabits: i64) -> Result<()> {
    // SetValue may return S_FALSE for a read-only property.
    let status = codec_option(control, &CODECAPI_AVEncCommonMeanBitRate, &VARIANT::from((megabits * 1_000_000) as u32));
    if status != S_OK {
        return Err(DeskError::platform(format!("编码器未接受动态码率：{status:?}")));
    }
    let buffer = VARIANT::from(megabits.clamp(1, 100) as u32 * 39_062);
    let status = codec_option(control, &CODECAPI_AVEncCommonBufferSize, &buffer);
    if status != S_OK {
        log::debug!("encoder buffer size was not accepted: {status:?}");
    }
    Ok(())
}

fn compressed_subtype(codec: VideoCodec) -> &'static GUID {
    match codec {
        VideoCodec::Hevc => &MFVideoFormat_HEVC,
        VideoCodec::Av1 => &MFVideoFormat_AV1,
        _ => &MFVideoFormat_H264,
    }
}

fn hevc_profile(main10_pq: bool) -> u32 {
    (if main10_pq { eAVEncH265VProfile_Main_420_10 } else { eAVEncH265VProfile_Main_420_8 }).0 as u32
}

fn encoder_profile(codec: VideoCodec) -> u32 {
    match codec {
        VideoCodec::Hevc => eAVEncH265VProfile_Main_420_8.0 as u32,
        VideoCodec::Av1 => eAVEncAV1VProfile_Main_420_8.0 as u32,
        _ => eAVEncH264VProfile_High.0 as u32,
    }
}

fn transform_name(activate: &IMFActivate) -> Option<String> {
    unsafe {
        let length = activate.GetStringLength(&MFT_FRIENDLY_NAME_Attribute).ok()?;
        if length > 256 {
            return None;
        }
        let mut buffer = vec![0; length as usize + 1];
        activate.GetString(&MFT_FRIENDLY_NAME_Attribute, &mut buffer, None).ok()?;
        Some(String::from_utf16_lossy(&buffer[..length as usize]))
    }
}

unsafe fn encoder_types(
    width: u32,
    height: u32,
    rate: u32,
    bits: u32,
    codec: VideoCodec,
    main10_pq: bool,
) -> windows::core::Result<(IMFMediaType, IMFMediaType)> {
    unsafe {
        let output = video_type(compressed_subtype(codec))?;
        output.SetUINT32(&MF_MT_AVG_BITRATE, bits)?;
        output.SetUINT32(&MF_MT_MPEG2_PROFILE, if main10_pq { hevc_profile(true) } else { encoder_profile(codec) })?;
        let input = video_type(if main10_pq { &MFVideoFormat_P010 } else { &MFVideoFormat_NV12 })?;
        for media_type in [&output, &input] {
            media_type.SetUINT64(&MF_MT_FRAME_SIZE, pack(width, height))?;
            media_type.SetUINT64(&MF_MT_FRAME_RATE, pack(rate, 1))?;
            media_type.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pack(1, 1))?;
            media_type.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
            media_type.SetUINT32(&MF_MT_VIDEO_PRIMARIES, if main10_pq { MF_VIDEO_PRIMARIES_DISPLAY_P3 } else { MFVideoPrimaries_BT709.0 as u32 })?;
            media_type.SetUINT32(&MF_MT_TRANSFER_FUNCTION, (if main10_pq { MFVideoTransFunc_2084 } else { MFVideoTransFunc_709 }).0 as u32)?;
            media_type.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
            media_type.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, (if main10_pq { MFNominalRange_0_255 } else { MFNominalRange_16_235 }).0 as u32)?;
        }
        Ok((input, output))
    }
}

unsafe fn load_parameter_sets(transform: &IMFTransform, stream: u32, assembler: &mut FrameAssembler) {
    unsafe {
        let Ok(current) = transform.GetOutputCurrentType(stream) else { return };
        let Ok(size) = current.GetBlobSize(&MF_MT_MPEG_SEQUENCE_HEADER) else { return };
        if size == 0 || size as usize > quietdesk_core::wire::MAXIMUM_MESSAGE_BYTES {
            return;
        }
        let mut storage = vec![0; size as usize];
        let mut written = 0;
        if current.GetBlob(&MF_MT_MPEG_SEQUENCE_HEADER, &mut storage, Some(&mut written)).is_ok()
            && written != 0
            && let Some(bytes) = storage.get(..written as usize)
        {
            assembler.set_parameter_sets(bytes);
        }
    }
}

unsafe fn assemble_output(transform: &IMFTransform, stream: u32, assembler: &mut FrameAssembler, output: IMFSample) -> Result<Option<EncodedFrame>> {
    unsafe {
        let locked = LockedOutput::new(&output).map_err(failed("读取编码输出"))?;
        let bytes = locked.bytes();
        match assembler.assemble(bytes) {
            // Some AVC drivers publish their first SPS/PPS only after emitting the first frame.
            Err(_) if matches!(assembler.codec(), VideoCodec::H264 | VideoCodec::Av1) => {
                load_parameter_sets(transform, stream, assembler);
                assembler.assemble(bytes)
            }
            result => result,
        }
    }
}

fn drain_access_units<T>(
    mut next: impl FnMut() -> Result<Option<T>>,
    mut assemble: impl FnMut(T) -> Result<Option<EncodedFrame>>,
    frames: &mut Vec<EncodedFrame>,
) -> Result<()> {
    for _ in 0..64 {
        let Some(sample) = next()? else { return Ok(()) };
        frames.extend(assemble(sample)?);
    }
    Err(DeskError::platform("视频编码器单次输出过多"))
}

/// The Microsoft software H.264 encoder in low-latency mode.
pub struct H264Encoder {
    transform: IMFTransform,
    control: Option<ICodecAPI>,
    assembler: FrameAssembler,
    clock: crate::capture_policy::SampleClock,
    key_frame_wanted: bool,
    /// Frames taken in that have not come out yet.
    pending: u32,
    size: (u32, u32),
    settings: StreamSettings,
}

// Used by the capture thread alone.
unsafe impl Send for H264Encoder {}

impl H264Encoder {
    pub fn new(width: u32, height: u32, settings: StreamSettings) -> Result<Self> {
        let (rate, bits) = encoder_rate(settings);
        unsafe {
            let transform: IMFTransform = CoCreateInstance(&CLSID_MSH264EncoderMFT, None, CLSCTX_INPROC_SERVER).map_err(failed("创建 H.264 编码器"))?;
            // The encoder reads these when its output type is set; set later, low-latency mode is ignored and
            // it holds more than a dozen frames back before the first one comes out.
            let control = transform.cast::<ICodecAPI>().ok();
            if let Some(control) = &control {
                let _ = codec_option(control, &CODECAPI_AVEncH264CABACEnable, &VARIANT::from(true));
                for (label, name, value) in encoder_options(rate, bits) {
                    let status = codec_option(control, name, &value);
                    if name == &CODECAPI_AVEncCommonBufferSize && status != S_OK {
                        log::debug!("encoder buffer size was not accepted: {status:?}");
                    } else if let Err(error) = status.ok() {
                        log::warn!("encoder option {label} was not accepted: {error}");
                    }
                }
            }
            let configure = || -> windows::core::Result<()> {
                let (input, output) = encoder_types(width, height, rate, bits, VideoCodec::H264, false)?;
                // The encoder accepts an input type only once it knows what it will produce.
                transform.SetOutputType(0, &output, 0)?;
                transform.SetInputType(0, &input, 0)
            };
            configure().map_err(failed(&format!("配置 H.264 编码器（{width}×{height}）")))?;
            if let Some(control) = &control {
                let _ = codec_option(control, &CODECAPI_AVEncH264CABACEnable, &VARIANT::from(true));
            }
            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0).map_err(failed("启动 H.264 编码器"))?;
            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0).map_err(failed("启动 H.264 编码器"))?;
            Ok(Self {
                transform,
                control,
                assembler: FrameAssembler::default(),
                clock: crate::capture_policy::SampleClock::new(rate),
                key_frame_wanted: false,
                pending: 0,
                size: (width, height),
                settings,
            })
        }
    }

    pub fn set_bitrate(&mut self, megabits: i64) -> Result<()> {
        let control = self.control.as_ref().ok_or_else(|| DeskError::platform("编码器不支持动态码率"))?;
        set_encoder_bitrate(control, megabits)?;
        self.settings.megabits = megabits;
        Ok(())
    }

    pub fn request_key_frame(&mut self) {
        self.key_frame_wanted = true;
    }

    /// Frames the encoder has taken without producing their output yet; none for a low-latency encoder.
    pub fn pending(&self) -> u32 {
        self.pending
    }

    /// Starts the encoder over. The first frame of a new encoder is a keyframe on every implementation.
    pub fn restart(&mut self) -> Result<()> {
        *self = Self::new(self.size.0, self.size.1, self.settings)?;
        Ok(())
    }

    /// Encodes one NV12 frame and replaces the output buffer with all access units available in order.
    pub fn encode(&mut self, nv12: &[u8], frames: &mut Vec<EncodedFrame>) -> Result<()> {
        frames.clear();
        unsafe {
            if std::mem::take(&mut self.key_frame_wanted) && !self.clock.first_frame() {
                let request = VARIANT::from(1u32);
                let forced = self
                    .control
                    .as_ref()
                    .is_some_and(|control| control.SetValue(&CODECAPI_AVEncVideoForceKeyFrame, std::ptr::from_ref(&request).cast()).is_ok());
                if !forced {
                    log::info!("the encoder has no on-demand keyframes, starting it over for one");
                    self.restart()?;
                }
            }
            let sample = sample_with(nv12, self.clock.submit(std::time::Instant::now()), self.clock.frame_duration).map_err(failed("准备编码输入"))?;

            self.transform.ProcessInput(0, &sample, 0).map_err(failed("提交编码输入"))?;
            self.pending += 1;
            let transform = &self.transform;
            let assembler = &mut self.assembler;
            let result = drain_access_units(
                || take_output(transform, 0).map_err(failed("读取编码输出")),
                |output| assemble_output(transform, 0, assembler, output),
                frames,
            );
            self.pending = self.pending.saturating_sub(frames.len() as u32);
            if result.is_err() {
                frames.clear();
            }
            result
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn output_ranges_must_fit_the_lock_and_the_video_buffer_limit() {
        let data = [1, 2, 3, 4u8];
        let pointer = data.as_ptr();
        assert!(valid_output_range(std::ptr::null(), 0, 0));
        assert!(valid_output_range(pointer, 4, 4));
        assert!(valid_output_range(pointer, 4, 2));
        assert!(valid_output_range(pointer, u32::MAX, MAXIMUM_OUTPUT_BYTES));
        assert!(!valid_output_range(std::ptr::null(), 4, 1));
        assert!(!valid_output_range(pointer, 3, 4));
        assert!(!valid_output_range(pointer, u32::MAX, MAXIMUM_OUTPUT_BYTES + 1));
        assert!(!valid_output_range(std::ptr::without_provenance(usize::MAX - 1), 4, 4));
    }

    #[test]
    fn locked_output_reads_only_written_bytes_and_releases_the_buffer() {
        let _com = super::super::util::Com::enter();
        let _media = MediaFoundation::start().unwrap();
        unsafe {
            let sample = sample_with(&[1, 2, 3, 4], 0, 1).unwrap();
            let buffer = sample.GetBufferByIndex(0).unwrap();
            buffer.SetCurrentLength(2).unwrap();
            assert_eq!(LockedOutput::new(&sample).unwrap().bytes(), [1, 2]);
            buffer.SetCurrentLength(0).unwrap();
            assert!(LockedOutput::new(&sample).unwrap().bytes().is_empty());
        }
    }

    #[test]
    fn a_driver_repeating_only_metadata_cannot_hold_the_capture_worker() {
        let mut outputs = Vec::new();
        assert!(drain_access_units(|| Ok(Some(())), |_| Ok(None), &mut outputs).is_err());
        assert!(outputs.is_empty());
    }

    #[test]
    fn a_batched_encoder_output_retains_the_idr_and_each_prediction_in_order() {
        let metadata: &[u8] = &[0, 0, 1, 0x67, 1, 0, 0, 1, 0x68, 2];
        let idr: &[u8] = &[0, 0, 1, 0x65, 3];
        let first_prediction: &[u8] = &[0, 0, 1, 0x41, 4];
        let next_prediction: &[u8] = &[0, 0, 1, 0x41, 5];
        let mut samples = [metadata, idr, first_prediction, next_prediction].into_iter();
        let mut assembler = FrameAssembler::default();
        let mut frames = Vec::new();

        drain_access_units(|| Ok(samples.next()), |sample| assembler.assemble(sample), &mut frames).unwrap();

        assert_eq!(frames.iter().map(|frame| frame.avcc[5]).collect::<Vec<_>>(), [3, 4, 5]);
        assert!(frames[0].is_key_frame());
        assert_eq!(frames[0].sps, [0x67, 1]);
        assert_eq!(frames[0].pps, [0x68, 2]);
    }
}

/// A decoded picture, valid during the callback that receives it.
pub struct Picture<'a> {
    pub sample_time: Option<i64>,
    pub luma: Plane<'a>,
    pub chroma: Plane<'a>,
    pub width: usize,
    pub height: usize,
    pub color: Nv12Color,
    pub main10_pq: bool,
}

#[derive(Clone, Copy, Default)]
struct Layout {
    width: usize,
    height: usize,
    coded_height: usize,
    stride: usize,
    color: Option<Nv12Color>,
}

// MFVideoPrimaries_Display_P3 in mfobjects.h is newer than the pinned windows metadata.
const MF_VIDEO_PRIMARIES_DISPLAY_P3: u32 = 13;

fn decoded_nv12_color(output: &IMFMediaType) -> Option<Nv12Color> {
    let mut complete = true;
    for (key, expected) in [
        (&MF_MT_VIDEO_PRIMARIES, MF_VIDEO_PRIMARIES_DISPLAY_P3),
        (&MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_sRGB.0 as u32),
        (&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32),
        (&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32),
    ] {
        match unsafe { output.GetUINT32(key).ok() } {
            None | Some(0) => complete = false,
            Some(value) if value == expected => {}
            Some(_) => return Some(Nv12Color::Bt709),
        }
    }
    // A partial type permits the in-band SPS hint only when each reported attribute agrees with it.
    complete.then_some(Nv12Color::DisplayP3)
}

#[cfg(test)]
mod decoder_tests {
    use super::*;

    #[test]
    fn output_color_requires_matching_display_p3_metadata() {
        let _com = super::super::util::Com::enter();
        let _media = MediaFoundation::start().unwrap();
        unsafe {
            let output = video_type(&MFVideoFormat_NV12).unwrap();
            assert_eq!(decoded_nv12_color(&output), None);
            output.SetUINT32(&MF_MT_VIDEO_PRIMARIES, MF_VIDEO_PRIMARIES_DISPLAY_P3).unwrap();
            output.SetUINT32(&MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_sRGB.0 as u32).unwrap();
            output.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32).unwrap();
            output.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32).unwrap();
            assert_eq!(decoded_nv12_color(&output), Some(Nv12Color::DisplayP3));
            output.SetUINT32(&MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709.0 as u32).unwrap();
            assert_eq!(decoded_nv12_color(&output), Some(Nv12Color::Bt709));
        }
    }
}

pub(super) enum DecodedPicture<'a> {
    Pixels(Picture<'a>),
    Texture { surface: std::sync::Arc<Surface>, size: (usize, usize), time: Option<i64>, converting: std::time::Instant },
}

impl DecodedPicture<'_> {
    pub(super) fn time(&self) -> Option<i64> {
        match self {
            Self::Pixels(picture) => picture.sample_time,
            Self::Texture { time, .. } => *time,
        }
    }
}

/// The ordinary path produces system memory. Interactive viewers may
/// negotiate D3D11 surfaces on a fresh transform at a stream boundary.
pub struct VideoDecoder {
    transform: IMFTransform,
    gpu: Option<DecoderDevice>,
    layout: Layout,
    next_sample_time: i64,
    sps: Vec<u8>,
    sps_color: Nv12Color,
    pub(super) main10_pq: bool,
}

// Used by the decode thread alone.
unsafe impl Send for VideoDecoder {}

impl VideoDecoder {
    // Input times identify pictures. The sender paces presentation, so this clock is independent
    // of screen capture rate. MFTs that synthesize output times use the input type's frame rate.
    const CLOCK_RATE: u32 = 30;
    const SAMPLE_DURATION: i64 = 10_000_000 / Self::CLOCK_RATE as i64;

    pub fn new() -> Result<Self> {
        let transform = unsafe { CoCreateInstance(&CLSID_MSH264DecoderMFT, None, CLSCTX_INPROC_SERVER) }.map_err(failed("创建 H.264 解码器"))?;
        Self::configure(transform, VideoCodec::H264, false, None)
    }

    pub(super) fn open_codec(activate: &IMFActivate, codec: VideoCodec, main10_pq: bool) -> Result<Self> {
        let transform = unsafe { activate.ActivateObject() }.map_err(failed("创建视频解码器"))?;
        // Give each media epoch its own transform, even when the activation object is reused.
        unsafe { activate.DetachObject() }.map_err(failed("分离视频解码器"))?;
        Self::configure(transform, codec, main10_pq, None)
    }

    pub(super) fn gpu(codec: VideoCodec, activate: Option<&IMFActivate>) -> Result<Self> {
        if !matches!(codec, VideoCodec::H264 | VideoCodec::Hevc | VideoCodec::Av1) {
            return Err(DeskError::platform("不支持的 GPU 解码格式"));
        }
        let transform: IMFTransform = if codec == VideoCodec::H264 {
            unsafe { CoCreateInstance(&CLSID_MSH264DecoderMFT, None, CLSCTX_INPROC_SERVER) }.map_err(failed("创建硬件视频解码器"))?
        } else {
            let activate = activate.ok_or_else(|| DeskError::platform("硬件视频解码器不可用"))?;
            let transform = unsafe { activate.ActivateObject() }.map_err(failed("创建硬件视频解码器"))?;
            unsafe { activate.DetachObject() }.map_err(failed("分离硬件视频解码器"))?;
            transform
        };
        let device = DecoderDevice::bind(&transform)?;
        Self::configure(transform, codec, false, Some(device))
    }

    pub(super) fn gpu_bound(&self) -> bool {
        self.gpu.is_some()
    }

    pub(super) fn probe_codec(codec: VideoCodec, main10_pq: bool, mut render: impl FnMut(Picture) -> bool) -> Option<IMFActivate> {
        let probe = match codec {
            VideoCodec::Hevc if main10_pq => &include_bytes!("../../../core/src/video/fixtures/main10-p3-pq.hevc")[..],
            VideoCodec::Hevc => &include_bytes!("../../../../android/app/src/main/res/raw/viewer_hevc_probe.hevc")[..],
            VideoCodec::Av1 => &include_bytes!("../../../../android/app/src/main/res/raw/viewer_av1_probe.obu")[..],
            _ => return None,
        };
        let input = MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: *compressed_subtype(codec) };
        let output = MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: if main10_pq { MFVideoFormat_P010 } else { MFVideoFormat_NV12 } };
        let candidates = unsafe {
            let (mut registrations, mut count) = (std::ptr::null_mut(), 0);
            MFTEnumEx(
                MFT_CATEGORY_VIDEO_DECODER,
                MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER,
                Some(&input),
                Some(&output),
                &mut registrations,
                &mut count,
            )
            .ok()?;
            let candidates = if count == 0 {
                Vec::new()
            } else {
                std::slice::from_raw_parts_mut(registrations, count as usize).iter_mut().filter_map(Option::take).collect()
            };
            CoTaskMemFree(Some(registrations.cast()));
            candidates
        };
        candidates.into_iter().find(|activate| {
            let Ok(mut decoder) = Self::open_codec(activate, codec, main10_pq) else { return false };
            let mut usable = false;
            let time = decoder.next_sample_time();
            let edge = if main10_pq { 64 } else { 128 };
            let result = decoder.decode(probe, &[], |picture| {
                usable |= picture.sample_time == Some(time) && (picture.width, picture.height) == (edge, edge) && render(picture);
            });
            if result.is_ok() && usable {
                log::info!("Media Foundation {codec:?} decoder {:?} produced its opening picture (Main10 PQ: {main10_pq})", transform_name(activate));
                return true;
            }
            false
        })
    }

    fn configure(transform: IMFTransform, codec: VideoCodec, main10_pq: bool, gpu: Option<DecoderDevice>) -> Result<Self> {
        unsafe {
            // Without this the decoder holds frames back for reordering the stream never uses.
            let attributes = transform.GetAttributes().ok();
            let attribute_set = attributes.as_ref().is_some_and(|attributes| attributes.SetUINT32(&MF_LOW_LATENCY, 1).is_ok());
            let control = transform.cast::<ICodecAPI>().ok();
            let codec_set = control.as_ref().is_some_and(|control| {
                // The Microsoft H.264 decoder expects VT_UI4 for this option.
                codec_option(control, &CODECAPI_AVLowLatencyMode, &VARIANT::from(1u32)) == S_OK
            });
            let input = video_type(match codec {
                VideoCodec::H264 => &MFVideoFormat_H264,
                VideoCodec::Hevc => &MFVideoFormat_HEVC,
                VideoCodec::Av1 => &MFVideoFormat_AV1,
                _ => return Err(DeskError::platform("不支持的视频解码格式")),
            })
            .map_err(failed("配置视频解码器"))?;
            if codec == VideoCodec::Hevc {
                input.SetUINT32(&MF_MT_MPEG2_PROFILE, hevc_profile(main10_pq)).map_err(failed("配置 HEVC Main"))?;
            }
            input.SetUINT64(&MF_MT_FRAME_RATE, pack(Self::CLOCK_RATE, 1)).map_err(failed("配置解码时间基准"))?;
            transform.SetInputType(0, &input, 0).map_err(failed("配置 视频解码器"))?;
            let mut decoder = Self { transform, gpu, layout: Layout::default(), next_sample_time: 0, sps: Vec::new(), sps_color: Nv12Color::Bt709, main10_pq };
            decoder.choose_output().map_err(failed("配置 视频解码输出"))?;
            decoder.transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0).map_err(failed("启动 视频解码器"))?;
            decoder.transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0).map_err(failed("启动 视频解码器"))?;
            let attribute_value = attributes.and_then(|attributes| attributes.GetUINT32(&MF_LOW_LATENCY).ok());
            let codec_value = control.and_then(|control| control.GetValue(&CODECAPI_AVLowLatencyMode).ok()).and_then(|value| u32::try_from(&value).ok());
            if !(attribute_set || codec_set) || codec_value.or(attribute_value) != Some(1) {
                log::warn!(
                    "{codec:?} decoder low latency unconfirmed: attribute_set={attribute_set} codec_set={codec_set} attribute={attribute_value:?} codec={codec_value:?}"
                );
            }
            Ok(decoder)
        }
    }

    /// Selects NV12 among the output types and reads where the picture lies in the buffers it describes.
    unsafe fn choose_output(&mut self) -> windows::core::Result<()> {
        unsafe {
            let subtype = if self.main10_pq { MFVideoFormat_P010 } else { MFVideoFormat_NV12 };
            let mut index = 0;
            let output = loop {
                let candidate = self.transform.GetOutputAvailableType(0, index)?;
                if candidate.GetGUID(&MF_MT_SUBTYPE)? == subtype {
                    break candidate;
                }
                index += 1;
            };
            self.transform.SetOutputType(0, &output, 0)?;
            let current_type = self.transform.GetOutputCurrentType(0);
            let actual = current_type.as_ref().unwrap_or(&output);
            let color = if self.main10_pq { None } else { decoded_nv12_color(actual) };
            let size = output.GetUINT64(&MF_MT_FRAME_SIZE).unwrap_or(0);
            let (coded_width, coded_height) = ((size >> 32) as usize, (size & 0xFFFF_FFFF) as usize);
            // The coded size is padded to whole macroblocks; the aperture is the picture inside it.
            let mut area = MFVideoArea::default();
            let aperture = output.GetBlob(
                &MF_MT_MINIMUM_DISPLAY_APERTURE,
                std::slice::from_raw_parts_mut(std::ptr::from_mut(&mut area).cast(), size_of::<MFVideoArea>()),
                None,
            );
            let (width, height) = match aperture {
                Ok(()) if area.Area.cx > 0 && area.Area.cy > 0 => (area.Area.cx as usize, area.Area.cy as usize),
                _ => (coded_width, coded_height),
            };
            if self.gpu.is_some() && (area.OffsetX.value != 0 || area.OffsetX.fract != 0 || area.OffsetY.value != 0 || area.OffsetY.fract != 0) {
                return Err(E_INVALIDARG.into());
            }
            let row_bytes = coded_width * if self.main10_pq { 2 } else { 1 };
            let stride = output.GetUINT32(&MF_MT_DEFAULT_STRIDE).map_or(row_bytes, |stride| (stride as i32).unsigned_abs() as usize);
            let maximum_edge = StreamSettings::NATIVE_LONGEST_EDGE as usize;
            if coded_width > maximum_edge
                || coded_height > maximum_edge
                || width > coded_width
                || height > coded_height
                || width * height > StreamSettings::MAXIMUM_PIXELS
                || stride > 2 * maximum_edge
            {
                return Err(E_INVALIDARG.into());
            }
            self.layout = Layout { width: width / 2 * 2, height: height / 2 * 2, coded_height, stride: stride.max(row_bytes), color };
            Ok(())
        }
    }

    pub fn next_sample_time(&self) -> i64 {
        self.next_sample_time
    }

    fn observe_sps(&mut self, sps: &[u8]) {
        if !sps.is_empty() && sps != self.sps {
            self.sps_color = if h264_sps_is_display_p3(sps) { Nv12Color::DisplayP3 } else { Nv12Color::Bt709 };
            self.sps.clear();
            self.sps.extend_from_slice(sps);
        }
    }

    /// Decodes one access unit and hands every picture it completes to `picture`.
    pub fn decode(&mut self, annex_b: &[u8], sps: &[u8], mut picture: impl FnMut(Picture)) -> Result<()> {
        if self.gpu_bound() {
            return Err(DeskError::platform("此解码器需要纹理输出"));
        }
        self.decode_media(annex_b, sps, |output| {
            if let DecodedPicture::Pixels(pixels) = output {
                picture(pixels);
            }
        })
    }

    pub(super) fn decode_media(&mut self, annex_b: &[u8], sps: &[u8], mut picture: impl FnMut(DecodedPicture)) -> Result<()> {
        unsafe {
            let sample = sample_with(annex_b, self.next_sample_time, Self::SAMPLE_DURATION).map_err(failed("准备解码输入"))?;
            self.next_sample_time += Self::SAMPLE_DURATION;
            let mut submitted = false;
            // Driver events may repeatedly report a format change without ever
            // consuming a sample. Bound the drain even on a broken transform.
            for _ in 0..64 {
                if !submitted {
                    match self.transform.ProcessInput(0, &sample, 0) {
                        Ok(()) => {
                            submitted = true;
                            self.observe_sps(sps);
                        }
                        // The decoder first wants its finished pictures collected.
                        Err(error) if error.code() == MF_E_NOTACCEPTING => {}
                        Err(error) => return Err(failed("提交解码输入")(error)),
                    }
                }
                let output = match take_output(&self.transform, 0) {
                    Ok(Some(output)) => output,
                    Ok(None) if submitted => return Ok(()),
                    Ok(None) => return Err(DeskError::platform("视频解码器既不接受输入也没有输出")),
                    Err(error) if error.code() == MF_E_TRANSFORM_STREAM_CHANGE => {
                        self.choose_output().map_err(failed("更新解码输出格式"))?;
                        continue;
                    }
                    Err(error) => return Err(failed("读取解码输出")(error)),
                };
                let layout = self.layout;
                if layout.width < 2 || layout.height < 2 {
                    continue;
                }
                let sample_time = output.GetSampleTime().ok();
                let color = layout.color.unwrap_or(self.sps_color);
                if let Some(gpu) = &mut self.gpu {
                    if color != Nv12Color::Bt709 || self.main10_pq {
                        return Err(DeskError::platform("此色彩模式需要兼容解码"));
                    }
                    let converting = std::time::Instant::now();
                    let surface = gpu.convert(&output, (layout.width as u32, layout.height as u32)).map_err(failed("转换解码纹理"))?;
                    picture(DecodedPicture::Texture { surface, size: (layout.width, layout.height), time: sample_time, converting });
                    continue;
                }
                let locked = LockedOutput::new(&output).map_err(failed("读取解码输出"))?;
                let bytes = locked.bytes();
                let chroma_start = layout.stride * layout.coded_height;
                let row_bytes = layout.width * if self.main10_pq { 2 } else { 1 };
                if bytes.len() >= chroma_start + layout.stride * (layout.height / 2 - 1) + row_bytes {
                    picture(DecodedPicture::Pixels(Picture {
                        sample_time,
                        luma: Plane { data: &bytes[..chroma_start], stride: layout.stride },
                        chroma: Plane { data: &bytes[chroma_start..], stride: layout.stride },
                        width: layout.width,
                        height: layout.height,
                        color,
                        main10_pq: self.main10_pq,
                    }));
                } else {
                    log::warn!(
                        "decoded buffer of {} bytes does not hold a {}x{} picture with stride {}",
                        bytes.len(),
                        layout.width,
                        layout.height,
                        layout.stride
                    );
                }
            }
            Err(DeskError::platform("视频解码器反复请求更改格式或输出过多画面"))
        }
    }
}
