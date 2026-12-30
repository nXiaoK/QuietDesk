//! Explicit application proxies. TLS and remote identity remain the caller's responsibility.

use crate::error::{DeskError, Result};
use crate::relay::base64_encode;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::net::IpAddr;
use std::sync::RwLock;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

#[derive(Clone, Copy)]
pub enum Scope {
    Account,
    Relay,
    Direct,
}

impl Scope {
    pub const ALL: [Self; 3] = [Self::Account, Self::Relay, Self::Direct];

    pub fn id(self) -> &'static str {
        match self {
            Self::Account => "account",
            Self::Relay => "relay",
            Self::Direct => "direct",
        }
    }
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
enum Protocol {
    Connect,
    Socks5,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct Profile {
    protocol: Protocol,
    host: String,
    port: u16,
    #[serde(default)]
    username: String,
    #[serde(default)]
    password: String,
}

// None is a disabled scope. Some(None) records a failed/invalid credential load.
static PROFILES: RwLock<[Option<Option<Profile>>; 3]> = RwLock::new([None, None, None]);

pub fn configure(scopes: &Value) {
    *PROFILES.write().unwrap() = Scope::ALL.map(|scope| scopes.get(scope.id()).map(|value| Profile::parse(value.clone()).ok()));
}

pub fn required(scope: Scope) -> bool {
    PROFILES.read().unwrap()[scope as usize].is_some()
}

pub fn account_startup() -> Result<Option<Profile>> {
    profile(Scope::Account)
}

fn profile(scope: Scope) -> Result<Option<Profile>> {
    PROFILES.read().unwrap()[scope as usize].clone().map(|profile| profile.ok_or_else(configuration_error)).transpose()
}

fn configuration_error() -> DeskError {
    DeskError::invalid("代理配置或安全凭据不可用，请检查并重新保存该范围的代理设置")
}

fn valid_host(host: &str) -> bool {
    if host.parse::<IpAddr>().is_ok() {
        return true;
    }
    let name = host.strip_suffix('.').unwrap_or(host);
    name.len() <= 253
        && name.split('.').all(|part| {
            !part.is_empty()
                && part.len() <= 63
                && !part.starts_with('-')
                && !part.ends_with('-')
                && part.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
        })
}

impl Profile {
    pub fn parse(value: Value) -> Result<Self> {
        let mut profile: Self = serde_json::from_value(value).map_err(|_| configuration_error())?;
        profile.host = profile.host.trim().to_owned();
        let Self { host, port, username, password, .. } = &profile;
        if *port == 0
            || !valid_host(host)
            || username.is_empty() != password.is_empty()
            || username.contains(':')
            || [username, password].into_iter().any(|text| text.len() > 255 || text.chars().any(char::is_control))
        {
            return Err(configuration_error());
        }
        Ok(profile)
    }

    async fn dial(&self, host: &str, port: u16) -> Result<TcpStream> {
        let host = host.strip_prefix('[').and_then(|host| host.strip_suffix(']')).unwrap_or(host);
        if port == 0 || !valid_host(host) {
            return Err(DeskError::invalid("代理目标无效，请使用域名或不带接口标识的 IP 地址"));
        }
        let mut tcp = TcpStream::connect((self.host.as_str(), self.port)).await.map_err(|_| tunnel_error())?;
        match self.protocol {
            Protocol::Connect => self.connect_http(&mut tcp, host, port).await?,
            Protocol::Socks5 => self.connect_socks(&mut tcp, host, port).await?,
        }
        Ok(tcp)
    }

    async fn connect_http(&self, tcp: &mut TcpStream, host: &str, port: u16) -> Result<()> {
        let authority = if host.contains(':') { format!("[{host}]:{port}") } else { format!("{host}:{port}") };
        let mut request = format!("CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\n");
        if !self.username.is_empty() {
            let credentials = base64_encode(format!("{}:{}", self.username, self.password).as_bytes());
            request.push_str(&format!("Proxy-Authorization: Basic {credentials}\r\n"));
        }
        request.push_str("\r\n");
        tcp.write_all(request.as_bytes()).await.map_err(|_| tunnel_error())?;

        // Consume exactly the response head so bytes from the target stay in the socket.
        let mut response = Vec::with_capacity(256);
        while response.len() < 8192 {
            response.push(tcp.read_u8().await.map_err(|_| tunnel_error())?);
            if response.ends_with(b"\r\n\r\n") {
                let status = response.split(|byte| *byte == b'\r').next().unwrap_or_default();
                let mut fields = status.split(|byte| *byte == b' ');
                if !matches!(fields.next(), Some(b"HTTP/1.0" | b"HTTP/1.1")) {
                    break;
                }
                return match fields.next() {
                    Some(b"407") => Err(DeskError::invalid("HTTP CONNECT 代理认证失败（407）")),
                    Some([b'2', b'0'..=b'9', b'0'..=b'9']) => Ok(()),
                    _ => Err(tunnel_error()),
                };
            }
        }
        Err(tunnel_error())
    }

    async fn connect_socks(&self, tcp: &mut TcpStream, host: &str, port: u16) -> Result<()> {
        let method = if self.username.is_empty() { 0 } else { 2 };
        let auth_error = || DeskError::invalid("SOCKS5 代理认证失败，请检查用户名、密码与认证方式");
        tcp.write_all(&[5, 1, method]).await.map_err(|_| tunnel_error())?;
        let mut selected = [0; 2];
        tcp.read_exact(&mut selected).await.map_err(|_| tunnel_error())?;
        if selected != [5, method] {
            return Err(auth_error());
        }
        if method == 2 {
            let mut auth = vec![1, self.username.len() as u8];
            auth.extend(self.username.as_bytes());
            auth.push(self.password.len() as u8);
            auth.extend(self.password.as_bytes());
            tcp.write_all(&auth).await.map_err(|_| tunnel_error())?;
            tcp.read_exact(&mut selected).await.map_err(|_| tunnel_error())?;
            if selected != [1, 0] {
                return Err(auth_error());
            }
        }
        let mut request = vec![5, 1, 0];
        match host.parse::<IpAddr>() {
            Ok(IpAddr::V4(addr)) => {
                request.push(1);
                request.extend(addr.octets());
            }
            Ok(IpAddr::V6(addr)) => {
                request.push(4);
                request.extend(addr.octets());
            }
            Err(_) => {
                request.extend([3, host.len() as u8]);
                request.extend(host.as_bytes());
            }
        }
        request.extend(port.to_be_bytes());
        tcp.write_all(&request).await.map_err(|_| tunnel_error())?;
        let mut reply = [0; 4];
        tcp.read_exact(&mut reply).await.map_err(|_| tunnel_error())?;
        let length = match reply {
            [5, 0, 0, 1] => 4,
            [5, 0, 0, 4] => 16,
            [5, 0, 0, 3] => usize::from(tcp.read_u8().await.map_err(|_| tunnel_error())?),
            _ => return Err(tunnel_error()),
        };
        let mut address = [0; 257];
        tcp.read_exact(&mut address[..length + 2]).await.map_err(|_| tunnel_error())?;
        Ok(())
    }
}

fn tunnel_error() -> DeskError {
    DeskError::Network("代理隧道连接失败，请检查代理地址、代理端 DNS 和目标访问规则".into())
}

pub async fn connect(scope: Scope, host: &str, port: u16, timeout: Duration) -> Result<TcpStream> {
    let proxy = profile(scope)?;
    let proxied = proxy.is_some();
    tokio::time::timeout(timeout, async {
        match proxy {
            Some(proxy) => proxy.dial(host, port).await,
            None => Ok(TcpStream::connect((host, port)).await?),
        }
    })
    .await
    .map_err(|_| if proxied { tunnel_error() } else { DeskError::Network("建立连接超时".into()) })?
}
