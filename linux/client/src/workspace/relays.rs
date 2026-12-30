//! Manual relay credentials remain local. Synchronized credentials are
//! replaced with the current account snapshot and cannot be edited here.
use super::*;
use crate::desktop::relay::Node;
use quietdesk_core::{
    PairingKey,
    relay::{
        RelayEndpoint, RelayHostConfig, RelayHostRegistration, RelayHostStatus,
        RelayNodeInspection, RelayPeerAssistMode, RelayTrust, parse_access_key,
    },
};
use rpc::{Operation, RelayStep};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use tokio::sync::oneshot;

mod editor;
use quietdesk_desktop_native::local_relay::{Editor, modify, row_id};
const FILE: &str = "local-relays.qdv";
type Ui<T = ()> = Result<T, Failure>;

#[derive(Clone, Serialize, Deserialize)]
struct Identity {
    account: Option<Owner>,
    id: Uuid,
    key: [u8; 32],
    enabled: bool,
}
impl Identity {
    fn new(account: Option<Owner>) -> Ui<Self> {
        let mut key = [0; 32];
        openssl::rand::rand_bytes(&mut key).map_err(|_| "failed")?;
        Ok(Self {
            account,
            id: Uuid::new_v4(),
            key,
            enabled: false,
        })
    }
}
#[derive(Default, Clone, Serialize, Deserialize)]
struct Settings {
    local: Vec<Node>,
    identities: Vec<Identity>,
}
struct Live {
    port: u16,
    identity: Uuid,
    node: Node,
    host: RelayHostRegistration,
}
struct Sample {
    synced: bool,
    source: Node,
    measurement: Option<RelayNodeInspection>,
}
struct Check {
    receiver: oneshot::Receiver<Vec<Sample>>,
    task: tokio::task::JoinHandle<()>,
}
impl Drop for Check {
    fn drop(&mut self) {
        self.task.abort()
    }
}
#[derive(Default)]
pub(super) struct Relays {
    blocked: bool,
    settings: Settings,
    synced: Vec<Node>,
    live: Vec<Live>,
    interrupted: bool,
    owner: Option<Owner>,
    draft: Vec<Node>,
    pending: Option<Check>,
    samples: HashMap<String, Sample>,
    editor: Option<Editor>,
    changed: bool,
}

pub(super) fn synced(state: &Value) -> Vec<Node> {
    let mut nodes: Vec<Node> = vec![];
    for value in state["relayConfigs"]
        .as_array()
        .into_iter()
        .flatten()
        .take(8)
    {
        let parse = || {
            Node::parse(
                value["id"].as_str()?.to_owned(),
                clean(&value["name"]),
                value["address"].as_str()?,
                value["accessKey"].as_str()?,
                value["certSHA256"].as_str(),
            )
            .ok()
        };
        if let Some(node) = parse()
            && !node.id.is_empty()
            && !nodes
                .iter()
                .any(|n| n.id == node.id || n.address == node.address)
        {
            nodes.push(node);
        }
    }
    nodes
}

impl Relays {
    pub fn load(dir: &std::path::Path) -> Self {
        let stored = private::load::<Settings>(dir, FILE);
        let blocked = stored.is_err();
        let mut settings = stored.unwrap_or_default();
        if !settings.local.iter().any(|node| !node.disabled) {
            for identity in settings
                .identities
                .iter_mut()
                .filter(|id| id.account.is_none())
            {
                identity.enabled = false;
            }
        }
        Self {
            blocked,
            settings,
            ..Default::default()
        }
    }
    pub fn leave(&mut self) {
        self.editor = None;
        self.pending = None;
        self.draft.clear();
        self.samples.clear();
        self.changed = false;
    }
    pub fn enter(&mut self) {
        self.draft = self.settings.local.clone();
    }
    fn identity(&self, synced: bool) -> Option<&Identity> {
        let owner = if synced {
            Some(self.owner.as_ref()?)
        } else {
            None
        };
        self.settings
            .identities
            .iter()
            .find(|i| i.account.as_ref() == owner)
    }
    // Launchers and account viewers may only resolve account-owned references.
    pub fn available(&self) -> &[Node] {
        &self.synced
    }
    pub fn saved_local_target(&self, endpoint: &Endpoint) -> bool {
        matches!(endpoint,Endpoint::Relay{node,synced:false,..} if self.settings.local.contains(node))
    }

    pub fn benchmark_nodes(&self) -> impl Iterator<Item = (String, &Node)> {
        self.settings
            .local
            .iter()
            .filter(|n| !n.disabled)
            .map(|n| (row_id(&n.id, false), n))
            .chain(self.synced.iter().map(|n| (row_id(&n.id, true), n)))
    }
    fn displayed(&self) -> impl Iterator<Item = (bool, &Node)> {
        self.draft
            .iter()
            .map(|n| (false, n))
            .chain(self.synced.iter().map(|n| (true, n)))
    }
    pub fn update(&mut self, inventory: &Inventory) {
        if self.owner != inventory.context.owner {
            self.pending = None;
            self.samples.retain(|_, s| !s.synced);
            self.owner = inventory.context.owner.clone();
        }
        self.synced = if self.owner.is_some() {
            synced(&inventory.state)
        } else {
            vec![]
        };
    }
    pub fn reconcile(&mut self, port: Option<u16>) {
        let local = self.identity(false).filter(|v| v.enabled).cloned();
        let account = self
            .identity(true)
            .filter(|v| v.enabled && !self.interrupted)
            .cloned();
        let Some(port) = port else {
            self.live.clear();
            return;
        };
        let active = [(local, &self.settings.local), (account, &self.synced)];
        self.live.retain(|r| {
            r.port == port
                && !r.node.disabled
                && active.iter().any(|(id, nodes)| {
                    id.as_ref().is_some_and(|i| i.id == r.identity) && nodes.contains(&r.node)
                })
        });
        for (identity, nodes) in active {
            let Some(identity) = identity else {
                continue;
            };
            for node in nodes.iter().filter(|node| !node.disabled) {
                if self
                    .live
                    .iter()
                    .any(|r| r.identity == identity.id && r.node.id == node.id)
                {
                    continue;
                }
                let (Ok(endpoint), Ok(trust)) = (node.endpoint(), node.trust()) else {
                    continue;
                };
                let config = RelayHostConfig {
                    endpoint,
                    credential: node.credential(),
                    trust,
                    device_id: identity.id,
                    owner_key: identity.key,
                    local_port: port,
                    peer_assist: RelayPeerAssistMode::Off,
                    on_status: None,
                    on_peer_path: None,
                };
                self.live.push(Live {
                    identity: identity.id,
                    port,
                    node: node.clone(),
                    host: RelayHostRegistration::start(config),
                });
            }
        }
    }
    fn commit(&mut self, dir: &std::path::Path, next: Settings) -> Ui {
        if self.blocked {
            return Err("failed".into());
        }
        private::save(dir, FILE, &next).map_err(|_| "failed")?;
        self.settings = next;
        self.changed = false;
        self.samples.clear();
        Ok(())
    }
    fn settings(
        &mut self,
        dir: &std::path::Path,
        enabled: Option<bool>,
        renew: bool,
        synced: bool,
    ) -> Ui {
        let mut next = self.settings.clone();
        let owner = if synced {
            Some(self.owner.clone().ok_or("stale")?)
        } else {
            None
        };
        if !synced {
            next.local = self.draft.clone();
        }
        if renew {
            next.identities.retain(|v| v.account != owner)
        }
        let identity = if let Some(row) = next.identities.iter_mut().find(|s| s.account == owner) {
            row
        } else {
            next.identities.push(Identity::new(owner)?);
            next.identities.last_mut().unwrap()
        };
        if let Some(value) = enabled {
            identity.enabled = value
        }
        let empty = if synced {
            self.synced.is_empty()
        } else {
            !next.local.iter().any(|node| !node.disabled)
        };
        if empty {
            identity.enabled = false
        }
        self.commit(dir, next)
    }
    fn probe(&mut self, single: Option<&str>) -> Ui {
        if self.pending.is_some() {
            return Err("busy".into());
        }
        let nodes = self
            .displayed()
            .filter(|(cloud, n)| {
                single.map_or(!cloud && !n.disabled, |id| row_id(&n.id, *cloud) == id)
            })
            .map(|(cloud, n)| (cloud, n.clone(), self.identity(cloud).map(|i| i.id)))
            .collect::<Vec<_>>();
        if nodes.is_empty() {
            return Err("stale".into());
        }
        let (tx, receiver) = oneshot::channel();
        let task = tokio::spawn(async move {
            let mut samples = vec![];
            for (synced, source, device) in nodes {
                let measurement = source.inspect(device).await.ok();
                samples.push(Sample {
                    synced,
                    source,
                    measurement,
                });
            }
            let _ = tx.send(samples);
        });
        self.pending = Some(Check { receiver, task });
        Ok(())
    }
    fn poll(&mut self, en: bool) -> Option<String> {
        if let Some(edit) = &mut self.editor {
            return edit.poll(en);
        }
        let check = self.pending.as_mut()?;
        let samples = match check.receiver.try_recv() {
            Ok(values) => values,
            Err(oneshot::error::TryRecvError::Empty) => return None,
            Err(_) => vec![],
        };
        self.pending = None;
        let mut failed = samples.is_empty();
        for row in samples {
            if self
                .displayed()
                .any(|(s, n)| s == row.synced && n == &row.source)
            {
                failed |= row.measurement.is_none();
                self.samples.insert(row_id(&row.source.id, row.synced), row);
            }
        }
        failed.then(|| {
            if en {
                "Some relay checks failed. Verify the node, trust and credentials."
            } else {
                "部分节点检测失败，请核对节点状态、证书和接入码。"
            }
            .into()
        })
    }
    fn view(&self, locked: bool, watch: bool) -> rpc::RelaySettings {
        let current = self.identity(false);
        let enabled = current.is_some_and(|v| v.enabled);
        let account = self.identity(true);
        let synced_enabled = account.is_some_and(|v| v.enabled);
        let nodes = self
            .displayed()
            .map(|(synced, n)| {
                let id = row_id(&n.id, synced);
                let sample = self.samples.get(&id).filter(|s| s.source == *n);
                let info = sample.and_then(|s| s.measurement.as_ref());
                let registered = self
                    .live
                    .iter()
                    .find(|r| {
                        r.node == *n && self.identity(synced).is_some_and(|i| i.id == r.identity)
                    })
                    .map(|s| matches!(s.host.status(), RelayHostStatus::Online))
                    .or_else(|| info.and_then(|v| v.device_online));
                rpc::ConfiguredNode {
                    id,
                    name: n.name.clone(),
                    address: n.address.clone(),
                    synced,
                    disabled: (!synced).then_some(n.disabled),
                    issue: None,
                    registered,
                    connect: !self.changed && !n.disabled,
                    version: info.and_then(|v| v.server_version.clone()),
                    version_status: None,
                    capabilities: info.map(|v| v.capabilities.clone()).unwrap_or_default(),
                    latency: info.map(|v| v.latency_ms),
                    attempts: usize::from(sample.is_some()),
                    failures: usize::from(sample.is_some() && info.is_none()),
                }
            })
            .collect();
        let editable = !self.blocked;
        let locked = locked || self.blocked;
        rpc::RelaySettings {
            local_id: current.map(|v| v.id.to_string()),
            enabled,
            can_toggle: !locked
                && self.pending.is_none()
                && !self.changed
                && (enabled || self.settings.local.iter().any(|n| !n.disabled)),
            synced_id: account.map(|i| i.id.to_string()),
            synced_enabled: self.owner.as_ref().map(|_| synced_enabled),
            can_toggle_synced: self.owner.as_ref().map(|_| {
                !locked
                    && self.pending.is_none()
                    && !self.changed
                    && (synced_enabled || !self.synced.is_empty())
            }),
            editable,
            locked,
            changed: self.changed,
            can_measure: editable
                && self.draft.iter().any(|n| !n.disabled)
                && self.pending.is_none(),
            measuring: self.pending.is_some(),
            view_only: watch,
            nodes,
            editor: self.editor.as_ref().map(|editor| editor.view.clone()),
            manual_dial: true,
        }
    }
}

fn dial(node: Option<&Node>, input: rpc::RelayConnect, en: bool) -> Ui<(Endpoint, String)> {
    let field =
        |key: &str, zh: &str, english: &str| Failure::field(key, if en { english } else { zh });
    let key = PairingKey::parse(&input.code)
        .map_err(|_| field("code", "请检查配对码。", "Check the pairing code."))?;
    let id = input
        .device
        .trim()
        .parse::<Uuid>()
        .ok()
        .filter(|d| !d.is_nil())
        .ok_or_else(|| field("device", "设备标识无效。", "Invalid relay device ID."))?;
    let synced = node.is_some();
    let entry = if let Some(node) = node {
        if Some(&node.id) != input.id.as_ref()
            || input.address.is_some()
            || input.fingerprint.is_some()
            || input.access.is_some()
        {
            return Err("stale".into());
        }
        node.clone()
    } else {
        if input.id.is_some() {
            return Err("stale".into());
        }
        let address = input.address.as_deref().unwrap_or_default();
        let access = input.access.as_deref().unwrap_or_default();
        let pin = input.fingerprint.as_deref().unwrap_or_default().trim();
        let endpoint = RelayEndpoint::parse(address).map_err(|_| {
            field(
                "address",
                "中继地址或端口无效。",
                "Invalid relay address or port.",
            )
        })?;
        parse_access_key(access)
            .map_err(|_| field("access", "接入码无效。", "Invalid access code."))?;
        RelayTrust::from_fingerprint(Some(pin)).map_err(|_| {
            field(
                "fingerprint",
                "请输入 64 位十六进制指纹。",
                "Enter 64 hexadecimal digits.",
            )
        })?;
        Node::parse(token(), endpoint.address(), address, access, Some(pin))
            .map_err(|_| "invalid")?
    };
    let name = entry.name.clone();
    Ok((
        Endpoint::Relay {
            node: Box::new(entry),
            id,
            code: key.code(),
            synced,
        },
        name,
    ))
}

impl Desk {
    pub fn tick_relays(&mut self, changed: bool) {
        if changed {
            let before = self.relays.owner.clone();
            self.relays.update(&self.account);
            if before != self.relays.owner && self.host.live.read().active() {
                self.relays.interrupted = true;
            }
            for viewer in &mut self.viewers {
                if viewer
                    .node
                    .as_ref()
                    .is_some_and(|n| !self.relays.available().contains(n))
                {
                    viewer.end()
                }
            }
        }
        let host = self.host.live.read();
        if !host.running() {
            self.relays.interrupted = false;
        }
        let ip = host.bind.ip();
        let available = host.active()
            && ip.is_ipv4()
            && (ip.is_unspecified() || ip == std::net::Ipv4Addr::LOCALHOST);
        self.relays.reconcile(available.then(|| host.bind.port()));
    }
    pub fn relay_view(&mut self) -> rpc::RelaySettings {
        if let Some(warning) = self.relays.poll(self.prefs.english()) {
            self.warning = Some(warning)
        }
        if self.relays.blocked {
            self.warning = Some(
                self.t(
                    "本机中继记录不可读，已保留原文件。",
                    "Local relay settings are unreadable. The original file is preserved.",
                )
                .into(),
            )
        }
        self.relays.view(
            self.host.live.read().running()
                || self.viewers.iter().any(|viewer| viewer.saved_local_relay),
            self.prefs.watch,
        )
    }
    pub fn launch_node(&mut self, input: rpc::Dial) -> Ui {
        let owner = self.account.context.owner.clone().ok_or("stale")?;
        if input.kind != rpc::DialKind::Address
            || self.relays.owner.as_ref() != Some(&owner)
            || input.remember
            || input.application_only && input.mode != rpc::LaunchMode::Desktop
            || input.binding.as_ref() != Some(&self.scope)
        {
            return Err("stale".into());
        }
        let selected = self
            .relays
            .available()
            .iter()
            .find(|n| Some(&n.id) == input.node.as_ref())
            .ok_or_else(|| {
                Failure::field(
                    "node",
                    self.t("请选择当前可用的节点。", "Choose an available node."),
                )
            })?;
        let request = rpc::RelayConnect {
            id: input.node,
            address: None,
            access: None,
            fingerprint: None,
            device: input.device.unwrap_or_default(),
            code: input.secret,
            view_only: input.view_only,
        };
        let (endpoint, title) =
            dial(Some(selected), request, self.prefs.english()).map_err(|mut failure| {
                if failure.field.as_deref() == Some("code") {
                    failure.field = Some("secret".into())
                }
                failure
            })?;
        if input.mode == rpc::LaunchMode::Desktop {
            return self.start_viewer(
                endpoint,
                quietdesk_desktop_native::applications::Mode {
                    view_only: input.view_only,
                    application_only: input.application_only,
                },
                title,
                None,
            );
        }
        let Endpoint::Relay { node, id, code, .. } = endpoint else {
            return Err("stale".into());
        };
        let key = PairingKey::parse(&code).map_err(|_| "stale")?;
        let peer = tools::Peer::synced(owner, node, id, key);
        match input.mode {
            rpc::LaunchMode::Files => self.browse_files(peer),
            rpc::LaunchMode::Mapping => {
                self.open(Page::Mappings);
                self.mappings.select(peer);
                Ok(())
            }
            _ => Err("stale".into()),
        }
    }
    pub fn dial_node(&mut self, request: rpc::RelayConnect) -> Ui {
        let watch = request.view_only;
        if self.relays.changed {
            return Err("stale".into());
        }
        let mut request = request;
        let mut synced = false;
        let node = if let Some(row) = request.id.as_deref() {
            let (cloud, node) = self
                .relays
                .displayed()
                .find(|(cloud, n)| !n.disabled && row_id(&n.id, *cloud) == row)
                .ok_or("stale")?;
            if cloud
                && (self.account.context.owner.is_none()
                    || self.account.context.owner != self.relays.owner)
            {
                return Err("stale".into());
            }
            request.id = Some(node.id.clone());
            synced = cloud;
            Some(node)
        } else {
            None
        };
        let (mut endpoint, title) = dial(node, request, self.prefs.english())?;
        if let Endpoint::Relay { synced: bound, .. } = &mut endpoint {
            *bound = synced
        }
        self.start_viewer(endpoint, watch.into(), title, None)?;
        self.scope = token();
        Ok(())
    }
    pub fn change_relay(&mut self, op: Operation) -> Ui {
        let model = self.relay_view();
        let en = self.prefs.english();
        if model.editor.is_some() {
            if model.locked
                && !matches!(&op,Operation::ChangeRelay(q) if q.action==RelayStep::CancelEdit)
            {
                return Err("busy".into());
            }
            self.relays.change_editor(op, en)?;
            self.scope = token();
            return Ok(());
        }
        match op {
            Operation::DialRelay(input) => return self.dial_node(input),
            Operation::ChangeRelay(q) if q.action == RelayStep::CopyId => {
                return self.copy(
                    &if q.id.as_deref() == Some("synced") {
                        model.synced_id
                    } else {
                        model.local_id
                    }
                    .ok_or("stale")?,
                );
            }
            Operation::RelayRegistration(q)
                if q.synced == Some(true)
                    && model.can_toggle_synced == Some(true)
                    && model.synced_enabled == Some(!q.enabled) =>
            {
                self.relays
                    .settings(&self.directory, Some(q.enabled), false, true)?
            }
            Operation::RelayRegistration(q)
                if q.synced != Some(true) && model.can_toggle && model.enabled != q.enabled =>
            {
                self.relays
                    .settings(&self.directory, Some(q.enabled), false, false)?
            }
            Operation::ChangeRelay(q) if !model.measuring && q.action == RelayStep::Probe => {
                self.relays.probe(Some(q.id.as_deref().ok_or("stale")?))?
            }
            Operation::ChangeRelay(q) if q.action == RelayStep::Measure && model.can_measure => {
                return self.relays.probe(None);
            }
            Operation::ChangeRelay(q) if model.editable && !model.locked && !model.measuring => {
                match q.action {
                    RelayStep::Add | RelayStep::Edit | RelayStep::Remove | RelayStep::Toggle => {
                        if modify(
                            &mut self.relays.draft,
                            &mut self.relays.editor,
                            q.action,
                            q.id.as_deref(),
                            false,
                            en,
                        )? {
                            self.relays.changed = true;
                            self.relays.samples.clear();
                        }
                    }
                    RelayStep::Save => self.relays.settings(&self.directory, None, false, false)?,
                    RelayStep::RenewId if !model.changed => {
                        self.relays
                            .settings(&self.directory, Some(model.enabled), true, false)?
                    }
                    _ => return Err("stale".into()),
                }
            }
            _ => return Err("stale".into()),
        }
        self.scope = token();
        Ok(())
    }
}
#[cfg(test)]
mod tests;
