use super::super::localization::Message as L;
use super::super::settings::{PROFESSIONAL_QUALITY, SESSION_QUALITY_PRESETS, VIEWER_QUALITIES};
use super::super::util::wide;
use super::super::workspace_style::{ButtonKind, FontRole, NavigationIcon, Surface, TextTone, Theme};
use quietdesk_core::messages::VideoStreamState;
use std::cell::Cell;
use std::rc::Rc;
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Direct2D::Common::{D2D_RECT_F, D2D1_COLOR_F};
use windows::Win32::Graphics::Direct2D::{
    D2D1_DC_INITIALIZE_MODE_COPY, D2D1_ROUNDED_RECT, ID2D1GdiInteropRenderTarget, ID2D1HwndRenderTarget, ID2D1SolidColorBrush,
};
use windows::Win32::Graphics::Gdi::{GetDC, GetTextExtentPoint32W, HBRUSH, HDC, InvalidateRect, ReleaseDC, SelectObject};
use windows::Win32::UI::Controls::DRAWITEMSTRUCT;
use windows::Win32::UI::Input::KeyboardAndMouse::EnableWindow;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{Interface, PCWSTR, w};

pub(super) const MENU_FULL_SCREEN: usize = 100;
pub(super) const MENU_SEND_CLIPBOARD: usize = 101;
pub(super) const MENU_REQUEST_CLIPBOARD: usize = 102;
pub(super) const MENU_DISCONNECT: usize = 103;
pub(super) const RETRY_NOW: usize = 104;
pub(super) const CANCEL_RETRY: usize = 105;
pub(super) const MENU_CAPS_ACTIONS: usize = 106;
pub(super) const MENU_RELATIVE_MOUSE: usize = 107;
pub(super) const MENU_AUTO_CLIPBOARD: usize = 108;
pub(super) const MENU_REMOTE_AUDIO: usize = 109;
pub(super) const TOOL_DISPLAY: usize = 110;
pub(super) const TOOL_QUALITY: usize = 111;
const TOOL_CLIPBOARD: usize = 112;
pub(super) const TOOL_MORE: usize = 113;
const TOOL_SETTINGS: usize = 114;
pub(super) const MENU_RELEASE: usize = 115;
pub(super) const MENU_PORT_MAPPING: usize = 116;
pub(super) const MENU_EXTENSIONS: usize = 117;
pub(super) const MENU_PDF_PRINT: usize = 118;
pub(super) const MENU_ANNOTATE: usize = 135;
pub(super) const MENU_CLEAR_ANNOTATION: usize = 136;
pub(super) const MENU_TALK: usize = 137;
pub(super) const MENU_LISTEN: usize = 138;
pub(super) const MENU_GAMEPAD: usize = 139;
pub(super) const MENU_REQUEST_CONTROL: usize = 140;
pub(super) const MENU_WITHDRAW_CONTROL: usize = 141;
pub(super) const MENU_SCREENSHOT: usize = 142;
pub(super) const TOOL_INPUT: usize = 143;
pub(super) const MENU_QUALITY: usize = 200;
pub(super) const MENU_PRESET: usize = 210;
pub(super) const MENU_SCENARIO: usize = 220;
pub(super) const QUALITY_FEEDBACK: usize = 230;
pub(super) const MENU_DISPLAY: usize = 300;
pub(super) const MENU_DISPLAY_WINDOW: usize = 320;
pub(super) const MENU_DISPLAY_PREVIEWS: usize = 336;
pub(super) const MENU_DISPLAY_STITCHED: usize = 337;

const TOOLBAR_HEIGHT: i32 = 48;
const STATUS_HEIGHT: i32 = 38;
const STATUS_STYLE: WINDOW_STYLE = WINDOW_STYLE(0x0200 | 0x4000); // SS_CENTERIMAGE | SS_ENDELLIPSIS
const STATUS_ALIGN_RIGHT: WINDOW_STYLE = WINDOW_STYLE(2); // SS_RIGHT
/// Padding between a toolbar group's outline and its buttons.
const GROUP_PAD: i32 = 4;
/// Where the second toolbar group starts.
const GROUP_SPLIT: usize = 4;
/// Toolbar buttons in tab order, each with the gap that follows it. The wide gap separates the two groups.
const TOOLBAR: [(usize, PCWSTR, i32); 9] = [
    (TOOL_DISPLAY, w!("显示器 ▾"), 2),
    (TOOL_QUALITY, w!("画质 ▾"), 2),
    (TOOL_INPUT, w!("键鼠 ▾"), 2),
    (TOOL_CLIPBOARD, w!("剪贴板 ▾"), 2 * GROUP_PAD + 8),
    (MENU_REMOTE_AUDIO, w!("远端声音"), 2),
    (MENU_FULL_SCREEN, w!("全屏"), 2),
    (TOOL_MORE, w!("更多操作 ▾"), 2),
    (TOOL_SETTINGS, w!("会话设置 ▾"), 2),
    (MENU_DISCONNECT, w!("断开"), 0),
];
/// The icon drawn before each toolbar label, in the same order.
const ICONS: [NavigationIcon; TOOLBAR.len()] = [
    NavigationIcon::Computer,
    NavigationIcon::Options,
    NavigationIcon::Keyboard,
    NavigationIcon::Clipboard,
    NavigationIcon::Sound,
    NavigationIcon::FullScreen,
    NavigationIcon::More,
    NavigationIcon::Settings,
    NavigationIcon::Close,
];
/// The icon and the gap before the label, as `Theme::draw_button` lays them out.
const ICON_SPACE: i32 = 20;

pub(super) fn color_for_target(color: COLORREF) -> D2D1_COLOR_F {
    D2D1_COLOR_F { r: (color.0 & 255) as f32 / 255.0, g: ((color.0 >> 8) & 255) as f32 / 255.0, b: ((color.0 >> 16) & 255) as f32 / 255.0, a: 1.0 }
}

fn connected_label(seconds: u64) -> String {
    let (hours, minutes, seconds) = (seconds / 3600, seconds / 60 % 60, seconds % 60);
    if hours > 0 { format!("已连接 {hours}:{minutes:02}:{seconds:02}") } else { format!("已连接 {minutes}:{seconds:02}") }
}

pub(super) struct Popup(pub(super) HMENU);

impl Popup {
    pub(super) unsafe fn new() -> windows::core::Result<Self> {
        unsafe { CreatePopupMenu().map(Self) }
    }

    unsafe fn items(items: &[(usize, PCWSTR)]) -> windows::core::Result<Rc<Self>> {
        unsafe {
            let popup = Self::new()?;
            for &(id, title) in items {
                if id == 0 {
                    AppendMenuW(popup.0, MF_SEPARATOR, 0, None)?;
                } else {
                    AppendMenuW(popup.0, MF_STRING, id, title)?;
                }
            }
            Ok(Rc::new(popup))
        }
    }

    pub(super) unsafe fn track(&self, window: HWND, button: HWND) -> Option<usize> {
        unsafe {
            let mut rect = RECT::default();
            GetWindowRect(button, &mut rect).ok()?;
            let command = TrackPopupMenu(self.0, TPM_RETURNCMD | TPM_NONOTIFY, rect.left, rect.bottom, None, window, None).0 as usize;
            (command != 0).then_some(command)
        }
    }

    unsafe fn set_item(&self, id: usize, enabled: bool, checked: bool) {
        unsafe {
            let _ = EnableMenuItem(self.0, id as u32, if enabled { MF_ENABLED } else { MF_GRAYED });
            CheckMenuItem(self.0, id as u32, if enabled && checked { MF_CHECKED.0 } else { MF_UNCHECKED.0 });
        }
    }
}

impl Drop for Popup {
    fn drop(&mut self) {
        let _ = unsafe { DestroyMenu(self.0) };
    }
}

#[derive(Clone, Copy, Eq, PartialEq)]
pub(super) enum Mode {
    Connecting,
    Reconnecting,
    ViewOnly,
    Ready,
    Controlling,
    RelativeMouse,
    Closing,
}

impl Mode {
    fn label(self) -> &'static str {
        match self {
            Self::Connecting => L::connecting.text(),
            Self::Reconnecting => L::reconnecting.text(),
            Self::ViewOnly => L::view_only.text(),
            Self::Ready => L::released.text(),
            Self::Controlling => L::controlling.text(),
            Self::RelativeMouse => L::relative_lock.text(),
            Self::Closing => L::disconnecting.text(),
        }
    }

    fn tone(self) -> TextTone {
        match self {
            Self::Controlling | Self::RelativeMouse => TextTone::Emerald,
            Self::Reconnecting => TextTone::Amber,
            _ => TextTone::Secondary,
        }
    }

    fn needs_release_hint(self) -> bool {
        matches!(self, Self::Controlling | Self::RelativeMouse)
    }
}

pub(super) struct Chrome {
    pub(super) theme: Theme,
    heading: HWND,
    buttons: [HWND; TOOLBAR.len()],
    /// The outlines painted behind the two toolbar groups, set by `layout`.
    groups: Cell<[RECT; 2]>,
    status: HWND,
    metrics: HWND,
    mode: Mode,
    notice: String,
    recording: Option<&'static str>,
    resolution: String,
    latency: Option<String>,
    frame_rate: Option<String>,
    connected_for: Option<String>,
    tailnet_route: Option<String>,
    quality: Rc<Popup>,
    input: Rc<Popup>,
    clipboard: Rc<Popup>,
    more: Rc<Popup>,
    settings: Rc<Popup>,
}

impl Chrome {
    pub(super) unsafe fn new(window: HWND, instance: HINSTANCE, dpi: u32, professional: bool) -> windows::core::Result<Self> {
        unsafe {
            let quality = Popup::new()?;
            for (index, (label, _)) in VIEWER_QUALITIES.iter().enumerate() {
                AppendMenuW(quality.0, MF_STRING, MENU_QUALITY + index, PCWSTR(wide(label).as_ptr()))?;
            }
            for (index, (label, _, _)) in SESSION_QUALITY_PRESETS.iter().enumerate() {
                AppendMenuW(quality.0, MF_STRING, MENU_PRESET + index, PCWSTR(wide(label).as_ptr()))?;
            }
            if professional {
                AppendMenuW(quality.0, MF_SEPARATOR, 0, PCWSTR::null())?;
                for (index, (label, _)) in PROFESSIONAL_QUALITY.iter().enumerate() {
                    AppendMenuW(quality.0, MF_STRING, MENU_SCENARIO + index, PCWSTR(wide(label).as_ptr()))?;
                }
                AppendMenuW(quality.0, MF_SEPARATOR, 0, PCWSTR::null())?;
                for id in QUALITY_FEEDBACK..QUALITY_FEEDBACK + 4 {
                    AppendMenuW(quality.0, MF_STRING | MF_GRAYED, id, w!(" "))?;
                }
            }
            let clipboard = Popup::items(&[(MENU_SEND_CLIPBOARD, w!("发送本机剪贴板文字")), (MENU_REQUEST_CLIPBOARD, w!("获取远端剪贴板文字"))])?;
            // Each input command lives in this menu only, so its tick and enabled state have one home.
            let input = Popup::items(&[
                (MENU_RELEASE, L::release_shortcut.wide()),
                (MENU_REQUEST_CONTROL, L::request_control.wide()),
                (MENU_WITHDRAW_CONTROL, L::withdraw_control.wide()),
                (MENU_RELATIVE_MOUSE, w!("相对鼠标")),
                (MENU_GAMEPAD, w!("手柄转发（当前会话不可用）")),
                (0, PCWSTR::null()),
                (MENU_CAPS_ACTIONS, w!("独立转发 Caps Lock（短按切输入法，长按切大写）")),
            ])?;
            let more = Popup::items(&[
                (MENU_PORT_MAPPING, w!("TCP 端口映射…")),
                (MENU_EXTENSIONS, w!("会话工具…")),
                (MENU_PDF_PRINT, w!("PDF 打印")),
                (MENU_SCREENSHOT, w!("保存远端截图…")),
                (MENU_ANNOTATE, w!("画面标注")),
                (MENU_CLEAR_ANNOTATION, w!("清除标注")),
                (MENU_TALK, w!("按住 F8 说话")),
                (MENU_LISTEN, w!("接收远端语音")),
                (0, PCWSTR::null()),
                (super::tools::TYPE_TEXT, w!("模拟键入…")),
                (super::tools::CANCEL_TYPING, w!("取消模拟键入")),
                (0, PCWSTR::null()),
                (MENU_DISCONNECT, L::disconnect.wide()),
            ])?;
            for (id, _, label) in super::tools::DESKTOP {
                let title = wide(label);
                // Keep disconnect at the bottom of the native menu.
                InsertMenuW(more.0, MENU_DISCONNECT as u32, MF_BYCOMMAND | MF_STRING, id, PCWSTR(title.as_ptr()))?;
            }
            let settings = Popup::items(&[(MENU_AUTO_CLIPBOARD, w!("自动同步剪贴板")), (0, PCWSTR::null()), (MENU_FULL_SCREEN, w!("全屏\tCtrl+Alt+Enter"))])?;
            let control = |class, title, id, style| {
                CreateWindowExW(WINDOW_EX_STYLE(0), class, title, WS_CHILD | style, 0, 0, 0, 0, Some(window), Some(HMENU(id as _)), Some(instance), None)
            };
            let mut buttons = [HWND::default(); TOOLBAR.len()];
            for (button, (id, label, _)) in buttons.iter_mut().zip(TOOLBAR) {
                *button = control(w!("BUTTON"), label, id, WS_TABSTOP | WINDOW_STYLE(BS_OWNERDRAW as u32))?;
            }
            let chrome = Self {
                theme: Theme::new(dpi),
                heading: control(w!("STATIC"), w!("远程桌面"), 0, STATUS_STYLE)?,
                buttons,
                groups: Cell::default(),
                status: control(w!("STATIC"), w!(""), 0, STATUS_STYLE)?,
                metrics: control(w!("STATIC"), w!(""), 0, STATUS_STYLE | STATUS_ALIGN_RIGHT)?,
                mode: Mode::Connecting,
                notice: String::new(),
                recording: None,
                resolution: String::new(),
                latency: None,
                frame_rate: None,
                connected_for: None,
                tailnet_route: None,
                quality: Rc::new(quality),
                input,
                clipboard,
                more,
                settings,
            };
            chrome.theme.apply_window_frame(window);
            chrome.apply_fonts();
            chrome.update_status_text();
            Ok(chrome)
        }
    }

    unsafe fn apply_fonts(&self) {
        unsafe {
            for (controls, role) in
                [(self.buttons.as_slice(), FontRole::Body), (&[self.heading], FontRole::Emphasis), (&[self.status, self.metrics], FontRole::Small)]
            {
                for &control in controls {
                    SendMessageW(control, WM_SETFONT, Some(WPARAM(self.theme.font(role).0 as usize)), Some(LPARAM(1)));
                }
            }
        }
    }

    pub(super) unsafe fn set_dpi(&mut self, dpi: u32) {
        let previous = std::mem::replace(&mut self.theme, Theme::new(dpi));
        unsafe { self.apply_fonts() };
        drop(previous);
    }

    pub(super) fn viewport(&self, mut client: RECT, full_screen: bool) -> RECT {
        if !full_screen {
            client.top = self.theme.scale(TOOLBAR_HEIGHT).min(client.bottom);
        }
        if !full_screen || self.recording.is_some() {
            client.bottom = (client.bottom - self.theme.scale(STATUS_HEIGHT)).max(client.top);
        }
        client
    }

    /// The width each toolbar button needs to show its whole label.
    fn button_widths(&self) -> [i32; TOOLBAR.len()] {
        self.buttons.map(|button| unsafe {
            let mut label = [0u16; 32];
            let length = GetWindowTextW(button, &mut label) as usize;
            let dc = GetDC(Some(button));
            let font = SelectObject(dc, self.theme.font(FontRole::Body).into());
            let mut size = SIZE::default();
            let _ = GetTextExtentPoint32W(dc, &label[..length], &mut size);
            SelectObject(dc, font);
            ReleaseDC(Some(button), dc);
            // Theme::draw_button keeps 10 units clear on each side of the icon and label.
            size.cx + self.theme.scale(22 + ICON_SPACE)
        })
    }

    /// The narrowest client area that still shows every toolbar label whole.
    pub(super) fn min_client_width(&self) -> i32 {
        let gaps = TOOLBAR.iter().map(|&(_, _, gap)| self.theme.scale(gap)).sum::<i32>();
        self.button_widths().iter().sum::<i32>() + gaps + 2 * self.theme.scale(14 + GROUP_PAD)
    }

    pub(super) unsafe fn layout(&self, client: RECT, full_screen: bool) {
        unsafe {
            let px = |value| self.theme.scale(value);
            let inset = px(14);
            let edge = inset + px(GROUP_PAD);
            let gaps = TOOLBAR.iter().map(|&(_, _, gap)| px(gap)).sum::<i32>();
            let widths = self.button_widths();
            let ideal = widths.iter().sum::<i32>().max(1);
            let available = (client.right - 2 * edge - gaps).clamp(0, ideal);
            let mut x = (client.right - edge - available - gaps).max(edge);
            let flags = SWP_NOZORDER | SWP_NOACTIVATE | if full_screen { SWP_HIDEWINDOW } else { SWP_SHOWWINDOW };
            let heading_width = x - px(GROUP_PAD) - inset - px(16);
            let heading_flags = if heading_width >= px(72) { flags } else { SWP_NOZORDER | SWP_NOACTIVATE | SWP_HIDEWINDOW };
            let _ = SetWindowPos(self.heading, None, inset, px(8), heading_width.max(0), px(32), heading_flags);
            let band = RECT { top: px(6), bottom: px(42), ..Default::default() };
            let mut groups = [band; 2];
            for (index, ((button, width), (_, _, gap))) in self.buttons.into_iter().zip(widths).zip(TOOLBAR).enumerate() {
                let width = width * available / ideal;
                let _ = SetWindowPos(button, None, x, px(10), width, px(28), flags);
                let group = &mut groups[(index >= GROUP_SPLIT) as usize];
                if index == 0 || index == GROUP_SPLIT {
                    group.left = x - px(GROUP_PAD);
                }
                group.right = x + width + px(GROUP_PAD);
                x += width + px(gap);
            }
            self.groups.set(groups);
            let footer_y = self.viewport(client, full_screen).bottom + px(1) + px(STATUS_HEIGHT - 30) / 2;
            let metrics_width = (client.right * 11 / 20).min(px(540));
            let status_flags = if self.recording.is_some() { SWP_NOZORDER | SWP_NOACTIVATE | SWP_SHOWWINDOW } else { flags };
            let _ = SetWindowPos(self.status, None, inset, footer_y, (client.right - metrics_width - 2 * inset).max(0), px(28), status_flags);
            let _ = SetWindowPos(self.metrics, None, client.right - metrics_width, footer_y, (metrics_width - inset).max(0), px(28), flags);
        }
    }

    pub(super) unsafe fn paint_bands(&self, target: &ID2D1HwndRenderTarget, brush: &ID2D1SolidColorBrush, client: RECT, viewport: RECT) {
        unsafe {
            let fill = |top, bottom, surface| {
                brush.SetColor(&color_for_target(self.theme.surface_color(surface)));
                target.FillRectangle(&D2D_RECT_F { left: 0.0, top: top as f32, right: client.right as f32, bottom: bottom as f32 }, brush);
            };
            fill(0, viewport.top, Surface::Canvas);
            // Each group is a card with a hairline outline; the buttons paint themselves on the card colour.
            let radius = self.theme.scale(9) as f32;
            for group in self.groups.get() {
                let rect = D2D_RECT_F {
                    left: group.left as f32 + 0.5,
                    top: group.top as f32 + 0.5,
                    right: group.right as f32 - 0.5,
                    bottom: group.bottom as f32 - 0.5,
                };
                let outline = D2D1_ROUNDED_RECT { rect, radiusX: radius, radiusY: radius };
                brush.SetColor(&color_for_target(self.theme.surface_color(Surface::Card)));
                target.FillRoundedRectangle(&outline, brush);
                brush.SetColor(&color_for_target(self.theme.surface_color(Surface::Hairline)));
                target.DrawRoundedRectangle(&outline, brush, 1.0, None);
            }
            fill(viewport.bottom, client.bottom, Surface::Card);
            fill(viewport.top - 1, viewport.top, Surface::Hairline);
            fill(viewport.bottom, viewport.bottom + 1, Surface::Hairline);
        }
    }

    pub(super) unsafe fn paint_placeholder(&self, target: &ID2D1HwndRenderTarget, brush: &ID2D1SolidColorBrush, viewport: RECT) {
        unsafe {
            brush.SetColor(&color_for_target(self.theme.surface_color(Surface::Preview)));
            target.FillRectangle(
                &D2D_RECT_F { left: viewport.left as f32, top: viewport.top as f32, right: viewport.right as f32, bottom: viewport.bottom as f32 },
                brush,
            );
            // The branded empty canvas uses the same owner drawing as the device overview.
            if let Ok(surface) = target.cast::<ID2D1GdiInteropRenderTarget>()
                && let Ok(dc) = surface.GetDC(D2D1_DC_INITIALIZE_MODE_COPY)
            {
                self.theme.device_preview(dc, &viewport);
                let _ = surface.ReleaseDC(None);
            }
        }
    }

    pub(super) fn popup(&self, id: usize, display: &Rc<Popup>) -> Option<Rc<Popup>> {
        let popup = match id {
            TOOL_DISPLAY => display,
            TOOL_QUALITY => &self.quality,
            TOOL_INPUT => &self.input,
            TOOL_CLIPBOARD => &self.clipboard,
            TOOL_MORE => &self.more,
            TOOL_SETTINGS => &self.settings,
            _ => return None,
        };
        Some(Rc::clone(popup))
    }

    fn button(&self, id: usize) -> HWND {
        self.buttons[TOOLBAR.iter().position(|&(action, _, _)| action == id).expect("toolbar action")]
    }

    pub(super) fn enable_button(&self, id: usize, enabled: bool) {
        let _ = unsafe { EnableWindow(self.button(id), enabled) };
    }

    pub(super) fn set_connected(&self, connected: bool) {
        unsafe {
            self.enable_button(TOOL_QUALITY, connected);
            self.enable_button(TOOL_CLIPBOARD, connected);
            self.input.set_item(MENU_RELEASE, connected, false);
            self.more.set_item(MENU_EXTENSIONS, connected, false);
            self.more.set_item(MENU_SCREENSHOT, connected, false);
            if !connected {
                self.set_pdf_print(None);
            }
        }
    }

    pub(super) fn set_pdf_print(&self, action: Option<&str>) {
        let label = wide(action.unwrap_or("PDF 打印"));
        unsafe {
            let _ = ModifyMenuW(self.more.0, MENU_PDF_PRINT as u32, MF_BYCOMMAND | MF_STRING, MENU_PDF_PRINT, PCWSTR(label.as_ptr()));
            self.more.set_item(MENU_PDF_PRINT, action.is_some(), false);
        }
    }

    pub(super) fn set_tool(&self, id: usize, label: &str, reason: Option<&str>) {
        let label = wide(&reason.map_or_else(|| label.to_owned(), |reason| format!("{label}（{reason}）")));
        unsafe {
            let _ = ModifyMenuW(self.more.0, id as u32, MF_BYCOMMAND | MF_STRING, id, PCWSTR(label.as_ptr()));
            self.more.set_item(id, reason.is_none(), false);
        }
    }

    pub(super) fn set_action(&self, id: usize, enabled: bool, selected: bool) {
        unsafe {
            match id {
                MENU_AUTO_CLIPBOARD => self.settings.set_item(id, enabled, selected),
                MENU_SEND_CLIPBOARD | MENU_REQUEST_CLIPBOARD => {
                    let title = match (id, enabled) {
                        (MENU_SEND_CLIPBOARD, true) => w!("发送本机剪贴板文字"),
                        (MENU_SEND_CLIPBOARD, false) => w!("发送本机剪贴板文字（对方未开放）"),
                        (_, true) => w!("获取远端剪贴板文字"),
                        (_, false) => w!("获取远端剪贴板文字（对方未开放）"),
                    };
                    let _ = ModifyMenuW(self.clipboard.0, id as u32, MF_BYCOMMAND | MF_STRING, id, title);
                    self.clipboard.set_item(id, enabled, selected);
                }
                MENU_GAMEPAD => {
                    let title = if enabled { w!("手柄转发") } else { w!("手柄转发（当前会话不可用）") };
                    let _ = ModifyMenuW(self.input.0, id as u32, MF_BYCOMMAND | MF_STRING, id, title);
                    self.input.set_item(id, enabled, selected);
                }
                MENU_CAPS_ACTIONS | MENU_RELATIVE_MOUSE | MENU_REQUEST_CONTROL | MENU_WITHDRAW_CONTROL => self.input.set_item(id, enabled, selected),
                MENU_ANNOTATE | MENU_CLEAR_ANNOTATION | MENU_TALK | MENU_LISTEN => self.more.set_item(id, enabled, selected),
                MENU_REMOTE_AUDIO => {
                    let button = self.button(id);
                    let label = if selected { w!("关闭声音") } else { w!("开启声音") };
                    let _ = EnableWindow(button, enabled);
                    let _ = SetWindowTextW(button, label);
                }
                _ => unreachable!("session action"),
            }
        }
    }

    pub(super) fn draw_button(&self, item: &DRAWITEMSTRUCT) -> bool {
        let Some(index) = self.buttons.iter().position(|&button| button == item.hwndItem) else {
            return false;
        };
        let kind = if TOOLBAR[index].0 == MENU_DISCONNECT { ButtonKind::DangerTool } else { ButtonKind::Tool { selected: false, icon: Some(ICONS[index]) } };
        self.theme.draw_button(item, kind);
        true
    }

    pub(super) fn status_colors(&self, control: HWND, hdc: HDC) -> Option<HBRUSH> {
        if control == self.heading {
            return Some(self.theme.control_colors(hdc, Surface::Canvas, TextTone::Ink));
        }
        let tone = if control == self.status {
            self.mode.tone()
        } else if control == self.metrics {
            TextTone::Muted
        } else {
            return None;
        };
        Some(self.theme.control_colors(hdc, Surface::Card, tone))
    }

    pub(super) fn set_recording_indicator(&mut self, recording: Option<&'static str>) {
        self.recording = recording;
        self.update_status_text();
    }

    pub(super) fn set_notice(&mut self, notice: &str) {
        self.notice = notice.replace(char::is_control, " ");
        self.update_status_text();
    }

    pub(super) fn set_mode(&mut self, mode: Mode) {
        if self.mode != mode {
            self.mode = mode;
            self.update_status_text();
            self.update_metrics_text();
        }
    }

    pub(super) fn set_stream(&mut self, stream: VideoStreamState) {
        self.resolution = format!("{} × {}", stream.width, stream.height);
        for (index, (_, settings)) in VIEWER_QUALITIES.iter().enumerate() {
            unsafe { self.quality.set_item(MENU_QUALITY + index, true, stream.settings == *settings) };
        }
        for (index, (_, settings, _)) in SESSION_QUALITY_PRESETS.iter().enumerate() {
            unsafe { self.quality.set_item(MENU_PRESET + index, true, stream.settings == *settings) };
        }
        self.update_metrics_text();
    }

    pub(super) fn set_quality_feedback(
        &self,
        can_change: bool,
        selected: Option<quietdesk_core::viewer::VideoScenario>,
        confirmed: Option<quietdesk_core::messages::StreamSettings>,
        lines: [&str; 4],
    ) {
        unsafe {
            for (index, (_, settings)) in VIEWER_QUALITIES.iter().enumerate() {
                self.quality.set_item(MENU_QUALITY + index, can_change, selected.is_none() && confirmed == Some(*settings));
            }
            for (index, (_, settings, _)) in SESSION_QUALITY_PRESETS.iter().enumerate() {
                self.quality.set_item(MENU_PRESET + index, can_change, selected.is_none() && confirmed == Some(*settings));
            }
            for (index, (_, scenario)) in PROFESSIONAL_QUALITY.iter().enumerate() {
                self.quality.set_item(MENU_SCENARIO + index, can_change, selected == Some(*scenario));
            }
            for (index, line) in lines.into_iter().enumerate() {
                let id = QUALITY_FEEDBACK + index;
                let _ = ModifyMenuW(self.quality.0, id as u32, MF_BYCOMMAND | MF_STRING | MF_GRAYED, id, PCWSTR(wide(line).as_ptr()));
            }
        }
    }

    pub(super) fn set_latency(&mut self, milliseconds: f64) {
        let latency = Some(format!("{milliseconds:.0} ms"));
        if latency != self.latency {
            self.latency = latency;
            self.update_metrics_text();
        }
    }

    /// The measured frame rate and time connected, or `None` to stop showing them.
    pub(super) fn set_session_metrics(&mut self, metrics: Option<(u32, std::time::Duration)>) {
        let (frame_rate, connected_for) = metrics.map(|(rate, connected)| (format!("{rate} fps"), connected_label(connected.as_secs()))).unzip();
        if frame_rate != self.frame_rate || connected_for != self.connected_for {
            self.frame_rate = frame_rate;
            self.connected_for = connected_for;
            self.update_metrics_text();
        }
    }

    pub(super) fn set_tailnet_route(&mut self, route: Option<String>) {
        self.tailnet_route = route;
        self.update_metrics_text();
    }

    pub(super) fn reset_metrics(&mut self) {
        self.set_recording_indicator(None);
        self.resolution.clear();
        self.latency = None;
        self.tailnet_route = None;
        self.update_metrics_text();
    }

    fn update_status_text(&self) {
        let headline = self.recording.unwrap_or_else(|| self.mode.label());
        let detail = if self.notice.is_empty() || self.notice == headline { String::new() } else { format!("   ·   {}", self.notice) };
        let text = wide(&format!("●  {headline}{detail}"));
        let _ = unsafe { SetWindowTextW(self.status, PCWSTR(text.as_ptr())) };
    }

    fn update_metrics_text(&self) {
        let values = [
            self.tailnet_route.as_deref(),
            Some(self.resolution.as_str()).filter(|value| !value.is_empty()),
            self.frame_rate.as_deref(),
            self.latency.as_deref(),
            self.connected_for.as_deref(),
            self.mode.needs_release_hint().then_some("Ctrl+Alt+Esc 释放"),
        ];
        let text = wide(&values.into_iter().flatten().collect::<Vec<_>>().join("   ·   "));
        let _ = unsafe { SetWindowTextW(self.metrics, PCWSTR(text.as_ptr())) };
    }

    pub(super) unsafe fn refresh_palette(&mut self, window: HWND) {
        self.theme.refresh_palette();
        self.theme.apply_window_frame(window);
        unsafe {
            for control in self.buttons.into_iter().chain([self.heading, self.status, self.metrics]) {
                let _ = InvalidateRect(Some(control), None, true);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::Win32::Graphics::Gdi::MapWindowPoints;
    use windows::Win32::System::LibraryLoader::GetModuleHandleW;

    fn placed(parent: HWND, control: HWND) -> RECT {
        let mut rect = RECT::default();
        unsafe {
            GetWindowRect(control, &mut rect).unwrap();
            MapWindowPoints(None, Some(parent), std::slice::from_raw_parts_mut(&mut rect as *mut RECT as *mut POINT, 2));
        }
        rect
    }

    #[test]
    fn the_time_connected_reads_as_a_clock() {
        assert_eq!(connected_label(0), "已连接 0:00");
        assert_eq!(connected_label(754), "已连接 12:34");
        assert_eq!(connected_label(3_723), "已连接 1:02:03");
    }

    #[test]
    fn each_input_command_is_offered_by_the_input_menu_alone() {
        let instance = HINSTANCE(unsafe { GetModuleHandleW(None) }.unwrap().0);
        let parent =
            unsafe { CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("fixture"), WS_OVERLAPPEDWINDOW, 0, 0, 100, 100, None, None, None, None) }.unwrap();
        let chrome = unsafe { Chrome::new(parent, instance, 96, true) }.unwrap();
        let offers = |popup: &Popup, id: usize| unsafe { GetMenuState(popup.0, id as u32, MF_BYCOMMAND) } != u32::MAX;
        for id in [MENU_RELEASE, MENU_REQUEST_CONTROL, MENU_WITHDRAW_CONTROL, MENU_RELATIVE_MOUSE, MENU_GAMEPAD, MENU_CAPS_ACTIONS] {
            assert!(offers(&chrome.input, id), "the input menu lacks command {id}");
            for other in [&chrome.quality, &chrome.clipboard, &chrome.more, &chrome.settings] {
                assert!(!offers(other, id), "command {id} is also offered outside the input menu");
            }
            if id == MENU_RELEASE {
                chrome.set_connected(true);
            } else {
                chrome.set_action(id, true, true);
            }
            assert_eq!(unsafe { GetMenuState(chrome.input.0, id as u32, MF_BYCOMMAND) } & (MF_GRAYED.0 | MF_DISABLED.0), 0);
        }
        unsafe { DestroyWindow(parent) }.unwrap();
    }

    #[test]
    fn the_session_toolbar_shows_whole_labels_down_to_the_smallest_window() {
        for dpi in [96, 144, 192] {
            let scale = |value: i32| value * dpi as i32 / 96;
            let instance = HINSTANCE(unsafe { GetModuleHandleW(None) }.unwrap().0);
            let parent =
                unsafe { CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("fixture"), WS_OVERLAPPEDWINDOW, 0, 0, 100, 100, None, None, None, None) }
                    .unwrap();
            let chrome = unsafe { Chrome::new(parent, instance, dpi, true) }.unwrap();
            assert!(chrome.min_client_width() <= scale(930), "the toolbar needs {} px at {dpi} dpi", chrome.min_client_width());
            for width in [chrome.min_client_width(), scale(960), scale(1100)] {
                let client = RECT { right: width, bottom: scale(320), ..Default::default() };
                unsafe { chrome.layout(client, false) };
                let needed = chrome.button_widths();
                let mut edge = 0;
                for (button, needed) in chrome.buttons.into_iter().zip(needed) {
                    let rect = placed(parent, button);
                    assert!(rect.right - rect.left >= needed, "a toolbar label is cut off at {dpi} dpi in a {width} px window");
                    assert!(rect.left >= edge && rect.right <= client.right, "toolbar buttons overlap or leave the window at {dpi} dpi in a {width} px window");
                    assert!(rect.top >= 0 && rect.bottom <= chrome.viewport(client, false).top);
                    edge = rect.right;
                }
                let [first, second] = chrome.groups.get();
                assert!(
                    first.left >= 0 && first.right < second.left && second.right <= client.right,
                    "toolbar groups collide at {dpi} dpi in a {width} px window"
                );
                for (index, button) in chrome.buttons.into_iter().enumerate() {
                    let (rect, group) = (placed(parent, button), if index < GROUP_SPLIT { first } else { second });
                    assert!(rect.left > group.left && rect.right < group.right && rect.top > group.top && rect.bottom < group.bottom);
                }
            }
            unsafe { DestroyWindow(parent) }.unwrap();
        }
    }
}
