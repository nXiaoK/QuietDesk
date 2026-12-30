use quietdesk_core::capabilities::{CapabilityNegotiationError, SessionCapabilities, SessionCapability};
use quietdesk_core::messages::Hello;
use quietdesk_core::video::VideoPacket;
use quietdesk_core::wire::{Message, MessageKind, read_message};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

fn fixtures() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../protocol/fixtures/rwp-01")
}

#[derive(Deserialize, Serialize, Debug, Eq, PartialEq)]
#[serde(rename_all = "camelCase")]
struct WireSamples {
    legacy_hello: Vec<u8>,
    unknown_field_hello: Vec<u8>,
    legacy_first_frame: Vec<u8>,
    legacy_acknowledgement: Vec<u8>,
    offer: Vec<u8>,
}

async fn decode(mut bytes: &[u8], kind: MessageKind) -> Message {
    let message = read_message(&mut bytes).await.unwrap().unwrap();
    assert_eq!(message.kind, kind);
    assert!(bytes.is_empty());
    message
}

impl WireSamples {
    fn read(name: &str) -> Self {
        serde_json::from_slice(&std::fs::read(fixtures().join(name)).unwrap()).unwrap()
    }

    async fn verify(&self) -> (Hello, VideoPacket) {
        let hello: Hello = decode(&self.legacy_hello, MessageKind::Hello).await.read_json().unwrap();
        hello.validate().unwrap();
        let future: Hello = decode(&self.unknown_field_hello, MessageKind::Hello).await.read_json().unwrap();
        future.validate().unwrap();
        assert_eq!(hello.name, "RWP-01");
        assert_eq!(serde_json::to_value(&hello).unwrap(), serde_json::to_value(&future).unwrap());
        assert!(!hello.can_control && hello.clipboard_sync.is_none() && hello.capability_negotiation_v1.is_none());
        let frame = VideoPacket::decode(&decode(&self.legacy_first_frame, MessageKind::Video).await.payload).unwrap();
        assert!(frame.is_key_frame());
        assert_eq!(decode(&self.legacy_acknowledgement, MessageKind::Acknowledgement).await.payload, frame.sequence.to_be_bytes());
        assert_eq!(decode(&self.offer, MessageKind::CapabilityOffer).await.payload, [0, 1]);
        (hello, frame)
    }
}

#[tokio::test]
async fn swift_and_rust_exchange_frozen_legacy_bytes() {
    let (hello, frame) = WireSamples::read("swift.json").verify().await;
    let mut future = serde_json::to_value(&hello).unwrap();
    future["futureExample"] = true.into();
    let rust = WireSamples {
        legacy_hello: Message::json(MessageKind::Hello, &hello).unwrap().framed().unwrap(),
        unknown_field_hello: Message::json(MessageKind::Hello, &future).unwrap().framed().unwrap(),
        legacy_first_frame: Message::new(MessageKind::Video, frame.encode().unwrap()).framed().unwrap(),
        legacy_acknowledgement: Message::new(MessageKind::Acknowledgement, frame.sequence.to_be_bytes().to_vec()).framed().unwrap(),
        offer: SessionCapabilities::viewer(true, &[SessionCapability::TextChat]).initial_offer().unwrap().framed().unwrap(),
    };
    if std::env::var_os("QUIETDESK_WRITE_RWP01_RUST_FIXTURES").is_some() {
        std::fs::write(fixtures().join("rust.json"), format!("{}\n", serde_json::to_string(&rust).unwrap())).unwrap();
    }
    assert_eq!(rust, WireSamples::read("rust.json"));
    rust.verify().await;
}

#[tokio::test]
async fn capability_advertisement_preserves_the_legacy_hello_limit() {
    let samples = WireSamples::read("swift.json");
    let mut hello: Hello = decode(&samples.legacy_hello, MessageKind::Hello).await.read_json().unwrap();
    hello.name.clear();
    let baseline = Message::json(MessageKind::Hello, &hello).unwrap();
    hello.name = "a".repeat(quietdesk_core::wire::MAXIMUM_CONTROL_BYTES - baseline.payload.len());
    let expected = hello.name.clone();
    let (message, advertised) = hello.announce_capabilities().unwrap();
    let legacy: Hello = message.read_json().unwrap();
    assert_eq!(legacy.name, expected);
    assert!(!advertised && legacy.capability_negotiation_v1.is_none());
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CapabilityVector {
    name: String,
    enabled: bool,
    offers: Vec<Vec<u8>>,
    error: Option<String>,
    negotiated: Vec<u16>,
    authorizations: Vec<Authorization>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Authorization {
    viewer_allows: bool,
    host_allows: bool,
    permits_chat: bool,
}

#[test]
fn negotiated_capability_and_current_consent_are_independent() {
    let vectors: Vec<CapabilityVector> = serde_json::from_slice(&std::fs::read(fixtures().join("vectors.json")).unwrap()).unwrap();
    for vector in vectors {
        let mut session = SessionCapabilities::viewer(vector.enabled, &[SessionCapability::TextChat]);
        let error = vector.offers.iter().try_for_each(|offer| session.receive(offer).map(|_| ())).err().map(|error| match error {
            CapabilityNegotiationError::Unexpected => "unexpected",
            CapabilityNegotiationError::Duplicate => "duplicate",
            CapabilityNegotiationError::Oversized => "oversized",
            CapabilityNegotiationError::Truncated => "truncated",
        });
        assert_eq!(error, vector.error.as_deref(), "{}", vector.name);
        assert_eq!(session.negotiated().map(|id| id as u16).collect::<Vec<_>>(), vector.negotiated, "{}", vector.name);
        for authorization in vector.authorizations {
            assert_eq!(
                session.permits(SessionCapability::TextChat, authorization.host_allows, authorization.viewer_allows),
                authorization.permits_chat,
                "{}",
                vector.name
            );
        }
    }
}
