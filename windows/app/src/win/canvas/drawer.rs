//! Four tool sections in the same native window. The video and all
//! pointer transforms share the rectangle remaining beside this drawer.
use super::*;
use crate::win::canvas_style::Theme;
use quietdesk_core::session_tools::{SessionToolCommand, SessionToolEvent};
use std::cell::{Cell, RefCell};
use windows::Win32::Graphics::Gdi::HBRUSH;
use windows::Win32::UI::Input::KeyboardAndMouse::IsWindowEnabled;
mod chat;
mod commands;
pub(super) use commands::command;
#[cfg(test)]
mod tests;

const TAB: usize = 520;
const CONSENT: usize = 530;
const HISTORY: usize = 531;
const COMPOSER: usize = 532;
const SEND: usize = 533;
const FILES: usize = 534;
const RECORD: usize = 535;
const RECORD_AUDIO: usize = 536;
const STOP_RECORD: usize = 537;
const APPS: usize = 538;
const SUMMARY: usize = 539;
pub(super) const SYSTEM: usize = 540;
const NOTE: usize = 541;
const BACK: usize = 542;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Tab {
    Chat,
    Files,
    Capture,
    Devices,
}

impl Tab {
    const ALL: [Self; 4] = [Self::Chat, Self::Files, Self::Capture, Self::Devices];
    fn label(self, compact: bool) -> L {
        match (self, compact) {
            (Self::Chat, false) => L::drawer_chat,
            (Self::Chat, true) => L::drawer_tab_chat,
            (Self::Files, false) => L::drawer_files,
            (Self::Files, true) => L::drawer_tab_files,
            (Self::Capture, false) => L::drawer_capture,
            (Self::Capture, true) => L::drawer_tab_capture,
            (Self::Devices, false) => L::drawer_devices,
            (Self::Devices, true) => L::drawer_tab_devices,
        }
    }
}

struct Button {
    id: usize,
    tab: Tab,
    hwnd: HWND,
    label: RefCell<String>,
    checked: Cell<bool>,
    visible: Cell<bool>,
}

pub(super) struct Drawer {
    pub active: Cell<Option<Tab>>,
    buttons: Vec<Button>,
    tabs: [HWND; 4],
    note: HWND,
    note_text: RefCell<String>,
    chat: chat::Chat,
    picker: Cell<bool>,
    required: Cell<bool>,
    application_only: Cell<bool>,
    compact: Cell<bool>,
    pub unread: Cell<bool>,
    pub app_area: Cell<RECT>,
}

fn place(hwnd: HWND, rect: Option<RECT>) {
    unsafe {
        let flags = SWP_NOZORDER | SWP_NOACTIVATE;
        if let Some(r) = rect.filter(|r| r.right > r.left && r.bottom > r.top) {
            let _ = SetWindowPos(hwnd, None, r.left, r.top, r.right - r.left, r.bottom - r.top, flags | SWP_SHOWWINDOW);
        } else if GetWindowLongW(hwnd, GWL_STYLE) as u32 & WS_VISIBLE.0 != 0 {
            let _ = SetWindowPos(hwnd, None, 0, 0, 0, 0, flags | SWP_HIDEWINDOW);
        }
    }
}
fn enabled(hwnd: HWND, allow: bool) {
    unsafe {
        if IsWindowEnabled(hwnd).as_bool() != allow {
            let _ = EnableWindow(hwnd, allow);
        }
    }
}
fn title(hwnd: HWND, last: &RefCell<String>, text: &str) {
    if *last.borrow() != text {
        last.replace(text.to_owned());
        let _ = unsafe { SetWindowTextW(hwnd, PCWSTR(wide(text).as_ptr())) };
    }
}

impl Drawer {
    #[cfg(test)]
    pub fn destroy_fixture_controls(&self) {
        for h in self.tabs.into_iter().chain(self.buttons.iter().map(|b| b.hwnd)).chain([self.note, self.chat.input, self.chat.history]) {
            unsafe {
                DestroyWindow(h).unwrap();
            }
        }
    }
    pub unsafe fn new(parent: HWND, instance: HINSTANCE) -> windows::core::Result<Self> {
        unsafe {
            let control = |id: usize, label: L| {
                CreateWindowExW(
                    WINDOW_EX_STYLE(0),
                    w!("BUTTON"),
                    label.wide(),
                    WS_CHILD | WS_TABSTOP | WINDOW_STYLE(BS_OWNERDRAW as u32),
                    0,
                    0,
                    0,
                    0,
                    Some(parent),
                    Some(HMENU(id as _)),
                    Some(instance),
                    None,
                )
            };
            let mut tabs = [HWND::default(); 4];
            for (idx, tab) in Tab::ALL.into_iter().enumerate() {
                tabs[idx] = control(TAB + idx, tab.label(false))?;
            }
            let mut buttons = Vec::new();
            for (tab, id, label) in [
                (Tab::Chat, CONSENT, L::chat_start),
                (Tab::Chat, MENU_ANNOTATE, L::drawer_mark),
                (Tab::Chat, MENU_CLEAR_ANNOTATION, L::drawer_clear_marks),
                (Tab::Chat, MENU_TALK, L::hold_to_talk),
                (Tab::Chat, MENU_LISTEN, L::drawer_playback),
                (Tab::Chat, SEND, L::chat_send),
                (Tab::Files, FILES, L::drawer_file_center),
                (Tab::Files, MENU_AUTO_CLIPBOARD, L::drawer_copy_auto),
                (Tab::Files, MENU_SEND_CLIPBOARD, L::drawer_copy_send),
                (Tab::Files, MENU_REQUEST_CLIPBOARD, L::drawer_copy_get),
                (Tab::Capture, MENU_SCREENSHOT, L::drawer_capture_now),
                (Tab::Capture, RECORD, L::drawer_record_now),
                (Tab::Capture, RECORD_AUDIO, L::drawer_record_audio_now),
                (Tab::Capture, STOP_RECORD, L::drawer_stop_record),
                (Tab::Devices, APPS, L::drawer_apps),
                (Tab::Devices, MENU_PDF_PRINT, L::pdf_print),
                (Tab::Devices, tools::TYPE_TEXT, L::drawer_typing),
                (Tab::Devices, tools::CANCEL_TYPING, L::drawer_halt_type),
                (Tab::Devices, MENU_PORT_MAPPING, L::tcp_port_mapping),
                (Tab::Devices, SUMMARY, L::drawer_summary),
                (Tab::Devices, SYSTEM, L::drawer_sys),
                (Tab::Devices, BACK, L::drawer_apps_back),
            ] {
                let hwnd = control(id, label)?;
                buttons.push(Button { id, tab, hwnd, label: RefCell::new(label.text().into()), checked: Cell::new(false), visible: Cell::new(false) });
                enabled(hwnd, false);
            }
            let note = CreateWindowExW(
                WINDOW_EX_STYLE(0),
                w!("EDIT"),
                w!(""),
                WS_CHILD | WS_VSCROLL | WINDOW_STYLE((ES_LEFT | ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL) as u32),
                0,
                0,
                0,
                0,
                Some(parent),
                Some(HMENU(NOTE as _)),
                Some(instance),
                None,
            )?;
            Ok(Self {
                buttons,
                tabs,
                note,
                chat: chat::Chat::new(parent, instance)?,
                active: Cell::new(None),
                picker: Cell::new(false),
                required: Cell::new(false),
                application_only: Cell::new(false),
                compact: Cell::new(false),
                note_text: RefCell::default(),
                unread: Cell::new(false),
                app_area: Cell::default(),
            })
        }
    }

    fn button(&self, id: usize) -> &Button {
        self.buttons.iter().find(|b| b.id == id).expect("registered drawer action")
    }

    pub fn update(&self, id: usize, allow: bool, checked: bool, label: Option<&str>) {
        let b = self.button(id);
        if let Some(text) = label {
            title(b.hwnd, &b.label, text);
        }
        enabled(b.hwnd, allow);
        if b.checked.replace(checked) != checked {
            let _ = unsafe { InvalidateRect(Some(b.hwnd), None, true) };
        }
    }

    pub fn reset(&self) {
        self.active.set(None);
        self.picker.set(false);
        self.required.set(false);
        self.application_only.set(false);
        self.unread.set(false);
        title(self.note, &self.note_text, "");
        self.chat.clear();
        for b in &self.buttons {
            enabled(b.hwnd, false);
            b.checked.set(false);
        }
    }

    pub fn apply_font(&self, theme: &Theme) {
        for hwnd in self.tabs.into_iter().chain(self.buttons.iter().map(|b| b.hwnd)).chain([self.chat.history, self.chat.input, self.note]) {
            let role = if hwnd == self.note { FontRole::Small } else { FontRole::Body };
            unsafe {
                SendMessageW(hwnd, WM_SETFONT, Some(WPARAM(theme.font(role).0 as usize)), Some(LPARAM(1)));
            }
        }
        self.chat.invalidate();
    }

    pub fn width(&self, theme: &Theme, client: RECT) -> i32 {
        if self.active.get().is_none() {
            return 0;
        }
        let width = client.right - client.left;
        theme.scale(388).min((width - theme.scale(108)).max(theme.scale(306))).min(width.max(0))
    }

    fn tab_enabled(&self, tab: Tab) -> bool {
        !self.required.get() && (!self.application_only.get() || matches!(tab, Tab::Devices | Tab::Capture))
    }

    fn layout_grid(&self, area: RECT, group: &[usize], columns: i32, step: i32, gap: i32) {
        for (index, &id) in group.iter().enumerate() {
            let b = self.button(id);
            let i = index as i32;
            let x = |col| area.left + (area.right - area.left + gap) * col / columns;
            let top = area.top + (i / columns) * step;
            let right = if index + 1 == group.len() { area.right } else { x(i % columns + 1) - gap };
            b.visible.set(true);
            place(b.hwnd, Some(RECT { left: x(i % columns), top, right, bottom: (top + step - gap).min(area.bottom) }));
        }
    }

    pub fn layout(&self, theme: &Theme, bounds: RECT) {
        let px = |n| theme.scale(n);
        let inset = px(10);
        let gap = px(4);
        for b in &self.buttons {
            b.visible.set(false);
        }
        let active = self.active.get();
        let chat = active == Some(Tab::Chat);
        let picking = self.picker.get();
        self.app_area.set(RECT::default());
        if let Some(tab) = active {
            let h = bounds.bottom - bounds.top;
            let compact = h < px(348);
            self.compact.set(compact);
            let left = bounds.left + inset;
            let right = (bounds.right - inset).max(left);
            let columns = if compact { 4 } else { 2 };
            let step = if compact { px(28) } else { px(34) };
            let top = bounds.top + gap;
            let x = |col| left + (right - left + gap) * col / columns;
            for (i, hwnd) in self.tabs.into_iter().enumerate() {
                let y = top + i as i32 / columns * step;
                let col = i as i32 % columns;
                enabled(hwnd, self.tab_enabled(Tab::ALL[i]));
                place(hwnd, Some(RECT { left: x(col), top: y, right: x(col + 1) - gap, bottom: y + step - gap }));
                let _ = unsafe { InvalidateRect(Some(hwnd), None, true) };
            }
            let mut area = RECT { left, top: top + 4 / columns * step + gap, right, bottom: bounds.bottom - gap };
            let mut note = None;
            if picking {
                if !self.required.get() {
                    self.layout_grid(area, &[BACK], 1, step, gap);
                    area.top += step;
                }
                self.app_area.set(area);
            } else if chat {
                let step = if compact { px(24) } else { px(33) };
                let cols = if compact { 3 } else { 2 };
                self.layout_grid(area, &[CONSENT, MENU_ANNOTATE, MENU_CLEAR_ANNOTATION, MENU_TALK, MENU_LISTEN], cols, step, gap);
                area.top += if compact { 2 * step } else { 3 * step };
                let bottom = area.bottom;
                let input_top = bottom - px(30);
                let send = self.button(SEND);
                send.visible.set(true);
                place(send.hwnd, Some(RECT { left: right - px(66), top: input_top, right, bottom }));
                place(self.chat.input, Some(RECT { left, top: input_top, right: right - px(70), bottom }));
                if input_top - area.top >= px(112) {
                    note = Some(RECT { bottom: area.top + px(25), ..area });
                    area.top += px(28);
                }
                area.bottom = input_top - gap;
                place(self.chat.history, Some(area));
                self.chat.fit(theme, area.right - area.left, area.bottom - area.top);
            } else {
                let group: &[usize] = match tab {
                    Tab::Files => &[FILES, MENU_AUTO_CLIPBOARD, MENU_SEND_CLIPBOARD, MENU_REQUEST_CLIPBOARD],
                    Tab::Capture => &[MENU_SCREENSHOT, RECORD, RECORD_AUDIO, STOP_RECORD],
                    Tab::Devices => &[APPS, MENU_PDF_PRINT, tools::TYPE_TEXT, tools::CANCEL_TYPING, MENU_PORT_MAPPING, SUMMARY, SYSTEM],
                    _ => unreachable!(),
                };
                let rows = group.len().div_ceil(2) as i32;
                let step = px(38).min(((area.bottom - area.top - px(26)) / rows).max(px(20)));
                self.layout_grid(area, group, 2, step, gap);
                area.top += rows * step + gap;
                note = Some(area);
            }
            place(self.note, note);
            if let Some(r) = note {
                unsafe {
                    use windows::Win32::UI::Controls::{EM_GETLINECOUNT, ShowScrollBar};
                    let lines = SendMessageW(self.note, EM_GETLINECOUNT, None, None).0 as i32;
                    let _ = ShowScrollBar(self.note, SB_VERT, lines * px(16) > r.bottom - r.top);
                }
            }
        } else {
            for h in self.tabs.into_iter().chain([self.note]) {
                place(h, None);
            }
        }
        if !chat || picking {
            place(self.chat.input, None);
            place(self.chat.history, None);
        }
        for b in &self.buttons {
            if !b.visible.get() {
                place(b.hwnd, None);
            }
        }
    }

    pub fn draw(&self, theme: &Theme, item: &DRAWITEMSTRUCT) -> bool {
        if let Some(i) = self.tabs.iter().position(|h| *h == item.hwndItem) {
            let tab = Tab::ALL[i];
            let label = tab.label(self.compact.get()).text();
            let text = if tab == Tab::Chat && self.unread.get() { format!("• {label}") } else { label.to_owned() };
            theme.paint_item(
                item,
                &mut text.encode_utf16().collect::<Vec<_>>(),
                ButtonKind::Tool { selected: self.active.get() == Some(tab), icon: None },
                4,
                false,
            );
            return true;
        }
        if item.hwndItem == self.chat.history {
            self.chat.draw(theme, item);
            return true;
        }
        if let Some(b) = self.buttons.iter().find(|b| b.hwnd == item.hwndItem) {
            let kind = if b.id == SEND { ButtonKind::Primary } else { ButtonKind::Tool { selected: b.checked.get(), icon: None } };
            theme.draw_padded_button(item, kind, 4, false);
            return true;
        }
        false
    }
    pub fn colors(&self, theme: &Theme, h: HWND, dc: HDC) -> Option<HBRUSH> {
        [self.note, self.chat.history, self.chat.input].contains(&h).then(|| theme.control_colors(dc, Surface::Card, TextTone::Ink))
    }
}
