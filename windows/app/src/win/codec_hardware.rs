//! Asynchronous video encoding on the adapter that owns the capture texture.

use super::*;
use std::collections::VecDeque;
use std::ffi::c_void;
use std::ptr::{self, from_ref};
use std::time::{Duration, Instant};
use windows::Win32::Foundation::{E_FAIL, E_NOTIMPL, E_POINTER};
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_NV12, DXGI_FORMAT_P010, DXGI_SAMPLE_DESC};
use windows::Win32::Graphics::Dxgi::IDXGIDevice;
use windows::Win32::Media::MediaFoundation::{MEError as ERROR_EVENT, METransformHaveOutput as HAVE_OUTPUT, METransformNeedInput as NEED_INPUT};
use windows::Win32::System::LibraryLoader::{GetModuleHandleW, GetProcAddress};
use windows::core::{s, w};

type EnumForAdapter = unsafe extern "system" fn(
    GUID,
    u32,
    *const MFT_REGISTER_TYPE_INFO,
    *const MFT_REGISTER_TYPE_INFO,
    *mut c_void,
    *mut *mut Option<IMFActivate>,
    *mut u32,
) -> HRESULT;

fn hardware_encoders(device: &ID3D11Device, codec: VideoCodec, main10_pq: bool) -> windows::core::Result<Vec<IMFActivate>> {
    unsafe {
        // Earlier Windows 10 versions keep loading even when this optional export is absent.
        let library = GetModuleHandleW(w!("mfplat.dll"))?;
        let entry = GetProcAddress(library, s!("MFTEnum2")).ok_or(E_NOTIMPL)?;
        let find: EnumForAdapter = std::mem::transmute(entry);
        let adapter = device.cast::<IDXGIDevice>()?.GetAdapter()?.GetDesc()?.AdapterLuid;
        let mut attributes = None;
        MFCreateAttributes(&mut attributes, 1)?;
        let attributes = attributes.ok_or(E_POINTER)?;
        attributes.SetBlob(&MFT_ENUM_ADAPTER_LUID, std::slice::from_raw_parts(from_ref(&adapter).cast(), size_of_val(&adapter)))?;

        let input = MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: if main10_pq { MFVideoFormat_P010 } else { MFVideoFormat_NV12 } };
        let output = MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: *compressed_subtype(codec) };
        let mut encoders = ptr::null_mut();
        let mut count = 0;
        let flags = (MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER).0 as u32;
        find(MFT_CATEGORY_VIDEO_ENCODER, flags, &input, &output, attributes.as_raw(), &mut encoders, &mut count).ok()?;
        let matches =
            if count == 0 { Vec::new() } else { std::slice::from_raw_parts_mut(encoders, count as usize).iter_mut().filter_map(Option::take).collect() };
        CoTaskMemFree(Some(encoders.cast()));
        Ok(matches)
    }
}

pub(in crate::win) fn encoder_texture(device: &ID3D11Device, (width, height): (u32, u32), pixels: Option<&[u8]>, main10_pq: bool) -> Result<ID3D11Texture2D> {
    let row_bytes = width * if main10_pq { 2 } else { 1 };
    let desc = D3D11_TEXTURE2D_DESC {
        Width: width,
        Height: height,
        MipLevels: 1,
        ArraySize: 1,
        Format: if main10_pq { DXGI_FORMAT_P010 } else { DXGI_FORMAT_NV12 },
        SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
        Usage: D3D11_USAGE_DEFAULT,
        BindFlags: D3D11_BIND_VIDEO_ENCODER.0 as u32,
        ..Default::default()
    };
    let initial = pixels.map(|pixels| {
        assert_eq!(pixels.len(), (row_bytes * height * 3 / 2) as usize);
        D3D11_SUBRESOURCE_DATA { pSysMem: pixels.as_ptr().cast(), SysMemPitch: row_bytes, ..Default::default() }
    });
    let mut texture = None;
    unsafe { device.CreateTexture2D(&desc, initial.as_ref().map(std::ptr::from_ref), Some(&mut texture)) }.map_err(failed("创建硬件编码输入纹理"))?;
    texture.ok_or_else(|| DeskError::platform("没有硬件编码输入纹理"))
}

struct SubmittedFrame {
    time: i64,
    started_at: Instant,
    needs_idr: bool,
}

struct EncoderTransform {
    activate: IMFActivate,
    transform: IMFTransform,
    events: IMFMediaEventGenerator,
    control: ICodecAPI,
    _manager: IMFDXGIDeviceManager,
}

impl Drop for EncoderTransform {
    fn drop(&mut self) {
        let _ = unsafe { self.activate.ShutdownObject() };
    }
}

pub struct HardwareEncoder {
    driver: Option<EncoderTransform>,
    pub(in crate::win) main10_pq: bool,
    assembler: FrameAssembler,
    input_id: u32,
    output_id: u32,
    size: (u32, u32),
    clock: crate::capture_policy::SampleClock,
    wanted_inputs: usize,
    key_frame_wanted: bool,
    waiting_for_input_since: Option<Instant>,
    in_flight: VecDeque<SubmittedFrame>,
    encode_elapsed: Option<Duration>,
}

impl HardwareEncoder {
    pub(in crate::win) const MAX_IN_FLIGHT: usize = 3;
    const STALL_LIMIT: Duration = Duration::from_millis(500);

    pub fn new(width: u32, height: u32, settings: StreamSettings, device: &ID3D11Device, codec: VideoCodec, main10_pq: bool) -> Result<Self> {
        let matches = hardware_encoders(device, codec, main10_pq).map_err(failed("枚举同一显卡上的 H.264 编码器"))?;
        let mut rejection = DeskError::platform("当前显卡没有可用的 硬件视频编码器");
        for activate in matches {
            match Self::configure(&activate, device, width, height, settings, codec, main10_pq) {
                Ok(mut encoder) => {
                    if (codec != VideoCodec::H264 || width > 2048 || height > 2048)
                        && let Err(error) = encoder.probe(device)
                    {
                        log::debug!("{codec:?} hardware encoder failed its opening picture: {error}");
                        rejection = error;
                        continue;
                    }
                    log::info!("Media Foundation {codec:?} hardware encoder {:?} at {width}x{height}", transform_name(&activate));
                    return Ok(encoder);
                }
                Err(error) => {
                    let _ = unsafe { activate.ShutdownObject() };
                    log::debug!("hardware encoder candidate declined: {error}");
                    rejection = error;
                }
            }
        }
        Err(rejection)
    }

    fn configure(
        activate: &IMFActivate,
        device: &ID3D11Device,
        width: u32,
        height: u32,
        settings: StreamSettings,
        codec: VideoCodec,
        main10_pq: bool,
    ) -> Result<Self> {
        let (rate, bits) = encoder_rate(settings);
        let configure = || -> windows::core::Result<Self> {
            unsafe {
                let transform: IMFTransform = activate.ActivateObject()?;
                let events = transform.cast::<IMFMediaEventGenerator>()?;
                let attrs = transform.GetAttributes()?;
                if attrs.GetUINT32(&MF_SA_D3D11_AWARE)? == 0 {
                    return Err(E_NOTIMPL.into());
                }
                attrs.SetUINT32(&MF_TRANSFORM_ASYNC_UNLOCK, 1)?;
                let _ = attrs.SetUINT32(&MF_LOW_LATENCY, 1);

                let (mut input_count, mut output_count) = (0, 0);
                transform.GetStreamCount(&mut input_count, &mut output_count)?;
                if input_count != 1 || output_count != 1 {
                    return Err(E_NOTIMPL.into());
                }
                let (mut input_id, mut output_id) = (0, 0);
                if let Err(error) = transform.GetStreamIDs(std::slice::from_mut(&mut input_id), std::slice::from_mut(&mut output_id))
                    && error.code() != E_NOTIMPL
                {
                    return Err(error);
                }

                // The transform accesses this immediate context from Media Foundation worker threads.
                let _ = device.GetImmediateContext()?.cast::<ID3D11Multithread>()?.SetMultithreadProtected(true);
                let (mut token, mut manager) = (0, None);
                MFCreateDXGIDeviceManager(&mut token, &mut manager)?;
                let manager = manager.ok_or(E_POINTER)?;
                manager.ResetDevice(device, token)?;
                transform.ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, manager.as_raw() as usize)?;

                let control = transform.cast::<ICodecAPI>()?;
                let configure_options = |after_types: bool| {
                    let quality = [(
                        "quality vs speed",
                        &CODECAPI_AVEncCommonQualityVsSpeed,
                        VARIANT::from(crate::capture_policy::hardware_quality_vs_speed(width, height, rate)),
                    )];
                    let cabac = (codec == VideoCodec::H264).then(|| ("CABAC", &CODECAPI_AVEncH264CABACEnable, VARIANT::from(true)));
                    for (label, name, value) in encoder_options(rate, bits)
                        .into_iter()
                        .filter(|(_, name, _)| {
                            !after_types || [CODECAPI_AVEncCommonMeanBitRate, CODECAPI_AVEncCommonBufferSize, CODECAPI_AVEncMPVGOPSize].contains(name)
                        })
                        .chain(quality)
                        .chain(cabac)
                    {
                        let status = codec_option(&control, name, &value);
                        if status != S_OK {
                            log::debug!("hardware encoder option {label} was not accepted: {status:?}");
                        }
                    }
                };
                configure_options(false);
                let (input, output) = encoder_types(width, height, rate, bits, codec, main10_pq)?;
                transform.SetOutputType(output_id, &output, 0)?;
                transform.SetInputType(input_id, &input, 0)?;
                configure_options(true);
                transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
                transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)?;
                let mut assembler = FrameAssembler::new(codec);
                if codec != VideoCodec::H264 {
                    load_parameter_sets(&transform, output_id, &mut assembler);
                }
                Ok(Self {
                    driver: Some(EncoderTransform { activate: activate.clone(), transform, events, control, _manager: manager }),
                    assembler,
                    main10_pq,
                    input_id,
                    output_id,
                    size: (width, height),
                    clock: crate::capture_policy::SampleClock::new(rate),
                    wanted_inputs: 0,
                    key_frame_wanted: false,
                    waiting_for_input_since: None,
                    in_flight: VecDeque::with_capacity(Self::MAX_IN_FLIGHT),
                    encode_elapsed: None,
                })
            }
        };
        configure().map_err(failed(&format!("配置 硬件视频编码器（{width}×{height}）")))
    }

    pub fn codec(&self) -> VideoCodec {
        self.assembler.codec()
    }

    fn probe(&mut self, device: &ID3D11Device) -> Result<()> {
        let (width, height) = self.size;
        let mut pixels = vec![128u8; (width * height * 3 / 2) as usize];
        if self.main10_pq {
            pixels.resize((width * height * 3) as usize, 0);
            quietdesk_core::pixel::hdr::scrgb_to_p010(
                (width as usize, height as usize),
                |x, y| {
                    // Neutral highlights, small text-like edges, and mixed colors.
                    if y % 16 < 2 && x % 12 < 6 {
                        [0.05; 3]
                    } else if x < width as usize / 2 {
                        [4.0; 3]
                    } else {
                        [1.0, 0.1, 0.4]
                    }
                },
                &mut pixels,
            );
        }
        let texture = encoder_texture(device, self.size, Some(&pixels), self.main10_pq)?;
        unsafe { device.GetImmediateContext().map_err(failed("读取视频编码探测设备"))?.Flush() };
        let deadline = Instant::now() + Self::STALL_LIMIT;
        let mut submitted = false;
        let mut frames = Vec::new();
        while Instant::now() < deadline {
            self.poll(&mut frames)?;
            if frames.iter().any(EncodedFrame::is_key_frame) {
                self.clock.finish_probe();
                self.request_key_frame();
                return Ok(());
            }
            if !submitted && self.can_submit() {
                submitted = self.submit(&texture)?;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
        Err(DeskError::platform("硬件编码器未能输出首帧"))
    }

    /// Releases the previous MFT before opening another. On failure the capture loop starts software encoding.
    pub fn restart(&mut self, settings: StreamSettings, device: &ID3D11Device) -> Result<()> {
        let (width, height) = self.size;
        self.driver = None;
        *self = Self::new(width, height, settings, device, self.codec(), self.main10_pq)?;
        Ok(())
    }

    fn driver(&self) -> &EncoderTransform {
        self.driver.as_ref().expect("failed hardware restarts return to the software path")
    }

    pub fn set_bitrate(&mut self, megabits: i64) -> Result<()> {
        set_encoder_bitrate(&self.driver().control, megabits)
    }

    pub fn request_key_frame(&mut self) {
        self.key_frame_wanted = true;
    }

    pub fn pending(&self) -> u32 {
        self.in_flight.len() as u32
    }

    pub fn can_submit(&self) -> bool {
        self.wanted_inputs != 0 && self.in_flight.len() < Self::MAX_IN_FLIGHT
    }

    /// Each input texture belongs to one sample and remains immutable while the transform holds it.
    pub fn submit(&mut self, texture: &ID3D11Texture2D) -> Result<bool> {
        if !self.can_submit() {
            return Ok(false);
        }
        let first_frame = self.clock.first_frame();
        let time = self.clock.submit(Instant::now());
        let driver = self.driver();
        if self.key_frame_wanted && !first_frame {
            let status = codec_option(&driver.control, &CODECAPI_AVEncVideoForceKeyFrame, &VARIANT::from(1u32));
            if status != S_OK {
                return Err(DeskError::platform(format!("硬件编码器未接受关键帧请求：{status:?}")));
            }
        }
        let input = || -> windows::core::Result<Instant> {
            unsafe {
                let buffer = MFCreateDXGISurfaceBuffer(&ID3D11Texture2D::IID, texture, 0, false)?;
                buffer.SetCurrentLength(buffer.GetMaxLength()?)?;
                let sample = MFCreateSample()?;
                sample.AddBuffer(&buffer)?;
                sample.SetSampleTime(time)?;
                sample.SetSampleDuration(self.clock.frame_duration)?;
                let started_at = Instant::now();
                driver.transform.ProcessInput(self.input_id, &sample, 0)?;
                Ok(started_at)
            }
        };
        let started_at = input().map_err(failed("提交 硬件视频编码输入"))?;
        self.in_flight.push_back(SubmittedFrame { time, started_at, needs_idr: first_frame || self.key_frame_wanted });
        self.wanted_inputs -= 1;
        self.key_frame_wanted = false;
        Ok(true)
    }

    pub fn take_encode_elapsed(&mut self) -> Option<Duration> {
        self.encode_elapsed.take()
    }

    pub fn poll(&mut self, frames: &mut Vec<EncodedFrame>) -> Result<()> {
        frames.clear();
        self.encode_elapsed = None;
        // Limit the work done on the capture thread even if a driver keeps posting events.
        for _ in 0..32 {
            let event = match unsafe { self.driver().events.GetEvent(MF_EVENT_FLAG_NO_WAIT) } {
                Ok(event) => event,
                Err(error) if error.code() == MF_E_NO_EVENTS_AVAILABLE => break,
                Err(error) => return Err(failed("轮询 硬件视频编码器")(error)),
            };
            let event_type = unsafe { event.GetStatus().and_then(HRESULT::ok).and_then(|()| event.GetType()) }.map_err(failed("处理 硬件视频编码事件"))?;
            match MF_EVENT_TYPE(event_type as i32) {
                NEED_INPUT => self.wanted_inputs += 1,
                HAVE_OUTPUT => frames.extend(self.picture()?),
                ERROR_EVENT => return Err(failed("处理 硬件视频编码事件")(E_FAIL.into())),
                _ => {}
            }
        }
        if let Some(frame) = self.in_flight.front() {
            if frame.started_at.elapsed() > Self::STALL_LIMIT {
                return Err(DeskError::platform("硬件视频编码没有按时输出"));
            }
        } else if self.wanted_inputs == 0 {
            if self.waiting_for_input_since.get_or_insert_with(Instant::now).elapsed() > Self::STALL_LIMIT {
                return Err(DeskError::platform("硬件视频编码没有请求输入"));
            }
        } else {
            self.waiting_for_input_since = None;
        }
        Ok(())
    }

    fn picture(&mut self) -> Result<Option<EncodedFrame>> {
        let driver = self.driver.as_ref().expect("the event queue belongs to a running hardware encoder");
        let output = match unsafe { take_output(&driver.transform, self.output_id) } {
            Ok(Some(output)) => output,
            Ok(None) => return Ok(None),
            Err(error) if error.code() == MF_E_TRANSFORM_STREAM_CHANGE => {
                self.refresh_output_type().map_err(failed("更新 硬件视频编码输出格式"))?;
                return Ok(None);
            }
            Err(error) => return Err(failed("读取 硬件视频编码输出")(error)),
        };
        let ready_at = Instant::now();
        let time = match unsafe { output.GetSampleTime() } {
            Ok(time) => Some(time),
            Err(error) if error.code() == MF_E_NO_SAMPLE_TIMESTAMP => None,
            Err(error) => return Err(failed("读取 硬件视频编码时间")(error)),
        };
        let picture = unsafe { assemble_output(&driver.transform, self.output_id, &mut self.assembler, output) }?;
        let Some(picture) = picture else { return Ok(None) };
        let (input, needs_idr) = take_picture_input(&mut self.in_flight, time)?;
        if needs_idr && !picture.is_key_frame() {
            return Err(DeskError::platform("硬件视频编码没有生成所需的关键帧"));
        }
        if self.main10_pq && picture.is_key_frame() && !quietdesk_core::video::hevc_sps_is_main10_pq(&picture.sps) {
            return Err(DeskError::platform("HEVC Main10 编码未保留 HDR 色彩描述"));
        }
        self.encode_elapsed = Some(ready_at.duration_since(input.started_at));
        Ok(Some(picture))
    }

    fn refresh_output_type(&mut self) -> windows::core::Result<()> {
        unsafe {
            let transform = self.driver().transform.clone();
            let size = pack(self.size.0, self.size.1);
            let codec = self.codec();
            let mut index = 0;
            loop {
                let output = transform.GetOutputAvailableType(self.output_id, index)?;
                if output.GetGUID(&MF_MT_SUBTYPE).ok() == Some(*compressed_subtype(codec))
                    && output.GetUINT64(&MF_MT_FRAME_SIZE).ok() == Some(size)
                    && (codec == VideoCodec::H264
                        || output.GetUINT32(&MF_MT_MPEG2_PROFILE).map_or(codec == VideoCodec::Av1, |profile| profile == encoder_profile(codec)))
                {
                    transform.SetOutputType(self.output_id, &output, 0)?;
                    if codec != VideoCodec::H264 {
                        self.assembler = FrameAssembler::new(codec);
                        load_parameter_sets(&transform, self.output_id, &mut self.assembler);
                    }
                    return Ok(());
                }
                index += 1;
            }
        }
    }
}

fn take_picture_input(in_flight: &mut VecDeque<SubmittedFrame>, time: Option<i64>) -> Result<(SubmittedFrame, bool)> {
    // A matching timestamp identifies an input even when the hardware dropped an older frame.
    let unmatched = || DeskError::platform("硬件视频编码输出没有对应的输入帧");
    let index = match time {
        Some(time) => in_flight.iter().position(|input| input.time == time).ok_or_else(unmatched)?,
        None => 0,
    };
    let mut processed = in_flight.drain(..(index + 1).min(in_flight.len()));
    let input = processed.next_back().ok_or_else(unmatched)?;
    let needs_idr = input.needs_idr || processed.any(|frame| frame.needs_idr);
    Ok((input, needs_idr))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_skipped_input_keeps_the_keyframe_requirement_and_matches_real_encode_time() {
        let started_at = Instant::now();
        let mut in_flight = VecDeque::from([
            SubmittedFrame { time: 0, started_at, needs_idr: true },
            SubmittedFrame { time: 1, started_at: started_at + Duration::from_millis(10), needs_idr: false },
        ]);
        let (input, needs_idr) = take_picture_input(&mut in_flight, Some(1)).unwrap();
        assert_eq!(input.started_at, started_at + Duration::from_millis(10));
        assert!(needs_idr);
        assert!(in_flight.is_empty());
        assert!(take_picture_input(&mut in_flight, None).is_err());
    }

    #[test]
    fn a_stale_timestamp_cannot_consume_a_new_input() {
        let started_at = Instant::now();
        let mut in_flight = VecDeque::from([SubmittedFrame { time: 1, started_at, needs_idr: false }]);
        assert!(take_picture_input(&mut in_flight, Some(0)).is_err());
        let (input, _) = take_picture_input(&mut in_flight, None).unwrap();
        assert_eq!(input.time, 1);
    }
}
