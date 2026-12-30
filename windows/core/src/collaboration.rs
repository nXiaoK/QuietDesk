//! Collaboration contract for the shared Windows and Android core.

use crate::audio::AudioPacket;
use crate::capabilities::{SessionCapabilities, SessionCapability};
use crate::error::{DeskError, Result};
use crate::session_permissions::{SessionPermission, SessionPermissionSnapshot};
use crate::wire::{ByteReader, Message, MessageKind};
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Surface {
    Annotation,
    Pen,
    Touch,
}

impl Surface {
    pub(crate) fn kind(self) -> MessageKind {
        match self {
            Self::Annotation => MessageKind::AnnotationUpdate,
            Self::Pen => MessageKind::PenUpdate,
            Self::Touch => MessageKind::TouchUpdate,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Point {
    pub id: u8,
    pub x: u16,
    pub y: u16,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pressure: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tilt_x: Option<i16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tilt_y: Option<i16>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SurfaceAction {
    Points,
    Clear,
    Begin,
    Update,
    End,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SurfaceUpdate {
    pub revision: u64,
    pub sequence: u64,
    pub canvas: u32,
    pub action: SurfaceAction,
    pub points: Vec<Point>,
}

impl SurfaceUpdate {
    fn validate(&self, surface: Surface) -> Result<()> {
        use Surface::{Annotation, Pen, Touch};
        use SurfaceAction::*;
        let limit = match (surface, self.action) {
            (Annotation, Points) => 32,
            (Annotation, Clear) | (Pen | Touch, End) => 0,
            (Pen, Begin | Update) => 1,
            (Touch, Begin | Update) => 10,
            _ => return Err(invalid()),
        };
        if self.revision == 0 || self.sequence == 0 || self.canvas == 0 || self.points.len() > limit || self.points.is_empty() != (limit == 0) {
            return Err(invalid());
        }
        let mut ids = 0u16;
        for point in &self.points {
            if point.x > 10_000 || point.y > 10_000 {
                return Err(invalid());
            }
            if surface == Touch {
                if point.id >= 10 || ids & (1 << point.id) != 0 {
                    return Err(invalid());
                }
                ids |= 1 << point.id;
            } else if point.id != 0 {
                return Err(invalid());
            }
            if surface == Pen {
                if !point.pressure.is_some_and(|pressure| pressure <= 10_000)
                    || !point.tilt_x.is_some_and(|tilt| (-9_000..=9_000).contains(&tilt))
                    || !point.tilt_y.is_some_and(|tilt| (-9_000..=9_000).contains(&tilt))
                {
                    return Err(invalid());
                }
            } else if point.pressure.is_some() || point.tilt_x.is_some() || point.tilt_y.is_some() {
                return Err(invalid());
            }
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TalkAction {
    Start,
    Stop,
}

#[derive(Clone, Copy, Debug, Serialize, Deserialize)]
pub struct TalkControl {
    pub revision: u64,
    pub epoch: u32,
    pub action: TalkAction,
}

impl TalkControl {
    fn validate(self) -> Result<()> {
        if self.revision == 0 || self.epoch == 0 {
            return Err(invalid());
        }
        Ok(())
    }
}

#[derive(Debug)]
pub enum Packet {
    Surface(Surface, SurfaceUpdate),
    TalkControl(TalkControl),
    TalkFrame { revision: u64, packet: AudioPacket },
}

impl Packet {
    pub fn message(&self) -> Result<Message> {
        match self {
            Self::Surface(surface, update) => {
                update.validate(*surface)?;
                Message::json(surface.kind(), update)
            }
            Self::TalkControl(control) => {
                control.validate()?;
                Message::json(MessageKind::TalkControl, control)
            }
            Self::TalkFrame { revision, packet } => {
                Self::validate_talk_frame(*revision, packet)?;
                let mut payload = revision.to_be_bytes().to_vec();
                payload.extend(packet.message().payload);
                Ok(Message::new(MessageKind::TalkFrame, payload))
            }
        }
    }

    pub fn decode(message: &Message) -> Result<Self> {
        match message.kind {
            MessageKind::TalkControl => {
                let control: TalkControl = message.read_json()?;
                control.validate()?;
                Ok(Self::TalkControl(control))
            }
            MessageKind::TalkFrame => {
                let mut reader = ByteReader::new(&message.payload);
                let revision = reader.u64()?;
                let packet = AudioPacket::read(reader.bytes(reader.remaining())?)?;
                Self::validate_talk_frame(revision, &packet)?;
                Ok(Self::TalkFrame { revision, packet })
            }
            kind => {
                let surface = match kind {
                    MessageKind::AnnotationUpdate => Surface::Annotation,
                    MessageKind::PenUpdate => Surface::Pen,
                    MessageKind::TouchUpdate => Surface::Touch,
                    _ => return Err(invalid()),
                };
                let update: SurfaceUpdate = message.read_json()?;
                update.validate(surface)?;
                Ok(Self::Surface(surface, update))
            }
        }
    }

    fn validate_talk_frame(revision: u64, packet: &AudioPacket) -> Result<()> {
        if revision == 0 || packet.sequence() == 0 || packet.channels() != 2 || packet.previous_opus_payload().is_some() {
            return Err(invalid());
        }
        Ok(())
    }
}

fn invalid() -> DeskError {
    DeskError::invalid("协作消息无效")
}

/// Capability intersection for one authenticated control connection.
pub struct Access<'a>(&'a SessionCapabilities);

impl<'a> Access<'a> {
    pub fn new(capabilities: &'a SessionCapabilities) -> Self {
        Self(capabilities)
    }

    pub fn required_permission(&self, kind: MessageKind, sending: bool) -> Option<SessionPermission> {
        use SessionCapability as Cap;
        use SessionPermission as Grant;
        let from_viewer = if sending { self.0.is_viewer() } else { self.0.is_host() };
        let (capability, permission) = match kind {
            MessageKind::AnnotationUpdate => (Cap::Annotation, Grant::ANNOTATE),
            MessageKind::PenUpdate if from_viewer => (Cap::PenInput, Grant::INPUT | Grant::PEN),
            MessageKind::TouchUpdate if from_viewer => (Cap::TouchInput, Grant::INPUT | Grant::TOUCH),
            MessageKind::TalkControl | MessageKind::TalkFrame if from_viewer => (Cap::TalkToHost, Grant::TALK_TO_HOST),
            MessageKind::TalkControl | MessageKind::TalkFrame => (Cap::TalkToViewer, Grant::TALK_TO_VIEWER),
            _ => return None,
        };
        (self.0.supports(Cap::SessionPermissions) && self.0.supports(capability)).then_some(Grant::VIEW | permission)
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum Effect {
    Draw(Vec<Point>),
    Clear,
    Contacts(Surface, Vec<Point>),
    StartTalk(u32),
    Play(AudioPacket),
    StopTalk,
}

#[derive(Default)]
struct SurfaceState {
    sequence: u64,
    last_update: Option<u64>,
    contact_deadline: Option<u64>,
}

/// Serialize policy changes, timers, incoming messages and effect commits per connection.
pub struct Receiver {
    capabilities: SessionCapabilities,
    snapshot: Option<SessionPermissionSnapshot>,
    local: SessionPermission,
    canvas: u32,
    surfaces: [SurfaceState; 3],
    annotation_points: usize,
    talk_epoch: u32,
    talk_sequence: u64,
    talk_deadline: Option<u64>,
    last_talk_start: Option<u64>,
    last_talk_frame: Option<u64>,
}

impl Receiver {
    pub fn new(access: Access<'_>) -> Self {
        Self {
            capabilities: access.0.clone(),
            snapshot: None,
            local: SessionPermission::default(),
            canvas: 0,
            surfaces: Default::default(),
            annotation_points: 0,
            talk_epoch: 0,
            talk_sequence: 0,
            talk_deadline: None,
            last_talk_start: None,
            last_talk_frame: None,
        }
    }

    /// A None snapshot ends the session. Create a new receiver for a new connection.
    pub fn configure(&mut self, snapshot: Option<SessionPermissionSnapshot>, local: SessionPermission, canvas: u32) -> Vec<Effect> {
        let canvas_changed = canvas != self.canvas;
        self.snapshot = snapshot;
        self.local = local;
        self.canvas = canvas;
        let mut effects = Vec::new();
        if (canvas_changed || !self.allows(MessageKind::AnnotationUpdate)) && self.annotation_points > 0 {
            self.annotation_points = 0;
            effects.push(Effect::Clear);
        }
        for surface in [Surface::Pen, Surface::Touch] {
            if canvas_changed || !self.allows(surface.kind()) {
                effects.extend(self.release(surface));
            }
        }
        if !self.allows(MessageKind::TalkControl) {
            effects.extend(self.stop_talk());
        }
        effects
    }

    pub fn next_expiry(&self) -> Option<u64> {
        self.surfaces.iter().filter_map(|surface| surface.contact_deadline).chain(self.talk_deadline).min()
    }

    pub fn release_contacts(&mut self) -> impl Iterator<Item = Effect> {
        [self.release(Surface::Pen), self.release(Surface::Touch)].into_iter().flatten()
    }

    /// Supply elapsed milliseconds from a local monotonic clock, including during silence.
    pub fn expire(&mut self, now: u64) -> Vec<Effect> {
        let mut effects = Vec::new();
        for surface in [Surface::Pen, Surface::Touch] {
            if self.surfaces[surface as usize].contact_deadline.is_some_and(|deadline| now >= deadline) {
                effects.extend(self.release(surface));
            }
        }
        if self.talk_deadline.is_some_and(|deadline| now >= deadline) {
            effects.extend(self.stop_talk());
        }
        effects
    }

    /// Run expire before receive so cleanup can be committed even if decoding fails.
    pub fn receive(&mut self, message: &Message, now: u64) -> Result<Vec<Effect>> {
        let Some(snapshot) = self.snapshot.filter(|_| self.allows(message.kind)) else {
            return Ok(Vec::new());
        };
        Ok(match Packet::decode(message)? {
            Packet::Surface(surface, update)
                if update.canvas == self.canvas
                    && (update.revision == snapshot.revision || (update.action == SurfaceAction::End && update.revision < snapshot.revision)) =>
            {
                self.apply_surface(surface, update, now)
            }
            Packet::TalkControl(control)
                if control.revision == snapshot.revision
                    || (control.action == TalkAction::Stop && control.revision < snapshot.revision && control.epoch == self.talk_epoch) =>
            {
                self.apply_talk(control, now)
            }
            Packet::TalkFrame { revision, packet } if revision == snapshot.revision => {
                if self.talk_deadline.is_none_or(|deadline| now >= deadline)
                    || packet.epoch().get() != self.talk_epoch
                    || packet.sequence() <= self.talk_sequence
                {
                    return Ok(Vec::new());
                }
                self.talk_sequence = packet.sequence();
                if !spaced(self.last_talk_frame, now, 10) {
                    return Ok(Vec::new());
                }
                self.last_talk_frame = Some(now);
                self.talk_deadline = Some(now + 750);
                vec![Effect::Play(packet)]
            }
            _ => Vec::new(),
        })
    }

    fn allows(&self, kind: MessageKind) -> bool {
        Access::new(&self.capabilities)
            .required_permission(kind, false)
            .is_some_and(|required| self.local.contains(required) && self.snapshot.is_some_and(|snapshot| snapshot.permissions().contains(required)))
    }

    fn apply_surface(&mut self, surface: Surface, update: SurfaceUpdate, now: u64) -> Vec<Effect> {
        let state = &mut self.surfaces[surface as usize];
        if update.sequence <= state.sequence {
            return Vec::new();
        }
        state.sequence = update.sequence;
        match update.action {
            SurfaceAction::Clear if self.annotation_points > 0 => {
                self.annotation_points = 0;
                vec![Effect::Clear]
            }
            SurfaceAction::End => self.release(surface).into_iter().collect(),
            SurfaceAction::Points if self.annotation_points + update.points.len() <= 4_096 && spaced(state.last_update, now, 16) => {
                state.last_update = Some(now);
                self.annotation_points += update.points.len();
                vec![Effect::Draw(update.points)]
            }
            SurfaceAction::Begin | SurfaceAction::Update => {
                let valid_phase = if update.action == SurfaceAction::Begin {
                    state.contact_deadline.is_none()
                } else {
                    state.contact_deadline.is_some_and(|deadline| now < deadline)
                };
                if !valid_phase || (update.action == SurfaceAction::Update && !spaced(state.last_update, now, 8)) {
                    return Vec::new();
                }
                state.last_update = Some(now);
                state.contact_deadline = Some(now + 300);
                vec![Effect::Contacts(surface, update.points)]
            }
            _ => Vec::new(),
        }
    }

    fn apply_talk(&mut self, control: TalkControl, now: u64) -> Vec<Effect> {
        match control.action {
            TalkAction::Stop if control.epoch >= self.talk_epoch => {
                self.talk_epoch = control.epoch;
                self.stop_talk().into_iter().collect()
            }
            TalkAction::Start if control.epoch > self.talk_epoch => {
                self.talk_epoch = control.epoch;
                let mut effects: Vec<_> = self.stop_talk().into_iter().collect();
                if spaced(self.last_talk_start, now, 50) {
                    self.last_talk_start = Some(now);
                    self.last_talk_frame = None;
                    self.talk_sequence = 0;
                    self.talk_deadline = Some(now + 750);
                    effects.push(Effect::StartTalk(self.talk_epoch));
                }
                effects
            }
            _ => Vec::new(),
        }
    }

    fn release(&mut self, surface: Surface) -> Option<Effect> {
        self.surfaces[surface as usize].contact_deadline.take().map(|_| Effect::Contacts(surface, Vec::new()))
    }

    fn stop_talk(&mut self) -> Option<Effect> {
        self.talk_deadline.take().map(|_| Effect::StopTalk)
    }
}

fn spaced(last: Option<u64>, now: u64, interval: u64) -> bool {
    last.is_none_or(|last| now.checked_sub(last).is_some_and(|elapsed| elapsed >= interval))
}

/// One push-to-talk sender and one independent peer playback worker.
#[derive(Default)]
pub(crate) struct Voice {
    epoch: u32,
    capture: Option<crate::audio_session::AudioCapture>,
    announced: bool,
    playback: Option<crate::audio_session::AudioPlayback>,
}

impl Voice {
    pub(crate) fn held(&self) -> bool {
        self.capture.is_some()
    }

    pub(crate) fn hold(&mut self, open: impl FnOnce(std::num::NonZeroU32) -> Result<crate::audio_session::AudioCapture>) -> Result<()> {
        if !self.held() {
            let epoch = self.epoch.checked_add(1).and_then(std::num::NonZeroU32::new).ok_or_else(|| DeskError::platform("语音轨代次已耗尽，请重新连接"))?;
            self.epoch = epoch.get();
            self.capture = Some(open(epoch)?);
        }
        Ok(())
    }

    pub(crate) fn release(&mut self, revision: Option<u64>, peer: &crate::peer::PeerHandle) -> Result<()> {
        self.capture = None;
        if std::mem::take(&mut self.announced)
            && let Some(revision) = revision
        {
            peer.send(&Packet::TalkControl(TalkControl { revision, epoch: self.epoch, action: TalkAction::Stop }).message()?)?;
        }
        Ok(())
    }

    pub(crate) async fn next(&mut self) -> crate::audio_session::CaptureEvent {
        match &mut self.capture {
            Some(capture) => capture.next().await,
            None => std::future::pending().await,
        }
    }

    pub(crate) fn deliver(&mut self, event: crate::audio_session::CaptureEvent, revision: u64, peer: &crate::peer::PeerHandle) -> Result<()> {
        use crate::audio_session::CaptureEvent;
        match event {
            CaptureEvent::SurroundReady(_) | CaptureEvent::SurroundLayoutLost => return Err(DeskError::invalid("对讲仅支持立体声")),
            CaptureEvent::Ready => {
                peer.send(&Packet::TalkControl(TalkControl { revision, epoch: self.epoch, action: TalkAction::Start }).message()?)?;
                self.announced = true;
            }
            CaptureEvent::Packet(packet, _) if self.announced => {
                peer.send(&Packet::TalkFrame { revision, packet }.message()?)?;
            }
            CaptureEvent::Failed(error) => return Err(error),
            _ => {}
        }
        Ok(())
    }

    pub(crate) fn play(&mut self, effect: Effect, open: impl FnOnce(std::num::NonZeroU32) -> Result<crate::audio_session::AudioPlayback>) -> Result<()> {
        match effect {
            Effect::StartTalk(epoch) => {
                self.playback = Some(open(std::num::NonZeroU32::new(epoch).expect("validated talk epoch"))?);
            }
            Effect::Play(packet) => {
                if let Some(playback) = &self.playback {
                    playback.play(packet)?;
                }
            }
            Effect::StopTalk => self.stop_playback(),
            _ => {}
        }
        Ok(())
    }

    pub(crate) fn stop_playback(&mut self) {
        if let Some(playback) = self.playback.take() {
            playback.pause(true);
        }
    }
}

impl Drop for Voice {
    fn drop(&mut self) {
        self.stop_playback();
    }
}

pub(crate) fn negotiated(capabilities: &SessionCapabilities) -> bool {
    use SessionCapability::*;
    capabilities.supports(SessionPermissions)
        && [Annotation, PenInput, TouchInput, TalkToHost, TalkToViewer].into_iter().any(|capability| capabilities.supports(capability))
}
