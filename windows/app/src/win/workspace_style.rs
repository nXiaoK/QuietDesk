//! Palette and owner drawing for the native workspace controls.

use windows::Win32::Foundation::{COLORREF, HWND, POINT, RECT, SIZE};
use windows::Win32::Graphics::Dwm::{DWMWA_USE_IMMERSIVE_DARK_MODE, DwmSetWindowAttribute};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::Registry::{HKEY_CURRENT_USER, RRF_RT_REG_DWORD, RegGetValueW};
use windows::Win32::UI::Accessibility::{HCF_HIGHCONTRASTON, HIGHCONTRASTW};
use windows::Win32::UI::Controls::{DRAWITEMSTRUCT, ODS_DISABLED, ODS_FLAGS, ODS_FOCUS, ODS_HOTLIGHT, ODS_NOFOCUSRECT, ODS_SELECTED};
use windows::Win32::UI::WindowsAndMessaging::{
    GetWindowTextLengthW, GetWindowTextW, SPI_GETHIGHCONTRAST, SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS, SystemParametersInfoW,
};
use windows::core::{BOOL, PCWSTR, w};

#[derive(Clone, Copy)]
pub(super) enum Surface {
    Canvas,
    Sidebar,
    Card,
    Inset,
    Hairline,
    Preview,
    Selection,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum TextTone {
    Ink,
    Secondary,
    Muted,
    Emerald,
    Amber,
    Accent,
}

#[derive(Clone, Copy)]
pub(super) enum FontRole {
    Body,
    Emphasis,
    PageTitle,
    SectionTitle,
    Small,
    Code,
}

#[derive(Clone, Copy)]
pub(super) enum NavigationIcon {
    Devices,
    Sharing,
    Settings,
    Add,
    Computer,
    Network,
    Options,
    Ready,
    Account,
    Phone,
    Sound,
    Clipboard,
    FullScreen,
    More,
    Keyboard,
    Close,
}

#[derive(Clone, Copy)]
pub(super) enum ButtonKind {
    Primary,
    Secondary,
    SidebarAction,
    Danger,
    /// A destructive action in a toolbar: the danger colours with the toolbar's icon and weight.
    DangerTool,
    Navigation {
        selected: bool,
        icon: Option<NavigationIcon>,
    },
    Tab {
        selected: bool,
    },
    Tool {
        selected: bool,
        icon: Option<NavigationIcon>,
    },
}

struct Palette {
    high_contrast: bool,
    dark: bool,
    surfaces: [COLORREF; 7],
    text: [COLORREF; 6],
    selection_text: COLORREF,
    selection_outline: COLORREF,
    hot: COLORREF,
    primary: COLORREF,
    primary_pressed: COLORREF,
    primary_text: COLORREF,
    danger: COLORREF,
    danger_fill: COLORREF,
    danger_hot: COLORREF,
    emerald_fill: COLORREF,
    amber_fill: COLORREF,
    preview_dot: COLORREF,
    preview_stroke: COLORREF,
    preview_glass: COLORREF,
    disabled: COLORREF,
    disabled_fill: COLORREF,
}

pub(super) fn system_prefers_dark() -> bool {
    let mut value = 1u32;
    let mut size = size_of::<u32>() as u32;
    let status = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            w!("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"),
            w!("AppsUseLightTheme"),
            RRF_RT_REG_DWORD,
            None,
            Some(std::ptr::from_mut(&mut value).cast()),
            Some(&mut size),
        )
    };
    status.is_ok() && value == 0
}

impl Palette {
    fn light() -> Self {
        Self {
            high_contrast: false,
            dark: false,
            surfaces: [rgb(0xF5F7FB), rgb(0xF1F5FB), rgb(0xFFFFFF), rgb(0xF2F4FA), rgb(0xE2E9F2), rgb(0xEEF0F8), rgb(0xE6EFFF)],
            text: [rgb(0x17253A), rgb(0x52647E), rgb(0x5E6983), rgb(0x11684F), rgb(0x805311), rgb(0x1D5ACA)],
            selection_text: rgb(0x17253A),
            selection_outline: rgb(0xB9CDF5),
            hot: rgb(0xE6EFFF),
            primary: rgb(0x1D5ACA),
            primary_pressed: rgb(0x153F93),
            primary_text: rgb(0xFFFFFF),
            danger: rgb(0xA8273C),
            danger_fill: rgb(0xFBE9EC),
            danger_hot: rgb(0xF6D5DB),
            emerald_fill: rgb(0xE2F3EA),
            amber_fill: rgb(0xFBF0DC),
            preview_dot: rgb(0xCBDCF7),
            preview_stroke: rgb(0x91B4EC),
            preview_glass: rgb(0xFFFFFF),
            disabled: rgb(0x5E6983),
            disabled_fill: rgb(0xEEF0F8),
        }
    }

    fn dark() -> Self {
        Self {
            high_contrast: false,
            dark: true,
            surfaces: [rgb(0x1B1E30), rgb(0x202337), rgb(0x23263A), rgb(0x1E2134), rgb(0x373C56), rgb(0x2F344E), rgb(0x263E63)],
            text: [rgb(0xEFF1FA), rgb(0xB2B9D1), rgb(0xA5AEC8), rgb(0x82E1BD), rgb(0xFFCE89), rgb(0xA6C7FF)],
            selection_text: rgb(0xEFF1FA),
            selection_outline: rgb(0x365884),
            hot: rgb(0x2B3350),
            primary: rgb(0x215AAA),
            primary_pressed: rgb(0x17498F),
            primary_text: rgb(0xFFFFFF),
            danger: rgb(0xFF9DAB),
            danger_fill: rgb(0x3F222C),
            danger_hot: rgb(0x522B38),
            emerald_fill: rgb(0x1C3A33),
            amber_fill: rgb(0x3E311E),
            preview_dot: rgb(0x3B4366),
            preview_stroke: rgb(0x6E89BF),
            preview_glass: rgb(0x23263A),
            disabled: rgb(0x7A839E),
            disabled_fill: rgb(0x1E2134),
        }
    }

    fn system() -> Self {
        let mut contrast = HIGHCONTRASTW { cbSize: size_of::<HIGHCONTRASTW>() as u32, ..Default::default() };
        let high_contrast = unsafe {
            SystemParametersInfoW(SPI_GETHIGHCONTRAST, contrast.cbSize, Some(std::ptr::from_mut(&mut contrast).cast()), SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0))
                .is_ok()
                && contrast.dwFlags.contains(HCF_HIGHCONTRASTON)
        };
        if high_contrast {
            let system = |index| COLORREF(unsafe { GetSysColor(index) });
            let background = system(COLOR_WINDOW);
            let foreground = system(COLOR_WINDOWTEXT);
            let highlight = system(COLOR_HIGHLIGHT);
            let highlight_text = system(COLOR_HIGHLIGHTTEXT);
            return Self {
                high_contrast,
                dark: false,
                surfaces: [background, background, background, background, foreground, background, highlight],
                text: [foreground; 6],
                selection_text: highlight_text,
                selection_outline: highlight,
                hot: highlight,
                primary: highlight,
                primary_pressed: foreground,
                primary_text: highlight_text,
                danger: foreground,
                danger_fill: background,
                danger_hot: highlight,
                emerald_fill: background,
                amber_fill: background,
                preview_dot: foreground,
                preview_stroke: foreground,
                preview_glass: background,
                disabled: system(COLOR_GRAYTEXT),
                disabled_fill: background,
            };
        }

        if system_prefers_dark() { Self::dark() } else { Self::light() }
    }
}

/// One account device as the account lists draw it: every field comes from the account snapshot.
#[derive(Clone, Default, PartialEq, Eq)]
pub(super) struct DeviceRow {
    pub name: String,
    pub detail: String,
    pub status: String,
    pub tone: Option<TextTone>,
    pub local: bool,
    pub handheld: bool,
}

pub(super) struct Theme {
    dpi: u32,
    fonts: [HFONT; 6],
    palette: Palette,
    brushes: [HBRUSH; 7],
}

impl Theme {
    pub(super) fn new(dpi: u32) -> Self {
        let font = |height, weight: FONT_WEIGHT, family: PCWSTR| unsafe {
            CreateFontW(
                -scale(dpi, height),
                0,
                0,
                0,
                weight.0 as i32,
                0,
                0,
                0,
                DEFAULT_CHARSET,
                OUT_DEFAULT_PRECIS,
                CLIP_DEFAULT_PRECIS,
                DEFAULT_QUALITY,
                0,
                family,
            )
        };
        let fonts = [
            font(14, FW_NORMAL, w!("Segoe UI")),
            font(14, FW_SEMIBOLD, w!("Segoe UI")),
            font(26, FW_BOLD, w!("Segoe UI")),
            font(16, FW_SEMIBOLD, w!("Segoe UI")),
            font(12, FW_NORMAL, w!("Segoe UI")),
            font(18, FW_SEMIBOLD, w!("Consolas")),
        ];
        let palette = Palette::system();
        let brushes = palette.surfaces.map(|color| unsafe { CreateSolidBrush(color) });
        Self { dpi, fonts, palette, brushes }
    }

    pub(super) fn refresh_palette(&mut self) {
        let palette = Palette::system();
        let brushes = palette.surfaces.map(|color| unsafe { CreateSolidBrush(color) });
        for brush in std::mem::replace(&mut self.brushes, brushes) {
            let _ = unsafe { DeleteObject(brush.into()) };
        }
        self.palette = palette;
    }

    pub(super) fn apply_window_frame(&self, window: HWND) {
        let dark = BOOL::from(self.palette.dark && !self.palette.high_contrast);
        let _ = unsafe { DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE, std::ptr::from_ref(&dark).cast(), size_of::<BOOL>() as u32) };
    }

    pub(super) fn scale(&self, value: i32) -> i32 {
        scale(self.dpi, value)
    }

    pub(super) fn font(&self, role: FontRole) -> HFONT {
        let font = self.fonts[role as usize];
        if font.is_invalid() { HFONT(unsafe { GetStockObject(DEFAULT_GUI_FONT) }.0) } else { font }
    }

    pub(super) fn color(&self, tone: TextTone) -> COLORREF {
        self.palette.text[tone as usize]
    }

    pub(super) fn surface_color(&self, surface: Surface) -> COLORREF {
        self.palette.surfaces[surface as usize]
    }

    pub(super) fn fill(&self, dc: HDC, rect: &RECT, surface: Surface) {
        unsafe { FillRect(dc, rect, self.brushes[surface as usize]) };
    }

    pub(super) fn card(&self, dc: HDC, rect: &RECT) {
        round_box(dc, rect, self.scale(20), self.surface_color(Surface::Card), self.surface_color(Surface::Hairline));
    }

    pub(super) fn field(&self, dc: HDC, rect: &RECT, surface: Surface) {
        round_box(dc, rect, self.scale(12), self.surface_color(surface), self.surface_color(Surface::Hairline));
    }

    pub(super) fn app_mark(&self, dc: HDC, x: i32, y: i32) {
        let color = if self.palette.high_contrast { self.color(TextTone::Ink) } else { self.palette.primary };
        unsafe {
            let saved = SaveDC(dc);
            SelectObject(dc, GetStockObject(DC_PEN));
            SelectObject(dc, GetStockObject(NULL_BRUSH));
            SetDCPenColor(dc, color);
            for offset in [0, self.scale(6)] {
                let size = self.scale(14);
                let radius = self.scale(5);
                let (left, top) = (x + offset, y + offset);
                let _ = RoundRect(dc, left, top, left + size, top + size, radius, radius);
            }
            let _ = RestoreDC(dc, saved);
        }
    }

    pub(super) fn sharing_indicator(&self, dc: HDC, x: i32, y: i32, active: bool) {
        let color = if active && !self.palette.high_contrast { self.color(TextTone::Emerald) } else { self.color(TextTone::Muted) };
        self.dot(dc, x, y, self.scale(7), color);
    }

    pub(super) fn device_preview(&self, dc: HDC, rect: &RECT) {
        let bounds = |left, top, right, bottom| RECT { left, top, right, bottom };
        let preview = self.surface_color(Surface::Preview);
        round_box(dc, rect, self.scale(16), preview, self.surface_color(Surface::Hairline));

        let margin = self.scale(12);
        let step = self.scale(19).max(1) as usize;
        if !self.palette.high_contrast {
            for y in (rect.top + margin..rect.bottom - margin).step_by(step) {
                for x in (rect.left + margin..rect.right - margin).step_by(step) {
                    let _ = unsafe { SetPixelV(dc, x, y, self.palette.preview_dot) };
                }
            }
        }

        if rect.right - rect.left < self.scale(174) || rect.bottom - rect.top < self.scale(128) {
            return;
        }

        let mid_x = (rect.left + rect.right) / 2;
        let mid_y = (rect.top + rect.bottom) / 2 - self.scale(25);
        let x = |n| mid_x + self.scale(n);
        let y = |n| mid_y + self.scale(n);
        let stroke = if self.palette.high_contrast { self.color(TextTone::Ink) } else { self.palette.preview_stroke };
        let glass = if self.palette.high_contrast { preview } else { self.palette.preview_glass };
        for window in [bounds(x(-78), y(-43), x(18), y(19)), bounds(x(-13), y(-13), x(79), y(47))] {
            round_box(dc, &window, self.scale(18), glass, stroke);
            for offset in [12, 20, 28] {
                self.dot(dc, window.left + self.scale(offset), window.top + self.scale(10), self.scale(4), stroke);
            }
        }
        self.dot(dc, x(-13), y(19), self.scale(7), self.palette.primary);
    }

    fn dot(&self, dc: HDC, x: i32, y: i32, size: i32, color: COLORREF) {
        unsafe {
            let saved = SaveDC(dc);
            SelectObject(dc, GetStockObject(NULL_PEN));
            SelectObject(dc, GetStockObject(DC_BRUSH));
            SetDCBrushColor(dc, color);
            let left = x - size / 2;
            let top = y - size / 2;
            let _ = Ellipse(dc, left, top, left + size, top + size);
            let _ = RestoreDC(dc, saved);
        }
    }

    pub(super) fn control_colors(&self, dc: HDC, surface: Surface, tone: TextTone) -> HBRUSH {
        let color = if self.palette.high_contrast && matches!(surface, Surface::Selection) { self.palette.selection_text } else { self.color(tone) };
        unsafe {
            SetTextColor(dc, color);
            SetBkColor(dc, self.surface_color(surface));
            SetBkMode(dc, OPAQUE);
        }
        self.brushes[surface as usize]
    }

    pub(super) fn draw_button(&self, item: &DRAWITEMSTRUCT, kind: ButtonKind) {
        let length = unsafe { GetWindowTextLengthW(item.hwndItem) } as usize;
        let mut label = vec![0; length + 1];
        let length = unsafe { GetWindowTextW(item.hwndItem, &mut label) } as usize;
        self.paint_item(item, &mut label[..length], kind);
    }

    pub(super) fn draw_policy_choice(&self, item: &DRAWITEMSTRUCT, label: &str) {
        let mut bounds = item.rcItem;
        let disabled = item.itemState.0 & ODS_DISABLED.0 != 0;
        let highlighted = item.itemState.0 & ODS_SELECTED.0 != 0 && !disabled;
        self.fill(item.hDC, &bounds, if highlighted { Surface::Selection } else { Surface::Card });
        bounds.left += 4;
        let mut text: Vec<u16> = label.encode_utf16().collect();
        unsafe {
            SetBkMode(item.hDC, TRANSPARENT);
            SetTextColor(
                item.hDC,
                if disabled {
                    self.palette.disabled
                } else if highlighted && self.palette.high_contrast {
                    self.palette.selection_text
                } else {
                    self.color(TextTone::Ink)
                },
            );
            DrawTextW(item.hDC, &mut text, &mut bounds, DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
        }
    }

    pub(super) fn draw_device(&self, item: &DRAWITEMSTRUCT, label: &str) {
        if item.itemID == u32::MAX {
            self.fill(item.hDC, &item.rcItem, Surface::Sidebar);
            return;
        }
        let mut label: Vec<u16> = label.encode_utf16().collect();
        self.paint_item(item, &mut label, ButtonKind::Navigation { selected: false, icon: Some(NavigationIcon::Computer) });
    }

    /// Two-line account device row: icon tile, name with a 本机 tag, details, and a status pill on the right.
    pub(super) fn draw_device_row(&self, item: &DRAWITEMSTRUCT, row: &DeviceRow) {
        let dc = item.hDC;
        let palette = &self.palette;
        let bounds = item.rcItem;
        let selected = item.itemState.0 & ODS_SELECTED.0 != 0;
        let focused = item.itemState.0 & ODS_FOCUS.0 != 0 && item.itemState.0 & ODS_NOFOCUSRECT.0 == 0;
        let card = self.surface_color(Surface::Card);
        self.fill(dc, &bounds, Surface::Card);
        let inner = RECT {
            left: bounds.left + self.scale(2),
            top: bounds.top + self.scale(2),
            right: bounds.right - self.scale(2),
            bottom: bounds.bottom - self.scale(2),
        };
        if selected {
            let outline = if palette.high_contrast { self.surface_color(Surface::Selection) } else { palette.selection_outline };
            round_box(dc, &inner, self.scale(12), self.surface_color(Surface::Selection), outline);
        } else {
            let line = RECT { left: bounds.left + self.scale(48), top: bounds.bottom - 1, right: bounds.right - self.scale(8), bottom: bounds.bottom };
            self.fill(dc, &line, Surface::Hairline);
        }
        let plain = |tone| if selected && palette.high_contrast { palette.selection_text } else { self.color(tone) };
        let middle = (bounds.top + bounds.bottom) / 2;
        let tile =
            RECT { left: bounds.left + self.scale(10), top: middle - self.scale(15), right: bounds.left + self.scale(40), bottom: middle + self.scale(15) };
        if !palette.high_contrast {
            round_box(dc, &tile, self.scale(10), if selected { card } else { self.surface_color(Surface::Selection) }, self.surface_color(Surface::Hairline));
        }
        let icon = if row.handheld { NavigationIcon::Phone } else { NavigationIcon::Computer };
        let icon_color = if palette.high_contrast { plain(TextTone::Ink) } else { palette.primary };
        self.draw_icon(dc, icon, tile.left + self.scale(8), tile.top + self.scale(8), icon_color);
        unsafe {
            let saved = SaveDC(dc);
            SetBkMode(dc, TRANSPARENT);
            let measure = |text: &[u16]| {
                let mut size = SIZE::default();
                let _ = GetTextExtentPoint32W(dc, text, &mut size);
                size.cx
            };
            let mut right = bounds.right - self.scale(12);
            let pill = |label: &str, tone: Option<TextTone>, right: &mut i32| {
                if label.is_empty() {
                    return;
                }
                let mut text: Vec<u16> = label.encode_utf16().collect();
                SelectObject(dc, self.font(FontRole::Small).into());
                let width = measure(&text) + self.scale(16);
                let mut rect = RECT { left: (*right - width).max(tile.right), top: middle - self.scale(10), right: *right, bottom: middle + self.scale(10) };
                let (fill, ink) = match tone {
                    _ if palette.high_contrast => (if selected { self.surface_color(Surface::Selection) } else { card }, plain(TextTone::Ink)),
                    Some(TextTone::Emerald) => (palette.emerald_fill, self.color(TextTone::Emerald)),
                    Some(TextTone::Amber) => (palette.amber_fill, self.color(TextTone::Amber)),
                    Some(TextTone::Accent) => (card, self.color(TextTone::Accent)),
                    _ => (self.surface_color(Surface::Inset), self.color(TextTone::Secondary)),
                };
                let outline = if palette.high_contrast || tone == Some(TextTone::Accent) { self.surface_color(Surface::Hairline) } else { fill };
                round_box(dc, &rect, self.scale(20), fill, outline);
                SetTextColor(dc, ink);
                DrawTextW(dc, &mut text, &mut rect, DT_CENTER | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX | DT_END_ELLIPSIS);
                *right = rect.left - self.scale(6);
            };
            pill(&row.status, row.tone, &mut right);
            if row.local {
                pill("本机", Some(TextTone::Accent), &mut right);
            }
            let left = tile.right + self.scale(10);
            let single = row.detail.is_empty();
            let mut name: Vec<u16> = row.name.encode_utf16().collect();
            let mut name_bounds = if single {
                RECT { left, top: bounds.top, right, bottom: bounds.bottom }
            } else {
                RECT { left, top: middle - self.scale(18), right, bottom: middle }
            };
            if name_bounds.right > name_bounds.left {
                SelectObject(dc, self.font(FontRole::Emphasis).into());
                SetTextColor(dc, plain(TextTone::Ink));
                DrawTextW(dc, &mut name, &mut name_bounds, DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX | DT_END_ELLIPSIS);
                if !single {
                    let mut detail: Vec<u16> = row.detail.encode_utf16().collect();
                    let mut detail_bounds = RECT { left, top: middle, right, bottom: middle + self.scale(17) };
                    SelectObject(dc, self.font(FontRole::Small).into());
                    SetTextColor(dc, plain(TextTone::Secondary));
                    DrawTextW(dc, &mut detail, &mut detail_bounds, DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX | DT_END_ELLIPSIS);
                }
            }
            if focused {
                let inset = self.scale(4);
                let focus = RECT { left: bounds.left + inset, top: bounds.top + inset, right: bounds.right - inset, bottom: bounds.bottom - inset };
                if palette.high_contrast {
                    let _ = DrawFocusRect(dc, &focus);
                } else {
                    SelectObject(dc, GetStockObject(DC_PEN));
                    SelectObject(dc, GetStockObject(NULL_BRUSH));
                    SetDCPenColor(dc, palette.primary);
                    let radius = self.scale(9);
                    let _ = RoundRect(dc, focus.left, focus.top, focus.right, focus.bottom, radius, radius);
                }
            }
            let _ = RestoreDC(dc, saved);
        }
    }

    fn paint_item(&self, item: &DRAWITEMSTRUCT, label: &mut [u16], kind: ButtonKind) {
        let dc = item.hDC;
        let palette = &self.palette;
        let has_state = |flag: ODS_FLAGS| item.itemState.0 & flag.0 != 0;
        let pressed = has_state(ODS_SELECTED);
        let enabled = !has_state(ODS_DISABLED);
        let hot = enabled && (pressed || has_state(ODS_HOTLIGHT));
        let focused = has_state(ODS_FOCUS) && !has_state(ODS_NOFOCUSRECT);
        let ink = self.color(TextTone::Ink);
        let secondary = self.color(TextTone::Secondary);
        let accent = self.color(TextTone::Accent);
        let canvas = self.surface_color(Surface::Canvas);
        let card = self.surface_color(Surface::Card);
        let sidebar = self.surface_color(Surface::Sidebar);
        let selection = self.surface_color(Surface::Selection);
        let border = self.surface_color(Surface::Hairline);
        let hot_text = if hot && palette.high_contrast { palette.selection_text } else { ink };
        let (surface, fill, outline, text, role, icon, align) = match kind {
            ButtonKind::Primary => {
                let fill = if !enabled {
                    palette.disabled_fill
                } else if hot {
                    palette.primary_pressed
                } else {
                    palette.primary
                };
                let outline = if enabled { fill } else { border };
                let text = if hot && palette.high_contrast { card } else { palette.primary_text };
                (Surface::Card, fill, outline, text, FontRole::Emphasis, None, DT_CENTER)
            }
            ButtonKind::Secondary => {
                let fill = if !enabled {
                    palette.disabled_fill
                } else if hot {
                    palette.hot
                } else {
                    card
                };
                (Surface::Card, fill, border, hot_text, FontRole::Body, None, DT_CENTER)
            }
            ButtonKind::SidebarAction => {
                let fill = if !enabled {
                    palette.disabled_fill
                } else if hot {
                    palette.hot
                } else {
                    card
                };
                (Surface::Sidebar, fill, border, hot_text, FontRole::Emphasis, Some(NavigationIcon::Add), DT_LEFT)
            }
            ButtonKind::Danger | ButtonKind::DangerTool => {
                let fill = if !enabled {
                    palette.disabled_fill
                } else if hot {
                    palette.danger_hot
                } else {
                    palette.danger_fill
                };
                let outline = if palette.high_contrast { border } else { fill };
                let text = if hot && palette.high_contrast { palette.selection_text } else { palette.danger };
                if matches!(kind, ButtonKind::DangerTool) {
                    (Surface::Card, fill, outline, text, FontRole::Body, Some(NavigationIcon::Close), DT_CENTER)
                } else {
                    (Surface::Card, fill, outline, text, FontRole::Emphasis, None, DT_CENTER)
                }
            }
            ButtonKind::Navigation { selected, icon } => {
                let (fill, text, role) = if selected || pressed {
                    (selection, palette.selection_text, FontRole::Emphasis)
                } else if hot {
                    (palette.hot, hot_text, FontRole::Body)
                } else {
                    (sidebar, ink, FontRole::Body)
                };
                (Surface::Sidebar, fill, fill, text, role, icon, DT_LEFT)
            }
            ButtonKind::Tab { selected } => {
                let (fill, text, role) = if selected && palette.high_contrast {
                    (selection, palette.selection_text, FontRole::Emphasis)
                } else if selected {
                    (canvas, accent, FontRole::Emphasis)
                } else if hot {
                    (palette.hot, hot_text, FontRole::Body)
                } else {
                    (canvas, secondary, FontRole::Body)
                };
                (Surface::Canvas, fill, fill, text, role, None, DT_CENTER)
            }
            ButtonKind::Tool { selected, icon } => {
                let (fill, text, role) = if selected {
                    (selection, palette.selection_text, FontRole::Emphasis)
                } else if hot {
                    (palette.hot, hot_text, FontRole::Body)
                } else {
                    (card, ink, FontRole::Body)
                };
                (Surface::Card, fill, fill, text, role, icon, DT_CENTER)
            }
        };

        self.fill(dc, &item.rcItem, surface);
        let mut bounds = item.rcItem;
        if matches!(kind, ButtonKind::Navigation { .. }) {
            bounds.top += self.scale(1);
            bounds.bottom -= self.scale(1);
        }
        round_box(dc, &bounds, self.scale(12), fill, outline);

        let text = if enabled { text } else { palette.disabled };
        let mut text_bounds = RECT { left: bounds.left + self.scale(10), right: bounds.right - self.scale(10), ..bounds };
        unsafe {
            let saved = SaveDC(dc);
            SelectObject(dc, self.font(role).into());
            SetTextColor(dc, text);
            SetBkMode(dc, TRANSPARENT);
            let mut text_size = SIZE::default();
            let _ = GetTextExtentPoint32W(dc, label, &mut text_size);
            let text_align = if let Some(icon) = icon {
                let middle = (bounds.top + bounds.bottom) / 2;
                let icon_and_gap = self.scale(if label.is_empty() { 14 } else { 20 });
                let mut icon_left = text_bounds.left;
                if align == DT_CENTER {
                    let width = bounds.right - bounds.left;
                    let text_space = (width - self.scale(12)).max(0);
                    let group_width = (text_size.cx + icon_and_gap).min(text_space.max(self.scale(14)));
                    icon_left = (bounds.left + bounds.right - group_width) / 2;
                }
                let icon_color =
                    if enabled && !hot && !palette.high_contrast && matches!(kind, ButtonKind::Navigation { selected: false, .. }) { secondary } else { text };
                self.draw_icon(dc, icon, icon_left, middle - self.scale(7), icon_color);
                text_bounds.left = icon_left + if align == DT_CENTER { icon_and_gap } else { self.scale(23) };
                DT_LEFT
            } else {
                align
            };
            if !label.is_empty() && text_bounds.right > text_bounds.left {
                DrawTextW(dc, label, &mut text_bounds, text_align | DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
            }
            if matches!(kind, ButtonKind::Tab { selected: true }) && enabled && !palette.high_contrast {
                let width = text_size.cx.min((bounds.right - bounds.left - self.scale(20)).max(0));
                let mid = (bounds.left + bounds.right) / 2;
                let underline = RECT { left: mid - width / 2, right: mid - width / 2 + width, top: bounds.bottom - self.scale(2), bottom: bounds.bottom };
                solid_shape(dc, &underline, 0, palette.primary);
            }
            if matches!(kind, ButtonKind::Navigation { icon: Some(NavigationIcon::Computer), .. }) && pressed && !palette.high_contrast {
                let indicator =
                    RECT { left: bounds.left, top: bounds.top + self.scale(6), right: bounds.left + self.scale(2), bottom: bounds.bottom - self.scale(6) };
                solid_shape(dc, &indicator, self.scale(2), palette.primary);
            }
            if focused {
                let inset = self.scale(3);
                let focus = RECT { left: bounds.left + inset, top: bounds.top + inset, right: bounds.right - inset, bottom: bounds.bottom - inset };
                if palette.high_contrast {
                    let _ = DrawFocusRect(dc, &focus);
                } else {
                    SelectObject(dc, GetStockObject(DC_PEN));
                    SelectObject(dc, GetStockObject(NULL_BRUSH));
                    SetDCPenColor(dc, if matches!(kind, ButtonKind::Primary) { card } else { palette.primary });
                    let radius = self.scale(7);
                    let _ = RoundRect(dc, focus.left, focus.top, focus.right, focus.bottom, radius, radius);
                }
            }
            let _ = RestoreDC(dc, saved);
        }
    }

    pub(super) fn draw_icon(&self, dc: HDC, icon: NavigationIcon, x: i32, y: i32, color: COLORREF) {
        let at_x = |offset| x + self.scale(offset);
        let at_y = |offset| y + self.scale(offset);
        let point = |x, y| POINT { x: at_x(x), y: at_y(y) };
        let line = |path: &[POINT]| {
            let _ = unsafe { Polyline(dc, path) };
        };
        let rect = |left, top, right, bottom| {
            let _ = unsafe { Rectangle(dc, at_x(left), at_y(top), at_x(right), at_y(bottom)) };
        };
        unsafe {
            let saved = SaveDC(dc);
            SelectObject(dc, GetStockObject(DC_PEN));
            SelectObject(dc, GetStockObject(NULL_BRUSH));
            SetDCPenColor(dc, color);
            match icon {
                NavigationIcon::Devices => {
                    rect(0, 0, 6, 6);
                    rect(8, 0, 14, 6);
                    rect(0, 8, 6, 14);
                    rect(8, 8, 14, 14);
                }
                NavigationIcon::Sharing => {
                    line(&[point(4, 5), point(1, 5), point(1, 13), point(13, 13), point(13, 5), point(10, 5)]);
                    line(&[point(4, 3), point(7, 0), point(10, 3)]);
                    line(&[point(7, 0), point(7, 9)]);
                }
                NavigationIcon::Settings => {
                    let _ = Ellipse(dc, at_x(3), at_y(3), at_x(11), at_y(11));
                    let _ = Ellipse(dc, at_x(5), at_y(5), at_x(9), at_y(9));
                    for (inner_x, inner_y, outer_x, outer_y) in
                        [(7, 3, 7, 1), (10, 4, 12, 2), (11, 7, 13, 7), (10, 10, 12, 12), (7, 11, 7, 13), (4, 10, 2, 12), (3, 7, 1, 7), (4, 4, 2, 2)]
                    {
                        line(&[point(inner_x, inner_y), point(outer_x, outer_y)]);
                    }
                }
                NavigationIcon::Options => {
                    for (adjustment, center) in [(2, 4), (7, 9), (12, 6)] {
                        line(&[point(0, adjustment), point(center - 2, adjustment)]);
                        line(&[point(center + 2, adjustment), point(14, adjustment)]);
                        let _ = Ellipse(dc, at_x(center - 2), at_y(adjustment - 2), at_x(center + 3), at_y(adjustment + 3));
                    }
                }
                NavigationIcon::Add => {
                    line(&[point(2, 7), point(13, 7)]);
                    line(&[point(7, 2), point(7, 13)]);
                }
                NavigationIcon::Computer => {
                    rect(0, 1, 14, 11);
                    line(&[point(7, 10), point(7, 13)]);
                    line(&[point(3, 13), point(11, 13)]);
                }
                NavigationIcon::Network => {
                    line(&[point(7, 5), point(7, 8), point(2, 8), point(2, 10)]);
                    line(&[point(7, 8), point(12, 8), point(12, 10)]);
                    rect(5, 1, 10, 6);
                    rect(0, 10, 5, 15);
                    rect(10, 10, 15, 15);
                }
                NavigationIcon::Account => {
                    let _ = Ellipse(dc, at_x(4), at_y(0), at_x(11), at_y(7));
                    line(&[point(1, 14), point(1, 12), point(4, 9), point(10, 9), point(13, 12), point(13, 14)]);
                }
                NavigationIcon::Phone => {
                    let _ = RoundRect(dc, at_x(3), at_y(0), at_x(12), at_y(15), self.scale(3), self.scale(3));
                    line(&[point(6, 12), point(9, 12)]);
                }
                NavigationIcon::Sound => {
                    line(&[point(1, 5), point(4, 5), point(8, 1), point(8, 13), point(4, 9), point(1, 9), point(1, 5)]);
                    line(&[point(10, 5), point(11, 7), point(10, 9)]);
                    line(&[point(12, 3), point(14, 7), point(12, 11)]);
                }
                NavigationIcon::Clipboard => {
                    rect(1, 2, 13, 15);
                    rect(4, 0, 10, 4);
                    line(&[point(4, 8), point(10, 8)]);
                    line(&[point(4, 11), point(10, 11)]);
                }
                NavigationIcon::FullScreen => {
                    line(&[point(0, 4), point(0, 0), point(5, 0)]);
                    line(&[point(9, 0), point(14, 0), point(14, 5)]);
                    line(&[point(14, 9), point(14, 14), point(9, 14)]);
                    line(&[point(4, 14), point(0, 14), point(0, 9)]);
                }
                NavigationIcon::More => {
                    let _ = Ellipse(dc, at_x(0), at_y(0), at_x(15), at_y(15));
                    for dot in [3, 6, 9] {
                        rect(dot, 6, dot + 2, 8);
                    }
                }
                NavigationIcon::Keyboard => {
                    let _ = RoundRect(dc, at_x(0), at_y(2), at_x(15), at_y(13), self.scale(3), self.scale(3));
                    for key in [3, 6, 9] {
                        rect(key, 5, key + 2, 7);
                    }
                    line(&[point(4, 10), point(11, 10)]);
                }
                NavigationIcon::Close => {
                    line(&[point(3, 3), point(12, 12)]);
                    line(&[point(11, 3), point(2, 12)]);
                }
                NavigationIcon::Ready => {
                    line(&[point(7, 1), point(13, 4), point(12, 9), point(7, 13), point(2, 9), point(1, 4), point(7, 1)]);
                    line(&[point(4, 7), point(6, 9), point(10, 5)]);
                }
            }
            let _ = RestoreDC(dc, saved);
        }
    }
}

impl Drop for Theme {
    fn drop(&mut self) {
        unsafe {
            for font in self.fonts {
                let _ = DeleteObject(font.into());
            }
            for brush in self.brushes {
                let _ = DeleteObject(brush.into());
            }
        }
    }
}

fn scale(dpi: u32, value: i32) -> i32 {
    (value as f32 * dpi as f32 / 96.0).round() as i32
}

const fn rgb(hex: u32) -> COLORREF {
    COLORREF(((hex & 0xFF) << 16) | (hex & 0xFF00) | ((hex >> 16) & 0xFF))
}

fn solid_shape(dc: HDC, rect: &RECT, diameter: i32, color: COLORREF) {
    if diameter > 0 {
        round_box(dc, rect, diameter, color, color);
        return;
    }
    unsafe {
        let saved = SaveDC(dc);
        SetDCBrushColor(dc, color);
        FillRect(dc, rect, HBRUSH(GetStockObject(DC_BRUSH).0));
        let _ = RestoreDC(dc, saved);
    }
}

fn round_box(dc: HDC, rect: &RECT, diameter: i32, fill: COLORREF, outline: COLORREF) {
    unsafe {
        let saved = SaveDC(dc);
        SelectObject(dc, GetStockObject(DC_PEN));
        SelectObject(dc, GetStockObject(DC_BRUSH));
        SetDCPenColor(dc, outline);
        SetDCBrushColor(dc, fill);
        let _ = RoundRect(dc, rect.left, rect.top, rect.right, rect.bottom, diameter, diameter);
        let _ = RestoreDC(dc, saved);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn palettes_match_macos_desk_palette_tokens() {
        let light = Palette::light();
        assert!(!light.dark);
        assert_eq!(light.surfaces[Surface::Canvas as usize], rgb(0xF5F7FB));
        assert_eq!(light.surfaces[Surface::Sidebar as usize], rgb(0xF1F5FB));
        assert_eq!(light.surfaces[Surface::Card as usize], rgb(0xFFFFFF));
        assert_eq!(light.surfaces[Surface::Hairline as usize], rgb(0xE2E9F2));
        assert_eq!(light.text[TextTone::Ink as usize], rgb(0x17253A));
        assert_eq!(light.primary, rgb(0x1D5ACA));
        assert_eq!(light.danger, rgb(0xA8273C));

        let dark = Palette::dark();
        assert!(dark.dark);
        assert_eq!(dark.surfaces[Surface::Canvas as usize], rgb(0x1B1E30));
        assert_eq!(dark.surfaces[Surface::Sidebar as usize], rgb(0x202337));
        assert_eq!(dark.surfaces[Surface::Card as usize], rgb(0x23263A));
        assert_eq!(dark.surfaces[Surface::Hairline as usize], rgb(0x373C56));
        assert_eq!(dark.text[TextTone::Ink as usize], rgb(0xEFF1FA));
        assert_eq!(dark.primary, rgb(0x215AAA));
        assert_eq!(dark.danger, rgb(0xFF9DAB));
        assert_ne!(dark.surfaces[Surface::Card as usize], dark.text[TextTone::Ink as usize]);
    }
}
