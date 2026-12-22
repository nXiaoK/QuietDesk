use super::*;

impl Main {
    pub(super) fn table_selection(&self) -> Option<usize> {
        device_table::selected(self.item(DEVICE_TABLE)).and_then(|row| self.table_records.borrow().get(row).copied())
    }

    pub(super) fn open_device(&self, index: usize) -> bool {
        if index >= self.settings.connections.len() {
            return false;
        }
        self.selected_record.set(Some(index));
        self.message(RECENT, LB_SETCURSEL, index, 0);
        let row = self.table_records.borrow().iter().position(|stored| *stored == index);
        device_table::select(self.item(DEVICE_TABLE), row);
        self.refresh_device_heading();
        self.workspace.set_detail_options(DetailOptions::Overview);
        self.workspace.select(Page::Detail);
        true
    }

    pub(super) fn refresh_device_heading(&self) {
        let quality = self.settings.viewer_quality().summary();
        self.set_text(DETAIL_QUALITY, &quality);
        if let Some(index) = self.selected() {
            let connection = &self.settings.connections[index];
            let name = device_display_name(&connection.name);
            let endpoint = connection.endpoint_label();
            self.set_text(DETAIL_HEADING, &name);
            self.set_text(DETAIL_ENDPOINT, &endpoint);
            self.set_text(DETAIL_INSPECTOR_ENDPOINT, &endpoint);
            self.workspace.set_detail_route(connection.route_label());
            self.set_text(DETAIL_CREDENTIAL, if connection.code.is_empty() { L::pairing_missing.text() } else { L::pairing_saved.text() });
            self.workspace.set_detail_account_tools_available(self.detail_account_peer_uuid().is_some());
        } else {
            self.workspace.set_detail_account_tools_available(false);
        }
        let summary = match self.workspace.detail_options() {
            DetailOptions::Display | DetailOptions::Overview => format!("请求画质 · {quality}"),
            DetailOptions::Transport => {
                if self.settings.auto_reconnect {
                    "断线后自动重连 · 已开启".into()
                } else {
                    "断线后自动重连 · 已关闭".into()
                }
            }
        };
        self.set_text(DETAIL_OPTIONS_VALUE, &summary);
    }

    pub(super) fn edit_record(&self, connection: &Connection) {
        self.set_text(DEVICE_HEADING, L::edit_connection.text());
        self.set_text(DEVICE_DETAIL, &device_display_name(&connection.name));
        if let Some(relay) = &connection.synced_relay {
            self.set_text(ADDRESS, &relay.device.hyphenated().to_string());
            self.set_text(PORT, &self.settings.port.to_string());
            self.set_text(CODE, &unprotect(&connection.code).unwrap_or_default());
            self.draft_tailnet.replace(None);
            self.draft_synced_relay.replace(Some(relay.clone()));
            self.workspace.set_synced_relay_mode();
            return self.show_connection_form();
        }
        self.draft_synced_relay.replace(None);
        let host = ViewerTarget::embedded_host(&connection.address);
        self.set_text(ADDRESS, host.unwrap_or(&connection.address));
        self.set_text(PORT, &connection.port.to_string());
        self.set_text(CODE, &unprotect(&connection.code).unwrap_or_default());
        self.workspace.set_tailscale_mode(host.is_some());
        let hint = parse_tailnet_address(&connection.address).ok().flatten().and_then(|(_, source)| source);
        self.draft_tailnet.replace(host.zip(connection.tailnet_source.or(hint)).map(|(host, source)| TailnetDraft {
            host: Some(host.to_owned()),
            source,
            control_url: connection.tailnet_control_url.clone(),
        }));
        self.show_connection_form();
    }

    pub(super) fn show_connection_form(&self) {
        self.workspace.select(Page::Connection);
        let _ = unsafe { SetFocus(Some(self.item(ADDRESS))) };
    }

    pub(super) fn reset_draft(&self) {
        self.set_text(DEVICE_HEADING, L::home.text());
        self.set_text(DEVICE_DETAIL, L::connection_hint.text());
        self.set_text(ADDRESS, "");
        self.set_text(PORT, &self.settings.port.to_string());
        self.set_text(CODE, "");
        self.workspace.set_tailscale_mode(false);
        self.draft_tailnet.replace(None);
        self.draft_synced_relay.replace(None);
        self.workspace.set_draft_available(false);
    }

    pub(super) fn new_connection(&self) {
        self.selected_record.set(None);
        self.message(RECENT, LB_SETCURSEL, usize::MAX, 0);
        device_table::select(self.item(DEVICE_TABLE), None);
        self.reset_draft();
        self.show_connection_form();
    }

    pub(super) fn discover_lan(&self) -> Option<std::net::SocketAddrV4> {
        self.modal_prompt_open.store(true, Ordering::Release);
        let result = crate::win::lan_tools::discover(self.window);
        self.modal_prompt_open.store(false, Ordering::Release);
        match result {
            Ok(Some(address)) => {
                self.new_connection();
                self.set_text(ADDRESS, &address.ip().to_string());
                self.set_text(PORT, &address.port().to_string());
                self.set_text(DEVICE_DETAIL, "已填入局域网地址。请核对目标并输入其配对码。");
                let _ = unsafe { SetFocus(Some(self.item(CODE))) };
                Some(address)
            }
            Ok(None) => {
                self.set_text(DEVICE_DETAIL, "已取消局域网发现。");
                None
            }
            Err(error) => {
                self.alert(&error);
                None
            }
        }
    }

    pub(super) fn select_connection_mode(&self, tailscale: bool) {
        if self.draft_synced_relay.replace(None).is_some() {
            self.set_text(ADDRESS, "");
        }
        let address = self.text(ADDRESS);
        if !tailscale {
            self.draft_tailnet.replace(None);
            if let Some(host) = ViewerTarget::embedded_host(&address) {
                self.set_text(ADDRESS, host);
            }
        }
        self.workspace.set_tailscale_mode(tailscale);
        let _ = unsafe { SetFocus(Some(self.item(ADDRESS))) };
    }

    pub(super) fn adopt_tailnet_address(&self) {
        let address = self.text(ADDRESS);
        let Ok(Some((host, source))) = parse_tailnet_address(&address) else { return };
        self.draft_synced_relay.replace(None);
        self.draft_tailnet.replace(source.map(|source| TailnetDraft { host: None, source, control_url: None }));
        self.workspace.set_tailscale_mode(true);
        self.set_text(ADDRESS, &host);
        self.message(ADDRESS, EM_SETSEL, host.len(), host.len() as isize);
    }

    pub(super) fn on_connection_field_changed(&self, id: usize) {
        if self.adopting_invitation.get() {
            return;
        }
        let entered = self.text(id);
        if let Some(invitation) = ConnectionInvitation::parse(&entered) {
            self.adopting_invitation.set(true);
            self.draft_synced_relay.replace(None);
            if let Ok(Some((host, source))) = parse_tailnet_address(&invitation.address) {
                self.draft_tailnet.replace(source.map(|source| TailnetDraft { host: None, source, control_url: None }));
                self.workspace.set_tailscale_mode(true);
                self.set_text(ADDRESS, &host);
            } else {
                self.draft_tailnet.replace(None);
                self.workspace.set_tailscale_mode(false);
                self.set_text(ADDRESS, &invitation.address);
            }
            self.set_text(PORT, &invitation.port.to_string());
            self.set_text(CODE, &invitation.code);
            self.adopting_invitation.set(false);
            return;
        }
        if id == ADDRESS {
            self.adopt_tailnet_address();
        }
    }

    pub(super) fn show_qr_code(&mut self) {
        if matches!(self.requested_share, Some(ShareAccess::Account(_))) {
            return self.alert(L::sharing_account_only.text());
        }
        let Some(port) = share_qr_port(&self.text(HOST_PORT), &self.account_share) else {
            return self.alert("共享监听端口应为 1 到 65535 的整数");
        };
        let Some(key) = self.host_key() else { return };
        let mut options = Vec::new();
        for addr in ConnectionInvitation::local_addresses(Some(&computer_name())) {
            if let Ok(invitation) = ConnectionInvitation::new(&addr, port, &key)
                && let Ok(matrix) = QrMatrix::encode_bytes(invitation.text().as_bytes())
            {
                let host_label = if addr.contains(':') { format!("[{addr}]") } else { addr };
                options.push(qr_dialog::QrEndpointOption { label: format!("局域网 / 直连 · {host_label}:{port}"), text: invitation.text(), matrix });
            }
        }
        for source in [TailnetSource::Official, TailnetSource::Custom] {
            let raw = self.tailnet.address(source);
            let Some((_, ip)) = raw.split_once(':') else { continue };
            let prefix = match source {
                TailnetSource::Official => "tailscale:",
                TailnetSource::Custom => "headscale:",
            };
            let address = format!("{prefix}{ip}");
            if let Ok(invitation) = ConnectionInvitation::new(&address, port, &key)
                && let Ok(matrix) = QrMatrix::encode_bytes(invitation.text().as_bytes())
            {
                options.push(qr_dialog::QrEndpointOption { label: format!("{} · {address}:{port}", source.title()), text: invitation.text(), matrix });
            }
        }
        if options.is_empty() {
            return self.alert("当前没有可用的局域网或在线 Tailscale 地址，无法生成连接二维码。");
        }
        self.modal_prompt_open.store(true, Ordering::Release);
        qr_dialog::show_modal(self.window, options);
        self.modal_prompt_open.store(false, Ordering::Release);
    }

    pub(super) fn device_readiness(&self) {
        let Some(connection) = self.selected().map(|index| &self.settings.connections[index]) else { return };
        let has_key = unprotect(&connection.code).is_some_and(|code| PairingKey::parse(&code).is_ok());
        let pairing = if has_key { "本机已读取保存的配对码" } else { "配对码无法读取，请编辑连接后重新填写" };
        let connection = connection.route_label();
        let description = format!("{pairing}\n连接方式：{connection}\n\n对端的键鼠控制权限将在连接后确认。");
        self.modal_prompt_open.store(true, Ordering::Release);
        unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(&description).as_ptr()), w!("连接前就绪状态"), MB_OK | MB_ICONINFORMATION) };
        self.modal_prompt_open.store(false, Ordering::Release);
    }

    pub(super) fn device_menu(&mut self) {
        let Some(anchor) = self.workspace.detail_menu_screen_anchor() else { return };
        let Ok(menu) = (unsafe { CreatePopupMenu() }) else { return };
        let action = unsafe {
            let result = AppendMenuW(menu, MF_STRING, DETAIL_EDIT, L::edit_connection.wide())
                .and_then(|_| AppendMenuW(menu, MF_SEPARATOR, 0, None))
                .and_then(|_| AppendMenuW(menu, MF_STRING, FORGET, w!("移除此记录…")));
            self.modal_prompt_open.store(true, Ordering::Release);
            let action =
                if result.is_ok() { TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY, anchor.x, anchor.y, None, self.window, None).0 as usize } else { 0 };
            self.modal_prompt_open.store(false, Ordering::Release);
            let _ = DestroyMenu(menu);
            action
        };
        if action != 0 {
            self.command(action, BN_CLICKED);
        }
    }

    pub(super) fn refresh_home_access(&self) {
        let choice = shared_display_choices(&self.displays, self.active_display, self.settings.shared_display).into_iter().find(|choice| choice.selected);
        self.set_text(HOME_DISPLAY, choice.as_ref().map_or(L::no_display.text(), |display| display.label.as_str()));
        self.set_text(HOME_PERMISSION, if self.settings.allow_control { L::local_access.text() } else { L::view_only.text() });
    }

    pub(super) fn refresh_sharing_summary(&self) {
        let requested = self.requested_share.is_some();
        let text = if !requested {
            L::share_inactive.text()
        } else if !self.account_share.sharing {
            L::preparing_share.text()
        } else if self.host_effects.privacy {
            L::privacy_on.text()
        } else if self.host_effects.muted {
            L::audio_muted.text()
        } else if self.host_activity.connected() {
            L::controlled.text()
        } else {
            L::sharing_on.text()
        };
        let button = if self.account_share.sharing {
            L::stop_share
        } else if requested {
            L::cancel_share
        } else {
            L::start_share
        };
        self.set_text(SHARE, button.text());
        let _ = unsafe { EnableWindow(self.item(HOST_QR_CODE), !matches!(self.requested_share, Some(ShareAccess::Account(_)))) };
        self.workspace.show_listener(requested, self.account_share.sharing);
        self.set_text(HOME_STATUS, text);
        self.set_text(HOME_SHARE, if requested { button.text() } else { L::open_sharing.text() });
        let endpoint = if !self.account_share.sharing {
            if requested { L::preparing_share.text() } else { L::no_endpoint.text() }.to_owned()
        } else if matches!(self.requested_share, Some(ShareAccess::Account(_))) {
            L::account_access.text().to_owned()
        } else if let Some(address) = self.account_share.lan.first() {
            std::net::SocketAddr::new(*address, self.account_share.port).to_string()
        } else {
            format!("{}  {}", L::listen_port.text(), self.account_share.port)
        };
        self.set_text(HOME_ENDPOINT, &endpoint);
        self.set_text(SHARING_SUMMARY, text);
        self.refresh_sharing_tailnet();
        for control in [NEW_CODE, HOST_PORT] {
            let _ = unsafe { EnableWindow(self.item(control), !requested) };
        }
    }

    pub(super) fn selected(&self) -> Option<usize> {
        self.selected_record.get().filter(|index| *index < self.settings.connections.len())
    }

    pub(super) fn forget_record(&mut self, index: usize) {
        let Some(record) = self.settings.connections.get(index) else { return };
        let Some(key) = record_fingerprint(record) else { return self.alert("无法核对连接记录，未移除。") };
        let name = device_display_name(&record.name);
        let endpoint = device_display_name(&record.endpoint_label());
        let prompt = format!("移除「{name}」的连接记录和本机保存的配对码？\n\n{} · {endpoint}", record.route_label());
        self.modal_prompt_open.store(true, Ordering::Release);
        let decision =
            unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(&prompt).as_ptr()), w!("移除连接记录"), MB_OKCANCEL | MB_ICONWARNING | MB_DEFBUTTON2) };
        self.modal_prompt_open.store(false, Ordering::Release);
        if decision != IDOK {
            return;
        }
        if self.settings.connections.get(index).and_then(record_fingerprint) != Some(key) {
            return self.alert("连接记录已变化，未移除。请重新选择。");
        }
        let removed = self.settings.connections.remove(index);
        if let Err(error) = self.settings.save() {
            self.settings.connections.insert(index, removed);
            return self.alert(&error.to_string());
        }
        self.refresh_recent(None);
    }

    pub(super) fn refresh_host_code(&mut self) {
        let code = self.settings.host_code.as_deref().and_then(unprotect);
        let mask = if code.is_some() && !self.host_code_visible { '●' as usize } else { 0 };
        self.message(HOST_CODE, EM_SETPASSWORDCHAR, mask, 0);
        let placeholder = if self.settings.host_code.is_some() {
            L::code_unreadable.text()
        } else if self.account.get().and_then(|a| a.snapshot()).is_some_and(|state| state.phase == Phase::LoggedIn) {
            L::code_pending.text()
        } else {
            L::first_share_code.text()
        };
        self.set_text(HOST_CODE, code.as_deref().unwrap_or(placeholder));
        self.set_text(HOST_SHOW_CODE, if self.host_code_visible { L::hide.text() } else { L::show.text() });
        unsafe {
            let _ = EnableWindow(self.item(HOST_SHOW_CODE), code.is_some());
            let _ = EnableWindow(self.item(COPY_CODE), code.is_some());
        }
    }

    pub(super) fn account_relay_state(&self) -> Option<(Membership, Arc<Snapshot>)> {
        let snapshot = self.account.get()?.snapshot()?;
        Some((snapshot.membership()?, snapshot))
    }

    pub(super) fn show_synced_relay(&mut self) {
        let Some((member, snapshot)) = self.account_relay_state() else {
            return self.alert("登录账号后才能使用同步的自托管中继。");
        };
        let device = self.local_identity.as_ref().map(|identity| identity.id);
        self.modal_prompt_open.store(true, Ordering::Release);
        let choice = relay_dialog::show(self.window, &snapshot.relay_configs, self.settings.synced_relay_enabled, device);
        self.modal_prompt_open.store(false, Ordering::Release);
        match choice {
            Some(relay_dialog::Choice::Connect(index)) => {
                let reference = RelayReference::new(member.relay_scope(), &snapshot.relay_configs[index], Uuid::nil());
                if !self.relay_available(&reference) {
                    return self.alert("此账号中继节点已不可用，请重新选择节点。");
                }
                if self.workspace.page() != Page::Connection {
                    self.new_connection();
                }
                if self.draft_synced_relay.borrow().is_none() {
                    self.set_text(ADDRESS, "");
                }
                self.draft_tailnet.replace(None);
                self.draft_synced_relay.replace(Some(reference));
                self.set_text(DEVICE_DETAIL, &format!("{} · {}", snapshot.relay_configs[index].name, snapshot.relay_configs[index].endpoint.address()));
                self.workspace.set_synced_relay_mode();
                self.show_connection_form();
            }
            Some(relay_dialog::Choice::Probe(index)) => {
                if self.synced_probe.is_some() {
                    return self.alert("中继测速正在进行。");
                }
                let reference = RelayReference::new(member.relay_scope(), &snapshot.relay_configs[index], device.unwrap_or_default());
                let (sender, results) = std::sync::mpsc::channel();
                let slot = self.account.clone();
                let selected = reference.clone();
                self.runtime.spawn(async move {
                    let _ = sender.send(account_synced_relay::probe(slot, selected).await);
                });
                self.synced_probe = Some(PendingRelayProbe { reference, results });
            }
            Some(relay_dialog::Choice::SelectNode) => self.alert("请先选择中继节点。"),
            Some(relay_dialog::Choice::ToggleHost) => self.toggle_synced_relay_host(device),
            Some(relay_dialog::Choice::CopyDevice) => {
                if let Some(device) = device
                    && let Err(error) = clipboard::set_text(&device.hyphenated().to_string())
                {
                    self.alert(&error.to_string());
                }
            }
            None => {}
        }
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
        self.sync_settings_window();
    }

    pub(super) fn relay_available(&self, reference: &RelayReference) -> bool {
        self.account_relay_state().is_some_and(|(member, state)| reference.node(&member, &state).is_some())
    }

    pub(super) fn poll_synced_relay_probe(&mut self) {
        use std::sync::mpsc::TryRecvError;

        let Some(pending) = &self.synced_probe else { return };
        let result = match pending.results.try_recv() {
            Ok(result) => result,
            Err(TryRecvError::Empty) => return,
            Err(TryRecvError::Disconnected) => Err(quietdesk_core::error::DeskError::platform("中继测速未能完成。")),
        };
        let available = self.relay_available(&pending.reference);
        self.synced_probe = None;
        if !available {
            self.alert("此账号中继节点已不可用，请重新选择节点。");
            return;
        }
        match result {
            Ok(info) => {
                let registration = match info.device_online {
                    Some(true) => "\n本机已登记",
                    Some(false) => "\n本机未登记",
                    None => "",
                };
                self.alert(&format!("中继往返延迟 {:.1} 毫秒{registration}", info.latency_ms));
            }
            Err(error) => self.alert(&error.to_string()),
        }
    }

    pub(super) fn connect(&mut self) {
        let mut address = self.text(ADDRESS);
        let relay = self.draft_synced_relay.borrow().clone();
        if let Some(relay) = relay {
            let Ok(device) = Uuid::parse_str(address.trim()) else {
                return self.alert(L::uuid_required.text());
            };
            if device.is_nil() {
                return self.alert(L::uuid_required.text());
            }
            let previous = self.selected().map(|index| self.settings.connections[index].clone());
            return self.connect_synced_relay(relay.for_device(device), &self.text(CODE), previous);
        }
        match parse_account_address(&address) {
            Ok(Some(nid)) => return self.open_account_device(nid, true),
            Err(error) => return self.alert(&error.to_string()),
            Ok(None) => {}
        }
        if !address.is_empty() && self.workspace.tailscale_mode() && ViewerTarget::embedded_host(&address).is_none() {
            address = format!("tailscale:{address}");
        }
        let Ok(port) = self.text(PORT).parse::<u16>() else { return self.alert(L::port_invalid.text()) };
        let draft = self.draft_tailnet.borrow();
        let (source, control) = draft.as_ref().map_or((None, None), |route| route.preference(&address));
        let control = control.map(str::to_owned);
        drop(draft);
        let previous = self.selected().map(|index| self.settings.connections[index].clone());
        self.connect_to(address, port, &self.text(CODE), (source, control.as_deref()), previous);
    }

    pub(super) fn connect_to(
        &mut self,
        address: String,
        port: u16,
        code: &str,
        (source, control_url): (Option<TailnetSource>, Option<&str>),
        previous: Option<Connection>,
    ) {
        self.connect_to_with_mode(address, port, code, (source, control_url), previous, self.settings.default_view_only);
    }

    pub(super) fn connect_to_with_mode(
        &mut self,
        address: String,
        port: u16,
        code: &str,
        (source, control_url): (Option<TailnetSource>, Option<&str>),
        previous: Option<Connection>,
        view_only: bool,
    ) {
        if let Err(message) = validate_direct_endpoint(&address, port) {
            return self.alert(message.text());
        }
        let target = ViewerTarget::parse(&address, port, source, control_url, Some(self.tailnet.router()));
        self.open_manual_viewer(target, port, code, None, previous, view_only);
    }

    pub(super) fn connect_synced_relay(&mut self, relay: RelayReference, code: &str, previous: Option<Connection>) {
        self.connect_synced_relay_with_mode(relay, code, previous, self.settings.default_view_only);
    }

    pub(super) fn connect_synced_relay_with_mode(&mut self, relay: RelayReference, code: &str, previous: Option<Connection>, view_only: bool) {
        let target = match account_synced_relay::Target::new(self.account.clone(), relay.clone()) {
            Ok(target) => ViewerTarget::relayed(target),
            Err(error) => return self.alert(&error.to_string()),
        };
        self.open_manual_viewer(Ok(target), 0, code, Some(relay), previous, view_only);
    }

    pub(super) fn open_manual_viewer(
        &mut self,
        target: quietdesk_core::error::Result<ViewerTarget>,
        port: u16,
        code: &str,
        synced_relay: Option<RelayReference>,
        previous: Option<Connection>,
        view_only: bool,
    ) {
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
            video_preset_id: None,
            address: target.address_label(),
            port,
            name: String::new(),
            code: stored,
            device_id: None,
            tailnet_source: None,
            tailnet_control_url: None,
            id_trust: None,
            synced_relay,
        };
        match canvas::open(
            &self.runtime,
            self.window,
            ViewerLaunch::ordinary(target, Some(key), saved_scenario).with_preferences(
                view_only,
                &self.account,
                if connection.synced_relay.is_some() { ReportEntry::Relay } else { ReportEntry::Manual },
            ),
            &self.settings,
            self.local_identity.clone(),
            self.auto_reconnect.subscribe(),
        ) {
            Ok(window) => {
                self.viewers.push((window, Some(ViewerHistory { connection, previous, confirmed: false, account: None })));
                self.sync_controlled_banner();
            }
            Err(error) => self.alert(&format!("无法打开远程窗口：{error}")),
        }
    }

    pub(super) fn connect_selected(&mut self) {
        self.connect_selected_with_mode(self.settings.default_view_only);
    }

    pub(super) fn connect_selected_with_mode(&mut self, view_only: bool) {
        let Some(connection) = self.selected().map(|index| self.settings.connections[index].clone()) else { return };
        match parse_account_address(&connection.address) {
            Ok(Some(nid)) => return self.open_account_device_with_mode(nid, true, view_only),
            Err(error) => return self.alert(&error.to_string()),
            Ok(None) => {}
        }
        let Some(code) = unprotect(&connection.code) else {
            self.alert(L::stored_code_unreadable.text());
            return;
        };
        if let Some(relay) = connection.synced_relay.clone() {
            return self.connect_synced_relay_with_mode(relay, &code, Some(connection), view_only);
        }
        self.connect_to_with_mode(
            connection.address.clone(),
            connection.port,
            &code,
            (connection.tailnet_source, connection.tailnet_control_url.as_deref()),
            Some(connection.clone()),
            view_only,
        );
    }
}
