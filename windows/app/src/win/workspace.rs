//! Native controls and layout for the QuietDesk workspace.

use super::account_lines::{self, Field, LINE_NEXT, LINE_PAGE_STATUS, LINE_PREV, LINE_PUBLIC_MODE, LINE_ROWS, LINE_WEB, TAB_ACCOUNT_LINES, Visibility};
use super::account_ui::*;
use super::localization::Message as L;
use crate::home_layout::{HomeGrid, MINIMUM_CLIENT, workspace_dpi_for_minimum};

use super::device_table;
use super::util::{from_wide, wide};
use super::workspace_style::{
    ButtonKind, CaptionButton, DeviceRow, FontRole, NavigationIcon, Surface, TextTone, Theme, caption_button_at, caption_button_rects,
};
use std::cell::{Cell, RefCell};
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::{BeginPaint, EndPaint, GetDC, HDC, InvalidateRect, PAINTSTRUCT, RDW_ALLCHILDREN, RDW_INVALIDATE, RedrawWindow, ReleaseDC};
use windows::Win32::Graphics::Gdi::{COMPLEXREGION, CreateRoundRectRgn, DeleteObject, GetWindowRgnBox, MapWindowPoints, SetWindowRgn};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::SystemServices::MK_LBUTTON;
use windows::Win32::System::SystemServices::{SS_CENTER, SS_ENDELLIPSIS, SS_NOPREFIX, SS_OWNERDRAW, SS_RIGHT};
use windows::Win32::UI::Controls::{
    DRAWITEMSTRUCT, EM_SETCUEBANNER, EM_SETMARGINS, ICC_LISTVIEW_CLASSES, INITCOMMONCONTROLSEX, InitCommonControlsEx, LVS_REPORT, LVS_SHOWSELALWAYS,
    LVS_SINGLESEL, ODS_DISABLED, ODT_COMBOBOX, ODT_LISTBOX, WC_LISTVIEWW,
};
use windows::Win32::UI::HiDpi::AdjustWindowRectExForDpi;
use windows::Win32::UI::Input::KeyboardAndMouse::{GetFocus, IsWindowEnabled, SetFocus};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{PCWSTR, w};

pub(super) const ADDRESS: usize = 1001;
pub(super) const PORT: usize = 1002;
pub(super) const CODE: usize = 1003;
pub(super) const CONNECT: usize = 1004;
pub(super) const RECENT: usize = 1005;
pub(super) const FORGET: usize = 1006;
pub(super) const VIEWER_QUALITY: usize = 1007;
pub(super) const PC_MODIFIERS: usize = 1008;
pub(super) const AUTO_RECONNECT: usize = 1009;
pub(super) const DEVICE_HEADING: usize = 1010;
pub(super) const DEVICE_DETAIL: usize = 1011;
pub(super) const EMPTY_RECENT: usize = 1012;
pub(super) const DEVICE_TABLE: usize = 1013;
pub(super) const EMPTY_DEVICES: usize = 1014;
pub(super) const NEW_CONNECTION_PAGE: usize = 1015;
pub(super) const CONTINUE_CONNECTION: usize = 1016;
pub(super) const HOST_STATUS: usize = 1101;
pub(super) const HOST_PORT: usize = 1102;
pub(super) const SHARE: usize = 1103;
pub(super) const HOST_CODE: usize = 1104;
pub(super) const COPY_CODE: usize = 1105;
pub(super) const NEW_CODE: usize = 1106;
pub(super) const ALLOW_CONTROL: usize = 1107;
pub(super) const ALLOW_CLIPBOARD: usize = 1108;
pub(super) const QUALITY_LIMIT: usize = 1109;
pub(super) const MAC_MODIFIERS: usize = 1110;
pub(super) const SHARED_DISPLAY: usize = 1111;
pub(super) const SHARING_SUMMARY: usize = 1112;
pub(super) const AUTHORIZED_DEVICES: usize = 1113;
pub(super) const HOST_SESSION_TOOLS: usize = 1114;
pub(super) const HOST_LOCK_NEXT: usize = 1115;
pub(super) const HOST_PRIVILEGE: usize = 1116;
pub(super) const RESTART_AS_ADMIN: usize = 1117;
pub(super) const UPDATE_STATUS: usize = 1201;
pub(super) const UPDATE_ACTION: usize = 1202;
pub(super) const UPDATE_NOTES: usize = 1203;
pub(super) const MACHINE_LOCAL: usize = 1204;
pub(super) const MACHINE_DESKTOP: usize = 1205;
pub(super) const MACHINE_DISABLE: usize = 1206;
pub(super) const MACHINE_RESERVE: usize = 1207;
pub(super) const MACHINE_LOOKUP: usize = 1208;
pub(super) const MACHINE_CONFIRM: usize = 1209;
pub(super) const MACHINE_REVOKE: usize = 1210;
pub(super) const MACHINE_ID: usize = 1211;
pub(super) const MACHINE_OWNER: usize = 1212;
pub(super) const MACHINE_DEVICE: usize = 1213;
pub(super) const MACHINE_UNATTENDED: usize = 1214;
pub(super) const AUTO_CHECK_UPDATES: usize = 1204;
pub(super) const AUTO_INSTALL_UPDATES: usize = 1205;
pub(super) const NEW_CONNECTION: usize = 1301;
pub(super) const NAV_DEVICES: usize = 1302;
pub(super) const NAV_SHARING: usize = 1303;
pub(super) const NAV_SETTINGS: usize = 1304;
pub(super) const TAB_SHARING: usize = 1305;
pub(super) const TAB_HOST_QUALITY: usize = 1306;
pub(super) const TAB_KEYBOARD: usize = 1307;
pub(super) const TAB_DEFAULTS: usize = 1308;
pub(super) const TAB_UPDATES: usize = 1309;
pub(super) const TAB_TAILSCALE: usize = 1310;
pub(super) const TAILSCALE_STATUS: usize = 1311;
pub(super) const TAILSCALE_LOGIN: usize = 1312;
pub(super) const TAILSCALE_LOGOUT: usize = 1313;
pub(super) const TAILSCALE_ADDRESS: usize = 1314;

pub(super) const FRAME_STYLE: WINDOW_STYLE = WINDOW_STYLE(WS_OVERLAPPEDWINDOW.0 | WS_CLIPCHILDREN.0);
const SIDEBAR_WIDTH: i32 = 192;
const PAGE_MARGIN: i32 = 22;
pub(super) const HOME_NAME: usize = 1760;
pub(super) const HOME_STATUS: usize = 1761;
pub(super) const HOME_DISPLAY: usize = 1762;
pub(super) const HOME_PERMISSION: usize = 1763;
pub(super) const HOME_ENDPOINT: usize = 1764;
pub(super) const HOME_SHARE: usize = 1765;
pub(super) const HOME_ID: usize = 1766;
pub(super) const SHARING_DISPLAY: usize = 1767;
const CODE_SAFETY: usize = 1768;
const EMPTY_TIP: usize = 1769;
const COLUMN_GAP: i32 = 13;
const ACCOUNT_MINE_EMPTY: usize = 1695;
const ACCOUNT_DEVICES_EMPTY: usize = 1696;
/// Height of the account device card on the devices page, which pushes the saved records down.
const ACCOUNT_DEVICES_SHIFT: i32 = 150;
const DEVICE_ROW_HEIGHT: i32 = 46;

pub(super) const APP_LANGUAGE: usize = 1370;
pub(super) const LOGIN_START: usize = 1371;
pub(super) const UNATTENDED_HINT: usize = 1377;
pub(super) const LOGIN_HINT: usize = 1372;
pub(super) const INCIDENT_STATUS: usize = 1373;
pub(super) const CLEAR_INCIDENT: usize = 1374;
pub(super) const TELEMETRY: usize = 1375;
pub(super) const TELEMETRY_STATUS: usize = 1376;
pub(super) const CONNECTION_REPORTS: usize = 1378;
pub(super) const CONNECTION_REPORTS_STATUS: usize = 1379;
pub(super) const BOOT_REPORTS: usize = 1380;
pub(super) const SHARE_PASSWORD: usize = 1381;
pub(super) const OUTBOUND_PROXY: usize = 1369;
pub(super) const NAV_NETWORK: usize = 1315;
pub(super) const TAB_BACKGROUND: usize = 1316;
pub(super) const TAB_PRIVACY: usize = 1317;
pub(super) const SEARCH_DEVICES: usize = 1318;
pub(super) const RECENT_SCOPE: usize = 1319;
pub(super) const ALL_SCOPE: usize = 1320;
pub(super) const DEVICES_COUNT: usize = 1321;
pub(super) const OPEN_DEVICE: usize = 1322;
pub(super) const DETAIL_HEADING: usize = 1323;
const DETAIL_BADGE: usize = 1399;
pub(super) const DETAIL_ENDPOINT: usize = 1324;
pub(super) const DETAIL_INSPECTOR_ENDPOINT: usize = 1347;
pub(super) const DETAIL_ROUTE: usize = 1325;
pub(super) const DETAIL_QUALITY: usize = 1326;
pub(super) const DETAIL_CREDENTIAL: usize = 1327;
pub(super) const DETAIL_CONNECT: usize = 1328;
pub(super) const DETAIL_OPTIONS: usize = 1329;
pub(super) const DETAIL_DISPLAY: usize = 1330;
pub(super) const DETAIL_TRANSPORT: usize = 1331;
pub(super) const DETAIL_SETTINGS: usize = 1332;
pub(super) const DETAIL_OPTIONS_VALUE: usize = 1333;
pub(super) const DETAIL_EDIT: usize = 1334;
pub(super) const DETAIL_MENU: usize = 1335;
const DETAIL_TOOLS: [usize; 3] = [DETAIL_EDIT, DETAIL_OPTIONS, DETAIL_READY];
const SETTINGS_TABS: [usize; 4] = [TAB_KEYBOARD, TAB_DEFAULTS, TAB_PRIVACY, TAB_UPDATES];
pub(super) const DIRECT_MODE: usize = 1337;
pub(super) const TAILNET_MODE: usize = 1338;
pub(super) const SYNCED_RELAY_MODE: usize = 1680;
pub(super) const OPEN_SYNCED_RELAY: usize = 1681;
const CONNECTION_ROUTE_HINT: usize = 1682;
pub(super) const LAN_WAKE: usize = 1683;
pub(super) const LAN_DISCOVER: usize = 1684;
pub(super) const MANUAL_RELAY: usize = 1685;
pub(super) const SYSTEM_CLIENT: usize = 1686;
pub(super) const CANCEL_CONNECTION: usize = 1339;
pub(super) const NEW_OPTIONS: usize = 1340;
pub(super) const ENDPOINT_LABEL: usize = 1341;
pub(super) const HOST_SHOW_CODE: usize = 1342;
pub(super) const HOST_CODE_INFO: usize = 1343;
pub(super) const DIAGNOSTIC_EXPORT: usize = 1368;
pub(super) const PRIVACY_SHARING: usize = 1344;
pub(super) const ABOUT: usize = 1345;
pub(super) const BREADCRUMB: usize = 1346;
pub(super) const MANAGE_RECORDS: usize = 1348;
pub(super) const FINISH_MANAGING: usize = 1349;
pub(super) const DRAFT_DISPLAY: usize = 1350;
pub(super) const DRAFT_TRANSPORT: usize = 1351;
pub(super) const DRAFT_QUALITY: usize = 1352;
pub(super) const DRAFT_RECONNECT: usize = 1353;
pub(super) const RETURN_CONNECTION: usize = 1354;
pub(super) const DETAIL_READY: usize = 1355;
pub(super) const TAILSCALE_COPY: usize = 1356;
pub(super) const TAILSCALE_DISABLE: usize = 1357;
pub(super) const HEADSCALE_URL: usize = 1358;
pub(super) const HEADSCALE_SAVE: usize = 1359;
pub(super) const HEADSCALE_ADDRESS: usize = 1360;
pub(super) const HEADSCALE_COPY: usize = 1361;
pub(super) const HEADSCALE_STATUS: usize = 1362;
pub(super) const HEADSCALE_LOGIN: usize = 1363;
pub(super) const HEADSCALE_DISABLE: usize = 1364;
pub(super) const HEADSCALE_LOGOUT: usize = 1365;
pub(super) const SHARING_TAILNET: usize = 1366;
pub(super) const HOST_QR_CODE: usize = 1367;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum DetailOptions {
    Overview,
    Display,
    Transport,
}

pub(super) fn window_frame(dpi: u32, width: i32, height: i32) -> RECT {
    let mut rect = RECT { right: (width * dpi as i32 + 48) / 96, bottom: (height * dpi as i32 + 48) / 96, ..Default::default() };
    let _ = unsafe { AdjustWindowRectExForDpi(&mut rect, FRAME_STYLE, false, WINDOW_EX_STYLE(0), dpi) };
    rect
}

/// The monitor Windows assigns to a new window can have a different scale
/// from the system DPI. Use its real frame insets, including custom themes.
fn outer_size(window: HWND, dpi: u32, width: i32, height: i32) -> (i32, i32) {
    let mut outer = RECT::default();
    let mut client = RECT::default();
    if unsafe { GetWindowRect(window, &mut outer).is_ok() && GetClientRect(window, &mut client).is_ok() }
        && client.right > 0
        && client.bottom > 0
        && !unsafe { IsIconic(window).as_bool() }
    {
        let inset_x = (outer.right - outer.left - client.right).max(0);
        let inset_y = (outer.bottom - outer.top - client.bottom).max(0);
        ((width * dpi as i32 + 48) / 96 + inset_x, (height * dpi as i32 + 48) / 96 + inset_y)
    } else {
        let frame = window_frame(dpi, width, height);
        (frame.right - frame.left, frame.bottom - frame.top)
    }
}

pub(super) fn work_area(rect: &RECT) -> Option<RECT> {
    use windows::Win32::Graphics::Gdi::{GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromRect};
    let mut monitor = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
    let ok = unsafe { GetMonitorInfoW(MonitorFromRect(rect, MONITOR_DEFAULTTONEAREST), &mut monitor) };
    let area = monitor.rcWork;
    (ok.as_bool() && area.right > area.left && area.bottom > area.top).then_some(area)
}

fn position_window(window: HWND, requested: RECT) {
    let mut w = requested.right - requested.left;
    let mut h = requested.bottom - requested.top;
    let (mut x, mut y) = (requested.left, requested.top);
    if let Some(area) = work_area(&requested) {
        w = w.min(area.right - area.left);
        h = h.min(area.bottom - area.top);
        x = x.clamp(area.left, area.right - w);
        y = y.clamp(area.top, area.bottom - h);
    }
    let _ = unsafe { SetWindowPos(window, None, x, y, w, h, SWP_NOZORDER | SWP_NOACTIVATE) };
}

pub(super) fn fit_initial_window(window: HWND, dpi: u32, desired: (i32, i32), minimum: (i32, i32)) {
    let mut initial = RECT::default();
    if unsafe { GetWindowRect(window, &mut initial) }.is_ok() {
        let (w, h) = outer_size(window, dpi, desired.0.max(minimum.0), desired.1.max(minimum.1));
        position_window(window, RECT { right: initial.left + w, bottom: initial.top + h, ..initial });
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Page {
    Devices,
    ManageRecords,
    Detail,
    Connection,
    DraftDisplay,
    DraftTransport,
    Sharing,
    HostQuality,
    Background,
    Keyboard,
    Defaults,
    Privacy,
    Updates,
    Tailscale,
    AccountLines,
    Account,
    IdConnect,
    IdSharing,
    IdSecurity,
}

impl Page {
    fn is_sharing(self) -> bool {
        matches!(self, Self::Sharing | Self::HostQuality | Self::Background | Self::IdSharing | Self::IdSecurity)
    }

    fn is_settings(self) -> bool {
        matches!(self, Self::Keyboard | Self::Defaults | Self::Privacy | Self::Updates)
    }

    fn is_network(self) -> bool {
        matches!(self, Self::Tailscale | Self::AccountLines)
    }

    fn crumb(self) -> &'static str {
        match self {
            Self::Devices => L::devices_crumb.text(),
            Self::ManageRecords => L::manage_crumb.text(),
            Self::Detail => L::detail_crumb.text(),
            Self::Connection => L::connection_crumb.text(),
            Self::DraftDisplay | Self::DraftTransport => L::options_crumb.text(),
            Self::Sharing => L::sharing.text(),
            Self::HostQuality => L::quality_crumb.text(),
            Self::Background => L::transfer_crumb.text(),
            Self::Keyboard => L::keyboard_crumb.text(),
            Self::Defaults => L::defaults_crumb.text(),
            Self::Privacy => L::privacy_crumb.text(),
            Self::Updates => L::updates_crumb.text(),
            Self::Tailscale => L::tailscale_crumb.text(),
            Self::AccountLines => L::lines_crumb.text(),
            Self::Account => L::account.text(),
            Self::IdConnect => L::id_connect_crumb.text(),
            Self::IdSharing => L::id_sharing_crumb.text(),
            Self::IdSecurity => L::id_security_crumb.text(),
        }
    }
}

#[derive(Clone, Copy)]
enum Area {
    Sidebar,
    Header,
    SharingTabs,
    NetworkTabs,
    SettingsTabs,
    DeviceList,
    AccountDevices,
    AccountOut,
    AccountIn,
    AccountSharing,
    AccountLine(usize),
    DraftOptions,
    Page(Page),
    Left(Page),
    Right(Page),
    Overview,
    Options,
}

impl Area {
    fn shows(self, page: Page, options: DetailOptions) -> bool {
        match self {
            Self::Sidebar | Self::Header => true,
            Self::SharingTabs => page.is_sharing(),
            Self::NetworkTabs => page.is_network(),
            Self::SettingsTabs => page.is_settings(),
            Self::DeviceList => matches!(page, Page::Devices | Page::ManageRecords),
            Self::AccountDevices => page == Page::Devices,
            Self::AccountOut | Self::AccountIn => page == Page::Account,
            Self::AccountSharing => page == Page::Sharing,
            Self::AccountLine(_) => page == Page::AccountLines,
            Self::DraftOptions => matches!(page, Page::DraftDisplay | Page::DraftTransport),
            Self::Page(only) | Self::Left(only) | Self::Right(only) => page == only,
            Self::Overview => page == Page::Detail && options == DetailOptions::Overview,
            Self::Options => page == Page::Detail && options != DetailOptions::Overview,
        }
    }
}

#[derive(Clone, Copy)]
enum Kind {
    Badge,
    Label(FontRole, Surface, TextTone),
    CenterLabel(FontRole, Surface, TextTone),
    RightLabel(FontRole, Surface, TextTone),
    MultilineLabel(FontRole, Surface, TextTone),
    Edit { numeric: bool, read_only: bool, code: bool },
    Button,
    Check,
    List,
    DeviceList,
    RosterList,
    Table,
    Combo,
    PolicyCombo,
}

fn contains(rect: &RECT, point: POINT) -> bool {
    point.x >= rect.left && point.x < rect.right && point.y >= rect.top && point.y < rect.bottom
}

fn nearest_inside(rect: &RECT, point: POINT) -> (i32, i32) {
    (point.x.clamp(rect.left, (rect.right - 1).max(rect.left)), point.y.clamp(rect.top, (rect.bottom - 1).max(rect.top)))
}

impl Kind {
    fn font(self) -> FontRole {
        match self {
            Self::Label(font, ..) | Self::CenterLabel(font, ..) | Self::RightLabel(font, ..) | Self::MultilineLabel(font, ..) => font,
            Self::Edit { code: true, .. } => FontRole::Code,
            Self::Badge => FontRole::Small,
            _ => FontRole::Body,
        }
    }

    fn native(self) -> (PCWSTR, WINDOW_STYLE, WINDOW_EX_STYLE) {
        // Fields and tables sit inside a rounded frame painted by the workspace instead of a sunken system edge.
        let edge = WINDOW_EX_STYLE(0);
        let tab = WS_TABSTOP.0;
        let (class, style, extended) = match self {
            Self::Label(..) => (w!("STATIC"), SS_NOPREFIX.0 | SS_ENDELLIPSIS.0, WINDOW_EX_STYLE(0)),
            Self::MultilineLabel(..) => (w!("STATIC"), SS_NOPREFIX.0, WINDOW_EX_STYLE(0)),
            Self::RightLabel(..) => (w!("STATIC"), SS_NOPREFIX.0 | SS_RIGHT.0 | SS_ENDELLIPSIS.0, WINDOW_EX_STYLE(0)),
            Self::Badge => (w!("STATIC"), SS_NOPREFIX.0 | SS_OWNERDRAW.0, WINDOW_EX_STYLE(0)),
            Self::CenterLabel(..) => (w!("STATIC"), SS_NOPREFIX.0 | SS_CENTER.0, WINDOW_EX_STYLE(0)),
            Self::Edit { numeric, read_only, .. } => {
                let mut style = tab | ES_AUTOHSCROLL as u32;
                if numeric {
                    style |= ES_NUMBER as u32;
                }
                if read_only {
                    style |= ES_READONLY as u32;
                }
                (w!("EDIT"), style, edge)
            }
            Self::Button => (w!("BUTTON"), tab | BS_OWNERDRAW as u32, WINDOW_EX_STYLE(0)),
            Self::Check => (w!("BUTTON"), tab | (BS_AUTOCHECKBOX | BS_MULTILINE) as u32, WINDOW_EX_STYLE(0)),
            Self::List => (
                w!("LISTBOX"),
                tab | WS_VSCROLL.0 | LBS_NOTIFY as u32 | LBS_OWNERDRAWFIXED as u32 | LBS_HASSTRINGS as u32 | LBS_NOINTEGRALHEIGHT as u32,
                WINDOW_EX_STYLE(0),
            ),
            Self::DeviceList => (
                w!("LISTBOX"),
                tab | WS_VSCROLL.0 | LBS_NOTIFY as u32 | LBS_OWNERDRAWFIXED as u32 | LBS_HASSTRINGS as u32 | LBS_NOINTEGRALHEIGHT as u32,
                WINDOW_EX_STYLE(0),
            ),
            Self::RosterList => (w!("LISTBOX"), tab | WS_VSCROLL.0 | LBS_NOTIFY as u32 | LBS_NOINTEGRALHEIGHT as u32, edge),
            Self::PolicyCombo => (w!("COMBOBOX"), tab | WS_VSCROLL.0 | (CBS_DROPDOWNLIST | CBS_OWNERDRAWFIXED | CBS_HASSTRINGS) as u32, WINDOW_EX_STYLE(0)),
            Self::Table => (WC_LISTVIEWW, tab | LVS_REPORT | LVS_SINGLESEL | LVS_SHOWSELALWAYS, edge),
            Self::Combo => (w!("COMBOBOX"), tab | WS_VSCROLL.0 | (CBS_DROPDOWNLIST | CBS_OWNERDRAWFIXED | CBS_HASSTRINGS) as u32, WINDOW_EX_STYLE(0)),
        };
        (class, WS_CHILD | WINDOW_STYLE(style), extended)
    }
}

type ControlSpec<'a> = (Kind, usize, &'a str, i32, i32, i32, i32);

struct Control {
    window: HWND,
    id: usize,
    area: Area,
    kind: Kind,
    // Negative x/y are right/bottom offsets. Nonpositive width/height fill to that edge.
    bounds: (i32, i32, i32, i32),
    /// The rounded frame painted behind a field, list or table, in client coordinates.
    frame: Cell<Option<RECT>>,
}

#[derive(Clone, Copy, Eq, PartialEq)]
enum ConnectionMode {
    Direct,
    Tailnet,
    SyncedRelay,
}

pub(super) struct Workspace {
    window: HWND,
    monitor_dpi: Cell<u32>,
    dpi: Cell<u32>,
    theme: RefCell<Theme>,
    page: Cell<Page>,
    sharing_page: Cell<Page>,
    settings_page: Cell<Page>,
    managed_install: bool,
    device_count: Cell<usize>,
    record_count: Cell<usize>,
    draft_available: Cell<bool>,
    options: Cell<DetailOptions>,
    all_records: Cell<bool>,
    connection_mode: Cell<ConnectionMode>,
    sharing_active: Cell<bool>,
    sharing_requested: Cell<bool>,
    sharing_tailnet: Cell<bool>,
    account_signed_in: Cell<bool>,
    account_destination: Cell<bool>,
    account_lines: Cell<[Visibility; LINE_ROWS]>,
    account_lines_public_mode: Cell<bool>,
    account_lines_paging: Cell<bool>,
    account_rows: RefCell<[Vec<DeviceRow>; 2]>,
    controlled_peer: RefCell<Option<String>>,
    banner_collapsed: Cell<bool>,
    more_tools_open: Cell<bool>,
    file_grants_available: Cell<bool>,
    detail_account_tools_available: Cell<bool>,
    hovered_caption: Cell<Option<CaptionButton>>,
    custom_chrome: Cell<bool>,
    controls: Vec<Control>,
}

const MORE_TOOLS_ENABLED: [bool; 8] = [false, true, true, true, false, true, true, true];

pub(super) enum MainChromeAction {
    Caption(CaptionButton),
    TopMoreMenu,
    TopFiles,
    TopNotifications,
    TopAccount,
    TopSettings,
    DisconnectControlled,
    ToggleBanner,
    QuickFileTransfer,
    QuickViewOnly,
    QuickPortMapping,
    ToggleMoreTools,
    MoreTool(usize),
    CloseMoreTools,
}

impl Workspace {
    pub(super) fn window_handle(&self) -> HWND {
        self.window
    }

    pub(super) fn is_button(&self, id: usize) -> bool {
        self.controls.iter().any(|c| c.id == id && matches!(c.kind, Kind::Button))
    }

    pub(super) fn new(window: HWND, dpi: u32, port: u16, update_status: &str, managed_install: bool) -> windows::core::Result<Self> {
        use Kind::*;
        use Page::*;
        let common_controls = INITCOMMONCONTROLSEX { dwSize: size_of::<INITCOMMONCONTROLSEX>() as u32, dwICC: ICC_LISTVIEW_CLASSES };
        if !unsafe { InitCommonControlsEx(&common_controls) }.as_bool() {
            return Err(windows::core::Error::from_thread());
        }
        let theme = Theme::new(dpi);
        let instance: HINSTANCE = unsafe { GetModuleHandleW(None)? }.into();
        let mut controls = Vec::new();
        let mut add = |area, specs: &[ControlSpec<'_>]| -> windows::core::Result<()> {
            for &(kind, id, text, x, y, width, height) in specs {
                let (class, style, extended) = kind.native();
                let hwnd = unsafe {
                    CreateWindowExW(extended, class, PCWSTR(wide(text).as_ptr()), style, 0, 0, 0, 0, Some(window), Some(HMENU(id as _)), Some(instance), None)?
                };
                if matches!(kind, Table) {
                    device_table::initialize(hwnd)?;
                }
                controls.push(Control { window: hwnd, id, area, kind, bounds: (x, y, width, height), frame: Cell::new(None) });
            }
            Ok(())
        };

        let title = Label(FontRole::PageTitle, Surface::Canvas, TextTone::Ink);
        let subtitle = Label(FontRole::Body, Surface::Canvas, TextTone::Muted);
        let section = Label(FontRole::SectionTitle, Surface::Card, TextTone::Ink);
        let label = Label(FontRole::Body, Surface::Card, TextTone::Secondary);
        let value = Label(FontRole::Body, Surface::Card, TextTone::Ink);
        let small = Label(FontRole::Small, Surface::Card, TextTone::Muted);
        let group = Label(FontRole::Small, Surface::Canvas, TextTone::Secondary);
        let multiline = MultilineLabel(FontRole::Small, Surface::Card, TextTone::Secondary);
        let code_label = Label(FontRole::Code, Surface::Card, TextTone::Ink);
        let sidebar_title = Label(FontRole::Emphasis, Surface::Sidebar, TextTone::Ink);
        let sidebar_hint = Label(FontRole::Small, Surface::Sidebar, TextTone::Muted);
        let entry = Edit { numeric: false, read_only: false, code: false };
        let port_entry = Edit { numeric: true, read_only: false, code: false };
        let code_entry = Edit { numeric: false, read_only: false, code: true };
        let readonly = Edit { numeric: false, read_only: true, code: false };
        let port = port.to_string();

        add(
            Area::Sidebar,
            &[
                (sidebar_hint, EMPTY_RECENT, L::no_saved_devices.text(), 18, 54, -14, 22),
                (List, RECENT, "", 10, 48, -10, -182),
                (Button, NAV_DEVICES, L::all_devices.text(), 10, -162, -10, 36),
                (Button, NAV_SHARING, L::sharing.text(), 10, -126, -10, 36),
                (Button, NAV_NETWORK, L::network.text(), 10, -90, -10, 36),
                (Button, NAV_ACCOUNT, L::account.text(), 10, -54, -10, 36),
                (Button, NEW_CONNECTION, L::new_connection.text(), 14, 54, -14, 36),
                (Button, NAV_SETTINGS, L::settings.text(), 12, -84, -12, 34),
                (sidebar_hint, SHARING_SUMMARY, L::share_inactive.text(), 36, -34, -14, 19),
            ],
        )?;
        let _ = sidebar_title;
        add(
            Area::Header,
            &[
                (Label(FontRole::Small, Surface::Card, TextTone::Muted), BREADCRUMB, Devices.crumb(), 0, 10, -77, 20),
                (Button, ABOUT, L::about.text(), -74, 4, 74, 26),
            ],
        )?;
        add(
            Area::Page(Devices),
            &[
                (title, 0, L::all_devices.text(), 0, 54, -292, 36),
                (subtitle, DEVICES_COUNT, L::empty_records.text(), 0, 95, 0, 22),
                (Button, CONTINUE_CONNECTION, L::continue_editing.text(), -285, 59, 133, 32),
                (Button, NEW_CONNECTION_PAGE, L::new_connection.text(), -144, 59, 144, 32),
                (entry, SEARCH_DEVICES, "", 0, 128, -209, 32),
                (Button, RECENT_SCOPE, L::recent_devices.text(), -201, 128, 104, 32),
                (Button, ALL_SCOPE, L::all_records.text(), -93, 128, 93, 32),
                (Button, MANAGE_RECORDS, L::manage_records.text(), 0, -56, 134, 31),
                (group, ID_OPEN_REASON, L::sign_in_required.text(), 143, -50, -364, 22),
                (Button, ID_OPEN, L::connect_id.text(), -356, -56, 184, 31),
            ],
        )?;
        add(
            Area::AccountDevices,
            &[
                (section, 0, "我的设备 · 个人空间", 14, 131, -156, 22),
                (Button, ACCOUNT_TEAM, "团队设备", -142, 128, 128, 28),
                (small, ACCOUNT_MINE_EMPTY, "此账号下暂无其他设备。其他设备登录同一账号后会显示在这里。", 14, 164, -156, 22),
                (DeviceList, ACCOUNT_MINE, "", 6, 164, -150, 92),
                (Button, ACCOUNT_CONNECT, "连接账号设备", -142, 160, 128, 30),
                (Button, ACCOUNT_BOOK_EDIT, "设备操作", -142, 194, 128, 30),
                (Button, ACCOUNT_BOOK_GROUPS, "地址簿与分组", -142, 228, 128, 30),
            ],
        )?;
        add(
            Area::Page(Account),
            &[(title, 0, "账号", 0, 54, -10, 36), (MultilineLabel(FontRole::Small, Surface::Canvas, TextTone::Secondary), ACCOUNT_STATUS, "", 0, 94, 0, 46)],
        )?;
        add(
            Area::AccountOut,
            &[
                (section, 0, "账号服务器 HTTPS 地址", 14, 150, -14, 22),
                (entry, ACCOUNT_SERVER, "", 14, 176, -126, 28),
                (Button, ACCOUNT_PROBE, "检查服务器", -116, 176, 102, 28),
                (readonly, ACCOUNT_FINGERPRINT, "", 14, 208, -126, 28),
                (Button, ACCOUNT_PIN, "确认指纹", -116, 208, 102, 28),
                (section, 0, "登录方式", 14, 259, -14, 22),
                (label, 0, "账号", 14, 285, 142, 20),
                (label, 0, "密码", 165, 285, 160, 20),
                (label, 0, "两步验证码（如需）", 336, 285, 122, 20),
                (entry, ACCOUNT_USERNAME, "", 14, 306, 142, 28),
                (code_entry, ACCOUNT_PASSWORD, "", 165, 306, 160, 28),
                (entry, ACCOUNT_TOTP, "", 336, 306, 121, 28),
                (Button, ACCOUNT_LOGIN, "登录", 466, 306, 82, 28),
                (label, 0, "登录链接", 14, 340, -126, 20),
                (entry, ACCOUNT_LINK, "", 14, 361, -126, 28),
                (Button, ACCOUNT_LINK_LOGIN, "链接登录", -116, 361, 102, 28),
                (Button, ACCOUNT_CODE_LOGIN, "用设备码登录", 14, 397, 121, 28),
                (Button, ACCOUNT_CANCEL_LOGIN, "取消登录", 144, 397, 82, 28),
                (multiline, ACCOUNT_CODE_STATUS, "", 236, 395, -14, 32),
                (Button, ACCOUNT_REGISTER, "注册账号", 0, 442, 92, 28),
                (Button, ACCOUNT_RESET, "忘记密码", 103, 442, 92, 28),
                (MultilineLabel(FontRole::Small, Surface::Canvas, TextTone::Secondary), ACCOUNT_MAIL_STATUS, "", 206, 442, 0, 44),
            ],
        )?;
        add(
            Area::AccountIn,
            &[
                (section, 0, "账号设备", 14, 207, -14, 22),
                (Button, ACCOUNT_NOTES, "会后留言", 466, 155, 100, 28),
                (small, ACCOUNT_DEVICES_EMPTY, "暂无已登记设备", 14, 240, -14, 22),
                (DeviceList, ACCOUNT_DEVICES, "", 6, 232, -6, -146),
                (entry, ACCOUNT_DEVICE_NAME, "", 14, -138, -230, 28),
                (Button, ACCOUNT_RENAME, "设备改名", -220, -138, 98, 28),
                (Button, ACCOUNT_REMOVE, "移除设备…", -114, -138, 100, 28),
                (section, 0, "添加设备", 14, -85, -14, 22),
                (Button, ACCOUNT_ENROLL, "登录链接二维码", 14, -57, 138, 28),
                (entry, ACCOUNT_CODE, "", 160, -57, 180, 28),
                (Button, ACCOUNT_LOOKUP, "核对设备码", 348, -57, 102, 28),
                (Button, ACCOUNT_WEB, "网页管理", 14, 155, 100, 28),
                (Button, ACCOUNT_LOGOUT, "退出登录…", 122, 155, 100, 28),
                (Button, ACCOUNT_FILES, "文件中心", 230, 155, 100, 28),
                (Button, ACCOUNT_MAPPING, "TCP 端口映射", 338, 155, 120, 28),
            ],
        )?;
        add(
            Area::DeviceList,
            &[
                (CenterLabel(FontRole::SectionTitle, Surface::Card, TextTone::Ink), EMPTY_DEVICES, L::empty_records.text(), 16, 0, -16, 26),
                (CenterLabel(FontRole::Small, Surface::Card, TextTone::Secondary), EMPTY_TIP, L::saved_hint.text(), 16, 0, -16, 22),
                (Table, DEVICE_TABLE, "", 0, 175, 0, -69),
                (Button, OPEN_DEVICE, L::open_selected_device.text(), -164, -56, 164, 31),
            ],
        )?;
        add(
            Area::Page(ManageRecords),
            &[
                (title, 0, L::remove_records.text(), 0, 54, -110, 36),
                (subtitle, 0, L::clear_pairing.text(), 0, 96, 0, 22),
                (Button, FINISH_MANAGING, L::done.text(), -80, 59, 80, 32),
                (Button, FORGET, L::remove_selected.text(), 0, -56, 130, 31),
            ],
        )?;
        let detail_value = RightLabel(FontRole::Body, Surface::Card, TextTone::Ink);
        let detail_group = Label(FontRole::SectionTitle, Surface::Canvas, TextTone::Ink);
        add(
            Area::Page(Detail),
            &[
                (Badge, DETAIL_BADGE, "", 0, 55, 0, 24),
                (detail_group, DETAIL_HEADING, "", 0, 56, -272, 24),
                (RightLabel(FontRole::Body, Surface::Canvas, TextTone::Muted), DETAIL_ENDPOINT, "", -263, 58, 213, 22),
                (Button, DETAIL_MENU, "…", -36, 51, 36, 32),
                (Button, DETAIL_CONNECT, L::enter_desktop.text(), 0, 0, 192, 40),
                (Button, DETAIL_EDIT, L::edit_connection.text(), 0, 5, 0, 35),
                (Button, DETAIL_OPTIONS, L::connection_options.text(), 0, 5, 0, 35),
                (Button, DETAIL_READY, L::ready_status.text(), 0, 5, 0, 35),
            ],
        )?;
        // Rows below the preview are relative to the bottom of its image.
        add(
            Area::Overview,
            &[
                (detail_group, 0, L::device_overview.text(), 0, 58, -14, 23),
                (label, 0, L::saved_endpoint.text(), 14, 93, 158, 22),
                (detail_value, DETAIL_INSPECTOR_ENDPOINT, "", 178, 93, -14, 22),
                (label, 0, L::connection_mode.text(), 14, 125, 158, 22),
                (detail_value, DETAIL_ROUTE, "", 178, 125, -14, 22),
                (label, 0, L::pairing_record.text(), 14, 157, 158, 22),
                (detail_value, DETAIL_CREDENTIAL, "", 178, 157, -14, 22),
                (label, 0, L::requested_quality.text(), 14, 189, 158, 22),
                (detail_value, DETAIL_QUALITY, "", 178, 189, -14, 22),
            ],
        )?;
        add(
            Area::Options,
            &[
                (detail_group, 0, L::connection_options.text(), 0, 58, -14, 23),
                (Button, DETAIL_DISPLAY, L::display_input.text(), 14, 94, 198, 31),
                (Button, DETAIL_TRANSPORT, L::transport_tab.text(), 218, 94, 130, 31),
                (value, DETAIL_OPTIONS_VALUE, "", 16, 134, -16, 25),
                (small, 0, L::defaults_hint.text(), 16, 177, -202, 22),
                (Button, DETAIL_SETTINGS, L::open_defaults.text(), -188, 171, 174, 31),
            ],
        )?;
        // Keyboard traversal follows the visual hierarchy. All dynamic slots
        // are resolved by the same grid used when painting their card.
        add(
            Area::Page(Connection),
            &[
                (title, DEVICE_HEADING, L::home.text(), 0, 48, -200, 33),
                (subtitle, DEVICE_DETAIL, L::connection_hint.text(), 0, 83, -193, 22),
                (Button, HOME_ID, L::id_login.text(), -190, 58, 190, 34),
            ],
        )?;
        add(
            Area::Left(Connection),
            &[
                (section, 0, L::remote_host.text(), 43, 134, -126, 25),
                (Button, NEW_OPTIONS, L::connection_options.text(), -121, 130, 105, 29),
                (Button, DIRECT_MODE, L::direct.text(), 0, 165, 0, 32),
                (Button, TAILNET_MODE, "Tailscale", 0, 165, 0, 32),
                (Button, SYNCED_RELAY_MODE, L::relay_short.text(), 0, 165, 0, 32),
                (label, ENDPOINT_LABEL, L::address.text(), 16, 205, -112, 20),
                (entry, ADDRESS, "", 16, 226, -112, 34),
                (label, ACCOUNT_PORT_LABEL, L::port.text(), -98, 205, 82, 20),
                (port_entry, PORT, &port, -98, 226, 82, 34),
                (label, ACCOUNT_PAIRING_LABEL, L::pairing_code.text(), 16, 268, -16, 20),
                (code_entry, CODE, "", 16, 290, -16, 34),
                (small, CONNECTION_ROUTE_HINT, L::desktop_hint.text(), 16, 330, -16, 26),
                (Button, CANCEL_CONNECTION, L::cancel.text(), 16, 366, 86, 38),
                (Button, CONNECT, L::connect_device.text(), 112, 366, -16, 38),
            ],
        )?;
        add(
            Area::Right(Connection),
            &[
                (section, 0, L::this_pc.text(), 43, 134, -16, 25),
                (Label(FontRole::Emphasis, Surface::Card, TextTone::Ink), HOME_NAME, "", 76, 167, -16, 22),
                (small, HOME_STATUS, L::share_inactive.text(), 76, 190, -16, 20),
                (value, HOME_ENDPOINT, "", 16, 229, -16, 26),
                (label, HOME_DISPLAY, "", 42, 276, -16, 24),
                (label, HOME_PERMISSION, "", 42, 311, -16, 24),
                (Button, HOME_SHARE, L::open_sharing.text(), 16, 366, -16, 38),
            ],
        )?;
        add(
            Area::Page(Connection),
            &[
                (Button, LAN_DISCOVER, L::lan_discover.text(), 0, 442, 0, 32),
                (Button, LAN_WAKE, L::lan_wake.text(), 0, 442, 0, 32),
                (Button, MANUAL_RELAY, L::manual_relay.text(), 0, 442, 0, 32),
                (Button, SYSTEM_CLIENT, L::external_protocol.text(), 0, 442, 0, 32),
            ],
        )?;
        add(
            Area::Page(IdConnect),
            &[
                (title, 0, L::connect_id.text(), 0, 54, 0, 36),
                (label, 0, "设备 ID", 14, 151, -14, 22),
                (entry, ID_TARGET, "", 14, 180, -14, 30),
                (label, 0, L::secret_label.text(), 14, 231, -14, 22),
                (code_entry, ID_SECRET, "", 14, 259, -14, 30),
                (Button, ID_CANCEL, L::cancel.text(), -186, 316, 76, 32),
                (Button, ID_CONNECT, L::connect.text(), -101, 316, 87, 32),
            ],
        )?;
        add(
            Area::DraftOptions,
            &[
                (title, 0, L::connection_options.text(), 0, 54, 0, 36),
                (subtitle, 0, "连接默认项适用于此电脑发起的连接。", 0, 96, 0, 22),
                (Button, DRAFT_DISPLAY, "显示与输入", 0, 129, 103, 31),
                (Button, DRAFT_TRANSPORT, "传输", 112, 129, 88, 31),
                (Button, RETURN_CONNECTION, "返回连接", -107, -60, 107, 32),
            ],
        )?;
        add(
            Area::Page(DraftDisplay),
            &[
                (group, 0, "画质与输入设置", 4, 174, -4, 20),
                (value, 0, "默认请求画质", 14, 209, -288, 22),
                (Combo, DRAFT_QUALITY, "", -274, 207, -14, 240),
                (group, 0, "修饰键映射可在设置的键盘与快捷键页面调整。", 4, 250, -4, 20),
            ],
        )?;
        add(Area::Page(DraftTransport), &[(group, 0, "远程连接", 4, 174, -4, 20), (Check, DRAFT_RECONNECT, "断线后自动重连", 14, 207, -14, 27)])?;
        add(
            Area::SharingTabs,
            &[
                (Button, TAB_SHARING, L::sharing.text(), 0, 40, 102, 33),
                (Button, TAB_HOST_QUALITY, L::host_quality.text(), 105, 40, 102, 33),
                (Button, TAB_BACKGROUND, L::background_transfer.text(), 210, 40, 196, 33),
                (Button, TAB_ID_SHARING, L::device_id_code.text(), 410, 40, 146, 33),
            ],
        )?;
        let privilege_tone = if super::inject::is_process_elevated() { TextTone::Emerald } else { TextTone::Amber };
        add(
            Area::Page(Sharing),
            &[
                (title, 0, L::this_pc.text(), 0, 83, -168, 36),
                (Button, RESTART_AS_ADMIN, L::restart_as_admin.text(), -160, 86, 160, 31),
                (Label(FontRole::Small, Surface::Canvas, privilege_tone), HOST_PRIVILEGE, L::privilege_standard_hint.text(), 0, 121, 0, 21),
                (value, HOST_STATUS, L::not_sharing.text(), 32, 154, -154, 22),
                (Check, HOST_LOCK_NEXT, L::lock_after.text(), 14, 180, -154, 26),
                (Button, SHARE, L::start_share.text(), -144, 164, 130, 34),
            ],
        )?;
        add(
            Area::Left(Sharing),
            &[
                (section, 0, L::connection_information.text(), 38, 237, -105, 24),
                (Button, HOST_CODE_INFO, L::security_info.text(), -102, 234, 88, 29),
                (value, 0, L::listen_port.text(), 14, 274, -110, 22),
                (port_entry, HOST_PORT, &port, -100, 270, 86, 29),
                (small, 0, L::local_code.text(), 14, 306, -14, 20),
                (readonly, HOST_CODE, "", 14, 330, -83, 29),
                (Button, HOST_SHOW_CODE, L::show.text(), -75, 330, 61, 29),
                (Button, COPY_CODE, L::copy_code.text(), 14, 365, 118, 29),
                (Button, NEW_CODE, L::regenerate.text(), 140, 365, -14, 29),
                (Button, HOST_QR_CODE, L::qr.text(), 14, 400, -14, 29),
                (multiline, CODE_SAFETY, L::protect_code.text(), 14, 436, -14, 38),
                (multiline, SHARING_TAILNET, "", 14, 436, -14, 38),
            ],
        )?;
        add(
            Area::Right(Sharing),
            &[
                (section, 0, L::permissions.text(), 38, 237, -14, 24),
                (small, 0, L::shared_screen.text(), 14, 270, -14, 20),
                (Combo, SHARING_DISPLAY, "", 14, 294, -14, 240),
                (Check, ALLOW_CONTROL, L::allow_control.text(), 14, 325, -14, 27),
                (multiline, 0, L::allow_control_help.text(), 15, 354, -14, 34),
            ],
        )?;
        add(
            Area::AccountSharing,
            &[(Check, ACCOUNT_DIRECT, L::direct_account.text(), 14, 389, -14, 24), (Check, ACCOUNT_CONFIRM_DIRECT, L::direct_confirm.text(), 14, 415, -14, 24)],
        )?;
        add(
            Area::Right(Sharing),
            &[(Button, AUTHORIZED_DEVICES, L::authorized.text(), 14, 445, 118, 29), (Button, HOST_SESSION_TOOLS, L::session_tools.text(), 140, 445, -14, 29)],
        )?;
        add(
            Area::Page(IdSharing),
            &[
                (title, 0, "设备 ID 与验证码", 0, 88, 0, 36),
                (label, 0, "本机设备 ID", 14, 146, -312, 20),
                (code_label, ID_HOST_NID, "", 14, 166, -312, 24),
                (Button, ID_COPY_NID, "复制 ID", -304, 152, 86, 30),
                (Button, ID_MANAGE_LISTS, "来访与名单", -212, 152, 105, 30),
                (Button, ID_POLICY_INFO, "查看策略", -101, 152, 87, 30),
                (label, 0, "临时验证码", 14, 206, -224, 20),
                (code_label, ID_HOST_CODE, "", 14, 226, -224, 24),
                (Button, ID_TOGGLE_CODE, L::show.text(), -216, 212, 64, 30),
                (Button, ID_COPY_CODE, "复制", -146, 212, 63, 30),
                (Button, ID_REFRESH, "刷新", -77, 212, 63, 30),
                (small, ID_HOST_STATUS, "", 14, 259, -14, 21),
            ],
        )?;
        add(
            Area::Left(IdSharing),
            &[
                (label, 0, "谁可以连接本机", 14, 304, -14, 20),
                (Combo, ID_PERMISSION, "", 14, 327, -14, 150),
                (label, 0, "验证方式", 14, 359, -14, 20),
                (Kind::PolicyCombo, ID_VERIFY, "", 14, 380, -14, 122),
                (small, ID_FIXED_STATUS, "固定密码未设置", 14, 413, -14, 20),
                (code_entry, ID_FIXED, "", 14, 435, -186, 28),
                (Button, ID_SET_FIXED, L::settings.text(), -178, 435, 79, 28),
                (Button, ID_CLEAR_FIXED, "清除", -93, 435, 79, 28),
            ],
        )?;
        add(
            Area::Right(IdSharing),
            &[
                (label, 0, "临时验证码形态", 14, 304, -14, 20),
                (Kind::PolicyCombo, ID_STYLE, "", 14, 327, -14, 122),
                (label, 0, "临时验证码更新", 14, 359, -14, 20),
                (Kind::PolicyCombo, ID_ROTATE, "", 14, 380, -14, 150),
                (Check, ID_LOCK_AFTER, "非同账号会话结束后自动锁屏", 14, 434, -14, 28),
            ],
        )?;
        add(
            Area::Page(IdSecurity),
            &[
                (title, 0, "来访与名单", 0, 88, -112, 36),
                (Button, ID_LIST_BACK, "返回设置", -103, 92, 99, 27),
                (value, 0, "生效模式", 14, 142, -200, 24),
                (Combo, ID_LIST_MODE, "", -190, 139, -14, 135),
                (Combo, ID_ROSTER_GROUP, "", 14, 177, 162, 125),
                (Button, ID_LIST_REFRESH, "刷新", -93, 174, 79, 26),
                (Kind::RosterList, ID_ROSTER, "", 14, 209, -14, 119),
                (small, ID_ROSTER_HINT, "", 14, 333, -14, 18),
                (code_entry, ID_LIST_PRINCIPAL, "", 14, 354, 224, 25),
                (code_entry, ID_LIST_LABEL, "", 247, 354, -14, 25),
                (Button, ID_LIST_ADD, "添加条目", 14, 388, 120, 28),
                (Button, ID_LIST_REMOVE, "删除条目", 144, 388, 96, 28),
                (Button, ID_VISIT_BLOCK, "加入黑名单", 250, 388, 105, 28),
                (Button, ID_VISIT_REPORT, "举报…", 365, 388, 84, 28),
                (small, ID_LIST_STATUS, "", 14, 428, -14, 22),
            ],
        )?;
        add(Area::Page(HostQuality), &[(title, 0, L::host_quality.text(), 0, 88, 0, 36), (subtitle, 0, L::quality_overview.text(), 0, 129, 0, 23)])?;
        add(
            Area::Page(HostQuality),
            &[
                (group, 0, L::shared_screen.text(), 4, 160, -4, 20),
                (value, 0, L::choose_display.text(), 14, 195, -288, 22),
                (Combo, SHARED_DISPLAY, "", -274, 193, -14, 240),
                (group, 0, L::share_limit.text(), 4, 242, -4, 20),
                (value, 0, L::shared_quality.text(), 14, 277, -288, 22),
                (Combo, QUALITY_LIMIT, "", -274, 275, -14, 240),
            ],
        )?;
        add(
            Area::Page(Background),
            &[
                (title, 0, "后台与传输", 0, 88, 0, 36),
                (subtitle, 0, "管理共享期间的剪贴板与文件接收。", 0, 129, 0, 23),
                (group, 0, "剪贴板与文件接收", 4, 160, -4, 20),
                (Check, ALLOW_CLIPBOARD, "允许同步剪贴板文字、图片和文件", 14, 193, -14, 26),
                (Check, LOGIN_START, L::login_start.text(), 14, 252, -172, 26),
                (Button, SHARE_PASSWORD, L::share_pin_setup.text(), -162, 249, 148, 30),
                (small, LOGIN_HINT, "", 14, 282, -14, 23),
            ],
        )?;
        if !managed_install {
            add(
                Area::Page(Background),
                &[(Button, MACHINE_UNATTENDED, L::boot_access.text(), 14, 336, 172, 32), (multiline, UNATTENDED_HINT, "", 198, 331, -14, 52)],
            )?;
        }
        add(
            Area::NetworkTabs,
            &[
                (Button, TAB_TAILSCALE, "Tailscale", 0, 40, 101, 33),
                (Button, TAB_ACCOUNT_LINES, "账号线路", 105, 40, 105, 33),
                (Button, OPEN_SYNCED_RELAY, L::account_relay.text(), 214, 40, 120, 33),
            ],
        )?;
        add(
            Area::Page(AccountLines),
            &[
                (title, 0, "账号线路", 0, 87, 112, 36),
                (Combo, LINE_PUBLIC_MODE, "", 118, 94, -150, 220),
                (Button, LINE_WEB, "管理个人线路", -137, 93, 130, 32),
                (Label(FontRole::Small, Surface::Canvas, TextTone::Muted), LINE_PAGE_STATUS, "", 4, 457, -150, 23),
                (Button, LINE_PREV, "上一页", -140, 454, 66, 26),
                (Button, LINE_NEXT, "下一页", -68, 454, 66, 26),
            ],
        )?;
        for row in 0..LINE_ROWS {
            let y = 135 + row as i32 * 107;
            let id = |field| account_lines::control(row, field);
            add(
                Area::AccountLine(row),
                &[
                    (section, id(Field::Name), "", 14, y + 7, -195, 24),
                    (small, id(Field::Status), "", 14, y + 34, -195, 20),
                    (multiline, id(Field::Detail), "", 14, y + 54, -195, 47),
                    (Check, id(Field::Toggle), "本机启用", -184, y + 7, 170, 27),
                    (Button, id(Field::Copy), "复制地址", -184, y + 40, 82, 27),
                    (Button, id(Field::Login), "网页登录", -96, y + 40, 82, 27),
                    (Button, id(Field::Dismiss), "关闭提醒", -96, y + 71, 82, 27),
                ],
            )?;
        }
        add(
            Area::SettingsTabs,
            &[
                (Button, TAB_KEYBOARD, L::tab_keyboard.text(), 0, 38, 0, 43),
                (Button, TAB_DEFAULTS, L::tab_defaults.text(), 0, 38, 0, 43),
                (Button, TAB_PRIVACY, L::tab_privacy.text(), 0, 38, 0, 43),
                (Button, TAB_UPDATES, L::tab_updates.text(), 0, 38, 0, 43),
            ],
        )?;
        add(
            Area::Page(Tailscale),
            &[
                (title, 0, "Tailscale", 0, 88, -108, 36),
                (Button, OUTBOUND_PROXY, "出站代理…", -105, 92, 105, 30),
                (subtitle, 0, "官方和自建网络可同时在线。QuietDesk 会自动识别对端归属。", 0, 129, 0, 23),
            ],
        )?;
        add(
            Area::Left(Tailscale),
            &[
                (section, 0, "官方 Tailscale", 14, 175, -14, 25),
                (
                    multiline,
                    0,
                    "登录官方 Tailscale 账号。
可与自建网络同时在线。",
                    14,
                    212,
                    -14,
                    42,
                ),
                (multiline, TAILSCALE_STATUS, "未启用", 14, 275, -14, 60),
                (small, 0, "QuietDesk 连接地址", 14, 342, -14, 20),
                (readonly, TAILSCALE_ADDRESS, "", 14, 365, -104, 30),
                (Button, TAILSCALE_COPY, "复制地址", -96, 365, -14, 30),
                (Button, TAILSCALE_LOGIN, "登录官方网络", 14, 418, 119, 31),
                (Button, TAILSCALE_DISABLE, "停用", 135, 418, 53, 31),
                (Button, TAILSCALE_LOGOUT, "退出账号", 190, 418, -14, 31),
            ],
        )?;
        add(
            Area::Right(Tailscale),
            &[
                (section, 0, "自建 Tailscale（Headscale）", 14, 175, -14, 25),
                (small, 0, "控制服务器地址（HTTPS）", 14, 212, -14, 20),
                (entry, HEADSCALE_URL, "", 14, 237, -72, 30),
                (Button, HEADSCALE_SAVE, "保存", -65, 237, -14, 30),
                (multiline, HEADSCALE_STATUS, "未启用", 14, 275, -14, 60),
                (small, 0, "QuietDesk 连接地址", 14, 342, -14, 20),
                (readonly, HEADSCALE_ADDRESS, "", 14, 365, -104, 30),
                (Button, HEADSCALE_COPY, "复制地址", -96, 365, -14, 30),
                (Button, HEADSCALE_LOGIN, "登录自建网络", 14, 418, 119, 31),
                (Button, HEADSCALE_DISABLE, "停用", 135, 418, 53, 31),
                (Button, HEADSCALE_LOGOUT, "退出账号", 190, 418, -14, 31),
            ],
        )?;
        add(Area::Page(Keyboard), &[(title, 0, L::keyboard.text(), 0, 88, 0, 36), (subtitle, 0, L::keyboard_summary.text(), 0, 129, 0, 23)])?;
        add(
            Area::Page(Keyboard),
            &[
                (group, 0, L::keyboard_viewer.text(), 4, 160, -4, 20),
                (value, 0, L::keyboard_to_mac.text(), 14, 195, -288, 22),
                (Combo, PC_MODIFIERS, "", -274, 193, -14, 240),
                (group, 0, L::keyboard_host.text(), 4, 242, -4, 20),
                (value, 0, L::keyboard_to_pc.text(), 14, 277, -288, 22),
                (Combo, MAC_MODIFIERS, "", -274, 275, -14, 240),
            ],
        )?;
        add(
            Area::Page(Defaults),
            &[(title, 0, L::connection_defaults.text(), 0, 88, 0, 36), (subtitle, 0, "管理发起连接时的画质请求和重连方式。", 0, 129, 0, 23)],
        )?;
        add(
            Area::Page(Defaults),
            &[
                (group, 0, L::show.text(), 4, 160, -4, 20),
                (value, 0, "默认画质", 14, 195, -288, 22),
                (Combo, VIEWER_QUALITY, "", -274, 193, -14, 240),
                (group, 0, "传输", 4, 242, -4, 20),
                (Check, AUTO_RECONNECT, "断线后自动重连", 14, 275, -14, 26),
            ],
        )?;
        add(
            Area::Page(Privacy),
            &[
                (title, 0, L::privacy.text(), 0, 88, 0, 36),
                (subtitle, 0, L::privacy_overview.text(), 0, 129, 0, 23),
                (group, 0, L::local_credentials.text(), 4, 160, -4, 20),
                (value, 0, L::pairing_storage.text(), 14, 196, -151, 23),
                (Button, PRIVACY_SHARING, L::open_sharing.text(), -137, 192, 123, 31),
                (Button, APP_LANGUAGE, L::language.text(), 178, 239, 190, 31),
                (Button, BOOT_REPORTS, L::boot_reports.text(), 378, 239, -14, 31),
                (Button, DIAGNOSTIC_EXPORT, L::anonymous_report.text(), 14, 239, 153, 31),
                (group, 0, L::local_incident.text(), 4, 286, -4, 21),
                (value, INCIDENT_STATUS, "", 14, 325, -156, 24),
                (Button, CLEAR_INCIDENT, L::clear_incident.text(), -142, 321, 128, 31),
                (Check, TELEMETRY, L::telemetry.text(), 14, 377, -14, 25),
                (small, TELEMETRY_STATUS, "", 14, 404, -14, 22),
                (Check, CONNECTION_REPORTS, L::connection_reports.text(), 14, 435, -14, 25),
                (small, CONNECTION_REPORTS_STATUS, "", 14, 462, -14, 22),
            ],
        )?;
        add(
            Area::Page(Updates),
            &[
                (title, 0, L::software_updates.text(), 0, 88, 0, 36),
                (subtitle, 0, L::update_overview.text(), 0, 129, 0, 23),
                (section, 0, concat!("QuietDesk ", env!("QUIETDESK_VERSION")), 14, 177, -312, 24),
                (Button, UPDATE_NOTES, L::update_notes.text(), -307, 173, 117, 33),
                (Button, UPDATE_ACTION, if managed_install { L::refresh_status.text() } else { L::update_check.text() }, -182, 173, 168, 33),
                (label, UPDATE_STATUS, update_status, 14, 219, -14, 24),
            ],
        )?;
        if managed_install {
            add(
                Area::Page(Updates),
                &[
                    (section, 0, "受管机器", 14, 269, -14, 24),
                    (label, MACHINE_LOCAL, "", 14, 296, -14, 21),
                    (label, MACHINE_DESKTOP, "", 14, 320, -14, 21),
                    (label, 0, "管理员运行 QuietDeskMachine.exe 登记及证明。", 14, 344, -14, 21),
                    (Button, MACHINE_DISABLE, "停用机器身份…", 14, 371, 130, 28),
                    (Button, MACHINE_RESERVE, "提交本机登记", 154, 371, 128, 28),
                    (Button, MACHINE_DEVICE, "本机设备 UUID…", 292, 371, 147, 28),
                    (label, 0, "机器 UUID", 14, 408, 91, 22),
                    (entry, MACHINE_ID, "", 105, 404, -14, 28),
                    (Button, MACHINE_LOOKUP, "查询", 14, 438, 66, 28),
                    (Button, MACHINE_CONFIRM, "确认绑定…", 90, 438, 98, 28),
                    (Button, MACHINE_REVOKE, "永久撤销…", 198, 438, 98, 28),
                    (Button, MACHINE_UNATTENDED, "开机无人值守…", 306, 438, 133, 28),
                    (label, MACHINE_OWNER, "登录机器所在服务器的所有者账号。", 14, 468, -14, 21),
                ],
            )?;
        } else {
            add(
                Area::Page(Updates),
                &[
                    (group, 0, L::update_policy.text(), 4, 264, -4, 20),
                    (Check, AUTO_CHECK_UPDATES, L::update_auto_check.text(), 14, 297, -14, 26),
                    (Check, AUTO_INSTALL_UPDATES, L::update_auto_install.text(), 14, 342, -14, 26),
                ],
            )?;
        }

        let workspace = Self {
            window,
            monitor_dpi: Cell::new(dpi),
            dpi: Cell::new(dpi),
            theme: RefCell::new(theme),
            page: Cell::new(Connection),
            sharing_page: Cell::new(Sharing),
            settings_page: Cell::new(Keyboard),
            managed_install,
            device_count: Cell::new(0),
            record_count: Cell::new(0),
            draft_available: Cell::new(false),
            options: Cell::new(DetailOptions::Overview),
            all_records: Cell::new(false),
            connection_mode: Cell::new(ConnectionMode::Direct),
            sharing_active: Cell::new(false),
            sharing_requested: Cell::new(false),
            sharing_tailnet: Cell::new(false),
            account_signed_in: Cell::new(false),
            account_destination: Cell::new(false),
            account_lines: Cell::new([Visibility::default(); LINE_ROWS]),
            account_lines_public_mode: Cell::new(false),
            account_lines_paging: Cell::new(false),
            account_rows: RefCell::default(),
            controlled_peer: RefCell::new(None),
            banner_collapsed: Cell::new(false),
            more_tools_open: Cell::new(false),
            file_grants_available: Cell::new(false),
            detail_account_tools_available: Cell::new(false),
            hovered_caption: Cell::new(None),
            custom_chrome: Cell::new(false),
            controls,
        };
        workspace.update_fonts();
        workspace.apply_theme_colors();
        workspace.set_label(BREADCRUMB, Connection.crumb());
        for (id, hint) in [
            (ADDRESS, L::address_hint.text()),
            (SEARCH_DEVICES, "搜索设备名、地址或设备 ID"),
            (ACCOUNT_SERVER, "https://desk.example.com"),
            (ACCOUNT_USERNAME, "用户名或邮箱"),
            (ACCOUNT_PASSWORD, "密码"),
            (ACCOUNT_TOTP, "验证码"),
            (ACCOUNT_LINK, "粘贴 quietdesk://enroll 登录链接"),
            (ACCOUNT_DEVICE_NAME, "选中设备的新名称"),
            (ACCOUNT_CODE, "新设备显示的设备码"),
            (ID_TARGET, "九位设备 ID"),
        ] {
            if let Ok(edit) = unsafe { GetDlgItem(Some(window), id as i32) } {
                unsafe { SendMessageW(edit, EM_SETCUEBANNER, Some(WPARAM(1)), Some(LPARAM(wide(hint).as_ptr() as isize))) };
            }
        }
        workspace.layout();
        Ok(workspace)
    }

    pub(super) fn navigate(&self, id: usize) {
        let page = match id {
            NAV_DEVICES => Page::Devices,
            NAV_SHARING => self.sharing_page.get(),
            NAV_SETTINGS => self.settings_page.get(),
            NAV_NETWORK => Page::Tailscale,
            NAV_ACCOUNT => Page::Account,
            TAB_SHARING => Page::Sharing,
            TAB_HOST_QUALITY => Page::HostQuality,
            TAB_BACKGROUND => Page::Background,
            TAB_ID_SHARING => Page::IdSharing,
            TAB_KEYBOARD => Page::Keyboard,
            TAB_DEFAULTS => Page::Defaults,
            TAB_PRIVACY => Page::Privacy,
            TAB_UPDATES => Page::Updates,
            TAB_TAILSCALE => Page::Tailscale,
            TAB_ACCOUNT_LINES if self.account_signed_in.get() => Page::AccountLines,
            _ => return,
        };
        self.select(page);
    }

    fn set_label(&self, id: usize, label: &str) {
        if let Ok(control) = unsafe { GetDlgItem(Some(self.window), id as i32) } {
            let _ = unsafe { SetWindowTextW(control, PCWSTR(wide(label).as_ptr())) };
        }
    }

    pub(super) fn page(&self) -> Page {
        self.page.get()
    }

    // Use the configured route for saved devices without current presence data.
    pub(super) fn set_detail_route(&self, route: &str) {
        self.set_label(DETAIL_ROUTE, route);
        self.set_label(DETAIL_BADGE, route);
        if self.page.get() == Page::Detail {
            self.layout();
        }
    }

    pub(super) fn detail_options(&self) -> DetailOptions {
        self.options.get()
    }

    pub(super) fn set_detail_options(&self, options: DetailOptions) {
        if self.options.replace(options) != options {
            let focus = unsafe { GetFocus() };
            if self.controls.iter().any(|control| control.window == focus && !control.area.shows(self.page.get(), options))
                && let Ok(control) = unsafe { GetDlgItem(Some(self.window), DETAIL_OPTIONS as i32) }
            {
                let _ = unsafe { SetFocus(Some(control)) };
            }
            self.layout();
            self.refresh_buttons();
        }
    }

    pub(super) fn all_records(&self) -> bool {
        self.all_records.get()
    }

    pub(super) fn set_all_records(&self, all: bool) {
        if self.all_records.replace(all) != all {
            self.refresh_buttons();
        }
    }

    pub(super) fn tailscale_mode(&self) -> bool {
        self.connection_mode.get() == ConnectionMode::Tailnet
    }

    pub(super) fn set_tailscale_mode(&self, tailscale: bool) {
        self.set_connection_mode(if tailscale { ConnectionMode::Tailnet } else { ConnectionMode::Direct });
    }

    pub(super) fn set_synced_relay_mode(&self) {
        self.set_connection_mode(ConnectionMode::SyncedRelay);
    }

    fn set_connection_mode(&self, mode: ConnectionMode) {
        let previous = self.connection_mode.replace(mode);
        if previous == mode {
            return;
        }
        let label = match mode {
            ConnectionMode::Direct => L::address.text(),
            ConnectionMode::Tailnet => L::tailnet_address.text(),
            ConnectionMode::SyncedRelay => L::relay_uuid.text(),
        };
        self.set_label(ENDPOINT_LABEL, label);
        self.update_connection_hint();
        let cue = match mode {
            ConnectionMode::Direct => L::address_hint,
            ConnectionMode::Tailnet => L::tailnet_address,
            ConnectionMode::SyncedRelay => L::relay_uuid,
        };
        if let Ok(field) = unsafe { GetDlgItem(Some(self.window), ADDRESS as i32) } {
            unsafe { SendMessageW(field, EM_SETCUEBANNER, Some(WPARAM(1)), Some(LPARAM(cue.wide().as_ptr() as isize))) };
        }
        self.refresh_buttons();
        if previous == ConnectionMode::SyncedRelay || mode == ConnectionMode::SyncedRelay {
            self.layout();
        }
    }

    pub(super) fn show_sharing_tailnet(&self, shown: bool) {
        if self.sharing_tailnet.replace(shown) != shown {
            self.layout();
            let _ = unsafe { InvalidateRect(Some(self.window), None, false) };
        }
    }

    pub(super) fn show_listener(&self, requested: bool, active: bool) {
        let request_changed = self.sharing_requested.replace(requested) != requested;
        if self.sharing_active.replace(active) != active || request_changed {
            self.refresh_buttons();
            let _ = unsafe { InvalidateRect(Some(self.window), None, false) };
        }
    }

    fn refresh_buttons(&self) {
        for control in self.controls.iter().filter(|control| matches!(control.kind, Kind::Button)) {
            let _ = unsafe { InvalidateRect(Some(control.window), None, false) };
        }
    }

    pub(super) fn refresh_unattended(&self) -> bool {
        use crate::managed::{Ownership, unattended_available, unattended_owner};
        use windows::Win32::UI::Input::KeyboardAndMouse::EnableWindow;
        if self.managed_install {
            return true;
        }
        let (hint, enabled) = if !unattended_available() {
            (L::boot_unavailable, false)
        } else {
            match unattended_owner() {
                Ok(Ownership::Current) => (L::boot_on, true),
                Ok(Ownership::Missing) => (L::boot_off, true),
                Ok(Ownership::Other) => (L::boot_other, false),
                Err(_) => (L::boot_unknown, false),
            }
        };
        self.set_label(UNATTENDED_HINT, hint.text());
        if let Ok(button) = unsafe { GetDlgItem(Some(self.window), MACHINE_UNATTENDED as i32) } {
            let _ = unsafe { EnableWindow(button, enabled) };
        }
        enabled
    }

    pub(super) fn select(&self, page: Page) {
        if page == Page::Background {
            self.refresh_unattended();
        } else if page == Page::Privacy
            && let Ok(button) = unsafe { GetDlgItem(Some(self.window), BOOT_REPORTS as i32) }
        {
            use windows::Win32::UI::Input::KeyboardAndMouse::EnableWindow;
            let _ = unsafe { EnableWindow(button, crate::managed::unattended_enabled()) };
        }
        let closed_modal = self.more_tools_open.replace(false);
        if self.page.replace(page) == page {
            if closed_modal {
                self.layout();
            }
            return;
        }
        let focus = unsafe { GetFocus() };
        let move_focus = self.controls.iter().any(|control| control.window == focus && !control.area.shows(page, self.options.get()));
        if page.is_settings() {
            self.settings_page.set(page);
        } else if page.is_sharing() {
            self.sharing_page.set(page);
        }
        self.set_label(BREADCRUMB, page.crumb());
        self.layout();
        if move_focus {
            let nav = if matches!(
                page,
                Page::Devices | Page::ManageRecords | Page::Detail | Page::Connection | Page::DraftDisplay | Page::DraftTransport | Page::IdConnect
            ) {
                NAV_DEVICES
            } else if page.is_network() {
                NAV_NETWORK
            } else if page == Page::Account {
                NAV_ACCOUNT
            } else if page.is_settings() {
                NAV_SETTINGS
            } else {
                NAV_SHARING
            };
            if let Ok(button) = unsafe { GetDlgItem(Some(self.window), nav as i32) } {
                let _ = unsafe { SetFocus(Some(button)) };
            }
        }
        self.refresh_buttons();
    }

    pub(super) fn show_account(&self, signed_in: bool) {
        if self.account_signed_in.replace(signed_in) != signed_in {
            self.set_label(HOME_ID, if signed_in { L::connect_id.text() } else { L::id_login.text() });
            if !signed_in && matches!(self.sharing_page.get(), Page::IdSharing | Page::IdSecurity) {
                self.sharing_page.set(Page::Sharing);
            }
            if !signed_in && matches!(self.page.get(), Page::IdSharing | Page::IdSecurity) {
                self.select(Page::Sharing);
            } else if !signed_in && self.page.get() == Page::IdConnect {
                self.select(Page::Devices);
            } else if !signed_in && self.page.get() == Page::AccountLines {
                self.select(Page::Tailscale);
            } else {
                self.layout();
            }
        }
    }

    pub(super) fn hide_id_security(&self) {
        if self.sharing_page.get() == Page::IdSecurity {
            self.sharing_page.set(Page::IdSharing);
        }
        if self.page.get() == Page::IdSecurity {
            self.select(Page::IdSharing);
        }
    }

    pub(super) fn show_account_lines(&self, rows: [Visibility; LINE_ROWS]) {
        if self.account_lines.replace(rows) != rows && self.page.get() == Page::AccountLines {
            self.layout();
        }
    }

    pub(super) fn show_account_lines_controls(&self, public_mode: bool, paging: bool) {
        let changed = self.account_lines_public_mode.replace(public_mode) != public_mode || self.account_lines_paging.replace(paging) != paging;
        if changed && self.page.get() == Page::AccountLines {
            self.layout();
        }
    }

    fn update_connection_hint(&self) {
        let hint = match self.connection_mode.get() {
            ConnectionMode::SyncedRelay => L::relay_hint,
            _ if self.account_destination.get() => L::account_hint,
            ConnectionMode::Tailnet => L::builtin_network_hint,
            ConnectionMode::Direct => L::desktop_hint,
        };
        self.set_label(CONNECTION_ROUTE_HINT, hint.text());
    }

    pub(super) fn account_destination(&self, account: bool) {
        if self.account_destination.replace(account) != account {
            self.update_connection_hint();
            self.layout();
        }
    }

    pub(super) fn set_draft_available(&self, available: bool) {
        if self.draft_available.replace(available) != available && self.page.get() == Page::Devices {
            self.layout();
        }
    }

    pub(super) fn show_devices(&self, visible: usize, total: usize, searching: bool) {
        if visible == 0 {
            let (title, hint) = if total == 0 {
                (L::empty_records, L::saved_hint)
            } else if searching {
                (L::empty_filtered_records, L::filtered_hint)
            } else {
                // The local table suppresses rows already in the account list.
                (L::grouped_records, L::grouped_hint)
            };
            self.set_label(EMPTY_DEVICES, title.text());
            self.set_label(EMPTY_TIP, hint.text());
        }
        let previous_total = self.record_count.replace(total);
        if self.device_count.replace(visible) != visible || previous_total != total {
            self.layout();
        }
    }

    /// Rows the account lists draw, in list order; `list` is `ACCOUNT_MINE` or `ACCOUNT_DEVICES`.
    pub(super) fn set_account_rows(&self, list: usize, rows: Vec<DeviceRow>) {
        let index = usize::from(list == ACCOUNT_DEVICES);
        let was_empty = self.account_rows.borrow()[index].is_empty();
        let empty = rows.is_empty();
        self.account_rows.borrow_mut()[index] = rows;
        if was_empty != empty {
            self.layout();
        } else if let Ok(control) = unsafe { GetDlgItem(Some(self.window), list as i32) } {
            let _ = unsafe { InvalidateRect(Some(control), None, false) };
        }
    }

    fn update_fonts(&self) {
        for control in &self.controls {
            let font = self.theme.borrow().font(control.kind.font());
            unsafe { SendMessageW(control.window, WM_SETFONT, Some(WPARAM(font.0 as usize)), Some(LPARAM(1))) };
            if matches!(control.kind, Kind::List | Kind::DeviceList) {
                let height = self.theme.borrow().scale(if matches!(control.kind, Kind::List) { 36 } else { DEVICE_ROW_HEIGHT });
                unsafe { SendMessageW(control.window, LB_SETITEMHEIGHT, Some(WPARAM(0)), Some(LPARAM(height as isize))) };
            }
            if matches!(control.kind, Kind::Combo | Kind::PolicyCombo) {
                let height = self.theme.borrow().scale(23) as isize;
                unsafe {
                    SendMessageW(control.window, CB_SETITEMHEIGHT, Some(WPARAM(0)), Some(LPARAM(height)));
                    SendMessageW(control.window, CB_SETITEMHEIGHT, Some(WPARAM(usize::MAX)), Some(LPARAM(height)));
                }
            }
            if matches!(control.kind, Kind::Edit { .. }) {
                let margin = self.theme.borrow().scale(7) as isize;
                unsafe { SendMessageW(control.window, EM_SETMARGINS, Some(WPARAM(3)), Some(LPARAM(margin | (margin << 16)))) };
            }
        }
    }

    pub(super) fn dpi_changed(&self, dpi: u32, suggested: &RECT) {
        self.monitor_dpi.set(dpi);
        if unsafe { IsZoomed(self.window).as_bool() } {
            unsafe {
                let _ = SetWindowPos(
                    self.window,
                    None,
                    suggested.left,
                    suggested.top,
                    suggested.right - suggested.left,
                    suggested.bottom - suggested.top,
                    SWP_NOACTIVATE | SWP_NOZORDER,
                );
            }
        } else {
            position_window(self.window, *suggested);
        }
        self.layout();
    }

    pub(super) fn fit_work_area(&self) {
        let mut rect = RECT::default();
        unsafe {
            if IsZoomed(self.window).as_bool() || IsIconic(self.window).as_bool() || GetWindowRect(self.window, &mut rect).is_err() {
                return;
            }
        }
        if let Some(area) = work_area(&rect)
            && (rect.right - rect.left > area.right - area.left
                || rect.bottom - rect.top > area.bottom - area.top
                || rect.right <= area.left
                || rect.left >= area.right
                || rect.top < area.top
                || rect.top >= area.bottom)
        {
            position_window(self.window, rect);
        }
    }

    pub(super) fn min_size(&self, info: &mut MINMAXINFO) {
        let (mut x, mut y) = outer_size(self.window, self.monitor_dpi.get(), MINIMUM_CLIENT.0, MINIMUM_CLIENT.1);
        let mut rect = RECT::default();
        if unsafe { GetWindowRect(self.window, &mut rect) }.is_ok()
            && let Some(area) = work_area(&rect)
        {
            x = x.min(area.right - area.left);
            y = y.min(area.bottom - area.top);
        }
        info.ptMinTrackSize = POINT { x, y };
    }

    fn client_rect(&self) -> RECT {
        let mut rect = RECT::default();
        let _ = unsafe { GetClientRect(self.window, &mut rect) };
        rect
    }

    fn sidebar_width(theme: &Theme, client_width: i32) -> i32 {
        let spare = (client_width - theme.scale(MINIMUM_CLIENT.0)).max(0);
        theme.scale(SIDEBAR_WIDTH) + (spare / 5).min(theme.scale(48))
    }

    fn page_geometry(theme: &Theme, client_width: i32) -> (i32, i32) {
        let left = Self::sidebar_width(theme, client_width) + theme.scale(PAGE_MARGIN);
        let available = (client_width - left - theme.scale(PAGE_MARGIN)).max(0);
        let width = available.min(theme.scale(1040));
        (left + (available - width) / 2, width)
    }

    fn columns(theme: &Theme, width: i32, page: Page) -> (i32, i32) {
        let gap = theme.scale(COLUMN_GAP);
        let left = match page {
            Page::Connection => HomeGrid::form_width(width - gap),
            _ => (width - gap) / 2,
        }
        .max(0);
        (left, (width - left - gap).max(0))
    }

    fn area_geometry(area: Area, theme: &Theme, client_width: i32) -> (i32, i32) {
        let (left, width) = Self::page_geometry(theme, client_width);
        match area {
            Area::Sidebar => (0, Self::sidebar_width(theme, client_width)),
            Area::SettingsTabs => {
                let strip = width.min(theme.scale(400));
                (left + (width - strip) / 2, strip)
            }
            Area::Left(page) => (left, Self::columns(theme, width, page).0),
            Area::AccountSharing => Self::area_geometry(Area::Right(Page::Sharing), theme, client_width),
            Area::Right(page) => {
                let (first, second) = Self::columns(theme, width, page);
                (left + first + theme.scale(COLUMN_GAP), second)
            }
            _ => (left, width),
        }
    }

    fn in_dips(&self, pixels: i32) -> i32 {
        let dpi = i64::from(self.dpi.get().max(1));
        ((i64::from(pixels) * 96 + dpi / 2) / dpi) as i32
    }

    fn banner_shift_dips(&self) -> i32 {
        if self.controlled_peer.borrow().is_some() { if self.banner_collapsed.get() { 24 } else { 38 } } else { 0 }
    }

    fn content_shift_dips(&self, client_bottom_px: i32) -> i32 {
        let shift = self.banner_shift_dips();
        if shift == 0 {
            return 0;
        }
        let page = self.page.get();
        if matches!(page, Page::Devices | Page::ManageRecords | Page::Detail | Page::Account | Page::IdConnect | Page::DraftDisplay | Page::DraftTransport) {
            return shift;
        }
        let extra = if page.is_sharing() || page.is_settings() || page.is_network() { 8 } else { 0 };
        let available_spare = (self.in_dips(client_bottom_px) - MINIMUM_CLIENT.1).max(0);
        (shift + extra).min(available_spare)
    }

    fn preview_rect(&self, theme: &Theme, client: RECT) -> Option<(usize, RECT)> {
        let (left, width) = Self::page_geometry(theme, client.right);
        let banner_shift = self.banner_shift_dips();
        let (id, top, bottom) = match self.page.get() {
            Page::Detail => {
                let top_dips = if self.controlled_peer.borrow().is_some() { if self.banner_collapsed.get() { 86 } else { 104 } } else { 68 };
                let avail_h = (self.in_dips(client.bottom) - (top_dips - 68)).max(MINIMUM_CLIENT.1);
                let height = HomeGrid::device_height(self.in_dips(width), avail_h);
                (DETAIL_CONNECT, theme.scale(top_dips), theme.scale(top_dips + height))
            }
            Page::Connection => {
                let cshift = self.content_shift_dips(client.bottom);
                let grid = self.home_grid(client.bottom);
                if grid.banner == 0 {
                    return None;
                }
                (HOME_ID, theme.scale(grid.y(106) + 3 + cshift), theme.scale(grid.y(118) - 12 + cshift))
            }
            Page::Devices if self.record_count.get() == 0 && !self.account_signed_in.get() => {
                let top = theme.scale(175 + banner_shift);
                let height = (client.bottom - theme.scale(151) - top).min(width * 2 / 5).max(theme.scale(56));
                (NEW_CONNECTION_PAGE, top, top + height)
            }
            _ => return None,
        };
        Some((id, RECT { left, top, right: left + width, bottom }))
    }

    // Clip only the actual native button. Clicking the rest of the picture
    // must never start a connection. The system owns a successfully set region.
    fn shape_action(window: HWND, rounded: bool, width: i32, height: i32) {
        let mut bounds = RECT::default();
        let has_region = unsafe { GetWindowRgnBox(window, &mut bounds) } == COMPLEXREGION;
        if !rounded {
            if has_region {
                unsafe { SetWindowRgn(window, None, true) };
            }
        } else if !has_region || bounds.right != width || bounds.bottom != height {
            let region = unsafe { CreateRoundRectRgn(0, 0, width + 1, height + 1, height, height) };
            if !region.is_invalid() && unsafe { SetWindowRgn(window, Some(region), true) } == 0 {
                let _ = unsafe { DeleteObject(region.into()) };
            }
        }
    }

    // The account list can leave only 98 DIPs between the filter and
    // footer. Text takes priority over the illustration in that case.
    fn empty_records(&self, theme: &Theme, client: RECT) -> (RECT, i32, bool) {
        let shift = if self.account_signed_in.get() && self.page.get() == Page::Devices { ACCOUNT_DEVICES_SHIFT } else { 0 };
        let banner_shift = self.banner_shift_dips();
        let (left, width) = Self::page_geometry(theme, client.right);
        let top = theme.scale(175 + shift + banner_shift);
        if let Some((NEW_CONNECTION_PAGE, preview)) = self.preview_rect(theme, client) {
            let area = RECT { left, right: left + width, top, bottom: preview.bottom + theme.scale(82) };
            return (area, preview.bottom + theme.scale(12), false);
        }
        let bottom = client.bottom - theme.scale(69);
        let illustrated = bottom - top >= theme.scale(154);
        let title = (top + bottom) / 2 + theme.scale(if illustrated { 9 } else { -26 });
        (RECT { left, right: left + width, top, bottom }, title, illustrated)
    }

    fn home_grid(&self, height: i32) -> HomeGrid {
        let cshift = self.content_shift_dips(height);
        let height = (self.in_dips(height) - cshift).max(MINIMUM_CLIENT.1);
        if self.page.get() == Page::Connection { HomeGrid::connection(height) } else { HomeGrid::new(height) }
    }

    fn connection_tool_slots(&self, theme: &Theme, extent: i32) -> [(i32, i32); 4] {
        let ids = [LAN_DISCOVER, LAN_WAKE, MANUAL_RELAY, SYSTEM_CLIENT];
        let pad = theme.scale(22);
        let dc = unsafe { GetDC(Some(self.window)) };
        let minimums = unsafe {
            let saved = windows::Win32::Graphics::Gdi::SaveDC(dc);
            windows::Win32::Graphics::Gdi::SelectObject(dc, theme.font(FontRole::Emphasis).into());
            let widths = ids.map(|id| {
                let Some(hwnd) = GetDlgItem(Some(self.window), id as i32).ok() else {
                    return theme.scale(110);
                };
                let mut label = [0u16; 128];
                let len = GetWindowTextW(hwnd, &mut label) as usize;
                let mut size = SIZE::default();
                let _ = windows::Win32::Graphics::Gdi::GetTextExtentPoint32W(dc, &label[..len], &mut size);
                size.cx + pad
            });
            let _ = windows::Win32::Graphics::Gdi::RestoreDC(dc, saved);
            ReleaseDC(Some(self.window), dc);
            widths
        };
        HomeGrid::proportional_slots(extent, theme.scale(8), theme.scale(6), minimums)
    }

    pub(super) fn layout(&self) {
        let client = self.client_rect();
        if client.right <= 0 || client.bottom <= 0 {
            return;
        }
        let banner_shift = self.banner_shift_dips();
        let min_h = if banner_shift > 0 { MINIMUM_CLIENT.1 + banner_shift + 8 } else { MINIMUM_CLIENT.1 };
        let dpi = workspace_dpi_for_minimum(self.monitor_dpi.get(), client.right, client.bottom, min_h);
        if self.dpi.replace(dpi) != dpi {
            let old = self.theme.replace(Theme::new(dpi));
            self.update_fonts();
            drop(old);
        }
        let page = self.page.get();
        let content_shift = self.content_shift_dips(client.bottom);
        let grid = self.home_grid(client.bottom);
        let preview = self.preview_rect(&self.theme.borrow(), client);
        let conn_tool_slots = if page == Page::Connection {
            let theme = self.theme.borrow();
            let (_, extent) = Self::area_geometry(Area::Page(Page::Connection), &theme, client.right);
            self.connection_tool_slots(&theme, extent)
        } else {
            [(0, 0); 4]
        };
        let badge_width = if page == Page::Detail {
            let badge = unsafe { GetDlgItem(Some(self.window), DETAIL_BADGE as i32) }.unwrap_or_default();
            let mut label = [0; 64];
            let len = unsafe { GetWindowTextW(badge, &mut label) } as usize;
            let theme = self.theme.borrow();
            let dc = unsafe { GetDC(Some(self.window)) };
            let width = theme.tag_width(dc, &mut label[..len]).clamp(theme.scale(64), theme.scale(128));
            unsafe { ReleaseDC(Some(self.window), dc) };
            width
        } else {
            0
        };
        let relay = self.connection_mode.get() == ConnectionMode::SyncedRelay;
        let account = self.account_destination.get() && !relay;
        for control in &self.controls {
            let signed_in = self.account_signed_in.get();
            let visible = control.area.shows(page, self.options.get())
                && match control.area {
                    Area::AccountIn | Area::AccountDevices | Area::AccountSharing => signed_in,
                    Area::AccountLine(row) => signed_in && self.account_lines.get()[row].shows(control.id),
                    Area::AccountOut => !signed_in,
                    _ => true,
                }
                && match control.id {
                    BREADCRUMB | ABOUT | NEW_CONNECTION | NAV_SETTINGS | SHARING_SUMMARY => false,
                    DETAIL_CONNECT if page == Page::Detail && self.more_tools_open.get() => false,
                    DETAIL_BADGE | DETAIL_HEADING | DETAIL_ENDPOINT | DETAIL_MENU | DETAIL_EDIT | DETAIL_OPTIONS | DETAIL_READY
                        if page == Page::Detail && self.options.get() == DetailOptions::Overview =>
                    {
                        false
                    }
                    _ if matches!(control.area, Area::Overview) && page == Page::Detail && self.options.get() == DetailOptions::Overview => false,
                    PORT | ACCOUNT_PORT_LABEL => !account && !relay,
                    CODE | ACCOUNT_PAIRING_LABEL => !account,
                    SHARING_TAILNET => self.sharing_tailnet.get(),
                    CODE_SAFETY => !self.sharing_tailnet.get(),
                    RECENT => self.record_count.get() != 0,
                    DEVICE_TABLE | OPEN_DEVICE => self.device_count.get() != 0,
                    EMPTY_RECENT => self.record_count.get() == 0,
                    EMPTY_DEVICES | EMPTY_TIP => self.device_count.get() == 0,
                    ACCOUNT_MINE => !self.account_rows.borrow()[0].is_empty(),
                    ACCOUNT_MINE_EMPTY => self.account_rows.borrow()[0].is_empty(),
                    ACCOUNT_DEVICES => !self.account_rows.borrow()[1].is_empty(),
                    ACCOUNT_DEVICES_EMPTY => self.account_rows.borrow()[1].is_empty(),
                    CONTINUE_CONNECTION => self.draft_available.get(),
                    TAB_ID_SHARING | TAB_ACCOUNT_LINES | SYNCED_RELAY_MODE | OPEN_SYNCED_RELAY => signed_in,
                    LINE_PUBLIC_MODE => signed_in && self.account_lines_public_mode.get(),
                    LINE_PREV | LINE_NEXT => signed_in && self.account_lines_paging.get(),
                    ID_OPEN_REASON => !signed_in,
                    _ => true,
                };
            if !visible {
                if control.id == DETAIL_BADGE && page == Page::Detail {
                    let h = self.theme.borrow().scale(control.bounds.3);
                    let _ = unsafe { SetWindowPos(control.window, None, 0, 0, badge_width, h, SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOCOPYBITS) };
                }
                control.frame.set(None);
                let _ = unsafe { ShowWindow(control.window, SW_HIDE) };
                continue;
            }
            let action = preview.filter(|(id, _)| *id == control.id);
            let (x, y, width, height) = {
                let theme = self.theme.borrow();
                let (left, extent) = Self::area_geometry(control.area, &theme, client.right);
                let (x, mut y, width, height) = control.bounds;
                if matches!(control.area, Area::Page(Page::Connection) | Area::Left(Page::Connection) | Area::Right(Page::Connection)) {
                    y = grid.y(if control.id == CONNECTION_ROUTE_HINT && account { 268 } else { y });
                }
                if matches!(control.area, Area::Page(Page::Sharing) | Area::Left(Page::Sharing) | Area::Right(Page::Sharing) | Area::AccountSharing) {
                    // Signed-out users have two fewer access rows. Distribute
                    // that space between the display, permissions and actions.
                    let spacing = if !signed_in && matches!(control.area, Area::Right(Page::Sharing)) {
                        match y {
                            270..=294 => 12,
                            325..=354 => 36,
                            _ => 0,
                        }
                    } else {
                        0
                    };
                    y = grid.sharing(y) + spacing;
                }
                if signed_in && page == Page::Devices && y >= 128 && matches!(control.area, Area::Page(Page::Devices) | Area::DeviceList) {
                    y += ACCOUNT_DEVICES_SHIFT;
                }
                if content_shift > 0
                    && y >= 0
                    && !matches!(control.area, Area::Sidebar | Area::Header | Area::Overview | Area::Options)
                    && !DETAIL_TOOLS.contains(&control.id)
                {
                    y += content_shift;
                }
                // Round shared edges once. At fractional scale a separately
                // rounded origin and length can overlap the next control.
                let (anchor_x, anchor_y) = (x, y);
                let x = if x < 0 { extent + theme.scale(x) } else { theme.scale(x) };
                let y = if matches!(control.id, EMPTY_DEVICES | EMPTY_TIP) {
                    let (_, title, _) = self.empty_records(&theme, client);
                    title + if control.id == EMPTY_TIP { theme.scale(30) } else { 0 }
                } else if matches!(control.area, Area::Overview | Area::Options) || DETAIL_TOOLS.contains(&control.id) {
                    preview.map_or(0, |(_, rect)| rect.bottom) + theme.scale(y)
                } else if y < 0 {
                    client.bottom + theme.scale(y)
                } else {
                    theme.scale(y)
                };
                let width = if matches!(control.id, ADDRESS | ENDPOINT_LABEL) && (relay || account) {
                    extent - x - theme.scale(16)
                } else if width <= 0 {
                    extent + theme.scale(width) - x
                } else {
                    theme.scale(anchor_x + width) - theme.scale(anchor_x)
                };
                let (x, width) = if control.id == DETAIL_BADGE {
                    (x, badge_width)
                } else if control.id == DETAIL_HEADING {
                    let offset = badge_width + theme.scale(11);
                    (x + offset, width - offset)
                } else if let Some(index) = [DIRECT_MODE, TAILNET_MODE, SYNCED_RELAY_MODE].iter().position(|&id| id == control.id) {
                    HomeGrid::slot(extent, theme.scale(16), theme.scale(6), index as i32, if signed_in { 3 } else { 2 })
                } else if let Some(index) = DETAIL_TOOLS.iter().position(|&id| id == control.id) {
                    HomeGrid::slot(extent, theme.scale(6), theme.scale(8), index as i32, DETAIL_TOOLS.len() as i32)
                } else if let Some(index) = SETTINGS_TABS.iter().position(|&id| id == control.id) {
                    HomeGrid::slot(extent, 0, theme.scale(4), index as i32, SETTINGS_TABS.len() as i32)
                } else if let Some(index) = [COPY_CODE, NEW_CODE, AUTHORIZED_DEVICES, HOST_SESSION_TOOLS].iter().position(|&id| id == control.id) {
                    HomeGrid::slot(extent, theme.scale(14), theme.scale(8), (index % 2) as i32, 2)
                } else if let Some(index) = [LAN_DISCOVER, LAN_WAKE, MANUAL_RELAY, SYSTEM_CLIENT].iter().position(|&id| id == control.id) {
                    conn_tool_slots[index]
                } else {
                    (x, width)
                };
                let height = if height <= 0 {
                    client.bottom + theme.scale(height) - y
                } else if control.id == ACCOUNT_MINE {
                    2 * theme.scale(DEVICE_ROW_HEIGHT)
                } else {
                    theme.scale(anchor_y + height) - theme.scale(anchor_y)
                };
                let (x, y, width, height) = if let Some((id, cover)) = action {
                    let width = theme.scale(if id == HOME_ID { 212 } else { 164 });
                    ((cover.left + cover.right - width) / 2, cover.bottom - theme.scale(56), width, theme.scale(40))
                } else {
                    (left + x, y, width.max(0), height.max(0))
                };
                let inset = match control.kind {
                    Kind::Edit { .. } => Some((theme.scale(9), ((height - theme.scale(20)) / 2).max(theme.scale(2)))),
                    Kind::RosterList | Kind::Table => Some((theme.scale(4), theme.scale(4))),
                    _ => None,
                };
                control.frame.set(inset.map(|_| RECT { left: x, top: y, right: x + width, bottom: y + height }));
                let (dx, dy) = inset.unwrap_or_default();
                (x + dx, y + dy, (width - 2 * dx).max(0), (height - 2 * dy).max(0))
            };
            let hidden = unsafe { GetWindowLongPtrW(control.window, GWL_STYLE) } as u32 & WS_VISIBLE.0 == 0;
            unsafe {
                let _ = SetWindowPos(control.window, None, x, y, width, height, SWP_NOACTIVATE | SWP_NOZORDER | SWP_NOCOPYBITS | SWP_SHOWWINDOW);
            }
            if matches!(control.id, DETAIL_CONNECT | NEW_CONNECTION_PAGE | HOME_ID) {
                Self::shape_action(control.window, action.is_some(), width, height);
            }
            if hidden && matches!(control.kind, Kind::DeviceList) {
                // A list filled while hidden has no height yet, so bring its selection (or first row) back to the top.
                let selected = unsafe { SendMessageW(control.window, LB_GETCURSEL, None, None) }.0.max(0) as usize;
                unsafe { SendMessageW(control.window, LB_SETTOPINDEX, Some(WPARAM(selected)), None) };
            }
            if matches!(control.kind, Kind::Table) {
                device_table::resize(control.window, width, self.dpi.get());
            }
        }
        let _ = unsafe { RedrawWindow(Some(self.window), None, None, RDW_INVALIDATE | RDW_ALLCHILDREN) };
    }

    pub(super) fn refresh_palette(&self) {
        self.theme.borrow_mut().refresh_palette();
        self.apply_theme_colors();
        unsafe {
            let _ = RedrawWindow(Some(self.window), None, None, RDW_INVALIDATE | RDW_ALLCHILDREN);
        }
    }

    fn apply_theme_colors(&self) {
        let theme = self.theme.borrow();
        theme.apply_window_frame(self.window);
        if let Some(table) = self.controls.iter().find(|control| control.id == DEVICE_TABLE) {
            device_table::apply_colors(table.window, theme.surface_color(Surface::Card), theme.color(TextTone::Ink));
        }
    }

    pub(super) fn enable_custom_chrome(&self, enabled: bool) {
        self.custom_chrome.set(enabled);
    }

    pub(super) fn set_controlled_peer(&self, peer: Option<String>) {
        let changed = *self.controlled_peer.borrow() != peer;
        *self.controlled_peer.borrow_mut() = peer;
        if changed {
            self.layout();
        }
    }

    pub(super) fn set_more_tools_open(&self, open: bool) {
        let changed = self.more_tools_open.get() != open;
        self.more_tools_open.set(open);
        if changed {
            self.layout();
        }
    }

    pub(super) fn is_more_tools_open(&self) -> bool {
        self.more_tools_open.get()
    }

    pub(super) fn set_file_grants_available(&self, available: bool) {
        if self.file_grants_available.replace(available) != available {
            let _ = unsafe { InvalidateRect(Some(self.window), None, false) };
        }
    }

    pub(super) fn set_detail_account_tools_available(&self, available: bool) {
        if self.detail_account_tools_available.replace(available) != available {
            let _ = unsafe { InvalidateRect(Some(self.window), None, false) };
        }
    }

    pub(super) fn top_files_available(&self) -> bool {
        self.account_signed_in.get() || self.file_grants_available.get()
    }

    pub(super) fn detail_quick_slot_enabled(&self, slot: usize) -> bool {
        match slot {
            0 => self.detail_account_tools_available.get() || self.file_grants_available.get(),
            1 => true,
            2 => false,
            3 => self.detail_account_tools_available.get(),
            4 => true,
            _ => false,
        }
    }

    pub(super) fn toggle_banner_collapsed(&self) {
        self.banner_collapsed.set(!self.banner_collapsed.get());
        self.layout();
    }

    pub(super) fn set_hovered_caption(&self, hovered: Option<CaptionButton>) {
        if self.hovered_caption.replace(hovered) != hovered {
            let client = self.client_rect();
            let header = RECT { left: 0, top: 0, right: client.right, bottom: self.theme.borrow().scale(44) };
            let _ = unsafe { InvalidateRect(Some(self.window), Some(&header), false) };
        }
    }

    pub(super) fn titlebar_height(&self) -> i32 {
        self.theme.borrow().scale(46)
    }

    pub(super) fn interactive_titlebar_rects(&self) -> Vec<RECT> {
        let client = self.client_rect();
        let theme = self.theme.borrow();
        let mut rects = Vec::new();
        if self.custom_chrome.get() {
            rects.extend_from_slice(&caption_button_rects(&client, &theme, true));
        }
        rects.extend_from_slice(&self.topbar_icon_rects(&theme, client));
        if let Some(more) = self.topbar_more_rect(&theme, client) {
            rects.push(more);
        }
        rects
    }

    fn topbar_title(&self) -> String {
        if self.page.get() == Page::Detail {
            let text = self.control_text(DETAIL_HEADING);
            if !text.is_empty() {
                return text;
            }
        }
        self.page.get().crumb().to_string()
    }

    fn control_text(&self, id: usize) -> String {
        let Some(hwnd) = unsafe { GetDlgItem(Some(self.window), id as i32) }.ok() else {
            return String::new();
        };
        let mut buf = [0u16; 128];
        let len = unsafe { GetWindowTextW(hwnd, &mut buf) } as usize;
        String::from_utf16_lossy(&buf[..len])
    }

    fn topbar_more_rect(&self, theme: &Theme, client: RECT) -> Option<RECT> {
        if self.page.get() != Page::Detail {
            return None;
        }
        let sidebar = Self::sidebar_width(theme, client.right);
        let title = self.topbar_title();
        let pill_right = sidebar + theme.scale(84);
        let max_right = self.topbar_icon_rects(theme, client)[0].left - theme.scale(8);
        let btn_w = theme.scale(28);
        let title_w = (title.chars().count() as i32 * theme.scale(9)).clamp(theme.scale(48), theme.scale(180));
        let left = (pill_right + theme.scale(14) + title_w).min((max_right - btn_w).max(pill_right + theme.scale(8)));
        Some(RECT { left, top: theme.scale(9), right: left + btn_w, bottom: theme.scale(37) })
    }

    pub(super) fn detail_menu_screen_anchor(&self) -> Option<POINT> {
        if let Ok(button) = unsafe { GetDlgItem(Some(self.window), DETAIL_MENU as i32) }
            && unsafe { IsWindowVisible(button).as_bool() }
        {
            let mut rect = RECT::default();
            if unsafe { GetWindowRect(button, &mut rect) }.is_ok() && rect.right > rect.left && rect.bottom > rect.top {
                return Some(POINT { x: rect.left, y: rect.bottom });
            }
        }
        let more = self.topbar_more_rect(&self.theme.borrow(), self.client_rect())?;
        let mut pt = POINT { x: more.left, y: more.bottom };
        unsafe { MapWindowPoints(Some(self.window), None, std::slice::from_mut(&mut pt)) };
        Some(pt)
    }

    fn topbar_icon_rects(&self, theme: &Theme, client: RECT) -> [RECT; 4] {
        let cap_w = if self.custom_chrome.get() { theme.scale(126) } else { theme.scale(16) };
        let btn_w = theme.scale(32);
        let btn_h = theme.scale(28);
        let gap = theme.scale(4);
        let top = theme.scale(9);
        let right_edge = client.right - cap_w - theme.scale(8);
        let mut out = [RECT::default(); 4];
        for (i, slot) in out.iter_mut().enumerate() {
            let r = right_edge - (3 - i) as i32 * (btn_w + gap);
            *slot = RECT { left: r - btn_w, top, right: r, bottom: top + btn_h };
        }
        out
    }

    fn banner_rect(&self, theme: &Theme, client: RECT) -> Option<RECT> {
        if self.controlled_peer.borrow().is_none() {
            return None;
        }
        let sidebar = Self::sidebar_width(theme, client.right);
        let top = theme.scale(46);
        let h = if self.banner_collapsed.get() { theme.scale(24) } else { theme.scale(38) };
        Some(RECT { left: sidebar, top, right: client.right, bottom: top + h })
    }

    fn more_tools_modal_rect(&self, theme: &Theme, client: RECT) -> RECT {
        let w = theme.scale(460).min(client.right - theme.scale(48));
        let h = theme.scale(370).min(client.bottom - theme.scale(48));
        let left = (client.right - w) / 2;
        let top = (client.bottom - h) / 2;
        RECT { left, top, right: left + w, bottom: top + h }
    }

    pub(super) fn hit_test_chrome(&self, point: POINT) -> Option<MainChromeAction> {
        let client = self.client_rect();
        let theme = self.theme.borrow();
        if self.more_tools_open.get() {
            let modal = self.more_tools_modal_rect(&theme, client);
            if !contains(&modal, point) {
                return Some(MainChromeAction::CloseMoreTools);
            }
            let close_btn = RECT {
                left: modal.right - theme.scale(84),
                top: modal.bottom - theme.scale(42),
                right: modal.right - theme.scale(16),
                bottom: modal.bottom - theme.scale(14),
            };
            if contains(&close_btn, point) {
                return Some(MainChromeAction::CloseMoreTools);
            }
            let pad = theme.scale(18);
            let gap = theme.scale(10);
            let col_w = (modal.right - modal.left - 2 * pad - gap) / 2;
            let row_h = theme.scale(54);
            let start_y = modal.top + theme.scale(66);
            for (i, &enabled) in MORE_TOOLS_ENABLED.iter().enumerate() {
                let col = (i % 2) as i32;
                let row = (i / 2) as i32;
                let r = RECT {
                    left: modal.left + pad + col * (col_w + gap),
                    top: start_y + row * (row_h + gap),
                    right: modal.left + pad + col * (col_w + gap) + col_w,
                    bottom: start_y + row * (row_h + gap) + row_h,
                };
                if contains(&r, point) {
                    return enabled.then_some(MainChromeAction::MoreTool(i));
                }
            }
            return None;
        }
        if self.custom_chrome.get()
            && let Some(cap) = caption_button_at(point, &client, &theme, true)
        {
            return Some(MainChromeAction::Caption(cap));
        }
        if let Some(more) = self.topbar_more_rect(&theme, client)
            && contains(&more, point)
        {
            return Some(MainChromeAction::TopMoreMenu);
        }
        let icons = self.topbar_icon_rects(&theme, client);
        for (i, rect) in icons.iter().enumerate() {
            if contains(rect, point) {
                return match i {
                    0 => self.top_files_available().then_some(MainChromeAction::TopFiles),
                    1 => Some(MainChromeAction::TopNotifications),
                    2 => Some(MainChromeAction::TopAccount),
                    _ => Some(MainChromeAction::TopSettings),
                };
            }
        }
        if let Some(banner) = self.banner_rect(&theme, client)
            && contains(&banner, point)
        {
            let chevron = RECT { left: banner.right - theme.scale(34), top: banner.top, right: banner.right - theme.scale(8), bottom: banner.bottom };
            if contains(&chevron, point) {
                return Some(MainChromeAction::ToggleBanner);
            }
            if !self.banner_collapsed.get() {
                let disc = RECT {
                    left: banner.right - theme.scale(148),
                    top: banner.top + theme.scale(6),
                    right: banner.right - theme.scale(40),
                    bottom: banner.bottom - theme.scale(6),
                };
                if contains(&disc, point) {
                    return Some(MainChromeAction::DisconnectControlled);
                }
            }
            return None;
        }
        if self.page.get() == Page::Detail
            && self.options.get() == DetailOptions::Overview
            && let Some((_, image)) = self.preview_rect(&theme, client)
        {
            let bar = RECT { left: image.left, top: image.bottom, right: image.right, bottom: image.bottom + theme.scale(48) };
            if contains(&bar, point) {
                let slot_w = (bar.right - bar.left) / 5;
                let idx = ((point.x - bar.left) / slot_w.max(1)).clamp(0, 4) as usize;
                if !self.detail_quick_slot_enabled(idx) {
                    return None;
                }
                return match idx {
                    0 => Some(MainChromeAction::QuickFileTransfer),
                    1 => Some(MainChromeAction::QuickViewOnly),
                    3 => Some(MainChromeAction::QuickPortMapping),
                    4 => Some(MainChromeAction::ToggleMoreTools),
                    _ => None,
                };
            }
        }
        None
    }

    pub(super) fn paint(&self) {
        let mut paint = PAINTSTRUCT::default();
        let dc = unsafe { BeginPaint(self.window, &mut paint) };
        let theme = self.theme.borrow();
        let client = self.client_rect();
        theme.fill(dc, &client, Surface::Canvas);
        let sidebar = Self::sidebar_width(&theme, client.right);
        theme.draw_sidebar_flush(dc, sidebar, client.bottom);
        // Sidebar top: "我的设备" collapsible group header
        let hdr_y = theme.scale(15);
        theme.draw_icon(dc, NavigationIcon::Computer, theme.scale(16), hdr_y + theme.scale(3), theme.color(TextTone::Secondary));
        let mut sb_hdr: Vec<u16> = "我的设备".encode_utf16().collect();
        let mut sb_hdr_r = RECT { left: theme.scale(38), top: hdr_y, right: sidebar - theme.scale(34), bottom: hdr_y + theme.scale(22) };
        unsafe {
            let saved = windows::Win32::Graphics::Gdi::SaveDC(dc);
            windows::Win32::Graphics::Gdi::SelectObject(dc, theme.font(FontRole::Emphasis).into());
            windows::Win32::Graphics::Gdi::SetTextColor(dc, theme.color(TextTone::Ink));
            windows::Win32::Graphics::Gdi::SetBkMode(dc, windows::Win32::Graphics::Gdi::TRANSPARENT);
            windows::Win32::Graphics::Gdi::DrawTextW(
                dc,
                &mut sb_hdr,
                &mut sb_hdr_r,
                windows::Win32::Graphics::Gdi::DT_LEFT
                    | windows::Win32::Graphics::Gdi::DT_SINGLELINE
                    | windows::Win32::Graphics::Gdi::DT_VCENTER
                    | windows::Win32::Graphics::Gdi::DT_NOPREFIX,
            );
            let _ = windows::Win32::Graphics::Gdi::RestoreDC(dc, saved);
        }
        theme.draw_icon(dc, NavigationIcon::ChevronUp, sidebar - theme.scale(26), hdr_y + theme.scale(4), theme.color(TextTone::Muted));
        // Single hairline above bottom 4 fixed navigation items
        let nav_line = client.bottom - theme.scale(174);
        theme.fill(dc, &RECT { left: theme.scale(12), top: nav_line, right: sidebar - theme.scale(12), bottom: nav_line + 1 }, Surface::Hairline);
        let (left, width) = Self::page_geometry(&theme, client.right);
        let page = self.page.get();
        let header = theme.scale(46);
        theme.fill(dc, &RECT { left: sidebar, right: client.right, bottom: header, ..Default::default() }, Surface::Canvas);
        theme.fill(dc, &RECT { left: sidebar, top: header, right: client.right, bottom: header + 1 }, Surface::Hairline);
        // Topbar left: dark green-dot online/offline pill + current device/page title + more menu
        let online = if page == Page::Detail { true } else { self.sharing_active.get() };
        let pill = RECT { left: sidebar + theme.scale(20), top: theme.scale(11), right: sidebar + theme.scale(84), bottom: theme.scale(35) };
        theme.draw_online_pill(dc, &pill, online, if online { "在线" } else { "离线" });
        let top_icons = self.topbar_icon_rects(&theme, client);
        let more_rect = self.topbar_more_rect(&theme, client);
        let title_text = self.topbar_title();
        let mut title_w: Vec<u16> = title_text.encode_utf16().collect();
        let title_right = more_rect.map_or(top_icons[0].left - theme.scale(12), |m| m.left - theme.scale(6));
        let mut title_r = RECT { left: pill.right + theme.scale(12), top: 0, right: title_right.max(pill.right + theme.scale(12)), bottom: header };
        unsafe {
            let saved = windows::Win32::Graphics::Gdi::SaveDC(dc);
            windows::Win32::Graphics::Gdi::SelectObject(dc, theme.font(FontRole::SectionTitle).into());
            windows::Win32::Graphics::Gdi::SetTextColor(dc, theme.color(TextTone::Ink));
            windows::Win32::Graphics::Gdi::SetBkMode(dc, windows::Win32::Graphics::Gdi::TRANSPARENT);
            windows::Win32::Graphics::Gdi::DrawTextW(
                dc,
                &mut title_w,
                &mut title_r,
                windows::Win32::Graphics::Gdi::DT_LEFT
                    | windows::Win32::Graphics::Gdi::DT_SINGLELINE
                    | windows::Win32::Graphics::Gdi::DT_VCENTER
                    | windows::Win32::Graphics::Gdi::DT_END_ELLIPSIS
                    | windows::Win32::Graphics::Gdi::DT_NOPREFIX,
            );
            let _ = windows::Win32::Graphics::Gdi::RestoreDC(dc, saved);
        }
        if let Some(more) = more_rect {
            theme.draw_icon(
                dc,
                NavigationIcon::MoreVertical,
                (more.left + more.right - theme.scale(14)) / 2,
                (more.top + more.bottom - theme.scale(14)) / 2,
                theme.color(TextTone::Muted),
            );
        }
        let top_glyphs = [NavigationIcon::Folder, NavigationIcon::Bell, NavigationIcon::Account, NavigationIcon::Menu];
        let controlled = self.controlled_peer.borrow().is_some();
        for (i, rect) in top_icons.iter().enumerate() {
            let icon_x = (rect.left + rect.right - theme.scale(14)) / 2;
            let icon_y = (rect.top + rect.bottom - theme.scale(14)) / 2;
            let enabled = i != 0 || self.top_files_available();
            let color = if enabled { theme.color(TextTone::Secondary) } else { theme.disabled_color() };
            theme.draw_icon(dc, top_glyphs[i], icon_x, icon_y, color);
            if i == 1 && controlled {
                theme.dot(dc, rect.right - theme.scale(7), rect.top + theme.scale(7), theme.scale(6), theme.primary_color());
            }
        }
        if self.custom_chrome.get() {
            let maximized = unsafe { IsZoomed(self.window).as_bool() };
            theme.draw_caption_buttons(dc, &client, self.hovered_caption.get(), maximized, true, Surface::Canvas);
        }
        if let Some(banner) = self.banner_rect(&theme, client) {
            let (bg, border) = theme.banner_colors();
            theme.draw_solid_rect(dc, &banner, bg);
            theme.draw_solid_rect(dc, &RECT { left: banner.left, top: banner.bottom - 1, right: banner.right, bottom: banner.bottom }, border);
            let peer = self.controlled_peer.borrow();
            let peer_name = peer.as_deref().unwrap_or("");
            let cy = (banner.top + banner.bottom) / 2;
            theme.draw_icon(dc, NavigationIcon::Computer, banner.left + theme.scale(18), cy - theme.scale(7), theme.primary_color());
            let msg = if peer_name.is_empty() {
                "被控中 · 本机正在被远程控制".to_string()
            } else {
                format!("被控中 · 本机正在控制此电脑 · {peer_name}")
            };
            let mut text: Vec<u16> = msg.encode_utf16().collect();
            let mut tr = RECT { left: banner.left + theme.scale(40), top: banner.top, right: banner.right - theme.scale(160), bottom: banner.bottom };
            unsafe {
                let saved = windows::Win32::Graphics::Gdi::SaveDC(dc);
                windows::Win32::Graphics::Gdi::SelectObject(dc, theme.font(FontRole::Emphasis).into());
                windows::Win32::Graphics::Gdi::SetTextColor(dc, theme.primary_color());
                windows::Win32::Graphics::Gdi::SetBkMode(dc, windows::Win32::Graphics::Gdi::TRANSPARENT);
                windows::Win32::Graphics::Gdi::DrawTextW(
                    dc,
                    &mut text,
                    &mut tr,
                    windows::Win32::Graphics::Gdi::DT_LEFT
                        | windows::Win32::Graphics::Gdi::DT_SINGLELINE
                        | windows::Win32::Graphics::Gdi::DT_VCENTER
                        | windows::Win32::Graphics::Gdi::DT_END_ELLIPSIS,
                );
                let _ = windows::Win32::Graphics::Gdi::RestoreDC(dc, saved);
            }
            if !self.banner_collapsed.get() {
                let disc = RECT {
                    left: banner.right - theme.scale(148),
                    top: banner.top + theme.scale(6),
                    right: banner.right - theme.scale(40),
                    bottom: banner.bottom - theme.scale(6),
                };
                theme.draw_round_box(dc, &disc, 6, theme.surface_color(Surface::Card), border);
                let mut dtext: Vec<u16> = "断开所有远控".encode_utf16().collect();
                let mut dr = disc;
                unsafe {
                    let saved = windows::Win32::Graphics::Gdi::SaveDC(dc);
                    windows::Win32::Graphics::Gdi::SelectObject(dc, theme.font(FontRole::Small).into());
                    windows::Win32::Graphics::Gdi::SetTextColor(dc, theme.color(TextTone::Ink));
                    windows::Win32::Graphics::Gdi::SetBkMode(dc, windows::Win32::Graphics::Gdi::TRANSPARENT);
                    windows::Win32::Graphics::Gdi::DrawTextW(
                        dc,
                        &mut dtext,
                        &mut dr,
                        windows::Win32::Graphics::Gdi::DT_CENTER | windows::Win32::Graphics::Gdi::DT_SINGLELINE | windows::Win32::Graphics::Gdi::DT_VCENTER,
                    );
                    let _ = windows::Win32::Graphics::Gdi::RestoreDC(dc, saved);
                }
            }
            let chev = if self.banner_collapsed.get() { NavigationIcon::ChevronDown } else { NavigationIcon::ChevronUp };
            theme.draw_icon(dc, chev, banner.right - theme.scale(28), cy - theme.scale(7), theme.color(TextTone::Secondary));
        }
        let content_shift = self.content_shift_dips(client.bottom);
        if page.is_sharing() || page.is_settings() || page.is_network() {
            let top = theme.scale((if page.is_settings() { 84 } else { 73 }) + content_shift);
            theme.fill(dc, &RECT { left, top, right: left + width, bottom: top + 1 }, Surface::Hairline);
        }
        let box_at = |area, top, bottom| {
            let (left, width) = Self::area_geometry(area, &theme, client.right);
            theme.card(dc, &RECT { left, top, right: left + width, bottom });
        };
        let full = |top, bottom| box_at(Area::Page(page), theme.scale(top + content_shift), theme.scale(bottom + content_shift));
        let columns = |top, bottom| {
            for area in [Area::Left(page), Area::Right(page)] {
                box_at(area, theme.scale(top + content_shift), theme.scale(bottom + content_shift));
            }
        };
        let rule_in = |area, y| {
            let (left, width) = Self::area_geometry(area, &theme, client.right);
            let (top, margin) = (theme.scale(y + content_shift), theme.scale(14));
            theme.fill(dc, &RECT { left: left + margin, top, right: left + width - margin, bottom: top + 1 }, Surface::Hairline);
        };
        let rule = |y| rule_in(Area::Page(page), y);
        let signed_in = self.account_signed_in.get();
        let records = if signed_in && page == Page::Devices { ACCOUNT_DEVICES_SHIFT } else { 0 };
        if records != 0 {
            full(122, 268);
        }
        match page {
            Page::Devices | Page::ManageRecords if self.device_count.get() == 0 => {
                let (area, title, illustrated) = self.empty_records(&theme, client);
                theme.card(dc, &area);
                if illustrated {
                    theme.devices_mark(dc, (area.left + area.right) / 2, title - theme.scale(63));
                }
            }
            Page::Devices | Page::ManageRecords => {}
            Page::Detail => {
                if let Some((_, image)) = self.preview_rect(&theme, client) {
                    if self.options.get() == DetailOptions::Overview {
                        let bar_h = theme.scale(48);
                        let bar = RECT { left: image.left, top: image.bottom, right: image.right, bottom: image.bottom + bar_h };
                        theme.draw_round_box(
                            dc,
                            &RECT { left: image.left, top: image.bottom - theme.scale(12), right: image.right, bottom: bar.bottom },
                            12,
                            theme.surface_color(Surface::Card),
                            theme.surface_color(Surface::Hairline),
                        );
                        theme.fill(dc, &RECT { left: image.left + 1, top: image.bottom, right: image.right - 1, bottom: image.bottom + 1 }, Surface::Hairline);
                        let slots: [(NavigationIcon, &str); 5] = [
                            (NavigationIcon::Folder, "文件传输"),
                            (NavigationIcon::PlayBox, "观看模式"),
                            (NavigationIcon::Terminal, "终端(暂不可用)"),
                            (NavigationIcon::Network, "端口映射"),
                            (NavigationIcon::Devices, ""),
                        ];
                        let slot_w = (bar.right - bar.left) / 5;
                        for (i, (icon, label)) in slots.iter().enumerate() {
                            let sl = bar.left + i as i32 * slot_w;
                            let sr = if i == 4 { bar.right } else { sl + slot_w };
                            if i > 0 {
                                theme.fill(
                                    dc,
                                    &RECT { left: sl, top: bar.top + theme.scale(12), right: sl + 1, bottom: bar.bottom - theme.scale(12) },
                                    Surface::Hairline,
                                );
                            }
                            let cy = (bar.top + bar.bottom) / 2;
                            let enabled = self.detail_quick_slot_enabled(i);
                            let icon_color = if enabled { theme.color(TextTone::Secondary) } else { theme.disabled_color() };
                            let text_color = if enabled { theme.color(TextTone::Ink) } else { theme.disabled_color() };
                            if label.is_empty() {
                                theme.draw_icon(dc, *icon, (sl + sr - theme.scale(14)) / 2, cy - theme.scale(7), icon_color);
                            } else {
                                let icon_x = sl + theme.scale(14);
                                theme.draw_icon(dc, *icon, icon_x, cy - theme.scale(7), icon_color);
                                let mut wlabel: Vec<u16> = label.encode_utf16().collect();
                                let mut lr = RECT { left: icon_x + theme.scale(20), top: bar.top, right: sr - theme.scale(6), bottom: bar.bottom };
                                unsafe {
                                    let saved = windows::Win32::Graphics::Gdi::SaveDC(dc);
                                    windows::Win32::Graphics::Gdi::SelectObject(dc, theme.font(FontRole::Body).into());
                                    windows::Win32::Graphics::Gdi::SetTextColor(dc, text_color);
                                    windows::Win32::Graphics::Gdi::SetBkMode(dc, windows::Win32::Graphics::Gdi::TRANSPARENT);
                                    windows::Win32::Graphics::Gdi::DrawTextW(
                                        dc,
                                        &mut wlabel,
                                        &mut lr,
                                        windows::Win32::Graphics::Gdi::DT_LEFT
                                            | windows::Win32::Graphics::Gdi::DT_SINGLELINE
                                            | windows::Win32::Graphics::Gdi::DT_VCENTER
                                            | windows::Win32::Graphics::Gdi::DT_END_ELLIPSIS
                                            | windows::Win32::Graphics::Gdi::DT_NOPREFIX,
                                    );
                                    let _ = windows::Win32::Graphics::Gdi::RestoreDC(dc, saved);
                                }
                            }
                        }
                        // "应用快速启动" disabled section with clear status
                        let ql_title_y = bar.bottom + theme.scale(18);
                        let mut ql_hdr: Vec<u16> = "应用快速启动 · 当前版本暂未开放".encode_utf16().collect();
                        let mut ql_hdr_r = RECT { left: image.left, top: ql_title_y, right: image.right, bottom: ql_title_y + theme.scale(22) };
                        unsafe {
                            let saved = windows::Win32::Graphics::Gdi::SaveDC(dc);
                            windows::Win32::Graphics::Gdi::SelectObject(dc, theme.font(FontRole::Emphasis).into());
                            windows::Win32::Graphics::Gdi::SetTextColor(dc, theme.color(TextTone::Muted));
                            windows::Win32::Graphics::Gdi::SetBkMode(dc, windows::Win32::Graphics::Gdi::TRANSPARENT);
                            windows::Win32::Graphics::Gdi::DrawTextW(
                                dc,
                                &mut ql_hdr,
                                &mut ql_hdr_r,
                                windows::Win32::Graphics::Gdi::DT_LEFT
                                    | windows::Win32::Graphics::Gdi::DT_SINGLELINE
                                    | windows::Win32::Graphics::Gdi::DT_NOPREFIX,
                            );
                            let _ = windows::Win32::Graphics::Gdi::RestoreDC(dc, saved);
                        }
                        let ql_card = RECT {
                            left: image.left,
                            top: bar.bottom + theme.scale(42),
                            right: image.right,
                            bottom: (bar.bottom + theme.scale(122)).min(client.bottom - theme.scale(14)),
                        };
                        if ql_card.bottom - ql_card.top >= theme.scale(44) {
                            theme.draw_dashed_card(dc, &ql_card, 12);
                            let mut note_w: Vec<u16> = "Windows 端暂不支持远端应用快速启动".encode_utf16().collect();
                            let mut note_r = ql_card;
                            unsafe {
                                let saved = windows::Win32::Graphics::Gdi::SaveDC(dc);
                                windows::Win32::Graphics::Gdi::SelectObject(dc, theme.font(FontRole::Small).into());
                                windows::Win32::Graphics::Gdi::SetTextColor(dc, theme.disabled_color());
                                windows::Win32::Graphics::Gdi::SetBkMode(dc, windows::Win32::Graphics::Gdi::TRANSPARENT);
                                windows::Win32::Graphics::Gdi::DrawTextW(
                                    dc,
                                    &mut note_w,
                                    &mut note_r,
                                    windows::Win32::Graphics::Gdi::DT_CENTER
                                        | windows::Win32::Graphics::Gdi::DT_VCENTER
                                        | windows::Win32::Graphics::Gdi::DT_SINGLELINE
                                        | windows::Win32::Graphics::Gdi::DT_NOPREFIX,
                                );
                                let _ = windows::Win32::Graphics::Gdi::RestoreDC(dc, saved);
                            }
                        }
                    } else {
                        let at = |offset| image.bottom + theme.scale(offset);
                        box_at(Area::Page(page), at(-12), at(45));
                        for index in 1..3 {
                            let (slot, _) = HomeGrid::slot(width, theme.scale(6), theme.scale(8), index, 3);
                            let x = left + slot - theme.scale(4);
                            theme.fill(dc, &RECT { left: x, top: at(13), right: x + 1, bottom: at(32) }, Surface::Hairline);
                        }
                        box_at(Area::Page(page), at(86), at(214));
                    }
                }
            }
            Page::Connection => {
                let grid = self.home_grid(client.bottom);
                let y = |row| theme.scale(grid.y(row) + content_shift);
                for (area, icon) in [(Area::Left(page), NavigationIcon::Computer), (Area::Right(page), NavigationIcon::Sharing)] {
                    box_at(area, y(118), y(420));
                    let (x, _) = Self::area_geometry(area, &theme, client.right);
                    theme.draw_icon(dc, icon, x + theme.scale(18), y(139), theme.color(TextTone::Accent));
                }
                let (x, _) = Self::area_geometry(Area::Right(page), &theme, client.right);
                let at = |offset| x + theme.scale(offset);
                theme.local_pc(dc, at(16), y(165), self.sharing_active.get());
                rule_in(Area::Right(page), grid.y(262));
                theme.draw_icon(dc, NavigationIcon::Computer, at(18), y(279), theme.color(TextTone::Muted));
                theme.draw_icon(dc, NavigationIcon::Keyboard, at(18), y(314), theme.color(TextTone::Muted));
                box_at(Area::Page(page), y(433), y(483));
                let tool_slots = self.connection_tool_slots(&theme, width);
                for &(slot, _) in &tool_slots[1..] {
                    let x = left + slot - theme.scale(3);
                    theme.fill(dc, &RECT { left: x, top: y(448), right: x + 1, bottom: y(468) }, Surface::Hairline);
                }
            }
            Page::DraftDisplay | Page::DraftTransport => full(198, 242),
            Page::Sharing => {
                let grid = self.home_grid(client.bottom);
                let y = |row| theme.scale(grid.sharing(row) + content_shift);
                full(grid.sharing(147), grid.sharing(215));
                theme.sharing_indicator(dc, left + theme.scale(16), y(154) + theme.scale(11), self.sharing_active.get());
                for (area, icon) in [(Area::Left(page), NavigationIcon::Sharing), (Area::Right(page), NavigationIcon::Ready)] {
                    box_at(area, y(225), y(482));
                    let (x, _) = Self::area_geometry(area, &theme, client.right);
                    theme.draw_icon(dc, icon, x + theme.scale(14), y(237) + theme.scale(4), theme.color(TextTone::Accent));
                }
                if !signed_in {
                    rule_in(Area::Right(page), grid.sharing(433));
                }
            }
            Page::HostQuality | Page::Keyboard | Page::Defaults => {
                full(184, 228);
                full(266, 310);
            }
            Page::Background => {
                full(184, 228);
                full(243, 314);
                if !self.managed_install {
                    full(324, 390);
                }
            }
            Page::Privacy => {
                full(184, 278);
                rule(231);
                full(312, 362);
                full(370, 492);
                rule(430);
            }
            Page::Updates if self.managed_install => {
                full(160, 252);
                full(261, 490);
            }
            Page::Updates => {
                full(160, 252);
                full(288, 377);
                rule(332);
            }
            Page::Tailscale => {
                columns(160, 463);
                rule_in(Area::Left(page), 406);
                rule_in(Area::Right(page), 406);
            }
            Page::AccountLines => {
                for (row, visibility) in self.account_lines.get().iter().enumerate() {
                    if visibility.row {
                        let top = 135 + row as i32 * 107;
                        full(top, top + 103);
                    }
                }
            }
            Page::IdConnect => full(132, 370),
            Page::IdSecurity => {
                full(132, 462);
                rule(170);
            }
            Page::IdSharing => {
                full(137, 287);
                rule(196);
                rule(252);
                columns(297, 478);
            }
            Page::Account if signed_in => {
                full(146, 192);
                box_at(Area::Page(page), theme.scale(200 + content_shift), client.bottom - theme.scale(100));
                box_at(Area::Page(page), client.bottom - theme.scale(93), client.bottom - theme.scale(14));
            }
            Page::Account => {
                full(142, 246);
                full(252, 434);
            }
        }
        if let Some((_, image)) = self.preview_rect(&theme, client) {
            theme.device_cover(dc, &image, L::device_art.text());
        }
        self.paint_field_frames(dc, &theme);
        if self.more_tools_open.get() {
            self.paint_more_tools_modal(dc, &theme, client);
        }
        unsafe {
            let _ = EndPaint(self.window, &paint);
        }
    }

    fn paint_more_tools_modal(&self, dc: HDC, theme: &Theme, client: RECT) {
        let modal = self.more_tools_modal_rect(theme, client);
        theme.draw_round_box(dc, &modal, 12, theme.surface_color(Surface::Card), theme.surface_color(Surface::Hairline));
        let pad = theme.scale(18);
        let mut title: Vec<u16> = "更多工具".encode_utf16().collect();
        let mut title_r = RECT { left: modal.left + pad, top: modal.top + theme.scale(16), right: modal.right - pad, bottom: modal.top + theme.scale(40) };
        let mut sub: Vec<u16> = "所有常用远控与网络工具均集中于此".encode_utf16().collect();
        let mut sub_r = RECT { left: modal.left + pad, top: modal.top + theme.scale(40), right: modal.right - pad, bottom: modal.top + theme.scale(58) };
        unsafe {
            let saved = windows::Win32::Graphics::Gdi::SaveDC(dc);
            windows::Win32::Graphics::Gdi::SetBkMode(dc, windows::Win32::Graphics::Gdi::TRANSPARENT);
            windows::Win32::Graphics::Gdi::SelectObject(dc, theme.font(FontRole::SectionTitle).into());
            windows::Win32::Graphics::Gdi::SetTextColor(dc, theme.color(TextTone::Ink));
            windows::Win32::Graphics::Gdi::DrawTextW(
                dc,
                &mut title,
                &mut title_r,
                windows::Win32::Graphics::Gdi::DT_LEFT | windows::Win32::Graphics::Gdi::DT_SINGLELINE,
            );
            windows::Win32::Graphics::Gdi::SelectObject(dc, theme.font(FontRole::Small).into());
            windows::Win32::Graphics::Gdi::SetTextColor(dc, theme.color(TextTone::Muted));
            windows::Win32::Graphics::Gdi::DrawTextW(
                dc,
                &mut sub,
                &mut sub_r,
                windows::Win32::Graphics::Gdi::DT_LEFT | windows::Win32::Graphics::Gdi::DT_SINGLELINE,
            );
            let _ = windows::Win32::Graphics::Gdi::RestoreDC(dc, saved);
        }
        let items: [(NavigationIcon, &str, &str); 8] = [
            (NavigationIcon::Devices, "屏幕墙（暂未开放）", "当前版本暂不支持多台设备同屏监看"),
            (NavigationIcon::Wifi, "局域网扫描", "发现同网段在线主机"),
            (NavigationIcon::Account, "设备 ID 连接", "输入 9 位设备 ID 快速连接"),
            (NavigationIcon::Wake, "远程唤醒 (WOL)", "发送魔术包唤醒局域网主机"),
            (NavigationIcon::Speed, "线路测速（暂未开放）", "远程连接后可在窗口顶部查看实时延迟与丢包"),
            (NavigationIcon::Options, "连接选项", "调整画质、编解码与输入模式"),
            (NavigationIcon::Add, "新建连接", "手动填写地址与端口连接"),
            (NavigationIcon::Ready, "连接前就绪状态", "检查远端权限与可用状态"),
        ];
        let gap = theme.scale(10);
        let col_w = (modal.right - modal.left - 2 * pad - gap) / 2;
        let row_h = theme.scale(54);
        let start_y = modal.top + theme.scale(66);
        for (i, (icon, label, desc)) in items.iter().enumerate() {
            let enabled = MORE_TOOLS_ENABLED[i];
            let col = (i % 2) as i32;
            let row = (i / 2) as i32;
            let r = RECT {
                left: modal.left + pad + col * (col_w + gap),
                top: start_y + row * (row_h + gap),
                right: modal.left + pad + col * (col_w + gap) + col_w,
                bottom: start_y + row * (row_h + gap) + row_h,
            };
            theme.draw_round_box(dc, &r, 8, theme.surface_color(Surface::Inset), theme.surface_color(Surface::Hairline));
            let badge = RECT { left: r.left + theme.scale(10), top: r.top + theme.scale(12), right: r.left + theme.scale(40), bottom: r.top + theme.scale(42) };
            let (kfill, kink) = if enabled { theme.keycap_colors() } else { (theme.surface_color(Surface::Card), theme.disabled_color()) };
            theme.draw_round_box(dc, &badge, 7, kfill, kfill);
            theme.draw_icon(dc, *icon, badge.left + theme.scale(8), badge.top + theme.scale(8), kink);
            let mut ltext: Vec<u16> = label.encode_utf16().collect();
            let mut lr =
                RECT { left: badge.right + theme.scale(10), top: r.top + theme.scale(10), right: r.right - theme.scale(8), bottom: r.top + theme.scale(28) };
            let mut dtext: Vec<u16> = desc.encode_utf16().collect();
            let mut dr =
                RECT { left: badge.right + theme.scale(10), top: r.top + theme.scale(28), right: r.right - theme.scale(8), bottom: r.bottom - theme.scale(6) };
            unsafe {
                let saved = windows::Win32::Graphics::Gdi::SaveDC(dc);
                windows::Win32::Graphics::Gdi::SetBkMode(dc, windows::Win32::Graphics::Gdi::TRANSPARENT);
                windows::Win32::Graphics::Gdi::SelectObject(dc, theme.font(FontRole::Emphasis).into());
                windows::Win32::Graphics::Gdi::SetTextColor(dc, if enabled { theme.color(TextTone::Ink) } else { theme.disabled_color() });
                windows::Win32::Graphics::Gdi::DrawTextW(
                    dc,
                    &mut ltext,
                    &mut lr,
                    windows::Win32::Graphics::Gdi::DT_LEFT | windows::Win32::Graphics::Gdi::DT_SINGLELINE | windows::Win32::Graphics::Gdi::DT_END_ELLIPSIS,
                );
                windows::Win32::Graphics::Gdi::SelectObject(dc, theme.font(FontRole::Small).into());
                windows::Win32::Graphics::Gdi::SetTextColor(dc, theme.color(TextTone::Muted));
                windows::Win32::Graphics::Gdi::DrawTextW(
                    dc,
                    &mut dtext,
                    &mut dr,
                    windows::Win32::Graphics::Gdi::DT_LEFT | windows::Win32::Graphics::Gdi::DT_SINGLELINE | windows::Win32::Graphics::Gdi::DT_END_ELLIPSIS,
                );
                let _ = windows::Win32::Graphics::Gdi::RestoreDC(dc, saved);
            }
        }
        let footer_y = modal.bottom - theme.scale(52);
        theme.fill(dc, &RECT { left: modal.left, top: footer_y, right: modal.right, bottom: footer_y + 1 }, Surface::Hairline);
        let close_btn = RECT {
            left: modal.right - theme.scale(84),
            top: modal.bottom - theme.scale(42),
            right: modal.right - theme.scale(16),
            bottom: modal.bottom - theme.scale(14),
        };
        theme.draw_round_box(dc, &close_btn, 6, theme.surface_color(Surface::Inset), theme.surface_color(Surface::Hairline));
        let mut ctext: Vec<u16> = "关闭".encode_utf16().collect();
        let mut cr = close_btn;
        unsafe {
            let saved = windows::Win32::Graphics::Gdi::SaveDC(dc);
            windows::Win32::Graphics::Gdi::SetBkMode(dc, windows::Win32::Graphics::Gdi::TRANSPARENT);
            windows::Win32::Graphics::Gdi::SelectObject(dc, theme.font(FontRole::Body).into());
            windows::Win32::Graphics::Gdi::SetTextColor(dc, theme.color(TextTone::Ink));
            windows::Win32::Graphics::Gdi::DrawTextW(
                dc,
                &mut ctext,
                &mut cr,
                windows::Win32::Graphics::Gdi::DT_CENTER | windows::Win32::Graphics::Gdi::DT_SINGLELINE | windows::Win32::Graphics::Gdi::DT_VCENTER,
            );
            let _ = windows::Win32::Graphics::Gdi::RestoreDC(dc, saved);
        }
    }

    fn paint_field_frames(&self, dc: HDC, theme: &Theme) {
        for control in &self.controls {
            if let Some(frame) = control.frame.get() {
                let surface = if matches!(control.kind, Kind::Edit { read_only: true, .. }) { Surface::Inset } else { Surface::Card };
                theme.field(dc, &frame, surface);
            }
        }
    }

    /// The field, list or table whose painted frame holds `point` (client coordinates) while its window does not.
    fn frame_margin(&self, point: POINT) -> Option<(&Control, RECT)> {
        self.controls.iter().find_map(|control| {
            control.frame.get().filter(|frame| contains(frame, point))?;
            let mut inner = RECT::default();
            unsafe {
                if GetWindowLongPtrW(control.window, GWL_STYLE) as u32 & WS_VISIBLE.0 == 0 || !IsWindowEnabled(control.window).as_bool() {
                    return None;
                }
                GetWindowRect(control.window, &mut inner).ok()?;
                let corners = std::slice::from_raw_parts_mut(&mut inner as *mut RECT as *mut POINT, 2);
                MapWindowPoints(None, Some(self.window), corners);
            }
            (!contains(&inner, point)).then_some((control, inner))
        })
    }

    fn editable(control: &Control) -> bool {
        matches!(control.kind, Kind::Edit { .. }) && unsafe { GetWindowLongPtrW(control.window, GWL_STYLE) } as u32 & ES_READONLY as u32 == 0
    }

    /// A click on the padding between a frame and its control goes to the control, as if the control filled the frame.
    pub(super) fn frame_click(&self, point: POINT, keys: WPARAM) -> bool {
        let Some((control, inner)) = self.frame_margin(point) else {
            return false;
        };
        if Self::editable(control) {
            // The nearest point inside the field puts the caret at the nearest end and lets a drag select as usual.
            let (x, y) = nearest_inside(&inner, point);
            let position = ((y - inner.top) as u16 as isize) << 16 | (x - inner.left) as u16 as isize;
            unsafe { SendMessageW(control.window, WM_LBUTTONDOWN, Some(WPARAM(keys.0 | MK_LBUTTON.0 as usize)), Some(LPARAM(position))) };
        } else if matches!(control.kind, Kind::RosterList | Kind::Table) {
            let _ = unsafe { SetFocus(Some(control.window)) };
        } else {
            return false;
        }
        true
    }

    /// Shows the text cursor over the padding of an editable field.
    pub(super) fn frame_cursor(&self) -> bool {
        let mut point = POINT::default();
        unsafe {
            if GetCursorPos(&mut point).is_err() {
                return false;
            }
            MapWindowPoints(None, Some(self.window), std::slice::from_mut(&mut point));
            if !self.frame_margin(point).is_some_and(|(control, _)| Self::editable(control)) {
                return false;
            }
            LoadCursorW(None, IDC_IBEAM).map(|cursor| SetCursor(Some(cursor))).is_ok()
        }
    }

    pub(super) fn control_colors(&self, dc: HDC, window: HWND) -> LRESULT {
        let (surface, tone) = match self.controls.iter().find(|control| control.window == window).map(|control| control.kind) {
            Some(
                Kind::Label(_, surface, tone)
                | Kind::CenterLabel(_, surface, tone)
                | Kind::RightLabel(_, surface, tone)
                | Kind::MultilineLabel(_, surface, tone),
            ) => (surface, tone),
            Some(Kind::List) => (Surface::Sidebar, TextTone::Ink),
            Some(Kind::DeviceList) => (Surface::Card, TextTone::Ink),
            Some(Kind::Edit { read_only: true, .. }) => (Surface::Inset, TextTone::Ink),
            _ => (Surface::Card, TextTone::Ink),
        };
        LRESULT(self.theme.borrow().control_colors(dc, surface, tone).0 as isize)
    }

    pub(super) fn draw_item(&self, item: &DRAWITEMSTRUCT) -> bool {
        if item.CtlID as usize == DETAIL_BADGE {
            let mut label = [0; 64];
            let len = unsafe { GetWindowTextW(item.hwndItem, &mut label) } as usize;
            let theme = self.theme.borrow();
            theme.fill(item.hDC, &item.rcItem, Surface::Canvas);
            theme.draw_tag(item.hDC, item.rcItem, &mut label[..len]);
            return true;
        }
        if item.CtlType == ODT_COMBOBOX && self.controls.iter().any(|control| control.window == item.hwndItem) {
            let mut item = *item;
            let label = if item.itemID == u32::MAX {
                String::new()
            } else {
                let index = WPARAM(item.itemID as usize);
                let length = unsafe { SendMessageW(item.hwndItem, CB_GETLBTEXTLEN, Some(index), None) }.0;
                if length < 0 {
                    return false;
                }
                let mut buffer = vec![0; length as usize + 1];
                unsafe { SendMessageW(item.hwndItem, CB_GETLBTEXT, Some(index), Some(LPARAM(buffer.as_mut_ptr() as isize))) };
                if unsafe { SendMessageW(item.hwndItem, CB_GETITEMDATA, Some(index), None) }.0 == 1 {
                    item.itemState.0 |= ODS_DISABLED.0;
                }
                from_wide(&buffer[..length as usize])
            };
            self.theme.borrow().draw_policy_choice(&item, &label);
            return true;
        }
        if item.CtlType == ODT_LISTBOX && matches!(item.CtlID as usize, RECENT | ACCOUNT_MINE | ACCOUNT_DEVICES) {
            let label = if item.itemID == u32::MAX {
                String::new()
            } else {
                let index = WPARAM(item.itemID as usize);
                let length = unsafe { SendMessageW(item.hwndItem, LB_GETTEXTLEN, Some(index), None) }.0;
                if length < 0 {
                    return false;
                }
                let mut buffer = vec![0; length as usize + 1];
                unsafe { SendMessageW(item.hwndItem, LB_GETTEXT, Some(index), Some(LPARAM(buffer.as_mut_ptr() as isize))) };
                from_wide(&buffer[..length as usize])
            };
            let list = match item.CtlID as usize {
                ACCOUNT_MINE => Some(0),
                ACCOUNT_DEVICES => Some(1),
                _ => None,
            };
            let rows = self.account_rows.borrow();
            match list.and_then(|list| rows[list].get(item.itemID as usize)) {
                Some(row) => self.theme.borrow().draw_device_row(item, row),
                None if list.is_some() => self.theme.borrow().fill(item.hDC, &item.rcItem, Surface::Card),
                None => self.theme.borrow().draw_device(item, &label),
            }
            return true;
        }

        let Some(button) = self.button_kind(item.CtlID as usize) else { return false };
        let theme = self.theme.borrow();
        // Some owner-draw DCs expose a rectangular buffer even for a rounded
        // window region. Repaint the visible corners in button coordinates.
        if matches!(button, ButtonKind::CoverAction)
            && unsafe { windows::Win32::Graphics::Gdi::PtVisible(item.hDC, 0, 0) }.as_bool()
            && let Some((_, mut image)) = self.preview_rect(&theme, self.client_rect())
        {
            let mut offset = POINT::default();
            unsafe { MapWindowPoints(Some(self.window), Some(item.hwndItem), std::slice::from_mut(&mut offset)) };
            image.left += offset.x;
            image.right += offset.x;
            image.top += offset.y;
            image.bottom += offset.y;
            theme.device_cover(item.hDC, &image, L::device_art.text());
        }
        theme.draw_button(item, button);
        if item.CtlID as usize == NAV_SHARING {
            let badge = if self.controlled_peer.borrow().is_some() {
                Some(("被控中", TextTone::Accent))
            } else if self.sharing_active.get() {
                Some(("已开启", TextTone::Emerald))
            } else {
                None
            };
            if let Some((text, tone)) = badge {
                let mut wide: Vec<u16> = text.encode_utf16().collect();
                let mut rect = RECT {
                    left: item.rcItem.right - theme.scale(58),
                    top: item.rcItem.top,
                    right: item.rcItem.right - theme.scale(10),
                    bottom: item.rcItem.bottom,
                };
                unsafe {
                    let saved = windows::Win32::Graphics::Gdi::SaveDC(item.hDC);
                    windows::Win32::Graphics::Gdi::SelectObject(item.hDC, theme.font(FontRole::Small).into());
                    windows::Win32::Graphics::Gdi::SetTextColor(item.hDC, theme.color(tone));
                    windows::Win32::Graphics::Gdi::SetBkMode(item.hDC, windows::Win32::Graphics::Gdi::TRANSPARENT);
                    windows::Win32::Graphics::Gdi::DrawTextW(
                        item.hDC,
                        &mut wide,
                        &mut rect,
                        windows::Win32::Graphics::Gdi::DT_RIGHT
                            | windows::Win32::Graphics::Gdi::DT_SINGLELINE
                            | windows::Win32::Graphics::Gdi::DT_VCENTER
                            | windows::Win32::Graphics::Gdi::DT_NOPREFIX,
                    );
                    let _ = windows::Win32::Graphics::Gdi::RestoreDC(item.hDC, saved);
                }
            }
        }
        true
    }

    fn button_kind(&self, id: usize) -> Option<ButtonKind> {
        let page = self.page.get();
        let nav = |selected, icon| ButtonKind::Navigation { selected, icon };
        Some(match id {
            NEW_CONNECTION => ButtonKind::SidebarAction,
            NAV_DEVICES => nav(matches!(page, Page::Devices | Page::ManageRecords | Page::IdConnect), Some(NavigationIcon::Devices)),
            NAV_SHARING => nav(page.is_sharing(), Some(NavigationIcon::Sharing)),
            NAV_NETWORK => nav(page.is_network(), Some(NavigationIcon::Network)),
            NAV_ACCOUNT => nav(page == Page::Account, Some(NavigationIcon::Account)),
            NAV_SETTINGS => nav(page.is_settings(), Some(NavigationIcon::Settings)),
            LAN_DISCOVER | LAN_WAKE | MANUAL_RELAY | SYSTEM_CLIENT => ButtonKind::Tool { selected: false, icon: None },
            DETAIL_CONNECT => ButtonKind::CoverAction,
            HOME_ID | NEW_CONNECTION_PAGE if self.preview_rect(&self.theme.borrow(), self.client_rect()).is_some_and(|(button, _)| button == id) => {
                ButtonKind::CoverAction
            }
            HOME_ID => ButtonKind::Link,
            HOME_SHARE if self.sharing_requested.get() => ButtonKind::Danger,
            HOME_SHARE => ButtonKind::Secondary,
            DIRECT_MODE | TAILNET_MODE | SYNCED_RELAY_MODE => {
                let active = match self.connection_mode.get() {
                    ConnectionMode::Direct => DIRECT_MODE,
                    ConnectionMode::Tailnet => TAILNET_MODE,
                    ConnectionMode::SyncedRelay => SYNCED_RELAY_MODE,
                };
                ButtonKind::Route { selected: id == active }
            }
            OPEN_SYNCED_RELAY => ButtonKind::Secondary,
            RECENT_SCOPE => ButtonKind::Tab { selected: !self.all_records.get() },
            ALL_SCOPE => ButtonKind::Tab { selected: self.all_records.get() },
            DRAFT_DISPLAY => ButtonKind::Tab { selected: page == Page::DraftDisplay },
            DRAFT_TRANSPORT => ButtonKind::Tab { selected: page == Page::DraftTransport },
            DETAIL_EDIT => ButtonKind::Tool { selected: false, icon: Some(NavigationIcon::Computer) },
            DETAIL_READY => ButtonKind::Tool { selected: false, icon: Some(NavigationIcon::Ready) },
            DETAIL_DISPLAY => ButtonKind::Tab { selected: self.options.get() == DetailOptions::Display },
            DETAIL_TRANSPORT => ButtonKind::Tab { selected: self.options.get() == DetailOptions::Transport },
            DETAIL_OPTIONS => ButtonKind::Tool { selected: self.options.get() != DetailOptions::Overview, icon: Some(NavigationIcon::Options) },
            NEW_OPTIONS => ButtonKind::Tool { selected: false, icon: Some(NavigationIcon::Options) },
            TAB_SHARING => ButtonKind::Tab { selected: page == Page::Sharing },
            TAB_HOST_QUALITY => ButtonKind::Tab { selected: page == Page::HostQuality },
            TAB_BACKGROUND => ButtonKind::Tab { selected: page == Page::Background },
            TAB_ID_SHARING => ButtonKind::Tab { selected: matches!(page, Page::IdSharing | Page::IdSecurity) },
            TAB_KEYBOARD => ButtonKind::Preference { selected: page == Page::Keyboard, icon: NavigationIcon::Keyboard },
            TAB_DEFAULTS => ButtonKind::Preference { selected: page == Page::Defaults, icon: NavigationIcon::Options },
            TAB_PRIVACY => ButtonKind::Preference { selected: page == Page::Privacy, icon: NavigationIcon::Ready },
            TAB_UPDATES => ButtonKind::Preference { selected: page == Page::Updates, icon: NavigationIcon::Update },
            TAB_TAILSCALE => ButtonKind::Tab { selected: page == Page::Tailscale },
            TAB_ACCOUNT_LINES => ButtonKind::Tab { selected: page == Page::AccountLines },
            LINE_WEB | LINE_PREV | LINE_NEXT => ButtonKind::Secondary,
            id if account_lines::command(id).is_some() => ButtonKind::Secondary,
            CONNECT | NEW_CONNECTION_PAGE | UPDATE_ACTION | TAILSCALE_LOGIN | HEADSCALE_LOGIN | RETURN_CONNECTION | FINISH_MANAGING | ACCOUNT_LOGIN
            | ACCOUNT_CONNECT | ID_CONNECT | ID_LIST_ADD => ButtonKind::Primary,
            SHARE if self.sharing_requested.get() => ButtonKind::Danger,
            SHARE => ButtonKind::Primary,
            FORGET | ID_LIST_REMOVE | ID_VISIT_BLOCK => ButtonKind::Danger,
            COPY_CODE | NEW_CODE | UPDATE_NOTES | TAILSCALE_LOGOUT | HEADSCALE_LOGOUT | TAILSCALE_COPY | HEADSCALE_COPY | TAILSCALE_DISABLE
            | HEADSCALE_DISABLE | HEADSCALE_SAVE | CONTINUE_CONNECTION | HOST_SHOW_CODE | HOST_CODE_INFO | HOST_QR_CODE | CANCEL_CONNECTION | DETAIL_MENU
            | DETAIL_SETTINGS | OPEN_DEVICE | PRIVACY_SHARING | DIAGNOSTIC_EXPORT | ABOUT | MANAGE_RECORDS | AUTHORIZED_DEVICES | HOST_SESSION_TOOLS
            | RESTART_AS_ADMIN | ACCOUNT_PROBE | ACCOUNT_PIN | ACCOUNT_LINK_LOGIN | ACCOUNT_CODE_LOGIN | ACCOUNT_CANCEL_LOGIN | ACCOUNT_RENAME
            | ACCOUNT_REMOVE | ACCOUNT_ENROLL | ACCOUNT_LOOKUP | ACCOUNT_WEB | ACCOUNT_LOGOUT | ACCOUNT_REGISTER | ACCOUNT_RESET | ACCOUNT_FILES
            | ACCOUNT_MAPPING | ACCOUNT_NOTES | ID_OPEN | ID_CANCEL | ID_COPY_NID | ID_TOGGLE_CODE | ID_COPY_CODE | ID_REFRESH | ID_SET_FIXED
            | ID_CLEAR_FIXED | ID_MANAGE_LISTS | ID_POLICY_INFO | ID_LIST_REFRESH | ID_LIST_BACK | ID_VISIT_REPORT => ButtonKind::Secondary,
            ACCOUNT_TEAM | ACCOUNT_BOOK_EDIT | ACCOUNT_BOOK_GROUPS | SHARE_PASSWORD => ButtonKind::Secondary,
            OUTBOUND_PROXY | APP_LANGUAGE | BOOT_REPORTS | CLEAR_INCIDENT => ButtonKind::Secondary,
            MACHINE_DISABLE | MACHINE_RESERVE | MACHINE_DEVICE | MACHINE_LOOKUP | MACHINE_CONFIRM | MACHINE_REVOKE | MACHINE_UNATTENDED => {
                ButtonKind::Secondary
            }
            _ => return None,
        })
    }
}

#[cfg(test)]
mod localization_checks {
    use super::*;
    use windows::Win32::Foundation::SIZE;
    use windows::Win32::Graphics::Gdi::{GetDC, GetTextExtentPoint32W, ReleaseDC, RestoreDC, SaveDC, SelectObject};

    const LAYOUT_SCALES: [u32; 12] = [84, 96, 108, 120, 132, 144, 156, 168, 180, 192, 216, 240];

    fn fixture(dpi: u32, width: i32, height: i32) -> HWND {
        // Windows caps resizable frames to the physical monitor. A hidden
        // borderless surface can exercise larger synthetic client grids too.
        let parent = unsafe {
            CreateWindowExW(
                WINDOW_EX_STYLE(0),
                w!("STATIC"),
                w!("QuietDesk layout fixture"),
                WS_POPUP | WS_CLIPCHILDREN,
                0,
                0,
                832,
                492,
                None,
                None,
                None,
                None,
            )
        }
        .unwrap();
        let (w, h) = outer_size(parent, dpi, width, height);
        let mut rect = RECT::default();
        unsafe {
            SetWindowPos(parent, None, 0, 0, w, h, SWP_NOZORDER | SWP_NOACTIVATE).unwrap();
            GetClientRect(parent, &mut rect).unwrap();
        }
        assert_eq!((rect.right, rect.bottom), ((width * dpi as i32 + 48) / 96, (height * dpi as i32 + 48) / 96));
        parent
    }

    #[test]
    fn native_frame_fits_the_work_area_and_uses_the_measured_caption() {
        let window =
            unsafe { CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("QuietDesk frame fixture"), FRAME_STYLE, 0, 0, 480, 320, None, None, None, None) }
                .unwrap();
        let dpi = unsafe { windows::Win32::UI::HiDpi::GetDpiForWindow(window) };
        let mut rect = RECT::default();
        fit_initial_window(window, 96, (480, 300), (0, 0));
        unsafe { GetClientRect(window, &mut rect) }.unwrap();
        assert_eq!((rect.right, rect.bottom), (480, 300));
        fit_initial_window(window, dpi, (1056, 662), MINIMUM_CLIENT);
        unsafe { GetWindowRect(window, &mut rect) }.unwrap();
        let area = work_area(&rect).unwrap();
        assert!(rect.left >= area.left && rect.top >= area.top && rect.right <= area.right && rect.bottom <= area.bottom);
        let workspace = Workspace::new(window, dpi, 5908, "", false).unwrap();
        let mut limits = MINMAXINFO::default();
        workspace.min_size(&mut limits);
        assert!(limits.ptMinTrackSize.x <= area.right - area.left && limits.ptMinTrackSize.y <= area.bottom - area.top);
        placed_controls(&workspace, window, "real work area");
        unsafe { DestroyWindow(window) }.unwrap();
    }

    #[test]
    fn workspace_recovers_the_requested_scale_after_its_window_grows() {
        let window = fixture(96, 1248, 786);
        let workspace = Workspace::new(window, 192, 5908, "", false).unwrap();
        workspace.layout();
        assert_eq!(workspace.dpi.get(), 144);
        placed_controls(&workspace, window, "compact work area");
        unsafe { SetWindowPos(window, None, 0, 0, 1664, 984, SWP_NOZORDER | SWP_NOACTIVATE) }.unwrap();
        workspace.layout();
        assert_eq!(workspace.dpi.get(), 192);
        placed_controls(&workspace, window, "restored scale");
        unsafe { DestroyWindow(window) }.unwrap();
    }

    #[test]
    fn connection_card_and_sidebar_allow_space_for_navigation_labels() {
        for dpi in [96, 192] {
            let theme = Theme::new(dpi);
            let (left, _) = Workspace::columns(&theme, theme.scale(576), Page::Connection);
            let (_, sidebar) = Workspace::area_geometry(Area::Sidebar, &theme, theme.scale(832));
            assert!(left - theme.scale(20 + 43) >= theme.scale(125));
            assert!(sidebar - theme.scale(24 + 43) >= theme.scale(125));
        }
    }

    /// Every visible control with its rectangle in the fixture window, after checking that none is empty, leaves the window or covers another.
    fn placed_controls(workspace: &Workspace, parent: HWND, context: &str) -> Vec<(usize, RECT)> {
        let client = workspace.client_rect();
        let mut placed: Vec<(usize, RECT)> = Vec::new();
        for control in &workspace.controls {
            if unsafe { GetWindowLongPtrW(control.window, GWL_STYLE) } as u32 & WS_VISIBLE.0 == 0 {
                continue;
            }
            let mut rect = RECT::default();
            unsafe { GetWindowRect(control.window, &mut rect) }.unwrap();
            let mut corners = [POINT { x: rect.left, y: rect.top }, POINT { x: rect.right, y: rect.bottom }];
            unsafe { windows::Win32::Graphics::Gdi::MapWindowPoints(None, Some(parent), &mut corners) };
            let rect = RECT { left: corners[0].x, top: corners[0].y, right: corners[1].x, bottom: corners[1].y };
            let context = format!("control {} on {context}", control.id);
            assert!(rect.right > rect.left && rect.bottom > rect.top, "{context} is empty");
            assert!(
                rect.left >= 0 && rect.top >= 0 && rect.right <= client.right && rect.bottom <= client.bottom,
                "{context} leaves the window: {rect:?} vs {client:?}"
            );
            for (other, taken) in &placed {
                let apart = rect.right <= taken.left || taken.right <= rect.left || rect.bottom <= taken.top || taken.bottom <= rect.top;
                assert!(apart, "{context} overlaps control {other}: {rect:?} vs {taken:?}");
            }
            placed.push((control.id, rect));
        }
        placed
    }

    #[test]
    fn sharing_network_and_settings_pages_keep_their_controls_apart_at_the_smallest_window() {
        for (dpi, managed) in LAYOUT_SCALES.map(|dpi| (dpi, false)).into_iter().chain([(84, true), (96, true), (192, true)]) {
            let parent = fixture(dpi, 832, 492);
            let workspace = Workspace::new(parent, dpi, 5908, "", managed).unwrap();
            for signed_in in [false, true] {
                workspace.show_account(signed_in);
                workspace.show_account_lines([Visibility { row: true, copy: true, login: true, dismiss: true }; LINE_ROWS]);
                workspace.show_account_lines_controls(true, true);
                for page in [
                    Page::Sharing,
                    Page::HostQuality,
                    Page::Background,
                    Page::Tailscale,
                    Page::AccountLines,
                    Page::Keyboard,
                    Page::Defaults,
                    Page::Privacy,
                    Page::Updates,
                ] {
                    if page == Page::AccountLines && !signed_in {
                        continue;
                    }
                    workspace.select(page);
                    let controls = placed_controls(&workspace, parent, &format!("{} at {dpi} dpi, signed in {signed_in}, managed {managed}", page.crumb()));
                    if page.is_settings() {
                        let rects = SETTINGS_TABS.map(|id| controls.iter().find(|(key, _)| *key == id).unwrap().1);
                        let theme = workspace.theme.borrow();
                        let (left, width) = Workspace::page_geometry(&theme, workspace.client_rect().right);
                        assert!((rects[0].left + rects[3].right - 2 * left - width).abs() <= 1);
                        assert!(rects.iter().all(|rect| rect.top > theme.scale(34) && rect.bottom < theme.scale(84)));
                    }
                    if page == Page::Background {
                        for expected in [MACHINE_UNATTENDED, UNATTENDED_HINT] {
                            assert_eq!(controls.iter().any(|(id, _)| *id == expected), !managed);
                        }
                        for expected in [LOGIN_START, LOGIN_HINT] {
                            assert!(controls.iter().any(|(id, _)| *id == expected));
                        }
                    }
                }
                workspace.select(Page::Sharing);
                workspace.show_sharing_tailnet(true);
                let placed = placed_controls(&workspace, parent, &format!("Sharing with a tailnet summary at {dpi} dpi, signed in {signed_in}"));
                assert!(placed.iter().any(|(id, _)| *id == SHARING_TAILNET));
                assert!(!placed.iter().any(|(id, _)| *id == CODE_SAFETY));
                workspace.show_sharing_tailnet(false);
                let placed = placed_controls(&workspace, parent, &format!("Sharing without a tailnet summary at {dpi} dpi, signed in {signed_in}"));
                assert!(placed.iter().all(|(id, _)| *id != SHARING_TAILNET));
                for expected in [CODE_SAFETY, SHARING_DISPLAY, HOST_CODE, COPY_CODE, NEW_CODE, HOST_QR_CODE, AUTHORIZED_DEVICES] {
                    assert!(placed.iter().any(|(id, _)| *id == expected));
                }
                assert_eq!(placed.iter().any(|(id, _)| *id == ACCOUNT_DIRECT), signed_in);
            }
            unsafe { DestroyWindow(parent) }.unwrap();
        }
    }

    #[test]
    fn the_padding_inside_a_field_frame_belongs_to_its_control() {
        use windows::Win32::UI::Input::KeyboardAndMouse::EnableWindow;
        let parent = fixture(144, 832, 492);
        let workspace = Workspace::new(parent, 144, 5908, "", false).unwrap();
        workspace.show_devices(3, 3, false);
        let mut checked = (0, 0, 0);
        for page in [Page::Devices, Page::Connection, Page::Sharing, Page::IdConnect, Page::IdSecurity, Page::Account] {
            workspace.select(page);
            for control in &workspace.controls {
                let Some(frame) = control.frame.get() else { continue };
                if !unsafe { IsWindowEnabled(control.window) }.as_bool() {
                    continue;
                }
                let middle = POINT { x: (frame.left + frame.right) / 2, y: (frame.top + frame.bottom) / 2 };
                assert!(workspace.frame_margin(middle).is_none(), "the middle of control {} is its own window", control.id);
                for point in [POINT { x: frame.left + 1, ..middle }, POINT { x: frame.right - 2, ..middle }] {
                    let (found, inner) = workspace.frame_margin(point).unwrap_or_else(|| panic!("control {} leaves dead padding", control.id));
                    assert_eq!(found.id, control.id);
                    let (x, y) = nearest_inside(&inner, point);
                    assert!(contains(&inner, POINT { x, y }));
                }
                let read_only = matches!(control.kind, Kind::Edit { read_only: true, .. });
                assert_eq!(Workspace::editable(control), matches!(control.kind, Kind::Edit { .. }) && !read_only);
                match control.kind {
                    Kind::Edit { read_only: true, .. } => checked.1 += 1,
                    Kind::Edit { .. } => checked.0 += 1,
                    _ => checked.2 += 1,
                }
                unsafe {
                    let _ = EnableWindow(control.window, false);
                    assert!(workspace.frame_margin(POINT { x: frame.left + 1, ..middle }).is_none(), "disabled control {} takes clicks", control.id);
                    let _ = EnableWindow(control.window, true);
                }
            }
        }
        assert!(checked.0 > 0 && checked.2 > 0, "{checked:?}");
        assert!(workspace.frame_margin(POINT { x: 1, y: 1 }).is_none());
        unsafe { DestroyWindow(parent) }.unwrap();
    }

    #[test]
    fn device_connection_and_device_id_pages_keep_their_controls_apart_at_the_smallest_window() {
        for dpi in LAYOUT_SCALES {
            let parent = fixture(dpi, 832, 492);
            let workspace = Workspace::new(parent, dpi, 5908, "", false).unwrap();
            for (signed_in, devices, draft) in [(false, 0, false), (false, 3, true), (true, 0, true), (true, 3, false)] {
                workspace.show_account(signed_in);
                workspace.show_devices(devices, devices, false);
                workspace.set_draft_available(draft);
                let check = |page: Page, state: &str| {
                    assert!(workspace.page() == page, "{} is not shown", page.crumb());
                    placed_controls(&workspace, parent, &format!("{} ({state}) at {dpi} dpi, signed in {signed_in}, {devices} devices", page.crumb()));
                };
                for page in [Page::Devices, Page::ManageRecords, Page::DraftDisplay, Page::DraftTransport] {
                    workspace.select(page);
                    check(page, "");
                }
                workspace.select(Page::Detail);
                for (options, state) in [(DetailOptions::Overview, "overview"), (DetailOptions::Display, "display"), (DetailOptions::Transport, "transport")] {
                    workspace.set_detail_options(options);
                    check(Page::Detail, state);
                }
                workspace.select(Page::Connection);
                check(Page::Connection, "direct");
                workspace.set_tailscale_mode(true);
                check(Page::Connection, "tailscale");
                if signed_in {
                    workspace.set_synced_relay_mode();
                    check(Page::Connection, "account relay");
                    for account in [true, false] {
                        workspace.account_destination(account);
                        check(Page::Connection, "account destination");
                    }
                    for page in [Page::IdConnect, Page::IdSharing, Page::IdSecurity] {
                        workspace.select(page);
                        check(page, "");
                    }
                }
                workspace.set_tailscale_mode(false);
            }
            unsafe { DestroyWindow(parent) }.unwrap();
        }
    }

    #[test]
    fn detail_badge_tracks_the_saved_route_at_all_scales() {
        for dpi in LAYOUT_SCALES {
            let parent = fixture(dpi, 832, 492);
            let workspace = Workspace::new(parent, dpi, 5908, "", false).unwrap();
            workspace.select(Page::Detail);
            for route in ["地址直连", "账号自托管中继", "账号设备", "自建 Tailscale", "官方 Tailscale"] {
                workspace.set_detail_route(route);
                for id in [DETAIL_BADGE, DETAIL_ROUTE] {
                    let label = unsafe { GetDlgItem(Some(parent), id as i32) }.unwrap();
                    let mut text = [0; 64];
                    let length = unsafe { GetWindowTextW(label, &mut text) } as usize;
                    assert_eq!(String::from_utf16_lossy(&text[..length]), route);
                    if id == DETAIL_BADGE {
                        let mut rect = RECT::default();
                        let theme = workspace.theme.borrow();
                        let width = unsafe {
                            let dc = GetDC(Some(label));
                            let saved = SaveDC(dc);
                            SelectObject(dc, theme.font(FontRole::Small).into());
                            let width = Theme::button_text_width(dc, &mut text[..length]);
                            let _ = RestoreDC(dc, saved);
                            ReleaseDC(Some(label), dc);
                            GetClientRect(label, &mut rect).unwrap();
                            width
                        };
                        assert!(width + theme.scale(14) <= rect.right, "{route} clipped at {dpi} dpi");
                    }
                }
            }
            unsafe { DestroyWindow(parent) }.unwrap();
        }
    }

    #[test]
    fn cover_actions_are_native_centered_targets_and_leave_the_form_usable_when_resized() {
        for dpi in [84, 96, 132, 192, 240] {
            let parent = fixture(dpi, 832, 492);
            let workspace = Workspace::new(parent, dpi, 5908, "", false).unwrap();
            for (width, height) in [(832, 492), (832, 609), (832, 610), (1056, 662), (1250, 900), (832, 492)] {
                let (w, h) = outer_size(parent, dpi, width, height);
                unsafe { SetWindowPos(parent, None, 0, 0, w, h, SWP_NOZORDER | SWP_NOACTIVATE) }.unwrap();
                for page in [Page::Detail, Page::Devices, Page::Connection] {
                    workspace.select(page);
                    workspace.layout();
                    let rects = placed_controls(&workspace, parent, page.crumb());
                    let preview = workspace.preview_rect(&workspace.theme.borrow(), workspace.client_rect());
                    if page == Page::Connection && height < 610 {
                        assert!(preview.is_none());
                        assert!(matches!(workspace.button_kind(HOME_ID), Some(ButtonKind::Link)));
                        continue;
                    }
                    let (id, image) = preview.unwrap();
                    let (_, button) = rects.iter().find(|(control, _)| *control == id).unwrap();
                    assert!(matches!(workspace.button_kind(id), Some(ButtonKind::CoverAction)));
                    let handle = unsafe { GetDlgItem(Some(parent), id as i32) }.unwrap();
                    let mut region = RECT::default();
                    assert_eq!(unsafe { GetWindowRgnBox(handle, &mut region) }, COMPLEXREGION);
                    assert!((button.left + button.right - image.left - image.right).abs() <= 1);
                    assert!(button.top > image.top && button.bottom < image.bottom);
                    for (other, rect) in &rects {
                        if *other != id && rect.right > image.left && rect.left < image.right {
                            assert!(rect.bottom <= image.top || rect.top >= image.bottom, "{} covers the preview", other);
                        }
                    }
                }
            }
            workspace.select(Page::Devices);
            workspace.show_devices(0, 3, true);
            assert!(workspace.preview_rect(&workspace.theme.borrow(), workspace.client_rect()).is_none());
            assert!(matches!(workspace.button_kind(NEW_CONNECTION_PAGE), Some(ButtonKind::Primary)));
            unsafe { DestroyWindow(parent) }.unwrap();
        }
    }

    #[test]
    fn device_list_distinguishes_new_filtered_and_account_records() {
        for (width, height, dpi) in [(832, 492, 96), (1024, 620, 120), (1280, 740, 192)] {
            let parent = fixture(dpi, width, height);
            let workspace = Workspace::new(parent, dpi, 5908, "", false).unwrap();
            workspace.select(Page::Devices);
            for (total, searching, signed_in, expected) in
                [(0, false, false, L::empty_records), (2, true, false, L::empty_filtered_records), (2, false, true, L::grouped_records)]
            {
                workspace.show_account(signed_in);
                workspace.show_devices(0, total, searching);
                let placed = placed_controls(&workspace, parent, "empty device directory");
                let (area, _, _) = workspace.empty_records(&workspace.theme.borrow(), workspace.client_rect());
                for target in [EMPTY_DEVICES, EMPTY_TIP] {
                    let (_, label) = placed.iter().find(|(id, _)| *id == target).unwrap();
                    assert!(label.top > area.top && label.bottom < area.bottom);
                }
                let mut buffer = [0; 128];
                let label = unsafe { GetDlgItem(Some(parent), EMPTY_DEVICES as i32) }.unwrap();
                let length = unsafe { GetWindowTextW(label, &mut buffer) };
                assert_eq!(String::from_utf16_lossy(&buffer[..length as usize]), expected.text());
            }
            workspace.show_devices(1, 2, false);
            let placed = placed_controls(&workspace, parent, "populated device directory");
            assert!(placed.iter().any(|(id, _)| *id == DEVICE_TABLE));
            assert!(placed.iter().all(|(id, _)| !matches!(*id, EMPTY_DEVICES | EMPTY_TIP)));
            unsafe { DestroyWindow(parent) }.unwrap();
        }
    }

    #[test]
    fn home_tracks_routes_and_only_reports_a_bound_listener_as_active() {
        for (width, height, dpi) in [(832, 492, 120), (1056, 662, 144), (1600, 900, 192)] {
            let parent = fixture(dpi, width, height);
            let workspace = Workspace::new(parent, dpi, 5908, "", false).unwrap();
            assert!(workspace.page() == Page::Connection);
            for (requested, listening) in [(false, false), (true, false), (true, true), (true, false), (false, false)] {
                workspace.show_listener(requested, listening);
                assert_eq!(workspace.sharing_active.get(), listening);
                assert_eq!(matches!(workspace.button_kind(HOME_SHARE), Some(ButtonKind::Danger)), requested);
            }
            for signed_in in [true, false] {
                workspace.show_account(signed_in);
                for account in [true, false] {
                    workspace.account_destination(account);
                    let visible = placed_controls(&workspace, parent, "home");
                    let shown = |id| visible.iter().any(|(control, _)| *control == id);
                    assert!(shown(HOME_ID) && shown(HOME_SHARE) && shown(CONNECT));
                    assert_eq!(shown(SYNCED_RELAY_MODE), signed_in);
                    assert_eq!(shown(CODE), !account);
                    assert_eq!(shown(PORT), !account);
                    if signed_in {
                        workspace.set_synced_relay_mode();
                        let placed = placed_controls(&workspace, parent, "relay");
                        assert!(placed.iter().any(|(control, _)| *control == CODE));
                        assert!(!placed.iter().any(|(control, _)| *control == PORT));
                        workspace.set_tailscale_mode(false);
                    }
                }
            }
            unsafe { DestroyWindow(parent) }.unwrap();
        }
    }

    const ALL_PAGES: [Page; 19] = [
        Page::Devices,
        Page::ManageRecords,
        Page::Detail,
        Page::Connection,
        Page::DraftDisplay,
        Page::DraftTransport,
        Page::Sharing,
        Page::HostQuality,
        Page::Background,
        Page::Keyboard,
        Page::Defaults,
        Page::Privacy,
        Page::Updates,
        Page::Tailscale,
        Page::AccountLines,
        Page::Account,
        Page::IdConnect,
        Page::IdSharing,
        Page::IdSecurity,
    ];

    #[test]
    fn modifier_choices_fit_without_requiring_mac_symbol_fonts() {
        if let Ok(locale) = std::env::var("QUIETDESK_LOCALE_FIXTURE") {
            super::super::localization::initialize(&locale);
        }
        for dpi in LAYOUT_SCALES {
            let parent = fixture(dpi, 832, 492);
            let workspace = Workspace::new(parent, dpi, 5908, "", false).unwrap();
            workspace.select(Page::Keyboard);
            let theme = workspace.theme.borrow();
            for (id, choices) in [(PC_MODIFIERS, [L::pc_standard, L::pc_left_control]), (MAC_MODIFIERS, [L::mac_left_command, L::mac_standard])] {
                let combo = unsafe { GetDlgItem(Some(parent), id as i32) }.unwrap();
                for label in choices.map(L::text) {
                    let mut size = SIZE::default();
                    let mut rect = RECT::default();
                    unsafe {
                        let dc = GetDC(Some(combo));
                        let saved = SaveDC(dc);
                        SelectObject(dc, theme.font(FontRole::Body).into());
                        assert!(GetTextExtentPoint32W(dc, &label.encode_utf16().collect::<Vec<_>>(), &mut size).as_bool());
                        let _ = RestoreDC(dc, saved);
                        ReleaseDC(Some(combo), dc);
                        GetClientRect(combo, &mut rect).unwrap();
                    }
                    assert!(!label.contains(['⌃', '⌘', '⌥']));
                    assert!(size.cx + theme.scale(32) <= rect.right, "{label} clipped at {dpi} dpi");
                }
            }
            unsafe { DestroyWindow(parent) }.unwrap();
        }
    }

    #[test]
    fn every_button_is_wide_enough_for_its_label() {
        if let Ok(locale) = std::env::var("QUIETDESK_LOCALE_FIXTURE") {
            super::super::localization::initialize(&locale);
        }
        let mut clipped = Vec::new();
        for dpi in LAYOUT_SCALES {
            let parent = fixture(dpi, 832, 492);
            let workspace = Workspace::new(parent, dpi, 5908, "", false).unwrap();
            workspace.show_devices(3, 3, false);
            workspace.set_draft_available(true);
            for signed_in in [false, true] {
                workspace.show_account(signed_in);
                workspace.show_account_lines([Visibility { row: true, copy: true, login: true, dismiss: true }; LINE_ROWS]);
                workspace.show_account_lines_controls(true, true);
                for page in ALL_PAGES {
                    if !signed_in && matches!(page, Page::AccountLines | Page::IdConnect | Page::IdSharing | Page::IdSecurity) {
                        continue;
                    }
                    workspace.select(page);
                    let theme = workspace.theme.borrow();
                    for control in &workspace.controls {
                        // The record scope tabs are relabelled with their counts as soon as records load.
                        if !matches!(control.kind, Kind::Button)
                            || matches!(control.id, RECENT_SCOPE | ALL_SCOPE)
                            || unsafe { GetWindowLongPtrW(control.window, GWL_STYLE) } as u32 & WS_VISIBLE.0 == 0
                        {
                            continue;
                        }
                        let mut label = [0; 128];
                        let length = unsafe { GetWindowTextW(control.window, &mut label) } as usize;
                        let (role, icon) = match workspace.button_kind(control.id).unwrap() {
                            ButtonKind::Secondary => (FontRole::Body, 0),
                            ButtonKind::SidebarAction | ButtonKind::Navigation { icon: Some(_), .. } => (FontRole::Emphasis, 23),
                            ButtonKind::Tool { icon: Some(_), .. } => (FontRole::Emphasis, 20),
                            _ => (FontRole::Emphasis, 0),
                        };
                        let mut size = SIZE::default();
                        let mut rect = RECT::default();
                        unsafe {
                            let dc = GetDC(Some(control.window));
                            let saved = SaveDC(dc);
                            SelectObject(dc, theme.font(role).into());
                            let _ = GetTextExtentPoint32W(dc, &label[..length], &mut size);
                            let _ = RestoreDC(dc, saved);
                            ReleaseDC(Some(control.window), dc);
                            GetClientRect(control.window, &mut rect).unwrap();
                        }
                        let room = rect.right - theme.scale(20 + icon);
                        if size.cx > room {
                            clipped.push(format!(
                                "{dpi} dpi: {} ({}) on {} needs {} of {}",
                                control.id,
                                String::from_utf16_lossy(&label[..length]),
                                page.crumb(),
                                size.cx,
                                room
                            ));
                        }
                    }
                }
            }
            unsafe { DestroyWindow(parent) }.unwrap();
        }
        clipped.sort();
        clipped.dedup();
        assert!(clipped.is_empty(), "labels cut short:\n{}", clipped.join("\n"));
    }

    #[test]
    fn every_owner_drawn_button_has_a_drawing() {
        for managed in [false, true] {
            let parent = unsafe {
                CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("QuietDesk layout fixture"), FRAME_STYLE, 0, 0, 832, 492, None, None, None, None)
            }
            .unwrap();
            let workspace = Workspace::new(parent, 96, 5908, "", managed).unwrap();
            for control in &workspace.controls {
                if matches!(control.kind, Kind::Button) {
                    assert!(workspace.button_kind(control.id).is_some(), "button {} is created but never drawn", control.id);
                }
            }
            unsafe { DestroyWindow(parent) }.unwrap();
        }
    }

    #[test]
    fn account_cards_keep_their_controls_apart_at_the_smallest_window() {
        for dpi in LAYOUT_SCALES {
            let parent = fixture(dpi, 832, 492);
            let workspace = Workspace::new(parent, dpi, 5908, "", false).unwrap();
            let row = DeviceRow { name: "Fixture".into(), ..Default::default() };
            for (signed_in, rows, page) in
                [(false, 0, Page::Account), (true, 0, Page::Account), (true, 3, Page::Account), (true, 0, Page::Devices), (true, 3, Page::Devices)]
            {
                workspace.show_account(signed_in);
                for list in [ACCOUNT_MINE, ACCOUNT_DEVICES] {
                    workspace.set_account_rows(list, vec![row.clone(); rows]);
                }
                workspace.select(page);
                let placed = placed_controls(&workspace, parent, &format!("{} at {dpi} dpi, signed in {signed_in}, {rows} rows", page.crumb()));
                let shown = |id| placed.iter().any(|(placed, _)| *placed == id);
                let (list, empty) = if page == Page::Account { (ACCOUNT_DEVICES, ACCOUNT_DEVICES_EMPTY) } else { (ACCOUNT_MINE, ACCOUNT_MINE_EMPTY) };
                assert_eq!(shown(list), signed_in && rows != 0);
                assert_eq!(shown(empty), signed_in && rows == 0);
                if let Some((_, rect)) = placed.iter().find(|(id, _)| *id == list) {
                    assert!(rect.bottom - rect.top >= 2 * workspace.theme.borrow().scale(DEVICE_ROW_HEIGHT));
                }
            }
            unsafe { DestroyWindow(parent) }.unwrap();
        }
    }

    #[test]
    fn explicit_language_reaches_native_core_controls() {
        let Ok(locale) = std::env::var("QUIETDESK_LOCALE_FIXTURE") else { return };
        let (connect, share, control, network, update, notes) = match locale.as_str() {
            "en" => ("Connect to device", "Start sharing", "Allow keyboard and mouse control", "Networks", "Check for updates", "Release notes"),
            "zh-CN" => ("连接设备", "开始共享", "允许控制端操作键盘和鼠标", "网络与线路", "检查更新", "更新说明"),
            _ => panic!("unknown fixture language"),
        };
        super::super::localization::initialize(&locale);
        let parent = fixture(192, 980, 630);
        let workspace = Workspace::new(parent, 192, 5908, "", false).unwrap();
        for (page, id, expected) in [
            (Page::Connection, CONNECT, connect),
            (Page::Sharing, SHARE, share),
            (Page::Sharing, ALLOW_CONTROL, control),
            (Page::Devices, NAV_NETWORK, network),
            (Page::Updates, UPDATE_ACTION, update),
            (Page::Updates, UPDATE_NOTES, notes),
        ] {
            workspace.select(page);
            let child = unsafe { GetDlgItem(Some(parent), id as i32) }.unwrap();
            let mut text = [0; 128];
            let length = unsafe { GetWindowTextW(child, &mut text) } as usize;
            assert_eq!(String::from_utf16_lossy(&text[..length]), expected);
            let style = unsafe { GetWindowLongPtrW(child, GWL_STYLE) } as u32;
            assert_ne!(style & WS_TABSTOP.0, 0, "{expected}");
            if id == ALLOW_CONTROL {
                assert_ne!(style & BS_MULTILINE as u32, 0);
            }
        }
        unsafe { DestroyWindow(parent) }.unwrap();
    }

    #[test]
    fn banner_collapse_navigation_modal_and_detail_menu_anchor_stay_consistent() {
        let parent = fixture(96, 1056, 662);
        let workspace = Workspace::new(parent, 96, 5908, "", false).unwrap();
        workspace.enable_custom_chrome(true);
        workspace.show_devices(2, 2, false);

        // P1-12: Controlled banner and NEW_CONNECTION_PAGE never overlap on Devices page.
        workspace.select(Page::Devices);
        workspace.set_controlled_peer(Some("Remote PC".into()));
        let client = workspace.client_rect();
        let banner = workspace.banner_rect(&workspace.theme.borrow(), client).unwrap();
        let placed = placed_controls(&workspace, parent, "devices with controlled banner");
        let (_, new_conn) = placed.iter().find(|(id, _)| *id == NEW_CONNECTION_PAGE).unwrap();
        assert!(new_conn.top >= banner.bottom, "NEW_CONNECTION_PAGE {new_conn:?} overlaps banner {banner:?}");

        // P1-8: Overview detail menu anchor comes from custom topbar button rather than hidden 0x0 control.
        workspace.select(Page::Detail);
        workspace.set_detail_options(DetailOptions::Overview);
        let more = workspace.topbar_more_rect(&workspace.theme.borrow(), client).unwrap();
        assert!(more.right > more.left && more.bottom > more.top);
        assert!(workspace.detail_menu_screen_anchor().is_some());

        // P1-9 & P1-10: Collapsing banner immediately relayouts DETAIL_CONNECT and disables hidden disconnect area.
        let before = placed_controls(&workspace, parent, "detail before collapse");
        let (_, cta_before) = before.iter().find(|(id, _)| *id == DETAIL_CONNECT).unwrap();
        let disc_pt = POINT { x: banner.right - 90, y: banner.top + 12 };
        assert!(matches!(workspace.hit_test_chrome(disc_pt), Some(MainChromeAction::DisconnectControlled)));

        workspace.toggle_banner_collapsed();
        let after = placed_controls(&workspace, parent, "detail immediately after collapse");
        let (_, cta_after) = after.iter().find(|(id, _)| *id == DETAIL_CONNECT).unwrap();
        assert!(cta_after.top < cta_before.top, "CTA should move up immediately without a separate layout call");
        assert!(workspace.hit_test_chrome(disc_pt).is_none(), "collapsed banner must not hit DisconnectControlled");

        // P1-11: Navigating away closes the More Tools modal.
        workspace.set_more_tools_open(true);
        assert!(workspace.is_more_tools_open());
        workspace.select(Page::Sharing);
        assert!(!workspace.is_more_tools_open());

        // P1-13 & P1-14: Unavailable TopFiles, QuickFileTransfer, QuickPortMapping, Terminal, Screen Wall, Speed Test, and QuickLaunch do not fire actions.
        workspace.select(Page::Detail);
        workspace.set_detail_options(DetailOptions::Overview);
        workspace.show_account(false);
        workspace.set_file_grants_available(false);
        workspace.set_detail_account_tools_available(false);

        let top_files = workspace.topbar_icon_rects(&workspace.theme.borrow(), client)[0];
        let top_files_pt = POINT { x: (top_files.left + top_files.right) / 2, y: (top_files.top + top_files.bottom) / 2 };
        assert!(workspace.hit_test_chrome(top_files_pt).is_none());
        workspace.show_account(true);
        assert!(matches!(workspace.hit_test_chrome(top_files_pt), Some(MainChromeAction::TopFiles)));

        let (_, image) = workspace.preview_rect(&workspace.theme.borrow(), client).unwrap();
        let slot_w = (image.right - image.left) / 5;
        let slot_pt = |idx: i32| POINT { x: image.left + idx * slot_w + slot_w / 2, y: image.bottom + 24 };
        assert!(workspace.hit_test_chrome(slot_pt(0)).is_none(), "file transfer disabled for non-account detail record");
        assert!(matches!(workspace.hit_test_chrome(slot_pt(1)), Some(MainChromeAction::QuickViewOnly)));
        assert!(workspace.hit_test_chrome(slot_pt(2)).is_none(), "unimplemented terminal slot must be disabled");
        assert!(workspace.hit_test_chrome(slot_pt(3)).is_none(), "port mapping disabled for non-account detail record");
        assert!(matches!(workspace.hit_test_chrome(slot_pt(4)), Some(MainChromeAction::ToggleMoreTools)));

        let quick_launch_pt = POINT { x: (image.left + image.right) / 2, y: image.bottom + 48 + 60 };
        assert!(workspace.hit_test_chrome(quick_launch_pt).is_none(), "unimplemented quick launch card must not open new connection");

        workspace.set_detail_account_tools_available(true);
        assert!(matches!(workspace.hit_test_chrome(slot_pt(0)), Some(MainChromeAction::QuickFileTransfer)));
        assert!(matches!(workspace.hit_test_chrome(slot_pt(3)), Some(MainChromeAction::QuickPortMapping)));

        workspace.set_more_tools_open(true);
        let modal = workspace.more_tools_modal_rect(&workspace.theme.borrow(), client);
        let pad = workspace.theme.borrow().scale(18);
        let gap = workspace.theme.borrow().scale(10);
        let col_w = (modal.right - modal.left - 2 * pad - gap) / 2;
        let row_h = workspace.theme.borrow().scale(54);
        let start_y = modal.top + workspace.theme.borrow().scale(66);
        let tool_pt =
            |i: usize| POINT { x: modal.left + pad + (i % 2) as i32 * (col_w + gap) + col_w / 2, y: start_y + (i / 2) as i32 * (row_h + gap) + row_h / 2 };
        assert!(workspace.hit_test_chrome(tool_pt(0)).is_none(), "Screen Wall must be disabled");
        assert!(matches!(workspace.hit_test_chrome(tool_pt(1)), Some(MainChromeAction::MoreTool(1))));
        assert!(workspace.hit_test_chrome(tool_pt(4)).is_none(), "Speed Test must be disabled");
        assert!(matches!(workspace.hit_test_chrome(tool_pt(5)), Some(MainChromeAction::MoreTool(5))));

        workspace.set_more_tools_open(false);
        workspace.show_account(true);
        for collapsed in [false, true] {
            if workspace.banner_collapsed.get() != collapsed {
                workspace.toggle_banner_collapsed();
            }
            let banner = workspace.banner_rect(&workspace.theme.borrow(), client).unwrap();
            let sidebar = Workspace::sidebar_width(&workspace.theme.borrow(), client.right);
            for page in [Page::Sharing, Page::HostQuality, Page::Background, Page::IdSharing] {
                workspace.select(page);
                let placed = placed_controls(&workspace, parent, "sharing tabs with controlled banner");
                for (id, rect) in &placed {
                    if rect.left >= sidebar {
                        assert!(rect.top >= banner.bottom, "control {id} ({rect:?}) overlaps controlled banner {banner:?} on {}", page.crumb());
                    }
                }
            }
        }

        unsafe { DestroyWindow(parent) }.unwrap();
    }
}
