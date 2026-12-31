//! Shared-mode WASAPI playback, system loopback, and push-to-talk microphone capture.
use quietdesk_core::audio::{AudioEncoder, AudioLayout, AudioPacket, AudioPlayout, CHANNELS, FRAMES_PER_PACKET, SAMPLE_RATE};
use quietdesk_core::audio_session::{AudioCapture, AudioPlayback, AudioRunState, CaptureEvent, CaptureWorker, PlaybackEvent, PlaybackWorker};
use quietdesk_core::error::{DeskError, Result};
use std::num::NonZeroU32;
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, watch};
use windows::Win32::Foundation::{CloseHandle, E_POINTER, ERROR_NOT_FOUND, HANDLE, RPC_E_CHANGED_MODE, WAIT_FAILED};
use windows::Win32::Media::Audio::*;
use windows::Win32::Media::Multimedia::WAVE_FORMAT_IEEE_FLOAT;
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize};
use windows::Win32::System::Threading::{CreateEventW, WaitForSingleObject};
use windows::core::{Error as WinError, GUID, Interface, Result as WinResult};

#[derive(Clone, Copy)]
enum CaptureSource {
    System,
    Microphone,
}

pub(super) fn start_capture(epoch: NonZeroU32, redundant: bool, paused: bool, offered: AudioLayout) -> Result<AudioCapture> {
    open_capture(epoch, redundant, paused, CaptureSource::System, offered)
}

pub(super) fn start_microphone(epoch: NonZeroU32) -> Result<AudioCapture> {
    open_capture(epoch, false, false, CaptureSource::Microphone, AudioLayout::Stereo)
}

fn open_capture(epoch: NonZeroU32, redundant: bool, paused: bool, source: CaptureSource, offered: AudioLayout) -> Result<AudioCapture> {
    let (capture, worker) = AudioCapture::channel(paused);
    std::thread::Builder::new()
        .name("quietdesk-audio-capture".into())
        .spawn(move || {
            let events = worker.events.clone();
            if let Err(error) = capture_worker(epoch, redundant, worker, source, offered) {
                let _ = events.blocking_send(CaptureEvent::Failed(error));
            }
        })
        .map_err(|_| DeskError::platform("无法启动系统声音采集线程"))?;
    Ok(capture)
}

pub(super) fn start_playback(epoch: NonZeroU32, paused: bool) -> Result<AudioPlayback> {
    start_system_playback(epoch, paused, AudioLayout::Stereo)
}

pub(super) fn start_system_playback(epoch: NonZeroU32, paused: bool, layout: AudioLayout) -> Result<AudioPlayback> {
    let (playback, worker) = AudioPlayback::channel(paused);
    std::thread::Builder::new()
        .name("quietdesk-audio-playback".into())
        .spawn(move || {
            let events = worker.events.clone();
            if let Err(error) = playback_worker(epoch, worker, layout) {
                let _ = events.blocking_send(PlaybackEvent::Failed(error));
            }
        })
        .map_err(|_| DeskError::platform("无法启动声音播放线程"))?;
    Ok(playback)
}

fn capture_worker(epoch: NonZeroU32, redundant: bool, worker: CaptureWorker, source: CaptureSource, offered: AudioLayout) -> Result<()> {
    let CaptureWorker { events, paused } = worker;
    let mut capture = Capture { encoder: None, pcm: Vec::new(), filled: 0, events, epoch, redundant };
    match source {
        CaptureSource::System => run(&mut capture, paused, eRender, eConsole, AUDCLNT_STREAMFLAGS_LOOPBACK, offered, true),
        CaptureSource::Microphone => run(&mut capture, paused, eCapture, eCommunications, 0, AudioLayout::Stereo, false),
    }
}

fn playback_worker(epoch: NonZeroU32, worker: PlaybackWorker, layout: AudioLayout) -> Result<()> {
    let PlaybackWorker { packets, events, paused } = worker;
    let mut playback = Playback {
        decoder: AudioPlayout::with_layout(epoch, layout)?,
        epoch,
        packets,
        events,
        pcm: vec![0.0; FRAMES_PER_PACKET * layout.channels()],
        offset: FRAMES_PER_PACKET,
    };
    run(&mut playback, paused, eRender, eConsole, 0, layout, false)
}

struct Apartment;
impl Drop for Apartment {
    fn drop(&mut self) {
        unsafe { CoUninitialize() }
    }
}

const EXTENSIBLE: u16 = 0xfffe;
const IEEE_FLOAT_SUBTYPE: GUID = GUID::from_u128(0x00000003_0000_0010_8000_00aa00389b71);

fn engine_layout(client: &IAudioClient) -> WinResult<AudioLayout> {
    unsafe {
        let format = client.GetMixFormat()?;
        let layout = match *format {
            WAVEFORMATEX { wFormatTag: EXTENSIBLE, cbSize: 22.., nChannels, .. } => {
                let extended = format.cast::<WAVEFORMATEXTENSIBLE>().read_unaligned();
                AudioLayout::from_surround_mask(extended.dwChannelMask).filter(|layout| layout.channels() == nChannels as usize)
            }
            _ => None,
        };
        CoTaskMemFree(Some(format.cast()));
        Ok(layout.unwrap_or_default())
    }
}

pub(super) fn output_layout() -> AudioLayout {
    let query = || -> WinResult<AudioLayout> {
        let status = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
        let _apartment = if status == RPC_E_CHANGED_MODE {
            None
        } else {
            status.ok()?;
            Some(Apartment)
        };
        let devices: IMMDeviceEnumerator = unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_INPROC_SERVER)? };
        let device = unsafe { devices.GetDefaultAudioEndpoint(eRender, eConsole)? };
        let client = unsafe { device.Activate(CLSCTX_INPROC_SERVER, None)? };
        engine_layout(&client)
    };
    query().unwrap_or_default()
}

struct Event(HANDLE);
impl Drop for Event {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseHandle(self.0);
        }
    }
}

pub(super) struct Stream<T> {
    service: T,
    client: IAudioClient,
    event: Event,
    capacity: u32,
    revision: u64,
    id: Vec<u16>,
    layout: AudioLayout,
}

impl<T: Interface> Stream<T> {
    fn open(device: &IMMDevice, flags: u32, revision: u64, layout: AudioLayout) -> WinResult<Self> {
        unsafe {
            let id = device_id(device)?;
            let client: IAudioClient = device.Activate(CLSCTX_INPROC_SERVER, None)?;
            let surround = layout != AudioLayout::Stereo;
            if surround && engine_layout(&client)? != layout {
                return Err(WinError::from_hresult(AUDCLNT_E_UNSUPPORTED_FORMAT));
            }
            let n_channels = layout.channels() as u16;
            let format = WAVEFORMATEXTENSIBLE {
                Format: WAVEFORMATEX {
                    wFormatTag: if surround { EXTENSIBLE } else { WAVE_FORMAT_IEEE_FLOAT as u16 },
                    nChannels: n_channels,
                    nSamplesPerSec: SAMPLE_RATE,
                    nAvgBytesPerSec: SAMPLE_RATE * u32::from(n_channels) * 4,
                    nBlockAlign: n_channels * 4,
                    wBitsPerSample: 32,
                    cbSize: if surround { 22 } else { 0 },
                },
                Samples: WAVEFORMATEXTENSIBLE_0 { wValidBitsPerSample: 32 },
                dwChannelMask: layout.speaker_mask(),
                SubFormat: IEEE_FLOAT_SUBTYPE,
            };
            let flags = flags | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY | AUDCLNT_STREAMFLAGS_EVENTCALLBACK;
            client.Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 600_000, 0, std::ptr::addr_of!(format.Format), None)?;
            let event = Event(CreateEventW(None, false, false, None)?);
            client.SetEventHandle(event.0)?;
            let service = client.GetService()?;
            let capacity = client.GetBufferSize()?;
            Ok(Self { service, client, event, capacity, revision, id, layout })
        }
    }
}

impl<T> Drop for Stream<T> {
    fn drop(&mut self) {
        unsafe {
            let _ = self.client.Stop();
        }
    }
}

pub(super) fn device_id(device: &IMMDevice) -> WinResult<Vec<u16>> {
    unsafe {
        let id = device.GetId()?;
        let owned = id.as_wide().to_owned();
        CoTaskMemFree(Some(id.as_ptr().cast()));
        Ok(owned)
    }
}

/// Probe the same PCM format and endpoint loopback used by the outgoing audio stream.
pub(super) fn open_mute_probe(device: &IMMDevice) -> WinResult<Stream<IAudioCaptureClient>> {
    let stream = Stream::open(device, AUDCLNT_STREAMFLAGS_LOOPBACK, 0, AudioLayout::Stereo)?;
    unsafe { stream.client.Start()? };
    Ok(stream)
}

impl Stream<IAudioCaptureClient> {
    pub(super) fn has_live_signal(&self, stopped: impl Fn() -> bool) -> WinResult<bool> {
        let start = Instant::now();
        let mut signal_frames = 0;
        // Each phase drains the buffer first so pre-mute packets cannot qualify the muted path.
        while start.elapsed() < Duration::from_millis(500) && !stopped() {
            unsafe {
                if self.service.GetNextPacketSize()? == 0 {
                    if WaitForSingleObject(self.event.0, 20) == WAIT_FAILED {
                        return Err(WinError::from_thread());
                    }
                    continue;
                }
                let (mut data, mut frames, mut flags) = (std::ptr::null_mut(), 0, 0);
                self.service.GetBuffer(&mut data, &mut frames, &mut flags, None, None)?;
                if start.elapsed() >= Duration::from_millis(120)
                    && !data.is_null()
                    && flags & (AUDCLNT_BUFFERFLAGS_SILENT.0 | AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY.0) as u32 == 0
                    && std::slice::from_raw_parts(data.cast::<f32>(), frames as usize * CHANNELS)
                        .iter()
                        .any(|sample| sample.is_finite() && sample.abs() > 0.002)
                {
                    signal_frames += frames;
                }
                self.service.ReleaseBuffer(frames)?;
                if signal_frames >= SAMPLE_RATE / 10 {
                    return Ok(true);
                }
            }
        }
        Ok(false)
    }
}

enum PumpError {
    Device(WinError),
    Codec(DeskError),
}

impl From<WinError> for PumpError {
    fn from(e: WinError) -> Self {
        Self::Device(e)
    }
}
impl From<DeskError> for PumpError {
    fn from(e: DeskError) -> Self {
        Self::Codec(e)
    }
}

trait Pump {
    type Service: Interface;
    fn ready(&mut self, layout: AudioLayout) -> Result<bool>;
    fn unsupported_layout(&self, error: WinError) -> Result<()> {
        Err(device_error(error))
    }
    fn clear(&mut self) -> Result<()>;
    /// Returns true when the engine already has another packet to service.
    fn transfer(&mut self, stream: &Stream<Self::Service>) -> std::result::Result<bool, PumpError>;
}

fn device_error(error: WinError) -> DeskError {
    DeskError::platform(format!("系统声音设备不可用（0x{:08X}）", error.code().0))
}

fn render_device_transition(error: &WinError) -> bool {
    error.code() == ERROR_NOT_FOUND.to_hresult() || matches!(error.code(), AUDCLNT_E_DEVICE_INVALIDATED | AUDCLNT_E_RESOURCES_INVALIDATED)
}

/// Switching outputs can briefly leave no default between the old and new
/// render endpoints. Retry only on an already-running dedicated audio worker.
/// Never acquire a microphone or extend its lifetime as part of recovery.
fn open_endpoint<T>(
    flow: EDataFlow,
    ready: bool,
    state: &watch::Receiver<AudioRunState>,
    mut open: impl FnMut() -> WinResult<T>,
) -> WinResult<Option<(T, bool)>> {
    const RETRIES: usize = 50;
    let mut retries = 0;
    loop {
        if !matches!(state.has_changed(), Ok(false)) {
            return Ok(None);
        }
        match open() {
            Ok(stream) => return Ok(Some((stream, retries != 0))),
            Err(error) if ready && flow == eRender && retries < RETRIES && render_device_transition(&error) => {
                retries += 1;
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(error) => return Err(error),
        }
    }
}

fn run<P: Pump>(
    pump: &mut P,
    mut paused: watch::Receiver<AudioRunState>,
    flow: EDataFlow,
    role: ERole,
    flags: u32,
    mut layout: AudioLayout,
    initial_stereo_fallback: bool,
) -> Result<()> {
    unsafe { CoInitializeEx(None, COINIT_MULTITHREADED).ok() }.map_err(device_error)?;
    let _apartment = Apartment;
    let devices: IMMDeviceEnumerator = unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_INPROC_SERVER) }.map_err(device_error)?;
    let default = || unsafe { devices.GetDefaultAudioEndpoint(flow, role) };
    let runtime = tokio::runtime::Builder::new_current_thread().build().map_err(|_| DeskError::platform("无法等待声音设备恢复"))?;
    let mut ready = false;
    let mut last_recovery = None;
    loop {
        if paused.has_changed().is_err() {
            return Ok(());
        }
        let state = *paused.borrow_and_update();
        if !ready || !state.paused {
            let opened = open_endpoint(flow, ready, &paused, || {
                let device = default()?;
                let open = |layout| -> WinResult<Stream<P::Service>> {
                    let stream = Stream::open(&device, flags, state.revision, layout)?;
                    if !state.paused {
                        unsafe { stream.client.Start()? };
                    }
                    Ok(stream)
                };
                match open(layout) {
                    Err(_) if !ready && initial_stereo_fallback && layout != AudioLayout::Stereo => {
                        layout = AudioLayout::Stereo;
                        open(layout)
                    }
                    result => result,
                }
            });
            let stream = match opened {
                Ok(Some((stream, delayed))) => {
                    // Drop packets and partial PCM accumulated during the gap.
                    if delayed {
                        pump.clear()?;
                    }
                    stream
                }
                Ok(None) => continue,
                Err(error) if layout != AudioLayout::Stereo && error.code() == AUDCLNT_E_UNSUPPORTED_FORMAT => {
                    return pump.unsupported_layout(error);
                }
                Err(error) => return Err(device_error(error)),
            };
            if !ready {
                if !pump.ready(stream.layout)? {
                    return Ok(());
                }
                ready = true;
            }
            if !state.paused {
                let mut check_default = Instant::now() + Duration::from_secs(1);
                while matches!(paused.has_changed(), Ok(false)) {
                    if Instant::now() >= check_default {
                        match default().and_then(|device| device_id(&device)) {
                            Ok(id) if id != stream.id => break,
                            Ok(_) => {}
                            Err(error) if flow == eRender && render_device_transition(&error) => break,
                            Err(error) => return Err(device_error(error)),
                        }
                        check_default = Instant::now() + Duration::from_secs(1);
                    }
                    match pump.transfer(&stream) {
                        Ok(true) => continue,
                        Ok(false) => {}
                        Err(error) => match error {
                            PumpError::Device(e)
                                if matches!(e.code(), AUDCLNT_E_DEVICE_INVALIDATED | AUDCLNT_E_RESOURCES_INVALIDATED)
                                    && last_recovery.is_none_or(|t: Instant| t.elapsed() >= Duration::from_secs(1)) =>
                            {
                                last_recovery = Some(Instant::now());
                                break;
                            }
                            PumpError::Device(e) => return Err(device_error(e)),
                            PumpError::Codec(e) => return Err(e),
                        },
                    }
                    // Also observe stop/pause when a silent device produces no event.
                    if unsafe { WaitForSingleObject(stream.event.0, 20) } == WAIT_FAILED {
                        return Err(device_error(WinError::from_thread()));
                    }
                }
            }
        }
        pump.clear()?;
        if state.paused {
            if runtime.block_on(paused.changed()).is_err() {
                return Ok(());
            }
            pump.clear()?;
        }
    }
}

struct Capture {
    encoder: Option<AudioEncoder>,
    pcm: Vec<f32>,
    epoch: NonZeroU32,
    redundant: bool,
    filled: usize,
    events: mpsc::Sender<CaptureEvent>,
}

impl Pump for Capture {
    type Service = IAudioCaptureClient;
    fn ready(&mut self, layout: AudioLayout) -> Result<bool> {
        self.encoder = Some(AudioEncoder::with_layout(self.epoch, self.redundant, layout)?);
        self.pcm.resize(FRAMES_PER_PACKET * layout.channels(), 0.0);
        let event = if layout == AudioLayout::Stereo { CaptureEvent::Ready } else { CaptureEvent::SurroundReady(layout) };
        Ok(self.events.blocking_send(event).is_ok())
    }
    fn unsupported_layout(&self, _: WinError) -> Result<()> {
        let _ = self.events.blocking_send(CaptureEvent::SurroundLayoutLost);
        Ok(())
    }

    fn clear(&mut self) -> Result<()> {
        self.filled = 0;
        self.encoder.as_mut().expect("ready capture").reset_after_pause()
    }
    fn transfer(&mut self, stream: &Stream<Self::Service>) -> std::result::Result<bool, PumpError> {
        let client = &stream.service;
        // Service one engine packet per turn so endpoint and session changes cannot starve.
        unsafe {
            if client.GetNextPacketSize()? == 0 {
                return Ok(false);
            }
            let (mut data, mut frames, mut flags) = (std::ptr::null_mut(), 0, 0);
            client.GetBuffer(&mut data, &mut frames, &mut flags, None, None)?;
            if frames == 0 {
                return Ok(false);
            }
            let samples = frames as usize * stream.layout.channels();
            let processed = (|| {
                if flags & AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY.0 as u32 != 0 {
                    self.clear()?;
                }
                let silent = flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0;
                if !silent && data.is_null() {
                    return Err(PumpError::Device(WinError::from_hresult(E_POINTER)));
                }
                let mut offset = 0;
                while offset < samples {
                    let count = (self.pcm.len() - self.filled).min(samples - offset);
                    let part = &mut self.pcm[self.filled..self.filled + count];
                    if silent {
                        part.fill(0.0);
                    } else {
                        part.copy_from_slice(std::slice::from_raw_parts(data.cast::<f32>().add(offset), count));
                    }
                    offset += count;
                    self.filled += count;
                    if self.filled == self.pcm.len() {
                        let packet = self.encoder.as_mut().expect("ready capture").encode(&self.pcm)?;
                        self.filled = 0;
                        let _ = self.events.try_send(CaptureEvent::Packet(packet, stream.revision));
                    }
                }
                Ok(())
            })();
            client.ReleaseBuffer(frames)?;
            processed?;
            Ok(client.GetNextPacketSize()? != 0)
        }
    }
}

struct Playback {
    decoder: AudioPlayout,
    epoch: NonZeroU32,
    packets: mpsc::Receiver<AudioPacket>,
    events: mpsc::Sender<PlaybackEvent>,
    pcm: Vec<f32>,
    offset: usize,
}

impl Pump for Playback {
    type Service = IAudioRenderClient;
    fn ready(&mut self, _: AudioLayout) -> Result<bool> {
        Ok(self.events.blocking_send(PlaybackEvent::Ready).is_ok())
    }
    fn clear(&mut self) -> Result<()> {
        self.offset = FRAMES_PER_PACKET;
        for _ in 0..self.packets.len() {
            let _ = self.packets.try_recv();
        }
        self.decoder.reset(self.epoch)
    }
    fn transfer(&mut self, stream: &Stream<Self::Service>) -> std::result::Result<bool, PumpError> {
        unsafe {
            let mut padding = stream.client.GetCurrentPadding()?;
            let remaining = FRAMES_PER_PACKET - self.offset;
            let in_flight = (padding as usize + remaining).div_ceil(FRAMES_PER_PACKET);
            for _ in 0..self.packets.len() {
                if let Ok(packet) = self.packets.try_recv() {
                    self.decoder.push(packet, in_flight);
                }
            }
            while padding < stream.capacity {
                if self.offset == FRAMES_PER_PACKET {
                    if !self.decoder.next_into((padding as usize).div_ceil(FRAMES_PER_PACKET), &mut self.pcm)? {
                        break;
                    }
                    self.offset = 0;
                }
                let channels = stream.layout.channels();
                let frames = (FRAMES_PER_PACKET - self.offset).min((stream.capacity - padding) as usize);
                let buffer = stream.service.GetBuffer(frames as u32)?;
                if buffer.is_null() {
                    stream.service.ReleaseBuffer(0, 0)?;
                    return Err(WinError::from_hresult(E_POINTER).into());
                }
                std::ptr::copy_nonoverlapping(self.pcm.as_ptr().add(self.offset * channels), buffer.cast::<f32>(), frames * channels);
                stream.service.ReleaseBuffer(frames as u32, 0)?;
                padding += frames as u32;
                self.offset += frames;
            }
        }
        Ok(false)
    }
}

#[cfg(test)]
mod tests;
