//! Direct tools authenticate with the entered pairing key and a role-specific ALPN.
//! ID credentials never fall back to a pairing-key connection.
use super::account::Membership;
use super::file_viewer::history::Target;
use crate::win::account::AccountSlot;
use crate::win::account_routes::ViewerToolsRoute;
use crate::win::account_synced_relay::{self, Reference};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::outbound_proxy::{self, Scope};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::relay::hmac_sha256;
use quietdesk_core::tls::{self, SecureStream};
use quietdesk_core::traffic::Tool;
use std::sync::Arc;
use std::time::Duration;

#[derive(Clone)]
pub(super) struct Paired {
    key: PairingKey,
    target: Target,
    destination: Destination,
}

#[derive(Clone)]
enum Destination {
    Direct(String, u16),
    Owned(Box<account_synced_relay::Target>),
}

impl Paired {
    pub(in crate::win) fn direct(address: String, port: u16, key: PairingKey) -> Result<Self> {
        if port == 0
            || address.is_empty()
            || address.contains(['@', '/', '\\', '?', '#'])
            || address.contains(char::is_whitespace)
            || address.contains(char::is_control)
            || address.contains(':') && address.parse::<std::net::Ipv6Addr>().is_err()
        {
            return Err(DeskError::invalid("无效设备地址"));
        }
        // History can be recovered only from a new authenticated session for
        // the exact endpoint and key. Store neither the code nor a dial string.
        let binding = hmac_sha256(key.bytes(), format!("QuietDesk local files v1\0{}\0{port}", address.to_lowercase()).as_bytes());
        Ok(Self { target: Target::Paired { owner: None, binding }, key, destination: Destination::Direct(address, port) })
    }

    pub(in crate::win) fn owned(slot: AccountSlot, member: Membership, node: Reference, key: PairingKey) -> Result<Self> {
        let mut input = b"QuietDesk private relay files v1\0".to_vec();
        input.extend(serde_json::to_vec(&node).map_err(|_| DeskError::invalid("中继设备标识无效"))?);
        let binding = hmac_sha256(key.bytes(), &input);
        let target = account_synced_relay::Target::new(slot, node)?;
        Ok(Self { target: Target::Paired { owner: Some(member), binding }, key, destination: Destination::Owned(Box::new(target)) })
    }

    pub(super) fn owner(&self) -> Option<Membership> {
        match &self.target {
            Target::Paired { owner, .. } => owner.clone(),
            Target::Account { member, .. } => Some(member.clone()),
        }
    }

    pub(super) async fn open(self) -> Result<ToolRoute> {
        let endpoint = match self.destination {
            Destination::Direct(address, port) => Transport::Direct(address, port),
            Destination::Owned(node) => Transport::Owned(Arc::new(node.tools().await?)),
        };
        Ok(ToolRoute::Paired { endpoint, key: self.key, target: self.target })
    }
}

#[derive(Clone)]
pub(super) enum Transport {
    Direct(String, u16),
    Owned(Arc<account_synced_relay::Connection>),
}

#[derive(Clone)]
pub(super) enum ToolRoute {
    Account(Arc<ViewerToolsRoute>),
    Paired { endpoint: Transport, key: PairingKey, target: Target },
}
impl ToolRoute {
    pub fn account(route: ViewerToolsRoute) -> Self {
        Self::Account(Arc::new(route))
    }

    pub fn file_history_target(&self) -> Option<Target> {
        match self {
            Self::Account(account) => account.file_history_target(),
            Self::Paired { target, .. } => Some(target.clone()),
        }
    }

    pub fn active(&self) -> bool {
        match self {
            Self::Account(account) => account.active(),
            Self::Paired { endpoint: Transport::Owned(connection), .. } => connection.active(),
            _ => true,
        }
    }

    pub async fn closed(&self) {
        match self {
            Self::Account(account) => account.closed().await,
            Self::Paired { endpoint: Transport::Owned(connection), .. } => connection.withdrawn().await,
            _ => std::future::pending().await,
        }
    }

    pub fn transfer_price(&self) -> Option<quietdesk_workspace_protocol::rpc::TransferPrice> {
        if let Self::Account(account) = self { account.transfer_price() } else { None }
    }

    pub async fn confirm_traffic(&self, tool: Tool, estimate: Option<u64>) -> Result<()> {
        if let Self::Account(account) = self {
            return account.confirm_traffic(tool, estimate).await;
        }
        if !self.active() {
            return Err(DeskError::invalid("中继授权已变化"));
        }
        Ok(())
    }

    pub async fn connect_files(&self) -> Result<SecureStream> {
        self.connect(Tool::Files).await
    }

    pub async fn connect_mapping(&self) -> Result<SecureStream> {
        self.connect(Tool::Port).await
    }

    async fn connect(&self, tool: Tool) -> Result<SecureStream> {
        let (endpoint, key) = match self {
            Self::Account(account) => {
                return match tool {
                    Tool::Files => account.connect_files().await,
                    Tool::Port => account.connect_mapping().await,
                };
            }
            Self::Paired { endpoint, key, .. } => (endpoint, key),
        };
        if !self.active() {
            return Err(DeskError::invalid("中继授权已变化"));
        }
        let tcp = match endpoint {
            Transport::Direct(address, port) => outbound_proxy::connect(Scope::Direct, address, *port, Duration::from_secs(8)).await?,
            Transport::Owned(connection) => connection.bridge.connect_tcp().await?,
        };
        let stream = match tool {
            Tool::Files => tls::connect_files_on(tcp, key).await?,
            Tool::Port => tls::connect_port_mapping_on(tcp, key).await?,
        };
        if !self.active() {
            return Err(DeskError::invalid("中继授权已变化"));
        }
        Ok(stream)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn direct_history_is_bound_to_the_pairing_and_target_without_storing_the_code() {
        let key = PairingKey::generate().unwrap();
        let target = Paired::direct("test.invalid".into(), 5908, key.clone()).unwrap().target;
        let saved = serde_json::to_string(&target).unwrap();
        assert!(!saved.contains(&key.code()) && !saved.contains("test.invalid"));
        assert!(serde_json::from_str::<Target>(&saved).unwrap() == target);
        assert!(Paired::direct("test.invalid".into(), 5908, key.clone()).unwrap().target == target);
        assert!(Paired::direct("test.invalid".into(), 5909, key.clone()).unwrap().target != target);
        assert!(Paired::direct("test.invalid".into(), 5908, PairingKey::generate().unwrap()).unwrap().target != target);
        assert!(Paired::direct("quietdesk://id".into(), 5908, key).is_err());
    }
}
