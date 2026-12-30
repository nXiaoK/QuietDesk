use super::*;

impl Panels {
    pub(in crate::win::ui::desktop) fn request_id(&mut self, main: &Main, nid: DeviceId, watch: ViewerMode) {
        self.open(main, Page::ById);
        self.nid = Some(nid);
        self.watch = watch.view_only;
        self.only = watch.application_only;
    }

    pub(in crate::win::ui::desktop) fn inspect_saved(&mut self, main: &Main, index: usize, record: Connection) {
        self.open(main, Page::Devices);
        self.reload_network();
        self.saved = Some((index, record));
    }

    pub(in crate::win::ui::desktop) fn inspect_peer(&mut self, main: &Main, peer: Uuid) {
        self.open(main, Page::Devices);
        self.peer = Some(peer);
    }

    pub(in crate::win::ui::desktop) fn connect_id(
        &mut self,
        main: &mut Main,
        nid: DeviceId,
        remember: bool,
        secret: Option<String>,
        watch: ViewerMode,
    ) -> Outcome {
        let account = main.account.get().ok_or("stale")?;
        let state = account.current_snapshot().ok_or("stale")?;
        let owner = state.membership().ok_or("stale")?;
        let peer = state.devices.iter().find(|p| !p.local && p.device.nid == nid);
        if state.device.nid == u32::from(nid) || peer.is_some_and(|p| p.status != DeviceStatus::Connectable) {
            return Err("stale");
        }
        if peer.is_none() && secret.is_none() {
            let trusted =
                main.settings.connections.iter().find(|r| r.address == account_address(nid)).and_then(|r| r.id_trust.as_ref()?.load(&owner, r.device_id?));
            if trusted.is_none() {
                self.request_id(main, nid, watch);
                self.problem = Some(t("请填写连接密码或临时码。", "Enter the password or temporary code.").into());
                return Ok(());
            }
        }
        main.open_id_snapshot_with_mode(account, &state, nid, remember, secret, watch);
        self.dismiss();
        Ok(())
    }

    pub(in crate::win::ui::desktop) fn connect_saved(
        &mut self,
        main: &mut Main,
        index: usize,
        record: &Connection,
        entered: &str,
        watch: ViewerMode,
    ) -> Outcome {
        if let Some(nid) = parse_account_address(&record.address).map_err(|_| "invalid")? {
            return self.connect_id(main, nid, true, None, watch);
        }
        let code = if entered.is_empty() { unprotect(&record.code) } else { Some(entered.to_owned()) };
        let Some(code) = code.filter(|c| PairingKey::parse(c).is_ok()) else {
            self.inspect_saved(main, index, record.clone());
            self.watch = watch.view_only;
            self.only = watch.application_only;
            self.problem = Some(t("请重新填写配对码。", "Enter the pairing code again.").into());
            return Ok(());
        };
        let count = main.viewers.len();
        if let Some(relay) = record.synced_relay.clone() {
            main.connect_synced_relay_with_mode(relay, &code, Some(record.clone()), watch);
        } else {
            main.connect_to_with_mode(record.address.clone(), record.port, &code, Some(record.clone()), watch);
        }
        if count == main.viewers.len() {
            return Err("failed");
        }
        self.dismiss();
        Ok(())
    }
}
