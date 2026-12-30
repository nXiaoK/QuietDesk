use crate::account_bridge::{self, Kernel, account_error};
use crate::{BridgeViewerPlatform, NEXT_HANDLE, RUNTIME, VIEWERS, ViewerBridgeSession};
use quietdesk_core::account::{AccountBridge, AccountBridgeError};
use quietdesk_core::capabilities::{SessionCapabilities, SessionCapability};
use quietdesk_core::connection_report::{ConnectionReport, Control, Entry, Reason, Role};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::media::DecodeReceipt;
use quietdesk_core::messages::Hello;
use quietdesk_core::peer::{self, PeerEvent, PeerHandle};
use quietdesk_core::relay::{
    RelayCredential, RelayEndpoint, RelayPeerAssistMode, RelayTrust, RelayViewerBridge,
    RelayViewerConfig,
};
use quietdesk_core::reliability::ViewerControl;
use quietdesk_core::session_permissions::{SessionPermission, SessionPermissionMirror};
use quietdesk_core::temporary_assistance::transport_key;
use quietdesk_core::tls;
use quietdesk_core::video::VideoPacket;
use quietdesk_core::viewer::{ViewerCommand, ViewerPlatform, read_initial_hello};
use quietdesk_core::wire::{Message, MessageKind};
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::{Arc, atomic::Ordering};
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, watch};
use uuid::Uuid;

#[derive(Deserialize)]
pub(super) struct Invitation {
    code: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Status<T = Route> {
    pub(super) invite: String,
    pub(super) state: String,
    reason: Option<String>,
    pub(super) technician: Option<String>,
    poll_after: Option<u64>,
    lease: Option<u64>,
    pub(super) handoff: Option<T>,
}

impl<T> Status<T> {
    pub(super) fn interval(&self) -> Duration {
        Duration::from_secs(self.poll_after.unwrap_or(2).clamp(1, 10))
    }

    pub(super) fn deadline(&self, sent: Instant) -> Result<Instant> {
        let lease = self.lease.filter(|lease| (1..=10).contains(lease));
        let deadline = sent + Duration::from_secs(lease.unwrap_or(0));
        if Instant::now() >= deadline {
            return Err(lease_expired());
        }
        Ok(deadline)
    }

    pub(super) fn live(&self) -> bool {
        matches!(self.state.as_str(), "approved" | "connected")
    }

    pub(super) fn ended(&self) -> DeskError {
        DeskError::invalid(match self.reason.as_deref() {
            Some("host_denied") => "求助者拒绝了邀请",
            Some("participant_revoked") => "邀请已撤回",
            Some("participant_ended") => "协助已结束",
            Some("technician_unavailable") => "技术员已离线",
            Some("service_disabled") => "临时协助服务已关闭",
            _ => "协助已过期",
        })
    }
}

#[derive(Deserialize)]
pub(super) struct Route {
    #[serde(rename = "localPort")]
    local_port: Option<u16>,
    session: Uuid,
    password: String,
    relay: Relay,
}

#[derive(Deserialize)]
struct Relay {
    endpoint: String,
    #[serde(rename = "certSHA256")]
    cert_sha256: Option<String>,
    #[serde(rename = "deviceID")]
    device_id: Uuid,
    ticket: String,
}

pub(super) fn lease_expired() -> DeskError {
    DeskError::invalid("协助授权已过期")
}

fn publish(session: &ViewerBridgeSession, event: Value) {
    session.shared.lock().unwrap().events.push_back(event);
}

pub(super) type Owner = (Uuid, u64);

pub(super) async fn request(
    kernel: &Arc<Kernel>,
    owner: Owner,
    op: &'static str,
    params: Value,
) -> std::result::Result<Value, AccountBridgeError> {
    let kernel = kernel.clone();
    tokio::task::spawn_blocking(move || {
        if kernel.states().borrow().owner() != Some(owner) {
            return Err(AccountBridgeError {
                code: "owner_changed".into(),
                message: "账号已更改".into(),
            });
        }
        kernel.request(op, params)
    })
    .await
    .map_err(|_| AccountBridgeError {
        code: "internal".into(),
        message: "账号请求已中断".into(),
    })?
}

pub(super) fn status<T: serde::de::DeserializeOwned>(value: Value) -> Result<Status<T>> {
    serde_json::from_value(value).map_err(|_| DeskError::invalid("临时协助响应无效"))
}

async fn action(kernel: &Arc<Kernel>, owner: Owner, invite: &str, action: &str) -> Result<Status> {
    status(
        request(
            kernel,
            owner,
            "assist.device.request",
            json!({"action": action, "invite": invite}),
        )
        .await
        .map_err(account_error)?,
    )
}

pub(super) fn start(invitation: Invitation) -> u64 {
    let Ok(kernel) = account_bridge::active() else {
        return 0;
    };
    let mut states = kernel.states();
    let Some(owner) = states.borrow().owner() else {
        return 0;
    };
    if !states.borrow().temporary_assist() {
        return 0;
    }

    let report = kernel.begin_report(Role::Viewer, Entry::Assist);
    let (stop_tx, mut stop) = watch::channel(false);
    let (command_tx, mut commands) = mpsc::unbounded_channel();
    let session = Arc::new(ViewerBridgeSession {
        voice_slot: crate::collaboration_bridge::sample_slot(),
        command_tx,
        assist_stop: Some(stop_tx),
        shared: Default::default(),
    });
    let handle = NEXT_HANDLE.fetch_add(1, Ordering::Relaxed);
    VIEWERS.lock().unwrap().insert(handle, session.clone());
    RUNTIME.spawn(async move {
        let result = async {
            publish(&session, json!({"event":"status", "message":"正在联系账号服务器…"}));
            let request_body = if let Some(code) = invitation.code {
                json!({"action":"claim", "code":code})
            } else {
                request(&kernel, owner, "assist.invitation.new", json!({})).await.map_err(account_error)?
            };
            if *stop.borrow() { return Ok(()); }
            let mut initial = request(&kernel, owner, "assist.device.request", request_body.clone()).await;
            if initial.as_ref().is_err_and(|error| error.code == "network") && !*stop.borrow() {
                initial = request(&kernel, owner, "assist.device.request", request_body.clone()).await;
            }
            let initial = status::<Route>(initial.map_err(|error| {
                if error.code == "not_found" { DeskError::invalid("协助码已失效或已被领取，请获取新码") }
                else { account_error(error) }
            })?)?;
            let invite = initial.invite.clone();
            let result = tokio::select! {
                biased;
                _ = stop.wait_for(|stopped| *stopped) => Ok(()),
                _ = states.wait_for(|state| state.owner() != Some(owner)) => Err(DeskError::invalid("账号已更改")),
                outcome = run(&session, &kernel, owner, initial, request_body["code"].as_str(), &mut commands, report.select(Control::Relay)) => outcome,
            };
            let cleanup = kernel.clone();
            tokio::spawn(async move {
                let _ = action(&cleanup, owner, &invite, "close").await;
            });
            result
        }.await;
        report.finish(result.as_ref().err().map_or(Reason::Local, Reason::error)).await;
        let mut shared = session.shared.lock().unwrap();
        shared.video.reset();
        shared.ack_sender = None;
        let message = result.err().map_or_else(|| "协助已结束".into(), |error| error.to_string());
        shared.events.clear();
        shared.events.push_back(json!({"event":"ended","message":message}));
    });
    handle
}

async fn run(
    session: &Arc<ViewerBridgeSession>,
    kernel: &Arc<Kernel>,
    owner: Owner,
    mut latest: Status,
    code: Option<&str>,
    commands: &mut mpsc::UnboundedReceiver<ViewerControl>,
    report: ConnectionReport,
) -> Result<()> {
    while !latest.live() {
        match latest.state.as_str() {
            "waiting" => publish(
                session,
                json!({"event":"status","message":"等待求助者领取邀请","code":code}),
            ),
            "confirmation" => publish(
                session,
                json!({"event":"status","message":"等待求助者在现场同意观看"}),
            ),
            _ => return Err(latest.ended()),
        }
        tokio::time::sleep(latest.interval()).await;
        latest = action(kernel, owner, &latest.invite, "status").await?;
    }
    publish(
        session,
        json!({"event":"status","message":"正在建立加密连接…"}),
    );
    let sent = Instant::now();
    let mut latest = action(kernel, owner, &latest.invite, "handoff").await?;
    if !latest.live() {
        return Err(latest.ended());
    }
    let deadline = latest.deadline(sent)?;
    let (lease_tx, lease) = watch::channel(deadline);
    let route = latest
        .handoff
        .take()
        .ok_or_else(|| DeskError::invalid("临时协助未提供连接凭据"))?;
    let renewal = async {
        loop {
            tokio::time::sleep(latest.interval()).await;
            let sent = Instant::now();
            let next = action(kernel, owner, &latest.invite, "status").await?;
            if !next.live() {
                return Err(next.ended());
            }
            if Instant::now() >= *lease_tx.borrow() {
                return Err(lease_expired());
            }
            lease_tx.send_replace(next.deadline(sent)?);
            latest = next;
        }
    };
    tokio::select! {
        biased;
        end = expiry(lease.clone()) => end,
        result = renewal => result,
        result = desktop(session, route, lease, commands, report) => result,
    }
}

pub(super) async fn expiry(mut lease: watch::Receiver<Instant>) -> Result<()> {
    loop {
        let deadline = *lease.borrow_and_update();
        tokio::select! {
            _ = tokio::time::sleep_until(deadline.into()) => return Err(lease_expired()),
            changed = lease.changed() => if changed.is_err() { return Err(lease_expired()); }
        }
    }
}

pub(super) struct Desktop(pub(super) PeerHandle);

impl Drop for Desktop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

async fn desktop(
    session: &Arc<ViewerBridgeSession>,
    route: Route,
    lease: watch::Receiver<Instant>,
    commands: &mut mpsc::UnboundedReceiver<ViewerControl>,
    report: ConnectionReport,
) -> Result<()> {
    if route.session != route.relay.device_id {
        return Err(DeskError::invalid("临时协助目标不匹配"));
    }
    let key = transport_key(route.session, &route.password)?;
    let ticket = route.relay.ticket;
    let relay = if route.local_port.is_some() {
        None
    } else {
        Some(
            RelayViewerBridge::start(RelayViewerConfig {
                endpoint: RelayEndpoint::parse(&route.relay.endpoint)?,
                credential: RelayCredential::ticket(move || std::future::ready(Ok(ticket.clone()))),
                device_id: route.session,
                trust: RelayTrust::from_fingerprint(route.relay.cert_sha256.as_deref())?,
                udp_enabled: false,
                peer_assist: RelayPeerAssistMode::Off,
                on_peer_path: None,
            })
            .await?,
        )
    };
    let mut stream = tokio::time::timeout(Duration::from_secs(12), async {
        if let Some(port) = route.local_port {
            let socket =
                tokio::net::TcpStream::connect((std::net::Ipv4Addr::LOCALHOST, port)).await?;
            return tls::connect_on(socket, &key).await;
        }
        let relay = relay
            .as_ref()
            .ok_or_else(|| DeskError::invalid("临时协助线路不可用"))?;
        let socket = loop {
            match relay.connect_tcp().await {
                Ok(socket) => break socket,
                // Approval can land before the guest has registered its relay host.
                Err(DeskError::Network(_) | DeskError::RelayOffline(_)) => {
                    tokio::time::sleep(Duration::from_millis(750)).await
                }
                Err(error) => return Err(error),
            }
        };
        tls::connect_on(socket, &key).await
    })
    .await
    .map_err(|_| DeskError::Network("建立临时协助连接超时".into()))??;
    let hello = read_initial_hello(&mut stream)
        .await?
        .read_json::<Hello>()?;
    let mut capabilities = SessionCapabilities::viewer(
        hello.capability_negotiation_v1 == Some(true),
        &[SessionCapability::SessionPermissions],
    );
    let offer = capabilities
        .initial_offer()
        .ok_or_else(|| DeskError::invalid("求助端不支持临时协助授权"))?;
    let (peer, mut incoming) = peer::spawn(stream, Default::default());
    let desktop = Desktop(peer);
    let peer = &desktop.0;
    peer.send(&offer)?;
    let (ack, mut decoded) = mpsc::unbounded_channel();
    session.shared.lock().unwrap().ack_sender = Some(ack);
    let mut platform = BridgeViewerPlatform {
        legacy_video: false,
        account_round_trip: None,
        collaboration: false,
        capabilities: Vec::new(),
        #[cfg(target_os = "android")]
        recorder: crate::recording::VideoRecorder::default(),
        #[cfg(target_os = "android")]
        recording_writing: false,
        shared: session.clone(),
        video_capabilities: Default::default(),
        identity: None,
        storage_dir: None,
        relay_bridge: None,
        shared_relay: false,
        exchange_peer: None,
    };
    let mut mirror = SessionPermissionMirror::default();
    let mut input_since = None;
    loop {
        if Instant::now() >= *lease.borrow() {
            return Err(lease_expired());
        }
        tokio::select! {
            biased;
            event = incoming.recv() => match event {
                Some(PeerEvent::Message(message)) => match message.kind {
                    MessageKind::CapabilityOffer => {
                        capabilities.receive(&message.payload).map_err(|e| DeskError::invalid(e.to_string()))?;
                    }
                    MessageKind::SessionPermissions => {
                        let first = mirror.snapshot().is_none();
                        mirror.receive(&message, &capabilities)?;
                        let snapshot = mirror.snapshot().filter(|snapshot| snapshot.session_id == route.session &&
                            snapshot.permissions().contains(SessionPermission::VIEW))
                            .ok_or_else(|| DeskError::invalid("临时协助观看权限已结束"))?;
                        let allowed = snapshot.permissions().contains(SessionPermission::INPUT);
                        if allowed != input_since.is_some() {
                            input_since = allowed.then(Instant::now);
                        }
                        if first {
                            report.assistance_connected(Some(&hello));
                            publish(session, json!({"event":"accountRoute","label":"临时协助中继","controlRoute":"relay"}));
                            publish(session, json!({"event":"connected","width":hello.width,"height":hello.height}));
                        }
                        publish(session, json!({"event":"control","allowed":allowed}));
                    }
                    MessageKind::Video if mirror.snapshot().is_some() => {
                        if Instant::now() >= *lease.borrow() { return Err(lease_expired()); }
                        platform.video(VideoPacket::decode(&message.payload)?)?;
                    }
                    _ => {}
                },
                Some(PeerEvent::Closed(error)) => return Err(error),
                None => return Err(DeskError::Network("对方已断开连接".into())),
                _ => {}
            },
            Some(DecodeReceipt::Legacy(sequence)) = decoded.recv() => {
                report.first_frame();
                peer.send(&Message::new(MessageKind::Acknowledgement, sequence.to_be_bytes().to_vec()))?;
            },
            command = commands.recv() => {
                let Some(command) = command else { return Ok(()) };
                let ViewerControl::Session { sent, command } = command else { continue };
                match command {
                    ViewerCommand::Disconnect => return Ok(()),
                    ViewerCommand::DecoderFailed(_) => return Err(DeskError::platform("临时协助画面解码失败")),
                    _ => {}
                }
                if input_since.is_some_and(|start| sent >= start) && Instant::now() < *lease.borrow() {
                    let message = match command {
                        ViewerCommand::Input(input) => input_message(input),
                        ViewerCommand::FlushPointer(input) => input_message(*input),
                        ViewerCommand::ReleaseInput => Some(Message::empty(MessageKind::ReleaseInput)),
                        _ => None,
                    };
                    if let Some(message) = message { peer.send(&message)?; }
                }
            }
        }
    }
}

fn input_message(input: quietdesk_core::messages::RemoteInput) -> Option<Message> {
    input.validate().ok()?;
    Message::json(MessageKind::Input, &input).ok()
}
