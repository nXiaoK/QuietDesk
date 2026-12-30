use super::*;
use quietdesk_core::relay::{RelayEndpoint, RelayTrust, parse_access_key};
use rpc::{RelayConnect, RelaySettings, RelayStep};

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
        if let Some(pending) = &self.probe {
            match pending.results.try_recv() {
                Ok(Ok(info)) if main.relay_available(&pending.reference) => {
                    if let Some((_, node)) = self.nodes.iter().find(|(reference, _)| reference.for_device(pending.reference.device) == pending.reference) {
                        self.measurements.insert(node.id.clone(), info);
                    }
                    self.probe = None;
                    self.message = None;
                }
                Err(std::sync::mpsc::TryRecvError::Empty) => {}
                _ => {
                    self.problem = Some(t("测速未完成，请检查节点和登录状态。", "Check the relay and account before retrying.").into());
                    self.probe = None;
                    self.message = None
                }
            }
        }
        let mut nodes = vec![];
        for (reference, node) in &self.nodes {
            if active.as_ref().and_then(|(member, state)| reference.node(member, state)) != Some(node) {
                continue;
            }
            let sample = self.measurements.get(&node.id);
            nodes.push(rpc::ConfiguredNode {
                id: node.id.clone(),
                name: node.name.clone(),
                address: node.endpoint.address(),
                synced: true,
                connect: true,
                registered: sample.and_then(|info| info.device_online),
                version: sample.and_then(|info| info.server_version.clone()),
                version_status: None,
                capabilities: sample.map(|info| info.capabilities.clone()).unwrap_or_default(),
                latency: sample.map(|info| info.latency_ms),
                attempts: usize::from(sample.is_some()),
                failures: 0,
            });
        }
        let enabled = main.settings.synced_relay_enabled;
        let locked = main.requested_share.is_some();
        RelaySettings {
            local_id: device.map(|d| d.to_string()),
            enabled,
            can_toggle: can_toggle(device, enabled, !nodes.is_empty(), locked),
            editable: false,
            locked,
            changed: false,
            can_measure: false,
            measuring: self.probe.is_some(),
            view_only: main.settings.default_view_only,
            nodes,
            editor: None,
            manual_dial: true,
        }
    }

    fn resolve_node(&self, main: &Main, id: &str) -> Result<RelayReference, Failure> {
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
        match op {
            Operation::RelayRegistration(input) if current.can_toggle && current.enabled != input.enabled => {
                main.toggle_synced_relay_host(device);
                if main.settings.synced_relay_enabled != input.enabled {
                    return Err("failed".into());
                }
            }
            Operation::ChangeRelay(input) if input.action == RelayStep::CopyId => {
                clipboard::set_text(&device.ok_or("stale")?.to_string()).map_err(|_| "failed")?;
                self.message = Some(t("已复制标识", "ID copied").into());
            }
            Operation::ChangeRelay(input) if input.action == RelayStep::Probe && !current.measuring => {
                let reference = self.resolve_node(main, &input.id.ok_or("stale")?)?.for_device(device.unwrap_or_default());
                let (sender, results) = std::sync::mpsc::channel();
                let slot = main.account.clone();
                let selected = reference.clone();
                main.runtime.spawn(async move {
                    let _ = sender.send(account_synced_relay::probe(slot, selected).await);
                });
                self.probe = Some(PendingRelayProbe { reference, results });
                self.message = Some(t("正在检测节点…", "Checking relay…").into());
            }
            Operation::DialRelay(input) => {
                let code = PairingKey::parse(&input.code).map_err(|_| Failure::field("code", t("配对码无效。", "Check the pairing code.")))?;
                if let Some(id) = &input.id {
                    if input.access.is_some() || input.address.is_some() || input.fingerprint.is_some() {
                        return Err("stale".into());
                    }
                    let reference = self.resolve_node(main, id)?.for_device(destination(&input.device)?);
                    let count = main.viewers.len();
                    main.connect_synced_relay_with_mode(reference, &input.code, None, input.view_only);
                    if count == main.viewers.len() {
                        return Err("failed".into());
                    }
                } else {
                    let target = manual(&input)?;
                    let launch = ViewerLaunch::ordinary(ViewerTarget::relayed(target), Some(code), None).with_preferences(
                        input.view_only,
                        &main.account,
                        ReportEntry::Relay,
                    );
                    let window = canvas::open(&main.runtime, main.window, launch, &main.settings, main.local_identity.clone(), main.auto_reconnect.subscribe())
                        .map_err(|_| "failed")?;
                    main.viewers.push((window, None));
                }
                self.token = Uuid::new_v4().to_string();
            }
            _ => return Err("stale".into()),
        }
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
