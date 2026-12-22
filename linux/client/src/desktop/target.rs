use crate::account::Bridge;
use quietdesk_core::PairingKey;
use quietdesk_core::account::{
    AccountBridge, AccountRoute, ExchangeResult, RoutePlan, resolve_public_direct,
};
use quietdesk_core::account_exchange::request_account_unattended;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::invitation::ConnectionInvitation;
use quietdesk_core::tailnet::parse_tailnet_address;
use quietdesk_core::tls::{self, CredentialScope, SecureStream};
use quietdesk_core::unattended_password::{self, PIN_INVALID, PIN_REQUIRED};
use serde_json::json;
use std::cell::RefCell;
use std::net::{Ipv4Addr, SocketAddr};
use std::rc::Rc;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::net::TcpStream;
use uuid::Uuid;

pub enum Destination {
    Paired {
        host: String,
        port: u16,
        key: PairingKey,
    },
    Account(Uuid),
}

impl Destination {
    pub fn paired(host: &str, port: u16, key: PairingKey) -> Result<Self> {
        let host = ConnectionInvitation::new(host.trim(), port, &key)?.address;
        let host = parse_tailnet_address(&host)
            .map_err(DeskError::invalid)?
            .map_or(host, |(ip, _)| ip);
        Ok(Self::Paired { host, port, key })
    }

    pub fn invitation(text: &str) -> Result<Self> {
        let invite = ConnectionInvitation::parse(text)
            .ok_or_else(|| DeskError::invalid("无效的 QuietDesk 配对邀请"))?;
        Self::paired(
            &invite.address,
            invite.port,
            PairingKey::parse(&invite.code)?,
        )
    }
}

pub struct Target {
    destination: Destination,
    bridge: Option<Arc<Bridge>>,
    /// The host's unattended password, once known; reconnections reuse it.
    pin: RefCell<String>,
    ask_pin: bool,
    opened: std::time::Instant,
}

const DIRECTORY_SYNC: Duration = Duration::from_secs(8);

/// Asks for an unattended host's password; `None` if the user declined.
async fn ask_pin(again: bool) -> Option<String> {
    let text = if again {
        "无人值守密码不正确，请重新输入 6 位数字密码"
    } else {
        "此设备已开启无人值守，请输入它的 6 位数字密码"
    };
    // Closes the dialog if the connection is abandoned while it is open.
    struct Dialog(std::process::Child);
    impl Drop for Dialog {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let mut dialog = Dialog(
        std::process::Command::new("zenity")
            .args([
                "--entry",
                "--hide-text",
                "--title=QuietDesk",
                "--text",
                text,
            ])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .spawn()
            .ok()?,
    );
    let status = loop {
        match dialog.0.try_wait().ok()? {
            Some(status) => break status,
            None => tokio::time::sleep(Duration::from_millis(100)).await,
        }
    };
    let mut pin = String::new();
    std::io::Read::read_to_string(dialog.0.stdout.as_mut()?, &mut pin).ok()?;
    let pin = pin.trim().to_owned();
    (status.success() && unattended_password::valid(&pin)).then_some(pin)
}

impl Target {
    pub async fn open(destination: Destination) -> Result<Rc<Self>> {
        Self::open_with(destination, None).await
    }

    /// With `pin`, an unattended host is offered that password and the user is never asked.
    pub async fn open_with(destination: Destination, pin: Option<String>) -> Result<Rc<Self>> {
        let bridge = if matches!(destination, Destination::Account(_)) {
            let bridge =
                tokio::task::spawn_blocking(|| Bridge::open().map_err(|error| error.to_string()))
                    .await
                    .map_err(|error| DeskError::platform(error.to_string()))?
                    .map_err(DeskError::platform)?;
            Some(Arc::new(bridge))
        } else {
            None
        };
        Ok(Rc::new(Self {
            destination,
            bridge,
            ask_pin: pin.is_none(),
            opened: std::time::Instant::now(),
            pin: RefCell::new(pin.unwrap_or_default()),
        }))
    }

    pub async fn report(&self) -> quietdesk_core::connection_report::ConnectionAttempt {
        use quietdesk_core::connection_report::{Entry, Role};
        let entry = match self.destination {
            Destination::Account(_) => Entry::Account,
            Destination::Paired { .. } => Entry::Manual,
        };
        crate::telemetry::begin(self.bridge.clone(), Role::Viewer, entry).await
    }

    pub async fn connect(&self) -> Result<Connection> {
        match &self.destination {
            Destination::Paired { host, port, key } => Ok(Connection {
                stream: tls::connect(host, *port, key).await?,
                _line: None,
            }),
            Destination::Account(id) => {
                self.account(
                    *id,
                    self.bridge.as_ref().expect("account target has a bridge"),
                )
                .await
            }
        }
    }

    async fn account(&self, id: Uuid, bridge: &Arc<Bridge>) -> Result<Connection> {
        let plan = loop {
            match request(bridge.clone(), "account.routes", json!({"uuid": id})).await {
                // A bridge that has just started still plans from the directory it saved last time.
                Err(DeskError::Network(_)) if self.opened.elapsed() < DIRECTORY_SYNC => {
                    tokio::time::sleep(Duration::from_millis(500)).await
                }
                plan => break plan?,
            }
        };
        let RoutePlan::Account { target, routes } =
            serde_json::from_value(plan).map_err(|_| DeskError::invalid("无效的同账号连接线路"))?
        else {
            return Err(DeskError::invalid("此设备需要通过其他方式认证"));
        };
        if target.uuid != id {
            return Err(DeskError::invalid("账号线路指向其他设备"));
        }

        let mut failure = DeskError::invalid("没有可用的同账号局域网或内置组网线路");
        for route in routes {
            let (address, line) = match route {
                AccountRoute::Lan { host, port } => (SocketAddr::new(host, port), None),
                AccountRoute::PublicDirect { host, port } => {
                    match resolve_public_direct(&host, port).await {
                        Ok(address) => (address, None),
                        Err(error) => {
                            failure = error;
                            continue;
                        }
                    }
                }
                AccountRoute::Line { line, ip, port } => {
                    let bridge = bridge.clone();
                    let lease = tokio::task::spawn_blocking(move || {
                        LineLease::open(bridge, &line, ip, port)
                    })
                    .await
                    .map_err(|error| DeskError::platform(error.to_string()))?;
                    match lease {
                        Ok(lease) => (
                            SocketAddr::from((Ipv4Addr::LOCALHOST, lease.port)),
                            Some(lease),
                        ),
                        Err(error) => {
                            failure = error;
                            continue;
                        }
                    }
                }
                AccountRoute::Relay(_) => continue,
            };
            // An unattended host turns the viewer away until it offers the right password.
            let credential = loop {
                let tcp =
                    match tokio::time::timeout(Duration::from_secs(8), TcpStream::connect(address))
                        .await
                    {
                        Ok(Ok(tcp)) => tcp,
                        Ok(Err(error)) => break Err(error.into()),
                        Err(_) => break Err(DeskError::Network("账号线路连接超时".into())),
                    };
                let pin = self.pin.borrow().clone();
                match request_account_unattended(tcp, bridge.as_ref(), id, &pin).await {
                    Ok(ExchangeResult::Approved { credential, host })
                        if host.uuid == id
                            && host.nid == target.nid
                            && credential.scope == CredentialScope::Full
                            && !credential.persistent
                            && credential.exp > unix_time() =>
                    {
                        break Ok(credential);
                    }
                    Ok(ExchangeResult::Approved { .. }) => {
                        return Err(DeskError::invalid("无效的同账号会话凭据"));
                    }
                    Ok(ExchangeResult::Rejected(error))
                        if self.ask_pin
                            && [PIN_REQUIRED, PIN_INVALID].contains(&&*error.reason) =>
                    {
                        self.pin.borrow_mut().clear();
                        match ask_pin(error.reason == PIN_INVALID).await {
                            Some(pin) => *self.pin.borrow_mut() = pin,
                            None => return Err(DeskError::invalid("未输入无人值守密码")),
                        }
                    }
                    Ok(ExchangeResult::Rejected(error)) => {
                        let message = match error.reason.as_str() {
                            PIN_REQUIRED => "此设备需要无人值守密码".into(),
                            PIN_INVALID => "无人值守密码不正确".into(),
                            unattended_password::PIN_LOCKED => {
                                "无人值守密码多次输错，已暂时锁定，请稍后再试".into()
                            }
                            _ if error.message.is_empty() => error.reason,
                            _ => error.message,
                        };
                        return Err(DeskError::invalid(message));
                    }
                    Err(error) if error.retry_next_route() => {
                        break Err(DeskError::Network(error.to_string()));
                    }
                    Err(error) => return Err(DeskError::invalid(error.to_string())),
                }
            };
            let credential = match credential {
                Ok(credential) => credential,
                Err(error) => {
                    failure = error;
                    continue;
                }
            };
            let stream = tls::connect_trusted(
                &address.ip().to_string(),
                address.port(),
                credential.id,
                &credential.key,
            )
            .await?;
            return Ok(Connection {
                stream,
                _line: line,
            });
        }
        Err(failure)
    }
}

async fn request(
    bridge: Arc<Bridge>,
    operation: &'static str,
    params: serde_json::Value,
) -> Result<serde_json::Value> {
    tokio::task::spawn_blocking(move || bridge.request(operation, params))
        .await
        .map_err(|error| DeskError::platform(error.to_string()))?
        .map_err(|error| match error.code.as_str() {
            "no_route" => DeskError::Network(error.message),
            _ => DeskError::invalid(error.message),
        })
}

fn unix_time() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}

pub(super) struct LineLease {
    bridge: Arc<Bridge>,
    port: u16,
}

impl LineLease {
    fn open(bridge: Arc<Bridge>, line: &str, ip: std::net::IpAddr, port: u16) -> Result<Self> {
        let value = bridge
            .request(
                "account.line.open",
                json!({"line": line, "ip": ip, "port": port}),
            )
            .map_err(|error| DeskError::Network(error.message))?;
        let port = value["localPort"]
            .as_u64()
            .and_then(|port| u16::try_from(port).ok())
            .filter(|port| *port != 0)
            .ok_or_else(|| DeskError::invalid("账号辅助进程返回的回环端口无效"))?;
        Ok(Self { bridge, port })
    }
}

impl Drop for LineLease {
    fn drop(&mut self) {
        let _ = self
            .bridge
            .request("account.line.close", json!({"localPort": self.port}));
    }
}

pub(super) struct Connection {
    pub stream: SecureStream,
    pub _line: Option<LineLease>,
}
