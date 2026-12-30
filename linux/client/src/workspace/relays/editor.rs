use super::*;
use quietdesk_core::{
    error::{DeskError, Result as NativeResult},
    relay::{RelayNodeCertificate, probe_relay_certificate},
};
use std::io::Read;

type Candidate = (String, i64);
pub(super) struct Editor {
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
    pub fn new(source: Option<Node>) -> Self {
        let view = rpc::RelayEditor {
            adding: source.is_none(),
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
        if name.chars().count() > 64 || clean(&json!(name)) != name {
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
    fn inspect(&mut self, import: bool, en: bool) -> Ui {
        let address = self.view.endpoint.clone().ok_or("stale")?;
        let endpoint = RelayEndpoint::parse(&address).map_err(|_| "stale")?;
        let (tx, rx) = oneshot::channel();
        self.pending = Some(rx);
        self.view.fetching = true;
        self.task = Some(tokio::task::spawn_local(async move {
            let _ = tx.send(candidate(endpoint, import, en).await);
        }));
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
    fn finish(&self, access: &str, en: bool) -> Ui<Node> {
        let endpoint = self.view.endpoint.as_ref().ok_or("stale")?;
        if self.view.fetching || self.view.candidate.is_some() {
            return Err("stale".into());
        }
        if access.trim().is_empty()
            && let Some(source) = &self.source
            && &source.address == endpoint
            && source.pin == self.view.trust
        {
            return Ok(source.rename(self.view.name.clone()));
        }
        let id = self
            .source
            .as_ref()
            .map(|v| v.id.clone())
            .unwrap_or_else(token);
        Node::parse(
            id,
            self.view.name.clone(),
            endpoint,
            access,
            self.view.trust.as_deref(),
        )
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

async fn candidate(
    endpoint: RelayEndpoint,
    import: bool,
    en: bool,
) -> NativeResult<Option<Candidate>> {
    let invalid = || DeskError::invalid("Invalid certificate");
    let certificate = if import {
        let mut sources = files::picker::sources(None, en).await?;
        if sources.is_empty() {
            return Ok(None);
        }
        if sources.len() != 1 {
            return Err(invalid());
        }
        let source = sources.remove(0);
        quietdesk_desktop_native::transfer::disk(move || {
            let mut bytes = vec![];
            source
                .file
                .as_ref()
                .take(256 * 1024 + 1)
                .read_to_end(&mut bytes)?;
            RelayNodeCertificate::from_bytes(&bytes)
        })
        .await?
    } else {
        probe_relay_certificate(&endpoint).await?
    };
    certificate.validate_for(&endpoint)?;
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
impl Relays {
    pub fn change_editor(&mut self, op: Operation, en: bool) -> Ui {
        let editor = self.editor.as_mut().ok_or("stale")?;
        match op {
            Operation::SetRelayAddress(input) => editor.address(input, en)?,
            Operation::StoreRelay(input) => {
                let node = editor.finish(&input.access, en)?;
                if self
                    .draft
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
                if let Some(saved) = self.draft.iter_mut().find(|n| n.id == node.id) {
                    *saved = node
                } else {
                    if self.draft.len() >= 8 {
                        return Err("busy".into());
                    }
                    self.draft.push(node)
                }
                self.editor = None;
                self.changed = true;
            }
            Operation::ChangeRelay(input) => match input.action {
                RelayStep::CancelEdit => self.editor = None,
                RelayStep::ReturnToAddress => {
                    editor.discard();
                    editor.view.endpoint = None;
                }
                RelayStep::StopProbe if editor.pending.is_some() => editor.stop(),
                RelayStep::DiscardCertificate if editor.view.candidate.is_some() => {
                    editor.discard()
                }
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
                    editor.inspect(input.action == RelayStep::ImportCertificate, en)?
                }
                _ => return Err("stale".into()),
            },
            _ => return Err("stale".into()),
        }
        Ok(())
    }
}
