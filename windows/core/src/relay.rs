//! Self-hosted relay service protocol v1 (`RelayTLSChannel`, `RelayDatagram` `QDR1`,
//! and `RelayPeerAgent` `QDP1` HKDF-SHA256 direct UDP hole punching) matching
//! `Sources/QuietDeskCore/Relay*.swift` and `docs/relay-protocol.md`.

use crate::error::{DeskError, Result};
use crate::outbound_proxy::{self, Scope};
use openssl::asn1::Asn1Time;
use openssl::hash::MessageDigest;
use openssl::memcmp;
use openssl::pkey::PKey;
use openssl::rand::rand_bytes;
use openssl::sha::sha256;
use openssl::sign::Signer;
use openssl::ssl::{Ssl, SslContext, SslContextBuilder, SslMethod, SslVerifyMode, SslVersion};
use openssl::x509::store::X509StoreBuilder;
use openssl::x509::verify::{X509VerifyFlags, X509VerifyParam, X509VerifyParamRef};
use openssl::x509::{X509, X509PurposeId, X509Ref, X509StoreContext};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::collections::{HashMap, HashSet, VecDeque};
use std::fmt;
use std::future::Future;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream, ReadBuf};
use tokio::net::{TcpListener, TcpSocket, TcpStream, UdpSocket, lookup_host};
use tokio::sync::{mpsc, oneshot, watch};
use tokio::task::JoinSet;
use tokio::time::Instant;
use tokio_openssl::SslStream;
use uuid::Uuid;

#[cfg(any(target_os = "android", test))]
mod android_trust;
#[cfg(target_os = "android")]
pub use android_trust::install_android_relay_system_anchors;
mod budget;
mod candidates;
mod mux;
#[cfg(windows)]
mod windows_trust;

pub const RELAY_VERSION: u8 = 1;
pub const MAX_RELAY_MESSAGE_BYTES: usize = 8_192;
pub const MAX_DATAGRAM_PAYLOAD: usize = 1_152;
pub const DATAGRAM_OVERHEAD: usize = 64;
pub const SHORT_DATAGRAM_OVERHEAD: usize = 39;
pub const MAX_LOCAL_CANDIDATES: usize = 4;
pub const MAX_PEER_CANDIDATES: usize = 8;
pub const MAX_CERT_BYTES: usize = 65_536;
pub const MAX_RELAY_TICKET_BYTES: usize = 1_024;

// MARK: - Minimal RFC 4648 Base64 for JSON byte fields

const B64_TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

pub fn base64_encode(input: &[u8]) -> String {
    if input.is_empty() {
        return String::new();
    }
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = u32::from(chunk[0]);
        let b1 = if chunk.len() > 1 { u32::from(chunk[1]) } else { 0 };
        let b2 = if chunk.len() > 2 { u32::from(chunk[2]) } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(B64_TABLE[((triple >> 18) & 0x3F) as usize] as char);
        out.push(B64_TABLE[((triple >> 12) & 0x3F) as usize] as char);
        if chunk.len() > 1 {
            out.push(B64_TABLE[((triple >> 6) & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(B64_TABLE[(triple & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

pub fn base64_decode(raw: &str) -> Option<Vec<u8>> {
    let filtered: Vec<u8> = raw.bytes().filter(|b| !b.is_ascii_whitespace()).collect();
    if filtered.is_empty() {
        return Some(Vec::new());
    }
    if !filtered.len().is_multiple_of(4) {
        return None;
    }
    fn val(b: u8) -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }
    let mut out = Vec::with_capacity((filtered.len() / 4) * 3);
    for (idx, quad) in filtered.as_chunks::<4>().0.iter().enumerate() {
        let last = idx + 1 == filtered.len() / 4;
        let pad = if quad[3] == b'=' {
            if !last {
                return None;
            }
            if quad[2] == b'=' { 2 } else { 1 }
        } else {
            if quad[2] == b'=' {
                return None;
            }
            0
        };
        let v0 = u32::from(val(quad[0])?);
        let v1 = u32::from(val(quad[1])?);
        let v2 = if pad >= 2 { 0 } else { u32::from(val(quad[2])?) };
        let v3 = if pad >= 1 { 0 } else { u32::from(val(quad[3])?) };
        let triple = (v0 << 18) | (v1 << 12) | (v2 << 6) | v3;
        out.push(((triple >> 16) & 0xFF) as u8);
        if pad < 2 {
            out.push(((triple >> 8) & 0xFF) as u8);
        }
        if pad < 1 {
            out.push((triple & 0xFF) as u8);
        }
    }
    Some(out)
}

mod opt_b64 {
    use super::*;
    pub fn serialize<S: Serializer>(val: &Option<Vec<u8>>, s: S) -> std::result::Result<S::Ok, S::Error> {
        match val {
            Some(bytes) => s.serialize_str(&base64_encode(bytes)),
            None => s.serialize_none(),
        }
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> std::result::Result<Option<Vec<u8>>, D::Error> {
        let opt = Option::<String>::deserialize(d)?;
        match opt {
            Some(text) => base64_decode(&text).map(Some).ok_or_else(|| serde::de::Error::custom("invalid base64")),
            None => Ok(None),
        }
    }
}

// MARK: - Endpoint, Certificate Pinning & Access Key

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RelayEndpoint {
    pub host: String,
    pub port: u16,
}

impl RelayEndpoint {
    pub fn parse(raw: &str) -> Result<Self> {
        let trimmed = raw.trim();
        let body = if let Some(rest) = trimmed.strip_prefix("tls://") {
            rest
        } else if trimmed.contains("://") {
            return Err(DeskError::invalid("中继地址协议必须为 tls://"));
        } else {
            trimmed
        };
        if body.is_empty() || body.chars().any(|c| matches!(c, '/' | '@' | '?' | '#' | '\\' | '%') || c.is_control()) {
            return Err(DeskError::invalid("中继地址应为 tls://IP或域名:端口，不包含路径或凭据"));
        }
        let (host_part, port) = if let Some(rest) = body.strip_prefix('[') {
            let Some((v6, after)) = rest.split_once(']') else {
                return Err(DeskError::invalid("中继 IPv6 地址缺少右括号"));
            };
            let port = if after.is_empty() {
                443
            } else if let Some(p_str) = after.strip_prefix(':') {
                p_str.parse::<u16>().map_err(|_| DeskError::invalid("中继端口无效"))?
            } else {
                return Err(DeskError::invalid("中继 IPv6 地址格式无效"));
            };
            if v6.parse::<Ipv6Addr>().is_err() {
                return Err(DeskError::invalid("中继 IPv6 地址无效"));
            }
            (v6.to_string(), port)
        } else if let Some((h, p_str)) = body.rsplit_once(':') {
            if h.contains(':') {
                return Err(DeskError::invalid("IPv6 中继地址请使用 [IPv6]:端口 格式"));
            }
            let port = p_str.parse::<u16>().map_err(|_| DeskError::invalid("中继端口无效"))?;
            (h.trim().to_string(), port)
        } else {
            (body.to_string(), 443)
        };
        if host_part.is_empty() || port == 0 {
            return Err(DeskError::invalid("中继主机或端口无效"));
        }
        Ok(Self { host: host_part, port })
    }

    pub fn address(&self) -> String {
        if self.host.contains(':') { format!("tls://[{}]:{}", self.host, self.port) } else { format!("tls://{}:{}", self.host, self.port) }
    }

    pub fn is_loopback(&self) -> bool {
        if self.host.eq_ignore_ascii_case("localhost") {
            return true;
        }
        self.host.parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback())
    }
}

pub fn parse_access_key(raw: &str) -> Result<[u8; 32]> {
    let clean: String = raw.chars().filter(|c| !c.is_whitespace() && *c != '-').collect();
    if clean.len() == 64 && clean.bytes().all(|b| b.is_ascii_hexdigit()) {
        let mut out = [0u8; 32];
        for (i, pair) in clean.as_bytes().as_chunks::<2>().0.iter().enumerate() {
            let s = std::str::from_utf8(pair).unwrap();
            out[i] = u8::from_str_radix(s, 16).map_err(|_| DeskError::invalid("中继接入密钥格式无效"))?;
        }
        return Ok(out);
    }
    if let Some(decoded) = base64_decode(raw.trim())
        && decoded.len() == 32
    {
        let mut out = [0u8; 32];
        out.copy_from_slice(&decoded);
        return Ok(out);
    }
    Err(DeskError::invalid("中继接入密钥必须为 64 位十六进制字符（256-bit）"))
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RelayNodeCertificate {
    der: Vec<u8>,
}

impl RelayNodeCertificate {
    pub fn from_bytes(data: &[u8]) -> Result<Self> {
        if data.is_empty() || data.len() > MAX_CERT_BYTES {
            return Err(DeskError::Pairing("中继节点证书长度无效".into()));
        }
        let der = if let Ok(text) = std::str::from_utf8(data)
            && text.contains("-----BEGIN")
        {
            let trimmed = text.trim();
            const START: &str = "-----BEGIN CERTIFICATE-----";
            const END: &str = "-----END CERTIFICATE-----";
            if !trimmed.starts_with(START) || !trimmed.ends_with(END) {
                return Err(DeskError::Pairing("中继节点 PEM 证书仅允许单张叶证书".into()));
            }
            let body: String = trimmed[START.len()..trimmed.len() - END.len()].chars().filter(|c| !c.is_whitespace()).collect();
            base64_decode(&body).ok_or_else(|| DeskError::Pairing("中继节点 PEM 证书 Base64 无效".into()))?
        } else {
            data.to_vec()
        };
        let cert = X509::from_der(&der).map_err(|_| DeskError::Pairing("无法解析中继节点 X.509 证书".into()))?;
        let reencoded = cert.to_der().map_err(|_| DeskError::Pairing("中继节点证书编码不一致".into()))?;
        if reencoded != der {
            return Err(DeskError::Pairing("中继节点证书 DER 非规范编码".into()));
        }
        Ok(Self { der })
    }

    pub fn from_base64_or_pem(text: &str) -> Result<Self> {
        let trimmed = text.trim();
        if trimmed.contains("-----BEGIN") {
            return Self::from_bytes(trimmed.as_bytes());
        }
        let bytes = base64_decode(trimmed).ok_or_else(|| DeskError::Pairing("中继证书 Base64 无效".into()))?;
        Self::from_bytes(&bytes)
    }

    pub fn der(&self) -> &[u8] {
        &self.der
    }

    pub fn fingerprint_sha256(&self) -> String {
        let digest = sha256(&self.der);
        digest.iter().map(|b| format!("{b:02X}")).collect::<Vec<_>>().join(":")
    }

    pub fn to_x509(&self) -> Result<X509> {
        X509::from_der(&self.der).map_err(|_| DeskError::Pairing("无法加载固定证书".into()))
    }

    pub fn validate_for(&self, endpoint: &RelayEndpoint) -> Result<()> {
        let cert = self.to_x509()?;
        validate_node_certificate(&cert, endpoint, false)
    }
}

fn set_relay_identity(param: &mut X509VerifyParamRef, endpoint: &RelayEndpoint) -> Result<()> {
    if let Ok(ip) = endpoint.host.parse::<IpAddr>() {
        param.set_ip(ip).map_err(|_| DeskError::Pairing("中继证书 IP 校验参数无效".into()))
    } else {
        param.set_host(&endpoint.host).map_err(|_| DeskError::Pairing("中继证书域名校验参数无效".into()))
    }
}

fn validate_node_certificate(cert: &X509Ref, endpoint: &RelayEndpoint, trust_leaf: bool) -> Result<()> {
    let now = Asn1Time::days_from_now(0).map_err(|_| DeskError::platform("无法读取当前系统时间"))?;
    if cert.not_before() > now || now > cert.not_after() {
        return Err(DeskError::Pairing("中继节点证书尚未生效或已过期".into()));
    }
    let mut store_builder = X509StoreBuilder::new().map_err(|e| DeskError::platform(format!("X509Store: {e}")))?;
    store_builder.add_cert(cert.to_owned()).map_err(|_| DeskError::Pairing("无法锚定中继节点证书".into()))?;
    let mut param = X509VerifyParam::new().map_err(|e| DeskError::platform(format!("VerifyParam: {e}")))?;
    set_relay_identity(&mut param, endpoint)?;
    if trust_leaf {
        param
            .set_flags(X509VerifyFlags::PARTIAL_CHAIN)
            .and_then(|()| param.set_purpose(X509PurposeId::SSL_SERVER))
            .map_err(|_| DeskError::Pairing("无法设置中继叶证书的校验用途".into()))?;
    }
    store_builder.set_param(&param).map_err(|_| DeskError::Pairing("无法应用中继证书校验参数".into()))?;
    let store = store_builder.build();
    let chain = openssl::stack::Stack::new().map_err(|e| DeskError::platform(format!("Stack: {e}")))?;
    let mut ctx = X509StoreContext::new().map_err(|e| DeskError::platform(format!("X509StoreContext: {e}")))?;
    let ok = ctx.init(&store, cert, &chain, |c| c.verify_cert()).map_err(|_| DeskError::Pairing("中继证书信任链校验异常".into()))?;
    if !ok {
        return Err(DeskError::Pairing("中继节点证书与目标 IP/域名不匹配或用途无效".into()));
    }
    Ok(())
}

// MARK: - Relay Protocol v1 Messages & Framing

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RelayPeerAssistMode {
    Automatic,
    On,
    Off,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RelayConnectionStrategy {
    Direct,
    Automatic,
    Relay,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum RelayCandidateKind {
    Host,
    Srflx,
    Prflx,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RelayCandidate {
    pub kind: RelayCandidateKind,
    pub address: String,
    pub port: u16,
}

impl RelayCandidate {
    pub fn canonical_ip(text: &str, allow_loopback: bool) -> Option<IpAddr> {
        if text.contains('%') || text.contains('/') {
            return None;
        }
        let ip: IpAddr = text.parse().ok()?;
        let normalized = match ip {
            IpAddr::V6(v6) => {
                if let Some(v4) = v6.to_ipv4_mapped() {
                    IpAddr::V4(v4)
                } else {
                    IpAddr::V6(v6)
                }
            }
            IpAddr::V4(v4) => IpAddr::V4(v4),
        };
        match normalized {
            IpAddr::V4(v4) => {
                if v4.is_unspecified() || v4.is_broadcast() || v4.is_multicast() || v4.is_link_local() || (!allow_loopback && v4.is_loopback()) {
                    return None;
                }
                Some(IpAddr::V4(v4))
            }
            IpAddr::V6(v6) => {
                let seg0 = v6.segments()[0];
                let is_unicast_ll = (seg0 & 0xffc0) == 0xfe80;
                if v6.is_unspecified() || v6.is_multicast() || is_unicast_ll || (!allow_loopback && v6.is_loopback()) {
                    return None;
                }
                Some(IpAddr::V6(v6))
            }
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RelayPeerPathState {
    Relay,
    Checking,
    Direct(RelayCandidateKind),
    RelayFaster,
    Unreachable,
}

impl RelayPeerPathState {
    pub fn label(self) -> &'static str {
        match self {
            Self::Relay => "relay",
            Self::Checking => "checking",
            Self::Direct(RelayCandidateKind::Host) => "directHost",
            Self::Direct(RelayCandidateKind::Srflx) => "directSrflx",
            Self::Direct(RelayCandidateKind::Prflx) => "directPrflx",
            Self::RelayFaster => "relayFaster",
            Self::Unreachable => "unreachable",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RelayOp {
    Register,
    Registered,
    Connect,
    Accept,
    Ready,
    Datagram,
    DatagramReady,
    Incoming,
    IncomingDatagram,
    DatagramClosed,
    Ping,
    Pong,
    Error,
    Info,
    NodeInfo,
    Assist,
    PeerCandidates,
    Mux,
    MuxReady,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct RelayMessage {
    pub version: u8,
    pub op: RelayOp,
    #[serde(rename = "accessKey", default, skip_serializing_if = "Option::is_none", with = "opt_b64")]
    pub access_key: Option<Vec<u8>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ticket: Option<String>,
    #[serde(rename = "deviceID", default, skip_serializing_if = "Option::is_none")]
    pub device_id: Option<String>,
    #[serde(rename = "ownerKey", default, skip_serializing_if = "Option::is_none", with = "opt_b64")]
    pub owner_key: Option<Vec<u8>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub registration: Option<String>,
    #[serde(rename = "circuitID", default, skip_serializing_if = "Option::is_none")]
    pub circuit_id: Option<String>,
    #[serde(rename = "datagramID", default, skip_serializing_if = "Option::is_none", with = "opt_b64")]
    pub datagram_id: Option<Vec<u8>>,
    #[serde(rename = "datagramKey", default, skip_serializing_if = "Option::is_none", with = "opt_b64")]
    pub datagram_key: Option<Vec<u8>>,
    #[serde(rename = "udpPort", default, skip_serializing_if = "Option::is_none")]
    pub udp_port: Option<u16>,
    #[serde(rename = "probeUDPPort", default, skip_serializing_if = "Option::is_none")]
    pub probe_udp_port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub assist: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub candidates: Option<Vec<RelayCandidate>>,
    #[serde(rename = "serverVersion", default, skip_serializing_if = "Option::is_none")]
    pub server_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capabilities: Option<Vec<String>>,
    #[serde(rename = "deviceOnline", default, skip_serializing_if = "Option::is_none")]
    pub device_online: Option<bool>,
    /// Multiplexed sessions: the node issues both; the client returns both to resume.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none", with = "opt_b64")]
    pub resume: Option<Vec<u8>>,
    /// A viewer's hint on `connect`, passed to the host with `incoming`: the circuit carries bulk traffic.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bulk: Option<bool>,
}

impl fmt::Debug for RelayMessage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RelayMessage").field("version", &self.version).field("op", &self.op).finish_non_exhaustive()
    }
}

impl RelayMessage {
    pub fn new(op: RelayOp) -> Self {
        Self {
            version: RELAY_VERSION,
            op,
            access_key: None,
            ticket: None,
            device_id: None,
            owner_key: None,
            registration: None,
            circuit_id: None,
            datagram_id: None,
            datagram_key: None,
            udp_port: None,
            probe_udp_port: None,
            error: None,
            assist: None,
            candidates: None,
            server_version: None,
            capabilities: None,
            device_online: None,
            session: None,
            resume: None,
            bulk: None,
        }
    }

    pub fn error_description(code: Option<&str>) -> String {
        match code.unwrap_or("protocol") {
            "unauthorized" => "中继接入凭据不正确；它与桌面配对码是两组独立凭据".into(),
            "offline" => "目标设备当前未连接此中继，或尚未开启共享".into(),
            "busy" => "目标设备标识正由另一个实例占用".into(),
            "owner_mismatch" => "中继上的设备登记凭据不匹配，拒绝接管".into(),
            "capacity" => "中继节点连接资源暂时已满".into(),
            "timeout" => "中继未在期限内接通目标设备".into(),
            "expired" => "中继会话绑定已失效，请重新连接".into(),
            "storage" => "中继节点状态存储异常".into(),
            "unsupported" => "中继协议版本或操作不受支持".into(),
            _ => "中继返回了无效协议响应".into(),
        }
    }
}

async fn write_relay_message<S: AsyncWrite + Unpin>(stream: &mut S, msg: &RelayMessage) -> Result<()> {
    if msg.ticket.as_ref().is_some_and(|ticket| !(1..=MAX_RELAY_TICKET_BYTES).contains(&ticket.len())) {
        return Err(DeskError::invalid("账号中继票据长度无效"));
    }
    let mut payload = serde_json::to_vec(msg).map_err(|_| DeskError::invalid("无法序列化中继消息"))?;
    if payload.is_empty() || payload.len() > MAX_RELAY_MESSAGE_BYTES {
        return Err(DeskError::invalid("中继控制消息超出大小限制"));
    }
    let mut frame = Vec::with_capacity(4 + payload.len());
    frame.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    frame.append(&mut payload);
    stream.write_all(&frame).await?;
    stream.flush().await?;
    Ok(())
}

async fn read_relay_message<S: AsyncRead + Unpin>(stream: &mut S, timeout_dur: Duration) -> Result<RelayMessage> {
    read_relay_message_into(stream, &mut Vec::new(), timeout_dur).await
}

/// Reads one message without taking a byte beyond it. A read abandoned midway resumes from `partial`,
/// which matters on a session stream, where a message's prefix and body may arrive a reconnect apart.
async fn read_relay_message_into<S: AsyncRead + Unpin>(stream: &mut S, partial: &mut Vec<u8>, timeout_dur: Duration) -> Result<RelayMessage> {
    let fut = async {
        loop {
            let wanted = match partial.first_chunk::<4>() {
                None => 4,
                Some(prefix) => {
                    let len = u32::from_be_bytes(*prefix) as usize;
                    if len == 0 || len > MAX_RELAY_MESSAGE_BYTES {
                        return Err(DeskError::invalid("中继响应长度无效"));
                    }
                    4 + len
                }
            };
            if wanted > 4 && partial.len() == wanted {
                break;
            }
            let mut chunk = [0u8; 1024];
            let room = (wanted - partial.len()).min(chunk.len());
            let count = stream.read(&mut chunk[..room]).await?;
            if count == 0 {
                return Err(std::io::Error::from(std::io::ErrorKind::UnexpectedEof).into());
            }
            partial.extend_from_slice(&chunk[..count]);
        }
        let body = std::mem::take(partial);
        let decoded: RelayMessage = serde_json::from_slice(&body[4..]).map_err(|_| DeskError::invalid("中继响应 JSON 无效"))?;
        if decoded.version != RELAY_VERSION {
            return Err(DeskError::invalid("中继协议版本不受支持"));
        }
        Ok(decoded)
    };
    match tokio::time::timeout(timeout_dur, fut).await {
        Ok(res) => res,
        Err(_) => Err(DeskError::Network("等待中继响应超时".into())),
    }
}

// MARK: - Service TLS Connection, Certificate Probe & Node Inspector

pub type RelayTicketProvider = Arc<dyn Fn(RelayOp) -> Pin<Box<dyn Future<Output = Result<String>> + Send>> + Send + Sync>;

#[derive(Clone)]
pub enum RelayCredential {
    AccessKey([u8; 32]),
    Ticket(RelayTicketProvider),
}

impl RelayCredential {
    /// Requests the current ticket once per new outer TLS connection, after authenticating the node.
    pub fn ticket<F, Task>(provider: F) -> Self
    where
        F: Fn() -> Task + Send + Sync + 'static,
        Task: Future<Output = Result<String>> + Send + 'static,
    {
        Self::Ticket(Arc::new(move |_| Box::pin(provider())))
    }

    pub fn viewer_ticket<F, Task>(provider: F) -> Self
    where
        F: Fn(Option<&'static str>) -> Task + Send + Sync + 'static,
        Task: Future<Output = Result<String>> + Send + 'static,
    {
        Self::Ticket(Arc::new(move |op| {
            Box::pin(provider(match op {
                RelayOp::Info => Some("info"),
                RelayOp::Mux => Some("mux"),
                RelayOp::Connect => Some("connect"),
                _ => None,
            }))
        }))
    }

    fn uses_ticket(&self) -> bool {
        matches!(self, Self::Ticket(_))
    }

    async fn open(
        &self,
        endpoint: &RelayEndpoint,
        trust: &RelayTrust,
        mut message: RelayMessage,
        reply_timeout: Duration,
    ) -> Result<(SslStream<TcpStream>, RelayMessage)> {
        let mut stream = connect_relay_tls(endpoint, trust).await?;
        self.authorize(&mut message).await?;
        write_relay_message(&mut stream, &message).await?;
        let response = read_relay_message(&mut stream, reply_timeout).await?;
        Ok((stream, response))
    }

    async fn authorize(&self, message: &mut RelayMessage) -> Result<()> {
        match self {
            Self::AccessKey(key) => message.access_key = Some(key.to_vec()),
            Self::Ticket(provider) => {
                let ticket = tokio::time::timeout(Duration::from_secs(10), provider(message.op))
                    .await
                    .map_err(|_| DeskError::Network("获取账号中继票据超时".into()))??;
                message.ticket = Some(ticket);
            }
        }
        Ok(())
    }

    /// Sends a request on the link's session when the node offers `mux1`, else on a connection of its own.
    async fn open_on(
        &self,
        link: &RelayLink,
        endpoint: &RelayEndpoint,
        trust: &RelayTrust,
        message: RelayMessage,
        reply_timeout: Duration,
    ) -> Result<(RelayStream, RelayMessage)> {
        if let Some(mut stream) = link.stream(self, endpoint, trust).await {
            let mut request = message.clone();
            let exchange = async {
                self.authorize(&mut request).await?;
                write_relay_message(&mut stream, &request).await?;
                read_relay_message(&mut stream, reply_timeout).await
            };
            match exchange.await {
                Ok(response) => return Ok((RelayStream::Mux(stream), response)),
                Err(DeskError::Network(_)) => {}
                Err(error) => return Err(error),
            }
        }
        let (stream, response) = self.open(endpoint, trust, message, reply_timeout).await?;
        if response.capabilities.as_deref().is_some_and(|caps| caps.iter().any(|cap| cap == "mux1")) {
            remember_mux_support(endpoint, trust);
        }
        Ok((RelayStream::Tls(stream), response))
    }

    fn require_capability(&self, reply: &RelayMessage) -> Result<()> {
        if self.uses_ticket() && !reply.capabilities.as_deref().is_some_and(|caps| caps.iter().any(|cap| cap == "ticket")) {
            return Err(DeskError::invalid("此中继节点不支持账号票据，请升级节点"));
        }
        Ok(())
    }

    fn rejection(&self, code: Option<&str>) -> DeskError {
        let message = if self.uses_ticket() && code == Some("unauthorized") {
            "中继节点不支持或未接受账号票据".to_string()
        } else {
            RelayMessage::error_description(code)
        };
        DeskError::Pairing(message)
    }
}

/// A request's connection to the node: its own TLS connection or a stream of a shared session.
enum RelayStream {
    Tls(SslStream<TcpStream>),
    Mux(DuplexStream),
}

impl AsyncRead for RelayStream {
    fn poll_read(self: Pin<&mut Self>, cx: &mut std::task::Context<'_>, buf: &mut ReadBuf<'_>) -> std::task::Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Tls(stream) => Pin::new(stream).poll_read(cx, buf),
            Self::Mux(stream) => Pin::new(stream).poll_read(cx, buf),
        }
    }
}

impl AsyncWrite for RelayStream {
    fn poll_write(self: Pin<&mut Self>, cx: &mut std::task::Context<'_>, buf: &[u8]) -> std::task::Poll<std::io::Result<usize>> {
        match self.get_mut() {
            Self::Tls(stream) => Pin::new(stream).poll_write(cx, buf),
            Self::Mux(stream) => Pin::new(stream).poll_write(cx, buf),
        }
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Tls(stream) => Pin::new(stream).poll_flush(cx),
            Self::Mux(stream) => Pin::new(stream).poll_flush(cx),
        }
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Tls(stream) => Pin::new(stream).poll_shutdown(cx),
            Self::Mux(stream) => Pin::new(stream).poll_shutdown(cx),
        }
    }
}

/// Nodes seen advertising `mux1`; a node that later refuses a session is forgotten.
static MUX_SUPPORT: Mutex<Vec<String>> = Mutex::new(Vec::new());

fn mux_support_key(endpoint: &RelayEndpoint, trust: &RelayTrust) -> String {
    let pin = match trust {
        RelayTrust::System => String::new(),
        RelayTrust::Fingerprint(digest) => digest.iter().map(|byte| format!("{byte:02x}")).collect(),
        RelayTrust::Certificate(certificate) => certificate.fingerprint_sha256(),
    };
    format!("{}:{}#{pin}", endpoint.host, endpoint.port)
}

fn remember_mux_support(endpoint: &RelayEndpoint, trust: &RelayTrust) {
    let key = mux_support_key(endpoint, trust);
    let mut known = MUX_SUPPORT.lock().unwrap();
    if !known.contains(&key) {
        if known.len() >= 32 {
            known.remove(0);
        }
        known.push(key);
    }
}

type RelaySession = Arc<tokio::sync::Mutex<Option<mux::MuxClient>>>;

/// The sessions one viewer bridge or host registration shares among its requests. Bulk circuits get a
/// session of their own so their loss recovery cannot stall signaling and control.
#[derive(Clone, Default)]
struct RelayLink {
    session: RelaySession,
    bulk: RelaySession,
}

impl RelayLink {
    /// The same link with requests placed on its bulk session.
    fn bulk(&self) -> Self {
        Self { session: self.bulk.clone(), bulk: self.bulk.clone() }
    }

    async fn stream(&self, credential: &RelayCredential, endpoint: &RelayEndpoint, trust: &RelayTrust) -> Option<DuplexStream> {
        let key = mux_support_key(endpoint, trust);
        if !MUX_SUPPORT.lock().unwrap().contains(&key) {
            return None;
        }
        let mut session = self.session.lock().await;
        if let Some(stream) = session.as_ref().and_then(mux::MuxClient::open) {
            return Some(stream);
        }
        *session = None;
        match mux::MuxClient::connect(endpoint, trust, credential).await {
            Ok(client) => {
                let stream = client.open();
                *session = Some(client);
                stream
            }
            Err(error) => {
                if !matches!(error, DeskError::Network(_)) {
                    MUX_SUPPORT.lock().unwrap().retain(|entry| *entry != key);
                }
                None
            }
        }
    }

    fn network_changed(&self) {
        for session in [&self.session, &self.bulk] {
            if let Ok(session) = session.try_lock()
                && let Some(client) = session.as_ref()
            {
                client.network_changed();
            }
        }
    }
}

#[derive(Clone)]
pub enum RelayTrust {
    System,
    Certificate(RelayNodeCertificate),
    Fingerprint([u8; 32]),
}

impl RelayTrust {
    /// The account server encodes a leaf SHA-256 digest as 64 hexadecimal digits.
    pub fn from_fingerprint(value: Option<&str>) -> Result<Self> {
        let Some(value) = value.filter(|value| !value.is_empty()) else { return Ok(Self::System) };
        let invalid = || DeskError::invalid("中继证书指纹必须是 64 位十六进制 SHA-256");
        if value.len() != 64 {
            return Err(invalid());
        }
        let mut digest = [0; 32];
        for (byte, pair) in digest.iter_mut().zip(value.as_bytes().as_chunks::<2>().0) {
            let high = char::from(pair[0]).to_digit(16).ok_or_else(invalid)?;
            let low = char::from(pair[1]).to_digit(16).ok_or_else(invalid)?;
            *byte = (high * 16 + low) as u8;
        }
        Ok(Self::Fingerprint(digest))
    }
}

impl From<Option<RelayNodeCertificate>> for RelayTrust {
    fn from(certificate: Option<RelayNodeCertificate>) -> Self {
        certificate.map_or(Self::System, Self::Certificate)
    }
}

fn relay_tls_builder() -> Result<SslContextBuilder> {
    let mut builder = SslContext::builder(SslMethod::tls_client()).map_err(|e| DeskError::platform(format!("Relay TLS: {e}")))?;
    builder.set_min_proto_version(Some(SslVersion::TLS1_2)).map_err(|e| DeskError::platform(format!("Relay TLS version: {e}")))?;
    builder.set_verify(SslVerifyMode::PEER);
    Ok(builder)
}

#[cfg(not(any(windows, target_os = "android")))]
fn system_relay_tls_context() -> Result<SslContext> {
    let mut builder = relay_tls_builder()?;
    builder.set_default_verify_paths().map_err(|_| DeskError::Pairing("无法加载系统根证书库".into()))?;
    Ok(builder.build())
}

#[cfg(windows)]
fn system_relay_tls_context() -> Result<SslContext> {
    let mut builder = relay_tls_builder()?;
    // CryptoAPI verifies the peer below while the stream is private.
    builder.set_verify(SslVerifyMode::NONE);
    Ok(builder.build())
}

#[cfg(target_os = "android")]
use android_trust::context as system_relay_tls_context;

fn relay_tls_context(endpoint: &RelayEndpoint, trust: &RelayTrust) -> Result<SslContext> {
    match trust {
        RelayTrust::Certificate(pinned) => {
            pinned.validate_for(endpoint)?;
            let mut builder = relay_tls_builder()?;
            let mut store = X509StoreBuilder::new().map_err(|e| DeskError::platform(format!("X509Store: {e}")))?;
            store.add_cert(pinned.to_x509()?).map_err(|_| DeskError::Pairing("无法配置中继固定证书".into()))?;
            builder.set_verify_cert_store(store.build()).map_err(|_| DeskError::Pairing("无法应用中继固定证书".into()))?;
            Ok(builder.build())
        }
        RelayTrust::System => system_relay_tls_context(),
        // The negotiated stream stays private until the presented leaf passes the pin and identity checks below.
        RelayTrust::Fingerprint(_) => {
            let mut builder = relay_tls_builder()?;
            builder.set_verify(SslVerifyMode::NONE);
            Ok(builder.build())
        }
    }
}

pub async fn connect_relay_tls(endpoint: &RelayEndpoint, trust: &RelayTrust) -> Result<SslStream<TcpStream>> {
    let context = relay_tls_context(endpoint, trust)?;
    let tcp = outbound_proxy::connect(Scope::Relay, &endpoint.host, endpoint.port, Duration::from_secs(10)).await?;
    tcp.set_nodelay(true)?;

    let mut ssl = Ssl::new(&context).map_err(|e| DeskError::platform(format!("Ssl::new: {e}")))?;
    if endpoint.host.parse::<IpAddr>().is_err() {
        ssl.set_hostname(&endpoint.host).map_err(|_| DeskError::Pairing("中继 SNI 设置失败".into()))?;
    }
    match trust {
        RelayTrust::Certificate(_) => set_relay_identity(ssl.param_mut(), endpoint)?,
        RelayTrust::System if !cfg!(windows) => set_relay_identity(ssl.param_mut(), endpoint)?,
        _ => {}
    }

    let mut stream = SslStream::new(ssl, tcp).map_err(|e| DeskError::platform(format!("SslStream: {e}")))?;
    let deadline = Instant::now() + Duration::from_secs(10);
    match tokio::time::timeout_at(deadline, Pin::new(&mut stream).connect()).await {
        Ok(Ok(())) => {}
        Ok(Err(_)) => {
            return Err(DeskError::Pairing("中继服务证书校验或 TLS 握手失败；请核对节点地址、有效期及已固定的节点证书".into()));
        }
        Err(_) => return Err(DeskError::Network("中继 TLS 握手超时".into())),
    }

    let peer_leaf = || stream.ssl().peer_certificate().ok_or_else(|| DeskError::Pairing("中继节点未提供证书".into()));
    let mismatch = || DeskError::Pairing("中继节点证书指纹与已固定证书不一致".into());
    match trust {
        RelayTrust::System => {
            #[cfg(windows)]
            windows_trust::verify(stream.ssl(), peer_leaf()?, endpoint, deadline).await?;
        }
        RelayTrust::Certificate(pinned) => {
            let leaf_der = peer_leaf()?.to_der().map_err(|_| DeskError::Pairing("无法读取中继节点证书".into()))?;
            if leaf_der.len() != pinned.der().len() || !memcmp::eq(&leaf_der, pinned.der()) {
                return Err(mismatch());
            }
        }
        RelayTrust::Fingerprint(expected) => {
            let leaf = peer_leaf()?;
            let digest = leaf.digest(MessageDigest::sha256()).map_err(|_| DeskError::Pairing("无法读取中继节点证书指纹".into()))?;
            if !memcmp::eq(digest.as_ref(), expected) {
                return Err(mismatch());
            }
            validate_node_certificate(&leaf, endpoint, true)?;
        }
    }

    Ok(stream)
}

/// Probes a candidate relay node's leaf certificate without sending any credentials.
pub async fn probe_relay_certificate(endpoint: &RelayEndpoint) -> Result<RelayNodeCertificate> {
    let mut builder = SslContext::builder(SslMethod::tls_client()).map_err(|e| DeskError::platform(format!("Probe TLS: {e}")))?;
    builder.set_min_proto_version(Some(SslVersion::TLS1_2)).map_err(|e| DeskError::platform(format!("Probe TLS version: {e}")))?;
    builder.set_verify(SslVerifyMode::NONE);
    let context = builder.build();

    let tcp = outbound_proxy::connect(Scope::Relay, &endpoint.host, endpoint.port, Duration::from_secs(8)).await?;
    tcp.set_nodelay(true)?;

    let mut ssl = Ssl::new(&context).map_err(|e| DeskError::platform(format!("Ssl::new: {e}")))?;
    if endpoint.host.parse::<IpAddr>().is_err() {
        let _ = ssl.set_hostname(&endpoint.host);
    }
    let mut stream = SslStream::new(ssl, tcp).map_err(|e| DeskError::platform(format!("SslStream: {e}")))?;
    tokio::time::timeout(Duration::from_secs(8), Pin::new(&mut stream).connect())
        .await
        .map_err(|_| DeskError::Network("中继证书探测超时".into()))?
        .map_err(|_| DeskError::Network("中继 TLS 握手失败".into()))?;

    let leaf = stream.ssl().peer_certificate().ok_or_else(|| DeskError::Pairing("中继节点未返回叶证书".into()))?;
    let der = leaf.to_der().map_err(|_| DeskError::Pairing("中继叶证书编码无效".into()))?;
    drop(stream);

    let cert = RelayNodeCertificate::from_bytes(&der)?;
    cert.validate_for(endpoint)?;
    Ok(cert)
}

#[derive(Clone, Debug)]
pub struct RelayNodeInspection {
    pub latency_ms: f64,
    pub server_version: Option<String>,
    pub capabilities: Vec<String>,
    pub device_online: Option<bool>,
}

pub async fn inspect_relay_node(
    endpoint: &RelayEndpoint,
    credential: &RelayCredential,
    trust: &RelayTrust,
    target_device_id: Option<Uuid>,
) -> Result<RelayNodeInspection> {
    let started = Instant::now();
    let mut req = RelayMessage::new(RelayOp::Info);
    req.device_id = if credential.uses_ticket() {
        target_device_id.map(|id| id.hyphenated().to_string())
    } else {
        Some(target_device_id.unwrap_or_else(Uuid::nil).hyphenated().to_string())
    };
    let (_, resp) = credential.open(endpoint, trust, req, Duration::from_secs(5)).await?;
    let latency_ms = started.elapsed().as_secs_f64() * 1000.0;
    match resp.op {
        RelayOp::NodeInfo => {
            credential.require_capability(&resp)?;
            if resp.capabilities.as_deref().is_some_and(|caps| caps.iter().any(|cap| cap == "mux1")) {
                remember_mux_support(endpoint, trust);
            }
            Ok(RelayNodeInspection {
                latency_ms,
                server_version: resp.server_version,
                capabilities: resp.capabilities.unwrap_or_default(),
                device_online: if target_device_id.is_some() { resp.device_online } else { None },
            })
        }
        RelayOp::Error if !credential.uses_ticket() && resp.error.as_deref() == Some("unsupported") => {
            Ok(RelayNodeInspection { latency_ms, server_version: None, capabilities: Vec::new(), device_online: None })
        }
        RelayOp::Error => Err(credential.rejection(resp.error.as_deref())),
        _ => Err(DeskError::invalid("中继节点返回了未知响应")),
    }
}

// MARK: - Replay Window, HMAC-SHA256, HKDF-SHA256 & QDR1 Datagrams

pub const REPLAY_WINDOW_SIZE: u64 = 512;

#[derive(Clone, Debug, Default)]
pub struct RelayReplayWindow {
    highest: u64,
    words: [u64; 8],
}

impl RelayReplayWindow {
    pub fn accept(&mut self, sequence: u64) -> bool {
        if sequence == 0 {
            return false;
        }
        if sequence > self.highest {
            let distance = sequence - self.highest;
            if distance >= REPLAY_WINDOW_SIZE {
                self.words = [1, 0, 0, 0, 0, 0, 0, 0];
            } else {
                let word_shift = (distance / 64) as usize;
                let bit_shift = (distance % 64) as u32;
                for i in (0..8).rev() {
                    if i < word_shift {
                        self.words[i] = 0;
                        continue;
                    }
                    let mut val = self.words[i - word_shift] << bit_shift;
                    if bit_shift > 0 && i > word_shift {
                        val |= self.words[i - word_shift - 1] >> (64 - bit_shift);
                    }
                    self.words[i] = val;
                }
                self.words[0] |= 1;
            }
            self.highest = sequence;
            return true;
        }
        let distance = self.highest - sequence;
        if distance >= REPLAY_WINDOW_SIZE {
            return false;
        }
        let word_idx = (distance / 64) as usize;
        let mask = 1u64 << (distance % 64);
        if (self.words[word_idx] & mask) != 0 {
            return false;
        }
        self.words[word_idx] |= mask;
        true
    }
}

pub fn hmac_sha256(key: &[u8], data: &[u8]) -> [u8; 32] {
    let pkey = PKey::hmac(key).expect("HMAC key");
    let mut signer = Signer::new(MessageDigest::sha256(), &pkey).expect("HMAC signer");
    signer.update(data).expect("HMAC update");
    let mut mac = [0u8; 32];
    let len = signer.sign(&mut mac).expect("HMAC sign");
    debug_assert_eq!(len, 32);
    mac
}

/// RFC 5869 HKDF-SHA256 producing 32 bytes (`L = 32`).
pub fn hkdf_sha256_32(ikm: &[u8], salt: &[u8], info: &[u8]) -> [u8; 32] {
    let effective_salt = if salt.is_empty() { &[0u8; 32][..] } else { salt };
    let prk = hmac_sha256(effective_salt, ikm);
    let mut expand_in = Vec::with_capacity(info.len() + 1);
    expand_in.extend_from_slice(info);
    expand_in.push(0x01);
    hmac_sha256(&prk, &expand_in)
}

/// Matches `MediaSession.peerAssistSecret(datagramKey:sessionID:)` in Swift.
pub fn peer_assist_secret(datagram_key: &[u8; 32], session_id: Uuid) -> [u8; 32] {
    let mut upper_buf = [0u8; 36];
    let salt_str = session_id.hyphenated().encode_upper(&mut upper_buf);
    hkdf_sha256_32(datagram_key, salt_str.as_bytes(), b"QuietDesk relay peer path v1")
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RelayDatagram {
    pub side: u8,
    pub downstream: bool,
    pub sequence: u64,
    pub id: [u8; 16],
    pub payload: Vec<u8>,
}

/// A lease's datagram key and whether the node declared `udp2`, the short form this side then sends.
#[derive(Clone, Copy)]
pub struct LeaseKey {
    pub key: [u8; 32],
    pub short: bool,
}

impl std::ops::Deref for LeaseKey {
    type Target = [u8; 32];
    fn deref(&self) -> &[u8; 32] {
        &self.key
    }
}

impl RelayDatagram {
    pub fn is_short(data: &[u8]) -> bool {
        data.len() >= SHORT_DATAGRAM_OVERHEAD && data[0] & 0xfc == 0xa0
    }

    /// Marker and flags, lease ID, 48-bit sequence, payload and a 16-byte tag.
    pub fn encode_for(&self, key: &LeaseKey) -> Result<Vec<u8>> {
        if !key.short || self.sequence >= 1 << 48 {
            return self.encode(key);
        }
        if self.side > 1 || self.sequence == 0 || self.payload.len() > MAX_DATAGRAM_PAYLOAD {
            return Err(DeskError::invalid("QDR1 数据报字段无效"));
        }
        let mut out = Vec::with_capacity(SHORT_DATAGRAM_OVERHEAD + self.payload.len());
        out.push(0xa0 | self.side << 1 | u8::from(self.downstream));
        out.extend_from_slice(&self.id);
        out.extend_from_slice(&self.sequence.to_be_bytes()[2..]);
        out.extend_from_slice(&self.payload);
        let tag = hmac_sha256(&key.key, &out);
        out.extend_from_slice(&tag[..16]);
        Ok(out)
    }

    fn decode_short(data: &[u8], key: &[u8; 32]) -> Result<Self> {
        if data.len() > SHORT_DATAGRAM_OVERHEAD + MAX_DATAGRAM_PAYLOAD {
            return Err(DeskError::invalid("QDR1 数据报长度或头部无效"));
        }
        let (body, tag) = data.split_at(data.len() - 16);
        if !memcmp::eq(&hmac_sha256(key, body)[..16], tag) {
            return Err(DeskError::Pairing("QDR1 数据报鉴权失败".into()));
        }
        let mut sequence = [0u8; 8];
        sequence[2..].copy_from_slice(&body[17..23]);
        let sequence = u64::from_be_bytes(sequence);
        if sequence == 0 {
            return Err(DeskError::invalid("QDR1 数据报序号无效"));
        }
        let mut id = [0u8; 16];
        id.copy_from_slice(&body[1..17]);
        Ok(Self { side: body[0] >> 1 & 1, downstream: body[0] & 1 == 1, sequence, id, payload: body[23..].to_vec() })
    }

    pub fn encode(&self, key: &[u8; 32]) -> Result<Vec<u8>> {
        if self.side > 1 || self.sequence == 0 || self.payload.len() > MAX_DATAGRAM_PAYLOAD {
            return Err(DeskError::invalid("QDR1 数据报字段无效"));
        }
        let mut out = Vec::with_capacity(DATAGRAM_OVERHEAD + self.payload.len());
        out.extend_from_slice(b"QDR1");
        out.push(self.side);
        out.push(u8::from(self.downstream));
        out.extend_from_slice(&self.sequence.to_be_bytes());
        out.extend_from_slice(&self.id);
        out.extend_from_slice(&(self.payload.len() as u16).to_be_bytes());
        out.extend_from_slice(&self.payload);
        let tag = hmac_sha256(key, &out);
        out.extend_from_slice(&tag);
        Ok(out)
    }

    pub fn decode(data: &[u8], key: &[u8; 32]) -> Result<Self> {
        if Self::is_short(data) {
            return Self::decode_short(data, key);
        }
        if data.len() < DATAGRAM_OVERHEAD || data.len() > DATAGRAM_OVERHEAD + MAX_DATAGRAM_PAYLOAD || &data[..4] != b"QDR1" || data[4] > 1 || data[5] > 1 {
            return Err(DeskError::invalid("QDR1 数据报长度或头部无效"));
        }
        let payload_len = u16::from_be_bytes([data[30], data[31]]) as usize;
        if payload_len != data.len() - DATAGRAM_OVERHEAD {
            return Err(DeskError::invalid("QDR1 数据报载荷长度不匹配"));
        }
        let body = &data[..data.len() - 32];
        let expected = hmac_sha256(key, body);
        if !memcmp::eq(&expected, &data[data.len() - 32..]) {
            return Err(DeskError::Pairing("QDR1 数据报鉴权失败".into()));
        }
        let sequence = u64::from_be_bytes(data[6..14].try_into().unwrap());
        if sequence == 0 {
            return Err(DeskError::invalid("QDR1 数据报序号无效"));
        }
        let mut id = [0u8; 16];
        id.copy_from_slice(&data[14..30]);
        Ok(Self { side: data[4], downstream: data[5] == 1, sequence, id, payload: data[32..data.len() - 32].to_vec() })
    }
}

// MARK: - QDP1 Direct Peer-to-Peer Hole Punching State Machine (`RelayPeerAgent`)

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
enum QdpKind {
    Data = 0,
    Check = 1,
    CheckAck = 2,
    Nominate = 3,
    NominateAck = 4,
    Release = 5,
    Attempt = 6,
}

impl QdpKind {
    fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::Data),
            1 => Some(Self::Check),
            2 => Some(Self::CheckAck),
            3 => Some(Self::Nominate),
            4 => Some(Self::NominateAck),
            5 => Some(Self::Release),
            6 => Some(Self::Attempt),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PeerAction {
    SendDirect(Vec<u8>, SocketAddr),
    SendViaRelay(Vec<u8>),
    StateChanged(RelayPeerPathState),
}

#[derive(Clone, Debug)]
struct RemoteEntry {
    addr: SocketAddr,
    kind: RelayCandidateKind,
    due_s: f64,
    sent: u32,
    rtt_s: Option<f64>,
    last_reply_s: f64,
}

#[derive(Clone, Copy, Debug)]
struct PendingProbe {
    target: Option<SocketAddr>,
    sent_s: f64,
    keepalive: bool,
}

#[derive(Clone, Copy, Debug)]
enum PeerPhase {
    Idle { next_s: Option<f64> },
    Checking { started_s: f64, first_ok_s: Option<f64> },
    Nominating { target: SocketAddr, kind: RelayCandidateKind, tx_id: u64, started_s: f64, next_send_s: f64 },
    Direct { since_s: f64 },
}

pub struct RelayPeerAgent {
    side: u8,
    mode: RelayPeerAssistMode,
    state: RelayPeerPathState,
    selected: Option<SocketAddr>,
    lease_id: [u8; 16],
    send_key: [u8; 32],
    recv_key: [u8; 32],
    allow_loopback: bool,
    phase: PeerPhase,
    remotes: Vec<RemoteEntry>,
    cursor: usize,
    pending: HashMap<u64, PendingProbe>,
    failures: usize,
    host_checks_until_s: f64,
    last_direct_recv_s: f64,
    last_direct_check_recv_s: f64,
    last_attempt_sent_s: f64,
    last_keepalive_s: f64,
    last_renominate_s: f64,
    candidates_changed_s: Option<f64>,
    direct_seq: u64,
    relay_seq: u64,
    direct_replay: RelayReplayWindow,
    relay_replay: RelayReplayWindow,
}

impl RelayPeerAgent {
    pub fn is_peer_packet(data: &[u8]) -> bool {
        data.starts_with(b"QDP1")
    }

    pub fn new(side: u8, lease_id: [u8; 16], secret: [u8; 32], mode: RelayPeerAssistMode, allow_loopback: bool) -> Result<Self> {
        if side > 1 {
            return Err(DeskError::invalid("QDP1 side 无效"));
        }
        let viewer_key = hkdf_sha256_32(&secret, &lease_id, b"QuietDesk peer path v1 viewer");
        let host_key = hkdf_sha256_32(&secret, &lease_id, b"QuietDesk peer path v1 host");
        let (send_key, recv_key) = if side == 0 { (viewer_key, host_key) } else { (host_key, viewer_key) };
        Ok(Self {
            side,
            mode,
            state: RelayPeerPathState::Relay,
            selected: None,
            lease_id,
            send_key,
            recv_key,
            allow_loopback,
            phase: PeerPhase::Idle { next_s: None },
            remotes: Vec::new(),
            cursor: 0,
            pending: HashMap::new(),
            failures: 0,
            host_checks_until_s: 0.0,
            last_direct_recv_s: 0.0,
            last_direct_check_recv_s: -1e9,
            last_attempt_sent_s: -1e9,
            last_keepalive_s: 0.0,
            last_renominate_s: 0.0,
            candidates_changed_s: None,
            direct_seq: 0,
            relay_seq: 0,
            direct_replay: RelayReplayWindow::default(),
            relay_replay: RelayReplayWindow::default(),
        })
    }

    pub fn state(&self) -> RelayPeerPathState {
        self.state
    }

    pub fn selected(&self) -> Option<SocketAddr> {
        self.selected
    }

    pub fn update_candidates(&mut self, candidates: &[RelayCandidate], now_s: f64) -> Vec<PeerAction> {
        let mut merged = candidates::signalled(candidates, now_s, self.allow_loopback);
        let signalled = !merged.is_empty();
        for learned in &self.remotes {
            if learned.kind == RelayCandidateKind::Prflx && !merged.iter().any(|r| r.addr == learned.addr) && merged.len() < candidates::MAX_REMOTES {
                merged.push(learned.clone());
            }
        }
        let mut same_set = merged.len() == self.remotes.len();
        for remote in &mut merged {
            if let Some(known) = self.remotes.iter().find(|old| old.addr == remote.addr) {
                *remote = RemoteEntry { kind: remote.kind, ..known.clone() };
            } else {
                same_set = false;
            }
        }
        if same_set {
            for remote in &mut self.remotes {
                if let Some(updated) = merged.iter().find(|r| r.addr == remote.addr) {
                    remote.kind = updated.kind;
                }
            }
            // A validated host challenge can arrive before the first signalling message.
            if signalled && self.side == 0 && self.mode != RelayPeerAssistMode::Off && matches!(self.phase, PeerPhase::Idle { next_s: None }) {
                return self.start_attempt(now_s);
            }
            return Vec::new();
        }
        if !self.remotes.is_empty() {
            self.candidates_changed_s = Some(now_s);
        }
        self.remotes = merged;
        self.cursor = 0;
        if self.mode == RelayPeerAssistMode::Off {
            return Vec::new();
        }
        if self.side == 1 {
            return self.begin_host_checks(now_s);
        }
        match self.phase {
            PeerPhase::Direct { .. } => return Vec::new(),
            PeerPhase::Checking { started_s, first_ok_s } if !self.remotes.is_empty() => {
                let retained = self.remotes.iter().any(|r| r.rtt_s.is_some());
                self.phase = PeerPhase::Checking { started_s, first_ok_s: first_ok_s.filter(|_| retained) };
                return Vec::new();
            }
            PeerPhase::Nominating { target, .. } if self.remotes.iter().any(|r| r.addr == target) => return Vec::new(),
            _ => {}
        }
        self.failures = 0;
        self.start_attempt(now_s)
    }

    pub fn network_changed(&mut self, now_s: f64) -> Vec<PeerAction> {
        self.failures = 0;
        if self.side == 0 && self.mode != RelayPeerAssistMode::Off && matches!(self.phase, PeerPhase::Idle { .. }) {
            self.phase = PeerPhase::Idle { next_s: Some(now_s + 0.5) };
        }
        Vec::new()
    }

    pub fn seal_data(&mut self, payload: &[u8]) -> Option<(Vec<u8>, SocketAddr)> {
        let target = self.selected?;
        if self.mode == RelayPeerAssistMode::Off {
            return None;
        }
        let pkt = self.seal(QdpKind::Data, payload, false)?;
        Some((pkt, target))
    }

    pub fn direct_send_failed(&mut self, now_s: f64) -> Vec<PeerAction> {
        if self.selected.is_none() {
            return Vec::new();
        }
        if self.side == 1 {
            self.selected = None;
            self.phase = PeerPhase::Idle { next_s: None };
            return self.set_state(RelayPeerPathState::Relay);
        }
        if let PeerPhase::Direct { since_s } = self.phase {
            return self.lost(now_s, since_s);
        }
        Vec::new()
    }

    pub fn receive(&mut self, packet: &[u8], source_addr: Option<SocketAddr>, now_s: f64) -> (Option<Vec<u8>>, Vec<PeerAction>) {
        let normalized_src = match source_addr {
            Some(sa) => {
                if Some(sa) == self.selected {
                    Some(sa)
                } else {
                    let ip_txt = match sa.ip() {
                        IpAddr::V6(v6) => v6.to_ipv4_mapped().map(IpAddr::V4).unwrap_or(IpAddr::V6(v6)).to_string(),
                        IpAddr::V4(v4) => v4.to_string(),
                    };
                    let Some(ip) = RelayCandidate::canonical_ip(&ip_txt, self.allow_loopback) else {
                        return (None, Vec::new());
                    };
                    if sa.port() == 0 {
                        return (None, Vec::new());
                    }
                    Some(SocketAddr::new(ip, sa.port()))
                }
            }
            None => None,
        };

        let Some((kind, payload)) = self.open(packet, normalized_src.is_none()) else {
            return (None, Vec::new());
        };
        if let Some(src) = normalized_src
            && Some(src) == self.selected
        {
            self.last_direct_recv_s = now_s;
        }

        match kind {
            QdpKind::Data => {
                if normalized_src.is_none() {
                    (None, Vec::new())
                } else {
                    (Some(payload), Vec::new())
                }
            }
            QdpKind::Check => {
                if self.mode == RelayPeerAssistMode::Off || payload.len() != 8 {
                    return (None, Vec::new());
                }
                if let Some(src) = normalized_src {
                    self.last_direct_check_recv_s = now_s;
                    if !self.verified(src) && !self.pending.values().any(|p| p.target == Some(src)) {
                        return (None, self.send_check(Some(src), now_s, false));
                    }
                }
                let Some(reply) = self.seal(QdpKind::CheckAck, &payload, normalized_src.is_none()) else {
                    return (None, Vec::new());
                };
                let act = match normalized_src {
                    Some(src) => PeerAction::SendDirect(reply, src),
                    None => PeerAction::SendViaRelay(reply),
                };
                (None, vec![act])
            }
            QdpKind::CheckAck => {
                if payload.len() != 8 {
                    return (None, Vec::new());
                }
                let tx_id = u64::from_be_bytes(payload.try_into().unwrap());
                let Some(entry) = self.pending.remove(&tx_id) else {
                    return (None, Vec::new());
                };
                let rtt = (now_s - entry.sent_s).max(0.0005);
                let Some(target) = entry.target else {
                    return (None, Vec::new());
                };
                if normalized_src.is_none() {
                    return (None, Vec::new());
                }
                self.last_direct_check_recv_s = now_s;
                if entry.keepalive {
                    if Some(target) == self.selected {
                        self.last_direct_recv_s = now_s;
                    }
                } else if let Some(idx) = self.index_for_verified(target, now_s) {
                    self.remotes[idx].rtt_s = Some(self.remotes[idx].rtt_s.map_or(rtt, |old| old.min(rtt)));
                    self.remotes[idx].last_reply_s = now_s;
                    if let PeerPhase::Checking { started_s, first_ok_s: None } = self.phase {
                        self.phase = PeerPhase::Checking { started_s, first_ok_s: Some(now_s) };
                    }
                }
                (None, Vec::new())
            }
            QdpKind::Nominate => {
                let Some(src) = normalized_src else { return (None, Vec::new()) };
                if self.side != 1 || self.mode == RelayPeerAssistMode::Off || payload.len() != 8 {
                    return (None, Vec::new());
                }
                if !self.verified(src) {
                    if !self.pending.values().any(|p| p.target == Some(src)) {
                        return (None, self.send_check(Some(src), now_s, false));
                    }
                    return (None, Vec::new());
                }
                let mut actions = Vec::new();
                if self.selected != Some(src) {
                    self.selected = Some(src);
                    self.phase = PeerPhase::Direct { since_s: now_s };
                    let kind = self.remotes.iter().find(|r| r.addr == src).map(|r| r.kind).unwrap_or(RelayCandidateKind::Prflx);
                    actions.extend(self.set_state(RelayPeerPathState::Direct(kind)));
                }
                self.last_direct_recv_s = now_s;
                if let Some(reply) = self.seal(QdpKind::NominateAck, &payload, false) {
                    actions.push(PeerAction::SendDirect(reply, src));
                }
                (None, actions)
            }
            QdpKind::NominateAck => {
                if self.side != 0 || normalized_src.is_none() || payload.len() != 8 {
                    return (None, Vec::new());
                }
                let rx_id = u64::from_be_bytes(payload.try_into().unwrap());
                if let PeerPhase::Nominating { target, kind, tx_id, .. } = self.phase
                    && rx_id == tx_id
                {
                    self.selected = Some(target);
                    self.phase = PeerPhase::Direct { since_s: now_s };
                    self.last_direct_recv_s = now_s;
                    self.last_keepalive_s = now_s;
                    self.last_renominate_s = now_s;
                    return (None, self.set_state(RelayPeerPathState::Direct(kind)));
                }
                (None, Vec::new())
            }
            QdpKind::Release => {
                if self.side == 1 {
                    self.pending.clear();
                    self.selected = None;
                    self.phase = PeerPhase::Idle { next_s: None };
                    self.host_checks_until_s = 0.0;
                    return (None, self.set_state(RelayPeerPathState::Relay));
                }
                if self.selected.is_some() {
                    return (None, self.fail(now_s));
                }
                (None, Vec::new())
            }
            QdpKind::Attempt => {
                if self.side != 1 || normalized_src.is_some() || self.mode == RelayPeerAssistMode::Off {
                    return (None, Vec::new());
                }
                (None, self.begin_host_checks(now_s))
            }
        }
    }

    pub fn tick(&mut self, now_s: f64) -> Vec<PeerAction> {
        self.pending.retain(|_, p| now_s - p.sent_s <= 1.0);
        if self.mode == RelayPeerAssistMode::Off {
            return Vec::new();
        }
        if self.side == 0 { self.viewer_tick(now_s) } else { self.host_tick(now_s) }
    }

    fn viewer_tick(&mut self, now_s: f64) -> Vec<PeerAction> {
        match self.phase {
            PeerPhase::Idle { next_s } => {
                if let Some(at) = next_s
                    && now_s >= at
                {
                    return self.start_attempt(now_s);
                }
                Vec::new()
            }
            PeerPhase::Checking { started_s, first_ok_s } => {
                let mut actions = self.due_check(now_s);
                if first_ok_s.is_none() && self.last_direct_check_recv_s < started_s && now_s - self.last_attempt_sent_s >= 0.5 && now_s - started_s < 4.0 {
                    self.last_attempt_sent_s = now_s;
                    if let Some(pkt) = self.seal(QdpKind::Attempt, &[], true) {
                        actions.push(PeerAction::SendViaRelay(pkt));
                    }
                }
                if let Some(first_ok) = first_ok_s
                    && let Some(best) =
                        self.remotes.iter().filter(|r| r.rtt_s.is_some()).min_by(|a, b| a.rtt_s.unwrap().partial_cmp(&b.rtt_s.unwrap()).unwrap())
                {
                    let settled = (now_s - first_ok >= 0.15) || self.remotes.iter().all(|r| r.rtt_s.is_some());
                    if settled {
                        let tx_id = self.next_tx_id();
                        let target = best.addr;
                        let kind = best.kind;
                        self.phase = PeerPhase::Nominating { target, kind, tx_id, started_s: now_s, next_send_s: now_s };
                        actions.extend(self.viewer_tick(now_s));
                        return actions;
                    }
                }
                if now_s - started_s >= 5.0 {
                    actions.extend(self.fail(now_s));
                }
                actions
            }
            PeerPhase::Nominating { target, kind, tx_id, started_s, next_send_s } => {
                if now_s - started_s >= 1.0 {
                    return self.fail(now_s);
                }
                if now_s < next_send_s {
                    return Vec::new();
                }
                self.phase = PeerPhase::Nominating { target, kind, tx_id, started_s, next_send_s: now_s + 0.1 };
                self.seal(QdpKind::Nominate, &tx_id.to_be_bytes(), false).map(|pkt| vec![PeerAction::SendDirect(pkt, target)]).unwrap_or_default()
            }
            PeerPhase::Direct { since_s } => {
                let Some(sel) = self.selected else {
                    return self.fail(now_s);
                };
                if now_s - self.last_direct_recv_s > 0.8 {
                    return self.lost(now_s, since_s);
                }
                let mut actions = Vec::new();
                if now_s - self.last_keepalive_s >= 0.25 {
                    self.last_keepalive_s = now_s;
                    actions.extend(self.send_check(Some(sel), now_s, true));
                }
                // A one-way outage can expire the host's selection while the viewer
                // still receives video. Checks alone never authorize the host to resume.
                if now_s - self.last_renominate_s >= 1.0 {
                    self.last_renominate_s = now_s;
                    let tx_id = self.next_tx_id();
                    if let Some(pkt) = self.seal(QdpKind::Nominate, &tx_id.to_be_bytes(), false) {
                        actions.push(PeerAction::SendDirect(pkt, sel));
                    }
                }
                actions
            }
        }
    }

    fn begin_host_checks(&mut self, now_s: f64) -> Vec<PeerAction> {
        if now_s >= self.host_checks_until_s {
            self.reschedule(now_s);
        }
        self.host_checks_until_s = now_s + 5.0;
        let mut actions = if self.selected.is_none() { self.set_state(RelayPeerPathState::Checking) } else { Vec::new() };
        actions.extend(self.host_tick(now_s));
        actions
    }

    fn host_tick(&mut self, now_s: f64) -> Vec<PeerAction> {
        let mut actions = Vec::new();
        if let Some(sel) = self.selected {
            if now_s - self.last_direct_recv_s > 0.8 {
                self.selected = None;
                self.phase = PeerPhase::Idle { next_s: None };
                actions.extend(self.set_state(RelayPeerPathState::Relay));
            } else if now_s - self.last_keepalive_s >= 0.25 {
                self.last_keepalive_s = now_s;
                actions.extend(self.send_check(Some(sel), now_s, true));
            }
        } else if now_s < self.host_checks_until_s {
            actions.extend(self.due_check(now_s));
        } else if self.state == RelayPeerPathState::Checking {
            actions.extend(self.set_state(RelayPeerPathState::Relay));
        }
        actions
    }

    fn start_attempt(&mut self, now_s: f64) -> Vec<PeerAction> {
        if self.remotes.is_empty() {
            self.phase = PeerPhase::Idle { next_s: None };
            return Vec::new();
        }
        self.reschedule(now_s);
        self.pending.clear();
        self.selected = None;
        self.phase = PeerPhase::Checking { started_s: now_s, first_ok_s: None };
        self.last_attempt_sent_s = now_s;
        let mut actions = self.seal(QdpKind::Attempt, &[], true).map(|pkt| vec![PeerAction::SendViaRelay(pkt)]).unwrap_or_default();
        actions.extend(self.set_state(RelayPeerPathState::Checking));
        actions.extend(self.viewer_tick(now_s));
        actions
    }

    fn fail(&mut self, now_s: f64) -> Vec<PeerAction> {
        self.selected = None;
        self.failures += 1;
        const RETRIES: [f64; 4] = [30.0, 60.0, 120.0, 300.0];
        let backoff = RETRIES[(self.failures - 1).min(RETRIES.len() - 1)];
        self.phase = PeerPhase::Idle { next_s: Some(now_s + backoff) };
        self.set_state(RelayPeerPathState::Unreachable)
    }

    fn lost(&mut self, now_s: f64, since_s: f64) -> Vec<PeerAction> {
        let mut actions = Vec::new();
        if let Some(pkt) = self.seal(QdpKind::Release, &[], true) {
            actions.push(PeerAction::SendViaRelay(pkt));
        }
        if let Some(sel) = self.selected
            && let Some(pkt) = self.seal(QdpKind::Release, &[], false)
        {
            actions.push(PeerAction::SendDirect(pkt, sel));
        }
        if now_s - since_s >= 300.0 {
            self.failures = 0;
        }
        if self.candidates_changed_s.take().is_some_and(|changed| now_s - changed < 10.0) {
            self.selected = None;
            self.phase = PeerPhase::Idle { next_s: Some(now_s + 1.0) };
            actions.extend(self.set_state(RelayPeerPathState::Unreachable));
            return actions;
        }
        actions.extend(self.fail(now_s));
        actions
    }

    fn reschedule(&mut self, now_s: f64) {
        for r in &mut self.remotes {
            r.due_s = now_s;
            r.sent = 0;
            r.rtt_s = None;
        }
        self.cursor = 0;
    }

    fn due_check(&mut self, now_s: f64) -> Vec<PeerAction> {
        if self.remotes.is_empty() {
            return Vec::new();
        }
        let interval = (0.05 * self.remotes.len() as f64).max(0.1);
        let limit = (5.0 / interval).ceil() as u32;
        for pass in 0..2 {
            for offset in 0..self.remotes.len() {
                let idx = (self.cursor + offset) % self.remotes.len();
                if (pass == 0) == self.remotes[idx].rtt_s.is_none() && self.remotes[idx].due_s <= now_s && self.remotes[idx].sent < limit {
                    let target = self.remotes[idx].addr;
                    self.remotes[idx].due_s = now_s + interval;
                    self.remotes[idx].sent += 1;
                    self.cursor = (idx + 1) % self.remotes.len();
                    return self.send_check(Some(target), now_s, false);
                }
            }
        }
        Vec::new()
    }

    fn send_check(&mut self, target: Option<SocketAddr>, now_s: f64, keepalive: bool) -> Vec<PeerAction> {
        let tx_id = self.next_tx_id();
        let Some(pkt) = self.seal(QdpKind::Check, &tx_id.to_be_bytes(), target.is_none()) else {
            return Vec::new();
        };
        if self.pending.len() >= 128
            && let Some((&oldest_id, _)) = self.pending.iter().min_by(|a, b| a.1.sent_s.partial_cmp(&b.1.sent_s).unwrap())
        {
            self.pending.remove(&oldest_id);
        }
        self.pending.insert(tx_id, PendingProbe { target, sent_s: now_s, keepalive });
        match target {
            Some(addr) => vec![PeerAction::SendDirect(pkt, addr)],
            None => vec![PeerAction::SendViaRelay(pkt)],
        }
    }

    fn verified(&self, addr: SocketAddr) -> bool {
        self.selected == Some(addr) || self.remotes.iter().any(|r| r.addr == addr && r.rtt_s.is_some())
    }

    fn index_for_verified(&mut self, addr: SocketAddr, now_s: f64) -> Option<usize> {
        if let Some(pos) = self.remotes.iter().position(|r| r.addr == addr) {
            return Some(pos);
        }
        if self.remotes.len() == candidates::MAX_REMOTES {
            let (oldest, _) = self
                .remotes
                .iter()
                .enumerate()
                .filter(|(_, r)| r.kind == RelayCandidateKind::Prflx && self.selected != Some(r.addr))
                .min_by(|(_, a), (_, b)| a.last_reply_s.total_cmp(&b.last_reply_s))?;
            self.remotes.remove(oldest);
        }
        self.remotes.push(RemoteEntry::new(addr, RelayCandidateKind::Prflx, now_s));
        Some(self.remotes.len() - 1)
    }

    fn set_state(&mut self, next: RelayPeerPathState) -> Vec<PeerAction> {
        if self.state == next {
            return Vec::new();
        }
        self.state = next;
        vec![PeerAction::StateChanged(next)]
    }

    fn next_tx_id(&self) -> u64 {
        loop {
            let mut bytes = [0u8; 8];
            let _ = rand_bytes(&mut bytes);
            let id = u64::from_be_bytes(bytes);
            if id != 0 && !self.pending.contains_key(&id) {
                return id;
            }
        }
    }

    fn seal(&mut self, kind: QdpKind, payload: &[u8], via_relay: bool) -> Option<Vec<u8>> {
        if payload.len() > MAX_DATAGRAM_PAYLOAD {
            return None;
        }
        let seq = if via_relay {
            self.relay_seq = self.relay_seq.checked_add(1)?;
            self.relay_seq
        } else {
            self.direct_seq = self.direct_seq.checked_add(1)?;
            self.direct_seq
        };
        let mut out = Vec::with_capacity(DATAGRAM_OVERHEAD + payload.len());
        out.extend_from_slice(b"QDP1");
        out.push(self.side);
        out.push((kind as u8) | if via_relay { 0x80 } else { 0 });
        out.extend_from_slice(&seq.to_be_bytes());
        out.extend_from_slice(&self.lease_id);
        out.extend_from_slice(&(payload.len() as u16).to_be_bytes());
        out.extend_from_slice(payload);
        let tag = hmac_sha256(&self.send_key, &out);
        out.extend_from_slice(&tag);
        Some(out)
    }

    fn open(&mut self, data: &[u8], via_relay: bool) -> Option<(QdpKind, Vec<u8>)> {
        if data.len() < DATAGRAM_OVERHEAD || data.len() > DATAGRAM_OVERHEAD + MAX_DATAGRAM_PAYLOAD || !Self::is_peer_packet(data) {
            return None;
        }
        let body = &data[..data.len() - 32];
        let expected = hmac_sha256(&self.recv_key, body);
        if !memcmp::eq(&expected, &data[data.len() - 32..]) {
            return None;
        }
        let sender = body[4];
        let flags = body[5];
        let seq = u64::from_be_bytes(body[6..14].try_into().ok()?);
        let lease = &body[14..30];
        let len = u16::from_be_bytes([body[30], body[31]]) as usize;
        if sender != 1 - self.side || lease != self.lease_id || len != body.len() - 32 || ((flags & 0x80) != 0) != via_relay {
            return None;
        }
        let kind = QdpKind::from_u8(flags & 0x7F)?;
        let fresh = if via_relay { self.relay_replay.accept(seq) } else { self.direct_replay.accept(seq) };
        if !fresh {
            return None;
        }
        Some((kind, body[32..].to_vec()))
    }
}

// MARK: - Loopback RelayViewerBridge (TCP tunnels + QDR1 UDP lease + QDP1 hole punching)

fn discover_local_host_candidates(local_udp_port: u16) -> Vec<RelayCandidate> {
    if local_udp_port == 0 {
        return Vec::new();
    }
    let mut out = Vec::new();
    for probe_target in ["192.0.2.1:80", "[2001:db8::1]:80"] {
        if let Ok(sock) = std::net::UdpSocket::bind(if probe_target.starts_with('[') { "[::]:0" } else { "0.0.0.0:0" })
            && sock.connect(probe_target).is_ok()
            && let Ok(local) = sock.local_addr()
            && let Some(ip) = RelayCandidate::canonical_ip(&local.ip().to_string(), false)
        {
            let cand = RelayCandidate { kind: RelayCandidateKind::Host, address: ip.to_string(), port: local_udp_port };
            if !out.contains(&cand) && out.len() < MAX_LOCAL_CANDIDATES {
                out.push(cand);
            }
        }
    }
    out
}

#[derive(Clone)]
pub struct RelayViewerConfig {
    pub endpoint: RelayEndpoint,
    pub credential: RelayCredential,
    pub device_id: Uuid,
    pub trust: RelayTrust,
    pub udp_enabled: bool,
    pub peer_assist: RelayPeerAssistMode,
    pub on_peer_path: Option<Arc<dyn Fn(RelayPeerPathState) + Send + Sync>>,
}

enum LeaseSignal {
    EnableAssist([u8; 32]),
    NetworkChanged,
}

type ViewerSetups = Mutex<HashMap<SocketAddr, oneshot::Sender<Result<()>>>>;

struct ViewerSetup<'a> {
    address: SocketAddr,
    pending: &'a ViewerSetups,
}

impl Drop for ViewerSetup<'_> {
    fn drop(&mut self) {
        self.pending.lock().unwrap().remove(&self.address);
    }
}

fn bound_loopback_tcp() -> Result<TcpSocket> {
    let socket = TcpSocket::new_v4()?;
    socket.bind(SocketAddr::from((Ipv4Addr::LOCALHOST, 0)))?;
    Ok(socket)
}

/// Nodes confirmed for tickets recently; each confirmation costs one TLS handshake before the bridge opens.
static TICKET_SUPPORT: Mutex<Vec<(String, std::time::Instant)>> = Mutex::new(Vec::new());
const TICKET_SUPPORT_TTL: Duration = Duration::from_secs(600);

fn ticket_support_key(endpoint: &RelayEndpoint, trust: &RelayTrust) -> Option<String> {
    let pin = match trust {
        RelayTrust::System => String::new(),
        RelayTrust::Fingerprint(digest) => digest.iter().map(|byte| format!("{byte:02x}")).collect(),
        RelayTrust::Certificate(_) => return None,
    };
    Some(format!("{}:{}#{pin}", endpoint.host, endpoint.port))
}

fn ticket_support_known(endpoint: &RelayEndpoint, trust: &RelayTrust) -> bool {
    let Some(key) = ticket_support_key(endpoint, trust) else { return false };
    let mut known = TICKET_SUPPORT.lock().unwrap();
    known.retain(|(_, confirmed)| confirmed.elapsed() < TICKET_SUPPORT_TTL);
    known.iter().any(|(entry, _)| *entry == key)
}

fn remember_ticket_support(endpoint: &RelayEndpoint, trust: &RelayTrust) {
    let Some(key) = ticket_support_key(endpoint, trust) else { return };
    let mut known = TICKET_SUPPORT.lock().unwrap();
    known.retain(|(entry, _)| *entry != key);
    if known.len() >= 32 {
        known.remove(0);
    }
    known.push((key, std::time::Instant::now()));
}

fn forget_ticket_support(endpoint: &RelayEndpoint, trust: &RelayTrust) {
    if let Some(key) = ticket_support_key(endpoint, trust) {
        TICKET_SUPPORT.lock().unwrap().retain(|(entry, _)| *entry != key);
    }
}

pub struct RelayViewerBridge {
    local_port: u16,
    signal_tx: mpsc::UnboundedSender<LeaseSignal>,
    stop_tx: watch::Sender<bool>,
    last_error: Arc<Mutex<Option<String>>>,
    setups: Arc<ViewerSetups>,
    budget: budget::RelayBudget,
    link: RelayLink,
}

impl RelayViewerBridge {
    pub async fn start(config: RelayViewerConfig) -> Result<Self> {
        Self::start_with_mux_hint(config, false).await
    }

    pub async fn start_with_mux_hint(mut config: RelayViewerConfig, mux_hint: bool) -> Result<Self> {
        let budget = budget::RelayBudget::observe(&mut config);
        let link = RelayLink::default();
        if config.credential.uses_ticket() && !ticket_support_known(&config.endpoint, &config.trust) {
            let prepared = if mux_hint { mux::MuxClient::negotiate(&config.endpoint, &config.trust, &config.credential, true).await? } else { None };
            if let Some(session) = prepared {
                remember_mux_support(&config.endpoint, &config.trust);
                *link.session.lock().await = Some(session);
            } else {
                inspect_relay_node(&config.endpoint, &config.credential, &config.trust, None).await?;
            }
            remember_ticket_support(&config.endpoint, &config.trust);
        } else if !config.credential.uses_ticket() && !MUX_SUPPORT.lock().unwrap().contains(&mux_support_key(&config.endpoint, &config.trust)) {
            // No reply an access-key viewer otherwise sees lists capabilities; this bridge's first circuits do not wait for the answer.
            let probe = config.clone();
            tokio::spawn(async move {
                let _ = inspect_relay_node(&probe.endpoint, &probe.credential, &probe.trust, None).await;
            });
        }
        let mut bound_pair = None;
        for _ in 0..4 {
            let tcp = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
            let port = tcp.local_addr()?.port();
            if !config.udp_enabled || outbound_proxy::required(Scope::Relay) {
                bound_pair = Some((tcp, None, port));
                break;
            }
            if let Ok(udp) = UdpSocket::bind((Ipv4Addr::LOCALHOST, port)).await {
                crate::datagram_transport::tune_media_socket((&udp).into());
                bound_pair = Some((tcp, Some(udp), port));
                break;
            }
        }
        let Some((tcp_listener, udp_socket, local_port)) = bound_pair else {
            return Err(DeskError::Network("无法绑定本机回环中继桥接端口".into()));
        };

        let (signal_tx, signal_rx) = mpsc::unbounded_channel();
        let (stop_tx, mut stop_rx) = watch::channel(false);
        let last_error = Arc::new(Mutex::new(None));
        let setups = Arc::new(ViewerSetups::default());
        let cfg_tcp = config.clone();
        let err_tcp = last_error.clone();
        let pending = setups.clone();
        let link_tcp = link.clone();
        tokio::spawn(async move {
            let mut forwarders = JoinSet::new();
            // The session dials control first; a circuit opened while one is live is video, bulk or a mapping.
            let mut light = None;
            loop {
                tokio::select! {
                    _ = stop_rx.changed() => {
                        if *stop_rx.borrow() { break; }
                    }
                    accepted = tcp_listener.accept() => {
                        let Ok((local_stream, address)) = accepted else { break };
                        let setup = pending.lock().unwrap().remove(&address);
                        let _ = local_stream.set_nodelay(true);
                        if forwarders.len() >= 16 {
                            if let Some(setup) = setup {
                                let _ = setup.send(Err(DeskError::Network("中继桥接连接过多".into())));
                            }
                            continue;
                        }
                        let c = cfg_tcp.clone();
                        let e = err_tcp.clone();
                        let link = link_tcp.clone();
                        let bulk = light.is_some();
                        let task = forwarders.spawn(async move {
                            forward_viewer_tcp(local_stream, &c, &link, bulk, setup, &e).await;
                        });
                        if !bulk {
                            light = Some(task.id());
                        }
                    }
                    Some(done) = forwarders.join_next_with_id(), if !forwarders.is_empty() => {
                        let id = match done {
                            Ok((id, ())) => id,
                            Err(error) => error.id(),
                        };
                        if light == Some(id) {
                            light = None;
                        }
                    }
                }
            }
            forwarders.abort_all();
        });

        if let Some(local_udp) = udp_socket {
            let mut stop_udp = stop_tx.subscribe();
            let err_udp = last_error.clone();
            let link_udp = link.clone();
            tokio::spawn(async move {
                // Cancellation must also interrupt DNS, ticket acquisition, signaling writes and backoff.
                tokio::select! {
                    biased;
                    _ = stop_udp.changed() => {}
                    _ = serve_viewer_udp(&local_udp, &config, &link_udp, signal_rx, &err_udp) => {
                        // Keep the loopback port reserved on a permanent rejection until this bridge closes.
                        let _ = stop_udp.changed().await;
                    }
                }
            });
        }

        Ok(Self { local_port, signal_tx, stop_tx, last_error, setups, budget, link })
    }

    /// The relay still carries TCP when only probes have gone direct.
    pub fn video_limit(&self, committed_udp: bool) -> Option<i64> {
        self.budget.limit(committed_udp)
    }

    pub fn local_port(&self) -> u16 {
        self.local_port
    }

    /// Opens a connection at the same loopback port and returns the upstream circuit's setup result.
    pub async fn connect_tcp(&self) -> Result<TcpStream> {
        let socket = bound_loopback_tcp()?;
        let address = socket.local_addr()?;
        let (reply, ready) = oneshot::channel();
        self.setups.lock().unwrap().insert(address, reply);
        let _setup = ViewerSetup { address, pending: &self.setups };
        let stopped = || DeskError::Network("中继桥接已关闭".into());
        let mut stop = self.stop_tx.subscribe();
        tokio::select! {
            _ = stop.wait_for(|stopped| *stopped) => Err(stopped()),
            result = async {
                let tcp = socket.connect(SocketAddr::from((Ipv4Addr::LOCALHOST, self.local_port))).await?;
                ready.await.map_err(|_| stopped())??;
                Ok(tcp)
            } => result,
        }
    }

    pub fn last_error(&self) -> Option<String> {
        self.last_error.lock().unwrap().clone()
    }

    pub fn enable_peer_assist(&self, secret: [u8; 32]) {
        let _ = self.signal_tx.send(LeaseSignal::EnableAssist(secret));
    }

    pub fn notify_network_changed(&self) {
        self.link.network_changed();
        let _ = self.signal_tx.send(LeaseSignal::NetworkChanged);
    }

    pub fn stop(&self) {
        let _ = self.stop_tx.send(true);
    }
}

impl Drop for RelayViewerBridge {
    fn drop(&mut self) {
        self.stop();
    }
}

impl RelayViewerConfig {
    fn request_error(&self, code: Option<&str>) -> DeskError {
        let message = RelayMessage::error_description(code);
        match code {
            Some("offline") => DeskError::RelayOffline(message),
            Some("capacity") => DeskError::RelayCapacity(message),
            Some("timeout" | "storage") => DeskError::Network(message),
            _ => {
                forget_ticket_support(&self.endpoint, &self.trust);
                self.credential.rejection(code)
            }
        }
    }
}

async fn open_viewer_tcp(cfg: &RelayViewerConfig, link: &RelayLink, bulk: bool) -> Result<RelayStream> {
    let mut req = RelayMessage::new(RelayOp::Connect);
    req.device_id = Some(cfg.device_id.hyphenated().to_string());
    req.bulk = bulk.then_some(true);
    let link = &if bulk { link.bulk() } else { link.clone() };
    let (remote, reply) = cfg.credential.open_on(link, &cfg.endpoint, &cfg.trust, req, Duration::from_secs(12)).await?;
    match reply.op {
        RelayOp::Ready => Ok(remote),
        RelayOp::Error => Err(cfg.request_error(reply.error.as_deref())),
        _ => Err(DeskError::invalid("中继连接握手返回意外状态")),
    }
}

async fn forward_viewer_tcp(
    mut local: TcpStream,
    cfg: &RelayViewerConfig,
    link: &RelayLink,
    bulk: bool,
    mut setup: Option<oneshot::Sender<Result<()>>>,
    last_error: &Mutex<Option<String>>,
) {
    let opening = open_viewer_tcp(cfg, link, bulk);
    let result = if let Some(waiter) = &mut setup {
        tokio::select! {
            _ = waiter.closed() => return,
            result = opening => result,
        }
    } else {
        opening.await
    };
    match result {
        Ok(mut remote) => {
            if setup.is_none_or(|reply| reply.send(Ok(())).is_ok()) {
                let _ = tokio::io::copy_bidirectional(&mut local, &mut remote).await;
            }
        }
        Err(err) => {
            *last_error.lock().unwrap() = Some(err.to_string());
            if let Some(setup) = setup {
                let _ = setup.send(Err(err));
            }
        }
    }
}

async fn resolve_relay_udp_addr(endpoint: &RelayEndpoint) -> Result<SocketAddr> {
    if let Ok(ip) = endpoint.host.parse::<IpAddr>() {
        return Ok(SocketAddr::new(ip, endpoint.port));
    }
    let mut addrs = lookup_host((endpoint.host.as_str(), endpoint.port)).await?;
    addrs.next().ok_or_else(|| DeskError::Network("无法解析中继节点 UDP 地址".into()))
}

// The authenticated desktop session outlives individual node leases. Never carry
// a lease key, endpoint, relay or peer sequence window across a lease boundary.
#[derive(Default)]
struct ViewerUdpState {
    assist_secret: Option<[u8; 32]>,
    received: bool,
}

async fn serve_viewer_udp(
    local_udp: &UdpSocket,
    cfg: &RelayViewerConfig,
    link: &RelayLink,
    mut signals: mpsc::UnboundedReceiver<LeaseSignal>,
    last_error: &Mutex<Option<String>>,
) {
    let mut state = ViewerUdpState::default();
    let mut backoff_ms = 250;
    loop {
        state.received = false;
        let Err(error) = run_viewer_udp_lease(local_udp, cfg, link, &mut signals, &mut state).await else { return };
        *last_error.lock().unwrap() = Some(error.to_string());
        if let Some(callback) = &cfg.on_peer_path {
            callback(RelayPeerPathState::Relay);
        }
        if !matches!(error, DeskError::Network(_) | DeskError::RelayOffline(_) | DeskError::RelayCapacity(_)) {
            return;
        }
        if state.received {
            backoff_ms = 250;
        }
        tokio::time::sleep(Duration::from_millis(backoff_ms)).await;
        backoff_ms = (backoff_ms * 2).min(8_000);
    }
}

async fn run_viewer_udp_lease(
    local_udp: &UdpSocket,
    cfg: &RelayViewerConfig,
    link: &RelayLink,
    signal_rx: &mut mpsc::UnboundedReceiver<LeaseSignal>,
    state: &mut ViewerUdpState,
) -> Result<()> {
    let mut local_buf = [0u8; 2048];
    // No allocation, reconnect or ticket refresh without a new local datagram.
    let (first_len, mut client_addr) = loop {
        tokio::select! {
            signal = signal_rx.recv() => match signal {
                Some(LeaseSignal::EnableAssist(secret)) => state.assist_secret = Some(secret),
                Some(LeaseSignal::NetworkChanged) => {}
                None => return Ok(()),
            },
            first = local_udp.recv_from(&mut local_buf) => {
                let (n, addr) = first?;
                if (1..=MAX_DATAGRAM_PAYLOAD).contains(&n) {
                    break (n, addr);
                }
            }
        }
    };
    if !cfg.udp_enabled || outbound_proxy::required(Scope::Relay) {
        return Ok(());
    }
    let relay_udp_addr = resolve_relay_udp_addr(&cfg.endpoint).await?;
    let bind_addr: SocketAddr = if relay_udp_addr.is_ipv6() { (Ipv6Addr::UNSPECIFIED, 0).into() } else { (Ipv4Addr::UNSPECIFIED, 0).into() };
    let net_udp = UdpSocket::bind(bind_addr).await?;
    crate::datagram_transport::tune_media_socket((&net_udp).into());
    let net_local_port = net_udp.local_addr().map(|a| a.port()).unwrap_or(0);

    let mut req = RelayMessage::new(RelayOp::Datagram);
    req.device_id = Some(cfg.device_id.hyphenated().to_string());
    if cfg.peer_assist != RelayPeerAssistMode::Off {
        req.assist = Some(true);
    }
    let (mut tls, ready) = cfg.credential.open_on(link, &cfg.endpoint, &cfg.trust, req, Duration::from_secs(10)).await?;
    if ready.op == RelayOp::Error {
        return Err(cfg.request_error(ready.error.as_deref()));
    }
    if ready.op != RelayOp::DatagramReady {
        return Err(DeskError::invalid("中继未返回 datagramReady"));
    }
    cfg.credential.require_capability(&ready)?;
    let Some(id_vec) = ready.datagram_id.filter(|v| v.len() == 16) else {
        return Err(DeskError::invalid("中继 datagramID 无效"));
    };
    let Some(key_vec) = ready.datagram_key.filter(|v| v.len() == 32) else {
        return Err(DeskError::invalid("中继 datagramKey 无效"));
    };
    let server_assist = ready.assist == Some(true);
    let mut lease_id = [0u8; 16];
    lease_id.copy_from_slice(&id_vec);
    let mut lease_key = [0u8; 32];
    lease_key.copy_from_slice(&key_vec);
    let lease_key = LeaseKey { key: lease_key, short: ready.capabilities.as_deref().is_some_and(|caps| caps.iter().any(|cap| cap == "udp2")) };

    let mut qdr_seq: u64 = 1;
    let mut qdr_replay = RelayReplayWindow::default();
    let started_at = Instant::now();
    let mut peer_agent: Option<RelayPeerAgent> = None;
    let mut cached_candidates: Vec<RelayCandidate> = Vec::new();
    let mut pending_relay_qdp: VecDeque<Vec<u8>> = VecDeque::new();
    let mut resume = state.assist_secret.map(LeaseSignal::EnableAssist);
    let first = RelayDatagram { side: 0, downstream: false, sequence: qdr_seq, id: lease_id, payload: local_buf[..first_len].to_vec() };
    net_udp.send_to(&first.encode_for(&lease_key)?, relay_udp_addr).await?;

    let mut heartbeat = tokio::time::interval(Duration::from_secs(15));
    heartbeat.tick().await;
    let mut peer_tick = tokio::time::interval(Duration::from_millis(50));
    let mut net_buf = [0u8; 2048];

    let mut partial = Vec::new();
    loop {
        tokio::select! {
            maybe_sig = async {
                if resume.is_some() { resume.take() } else { signal_rx.recv().await }
            } => {
                match maybe_sig {
                    Some(LeaseSignal::EnableAssist(secret)) => {
                        state.assist_secret = Some(secret);
                        if server_assist
                            && cfg.peer_assist != RelayPeerAssistMode::Off
                            && peer_agent.is_none()
                            && let Ok(mut agent) = RelayPeerAgent::new(
                                0,
                                lease_id,
                                secret,
                                cfg.peer_assist,
                                cfg.endpoint.is_loopback(),
                            )
                        {
                            let mut assist_msg = RelayMessage::new(RelayOp::Assist);
                            assist_msg.datagram_id = Some(lease_id.to_vec());
                            assist_msg.candidates = Some(discover_local_host_candidates(net_local_port));
                            write_relay_message(&mut tls, &assist_msg).await?;
                            if !cached_candidates.is_empty() {
                                let now_s = started_at.elapsed().as_secs_f64();
                                let actions = agent.update_candidates(&cached_candidates, now_s);
                                dispatch_peer_actions(
                                    actions,
                                    &net_udp,
                                    relay_udp_addr,
                                    &mut qdr_seq,
                                    &lease_id,
                                    &lease_key,
                                    cfg.on_peer_path.as_ref(),
                                )
                                .await;
                            }
                            let now_s = started_at.elapsed().as_secs_f64();
                            while let Some(pkt) = pending_relay_qdp.pop_front() {
                                let (_, actions) = agent.receive(&pkt, None, now_s);
                                dispatch_peer_actions(
                                    actions,
                                    &net_udp,
                                    relay_udp_addr,
                                    &mut qdr_seq,
                                    &lease_id,
                                    &lease_key,
                                    cfg.on_peer_path.as_ref(),
                                )
                                .await;
                            }
                            peer_agent = Some(agent);
                        }
                    }
                    Some(LeaseSignal::NetworkChanged) => {
                        if outbound_proxy::required(Scope::Relay) {
                            return Ok(());
                        }
                        if let Some(agent) = &mut peer_agent {
                            let now_s = started_at.elapsed().as_secs_f64();
                            let actions = agent.network_changed(now_s);
                            dispatch_peer_actions(
                                actions,
                                &net_udp,
                                relay_udp_addr,
                                &mut qdr_seq,
                                &lease_id,
                                &lease_key,
                                cfg.on_peer_path.as_ref(),
                            ).await;
                            let mut assist_msg = RelayMessage::new(RelayOp::Assist);
                            assist_msg.datagram_id = Some(lease_id.to_vec());
                            assist_msg.candidates = Some(discover_local_host_candidates(net_local_port));
                            write_relay_message(&mut tls, &assist_msg).await?;
                        }
                    }
                    None => break,
                }
            }
            local_pkt = local_udp.recv_from(&mut local_buf) => {
                let (n, src) = local_pkt?;
                let inner = &local_buf[..n];
                if inner.is_empty() || inner.len() > MAX_DATAGRAM_PAYLOAD {
                    continue;
                }
                client_addr = src;
                let mut sent_direct = false;
                if let Some(agent) = &mut peer_agent
                    && let Some((qdp_pkt, target)) = agent.seal_data(inner)
                {
                    if net_udp.send_to(&qdp_pkt, target).await.is_ok() {
                        sent_direct = true;
                    } else {
                        let now_s = started_at.elapsed().as_secs_f64();
                        let actions = agent.direct_send_failed(now_s);
                        dispatch_peer_actions(
                            actions,
                            &net_udp,
                            relay_udp_addr,
                            &mut qdr_seq,
                            &lease_id,
                            &lease_key,
                            cfg.on_peer_path.as_ref(),
                        ).await;
                    }
                }
                if !sent_direct {
                    qdr_seq += 1;
                    if let Ok(framed) = (RelayDatagram {
                        side: 0,
                        downstream: false,
                        sequence: qdr_seq,
                        id: lease_id,
                        payload: inner.to_vec(),
                    })
                    .encode_for(&lease_key)
                    {
                        let _ = net_udp.send_to(&framed, relay_udp_addr).await;
                    }
                }
            }
            net_pkt = net_udp.recv_from(&mut net_buf) => {
                let (n, src) = net_pkt?;
                let raw = &net_buf[..n];
                let now_s = started_at.elapsed().as_secs_f64();
                if raw.starts_with(b"QDR1") || RelayDatagram::is_short(raw) {
                    if let Ok(dgram) = RelayDatagram::decode(raw, &lease_key)
                        && dgram.side == 0
                        && dgram.downstream
                        && dgram.id == lease_id
                        && qdr_replay.accept(dgram.sequence)
                    {
                        if dgram.payload.is_empty() {
                            continue;
                        }
                        state.received = true;
                        if RelayPeerAgent::is_peer_packet(&dgram.payload) {
                            if let Some(agent) = &mut peer_agent {
                                let (_, actions) = agent.receive(&dgram.payload, None, now_s);
                                dispatch_peer_actions(
                                    actions,
                                    &net_udp,
                                    relay_udp_addr,
                                    &mut qdr_seq,
                                    &lease_id,
                                    &lease_key,
                                    cfg.on_peer_path.as_ref(),
                                ).await;
                            } else if pending_relay_qdp.len() < 16 {
                                pending_relay_qdp.push_back(dgram.payload);
                            }
                        } else {
                            let _ = local_udp.send_to(&dgram.payload, client_addr).await;
                        }
                    }
                } else if RelayPeerAgent::is_peer_packet(raw)
                    && let Some(agent) = &mut peer_agent
                {
                    let (maybe_inner, actions) = agent.receive(raw, Some(src), now_s);
                    dispatch_peer_actions(
                        actions,
                        &net_udp,
                        relay_udp_addr,
                        &mut qdr_seq,
                        &lease_id,
                        &lease_key,
                        cfg.on_peer_path.as_ref(),
                    ).await;
                    if let Some(inner) = maybe_inner {
                        let _ = local_udp.send_to(&inner, client_addr).await;
                    }
                }
            }
            ctrl_msg = read_relay_message_into(&mut tls, &mut partial, Duration::from_secs(60)) => {
                let msg = ctrl_msg?;
                match msg.op {
                    RelayOp::PeerCandidates => {
                        if msg.datagram_id.as_deref() == Some(&lease_id[..])
                            && let Some(cands) = msg.candidates
                        {
                            cached_candidates = cands;
                            if let Some(agent) = &mut peer_agent {
                                let now_s = started_at.elapsed().as_secs_f64();
                                let actions = agent.update_candidates(&cached_candidates, now_s);
                                dispatch_peer_actions(
                                    actions,
                                    &net_udp,
                                    relay_udp_addr,
                                    &mut qdr_seq,
                                    &lease_id,
                                    &lease_key,
                                    cfg.on_peer_path.as_ref(),
                                ).await;
                            }
                        }
                    }
                    RelayOp::DatagramClosed => return Err(DeskError::Network("中继 UDP 租约已关闭".into())),
                    RelayOp::Error => return Err(cfg.request_error(msg.error.as_deref())),
                    RelayOp::Ping => {
                        write_relay_message(&mut tls, &RelayMessage::new(RelayOp::Pong)).await?;
                    }
                    RelayOp::Pong => {}
                    _ => {}
                }
            }
            _ = heartbeat.tick() => {
                write_relay_message(&mut tls, &RelayMessage::new(RelayOp::Ping)).await?;
            }
            _ = peer_tick.tick(), if peer_agent.is_some() => {
                if let Some(agent) = &mut peer_agent {
                    let now_s = started_at.elapsed().as_secs_f64();
                    let actions = agent.tick(now_s);
                    dispatch_peer_actions(
                        actions,
                        &net_udp,
                        relay_udp_addr,
                        &mut qdr_seq,
                        &lease_id,
                        &lease_key,
                        cfg.on_peer_path.as_ref(),
                    ).await;
                }
            }
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn dispatch_peer_actions(
    actions: Vec<PeerAction>,
    net_udp: &UdpSocket,
    relay_udp_addr: SocketAddr,
    qdr_seq: &mut u64,
    lease_id: &[u8; 16],
    lease_key: &LeaseKey,
    on_peer_path: Option<&Arc<dyn Fn(RelayPeerPathState) + Send + Sync>>,
) {
    dispatch_peer_actions_for_side(0, actions, net_udp, relay_udp_addr, qdr_seq, lease_id, lease_key, on_peer_path).await;
}

#[allow(clippy::too_many_arguments)]
async fn dispatch_peer_actions_for_side(
    side: u8,
    actions: Vec<PeerAction>,
    net_udp: &UdpSocket,
    relay_udp_addr: SocketAddr,
    qdr_seq: &mut u64,
    lease_id: &[u8; 16],
    lease_key: &LeaseKey,
    on_peer_path: Option<&Arc<dyn Fn(RelayPeerPathState) + Send + Sync>>,
) {
    for action in actions {
        match action {
            PeerAction::SendDirect(pkt, addr) => {
                let _ = net_udp.send_to(&pkt, addr).await;
            }
            PeerAction::SendViaRelay(pkt) => {
                *qdr_seq += 1;
                if let Ok(framed) = (RelayDatagram { side, downstream: false, sequence: *qdr_seq, id: *lease_id, payload: pkt }).encode_for(lease_key) {
                    let _ = net_udp.send_to(&framed, relay_udp_addr).await;
                }
            }
            PeerAction::StateChanged(st) => {
                if let Some(cb) = on_peer_path {
                    cb(st);
                }
            }
        }
    }
}

// MARK: - Host-Side Self-Hosted Relay Registration (`RelayHostRegistration`)

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RelayHostStatus {
    Connecting,
    Online,
    Failed(String),
}

#[derive(Clone)]
pub struct RelayHostConfig {
    pub endpoint: RelayEndpoint,
    pub credential: RelayCredential,
    pub device_id: Uuid,
    pub owner_key: [u8; 32],
    pub local_port: u16,
    pub trust: RelayTrust,
    pub peer_assist: RelayPeerAssistMode,
    pub on_status: Option<Arc<dyn Fn(RelayHostStatus) + Send + Sync>>,
    pub on_peer_path: Option<Arc<dyn Fn(RelayPeerPathState) + Send + Sync>>,
}

enum HostControlSignal {
    EnableAssist([u8; 32]),
    SendAssist { lease_id: [u8; 16], candidates: Vec<RelayCandidate> },
    LeaseEnded([u8; 16]),
}

enum HostLeaseSignal {
    EnableAssist([u8; 32]),
    PeerCandidates(Vec<RelayCandidate>),
    Close,
}

pub struct RelayHostRegistration {
    device_id: Uuid,
    ctrl_tx: mpsc::UnboundedSender<HostControlSignal>,
    stop_tx: watch::Sender<bool>,
    status: Arc<Mutex<RelayHostStatus>>,
    local_endpoints: Arc<Mutex<HashSet<SocketAddr>>>,
}

impl RelayHostRegistration {
    pub fn start(config: RelayHostConfig) -> Self {
        let device_id = config.device_id;
        let (ctrl_tx, mut ctrl_rx) = mpsc::unbounded_channel();
        let (stop_tx, mut stop_rx) = watch::channel(false);
        let status = Arc::new(Mutex::new(RelayHostStatus::Connecting));
        let status_ref = status.clone();
        let ctrl_sender = ctrl_tx.clone();
        let local_endpoints = Arc::new(Mutex::new(HashSet::new()));
        let forward_endpoints = local_endpoints.clone();

        tokio::spawn(async move {
            let mut backoff_ms: u64 = 1_000;
            let mut latest_secret: Option<[u8; 32]> = None;
            let mut routes = HostRoutes::default();
            let link = RelayLink::default();
            let mut route = RouteWatch::new(&config.endpoint);
            loop {
                if *stop_rx.borrow() {
                    break;
                }
                report_host_status(&status_ref, config.on_status.as_ref(), RelayHostStatus::Connecting);
                let run_res = run_host_registration_once(
                    &config,
                    &link,
                    &ctrl_sender,
                    &mut ctrl_rx,
                    &mut stop_rx,
                    &mut latest_secret,
                    &status_ref,
                    &forward_endpoints,
                    &mut routes,
                    &mut route,
                )
                .await;
                if *stop_rx.borrow() {
                    break;
                }
                if routes.registered_at.take().is_some_and(|at| at.elapsed() >= Duration::from_secs(30)) {
                    backoff_ms = 1_000;
                }
                if let Err(err) = run_res {
                    report_host_status(&status_ref, config.on_status.as_ref(), RelayHostStatus::Failed(err.to_string()));
                    if config.credential.uses_ticket() && matches!(err, DeskError::Invalid(_)) {
                        break;
                    }
                }
                let retry = tokio::time::sleep(Duration::from_millis(backoff_ms));
                tokio::pin!(retry);
                loop {
                    let expiry = routes.retained_until;
                    tokio::select! {
                        _ = stop_rx.changed() => {
                            if *stop_rx.borrow() { break; }
                        }
                        _ = &mut retry => break,
                        // A new network is the moment to retry, not the end of the backoff.
                        _ = route.changed() => { backoff_ms = 500; break; }
                        _ = async { tokio::time::sleep_until(expiry.unwrap()).await }, if expiry.is_some() => routes.close(),
                    }
                }
                backoff_ms = (backoff_ms * 2).min(15_000);
            }
            routes.close();
        });

        Self { device_id, ctrl_tx, stop_tx, status, local_endpoints }
    }

    pub fn device_id(&self) -> Uuid {
        self.device_id
    }

    pub fn status(&self) -> RelayHostStatus {
        self.status.lock().unwrap().clone()
    }

    pub fn is_stopped(&self) -> bool {
        self.ctrl_tx.is_closed()
    }

    /// Checks the peer address of an accepted local TCP stream against this registration's live forwards.
    pub fn owns_local_endpoint(&self, address: SocketAddr) -> bool {
        self.local_endpoints.lock().unwrap().contains(&address)
    }

    pub fn enable_peer_assist(&self, secret: [u8; 32]) {
        let _ = self.ctrl_tx.send(HostControlSignal::EnableAssist(secret));
    }

    pub fn stop(&self) {
        let _ = self.stop_tx.send(true);
    }
}

impl Drop for RelayHostRegistration {
    fn drop(&mut self) {
        self.stop();
    }
}

fn report_host_status(slot: &Mutex<RelayHostStatus>, cb: Option<&Arc<dyn Fn(RelayHostStatus) + Send + Sync>>, next: RelayHostStatus) {
    let mut guard = slot.lock().unwrap();
    if *guard == next {
        return;
    }
    *guard = next.clone();
    drop(guard);
    if let Some(f) = cb {
        f(next);
    }
}

/// Forwards that may outlive one registration when the node advertises `retain`.
#[derive(Default)]
struct HostRoutes {
    tcp_circuits: JoinSet<()>,
    udp_leases: HashMap<[u8; 16], mpsc::UnboundedSender<HostLeaseSignal>>,
    retained_until: Option<tokio::time::Instant>,
    registered_at: Option<tokio::time::Instant>,
}

impl HostRoutes {
    fn close(&mut self) {
        self.retained_until = None;
        self.tcp_circuits.abort_all();
        for (_, tx) in self.udp_leases.drain() {
            let _ = tx.send(HostLeaseSignal::Close);
        }
    }
}

const RELAY_HOST_RETAIN_GRACE: Duration = Duration::from_secs(30);

/// Notices that the system now reaches the node from another local address, as after a move
/// between Wi-Fi and cellular. Connecting a UDP socket only asks for the route and sends nothing.
struct RouteWatch {
    host: String,
    port: u16,
    poll: tokio::time::Interval,
    /// The local IPv4 and IPv6 addresses last seen, since the connection may use either family.
    local: Option<[Option<IpAddr>; 2]>,
}

impl RouteWatch {
    fn new(endpoint: &RelayEndpoint) -> Self {
        let mut poll = tokio::time::interval(Duration::from_secs(2));
        poll.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        Self { host: endpoint.host.clone(), port: endpoint.port, poll, local: None }
    }

    async fn local_addresses(&self) -> [Option<IpAddr>; 2] {
        let probe = async {
            let mut local = [None; 2];
            // A name the proxy is to resolve must not reach the system resolver.
            let targets: Vec<SocketAddr> = match self.host.parse::<IpAddr>() {
                Ok(ip) => vec![(ip, self.port).into()],
                Err(_) if outbound_proxy::required(Scope::Relay) => Vec::new(),
                Err(_) => lookup_host((self.host.as_str(), self.port)).await.map(Iterator::collect).unwrap_or_default(),
            };
            for address in targets {
                let (family, bind): (usize, SocketAddr) =
                    if address.is_ipv4() { (0, (Ipv4Addr::UNSPECIFIED, 0).into()) } else { (1, (Ipv6Addr::UNSPECIFIED, 0).into()) };
                if local[family].is_some() {
                    continue;
                }
                let Ok(socket) = UdpSocket::bind(bind).await else { continue };
                if socket.connect(address).await.is_ok() {
                    local[family] = socket.local_addr().ok().map(|local| local.ip());
                }
            }
            local
        };
        tokio::time::timeout(Duration::from_secs(1), probe).await.unwrap_or_default()
    }

    /// Resolves when the local addresses that reach the node change and some route remains.
    async fn changed(&mut self) {
        loop {
            self.poll.tick().await;
            let now = self.local_addresses().await;
            if self.observe(now) {
                return;
            }
        }
    }

    fn observe(&mut self, now: [Option<IpAddr>; 2]) -> bool {
        let before = self.local.replace(now);
        // Losing one family while the other remains may have taken the connection with it.
        before.is_some_and(|before| before != now) && now.iter().any(Option::is_some)
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_host_registration_once(
    cfg: &RelayHostConfig,
    link: &RelayLink,
    ctrl_sender: &mpsc::UnboundedSender<HostControlSignal>,
    ctrl_rx: &mut mpsc::UnboundedReceiver<HostControlSignal>,
    stop_rx: &mut watch::Receiver<bool>,
    latest_secret: &mut Option<[u8; 32]>,
    status_slot: &Mutex<RelayHostStatus>,
    local_endpoints: &Arc<Mutex<HashSet<SocketAddr>>>,
    routes: &mut HostRoutes,
    route: &mut RouteWatch,
) -> Result<()> {
    let mut reg_msg = RelayMessage::new(RelayOp::Register);
    reg_msg.device_id = Some(cfg.device_id.hyphenated().to_string());
    reg_msg.owner_key = Some(cfg.owner_key.to_vec());
    if cfg.peer_assist != RelayPeerAssistMode::Off {
        reg_msg.assist = Some(true);
    }
    let (mut tls, reply) = tokio::select! {
        _ = stop_rx.changed() => return Ok(()),
        reply = cfg.credential.open_on(link, &cfg.endpoint, &cfg.trust, reg_msg, Duration::from_secs(12)) => reply?,
    };
    if reply.op == RelayOp::Error {
        return Err(cfg.credential.rejection(reply.error.as_deref()));
    }
    if reply.op != RelayOp::Registered {
        return Err(DeskError::invalid("中继注册响应无效"));
    }
    cfg.credential.require_capability(&reply)?;
    let retains = reply.capabilities.as_deref().is_some_and(|caps| caps.iter().any(|cap| cap == "retain"));
    let short_datagrams = reply.capabilities.as_deref().is_some_and(|caps| caps.iter().any(|cap| cap == "udp2"));
    let Some(registration) = reply.registration.filter(|s| s.len() == 64) else {
        return Err(DeskError::invalid("中继注册令牌无效"));
    };

    if *stop_rx.borrow() {
        return Ok(());
    }
    report_host_status(status_slot, cfg.on_status.as_ref(), RelayHostStatus::Online);

    // A node without `retain` already dropped whatever the previous registration carried.
    if !retains {
        routes.close();
    }
    routes.retained_until = None;
    routes.registered_at = Some(tokio::time::Instant::now());
    let HostRoutes { tcp_circuits, udp_leases, .. } = &mut *routes;
    let mut heartbeat = tokio::time::interval(Duration::from_secs(5));
    heartbeat.tick().await;
    let mut last_received = tokio::time::Instant::now();
    let mut partial = Vec::new();
    // A session watches its own transport and resumes it; only then does the stream end.
    let watched = matches!(tls, RelayStream::Tls(_));
    // After the route changes, the node must answer a ping by this time or the connection is redialed.
    let mut answer_by: Option<tokio::time::Instant> = None;

    let outcome: Result<()> = loop {
        tokio::select! {
            _ = stop_rx.changed() => {
                if *stop_rx.borrow() { break Ok(()); }
            }
            _ = route.changed() => {
                link.network_changed();
                if watched {
                    if let Err(e) = write_relay_message(&mut tls, &RelayMessage::new(RelayOp::Ping)).await {
                        break Err(e);
                    }
                    answer_by = Some(tokio::time::Instant::now() + Duration::from_secs(3));
                }
            }
            _ = async { tokio::time::sleep_until(answer_by.unwrap()).await }, if answer_by.is_some() => {
                break Err(DeskError::Network("中继登记连接无响应".into()));
            }
            Some(_) = tcp_circuits.join_next(), if !tcp_circuits.is_empty() => {}
            maybe_sig = ctrl_rx.recv() => {
                match maybe_sig {
                    Some(HostControlSignal::EnableAssist(secret)) => {
                        *latest_secret = Some(secret);
                        for tx in udp_leases.values() {
                            let _ = tx.send(HostLeaseSignal::EnableAssist(secret));
                        }
                    }
                    Some(HostControlSignal::SendAssist { lease_id, candidates }) => {
                        let mut assist_msg = RelayMessage::new(RelayOp::Assist);
                        assist_msg.datagram_id = Some(lease_id.to_vec());
                        assist_msg.candidates = Some(candidates);
                        let _ = write_relay_message(&mut tls, &assist_msg).await;
                    }
                    Some(HostControlSignal::LeaseEnded(id)) => {
                        udp_leases.remove(&id);
                    }
                    None => break Ok(()),
                }
            }
            _ = heartbeat.tick() => {
                if watched && last_received.elapsed() > Duration::from_secs(12) {
                    break Err(DeskError::Network("中继登记连接无响应".into()));
                }
                if let Err(e) = write_relay_message(&mut tls, &RelayMessage::new(RelayOp::Ping)).await {
                    break Err(e);
                }
            }
            incoming_msg = read_relay_message_into(&mut tls, &mut partial, Duration::from_secs(50)) => {
                let msg = match incoming_msg {
                    Ok(m) => m,
                    Err(e) => break Err(e),
                };
                last_received = tokio::time::Instant::now();
                answer_by = None;
                match msg.op {
                    RelayOp::Pong => {}
                    RelayOp::Ping => {
                        let _ = write_relay_message(&mut tls, &RelayMessage::new(RelayOp::Pong)).await;
                    }
                    RelayOp::Incoming => {
                        if let Some(circuit_id) = msg.circuit_id.filter(|s| s.len() == 64)
                            && tcp_circuits.len() < 16
                        {
                            let c = cfg.clone();
                            let reg_tok = registration.clone();
                            let local_endpoints = local_endpoints.clone();
                            let link = if msg.bulk == Some(true) { link.bulk() } else { link.clone() };
                            tcp_circuits.spawn(async move {
                                let _ = forward_host_tcp(c, &link, reg_tok, circuit_id, &local_endpoints).await;
                            });
                        }
                    }
                    RelayOp::IncomingDatagram if !outbound_proxy::required(Scope::Relay) => {
                        if let (Some(id_vec), Some(key_vec), Some(_udp_port)) = (
                            msg.datagram_id.filter(|v| v.len() == 16),
                            msg.datagram_key.filter(|v| v.len() == 32),
                            msg.udp_port.filter(|p| (1..=65_535).contains(p)),
                        ) && udp_leases.len() < 4
                        {
                            let mut lease_id = [0u8; 16];
                            lease_id.copy_from_slice(&id_vec);
                            if let std::collections::hash_map::Entry::Vacant(e) = udp_leases.entry(lease_id) {
                                let mut lease_key = [0u8; 32];
                                lease_key.copy_from_slice(&key_vec);
                                let lease_key = LeaseKey { key: lease_key, short: short_datagrams };
                                let server_assist = msg.assist == Some(true);
                                let (lease_tx, lease_rx) = mpsc::unbounded_channel();
                                if let Some(sec) = *latest_secret {
                                    let _ = lease_tx.send(HostLeaseSignal::EnableAssist(sec));
                                }
                                e.insert(lease_tx);
                                let c = cfg.clone();
                                let back_tx = ctrl_sender.clone();
                                let stop_sub = stop_rx.clone();
                                tokio::spawn(async move {
                                    let _ = run_host_udp_lease(c, lease_id, lease_key, server_assist, lease_rx, back_tx.clone(), stop_sub).await;
                                    let _ = back_tx.send(HostControlSignal::LeaseEnded(lease_id));
                                });
                            }
                        }
                    }
                    RelayOp::PeerCandidates => {
                        if let (Some(id_vec), Some(cands)) = (msg.datagram_id.filter(|v| v.len() == 16), msg.candidates) {
                            let mut lease_id = [0u8; 16];
                            lease_id.copy_from_slice(&id_vec);
                            if let Some(tx) = udp_leases.get(&lease_id) {
                                let _ = tx.send(HostLeaseSignal::PeerCandidates(cands));
                            }
                        }
                    }
                    RelayOp::DatagramClosed => {
                        if let Some(id_vec) = msg.datagram_id.filter(|v| v.len() == 16) {
                            let mut lease_id = [0u8; 16];
                            lease_id.copy_from_slice(&id_vec);
                            if let Some(tx) = udp_leases.remove(&lease_id) {
                                let _ = tx.send(HostLeaseSignal::Close);
                            }
                        }
                    }
                    RelayOp::Error => {
                        break Err(cfg.credential.rejection(msg.error.as_deref()));
                    }
                    _ => {}
                }
            }
        }
    };

    let transient = matches!(outcome, Err(DeskError::Network(_)));
    if retains && transient && !*stop_rx.borrow() && !(routes.tcp_circuits.is_empty() && routes.udp_leases.is_empty()) {
        routes.retained_until = Some(tokio::time::Instant::now() + RELAY_HOST_RETAIN_GRACE);
    } else {
        routes.close();
    }
    outcome
}

struct LocalCircuit<'a> {
    address: SocketAddr,
    endpoints: &'a Mutex<HashSet<SocketAddr>>,
}

impl Drop for LocalCircuit<'_> {
    fn drop(&mut self) {
        self.endpoints.lock().unwrap().remove(&self.address);
    }
}

async fn forward_host_tcp(
    cfg: RelayHostConfig,
    link: &RelayLink,
    registration: String,
    circuit_id: String,
    local_endpoints: &Mutex<HashSet<SocketAddr>>,
) -> Result<()> {
    let mut accept = RelayMessage::new(RelayOp::Accept);
    accept.device_id = Some(cfg.device_id.hyphenated().to_string());
    accept.registration = Some(registration);
    accept.circuit_id = Some(circuit_id);
    let (mut remote, reply) = cfg.credential.open_on(link, &cfg.endpoint, &cfg.trust, accept, Duration::from_secs(12)).await?;
    if reply.op != RelayOp::Ready {
        if cfg.credential.uses_ticket() && reply.op == RelayOp::Error {
            return Err(cfg.credential.rejection(reply.error.as_deref()));
        }
        return Err(DeskError::Network("中继电路握手未就绪".into()));
    }
    let socket = bound_loopback_tcp()?;
    let address = socket.local_addr()?;
    local_endpoints.lock().unwrap().insert(address);
    let _circuit = LocalCircuit { address, endpoints: local_endpoints };
    let mut local = socket.connect(SocketAddr::from((Ipv4Addr::LOCALHOST, cfg.local_port))).await?;
    let _ = local.set_nodelay(true);
    let _ = tokio::io::copy_bidirectional(&mut local, &mut remote).await;
    Ok(())
}

async fn run_host_udp_lease(
    cfg: RelayHostConfig,
    lease_id: [u8; 16],
    lease_key: LeaseKey,
    server_assist: bool,
    mut lease_rx: mpsc::UnboundedReceiver<HostLeaseSignal>,
    ctrl_tx: mpsc::UnboundedSender<HostControlSignal>,
    mut stop_rx: watch::Receiver<bool>,
) -> Result<()> {
    let relay_udp_addr = resolve_relay_udp_addr(&cfg.endpoint).await?;
    let bind_addr: SocketAddr = if relay_udp_addr.is_ipv6() { (Ipv6Addr::UNSPECIFIED, 0).into() } else { (Ipv4Addr::UNSPECIFIED, 0).into() };
    let net_udp = UdpSocket::bind(bind_addr).await?;
    crate::datagram_transport::tune_media_socket((&net_udp).into());
    let net_local_port = net_udp.local_addr().map(|a| a.port()).unwrap_or(0);

    let local_udp = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    crate::datagram_transport::tune_media_socket((&local_udp).into());
    local_udp.connect((Ipv4Addr::LOCALHOST, cfg.local_port)).await?;

    let mut qdr_seq: u64 = 0;
    let mut qdr_replay = RelayReplayWindow::default();
    let started_at = Instant::now();
    let mut peer_agent: Option<RelayPeerAgent> = None;
    let mut cached_candidates: Vec<RelayCandidate> = Vec::new();
    let mut pending_relay_qdp: VecDeque<Vec<u8>> = VecDeque::new();

    // The node waits only six seconds for the host binding. Legacy nodes do not
    // acknowledge empty packets, so bound retries even when the viewer stays idle.
    let mut binding_retries = [150, 400, 800].into_iter();
    let mut announce_at = started_at;
    let mut registered = false;
    let mut peer_tick = tokio::time::interval(Duration::from_millis(50));
    let mut local_buf = [0u8; 2048];
    let mut net_buf = [0u8; 2048];

    loop {
        tokio::select! {
            _ = stop_rx.changed() => {
                if *stop_rx.borrow() { break; }
            }
            maybe_sig = lease_rx.recv() => {
                match maybe_sig {
                    Some(HostLeaseSignal::EnableAssist(secret)) => {
                        if server_assist
                            && cfg.peer_assist != RelayPeerAssistMode::Off
                            && peer_agent.is_none()
                            && let Ok(mut agent) = RelayPeerAgent::new(
                                1,
                                lease_id,
                                secret,
                                cfg.peer_assist,
                                cfg.endpoint.is_loopback(),
                            )
                        {
                            let _ = ctrl_tx.send(HostControlSignal::SendAssist {
                                lease_id,
                                candidates: discover_local_host_candidates(net_local_port),
                            });
                            if !cached_candidates.is_empty() {
                                let now_s = started_at.elapsed().as_secs_f64();
                                let actions = agent.update_candidates(&cached_candidates, now_s);
                                dispatch_peer_actions_for_side(
                                    1,
                                    actions,
                                    &net_udp,
                                    relay_udp_addr,
                                    &mut qdr_seq,
                                    &lease_id,
                                    &lease_key,
                                    cfg.on_peer_path.as_ref(),
                                ).await;
                            }
                            let now_s = started_at.elapsed().as_secs_f64();
                            while let Some(pkt) = pending_relay_qdp.pop_front() {
                                let (_, actions) = agent.receive(&pkt, None, now_s);
                                dispatch_peer_actions_for_side(
                                    1,
                                    actions,
                                    &net_udp,
                                    relay_udp_addr,
                                    &mut qdr_seq,
                                    &lease_id,
                                    &lease_key,
                                    cfg.on_peer_path.as_ref(),
                                ).await;
                            }
                            peer_agent = Some(agent);
                        }
                    }
                    Some(HostLeaseSignal::PeerCandidates(cands)) => {
                        cached_candidates = cands;
                        if let Some(agent) = &mut peer_agent {
                            let now_s = started_at.elapsed().as_secs_f64();
                            let actions = agent.update_candidates(&cached_candidates, now_s);
                            dispatch_peer_actions_for_side(
                                1,
                                actions,
                                &net_udp,
                                relay_udp_addr,
                                &mut qdr_seq,
                                &lease_id,
                                &lease_key,
                                cfg.on_peer_path.as_ref(),
                            ).await;
                        }
                    }
                    Some(HostLeaseSignal::Close) | None => break,
                }
            }
            local_pkt = local_udp.recv(&mut local_buf) => {
                let Ok(n) = local_pkt else { break };
                let inner = &local_buf[..n];
                if inner.is_empty() || inner.len() > MAX_DATAGRAM_PAYLOAD {
                    continue;
                }
                let mut sent_direct = false;
                if let Some(agent) = &mut peer_agent
                    && let Some((qdp_pkt, target)) = agent.seal_data(inner)
                {
                    if net_udp.send_to(&qdp_pkt, target).await.is_ok() {
                        sent_direct = true;
                    } else {
                        let now_s = started_at.elapsed().as_secs_f64();
                        let actions = agent.direct_send_failed(now_s);
                        dispatch_peer_actions_for_side(
                            1,
                            actions,
                            &net_udp,
                            relay_udp_addr,
                            &mut qdr_seq,
                            &lease_id,
                            &lease_key,
                            cfg.on_peer_path.as_ref(),
                        ).await;
                    }
                }
                if !sent_direct {
                    qdr_seq += 1;
                    if let Ok(framed) = (RelayDatagram {
                        side: 1,
                        downstream: false,
                        sequence: qdr_seq,
                        id: lease_id,
                        payload: inner.to_vec(),
                    })
                    .encode_for(&lease_key)
                    {
                        let _ = net_udp.send_to(&framed, relay_udp_addr).await;
                    }
                }
            }
            net_pkt = net_udp.recv_from(&mut net_buf) => {
                let Ok((n, src)) = net_pkt else { break };
                let raw = &net_buf[..n];
                let now_s = started_at.elapsed().as_secs_f64();
                if raw.starts_with(b"QDR1") || RelayDatagram::is_short(raw) {
                    if let Ok(dgram) = RelayDatagram::decode(raw, &lease_key)
                        && dgram.side == 1
                        && dgram.downstream
                        && dgram.id == lease_id
                        && qdr_replay.accept(dgram.sequence)
                    {
                        if dgram.payload.is_empty() {
                            continue;
                        }
                        if !registered {
                            registered = true;
                            announce_at = Instant::now() + Duration::from_secs(15);
                        }
                        if RelayPeerAgent::is_peer_packet(&dgram.payload) {
                            if let Some(agent) = &mut peer_agent {
                                let (_, actions) = agent.receive(&dgram.payload, None, now_s);
                                dispatch_peer_actions_for_side(
                                    1,
                                    actions,
                                    &net_udp,
                                    relay_udp_addr,
                                    &mut qdr_seq,
                                    &lease_id,
                                    &lease_key,
                                    cfg.on_peer_path.as_ref(),
                                ).await;
                            } else if pending_relay_qdp.len() < 16 {
                                pending_relay_qdp.push_back(dgram.payload);
                            }
                        } else {
                            let _ = local_udp.send(&dgram.payload).await;
                        }
                    }
                } else if RelayPeerAgent::is_peer_packet(raw)
                    && let Some(agent) = &mut peer_agent
                {
                    let (maybe_inner, actions) = agent.receive(raw, Some(src), now_s);
                    dispatch_peer_actions_for_side(
                        1,
                        actions,
                        &net_udp,
                        relay_udp_addr,
                        &mut qdr_seq,
                        &lease_id,
                        &lease_key,
                        cfg.on_peer_path.as_ref(),
                    ).await;
                    if let Some(inner) = maybe_inner {
                        let _ = local_udp.send(&inner).await;
                    }
                }
            }
            _ = tokio::time::sleep_until(announce_at) => {
                qdr_seq += 1;
                if let Ok(ka) = (RelayDatagram { side: 1, downstream: false, sequence: qdr_seq, id: lease_id, payload: Vec::new() }).encode_for(&lease_key) {
                    let _ = net_udp.send_to(&ka, relay_udp_addr).await;
                }
                announce_at = match binding_retries.next() {
                    Some(ms) if !registered => started_at + Duration::from_millis(ms),
                    _ => Instant::now() + Duration::from_secs(15),
                };
            }
            _ = peer_tick.tick(), if peer_agent.is_some() => {
                if let Some(agent) = &mut peer_agent {
                    let now_s = started_at.elapsed().as_secs_f64();
                    let actions = agent.tick(now_s);
                    dispatch_peer_actions_for_side(
                        1,
                        actions,
                        &net_udp,
                        relay_udp_addr,
                        &mut qdr_seq,
                        &lease_id,
                        &lease_key,
                        cfg.on_peer_path.as_ref(),
                    ).await;
                }
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn host_binding_retries_loss_with_fresh_sequences_until_verified_downlink() {
        for short in [false, true] {
            let node = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            let desktop = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            let cfg = RelayHostConfig {
                endpoint: RelayEndpoint::parse(&format!("tls://{}", node.local_addr().unwrap())).unwrap(),
                device_id: Uuid::new_v4(),
                owner_key: [2; 32],
                credential: RelayCredential::AccessKey([1; 32]),
                trust: RelayTrust::System,
                local_port: desktop.local_addr().unwrap().port(),
                peer_assist: RelayPeerAssistMode::Off,
                on_status: None,
                on_peer_path: None,
            };
            let (_lease, lease_rx) = mpsc::unbounded_channel();
            let (tx, _ctrl) = mpsc::unbounded_channel();
            let (stop, rx) = watch::channel(false);
            let key = LeaseKey { key: [3; 32], short };
            let id = [4; 16];
            let task = tokio::spawn(run_host_udp_lease(cfg, id, key, false, lease_rx, tx, rx));
            let mut buf = [0; 2048];
            let mut binding = None;
            let deadline = Instant::now() + Duration::from_secs(3);
            for sequence in 1..=if short { 2 } else { 4 } {
                let (n, src) = tokio::time::timeout_at(deadline, node.recv_from(&mut buf)).await.unwrap().unwrap();
                assert_eq!(*binding.get_or_insert(src), src);
                assert_eq!(RelayDatagram::is_short(&buf[..n]), short);
                let packet = RelayDatagram::decode(&buf[..n], &key).unwrap();
                assert_eq!(packet, RelayDatagram { side: 1, downstream: false, sequence, id, payload: vec![] });
                if sequence == 1 {
                    node.send_to(b"QDR1invalid", src).await.unwrap();
                } else if short {
                    let reply = RelayDatagram { side: 1, downstream: true, sequence: 1, id, payload: vec![42] };
                    node.send_to(&reply.encode_for(&key).unwrap(), src).await.unwrap();
                    assert_eq!(tokio::time::timeout_at(deadline, desktop.recv(&mut buf)).await.unwrap().unwrap(), 1);
                    assert_eq!(buf[0], 42);
                }
            }
            assert!(tokio::time::timeout(Duration::from_millis(750), node.recv_from(&mut buf)).await.is_err());
            stop.send(true).unwrap();
            task.await.unwrap().unwrap();
        }
    }

    #[tokio::test]
    async fn route_watch_reports_only_a_route_from_another_address() {
        let mut watch = RouteWatch::new(&RelayEndpoint { host: "127.0.0.1".into(), port: 9 });
        assert_eq!(watch.local_addresses().await, [Some(IpAddr::V4(Ipv4Addr::LOCALHOST)), None]);
        let wifi = Some(IpAddr::V4(Ipv4Addr::new(192, 168, 1, 20)));
        let cellular = Some(IpAddr::V4(Ipv4Addr::new(10, 40, 3, 7)));
        let v6 = Some(IpAddr::V6(Ipv6Addr::new(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1)));
        // The first observation is the baseline, and with no route left there is nothing to redial.
        assert!(!watch.observe([wifi, v6]));
        assert!(!watch.observe([wifi, v6]));
        assert!(!watch.observe([None, None]));
        assert!(watch.observe([wifi, v6]));
        // Either family may carry the connection, so a change or loss in one is enough.
        assert!(watch.observe([cellular, v6]));
        assert!(watch.observe([None, v6]));
        assert!(!watch.observe([None, v6]));
        assert!(watch.observe([cellular, v6]));
    }

    #[test]
    fn relay_messages_omit_absent_tickets_and_redact_credential_fields() {
        let mut request = RelayMessage::new(RelayOp::Info);
        request.access_key = Some(vec![11; 32]);
        let legacy = serde_json::to_value(&request).unwrap();
        assert!(legacy.get("accessKey").is_some());
        assert!(legacy.get("ticket").is_none());
        assert!(serde_json::from_value::<RelayMessage>(legacy).unwrap().ticket.is_none());

        request.access_key = None;
        request.ticket = Some("synthetic-credential".into());
        let ticket = serde_json::to_value(&request).unwrap();
        assert!(ticket.get("accessKey").is_none());
        assert_eq!(ticket["ticket"], "synthetic-credential");
        assert!(!format!("{request:?}").contains("synthetic-credential"));
    }

    #[test]
    fn base64_and_endpoint_roundtrip() {
        for len in [0usize, 1, 2, 3, 16, 31, 32, 65] {
            let src: Vec<u8> = (0..len).map(|i| (i * 37 + 11) as u8).collect();
            let enc = base64_encode(&src);
            assert_eq!(base64_decode(&enc).as_deref(), Some(src.as_slice()));
        }
        let ep = RelayEndpoint::parse("tls://127.0.0.1:9443").unwrap();
        assert_eq!(ep.host, "127.0.0.1");
        assert_eq!(ep.port, 9443);
        assert!(ep.is_loopback());
        let ep_v6 = RelayEndpoint::parse("[2001:db8::1]:8443").unwrap();
        assert_eq!(ep_v6.address(), "tls://[2001:db8::1]:8443");
        assert!(RelayEndpoint::parse("http://example.com:443").is_err());
    }

    #[test]
    fn replay_window_and_qdr1_authentication() {
        let mut win = RelayReplayWindow::default();
        assert!(!win.accept(0));
        assert!(win.accept(1));
        assert!(!win.accept(1));
        assert!(win.accept(512));
        assert!(win.accept(2));
        assert!(!win.accept(2));
        assert!(win.accept(600));
        assert!(!win.accept(50)); // outside 512 window

        let key = [0x42u8; 32];
        let id = [0x11u8; 16];
        let pkt = RelayDatagram { side: 0, downstream: false, sequence: 7, id, payload: b"hello-dtls".to_vec() };
        let mut wire = pkt.encode(&key).unwrap();
        assert_eq!(RelayDatagram::decode(&wire, &key).unwrap(), pkt);
        wire[33] ^= 0x01;
        assert!(RelayDatagram::decode(&wire, &key).is_err());

        // The node's `udp2` vector.
        let mut id = [0u8; 16];
        id[15] = 7;
        let pkt = RelayDatagram { side: 1, downstream: true, sequence: 0x0102_0304_0506, id, payload: vec![0, 128, 255] };
        let short = LeaseKey { key: [0; 32], short: true };
        let wire = pkt.encode_for(&short).unwrap();
        let hex: String = wire.iter().map(|byte| format!("{byte:02x}")).collect();
        assert_eq!(hex, "a3000000000000000000000000000000070102030405060080ff5bbfed9c70626b39d86fb7eec1bd98d1");
        assert_eq!(RelayDatagram::decode(&wire, &short).unwrap(), pkt);
        for index in 0..wire.len() {
            let mut changed = wire.clone();
            changed[index] ^= 0x10;
            assert!(RelayDatagram::decode(&changed, &short).is_err());
        }
        assert_eq!(pkt.encode_for(&LeaseKey { key: [0; 32], short: false }).unwrap().len(), DATAGRAM_OVERHEAD + 3);
    }

    #[test]
    fn qdp1_viewer_and_host_punch_and_nominate_direct_path() {
        let lease_id = [0x99u8; 16];
        let datagram_key = [0x5Au8; 32];
        let session_id = Uuid::parse_str("550e8400-e29b-41d4-a716-446655440000").unwrap();
        let secret = peer_assist_secret(&datagram_key, session_id);

        let mut viewer = RelayPeerAgent::new(0, lease_id, secret, RelayPeerAssistMode::Automatic, true).unwrap();
        let mut host = RelayPeerAgent::new(1, lease_id, secret, RelayPeerAssistMode::Automatic, true).unwrap();

        let viewer_addr: SocketAddr = "127.0.0.1:51000".parse().unwrap();
        let host_addr: SocketAddr = "127.0.0.1:52000".parse().unwrap();

        let mut v_actions = viewer.update_candidates(&[RelayCandidate { kind: RelayCandidateKind::Srflx, address: "127.0.0.1".into(), port: 52000 }], 0.0);
        let mut h_actions = host.update_candidates(&[RelayCandidate { kind: RelayCandidateKind::Srflx, address: "127.0.0.1".into(), port: 51000 }], 0.0);

        let mut now = 0.0;
        for _ in 0..30 {
            let mut next_v = Vec::new();
            let mut next_h = Vec::new();
            for act in v_actions.drain(..) {
                match act {
                    PeerAction::SendDirect(pkt, _) => {
                        let (_, ha) = host.receive(&pkt, Some(viewer_addr), now);
                        next_h.extend(ha);
                    }
                    PeerAction::SendViaRelay(pkt) => {
                        let (_, ha) = host.receive(&pkt, None, now);
                        next_h.extend(ha);
                    }
                    PeerAction::StateChanged(_) => {}
                }
            }
            for act in h_actions.drain(..) {
                match act {
                    PeerAction::SendDirect(pkt, _) => {
                        let (_, va) = viewer.receive(&pkt, Some(host_addr), now);
                        next_v.extend(va);
                    }
                    PeerAction::SendViaRelay(pkt) => {
                        let (_, va) = viewer.receive(&pkt, None, now);
                        next_v.extend(va);
                    }
                    PeerAction::StateChanged(_) => {}
                }
            }
            now += 0.05;
            next_v.extend(viewer.tick(now));
            next_h.extend(host.tick(now));
            v_actions = next_v;
            h_actions = next_h;
            if matches!(viewer.state(), RelayPeerPathState::Direct(_)) && matches!(host.state(), RelayPeerPathState::Direct(_)) {
                break;
            }
        }

        assert_eq!(viewer.state(), RelayPeerPathState::Direct(RelayCandidateKind::Srflx));
        assert_eq!(host.state(), RelayPeerPathState::Direct(RelayCandidateKind::Srflx));

        let (sealed, dst) = viewer.seal_data(b"inner-dtls-record").unwrap();
        assert_eq!(dst, host_addr);
        let (opened, _) = host.receive(&sealed, Some(viewer_addr), now);
        assert_eq!(opened.as_deref(), Some(&b"inner-dtls-record"[..]));

        // Only the viewer's outbound direction fails. The last video reaches
        // the viewer just before the host times out its selected address.
        let (frame, _) = host.seal_data(b"before").unwrap();
        viewer.receive(&frame, Some(host_addr), now + 0.75);
        host.tick(now + 0.85);
        assert!(host.seal_data(b"no longer authorized").is_none());
        assert_eq!(viewer.selected(), Some(host_addr));
        for action in viewer.tick(now + 1.05) {
            if let PeerAction::SendDirect(packet, target) = action {
                assert_eq!(target, host_addr);
                host.receive(&packet, Some(viewer_addr), now + 1.1);
            }
        }
        let (frame, target) = host.seal_data(b"resumed").expect("host needs a fresh nomination after one-way loss");
        assert_eq!(target, viewer_addr);
        assert_eq!(viewer.receive(&frame, Some(host_addr), now + 1.15).0.as_deref(), Some(&b"resumed"[..]));
    }
}
