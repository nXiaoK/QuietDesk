//! Workspace-owned navigation. Only the native controller resolves a row to
//! a credential or live account membership, both before rendering and on use.
use super::*;
use wire::Page;
use wire::rpc::{self, Failure, Operation};
mod assistance;
mod benchmarks;
mod book;
mod cards;
mod devices;
mod file_targets;
mod host_settings;
mod identity;
mod launcher;
mod lines;
pub(in crate::win::ui) use lines::verify_lines;
mod maintenance;
mod mappings;
mod preferences;
mod profile;
mod relays;
mod sharing;
mod tools;
mod wall;

type Outcome = Result<(), &'static str>;

pub(in crate::win) fn t<'a>(zh: &'a str, en: &'a str) -> &'a str {
    if english() { en } else { zh }
}

#[derive(Default)]
pub(in crate::win::ui) struct Panels {
    page: Option<Page>,
    assist: assistance::Assistance,
    wall: quietdesk_desktop_native::wall::Grid,
    focused: bool,
    report: Option<String>,
    benchmark: Option<benchmarks::Benchmark>,
    lan: tools::LocalNetwork,
    pub(super) token: String,
    message: Option<String>,
    problem: Option<String>,
    nodes: Vec<(RelayReference, account_synced_relay::Node)>,
    relays: relays::Panel,
    owner: Option<Membership>,
    traffic: wire::traffic::Traffic,
    saved: Option<(usize, Connection)>,
    file_records: Vec<(String, usize, Connection)>,
    peer: Option<Uuid>,
    nid: Option<DeviceId>,
    watch: bool,
    only: bool,
    profile: profile::Profile,
    pub(super) mappings: mappings::Mappings,
    pub(super) files: crate::win::file_viewer::workspace::Center,
    qr_address: Option<String>,
    code_time: Option<Instant>,
    id_code: Option<(i64, Instant)>,
    roster: Vec<RosterKey>,
    tools: Option<sharing::SessionTools>,
    review: Option<sharing::Review>,
    access_context: Option<(u64, u64, bool, bool)>,
}

impl Panels {
    pub(super) fn hide_codes(&mut self) {
        self.focused = false;
        self.review = None;
        self.tools = None;
        self.wall.pause();
        self.profile.hide_enrollment();
        self.traffic.blur();
        self.assist.controller.blur();
        self.qr_address = None;
        self.code_time = None;
        self.id_code = None;
    }
    pub(super) fn dismiss(&mut self) {
        let mut files = std::mem::take(&mut self.files);
        files.leave();
        let mut mappings = std::mem::take(&mut self.mappings);
        mappings.leave();
        *self = Self { files, mappings, ..Self::default() };
    }
    pub(super) fn open(&mut self, main: &Main, page: Page) {
        self.dismiss();
        self.page = Some(page);
        if page == Page::Relay
            && let Some(local) = main.account.local_relays()
        {
            self.relays.draft = local.nodes.clone();
        }
        if page == Page::Files {
            self.files.synchronize(main.account.get().as_ref());
            self.capture_file_targets(main);
        }
        if matches!(page, Page::NewConnection | Page::ById) {
            self.reload_network();
        }
        self.token = Uuid::new_v4().to_string();
        self.watch = main.settings.default_view_only;
        if let Some(state) = main.account.get().and_then(|a| a.current_snapshot()) {
            self.owner = state.membership();
            self.access_context = Some((state.directory_epoch, state.helper_generation, state.settings.account_direct, state.settings.confirm_account_direct));
        }
        if matches!(page, Page::Relay | Page::NewConnection | Page::ById)
            && let Some((member, state)) = main.account_relay_state()
        {
            self.nodes = state.relay_configs.iter().map(|node| (RelayReference::new(member.relay_scope(), node, Uuid::nil()), node.clone())).collect();
        }
    }

    pub(super) fn document(&mut self, main: &Main, focused: bool) -> Option<rpc::Document> {
        if self.page.is_none()
            || (matches!(self.page, Some(Page::NewConnection | Page::ById))
                && self.owner != main.account.get().and_then(|a| a.current_snapshot()).and_then(|s| s.membership()))
        {
            self.open(main, Page::NewConnection);
        }
        if let Some(page @ (Page::Files | Page::Relay | Page::Mappings | Page::Benchmark | Page::Wall)) = self.page
            && self.owner != main.account.get().and_then(|a| a.current_snapshot()).and_then(|s| s.membership())
        {
            self.open(main, page);
        }
        self.focused = focused;
        let content = match self.page? {
            Page::Assistance => rpc::Content::Assistance(Box::new(self.assistance_view(main))),
            Page::Wall => rpc::Content::Wall(Box::new(self.wall_view(main))),
            Page::NewConnection | Page::ById => rpc::Content::Launcher(Box::new(self.launcher(main))),
            Page::Devices => rpc::Content::Devices(Box::new(rpc::DeviceState { card: self.device_card(main, focused) })),
            Page::Files => rpc::Content::Files(Box::new(self.file_view(main))),
            Page::Mappings => rpc::Content::Mappings(Box::new(self.mappings.view(main, self.owner.as_ref()))),
            Page::Benchmark => rpc::Content::Benchmark(Box::new(self.bench_view(main))),
            Page::Account => rpc::Content::Account(Box::new(self.account(main))),
            Page::History => rpc::Content::History(Box::new(self.diagnostics())),
            Page::Proxy => rpc::Content::Proxy(Box::new(Self::proxy(main))),
            Page::Relay => rpc::Content::Relay(Box::new(self.relay_settings(main))),
            Page::Lines => rpc::Content::Lines(Box::new(self.lines(main))),
            Page::Quality => rpc::Content::Quality(Box::new(Self::quality(main))),
            Page::Access => rpc::Content::Access(Box::new(self.access(main))),
            Page::Sharing => rpc::Content::Sharing(Box::new(self.sharing(main))),
            Page::Identity => rpc::Content::Identity(Box::new(self.identity(main))),
            Page::Settings => rpc::Content::Settings(Box::new(Self::preferences(main))),
            Page::Updates if main.updater.config.enabled() => rpc::Content::Updates(Box::new(Self::updates(main))),
            _ => return None,
        };
        Some(rpc::Document { spending: None, scope: self.token.clone(), content, message: self.message.clone(), warning: self.problem.clone() })
    }

    pub(super) fn directory(&mut self, main: &Main, scope: &str, query: &rpc::FileRead) -> Result<rpc::FileBlock, Failure> {
        if self.page != Some(Page::Files) || scope != self.token {
            return Err("stale".into());
        }
        self.files.read(main.account.get(), query)
    }

    pub(super) fn execute(&mut self, main: &mut Main, scope: &str, operation: Operation) -> Result<(), Failure> {
        if scope != self.token
            || matches!(self.page, Some(Page::Files | Page::Relay | Page::Mappings | Page::Benchmark | Page::Wall))
                && self.owner != main.account.get().and_then(|a| a.current_snapshot()).and_then(|s| s.membership())
        {
            return Err("stale".into());
        }
        self.message = None;
        self.problem = None;
        match self.page {
            Some(Page::NewConnection | Page::ById) => self.launch(main, operation),
            Some(Page::Wall) => self.wall_request(main, operation),
            Some(Page::Devices) => self.change_device(main, operation),
            Some(Page::Files) => self.file_action(main, operation),
            Some(Page::Mappings) => {
                self.mappings.apply(main, self.owner.as_ref(), operation)?;
                self.token = Uuid::new_v4().to_string();
                Ok(())
            }
            Some(Page::Benchmark) => self.bench_action(main, operation),
            Some(Page::Assistance) => self.change_assistance(main, operation),
            Some(Page::Account) => self.change_account(main, operation),
            Some(Page::History) => self.change_diagnostics(main, operation),
            Some(Page::Proxy) => self.change_proxy(main, operation),
            Some(Page::Relay) => self.change_relay(main, operation),
            Some(Page::Lines) => self.change_lines(main, operation),
            Some(Page::Quality) => self.change_quality(main, operation),
            Some(Page::Access) => self.change_access(main, operation),
            Some(Page::Sharing) => self.change_sharing(main, operation),
            Some(Page::Identity) => self.change_identity(main, operation),
            Some(Page::Settings) => self.change_preferences(main, operation),
            Some(Page::Updates) if main.updater.config.enabled() => self.change_updates(main, operation),
            _ => Err("stale".into()),
        }
    }
}
