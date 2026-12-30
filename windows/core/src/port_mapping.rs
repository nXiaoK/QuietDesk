//! Encrypted TCP port mapping (`quietdesk-mapping/1` ALPN), wire-compatible with
//! `Sources/QuietDeskCore/PortMapping.swift`, `PortMappingViewer.swift`, and `PortMappingHost.swift`.

use crate::error::{DeskError, Result};
use crate::pairing::PairingKey;
use crate::tls::{self, CredentialScope, SecureStream};
use crate::wire::{self, Message, MessageKind};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::future::Future;
use std::io::ErrorKind;
use std::net::{Ipv4Addr, Ipv6Addr};
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU16, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Semaphore, mpsc, watch};
use tokio::task::JoinSet;
use uuid::Uuid;

pub mod host;

const CHUNK_BYTES: usize = 16 * 1024;
const MAX_CONCURRENT_FLOWS: usize = 8;

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PortMappingTarget {
    host: String,
    port: u16,
}

impl PortMappingTarget {
    pub fn new(host: &str, port: u16) -> Result<Self> {
        if port == 0 {
            return Err(DeskError::invalid("目标端口必须在 1 至 65535 之间"));
        }
        let trimmed = host.trim();
        let unbracketed = trimmed.strip_prefix('[').and_then(|s| s.strip_suffix(']')).unwrap_or(trimmed);
        if unbracketed.contains('%') {
            return Err(Self::invalid_address());
        }
        if let Ok(v4) = unbracketed.parse::<Ipv4Addr>() {
            let octets = v4.octets();
            let private_or_loopback =
                v4.is_loopback() || octets[0] == 10 || (octets[0] == 172 && (16..=31).contains(&octets[1])) || (octets[0] == 192 && octets[1] == 168);
            if !private_or_loopback {
                return Err(Self::invalid_address());
            }
            return Ok(Self { host: v4.to_string(), port });
        }
        if let Ok(v6) = unbracketed.parse::<Ipv6Addr>() {
            let seg0 = v6.segments()[0];
            let loopback_or_ula = v6.is_loopback() || (seg0 & 0xfe00) == 0xfc00;
            if !loopback_or_ula {
                return Err(Self::invalid_address());
            }
            return Ok(Self { host: v6.to_string(), port });
        }
        Err(Self::invalid_address())
    }

    pub fn host(&self) -> &str {
        &self.host
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    fn invalid_address() -> DeskError {
        DeskError::invalid("目标须为回环或私有局域网 IP 地址")
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PortMappingRejection {
    Denied,
    Busy,
    Target,
    Timeout,
}

impl PortMappingRejection {
    pub fn explanation(self) -> &'static str {
        match self {
            Self::Denied => "被控端未允许此目标",
            Self::Busy => "映射连接数量已达上限",
            Self::Target => "被控端连接目标服务失败，请检查地址、端口及服务状态",
            Self::Timeout => "等待被控端确认或连接已超时",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PortMappingControl {
    Authorize { target: PortMappingTarget, device_id: Option<Uuid> },
    Granted(Uuid),
    Attach(Uuid),
    Connected,
    ReceivedEof,
    Rejected(PortMappingRejection),
}

impl PortMappingControl {
    pub fn to_json_bytes(&self) -> Result<Vec<u8>> {
        let mut upper_buf = [0u8; 36];
        let val = match self {
            Self::Authorize { target, device_id } => {
                let mut inner = Map::new();
                inner.insert("_0".to_string(), json!({ "host": target.host(), "port": target.port() }));
                if let Some(id) = device_id {
                    let s = id.hyphenated().encode_upper(&mut upper_buf);
                    inner.insert("deviceID".to_string(), Value::String(s.to_owned()));
                }
                let mut outer = Map::new();
                outer.insert("authorize".to_string(), Value::Object(inner));
                Value::Object(outer)
            }
            Self::Granted(token) => {
                let s = token.hyphenated().encode_upper(&mut upper_buf);
                json!({ "granted": { "_0": s } })
            }
            Self::Attach(token) => {
                let s = token.hyphenated().encode_upper(&mut upper_buf);
                json!({ "attach": { "_0": s } })
            }
            Self::Connected => json!({ "connected": {} }),
            Self::ReceivedEof => json!({ "receivedEOF": {} }),
            Self::Rejected(reason) => json!({ "rejected": { "_0": reason } }),
        };
        serde_json::to_vec(&val).map_err(|e| DeskError::invalid(format!("编码映射控制消息失败：{e}")))
    }

    pub fn to_message(&self) -> Result<Message> {
        Ok(Message::new(MessageKind::MappingControl, self.to_json_bytes()?))
    }

    pub fn from_message(message: &Message) -> Result<Self> {
        if message.kind != MessageKind::MappingControl {
            return Err(DeskError::invalid("端口映射消息顺序无效"));
        }
        if message.payload.len() > wire::MAXIMUM_CONTROL_BYTES {
            return Err(DeskError::invalid("端口映射控制消息过大"));
        }
        Self::from_json_bytes(&message.payload)
    }

    pub fn from_json_bytes(payload: &[u8]) -> Result<Self> {
        let obj: Map<String, Value> = serde_json::from_slice(payload).map_err(|_| DeskError::invalid("端口映射控制消息 JSON 无效"))?;
        if obj.len() != 1 {
            return Err(DeskError::invalid("端口映射控制消息结构无效"));
        }
        let (variant, body) = obj.iter().next().unwrap();
        let body_map = body.as_object().ok_or_else(|| DeskError::invalid("端口映射控制载荷需为对象"))?;
        match variant.as_str() {
            "authorize" => {
                let raw_target = body_map.get("_0").and_then(Value::as_object).ok_or_else(|| DeskError::invalid("缺少映射目标 _0"))?;
                let host = raw_target.get("host").and_then(Value::as_str).ok_or_else(|| DeskError::invalid("缺少映射目标地址"))?;
                let port_u64 = raw_target.get("port").and_then(Value::as_u64).ok_or_else(|| DeskError::invalid("缺少映射目标端口"))?;
                let port = u16::try_from(port_u64).map_err(|_| DeskError::invalid("映射目标端口超出范围"))?;
                let target = PortMappingTarget::new(host, port)?;
                let device_id = match body_map.get("deviceID") {
                    None | Some(Value::Null) => None,
                    Some(Value::String(s)) => Some(Uuid::parse_str(s).map_err(|_| DeskError::invalid("映射请求 deviceID 无效"))?),
                    Some(_) => return Err(DeskError::invalid("映射请求 deviceID 类型无效")),
                };
                Ok(Self::Authorize { target, device_id })
            }
            "granted" => {
                let s = body_map.get("_0").and_then(Value::as_str).ok_or_else(|| DeskError::invalid("缺少映射授权令牌"))?;
                let token = Uuid::parse_str(s).map_err(|_| DeskError::invalid("映射授权令牌格式无效"))?;
                Ok(Self::Granted(token))
            }
            "attach" => {
                let s = body_map.get("_0").and_then(Value::as_str).ok_or_else(|| DeskError::invalid("缺少映射连接令牌"))?;
                let token = Uuid::parse_str(s).map_err(|_| DeskError::invalid("映射连接令牌格式无效"))?;
                Ok(Self::Attach(token))
            }
            "connected" => Ok(Self::Connected),
            "receivedEOF" => Ok(Self::ReceivedEof),
            "rejected" => {
                let reason_val = body_map.get("_0").cloned().ok_or_else(|| DeskError::invalid("缺少映射拒绝原因"))?;
                let reason: PortMappingRejection = serde_json::from_value(reason_val).map_err(|_| DeskError::invalid("未知映射拒绝原因"))?;
                Ok(Self::Rejected(reason))
            }
            _ => Err(DeskError::invalid("不支持的端口映射控制命令")),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PortMappingState {
    Authorizing,
    Listening { port: u16, connections: usize },
    TargetFailed { port: u16, reason: String },
    Failed(String),
    Stopped,
}

#[derive(Clone)]
pub struct PortMappingViewerConfig {
    pub remote_host: String,
    pub remote_port: u16,
    pub key: PairingKey,
    pub target: PortMappingTarget,
    pub local_port: u16,
    pub device_id: Option<Uuid>,
    pub on_state: Option<Arc<dyn Fn(PortMappingState) + Send + Sync>>,
}

type RoutedConnection = Pin<Box<dyn Future<Output = Result<SecureStream>> + Send>>;
type MappingConnector = dyn Fn() -> RoutedConnection + Send + Sync;

#[derive(Clone)]
enum MappingEndpoint {
    Device { host: String, port: u16, key: PairingKey, credential: Option<(Uuid, CredentialScope)> },
    Direct { host: String, port: u16, key: PairingKey, credential: Option<(Uuid, CredentialScope)> },
    Routed(Arc<MappingConnector>),
}

impl MappingEndpoint {
    async fn connect(&self) -> Result<SecureStream> {
        match self {
            Self::Device { host, port, key, credential } => {
                use crate::outbound_proxy::{self, Scope};
                let tcp = outbound_proxy::connect(Scope::Direct, host, *port, Duration::from_secs(12)).await?;
                match credential {
                    Some((id, scope)) => tls::connect_trusted_port_mapping_on(tcp, *id, key, *scope).await,
                    None => tls::connect_port_mapping_on(tcp, key).await,
                }
            }
            Self::Direct { host, port, key, credential: Some((id, scope)) } => tls::connect_trusted_port_mapping(host, *port, *id, key, *scope).await,
            Self::Direct { host, port, key, credential: None } => tls::connect_port_mapping(host, *port, key).await,
            Self::Routed(dial) => dial().await,
        }
    }
}

struct MappingRequest {
    target: PortMappingTarget,
    local_port: u16,
    device_id: Option<Uuid>,
    on_state: Option<Arc<dyn Fn(PortMappingState) + Send + Sync>>,
}

pub struct PortMappingViewer {
    local_port: Arc<AtomicU16>,
    active_connections: Arc<AtomicUsize>,
    state: Arc<Mutex<PortMappingState>>,
    stop_tx: watch::Sender<bool>,
}

impl PortMappingViewer {
    pub fn start(cfg: PortMappingViewerConfig) -> Self {
        Self::start_with(cfg, None)
    }

    /// Uses the account key in the configuration for both the authorization and attached flows.
    pub fn start_trusted(cfg: PortMappingViewerConfig, id: Uuid, scope: CredentialScope) -> Self {
        Self::start_with(cfg, Some((id, scope)))
    }

    /// Applies device-direct routing to authorization and attached mapping flows.
    pub fn start_device(cfg: PortMappingViewerConfig, credential: Option<(Uuid, CredentialScope)>) -> Self {
        let endpoint = MappingEndpoint::Device { host: cfg.remote_host, port: cfg.remote_port, key: cfg.key, credential };
        let request = MappingRequest { target: cfg.target, local_port: cfg.local_port, device_id: cfg.device_id, on_state: cfg.on_state };
        Self::start_endpoint(request, endpoint)
    }

    /// Uses the authenticated route for the authorization channel and for each attached TCP flow.
    pub fn start_routed<F, Fut>(target: PortMappingTarget, local_port: u16, connect: F) -> Self
    where
        F: Fn() -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<SecureStream>> + Send + 'static,
    {
        let endpoint = MappingEndpoint::Routed(Arc::new(move || Box::pin(connect())));
        let request = MappingRequest { target, local_port, device_id: None, on_state: None };
        Self::start_endpoint(request, endpoint)
    }

    fn start_with(cfg: PortMappingViewerConfig, credential: Option<(Uuid, CredentialScope)>) -> Self {
        let endpoint = MappingEndpoint::Direct { host: cfg.remote_host, port: cfg.remote_port, key: cfg.key, credential };
        let request = MappingRequest { target: cfg.target, local_port: cfg.local_port, device_id: cfg.device_id, on_state: cfg.on_state };
        Self::start_endpoint(request, endpoint)
    }

    fn start_endpoint(cfg: MappingRequest, endpoint: MappingEndpoint) -> Self {
        let (stop_tx, stop_rx) = watch::channel(false);
        let local_port = Arc::new(AtomicU16::new(cfg.local_port));
        let active_connections = Arc::new(AtomicUsize::new(0));
        let state = Arc::new(Mutex::new(PortMappingState::Authorizing));

        let lp = local_port.clone();
        let ac = active_connections.clone();
        let st = state.clone();
        tokio::spawn(async move {
            run_viewer(cfg, endpoint, lp, ac, st, stop_rx).await;
        });

        Self { local_port, active_connections, state, stop_tx }
    }

    pub fn bound_local_port(&self) -> u16 {
        self.local_port.load(Ordering::Relaxed)
    }

    pub fn active_connections(&self) -> usize {
        self.active_connections.load(Ordering::Relaxed)
    }

    pub fn current_state(&self) -> PortMappingState {
        self.state.lock().unwrap().clone()
    }

    pub fn stop(&self) {
        let _ = self.stop_tx.send(true);
    }
}

impl Drop for PortMappingViewer {
    fn drop(&mut self) {
        self.stop();
    }
}

async fn write_wire_message<W: AsyncWriteExt + Unpin>(writer: &mut W, msg: &Message) -> Result<()> {
    let encoded = msg.framed()?;
    writer.write_all(&encoded).await?;
    writer.flush().await?;
    Ok(())
}

fn publish_state(slot: &Mutex<PortMappingState>, cb: Option<&Arc<dyn Fn(PortMappingState) + Send + Sync>>, next: PortMappingState) {
    *slot.lock().unwrap() = next.clone();
    if let Some(f) = cb {
        f(next);
    }
}

async fn run_viewer(
    cfg: MappingRequest,
    endpoint: MappingEndpoint,
    local_port_atomic: Arc<AtomicU16>,
    active_connections: Arc<AtomicUsize>,
    state_slot: Arc<Mutex<PortMappingState>>,
    mut stop_rx: watch::Receiver<bool>,
) {
    if let MappingEndpoint::Direct { host, port, .. } = &endpoint
        && (host.trim().is_empty() || *port == 0)
    {
        publish_state(&state_slot, cfg.on_state.as_ref(), PortMappingState::Failed("被控端地址或服务端口无效".into()));
        return;
    }

    publish_state(&state_slot, cfg.on_state.as_ref(), PortMappingState::Authorizing);

    let mut lease_stream = tokio::select! {
        _ = stop_rx.changed() => {
            publish_state(&state_slot, cfg.on_state.as_ref(), PortMappingState::Stopped);
            return;
        }
        res = endpoint.connect() => {
            match res {
                Ok(s) => s,
                Err(err) => {
                    publish_state(&state_slot, cfg.on_state.as_ref(), PortMappingState::Failed(err.to_string()));
                    return;
                }
            }
        }
    };

    let auth_msg = match (PortMappingControl::Authorize { target: cfg.target.clone(), device_id: cfg.device_id }).to_message() {
        Ok(m) => m,
        Err(err) => {
            publish_state(&state_slot, cfg.on_state.as_ref(), PortMappingState::Failed(err.to_string()));
            return;
        }
    };

    if let Err(err) = write_wire_message(&mut lease_stream, &auth_msg).await {
        publish_state(&state_slot, cfg.on_state.as_ref(), PortMappingState::Failed(format!("发送映射授权请求失败：{err}")));
        return;
    }

    let reply = tokio::select! {
        _ = stop_rx.changed() => {
            publish_state(&state_slot, cfg.on_state.as_ref(), PortMappingState::Stopped);
            return;
        }
        res = tokio::time::timeout(Duration::from_secs(65), wire::read_message(&mut lease_stream)) => {
            match res {
                Ok(Ok(Some(msg))) => PortMappingControl::from_message(&msg),
                Ok(Ok(None)) => Err(DeskError::Network("映射授权通道已被对端关闭".into())),
                Ok(Err(err)) => Err(err),
                Err(_) => Err(DeskError::Network("等待被控端确认端口映射超时".into())),
            }
        }
    };

    let token = match reply {
        Ok(PortMappingControl::Granted(tok)) => tok,
        Ok(PortMappingControl::Rejected(reason)) => {
            publish_state(&state_slot, cfg.on_state.as_ref(), PortMappingState::Failed(reason.explanation().into()));
            return;
        }
        Ok(_) => {
            publish_state(&state_slot, cfg.on_state.as_ref(), PortMappingState::Failed("映射授权回复无效".into()));
            return;
        }
        Err(err) => {
            publish_state(&state_slot, cfg.on_state.as_ref(), PortMappingState::Failed(err.to_string()));
            return;
        }
    };

    let listener = match TcpListener::bind(("127.0.0.1", cfg.local_port)).await {
        Ok(l) => l,
        Err(err) => {
            let reason = if err.kind() == ErrorKind::AddrInUse {
                "本地端口已被占用，请更换本地端口".to_string()
            } else {
                format!("本地监听失败：{err}")
            };
            publish_state(&state_slot, cfg.on_state.as_ref(), PortMappingState::Failed(reason));
            return;
        }
    };

    let bound_port = match listener.local_addr() {
        Ok(addr) => addr.port(),
        Err(err) => {
            publish_state(&state_slot, cfg.on_state.as_ref(), PortMappingState::Failed(format!("无法读取本地映射端口：{err}")));
            return;
        }
    };
    local_port_atomic.store(bound_port, Ordering::Relaxed);
    publish_state(&state_slot, cfg.on_state.as_ref(), PortMappingState::Listening { port: bound_port, connections: 0 });

    let flow_slots = Arc::new(Semaphore::new(MAX_CONCURRENT_FLOWS));
    let handshake_gate = Arc::new(tokio::sync::Mutex::new(()));
    let mut flows = JoinSet::new();
    let mut lease_end = std::pin::pin!(wire::read_message(&mut lease_stream));

    let terminal = loop {
        tokio::select! {
            _ = stop_rx.changed() => break PortMappingState::Stopped,
            lease_msg = &mut lease_end => {
                let reason = match lease_msg {
                    Ok(Some(msg)) => match PortMappingControl::from_message(&msg) {
                        Ok(PortMappingControl::Rejected(reason)) => reason.explanation(),
                        _ => "映射通道已关闭",
                    },
                    _ => "被控端已结束此端口映射",
                };
                break PortMappingState::Failed(reason.into());
            }
            _ = flows.join_next(), if !flows.is_empty() => {},
            accepted = listener.accept() => {
                let Ok((local_tcp, _)) = accepted else { continue };
                let Ok(permit) = flow_slots.clone().try_acquire_owned() else {
                    drop(local_tcp);
                    continue;
                };
                let endpoint = endpoint.clone();
                let gate = handshake_gate.clone();
                let active_ref = active_connections.clone();
                let state_ref = state_slot.clone();
                let cb_ref = cfg.on_state.clone();
                let flow_stop = stop_rx.clone();
                flows.spawn(async move {
                    let _permit = permit;
                    handle_local_flow(
                        local_tcp,
                        endpoint,
                        token,
                        bound_port,
                        gate,
                        active_ref,
                        state_ref,
                        cb_ref,
                        flow_stop,
                    )
                    .await;
                });
            }
        }
    };
    drop(listener);
    flows.shutdown().await;
    active_connections.store(0, Ordering::Relaxed);
    publish_state(&state_slot, cfg.on_state.as_ref(), terminal);
}

#[allow(clippy::too_many_arguments)]
async fn handle_local_flow(
    local_tcp: TcpStream,
    endpoint: MappingEndpoint,
    token: Uuid,
    bound_port: u16,
    handshake_gate: Arc<tokio::sync::Mutex<()>>,
    active_connections: Arc<AtomicUsize>,
    state_slot: Arc<Mutex<PortMappingState>>,
    on_state: Option<Arc<dyn Fn(PortMappingState) + Send + Sync>>,
    stop_rx: watch::Receiver<bool>,
) {
    let _ = local_tcp.set_nodelay(true);
    let remote_stream = {
        let _serial = handshake_gate.lock().await;
        if *stop_rx.borrow() {
            return;
        }
        let open_res = tokio::time::timeout(Duration::from_secs(25), async {
            let mut tls = endpoint.connect().await?;
            let attach = PortMappingControl::Attach(token).to_message()?;
            write_wire_message(&mut tls, &attach).await?;
            match wire::read_message(&mut tls).await? {
                Some(msg) => match PortMappingControl::from_message(&msg)? {
                    PortMappingControl::Connected => Ok(tls),
                    PortMappingControl::Rejected(reason) => Err(DeskError::Network(reason.explanation().into())),
                    _ => Err(DeskError::invalid("端口映射数据通道握手无效")),
                },
                None => Err(DeskError::Network("端口映射数据连接已断开".into())),
            }
        })
        .await;

        match open_res {
            Ok(Ok(s)) => s,
            Ok(Err(err)) => {
                publish_state(&state_slot, on_state.as_ref(), PortMappingState::TargetFailed { port: bound_port, reason: err.to_string() });
                return;
            }
            Err(_) => {
                publish_state(&state_slot, on_state.as_ref(), PortMappingState::TargetFailed { port: bound_port, reason: "连接被控端目标超时".into() });
                return;
            }
        }
    };

    let count = active_connections.fetch_add(1, Ordering::Relaxed) + 1;
    publish_state(&state_slot, on_state.as_ref(), PortMappingState::Listening { port: bound_port, connections: count });

    let _ = bridge_mapping_stream(local_tcp, remote_stream).await;

    let remaining = active_connections.fetch_sub(1, Ordering::Relaxed).saturating_sub(1);
    if !*stop_rx.borrow() {
        publish_state(&state_slot, on_state.as_ref(), PortMappingState::Listening { port: bound_port, connections: remaining });
    }
}

async fn bridge_mapping_stream(local_tcp: TcpStream, remote_tls: SecureStream) -> Result<()> {
    let (mut local_read, mut local_write) = tokio::io::split(local_tcp);
    let (mut remote_read, mut remote_write) = tokio::io::split(remote_tls);
    let (tx, mut rx) = mpsc::channel::<Message>(16);

    let sent_eof = Arc::new(AtomicBool::new(false));
    let acked_local_eof = Arc::new(AtomicBool::new(false));
    let acked_remote_eof = Arc::new(AtomicBool::new(false));

    let mut pumps = tokio::task::JoinSet::new();
    pumps.spawn(async move {
        while let Some(msg) = rx.recv().await {
            if write_wire_message(&mut remote_write, &msg).await.is_err() {
                break;
            }
        }
        let _ = remote_write.shutdown().await;
    });

    let tx_up = tx.clone();
    let sent_eof_up = sent_eof.clone();
    let reader = pumps.spawn(async move {
        let mut buf = vec![0u8; CHUNK_BYTES];
        loop {
            match local_read.read(&mut buf).await {
                Ok(0) => {
                    sent_eof_up.store(true, Ordering::SeqCst);
                    let _ = tx_up.send(Message::empty(MessageKind::MappingEof)).await;
                    break;
                }
                Ok(n) => {
                    if tx_up.send(Message::new(MessageKind::MappingData, buf[..n].to_vec())).await.is_err() {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
    });

    let mut received_remote_eof = false;
    loop {
        let Ok(Some(msg)) = wire::read_message_limited(&mut remote_read, CHUNK_BYTES + 1).await else { break };
        match msg.kind {
            MessageKind::MappingData => {
                if received_remote_eof || msg.payload.is_empty() {
                    break;
                }
                if local_write.write_all(&msg.payload).await.is_err() {
                    break;
                }
            }
            MessageKind::MappingEof => {
                if received_remote_eof || !msg.payload.is_empty() {
                    break;
                }
                received_remote_eof = true;
                if local_write.shutdown().await.is_err() {
                    break;
                }
                if let Ok(ack) = PortMappingControl::ReceivedEof.to_message()
                    && tx.send(ack).await.is_ok()
                {
                    acked_remote_eof.store(true, Ordering::SeqCst);
                }
                if acked_local_eof.load(Ordering::SeqCst) && acked_remote_eof.load(Ordering::SeqCst) {
                    break;
                }
            }
            MessageKind::MappingControl => match PortMappingControl::from_message(&msg) {
                Ok(PortMappingControl::ReceivedEof) if sent_eof.load(Ordering::SeqCst) && !acked_local_eof.load(Ordering::SeqCst) => {
                    acked_local_eof.store(true, Ordering::SeqCst);
                    if acked_remote_eof.load(Ordering::SeqCst) {
                        break;
                    }
                }
                _ => break,
            },
            _ => break,
        }
    }

    drop(tx);
    reader.abort();
    while pumps.join_next().await.is_some() {}
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn routed_mapping_stops_its_in_flight_attach_when_the_lease_closes() {
        tokio::time::timeout(Duration::from_secs(10), async {
            let key = PairingKey::generate().unwrap();
            let acceptor = tls::Acceptor::new(&key).unwrap();
            let remote = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = remote.local_addr().unwrap();
            let target = PortMappingTarget::new("127.0.0.1", 8080).unwrap();
            let viewer = PortMappingViewer::start_routed(target.clone(), 0, move || {
                let key = key.clone();
                async move { tls::connect("127.0.0.1", address.port(), &key).await }
            });

            let mut lease = acceptor.accept(remote.accept().await.unwrap().0).await.unwrap();
            let request = wire::read_message(&mut lease).await.unwrap().unwrap();
            assert_eq!(PortMappingControl::from_message(&request).unwrap(), PortMappingControl::Authorize { target, device_id: None });
            let token = Uuid::new_v4();
            write_wire_message(&mut lease, &PortMappingControl::Granted(token).to_message().unwrap()).await.unwrap();

            let port = loop {
                match viewer.current_state() {
                    PortMappingState::Listening { port, .. } => break port,
                    PortMappingState::Authorizing => tokio::time::sleep(Duration::from_millis(10)).await,
                    unexpected => panic!("mapping did not reach listening: {unexpected:?}"),
                }
            };
            let mut local = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            let mut attachment = acceptor.accept(remote.accept().await.unwrap().0).await.unwrap();
            let request = wire::read_message(&mut attachment).await.unwrap().unwrap();
            assert_eq!(PortMappingControl::from_message(&request).unwrap(), PortMappingControl::Attach(token));

            drop(lease);
            let mut received = [0; 1];
            assert_eq!(local.read(&mut received).await.unwrap(), 0);
            assert!(!matches!(wire::read_message(&mut attachment).await, Ok(Some(_))));
            loop {
                match viewer.current_state() {
                    PortMappingState::Failed(_) => break,
                    PortMappingState::Listening { .. } => tokio::time::sleep(Duration::from_millis(10)).await,
                    unexpected => panic!("mapping lost its lease without reporting failure: {unexpected:?}"),
                }
            }
        })
        .await
        .expect("mapping retained a pending attachment after the route lease ended");
    }

    #[test]
    fn target_accepts_only_loopback_and_private_lan_addresses() {
        for valid in [
            ("127.0.0.1", 3000),
            ("10.0.1.5", 22),
            ("172.16.0.1", 8080),
            ("172.31.255.254", 5432),
            ("192.168.50.10", 80),
            ("::1", 8000),
            ("[fd12:3456::1]", 9000),
        ] {
            assert!(PortMappingTarget::new(valid.0, valid.1).is_ok(), "{valid:?}");
        }
        for invalid in [
            ("127.0.0.1", 0),
            ("8.8.8.8", 443),
            ("172.32.0.1", 80),
            ("100.64.0.1", 80),
            ("localhost", 3000),
            ("fe80::1%en0", 80),
            ("2001:4860:4860::8888", 443),
        ] {
            assert!(PortMappingTarget::new(invalid.0, invalid.1).is_err(), "{invalid:?}");
        }
    }

    #[test]
    fn control_wire_encoding_matches_swift_codable_enum() {
        let target = PortMappingTarget::new("127.0.0.1", 3000).unwrap();
        let nil_msg = PortMappingControl::Authorize { target: target.clone(), device_id: None }.to_message().unwrap();
        let parsed_json: Value = serde_json::from_slice(&nil_msg.payload).unwrap();
        assert_eq!(parsed_json, json!({ "authorize": { "_0": { "host": "127.0.0.1", "port": 3000 } } }));
        assert_eq!(PortMappingControl::from_message(&nil_msg).unwrap(), PortMappingControl::Authorize { target: target.clone(), device_id: None });

        let dev_id = Uuid::parse_str("550e8400-e29b-41d4-a716-446655440000").unwrap();
        let with_dev = PortMappingControl::Authorize { target, device_id: Some(dev_id) }.to_message().unwrap();
        let dev_json: Value = serde_json::from_slice(&with_dev.payload).unwrap();
        assert_eq!(dev_json["authorize"]["deviceID"], Value::String("550E8400-E29B-41D4-A716-446655440000".into()));
        assert_eq!(
            PortMappingControl::from_message(&with_dev).unwrap(),
            PortMappingControl::Authorize { target: PortMappingTarget::new("127.0.0.1", 3000).unwrap(), device_id: Some(dev_id) }
        );

        for ctrl in [
            PortMappingControl::Granted(dev_id),
            PortMappingControl::Attach(dev_id),
            PortMappingControl::Connected,
            PortMappingControl::ReceivedEof,
            PortMappingControl::Rejected(PortMappingRejection::Denied),
            PortMappingControl::Rejected(PortMappingRejection::Target),
        ] {
            let msg = ctrl.to_message().unwrap();
            assert_eq!(PortMappingControl::from_message(&msg).unwrap(), ctrl);
        }

        // Public IP inside JSON must also be rejected when decoding.
        let bad = br#"{"authorize":{"_0":{"host":"8.8.8.8","port":443}}}"#;
        assert!(PortMappingControl::from_json_bytes(bad).is_err());
    }
}
