use crate::error::DeskError;
use crate::wire::{Message, MessageKind};
use std::collections::BTreeSet;

// BEGIN WIRE REGISTRY
#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd)]
#[repr(u16)]
pub enum SessionCapability {
    TextChat = 1,
    SessionPermissions = 2,
    RecordingConsent = 3,
    SystemSummary = 4,
    QualityPreset = 5,
    PowerActionOutcome = 6,
    Annotation = 7,
    PenInput = 8,
    TouchInput = 9,
    TalkToHost = 10,
    TalkToViewer = 11,
    LocalCamera = 12,
    SessionPDFPrint = 13,
    InteractiveTerminal = 14,
    Gamepad = 15,
    ControlHandoff = 17,
    SessionPrintQueue = 19,
    SessionMicrophone = 22,
    SurroundSystemAudio = 23,
    DesktopTransitionV1 = 25,
    RemoteApplication = 26,
    ApplicationOnly = 27,
    InputBlockNotice = 31,
    IndependentAnnotations = 32,
}

const MAXIMUM_CAPABILITY_OFFER_BYTES: usize = 128;
// END WIRE REGISTRY

#[derive(Clone, Copy, Debug, Eq, PartialEq, thiserror::Error)]
pub enum CapabilityNegotiationError {
    #[error("当前连接未协商扩展能力")]
    Unexpected,
    #[error("重复的扩展能力消息")]
    Duplicate,
    #[error("扩展能力消息过大")]
    Oversized,
    #[error("扩展能力消息被截断")]
    Truncated,
}

impl From<CapabilityNegotiationError> for DeskError {
    fn from(error: CapabilityNegotiationError) -> Self {
        Self::invalid(error.to_string())
    }
}

#[derive(Clone, PartialEq)]
enum Role {
    Unavailable,
    Host,
    Viewer,
}

#[derive(Clone)]
pub struct SessionCapabilities {
    role: Role,
    local: BTreeSet<SessionCapability>,
    agreement: Option<BTreeSet<SessionCapability>>,
}

impl SessionCapabilities {
    fn new(role: Role, local: &[SessionCapability]) -> Self {
        Self { role, local: local.iter().copied().collect(), agreement: None }
    }

    pub fn host(advertised: bool, local: &[SessionCapability]) -> Self {
        Self::new(if advertised { Role::Host } else { Role::Unavailable }, local)
    }

    pub fn viewer(host_advertised: bool, local: &[SessionCapability]) -> Self {
        Self::new(if host_advertised { Role::Viewer } else { Role::Unavailable }, local)
    }

    pub(crate) fn is_host(&self) -> bool {
        self.role == Role::Host
    }

    pub(crate) fn is_viewer(&self) -> bool {
        self.role == Role::Viewer
    }

    pub fn supports(&self, capability: SessionCapability) -> bool {
        self.agreement.as_ref().is_some_and(|agreement| agreement.contains(&capability))
    }

    pub fn negotiated(&self) -> impl Iterator<Item = SessionCapability> + '_ {
        self.agreement.iter().flatten().copied()
    }

    pub fn initial_offer(&self) -> Option<Message> {
        (self.role == Role::Viewer).then(|| self.offer())
    }

    fn offer(&self) -> Message {
        let payload = self.local.iter().flat_map(|capability| (*capability as u16).to_be_bytes()).collect();
        Message::new(MessageKind::CapabilityOffer, payload)
    }

    pub fn receive(&mut self, payload: &[u8]) -> Result<Option<Message>, CapabilityNegotiationError> {
        self.receive_with_optional_device(payload, None, || false)
    }

    /// Exclusive devices must not be reserved by legacy peers or malformed
    /// offers. Commit the capability only after the local provider succeeds.
    pub(crate) fn receive_with_optional_device(
        &mut self,
        payload: &[u8],
        device: Option<SessionCapability>,
        open: impl FnOnce() -> bool,
    ) -> Result<Option<Message>, CapabilityNegotiationError> {
        if self.role == Role::Unavailable {
            return Err(CapabilityNegotiationError::Unexpected);
        }
        if self.agreement.is_some() {
            return Err(CapabilityNegotiationError::Duplicate);
        }
        if payload.len() > MAXIMUM_CAPABILITY_OFFER_BYTES {
            return Err(CapabilityNegotiationError::Oversized);
        }
        let (ids, remainder) = payload.as_chunks::<2>();
        if !remainder.is_empty() {
            return Err(CapabilityNegotiationError::Truncated);
        }
        let offered = |capability: SessionCapability| ids.contains(&(capability as u16).to_be_bytes());
        if let Some(capability) = device
            && self.is_host()
            && self.local.contains(&SessionCapability::SessionPermissions)
            && offered(SessionCapability::SessionPermissions)
            && offered(capability)
            && open()
        {
            self.local.insert(capability);
        }
        self.agreement = Some(self.local.iter().copied().filter(|capability| offered(*capability)).collect());
        Ok((self.role == Role::Host).then(|| self.offer()))
    }

    pub fn permits(&self, capability: SessionCapability, host_allows: bool, viewer_allows: bool) -> bool {
        host_allows && viewer_allows && self.supports(capability)
    }
}

#[cfg(test)]
mod tests {
    use super::{CapabilityNegotiationError, MAXIMUM_CAPABILITY_OFFER_BYTES, SessionCapabilities, SessionCapability::*};

    #[test]
    fn optional_device_waits_for_bilateral_permissions_and_a_valid_first_offer() {
        let mut host = SessionCapabilities::host(true, &[SessionPermissions]);
        let device = Some(Gamepad);
        let never = || -> bool { panic!("unsolicited provider open") };
        assert_eq!(host.receive_with_optional_device(&[0], device, never).unwrap_err(), CapabilityNegotiationError::Truncated);
        assert_eq!(
            host.receive_with_optional_device(&[0; MAXIMUM_CAPABILITY_OFFER_BYTES + 2], device, never).unwrap_err(),
            CapabilityNegotiationError::Oversized
        );
        for caps in [&[][..], &[Gamepad], &[SessionPermissions]] {
            let mut legacy = host.clone();
            let mut viewer = SessionCapabilities::viewer(true, caps);
            let offer = viewer.initial_offer().unwrap();
            let answer = legacy.receive_with_optional_device(&offer.payload, device, never).unwrap().unwrap();
            viewer.receive(&answer.payload).unwrap();
            assert!(!legacy.supports(Gamepad) && !viewer.supports(Gamepad));
        }
        let mut viewer = SessionCapabilities::viewer(true, &[SessionPermissions, Gamepad]);
        let offer = viewer.initial_offer().unwrap();
        let mut restricted = SessionCapabilities::host(true, &[]);
        restricted.receive_with_optional_device(&offer.payload, device, never).unwrap();
        assert!(!restricted.supports(Gamepad));
        for success in [false, true] {
            let mut trial = host.clone();
            let mut peer = viewer.clone();
            let answer = trial.receive_with_optional_device(&offer.payload, device, || success).unwrap().unwrap();
            peer.receive(&answer.payload).unwrap();
            assert!(peer.supports(SessionPermissions));
            assert_eq!(trial.supports(Gamepad), success);
            assert_eq!(peer.supports(Gamepad), success);
            assert_eq!(trial.receive_with_optional_device(&offer.payload, device, never).unwrap_err(), CapabilityNegotiationError::Duplicate);
        }
        assert!(viewer.receive_with_optional_device(&offer.payload, device, never).unwrap().is_none());
    }
}
