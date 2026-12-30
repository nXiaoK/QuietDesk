//! Native desktop controller. Only the window thread mutates the model.

use super::account::{Account, AccountSlot, DeviceStatus, Membership, Phase, ShareState, Snapshot, unix_time};
use super::account_id_ui::{self, ApprovalAction, ListChange, ListMode, ListName, Lists, Principal, REPORT_REASONS, RosterKey};
use super::account_synced_relay::{self, Reference as RelayReference};
use super::account_ui::*;
use super::localization::{Message as L, english};
use quietdesk_core::account::{DeviceId, SessionId, account_address, parse_account_address};
use quietdesk_core::connection_report::Entry as ReportEntry;
use serde_json::{Value, json};
use uuid::Uuid;

use super::account_helper::ViewerTarget;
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
use super::settings::{Connection, LoginSharing, QUALITY_LIMITS, SavedIdTrust, Settings, VIEWER_QUALITIES, local_device_id, protect, unprotect};
use super::startup::{self, LoginRestore, Startup};
use super::util::{display_label, wide};
use super::{displays, inject, tray};
use quietdesk_core::display::RemoteDisplayInfo;
use quietdesk_core::host::{HostCommand, HostEvent, HostOptions, ParticipantAction};
use quietdesk_core::invitation::ConnectionInvitation;
use quietdesk_core::keymap::{MacModifierMapping, PcModifierMapping};
use quietdesk_core::messages::{DeviceIdentity, device_display_name};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::qr::QrMatrix;
use quietdesk_desktop_native::applications::Mode as ViewerMode;
use std::cell::{Cell, RefCell};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc::{UnboundedSender, unbounded_channel};
use tokio::sync::watch;
use windows::Win32::Foundation::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Controls::{
    TASKDIALOG_BUTTON, TASKDIALOG_NOTIFICATIONS, TASKDIALOGCONFIG, TDCBF_NO_BUTTON, TDCBF_YES_BUTTON, TDF_ALLOW_DIALOG_CANCELLATION, TDF_CALLBACK_TIMER,
    TDM_CLICK_BUTTON, TDN_BUTTON_CLICKED, TDN_CREATED, TDN_DESTROYED, TDN_TIMER, TaskDialogIndirect,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{IsWindowEnabled, VK_RETURN, VK_SPACE};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{HRESULT, PCWSTR, w};

#[cfg(test)]
pub(in crate::win) const TEST_TOGGLE_SHARE: u32 = WM_APP + 181;
const WM_HOST_NOTICE: u32 = WM_APP + 10;
const WM_UPDATE_EVENT: u32 = WM_APP + 40;
const TIMER_UPDATE_TICK: usize = 1;
const TIMER_WORKSPACE_TICK: usize = 2;

mod accounts;
mod connections;
pub(in crate::win) mod desktop;
mod directory;
mod events;
mod identity;
mod share_password;
mod sharing;
mod shell;
mod system;
mod telemetry;
pub use shell::run;

enum SettingsAction {
    OpenReceiveDir,
    ResetShortcuts,
    SetShortcut(usize, crate::shortcuts::ShortcutChord),
    ToggleAutoCheckUpdates,
    ToggleAutoInstallUpdates,
    ToggleAutoShare,
    ToggleCapsForwarding,
    ToggleClipboardSync,
    ToggleForwardSystemShortcuts,
    ToggleLockOnDisconnect,
    ToggleNetworkHud,
    TogglePreferLanDirect,
    TogglePreventSleep,
    TogglePrivacyCurtain,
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

fn same_saved_record(first: &Connection, second: &Connection) -> bool {
    first.port == second.port
        && first.address.eq_ignore_ascii_case(&second.address)
        && first.device_id == second.device_id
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
    Update,
}

impl ResumeSource {
    fn saved(self, settings: &Settings) -> Option<&LoginSharing> {
        match self {
            Self::Manual => None,
            Self::Login | Self::Update => settings.login_sharing.as_ref(),
        }
    }

    fn for_launch(background: bool, startup: Startup, resume_update: bool) -> Self {
        if resume_update {
            Self::Update
        } else if background && startup.enabled() {
            Self::Login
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
            ResumeSource::Login => Some(LoginRestore::new(source.saved(settings)?, settings)),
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
    desktop: Option<desktop::Workspace>,
    tray_available: bool,
    window: HWND,
    settings: Settings,
    notice: RefCell<Option<(String, String)>>,
    detached: Option<desktop::panels::Panels>,
    transfer_active: bool,
    local_identity: Option<DeviceIdentity>,
    viewer_name: Option<String>,
    extension_tools: super::session_tools::ToolView,
    talk_pressed: Option<uuid::Uuid>,
    annotations: std::collections::BTreeMap<uuid::Uuid, super::annotation::Overlay>,
    participants: Vec<Participant>,
    host_input_pending: bool,
    note_offers: std::collections::BTreeMap<Uuid, super::session_notes::Offer>,
    session_status: String,
    host_status: String,
    lock_next: bool,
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
    startup: Startup,
    account: AccountSlot,
    account_ui: super::account_ui::Ui,
    directory: super::device_directory::Directory,
    account_share: ShareState,
}

impl Drop for Main {
    fn drop(&mut self) {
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
    fn alert(&self, text: &str) {
        self.notice.replace(Some((Uuid::new_v4().to_string(), text.to_owned())));
    }

    fn initialize_services(&mut self) {
        self.refresh_telemetry(None);
        self.refresh_startup();
        self.account.set_synced_relay_enabled(self.settings.synced_relay_enabled);
        self.refresh_displays();
    }

    fn privilege_status(&self) -> &'static str {
        if inject::is_process_elevated() {
            L::privilege_admin_hint.text()
        } else if inject::uipi_blocked_count() > 0 {
            L::privilege_uipi_blocked_hint.text()
        } else {
            L::privilege_standard_hint.text()
        }
    }
}

/// Exercises the actual account routes panel without launching the desktop.
pub fn verify_account_lines_ui() -> Result<(), String> {
    desktop::panels::verify_lines()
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

fn share_qr_port(configured: u16, share: &ShareState) -> Option<u16> {
    let port = if share.sharing { share.port } else { configured };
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
mod consent_tests {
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
        assert_eq!(share_qr_port(5908, &ShareState::default()), Some(5908));
        assert_eq!(share_qr_port(0, &ShareState::default()), None);
        let listening = ShareState { sharing: true, port: 50804, ..ShareState::default() };
        assert_eq!(share_qr_port(0, &listening), Some(50804));
    }
}
