use quietdesk_core::{
    capabilities::SessionCapability,
    peer::PeerHandle,
    wire::{Message, MessageKind},
};
use std::{
    ffi::{CString, c_char, c_int, c_void},
    ptr::NonNull,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

pub const CAPABILITIES: &[SessionCapability] = &[SessionCapability::SessionMicrophone];
const PCM: usize = 1920;
const HEADER: usize = 9;
const START_TIMEOUT: Duration = Duration::from_secs(4);
const APPROVAL_TIMEOUT: Duration = Duration::from_secs(30);
const SOURCE_BUSY: c_int = -2;

const OFFER: u8 = 1;
const READY: u8 = 2;
const STOP: u8 = 3;
const AUDIO: u8 = 4;
const MUTE: u8 = 5;
const UNMUTE: u8 = 6;

#[derive(Clone, Copy, Default, PartialEq, Eq)]
#[cfg_attr(test, derive(Debug))]
pub enum Status {
    #[default]
    Unavailable,
    Ready,
    Pending,
    Starting,
    Live,
    Muted,
    Stopped,
    Failed,
    SourceBusy,
}

impl Status {
    pub fn in_use(self) -> bool {
        matches!(
            self,
            Self::Pending | Self::Starting | Self::Live | Self::Muted
        )
    }

    pub fn viewer_label(self) -> &'static str {
        match self {
            Self::Unavailable => "",
            Self::Ready => "会话麦克风已关闭 · Ctrl+Alt+Shift+7 请求开启",
            Self::Pending => "正在等待对方批准麦克风 · Ctrl+Alt+Shift+7 取消",
            Self::Starting => "正在开启麦克风 · Ctrl+Alt+Shift+7 停止",
            Self::Live => "正在发送麦克风声音 · Ctrl+Alt+Shift+8 静音 · Ctrl+Alt+Shift+7 停止",
            Self::Muted => "麦克风已静音 · Ctrl+Alt+Shift+8 恢复 · Ctrl+Alt+Shift+7 停止",
            Self::Stopped => "麦克风已停止 · Ctrl+Alt+Shift+7 再次请求",
            Self::Failed => "PipeWire 麦克风不可用 · Ctrl+Alt+Shift+7 重试",
            Self::SourceBusy => "其他 QuietDesk 会话正在使用麦克风 · Ctrl+Alt+Shift+7 重试",
        }
    }
}

#[derive(Clone, Copy)]
pub enum Action {
    Request,
    Accept,
    Stop,
    ToggleMute,
}

#[derive(Default)]
pub struct Controls {
    pub status: Status,
    pub action: Option<(u64, Action)>,
    pub id: u64,
}

pub type Panel = Arc<Mutex<Controls>>;

unsafe extern "C" {
    fn qd_microphone_open(serial: *const c_char, name: *const c_char) -> *mut c_void;
    fn qd_microphone_close(device: *mut c_void);
    fn qd_microphone_status(device: *mut c_void) -> c_int;
    fn qd_microphone_read(device: *mut c_void, buffer: *mut u8, count: usize) -> bool;
    fn qd_microphone_write(device: *mut c_void, buffer: *const u8, count: usize);
    fn qd_microphone_clear(device: *mut c_void);
}

struct Device(NonNull<c_void>);

// The handle has one owner. PipeWire callbacks and PCM access share its thread-loop lock.
unsafe impl Send for Device {}

impl Device {
    fn open(serial: Option<&CString>, id: u64) -> Option<Self> {
        let name =
            CString::new(format!("quietdesk_session_mic_{}_{id}", std::process::id())).unwrap();
        NonNull::new(unsafe {
            qd_microphone_open(
                serial.map_or(std::ptr::null(), |s| s.as_ptr()),
                name.as_ptr(),
            )
        })
        .map(Self)
    }

    fn status(&self) -> c_int {
        unsafe { qd_microphone_status(self.0.as_ptr()) }
    }

    fn clear(&self) {
        unsafe { qd_microphone_clear(self.0.as_ptr()) }
    }

    fn read(&self, pcm: &mut [u8]) -> bool {
        unsafe { qd_microphone_read(self.0.as_ptr(), pcm.as_mut_ptr(), pcm.len()) }
    }

    fn write(&self, pcm: &[u8]) {
        unsafe { qd_microphone_write(self.0.as_ptr(), pcm.as_ptr(), pcm.len()) }
    }
}

impl Drop for Device {
    fn drop(&mut self) {
        unsafe { qd_microphone_close(self.0.as_ptr()) };
    }
}

enum Role {
    Sender(CString),
    Receiver,
}

pub struct Microphone {
    role: Role,
    panel: Panel,
    status: Status,
    id: u64,
    deadline: Instant,
    device: Option<Device>,
    send_consent: Option<Arc<()>>,
    peer: Option<PeerHandle>,
}

impl Microphone {
    pub fn sender(panel: Panel, serial: CString) -> Self {
        Self::new(panel, Role::Sender(serial))
    }

    pub fn receiver(panel: Panel) -> Self {
        Self::new(panel, Role::Receiver)
    }

    fn new(panel: Panel, role: Role) -> Self {
        Self {
            role,
            panel,
            status: Status::Unavailable,
            id: 0,
            deadline: Instant::now(),
            device: None,
            send_consent: None,
            peer: None,
        }
    }

    fn publish(&mut self, status: Status) {
        self.send_consent =
            (status == Status::Live && matches!(self.role, Role::Sender(_))).then(|| Arc::new(()));
        self.status = status;
        let mut panel = self.panel.lock().unwrap();
        panel.status = status;
        panel.id = self.id;
    }

    fn message(&self, peer: &PeerHandle, tag: u8, payload: &[u8]) {
        let mut body = Vec::with_capacity(HEADER + payload.len());
        body.push(tag);
        body.extend(self.id.to_be_bytes());
        body.extend(payload);
        let message = Message::new(MessageKind::SessionMicrophone, body);
        if tag == AUDIO {
            if let Some(consent) = &self.send_consent {
                let _ = peer.send_microphone_period(&message, consent);
            }
        } else {
            let _ = peer.send(&message);
        }
    }

    fn stop(&mut self, peer: &PeerHandle, status: Status) {
        self.publish(status);
        self.message(peer, STOP, &[]);
        self.device.take();
    }

    fn open(&mut self, peer: &PeerHandle) {
        let serial = match &self.role {
            Role::Sender(serial) => Some(serial),
            Role::Receiver => None,
        };
        self.device = Device::open(serial, self.id);
        if self.device.is_some() {
            self.deadline = Instant::now() + START_TIMEOUT;
            self.publish(Status::Starting);
        } else {
            self.stop(peer, Status::Failed);
        }
    }

    fn receive(&mut self, peer: &PeerHandle, body: &[u8]) {
        let Some((&[tag, id @ ..], pcm)) = body.split_first_chunk::<HEADER>() else {
            return;
        };
        let id = u64::from_be_bytes(id);
        let receiver = matches!(self.role, Role::Receiver);
        if tag == OFFER && receiver && id > self.id && pcm.is_empty() && !self.status.in_use() {
            self.id = id;
            self.deadline = Instant::now() + APPROVAL_TIMEOUT;
            self.publish(Status::Pending);
            return;
        }
        if id != self.id || !self.status.in_use() {
            return;
        }
        match (tag, pcm.len(), receiver, self.status) {
            (STOP, 0, _, _) => {
                self.publish(Status::Stopped);
                self.device.take();
            }
            (READY, 0, false, Status::Pending) => self.open(peer),
            (MUTE, 0, true, Status::Live) => {
                self.device.as_ref().unwrap().clear();
                self.publish(Status::Muted);
            }
            (UNMUTE, 0, true, Status::Muted) => self.publish(Status::Live),
            (AUDIO, PCM, true, Status::Live) => self.device.as_ref().unwrap().write(pcm),
            _ => {}
        }
    }

    pub fn update(&mut self, peer: &PeerHandle, body: Option<&[u8]>) {
        if self.status == Status::Unavailable {
            self.peer = Some(peer.clone());
            self.publish(Status::Ready);
        }
        // Consume a local stop before processing further input from the wire.
        let action = self
            .panel
            .lock()
            .unwrap()
            .action
            .take()
            .filter(|(id, _)| *id == self.id)
            .map(|(_, action)| action);
        match action {
            Some(Action::Request)
                if !self.status.in_use() && matches!(self.role, Role::Sender(_)) =>
            {
                self.id += 1;
                self.deadline = Instant::now() + APPROVAL_TIMEOUT;
                self.publish(Status::Pending);
                self.message(peer, OFFER, &[]);
            }
            Some(Action::Accept)
                if self.status == Status::Pending && matches!(self.role, Role::Receiver) =>
            {
                self.open(peer);
            }
            Some(Action::Stop) if self.status.in_use() => self.stop(peer, Status::Stopped),
            Some(Action::ToggleMute) if matches!(self.role, Role::Sender(_)) => match self.status {
                Status::Live => {
                    self.publish(Status::Muted);
                    self.message(peer, MUTE, &[]);
                }
                Status::Muted => {
                    self.device.as_ref().unwrap().clear();
                    self.publish(Status::Live);
                    self.message(peer, UNMUTE, &[]);
                }
                _ => {}
            },
            _ => {}
        }
        if let Some(body) = body {
            self.receive(peer, body);
            return;
        }
        let now = Instant::now();
        if self.status == Status::Pending && now >= self.deadline {
            self.stop(peer, Status::Stopped);
        }
        let Some(device) = &self.device else { return };
        let health = device.status();
        if health == SOURCE_BUSY {
            self.stop(peer, Status::SourceBusy);
        } else if health < 0 || (self.status == Status::Starting && now >= self.deadline) {
            self.stop(peer, Status::Failed);
        } else if matches!(self.role, Role::Receiver) {
            if self.status == Status::Starting && health == 1 {
                self.publish(Status::Live);
                self.message(peer, READY, &[]);
            }
        } else {
            let mut pcm = [0; PCM];
            if device.read(&mut pcm) {
                self.deadline = now + START_TIMEOUT;
                if self.status == Status::Starting {
                    self.publish(Status::Live);
                }
                if self.status == Status::Live {
                    self.message(peer, AUDIO, &pcm);
                }
            } else if now >= self.deadline {
                self.stop(peer, Status::Failed);
            }
        }
    }
}

impl Drop for Microphone {
    fn drop(&mut self) {
        self.send_consent.take();
        if self.status.in_use()
            && let Some(peer) = &self.peer
        {
            self.message(peer, STOP, &[]);
        }
        *self.panel.lock().unwrap() = Controls::default();
        self.device.take();
    }
}

#[cfg(test)]
mod checks;
