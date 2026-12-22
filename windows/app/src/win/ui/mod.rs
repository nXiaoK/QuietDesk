//! Native desktop controller. Only the window thread mutates the model.

use super::account::{Account, AccountSlot, DeviceStatus, IdConnect, Membership, Phase, ShareState, Snapshot, unix_time};
use super::account_id_ui::{self, ApprovalAction, ListChange, ListMode, ListName, Lists, Principal, REPORT_REASONS, RosterGroup, RosterKey};
use super::account_lines::{
    self, Browser, Field, LINE_NEXT, LINE_PAGE_STATUS, LINE_PREV, LINE_PUBLIC_MODE, LINE_ROWS, LINE_WEB, TAB_ACCOUNT_LINES, Visibility,
};
use super::account_synced_relay::{self, Reference as RelayReference};
use super::account_ui::*;
use super::localization::{Message as L, english};
use quietdesk_core::account::{DeviceId, SessionId, account_address, parse_account_address};
use quietdesk_core::connection_report::Entry as ReportEntry;
use serde_json::{Value, json};
use uuid::Uuid;

use super::account_host::ApprovalChoice;
use super::app::{
    ConnectionApproval, HostActivity, HostNotice, Participant, ViewerLaunch, computer_name, network_runtime, serve_host_with_account, start_logging,
};
use super::approved_connections::ApprovedConnections;
use super::canvas::{
    self, RecordUpdate, WM_CANVAS_CLOSED, WM_CANVAS_OPEN_DISPLAY, WM_CANVAS_RECORDS, WM_CAPS_PREFERENCE, WM_HUD_PREFERENCE, WM_ID_SECRET_REQUIRED,
};
use super::clipboard;
use super::desktop_session::DesktopLease;
use super::settings::{
    Connection, LoginSharing, QUALITY_LIMITS, SavedIdTrust, Settings, TailnetSource, VIEWER_QUALITIES, local_device_id, parse_tailnet_address, protect,
    unprotect,
};
use super::startup::{self, LoginRestore, Startup};
use super::tailnet::{Panel as TailnetPanel, ViewerTarget};
use super::util::{display_label, from_wide, wide};
use super::workspace::*;
use super::workspace_style::{DeviceRow, TextTone};
use super::{device_table, displays, inject, qr_dialog, relay_dialog, tray};
use quietdesk_core::display::RemoteDisplayInfo;
use quietdesk_core::host::{HostCommand, HostEvent, HostOptions, ParticipantAction};
use quietdesk_core::invitation::ConnectionInvitation;
use quietdesk_core::keymap::{MacModifierMapping, PcModifierMapping};
use quietdesk_core::messages::{DeviceIdentity, device_display_name};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::qr::QrMatrix;
use std::cell::{Cell, RefCell};
use std::collections::VecDeque;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc::{UnboundedSender, unbounded_channel};
use tokio::sync::watch;
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::HDC;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Controls::{
    DRAWITEMSTRUCT, EM_SETPASSWORDCHAR, EM_SETSEL, LVN_ITEMACTIVATE, LVN_ITEMCHANGED, NMHDR, TASKDIALOG_BUTTON, TASKDIALOG_NOTIFICATIONS, TASKDIALOGCONFIG,
    TDCBF_CANCEL_BUTTON, TDCBF_NO_BUTTON, TDCBF_YES_BUTTON, TDF_ALLOW_DIALOG_CANCELLATION, TDF_CALLBACK_TIMER, TDF_NO_DEFAULT_RADIO_BUTTON, TDM_CLICK_BUTTON,
    TDN_BUTTON_CLICKED, TDN_CREATED, TDN_DESTROYED, TDN_TIMER, TaskDialogIndirect,
};
use windows::Win32::UI::HiDpi::{GetDpiForSystem, GetDpiForWindow};
use windows::Win32::UI::Input::KeyboardAndMouse::{EnableWindow, GetActiveWindow, IsWindowEnabled, SetFocus, VK_RETURN, VK_SPACE};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{HRESULT, PCWSTR, w};

const WM_HOST_NOTICE: u32 = WM_APP + 10;
const WM_UPDATE_EVENT: u32 = WM_APP + 40;
const WM_SETTINGS_CHANGED: u32 = WM_APP + 41;
const WM_SETTINGS_CLOSED: u32 = WM_APP + 42;
pub(super) const OPEN_SETTINGS_WINDOW: usize = 1390;
const CYCLE_DEVICE: usize = 1391;
const CONNECT_QUICK_SELECTED: usize = 1392;
const DETAIL_CONNECT_VIEW_ONLY: usize = 1393;
const TIMER_UPDATE_TICK: usize = 1;
const TIMER_TAILNET_TICK: usize = 2;

mod accounts;
mod commands;
mod connections;
mod directory;
mod events;
mod identity;
mod network;
mod share_password;
mod sharing;
mod shell;
mod system;
mod telemetry;
pub use shell::run;

struct TailnetDraft {
    host: Option<String>,
    source: TailnetSource,
    control_url: Option<String>,
}

impl TailnetDraft {
    fn preference(&self, address: &str) -> (Option<TailnetSource>, Option<&str>) {
        if ViewerTarget::embedded_host(address).is_some_and(|host| self.host.as_deref().is_none_or(|saved| host == saved)) {
            (Some(self.source), self.control_url.as_deref())
        } else {
            (None, None)
        }
    }
}

struct ViewerHistory {
    connection: Connection,
    previous: Option<Connection>,
    confirmed: bool,
    account: Option<(Membership, DeviceId, bool)>,
}

fn directory_target(state: &Snapshot, uuid: Uuid) -> Option<DeviceId> {
    let mut matches = state.devices.iter().filter(|peer| peer.device.uuid == uuid);
    let peer = matches.next()?;
    let nid = peer.device.nid;
    if uuid.is_nil() || uuid == state.device.uuid || peer.local || peer.status != DeviceStatus::Connectable || matches.next().is_some() {
        return None;
    }
    (state.device.nid != u32::from(nid) && state.devices.iter().filter(|other| other.device.nid == nid).count() == 1).then_some(nid)
}

struct SharedDisplayChoice {
    id: Option<u32>,
    label: String,
    selected: bool,
}

fn shared_display_choices(displays: &[RemoteDisplayInfo], active: Option<u32>, preference: Option<u32>) -> Vec<SharedDisplayChoice> {
    if displays.is_empty() {
        return Vec::new();
    }
    let follow = preference.is_none() && active.is_none_or(|id| displays.iter().any(|display| display.id == id && display.is_main));
    let mut choices = vec![SharedDisplayChoice { id: None, label: L::follow_primary.text().into(), selected: follow }];
    choices.extend(displays.iter().map(|display| SharedDisplayChoice {
        id: Some(display.id),
        label: display_label(display),
        selected: !follow && active.or(preference) == Some(display.id),
    }));
    choices
}

fn record_fingerprint(record: &Connection) -> Option<[u8; 32]> {
    serde_json::to_vec(record).ok().map(|encoded| openssl::sha::sha256(&encoded))
}

fn same_saved_record(first: &Connection, second: &Connection) -> bool {
    first.port == second.port
        && first.address.eq_ignore_ascii_case(&second.address)
        && first.device_id == second.device_id
        && first.tailnet_source == second.tailnet_source
        && first.tailnet_control_url == second.tailnet_control_url
        && first.synced_relay == second.synced_relay
        && (first.code == second.code || first.pairing_key().is_some_and(|key| second.pairing_key().as_ref() == Some(&key)))
}

struct PendingRelayProbe {
    reference: RelayReference,
    results: std::sync::mpsc::Receiver<quietdesk_core::error::Result<quietdesk_core::relay::RelayNodeInspection>>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum ShareAccess {
    Pairing,
    // An update from an older version may only carry the fact that sharing was on.
    Account(Option<Membership>),
}

impl ShareAccess {
    fn resume(settings: &Settings, device: Option<Uuid>, source: ResumeSource) -> Option<Self> {
        if let Some(saved) = source.saved(settings) {
            if Some(saved.device) != device {
                return None;
            }
            return Some(match &saved.account {
                Some(member) => Self::Account(Some(member.clone())),
                None => Self::Pairing,
            });
        }
        if !matches!(source, ResumeSource::Update) {
            return None;
        }
        if settings.host_code.is_some() { Some(Self::Pairing) } else { settings.account_configured.then_some(Self::Account(None)) }
    }

    fn for_login(&self, device: Uuid) -> Option<LoginSharing> {
        let account = match self {
            Self::Pairing => None,
            Self::Account(member) => Some(member.clone()?),
        };
        Some(LoginSharing { device, account })
    }

    fn account_ready(&mut self, snapshot: Option<&Snapshot>) -> Result<bool, L> {
        let Self::Account(expected) = self else { return Ok(true) };
        let Some(state) = snapshot else { return Ok(false) };
        if state.phase == Phase::LoggingIn {
            return Ok(false);
        }
        let member = state.membership().ok_or(L::sharing_account_ended)?;
        if expected.as_ref().is_some_and(|owner| *owner != member) {
            return Err(L::sharing_account_ended);
        }
        *expected = Some(member);
        Ok(true)
    }
}

#[derive(Clone, Copy)]
enum ResumeSource {
    Manual,
    Login,
    ManagedLogin,
    Update,
}

impl ResumeSource {
    fn saved(self, settings: &Settings) -> Option<&LoginSharing> {
        match self {
            Self::Manual => None,
            Self::Login | Self::Update => settings.login_sharing.as_ref(),
            Self::ManagedLogin => settings.managed_login_sharing.as_ref(),
        }
    }

    fn for_launch(managed: bool, background: bool, startup: Startup, resume_update: bool) -> Self {
        if !managed && resume_update {
            Self::Update
        } else if background && startup.enabled() {
            if managed { Self::ManagedLogin } else { Self::Login }
        } else {
            Self::Manual
        }
    }
}

/// Only a listener that has previously started successfully is eligible for automatic recovery.
struct ShareRecovery {
    next_attempt: Instant,
    delay: Duration,
    login: Option<LoginRestore>,
}

impl ShareRecovery {
    fn ready() -> Self {
        Self { next_attempt: Instant::now(), delay: Duration::from_secs(2), login: None }
    }

    fn for_launch(source: ResumeSource, settings: &Settings) -> Option<Self> {
        let login = match source {
            ResumeSource::Manual => return None,
            ResumeSource::Login | ResumeSource::ManagedLogin => {
                Some(LoginRestore::new(matches!(source, ResumeSource::ManagedLogin), source.saved(settings)?, settings))
            }
            ResumeSource::Update => None,
        };
        Some(Self { login, ..Self::ready() })
    }

    fn defer(&mut self, now: Instant) -> Duration {
        let delay = self.delay;
        self.next_attempt = now + delay;
        self.delay = (delay * 2).min(Duration::from_secs(30));
        delay
    }
}

struct Main {
    window: HWND,
    workspace: Rc<Workspace>,
    settings: Settings,
    selected_record: Cell<Option<usize>>,
    adopting_invitation: Cell<bool>,
    draft_tailnet: RefCell<Option<TailnetDraft>>,
    draft_synced_relay: RefCell<Option<RelayReference>>,
    synced_probe: Option<PendingRelayProbe>,
    table_records: RefCell<Vec<usize>>,
    host_code_visible: bool,
    id_code_visible: bool,
    local_identity: Option<DeviceIdentity>,
    viewer_name: Option<String>,
    extension_tools: super::session_tools::ToolView,
    talk_pressed: Option<uuid::Uuid>,
    annotations: std::collections::BTreeMap<uuid::Uuid, super::annotation::Overlay>,
    participants: Vec<Participant>,
    note_offers: std::collections::BTreeMap<Uuid, super::session_notes::Offer>,
    session_status: String,
    host_effects: quietdesk_core::messages::SessionEffectsState,
    displays: Vec<RemoteDisplayInfo>,
    active_display: Option<u32>,
    host_activity: Arc<HostActivity>,
    modal_prompt_open: AtomicBool,
    auto_reconnect: watch::Sender<bool>,
    runtime: tokio::runtime::Handle,
    requested_share: Option<ShareAccess>,
    host_power: crate::win::host_power::HostPower,
    share_recovery: Option<ShareRecovery>,
    /// Present while this PC is shared; closing it stops the listener and ends the session.
    sharing: Option<UnboundedSender<HostCommand>>,
    listener_options: Option<Arc<Mutex<HostOptions>>>,
    end_lock: Option<Arc<super::session_effects::EndLock>>,
    notices: Arc<crate::native_inbox::Inbox<HostNotice>>,
    file_grants: Vec<super::file_viewer::IncomingGrant>,
    viewers: Vec<(canvas::ViewerWindow, Option<ViewerHistory>)>,
    updater: super::update::WindowUpdater,
    managed_install: bool,
    startup: Startup,
    machine_result: Option<(super::account::Membership, Value)>,
    tailnet: TailnetPanel,
    account: AccountSlot,
    account_ui: super::account_ui::Ui,
    directory: super::device_directory::Directory,
    directory_member: Option<(super::account::Membership, u64)>,
    account_share: ShareState,
    settings_window: Option<super::settings_window::SettingsWindow>,
}

fn machine_state_label(state: &Value) -> &str {
    match state.as_str() {
        Some("pending") => "等待本机证明",
        Some("proved") => "已证明 · 等待所有者确认",
        Some("bound") => "已绑定",
        Some("detached") => "已解绑",
        Some("revoked") => "已撤销",
        _ => "机器状态不可用",
    }
}

impl Drop for Main {
    fn drop(&mut self) {
        if let Some(settings) = self.settings_window.take() {
            settings.close();
        }
        self.account.stop();
    }
}

pub(super) fn local_addresses() -> Vec<std::net::IpAddr> {
    std::net::UdpSocket::bind("0.0.0.0:0")
        .and_then(|socket| {
            // Choosing the local route does not send a datagram.
            socket.connect("192.0.2.1:9")?;
            socket.local_addr()
        })
        .ok()
        .map(|address| address.ip())
        .filter(|ip| !ip.is_loopback() && !ip.is_unspecified())
        .into_iter()
        .collect()
}

impl Main {
    fn item(&self, id: usize) -> HWND {
        unsafe { GetDlgItem(Some(self.window), id as i32) }.unwrap_or_default()
    }

    fn raw_text(&self, id: usize) -> String {
        let mut buffer = [0u16; 512];
        let length = unsafe { GetWindowTextW(self.item(id), &mut buffer) };
        from_wide(&buffer[..length.max(0) as usize])
    }

    fn text(&self, id: usize) -> String {
        self.raw_text(id).trim().to_string()
    }

    fn set_text(&self, id: usize, text: &str) {
        let _ = unsafe { SetWindowTextW(self.item(id), PCWSTR(wide(text).as_ptr())) };
        // Programmatic edits do not come back through EN_CHANGE while the
        // controller is processing an event. Reconcile the route here too.
        if id == ADDRESS {
            self.update_destination(text);
        }
    }

    fn update_destination(&self, address: &str) {
        self.workspace.account_destination(address.trim().split_once(':').is_some_and(|(prefix, _)| prefix.eq_ignore_ascii_case("qd")));
    }

    fn message(&self, id: usize, message: u32, wparam: usize, lparam: isize) -> isize {
        unsafe { SendMessageW(self.item(id), message, Some(WPARAM(wparam)), Some(LPARAM(lparam))) }.0
    }

    fn alert(&self, text: &str) {
        self.modal_prompt_open.store(true, Ordering::Release);
        unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(text).as_ptr()), w!("QuietDesk"), MB_OK | MB_ICONWARNING) };
        self.modal_prompt_open.store(false, Ordering::Release);
    }

    fn refresh_recent(&self, selection: Option<&Connection>) {
        self.message(RECENT, LB_RESETCONTENT, 0, 0);
        for connection in &self.settings.connections {
            self.message(RECENT, LB_ADDSTRING, 0, wide(&device_display_name(&connection.name)).as_ptr() as isize);
        }
        let selected = selection.and_then(|selected| self.settings.connections.iter().position(|connection| same_saved_record(connection, selected)));
        self.selected_record.set(selected);
        self.message(RECENT, LB_SETCURSEL, selected.unwrap_or(usize::MAX), 0);
        self.refresh_device_list();
        self.refresh_device_heading();
        if selected.is_none() && self.workspace.page() == Page::Detail {
            self.workspace.select(Page::Devices);
        }
    }

    fn refresh_device_list(&self) {
        let managing = self.workspace.page() == Page::ManageRecords;
        let query = if managing { String::new() } else { self.text(SEARCH_DEVICES).to_lowercase() };
        let team = if self.workspace.page() == Page::Devices {
            self.account.get().and_then(|account| account.snapshot()).filter(|state| state.membership().is_some())
        } else {
            None
        };
        let total = self.settings.connections.len();
        let limit = if managing || self.workspace.all_records() || !query.is_empty() { total } else { total.min(3) };
        let rows = self
            .settings
            .connections
            .iter()
            .enumerate()
            .filter(|(_, connection)| {
                connection.synced_relay.is_some()
                    || !team
                        .as_ref()
                        .is_some_and(|state| state.devices.iter().any(|device| !device.local && device.matches_saved_device_id(connection.device_id)))
            })
            .filter(|(_, connection)| {
                query.is_empty()
                    || device_display_name(&connection.name).to_lowercase().contains(&query)
                    || connection.endpoint_label().to_lowercase().contains(&query)
                    || connection.route_label().to_lowercase().contains(&query)
                    || connection.device_id.is_some_and(|id| id.to_string().contains(&query))
            })
            .take(limit)
            .map(|(index, connection)| (index, device_display_name(&connection.name), connection.endpoint_label(), connection.route_label()))
            .collect::<Vec<_>>();
        let table = self.item(DEVICE_TABLE);
        let preserved = managing.then(|| self.table_selection()).flatten();
        let row_indices: Vec<usize> = rows.iter().map(|(index, ..)| *index).collect();
        if let Err(error) = device_table::replace(table, rows.iter().map(|(_, name, endpoint, route)| (name.as_str(), endpoint.as_str(), *route))) {
            log::warn!("could not refresh device table: {error}");
        }
        let selected_row = crate::home_layout::resolve_device_table_row(managing, preserved, self.selected(), &row_indices);
        device_table::select(table, selected_row);
        self.table_records.replace(row_indices);
        self.workspace.show_devices(rows.len(), total, !query.is_empty());
        let (count, recent, all) = if english() {
            (format!("{total} saved · {} shown", rows.len()), format!("Recent ({})", total.min(3)), format!("All ({total})"))
        } else {
            (format!("{total} 条本机连接记录 · 显示 {} 条", rows.len()), format!("最近 {} 台", total.min(3)), format!("全部 {total} 台"))
        };
        self.set_text(DEVICES_COUNT, &count);
        self.set_text(RECENT_SCOPE, &recent);
        self.set_text(ALL_SCOPE, &all);
        self.set_record_actions_enabled(selected_row.is_some());
    }

    fn set_record_actions_enabled(&self, enabled: bool) {
        for id in [OPEN_DEVICE, FORGET] {
            let _ = unsafe { EnableWindow(self.item(id), enabled) };
        }
    }

    fn refresh_incident(&self) {
        self.set_text(INCIDENT_STATUS, &crate::win::crash_report::summary());
        unsafe {
            let _ = EnableWindow(self.item(CLEAR_INCIDENT), crate::win::crash_report::recent().is_some());
        }
    }

    fn initialize_controls(&mut self) {
        self.refresh_incident();
        self.refresh_telemetry(None);
        self.set_text(HOME_NAME, &self.local_identity.as_ref().map_or_else(computer_name, |identity| identity.name.clone()));
        self.refresh_startup();
        self.account.set_synced_relay_enabled(self.settings.synced_relay_enabled);
        let fill = |id: usize, labels: &[&str], selected: usize| {
            for label in labels {
                self.message(id, CB_ADDSTRING, 0, wide(label).as_ptr() as isize);
            }
            self.message(id, CB_SETCURSEL, selected.min(labels.len() - 1), 0);
        };
        for id in [VIEWER_QUALITY, DRAFT_QUALITY] {
            fill(id, &VIEWER_QUALITIES.map(|(label, _)| label), self.settings.viewer_quality);
        }
        fill(QUALITY_LIMIT, &QUALITY_LIMITS.map(|(label, _)| label), self.settings.quality_limit_index());
        for (id, _, choices) in ID_CHOICES {
            fill(id, &choices.iter().map(|(_, label)| *label).collect::<Vec<_>>(), 0);
        }
        fill(ID_LIST_MODE, &ListMode::ALL.map(ListMode::label), 0);
        fill(ID_ROSTER_GROUP, &["最近来访", "黑名单", "白名单"], 0);
        for id in [ID_SECRET, ID_FIXED, ACCOUNT_PASSWORD, CODE, ACCOUNT_TOTP] {
            self.message(id, EM_SETPASSWORDCHAR, '•' as usize, 0);
        }
        fill(PC_MODIFIERS, &[L::pc_standard.text(), L::pc_left_control.text()], usize::from(self.settings.pc_modifiers != PcModifierMapping::Standard));
        fill(
            MAC_MODIFIERS,
            &[L::mac_left_command.text(), L::mac_standard.text()],
            usize::from(self.settings.mac_modifiers != MacModifierMapping::CommandAsControl),
        );
        self.refresh_id_connect(None);
        self.message(ALLOW_CONTROL, BM_SETCHECK, usize::from(self.settings.allow_control), 0);
        self.refresh_displays();
        for id in [AUTO_RECONNECT, DRAFT_RECONNECT] {
            self.message(id, BM_SETCHECK, usize::from(self.settings.auto_reconnect), 0);
        }
        self.message(ALLOW_CLIPBOARD, BM_SETCHECK, usize::from(self.settings.clipboard), 0);
        self.refresh_host_code();
        self.refresh_recent(None);

        self.refresh_update_controls();
        self.set_text(HEADSCALE_URL, &self.settings.headscale_control_url);
        if self.settings.tailscale_enabled {
            self.tailnet.restore(TailnetSource::Official);
        }
        if !self.settings.headscale_control_url.is_empty()
            && self.tailnet.set_custom_control_url(&self.settings.headscale_control_url).is_ok()
            && self.settings.headscale_enabled
        {
            self.tailnet.restore(TailnetSource::Custom);
        }
        self.refresh_tailnet_controls();
        self.refresh_privilege_status();
    }

    fn refresh_privilege_status(&self) {
        let elevated = inject::is_process_elevated();
        let text = if elevated {
            L::privilege_admin_hint.text()
        } else if inject::uipi_blocked_count() > 0 {
            L::privilege_uipi_blocked_hint.text()
        } else {
            L::privilege_standard_hint.text()
        };
        self.set_text(HOST_PRIVILEGE, text);
        self.set_text(RESTART_AS_ADMIN, if elevated { L::running_as_admin.text() } else { L::restart_as_admin.text() });
        let _ = unsafe { EnableWindow(self.item(RESTART_AS_ADMIN), !elevated) };
    }
}

/// Checks signed-in and signed-out line controls without starting a production app.
pub fn verify_account_lines_ui() -> Result<(), String> {
    let state = account_lines::verification_snapshot();
    account_lines::verify_browser_and_presentation(&state)?;
    let window =
        unsafe { CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("QuietDesk synthetic account lines"), WS_POPUP, 0, 0, 760, 492, None, None, None, None) }
            .map_err(|error| error.to_string())?;
    let result = (|| {
        let workspace = Workspace::new(window, 96, 5908, "", false).map_err(|error| error.to_string())?;
        workspace.select(Page::Tailscale);
        let shown = |id| {
            let control = unsafe { GetDlgItem(Some(window), id as i32) }.unwrap_or_default();
            unsafe { GetWindowLongPtrW(control, GWL_STYLE) as u32 & WS_VISIBLE.0 != 0 }
        };
        if shown(TAB_ACCOUNT_LINES) || shown(OPEN_SYNCED_RELAY) || !shown(TAB_TAILSCALE) {
            return Err("signed-out network controls changed".into());
        }
        workspace.show_account(true);
        if !shown(OPEN_SYNCED_RELAY) {
            return Err("signed-in network controls lack the synchronized relay entry".into());
        }
        workspace.navigate(TAB_ACCOUNT_LINES);
        let rows = std::array::from_fn(|index| account_lines::visibility(&state.lines[index], &state));
        workspace.show_account_lines(rows);
        let id = account_lines::control;
        if !shown(TAB_ACCOUNT_LINES)
            || !shown(id(1, Field::Login))
            || shown(id(0, Field::Login))
            || !shown(id(2, Field::Copy))
            || !shown(id(2, Field::Dismiss))
            || shown(TAILSCALE_LOGIN)
        {
            return Err("account line controls disagree with the synthetic snapshot".into());
        }
        workspace.select(Page::Connection);
        workspace.set_synced_relay_mode();
        if !shown(SYNCED_RELAY_MODE) || shown(PORT) {
            return Err("sync route should use a UUID and pairing code without a port control".into());
        }
        workspace.set_tailscale_mode(false);
        if !shown(PORT) {
            return Err("direct route port control was not restored".into());
        }
        workspace.select(Page::Tailscale);
        workspace.navigate(TAB_ACCOUNT_LINES);
        workspace.show_account(false);
        if workspace.page() != Page::Tailscale || shown(TAB_ACCOUNT_LINES) || !shown(TAILSCALE_LOGIN) {
            return Err("logout did not restore the baseline manual network controls".into());
        }
        Ok(())
    })();
    let _ = unsafe { DestroyWindow(window) };
    result
}

unsafe extern "system" fn connection_approval_event(hwnd: HWND, notification: TASKDIALOG_NOTIFICATIONS, _: WPARAM, _: LPARAM, data: isize) -> HRESULT {
    if notification == TDN_TIMER && unsafe { &*(data as *const tokio::sync::oneshot::Sender<bool>) }.is_closed() {
        unsafe {
            let _ = PostMessageW(Some(hwnd), TDM_CLICK_BUTTON.0 as u32, WPARAM(IDNO.0 as usize), LPARAM(0));
        }
    }
    S_OK
}

pub(super) struct LocalHardwareConsent<'a> {
    pub expired: &'a dyn Fn() -> bool,
}

/// What a low-level input hook saw of one mouse button or key event while a consent dialog is open.
#[derive(Clone, Copy)]
struct ConsentInput {
    injected: bool,
    /// Releasing the left button or Space, or pressing Enter: the inputs that press a dialog button.
    presses: bool,
}

const LOCAL_PRESS_WINDOW: Duration = Duration::from_secs(2);

thread_local! {
    static LOCAL_PRESS: Cell<Option<Instant>> = const { Cell::new(None) };
    static CONSENT_HOOKS: Cell<Option<(HHOOK, HHOOK)>> = const { Cell::new(None) };
}

/// The press a later Yes click may rely on. An injected event withdraws an earlier local press, so the
/// click that follows it is never credited to the person at the computer.
fn press_after(previous: Option<Instant>, input: ConsentInput, now: Instant) -> Option<Instant> {
    match input {
        ConsentInput { injected: true, .. } => None,
        ConsentInput { presses: true, .. } => Some(now),
        _ => previous,
    }
}

fn pressed_locally(press: Option<Instant>, now: Instant) -> bool {
    press.is_some_and(|at| now.saturating_duration_since(at) <= LOCAL_PRESS_WINDOW)
}

fn note_consent_input(input: ConsentInput) {
    LOCAL_PRESS.set(press_after(LOCAL_PRESS.get(), input, Instant::now()));
}

unsafe extern "system" fn consent_mouse_hook(code: i32, message: WPARAM, event: LPARAM) -> LRESULT {
    let message = message.0 as u32;
    if code == HC_ACTION as i32 && matches!(message, WM_LBUTTONDOWN | WM_LBUTTONUP | WM_RBUTTONDOWN | WM_RBUTTONUP | WM_MBUTTONDOWN | WM_MBUTTONUP) {
        let event = unsafe { &*(event.0 as *const MSLLHOOKSTRUCT) };
        // Mouse events promoted from touch or pen carry this signature; the host can synthesize those too.
        let promoted = event.dwExtraInfo & 0xFFFF_FF00 == 0xFF51_5700;
        note_consent_input(ConsentInput {
            injected: promoted || event.flags & (LLMHF_INJECTED | LLMHF_LOWER_IL_INJECTED) != 0,
            presses: message == WM_LBUTTONUP,
        });
    }
    unsafe { CallNextHookEx(None, code, WPARAM(message as usize), event) }
}

unsafe extern "system" fn consent_keyboard_hook(code: i32, message: WPARAM, event: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 {
        let event = unsafe { &*(event.0 as *const KBDLLHOOKSTRUCT) };
        let released = event.flags.contains(LLKHF_UP);
        note_consent_input(ConsentInput {
            injected: event.flags.0 & (LLKHF_INJECTED.0 | LLKHF_LOWER_IL_INJECTED.0) != 0,
            presses: (event.vkCode == u32::from(VK_SPACE.0) && released) || (event.vkCode == u32::from(VK_RETURN.0) && !released),
        });
    }
    unsafe { CallNextHookEx(None, code, message, event) }
}

fn remove_consent_hooks() {
    if let Some((mouse, keyboard)) = CONSENT_HOOKS.take() {
        unsafe {
            let _ = UnhookWindowsHookEx(mouse);
            let _ = UnhookWindowsHookEx(keyboard);
        }
    }
    LOCAL_PRESS.set(None);
}

/// Lets Yes through only when the click follows a press made on this computer's own keyboard or mouse.
/// The dialog's buttons carry no control IDs and report their clicks after the input message has been
/// handled, so the origin is read from low-level hooks, which flag everything `SendInput` produces.
pub(super) unsafe extern "system" fn local_hardware_approval_event(
    hwnd: HWND,
    notification: TASKDIALOG_NOTIFICATIONS,
    button: WPARAM,
    _: LPARAM,
    data: isize,
) -> HRESULT {
    let consent = unsafe { &*(data as *const LocalHardwareConsent<'_>) };
    if notification == TDN_CREATED {
        remove_consent_hooks();
        let mouse = unsafe { SetWindowsHookExW(WH_MOUSE_LL, Some(consent_mouse_hook), None, 0) };
        let keyboard = unsafe { SetWindowsHookExW(WH_KEYBOARD_LL, Some(consent_keyboard_hook), None, 0) };
        match (mouse, keyboard) {
            (Ok(mouse), Ok(keyboard)) => CONSENT_HOOKS.set(Some((mouse, keyboard))),
            (mouse, keyboard) => unsafe {
                for hook in [mouse, keyboard].into_iter().flatten() {
                    let _ = UnhookWindowsHookEx(hook);
                }
                let _ = PostMessageW(Some(hwnd), TDM_CLICK_BUTTON.0 as u32, WPARAM(IDNO.0 as usize), LPARAM(0));
            },
        }
    } else if notification == TDN_DESTROYED {
        remove_consent_hooks();
    } else if notification == TDN_BUTTON_CLICKED && button.0 as i32 == IDYES.0 {
        let local = pressed_locally(LOCAL_PRESS.take(), Instant::now());
        if (consent.expired)() || !local || unsafe { GetForegroundWindow() } != hwnd {
            return S_FALSE;
        }
    } else if notification == TDN_TIMER && (consent.expired)() {
        unsafe {
            let _ = PostMessageW(Some(hwnd), TDM_CLICK_BUTTON.0 as u32, WPARAM(IDNO.0 as usize), LPARAM(0));
        }
    }
    S_OK
}

fn validate_direct_endpoint(address: &str, port: u16) -> Result<(), L> {
    if port == 0 {
        Err(L::port_invalid)
    } else if address.is_empty() {
        Err(L::address_required)
    } else {
        Ok(())
    }
}

fn share_qr_port(configured: &str, share: &ShareState) -> Option<u16> {
    let port = if share.sharing { share.port } else { configured.parse().ok()? };
    (port != 0).then_some(port)
}

#[cfg(test)]
mod controller_tests {
    use super::*;

    #[test]
    fn interrupted_sharing_uses_a_bounded_retry_interval() {
        let mut recovery = ShareRecovery::ready();
        let mut now = Instant::now();
        for seconds in [2, 4, 8, 16, 30, 30] {
            let expected = Duration::from_secs(seconds);
            assert_eq!(recovery.defer(now), expected);
            now += expected;
            assert_eq!(recovery.next_attempt, now);
        }
    }

    #[test]
    fn login_restore_guards_only_the_first_listener_and_survives_retry() {
        let mut settings = Settings::default();
        assert!(ShareRecovery::for_launch(ResumeSource::Login, &settings).is_none());
        assert!(ShareRecovery::for_launch(ResumeSource::Manual, &settings).is_none());
        assert!(ShareRecovery::for_launch(ResumeSource::Update, &settings).unwrap().login.is_none());
        settings.login_sharing = ShareAccess::Pairing.for_login(Uuid::new_v4());
        assert!(ShareRecovery::for_launch(ResumeSource::ManagedLogin, &settings).is_none());
        let mut pending = ShareRecovery::for_launch(ResumeSource::Login, &settings).unwrap();
        pending.defer(Instant::now());
        assert!(pending.login.is_some());
        assert!(ShareRecovery::ready().login.is_none());
    }

    #[test]
    fn login_requires_a_previous_listener_on_this_pc_and_an_enabled_startup() {
        let device = Uuid::new_v4();
        let mut settings = Settings::default();
        assert_eq!(ShareAccess::resume(&settings, Some(device), ResumeSource::Login), None);
        assert_eq!(ShareAccess::resume(&settings, Some(device), ResumeSource::Update), None);
        settings.host_code = Some("test-only".into());
        assert_eq!(ShareAccess::resume(&settings, Some(device), ResumeSource::Login), None);
        assert_eq!(ShareAccess::resume(&settings, Some(device), ResumeSource::Update), Some(ShareAccess::Pairing));
        settings.login_sharing = ShareAccess::Pairing.for_login(device);
        assert_eq!(ShareAccess::resume(&settings, Some(device), ResumeSource::Manual), None);
        assert_eq!(ShareAccess::resume(&settings, None, ResumeSource::Login), None);
        assert_eq!(ShareAccess::resume(&settings, Some(Uuid::new_v4()), ResumeSource::Login), None);
        assert_eq!(ShareAccess::resume(&settings, Some(device), ResumeSource::Login), Some(ShareAccess::Pairing));
    }

    #[test]
    fn managed_login_needs_its_own_consent_and_startup_entry() {
        let device = Uuid::new_v4();
        let mut settings = Settings::default();
        settings.host_code = Some("test-only".into());
        let launch = |settings: &Settings, managed, background, startup| {
            ShareAccess::resume(settings, Some(device), ResumeSource::for_launch(managed, background, startup, false))
        };
        settings.login_sharing = ShareAccess::Pairing.for_login(device);
        assert_eq!(launch(&settings, true, true, Startup::User), None);
        settings.managed_login_sharing = settings.login_sharing.take();
        assert_eq!(launch(&settings, false, true, Startup::User), None);
        assert_eq!(launch(&settings, true, false, Startup::User), None);
        for startup in [Startup::Off, Startup::OtherCopy, Startup::Unavailable] {
            assert_eq!(launch(&settings, true, true, startup), None);
        }
        assert_eq!(launch(&settings, true, true, Startup::User), Some(ShareAccess::Pairing));
        assert_eq!(ShareAccess::resume(&settings, Some(Uuid::new_v4()), ResumeSource::ManagedLogin), None);
        assert_eq!(ShareAccess::resume(&settings, Some(device), ResumeSource::for_launch(true, false, Startup::User, true)), None);
    }

    #[test]
    fn account_sharing_waits_for_the_same_membership_and_never_falls_back_to_pairing() {
        let device = Uuid::new_v4();
        let mut state = Snapshot::default();
        state.phase = Phase::LoggedIn;
        state.account = Some(super::super::account::Profile { id: Uuid::new_v4(), username: "user".into(), name: "User".into() });
        let mut settings = Settings::default();
        settings.account_configured = true;
        let mut restored = ShareAccess::resume(&settings, Some(device), ResumeSource::Update).unwrap();
        assert!(restored.for_login(device).is_none());
        assert!(matches!(restored.account_ready(Some(&state)), Ok(true)));
        settings.login_sharing = restored.for_login(device);
        settings.host_code = Some("test-only".into());
        let mut access = ShareAccess::resume(&settings, Some(device), ResumeSource::Login).unwrap();
        assert_eq!(access, restored);
        assert!(matches!(access.account_ready(None), Ok(false)));
        state.phase = Phase::LoggingIn;
        assert!(matches!(access.account_ready(Some(&state)), Ok(false)));
        for phase in [Phase::Suspended, Phase::LoggedOut] {
            state.phase = phase;
            assert!(access.account_ready(Some(&state)).is_err());
        }
        state.phase = Phase::LoggedIn;
        state.account.as_mut().unwrap().id = Uuid::new_v4();
        assert!(access.account_ready(Some(&state)).is_err());
    }

    #[test]
    fn sharing_choices_distinguish_following_from_pinning_and_missing_displays() {
        let mut displays = [RemoteDisplayInfo::new(41, "A", 1920, 1080, true), RemoteDisplayInfo::new(92, "B", 1920, 1080, false)];
        let selected = |displays: &[RemoteDisplayInfo], active, preference| {
            shared_display_choices(displays, active, preference).iter().filter(|choice| choice.selected).map(|choice| choice.id).collect::<Vec<_>>()
        };
        let choices = shared_display_choices(&displays, None, None);
        assert_eq!(choices.iter().map(|choice| choice.id).collect::<Vec<_>>(), [None, Some(41), Some(92)]);
        assert_eq!(selected(&displays, Some(41), None), [None]);
        assert_eq!(selected(&displays, Some(41), Some(41)), [Some(41)]);
        displays[0].is_main = false;
        displays[1].is_main = true;
        displays.reverse();
        assert_eq!(selected(&displays, Some(92), None), [None]);
        assert_eq!(selected(&displays, None, Some(41)), [Some(41)]);
        assert_eq!(selected(&displays, Some(92), Some(41)), [Some(92)]);
        assert!(selected(&displays[..1], None, Some(41)).is_empty());
        assert!(shared_display_choices(&[], None, None).is_empty());
    }

    #[test]
    fn directory_click_resolves_by_uuid_and_rejects_ambiguous_or_unavailable_targets() {
        let mut state = Snapshot::default();
        for index in 0..3 {
            state.devices.push(
                serde_json::from_value(json!({
                    "uuid": Uuid::new_v4(), "nid": 123456789 + index, "name": "Mac", "platform": "macOS",
                    "self": index == 0, "status": "connectable", "lastSeen": 0,
                }))
                .unwrap(),
            );
        }
        let local = state.devices[0].device.uuid;
        let uuid = state.devices[1].device.uuid;
        let nid = state.devices[1].device.nid;
        for _ in 0..3 {
            state.devices.rotate_left(1);
            assert_eq!(directory_target(&state, uuid), Some(nid));
            assert_eq!(directory_target(&state, local), None);
        }
        state.devices[1].status = DeviceStatus::Offline;
        assert_eq!(directory_target(&state, uuid), None);
        state.devices[1].status = DeviceStatus::Connectable;
        state.devices[2].device.nid = nid;
        assert_eq!(directory_target(&state, uuid), None);
        state.devices.remove(1);
        assert_eq!(directory_target(&state, uuid), None);
    }
}

#[cfg(test)]
mod tailnet_tests {
    use super::*;

    #[test]
    fn only_a_press_on_a_local_device_lets_a_consent_click_through() {
        let start = Instant::now();
        let local = |presses| ConsentInput { injected: false, presses };
        let injected = |presses| ConsentInput { injected: true, presses };
        let click = start + Duration::from_millis(50);

        assert!(!pressed_locally(None, click));
        assert!(pressed_locally(press_after(None, local(true), start), click));
        assert!(!pressed_locally(press_after(None, injected(true), start), click));
        // A local button down presses nothing, and a viewer's click after a local one withdraws it.
        assert!(!pressed_locally(press_after(None, local(false), start), click));
        let local_then_injected = press_after(press_after(None, local(true), start), injected(false), start);
        assert!(!pressed_locally(local_then_injected, click));
        assert!(pressed_locally(press_after(press_after(None, injected(true), start), local(true), start), click));
        // A local press does not stay usable for a click that arrives long after it.
        assert!(!pressed_locally(press_after(None, local(true), start), start + LOCAL_PRESS_WINDOW + Duration::from_millis(1)));
    }

    #[test]
    fn direct_connection_reports_zero_port_as_out_of_range() {
        assert!(matches!(validate_direct_endpoint("127.0.0.1", 0), Err(L::port_invalid)));
        assert!(matches!(validate_direct_endpoint("", 5908), Err(L::address_required)));
        assert!(validate_direct_endpoint("127.0.0.1", 5908).is_ok());
    }

    #[test]
    fn sharing_qr_uses_the_bound_port_instead_of_the_configured_ephemeral_port() {
        assert_eq!(share_qr_port("5908", &ShareState::default()), Some(5908));
        assert_eq!(share_qr_port("0", &ShareState::default()), None);
        let listening = ShareState { sharing: true, port: 50804, ..ShareState::default() };
        assert_eq!(share_qr_port("0", &listening), Some(50804));
    }

    #[test]
    fn draft_route_preferences_are_scoped_to_the_entered_ip() {
        let draft = TailnetDraft { host: Some("100.100.0.4".into()), source: TailnetSource::Custom, control_url: Some("https://headscale.example".into()) };
        assert_eq!(draft.preference("tailscale:100.100.0.4"), (Some(TailnetSource::Custom), Some("https://headscale.example")));
        assert_eq!(draft.preference("tailscale:100.100.0.5"), (None, None));
        assert_eq!(draft.preference("100.100.0.4"), (None, None));
        let pasted = TailnetDraft { host: None, source: TailnetSource::Custom, control_url: None };
        assert_eq!(pasted.preference("tailscale:100.100.0.5"), (Some(TailnetSource::Custom), None));
    }
}
