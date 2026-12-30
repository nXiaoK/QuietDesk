//! TLS 1.2 with the pairing key as pre-shared key, as `SecureTransport.parameters` configures it in
//! `Sources/QuietDeskCore/Transport.swift`: one PSK identity, one AEAD suite, no tickets or resumption.
//! Only this suite is enabled, so a peer without the key cannot complete a handshake in any other way.

use crate::error::{DeskError, Result};
use crate::pairing::PairingKey;
use openssl::error::ErrorStack;
use openssl::ssl::{AlpnError, ErrorCode, Ssl, SslContext, SslContextBuilder, SslMethod, SslOptions, SslSessionCacheMode, SslVersion};
use serde::{Deserialize, Serialize};
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use tokio::net::{TcpStream, ToSocketAddrs};
use tokio::task::JoinSet;
use tokio_openssl::SslStream;
use uuid::Uuid;

pub type SecureStream = SslStream<TcpStream>;

const IDENTITY: &[u8] = b"quietdesk-v1";
const MAPPING_IDENTITY: &[u8] = b"quietdesk-mapping-v1";
const FILE_IDENTITY: &[u8] = b"quietdesk-files-v1";
const CIPHER_SUITE: &str = "PSK-AES128-GCM-SHA256";
/// The role a viewer may name for its control connection; a connection without ALPN is a control connection too.
const CONTROL_PROTOCOL: &[u8] = b"\x13quietdesk-control/1";
const APPLICATION_PROTOCOL: &[u8] = b"\x0fquietdesk-app/1";
const MAPPING_PROTOCOL: &[u8] = b"\x13quietdesk-mapping/1";
const WALL_PROTOCOL: &[u8] = b"\x17quietdesk-screen-wall/1";
const FILE_PROTOCOL: &[u8] = b"\x11quietdesk-files/1";

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CredentialScope {
    #[default]
    Desktop,
    Full,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum AuxiliaryRole {
    Video,
    Bulk,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ChannelRole {
    Control,
    Media(AuxiliaryRole),
    Mapping,
    Files,
}

impl AuxiliaryRole {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Video => "video",
            Self::Bulk => "bulk",
        }
    }
    fn protocol_list(self) -> &'static [u8] {
        match self {
            Self::Video => b"\x11quietdesk-media/1",
            Self::Bulk => b"\x10quietdesk-bulk/1",
        }
    }
    fn negotiated(self) -> &'static [u8] {
        &self.protocol_list()[1..]
    }
}

pub const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(15);

fn context(method: SslMethod) -> std::result::Result<SslContextBuilder, ErrorStack> {
    let mut builder = SslContext::builder(method)?;
    builder.set_min_proto_version(Some(SslVersion::TLS1_2))?;
    builder.set_max_proto_version(Some(SslVersion::TLS1_2))?;
    builder.set_cipher_list(CIPHER_SUITE)?;
    builder.set_options(SslOptions::NO_TICKET);
    builder.set_session_cache_mode(SslSessionCacheMode::OFF);
    Ok(builder)
}

fn configuration_error(error: ErrorStack) -> DeskError {
    DeskError::platform(format!("TLS 配置不可用：{error}"))
}

/// OpenSSL's reason for a peer that closed the connection without a TLS alert.
const UNEXPECTED_EOF_WHILE_READING: i32 = 294;

/// Maps a failed handshake. A peer that answers with an alert, or whose messages fail verification, holds
/// another key or is not QuietDesk. A connection that fails or simply closes says nothing about the key:
/// a host also closes connections it has no room for.
fn handshake_error(error: openssl::ssl::Error) -> DeskError {
    let closed = error.code() == ErrorCode::SYSCALL
        || error.code() == ErrorCode::ZERO_RETURN
        || error.ssl_error().is_some_and(|stack| stack.errors().iter().any(|entry| entry.reason_code() == UNEXPECTED_EOF_WHILE_READING));
    match error.into_io_error() {
        Ok(io) => io.into(),
        Err(_) if closed => DeskError::Network("对方在建立加密连接时断开，可能正忙或已关闭共享".to_string()),
        Err(_) => DeskError::Pairing("TLS 握手失败：配对码不一致，或对端不是 QuietDesk".to_string()),
    }
}

async fn handshake(context: &SslContext, tcp: TcpStream, server: bool) -> Result<SecureStream> {
    tcp.set_nodelay(true)?;
    let ssl = Ssl::new(context).map_err(configuration_error)?;
    let mut stream = SslStream::new(ssl, tcp).map_err(configuration_error)?;
    let exchange = async { if server { Pin::new(&mut stream).accept().await } else { Pin::new(&mut stream).connect().await } };
    match tokio::time::timeout(HANDSHAKE_TIMEOUT, exchange).await {
        Ok(Ok(())) => Ok(stream),
        Ok(Err(error)) => Err(handshake_error(error)),
        Err(_) => Err(DeskError::Network("建立连接超时，请检查地址或远端状态".to_string())),
    }
}

/// Connects to a host and proves knowledge of its pairing key.
pub async fn connect(host: &str, port: u16, key: &PairingKey) -> Result<SecureStream> {
    connect_to((host, port), key, None).await
}

pub async fn dial_device(host: &str, port: u16, key: &PairingKey, approved: Option<Uuid>) -> Result<SecureStream> {
    let tcp = crate::outbound_proxy::connect(crate::outbound_proxy::Scope::Direct, host, port, HANDSHAKE_TIMEOUT).await?;
    match approved {
        Some(id) => connect_trusted_on(tcp, id, key).await,
        None => connect_on(tcp, key).await,
    }
}

/// Connect over an already resolved local bridge, without applying a second proxy.
pub async fn connect_application(host: &str, port: u16, key: &PairingKey, approved: Option<Uuid>) -> Result<SecureStream> {
    connect_application_on(dial((host, port)).await?, key, approved).await
}

/// An explicitly requested app-only connection never retries with the ordinary desktop role.
pub async fn connect_application_on(tcp: TcpStream, key: &PairingKey, approved: Option<Uuid>) -> Result<SecureStream> {
    let stream = if let Some(id) = approved {
        let context = client_context(key, Some(APPLICATION_PROTOCOL), approved_identity(id).as_bytes())?;
        connect_prefixed(tcp, id, &context).await?
    } else {
        let context = client_context(key, Some(APPLICATION_PROTOCOL), IDENTITY)?;
        handshake(&context, tcp, false).await?
    };
    if stream.ssl().selected_alpn_protocol() != Some(&APPLICATION_PROTOCOL[1..]) {
        return Err(DeskError::invalid("对端不支持仅应用模式，已停止连接"));
    }
    Ok(stream)
}

/// A separately scoped, account-only screen wall handshake. No fallback to
/// desktop control or to a plain pairing-code identity is allowed.
pub(crate) async fn wall(mut tcp: TcpStream, id: Uuid, key: &PairingKey) -> Result<SecureStream> {
    use tokio::io::AsyncWriteExt;
    if id.is_nil() {
        return Err(DeskError::invalid("屏幕墙需要账号会话凭据"));
    }
    let identity = format!("quietdesk-screen-wall-v1-{id}");
    let secret = PairingKey::from_bytes(crate::relay::hmac_sha256(key.bytes(), &WALL_PROTOCOL[1..]));
    let context = client_context(&secret, Some(WALL_PROTOCOL), identity.as_bytes())?;
    let mut prefix = [0; 21];
    prefix[..5].copy_from_slice(b"QDWL\x01");
    prefix[5..].copy_from_slice(id.as_bytes());
    tcp.set_nodelay(true)?;
    tokio::time::timeout(HANDSHAKE_TIMEOUT, tcp.write_all(&prefix)).await.map_err(|_| DeskError::invalid("屏幕墙握手超时"))??;
    let stream = handshake(&context, tcp, false).await?;
    if stream.ssl().selected_alpn_protocol() != Some(&WALL_PROTOCOL[1..]) {
        return Err(DeskError::invalid("屏幕墙角色不匹配"));
    }
    Ok(stream)
}

/// Proves the existing pairing key on an established TCP transport.
pub async fn connect_on(tcp: TcpStream, key: &PairingKey) -> Result<SecureStream> {
    let context = client_context(key, None, IDENTITY)?;
    handshake(&context, tcp, false).await
}

/// A per-device grant is resolved by its prefix before the PSK TLS handshake.
pub async fn connect_trusted(host: &str, port: u16, id: Uuid, key: &PairingKey) -> Result<SecureStream> {
    connect_trusted_on(dial((host, port)).await?, id, key).await
}

/// Uses an existing TCP bridge without changing its authenticated destination.
pub async fn connect_trusted_on(tcp: TcpStream, id: Uuid, key: &PairingKey) -> Result<SecureStream> {
    let context = client_context(key, Some(CONTROL_PROTOCOL), approved_identity(id).as_bytes())?;
    connect_prefixed(tcp, id, &context).await
}

async fn connect_prefixed(mut tcp: TcpStream, id: Uuid, context: &SslContext) -> Result<SecureStream> {
    tcp.set_nodelay(true)?;
    crate::pairing_approval::write_trusted_prefix(&mut tcp, id).await?;
    handshake(context, tcp, false).await
}

/// Authenticate the same endpoint as the established control socket; an omitted ALPN is not an auxiliary connection.
pub async fn connect_auxiliary(addr: SocketAddr, key: &PairingKey, role: AuxiliaryRole) -> Result<SecureStream> {
    let stream = connect_to(addr, key, Some(role.protocol_list())).await?;
    require_auxiliary_role(stream, role)
}

pub async fn connect_trusted_auxiliary(addr: SocketAddr, id: Uuid, key: &PairingKey, role: AuxiliaryRole) -> Result<SecureStream> {
    connect_trusted_auxiliary_on(dial(addr).await?, id, key, role).await
}

pub async fn connect_trusted_auxiliary_on(tcp: TcpStream, id: Uuid, key: &PairingKey, role: AuxiliaryRole) -> Result<SecureStream> {
    let context = client_context(key, Some(role.protocol_list()), approved_identity(id).as_bytes())?;
    let stream = connect_prefixed(tcp, id, &context).await?;
    require_auxiliary_role(stream, role)
}

fn require_auxiliary_role(stream: SecureStream, role: AuxiliaryRole) -> Result<SecureStream> {
    if stream.ssl().selected_alpn_protocol() != Some(role.negotiated()) {
        return Err(DeskError::invalid("未协商所需的辅助连接角色"));
    }
    Ok(stream)
}

/// Opens a `quietdesk-mapping/1` ALPN TLS 1.2 stream using `HMAC-SHA256(key, "quietdesk-mapping-v1")`
/// as PSK and `"quietdesk-mapping-v1"` as PSK identity, matching `MediaSecureTransport.tlsParameters`
/// (`roles: [.portMapping]`) in `Sources/QuietDeskCore/MediaSecureTransport.swift`.
pub async fn connect_port_mapping(host: &str, port: u16, key: &PairingKey) -> Result<SecureStream> {
    connect_port_mapping_on(dial_mapping(host, port).await?, key).await
}

/// Same pairing and mapping-only ALPN as connect_port_mapping, over an already selected transport.
pub async fn connect_port_mapping_on(tcp: TcpStream, key: &PairingKey) -> Result<SecureStream> {
    let context = mapping_context(key)?;
    let stream = handshake(&context, tcp, false).await?;
    require_mapping_role(stream)
}

pub async fn connect_trusted_port_mapping(host: &str, port: u16, id: Uuid, key: &PairingKey, scope: CredentialScope) -> Result<SecureStream> {
    let context = trusted_mapping_context(key, scope)?;
    let stream = connect_prefixed(dial_mapping(host, port).await?, id, &context).await?;
    require_mapping_role(stream)
}

/// Uses the established TCP route for a full-scope mapping channel.
pub async fn connect_trusted_port_mapping_on(tcp: TcpStream, id: Uuid, key: &PairingKey, scope: CredentialScope) -> Result<SecureStream> {
    let context = trusted_mapping_context(key, scope)?;
    let stream = connect_prefixed(tcp, id, &context).await?;
    require_mapping_role(stream)
}

pub async fn connect_trusted_files(host: &str, port: u16, id: Uuid, key: &PairingKey) -> Result<SecureStream> {
    connect_trusted_files_on(dial((host, port)).await?, id, key).await
}

/// The file channel of a host reached with its pairing code alone, as a macOS viewer opens it.
pub async fn connect_files(host: &str, port: u16, key: &PairingKey) -> Result<SecureStream> {
    connect_files_on(dial((host, port)).await?, key).await
}

/// Caller owns direct proxy selection or an authenticated private relay.
pub async fn connect_files_on(tcp: TcpStream, key: &PairingKey) -> Result<SecureStream> {
    let context = standalone_context(key, FILE_PROTOCOL, FILE_IDENTITY)?;
    let stream = handshake(&context, tcp, false).await?;
    if stream.ssl().selected_alpn_protocol() != Some(&FILE_PROTOCOL[1..]) {
        return Err(DeskError::invalid("被控端未协商独立文件传输通道"));
    }
    Ok(stream)
}

pub async fn connect_trusted_files_on(tcp: TcpStream, id: Uuid, key: &PairingKey) -> Result<SecureStream> {
    let context = standalone_context(key, FILE_PROTOCOL, FILE_IDENTITY)?;
    let stream = connect_prefixed(tcp, id, &context).await?;
    if stream.ssl().selected_alpn_protocol() != Some(&FILE_PROTOCOL[1..]) {
        return Err(DeskError::invalid("被控端未协商独立文件传输通道"));
    }
    Ok(stream)
}

fn trusted_mapping_context(key: &PairingKey, scope: CredentialScope) -> Result<SslContext> {
    if scope != CredentialScope::Full {
        return Err(DeskError::invalid("该连接凭据不支持 TCP 端口映射"));
    }
    mapping_context(key)
}

fn mapping_context(key: &PairingKey) -> Result<SslContext> {
    standalone_context(key, MAPPING_PROTOCOL, MAPPING_IDENTITY)
}

fn standalone_context(key: &PairingKey, protocol: &[u8], identity: &[u8]) -> Result<SslContext> {
    let key = PairingKey::from_bytes(crate::relay::hmac_sha256(key.bytes(), identity));
    client_context(&key, Some(protocol), identity)
}

async fn dial_mapping(host: &str, port: u16) -> Result<TcpStream> {
    tokio::time::timeout(HANDSHAKE_TIMEOUT, TcpStream::connect((host, port)))
        .await
        .map_err(|_| DeskError::Network("建立端口映射连接超时，请检查地址或远端状态".to_string()))?
        .map_err(DeskError::from)
}

fn require_mapping_role(stream: SecureStream) -> Result<SecureStream> {
    if stream.ssl().selected_alpn_protocol() != Some(&MAPPING_PROTOCOL[1..]) {
        return Err(DeskError::invalid("被控端未协商 TCP 端口映射通道"));
    }
    Ok(stream)
}

async fn connect_to(addr: impl ToSocketAddrs, key: &PairingKey, protocols: Option<&[u8]>) -> Result<SecureStream> {
    let context = client_context(key, protocols, IDENTITY)?;
    handshake(&context, dial(addr).await?, false).await
}

fn approved_identity(id: Uuid) -> String {
    format!("quietdesk-approved-v1-{id}")
}

fn client_context(key: &PairingKey, protocols: Option<&[u8]>, identity: &[u8]) -> Result<SslContext> {
    let mut builder = context(SslMethod::tls_client()).map_err(configuration_error)?;
    if let Some(protocols) = protocols {
        builder.set_alpn_protos(protocols).map_err(configuration_error)?;
    }
    let secret = *key.bytes();
    let identity = identity.to_vec();
    builder.set_psk_client_callback(move |_, _, target, psk| {
        // OpenSSL sizes both buffers for the largest identity and key it supports.
        target[..identity.len()].copy_from_slice(&identity);
        target[identity.len()] = 0;
        psk[..secret.len()].copy_from_slice(&secret);
        Ok(secret.len())
    });
    Ok(builder.build())
}

async fn dial(addr: impl ToSocketAddrs) -> Result<TcpStream> {
    tokio::time::timeout(HANDSHAKE_TIMEOUT, TcpStream::connect(addr))
        .await
        .map_err(|_| DeskError::Network("建立连接超时，请检查地址或远端状态".to_string()))?
        .map_err(DeskError::from)
}

/// Accepts desktop connections from viewers that hold the pairing key.
#[derive(Clone)]
pub struct Acceptor {
    context: SslContext,
}

impl Acceptor {
    pub fn new(key: &PairingKey) -> Result<Self> {
        Self::new_with_files(key, Arc::default())
    }

    /// Also takes the pairing-code file channel, but only for a handshake that starts while `files` is set.
    pub fn new_with_files(key: &PairingKey, files: Arc<AtomicBool>) -> Result<Self> {
        let mut builder = context(SslMethod::tls_server()).map_err(configuration_error)?;
        let desktop_key = *key.bytes();
        let file_key = crate::relay::hmac_sha256(key.bytes(), FILE_IDENTITY);
        builder.set_psk_server_callback(move |ssl, identity, psk| {
            let (expected, secret) = match ssl.selected_alpn_protocol() {
                Some(protocol) if protocol == &FILE_PROTOCOL[1..] => (FILE_IDENTITY, &file_key),
                _ => (IDENTITY, &desktop_key),
            };
            Ok(copy_server_psk(identity, expected, secret, psk))
        });
        builder.set_alpn_select_callback(move |_, offered| {
            let files: &[&[u8]] = if files.load(Ordering::Acquire) { &[FILE_PROTOCOL] } else { &[] };
            files
                .iter()
                .copied()
                .chain([CONTROL_PROTOCOL, AuxiliaryRole::Video.protocol_list(), AuxiliaryRole::Bulk.protocol_list()])
                .find_map(|protocol| openssl::ssl::select_next_proto(protocol, offered))
                .ok_or(AlpnError::ALERT_FATAL)
        });
        Ok(Self { context: builder.build() })
    }

    pub fn new_trusted(id: Uuid, key: &PairingKey) -> Result<Self> {
        Self::new_trusted_scoped(id, key, CredentialScope::Desktop)
    }

    pub fn new_trusted_scoped(id: Uuid, key: &PairingKey, scope: CredentialScope) -> Result<Self> {
        let desktop = approved_identity(id);
        let mut builder = Self::server_context_with_identity(key, desktop.as_bytes())?;
        let full = scope == CredentialScope::Full;
        if full {
            let mapping = crate::relay::hmac_sha256(key.bytes(), MAPPING_IDENTITY);
            let files = crate::relay::hmac_sha256(key.bytes(), FILE_IDENTITY);
            let desktop_key = *key.bytes();
            builder.set_psk_server_callback(move |ssl, identity, psk| {
                let (expected, secret) = match ssl.selected_alpn_protocol() {
                    Some(protocol) if protocol == &FILE_PROTOCOL[1..] => (FILE_IDENTITY, &files),
                    Some(protocol) if protocol == &MAPPING_PROTOCOL[1..] => (MAPPING_IDENTITY, &mapping),
                    _ => (desktop.as_bytes(), &desktop_key),
                };
                Ok(copy_server_psk(identity, expected, secret, psk))
            });
        }
        builder.set_alpn_select_callback(move |_, offered| {
            let standalone: &[&[u8]] = if full { &[FILE_PROTOCOL, MAPPING_PROTOCOL] } else { &[] };
            standalone
                .iter()
                .copied()
                .chain([CONTROL_PROTOCOL, AuxiliaryRole::Video.protocol_list(), AuxiliaryRole::Bulk.protocol_list()])
                .find_map(|protocol| openssl::ssl::select_next_proto(protocol, offered))
                .ok_or(AlpnError::ALERT_FATAL)
        });
        Ok(Self { context: builder.build() })
    }

    #[cfg(test)]
    fn server_context(key: &PairingKey) -> Result<SslContextBuilder> {
        Self::server_context_with_identity(key, IDENTITY)
    }

    fn server_context_with_identity(key: &PairingKey, identity: &[u8]) -> Result<SslContextBuilder> {
        let mut builder = context(SslMethod::tls_server()).map_err(configuration_error)?;
        let secret = *key.bytes();
        let expected = identity.to_vec();
        builder.set_psk_server_callback(move |_, identity, psk| Ok(copy_server_psk(identity, &expected, &secret, psk)));
        Ok(builder)
    }

    pub async fn accept(&self, tcp: TcpStream) -> Result<SecureStream> {
        let (role, stream) = self.accept_role(tcp).await?;
        if role.is_some() {
            return Err(DeskError::invalid("控制连接角色不匹配"));
        }
        Ok(stream)
    }

    pub async fn accept_role(&self, tcp: TcpStream) -> Result<(Option<AuxiliaryRole>, SecureStream)> {
        let (role, stream) = self.accept_channel(tcp).await?;
        match role {
            ChannelRole::Control => Ok((None, stream)),
            ChannelRole::Media(media) => Ok((Some(media), stream)),
            _ => Err(DeskError::invalid("不支持的连接角色")),
        }
    }

    pub async fn accept_channel(&self, tcp: TcpStream) -> Result<(ChannelRole, SecureStream)> {
        let stream = handshake(&self.context, tcp, true).await?;
        let role = match stream.ssl().selected_alpn_protocol() {
            None => ChannelRole::Control,
            Some(protocol) if protocol == &CONTROL_PROTOCOL[1..] => ChannelRole::Control,
            Some(protocol) if protocol == &MAPPING_PROTOCOL[1..] => ChannelRole::Mapping,
            Some(protocol) if protocol == &FILE_PROTOCOL[1..] => ChannelRole::Files,
            Some(protocol) => ChannelRole::Media(
                [AuxiliaryRole::Video, AuxiliaryRole::Bulk]
                    .into_iter()
                    .find(|role| role.negotiated() == protocol)
                    .ok_or_else(|| DeskError::invalid("不支持的连接角色"))?,
            ),
        };
        Ok((role, stream))
    }
}

fn copy_server_psk(identity: Option<&[u8]>, expected: &[u8], secret: &[u8; 32], output: &mut [u8]) -> usize {
    if !identity.is_some_and(|value| value.len() == expected.len() && openssl::memcmp::eq(value, expected)) {
        return 0;
    }
    output[..secret.len()].copy_from_slice(secret);
    secret.len()
}

/// The handshakes admitted while waiting for a control connection or during one active session.
pub struct PendingHandshakes {
    acceptor: Acceptor,
    trusted_id: Option<Uuid>,
    attempts: JoinSet<Result<(Option<AuxiliaryRole>, SecureStream)>>,
}

impl PendingHandshakes {
    const LIMIT: usize = 4;
    pub fn new(acceptor: &Acceptor) -> Self {
        Self { acceptor: acceptor.clone(), trusted_id: None, attempts: JoinSet::new() }
    }

    pub fn new_trusted(acceptor: &Acceptor, id: Uuid) -> Self {
        Self { acceptor: acceptor.clone(), trusted_id: Some(id), attempts: JoinSet::new() }
    }

    pub fn start(&mut self, mut tcp: TcpStream) {
        if self.attempts.len() < Self::LIMIT {
            let acceptor = self.acceptor.clone();
            let trusted_id = self.trusted_id;
            self.attempts.spawn(async move {
                if let Some(id) = trusted_id
                    && crate::pairing_approval::classify(&mut tcp).await? != crate::pairing_approval::Incoming::Trusted(id)
                {
                    return Err(DeskError::Pairing("辅助通道的设备授权与当前会话不一致".into()));
                }
                acceptor.accept_role(tcp).await
            });
        }
    }

    pub async fn next(&mut self) -> Result<(Option<AuxiliaryRole>, SecureStream)> {
        if self.attempts.is_empty() {
            return std::future::pending().await;
        }
        self.attempts.join_next().await.expect("the handshake set is nonempty").map_err(|_| DeskError::platform("加密连接握手任务已停止"))?
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    async fn pair(server_key: &PairingKey, client_key: &PairingKey) -> (Result<SecureStream>, Result<SecureStream>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let acceptor = Acceptor::new(server_key).unwrap();
        let server = async {
            let (tcp, _) = listener.accept().await.unwrap();
            acceptor.accept(tcp).await
        };
        tokio::join!(server, connect("127.0.0.1", port, client_key))
    }

    #[tokio::test]
    async fn application_only_does_not_fall_back_to_a_legacy_control_connection() {
        let key = PairingKey::generate().unwrap();
        for supported in [false, true] {
            let mut server = Acceptor::server_context_with_identity(&key, IDENTITY).unwrap();
            if supported {
                server.set_alpn_select_callback(|_, offered| openssl::ssl::select_next_proto(APPLICATION_PROTOCOL, offered).ok_or(AlpnError::ALERT_FATAL));
            }
            let server = server.build();
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let host = async { handshake(&server, listener.accept().await.unwrap().0, true).await };
            let client = async { connect_application_on(TcpStream::connect(address).await.unwrap(), &key, None).await };
            let (host, client) = tokio::join!(host, client);
            assert!(host.is_ok());
            assert_eq!(client.is_ok(), supported);
        }
    }

    #[tokio::test]
    async fn matching_keys_exchange_data_over_the_psk_suite() {
        let key = PairingKey::generate().unwrap();
        let (server, client) = pair(&key, &key).await;
        let (mut server, mut client) = (server.unwrap(), client.unwrap());
        assert_eq!(client.ssl().current_cipher().unwrap().name(), CIPHER_SUITE);
        assert_eq!(client.ssl().version_str(), "TLSv1.2");
        assert_eq!(server.ssl().selected_alpn_protocol(), None);
        client.write_all(b"ping").await.unwrap();
        let mut received = [0u8; 4];
        server.read_exact(&mut received).await.unwrap();
        assert_eq!(&received, b"ping");
    }

    #[tokio::test]
    async fn a_stored_grant_requires_its_own_preface_identity_and_secret() {
        use crate::pairing_approval::{Incoming, classify};

        let id = Uuid::new_v4();
        let key = PairingKey::generate().unwrap();
        let acceptor = Acceptor::new_trusted(id, &key).unwrap();
        for (client_id, client_key, valid) in [(id, key.clone(), true), (id, PairingKey::generate().unwrap(), false), (Uuid::new_v4(), key.clone(), false)] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let host = async {
                let (mut tcp, _) = listener.accept().await.unwrap();
                assert_eq!(classify(&mut tcp).await.unwrap(), Incoming::Trusted(client_id));
                acceptor.accept(tcp).await
            };
            let (host, viewer) = tokio::join!(host, connect_trusted("127.0.0.1", port, client_id, &client_key));
            assert_eq!(host.is_ok(), valid);
            assert_eq!(viewer.is_ok(), valid);
            if let Ok(stream) = host {
                assert_eq!(stream.ssl().selected_alpn_protocol(), Some(&CONTROL_PROTOCOL[1..]));
            }
        }
    }

    #[tokio::test]
    async fn full_scope_mapping_uses_a_credential_prefix_and_separate_psk() {
        use crate::pairing_approval::{Incoming, classify};

        let id = Uuid::new_v4();
        let key = PairingKey::generate().unwrap();
        let mapping_key = PairingKey::from_bytes(crate::relay::hmac_sha256(key.bytes(), b"quietdesk-mapping-v1"));
        let mut server = Acceptor::server_context_with_identity(&mapping_key, b"quietdesk-mapping-v1").unwrap();
        server.set_alpn_select_callback(|_, offered| openssl::ssl::select_next_proto(MAPPING_PROTOCOL, offered).ok_or(AlpnError::ALERT_FATAL));
        let server = server.build();
        for (offered_id, offered_key, valid) in [(id, key.clone(), true), (id, PairingKey::generate().unwrap(), false), (Uuid::new_v4(), key.clone(), false)] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let host = async {
                let (mut stream, _) = listener.accept().await.unwrap();
                if classify(&mut stream).await.unwrap() != Incoming::Trusted(id) {
                    return Err(DeskError::invalid("找不到映射凭据"));
                }
                let mut stream = handshake(&server, stream, true).await?;
                stream.write_all(b"map").await?;
                Ok(())
            };
            let viewer = async {
                let tcp = TcpStream::connect(address).await?;
                let mut stream = connect_trusted_port_mapping_on(tcp, offered_id, &offered_key, CredentialScope::Full).await?;
                let mut received = [0; 3];
                stream.read_exact(&mut received).await?;
                assert_eq!(&received, b"map");
                Ok::<(), DeskError>(())
            };
            let (host, viewer) = tokio::join!(host, viewer);
            assert_eq!(host.is_ok(), valid);
            assert_eq!(viewer.is_ok(), valid);
        }
        let result = connect_trusted_port_mapping("127.0.0.1", 0, id, &key, CredentialScope::Desktop).await;
        assert!(matches!(result, Err(DeskError::Invalid(_))));
    }

    #[tokio::test]
    async fn a_peer_that_closes_during_the_handshake_is_a_network_failure_not_a_pairing_one() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let closing = async { drop(listener.accept().await.unwrap()) };
        let key = PairingKey::generate().unwrap();
        let (_, client) = tokio::join!(closing, connect("127.0.0.1", port, &key));
        assert!(matches!(client, Err(DeskError::Network(_))), "{:?}", client.err());
    }

    #[tokio::test]
    async fn different_keys_fail_as_a_pairing_error_on_both_sides() {
        let (server, client) = pair(&PairingKey::generate().unwrap(), &PairingKey::generate().unwrap()).await;
        assert!(matches!(server, Err(DeskError::Pairing(_))));
        assert!(matches!(client, Err(DeskError::Pairing(_))));
    }

    async fn role_pair(
        acceptor: Acceptor,
        connect: impl AsyncFnOnce(SocketAddr) -> Result<SecureStream>,
    ) -> (Result<(Option<AuxiliaryRole>, SecureStream)>, Result<SecureStream>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let accept = async {
            let (tcp, _) = listener.accept().await.unwrap();
            acceptor.accept_role(tcp).await
        };
        tokio::join!(accept, connect(addr))
    }

    #[tokio::test]
    async fn authenticates_both_auxiliary_roles_and_explicit_control() {
        let key = PairingKey::generate().unwrap();
        for role in [AuxiliaryRole::Video, AuxiliaryRole::Bulk] {
            let (server, client) = role_pair(Acceptor::new(&key).unwrap(), async |addr| connect_auxiliary(addr, &key, role).await).await;
            assert_eq!(server.unwrap().0, Some(role));
            assert_eq!(client.unwrap().ssl().selected_alpn_protocol(), Some(role.negotiated()));
        }
        let (server, client) = role_pair(Acceptor::new(&key).unwrap(), async |addr| connect_to(addr, &key, Some(CONTROL_PROTOCOL)).await).await;
        assert_eq!(server.unwrap().0, None);
        assert_eq!(client.unwrap().ssl().selected_alpn_protocol(), Some(&CONTROL_PROTOCOL[1..]));
    }

    #[tokio::test]
    async fn rejects_mapping_and_unknown_protocols() {
        let key = PairingKey::generate().unwrap();
        for offer in [b"\x13quietdesk-mapping/1".as_slice(), b"\x07unknown"] {
            let (server, client) = role_pair(Acceptor::new(&key).unwrap(), async |addr| connect_to(addr, &key, Some(offer)).await).await;
            assert!(server.is_err() && client.is_err());
        }
    }

    async fn channel(acceptor: Acceptor, connect: impl AsyncFnOnce(SocketAddr) -> Result<SecureStream>) -> (Result<ChannelRole>, Result<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let accept = async { acceptor.accept_channel(listener.accept().await.unwrap().0).await };
        let (server, client) = tokio::join!(accept, connect(addr));
        (server.map(|(role, _)| role), client.map(drop))
    }

    #[tokio::test]
    async fn the_pairing_code_file_channel_is_taken_only_while_the_host_allows_it() {
        let key = PairingKey::generate().unwrap();
        let open = Arc::new(AtomicBool::new(false));
        let acceptor = || Acceptor::new_with_files(&key, open.clone()).unwrap();
        let files = async |addr: SocketAddr| connect_files("127.0.0.1", addr.port(), &key).await;
        let (server, client) = channel(acceptor(), &files).await;
        assert!(server.is_err() && client.is_err());
        open.store(true, Ordering::Release);
        let (server, client) = channel(acceptor(), &files).await;
        assert_eq!(server.unwrap(), ChannelRole::Files);
        client.unwrap();

        // The desktop secret does not open the file channel, nor the file secret the desktop.
        let context = client_context(&key, Some(FILE_PROTOCOL), IDENTITY).unwrap();
        let (server, _) = channel(acceptor(), async |addr| handshake(&context, dial(addr).await?, false).await).await;
        assert!(server.is_err());
        let derived = PairingKey::from_bytes(crate::relay::hmac_sha256(key.bytes(), FILE_IDENTITY));
        let context = client_context(&derived, Some(CONTROL_PROTOCOL), FILE_IDENTITY).unwrap();
        let (server, _) = channel(acceptor(), async |addr| handshake(&context, dial(addr).await?, false).await).await;
        assert!(server.is_err());
        let other = PairingKey::generate().unwrap();
        let (server, client) = channel(acceptor(), async |addr: SocketAddr| connect_files("127.0.0.1", addr.port(), &other).await).await;
        assert!(server.is_err() && client.is_err());

        // Peers that never offer the file channel are served exactly as before.
        for role in [AuxiliaryRole::Video, AuxiliaryRole::Bulk] {
            let (server, client) = role_pair(acceptor(), async |addr| connect_auxiliary(addr, &key, role).await).await;
            assert_eq!(server.unwrap().0, Some(role));
            client.unwrap();
        }
        let (server, client) = role_pair(acceptor(), async |addr| connect_to(addr, &key, None).await).await;
        assert_eq!(server.unwrap().0, None);
        client.unwrap();
        let (server, _) = role_pair(acceptor(), &files).await;
        assert!(server.is_err());
    }

    #[tokio::test]
    async fn an_unnegotiated_auxiliary_connection_never_becomes_control_on_the_viewer() {
        let key = PairingKey::generate().unwrap();
        let legacy = Acceptor { context: Acceptor::server_context(&key).unwrap().build() };
        let (server, client) = role_pair(legacy, async |addr| connect_auxiliary(addr, &key, AuxiliaryRole::Video).await).await;
        assert_eq!(server.unwrap().0, None);
        assert!(matches!(client, Err(DeskError::Invalid(_))));
    }

    #[tokio::test]
    async fn excess_and_previous_generation_handshakes_close_without_blocking_the_listener() {
        let key = PairingKey::generate().unwrap();
        let mut pending = PendingHandshakes::new(&Acceptor::new(&key).unwrap());
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mut clients = Vec::new();
        for _ in 0..=PendingHandshakes::LIMIT {
            clients.push(TcpStream::connect(listener.local_addr().unwrap()).await.unwrap());
            pending.start(listener.accept().await.unwrap().0);
        }
        assert_eq!(clients.pop().unwrap().read(&mut [0u8; 1]).await.unwrap(), 0);
        drop(pending);
        for mut client in clients {
            assert_eq!(client.read(&mut [0u8; 1]).await.unwrap(), 0);
        }
    }
}
