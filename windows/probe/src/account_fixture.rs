//! Synthetic account-kernel responses for the Swift/Rust wire checks.

use crate::emit;
use quietdesk_core::PairingKey;
use quietdesk_core::account::{AccountBridge, AccountBridgeError, AccountCredential, DecisionAction, ExchangeResult};
use quietdesk_core::account_exchange::{self, HostExchangeResult};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::pairing_approval::{self, Incoming};
use quietdesk_core::tls::{self, AuxiliaryRole, CredentialScope, SecureStream};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::io::{BufRead, Read, Write};
use std::sync::Mutex;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use uuid::Uuid;

const EXPIRY: i64 = 1_999_000_000;

struct Kernel {
    device: Uuid,
    credential: AccountCredential,
    real_bridge: Option<u16>,
}

impl AccountBridge for Kernel {
    fn request(&self, op: &str, params: Value) -> std::result::Result<Value, AccountBridgeError> {
        if let Some(port) = self.real_bridge {
            return real_request(port, op, params)
                .map_err(|_| AccountBridgeError { code: "fixture".into(), message: "Real Go fixture request failed".into() })?;
        }
        let received = params["recv"].as_str().unwrap_or("");
        let session = params["session"].as_str().unwrap_or("");
        let identity = json!({"uuid": self.device, "nid": 987654321, "name": "Interop device", "platform": "windows"});
        let reply = match op {
            "qdax.host.start" => json!({"session": "host"}),
            "qdax.host.step" if session == "host" && received == "VjEA" => json!({"done": false, "send": "SDE="}),
            "qdax.host.step" if session == "host" && received == "VjI=" => json!({
                "done": false,
                "decision": {"mode": "account", "action": "approve", "scope": "full", "exp": EXPIRY,
                    "peer": {"uuid": self.device, "nid": 987654321, "name": "Interop device", "platform": "macos",
                        "account": "Fixture", "sameAccount": true}},
            }),
            "qdax.host.finish"
                if session == "host"
                    && params["allow"] == true
                    && serde_json::from_value::<AccountCredential>(params["cred"].clone()).as_ref().is_ok_and(|credential| credential == &self.credential) =>
            {
                json!({"done": true, "send": "SDI="})
            }
            "qdax.viewer.start" if params == json!({"mode": "account", "uuid": self.device}) => {
                json!({"session": "viewer", "send": "VjEA"})
            }
            "qdax.viewer.step" if session == "viewer" && received == "SDE=" => json!({"done": false, "send": "VjI="}),
            "qdax.viewer.step" if session == "viewer" && received == "SDI=" => {
                json!({"done": true, "result": {"ok": true, "cred": self.credential, "host": identity}})
            }
            "qdax.cancel" => json!({}),
            _ => return Err(AccountBridgeError { code: "internal".into(), message: format!("Unexpected fixture command {op}") }),
        };
        Ok(reply)
    }
}

fn real_request(port: u16, op: &str, params: Value) -> std::io::Result<std::result::Result<Value, AccountBridgeError>> {
    scoped_request(port, "rust", op, params)
}

pub(super) fn scoped_request(port: u16, peer: &str, op: &str, params: Value) -> std::io::Result<std::result::Result<Value, AccountBridgeError>> {
    let mut tcp = std::net::TcpStream::connect(("127.0.0.1", port))?;
    tcp.set_read_timeout(Some(Duration::from_secs(20)))?;
    writeln!(tcp, "{}", json!({"id":1,"fixturePeer":peer,"op":op,"params":params}))?;
    let mut response = String::new();
    std::io::BufReader::new(tcp).take(1 << 20).read_line(&mut response)?;
    let response: Value = serde_json::from_str(&response).map_err(std::io::Error::other)?;
    if let Some(error) = response.get("error") {
        let error = serde_json::from_value(error.clone()).map_err(std::io::Error::other)?;
        Ok(Err(error))
    } else {
        response.get("result").cloned().map(Ok).ok_or_else(|| std::io::Error::other("missing real bridge result"))
    }
}

pub async fn run(role: &str, options: &HashMap<String, String>) -> Result<()> {
    let id = |name| options.get(name).and_then(|text| Uuid::parse_str(text).ok()).ok_or_else(|| DeskError::invalid("Missing interop fixture ID"));
    let key = PairingKey::parse(options.get("code").map_or("", String::as_str))?;
    let kernel = Kernel {
        device: id("device-id")?,
        credential: AccountCredential { id: id("credential-id")?, key, scope: CredentialScope::Full, exp: EXPIRY, persistent: false },
        real_bridge: std::env::var("QUIETDESK_REAL_ACCOUNT_BRIDGE").ok().and_then(|value| value.parse().ok()),
    };
    let port = options.get("port").and_then(|text| text.parse::<u16>().ok()).unwrap_or(0);
    tokio::time::timeout(Duration::from_secs(20), async {
        match role {
            "account-host" if options.contains_key("check-unattended") && kernel.real_bridge.is_some() => unattended_host(&kernel).await,
            "account-host" => host(&kernel, options.get("expect-rejected").is_some_and(|value| value == "true")).await,
            "account-viewer" => viewer(&kernel, port).await,
            _ => Err(DeskError::invalid("Invalid interop fixture role")),
        }
    })
    .await
    .map_err(|_| DeskError::invalid("Account interoperability fixture timed out"))?
}

// Exercise the real Swift/Go exchange with Windows' password policy. Each decision
// has a new credential, so the reconnect cannot succeed by reusing a TLS key.
async fn unattended_host(kernel: &Kernel) -> Result<()> {
    use quietdesk_core::account::ExchangeMode;
    use quietdesk_core::account_exchange::UnattendedAnswer;
    use quietdesk_core::unattended_password::{Attempts, PIN_REQUIRED, Policy, VerifiedPeers};
    use std::time::Instant;

    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    emit(json!({"event": "listening", "port": listener.local_addr()?.port()}));
    let invalid = || DeskError::invalid("Invalid unattended reconnect sequence");
    // The synthetic PIN is derived locally on both sides. It is never printed.
    let policy = Policy::new(&format!("{:06}", kernel.credential.id.as_bytes()[0]), "fixture").ok_or_else(invalid)?;
    let mut verified = VerifiedPeers::default();
    let mut attempts = Attempts::default();
    for (step, cutoff) in [0, 0, 0, 1].into_iter().enumerate() {
        let (mut exchange, _) = listener.accept().await?;
        if pairing_approval::classify(&mut exchange).await? != Incoming::Exchange {
            return Err(invalid());
        }
        let mut proven = None;
        let key = PairingKey::generate()?;
        let result = account_exchange::serve_unattended(exchange, kernel, async |decision| {
            if decision.mode != ExchangeMode::Account || !decision.peer.same_account || decision.scope != CredentialScope::Full {
                return UnattendedAnswer::Deny;
            }
            let Some(pin) = decision.unattended_pin else { return UnattendedAnswer::Deny };
            let peer = decision.peer.device.uuid;
            if let Some(reason) = attempts.verify_for_device(&pin, peer, &policy, Instant::now(), kernel.device, cutoff, &verified) {
                return UnattendedAnswer::Reject(reason);
            }
            if !pin.is_empty() {
                proven = Some(peer);
            }
            UnattendedAnswer::Allow(AccountCredential { id: Uuid::new_v4(), key, scope: decision.scope, exp: decision.exp, persistent: false })
        })
        .await
        .map_err(|_| invalid())?;
        match (step, result, proven) {
            (0 | 3, HostExchangeResult::Rejected { reason }, None) if reason == PIN_REQUIRED => {}
            (1, HostExchangeResult::Approved, Some(peer)) => {
                verified.remember(peer, &policy, kernel.device, cutoff);
                let saved = serde_json::to_vec(&verified).map_err(|_| invalid())?;
                verified = serde_json::from_slice(&saved).map_err(|_| invalid())?;
            }
            (2, HostExchangeResult::Approved, None) => {}
            _ => return Err(invalid()),
        }
    }
    emit(json!({"event": "account-checked"}));
    Ok(())
}

async fn host(kernel: &Kernel, expect_rejected: bool) -> Result<()> {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    emit(json!({"event": "listening", "port": listener.local_addr()?.port()}));
    let (mut exchange, _) = listener.accept().await?;
    if pairing_approval::classify(&mut exchange).await? != Incoming::Exchange {
        return Err(DeskError::invalid("Account preface did not reach the Rust exchange route"));
    }
    let issued = Mutex::new(None);
    let result = account_exchange::serve(exchange, kernel, async |decision| {
        if decision.action != DecisionAction::Approve || decision.scope != CredentialScope::Full {
            return Err(account_exchange::ExchangeError::InvalidReply);
        }
        let mut credential = kernel.credential.clone();
        credential.exp = decision.exp;
        *issued.lock().unwrap() = Some(credential.clone());
        Ok(Some(credential))
    })
    .await
    .map_err(|error| DeskError::invalid(error.to_string()))?;
    if expect_rejected && matches!(&result, HostExchangeResult::Rejected { reason } if reason == "not_allowed") {
        emit(json!({"event": "account-checked"}));
        return Ok(());
    }
    if result != HostExchangeResult::Approved {
        return Err(DeskError::invalid("Rust host did not finish account approval"));
    }

    let credential = issued.into_inner().unwrap().ok_or_else(|| DeskError::invalid("Account fixture registered no credential"))?;
    let acceptor = tls::Acceptor::new_trusted(credential.id, &credential.key)?;
    for expected in [None, Some(AuxiliaryRole::Video), Some(AuxiliaryRole::Bulk)] {
        let (mut connection, _) = listener.accept().await?;
        if pairing_approval::classify(&mut connection).await? != Incoming::Trusted(credential.id) {
            return Err(DeskError::invalid("Rust host did not receive the granted TLS prefix"));
        }
        let (role, mut tls) = acceptor.accept_role(connection).await?;
        if role != expected {
            return Err(DeskError::invalid("Unexpected Rust host TLS role"));
        }
        tls.write_all(b"qd!").await?;
    }
    emit(json!({"event": "account-checked"}));
    Ok(())
}

async fn viewer(kernel: &Kernel, port: u16) -> Result<()> {
    let dial = || TcpStream::connect(("127.0.0.1", port));
    let result = account_exchange::request_account(dial().await?, kernel, kernel.device).await.map_err(|error| DeskError::invalid(error.to_string()))?;
    let ExchangeResult::Approved { credential, host } = result else {
        return Err(DeskError::invalid("Swift host did not return an approved credential"));
    };
    if host.uuid != kernel.device
        || credential.id != kernel.credential.id
        || credential.key != kernel.credential.key
        || credential.scope != CredentialScope::Full
        || credential.persistent
        || kernel.real_bridge.is_none() && credential.exp != EXPIRY
    {
        return Err(DeskError::invalid("Rust viewer did not decode the expected account credential"));
    }

    read_marker(tls::connect_trusted_on(dial().await?, credential.id, &credential.key).await?).await?;
    for role in [AuxiliaryRole::Video, AuxiliaryRole::Bulk] {
        read_marker(tls::connect_trusted_auxiliary_on(dial().await?, credential.id, &credential.key, role).await?).await?;
    }
    read_marker(tls::connect_trusted_port_mapping_on(dial().await?, credential.id, &credential.key, credential.scope).await?).await?;
    emit(json!({"event": "account-checked"}));
    Ok(())
}

async fn read_marker(mut stream: SecureStream) -> Result<()> {
    let mut bytes = [0; 3];
    stream.read_exact(&mut bytes).await?;
    if &bytes != b"qd!" {
        return Err(DeskError::invalid("Unexpected account fixture marker"));
    }
    Ok(())
}
