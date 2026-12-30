//! Confirmation of a display operation over one already authenticated control
//! stream. A receipt reports a viewer event, never a grant or a trusted OS fact.
use super::*;
use crate::error::{DeskError, Result as WireResult};
use crate::session_permissions::SessionPermissionMirror;
use crate::wire::{ByteReader, Message, MessageKind};

const CLEAR_BYTES: usize = 49;
const PRESENT_BYTES: usize = 81;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DisplayChange {
    Present(MediaFrameHeader),
    Clear,
}

/// Keep this value with the actual display work. Completing a later request
/// using a delayed callback from an older paint is not permitted.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct DisplayRequest {
    stamp: Stamp,
    challenge: Uuid,
    change: DisplayChange,
}

impl DisplayRequest {
    pub fn stamp(self) -> Stamp {
        self.stamp
    }

    pub fn change(self) -> DisplayChange {
        self.change
    }

    fn message(self, receipt: bool) -> Message {
        let mut payload = Vec::with_capacity(PRESENT_BYTES);
        let op = match self.change {
            DisplayChange::Present(_) => 1,
            DisplayChange::Clear => 3,
        };
        payload.push(op + u8::from(receipt));
        payload.extend_from_slice(self.stamp.session_id.as_bytes());
        payload.extend_from_slice(&self.stamp.surface_epoch.to_be_bytes());
        payload.extend_from_slice(&self.stamp.revision.to_be_bytes());
        payload.extend_from_slice(self.challenge.as_bytes());
        if let DisplayChange::Present(frame) = self.change {
            payload.extend_from_slice(frame.stream.session_id.as_bytes());
            payload.extend_from_slice(&frame.stream.transport_epoch.to_be_bytes());
            payload.extend_from_slice(&frame.stream.codec_epoch.to_be_bytes());
            payload.extend_from_slice(&frame.frame_id.to_be_bytes());
        }
        Message::new(MessageKind::DesktopTransition, payload)
    }

    fn read(message: &Message, receipt: bool) -> WireResult<Self> {
        let invalid = || DeskError::invalid("桌面切换确认无效");
        if message.kind != MessageKind::DesktopTransition || !matches!(message.payload.len(), CLEAR_BYTES | PRESENT_BYTES) {
            return Err(invalid());
        }
        let mut data = ByteReader::new(&message.payload);
        let op = data.u8()?;
        if !matches!((op, receipt), (1 | 3, false) | (2 | 4, true)) {
            return Err(invalid());
        }
        let id = |bytes: &[u8]| Uuid::from_slice(bytes).ok().filter(|id| !id.is_nil()).ok_or_else(invalid);
        let stamp = Stamp { session_id: id(data.bytes(16)?)?, surface_epoch: data.u64()?, revision: data.u64()? };
        let challenge = id(data.bytes(16)?)?;
        if !matches!(stamp.surface_epoch, 1 | 2) || stamp.revision == 0 {
            return Err(invalid());
        }
        let change = if op <= 2 {
            let stream = MediaStreamId { session_id: id(data.bytes(16)?)?, transport_epoch: data.u32()?, codec_epoch: data.u32()? };
            if stream.transport_epoch == 0 || stream.codec_epoch == 0 || data.u64()? != 1 {
                return Err(invalid());
            }
            DisplayChange::Present(MediaFrameHeader { stream, frame_id: 1, is_idr: true })
        } else {
            DisplayChange::Clear
        };
        if data.remaining() != 0 {
            return Err(invalid());
        }
        Ok(Self { stamp, challenge, change })
    }
}

impl Handoff {
    /// Send once, in order after the corresponding snapshot and media commit.
    /// Lost requests expire at the existing transition deadline.
    pub fn request_confirmation(&mut self) -> Option<Message> {
        let state = self.state();
        if self.pending.is_some() {
            return None;
        }
        let change = match state.phase {
            Phase::AwaitingPresentation(frame) => DisplayChange::Present(frame),
            Phase::AwaitingClear => DisplayChange::Clear,
            _ => return None,
        };
        let request = DisplayRequest { stamp: state.stamp, change, challenge: Uuid::new_v4() };
        self.pending = Some(request);
        Some(request.message(false))
    }

    /// A mismatched or repeated receipt has no effect. Even a matching
    /// presentation receipt requires independent local revalidation.
    pub fn acknowledge(&mut self, message: &Message, verify: impl FnOnce() -> Result<LocalLease, Stop>) -> bool {
        self.expire();
        let Ok(received) = DisplayRequest::read(message, true) else {
            self.stop(Stop::Protocol);
            return false;
        };
        if self.pending != Some(received) {
            return false;
        }
        self.pending = None;
        match received.change {
            DisplayChange::Present(frame) => self.presented(received.stamp, frame, verify),
            DisplayChange::Clear => self.cleared(received.stamp),
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ViewerPhase {
    AwaitingSnapshot,
    AwaitingSource(u64),
    ViewOnly(Stamp),
    Committed(Stamp, MediaFrameHeader),
    Confirm(DisplayRequest),
    AwaitingInput(Stamp),
    Interactive(Stamp),
    Clearing(Stamp),
    Ended,
}

/// One instance per admitted viewer connection. The owner must immediately
/// clear the picture and queued input on Clearing or Ended, including errors.
/// A decoder-ready event cannot confirm presentation.
pub struct ViewerHandoff {
    capabilities: SessionCapabilities,
    mirror: SessionPermissionMirror,
    session_id: Uuid,
    phase: ViewerPhase,
    stream: Option<MediaStreamId>,
    expires: Instant,
    wait_limit: Duration,
    deadline: Instant,
}

impl ViewerHandoff {
    pub fn new(capabilities: &SessionCapabilities, session_id: Uuid, expires: Instant, wait_limit: Duration) -> Option<Self> {
        let now = Instant::now();
        if !capabilities.is_viewer()
            || !capabilities.supports(SessionCapability::SessionPermissions)
            || !capabilities.supports(SessionCapability::DesktopTransitionV1)
            || session_id.is_nil()
            || expires <= now
            || wait_limit.is_zero()
        {
            return None;
        }
        Some(Self {
            capabilities: capabilities.clone(),
            mirror: SessionPermissionMirror::default(),
            session_id,
            phase: ViewerPhase::AwaitingSnapshot,
            stream: None,
            expires,
            wait_limit,
            deadline: now.checked_add(wait_limit)?.min(expires),
        })
    }

    pub fn deadline(&self) -> Option<Instant> {
        (self.phase != ViewerPhase::Ended).then_some(self.deadline)
    }

    pub fn phase(&mut self) -> ViewerPhase {
        if Instant::now() >= self.deadline {
            self.stop();
        }
        self.phase
    }

    pub fn stop(&mut self) {
        self.stream = None;
        self.phase = ViewerPhase::Ended;
    }

    pub fn allows_input(&mut self, stamp: Stamp, stream: MediaStreamId) -> bool {
        self.phase() == ViewerPhase::Interactive(stamp) && self.stream == Some(stream)
    }

    /// Call only from the local media transaction after committing its opening
    /// keyframe. The announced media and control sessions have distinct IDs.
    pub fn committed(&mut self, stamp: Stamp, header: MediaFrameHeader) -> bool {
        if self.phase() != ViewerPhase::ViewOnly(stamp) || !header.is_idr || header.frame_id != 1 || !super::next_stream(self.stream, header.stream) {
            return false;
        }
        self.stream = Some(header.stream);
        self.phase = ViewerPhase::Committed(stamp, header);
        true
    }

    pub fn receive(&mut self, message: &Message) -> WireResult<ViewerPhase> {
        let result = self.advance(message);
        if result.is_err() {
            self.stop();
        }
        result
    }

    fn advance(&mut self, message: &Message) -> WireResult<ViewerPhase> {
        use ViewerPhase::*;
        let phase = self.phase();
        let invalid = || DeskError::invalid("桌面切换顺序或权限无效");
        if phase == Ended {
            return Err(invalid());
        }
        if message.kind == MessageKind::DesktopTransition {
            let request = DisplayRequest::read(message, false)?;
            match (phase, request.change) {
                (Committed(stamp, expected), DisplayChange::Present(frame)) if stamp == request.stamp && frame == expected => {}
                (Clearing(stamp), DisplayChange::Clear) if stamp == request.stamp => {}
                _ => return Err(invalid()),
            }
            self.phase = Confirm(request);
            return Ok(self.phase());
        }
        let expected = self.mirror.snapshot().map_or(Some(1), |snapshot| snapshot.revision.checked_add(1));
        self.mirror.receive(message, &self.capabilities)?;
        let current = self.mirror.snapshot().ok_or_else(invalid)?;
        // Parsing a snapshot must not consume the last of the wait budget
        // and then replace that deadline with the longer approval lifetime.
        if self.phase() == Ended || current.session_id != self.session_id || Some(current.revision) != expected {
            return Err(invalid());
        }
        let stamp = |surface_epoch| Stamp { session_id: current.session_id, surface_epoch, revision: current.revision };
        let grants = current.permissions();
        match phase {
            AwaitingSnapshot if grants == Permission::default() => self.phase = AwaitingSource(1),
            AwaitingSource(epoch) if grants == Permission::VIEW => self.phase = ViewOnly(stamp(epoch)),
            AwaitingInput(previous) if grants == REQUIRED => {
                self.deadline = self.expires;
                self.phase = Interactive(stamp(previous.surface_epoch));
            }
            Interactive(previous) if previous.surface_epoch == 1 && grants == Permission::default() => {
                self.deadline = Instant::now().checked_add(self.wait_limit).unwrap_or(self.expires).min(self.expires);
                self.phase = Clearing(stamp(1));
            }
            _ if grants == Permission::default() => self.stop(),
            _ => return Err(invalid()),
        }
        Ok(self.phase())
    }

    /// The native presenter supplies an independently observed result, after
    /// display or clearing has finished. It must not echo the request on receipt.
    pub fn completed(&mut self, request: DisplayRequest, observed: DisplayChange) -> Option<Message> {
        if self.phase() != ViewerPhase::Confirm(request) || observed != request.change {
            return None;
        }
        self.phase = match observed {
            DisplayChange::Present(_) => ViewerPhase::AwaitingInput(request.stamp),
            DisplayChange::Clear => ViewerPhase::AwaitingSource(2),
        };
        Some(request.message(true))
    }
}

#[cfg(test)]
mod checks {
    use super::*;
    use serde::Deserialize;

    #[derive(Deserialize)]
    struct Vectors {
        #[serde(rename = "sessionID")]
        session: Uuid,
        #[serde(rename = "mediaSessionID")]
        media: Uuid,
        rows: Vec<Vector>,
    }

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Vector {
        surface_epoch: u64,
        revision: u64,
        challenge: Uuid,
        transport_epoch: Option<u32>,
        codec_epoch: Option<u32>,
        request_hex: String,
        receipt_hex: String,
    }

    #[test]
    fn wire_matches_shared_presentation_clear_and_replacement_vectors() {
        let vectors: Vectors = serde_json::from_str(include_str!("../../../../protocol/fixtures/desktop-transition-v1.json")).unwrap();
        assert_eq!(vectors.rows.len(), 3);
        for row in vectors.rows {
            let change = match (row.transport_epoch, row.codec_epoch) {
                (Some(transport_epoch), Some(codec_epoch)) => DisplayChange::Present(MediaFrameHeader {
                    stream: MediaStreamId { session_id: vectors.media, transport_epoch, codec_epoch },
                    frame_id: 1,
                    is_idr: true,
                }),
                (None, None) => DisplayChange::Clear,
                _ => panic!("partial stream identity"),
            };
            let request = DisplayRequest {
                stamp: Stamp { session_id: vectors.session, surface_epoch: row.surface_epoch, revision: row.revision },
                challenge: row.challenge,
                change,
            };
            for (receipt, expected) in [(false, row.request_hex), (true, row.receipt_hex)] {
                let message = request.message(receipt);
                assert_eq!(message.kind, MessageKind::DesktopTransition);
                let hex = message.payload.iter().fold(String::new(), |mut text, byte| {
                    use std::fmt::Write;
                    write!(text, "{byte:02x}").unwrap();
                    text
                });
                assert_eq!(hex, expected);
                assert_eq!(DisplayRequest::read(&message, receipt).unwrap(), request);
                assert!(DisplayRequest::read(&message, !receipt).is_err());
            }
        }
    }

    #[test]
    fn late_display_callback_honors_the_local_deadline_even_when_the_timer_has_not_run() {
        let caps = &[SessionCapability::SessionPermissions, SessionCapability::DesktopTransitionV1];
        let mut viewer = SessionCapabilities::viewer(true, caps);
        viewer.receive(&viewer.initial_offer().unwrap().payload).unwrap();
        let id = Uuid::new_v4();
        let mut display = ViewerHandoff::new(&viewer, id, Instant::now() + Duration::from_secs(60), Duration::from_secs(15)).unwrap();
        let work = DisplayRequest { stamp: Stamp { session_id: id, surface_epoch: 1, revision: 4 }, challenge: Uuid::new_v4(), change: DisplayChange::Clear };
        display.phase = ViewerPhase::Confirm(work);
        display.deadline = Instant::now();
        assert!(display.completed(work, DisplayChange::Clear).is_none());
        assert_eq!(display.phase(), ViewerPhase::Ended);
        assert!(display.deadline().is_none());
    }
}
