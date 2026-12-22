use super::*;

impl Main {
    pub(super) fn open_account_device(&mut self, nid: DeviceId, remember: bool) {
        self.open_id_device_with_mode(nid, remember, None, self.settings.default_view_only);
    }

    pub(super) fn open_account_device_with_mode(&mut self, nid: DeviceId, remember: bool, view_only: bool) {
        self.open_id_device_with_mode(nid, remember, None, view_only);
    }

    pub(super) fn open_id_device(&mut self, nid: DeviceId, remember: bool, secret: Option<String>) {
        self.open_id_device_with_mode(nid, remember, secret, self.settings.default_view_only);
    }

    fn open_id_device_with_mode(&mut self, nid: DeviceId, remember: bool, secret: Option<String>, view_only: bool) {
        let Some(account) = self.account.get() else {
            self.workspace.navigate(NAV_ACCOUNT);
            self.ensure_account();
            return self.alert("请先登录账号");
        };
        let Some(state) = account.snapshot() else { return self.alert("账号辅助程序正在启动，请稍后再试") };
        self.open_id_snapshot_with_mode(account, &state, nid, remember, secret, view_only);
    }

    pub(super) fn open_id_snapshot(&mut self, account: Account, state: &Snapshot, nid: DeviceId, remember: bool, secret: Option<String>) {
        self.open_id_snapshot_with_mode(account, state, nid, remember, secret, self.settings.default_view_only);
    }

    fn open_id_snapshot_with_mode(&mut self, account: Account, state: &Snapshot, nid: DeviceId, remember: bool, secret: Option<String>, view_only: bool) {
        let Some(scope) = state.membership() else { return self.alert("请先登录账号") };
        if state.device.nid == u32::from(nid) {
            return self.alert("无法连接本机的设备 ID。");
        }
        let peer = state.devices.iter().find(|peer| !peer.local && peer.device.nid == nid);
        if let Some(peer) = peer
            && peer.status != DeviceStatus::Connectable
        {
            let reason = match peer.status {
                DeviceStatus::Offline if peer.boot_service_until(unix_time()).is_some() => L::boot_wait.text(),
                DeviceStatus::NeedsUpgrade => "对端需升级，可改用配对码连接。",
                status => status.label(),
            };
            return self.alert(&format!("无法连接「{}」：{reason}", peer.device.name));
        }
        let address = account_address(nid);
        let saved = self.settings.connections.iter().find(|record| record.address == address);
        let trusted = if secret.is_none() { saved.and_then(|record| record.id_trust.as_ref()?.load(&scope, record.device_id?)) } else { None };
        if peer.is_none() && secret.is_none() && trusted.is_none() {
            return self.show_id_connection(Some(nid));
        }
        let expected = peer.map(|peer| peer.device.uuid).or_else(|| trusted.as_ref().and_then(|_| saved.and_then(|record| record.device_id)));
        if let Some((viewer, _)) = self.viewers.iter().find(|(_, history)| {
            history.as_ref().is_some_and(|history| {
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
            video_preset_id: saved
                .filter(|record| record.device_id.is_some() && record.device_id == expected)
                .and_then(|record| record.video_preset_id.clone()),
            address,
            port: 5908,
            name,
            code: String::new(),
            device_id: expected,
            tailnet_source: None,
            tailnet_control_url: None,
            id_trust: None,
            synced_relay: None,
        };
        let entry = if peer.is_some() && secret.is_none() { ReportEntry::Account } else { ReportEntry::Id };
        let target = ViewerTarget::account(crate::win::account_routes::ViewerTarget::new(account, scope.clone(), nid, expected, secret, trusted));
        match canvas::open(
            &self.runtime,
            self.window,
            ViewerLaunch::ordinary(target, None, connection.device_id.zip(connection.video_scenario())).with_preferences(view_only, &self.account, entry),
            &self.settings,
            self.local_identity.clone(),
            self.auto_reconnect.subscribe(),
        ) {
            Ok(window) => {
                let history = ViewerHistory { connection, previous: None, confirmed: false, account: Some((scope, nid, remember)) };
                self.viewers.push((window, Some(history)));
                self.sync_controlled_banner();
            }
            Err(error) => self.alert(&format!("无法打开远程窗口：{error}")),
        }
    }

    pub(super) fn show_team_directory(&mut self, account: Account, owner: Membership, epoch: u64, organization: Option<(Uuid, String)>, reply: Value) {
        let current = || account.snapshot().is_some_and(|state| state.directory_epoch == epoch && state.membership().as_ref() == Some(&owner));
        if !current() {
            return;
        }
        let Some(rows) = reply["entries"].as_array() else {
            return;
        };
        let can_register = organization.is_some()
            && account.snapshot().is_some_and(|state| state.server.features.managed_machines)
            && rows.iter().all(|row| row["desktopAccess"] != "self");
        if rows.is_empty() && !can_register {
            self.alert(if organization.is_some() { "此团队暂无设备" } else { "当前账号尚未加入团队" });
            return;
        }
        let mut labels: Vec<String> = rows
            .iter()
            .map(|row| {
                let name = row["name"].as_str().unwrap_or("未命名");
                let id = row["id"].as_str().unwrap_or_default();
                let name = if rows.iter().any(|other| other["id"] != row["id"] && other["name"] == row["name"]) {
                    format!("{name} · {}", id.get(..8).unwrap_or(id))
                } else {
                    name.to_owned()
                };
                if organization.is_none() {
                    return name;
                }
                let owner = row["ownerName"].as_str().unwrap_or("未知");
                let access = match row["desktopAccess"].as_str() {
                    Some("available") => "桌面访问，需现场批准",
                    Some("view") => "仅查看，需现场批准",
                    Some("denied") => "当前角色无桌面访问权限",
                    Some("self") => "本机",
                    _ => "此设备不支持团队桌面访问",
                };
                format!("{name} · 所有者：{owner} · {access}")
            })
            .collect();
        if can_register {
            labels.push("将本机加入此团队".into());
        }
        let prompt = organization.as_ref().map_or("选择团队空间", |(_, name)| name);
        let watcher = organization.as_ref().zip(reply["revision"].as_i64()).map(|((id, _), revision)| watch_team(&account, *id, epoch, revision));
        let still_current = || current() && watcher.as_ref().is_none_or(|watch| watch());
        self.modal_prompt_open.store(true, Ordering::Release);
        let prompt = wide(prompt);
        let selected = account_id_ui::pick_option_while(
            self.window,
            w!("QuietDesk · 团队设备"),
            PCWSTR(prompt.as_ptr()),
            &labels.iter().map(String::as_str).collect::<Vec<_>>(),
            Some(&still_current),
        );
        self.modal_prompt_open.store(false, Ordering::Release);
        let Some(index) = selected else { return };
        if !still_current() {
            return;
        }
        if index == rows.len()
            && let Some((organization_id, name)) = organization.as_ref()
        {
            if self.confirm_account_action(&format!("将本机加入「{name}」？团队管理员可在本机共享桌面时请求连接，连接仍需本机批准。")) && still_current()
            {
                self.account_ui.begin(
                    account,
                    "account.organization.registerDevice",
                    json!({"organizationId":organization_id, "directoryEpoch":epoch}),
                    Action::TeamRegister(owner, epoch),
                );
            }
            return;
        }
        let row = &rows[index];
        let Some(id) = row["id"].as_str().and_then(|id| id.parse::<Uuid>().ok()) else {
            return;
        };
        let name = row["name"].as_str().unwrap_or("未命名");
        if let Some((organization_id, _)) = organization {
            if !matches!(row["desktopAccess"].as_str(), Some("available" | "view")) {
                self.alert(&labels[index]);
                return;
            }
            if !self.confirm_account_action(&format!("连接「{}」？需要对端现场批准。", labels[index])) || !still_current() {
                return;
            }
            let reference = quietdesk_core::account::TeamDeviceReference { organization_id, machine_id: id, directory_epoch: epoch };
            let target = ViewerTarget::account(crate::win::account_routes::ViewerTarget::team(account, owner, reference));
            match canvas::open(
                &self.runtime,
                self.window,
                ViewerLaunch::ordinary(target, None, None).with_preferences(self.settings.default_view_only, &self.account, ReportEntry::Account),
                &self.settings,
                self.local_identity.clone(),
                self.auto_reconnect.subscribe(),
            ) {
                Ok(window) => {
                    self.viewers.push((window, None));
                    self.sync_controlled_banner();
                }
                Err(error) => self.alert(&format!("无法打开远程窗口：{error}")),
            }
        } else {
            self.account_ui.begin(
                account,
                "account.organization.list",
                json!({"view":"team-devices", "organizationId":id, "directoryEpoch":epoch}),
                Action::Team { owner, epoch, organization: Some((id, name.to_owned())) },
            );
        }
    }

    pub(super) fn detail_account_peer_uuid(&self) -> Option<Uuid> {
        let index = self.selected()?;
        let connection = self.settings.connections.get(index)?;
        if connection.synced_relay.is_some() {
            return None;
        }
        let state = self.account.get()?.snapshot()?;
        state.membership()?;
        let wanted_nid = parse_account_address(&connection.address).ok().flatten();
        state
            .devices
            .iter()
            .find(|peer| {
                !peer.local
                    && peer.status == DeviceStatus::Connectable
                    && (wanted_nid == Some(peer.device.nid) || (connection.device_id.is_some() && peer.matches_saved_device_id(connection.device_id)))
            })
            .map(|peer| peer.device.uuid)
    }

    fn selected_account_tool_peer(&self, state: &Snapshot) -> Option<Uuid> {
        if self.workspace.page() == Page::Detail
            && let Some(uuid) = self.detail_account_peer_uuid()
        {
            return Some(uuid);
        }
        if let Some(uuid) = self.account_selected(ACCOUNT_DEVICES) {
            return Some(uuid);
        }
        if let Some(uuid) = self.account_selected(ACCOUNT_MINE) {
            return Some(uuid);
        }
        let _ = state;
        None
    }

    pub(super) fn account_command(&mut self, id: usize) {
        if id == ACCOUNT_NOTES {
            if let Some(account) = self.account.get() {
                self.modal_prompt_open.store(true, Ordering::Release);
                crate::win::session_notes::show(self.window, account);
                self.modal_prompt_open.store(false, Ordering::Release);
            }
            return;
        }
        if id == ACCOUNT_TEAM {
            if let Some(account) = self.account.get()
                && let Some(state) = account.snapshot()
                && let Some(owner) = state.membership()
            {
                self.account_ui.begin(
                    account,
                    "account.organization.list",
                    json!({"view":"organizations", "directoryEpoch":state.directory_epoch}),
                    Action::Team { owner, epoch: state.directory_epoch, organization: None },
                );
            }
            return;
        }
        if matches!(id, ACCOUNT_BOOK_EDIT | ACCOUNT_BOOK_GROUPS) {
            let Some(account) = self.account.get() else { return };
            let Some(state) = account.snapshot() else { return };
            let Some(owner) = state.membership() else { return };
            if Some((owner.clone(), state.directory_epoch)) != self.directory_member {
                return;
            }
            self.modal_prompt_open.store(true, Ordering::Release);
            let book_ready = self.directory.available() && !self.directory.busy();
            if id == ACCOUNT_BOOK_GROUPS && book_ready {
                self.directory.groups(self.window, &account, state.devices.iter().map(|peer| (peer.device.uuid, peer.managed_machine.as_ref().map(|m| m.id))));
            } else if id == ACCOUNT_BOOK_EDIT
                && let Some(uuid) = self.account_selected(ACCOUNT_MINE)
                && let Some(peer) = state.devices.iter().find(|peer| peer.device.uuid == uuid)
            {
                if let Some(machine) = &peer.managed_machine {
                    let mut labels = Vec::new();
                    if book_ready {
                        labels.extend(["个人设备资料", "受管机器资料"]);
                    }
                    if state.server.features.wake_relay {
                        labels.push("站点唤醒");
                    }
                    let target = crate::win::boot_check::Target::from_device(&state, peer, unix_time());
                    if let Some(target) = &target {
                        let pending = self.account_ui.boot_check.as_ref().is_some_and(|check| check.pending_for(target));
                        labels.push(if pending { L::boot_cancel.text() } else { L::boot_check.text() });
                    }
                    let choice = (!labels.is_empty()).then(|| crate::win::device_directory::choose(self.window, "设备操作", &labels)).flatten();
                    match choice.map(|index| labels[index]) {
                        Some(label) if label == L::boot_check.text() || label == L::boot_cancel.text() => {
                            if let Some(target) = target {
                                crate::win::boot_check::Check::toggle(&mut self.account_ui.boot_check, target, &account);
                                self.account_ui.next_service_expiry = Some(0);
                            }
                        }
                        Some("个人设备资料") => self.directory.edit(self.window, &account, "personal", uuid),
                        Some("受管机器资料") => self.directory.edit(self.window, &account, "machine", machine.id),
                        Some("站点唤醒") => {
                            let target =
                                crate::win::site_wake::Target { owner, epoch: state.directory_epoch, machine: machine.id, name: peer.device.name.clone() };
                            target.request(&mut self.account_ui, account.clone(), "inspect", json!({}));
                        }
                        _ => {}
                    }
                } else if book_ready {
                    self.directory.edit(self.window, &account, "personal", uuid);
                }
            }
            self.modal_prompt_open.store(false, Ordering::Release);
            if id == ACCOUNT_BOOK_GROUPS && !self.directory.issue.is_empty() {
                self.alert(&self.directory.issue);
            }
            self.refresh_account_connect();
            return;
        }
        if id == ACCOUNT_CONNECT {
            if let Some(uuid) = self.account_selected(ACCOUNT_MINE)
                && let Some(account) = self.account.get()
                && let Some(state) = account.snapshot()
                && state.membership().map(|member| (member, state.directory_epoch)) == self.directory_member
                && let Some(nid) = directory_target(&state, uuid)
            {
                self.open_id_snapshot(account, &state, nid, false, None);
            }
            return;
        }
        if matches!(id, ACCOUNT_MAPPING | ACCOUNT_FILES) {
            let Some(account) = self.ensure_account() else {
                return self.alert("账号服务当前不可用，无法打开此功能。");
            };
            if self.account_ui.dirty {
                return self.alert("正在处理上一项账号请求，请稍后再试。");
            }
            use crate::win::file_viewer::{self, CenterAction};
            if id == ACCOUNT_FILES {
                let signed_in = account.snapshot().and_then(|state| state.membership()).is_some();
                if !signed_in && self.file_grants.is_empty() {
                    self.workspace.navigate(NAV_ACCOUNT);
                    return self.alert("请先登录账号后再使用文件传输中心。");
                }
                match file_viewer::center(self.window) {
                    CenterAction::Close => return,
                    CenterAction::Grants => {
                        file_viewer::grants(self.window, &mut self.file_grants);
                        self.workspace.set_file_grants_available(!self.file_grants.is_empty());
                        return;
                    }
                    CenterAction::History => {
                        let Some(state) = account.snapshot() else { return self.alert("账号辅助程序正在启动，请稍后再试。") };
                        let Some(member) = state.membership() else {
                            self.workspace.navigate(NAV_ACCOUNT);
                            return self.alert("请先登录账号后再查看文件传输记录。");
                        };
                        return file_viewer::show_history(self.window, &self.runtime, &account, &member);
                    }
                    CenterAction::Distribute => {
                        let Some(state) = account.snapshot() else { return self.alert("账号辅助程序正在启动，请稍后再试。") };
                        let Some(member) = state.membership() else {
                            self.workspace.navigate(NAV_ACCOUNT);
                            return self.alert("请先登录账号后再分发文件。");
                        };
                        let peers: Vec<_> = state.devices.iter().filter(|peer| !peer.local).collect();
                        let names: Vec<_> = peers.iter().map(|peer| format!("{} · {}", peer.device.name, peer.device.nid)).collect();
                        let uuids: Vec<_> = peers.iter().map(|peer| peer.device.uuid).collect();
                        return file_viewer::distribute(self.window, &self.runtime, account.clone(), member.clone(), &uuids, &names, |index| {
                            let device = &peers[index].device;
                            crate::win::account_routes::ViewerTarget::new(account.clone(), member.clone(), device.nid, Some(device.uuid), None, None)
                        });
                    }
                    CenterAction::Browse => {}
                }
            }
            let Some(state) = account.snapshot() else { return self.alert("账号辅助程序正在启动，请稍后再试。") };
            let Some(member) = state.membership() else {
                self.workspace.navigate(NAV_ACCOUNT);
                return self.alert("请先登录账号后再使用此功能。");
            };
            let Some(uuid) = self.selected_account_tool_peer(&state) else { return self.alert("请先选择一台已登录同一账号的设备") };
            let Some(device) = state.devices.iter().find(|peer| peer.device.uuid == uuid && !peer.local && peer.status == DeviceStatus::Connectable) else {
                return self.alert("请选择已开启共享的另一台账号设备");
            };
            let target = crate::win::account_routes::ViewerTarget::new(account, member, device.device.nid, Some(uuid), None, None);
            if id == ACCOUNT_FILES {
                if let Some(route) = file_viewer::prepare(self.window, &self.runtime, target) {
                    file_viewer::open(self.window, &self.runtime, route);
                }
            } else if let Err(error) = canvas::open_account_device_mapping(self.window, &self.runtime, target) {
                self.alert(&format!("无法打开 TCP 端口映射：{error}"));
            }
            return;
        }
        let Some(account) = self.ensure_account() else { return };
        if self.account_ui.dirty {
            return;
        }
        let checked = |id| self.message(id, BM_GETCHECK, 0, 0) == 1;
        let (operation, params, action) = match id {
            ACCOUNT_PROBE => {
                let url = self.text(ACCOUNT_SERVER);
                ("account.server.set", json!({"url":url}), Action::Probe(url))
            }
            ACCOUNT_PIN => {
                let Some((url, fingerprint)) = self.account_ui.pin.take() else { return };
                if self.text(ACCOUNT_SERVER) != url {
                    return self.alert("服务器地址已改变，请重新检查指纹");
                }
                ("account.server.set", json!({"url":url,"fingerprint":fingerprint}), Action::Probe(url))
            }
            ACCOUNT_LOGIN => {
                let password = self.raw_text(ACCOUNT_PASSWORD);
                self.set_text(ACCOUNT_PASSWORD, "");
                let code = self.text(ACCOUNT_TOTP);
                self.set_text(ACCOUNT_TOTP, "");
                ("account.login.password", json!({"username":self.text(ACCOUNT_USERNAME),"password":password,"totp":code}), Action::Update)
            }
            ACCOUNT_LINK_LOGIN => {
                let link = self.text(ACCOUNT_LINK);
                self.set_text(ACCOUNT_LINK, "");
                ("account.login.link", json!({"link":link}), Action::Update)
            }
            ACCOUNT_CODE_LOGIN => ("account.login.deviceCode", json!({}), Action::Update),
            ACCOUNT_CANCEL_LOGIN => ("account.login.cancel", json!({}), Action::Update),
            ACCOUNT_RENAME => {
                let Some(uuid) = self.account_selected(ACCOUNT_DEVICES) else { return self.alert("请先选择设备") };
                ("account.devices.rename", json!({"uuid":uuid,"name":self.text(ACCOUNT_DEVICE_NAME)}), Action::Update)
            }
            ACCOUNT_REMOVE => {
                let Some(uuid) = self.account_selected(ACCOUNT_DEVICES) else { return self.alert("请先选择设备") };
                if account.snapshot().is_some_and(|state| state.device.uuid == uuid) {
                    return self.alert("移除本机请使用退出登录");
                }
                if !self.confirm_account_action("移除选中的设备并断开它的账号连接吗？") {
                    return;
                }
                ("account.devices.remove", json!({"uuid":uuid}), Action::Update)
            }
            ACCOUNT_ENROLL => ("account.enroll.createLink", json!({}), Action::Enrollment),
            ACCOUNT_LOOKUP => {
                let code = self.text(ACCOUNT_CODE);
                ("account.enroll.lookup", json!({"userCode":code}), Action::Lookup(code))
            }
            ACCOUNT_WEB => ("account.webLink", json!({}), Action::Web),
            ACCOUNT_LOGOUT => {
                if !self.confirm_account_action("退出后，此设备将从账号中移除，账号线路停用。手动配对的连接和记录不受影响。")
                {
                    return;
                }
                ("account.logout", json!({}), Action::Update)
            }
            ACCOUNT_DIRECT => ("account.settings.set", json!({"accountDirect":checked(ACCOUNT_DIRECT)}), Action::Update),
            ACCOUNT_CONFIRM_DIRECT => ("account.settings.set", json!({"confirmAccountDirect":checked(ACCOUNT_CONFIRM_DIRECT)}), Action::Update),
            ACCOUNT_REGISTER | ACCOUNT_RESET => {
                if let Some(state) = account.snapshot() {
                    let origin = state.server.web_url.trim_end_matches('/');
                    let result = if id == ACCOUNT_RESET
                        && let Some(base) = state.login.web_url.strip_suffix("/login")
                    {
                        crate::win::tailnet::open_auth(&state.login.web_url, base)
                    } else if !origin.is_empty() {
                        let page = if id == ACCOUNT_REGISTER { "register" } else { "forgot" };
                        crate::win::tailnet::open_auth(&format!("{origin}/{page}"), origin)
                    } else {
                        Ok(())
                    };
                    if let Err(error) = result {
                        self.alert(&error);
                    }
                }
                return;
            }
            _ => return,
        };
        self.account_ui.begin(account, operation, params, action);
        self.refresh_account();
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
