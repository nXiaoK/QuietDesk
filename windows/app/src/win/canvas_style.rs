//! Native rendering for the active remote session canvas and its toolbar.

use windows::Win32::Foundation::{COLORREF, HWND, POINT, RECT};
use windows::Win32::Graphics::Dwm::{
    DWM_WINDOW_CORNER_PREFERENCE, DWMWA_USE_IMMERSIVE_DARK_MODE, DWMWA_WINDOW_CORNER_PREFERENCE, DWMWCP_ROUND, DwmSetWindowAttribute,
};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::Registry::{HKEY_CURRENT_USER, RRF_RT_REG_DWORD, RegGetValueW};
use windows::Win32::UI::Accessibility::{HCF_HIGHCONTRASTON, HIGHCONTRASTW};
use windows::Win32::UI::Controls::{DRAWITEMSTRUCT, ODS_DISABLED, ODS_FLAGS, ODS_FOCUS, ODS_HOTLIGHT, ODS_NOFOCUSRECT, ODS_SELECTED};
use windows::Win32::UI::WindowsAndMessaging::{
    GetWindowTextLengthW, GetWindowTextW, SPI_GETHIGHCONTRAST, SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS, SystemParametersInfoW,
};
use windows::core::{BOOL, PCWSTR, w};

#[derive(Clone, Copy)]
pub enum Surface {
    Sidebar,
    Card,
    Hairline,
    Preview,
    Selection,
    Toolbar,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum TextTone {
    Ink,
    Secondary,
    Muted,
    Emerald,
    Amber,
}

#[derive(Clone, Copy)]
pub enum FontRole {
    Body,
    Emphasis,
    SectionTitle,
    Small,
    Code,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum NavigationIcon {
    Close,
    Computer,
    More,
    Shield,
    Sound,
    SoundMuted,
}

#[derive(Clone, Copy)]
pub(super) enum ButtonKind {
    Primary,
    Secondary,
    SessionTool { icon: Option<NavigationIcon>, display: bool, disconnect: bool },
    Tool { selected: bool, icon: Option<NavigationIcon> },
}

struct Palette {
    high_contrast: bool,
    dark: bool,
    surfaces: [COLORREF; 6],
    text: [COLORREF; 5],
    selection_text: COLORREF,
    hot: COLORREF,
    primary: COLORREF,
    primary_pressed: COLORREF,
    primary_text: COLORREF,
    danger: COLORREF,
    danger_fill: COLORREF,
    danger_hot: COLORREF,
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
            surfaces: [rgb(0xF5F5F6), rgb(0xFFFFFF), rgb(0xE5E5E7), rgb(0xECECEE), rgb(0xEBF4FF), rgb(0xF2F2F4)],
            text: [rgb(0x1D1D1F), rgb(0x53555B), rgb(0x6E6E73), rgb(0x067448), rgb(0x805311)],
            selection_text: rgb(0x1D1D1F),
            hot: rgb(0xEFEFF1),
            primary: rgb(0x0965C9),
            primary_pressed: rgb(0x074FA0),
            primary_text: rgb(0xFFFFFF),
            danger: rgb(0xD93025),
            danger_fill: rgb(0xFCE8E6),
            danger_hot: rgb(0xF6D2CE),
            preview_dot: rgb(0xCBDCF7),
            preview_stroke: rgb(0x91B4EC),
            preview_glass: rgb(0xFFFFFF),
            disabled: rgb(0x8E8E93),
            disabled_fill: rgb(0xECECEE),
        }
    }

    fn dark() -> Self {
        Self {
            high_contrast: false,
            dark: true,
            surfaces: [rgb(0x242426), rgb(0x262628), rgb(0x38383C), rgb(0x343437), rgb(0x193A60), rgb(0x2A2A2C)],
            text: [rgb(0xF5F5F7), rgb(0xC0C2C8), rgb(0x98989D), rgb(0x32D74B), rgb(0xFFCE89)],
            selection_text: rgb(0xF5F5F7),
            hot: rgb(0x343437),
            primary: rgb(0x0965C9),
            primary_pressed: rgb(0x17498F),
            primary_text: rgb(0xFFFFFF),
            danger: rgb(0xFF5A52),
            danger_fill: rgb(0x3F222C),
            danger_hot: rgb(0x522B38),
            preview_dot: rgb(0x3B4366),
            preview_stroke: rgb(0x6E89BF),
            preview_glass: rgb(0x262628),
            disabled: rgb(0x7A839E),
            disabled_fill: rgb(0x212123),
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
                surfaces: [background, background, foreground, background, highlight, background],
                text: [foreground; 5],
                selection_text: highlight_text,
                hot: highlight,
                primary: highlight,
                primary_pressed: foreground,
                primary_text: highlight_text,
                danger: foreground,
                danger_fill: background,
                danger_hot: highlight,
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

pub struct Theme {
    dpi: u32,
    fonts: [HFONT; 5],
    palette: Palette,
    brushes: [HBRUSH; 6],
}

impl Theme {
    pub fn new(dpi: u32) -> Self {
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
            font(15, FW_SEMIBOLD, w!("Segoe UI")),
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

    pub fn apply_window_frame(&self, window: HWND) {
        let dark = BOOL::from(self.palette.dark && !self.palette.high_contrast);
        let _ = unsafe { DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE, std::ptr::from_ref(&dark).cast(), size_of::<BOOL>() as u32) };
        let corner: DWM_WINDOW_CORNER_PREFERENCE = DWMWCP_ROUND;
        let _ = unsafe {
            DwmSetWindowAttribute(window, DWMWA_WINDOW_CORNER_PREFERENCE, std::ptr::from_ref(&corner).cast(), size_of::<DWM_WINDOW_CORNER_PREFERENCE>() as u32)
        };
    }

    pub fn draw_toggle_switch(&self, dc: HDC, rect: &RECT, on: bool, enabled: bool) {
        let track = if !enabled {
            self.palette.disabled_fill
        } else if on {
            self.palette.primary
        } else if self.palette.dark {
            rgb(0x48484A)
        } else {
            rgb(0xD1D1D6)
        };
        let h = rect.bottom - rect.top;
        round_box(dc, rect, h, track, track);
        let pad = self.scale(2).max(2);
        let knob_d = (h - 2 * pad).max(4);
        let knob_left = if on { rect.right - pad - knob_d } else { rect.left + pad };
        let knob = RECT { left: knob_left, top: rect.top + pad, right: knob_left + knob_d, bottom: rect.top + pad + knob_d };
        round_box(dc, &knob, knob_d, rgb(0xFFFFFF), rgb(0xFFFFFF));
    }

    pub fn draw_signal_bars(&self, dc: HDC, x: i32, y: i32, active_bars: usize, color: COLORREF) {
        let muted = if self.palette.dark { rgb(0x48484A) } else { rgb(0xD1D1D6) };
        let bar_w = self.scale(2).max(2);
        let gap = self.scale(2).max(1);
        let heights = [4, 7, 10, 13];
        let base_y = y + self.scale(13);
        for (i, &h) in heights.iter().enumerate() {
            let bh = self.scale(h).max(2);
            let bx = x + i as i32 * (bar_w + gap);
            let bar = RECT { left: bx, top: base_y - bh, right: bx + bar_w, bottom: base_y };
            solid_shape(dc, &bar, 0, if i < active_bars { color } else { muted });
        }
    }

    pub fn scale(&self, value: i32) -> i32 {
        scale(self.dpi, value)
    }

    pub fn font(&self, role: FontRole) -> HFONT {
        let font = self.fonts[role as usize];
        if font.is_invalid() { HFONT(unsafe { GetStockObject(DEFAULT_GUI_FONT) }.0) } else { font }
    }

    pub fn color(&self, tone: TextTone) -> COLORREF {
        self.palette.text[tone as usize]
    }

    pub fn surface_color(&self, surface: Surface) -> COLORREF {
        self.palette.surfaces[surface as usize]
    }

    pub fn fill(&self, dc: HDC, rect: &RECT, surface: Surface) {
        unsafe { FillRect(dc, rect, self.brushes[surface as usize]) };
    }

    fn outline(&self, dc: HDC, color: COLORREF, weight: i32, draw: impl FnOnce()) {
        unsafe {
            let saved = SaveDC(dc);
            if saved == 0 {
                return;
            }
            let pen = CreatePen(PS_SOLID, self.scale(weight).max(1), color);
            if pen.is_invalid() {
                SelectObject(dc, GetStockObject(DC_PEN));
                SetDCPenColor(dc, color);
            } else {
                SelectObject(dc, pen.into());
            }
            SelectObject(dc, GetStockObject(NULL_BRUSH));
            draw();
            let _ = RestoreDC(dc, saved);
            if !pen.is_invalid() {
                let _ = DeleteObject(pen.into());
            }
        }
    }

    #[allow(dead_code)]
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

    pub fn dot(&self, dc: HDC, x: i32, y: i32, size: i32, color: COLORREF) {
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
        self.draw_padded_button(item, kind, 10, false);
    }

    pub(super) fn draw_padded_button(&self, item: &DRAWITEMSTRUCT, kind: ButtonKind, inset: i32, menu: bool) {
        let length = unsafe { GetWindowTextLengthW(item.hwndItem) } as usize;
        let mut label = vec![0; length + 1];
        let length = unsafe { GetWindowTextW(item.hwndItem, &mut label) } as usize;
        self.paint_item(item, &mut label[..length], kind, inset, menu);
    }

    // Keep the chevron independent of symbol coverage in the user's UI font.
    pub(super) fn menu_indicator_width(&self) -> i32 {
        self.scale(12)
    }

    // Measure with the same formatter used to paint the label.
    pub(super) fn button_text_width(dc: HDC, label: &mut [u16]) -> i32 {
        if label.is_empty() {
            return 0;
        }
        let mut bounds = RECT::default();
        unsafe { DrawTextW(dc, label, &mut bounds, DT_SINGLELINE | DT_CALCRECT | DT_NOPREFIX) };
        bounds.right - bounds.left
    }

    pub(super) fn paint_item(&self, item: &DRAWITEMSTRUCT, label: &mut [u16], kind: ButtonKind, inset: i32, menu: bool) {
        let dc = item.hDC;
        let palette = &self.palette;
        let has_state = |flag: ODS_FLAGS| item.itemState.0 & flag.0 != 0;
        let pressed = has_state(ODS_SELECTED);
        let enabled = !has_state(ODS_DISABLED);
        let hot = enabled && (pressed || has_state(ODS_HOTLIGHT));
        let focused = has_state(ODS_FOCUS) && !has_state(ODS_NOFOCUSRECT);
        let ink = self.color(TextTone::Ink);
        let card = self.surface_color(Surface::Card);
        let selection = self.surface_color(Surface::Selection);
        let border = self.surface_color(Surface::Hairline);
        let hot_text = if hot && palette.high_contrast { palette.selection_text } else { ink };
        let (surface, fill, outline, text, role, icon, align) = match kind {
            ButtonKind::SessionTool { icon, display, disconnect } => {
                let base = self.surface_color(Surface::Toolbar);
                let (fill, text) = if hot {
                    if disconnect && !palette.high_contrast {
                        (if pressed { palette.danger_hot } else { palette.danger_fill }, palette.danger)
                    } else {
                        (palette.hot, hot_text)
                    }
                } else if disconnect {
                    (base, palette.danger)
                } else if display {
                    (card, ink)
                } else {
                    (base, ink)
                };
                let edge = if display && palette.high_contrast { border } else { fill };
                (Surface::Toolbar, fill, edge, text, FontRole::Body, icon, DT_CENTER)
            }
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
        let bounds = item.rcItem;
        round_box(dc, &bounds, self.scale(12), fill, outline);

        let text = if enabled { text } else { palette.disabled };
        let marker = if menu { self.menu_indicator_width() } else { 0 };
        let mut text_bounds = RECT { left: bounds.left + self.scale(inset), right: bounds.right - self.scale(inset) - marker, ..bounds };
        unsafe {
            let saved = SaveDC(dc);
            SelectObject(dc, self.font(role).into());
            SetTextColor(dc, text);
            SetBkMode(dc, TRANSPARENT);
            let text_width = Self::button_text_width(dc, label);
            let text_align = if let Some(icon) = icon {
                let middle = (bounds.top + bounds.bottom) / 2;
                let icon_and_gap = self.scale(if label.is_empty() { 14 } else { 20 });
                let width = bounds.right - bounds.left - marker;
                let text_space = (width - self.scale(12)).max(0);
                let group_width = (text_width + icon_and_gap).min(text_space.max(self.scale(14)));
                let icon_left = (bounds.left + bounds.right - marker - group_width) / 2;
                self.draw_icon(dc, icon, icon_left, middle - self.scale(7), text);
                text_bounds.left = icon_left + icon_and_gap;
                DT_LEFT
            } else {
                align
            };
            if !label.is_empty() && text_bounds.right > text_bounds.left {
                DrawTextW(dc, label, &mut text_bounds, text_align | DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
            }
            if menu {
                let x = text_bounds.right + self.scale(7);
                let y = (bounds.top + bounds.bottom) / 2;
                let (radius, half) = (self.scale(3), self.scale(1));
                // Polyline excludes the final point.
                let chevron = [POINT { x: x - radius, y: y - half }, POINT { x, y: y + radius - half }, POINT { x: x + radius + 1, y: y - half - 1 }];
                self.outline(dc, text, 1, || {
                    let _ = Polyline(dc, &chevron);
                });
            }
            if focused {
                let inset = self.scale(3);
                let focus = RECT { left: bounds.left + inset, top: bounds.top + inset, right: bounds.right - inset, bottom: bounds.bottom - inset };
                if palette.high_contrast {
                    let _ = DrawFocusRect(dc, &focus);
                } else {
                    SelectObject(dc, GetStockObject(DC_PEN));
                    SelectObject(dc, GetStockObject(NULL_BRUSH));
                    SetDCPenColor(dc, if matches!(kind, ButtonKind::Primary) { palette.primary_text } else { palette.primary });
                    let radius = self.scale(7);
                    let _ = RoundRect(dc, focus.left, focus.top, focus.right, focus.bottom, radius, radius);
                }
            }
            let _ = RestoreDC(dc, saved);
        }
    }

    pub fn draw_icon(&self, dc: HDC, icon: NavigationIcon, x: i32, y: i32, color: COLORREF) {
        let at_x = |offset| x + self.scale(offset);
        let at_y = |offset| y + self.scale(offset);
        let point = |x, y| POINT { x: at_x(x), y: at_y(y) };
        let line = |path: &[POINT]| {
            let _ = unsafe { Polyline(dc, path) };
        };
        let rect = |left, top, right, bottom| {
            let _ = unsafe { Rectangle(dc, at_x(left), at_y(top), at_x(right), at_y(bottom)) };
        };
        self.outline(dc, color, 1, || unsafe {
            match icon {
                NavigationIcon::Computer => {
                    rect(0, 1, 14, 11);
                    line(&[point(7, 10), point(7, 13)]);
                    line(&[point(3, 13), point(11, 13)]);
                }
                NavigationIcon::Sound | NavigationIcon::SoundMuted => {
                    line(&[point(1, 5), point(4, 5), point(8, 1), point(8, 13), point(4, 9), point(1, 9), point(1, 5)]);
                    if icon == NavigationIcon::SoundMuted {
                        line(&[point(1, 1), point(14, 14)]);
                    } else {
                        line(&[point(10, 5), point(11, 7), point(10, 9)]);
                        line(&[point(12, 3), point(14, 7), point(12, 11)]);
                    }
                }
                NavigationIcon::More => {
                    let _ = Ellipse(dc, at_x(0), at_y(0), at_x(15), at_y(15));
                    for dot in [3, 6, 9] {
                        rect(dot, 6, dot + 2, 8);
                    }
                }
                NavigationIcon::Close => {
                    line(&[point(3, 3), point(12, 12)]);
                    line(&[point(11, 3), point(2, 12)]);
                }
                NavigationIcon::Shield => {
                    line(&[point(7, 1), point(12, 3), point(12, 8), point(7, 13), point(2, 8), point(2, 3), point(7, 1)]);
                }
            }
        });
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
    fn only_the_display_tab_has_a_card_background_in_the_session_bar() {
        let theme = Theme::new(96);
        unsafe {
            let screen = GetDC(None);
            let dc = CreateCompatibleDC(Some(screen));
            let bitmap = CreateCompatibleBitmap(screen, 100, 28);
            ReleaseDC(None, screen);
            let previous = SelectObject(dc, bitmap.into());
            let item = DRAWITEMSTRUCT { hDC: dc, rcItem: RECT { left: 0, top: 0, right: 100, bottom: 28 }, ..Default::default() };
            let samples = [(true, false), (false, false), (false, true)].map(|(display, disconnect)| {
                theme.paint_item(&item, &mut [], ButtonKind::SessionTool { icon: None, display, disconnect }, 6, false);
                (GetPixel(dc, 0, 0), GetPixel(dc, 50, 14))
            });
            SelectObject(dc, previous);
            let _ = DeleteObject(bitmap.into());
            let _ = DeleteDC(dc);
            let bar = theme.surface_color(Surface::Toolbar);
            assert_eq!(samples, [(bar, theme.surface_color(Surface::Card)), (bar, bar), (bar, bar)]);
        }
    }

    #[test]
    fn palettes_match_macos_desk_palette_tokens() {
        let light = Palette::light();
        assert!(!light.dark);
        assert_eq!(light.surfaces[Surface::Sidebar as usize], rgb(0xF5F5F6));
        assert_eq!(light.surfaces[Surface::Card as usize], rgb(0xFFFFFF));
        assert_eq!(light.surfaces[Surface::Hairline as usize], rgb(0xE5E5E7));
        assert_eq!(light.text[TextTone::Ink as usize], rgb(0x1D1D1F));
        assert_eq!(light.surfaces[Surface::Toolbar as usize], rgb(0xF2F2F4));
        assert_eq!(light.primary, rgb(0x0965C9));
        assert_eq!(light.danger, rgb(0xD93025));

        let dark = Palette::dark();
        assert!(dark.dark);
        assert_eq!(dark.surfaces[Surface::Sidebar as usize], rgb(0x242426));
        assert_eq!(dark.surfaces[Surface::Card as usize], rgb(0x262628));
        assert_eq!(dark.surfaces[Surface::Hairline as usize], rgb(0x38383C));
        assert_eq!(dark.text[TextTone::Ink as usize], rgb(0xF5F5F7));
        assert_eq!(dark.surfaces[Surface::Toolbar as usize], rgb(0x2A2A2C));
        assert_eq!(dark.primary, rgb(0x0965C9));
        assert_eq!(dark.danger, rgb(0xFF5A52));
        assert_ne!(dark.surfaces[Surface::Card as usize], dark.text[TextTone::Ink as usize]);
    }
}
