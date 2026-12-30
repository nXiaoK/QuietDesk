//! Account addresses and JSON values exchanged with the account kernel.

use crate::error::{DeskError, Result};
use crate::pairing::PairingKey;
use crate::tls::CredentialScope;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fmt;
use std::net::{IpAddr, SocketAddr};
use uuid::Uuid;

/// The account service is independent of manually configured relay endpoints.
pub const OFFICIAL_ORIGIN: &str = "https://desk.xiaok.eu.org";

pub fn official_origin(origin: &str) -> bool {
    let raw = origin.strip_suffix('/').unwrap_or(origin);
    raw.strip_suffix(":443").unwrap_or(raw).eq_ignore_ascii_case(OFFICIAL_ORIGIN)
}

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq, Serialize, Deserialize)]
#[serde(try_from = "u32", into = "u32")]
pub struct DeviceId(u32);

impl DeviceId {
    pub fn parse(input: &str) -> Result<Self> {
        let mut value = 0;
        let mut digits = 0;
        for byte in input.bytes() {
            match byte {
                b' ' | b'-' => {}
                b'0'..=b'9' if digits < 9 => {
                    digits += 1;
                    value = value * 10 + u32::from(byte - b'0');
                }
                _ => return Err(Self::invalid()),
            }
        }
        Self::try_from(value)
    }

    fn invalid() -> DeskError {
        DeskError::invalid("设备 ID 应为 9 位数字，可用空格或连字符分隔")
    }

    pub fn grouped(self) -> String {
        format!("{} {:03} {:03}", self.0 / 1_000_000, self.0 / 1_000 % 1_000, self.0 % 1_000)
    }
}

impl TryFrom<u32> for DeviceId {
    type Error = DeskError;

    fn try_from(value: u32) -> Result<Self> {
        if (100_000_000..=999_999_999).contains(&value) { Ok(Self(value)) } else { Err(Self::invalid()) }
    }
}

impl From<DeviceId> for u32 {
    fn from(value: DeviceId) -> Self {
        value.0
    }
}

impl fmt::Display for DeviceId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(f)
    }
}

/// Returns None for addresses handled by the existing LAN dialer.
pub fn parse_account_address(address: &str) -> Result<Option<DeviceId>> {
    let Some((prefix, id)) = address.split_once(':') else { return Ok(None) };
    if prefix.eq_ignore_ascii_case("qd") { DeviceId::parse(id).map(Some) } else { Ok(None) }
}

pub fn account_address(device: DeviceId) -> String {
    format!("qd:{device}")
}

/// Desktop and mobile adapters own request IDs and unwrap the result or error in the kernel envelope.
pub trait AccountBridge: Send + Sync {
    fn request(&self, operation: &str, params: Value) -> std::result::Result<Value, AccountBridgeError>;
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize, thiserror::Error)]
#[error("{message}")]
pub struct AccountBridgeError {
    pub code: String,
    pub message: String,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ExchangeMode {
    Account,
    Code,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct AccountDevice {
    pub uuid: Uuid,
    pub nid: DeviceId,
    pub name: String,
    pub platform: String,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct AccountTarget {
    pub nid: DeviceId,
    pub name: String,
    pub platform: String,
}

#[derive(Clone, Debug, Eq, Hash, PartialEq, Serialize, Deserialize)]
#[serde(try_from = "String")]
pub struct SessionId(String);

impl SessionId {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl TryFrom<String> for SessionId {
    type Error = DeskError;

    fn try_from(id: String) -> Result<Self> {
        if let Some(encoded) = id.strip_prefix("s_")
            && encoded.len() == 22
            && encoded.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
            && matches!(encoded.as_bytes()[21], b'A' | b'Q' | b'g' | b'w')
        {
            return Ok(Self(id));
        }
        Err(DeskError::invalid("账号会话标识无效"))
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(tag = "mode", rename_all = "lowercase")]
pub enum RoutePlan {
    Account { target: AccountDevice, routes: Vec<AccountRoute> },
    Code { session: SessionId, target: AccountTarget, routes: Vec<AccountRoute> },
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct OwnedRelay {
    pub generation: i64,
    pub boot: String,
}

#[derive(Clone, Debug, Eq, Serialize, Deserialize)]
pub struct AccountRelayRoute {
    #[serde(default, skip_serializing)]
    pub traffic: Option<Box<crate::traffic::TrafficQuote>>,
    #[serde(default, skip_serializing)]
    pub owned: Option<OwnedRelay>,
    #[serde(rename = "selectedNode", default, skip_serializing)]
    pub selected_node: Option<String>,
    #[serde(default, skip_serializing)]
    pub exchange: Option<Box<crate::account_relay::SharedRelayHint>>,
    #[serde(rename = "relayAttempt", default, skip_serializing)]
    pub relay_attempt: Option<String>,
    #[serde(default, skip_serializing)]
    pub mux1: bool,
    pub node: String,
    pub endpoint: String,
    #[serde(rename = "certSHA256")]
    pub cert_sha256: Option<String>,
    #[serde(rename = "deviceID")]
    pub device_id: Uuid,
    pub udp: Option<bool>,
}

impl AccountRelayRoute {
    pub fn select_ticket(&self, params: &mut serde_json::Value) {
        if let Some(quote) = &self.traffic {
            params["traffic"] = serde_json::json!(quote.grant);
        }
        if let Some(owned) = &self.owned {
            params["owned"] = serde_json::json!(owned);
        }
        if let Some(node) = &self.selected_node {
            params["node"] = serde_json::json!(node);
        }
    }

    /// A private route, a platform allocation and a metered peer allocation
    /// cannot replace one another based on a cached RTT or old credential.
    pub(crate) fn billing_class(&self) -> Option<bool> {
        self.exchange.as_ref().map(|hint| hint.platform)
    }
}

// Reconnect matching must ignore the ephemeral route plan handle and capability hint.
impl PartialEq for AccountRelayRoute {
    fn eq(&self, other: &Self) -> bool {
        self.node == other.node
            && self.owned == other.owned
            && self.billing_class() == other.billing_class()
            && self.endpoint == other.endpoint
            && self.cert_sha256 == other.cert_sha256
            && self.device_id == other.device_id
            && self.udp == other.udp
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum AccountRoute {
    Lan {
        host: IpAddr,
        port: u16,
    },
    /// The address or domain name the host published for its forwarded port. The account kernel sends
    /// it only to a caller that asks with `publicDirect`, and the viewer resolves a name when it dials.
    #[serde(rename = "publicDirect")]
    PublicDirect {
        host: String,
        port: u16,
    },
    Relay(AccountRelayRoute),
}

impl AccountRoute {
    /// Keep a proven endpoint within the currently preferred transport.
    pub fn reconnect_position(&self, routes: &[Self]) -> Option<usize> {
        let kind = std::mem::discriminant(self);
        routes.iter().take_while(|route| std::mem::discriminant(*route) == kind).position(|route| route == self)
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(try_from = "CredentialFields")]
pub struct AccountCredential {
    pub id: Uuid,
    #[serde(with = "credential_key")]
    pub key: PairingKey,
    pub scope: CredentialScope,
    pub exp: i64,
    pub persistent: bool,
}

#[derive(Deserialize)]
struct CredentialFields {
    id: Uuid,
    #[serde(with = "credential_key")]
    key: PairingKey,
    scope: CredentialScope,
    exp: i64,
    persistent: bool,
}

impl TryFrom<CredentialFields> for AccountCredential {
    type Error = DeskError;

    fn try_from(fields: CredentialFields) -> Result<Self> {
        let CredentialFields { id, key, scope, exp, persistent } = fields;
        if id.is_nil() || exp < 0 || (exp == 0 && !persistent) {
            return Err(DeskError::invalid("账号会话凭据无效"));
        }
        Ok(Self { id, key, scope, exp, persistent })
    }
}

impl PartialEq for AccountCredential {
    fn eq(&self, other: &Self) -> bool {
        self.id == other.id
            && self.scope == other.scope
            && self.exp == other.exp
            && self.persistent == other.persistent
            && openssl::memcmp::eq(self.key.bytes(), other.key.bytes())
    }
}

impl Eq for AccountCredential {}

mod credential_key {
    use super::*;
    use serde::de::Error as _;

    pub fn serialize<S: serde::Serializer>(key: &PairingKey, serializer: S) -> std::result::Result<S::Ok, S::Error> {
        serializer.serialize_str(&openssl::base64::encode_block(key.bytes()))
    }

    pub fn deserialize<'de, D: serde::Deserializer<'de>>(deserializer: D) -> std::result::Result<PairingKey, D::Error> {
        let encoded = String::deserialize(deserializer)?;
        crate::update::decode_base64_strict(&encoded)
            .and_then(|bytes| bytes.try_into().ok())
            .map(PairingKey::from_bytes)
            .ok_or_else(|| D::Error::custom("invalid account credential key"))
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct ExchangeRejection {
    pub reason: String,
    #[serde(default)]
    pub message: String,
    #[serde(default, rename = "retryAfter")]
    pub retry_after: u64,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum ExchangeResult {
    Approved { credential: AccountCredential, host: AccountDevice },
    Rejected(ExchangeRejection),
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DecisionAction {
    Approve,
    Confirm,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct ExchangePeer {
    #[serde(flatten)]
    pub device: AccountDevice,
    pub account: String,
    #[serde(rename = "accountID", skip_serializing_if = "Option::is_none")]
    pub account_id: Option<Uuid>,
    #[serde(rename = "sameAccount")]
    pub same_account: bool,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct ExchangeDecision {
    pub mode: ExchangeMode,
    pub action: DecisionAction,
    pub scope: CredentialScope,
    pub exp: i64,
    #[serde(default, rename = "expiresInMs", skip_serializing_if = "Option::is_none")]
    pub expires_in_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session: Option<SessionId>,
    /// The unattended password a same-account viewer offered; empty when it can ask its user for one.
    #[serde(default, rename = "unattendedPIN", skip_serializing_if = "Option::is_none")]
    pub unattended_pin: Option<String>,
    pub peer: ExchangePeer,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reconnect_keeps_lan_ahead_of_cached_relay() {
        let lan = AccountRoute::Lan { host: "192.168.1.2".parse().unwrap(), port: 5908 };
        let other = AccountRoute::Lan { host: "192.168.1.3".parse().unwrap(), port: 5908 };
        let relay = AccountRoute::Relay(AccountRelayRoute {
            traffic: None,
            owned: None,
            selected_node: None,
            exchange: None,
            relay_attempt: None,
            mux1: false,
            node: "r1".into(),
            endpoint: "tls://127.0.0.1:7443".into(),
            cert_sha256: None,
            device_id: Uuid::nil(),
            udp: Some(true),
        });
        let routes = [lan, other.clone(), relay.clone()];
        assert_eq!(relay.reconnect_position(&routes), None);
        assert_eq!(other.reconnect_position(&routes), Some(1));
        assert_eq!(relay.reconnect_position(&routes[2..]), Some(0));
    }

    #[test]
    fn account_address_canonicalizes_user_input() {
        let id = parse_account_address("QD:123-004 009 ").unwrap().unwrap();
        assert_eq!(account_address(id), "qd:123004009");
        assert_eq!(id.grouped(), "123 004 009");
        assert_eq!(parse_account_address("192.168.1.2").unwrap(), None);
        assert!(parse_account_address("qd:012345678").is_err());
        assert!(parse_account_address("qd:123\t456789").is_err());
        assert!(crate::invitation::ConnectionInvitation::new(&account_address(id), 5908, &PairingKey::generate().unwrap()).is_err());
    }

    #[test]
    fn route_plan_decodes_the_kernel_shape() {
        let plan: RoutePlan = serde_json::from_value(serde_json::json!({
            "mode": "account",
            "target": {"uuid": "226f289c-1bb9-43b9-b96f-c56287ecaf60", "nid": 987654321, "name": "客厅电脑", "platform": "windows"},
            "routes": [
                {"kind": "lan", "host": "192.168.1.9", "port": 5908},
                {"kind": "publicDirect", "host": "desk.example.com", "port": 5908}
            ]
        }))
        .unwrap();
        let RoutePlan::Account { target, routes } = plan else { panic!("expected an account plan") };
        assert_eq!(target.nid.grouped(), "987 654 321");
        assert!(matches!(routes.as_slice(), [AccountRoute::Lan { port: 5908, .. }, AccountRoute::PublicDirect { port: 5908, .. }]));
    }

    #[test]
    fn decodes_an_id_plan_before_the_host_certificate_is_known() {
        let session = "s_AAAAAAAAAAAAAAAAAAAAAA";
        let reply = serde_json::json!({
            "mode": "code",
            "session": session,
            "target": {"uuid": "", "nid": 987654321, "name": "客厅电脑", "platform": "windows"},
            "routes": [{
                "kind": "relay", "node": "r1", "endpoint": "tls://127.0.0.1:7443", "certSHA256": null,
                "deviceID": "226f289c-1bb9-43b9-b96f-c56287ecaf60", "ticket": "synthetic-ticket", "udp": true
            }]
        });
        let plan: RoutePlan = serde_json::from_value(reply).unwrap();
        assert!(!format!("{plan:?}").contains("synthetic-ticket"));
        let RoutePlan::Code { session: id, target, routes } = plan else { panic!("expected an ID plan") };
        assert_eq!(id.as_str(), session);
        assert_eq!(serde_json::to_value(id).unwrap(), session);
        assert_eq!(target.nid.grouped(), "987 654 321");
        assert!(matches!(routes.as_slice(), [AccountRoute::Relay(AccountRelayRoute { udp: Some(true), .. })]));
        assert!(SessionId::try_from("s_AAAAAAAAAAAAAAAAAAAAAB".to_owned()).is_err());
    }
}

/// Resolves the published public address. A name that resolves to nothing public is refused, so a
/// published name cannot steer the viewer to an address on its own network.
pub async fn resolve_public_direct(host: &str, port: u16) -> Result<SocketAddr> {
    let unreachable = || DeskError::Network("公网直连地址无法解析".into());
    if port == 0 {
        return Err(DeskError::invalid("对端公网端口无效"));
    }
    let lookup = tokio::time::timeout(std::time::Duration::from_millis(1500), tokio::net::lookup_host((host, port)))
        .await
        .map_err(|_| unreachable())?
        .map_err(|_| unreachable())?;
    let mut addresses: Vec<SocketAddr> = lookup.filter(|address| public_address(address.ip())).collect();
    addresses.sort_by_key(|address| address.is_ipv6());
    addresses.into_iter().next().ok_or_else(unreachable)
}

fn public_address(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => {
            let [a, b, ..] = ip.octets();
            !(ip.is_unspecified()
                || ip.is_loopback()
                || ip.is_private()
                || ip.is_link_local()
                || ip.is_multicast()
                || ip.is_broadcast()
                || a == 0
                || a >= 240
                || a == 100 && (64..128).contains(&b)
                || a == 198 && (18..20).contains(&b))
        }
        IpAddr::V6(ip) => ip.to_ipv4_mapped().is_none() && ip.segments()[0] & 0xe000 == 0x2000,
    }
}

#[cfg(test)]
mod public_direct_tests {
    use super::*;

    #[test]
    fn decodes_the_kernel_route() {
        let route: AccountRoute = serde_json::from_str(r#"{"kind":"publicDirect","host":"desk.example.com","port":5900}"#).unwrap();
        assert_eq!(route, AccountRoute::PublicDirect { host: "desk.example.com".into(), port: 5900 });
    }

    #[tokio::test]
    async fn refuses_addresses_that_are_not_public() {
        assert_eq!(resolve_public_direct("8.8.8.8", 5900).await.unwrap(), "8.8.8.8:5900".parse().unwrap());
        for host in ["127.0.0.1", "10.0.0.2", "192.168.1.9", "100.64.0.1", "169.254.1.1", "::1", "fe80::1", "fd00::1", "::ffff:8.8.8.8"] {
            assert!(resolve_public_direct(host, 5900).await.is_err(), "{host}");
        }
        assert!(resolve_public_direct("8.8.8.8", 0).await.is_err());
    }
}
