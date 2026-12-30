mod bar;
mod menus;
mod metrics;
use super::super::canvas_style::{ButtonKind, FontRole, NavigationIcon, Surface, TextTone, Theme};
use super::super::localization::Message as L;
use super::super::settings::{PROFESSIONAL_QUALITY, SESSION_QUALITY_PRESETS, VIEWER_QUALITIES};
use super::super::util::wide;
use quietdesk_core::messages::VideoStreamState;
use std::cell::Cell;
use std::rc::Rc;
use std::time::{Duration, Instant};
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Direct2D::Common::{D2D_RECT_F, D2D1_COLOR_F};
use windows::Win32::Graphics::Direct2D::{
    D2D1_DC_INITIALIZE_MODE_COPY, D2D1_ROUNDED_RECT, ID2D1GdiInteropRenderTarget, ID2D1HwndRenderTarget, ID2D1SolidColorBrush,
};
use windows::Win32::Graphics::Gdi::{
    CreatePen, CreateSolidBrush, DRAW_TEXT_FORMAT, DT_CALCRECT, DT_END_ELLIPSIS, DT_LEFT, DT_NOPREFIX, DT_SINGLELINE, DT_VCENTER, DT_WORDBREAK, DeleteObject,
    DrawTextW, GetDC, HBRUSH, HDC, InvalidateRect, PS_SOLID, ReleaseDC, RestoreDC, RoundRect, SaveDC, SelectObject, SetBkMode, SetTextColor, TRANSPARENT,
};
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
pub(super) const TOOL_DEVICE: usize = 112;
pub(super) const TOOL_MORE: usize = 113;
pub(super) const TOOL_ROUTE: usize = 114;
pub(super) const MENU_RELEASE: usize = 115;
pub(super) const MENU_PORT_MAPPING: usize = 116;
pub(super) const MENU_PDF_PRINT: usize = 118;
pub(super) const MENU_ANNOTATE: usize = 135;
pub(super) const MENU_CLEAR_ANNOTATION: usize = 136;
pub(super) const MENU_TALK: usize = 137;
pub(super) const MENU_LISTEN: usize = 138;
pub(super) const MENU_GAMEPAD: usize = 139;
pub(super) const MENU_REQUEST_CONTROL: usize = 140;
pub(super) const MENU_WITHDRAW_CONTROL: usize = 141;
pub(super) const MENU_SCREENSHOT: usize = 142;
pub(super) const TOOL_SOUND: usize = 143;
pub(super) const MENU_PIN_TOOLBAR: usize = 144;
pub(super) const MENU_VIEW_ONLY: usize = 145;
pub(super) const MENU_QUALITY: usize = 200;
pub(super) const MENU_PRESET: usize = 210;
pub(super) const MENU_SCENARIO: usize = 220;
pub(super) const QUALITY_FEEDBACK: usize = 230;
pub(super) const MENU_DISPLAY: usize = 300;
pub(super) const MENU_DISPLAY_WINDOW: usize = 320;
pub(super) const MENU_DISPLAY_PREVIEWS: usize = 336;
pub(super) const MENU_DISPLAY_STITCHED: usize = 337;

const STATUS_HEIGHT: i32 = 30;
const FULLSCREEN_REVEAL_STRIP: i32 = 8;
const FULLSCREEN_HIDE_MARGIN: i32 = 28;
const STATUS_STYLE: WINDOW_STYLE = WINDOW_STYLE(0x0200 | 0x4000 | 0x0080); // SS_CENTERIMAGE | SS_ENDELLIPSIS | SS_NOPREFIX
pub(super) fn color_for_target(color: COLORREF) -> D2D1_COLOR_F {
    D2D1_COLOR_F { r: (color.0 & 255) as f32 / 255.0, g: ((color.0 >> 8) & 255) as f32 / 255.0, b: ((color.0 >> 16) & 255) as f32 / 255.0, a: 1.0 }
}

fn connected_label(seconds: u64) -> String {
    let (hours, minutes, seconds) = (seconds / 3600, seconds / 60 % 60, seconds % 60);
    let prefix = L::bar_time.text();
    if hours > 0 { format!("{prefix} {hours}:{minutes:02}:{seconds:02}") } else { format!("{prefix} {minutes}:{seconds:02}") }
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
    Paused,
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
            Self::Paused => L::paused.text(),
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
            Self::Reconnecting | Self::Paused => TextTone::Amber,
            _ => TextTone::Secondary,
        }
    }

    fn needs_release_hint(self) -> bool {
        matches!(self, Self::Controlling | Self::RelativeMouse)
    }
}

pub(super) enum TopBarAction {
    ToggleHud,
    SelectRelay,
    ConsumePopover,
    DismissPopover,
}

pub(super) fn draw_text_str(dc: HDC, theme: &Theme, text: &str, rect: &RECT, role: FontRole, tone: TextTone, flags: DRAW_TEXT_FORMAT) {
    unsafe {
        let saved = SaveDC(dc);
        SelectObject(dc, theme.font(role).into());
        SetTextColor(dc, theme.color(tone));
        SetBkMode(dc, TRANSPARENT);
        let mut wide_text: Vec<u16> = text.encode_utf16().collect();
        let mut r = *rect;
        DrawTextW(dc, &mut wide_text, &mut r, flags);
        let _ = RestoreDC(dc, saved);
    }
}

pub(super) fn fill_round_rect(dc: HDC, rect: &RECT, radius: i32, fill: COLORREF, border: COLORREF) {
    unsafe {
        let brush = CreateSolidBrush(fill);
        let pen = CreatePen(PS_SOLID, 1, border);
        let old_b = SelectObject(dc, brush.into());
        let old_p = SelectObject(dc, pen.into());
        let _ = RoundRect(dc, rect.left, rect.top, rect.right, rect.bottom, radius * 2, radius * 2);
        SelectObject(dc, old_p);
        SelectObject(dc, old_b);
        let _ = DeleteObject(pen.into());
        let _ = DeleteObject(brush.into());
    }
}

#[derive(Default)]
struct StatusNotice {
    text: String,
    input_until: Option<Instant>,
}

impl StatusNotice {
    fn new(text: &str, now: Instant) -> Self {
        Self { text: text.replace(char::is_control, " "), input_until: (text == L::input_blocked_elevated.text()).then(|| now + Duration::from_secs(8)) }
    }

    fn expired(&self, now: Instant) -> bool {
        self.input_until.is_some_and(|deadline| now >= deadline)
    }
}

pub(super) struct Chrome {
    pub(super) theme: Theme,
    pub(super) drawer: super::drawer::Drawer,
    bar: bar::Bar,
    audio: Cell<(bool, bool)>,
    connected: Cell<bool>,
    badge: Cell<bool>,
    full_screen: bool,
    full_screen_pinned: bool,
    full_screen_revealed: bool,
    full_screen_dock: Cell<RECT>,
    status: HWND,
    input_notice: HWND,
    notice_measurement: Cell<Option<(i32, i32)>>,
    mode: Mode,
    notice: StatusNotice,
    recording: Option<&'static str>,
    resolution: String,
    pub(super) protection: quietdesk_desktop_native::session::protection::Protection,
    pub(super) link: quietdesk_desktop_native::session::Link,
    measured: quietdesk_desktop_native::session::Summary,
    frame_rate: Option<String>,
    connected_for: Option<String>,
    hud_visible: bool,
    pub(super) picker: Option<quietdesk_core::relay_choice::Picker>,
    network_popover_open: bool,
    fullscreen_shortcut: String,
    host_name: std::cell::RefCell<String>,
    display_labels: Vec<String>,
    active_display: usize,
    quality: Rc<Popup>,
    input: Rc<Popup>,
    system: Rc<Popup>,
}

impl Chrome {
    pub(super) unsafe fn new(window: HWND, instance: HINSTANCE, dpi: u32, professional: bool) -> windows::core::Result<Self> {
        unsafe {
            let quality = Popup::new()?;
            for (index, (label, _)) in VIEWER_QUALITIES.iter().enumerate() {
                AppendMenuW(quality.0, MF_STRING, MENU_QUALITY + index, label.wide())?;
            }
            for (index, (label, _, _)) in SESSION_QUALITY_PRESETS.iter().enumerate() {
                AppendMenuW(quality.0, MF_STRING, MENU_PRESET + index, label.wide())?;
            }
            if professional {
                AppendMenuW(quality.0, MF_SEPARATOR, 0, PCWSTR::null())?;
                for (index, (label, _)) in PROFESSIONAL_QUALITY.iter().enumerate() {
                    AppendMenuW(quality.0, MF_STRING, MENU_SCENARIO + index, label.wide())?;
                }
                AppendMenuW(quality.0, MF_SEPARATOR, 0, PCWSTR::null())?;
                for id in QUALITY_FEEDBACK..QUALITY_FEEDBACK + 4 {
                    AppendMenuW(quality.0, MF_STRING | MF_GRAYED, id, w!(" "))?;
                }
            }
            // Each input command lives in this menu only, so its tick and enabled state have one home.
            let input = Popup::items(&[
                (MENU_RELEASE, L::release_shortcut.wide()),
                (MENU_VIEW_ONLY, L::view_only.wide()),
                (MENU_REQUEST_CONTROL, L::request_control.wide()),
                (MENU_WITHDRAW_CONTROL, L::withdraw_control.wide()),
                (MENU_RELATIVE_MOUSE, L::relative_mode.wide()),
                (MENU_GAMEPAD, L::gamepad_off.wide()),
                (0, PCWSTR::null()),
                (MENU_CAPS_ACTIONS, L::special_caps.wide()),
            ])?;
            let system = Popup::new()?;
            for (id, _, label) in super::tools::DESKTOP {
                if id != 126 {
                    AppendMenuW(system.0, MF_STRING, id, label.wide())?;
                }
            }
            let control = |class, title, id, style| {
                CreateWindowExW(WINDOW_EX_STYLE(0), class, title, WS_CHILD | style, 0, 0, 0, 0, Some(window), Some(HMENU(id as _)), Some(instance), None)
            };
            let chrome = Self {
                theme: Theme::new(dpi),
                bar: bar::Bar::new(window, instance)?,
                drawer: super::drawer::Drawer::new(window, instance)?,
                audio: Cell::new((false, false)),
                connected: Cell::new(false),
                badge: Cell::new(false),
                full_screen: false,
                full_screen_pinned: true,
                full_screen_revealed: true,
                full_screen_dock: Cell::default(),
                status: control(w!("STATIC"), w!(""), 0, STATUS_STYLE)?,
                // The normal single-line status uses ellipsis. Keep both remedies visible at narrow widths.
                notice_measurement: Cell::new(None),
                input_notice: control(w!("STATIC"), L::input_blocked_elevated.wide(), 0, WINDOW_STYLE(0x0080))?,
                mode: Mode::Connecting,
                notice: StatusNotice::default(),
                recording: None,
                resolution: String::new(),
                protection: Default::default(),
                link: Default::default(),
                measured: Default::default(),
                frame_rate: None,
                connected_for: None,
                hud_visible: true,
                picker: None,
                network_popover_open: false,
                fullscreen_shortcut: "Ctrl+Alt+Enter".to_string(),
                host_name: std::cell::RefCell::new(L::remote_desktop.text().to_string()),
                display_labels: Vec::new(),
                active_display: 0,
                quality: Rc::new(quality),
                input,
                system: Rc::new(system),
            };
            chrome.theme.apply_window_frame(window);
            chrome.apply_fonts();
            chrome.update_status_text();
            Ok(chrome)
        }
    }

    unsafe fn apply_fonts(&self) {
        self.drawer.apply_font(&self.theme);
        unsafe {
            for control in [self.status, self.input_notice].into_iter().chain(self.bar.buttons.iter().map(|(_, h)| *h)) {
                SendMessageW(control, WM_SETFONT, Some(WPARAM(self.theme.font(FontRole::Small).0 as usize)), Some(LPARAM(1)));
            }
        }
    }

    pub(super) unsafe fn set_dpi(&mut self, dpi: u32) {
        self.notice_measurement.set(None);
        let previous = std::mem::replace(&mut self.theme, Theme::new(dpi));
        unsafe { self.apply_fonts() };
        drop(previous);
    }

    pub(super) fn shows_status_bar(&self) -> bool {
        self.recording.is_some() || !self.notice.text.trim().is_empty() || matches!(self.mode, Mode::Paused | Mode::ViewOnly | Mode::Reconnecting)
    }

    pub(super) fn shows_input_notice(&self) -> bool {
        self.notice.input_until.is_some()
    }

    fn input_notice_height(&self, width: i32) -> i32 {
        if !self.shows_input_notice() {
            return 0;
        }
        // viewport() also runs for each pointer event and video frame.
        let available = (width - 2 * self.theme.scale(14)).max(1);
        if let Some((measured, height)) = self.notice_measurement.get()
            && measured == available
        {
            return height;
        }
        let mut area = RECT { right: available, ..Default::default() };
        let mut text: Vec<u16> = self.notice.text.encode_utf16().collect();
        let required = unsafe {
            let dc = GetDC(Some(self.input_notice));
            let old = SelectObject(dc, self.theme.font(FontRole::Small).into());
            let height = DrawTextW(dc, &mut text, &mut area, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
            SelectObject(dc, old);
            ReleaseDC(Some(self.input_notice), dc);
            height
        };
        if required <= 0 {
            return self.theme.scale(56);
        }
        let height = required + self.theme.scale(8);
        self.notice_measurement.set(Some((available, height)));
        height
    }

    pub(super) fn viewport(&self, mut client: RECT, full_screen: bool) -> RECT {
        client.right -= self.drawer.width(&self.theme, client);
        if !full_screen || self.full_screen_pinned {
            client.top = self.geometry(client).height.min(client.bottom);
        }
        if self.shows_status_bar() {
            client.bottom = (client.bottom - self.theme.scale(STATUS_HEIGHT) - self.input_notice_height(client.right)).max(client.top);
        }
        client
    }

    pub(super) fn set_hud_visible(&mut self, visible: bool) {
        self.hud_visible = visible;
    }

    pub(super) fn hud_visible(&self) -> bool {
        self.hud_visible
    }

    pub(super) fn toggle_network_popover(&mut self) {
        self.network_popover_open = !self.network_popover_open;
        if self.network_popover_open
            && let Some(picker) = &self.picker
            && matches!(picker.phase(), Some(quietdesk_core::relay_choice::Phase::Idle | quietdesk_core::relay_choice::Phase::Failed))
        {
            picker.refresh();
        }
    }

    pub(super) fn shows_relay_picker(&self) -> bool {
        self.network_popover_open && self.picker.as_ref().and_then(|p| p.phase()).is_some()
    }

    pub(super) fn close_network_popover(&mut self) {
        self.network_popover_open = false;
    }

    pub(super) fn set_display_tabs(&mut self, mut labels: Vec<String>, active: usize) {
        labels.truncate(quietdesk_core::display::MAX_DISPLAYS);
        for (idx, label) in labels.iter_mut().enumerate() {
            *label = label.chars().filter(|c| !c.is_control()).take(100).collect();
            if label.trim().is_empty() {
                *label = format!("{} {}", L::bar_screen.text(), idx + 1);
            }
            self.bar.title(MENU_DISPLAY + idx, label);
        }
        self.display_labels = labels;
        self.active_display = active.min(self.display_labels.len().saturating_sub(1));
        self.relayout();
    }

    pub(super) fn set_heading(&self, name: &str) {
        let cleaned = name.replace(char::is_control, " ");
        let label = if cleaned.trim().is_empty() { L::remote_desktop.text() } else { cleaned.trim() };
        *self.host_name.borrow_mut() = label.to_string();
        self.update_identity();
    }

    pub(super) fn set_fullscreen_shortcut(&mut self, shortcut: &str) {
        self.fullscreen_shortcut = shortcut.to_string();
    }

    fn fullscreen_menu_text(&self) -> String {
        let base = if self.full_screen { L::bar_exit_key.text() } else { L::bar_fullscreen_key.text() };
        let title = base.split_once('\t').map_or(base, |(prefix, _)| prefix);
        format!("{title}\t{}", self.fullscreen_shortcut)
    }

    pub(super) fn set_full_screen(&mut self, full_screen: bool) {
        self.full_screen = full_screen;
        self.network_popover_open = false;
        self.full_screen_revealed = true;
    }

    pub(super) fn toggle_full_screen_pin(&mut self) -> bool {
        self.full_screen_pinned = !self.full_screen_pinned;
        self.full_screen_revealed = true;
        self.full_screen_pinned
    }

    pub(super) fn full_screen_toolbar_visible(&self) -> bool {
        self.full_screen && (self.full_screen_pinned || self.full_screen_revealed)
    }

    pub(super) fn update_full_screen_hover(&mut self, y: i32) -> bool {
        if !self.full_screen || self.full_screen_pinned || self.network_popover_open {
            return false;
        }
        if !self.full_screen_revealed && y <= self.theme.scale(FULLSCREEN_REVEAL_STRIP) {
            self.full_screen_revealed = true;
            return true;
        }
        if self.full_screen_revealed && y > self.full_screen_dock.get().bottom + self.theme.scale(FULLSCREEN_HIDE_MARGIN) {
            self.full_screen_revealed = false;
            return true;
        }
        false
    }

    pub(super) fn point_in_full_screen_dock(&self, x: i32, y: i32) -> bool {
        if !self.full_screen_toolbar_visible() {
            return false;
        }
        let dock = self.full_screen_dock.get();
        x >= dock.left && x <= dock.right && y >= dock.top && y <= dock.bottom
    }

    pub(super) fn bar_bottom(&self) -> i32 {
        self.full_screen_dock.get().bottom
    }
    pub(super) fn compact_width(&self) -> i32 {
        self.theme.scale(320)
    }

    fn relayout(&self) {
        unsafe {
            if let Ok(parent) = GetParent(self.status) {
                let mut r = RECT::default();
                if GetClientRect(parent, &mut r).is_ok() && r.right > 0 && r.bottom > 0 {
                    self.layout(r, self.full_screen);
                }
            }
        }
    }

    pub(super) unsafe fn layout(&self, client: RECT, full_screen: bool) {
        unsafe {
            let px = |n| self.theme.scale(n);
            let geometry = self.geometry(client);
            let visible = !full_screen || self.full_screen_toolbar_visible();
            let dy = if full_screen && !self.full_screen_pinned { px(8) } else { 0 };
            self.full_screen_dock.set(if visible { RECT { top: dy, bottom: dy + geometry.height, ..client } } else { RECT::default() });
            self.bar.place(&geometry, visible, dy);
            let viewport = self.viewport(client, full_screen);
            self.drawer
                .layout(&self.theme, RECT { left: viewport.right, top: viewport.top.max(self.bar_bottom()), right: client.right, bottom: viewport.bottom });
            let height = self.input_notice_height(client.right);
            let flags = |show| SWP_NOZORDER | SWP_NOACTIVATE | if show { SWP_SHOWWINDOW } else { SWP_HIDEWINDOW };
            let _ = SetWindowPos(self.input_notice, None, px(14), client.bottom - height, (client.right - px(14) * 2).max(0), height, flags(height > 0));
            let _ = SetWindowPos(
                self.status,
                None,
                px(14),
                client.bottom - height - px(STATUS_HEIGHT - 2),
                (client.right - px(14) * 2).max(0),
                px(STATUS_HEIGHT - 4),
                flags(self.shows_status_bar()),
            );
        }
    }

    pub(super) fn intercepts_pointer(&self, x: i32, y: i32, viewport: RECT) -> bool {
        self.point_in_full_screen_dock(x, y)
            || self.network_popover_open && {
                let pop = self.popover_rect(viewport, viewport);
                (pop.left..pop.right).contains(&x) && (pop.top..pop.bottom).contains(&y)
            }
    }

    pub(super) fn hit_test_topbar(&self, client: RECT, viewport: RECT, pt: POINT) -> Option<TopBarAction> {
        if !self.network_popover_open {
            return None;
        }
        let contains = |r: &RECT| pt.x >= r.left && pt.x < r.right && pt.y >= r.top && pt.y < r.bottom;
        let pop = self.popover_rect(client, viewport);
        if contains(&pop) {
            let px = |v| self.theme.scale(v);
            let toggle = RECT { left: pop.left + px(12), top: pop.bottom - px(44), right: pop.right - px(12), bottom: pop.bottom - px(10) };
            if self.shows_relay_picker() && self.switch_button(pop).as_ref().is_some_and(contains) {
                return Some(TopBarAction::SelectRelay);
            }
            if contains(&toggle) && pop.bottom - px(36) >= pop.top + px(42) {
                return Some(TopBarAction::ToggleHud);
            }
            return Some(TopBarAction::ConsumePopover);
        }
        Some(TopBarAction::DismissPopover)
    }

    pub(super) unsafe fn paint_bands(&self, target: &ID2D1HwndRenderTarget, brush: &ID2D1SolidColorBrush, client: RECT, viewport: RECT) {
        unsafe {
            let fill = |top: i32, bottom: i32, surface| {
                if bottom <= top {
                    return;
                }
                brush.SetColor(&color_for_target(self.theme.surface_color(surface)));
                target.FillRectangle(&D2D_RECT_F { left: 0., right: client.right as f32, top: top as f32, bottom: bottom as f32 }, brush);
            };
            if viewport.right < client.right {
                brush.SetColor(&color_for_target(self.theme.surface_color(Surface::Card)));
                target.FillRectangle(
                    &D2D_RECT_F { left: viewport.right as f32, right: client.right as f32, top: viewport.top as f32, bottom: viewport.bottom as f32 },
                    brush,
                );
            }
            let h = self.full_screen_dock.get().bottom.max(viewport.top);
            if h > 0 {
                fill(0, h, Surface::Toolbar);
                fill(h - 1, h, Surface::Hairline);
            } else if self.full_screen {
                let mid = client.right / 2;
                let px = |n| self.theme.scale(n);
                let rect = D2D_RECT_F { left: (mid - px(32)) as f32, right: (mid + px(32)) as f32, top: px(2) as f32, bottom: px(6) as f32 };
                brush.SetColor(&color_for_target(self.theme.surface_color(Surface::Card)));
                target.FillRoundedRectangle(&D2D1_ROUNDED_RECT { rect, radiusX: px(2) as f32, radiusY: px(2) as f32 }, brush);
            }
            if viewport.bottom < client.bottom {
                fill(viewport.bottom, client.bottom, Surface::Sidebar);
                fill(viewport.bottom, viewport.bottom + 1, Surface::Hairline);
            }
        }
    }

    pub(super) unsafe fn paint_placeholder(&self, target: &ID2D1HwndRenderTarget, brush: &ID2D1SolidColorBrush, viewport: RECT) {
        unsafe {
            brush.SetColor(&color_for_target(self.theme.surface_color(Surface::Preview)));
            target.FillRectangle(
                &D2D_RECT_F { left: viewport.left as f32, top: viewport.top as f32, right: viewport.right as f32, bottom: viewport.bottom as f32 },
                brush,
            );
            // Keep the empty viewer distinct from both the launcher illustration and live frames.
            if let Ok(surface) = target.cast::<ID2D1GdiInteropRenderTarget>()
                && let Ok(dc) = surface.GetDC(D2D1_DC_INITIALIZE_MODE_COPY)
            {
                self.theme.device_preview(dc, &viewport);
                let _ = surface.ReleaseDC(None);
            }
        }
    }

    pub(super) fn popup(&self, id: usize, display: &Rc<Popup>) -> Option<Rc<Popup>> {
        match id {
            TOOL_DISPLAY if self.display_labels.len() > 1 => {
                let mut client = RECT::default();
                if unsafe { GetParent(self.status).and_then(|parent| GetClientRect(parent, &mut client)).is_ok() }
                    && self.geometry(client).all_display_tabs_visible
                {
                    // The numbered choices are followed by a separator. Keep
                    // previews, stitched view and independent window actions.
                    let copy = unsafe { Popup::new() }.ok()?;
                    display.copy_from(&copy, self.display_labels.len() as u32 + 1).ok()?;
                    Some(Rc::new(copy))
                } else {
                    Some(Rc::clone(display))
                }
            }
            TOOL_QUALITY => Some(Rc::clone(&self.quality)),
            TOOL_SOUND => self.sound_popup().ok().map(Rc::new),
            super::drawer::SYSTEM => Some(self.system.clone()),
            _ => None,
        }
    }

    pub(super) fn enable_button(&self, id: usize, enabled: bool) {
        unsafe {
            let _ = EnableWindow(self.bar.button(id), enabled);
            if id == TOOL_DISPLAY {
                for idx in 0..quietdesk_core::display::MAX_DISPLAYS {
                    let _ = EnableWindow(self.bar.button(MENU_DISPLAY + idx), enabled);
                }
            }
        }
    }

    pub(super) fn set_connected(&self, connected: bool) {
        self.connected.set(connected);
        self.update_identity();
        unsafe {
            self.input.set_item(MENU_RELEASE, connected, false);
            self.enable_button(TOOL_MORE, connected);
        }
        if !connected {
            self.set_pdf_print(None);
        }
    }

    pub(super) fn set_pdf_print(&self, action: Option<&str>) {
        self.drawer.update(MENU_PDF_PRINT, action.is_some(), false, Some(action.unwrap_or(L::pdf_print.text())));
    }
    pub(super) fn set_tool(&self, id: usize, label: &str, reason: Option<&str>) {
        if matches!(id, MENU_PORT_MAPPING | super::tools::TYPE_TEXT | super::tools::CANCEL_TYPING) {
            self.drawer.update(id, reason.is_none(), false, None);
        } else if id != 126 {
            unsafe {
                let _ = ModifyMenuW(self.system.0, id as u32, MF_BYCOMMAND | MF_STRING, id, PCWSTR(wide(label).as_ptr()));
                self.system.set_item(id, reason.is_none(), false);
            }
        }
    }

    pub(super) fn update_drawer_badge(&self) {
        let unread = self.drawer.unread.get();
        if self.badge.replace(unread) == unread {
            return;
        }
        let name = if unread { L::drawer_new_chat } else { L::session_drawer };
        self.bar.title(TOOL_MORE, name.text());
    }
    pub(super) fn focus_drawer_button_force(&self) {
        let _ = unsafe { super::SetFocus(Some(self.bar.button(TOOL_MORE))) };
    }
    pub(super) fn focus_drawer_button(&self) {
        if self.drawer.focused(unsafe { super::GetFocus() }) {
            let _ = unsafe { super::SetFocus(Some(self.bar.button(TOOL_MORE))) };
        }
    }

    pub(super) fn set_action(&self, id: usize, enabled: bool, selected: bool) {
        unsafe {
            match id {
                MENU_AUTO_CLIPBOARD | MENU_SEND_CLIPBOARD | MENU_REQUEST_CLIPBOARD | MENU_ANNOTATE | MENU_CLEAR_ANNOTATION | MENU_TALK | MENU_LISTEN => {
                    self.drawer.update(id, enabled, selected, None)
                }
                MENU_GAMEPAD => {
                    let title = if enabled { L::send_gamepad.wide() } else { L::gamepad_off.wide() };
                    let _ = ModifyMenuW(self.input.0, id as u32, MF_BYCOMMAND | MF_STRING, id, title);
                    self.input.set_item(id, enabled, selected);
                }
                MENU_VIEW_ONLY | MENU_CAPS_ACTIONS | MENU_RELATIVE_MOUSE | MENU_REQUEST_CONTROL | MENU_WITHDRAW_CONTROL => {
                    self.input.set_item(id, enabled, selected)
                }
                MENU_REMOTE_AUDIO => {
                    self.audio.set((enabled, selected));
                    let label = if selected { L::bar_mute } else { L::bar_unmute };
                    self.bar.title(TOOL_SOUND, &format!("{} · {}", L::sound_and_input.text(), label.text()));
                }
                _ => unreachable!("session action"),
            }
        }
    }

    pub(super) fn status_colors(&self, control: HWND, hdc: HDC) -> Option<HBRUSH> {
        [self.status, self.input_notice].contains(&control).then(|| self.theme.control_colors(hdc, Surface::Sidebar, self.mode.tone()))
    }

    pub(super) fn set_recording_indicator(&mut self, recording: Option<&'static str>) {
        self.recording = recording;
        self.update_status_text();
    }

    pub(super) fn notice_expired(&self, now: Instant) -> bool {
        self.notice.expired(now)
    }

    pub(super) fn set_notice(&mut self, notice: &str) {
        self.notice = StatusNotice::new(notice, Instant::now());
        self.update_status_text();
    }

    pub(super) fn set_mode(&mut self, mode: Mode) {
        if self.mode != mode {
            self.mode = mode;
            self.update_identity();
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
        self.link.round_trip(Instant::now(), milliseconds);
        self.refresh_link();
    }

    pub(super) fn set_session_metrics(&mut self, metrics: Option<(u32, Duration)>) {
        (self.frame_rate, self.connected_for) = metrics.map(|(rate, duration)| (format!("{rate} fps"), connected_label(duration.as_secs()))).unzip();
        self.refresh_link();
    }

    pub(super) fn refresh_link(&mut self) {
        self.measured = self.link.summary(Instant::now(), crate::win::localization::english());
        self.update_metrics_text();
    }

    pub(super) fn reset_metrics(&mut self) {
        self.set_recording_indicator(None);
        self.resolution.clear();
        self.drawer.reset();
        self.protection = Default::default();
        self.update_identity();
        self.audio.set((false, false));
        self.link = Default::default();
        self.picker = None;
        self.measured = Default::default();
        self.frame_rate = None;
        self.connected_for = None;
        self.network_popover_open = false;
        self.display_labels.clear();
        self.active_display = 0;
        self.relayout();
        self.update_metrics_text();
    }

    fn update_status_text(&self) {
        let headline = self.recording.unwrap_or_else(|| self.mode.label());
        let detail = if self.shows_input_notice() || self.notice.text.is_empty() || self.notice.text == headline {
            if self.mode.needs_release_hint() { format!("  ·  {}", L::bar_release.text()) } else { String::new() }
        } else {
            format!("   ·   {}", self.notice.text)
        };
        let text = wide(&format!("●  {headline}{detail}"));
        let _ = unsafe { SetWindowTextW(self.status, PCWSTR(text.as_ptr())) };
        self.relayout();
    }

    fn update_metrics_text(&self) {
        let mut caption = self.measured.caption();
        if caption.is_empty() {
            caption = self.mode.label().to_owned();
        }
        self.bar.title(TOOL_ROUTE, &caption);
    }

    pub(super) unsafe fn refresh_palette(&mut self, window: HWND) {
        self.theme.refresh_palette();
        self.theme.apply_window_frame(window);
        unsafe {
            for control in self.bar.buttons.iter().map(|(_, h)| *h).chain([self.status, self.input_notice]) {
                let _ = InvalidateRect(Some(control), None, true);
            }
        }
    }
}

#[cfg(test)]
mod notice_preview;
#[cfg(test)]
pub(in crate::win) use notice_preview::show_input_notice_preview;

#[cfg(test)]
mod tests {
    use super::*;
    use windows::Win32::Graphics::Gdi::MapWindowPoints;
    use windows::Win32::System::LibraryLoader::GetModuleHandleW;

    #[test]
    fn input_notice_expires_only_eight_seconds_after_its_latest_delivery() {
        let start = Instant::now();
        let at = |seconds| start + Duration::from_secs(seconds);
        let mut notice = StatusNotice::new(L::input_blocked_elevated.text(), start);
        assert!(!notice.expired(at(7)));
        assert!(notice.expired(at(8)));
        notice = StatusNotice::new(L::input_blocked_elevated.text(), at(4));
        assert!(!notice.expired(at(8)));
        assert!(notice.expired(at(12)));
        for replacement in ["another status", ""] {
            notice = StatusNotice::new(replacement, at(6));
            assert!(!notice.expired(at(120)));
        }
    }

    fn has_visible_style(control: HWND) -> bool {
        let style = unsafe { GetWindowLongW(control, GWL_STYLE) } as u32;
        assert_ne!(style & WS_CHILD.0, 0);
        style & WS_VISIBLE.0 != 0
    }

    fn placed(parent: HWND, control: HWND) -> RECT {
        let mut rect = RECT::default();
        unsafe {
            GetWindowRect(control, &mut rect).unwrap();
            MapWindowPoints(None, Some(parent), std::slice::from_raw_parts_mut(&mut rect as *mut RECT as *mut POINT, 2));
        }
        rect
    }

    #[test]
    fn resetting_metrics_removes_previous_attempt_values_immediately() {
        unsafe {
            let instance = HINSTANCE(GetModuleHandleW(None).unwrap().0);
            let parent = CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!(""), WS_POPUP, 0, 0, 100, 100, None, None, None, None).unwrap();
            let mut chrome = Chrome::new(parent, instance, 96, false).unwrap();
            chrome.set_mode(Mode::Reconnecting);
            chrome.set_session_metrics(Some((23, std::time::Duration::from_secs(110))));
            chrome.link.begin(quietdesk_desktop_native::session::Route::metered(false, Some("Tokyo")));
            chrome.set_latency(39.0);
            let now = Instant::now();
            chrome.link.sample(
                now,
                quietdesk_core::viewer::LinkMetrics {
                    path: Some(quietdesk_core::media::MediaPath::Udp),
                    codec: Some(quietdesk_core::messages::VideoCodec::H264),
                    received_bytes: 53000,
                    receive_mbps: 8.1,
                    video_mbps: 7.45,
                    udp_rtt_ms: Some(18.0),
                    repair_ratio: Some(0.04),
                },
            );
            chrome.link.usage(
                Some(quietdesk_core::account_relay::RelayUsage {
                    platform: false,
                    reserved: 500,
                    used: 18_000_000,
                    remaining: Some(12_400_000_000),
                    last_budget: true,
                }),
                false,
            );
            chrome.refresh_link();
            assert_eq!(chrome.measured.bars, 2);
            assert!(chrome.measured.warning && chrome.measured.name.contains("Tokyo") && chrome.measured.charge.contains("12.40 GB"));
            assert!(chrome.metric_rows().iter().any(|(_, v)| *v == "7.45 Mbps"));
            assert!(chrome.metric_rows().iter().any(|(_, v)| *v == "4.00%"));
            assert!(GetWindowTextLengthW(chrome.bar.button(TOOL_ROUTE)) > 0);
            chrome.reset_metrics();
            assert!(chrome.measured.caption().is_empty());
            assert_eq!(chrome.measured, Default::default());
            assert!(chrome.metric_rows().is_empty());
            DestroyWindow(parent).unwrap();
        }
    }

    #[test]
    fn the_time_connected_reads_as_a_clock() {
        assert_eq!(connected_label(0), format!("{} 0:00", L::bar_time.text()));
        assert_eq!(connected_label(754), format!("{} 12:34", L::bar_time.text()));
        assert_eq!(connected_label(3_723), format!("{} 1:02:03", L::bar_time.text()));
    }

    #[test]
    fn each_input_command_is_offered_by_the_input_menu_alone() {
        let instance = HINSTANCE(unsafe { GetModuleHandleW(None) }.unwrap().0);
        let parent =
            unsafe { CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("fixture"), WS_OVERLAPPEDWINDOW, 0, 0, 100, 100, None, None, None, None) }.unwrap();
        let chrome = unsafe { Chrome::new(parent, instance, 96, true) }.unwrap();
        let offers = |popup: &Popup, id: usize| unsafe { GetMenuState(popup.0, id as u32, MF_BYCOMMAND) } != u32::MAX;
        for id in [MENU_RELEASE, MENU_VIEW_ONLY, MENU_REQUEST_CONTROL, MENU_WITHDRAW_CONTROL, MENU_RELATIVE_MOUSE, MENU_GAMEPAD, MENU_CAPS_ACTIONS] {
            assert!(offers(&chrome.input, id), "the input menu lacks command {id}");
            for other in [&chrome.quality, &chrome.system] {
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
    fn native_bar_uses_the_same_controls_and_layout_in_both_presentations() {
        unsafe {
            let instance = HINSTANCE(GetModuleHandleW(None).unwrap().0);
            let parent = CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("fixture"), WS_POPUP, 0, 0, 1280, 800, None, None, None, None).unwrap();
            for dpi in [96u32, 120, 144, 192] {
                let mut chrome = Chrome::new(parent, instance, dpi, true).unwrap();
                chrome.set_heading("Long synthetic viewer name, truncated where necessary");
                chrome.set_connected(true);
                chrome.set_action(MENU_REMOTE_AUDIO, true, true);
                for count in [0usize, 1, 2, 6, 16] {
                    chrome.set_display_tabs((0..count).map(|i| format!("UltraWide Display {i}")).collect(), count.saturating_sub(1));
                    for width in [320, 480, 600, 800, 960, 1400] {
                        let client = RECT { right: chrome.theme.scale(width), bottom: chrome.theme.scale(600), ..Default::default() };
                        let mut last = Vec::new();
                        for full in [false, true] {
                            chrome.set_full_screen(full);
                            chrome.layout(client, full);
                            let mut native = Vec::new();
                            for &(id, h) in &chrome.bar.buttons {
                                if !has_visible_style(h) {
                                    continue;
                                }
                                assert!(GetWindowTextLengthW(h) > 0);
                                let area = placed(parent, h);
                                assert!(
                                    area.left >= 0 && area.right <= client.right && area.top >= 0 && area.bottom <= chrome.viewport(client, full).top,
                                    "control {id} {area:?}"
                                );
                                native.push((id, h, area));
                            }
                            for required in [TOOL_DEVICE, TOOL_ROUTE, TOOL_SOUND, TOOL_MORE, MENU_DISCONNECT] {
                                assert!(native.iter().any(|&(id, _, _)| id == required));
                            }
                            assert_eq!(native.iter().any(|&(id, _, _)| id == TOOL_DISPLAY), count > 1);
                            if count > 1 {
                                assert!(native.iter().any(|&(id, _, _)| id == MENU_DISPLAY + count - 1));
                            }
                            if full {
                                assert_eq!(last, native);
                            }
                            last = native;
                        }
                    }
                }
                chrome.drawer.destroy_fixture_controls();
                for (_, button) in chrome.bar.buttons {
                    DestroyWindow(button).unwrap();
                }
                DestroyWindow(chrome.status).unwrap();
                DestroyWindow(chrome.input_notice).unwrap();
            }
            DestroyWindow(parent).unwrap();
        }
    }

    #[test]
    fn sound_menu_keeps_playback_controls_and_fullscreen_shortcut_in_sync() {
        unsafe {
            let instance = HINSTANCE(GetModuleHandleW(None).unwrap().0);
            let parent = CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("fixture"), WS_POPUP, 0, 0, 600, 400, None, None, None, None).unwrap();
            let mut chrome = Chrome::new(parent, instance, 96, true).unwrap();
            chrome.set_connected(true);
            chrome.set_fullscreen_shortcut("Ctrl+Shift+Enter");
            chrome.set_action(MENU_REMOTE_AUDIO, true, true);
            chrome.set_action(MENU_VIEW_ONLY, true, true);
            chrome.set_full_screen(true);
            let first = chrome.sound_popup().unwrap();
            for id in [MENU_REMOTE_AUDIO, MENU_VIEW_ONLY, MENU_PIN_TOOLBAR] {
                let flags = GetMenuState(first.0, id as u32, MF_BYCOMMAND);
                assert_ne!(flags, u32::MAX);
                assert_ne!(flags & MF_CHECKED.0, 0);
            }
            assert!(chrome.fullscreen_menu_text().ends_with("Ctrl+Shift+Enter"));
            drop(first);
            chrome.set_action(MENU_REMOTE_AUDIO, false, false);
            let next = chrome.sound_popup().unwrap();
            assert_ne!(GetMenuState(next.0, MENU_REMOTE_AUDIO as u32, MF_BYCOMMAND) & MF_GRAYED.0, 0);
            assert_ne!(GetMenuState(next.0, MENU_VIEW_ONLY as u32, MF_BYCOMMAND), u32::MAX);
            DestroyWindow(parent).unwrap();
        }
    }

    #[test]
    fn full_screen_dock_exposes_controls_and_supports_auto_hide() {
        let instance = HINSTANCE(unsafe { GetModuleHandleW(None) }.unwrap().0);
        let parent =
            unsafe { CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("fixture"), WS_OVERLAPPEDWINDOW, 0, 0, 1280, 720, None, None, None, None) }.unwrap();
        let mut chrome = unsafe { Chrome::new(parent, instance, 96, true) }.unwrap();
        let client = RECT { right: 1280, bottom: 720, ..Default::default() };

        chrome.set_full_screen(true);
        unsafe { chrome.layout(client, true) };
        let dock = chrome.full_screen_dock.get();
        assert!(chrome.full_screen_toolbar_visible());
        assert_eq!(dock.top, 0, "pinned fullscreen dock should anchor to top edge");
        assert!(dock.right > dock.left && dock.bottom > dock.top);
        assert!(chrome.point_in_full_screen_dock((dock.left + dock.right) / 2, dock.bottom / 2));

        let disconnect = placed(parent, chrome.bar.button(MENU_DISCONNECT));
        assert!(disconnect.left >= dock.left && disconnect.right <= dock.right);
        assert!(disconnect.top >= dock.top && disconnect.bottom <= dock.bottom);

        assert!(!chrome.toggle_full_screen_pin());
        unsafe { chrome.layout(client, true) };
        let floating = chrome.full_screen_dock.get();
        assert!(floating.top > 0, "unpinned fullscreen dock should float below top edge");

        assert!(chrome.update_full_screen_hover(floating.bottom + 80));
        assert!(!chrome.full_screen_toolbar_visible());
        unsafe { chrome.layout(client, true) };
        assert_eq!(chrome.full_screen_dock.get(), RECT::default());

        assert!(chrome.update_full_screen_hover(2));
        assert!(chrome.full_screen_toolbar_visible());

        unsafe { DestroyWindow(parent) }.unwrap();
    }

    #[test]
    fn relay_switch_is_always_above_the_pinned_readout_and_below_the_quota_warning() {
        let instance = HINSTANCE(unsafe { GetModuleHandleW(None) }.unwrap().0);
        let parent = unsafe { CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!(""), WS_POPUP, 0, 0, 960, 600, None, None, None, None) }.unwrap();
        for dpi in [96, 120, 144, 192] {
            let mut c = unsafe { Chrome::new(parent, instance, dpi, true) }.unwrap();
            c.measured.warning = true;
            let px = |value| c.theme.scale(value);
            for (width, height) in [(180, 90), (240, 180), (380, 500)] {
                let card = RECT { left: px(10), top: px(80), right: px(width + 10), bottom: px(80 + height) };
                let target = c.switch_button(card);
                if height < 154 {
                    assert!(target.is_none());
                    continue;
                }
                let button = target.unwrap();
                assert!(button.left > card.left && button.right < card.right && button.top >= card.top + px(78) && button.bottom <= card.bottom - px(44));
            }
        }
        unsafe { DestroyWindow(parent) }.unwrap();
    }

    #[test]
    fn reconnect_reset_status_visibility_shortcut_labels_and_many_displays_behave_consistently() {
        let instance = HINSTANCE(unsafe { GetModuleHandleW(None) }.unwrap().0);
        let parent = unsafe { CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!(""), WS_POPUP, 0, 0, 960, 600, None, None, None, None) }.unwrap();
        let mut chrome = unsafe { Chrome::new(parent, instance, 96, true) }.unwrap();
        let client = RECT { right: 960, bottom: 600, ..Default::default() };

        // P2-20: Default fullscreen shortcut label matches Ctrl+Alt+Enter.
        assert!(chrome.fullscreen_menu_text().ends_with("\tCtrl+Alt+Enter"));

        // P1-15: 6 long display names at 960px never cover Control Center or Network Pill.
        let labels = (1..=6).map(|i| format!("UltraWide Studio Display #{i}")).collect();
        chrome.set_display_tabs(labels, 5);
        let viewport = chrome.viewport(client, false);
        unsafe {
            chrome.layout(client, false);
        }
        for i in 0..6 {
            assert!(has_visible_style(chrome.bar.button(MENU_DISPLAY + i)));
        }
        assert!(has_visible_style(chrome.bar.button(TOOL_SOUND)));
        assert!(has_visible_style(chrome.bar.button(TOOL_ROUTE)));
        chrome.toggle_network_popover();
        let r = chrome.popover_rect(client, viewport);
        assert!(matches!(chrome.hit_test_topbar(client, viewport, POINT { x: r.left + 20, y: r.top + 12 }), Some(TopBarAction::ConsumePopover)));
        assert!(matches!(chrome.hit_test_topbar(client, viewport, POINT { x: r.left + 20, y: r.bottom - 26 }), Some(TopBarAction::ToggleHud)));
        chrome.close_network_popover();
        // P1-16: reset_metrics clears stale display tabs and closes network popover.
        chrome.toggle_network_popover();
        assert!(chrome.network_popover_open);
        chrome.reset_metrics();
        assert!(!chrome.network_popover_open);
        assert!(chrome.display_labels.is_empty());

        // P2-19: Non-recording status notice makes status control visible.
        assert!(!has_visible_style(chrome.status));
        chrome.set_notice(L::view_only.text());
        unsafe { chrome.layout(client, false) };
        assert!(has_visible_style(chrome.status));
        let ordinary = chrome.viewport(client, false);
        chrome.set_notice(L::input_blocked_elevated.text());
        unsafe { chrome.layout(client, false) };
        assert!(has_visible_style(chrome.input_notice));
        assert!(chrome.viewport(client, false).bottom < ordinary.bottom);
        chrome.set_notice("");
        unsafe { chrome.layout(client, false) };
        assert!(!has_visible_style(chrome.input_notice));
        assert!(!has_visible_style(chrome.status));

        unsafe { DestroyWindow(parent) }.unwrap();
    }
}
