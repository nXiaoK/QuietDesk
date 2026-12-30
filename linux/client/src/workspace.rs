//! Single Linux controller for the offline Tauri workspace and native tray.
//! The account, session registry and credentials stay in the Rust process.
mod assistance;
mod background;
mod benchmark;
mod book;
mod diagnostics;
mod files;
mod identity;
mod inventory;
mod launcher;
mod mappings;
mod notes;
mod pipe;
mod preferences;
mod private;
mod profile;
mod proxy;
pub(crate) use proxy::install as install_proxies;
mod quality;
mod records;
mod relays;
mod sharing;
mod tools;
mod traffic;
mod tray;
mod viewers;
#[cfg(test)]
pub(crate) use viewers::fixture_id_viewer;
mod wake;
mod wall;

use crate::account::Bridge;
use crate::desktop::child::{Endpoint, Launch};
use inventory::{Context, Inventory, Owner, can_connect, device_id, membership, peer_id};
use pipe::{Incoming, Pipe};
use preferences::Preferences;
use profile::{Pending, Profile, Task};
use quietdesk_core::account::AccountBridge;
use quietdesk_workspace_protocol::{self as wire, Action, Event, Page, WindowCommand, rpc};
use rpc::Failure;
use serde_json::{Value, json};
use std::fs::{self, DirBuilder, OpenOptions};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use uuid::Uuid;
use viewers::Viewer;

fn token() -> String {
    Uuid::new_v4().to_string()
}
fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}
fn clean(data: &Value) -> String {
    data.as_str().map(|s|s.chars().filter(|c|!c.is_control()&&!matches!(c,'\u{061c}'|'\u{200e}'|'\u{200f}'|'\u{2028}'..='\u{202e}'|'\u{2066}'..='\u{2069}')).take(160).collect()).unwrap_or_default()
}
fn computer() -> String {
    let name = fs::read_to_string("/etc/hostname").unwrap_or_default();
    let name = name.trim();
    if name.is_empty() {
        "Linux".into()
    } else {
        quietdesk_core::messages::device_display_name(name)
    }
}

struct Desk {
    tool_navigation: Option<viewers::navigation::Pending>,
    assist: assistance::Assistance,
    background: background::Background,
    history: diagnostics::History,
    proxy: Option<rpc::ProxyState>,
    benchmark: Option<benchmark::Test>,
    relays: relays::Relays,
    wall: quietdesk_desktop_native::wall::Grid,
    book: book::Book,
    networks: wake::Networks,
    records: records::Records,
    files: files::Center,
    mappings: mappings::Mappings,
    spend: quietdesk_desktop_native::spending::Approval,
    host: sharing::Host,
    directory: PathBuf,
    computer: String,
    prefs: Preferences,
    account: Inventory,
    profile: Profile,
    traffic: wire::traffic::Traffic,
    viewers: Vec<Viewer>,
    epoch: String,
    selected: Option<String>,
    scope: String,
    page: Page,
    notice: Option<wire::Notice>,
    pending: Option<Pending>,
    message: Option<String>,
    warning: Option<String>,
    focused: bool,
    discovery: launcher::Discovery,
}

impl Desk {
    fn new(directory: PathBuf) -> crate::Result<Self> {
        let prefs = Preferences::load(&directory)?;
        let host = sharing::Host::new(
            std::net::SocketAddr::new(prefs.bind, prefs.port),
            prefs.session_mic,
            prefs.control,
        );
        Ok(Self {
            background: Default::default(),
            tool_navigation: None,
            assist: Default::default(),
            wall: Default::default(),
            benchmark: None,
            proxy: None,
            history: diagnostics::History::load(directory.clone()),
            book: Default::default(),
            networks: Default::default(),
            relays: relays::Relays::load(&directory),
            records: records::Records::load(directory.clone()),
            files: files::Center::new(directory.clone()),
            spend: Default::default(),
            mappings: Default::default(),
            prefs,
            host,
            directory,
            computer: computer(),
            account: Inventory::start(),
            profile: Profile::default(),
            traffic: Default::default(),
            viewers: vec![],
            epoch: token(),
            selected: None,
            scope: token(),
            page: Page::NewConnection,
            notice: None,
            pending: None,
            message: None,
            warning: None,
            focused: false,
            discovery: Default::default(),
        })
    }
    fn t(&self, zh: &'static str, en: &'static str) -> &'static str {
        if self.prefs.english() { en } else { zh }
    }

    fn alert(&mut self, text: &str) {
        self.notice = Some(wire::Notice {
            id: token(),
            source: "desktop".into(),
            text: text.to_string(),
        });
    }

    fn apply_preferences(&mut self, settings: Preferences) -> Result<(), Failure> {
        settings
            .save(&self.directory)
            .map_err(|_| Failure::reason(self.t("设置保存失败", "Could not save preferences.")))?;
        self.prefs = settings;
        Ok(())
    }

    fn pages(&self) -> Vec<Page> {
        let mut pages = vec![
            Page::Devices,
            Page::NewConnection,
            Page::ById,
            Page::Account,
            Page::Lines,
            Page::Relay,
            Page::Benchmark,
            Page::Proxy,
            Page::Mappings,
            Page::Files,
            Page::Wall,
            Page::History,
            Page::Sharing,
            Page::Settings,
            Page::Quality,
        ];
        if self.account.context.owner.is_some() && self.account.state["idConnect"].is_object() {
            pages.push(Page::Identity);
        }
        if self.assist_account().is_some() {
            pages.push(Page::Assistance);
        }
        pages
    }

    fn open(&mut self, page: Page) {
        self.tool_navigation = None;
        self.end_assist();
        self.spend.close();
        self.spend = Default::default();
        self.viewers.iter().for_each(Viewer::clear_preview);
        self.wall = Default::default();
        self.host.redact();
        self.mappings.leave();
        self.proxy = None;
        self.benchmark = None;
        self.history.leave();
        self.files.leave();
        self.relays.leave();
        if page == Page::Relay {
            self.relays.enter();
        }
        if page == Page::Quality {
            self.check_login();
        }
        if page == Page::Sharing {
            self.host.refresh();
        }
        self.scope = token();
        self.selected = None;
        self.discovery.cancel_probe();
        self.message = None;
        self.warning = None;
        self.profile = Profile::default();
        self.traffic = Default::default();
        self.page = page;
    }

    fn blur(&mut self) {
        self.spend.close();
        self.spend = Default::default();
        self.viewers.iter().for_each(Viewer::clear_preview);
        self.wall.pause();
        self.focused = false;
        self.host.redact();
        self.profile.blur();
        self.assist.controller.blur();
        self.traffic.blur();
    }

    fn sessions(&self) -> Vec<wire::Session> {
        self.viewers.iter().filter_map(Viewer::snapshot).collect()
    }

    fn snapshot(&mut self) -> wire::Snapshot {
        if matches!(self.page, Page::Devices | Page::NewConnection | Page::ById) {
            self.networks.update(false);
        }
        let content = match self.page {
            Page::Assistance => rpc::Content::Assistance(Box::new(self.assist_view())),
            Page::History => rpc::Content::History(Box::new(self.history_view())),
            Page::Wall => rpc::Content::Wall(Box::new(self.wall_view())),
            Page::Files => rpc::Content::Files(Box::new(self.file_view())),
            Page::Mappings => rpc::Content::Mappings(Box::new(self.mapping_view())),
            Page::Identity => rpc::Content::Identity(Box::new(self.identity_view())),
            Page::Sharing => rpc::Content::Sharing(Box::new(self.host_view())),
            Page::Account => rpc::Content::Account(Box::new(self.account_view())),
            Page::Proxy => rpc::Content::Proxy(Box::new(self.proxy_state())),
            Page::Benchmark => rpc::Content::Benchmark(Box::new(self.benchmark_view())),
            Page::Relay => rpc::Content::Relay(Box::new(self.relay_view())),
            Page::Lines => rpc::Content::Lines(Box::new(self.traffic_view())),
            Page::Quality => rpc::Content::Quality(Box::new(self.quality_view())),
            Page::Settings => rpc::Content::Settings(Box::new(self.prefs.view())),
            Page::Devices => rpc::Content::Devices(Box::new(rpc::DeviceState {
                card: self.selected.as_deref().and_then(|id| self.card(id)),
            })),
            _ => rpc::Content::Launcher(Box::new(self.launcher())),
        };
        let version = crate::version();
        let prefs = [
            (wire::Preference::AutoReconnect, self.prefs.retry),
            (wire::Preference::DefaultViewOnly, self.prefs.watch),
        ];
        wire::Snapshot {
            revision: 0,
            platform: wire::Platform::Linux,
            language: self.t("zh-Hans", "en").into(),
            version: version.version,
            build: version.build as u32,
            computer: self.computer.clone(),
            account: self.account.name(),
            signed_in: self.account.state["account"].is_object(),
            devices: self.devices(),
            sessions: self.sessions(),
            sharing: self.sharing(),
            pages: self.pages(),
            preferences: prefs
                .into_iter()
                .map(|(key, value)| wire::Setting {
                    key,
                    value,
                    effective: None,
                })
                .collect(),
            shortcuts: Some(self.prefs.shortcuts()),
            busy: false,
            notice: self.notice.clone(),
            document: Some(rpc::Document {
                spending: self.spend.prompt(),
                scope: self.scope.clone(),
                content,
                message: self.message.clone(),
                warning: self.warning.clone(),
            }),
        }
    }

    fn execute(&mut self, op: rpc::Operation) -> Result<(), Failure> {
        self.message = None;
        self.warning = None;
        if let rpc::Operation::AnswerSpending(input) = op {
            if !self.focused {
                return Err("stale".into());
            }
            return self.spend.answer(input);
        }
        if let rpc::Operation::AnswerVisitor(answer) = op {
            return if self.focused && self.host.live.answer(answer) {
                Ok(())
            } else {
                Err("stale".into())
            };
        }
        match self.page {
            Page::Assistance => self.change_assist(op),
            Page::Identity => self.change_identity(op),
            Page::Sharing if matches!(op, rpc::Operation::IdentityCode(_)) => {
                self.change_identity(op)
            }
            Page::Sharing => self.change_sharing(op),
            Page::History => self.change_history(op),
            Page::Wall => self.change_wall(op),
            Page::Proxy => self.save_proxy(op),
            Page::Benchmark => self.change_benchmark(op),
            Page::Relay => self.change_relay(op),
            Page::Files => self.change_files(op),
            Page::Mappings => self.change_mapping(op),
            Page::Account if self.pending.is_none() => self.change_account(op),
            Page::Lines
                if self.pending.is_none() || matches!(op, rpc::Operation::HideDeployment) =>
            {
                self.change_traffic(op)
            }
            Page::Account | Page::Lines => Err("busy".into()),
            Page::Quality => self.change_quality(op),
            Page::Settings => {
                if matches!(op, rpc::Operation::OpenReceivedFiles) {
                    let path = preferences::downloads().map_err(|_| "failed")?;
                    return profile::resource(path.to_str().ok_or("failed")?, true);
                }
                let mut prefs = self.prefs.clone();
                prefs.change(op)?;
                self.apply_preferences(prefs)
            }
            Page::Devices => self.device_action(op),
            Page::ById | Page::NewConnection => self.launch(op),
            _ => Err("stale".into()),
        }
    }

    fn action(&mut self, action: Action) -> Result<(), Failure> {
        match action {
            Action::AnswerNavigation { id, accept } => return self.confirm_tool(id, accept),
            Action::Dismiss => self.open(Page::NewConnection),
            Action::DismissNotice { id } if self.notice.as_ref().is_some_and(|n| n.id == id) => {
                self.notice = None
            }
            Action::Open { page } if page != Page::Devices && self.pages().contains(&page) => {
                self.open(page)
            }
            Action::Inspect { id } if self.devices().iter().any(|d| d.id == id) => {
                self.open(Page::Devices);
                self.selected = Some(id);
            }
            Action::Command { scope, operation } if scope == self.scope => {
                return self.execute(operation);
            }
            Action::Transfer { id } => return self.peer_files(&id),
            Action::Connect { id, view_only } => return self.connect(&id, view_only),
            Action::SetPreference { key, value } => {
                let mut prefs = self.prefs.clone();
                match key {
                    wire::Preference::AutoReconnect => prefs.retry = value,
                    wire::Preference::DefaultViewOnly => prefs.watch = value,
                    _ => return Err("stale".into()),
                }
                self.apply_preferences(prefs)?;
            }
            Action::FocusSession { id } => Viewer::action(&mut self.viewers, &id, false)?,
            Action::EndSession { id } => Viewer::action(&mut self.viewers, &id, true)?,
            _ => return Err("stale".into()),
        }
        Ok(())
    }

    fn tick(&mut self) -> bool {
        let previous = self.account.context.owner.clone();
        let server = self.account.state["server"]["url"].clone();
        let epoch = self.account.state["directoryEpoch"].as_u64();
        let changed = self.account.tick();
        if changed && epoch != self.account.state["directoryEpoch"].as_u64() {
            self.wall = Default::default();
        }
        if changed
            && (self.account.context.owner != previous
                || server != self.account.state["server"]["url"])
        {
            self.epoch = token();
            self.files.revoke();
            if matches!(
                self.page,
                Page::Files
                    | Page::History
                    | Page::Identity
                    | Page::Assistance
                    | Page::Sharing
                    | Page::Wall
                    | Page::Devices
                    | Page::Benchmark
                    | Page::Relay
                    | Page::Lines
                    | Page::Account
                    | Page::NewConnection
                    | Page::ById
            ) {
                self.open(if self.page == Page::Devices {
                    Page::NewConnection
                } else {
                    self.page
                });
            }
        }
        if changed {
            let access = self.host.live.read().access.clone();
            if let Some(access) = access {
                access.observe(&self.account.state);
                if !access.valid() {
                    self.host.live.stop()
                }
            }
        }
        self.tick_background();
        self.tick_relays(changed);
        if changed && self.page == Page::Benchmark {
            self.refresh_measurements()
        }
        let directory = self.book.tick(&self.account, self.prefs.english());
        let completed = self.poll_task();
        self.mappings.tick(&self.account, self.prefs.english());
        self.files
            .tick(&self.account, self.prefs.english(), self.spend.clone());
        self.records.bind(self.account.context.owner.clone());
        self.remember_connections();
        self.tick_history();
        let count = self.viewers.len();
        self.viewers.retain_mut(|v| v.alive(&self.account));
        self.tick_assist();
        self.discovery.poll()
            || self.poll_probe()
            || directory
            || completed
            || changed
            || count != self.viewers.len()
    }
}

impl Desk {
    fn model(&self) -> wire::tray::Model {
        let sharing = self.sharing();
        wire::tray::Model {
            english: self.prefs.english(),
            requested: sharing.working || sharing.active,
            sessions: self
                .sessions()
                .into_iter()
                .map(|s| (s.id, s.title))
                .collect(),
            guests: self.host.visitor().into_iter().collect(),
        }
    }

    fn menu(&mut self, pipe: &mut Pipe, action: wire::tray::Action) -> crate::Result<bool> {
        use wire::tray::Action::*;
        if !self.model().valid(&action) {
            return Ok(true);
        }
        match action {
            Show => pipe.show()?,
            Sharing | Files => {
                let page = if action == Files {
                    Page::Files
                } else {
                    Page::Sharing
                };
                pipe.show()?;
                if self.pages().contains(&page) {
                    if pipe.ready {
                        pipe.control(WindowCommand::Navigate(wire::Navigation { page, id: None }))?;
                    } else {
                        self.open(page);
                    }
                }
            }
            Focus(ref id) | Disconnect(ref id) => {
                let _ = Viewer::action(&mut self.viewers, id, matches!(action, Disconnect(_)));
            }
            Quit if pipe.ready && pipe.visible => pipe.control(WindowCommand::RequestQuit)?,
            Quit => return Ok(false),
            Share(true) => {
                let _ = self.start_sharing();
            }
            Share(false) => self.host.live.stop(),
            Remove(id) => {
                self.host.live.visitor(&id, false);
            }
        }
        Ok(true)
    }

    fn answer(
        &mut self,
        pipe: &mut Pipe,
        sent: Instant,
        request: wire::Request,
    ) -> crate::Result<()> {
        let wire::Request { id, action } = request;
        let baseline = matches!(action, Action::Refresh);
        let result: Result<(), Failure> = if sent.elapsed() > Duration::from_secs(10) {
            Err("timeout".into())
        } else if !action.valid() {
            Err("invalid".into())
        } else if baseline {
            self.account.refresh();
            Ok(())
        } else if !pipe.ready || !pipe.visible {
            Err("busy".into())
        } else {
            if let Action::Command {
                ref scope,
                operation: rpc::Operation::ReadDirectory(ref input),
            } = action
                && self.page == Page::Files
                && scope == &self.scope
            {
                let rows = self.files.read(input, self.prefs.english());
                return pipe.send(&wire::Reply {
                    id,
                    state: None,
                    update: None,
                    error: rows.as_ref().err().cloned(),
                    rows: rows.ok(),
                });
            }
            self.action(action)
        };
        let (state, update) = if result.is_err() {
            (None, None)
        } else if baseline {
            (Some(pipe.feed.baseline(self.snapshot())), None)
        } else {
            (None, pipe.feed.advance(self.snapshot()))
        };
        pipe.send(&wire::Reply {
            id,
            state,
            update,
            error: result.err(),
            rows: None,
        })
    }

    fn interact(
        &mut self,
        tray: &mut tray::Tray,
        pipe: &mut Pipe,
        event: Incoming,
    ) -> crate::Result<bool> {
        match event {
            Incoming::Disconnected => return Err("Workspace disconnected".into()),
            Incoming::Call(sent, request) => self.answer(pipe, sent, request)?,
            Incoming::Stroke(sent, stroke) => {
                if self.focused
                    && self.page == Page::Sharing
                    && sent.elapsed() < Duration::from_millis(500)
                {
                    self.host.live.draw(stroke);
                }
            }
            Incoming::Event(event) => match event {
                Event::Ready => {
                    pipe.ready = true;
                    if std::mem::take(&mut self.background.minimize_once)
                        && tray.available()
                        && self.host.known_prompt.is_none()
                        && self.notice.is_none()
                    {
                        pipe.visible = false;
                        pipe.control(WindowCommand::Hide)?;
                    } else {
                        pipe.show()?;
                    }
                }
                Event::Focus => {
                    self.focused = true;
                    pipe.focused = true;
                    if self.page == Page::Quality {
                        self.check_login();
                    }
                    self.account.refresh();
                }
                Event::Blur => {
                    self.blur();
                    pipe.focused = false;
                }
                Event::Close => {
                    self.blur();
                    self.open(Page::NewConnection);
                    pipe.focused = false;
                    pipe.visible = false;
                    if !tray.available() {
                        if self.files.active() || self.mappings.running() {
                            pipe.show()?;
                            tray.confirm(
                                self.t(
                                    "退出将中断传输及端口映射，确认退出？",
                                    "Quit and interrupt active transfers and port mappings?",
                                ),
                                self.prefs.english(),
                                wire::tray::Action::Quit,
                            );
                            return Ok(true);
                        }
                        let model = self.model();
                        if let Some(question) = model.confirmation(&wire::tray::Action::Quit) {
                            pipe.show()?;
                            tray.confirm(question, model.english, wire::tray::Action::Quit);
                        } else {
                            return Ok(false);
                        }
                    }
                }
                Event::Quit => return Ok(false),
                Event::TalkUp | Event::TalkDown(_) => {}
            },
        }
        Ok(true)
    }

    async fn drive(&mut self, tray: &mut tray::Tray, pipe: &mut Pipe) -> crate::Result<()> {
        let mut tick = Instant::now();
        let mut check = Instant::now();
        let reopen = self.directory.join("activate");
        loop {
            let mut dirty = self.tick();
            dirty |= self.check_sharing(pipe)?;
            self.request_tool(pipe)?;
            if let Some(event) = tray.poll() {
                match event {
                    tray::Event::Shutdown => return Ok(()),
                    tray::Event::Menu(action) => {
                        if !self.menu(pipe, action)? {
                            return Ok(());
                        }
                    }
                }
                dirty = true;
            }
            if check.elapsed() >= Duration::from_millis(320) {
                check = Instant::now();
                if fs::remove_file(&reopen).is_ok() {
                    pipe.show()?;
                }
                if fs::remove_file(self.directory.join("show-sharing")).is_ok() {
                    self.menu(pipe, wire::tray::Action::Sharing)?;
                }
            }
            for _ in 0..32 {
                let Some(event) = pipe.next() else { break };
                if !self.interact(tray, pipe, event)? {
                    return Ok(());
                }
                dirty = true;
            }
            if !pipe.ready && pipe.start.elapsed() >= Duration::from_secs(20) {
                return Err("Workspace startup timed out".into());
            }
            if dirty || tick.elapsed() >= Duration::from_millis(160) {
                tick = Instant::now();
                tray.update(self.model());
                if pipe.visible
                    && pipe.ready
                    && let Some(update) = pipe.feed.advance(self.snapshot())
                {
                    pipe.send(&update)?;
                }
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }
}

pub fn open(share: Option<(Option<std::net::SocketAddr>, bool)>) -> crate::Result<()> {
    start(share, false)
}
pub fn login() -> crate::Result<()> {
    start(None, true)
}
fn start(share: Option<(Option<std::net::SocketAddr>, bool)>, login: bool) -> crate::Result<()> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    tokio::task::LocalSet::new().block_on(&runtime, run(share, login))
}

async fn run(
    share: Option<(Option<std::net::SocketAddr>, bool)>,
    login: bool,
) -> crate::Result<()> {
    let dir = crate::account::state_directory()?;
    DirBuilder::new().recursive(true).mode(0o700).create(&dir)?;
    let metadata = dir.symlink_metadata()?;
    if !metadata.is_dir() || metadata.permissions().mode() & 0o077 != 0 {
        return Err("Private workspace directory required (0700)".into());
    }
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .mode(0o600)
        .open(dir.join("workspace.lock"))?;
    if let Err(e) = lock.try_lock() {
        if !matches!(e, std::fs::TryLockError::WouldBlock) {
            return Err(e.into());
        }
        if login {
            return Ok(());
        }
        let _ = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(dir.join(if share.is_some() {
                "show-sharing"
            } else {
                "activate"
            }));
        return Ok(());
    }
    let mut tray = tray::Tray::open()?;
    let mut desk = Desk::new(dir)?;
    desk.background.minimize_once = login && desk.prefs.minimize;
    desk.background.auto_start = share.is_none() && desk.prefs.auto_share;
    if let Some((bind, mic)) = share {
        let addr = bind.unwrap_or(crate::share::DEFAULT_BIND.parse()?);
        if addr.port() == 0 {
            return Err("Missing share port".into());
        }
        desk.host = sharing::Host::new(addr, mic, desk.prefs.control);
        desk.open(Page::Sharing);
    }
    let mut attempts = 0;
    loop {
        let mut pipe = Pipe::spawn()?;
        match desk.drive(&mut tray, &mut pipe).await {
            Ok(()) => break,
            Err(e) if attempts >= 2 => return Err(e),
            Err(_) => {
                desk.blur();
                desk.open(Page::NewConnection);
                desk.alert(desk.t(
                    "工作台连接中断，已重新打开。",
                    "The workspace disconnected and was reopened.",
                ));
                attempts += 1;
            }
        }
    }
    desk.end_assist();
    desk.host.live.stop();
    let stop = Instant::now();
    for viewer in &mut desk.viewers {
        viewer.end();
    }
    while !desk.viewers.is_empty()
        || (desk.host.live.read().running() && stop.elapsed() < Duration::from_secs(4))
    {
        desk.viewers.retain_mut(|v| v.alive(&desk.account));
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    Ok(())
}
