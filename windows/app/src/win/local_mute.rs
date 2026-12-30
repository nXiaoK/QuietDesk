//! The helper owns both the Core Audio change and its rollback. The app's anonymous pipe is the lease.
use super::{audio, util::failed};
use quietdesk_core::error::{DeskError, Result};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::windows::process::CommandExt;
use std::process::{ChildStdin, Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use tokio::sync::oneshot;
use windows::Win32::Foundation::{CloseHandle, WAIT_ABANDONED, WAIT_OBJECT_0};
use windows::Win32::Media::Audio::Endpoints::*;
use windows::Win32::Media::Audio::*;
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoUninitialize};
use windows::Win32::System::Threading::{CREATE_NO_WINDOW, CreateMutexW, WaitForSingleObject};
use windows::core::{GUID, implement, w};

const GUARD: &str = "--local-mute-guard";
const START: u8 = 1;

pub(super) struct Lease {
    _pipe: ChildStdin,
    active: Arc<AtomicBool>,
}

impl Lease {
    pub(super) fn start() -> Result<(Self, oneshot::Receiver<Result<()>>)> {
        let unavailable = |error| DeskError::platform(format!("无法启动本机静音保护：{error}"));
        let mut guard = Command::new(std::env::current_exe().map_err(unavailable)?)
            .arg(GUARD)
            .creation_flags(CREATE_NO_WINDOW.0)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(unavailable)?;
        let mut pipe = guard.stdin.take().expect("piped mute lease");
        let output = guard.stdout.take().expect("piped mute status");
        let (reply, ready) = oneshot::channel();
        let active = Arc::new(AtomicBool::new(false));
        let state = active.clone();
        std::thread::Builder::new()
            .name("local-mute-status".into())
            .spawn(move || {
                let mut lines = BufReader::new(output).lines();
                let result = match lines.next() {
                    Some(Ok(line)) if line == "OK" => {
                        state.store(true, Ordering::Release);
                        Ok(())
                    }
                    Some(Ok(line)) => Err(DeskError::platform(line)),
                    _ => Err(DeskError::platform("本机静音保护未返回验证结果")),
                };
                let _ = reply.send(result);
                for line in lines.map_while(std::result::Result::ok) {
                    state.store(false, Ordering::Release);
                    log::warn!("local mute guard: {line}");
                }
                state.store(false, Ordering::Release);
                let _ = guard.wait();
            })
            .map_err(unavailable)?;
        pipe.write_all(&[START]).map_err(unavailable)?;
        Ok((Self { _pipe: pipe, active }, ready))
    }

    pub(super) fn active(&self) -> bool {
        self.active.load(Ordering::Acquire)
    }
}

#[implement(IAudioEndpointVolumeCallback)]
struct VolumeChange {
    context: GUID,
    externally_unmuted: Arc<AtomicBool>,
}

impl IAudioEndpointVolumeCallback_Impl for VolumeChange_Impl {
    fn OnNotify(&self, data: *mut AUDIO_VOLUME_NOTIFICATION_DATA) -> windows::core::Result<()> {
        if let Some(data) = unsafe { data.as_ref() }
            && data.guidEventContext != self.context
            && !data.bMuted.as_bool()
        {
            self.externally_unmuted.store(true, Ordering::Release);
        }
        Ok(())
    }
}

struct EndpointMute {
    volume: IAudioEndpointVolume,
    callback: IAudioEndpointVolumeCallback,
    externally_unmuted: Arc<AtomicBool>,
    context: GUID,
    changed: bool,
}

impl EndpointMute {
    fn observe(volume: IAudioEndpointVolume) -> windows::core::Result<Self> {
        let context = GUID::from_u128(uuid::Uuid::new_v4().as_u128());
        let externally_unmuted = Arc::new(AtomicBool::new(false));
        let callback = VolumeChange { context, externally_unmuted: externally_unmuted.clone() }.into();
        unsafe { volume.RegisterControlChangeNotify(&callback)? };
        Ok(Self { volume, callback, externally_unmuted, context, changed: false })
    }

    fn muted(&self) -> windows::core::Result<bool> {
        unsafe { self.volume.GetMute() }.map(|muted| muted.as_bool())
    }

    fn acquire(&mut self) -> windows::core::Result<()> {
        if !self.muted()? && !self.externally_unmuted.load(Ordering::Acquire) {
            unsafe { self.volume.SetMute(true, &self.context)? };
            self.changed = true;
        }
        Ok(())
    }

    fn restore(&mut self) -> windows::core::Result<()> {
        if self.changed && !self.externally_unmuted.load(Ordering::Acquire) && self.muted()? && !self.externally_unmuted.load(Ordering::Acquire) {
            unsafe { self.volume.SetMute(false, &self.context)? };
        }
        self.changed = false;
        Ok(())
    }
}

impl Drop for EndpointMute {
    fn drop(&mut self) {
        if self.changed {
            let _ = self.restore();
        }
        unsafe {
            let _ = self.volume.UnregisterControlChangeNotify(&self.callback);
        }
    }
}

struct Apartment;
impl Drop for Apartment {
    fn drop(&mut self) {
        unsafe { CoUninitialize() }
    }
}

fn guard(alive: &AtomicBool, output: &mut impl Write) -> Result<()> {
    let unavailable = || DeskError::platform("本机静音不可用：未检测到静音前后独立的回传声音，请先播放持续声音并检查默认播放设备");
    unsafe { CoInitializeEx(None, COINIT_MULTITHREADED).ok() }.map_err(failed("初始化声音保护"))?;
    let _apartment = Apartment;
    // Holding the mutex until rollback completes prevents a second lease restoring over this one.
    let handle = unsafe { CreateMutexW(None, false, w!("Local\\QuietDesk.LocalMute.Guard.v1")) }.map_err(failed("锁定本机静音操作"))?;
    let _handle = MutexHandle(handle);
    if !matches!(unsafe { WaitForSingleObject(handle, 0) }, WAIT_OBJECT_0 | WAIT_ABANDONED) {
        return Err(DeskError::platform("本机正在处理另一项静音或恢复操作"));
    }
    let devices: IMMDeviceEnumerator = unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_INPROC_SERVER) }.map_err(failed("读取声音设备"))?;
    let default = || unsafe { devices.GetDefaultAudioEndpoint(eRender, eConsole) };
    let device = default().map_err(failed("获取默认播放设备"))?;
    let id = audio::device_id(&device).map_err(failed("读取播放设备标识"))?;
    let is_current = || default().and_then(|device| audio::device_id(&device)).is_ok_and(|current| current == id);
    let volume: IAudioEndpointVolume = unsafe { device.Activate(CLSCTX_INPROC_SERVER, None) }.map_err(failed("读取播放设备静音状态"))?;
    if unsafe { volume.QueryHardwareSupport() }.map_err(failed("读取播放设备硬件能力"))? & ENDPOINT_HARDWARE_SUPPORT_MUTE == 0 {
        return Err(DeskError::platform("本机静音不可用：默认播放设备未提供硬件静音"));
    }
    let mut mute = EndpointMute::observe(volume).map_err(failed("监听本机静音变更"))?;
    let probe = audio::open_mute_probe(&device).map_err(failed("验证独立回传声音"))?;
    let stopped = || !alive.load(Ordering::Acquire);
    let verify = || {
        if probe.has_live_signal(stopped).map_err(failed("验证独立回传声音"))? && is_current() && !stopped() { Ok(()) } else { Err(unavailable()) }
    };
    let result = (|| {
        verify()?;
        mute.acquire().map_err(failed("静音默认播放设备"))?;
        verify()?;
        if !mute.muted().map_err(failed("核对默认播放设备静音"))? || mute.externally_unmuted.load(Ordering::Acquire) {
            return Err(unavailable());
        }
        writeln!(output, "OK").and_then(|()| output.flush()).map_err(|_| DeskError::platform("共享已结束"))?;
        while !stopped() && is_current() && !mute.externally_unmuted.load(Ordering::Acquire) && mute.muted().unwrap_or(false) {
            std::thread::sleep(Duration::from_millis(100));
        }
        if !stopped() {
            let _ = writeln!(output, "本机静音已撤销：默认播放设备或本机静音状态发生变化").and_then(|()| output.flush());
        }
        Ok(())
    })();
    // Retry transient unplug errors on the original control only. Reopening by default would change a different endpoint.
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        match mute.restore() {
            Ok(()) => return result,
            Err(_) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(250)),
            Err(error) => return Err(failed("无法恢复原播放设备的静音状态，请在 Windows 中检查该设备")(error)),
        }
    }
}

struct MutexHandle(windows::Win32::Foundation::HANDLE);

impl Drop for MutexHandle {
    fn drop(&mut self) {
        unsafe {
            let _ = windows::Win32::System::Threading::ReleaseMutex(self.0);
            let _ = CloseHandle(self.0);
        }
    }
}

pub fn run_guard_if_requested() -> bool {
    if std::env::args_os().nth(1).is_none_or(|arg| arg != GUARD) {
        return false;
    }
    let mut input = std::io::stdin().lock();
    let mut start = [0];
    if input.read_exact(&mut start).is_err() || start[0] != START {
        return true;
    }
    drop(input);
    let alive = Arc::new(AtomicBool::new(true));
    let lease = alive.clone();
    if std::thread::Builder::new()
        .name("local-mute-lease".into())
        .spawn(move || {
            let _ = std::io::stdin().lock().read(&mut [0]);
            lease.store(false, Ordering::Release);
        })
        .is_err()
    {
        return true;
    }
    let mut output = std::io::stdout().lock();
    if let Err(error) = guard(&alive, &mut output) {
        let _ = writeln!(output, "{error}").and_then(|()| output.flush());
    }
    true
}
