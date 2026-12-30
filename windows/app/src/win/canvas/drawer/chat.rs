use super::*;
use std::collections::VecDeque;
use windows::Win32::Graphics::Gdi::{
    DT_LEFT, DT_NOPREFIX, DT_RIGHT, DT_SINGLELINE, DT_VCENTER, GetDC, GetTextExtentExPointW, ReleaseDC, RestoreDC, SaveDC, SelectObject,
};
use windows::Win32::UI::Controls::EM_SETLIMITTEXT;

struct Line {
    text: String,
    incoming: bool,
    first: bool,
    last: bool,
}

pub(super) struct Chat {
    pub history: HWND,
    pub input: HWND,
    lines: RefCell<Vec<Line>>,
    messages: RefCell<VecDeque<(bool, String)>>,
    width: Cell<i32>,
    changed: Cell<bool>,
    pub(super) sending: RefCell<Option<String>>,
}

impl Chat {
    pub(super) unsafe fn new(window: HWND, instance: HINSTANCE) -> windows::core::Result<Self> {
        unsafe {
            let history = CreateWindowExW(
                WINDOW_EX_STYLE(0),
                w!("LISTBOX"),
                w!(""),
                WS_CHILD | WS_VSCROLL | WS_TABSTOP | WINDOW_STYLE((LBS_OWNERDRAWFIXED | LBS_HASSTRINGS | LBS_NOINTEGRALHEIGHT | LBS_NOSEL) as u32),
                0,
                0,
                0,
                0,
                Some(window),
                Some(HMENU(HISTORY as _)),
                Some(instance),
                None,
            )?;
            let input = CreateWindowExW(
                WS_EX_CLIENTEDGE,
                w!("EDIT"),
                w!(""),
                WS_CHILD | WS_TABSTOP | WINDOW_STYLE(ES_AUTOHSCROLL as u32),
                0,
                0,
                0,
                0,
                Some(window),
                Some(HMENU(COMPOSER as _)),
                Some(instance),
                None,
            )?;
            SendMessageW(input, EM_SETLIMITTEXT, Some(WPARAM(1024)), None);
            Ok(Self {
                history,
                input,
                lines: RefCell::default(),
                messages: RefCell::default(),
                width: Cell::default(),
                changed: Cell::new(true),
                sending: RefCell::default(),
            })
        }
    }

    pub(super) fn invalidate(&self) {
        self.changed.set(true);
    }
    pub(super) fn clear(&self) {
        self.sending.take();
        self.messages.borrow_mut().clear();
        self.lines.borrow_mut().clear();
        self.changed.set(true);
        unsafe {
            SendMessageW(self.history, LB_RESETCONTENT, None, None);
            let _ = SetWindowTextW(self.input, w!(""));
        }
    }

    pub(super) fn text(&self) -> String {
        let mut buffer = [0u16; 1025];
        let n = unsafe { GetWindowTextW(self.input, &mut buffer) } as usize;
        String::from_utf16(&buffer[..n]).unwrap_or_default()
    }

    pub(super) fn submit(&self) -> Option<String> {
        let text = self.text();
        if text.trim().is_empty() || text.len() > 1024 || self.sending.borrow().is_some() {
            return None;
        }
        self.sending.replace(Some(text.clone()));
        Some(text)
    }

    pub(super) fn event(&self, event: &SessionToolEvent) {
        match event {
            SessionToolEvent::ChatSent(text) => {
                if self.sending.take().as_ref() == Some(text) && self.text() == *text {
                    let _ = unsafe { SetWindowTextW(self.input, w!("")) };
                }
            }
            SessionToolEvent::Status(_) => {
                self.sending.take();
            }
            SessionToolEvent::Closed | SessionToolEvent::LocalChatConsent(false) => self.clear(),
            SessionToolEvent::Permissions { snapshot, .. } if !snapshot.permissions().contains(SessionPermission::CHAT) => self.clear(),
            _ => {}
        }
    }

    pub(super) fn messages(&self, messages: &VecDeque<(bool, String)>) {
        if *self.messages.borrow() != *messages {
            self.messages.borrow_mut().clone_from(messages);
            self.changed.set(true);
        }
    }

    pub(super) fn fit(&self, theme: &Theme, width: i32, height: i32) {
        let px = |n| theme.scale(n);
        let available = (width - px(88)).max(px(64));
        if self.width.get() == available && !self.changed.get() {
            return;
        }
        self.changed.set(false);
        self.width.set(available);
        unsafe {
            let dc = GetDC(Some(self.history));
            let old = SaveDC(dc);
            SelectObject(dc, theme.font(FontRole::Body).into());
            let mut lines = Vec::new();
            for (incoming, body) in self.messages.borrow().iter() {
                let text = body.replace('\0', "�").replace('\r', "").replace('\t', "    ");
                let start = lines.len();
                let author = if *incoming { L::chat_peer } else { L::chat_me };
                let labeled = format!("{}  {}", author.text(), text);
                for part in labeled.split('\n') {
                    let raw: Vec<u16> = part.encode_utf16().collect();
                    let mut rest = &raw[..];
                    loop {
                        let mut fit = 0;
                        let mut size = SIZE::default();
                        if !rest.is_empty() {
                            let _ = GetTextExtentExPointW(dc, PCWSTR(rest.as_ptr()), rest.len() as i32, available, Some(&mut fit), None, &mut size);
                        }
                        let mut n = (fit.max(1) as usize).min(rest.len());
                        if n < rest.len() && (0xdc00..=0xdfff).contains(&rest[n]) {
                            if n > 1 {
                                n -= 1;
                            } else {
                                n += 1;
                            }
                        }
                        lines.push(Line { text: String::from_utf16_lossy(&rest[..n]), incoming: *incoming, first: start == lines.len(), last: false });
                        rest = &rest[n..];
                        if rest.is_empty() {
                            break;
                        }
                    }
                }
                if let Some(last) = lines.last_mut() {
                    last.last = true;
                }
            }
            let _ = RestoreDC(dc, old);
            ReleaseDC(Some(self.history), dc);
            let item_height = px(26).max(1);
            SendMessageW(self.history, WM_SETREDRAW, Some(WPARAM(0)), None);
            SendMessageW(self.history, LB_RESETCONTENT, None, None);
            SendMessageW(self.history, LB_SETITEMHEIGHT, None, Some(LPARAM(item_height as isize)));
            for line in &lines {
                let s = wide(&line.text);
                SendMessageW(self.history, LB_ADDSTRING, None, Some(LPARAM(s.as_ptr() as isize)));
            }
            let first = lines.len().saturating_sub((height / item_height).max(1) as usize);
            self.lines.replace(lines);
            SendMessageW(self.history, LB_SETTOPINDEX, Some(WPARAM(first)), None);
            SendMessageW(self.history, WM_SETREDRAW, Some(WPARAM(1)), None);
            let _ = InvalidateRect(Some(self.history), None, true);
        }
    }

    pub(super) fn draw(&self, theme: &Theme, item: &DRAWITEMSTRUCT) {
        let dc = item.hDC;
        let px = |n| theme.scale(n);
        let rows = self.lines.borrow();
        theme.fill(dc, &item.rcItem, Surface::Card);
        let Some(line) = rows.get(item.itemID as usize) else { return };
        let mut bubble = item.rcItem;
        bubble.top += if line.first { px(3) } else { 0 };
        bubble.bottom -= if line.last { px(3) } else { 0 };
        bubble.left += px(if line.incoming { 6 } else { 40 });
        bubble.right -= px(if line.incoming { 40 } else { 6 });
        let color = theme.surface_color(if line.incoming { Surface::Sidebar } else { Surface::Selection });
        fill_round_rect(dc, &bubble, if line.first && line.last { px(8) } else { 0 }, color, color);
        let flags = if line.incoming { DT_LEFT } else { DT_RIGHT };
        draw_text_str(
            dc,
            theme,
            &line.text,
            &RECT { left: bubble.left + px(8), right: bubble.right - px(8), ..bubble },
            FontRole::Body,
            TextTone::Ink,
            flags | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX,
        );
    }
}
