//! Native controls and layout for the QuietDesk workspace.

use super::account_lines::{self, Field, LINE_NEXT, LINE_PAGE_STATUS, LINE_PREV, LINE_PUBLIC_MODE, LINE_ROWS, LINE_WEB, TAB_ACCOUNT_LINES, Visibility};
use super::account_ui::*;
use super::localization::Message as L;

use super::device_table;
use super::util::{from_wide, wide};
use super::workspace_style::{ButtonKind, DeviceRow, FontRole, NavigationIcon, Surface, TextTone, Theme};
use std::cell::{Cell, RefCell};
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::MapWindowPoints;
use windows::Win32::Graphics::Gdi::{BeginPaint, EndPaint, HDC, InvalidateRect, PAINTSTRUCT, RDW_ALLCHILDREN, RDW_INVALIDATE, RedrawWindow};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::SystemServices::MK_LBUTTON;
use windows::Win32::System::SystemServices::{SS_CENTER, SS_ENDELLIPSIS, SS_NOPREFIX};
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
const INSPECTOR_WIDTH: i32 = 244;
const FORM_RAIL_WIDTH: i32 = 194;
const COLUMN_GAP: i32 = 13;
const ACCOUNT_MINE_EMPTY: usize = 1695;
const ACCOUNT_DEVICES_EMPTY: usize = 1696;
/// Height of the account device card on the devices page, which pushes the saved records down.
const ACCOUNT_DEVICES_SHIFT: i32 = 150;
const DEVICE_ROW_HEIGHT: i32 = 46;

pub(super) const APP_LANGUAGE: usize = 1370;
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
pub(super) const PREVIEW_CAPTION: usize = 1336;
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
    let mut rect = RECT { right: width * dpi as i32 / 96, bottom: height * dpi as i32 / 96, ..Default::default() };
    let _ = unsafe { AdjustWindowRectExForDpi(&mut rect, FRAME_STYLE, false, WINDOW_EX_STYLE(0), dpi) };
    rect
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
    Label(FontRole, Surface, TextTone),
    CenterLabel(FontRole, Surface, TextTone),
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
            Self::Label(font, ..) | Self::CenterLabel(font, ..) | Self::MultilineLabel(font, ..) => font,
            Self::Edit { code: true, .. } => FontRole::Code,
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
    sharing_tailnet: Cell<bool>,
    account_signed_in: Cell<bool>,
    account_destination: Cell<bool>,
    account_lines: Cell<[Visibility; LINE_ROWS]>,
    account_lines_public_mode: Cell<bool>,
    account_lines_paging: Cell<bool>,
    account_rows: RefCell<[Vec<DeviceRow>; 2]>,
    controls: Vec<Control>,
}

impl Workspace {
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
        let host_code = Edit { numeric: false, read_only: true, code: true };
        let port = port.to_string();

        add(
            Area::Sidebar,
            &[
                (sidebar_title, 0, "QuietDesk", 46, 17, -12, 27),
                (Button, NEW_CONNECTION, L::new_connection.text(), 12, 56, -12, 34),
                (Button, NAV_DEVICES, L::all_devices.text(), 8, 109, -8, 33),
                (Button, NAV_SHARING, L::sharing.text(), 8, 145, -8, 33),
                (Button, NAV_NETWORK, L::network.text(), 8, 181, -8, 33),
                (Button, NAV_SETTINGS, L::settings.text(), 8, 217, -8, 33),
                (Button, NAV_ACCOUNT, L::account.text(), 8, 253, -8, 33),
                (sidebar_hint, 0, L::recent_devices.text(), 16, 311, -12, 20),
                (sidebar_hint, EMPTY_RECENT, L::no_saved_devices.text(), 16, 347, -12, 22),
                (List, RECENT, "", 8, 337, -8, 104),
                (sidebar_hint, SHARING_SUMMARY, L::share_inactive.text(), 28, -28, -12, 20),
            ],
        )?;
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
                (small, ID_OPEN_REASON, L::sign_in_required.text(), 143, -50, -364, 22),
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
            Area::AccountSharing,
            &[(Check, ACCOUNT_DIRECT, "允许本账号设备直接连接", 14, 414, -14, 26), (Check, ACCOUNT_CONFIRM_DIRECT, "每次连接仍需本机确认", 14, 442, -14, 26)],
        )?;
        add(
            Area::DeviceList,
            &[
                (label, EMPTY_DEVICES, L::empty_filtered_records.text(), 16, 203, -16, 24),
                (Table, DEVICE_TABLE, "", 0, 175, 0, -69),
                (Button, OPEN_DEVICE, L::open_selected_device.text(), -164, -56, 164, 31),
            ],
        )?;
        add(
            Area::Page(ManageRecords),
            &[
                (title, 0, "管理连接记录", 0, 54, -110, 36),
                (subtitle, 0, "移除记录时会同时清除本机保存的配对码。", 0, 96, 0, 22),
                (Button, FINISH_MANAGING, "完成", -80, 59, 80, 32),
                (Button, FORGET, "移除选中记录…", 0, -56, 130, 31),
            ],
        )?;
        add(
            Area::Page(Detail),
            &[
                (title, DETAIL_HEADING, "设备详情", 0, 55, -208, 35),
                (subtitle, DETAIL_ENDPOINT, "", 0, 94, 0, 21),
                (Button, DETAIL_CONNECT, L::connect_device.text(), -192, 61, 150, 32),
                (Button, DETAIL_MENU, "…", -35, 61, 35, 32),
            ],
        )?;
        add(
            Area::Left(Detail),
            &[
                (section, 0, L::remote_desktop.text(), 14, 148, -14, 24),
                (CenterLabel(FontRole::Body, Surface::Preview, TextTone::Secondary), PREVIEW_CAPTION, "连接后在会话窗口显示远程桌面", 18, 0, -18, 24),
                (Button, DETAIL_EDIT, L::edit_connection.text(), 13, -67, 118, 30),
                (Button, DETAIL_OPTIONS, L::connection_options.text(), -117, -67, 103, 30),
            ],
        )?;
        add(
            Area::Overview,
            &[
                (section, 0, "连接概况", 14, 148, -14, 25),
                (small, 0, L::connection_mode.text(), 14, 188, -14, 19),
                (value, DETAIL_ROUTE, "", 14, 209, -14, 22),
                (small, 0, "连接端点", 14, 246, -14, 19),
                (code_label, DETAIL_INSPECTOR_ENDPOINT, "", 14, 267, -14, 22),
                (small, 0, "请求画质", 14, 304, -14, 19),
                (value, DETAIL_QUALITY, "", 14, 325, -14, 22),
                (small, 0, "配对记录", 14, 362, -14, 19),
                (value, DETAIL_CREDENTIAL, "", 14, 383, -14, 22),
                (Button, DETAIL_READY, "就绪状态", 14, -66, -14, 30),
            ],
        )?;
        add(
            Area::Options,
            &[
                (section, 0, L::connection_options.text(), 14, 148, -14, 25),
                (small, 0, "在相关设置中更改连接默认项", 14, 179, -14, 21),
                (Button, DETAIL_DISPLAY, "显示与输入", 10, 210, 103, 31),
                (Button, DETAIL_TRANSPORT, "传输", 117, 210, -10, 31),
                (value, DETAIL_OPTIONS_VALUE, "", 14, 270, -14, 25),
                (Button, DETAIL_SETTINGS, "打开连接默认项", 14, 319, -14, 30),
            ],
        )?;
        add(
            Area::Page(Connection),
            &[
                (title, DEVICE_HEADING, L::new_connection.text(), 0, 54, 0, 36),
                (subtitle, DEVICE_DETAIL, L::connection_hint.text(), 0, 94, 0, 22),
                (Button, NEW_OPTIONS, L::connection_options.text(), 14, -67, 104, 31),
                (Button, SYSTEM_CLIENT, L::external_protocol.text(), 126, -67, 152, 31),
                (Button, CANCEL_CONNECTION, L::cancel.text(), -192, -67, 79, 31),
                (Button, CONNECT, L::connect.text(), -104, -67, 89, 31),
            ],
        )?;
        add(
            Area::Left(Connection),
            &[
                (section, 0, L::connection_mode.text(), 14, 145, -14, 24),
                (Button, DIRECT_MODE, L::direct.text(), 10, 182, -10, 37),
                (Button, TAILNET_MODE, "Tailscale", 10, 227, -10, 37),
                (Button, SYNCED_RELAY_MODE, L::account_relay.text(), 10, 272, -10, 37),
                (Button, MANUAL_RELAY, L::manual_relay.text(), 10, 314, -10, 32),
                (Button, LAN_DISCOVER, L::lan_discover.text(), 10, 350, -10, 32),
                (Button, LAN_WAKE, L::lan_wake.text(), 10, 386, -10, 32),
            ],
        )?;
        add(
            Area::Right(Connection),
            &[
                (section, 0, L::connection_information.text(), 14, 145, -14, 25),
                (label, ENDPOINT_LABEL, L::address.text(), 14, 192, -112, 20),
                (entry, ADDRESS, "", 14, 217, -112, 31),
                (label, ACCOUNT_PORT_LABEL, L::port.text(), -96, 192, 80, 20),
                (port_entry, PORT, &port, -96, 217, 80, 31),
                (label, ACCOUNT_PAIRING_LABEL, L::pairing_code.text(), 14, 272, -14, 20),
                (code_entry, CODE, "", 14, 296, -14, 31),
                (small, CONNECTION_ROUTE_HINT, L::builtin_network_hint.text(), 14, 345, -14, 22),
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
                (title, 0, L::sharing.text(), 0, 88, -168, 36),
                (Button, RESTART_AS_ADMIN, L::restart_as_admin.text(), -160, 91, 160, 31),
                (Label(FontRole::Small, Surface::Canvas, privilege_tone), HOST_PRIVILEGE, L::privilege_standard_hint.text(), 0, 129, 0, 23),
                (value, HOST_STATUS, L::not_sharing.text(), 32, 165, -152, 22),
                (Check, HOST_LOCK_NEXT, L::lock_after.text(), 14, 189, -152, 26),
                (Button, SHARE, L::start_share.text(), -134, 173, 120, 31),
                (group, 0, L::connection_information.text(), 4, 229, 250, 20),
            ],
        )?;
        add(
            Area::Left(Sharing),
            &[
                (value, 0, L::listen_port.text(), 14, 265, -110, 22),
                (port_entry, HOST_PORT, &port, -100, 262, 86, 29),
                (value, 0, L::local_code.text(), 14, 307, -14, 22),
                (host_code, HOST_CODE, "", 14, 332, -83, 29),
                (Button, HOST_SHOW_CODE, L::show.text(), -75, 332, 61, 29),
                (Button, HOST_CODE_INFO, L::security_info.text(), 14, 379, 72, 29),
                (Button, HOST_QR_CODE, L::qr.text(), 93, 379, 124, 29),
            ],
        )?;
        add(
            Area::Right(Sharing),
            &[
                (group, 0, L::permissions.text(), 4, 229, -4, 20),
                (Check, ALLOW_CONTROL, L::allow_control.text(), 14, 258, -14, 34),
                (multiline, 0, L::allow_control_help.text(), 15, 292, -14, 35),
                (Button, HOST_SESSION_TOOLS, L::session_tools.text(), 140, 339, 116, 29),
                (Button, AUTHORIZED_DEVICES, L::authorized.text(), 14, 339, 118, 29),
                (Button, COPY_CODE, L::copy_code.text(), 14, 373, 118, 29),
                (Button, NEW_CODE, L::regenerate.text(), 140, 373, 116, 29),
            ],
        )?;
        add(Area::Left(Sharing), &[(multiline, SHARING_TAILNET, "", 14, 424, -14, 36)])?;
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
                (code_entry, ID_FIXED, "", 14, 435, -170, 28),
                (Button, ID_SET_FIXED, L::settings.text(), -162, 435, 71, 28),
                (Button, ID_CLEAR_FIXED, "清除", -85, 435, 71, 28),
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
        add(Area::Page(HostQuality), &[(title, 0, "默认画质", 0, 88, 0, 36), (subtitle, 0, "设置共享显示器与本机编码上限。", 0, 129, 0, 23)])?;
        add(
            Area::Page(HostQuality),
            &[
                (group, 0, "共享显示器", 4, 160, -4, 20),
                (value, 0, "选择要共享的屏幕", 14, 195, -288, 22),
                (Combo, SHARED_DISPLAY, "", -274, 193, -14, 240),
                (group, 0, "编码上限", 4, 242, -4, 20),
                (value, 0, "共享画质", 14, 277, -288, 22),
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
            ],
        )?;
        add(
            Area::NetworkTabs,
            &[
                (Button, TAB_TAILSCALE, "Tailscale", 0, 40, 101, 33),
                (Button, TAB_ACCOUNT_LINES, "账号线路", 105, 40, 105, 33),
                (Button, OPEN_SYNCED_RELAY, L::account_relay.text(), 214, 40, 105, 33),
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
                (Button, TAB_KEYBOARD, L::keyboard.text(), 0, 40, 157, 33),
                (Button, TAB_DEFAULTS, L::connection_defaults.text(), 159, 40, 175, 33),
                (Button, TAB_PRIVACY, L::privacy.text(), 336, 40, 78, 33),
                (Button, TAB_UPDATES, L::software_updates.text(), 416, 40, 165, 33),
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
                (Button, TAILSCALE_LOGIN, "登录官方网络", 14, 418, 114, 31),
                (Button, TAILSCALE_DISABLE, "停用", 130, 418, 48, 31),
                (Button, TAILSCALE_LOGOUT, "退出账号", 182, 418, -14, 31),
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
                (Button, HEADSCALE_LOGIN, "登录自建网络", 14, 418, 114, 31),
                (Button, HEADSCALE_DISABLE, "停用", 130, 418, 48, 31),
                (Button, HEADSCALE_LOGOUT, "退出账号", 182, 418, -14, 31),
            ],
        )?;
        add(Area::Page(Keyboard), &[(title, 0, "键盘与快捷键", 0, 88, 0, 36), (subtitle, 0, "按本机在远程连接中的角色设置修饰键。", 0, 129, 0, 23)])?;
        add(
            Area::Page(Keyboard),
            &[
                (group, 0, "作为控制端", 4, 160, -4, 20),
                (value, 0, "发往 Mac 的修饰键", 14, 195, -288, 22),
                (Combo, PC_MODIFIERS, "", -274, 193, -14, 240),
                (group, 0, "被 Mac 控制时", 4, 242, -4, 20),
                (value, 0, "在 Windows 中使用的修饰键", 14, 277, -288, 22),
                (Combo, MAC_MODIFIERS, "", -274, 275, -14, 240),
            ],
        )?;
        add(Area::Page(Defaults), &[(title, 0, "连接默认项", 0, 88, 0, 36), (subtitle, 0, "管理发起连接时的画质请求和重连方式。", 0, 129, 0, 23)])?;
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
                (subtitle, 0, "了解配对码存储方式和本机共享的访问设置。", 0, 129, 0, 23),
                (group, 0, "本机凭据", 4, 160, -4, 20),
                (value, 0, "配对码由当前 Windows 账户加密保护。", 14, 196, -151, 23),
                (Button, PRIVACY_SHARING, "打开本机共享", -137, 192, 123, 31),
                (Button, APP_LANGUAGE, L::language.text(), 178, 239, 190, 31),
                (Button, DIAGNOSTIC_EXPORT, "匿名诊断报告…", 14, 239, 153, 31),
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
            sharing_tailnet: Cell::new(false),
            account_signed_in: Cell::new(false),
            account_destination: Cell::new(false),
            account_lines: Cell::new([Visibility::default(); LINE_ROWS]),
            account_lines_public_mode: Cell::new(false),
            account_lines_paging: Cell::new(false),
            account_rows: RefCell::default(),
            controls,
        };
        workspace.update_fonts();
        workspace.apply_theme_colors();
        workspace.set_label(BREADCRUMB, Connection.crumb());
        for (id, hint) in [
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
            ConnectionMode::Tailnet => "Tailscale 地址",
            ConnectionMode::SyncedRelay => "中继设备标识（UUID）",
        };
        self.set_label(ENDPOINT_LABEL, label);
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

    pub(super) fn set_sharing_active(&self, active: bool) {
        if self.sharing_active.replace(active) != active {
            self.refresh_buttons();
            let _ = unsafe { InvalidateRect(Some(self.window), None, false) };
        }
    }

    fn refresh_buttons(&self) {
        for control in self.controls.iter().filter(|control| matches!(control.kind, Kind::Button)) {
            let _ = unsafe { InvalidateRect(Some(control.window), None, false) };
        }
    }

    pub(super) fn select(&self, page: Page) {
        if self.page.replace(page) == page {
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

    pub(super) fn account_destination(&self, account: bool) {
        if self.account_destination.replace(account) != account {
            self.layout();
        }
    }

    pub(super) fn set_draft_available(&self, available: bool) {
        if self.draft_available.replace(available) != available && self.page.get() == Page::Devices {
            self.layout();
        }
    }

    pub(super) fn show_devices(&self, visible: usize, total: usize) {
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
                let height = self.theme.borrow().scale(if matches!(control.kind, Kind::List) { 34 } else { DEVICE_ROW_HEIGHT });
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
        self.dpi.set(dpi);
        let old = self.theme.replace(Theme::new(dpi));
        self.update_fonts();
        drop(old);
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
        self.layout();
    }

    pub(super) fn min_size(&self, info: &mut MINMAXINFO) {
        let frame = window_frame(self.dpi.get(), 832, 492);
        info.ptMinTrackSize = POINT { x: frame.right - frame.left, y: frame.bottom - frame.top };
    }

    fn client_rect(&self) -> RECT {
        let mut rect = RECT::default();
        let _ = unsafe { GetClientRect(self.window, &mut rect) };
        rect
    }

    fn page_geometry(theme: &Theme, client_width: i32) -> (i32, i32) {
        let left = theme.scale(SIDEBAR_WIDTH + PAGE_MARGIN);
        (left, (client_width - left - theme.scale(PAGE_MARGIN)).max(0))
    }

    fn columns(theme: &Theme, width: i32, page: Page) -> (i32, i32) {
        let gap = theme.scale(COLUMN_GAP);
        let left = match page {
            Page::Connection => theme.scale(FORM_RAIL_WIDTH),
            Page::Detail => width - gap - theme.scale(INSPECTOR_WIDTH),
            _ => (width - gap) / 2,
        }
        .max(0);
        (left, (width - left - gap).max(0))
    }

    fn area_geometry(area: Area, theme: &Theme, client_width: i32) -> (i32, i32) {
        let (left, width) = Self::page_geometry(theme, client_width);
        match area {
            Area::Sidebar => (0, theme.scale(SIDEBAR_WIDTH)),
            Area::Left(page) => (left, Self::columns(theme, width, page).0),
            Area::AccountSharing => Self::area_geometry(Area::Right(Page::Sharing), theme, client_width),
            Area::Right(page) => {
                let (first, second) = Self::columns(theme, width, page);
                (left + first + theme.scale(COLUMN_GAP), second)
            }
            Area::Overview | Area::Options => {
                let (first, second) = Self::columns(theme, width, Page::Detail);
                (left + first + theme.scale(COLUMN_GAP), second)
            }
            _ => (left, width),
        }
    }

    fn preview_rect(theme: &Theme, client: RECT) -> RECT {
        let (left, width) = Self::area_geometry(Area::Left(Page::Detail), theme, client.right);
        let margin = theme.scale(12);
        RECT { left: left + margin, top: theme.scale(180), right: left + width - margin, bottom: client.bottom - theme.scale(86) }
    }

    pub(super) fn layout(&self) {
        let client = self.client_rect();
        let page = self.page.get();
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
                    PORT | ACCOUNT_PORT_LABEL => !self.account_destination.get() && self.connection_mode.get() != ConnectionMode::SyncedRelay,
                    CODE | ACCOUNT_PAIRING_LABEL => !self.account_destination.get(),
                    CONNECTION_ROUTE_HINT => self.connection_mode.get() != ConnectionMode::SyncedRelay,
                    SHARING_TAILNET => self.sharing_tailnet.get(),
                    RECENT => self.record_count.get() != 0,
                    DEVICE_TABLE | OPEN_DEVICE => self.device_count.get() != 0,
                    EMPTY_RECENT => self.record_count.get() == 0,
                    EMPTY_DEVICES => self.device_count.get() == 0,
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
                control.frame.set(None);
                let _ = unsafe { ShowWindow(control.window, SW_HIDE) };
                continue;
            }
            let (x, y, width, height) = {
                let theme = self.theme.borrow();
                let (left, extent) = Self::area_geometry(control.area, &theme, client.right);
                let (x, mut y, width, height) = control.bounds;
                if signed_in && page == Page::Devices && y >= 128 && matches!(control.area, Area::Page(Page::Devices) | Area::DeviceList) {
                    y += ACCOUNT_DEVICES_SHIFT;
                }
                let x = if x < 0 { extent + theme.scale(x) } else { theme.scale(x) };
                let y = if control.id == PREVIEW_CAPTION {
                    let preview = Self::preview_rect(&theme, client);
                    (preview.top + preview.bottom) / 2 + theme.scale(48)
                } else if y < 0 {
                    client.bottom + theme.scale(y)
                } else {
                    theme.scale(y)
                };
                let width = if control.id == ADDRESS && self.connection_mode.get() == ConnectionMode::SyncedRelay {
                    extent - x - theme.scale(14)
                } else if width <= 0 {
                    extent + theme.scale(width) - x
                } else {
                    theme.scale(width)
                };
                let height = if height <= 0 { client.bottom + theme.scale(height) - y } else { theme.scale(height) };
                let (x, width, height) = (left + x, width.max(0), height.max(0));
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
                let _ = SetWindowPos(control.window, None, x, y, width, height, SWP_NOACTIVATE | SWP_NOZORDER | SWP_SHOWWINDOW);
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
        let _ = unsafe { InvalidateRect(Some(self.window), None, false) };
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

    pub(super) fn paint(&self) {
        let mut paint = PAINTSTRUCT::default();
        let dc = unsafe { BeginPaint(self.window, &mut paint) };
        let theme = self.theme.borrow();
        let client = self.client_rect();
        theme.fill(dc, &client, Surface::Canvas);
        let sidebar = theme.scale(SIDEBAR_WIDTH);
        theme.fill(dc, &RECT { right: sidebar, bottom: client.bottom, ..Default::default() }, Surface::Sidebar);
        theme.fill(dc, &RECT { left: sidebar - 1, right: sidebar, bottom: client.bottom, ..Default::default() }, Surface::Hairline);
        theme.app_mark(dc, theme.scale(15), theme.scale(17));
        theme.sharing_indicator(dc, theme.scale(15), client.bottom - theme.scale(24), self.sharing_active.get());
        for line in [theme.scale(261), client.bottom - theme.scale(43)] {
            theme.fill(dc, &RECT { left: theme.scale(13), top: line, right: sidebar - theme.scale(13), bottom: line + 1 }, Surface::Hairline);
        }
        let (left, width) = Self::page_geometry(&theme, client.right);
        let page = self.page.get();
        let header = theme.scale(34);
        theme.fill(dc, &RECT { left: sidebar, right: client.right, bottom: header, ..Default::default() }, Surface::Card);
        theme.fill(dc, &RECT { left: sidebar, top: header, right: client.right, bottom: header + 1 }, Surface::Hairline);
        if page.is_sharing() || page.is_settings() || page.is_network() {
            let top = theme.scale(73);
            theme.fill(dc, &RECT { left, top, right: left + width, bottom: top + 1 }, Surface::Hairline);
        }
        let box_at = |area, top, bottom| {
            let (left, width) = Self::area_geometry(area, &theme, client.right);
            theme.card(dc, &RECT { left, top, right: left + width, bottom });
        };
        let full = |top, bottom| box_at(Area::Page(page), theme.scale(top), theme.scale(bottom));
        let columns = |top, bottom| {
            for area in [Area::Left(page), Area::Right(page)] {
                box_at(area, theme.scale(top), theme.scale(bottom));
            }
        };
        let rule_in = |area, y| {
            let (left, width) = Self::area_geometry(area, &theme, client.right);
            let (top, margin) = (theme.scale(y), theme.scale(14));
            theme.fill(dc, &RECT { left: left + margin, top, right: left + width - margin, bottom: top + 1 }, Surface::Hairline);
        };
        let rule = |y| rule_in(Area::Page(page), y);
        let signed_in = self.account_signed_in.get();
        let records = if signed_in && page == Page::Devices { ACCOUNT_DEVICES_SHIFT } else { 0 };
        if records != 0 {
            full(122, 268);
        }
        match page {
            Page::Devices | Page::ManageRecords if self.device_count.get() == 0 => full(175 + records, 248 + records),
            Page::Devices | Page::ManageRecords => {}
            Page::Detail => {
                for area in [Area::Left(page), Area::Right(page)] {
                    box_at(area, theme.scale(132), client.bottom - theme.scale(25));
                }
                theme.device_preview(dc, &Self::preview_rect(&theme, client));
                let (left, width) = Self::area_geometry(Area::Right(page), &theme, client.right);
                for y in [180, 238, 296, 354] {
                    if self.options.get() == DetailOptions::Overview {
                        let top = theme.scale(y);
                        let margin = theme.scale(14);
                        theme.fill(dc, &RECT { left: left + margin, top, right: left + width - margin, bottom: top + 1 }, Surface::Hairline);
                    }
                }
            }
            Page::Connection => {
                for area in [Area::Left(page), Area::Right(page)] {
                    box_at(area, theme.scale(128), client.bottom - theme.scale(85));
                }
                box_at(Area::Page(page), client.bottom - theme.scale(79), client.bottom - theme.scale(23));
            }
            Page::DraftDisplay | Page::DraftTransport => full(198, 242),
            Page::Sharing => {
                full(156, 222);
                theme.sharing_indicator(dc, left + theme.scale(15), theme.scale(177), self.sharing_active.get());
                let tailnet = self.sharing_tailnet.get();
                box_at(Area::Left(page), theme.scale(252), theme.scale(if tailnet { 466 } else { 418 }));
                box_at(Area::Right(page), theme.scale(252), theme.scale(if signed_in { 474 } else { 408 }));
                rule_in(Area::Left(page), 299);
                rule_in(Area::Left(page), 369);
                if tailnet {
                    rule_in(Area::Left(page), 416);
                }
                rule_in(Area::Right(page), 331);
                if signed_in {
                    rule_in(Area::Right(page), 408);
                }
            }
            Page::HostQuality | Page::Keyboard | Page::Defaults => {
                full(184, 228);
                full(266, 310);
            }
            Page::Background => full(184, 228),
            Page::Privacy => {
                full(184, 278);
                rule(231);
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
                box_at(Area::Page(page), theme.scale(200), client.bottom - theme.scale(100));
                box_at(Area::Page(page), client.bottom - theme.scale(93), client.bottom - theme.scale(14));
            }
            Page::Account => {
                full(142, 246);
                full(252, 434);
            }
        }
        self.paint_field_frames(dc, &theme);
        unsafe {
            let _ = EndPaint(self.window, &paint);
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
            Some(Kind::Label(_, surface, tone) | Kind::CenterLabel(_, surface, tone) | Kind::MultilineLabel(_, surface, tone)) => (surface, tone),
            Some(Kind::List) => (Surface::Sidebar, TextTone::Ink),
            Some(Kind::DeviceList) => (Surface::Card, TextTone::Ink),
            Some(Kind::Edit { read_only: true, .. }) => (Surface::Inset, TextTone::Ink),
            _ => (Surface::Card, TextTone::Ink),
        };
        LRESULT(self.theme.borrow().control_colors(dc, surface, tone).0 as isize)
    }

    pub(super) fn draw_item(&self, item: &DRAWITEMSTRUCT) -> bool {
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
        self.theme.borrow().draw_button(item, button);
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
            DIRECT_MODE => nav(self.connection_mode.get() == ConnectionMode::Direct, Some(NavigationIcon::Devices)),
            TAILNET_MODE => nav(self.tailscale_mode(), Some(NavigationIcon::Network)),
            SYNCED_RELAY_MODE => nav(self.connection_mode.get() == ConnectionMode::SyncedRelay, Some(NavigationIcon::Network)),
            OPEN_SYNCED_RELAY => ButtonKind::Secondary,
            RECENT_SCOPE => ButtonKind::Tab { selected: !self.all_records.get() },
            ALL_SCOPE => ButtonKind::Tab { selected: self.all_records.get() },
            DRAFT_DISPLAY => ButtonKind::Tab { selected: page == Page::DraftDisplay },
            DRAFT_TRANSPORT => ButtonKind::Tab { selected: page == Page::DraftTransport },
            DETAIL_READY => ButtonKind::Tool { selected: false, icon: Some(NavigationIcon::Ready) },
            DETAIL_DISPLAY => ButtonKind::Tab { selected: self.options.get() == DetailOptions::Display },
            DETAIL_TRANSPORT => ButtonKind::Tab { selected: self.options.get() == DetailOptions::Transport },
            DETAIL_OPTIONS => ButtonKind::Tool { selected: self.options.get() != DetailOptions::Overview, icon: Some(NavigationIcon::Options) },
            NEW_OPTIONS => ButtonKind::Tool { selected: false, icon: Some(NavigationIcon::Options) },
            TAB_SHARING => ButtonKind::Tab { selected: page == Page::Sharing },
            TAB_HOST_QUALITY => ButtonKind::Tab { selected: page == Page::HostQuality },
            TAB_BACKGROUND => ButtonKind::Tab { selected: page == Page::Background },
            TAB_ID_SHARING => ButtonKind::Tab { selected: matches!(page, Page::IdSharing | Page::IdSecurity) },
            TAB_KEYBOARD => ButtonKind::Tab { selected: page == Page::Keyboard },
            TAB_DEFAULTS => ButtonKind::Tab { selected: page == Page::Defaults },
            TAB_PRIVACY => ButtonKind::Tab { selected: page == Page::Privacy },
            TAB_UPDATES => ButtonKind::Tab { selected: page == Page::Updates },
            TAB_TAILSCALE => ButtonKind::Tab { selected: page == Page::Tailscale },
            TAB_ACCOUNT_LINES => ButtonKind::Tab { selected: page == Page::AccountLines },
            LINE_WEB | LINE_PREV | LINE_NEXT => ButtonKind::Secondary,
            id if account_lines::command(id).is_some() => ButtonKind::Secondary,
            CONNECT | DETAIL_CONNECT | NEW_CONNECTION_PAGE | UPDATE_ACTION | TAILSCALE_LOGIN | HEADSCALE_LOGIN | RETURN_CONNECTION | FINISH_MANAGING
            | ACCOUNT_LOGIN | ACCOUNT_CONNECT | ID_CONNECT | ID_LIST_ADD => ButtonKind::Primary,
            SHARE if self.sharing_active.get() => ButtonKind::Danger,
            SHARE => ButtonKind::Primary,
            FORGET | ID_LIST_REMOVE | ID_VISIT_BLOCK => ButtonKind::Danger,
            COPY_CODE | NEW_CODE | UPDATE_NOTES | TAILSCALE_LOGOUT | HEADSCALE_LOGOUT | TAILSCALE_COPY | HEADSCALE_COPY | TAILSCALE_DISABLE
            | HEADSCALE_DISABLE | HEADSCALE_SAVE | CONTINUE_CONNECTION | HOST_SHOW_CODE | HOST_CODE_INFO | HOST_QR_CODE | CANCEL_CONNECTION | DETAIL_EDIT
            | DETAIL_MENU | DETAIL_SETTINGS | OPEN_DEVICE | PRIVACY_SHARING | DIAGNOSTIC_EXPORT | ABOUT | MANAGE_RECORDS | AUTHORIZED_DEVICES
            | SYSTEM_CLIENT | HOST_SESSION_TOOLS | RESTART_AS_ADMIN | ACCOUNT_PROBE | ACCOUNT_PIN | ACCOUNT_LINK_LOGIN | ACCOUNT_CODE_LOGIN
            | ACCOUNT_CANCEL_LOGIN | ACCOUNT_RENAME | ACCOUNT_REMOVE | ACCOUNT_ENROLL | ACCOUNT_LOOKUP | ACCOUNT_WEB | ACCOUNT_LOGOUT | ACCOUNT_REGISTER
            | ACCOUNT_RESET | ACCOUNT_FILES | ACCOUNT_MAPPING | ACCOUNT_NOTES | ID_OPEN | ID_CANCEL | ID_COPY_NID | ID_TOGGLE_CODE | ID_COPY_CODE
            | ID_REFRESH | ID_SET_FIXED | ID_CLEAR_FIXED | ID_MANAGE_LISTS | ID_POLICY_INFO | ID_LIST_REFRESH | ID_LIST_BACK | ID_VISIT_REPORT => {
                ButtonKind::Secondary
            }
            ACCOUNT_TEAM | ACCOUNT_BOOK_EDIT | ACCOUNT_BOOK_GROUPS => ButtonKind::Secondary,
            OUTBOUND_PROXY | APP_LANGUAGE | MANUAL_RELAY | LAN_DISCOVER | LAN_WAKE => ButtonKind::Secondary,
            MACHINE_DISABLE | MACHINE_RESERVE | MACHINE_DEVICE | MACHINE_LOOKUP | MACHINE_CONFIRM | MACHINE_REVOKE => ButtonKind::Secondary,
            _ => return None,
        })
    }
}

#[cfg(test)]
mod localization_checks {
    use super::*;
    use windows::Win32::Foundation::SIZE;
    use windows::Win32::Graphics::Gdi::{GetDC, GetTextExtentPoint32W, ReleaseDC, RestoreDC, SaveDC, SelectObject};

    #[test]
    fn connection_rail_and_sidebar_allow_space_for_navigation_labels() {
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
            assert!(rect.left >= 0 && rect.top >= 0 && rect.right <= client.right && rect.bottom <= client.bottom, "{context} leaves the window");
            for (other, taken) in &placed {
                let apart = rect.right <= taken.left || taken.right <= rect.left || rect.bottom <= taken.top || taken.bottom <= rect.top;
                assert!(apart, "{context} overlaps control {other}");
            }
            placed.push((control.id, rect));
        }
        placed
    }

    #[test]
    fn sharing_network_and_settings_pages_keep_their_controls_apart_at_the_smallest_window() {
        for (dpi, managed) in [(96, false), (144, false), (192, false), (96, true), (192, true)] {
            let frame = window_frame(dpi, 832, 492);
            let (width, height) = (frame.right - frame.left, frame.bottom - frame.top);
            let parent = unsafe {
                CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("QuietDesk layout fixture"), FRAME_STYLE, 0, 0, width, height, None, None, None, None)
            }
            .unwrap();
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
                    placed_controls(&workspace, parent, &format!("{} at {dpi} dpi, signed in {signed_in}, managed {managed}", page.crumb()));
                }
                workspace.select(Page::Sharing);
                workspace.show_sharing_tailnet(true);
                let placed = placed_controls(&workspace, parent, &format!("Sharing with a tailnet summary at {dpi} dpi, signed in {signed_in}"));
                assert!(placed.iter().any(|(id, _)| *id == SHARING_TAILNET));
                workspace.show_sharing_tailnet(false);
                let placed = placed_controls(&workspace, parent, &format!("Sharing without a tailnet summary at {dpi} dpi, signed in {signed_in}"));
                assert!(placed.iter().all(|(id, _)| *id != SHARING_TAILNET));
            }
            unsafe { DestroyWindow(parent) }.unwrap();
        }
    }

    #[test]
    fn the_padding_inside_a_field_frame_belongs_to_its_control() {
        let frame = window_frame(144, 832, 492);
        use windows::Win32::UI::Input::KeyboardAndMouse::EnableWindow;
        let (width, height) = (frame.right - frame.left, frame.bottom - frame.top);
        let parent = unsafe {
            CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("QuietDesk layout fixture"), FRAME_STYLE, 0, 0, width, height, None, None, None, None)
        }
        .unwrap();
        let workspace = Workspace::new(parent, 144, 5908, "", false).unwrap();
        workspace.show_devices(3, 3);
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
        for dpi in [96, 144, 192] {
            let frame = window_frame(dpi, 832, 492);
            let (width, height) = (frame.right - frame.left, frame.bottom - frame.top);
            let parent = unsafe {
                CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("QuietDesk layout fixture"), FRAME_STYLE, 0, 0, width, height, None, None, None, None)
            }
            .unwrap();
            let workspace = Workspace::new(parent, dpi, 5908, "", false).unwrap();
            for (signed_in, devices, draft) in [(false, 0, false), (false, 3, true), (true, 0, true), (true, 3, false)] {
                workspace.show_account(signed_in);
                workspace.show_devices(devices, devices);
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
    fn every_button_is_wide_enough_for_its_label() {
        for dpi in [96, 144, 192] {
            let frame = window_frame(dpi, 832, 492);
            let (width, height) = (frame.right - frame.left, frame.bottom - frame.top);
            let parent = unsafe {
                CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("QuietDesk layout fixture"), FRAME_STYLE, 0, 0, width, height, None, None, None, None)
            }
            .unwrap();
            let workspace = Workspace::new(parent, dpi, 5908, "", false).unwrap();
            workspace.show_devices(3, 3);
            workspace.set_draft_available(true);
            let mut clipped = Vec::new();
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
                                "{} ({}) on {}: needs {} of {}",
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
            clipped.sort();
            clipped.dedup();
            assert!(
                clipped.is_empty(),
                "labels cut short at {dpi} dpi:
{}",
                clipped.join(
                    "
"
                )
            );
        }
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
        for dpi in [96, 144, 192] {
            let frame = window_frame(dpi, 832, 492);
            let (width, height) = (frame.right - frame.left, frame.bottom - frame.top);
            let parent = unsafe {
                CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("QuietDesk layout fixture"), FRAME_STYLE, 0, 0, width, height, None, None, None, None)
            }
            .unwrap();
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
            "en" => ("Connect", "Start sharing", "Allow keyboard and mouse control", "Networks", "Check for updates", "Release notes"),
            "zh-CN" => ("连接", "开始共享", "允许控制端操作键盘和鼠标", "网络与线路", "检查更新", "更新说明"),
            _ => panic!("unknown fixture language"),
        };
        super::super::localization::initialize(&locale);
        let frame = window_frame(192, 980, 630);
        let parent = unsafe {
            CreateWindowExW(
                WINDOW_EX_STYLE(0),
                w!("STATIC"),
                w!("QuietDesk locale fixture"),
                FRAME_STYLE,
                0,
                0,
                frame.right - frame.left,
                frame.bottom - frame.top,
                None,
                None,
                None,
                None,
            )
        }
        .unwrap();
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
}
