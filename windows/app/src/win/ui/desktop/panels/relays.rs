use super::*;
use quietdesk_core::relay::{RelayEndpoint, RelayTrust, parse_access_key};
use quietdesk_core::relay::{RelayNodeInspection, probe_relay_certificate};
use quietdesk_desktop_native::local_relay::{Editor, Node, check_certificate, edit, modify, row_id};
use rpc::{RelayConnect, RelaySettings, RelayStep};

type Samples = std::collections::HashMap<String, Option<RelayNodeInspection>>;

struct Probe {
    task: tokio::task::JoinHandle<()>,
    results: tokio::sync::oneshot::Receiver<Samples>,
}

impl Drop for Probe {
    fn drop(&mut self) {
        self.task.abort();
    }
}

#[derive(Default)]
pub(super) struct Panel {
    pub draft: Vec<Node>,
    editor: Option<Editor>,
    changed: bool,
    samples: Samples,
    probe: Option<Probe>,
}

impl Panel {
    fn poll(&mut self) -> Option<String> {
        if let Some(editor) = self.editor.as_mut() {
            return editor.poll(english());
        }
        let check = self.probe.as_mut()?;
        let rows = match check.results.try_recv() {
            Ok(rows) => rows,
            Err(tokio::sync::oneshot::error::TryRecvError::Empty) => return None,
            Err(_) => Samples::default(),
        };
        self.probe = None;
        let failed = rows.is_empty() || rows.values().any(Option::is_none);
        self.samples.extend(rows);
        failed.then(|| t("节点检测失败，请检查地址、证书和接入码。", "Check the relay endpoint, certificate and access code.").into())
    }
    fn commit(&mut self, main: &Main, enabled: bool, renew: bool) -> Result<(), Failure> {
        let current = main.account.local_relays().ok_or("stale")?;
        let next = current.update(self.draft.clone(), enabled, renew).map_err(|_| "failed")?;
        next.commit(&current)
            .map_err(|_| Failure::reason(t("无法保存本机中继，原配置已保留。", "Cannot save local relays. The existing configuration was retained.")))?;
        main.account.set_local_relays(next);
        self.changed = false;
        self.samples.clear();
        Ok(())
    }
    fn row(&self, id: String, name: String, address: String, disabled: Option<bool>, online: Option<bool>) -> rpc::ConfiguredNode {
        let sample = self.samples.get(&id);
        let info = sample.and_then(|v| v.as_ref());
        rpc::ConfiguredNode {
            id,
            name,
            address,
            synced: disabled.is_none(),
            disabled,
            issue: None,
            connect: !self.changed && disabled != Some(true),
            registered: online.or_else(|| info.and_then(|v| v.device_online)),
            version: info.and_then(|v| v.server_version.clone()),
            version_status: None,
            capabilities: info.map(|v| v.capabilities.clone()).unwrap_or_default(),
            latency: info.map(|v| v.latency_ms),
            attempts: usize::from(sample.is_some()),
            failures: usize::from(sample.is_some_and(Option::is_none)),
        }
    }
}

fn can_toggle(device: Option<Uuid>, enabled: bool, available: bool, sharing: bool) -> bool {
    !sharing && (enabled || (available && device.is_some()))
}

fn destination(value: &str) -> Result<Uuid, Failure> {
    Uuid::parse_str(value.trim())
        .ok()
        .filter(|d| !d.is_nil())
        .ok_or_else(|| Failure::field("device", t("请输入有效的中继设备标识。", "Enter a valid relay device ID.")))
}

fn manual(input: &RelayConnect) -> Result<account_synced_relay::Target, Failure> {
    let address = input.address.as_deref().unwrap_or_default().trim();
    let access = input.access.as_deref().unwrap_or_default();
    let pin = input.fingerprint.as_deref().unwrap_or_default().trim();
    RelayEndpoint::parse(address).map_err(|_| Failure::field("address", t("请检查中继地址和端口。", "Check the relay address and port.")))?;
    parse_access_key(access).map_err(|_| Failure::field("access", t("中继接入码无效。", "Invalid server access code.")))?;
    RelayTrust::from_fingerprint(Some(pin))
        .map_err(|_| Failure::field("fingerprint", t("请输入 64 位十六进制 SHA-256。", "Enter a 64-digit SHA-256 fingerprint.")))?;
    destination(&input.device)?;
    account_synced_relay::Target::manual(address, access, pin, &input.device).map_err(|_| "stale".into())
}

impl Panels {
    pub(super) fn relay_settings(&mut self, main: &Main) -> RelaySettings {
        let active = main.account_relay_state();
        let device = main.local_identity.as_ref().map(|d| d.id);
        if let Some(reason) = self.relays.poll() {
            self.problem = Some(reason);
        }
        let local = main.account.local_relays();
        if local.is_none() {
            self.problem = Some(t("无法读取本机中继，原文件已保留。", "Cannot read local relays. The original file was retained.").into());
        }
        let mut nodes: Vec<_> = self
            .relays
            .draft
            .iter()
            .map(|n| self.relays.row(row_id(&n.id, false), n.name.clone(), n.address.clone(), Some(n.disabled), main.account.local_host_online(&n.id)))
            .collect();
        for (reference, node) in &self.nodes {
            if active.as_ref().and_then(|(m, s)| reference.node(m, s)) == Some(node) {
                nodes.push(self.relays.row(row_id(&node.id, true), node.name.clone(), node.endpoint.address(), None, None));
            }
        }
        let enabled = local.as_ref().is_some_and(|s| s.enabled);
        let locked = main.requested_share.is_some();
        let synced = main.settings.synced_relay_enabled;
        // An existing account-only listener must not silently gain pairing access.
        if active.is_some() && (main.settings.host_code.is_none() || matches!(main.requested_share, Some(ShareAccess::Account(_)))) {
            for node in nodes.iter_mut().filter(|n| n.disabled != Some(true) && if n.synced { synced } else { enabled }) {
                node.issue = Some(
                    t(
                        "请先停止共享，在共享页生成配对码，然后重新开启共享以登记中继。",
                        "Stop sharing, generate a pairing code on the Sharing page, then start sharing to register this relay.",
                    )
                    .into(),
                );
            }
        }
        let dirty = self.relays.changed;
        let busy = dirty || self.relays.probe.is_some();
        let can_toggle_synced = active.as_ref().map(|_| !busy && can_toggle(device, synced, nodes.iter().any(|n| n.synced), locked));
        RelaySettings {
            local_id: local.as_ref().and_then(|s| s.id).map(|v| v.to_string()),
            enabled,
            can_toggle: !locked && !busy && local.as_ref().is_some_and(|s| enabled || s.nodes.iter().any(|n| !n.disabled)),
            editable: local.is_some(),
            locked,
            changed: dirty,
            can_measure: self.relays.probe.is_none() && self.relays.draft.iter().any(|n| !n.disabled),
            measuring: self.relays.probe.is_some(),
            view_only: main.settings.default_view_only,
            nodes,
            editor: self.relays.editor.as_ref().map(|e| e.view.clone()),
            manual_dial: true,
            synced_id: active.as_ref().and(device).map(|id| id.to_string()),
            synced_enabled: active.as_ref().map(|_| synced),
            can_toggle_synced,
        }
    }

    fn resolve_node(&self, main: &Main, id: &str) -> Result<RelayReference, Failure> {
        let id = id.strip_prefix("account:").ok_or("stale")?;
        let (member, state) = main.account_relay_state().ok_or("stale")?;
        self.nodes
            .iter()
            .find(|(reference, node)| node.id == id && reference.node(&member, &state) == Some(node))
            .map(|(reference, _)| reference.clone())
            .ok_or_else(|| "stale".into())
    }

    pub(super) fn change_relay(&mut self, main: &mut Main, op: Operation) -> Result<(), Failure> {
        let device = main.local_identity.as_ref().map(|d| d.id);
        let current = self.relay_settings(main);
        if current.editor.is_some() {
            if current.locked && !matches!(&op, Operation::ChangeRelay(input) if input.action==RelayStep::CancelEdit) {
                return Err("busy".into());
            }
            if edit(&mut self.relays.editor, &mut self.relays.draft, op, english(), |endpoint, _, tx| {
                main.runtime.spawn(async move {
                    let result = probe_relay_certificate(&endpoint).await.and_then(|cert| check_certificate(cert, &endpoint));
                    let _ = tx.send(result);
                })
            })? {
                self.relays.changed = true;
                self.relays.samples.clear();
            }
            self.token = Uuid::new_v4().to_string();
            return Ok(());
        }
        match op {
            Operation::RelayRegistration(input)
                if input.synced == Some(true) && current.can_toggle_synced == Some(true) && current.synced_enabled == Some(!input.enabled) =>
            {
                main.toggle_synced_relay_host(device);
                if main.settings.synced_relay_enabled != input.enabled {
                    return Err("failed".into());
                }
            }
            Operation::RelayRegistration(input) if input.synced != Some(true) && current.can_toggle && current.enabled != input.enabled => {
                self.relays.commit(main, input.enabled, false)?;
            }
            Operation::ChangeRelay(input) if input.action == RelayStep::CopyId => {
                let id = if input.id.as_deref() == Some("synced") { current.synced_id } else { current.local_id };
                clipboard::set_text(&id.ok_or("stale")?).map_err(|_| "failed")?;
                self.message = Some(t("已复制标识", "ID copied").into());
                return Ok(());
            }
            Operation::ChangeRelay(input) if !current.measuring && matches!(input.action, RelayStep::Probe | RelayStep::Measure) => {
                let single = if input.action == RelayStep::Probe { Some(input.id.ok_or("stale")?) } else { None };
                let slot = main.account.clone();
                let local_id = slot.local_relays().and_then(|s| s.id);
                let targets =
                    self.relays.draft.iter().filter(|n| single.as_ref().map_or(!n.disabled, |id| *id == row_id(&n.id, false))).cloned().collect::<Vec<_>>();
                let account = if let Some(id) = single.filter(|_| targets.is_empty()) {
                    Some((self.resolve_node(main, &id)?.for_device(device.unwrap_or_default()), id))
                } else {
                    None
                };
                if targets.is_empty() && account.is_none() {
                    return Err("stale".into());
                }
                let (tx, results) = tokio::sync::oneshot::channel();
                let task = main.runtime.spawn(async move {
                    let mut rows = Samples::default();
                    if let Some((reference, id)) = account {
                        rows.insert(id, account_synced_relay::probe(slot, reference).await.ok());
                    }
                    for node in targets {
                        rows.insert(row_id(&node.id, false), node.inspect(local_id).await.ok());
                    }
                    let _ = tx.send(rows);
                });
                self.relays.probe = Some(Probe { task, results });
                return Ok(());
            }
            Operation::ChangeRelay(q) if current.editable && !current.locked && !current.measuring => match q.action {
                RelayStep::Save => self.relays.commit(main, current.enabled, false)?,
                RelayStep::RenewId if !current.changed => self.relays.commit(main, current.enabled, true)?,
                _ => {
                    if modify(&mut self.relays.draft, &mut self.relays.editor, q.action, q.id.as_deref(), true, english())? {
                        self.relays.changed = true;
                        self.relays.samples.clear();
                    }
                }
            },
            Operation::DialRelay(input) if !current.changed => {
                let code = PairingKey::parse(&input.code).map_err(|_| Failure::field("code", t("配对码无效。", "Check the pairing code.")))?;
                if input.id.is_some() && (input.access.is_some() || input.address.is_some() || input.fingerprint.is_some()) {
                    return Err("stale".into());
                }
                let target = match &input.id {
                    Some(row) if row.starts_with("account:") => {
                        let reference = self.resolve_node(main, row)?.for_device(destination(&input.device)?);
                        let count = main.viewers.len();
                        main.connect_synced_relay_with_mode(reference, &input.code, None, input.view_only);
                        if count == main.viewers.len() {
                            return Err("failed".into());
                        }
                        None
                    }
                    Some(row) => {
                        let config = main.account.local_relays().ok_or("stale")?;
                        let node = config.nodes.iter().find(|n| !n.disabled && row_id(&n.id, false) == *row).ok_or("stale")?;
                        Some(account_synced_relay::Target::saved(main.account.clone(), node, destination(&input.device)?).map_err(|_| "stale")?)
                    }
                    None => Some(manual(&input)?),
                };
                if let Some(target) = target {
                    let launch = ViewerLaunch::ordinary(ViewerTarget::relayed(target), Some(code), None).with_preferences(
                        input.view_only,
                        &main.account,
                        ReportEntry::Relay,
                    );
                    let window = canvas::open(&main.runtime, main.window, launch, &main.settings, main.local_identity.clone(), main.auto_reconnect.subscribe())
                        .map_err(|_| "failed")?;
                    main.viewers.push((window, None));
                }
            }
            _ => return Err("stale".into()),
        }
        self.token = Uuid::new_v4().to_string();
        Ok(())
    }
}

#[test]
fn relay_registration_and_manual_fields_follow_live_state() {
    let device = Some(Uuid::new_v4());
    for (id, enabled, available, sharing, allowed) in [
        (None, false, true, false, false),
        (device, false, false, false, false),
        (device, false, true, false, true),
        (device, false, true, true, false),
        (device, true, true, true, false),
        (device, true, false, false, true),
    ] {
        assert_eq!(can_toggle(id, enabled, available, sharing), allowed);
    }
    let mut input = RelayConnect {
        id: None,
        address: Some("relay.example.org:443".into()),
        access: None,
        fingerprint: None,
        device: Uuid::nil().to_string(),
        code: String::new(),
        view_only: true,
    };
    assert_eq!(manual(&input).err().and_then(|e| e.field).as_deref(), Some("access"));
    input.access = Some("01".repeat(32));
    assert_eq!(manual(&input).err().and_then(|e| e.field).as_deref(), Some("device"));
    input.fingerprint = Some("abc".into());
    assert_eq!(manual(&input).err().and_then(|e| e.field).as_deref(), Some("fingerprint"));
}
