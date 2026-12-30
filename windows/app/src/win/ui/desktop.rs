//! The workspace is a child, never a listener. Keep all model access on the
//! Win32 thread; the pipe threads only frame messages and wake this window.
use super::*;
use crate::native_inbox::Inbox;
use crate::win::account::DirectoryDevice;
use quietdesk_workspace_protocol as wire;
use std::io::{self, BufReader, Write};
use std::os::windows::process::CommandExt;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{SyncSender, sync_channel};
use std::thread;
use wire::{Action, Control, Event, Lifecycle, MAX_REPLY, MAX_REQUEST, Preference, Reply, Request, WindowCommand};

pub(in crate::win) mod panels;

pub(super) const WM_WORKSPACE: u32 = WM_APP + 98;
#[cfg(feature = "desktop-workspace")]
const WORKSPACE: &[u8] = include_bytes!(concat!(env!("QUIETDESK_WORKSPACE_DIR"), "/QuietDeskWorkspace.exe"));
#[cfg(feature = "desktop-workspace")]
const LOADER: &[u8] = include_bytes!(concat!(env!("QUIETDESK_WORKSPACE_DIR"), "/WebView2Loader.dll"));

#[cfg(not(feature = "desktop-workspace"))]
const WORKSPACE: &[u8] = &[];
#[cfg(not(feature = "desktop-workspace"))]
const LOADER: &[u8] = &[];

enum Incoming {
    Request(Instant, Request),
    Stroke(Instant, wire::Stroke),
    Event(Instant, Event),
    Disconnected,
}

enum Destination {
    Files,
    Mapping(String, Box<crate::win::account_routes::ViewerToolsRoute>),
    ById(DeviceId, ViewerMode),
}

struct PendingNavigation {
    id: String,
    scope: String,
    sent: Instant,
    destination: Destination,
}

pub(super) struct Workspace {
    navigation: Option<PendingNavigation>,
    child: Child,
    input: SyncSender<Vec<u8>>,
    feed: wire::Feed,
    messages: Arc<Inbox<Incoming>>,
    started: Instant,
    ready: bool,
    focused: bool,
    pub(super) visible: bool,
    saved: Vec<(String, Connection)>,
    panels: panels::Panels,
}

impl Drop for Workspace {
    fn drop(&mut self) {
        // The only child we stop is the UI we started. A crash must not stop
        // the remote session, the tray, or any of the unattended processes.
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Workspace {
    fn snapshot(&mut self, main: &Main) -> wire::Snapshot {
        use wire::{Device, Page, Setting, Source};
        let account = main.account.get().and_then(|account| account.current_snapshot()).filter(|s| matches!(s.phase, Phase::LoggedIn | Phase::Suspended));
        let mut devices = Vec::new();
        let peers = account.as_ref().map(|s| s.devices.as_slice()).unwrap_or_default();
        if let Some(state) = &account {
            for peer in peers.iter().filter(|peer| !peer.local && peer.represented_by.is_none()) {
                let device = &peer.device;
                let book = main.directory.value("personal", device.uuid);
                let title = book["alias"].as_str().filter(|alias| !alias.is_empty()).unwrap_or(&device.name);
                let mut keywords = vec![device.name.clone(), device.nid.to_string()];
                let pinned = book["pinned"] == true;
                keywords.extend(book["tags"].as_array().into_iter().flatten().filter_map(|v| v.as_str().map(str::to_owned)));
                if let Some(alias) = book["alias"].as_str() {
                    keywords.push(alias.into());
                }
                let connectable = state.membership().is_some() && peer.status == DeviceStatus::Connectable;
                devices.push(Device {
                    id: peer_id(state, peer),
                    name: title.to_owned(),
                    endpoint: format!("ID {}", device.nid),
                    platform: Some(device.platform.clone()),
                    source: Source::Account,
                    online: Some(peer.status != DeviceStatus::Offline),
                    favorite: pinned,
                    keywords,
                    connectable,
                    files: connectable,
                });
            }
            devices.sort_by_key(|d| (!d.favorite, d.online != Some(true)));
        }
        // Opaque row tokens are local to this process and rotate whenever
        // a saved target or its protected credentials change.
        self.saved.truncate(main.settings.connections.len());
        for (index, record) in main.settings.connections.iter().enumerate() {
            if !self.saved.get(index).is_some_and(|(_, saved)| saved == record) {
                let row = (format!("s:{}", Uuid::new_v4()), record.clone());
                if index == self.saved.len() {
                    self.saved.push(row);
                } else {
                    self.saved[index] = row;
                }
            }
            let nid = parse_account_address(&record.address).ok().flatten();
            if peers.iter().any(|p| !p.local && (p.matches_saved_device_id(record.device_id) || Some(p.device.nid) == nid)) {
                continue;
            }
            let endpoint = if record.address.contains("://") || record.address.contains('@') {
                String::new()
            } else if let Some(nid) = nid {
                format!("ID {nid}")
            } else {
                record.endpoint_label()
            };
            devices.push(Device {
                id: self.saved[index].0.clone(),
                name: device_display_name(record.display_name()),
                endpoint,
                platform: None,
                source: Source::Saved,
                keywords: record.device_id.map(|id| id.to_string()).into_iter().collect(),
                online: None,
                favorite: record.details.as_ref().is_some_and(|details| details.favorite),
                connectable: true,
                files: panels::Panels::paired_file_record(main, record),
            });
        }
        let sessions = main.workspace_sessions();
        let mut pages = vec![Page::Devices, Page::NewConnection, Page::ById, Page::Sharing, Page::Relay, Page::Account, Page::Files, Page::Settings];
        pages.extend([Page::Lines, Page::Quality, Page::Proxy, Page::Mappings, Page::History, Page::Benchmark]);
        if let Some(state) = account.as_ref().filter(|s| s.membership().is_some()) {
            pages.extend([Page::Access, Page::Wall]);
            if state.server.features.temporary_assist {
                pages.push(Page::Assistance);
            }
            if state.id_connect.is_some() {
                pages.push(Page::Identity);
            }
        }
        if main.updater.config.enabled() {
            pages.push(Page::Updates);
        }
        let share = &main.account_share;
        let shortcuts = &main.settings.shortcuts;
        wire::Snapshot {
            revision: 0,
            platform: wire::Platform::Windows,
            language: if english() { "en" } else { "zh-Hans" }.into(),
            version: env!("QUIETDESK_VERSION").into(),
            build: env!("QUIETDESK_BUILD_NUMBER").parse().expect("validated build number"),
            computer: computer_name(),
            account: account.as_ref().and_then(|s| s.account.as_ref()).map(|profile| profile.name.clone()),
            signed_in: account.is_some(),
            devices,
            sessions,
            sharing: wire::Sharing {
                prompt: None,
                active: share.sharing,
                working: main.requested_share.is_some() && !share.sharing,
                port: if share.sharing { Some(share.port) } else { Some(main.settings.port) },
                addresses: if share.sharing { share.lan.clone() } else { local_addresses() }.iter().map(ToString::to_string).collect(),
                capture: None,
                control: None,
                viewers: main
                    .participants
                    .iter()
                    .map(|peer| {
                        let status = if peer.controls { panels::t("控制中", "Controlling") } else { panels::t("仅观看", "View only") };
                        format!("{} · {status}", peer.name)
                    })
                    .collect(),
            },
            preferences: vec![
                Setting { key: Preference::AutoReconnect, value: main.settings.auto_reconnect, effective: None },
                Setting { key: Preference::DefaultViewOnly, value: main.settings.default_view_only, effective: None },
                Setting { key: Preference::NetworkHud, value: main.settings.show_network_hud, effective: None },
                Setting { key: Preference::Clipboard, value: main.settings.clipboard, effective: None },
                Setting { key: Preference::SystemShortcuts, value: main.settings.forward_system_shortcuts, effective: None },
                Setting { key: Preference::CapsLock, value: main.settings.caps_forwarding, effective: None },
            ],
            pages,
            shortcuts: Some(wire::Shortcuts {
                cycle: shortcuts.switch_device.accelerator_text(),
                connect: shortcuts.connect_selected.accelerator_text(),
                files: shortcuts.open_file_transfer.accelerator_text(),
                talk_session: main
                    .extension_tools
                    .snapshot
                    .filter(|s| s.permissions().contains(quietdesk_core::session_permissions::SessionPermission::TALK_TO_VIEWER))
                    .map(|s| s.session_id.to_string()),
            }),
            busy: main.modal_prompt_open.load(Ordering::Acquire) || !unsafe { IsWindowEnabled(main.window).as_bool() },
            notice: main.notice.borrow().as_ref().map(|(id, text)| wire::Notice { id: id.clone(), source: "desktop".into(), text: text.clone() }),
            document: self.panels.document(main, self.focused),
        }
    }

    fn spawn(window: HWND, visible: bool) -> io::Result<Self> {
        let root = crate::win::account_helper::helper_root()?.join("Workspace");
        std::fs::create_dir_all(&root)?;
        let executable = root.join("QuietDeskWorkspace.exe");
        // Validate both images before starting, including WebView2's GNU loader.
        let _exe = crate::win::account_helper::prepare_image(&executable, WORKSPACE)?;
        let _dll = crate::win::account_helper::prepare_image(&root.join("WebView2Loader.dll"), LOADER)?;
        let mut child = Command::new(&executable)
            .arg("--workspace")
            .current_dir(&root)
            .creation_flags(0x0800_0000)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        let mut output = BufReader::new(child.stdout.take().unwrap());
        let mut writer = child.stdin.take().unwrap();
        let (input, queue) = sync_channel::<Vec<u8>>(8);
        let messages = Arc::new(Inbox::default());
        let sender = messages.clone();
        let hwnd = window.0 as usize;
        thread::spawn(move || {
            let post = |message: Incoming| {
                sender.send(message, |_, _| false, false, || unsafe { PostMessageW(Some(HWND(hwnd as _)), WM_WORKSPACE, WPARAM(0), LPARAM(0)).is_ok() });
            };
            while let Ok(bytes) = wire::receive(&mut output, MAX_REQUEST) {
                if let Ok(request) = serde_json::from_slice::<Request>(&bytes) {
                    post(Incoming::Request(Instant::now(), request));
                } else if let Ok(event) = serde_json::from_slice::<Lifecycle>(&bytes) {
                    post(Incoming::Event(Instant::now(), event.event));
                } else if let Ok(input) = serde_json::from_slice::<wire::BoardInput>(&bytes) {
                    post(Incoming::Stroke(Instant::now(), input.stroke));
                } else {
                    break;
                }
            }
            post(Incoming::Disconnected);
        });
        thread::spawn(move || {
            for frame in queue {
                if writer.write_all(&frame).is_err() {
                    break;
                }
            }
        });
        Ok(Self {
            navigation: None,
            child,
            feed: wire::Feed::default(),
            messages,
            input,
            visible,
            started: Instant::now(),
            ready: false,
            focused: false,
            saved: Vec::new(),
            panels: panels::Panels::default(),
        })
    }

    fn send(&self, message: &impl serde::Serialize) -> bool {
        wire::encode(message, MAX_REPLY).is_ok_and(|frame| self.input.try_send(frame).is_ok())
    }

    fn show(&mut self) -> bool {
        self.visible = true;
        if !self.ready {
            return true;
        }
        let _ = unsafe { AllowSetForegroundWindow(self.child.id()) };
        self.send(&Control { window: WindowCommand::Show })
    }

    fn handle(&mut self, main: &mut Main, message: Incoming) -> bool {
        match message {
            Incoming::Disconnected => return false,
            Incoming::Stroke(sent, stroke) => {
                if self.ready && self.visible && self.focused && sent.elapsed() <= Duration::from_millis(500) {
                    self.panels.draw(main, quietdesk_desktop_native::session::board::Edit::Mark(stroke));
                }
            }
            Incoming::Event(_, Event::Ready) => {
                self.ready = true;
                return !self.visible || self.show();
            }
            Incoming::Event(_, Event::Focus) => {
                self.focused = true;
                self.visible = true;
                main.refresh_startup();
            }
            Incoming::Event(sent, Event::TalkDown(id)) => {
                if self.ready
                    && self.visible
                    && sent.elapsed() < Duration::from_secs(1)
                    && main.extension_tools.snapshot.is_some_and(|s| s.session_id.to_string() == id)
                {
                    main.talk_key(true, false);
                }
            }
            Incoming::Event(_, Event::TalkUp) => {
                main.talk_key(false, false);
            }
            Incoming::Event(_, Event::Blur) => {
                self.focused = false;
                main.talk_key(false, false);
                self.panels.hide_codes();
            }
            Incoming::Event(_, Event::Close) => {
                self.navigation = None;
                self.focused = false;
                main.talk_key(false, false);
                self.panels.dismiss();
                self.visible = false;
                if !main.tray_available {
                    return self.show();
                }
            }
            Incoming::Event(_, Event::Quit) => unsafe { PostQuitMessage(0) },
            Incoming::Request(sent, Request { id, action }) => {
                if let Action::Command { scope, operation: wire::rpc::Operation::ReadDirectory(query) } = &action {
                    let result = if self.ready && self.visible && action.valid() && sent.elapsed() <= Duration::from_secs(10) {
                        self.panels.directory(main, scope, query)
                    } else {
                        Err("stale".into())
                    };
                    let (rows, error) = match result {
                        Ok(rows) => (Some(rows), None),
                        Err(error) => (None, Some(error)),
                    };
                    return self.send(&Reply { id, state: None, update: None, error, rows });
                }
                let baseline = matches!(action, Action::Refresh);
                let result: Result<(), wire::rpc::Failure> = if sent.elapsed() > Duration::from_secs(10) {
                    Err("timeout".into())
                } else if !action.valid() {
                    Err("invalid".into())
                } else if matches!(action, Action::Refresh) {
                    Ok(())
                } else if !self.ready || main.modal_prompt_open.load(Ordering::Acquire) || !unsafe { IsWindowEnabled(main.window).as_bool() } {
                    Err("busy".into())
                } else if let Action::Command { scope, operation } = action {
                    self.panels.execute(main, &scope, operation)
                } else {
                    self.dispatch(main, action).map_err(Into::into)
                };
                main.transfer_active = self.panels.files.transferring() || self.panels.mappings.running();
                let (state, update) = if result.is_err() {
                    (None, None)
                } else {
                    let view = self.snapshot(main);
                    if baseline { (Some(self.feed.baseline(view)), None) } else { (None, self.feed.advance(view)) }
                };
                return self.send(&Reply { id, state, update, rows: None, error: result.err() });
            }
        }
        true
    }

    fn publish(&mut self, main: &Main) -> bool {
        if !self.ready || !self.visible {
            return true;
        }
        let state = self.snapshot(main);
        self.feed.advance(state).is_none_or(|update| self.send(&update))
    }

    fn navigate(&mut self, main: &mut Main, destination: Destination) -> Result<(), &'static str> {
        match destination {
            Destination::Files => {
                main.ensure_account();
                self.panels.open(main, wire::Page::Files);
            }
            Destination::ById(nid, mode) => self.panels.request_id(main, nid, mode),
            Destination::Mapping(name, route) => {
                if !route.active() {
                    return Err("stale");
                }
                self.panels.open(main, wire::Page::Mappings);
                self.panels.mappings.use_session(name, *route);
            }
        }
        Ok(())
    }

    fn dispatch(&mut self, main: &mut Main, action: Action) -> Result<(), &'static str> {
        match action {
            Action::Command { .. } => return Err("stale"),
            Action::Refresh => {}
            Action::AnswerNavigation { id, accept } => {
                if self.navigation.as_ref().is_none_or(|request| request.id != id) {
                    return Err("stale");
                }
                let request = self.navigation.take().ok_or("stale")?;
                if accept {
                    if !self.visible || request.scope != self.panels.token || request.sent.elapsed() > Duration::from_secs(90) {
                        return Err("stale");
                    }
                    self.navigate(main, request.destination)?;
                }
            }
            Action::MoveSaved { .. } => return Err("invalid"), // Windows orders records by recency.
            Action::Dismiss => self.panels.dismiss(),
            Action::DismissNotice { id } => {
                let mut current = main.notice.borrow_mut();
                if !current.as_ref().is_some_and(|(shown, _)| shown == &id) {
                    return Err("stale");
                }
                *current = None;
            }
            Action::Open { page } => {
                use wire::Page;
                match page {
                    Page::Sharing => main.refresh_displays(),
                    Page::Account | Page::Files => {
                        main.ensure_account();
                    }
                    Page::Updates if main.updater.config.enabled() => {
                        if !main.updater.busy() && main.updater.manifest.is_none() {
                            main.updater.start_check(main.window, WM_UPDATE_EVENT, true);
                        }
                    }
                    Page::Wall if main.account.get().and_then(|account| account.current_snapshot()).and_then(|s| s.membership()).is_some() => {}
                    Page::Assistance
                        if main
                            .account
                            .get()
                            .and_then(|account| account.current_snapshot())
                            .is_some_and(|s| s.membership().is_some() && s.server.features.temporary_assist) => {}
                    Page::Settings
                    | Page::History
                    | Page::Benchmark
                    | Page::Mappings
                    | Page::Proxy
                    | Page::Relay
                    | Page::Lines
                    | Page::ById
                    | Page::NewConnection
                    | Page::Identity
                    | Page::Access
                    | Page::Quality => {}
                    _ => return Err("invalid"),
                }
                self.panels.open(main, page);
            }
            Action::SetPreference { key, value } => main.set_workspace_preference(key, value)?,
            Action::FocusSession { ref id } | Action::EndSession { ref id } => {
                main.viewer_action(id, matches!(action, Action::EndSession { .. }))?;
            }
            Action::Connect { ref id, .. } | Action::Transfer { ref id } | Action::Inspect { ref id } => {
                if let Some(index) = self.saved.iter().position(|(token, _)| token == id) {
                    // Never address a mutable list by row number alone.
                    if main.settings.connections.get(index) != Some(&self.saved[index].1) {
                        return Err("stale");
                    }
                    let record = self.saved[index].1.clone();
                    if matches!(action, Action::Transfer { .. }) {
                        return self.panels.open_paired_record(main, index, &record, "", wire::rpc::LaunchMode::Files).map_err(|_| "stale");
                    }
                    if let Action::Connect { view_only, .. } = action {
                        return self.panels.connect_saved(main, index, &record, "", view_only.into());
                    }
                    self.panels.inspect_saved(main, index, record);
                    return Ok(());
                }
                let account = main.account.get().ok_or("stale")?;
                let state = account.current_snapshot().ok_or("stale")?;
                let owner = state.membership().ok_or("stale")?;
                let device = state.devices.iter().find(|p| !p.local && p.represented_by.is_none() && peer_id(&state, p) == *id).ok_or("stale")?;
                if matches!(action, Action::Inspect { .. }) {
                    self.panels.inspect_peer(main, device.device.uuid);
                    return Ok(());
                }
                if main.account_ui.dirty {
                    return Err("busy");
                }
                let nid = directory_target(&state, device.device.uuid).ok_or("stale")?;
                if let Action::Connect { view_only, .. } = action {
                    main.open_id_snapshot_with_mode(account, &state, nid, false, None, view_only);
                } else {
                    let target = crate::win::account_routes::ViewerTarget::new(account, owner, nid, Some(device.device.uuid), None, None);
                    self.panels.open(main, wire::Page::Files);
                    self.panels.files.browse(&main.runtime, target, device.device.name.clone())?;
                }
            }
        }
        Ok(())
    }
}

fn peer_id(state: &Snapshot, peer: &DirectoryDevice) -> String {
    format!("a:{}:{}:{}", state.account.as_ref().map_or(Uuid::nil(), |p| p.id), state.device.uuid, peer.device.uuid)
}

impl Main {
    pub(super) fn workspace_sessions(&self) -> Vec<wire::Session> {
        self.viewers
            .iter()
            .map(|(viewer, history)| {
                let mut title = [0u16; 512];
                let length = unsafe { GetWindowTextW(viewer.window, &mut title) }.max(0) as usize;
                let title = String::from_utf16_lossy(&title[..length]);
                let fallback = history.as_ref().map(|h| device_display_name(&h.connection.name)).unwrap_or_else(|| "QuietDesk".into());
                wire::Session { id: viewer.workspace_id.clone(), title: if title.is_empty() { fallback } else { title }, status: None }
            })
            .collect()
    }

    pub(super) fn viewer_action(&self, id: &str, disconnect: bool) -> Result<(), &'static str> {
        let (viewer, _) = self.viewers.iter().find(|(viewer, _)| viewer.workspace_id == id).ok_or("stale")?;
        unsafe {
            if disconnect {
                PostMessageW(Some(viewer.window), WM_CLOSE, WPARAM(0), LPARAM(0)).map_err(|_| "stale")?;
            } else {
                let _ = ShowWindow(viewer.window, SW_RESTORE);
                let _ = SetForegroundWindow(viewer.window);
            }
        }
        Ok(())
    }

    pub(super) fn menu_page(&mut self, page: wire::Page) {
        if !self.reopen_workspace() {
            return;
        }
        let Some(mut desktop) = self.desktop.take() else { return };
        if desktop.ready {
            let _ = desktop.send(&Control { window: WindowCommand::Navigate(wire::Navigation { page, id: None }) });
        } else {
            let _ = desktop.dispatch(self, Action::Open { page });
        }
        self.desktop = Some(desktop);
    }

    pub(super) fn menu_quit(&self) {
        if let Some(desktop) = self.desktop.as_ref().filter(|d| d.ready && d.visible) {
            let _ = desktop.send(&Control { window: WindowCommand::RequestQuit });
        } else {
            unsafe { PostQuitMessage(0) };
        }
    }

    pub(super) fn session_workspace(&mut self, route: Option<crate::win::account_routes::ViewerToolsRoute>, name: String) {
        let destination = route.map_or(Destination::Files, |route| Destination::Mapping(name, Box::new(route)));
        self.navigate_workspace(destination);
    }

    pub(super) fn request_workspace_id(&mut self, nid: DeviceId, mode: ViewerMode) {
        self.navigate_workspace(Destination::ById(nid, mode));
    }

    fn navigate_workspace(&mut self, destination: Destination) {
        if !self.reopen_workspace() {
            return;
        }
        let Some(mut desktop) = self.desktop.take() else { return };
        if !desktop.ready {
            let _ = desktop.navigate(self, destination);
        } else if desktop.navigation.is_none() {
            let page = match &destination {
                Destination::Mapping(..) => wire::Page::Mappings,
                Destination::Files => wire::Page::Files,
                Destination::ById(..) => wire::Page::ById,
            };
            let id = Uuid::new_v4().to_string();
            if desktop.send(&Control { window: WindowCommand::Navigate(wire::Navigation { page, id: Some(id.clone()) }) }) {
                desktop.navigation = Some(PendingNavigation { id, scope: desktop.panels.token.clone(), sent: Instant::now(), destination });
            }
        }
        self.desktop = Some(desktop);
    }

    pub(super) fn start_workspace(&mut self, visible: bool) {
        // No elevated WebView and no user-writable executable loaded by a privileged host.
        #[cfg(test)]
        if std::env::var_os("QUIETDESK_WINDOW_HOST_FIXTURE").is_some() {
            return;
        }
        let error = if inject::is_process_elevated() {
            panels::t(
                "请以普通用户身份打开 QuietDesk。需要管理员权限的服务会单独请求授权。",
                "Start QuietDesk as a standard user. Services request elevation separately.",
            )
        } else if WORKSPACE.is_empty() {
            panels::t("此构建未打包桌面工作台，请使用完整的 QuietDesk 安装包。", "This build does not include the workspace. Use a packaged QuietDesk build.")
        } else {
            match Workspace::spawn(self.window, visible) {
                Ok(mut desktop) => {
                    if let Some(panels) = self.detached.take() {
                        desktop.panels = panels;
                    }
                    self.desktop = Some(desktop);
                    return;
                }
                Err(error) => log::warn!("could not launch workspace ({:?})", error.kind()),
            }
            panels::t("工作台启动失败，请检查 WebView2 运行时并从托盘重试。", "Check the WebView2 runtime and retry from the tray.")
        };
        if visible {
            self.workspace_error(error);
        }
    }

    fn workspace_error(&self, error: &str) {
        self.modal_prompt_open.store(true, Ordering::Release);
        unsafe {
            MessageBoxW(Some(self.window), PCWSTR(wide(error).as_ptr()), w!("QuietDesk"), MB_OK | MB_ICONERROR);
        }
        self.modal_prompt_open.store(false, Ordering::Release);
    }

    pub(super) fn reopen_workspace(&mut self) -> bool {
        if !unsafe { IsWindowEnabled(self.window).as_bool() } {
            return false;
        }
        if let Some(desktop) = self.desktop.as_mut() {
            return desktop.show();
        }
        self.start_workspace(true);
        self.desktop.is_some()
    }

    pub(super) fn service_workspace(&mut self) {
        let Some(mut desktop) = self.desktop.take() else {
            if let Some(mut panels) = self.detached.take() {
                panels.mappings.tick(self);
                panels.files.synchronize(self.account.get().as_ref());
                self.transfer_active = panels.files.transferring() || panels.mappings.running();
                self.detached = Some(panels);
            }
            return;
        };
        if desktop.navigation.as_ref().is_some_and(|request| request.sent.elapsed() > Duration::from_secs(90)) {
            desktop.navigation = None;
        }
        desktop.panels.tick_assistance(self);
        desktop.panels.mappings.tick(self);
        desktop.panels.files.synchronize(self.account.get().as_ref());
        self.transfer_active = desktop.panels.files.transferring() || desktop.panels.mappings.running();
        let timed_out = !desktop.ready && desktop.started.elapsed() > Duration::from_secs(15);
        if !timed_out
            && let Ok(messages) = desktop.messages.take()
            && messages.into_iter().all(|message| desktop.handle(self, message))
            && desktop.publish(self)
        {
            self.desktop = Some(desktop);
        } else {
            self.talk_key(false, false);
            desktop.panels.dismiss();
            self.detached = Some(std::mem::take(&mut desktop.panels));
            let visible = desktop.visible;
            drop(desktop);
            if visible {
                self.workspace_error(panels::t(
                    "工作台连接中断。可从托盘重新打开，运行中的会话不会随窗口关闭。",
                    "Workspace disconnected. Reopen it from the tray. Existing sessions remain active.",
                ));
            }
        }
    }

    fn set_workspace_preference(&mut self, key: Preference, value: bool) -> Result<(), &'static str> {
        let toggle = match key {
            Preference::NetworkHud => Some((self.settings.show_network_hud, SettingsAction::ToggleNetworkHud)),
            Preference::Clipboard => Some((self.settings.clipboard, SettingsAction::ToggleClipboardSync)),
            Preference::SystemShortcuts => Some((self.settings.forward_system_shortcuts, SettingsAction::ToggleForwardSystemShortcuts)),
            Preference::CapsLock => Some((self.settings.caps_forwarding, SettingsAction::ToggleCapsForwarding)),
            _ => None,
        };
        if let Some((current, action)) = toggle {
            if current != value {
                self.apply_settings_actions([action]);
            }
            return Ok(());
        }
        let setting = match key {
            Preference::AutoReconnect => &mut self.settings.auto_reconnect,
            Preference::DefaultViewOnly => &mut self.settings.default_view_only,
            _ => return Err("invalid"),
        };
        let previous = std::mem::replace(setting, value);
        if self.settings.save().is_err() {
            match key {
                Preference::AutoReconnect => self.settings.auto_reconnect = previous,
                Preference::DefaultViewOnly => self.settings.default_view_only = previous,
                _ => unreachable!(),
            }
            return Err("failed");
        }
        if key == Preference::AutoReconnect {
            self.auto_reconnect.send_replace(value);
        }
        Ok(())
    }
}
