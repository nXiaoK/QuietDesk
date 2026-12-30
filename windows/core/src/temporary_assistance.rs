use crate::error::{DeskError, Result};
use crate::pairing::PairingKey;
use crate::relay::{RelayCredential, RelayEndpoint, RelayHostConfig, RelayHostRegistration, RelayHostStatus, RelayPeerAssistMode, RelayTrust, hmac_sha256};
use crate::session_permissions::{SessionPermission, SessionPermissionBinding, SessionPermissionGate, SessionPermissionTicket};
use crate::tls::{Acceptor, SecureStream};
use serde::Deserialize;
use std::time::Duration;
use std::time::Instant;
use tokio::net::TcpListener;
use uuid::Uuid;

pub fn transport_key(session: Uuid, password: &str) -> Result<PairingKey> {
    let invalid = || DeskError::invalid("临时协助连接凭据无效");
    let bytes = crate::update::decode_base64_strict(&(password.replace('-', "+").replace('_', "/") + "=")).ok_or_else(invalid)?;
    let secret: [u8; 32] = bytes.try_into().map_err(|_| invalid())?;
    let mut context = b"QuietDesk temporary assistance v1\0".to_vec();
    context.extend_from_slice(session.as_bytes());
    Ok(PairingKey::from_bytes(hmac_sha256(&secret, &context)))
}

pub struct AssistScope {
    binding: SessionPermissionBinding,
    pub gate: SessionPermissionGate,
}

impl AssistScope {
    pub fn new(session_id: Uuid, invitation: String, allow_control: bool, deadline: Instant) -> Self {
        let binding = SessionPermissionBinding { session_id, actor_id: invitation, target_id: session_id.to_string() };
        let grants = Self::grants(allow_control);
        let gate = SessionPermissionGate::new(binding.clone(), grants, Some(deadline));
        Self { binding, gate }
    }

    pub fn session_id(&self) -> Uuid {
        self.binding.session_id
    }

    pub(crate) fn grants(allow_control: bool) -> SessionPermission {
        if allow_control { SessionPermission::VIEW | SessionPermission::INPUT } else { SessionPermission::VIEW }
    }

    pub(crate) fn authorize_input(&self) -> Option<SessionPermissionTicket> {
        self.gate.authorize(SessionPermission::INPUT, &self.binding)
    }

    pub fn perform<T>(&self, required: SessionPermission, effect: impl FnOnce() -> T) -> Option<T> {
        let ticket = self.gate.authorize(required, &self.binding)?;
        self.gate.perform(&ticket, required, effect)
    }
}

#[derive(Deserialize)]
pub struct AssistHostRoute {
    pub session: Uuid,
    relay: AssistRelay,
    password: String,
}

#[derive(Deserialize)]
struct AssistRelay {
    endpoint: String,
    #[serde(rename = "certSHA256")]
    cert_sha256: Option<String>,
    #[serde(rename = "deviceID")]
    device_id: Uuid,
    ticket: String,
}

pub struct AssistHostTransport {
    listener: TcpListener,
    registration: RelayHostRegistration,
    acceptor: Acceptor,
}

impl AssistHostRoute {
    pub async fn register(self) -> Result<AssistHostTransport> {
        if self.relay.device_id != self.session {
            return Err(DeskError::invalid("临时协助目标不匹配"));
        }
        let acceptor = Acceptor::new(&transport_key(self.session, &self.password)?)?;
        let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
        let ticket = self.relay.ticket;
        let registration = RelayHostRegistration::start(RelayHostConfig {
            endpoint: RelayEndpoint::parse(&self.relay.endpoint)?,
            credential: RelayCredential::ticket(move || std::future::ready(Ok(ticket.clone()))),
            device_id: self.session,
            owner_key: *PairingKey::generate()?.bytes(),
            local_port: listener.local_addr()?.port(),
            trust: RelayTrust::from_fingerprint(self.relay.cert_sha256.as_deref())?,
            peer_assist: RelayPeerAssistMode::Off,
            on_status: None,
            on_peer_path: None,
        });
        Ok(AssistHostTransport { listener, registration, acceptor })
    }
}

impl AssistHostTransport {
    pub fn status(&self) -> RelayHostStatus {
        self.registration.status()
    }

    pub async fn accept(&self) -> Result<SecureStream> {
        loop {
            let (stream, source) = self.listener.accept().await?;
            if self.registration.owns_local_endpoint(source)
                && let Ok(Ok(stream)) = tokio::time::timeout(Duration::from_secs(4), self.acceptor.accept(stream)).await
            {
                return Ok(stream);
            }
        }
    }
}
