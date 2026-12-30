//! Full gamepad snapshots on the ordered session control channel.

use crate::error::{DeskError, Result};
use crate::peer::PeerHandle;
use crate::wire::{Message, MessageKind};
use serde::{Deserialize, Serialize};
use std::time::Duration;
use tokio::time::Instant;

pub const SLOTS: usize = 4;
pub const BUTTON_MASK: u32 = (1 << 18) - 1;
pub const POLL: Duration = Duration::from_millis(16);
pub const HEARTBEAT: Duration = Duration::from_millis(96);
pub const LEASE: Duration = Duration::from_millis(350);

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Deserialize, Serialize)]
pub struct GamepadState {
    pub buttons: u32,
    /// Left X/Y, then right X/Y. Up and right are positive. -32768 is reserved.
    pub sticks: [i16; 4],
    pub triggers: [u8; 2],
}

impl GamepadState {
    pub fn mapped(buttons: u32, sticks: [f64; 4], triggers: [f64; 2]) -> Self {
        let quantize = |value: f64, dead: f64| ((value - dead).max(0.0) / (1.0 - dead)).min(1.0);
        let mut mapped = [0; 4];
        for i in [0, 2] {
            let x = sticks[i];
            let y = sticks[i + 1];
            let magnitude = x.hypot(y);
            if magnitude.is_finite() && magnitude > 0.15 {
                let scale = quantize(magnitude, 0.15) * f64::from(i16::MAX) / magnitude;
                mapped[i] = (x * scale).round() as i16;
                mapped[i + 1] = (y * scale).round() as i16;
            }
        }
        Self { buttons: buttons & BUTTON_MASK, sticks: mapped, triggers: triggers.map(|value| (quantize(value, 0.05) * 255.0).round() as u8) }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Deserialize, Serialize)]
pub struct Device {
    pub slot: u8,
    /// Monotonic for a slot across focus grants and physical device replacements.
    pub generation: u64,
}

impl Device {
    pub(crate) fn index(self) -> Result<usize> {
        if self.generation == 0 || usize::from(self.slot) >= SLOTS {
            return Err(DeskError::invalid("手柄槽位或设备世代无效"));
        }
        Ok(usize::from(self.slot))
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
pub struct Update {
    pub device: Device,
    pub sequence: u64,
    pub state: Option<GamepadState>,
}

#[derive(Debug, Deserialize, Serialize)]
pub struct WireUpdate {
    #[serde(flatten)]
    pub update: Update,
    pub revision: u64,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Deserialize, Serialize)]
pub struct Feedback {
    pub device: Device,
    /// Left/right main motors and left/right trigger motors. None retires the device lease.
    pub motors: Option<[u8; 4]>,
}

/// An opened and verified virtual device provider for one authenticated session. The
/// provider owns its physical virtual slots exclusively and releases them on drop.
pub trait HostGamepads: Send {
    /// None clears the virtual device (including feedback) before returning.
    fn set_state(&mut self, slot: u8, state: Option<GamepadState>);
    fn motors(&mut self, slot: u8) -> Option<[u8; 4]>;
}

struct Live {
    state: GamepadState,
    deadline: Instant,
    feedback: Option<([u8; 4], Instant)>,
}

#[derive(Default)]
struct Slot {
    generation: u64,
    sequence: u64,
    live: Option<Live>,
}

pub(crate) struct HostDevices {
    backend: Box<dyn HostGamepads>,
    slots: [Slot; SLOTS],
}

impl HostDevices {
    pub fn new(backend: Box<dyn HostGamepads>) -> Self {
        Self { backend, slots: Default::default() }
    }

    pub fn active(&self) -> bool {
        self.slots.iter().any(|slot| slot.live.is_some())
    }

    pub fn receive(&mut self, update: Update, peer: &PeerHandle) -> Result<()> {
        let slot = &mut self.slots[update.device.index()?];
        if update.sequence == 0 || update.state.is_some_and(|state| state.buttons & !BUTTON_MASK != 0 || state.sticks.contains(&i16::MIN)) {
            return Err(DeskError::invalid("手柄状态无效"));
        }
        let now = Instant::now();
        if slot.live.as_ref().is_some_and(|live| now >= live.deadline) {
            Self::retire(slot, &mut *self.backend, update.device.slot, Some(peer))?;
        }
        let generation = update.device.generation;
        if generation < slot.generation || generation == slot.generation && (update.sequence <= slot.sequence || slot.live.is_none()) {
            return Ok(());
        }
        if generation != slot.generation {
            Self::retire(slot, &mut *self.backend, update.device.slot, None)?;
            slot.generation = generation;
        }
        slot.sequence = update.sequence;
        let Some(state) = update.state else {
            return Self::retire(slot, &mut *self.backend, update.device.slot, None);
        };
        match &mut slot.live {
            Some(live) => {
                if live.state != state {
                    self.backend.set_state(update.device.slot, Some(state));
                    live.state = state;
                }
                live.deadline = now + LEASE;
            }
            None if update.sequence == 1 && state == GamepadState::default() => {
                self.backend.set_state(update.device.slot, Some(state));
                slot.live = Some(Live { state, deadline: now + LEASE, feedback: None });
            }
            None => Self::retire(slot, &mut *self.backend, update.device.slot, Some(peer))?,
        }
        Ok(())
    }

    fn retire(slot: &mut Slot, backend: &mut dyn HostGamepads, index: u8, peer: Option<&PeerHandle>) -> Result<()> {
        if slot.live.take().is_some() {
            backend.set_state(index, None);
        }
        if let Some(peer) = peer {
            Self::send_feedback(peer, index, slot.generation, None)?;
        }
        Ok(())
    }

    fn send_feedback(peer: &PeerHandle, slot: u8, generation: u64, motors: Option<[u8; 4]>) -> Result<()> {
        peer.send(&Message::json(MessageKind::GamepadFeedback, &Feedback { device: Device { slot, generation }, motors })?)
    }

    pub fn poll(&mut self, peer: &PeerHandle) -> Result<()> {
        let now = Instant::now();
        for (i, slot) in self.slots.iter_mut().enumerate() {
            let Some(live) = &mut slot.live else { continue };
            let index = i as u8;
            if now >= live.deadline {
                Self::retire(slot, &mut *self.backend, index, Some(peer))?;
                continue;
            }
            let motors = self.backend.motors(index).unwrap_or_default();
            if live.feedback.map_or(motors != [0; 4], |(last, sent)| motors != last || motors != [0; 4] && now >= sent + HEARTBEAT) {
                Self::send_feedback(peer, index, slot.generation, Some(motors))?;
                live.feedback = Some((motors, now));
            }
        }
        Ok(())
    }

    pub fn clear(&mut self, peer: Option<&PeerHandle>) {
        for (index, slot) in self.slots.iter_mut().enumerate() {
            if slot.live.is_some() {
                let _ = Self::retire(slot, &mut *self.backend, index as u8, peer);
            }
        }
    }
}

impl Drop for HostDevices {
    fn drop(&mut self) {
        self.clear(None);
    }
}

struct LocalDevice<D> {
    handle: D,
    generation: u64,
    sequence: u64,
    reported: Option<(GamepadState, Instant)>,
    vibrating_until: Option<Instant>,
}

/// One source per viewer window. Device identity is the OS handle, independent
/// of its position in the platform's current enumeration.
pub struct ViewerDevices<D> {
    slots: [Option<LocalDevice<D>>; SLOTS],
    last_generation: u64,
}

impl<D> Default for ViewerDevices<D> {
    fn default() -> Self {
        Self { slots: Default::default(), last_generation: 0 }
    }
}

impl<D: Eq> ViewerDevices<D> {
    pub fn poll(&mut self, devices: impl IntoIterator<Item = (D, GamepadState)>, now: Instant, mut vibrate: impl FnMut(&D, [u8; 4]) -> bool) -> Vec<Update> {
        let mut readings = devices.into_iter().map(Some).collect::<Vec<_>>();
        let mut updates = Vec::new();
        for (index, slot) in self.slots.iter_mut().enumerate() {
            let Some(device) = slot else { continue };
            let reading = readings.iter_mut().find(|reading| reading.as_ref().is_some_and(|(handle, _)| *handle == device.handle)).and_then(Option::take);
            let Some((_, state)) = reading else {
                Self::remove(index, slot, &mut vibrate, &mut updates);
                continue;
            };
            if device.vibrating_until.is_some_and(|deadline| now >= deadline) {
                vibrate(&device.handle, [0; 4]);
                device.vibrating_until = None;
            }
            if device.reported.map_or(state == GamepadState::default(), |(last, sent)| last != state || now >= sent + HEARTBEAT) {
                device.sequence += 1;
                device.reported = Some((state, now));
                updates.push(Update { device: Device { slot: index as u8, generation: device.generation }, sequence: device.sequence, state: Some(state) });
            }
        }
        for ((index, slot), (handle, state)) in self.slots.iter_mut().enumerate().filter(|(_, slot)| slot.is_none()).zip(readings.into_iter().flatten()) {
            self.last_generation += 1;
            let mut device = LocalDevice { handle, generation: self.last_generation, sequence: 0, reported: None, vibrating_until: None };
            if state == GamepadState::default() {
                device.sequence = 1;
                device.reported = Some((state, now));
                updates.push(Update { device: Device { slot: index as u8, generation: device.generation }, sequence: 1, state: Some(state) });
            }
            *slot = Some(device);
        }
        updates
    }

    pub fn feedback(&mut self, feedback: Feedback, now: Instant, mut vibrate: impl FnMut(&D, [u8; 4]) -> bool) {
        let Ok(index) = feedback.device.index() else { return };
        let slot = &mut self.slots[index];
        let Some(device) = slot.as_mut().filter(|device| device.generation == feedback.device.generation && device.reported.is_some()) else { return };
        match feedback.motors {
            Some(motors) => {
                if vibrate(&device.handle, motors) {
                    device.vibrating_until = (motors != [0; 4]).then_some(now + LEASE);
                }
            }
            None => {
                if device.vibrating_until.is_some() {
                    vibrate(&device.handle, [0; 4]);
                }
                *slot = None;
            }
        }
    }

    pub fn clear(&mut self, mut vibrate: impl FnMut(&D, [u8; 4]) -> bool) -> Vec<Update> {
        let mut updates = Vec::new();
        for (index, slot) in self.slots.iter_mut().enumerate() {
            Self::remove(index, slot, &mut vibrate, &mut updates);
        }
        updates
    }

    fn remove(index: usize, slot: &mut Option<LocalDevice<D>>, vibrate: &mut impl FnMut(&D, [u8; 4]) -> bool, updates: &mut Vec<Update>) {
        let Some(device) = slot.take() else { return };
        if device.vibrating_until.is_some() {
            vibrate(&device.handle, [0; 4]);
        }
        if device.reported.is_some() {
            updates.push(Update { device: Device { slot: index as u8, generation: device.generation }, sequence: device.sequence + 1, state: None });
        }
    }
}
