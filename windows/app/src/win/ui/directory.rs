use super::*;

impl Main {
    pub(super) fn open_id_snapshot_with_mode(
        &mut self,
        account: Account,
        state: &Snapshot,
        nid: DeviceId,
        remember: bool,
        secret: Option<String>,
        watch: impl Into<ViewerMode>,
    ) {
        let mode = watch.into();
        let Some(scope) = state.membership() else { return self.alert("请先登录账号") };
        if state.device.nid == u32::from(nid) {
            return self.alert("无法连接本机的设备 ID。");
        }
        let peer = state.devices.iter().find(|peer| !peer.local && peer.device.nid == nid);
        if let Some(peer) = peer
            && peer.status != DeviceStatus::Connectable
        {
            let reason = match peer.status {
                DeviceStatus::NeedsUpgrade => "对端需升级，可改用配对码连接。",
                status => status.label(),
            };
            return self.alert(&format!("无法连接「{}」：{reason}", peer.device.name));
        }
        let address = account_address(nid);
        let saved = self.settings.connections.iter().find(|record| record.address == address);
        let trusted = if secret.is_none() { saved.and_then(|record| record.id_trust.as_ref()?.load(&scope, record.device_id?)) } else { None };
        if peer.is_none() && secret.is_none() && trusted.is_none() {
            return self.alert("需要重新输入连接密码或临时码。");
        }
        let expected = peer.map(|peer| peer.device.uuid).or_else(|| trusted.as_ref().and_then(|_| saved.and_then(|record| record.device_id)));
        if let Some((viewer, _)) = self.viewers.iter().find(|(window, history)| {
            window.mode.application_only == mode.application_only
                && window.mode.view_only == mode.view_only
                && history.as_ref().is_some_and(|history| {
                    history.account.as_ref().is_some_and(|(member, id, _)| member == &scope && *id == nid)
                        && (expected.is_none() || history.connection.device_id == expected)
                })
        }) && secret.is_none()
        {
            unsafe {
                let _ = ShowWindow(viewer.window, SW_RESTORE);
                let _ = SetForegroundWindow(viewer.window);
            }
            return;
        }
        let name = peer.map(|peer| peer.device.name.clone()).or_else(|| saved.map(|record| record.name.clone())).unwrap_or_else(|| address.clone());
        let connection = Connection {
            details: None,
            video_preset_id: saved
                .filter(|record| record.device_id.is_some() && record.device_id == expected)
                .and_then(|record| record.video_preset_id.clone()),
            address,
            port: 5908,
            name,
            code: String::new(),
            device_id: expected,
            id_trust: None,
            synced_relay: None,
        };
        let entry = if peer.is_some() && secret.is_none() { ReportEntry::Account } else { ReportEntry::Id };
        let target = ViewerTarget::account(crate::win::account_routes::ViewerTarget::new(account, scope.clone(), nid, expected, secret, trusted));
        match canvas::open(
            &self.runtime,
            self.window,
            ViewerLaunch::ordinary(target.for_scope(mode.application_only), None, connection.device_id.zip(connection.video_scenario())).with_preferences(
                mode.view_only,
                &self.account,
                entry,
            ),
            &self.settings,
            self.local_identity.clone(),
            self.auto_reconnect.subscribe(),
        ) {
            Ok(window) => {
                let history = ViewerHistory { connection, previous: None, confirmed: false, account: Some((scope, nid, remember)) };
                self.viewers.push((window, Some(history)));
            }
            Err(error) => self.alert(&format!("无法打开远程窗口：{error}")),
        }
    }

    pub(super) fn show_account_approval(&mut self, request: crate::win::account_host::Approval) {
        let host_activity = self.host_activity.clone();
        let Some(_consent) = host_activity.begin_account_consent() else {
            let _ = request.reply.send(ApprovalChoice::Deny);
            return;
        };
        while !request.reply.is_closed() {
            let state = self.account.get().and_then(|account| account.snapshot());
            let visitor = request.visitor.as_ref().filter(|visitor| {
                !self.account_ui.dirty
                    && state.as_ref().is_some_and(|state| {
                        state.membership().as_ref() == Some(&visitor.owner) && state.id_connect.as_ref().is_some_and(|id| id.list_mode.is_some())
                    })
            });
            let can_report = visitor.is_some() && state.is_some_and(|state| state.server.features.reports);
            self.modal_prompt_open.store(true, Ordering::Release);
            let selection = account_id_ui::approval_dialog(self.window, &request, visitor.is_some(), can_report);
            self.modal_prompt_open.store(false, Ordering::Release);
            match selection {
                ApprovalAction::Decide(choice) => {
                    let _ = request.reply.send(choice);
                    return;
                }
                ApprovalAction::Block => {
                    if let Some(visitor) = visitor {
                        self.run_id_list_command(&visitor.owner, "idconnect.list.blockVisit", account_id_ui::block_visit(&visitor.session), true);
                    }
                }
                ApprovalAction::Report => {
                    if let Some(visitor) = visitor {
                        self.report_id_visitor(&visitor.owner, &visitor.session, &request.name);
                    }
                }
            }
        }
    }
}
