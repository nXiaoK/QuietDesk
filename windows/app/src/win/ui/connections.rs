use super::*;

impl Main {
    pub(super) fn account_relay_state(&self) -> Option<(Membership, Arc<Snapshot>)> {
        let snapshot = self.account.get()?.current_snapshot()?;
        Some((snapshot.membership()?, snapshot))
    }

    pub(super) fn toggle_synced_relay_host(&mut self, device: Option<Uuid>) {
        if self.requested_share.is_some() {
            return self.alert("请先停止共享，再更改中继被控登记设置。");
        }
        let previous = self.settings.synced_relay_enabled;
        if !previous && (device.is_none() || self.account_relay_state().is_none_or(|(_, state)| state.relay_configs.is_empty())) {
            return self.alert("开启被控登记需要本机设备标识和至少一个可用的账号中继。");
        }
        self.settings.synced_relay_enabled = !previous;
        if let Err(error) = self.settings.save() {
            self.settings.synced_relay_enabled = previous;
            return self.alert(&error.to_string());
        }
        self.account.set_synced_relay_enabled(!previous);
    }

    pub(super) fn relay_available(&self, reference: &RelayReference) -> bool {
        self.account_relay_state().is_some_and(|(member, state)| reference.node(&member, &state).is_some())
    }

    pub(super) fn connect_to_with_mode(&mut self, address: String, port: u16, code: &str, previous: Option<Connection>, watch: impl Into<ViewerMode>) {
        if let Err(message) = validate_direct_endpoint(&address, port) {
            return self.alert(message.text());
        }
        self.open_manual_viewer(Ok(ViewerTarget::from((address, port))), port, code, None, previous, watch);
    }

    pub(super) fn connect_synced_relay_with_mode(&mut self, relay: RelayReference, code: &str, previous: Option<Connection>, watch: impl Into<ViewerMode>) {
        let target = match account_synced_relay::Target::new(self.account.clone(), relay.clone()) {
            Ok(target) => ViewerTarget::relayed(target),
            Err(error) => return self.alert(&error.to_string()),
        };
        self.open_manual_viewer(Ok(target), 0, code, Some(relay), previous, watch);
    }

    pub(super) fn open_manual_viewer(
        &mut self,
        target: quietdesk_core::error::Result<ViewerTarget>,
        port: u16,
        code: &str,
        synced_relay: Option<RelayReference>,
        previous: Option<Connection>,
        watch: impl Into<ViewerMode>,
    ) {
        let mode = watch.into();
        let key = match PairingKey::parse(code) {
            Ok(key) => key,
            Err(error) => return self.alert(&error.to_string()),
        };
        let stored = match protect(&key.code()) {
            Ok(stored) => stored,
            Err(error) => return self.alert(&error.to_string()),
        };
        let target = match target {
            Ok(target) => target,
            Err(error) => return self.alert(&error.to_string()),
        };
        let previous = previous.filter(|record| record.pairing_key().as_ref() == Some(&key));
        let saved_scenario = previous.as_ref().and_then(|record| record.device_id.zip(record.video_scenario()));
        let connection = Connection {
            details: None,
            video_preset_id: None,
            address: target.address_label(),
            port,
            name: String::new(),
            code: stored,
            device_id: None,
            id_trust: None,
            synced_relay,
        };
        match canvas::open(
            &self.runtime,
            self.window,
            ViewerLaunch::ordinary(target.for_scope(mode.application_only), Some(key), saved_scenario).with_preferences(
                mode.view_only,
                &self.account,
                if connection.synced_relay.is_some() { ReportEntry::Relay } else { ReportEntry::Manual },
            ),
            &self.settings,
            self.local_identity.clone(),
            self.auto_reconnect.subscribe(),
        ) {
            Ok(window) => {
                self.viewers.push((window, Some(ViewerHistory { connection, previous, confirmed: false, account: None })));
            }
            Err(error) => self.alert(&format!("无法打开远程窗口：{error}")),
        }
    }
}
