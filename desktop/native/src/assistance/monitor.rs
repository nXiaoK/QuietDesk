use super::*;
use quietdesk_core::{
    PairingKey,
    account::SessionId,
    error::{DeskError, Result as CoreResult},
    relay::{
        RelayCredential, RelayEndpoint, RelayPeerAssistMode, RelayTrust, RelayViewerBridge,
        RelayViewerConfig,
    },
    temporary_assistance::transport_key,
    tls::{self, SecureStream},
    viewer::read_initial_hello,
    wire::Message,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::time::{sleep, timeout};

/// Only for the inherited pipe or an in-process native window.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Endpoint {
    pub session: Uuid,
    pub allow_control: bool,
    pub exchange: bool,
    #[serde(default)]
    pub owned: bool,
    #[serde(default)]
    pub receipt: Option<Receipt>,
    port: u16,
    code: String,
}

impl Endpoint {
    pub async fn connect(&self) -> CoreResult<(SecureStream, Message)> {
        let key = PairingKey::parse(&self.code)?;
        if self.session.is_nil() || self.port == 0 {
            return Err(DeskError::invalid("Invalid assistance session"));
        }
        // Both parties receive the handoff independently. The local relay
        // endpoint may be ready before the guest has finished registering.
        timeout(Duration::from_secs(14), async {
            for _ in 0..14 {
                let address = (std::net::Ipv4Addr::LOCALHOST, self.port);
                let tcp = tokio::net::TcpStream::connect(address).await?;
                if let Ok(mut stream) = tls::connect_on(tcp, &key).await {
                    let hello = read_initial_hello(&mut stream).await?;
                    return Ok((stream, hello));
                }
                sleep(Duration::from_millis(750)).await;
            }
            Err(DeskError::Network("Assistance host unavailable".into()))
        })
        .await
        .map_err(|_| DeskError::Network("Assistance timed out".into()))?
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Status {
    invite: SessionId,
    state: String,
    reason: Option<String>,
    poll_after: Option<u64>,
    permission: Option<String>,
    lease: Option<u64>,
    handoff: Option<Handoff>,
    consumption: Option<Value>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Handoff {
    #[serde(default)]
    owned: bool,
    local_port: Option<u16>,
    session: Uuid,
    password: String,
    relay: Relay,
}
#[derive(Deserialize)]
struct Relay {
    endpoint: String,
    #[serde(rename = "certSHA256")]
    pin: Option<String>,
    #[serde(rename = "deviceID")]
    id: Uuid,
    #[serde(default)]
    ticket: String,
}
type Result<T> = std::result::Result<T, Phase>;
impl Status {
    fn terminal(&self) -> Phase {
        match self.reason.as_deref() {
            Some("host_denied") => Phase::Refused,
            Some("participant_revoked") => Phase::Revoked,
            Some("participant_ended") => Phase::Ended,
            Some("service_disabled" | "technician_unavailable") => Phase::Unavailable,
            _ => Phase::Expired,
        }
    }
    fn renew(&self, sent: Instant, previous: Option<Instant>) -> Result<Instant> {
        let seconds = self
            .lease
            .filter(|v| (1..=10).contains(v))
            .ok_or(Phase::Expired)?;
        let now = Instant::now();
        let proposed = sent + Duration::from_secs(seconds);
        if proposed <= now || previous.is_some_and(|p| p <= now) {
            return Err(Phase::Expired);
        }
        Ok(previous.map_or(proposed, |p| p.max(proposed)))
    }
}
impl Handoff {
    async fn open(self, allow_control: bool) -> Result<(Endpoint, Option<RelayViewerBridge>)> {
        if self.session.is_nil()
            || self.relay.id != self.session
            || self.owned && self.local_port.is_some()
        {
            return Err(Phase::Failed);
        }
        let key = transport_key(self.session, &self.password).map_err(|_| Phase::Failed)?;
        let (port, link) = if let Some(port) = self.local_port {
            // Only the native account kernel can set localPort.
            if port == 0 || !self.relay.ticket.is_empty() {
                return Err(Phase::Failed);
            }
            (port, None)
        } else {
            let ticket = self.relay.ticket;
            if ticket.is_empty() || ticket.len() > 16384 {
                return Err(Phase::Failed);
            }
            let bridge = RelayViewerBridge::start(RelayViewerConfig {
                endpoint: RelayEndpoint::parse(&self.relay.endpoint).map_err(|_| Phase::Failed)?,
                credential: RelayCredential::ticket(move || std::future::ready(Ok(ticket.clone()))),
                trust: RelayTrust::from_fingerprint(self.relay.pin.as_deref())
                    .map_err(|_| Phase::Failed)?,
                device_id: self.session,
                udp_enabled: false,
                peer_assist: RelayPeerAssistMode::Off,
                on_peer_path: None,
            })
            .await
            .map_err(|_| Phase::Failed)?;
            (bridge.local_port(), Some(bridge))
        };
        Ok((
            Endpoint {
                port,
                code: key.code(),
                session: self.session,
                exchange: link.is_none(),
                owned: self.owned,
                receipt: None,
                allow_control,
            },
            link,
        ))
    }
}

struct Worker {
    bridge: Arc<dyn AccountBridge>,
    invite: Option<SessionId>,
    publish: watch::Sender<Progress>,
    receipt: Option<Receipt>,
    endpoint: Option<oneshot::Sender<Endpoint>>,
    stop: oneshot::Receiver<()>,
}
impl Worker {
    fn send(&self, phase: Phase, code: Option<String>, until: Option<Instant>) -> Result<()> {
        self.publish
            .send(Progress {
                phase,
                code,
                until,
                receipt: self.receipt.clone(),
            })
            .map_err(|_| Phase::Ended)
    }
    async fn call(&self, params: Value, retry: bool) -> Result<Status> {
        let bridge = self.bridge.clone();
        let result = tokio::task::spawn_blocking(move || {
            let op = "assist.device.request";
            match bridge.request(op, params.clone()) {
                Err(error) if retry && error.code == "network" => bridge.request(op, params),
                result => result,
            }
        })
        .await
        .map_err(|_| Phase::Failed)?
        .map_err(|error| match error.code.as_str() {
            "not_found" => Phase::Invalid,
            "not_allowed" | "not_logged_in" => Phase::Unavailable,
            _ => Phase::Failed,
        })?;
        let status: Status = serde_json::from_value(result).map_err(|_| Phase::Failed)?;
        if self.invite.as_ref().is_some_and(|id| *id != status.invite) {
            return Err(Phase::Failed);
        }
        Ok(status)
    }
    async fn drive(&mut self, claim: Option<String>) -> Result<()> {
        let (params, code) = if let Some(code) = claim {
            (json!({"action":"claim","code":code}), None)
        } else {
            let request = self
                .bridge
                .request("assist.invitation.new", json!({}))
                .map_err(|_| Phase::Failed)?;
            let code = request["code"]
                .as_str()
                .and_then(normalize)
                .ok_or(Phase::Failed)?;
            self.invite =
                Some(serde_json::from_value(request["invite"].clone()).map_err(|_| Phase::Failed)?);
            if request["action"] != "create" {
                return Err(Phase::Failed);
            }
            (request, Some(code))
        };
        if self.publish.is_closed() {
            return Err(Phase::Ended);
        }
        // Complete an in-flight claim even on cancel so we can close it.
        let mut status = self.call(params, true).await?;
        let id = status.invite.clone();
        self.invite = Some(id.clone());
        let mut until = None;
        let mut _relay = None;
        let mut metered = None;
        let mut stage = Phase::Connecting;
        loop {
            if self.publish.is_closed() {
                return Err(Phase::Ended);
            }
            match status.state.as_str() {
                "waiting"
                    if code.is_some() && matches!(stage, Phase::Connecting | Phase::Waiting) =>
                {
                    stage = Phase::Waiting;
                    self.send(stage, code.clone(), None)?;
                }
                "confirmation" if until.is_none() => {
                    stage = Phase::Confirming;
                    self.send(stage, None, None)?;
                }
                "approved" | "connected" => {
                    if let Some(tx) = self.endpoint.take() {
                        let sent = Instant::now();
                        let handoff = self
                            .call(json!({"action":"handoff","invite":id}), false)
                            .await?;
                        if handoff.state != "approved" {
                            return Err(handoff.terminal());
                        }
                        let lease = handoff.renew(sent, None)?;
                        let allow = match handoff.permission.as_deref() {
                            Some("view_control") => true,
                            Some("view") => false,
                            _ => return Err(Phase::Failed),
                        };
                        let (mut endpoint, link) =
                            handoff.handoff.ok_or(Phase::Failed)?.open(allow).await?;
                        if Instant::now() >= lease {
                            return Err(Phase::Expired);
                        }
                        _relay = link;
                        if endpoint.exchange {
                            metered = Some(endpoint.session);
                            self.receipt = Receipt::from_helper(
                                endpoint.session,
                                handoff.consumption.as_ref(),
                            );
                            endpoint.receipt.clone_from(&self.receipt);
                        }
                        tx.send(endpoint).map_err(|_| Phase::Ended)?;
                        until = Some(lease);
                    } else if let Some(session) = metered
                        && let Some(next) =
                            Receipt::from_helper(session, status.consumption.as_ref())
                        && self.receipt.as_ref().is_none_or(|old| {
                            old.usage.platform == next.usage.platform
                                && old.usage.used <= next.usage.used
                        })
                    {
                        self.receipt = Some(next);
                    }
                    stage = Phase::Opening;
                    self.send(stage, None, until)?;
                }
                _ => return Err(status.terminal()),
            }
            let delay = Duration::from_secs(status.poll_after.unwrap_or(2).clamp(1, 10));
            let delay = until.map_or(delay, |end| {
                delay.min(end.saturating_duration_since(Instant::now()) / 2)
            });
            tokio::select! {
                biased;
                _=&mut self.stop=>return Err(Phase::Ended),
                _=sleep(delay)=>{}
            }
            let next = self.poll(&id, until).await?;
            until = next.1;
            status = next.0;
        }
    }
    async fn poll(
        &self,
        id: &SessionId,
        until: Option<Instant>,
    ) -> Result<(Status, Option<Instant>)> {
        loop {
            let sent = Instant::now();
            let request = self.call(json!({"action":"status","invite":id}), false);
            let Some(end) = until else {
                return Ok((request.await?, None));
            };
            if sent >= end {
                return Err(Phase::Expired);
            }
            let status = match timeout(end.saturating_duration_since(sent), request).await {
                Err(_) => return Err(Phase::Expired),
                Ok(Err(Phase::Failed)) => {
                    sleep(Duration::from_millis(500)).await;
                    continue;
                }
                Ok(result) => result?,
            };
            if !matches!(status.state.as_str(), "approved" | "connected") {
                return Err(status.terminal());
            }
            let next = status.renew(sent, Some(end))?;
            return Ok((status, Some(next)));
        }
    }
    fn finish(&self, phase: Phase) {
        let _ = self.send(phase, None, None);
        if let Some(invite) = &self.invite {
            let _ = self.bridge.request(
                "assist.device.request",
                json!({"action":"close","invite":invite}),
            );
        }
    }
}

pub(super) fn start(
    bridge: Arc<dyn AccountBridge>,
    claim: Option<String>,
) -> std::result::Result<Run, Failure> {
    let (publish, status) = watch::channel(Progress {
        phase: Phase::Connecting,
        receipt: None,
        code: None,
        until: None,
    });
    let (tx, endpoint) = oneshot::channel();
    let (cancel, stop) = oneshot::channel();
    std::thread::Builder::new()
        .name("assistance-account".into())
        .spawn(move || {
            let mut worker = Worker {
                bridge,
                invite: None,
                publish,
                receipt: None,
                endpoint: Some(tx),
                stop,
            };
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build();
            let Ok(runtime) = runtime else {
                worker.finish(Phase::Failed);
                return;
            };
            let phase = runtime
                .block_on(worker.drive(claim))
                .err()
                .unwrap_or(Phase::Ended);
            worker.finish(phase);
            runtime.shutdown_timeout(Duration::from_secs(1));
        })
        .map_err(|_| "failed")?;
    Ok(Run {
        id: Uuid::new_v4().to_string(),
        status,
        endpoint,
        _stop: cancel,
        presented: false,
        reveal: None,
    })
}
