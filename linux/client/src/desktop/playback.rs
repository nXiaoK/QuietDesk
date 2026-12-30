use super::native::*;
use quietdesk_core::audio::{AudioPlayout, FRAMES_PER_PACKET, SAMPLE_RATE};
use quietdesk_core::audio_session::{AudioPlayback, PlaybackEvent, PlaybackWorker};
use quietdesk_core::error::{DeskError, Result};
use std::ffi::CString;
use std::num::NonZeroU32;
use std::ptr;
use std::time::Duration;
use tokio::sync::watch;
use tokio::time::{MissedTickBehavior, interval};

struct Device(u32);

impl Device {
    fn open(name: Option<&CString>) -> Result<Self> {
        let id = unsafe { qd_audio_open(name.map_or(ptr::null(), |name| name.as_ptr())) };
        if id == 0 { Err(error()) } else { Ok(Self(id)) }
    }
}

impl Drop for Device {
    fn drop(&mut self) {
        unsafe { qd_audio_close(self.0) }
    }
}

pub fn start(
    epoch: NonZeroU32,
    paused: bool,
    selection: watch::Receiver<Option<CString>>,
) -> AudioPlayback {
    let (playback, worker) = AudioPlayback::channel(paused);
    tokio::spawn(async move {
        let events = worker.events.clone();
        if let Err(error) = play(worker, epoch, selection).await {
            let _ = events.send(PlaybackEvent::Failed(error)).await;
        }
    });
    playback
}

async fn play(
    mut worker: PlaybackWorker,
    epoch: NonZeroU32,
    mut selection: watch::Receiver<Option<CString>>,
) -> Result<()> {
    let mut device = Device::open(selection.borrow_and_update().as_ref())?;
    let mut state = *worker.paused.borrow_and_update();
    let mut playout = AudioPlayout::new(epoch)?;
    let mut clock = interval(Duration::from_secs_f64(
        FRAMES_PER_PACKET as f64 / f64::from(SAMPLE_RATE),
    ));
    clock.set_missed_tick_behavior(MissedTickBehavior::Skip);
    if worker.events.send(PlaybackEvent::Ready).await.is_err() {
        return Ok(());
    }
    loop {
        tokio::select! {
            biased;
            change = worker.paused.changed() => {
                if change.is_err() { return Ok(()); }
                state = *worker.paused.borrow_and_update();
                unsafe { qd_audio_clear(device.0) };
                playout.reset(epoch)?;
            }
            change = selection.changed() => {
                if change.is_err() { return Ok(()); }
                drop(device);
                device = Device::open(selection.borrow_and_update().as_ref())?;
                playout.reset(epoch)?;
            }
            packet = worker.packets.recv() => {
                let Some(packet) = packet else { return Ok(()); };
                if !state.paused {
                    playout.push(packet, periods(&device)?);
                }
            }
            _ = clock.tick(), if !state.paused => {
                if let Some(samples) = playout.next(periods(&device)?)?
                    && unsafe { qd_audio_write(device.0, samples.as_ptr(), samples.len() as u32) } < 0
                {
                    return Err(error());
                }
            }
        }
    }
}

fn periods(device: &Device) -> Result<usize> {
    usize::try_from(unsafe { qd_audio_periods(device.0) })
        .map_err(|_| DeskError::platform("声音设备已停止。请重新选择输出并开启远端声音。"))
}
