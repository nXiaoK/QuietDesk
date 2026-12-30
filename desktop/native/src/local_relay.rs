//! The node editor and transport shared by both native workspaces.
//! Only opaque, source-scoped IDs and public metadata cross the UI boundary.
use quietdesk_core::error::{DeskError, Result as NativeResult};
use quietdesk_core::relay::{
    RelayCredential, RelayEndpoint, RelayNodeCertificate, RelayNodeInspection, RelayPeerAssistMode,
    RelayTrust, RelayViewerBridge, RelayViewerConfig, inspect_relay_node, parse_access_key,
};
use quietdesk_workspace_protocol::rpc::{self, Failure, Operation, RelayStep};
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::sync::oneshot;
use uuid::Uuid;

type Ui<T = ()> = Result<T, Failure>;

pub fn row_id(id: &str, synced: bool) -> String {
    if synced {
        format!("account:{id}")
    } else {
        format!("local:{id}")
    }
}

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}

/// Only serialized over the inherited viewer channel or into a private local
/// store. No access keys are ever projected into a workbench document.
#[derive(Clone, serde::Deserialize, serde::Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Node {
    pub id: String,
    pub name: String,
    #[serde(deserialize_with = "canonical_address")]
    pub address: String,
    pub pin: Option<String>,
    access: [u8; 32],
    #[serde(default)]
    pub disabled: bool,
}
// Older local stores can contain case variants and expanded IPv6 literals.
// Canonicalize before row comparisons, including restored viewer references.
fn canonical_address<'de, D: serde::Deserializer<'de>>(input: D) -> Result<String, D::Error> {
    let raw = <String as serde::Deserialize>::deserialize(input)?;
    RelayEndpoint::parse(&raw)
        .map(|endpoint| endpoint.address())
        .map_err(serde::de::Error::custom)
}

impl Node {
    pub fn parse(
        id: String,
        name: String,
        address: &str,
        access: &str,
        pin: Option<&str>,
    ) -> NativeResult<Self> {
        let endpoint = RelayEndpoint::parse(address)?;
        let pin = pin.map(str::trim).filter(|s| !s.is_empty());
        RelayTrust::from_fingerprint(pin)?;
        Ok(Self {
            id,
            name,
            address: endpoint.address(),
            pin: pin.map(str::to_ascii_lowercase),
            access: parse_access_key(access)?,
            disabled: false,
        })
    }
    pub fn rename(&self, name: String) -> Self {
        Self {
            name,
            ..self.clone()
        }
    }
    pub fn credential(&self) -> RelayCredential {
        RelayCredential::AccessKey(self.access)
    }
    pub fn trust(&self) -> NativeResult<RelayTrust> {
        RelayTrust::from_fingerprint(self.pin.as_deref())
    }
    pub fn endpoint(&self) -> NativeResult<RelayEndpoint> {
        RelayEndpoint::parse(&self.address)
    }
    pub async fn inspect(&self, id: Option<Uuid>) -> NativeResult<RelayNodeInspection> {
        inspect_relay_node(&self.endpoint()?, &self.credential(), &self.trust()?, id).await
    }
    pub async fn connect(
        &self,
        id: Uuid,
    ) -> NativeResult<(tokio::net::TcpStream, RelayViewerBridge)> {
        let relay = self.bridge(id).await?;
        let stream = relay.connect_tcp().await?;
        Ok((stream, relay))
    }
    pub async fn bridge(&self, id: Uuid) -> NativeResult<RelayViewerBridge> {
        if self.disabled || id.is_nil() {
            return Err(DeskError::invalid("Invalid relay device"));
        }
        let config = RelayViewerConfig {
            endpoint: self.endpoint()?,
            credential: self.credential(),
            trust: self.trust()?,
            device_id: id,
            udp_enabled: false,
            peer_assist: RelayPeerAssistMode::Off,
            on_peer_path: None,
        };
        RelayViewerBridge::start(config).await
    }
}
pub type Candidate = (String, i64);
pub struct Editor {
    pub view: rpc::RelayEditor,
    source: Option<Node>,
    pending: Option<oneshot::Receiver<NativeResult<Option<Candidate>>>>,
    task: Option<tokio::task::JoinHandle<()>>,
}
impl Drop for Editor {
    fn drop(&mut self) {
        self.stop()
    }
}

impl Editor {
    pub fn new(source: Option<Node>, manual_pin: bool) -> Self {
        let view = rpc::RelayEditor {
            adding: source.is_none(),
            manual_pin: Some(manual_pin),
            name: source.as_ref().map(|n| n.name.clone()).unwrap_or_default(),
            address: source
                .as_ref()
                .map(|n| n.address.clone())
                .unwrap_or_default(),
            endpoint: None,
            trust: None,
            candidate: None,
            expires: None,
            fetching: false,
        };
        Self {
            source,
            view,
            pending: None,
            task: None,
        }
    }
    fn stop(&mut self) {
        if let Some(task) = self.task.take() {
            task.abort()
        }
        self.pending = None;
        self.view.fetching = false;
    }
    fn discard(&mut self) {
        self.stop();
        self.view.candidate = None;
        self.view.expires = None;
    }
    fn address(&mut self, form: rpc::RelayAddress, en: bool) -> Ui {
        if self.view.endpoint.is_some() {
            return Err("stale".into());
        }
        let name = form.name.trim();
        if name.chars().count() > 64 || name.chars().any(|c|c.is_control() || matches!(c,'\u{061c}'|'\u{200e}'|'\u{200f}'|'\u{2028}'..='\u{202e}'|'\u{2066}'..='\u{2069}')) {
            return Err(Failure::field(
                "name",
                if en {
                    "Use up to 64 visible characters."
                } else {
                    "请输入 64 个字符以内的节点名。"
                },
            ));
        }
        let endpoint = RelayEndpoint::parse(&form.address)
            .map_err(|_| {
                Failure::field(
                    "address",
                    if en {
                        "Check the relay host and port."
                    } else {
                        "请检查中继地址和端口。"
                    },
                )
            })?
            .address();
        self.view.name = if name.is_empty() {
            endpoint.clone()
        } else {
            name.to_string()
        };
        self.view.address = endpoint.clone();
        self.view.trust = self
            .source
            .as_ref()
            .filter(|n| n.address == endpoint)
            .and_then(|n| n.pin.clone());
        self.view.endpoint = Some(endpoint);
        Ok(())
    }
    fn inspect(
        &mut self,
        import: bool,
        spawn: impl FnOnce(RelayEndpoint, bool, Sender) -> tokio::task::JoinHandle<()>,
    ) -> Ui {
        if import && self.view.manual_pin == Some(true) {
            return Err("stale".into());
        }
        let address = self.view.endpoint.clone().ok_or("stale")?;
        let endpoint = RelayEndpoint::parse(&address).map_err(|_| "stale")?;
        let (tx, rx) = oneshot::channel();
        self.pending = Some(rx);
        self.view.fetching = true;
        self.task = Some(spawn(endpoint, import, tx));
        Ok(())
    }
    pub fn poll(&mut self, en: bool) -> Option<String> {
        let receiver = self.pending.as_mut()?;
        let result = match receiver.try_recv() {
            Ok(value) => value,
            Err(oneshot::error::TryRecvError::Empty) => return None,
            Err(_) => Err(DeskError::invalid("Interrupted")),
        };
        self.stop();
        match result {
            Ok(Some((pin, date))) => {
                self.view.candidate = Some(pin);
                self.view.expires = Some(date);
                None
            }
            Ok(None) => None,
            Err(_) => Some(
                if en {
                    "Cannot verify this certificate for the selected endpoint."
                } else {
                    "无法验证证书，请检查主机名、证书有效期和文件格式。"
                }
                .into(),
            ),
        }
    }
    fn finish(&self, input: &rpc::RelaySecret, en: bool) -> Ui<Node> {
        let access = &input.access;
        let trust = match input
            .fingerprint
            .as_deref()
            .map(str::trim)
            .filter(|v| !v.is_empty())
        {
            Some(pin) if self.view.manual_pin == Some(true) => {
                RelayTrust::from_fingerprint(Some(pin)).map_err(|_| {
                    Failure::field(
                        "fingerprint",
                        if en {
                            "Enter 64 hexadecimal digits."
                        } else {
                            "请输入 64 位十六进制指纹。"
                        },
                    )
                })?;
                Some(pin)
            }
            Some(_) => return Err("stale".into()),
            None => self.view.trust.as_deref(),
        };
        let endpoint = self.view.endpoint.as_ref().ok_or("stale")?;
        if self.view.fetching || self.view.candidate.is_some() {
            return Err("stale".into());
        }
        if access.trim().is_empty()
            && let Some(source) = &self.source
            && &source.address == endpoint
            && match (source.pin.as_deref(), trust) {
                (Some(saved), Some(pin)) => saved.eq_ignore_ascii_case(pin),
                (None, None) => true,
                _ => false,
            }
        {
            return Ok(source.rename(self.view.name.clone()));
        }
        let id = self
            .source
            .as_ref()
            .map(|v| v.id.clone())
            .unwrap_or_else(|| Uuid::new_v4().to_string());
        Node::parse(id, self.view.name.clone(), endpoint, access, trust)
            .map(|mut node| {
                node.disabled = self.source.as_ref().is_some_and(|s| s.disabled);
                node
            })
            .map_err(|_| {
                Failure::field(
                    "access",
                    if en {
                        "Enter the access code for this endpoint and trust setting."
                    } else {
                        "请为当前地址及证书信任设置填写有效接入码。"
                    },
                )
            })
    }
}

pub fn check_certificate(
    certificate: RelayNodeCertificate,
    endpoint: &RelayEndpoint,
) -> NativeResult<Option<Candidate>> {
    let invalid = || DeskError::invalid("Invalid certificate");
    certificate.validate_for(endpoint)?;
    let x509 = certificate.to_x509()?;
    let origin = openssl::asn1::Asn1Time::from_unix(0).map_err(|_| invalid())?;
    let left = origin.diff(x509.not_after()).map_err(|_| invalid())?;
    let expires = i64::from(left.days) * 86400 + i64::from(left.secs);
    if expires <= now() {
        return Err(invalid());
    }
    Ok(Some((
        certificate.fingerprint_sha256().replace(':', ""),
        expires,
    )))
}

type Sender = oneshot::Sender<NativeResult<Option<Candidate>>>;

pub fn edit(
    open: &mut Option<Editor>,
    draft: &mut Vec<Node>,
    op: Operation,
    en: bool,
    spawn: impl FnOnce(RelayEndpoint, bool, Sender) -> tokio::task::JoinHandle<()>,
) -> Ui<bool> {
    let editor = open.as_mut().ok_or("stale")?;
    match op {
        Operation::SetRelayAddress(input) => editor.address(input, en)?,
        Operation::StoreRelay(input) => {
            let node = editor.finish(&input, en)?;
            if draft
                .iter()
                .any(|n| n.id != node.id && n.address == node.address)
            {
                return Err(Failure::field(
                    "address",
                    if en {
                        "This relay is already saved."
                    } else {
                        "中继节点地址重复。"
                    },
                ));
            }
            if let Some(saved) = draft.iter_mut().find(|n| n.id == node.id) {
                *saved = node
            } else {
                check_capacity(draft, en)?;
                draft.push(node)
            }
            *open = None;
            return Ok(true);
        }
        Operation::ChangeRelay(input) => match input.action {
            RelayStep::CancelEdit => *open = None,
            RelayStep::ReturnToAddress => {
                editor.discard();
                editor.view.endpoint = None;
            }
            RelayStep::StopProbe if editor.pending.is_some() => editor.stop(),
            RelayStep::DiscardCertificate if editor.view.candidate.is_some() => editor.discard(),
            RelayStep::AcceptCertificate
                if input.id.is_some()
                    && input.id == editor.view.candidate
                    && editor.view.expires.is_some_and(|t| t > now()) =>
            {
                editor.view.trust = editor.view.candidate.take();
                editor.discard();
            }
            _ if editor.pending.is_some() || editor.view.candidate.is_some() => {
                return Err("busy".into());
            }
            RelayStep::SystemTrust => editor.view.trust = None,
            RelayStep::FetchCertificate | RelayStep::ImportCertificate => {
                editor.inspect(input.action == RelayStep::ImportCertificate, spawn)?
            }
            _ => return Err("stale".into()),
        },
        _ => return Err("stale".into()),
    }
    Ok(false)
}

fn check_capacity(draft: &[Node], en: bool) -> Ui {
    if draft.len() >= 8 {
        return Err(Failure::reason(if en {
            "You can save up to 8 local relays. Remove one before adding another."
        } else {
            "最多可保存 8 个本机中继，请先移除一个再添加。"
        }));
    }
    Ok(())
}

/// A row key in the settings page is never an account node identifier.
pub fn modify(
    draft: &mut Vec<Node>,
    editor: &mut Option<Editor>,
    action: RelayStep,
    id: Option<&str>,
    manual_pin: bool,
    en: bool,
) -> Ui<bool> {
    if editor.is_some() {
        return Err("busy".into());
    }
    if action == RelayStep::Add && id.is_none() {
        check_capacity(draft, en)?;
        *editor = Some(Editor::new(None, manual_pin));
        return Ok(false);
    }
    let local = id.and_then(|v| v.strip_prefix("local:")).ok_or("stale")?;
    let index = draft
        .iter()
        .position(|node| node.id == local)
        .ok_or("stale")?;
    match action {
        RelayStep::Edit => {
            *editor = Some(Editor::new(Some(draft[index].clone()), manual_pin));
            return Ok(false);
        }
        RelayStep::Toggle => draft[index].disabled = !draft[index].disabled,
        RelayStep::Remove => {
            draft.remove(index);
        }
        _ => return Err("stale".into()),
    }
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn full_list_explains_the_limit_and_still_allows_edits() {
        let mut draft: Vec<Node> = (0..8)
            .map(|index| {
                Node::parse(
                    index.to_string(),
                    "Relay".into(),
                    &format!("relay{index}.invalid"),
                    &"ab".repeat(32),
                    None,
                )
                .unwrap()
            })
            .collect();
        let mut open = None;
        for en in [false, true] {
            let error = modify(&mut draft, &mut open, RelayStep::Add, None, true, en).unwrap_err();
            assert_eq!(error.code, "failed");
            assert!(error.message.unwrap().contains(if en {
                "8 local relays"
            } else {
                "8 个本机中继"
            }));
            assert!(open.is_none());
        }
        assert!(
            modify(
                &mut draft,
                &mut open,
                RelayStep::Edit,
                Some("local:0"),
                true,
                false
            )
            .is_ok()
        );
        assert!(open.is_some());
    }

    #[test]
    fn restored_endpoint_cannot_bypass_duplicate_check() {
        let access = "11".repeat(32);
        let mut stored =
            Node::parse("1".into(), "old".into(), "relay.invalid", &access, None).unwrap();
        stored.address = "tls://RELAY.invalid.:443".into();
        let mut draft: Vec<Node> = serde_json::from_value(serde_json::json!([stored])).unwrap();
        assert_eq!(draft[0].address, "tls://relay.invalid:443");
        let mut open = Some(Editor::new(None, true));
        open.as_mut()
            .unwrap()
            .address(
                rpc::RelayAddress {
                    name: "new".into(),
                    address: "relay.invalid".into(),
                },
                true,
            )
            .unwrap_or_else(|_| panic!("valid endpoint refused"));
        let save = Operation::StoreRelay(rpc::RelaySecret {
            access,
            fingerprint: None,
        });
        assert!(edit(&mut open, &mut draft, save, true, |_, _, _| unreachable!()).is_err());
        assert_eq!(draft.len(), 1);
    }

    #[test]
    fn editor_keeps_credentials_scoped_and_disabled_across_edits() {
        let mut draft = vec![];
        let mut open = None;
        let modify =
            |draft: &mut Vec<Node>, open: &mut Option<Editor>, action, id: Option<&str>| {
                super::modify(draft, open, action, id, true, true)
            };
        let edit = |open: &mut Option<Editor>, draft: &mut Vec<Node>, op| {
            super::edit(open, draft, op, true, |_, _, _| unreachable!())
        };
        let address = |addr: &str| {
            Operation::SetRelayAddress(rpc::RelayAddress {
                name: "local".into(),
                address: addr.into(),
            })
        };
        let save = |secret: &str, pin: Option<String>| {
            Operation::StoreRelay(rpc::RelaySecret {
                access: secret.into(),
                fingerprint: pin,
            })
        };
        let endpoint = "tls://relay.invalid:443";
        let pin = "ab".repeat(32);
        let secret = "42".repeat(32);
        assert!(modify(&mut draft, &mut open, RelayStep::Add, None).is_ok());
        assert!(edit(&mut open, &mut draft, address(endpoint)).is_ok());
        assert!(edit(&mut open, &mut draft, save(&secret, Some("bad".into()))).is_err());
        assert!(
            edit(
                &mut open,
                &mut draft,
                save(&secret, Some(pin.to_ascii_uppercase()))
            )
            .is_ok()
        );
        assert_eq!(draft[0].pin.as_ref(), Some(&pin));
        let id = row_id(&draft[0].id, false);
        assert!(
            modify(
                &mut draft,
                &mut open,
                RelayStep::Remove,
                Some(&row_id(id.strip_prefix("local:").unwrap(), true))
            )
            .is_err()
        );
        assert!(
            modify(&mut draft, &mut open, RelayStep::Toggle, Some(&id)).is_ok()
                && draft[0].disabled
        );
        assert!(modify(&mut draft, &mut open, RelayStep::Edit, Some(&id)).is_ok());
        assert!(edit(&mut open, &mut draft, address(endpoint)).is_ok());
        assert!(
            !serde_json::to_string(&open.as_ref().unwrap().view)
                .unwrap()
                .contains(&secret)
        );
        assert!(edit(&mut open, &mut draft, save("", Some("22".repeat(32)))).is_err());
        assert!(
            edit(
                &mut open,
                &mut draft,
                save("", Some(pin.to_ascii_uppercase()))
            )
            .is_ok()
        );
        assert!(modify(&mut draft, &mut open, RelayStep::Edit, Some(&id)).is_ok());
        assert!(edit(&mut open, &mut draft, address(endpoint)).is_ok());
        assert!(edit(&mut open, &mut draft, save("", None)).is_ok());
        assert!(draft[0].disabled && draft[0].pin == Some(pin));
        assert!(
            modify(&mut draft, &mut open, RelayStep::Remove, Some(&id)).is_ok() && draft.is_empty()
        );
    }
}
