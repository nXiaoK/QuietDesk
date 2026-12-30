use super::*;
use crate::viewer_layout::{LayoutRect, ViewerTopBarLayout, compute_viewer_topbar};
use quietdesk_desktop_native::session::protection::Shield;
use windows::Win32::Graphics::Gdi::DrawFocusRect;
use windows::Win32::UI::Controls::ODS_FOCUS;

pub(super) struct Bar {
    pub buttons: Vec<(usize, HWND)>,

    pub link: Cell<RECT>,
}

fn rect(b: LayoutRect) -> RECT {
    RECT { left: b.left, top: b.top, right: b.right, bottom: b.bottom }
}

impl Bar {
    pub(super) unsafe fn new(window: HWND, instance: HINSTANCE) -> windows::core::Result<Self> {
        let mut buttons = Vec::new();
        let mut add = |id: usize, label: L| -> windows::core::Result<()> {
            let button = unsafe {
                CreateWindowExW(
                    WINDOW_EX_STYLE(0),
                    w!("BUTTON"),
                    label.wide(),
                    WS_CHILD | WS_TABSTOP | WINDOW_STYLE(BS_OWNERDRAW as u32),
                    0,
                    0,
                    0,
                    0,
                    Some(window),
                    Some(HMENU(id as _)),
                    Some(instance),
                    None,
                )?
            };
            buttons.push((id, button));
            Ok(())
        };
        add(TOOL_DEVICE, L::remote_desktop)?;
        for i in 0..quietdesk_core::display::MAX_DISPLAYS {
            add(MENU_DISPLAY + i, L::bar_screen)?;
        }
        add(TOOL_DISPLAY, L::screen_menu)?;
        add(TOOL_ROUTE, L::route_detail)?;
        add(TOOL_SOUND, L::sound_and_input)?;
        add(TOOL_MORE, L::session_drawer)?;
        add(MENU_DISCONNECT, L::disconnect)?;
        Ok(Self { buttons, link: Cell::default() })
    }

    pub(super) fn button(&self, id: usize) -> HWND {
        self.buttons.iter().find(|(i, _)| *i == id).expect("session toolbar button").1
    }
    pub(super) fn title(&self, id: usize, text: &str) {
        let h = self.button(id);
        unsafe {
            let _ = SetWindowTextW(h, PCWSTR(wide(text).as_ptr()));
            let _ = InvalidateRect(Some(h), None, true);
        }
    }
    pub(super) fn place(&self, layout: &ViewerTopBarLayout, visible: bool, dy: i32) {
        let mut link = rect(layout.link);
        link.top += dy;
        link.bottom += dy;
        self.link.set(link);

        for &(id, button) in &self.buttons {
            let area = match id {
                TOOL_DEVICE => Some(layout.identity),
                TOOL_DISPLAY => layout.display_menu,
                TOOL_ROUTE => Some(layout.link),
                TOOL_SOUND => Some(layout.controls),
                TOOL_MORE => Some(layout.drawer),
                MENU_DISCONNECT => Some(layout.disconnect),
                _ => layout.tabs.iter().find(|(i, _)| MENU_DISPLAY + *i == id).map(|(_, r)| *r),
            };
            unsafe {
                let flags = SWP_NOACTIVATE | SWP_NOZORDER;
                if let Some(r) = area.filter(|_| visible) {
                    let _ = SetWindowPos(button, None, r.left, r.top + dy, r.right - r.left, r.bottom - r.top, flags | SWP_SHOWWINDOW);
                    let _ = InvalidateRect(Some(button), None, true);
                } else {
                    let _ = SetWindowPos(button, None, 0, 0, 0, 0, flags | SWP_HIDEWINDOW);
                }
            }
        }
    }
}

impl Chrome {
    pub(super) fn geometry(&self, client: RECT) -> ViewerTopBarLayout {
        compute_viewer_topbar(client.right, self.theme.scale(96) as u32, self.display_labels.len(), self.active_display)
    }

    pub(in crate::win::canvas) fn update_identity(&self) {
        let state = self.protection.shield().title(crate::win::localization::english());
        self.bar.title(TOOL_DEVICE, &format!("{} · {state}", self.host_name.borrow()));
    }

    pub(in crate::win::canvas) fn draw_button(&self, item: &DRAWITEMSTRUCT) -> bool {
        if self.drawer.draw(&self.theme, item) {
            return true;
        }
        let Some(&(id, _)) = self.bar.buttons.iter().find(|(_, h)| *h == item.hwndItem) else { return false };
        let r = item.rcItem;
        let dc = item.hDC;
        let small = r.right - r.left < self.theme.scale(67);
        match id {
            TOOL_DEVICE => {
                let state = self.protection.shield();
                let tone = match state {
                    Shield::Disconnected => TextTone::Muted,
                    Shield::Pending => TextTone::Amber,
                    Shield::Encrypted => TextTone::Ink,
                    Shield::Private | Shield::Dimmed => TextTone::Emerald,
                };
                let px = |v| self.theme.scale(v);
                self.theme.fill(dc, &r, Surface::Toolbar);
                let top = (r.top + r.bottom - px(14)) / 2;
                self.theme.draw_icon(dc, NavigationIcon::Shield, r.left + px(4), top, self.theme.color(tone));
                if matches!(state, Shield::Pending | Shield::Dimmed | Shield::Private) {
                    self.theme.dot(dc, r.left + px(9), top + px(5), px(4), self.theme.color(tone));
                }
                let area = RECT { left: r.left + px(26), ..r };
                draw_text_str(
                    dc,
                    &self.theme,
                    &self.host_name.borrow(),
                    &area,
                    FontRole::Emphasis,
                    TextTone::Ink,
                    DT_NOPREFIX | DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS,
                );
            }
            TOOL_ROUTE => {
                self.theme.fill(dc, &r, Surface::Toolbar);
                self.draw_capsule(dc, r);
            }
            _ => {
                let (label, icon, active, popup) = match id {
                    TOOL_DISPLAY => ("", Some(NavigationIcon::Computer), false, true),
                    TOOL_SOUND => {
                        let playing = self.audio.get().1;
                        let icon = if playing { NavigationIcon::Sound } else { NavigationIcon::SoundMuted };
                        (if small { "" } else { L::sound_and_input.text() }, Some(icon), playing, true)
                    }
                    TOOL_MORE => (
                        if self.drawer.unread.get() {
                            "•"
                        } else if small {
                            ""
                        } else {
                            L::session_drawer.text()
                        },
                        Some(NavigationIcon::More),
                        self.drawer.active.get().is_some(),
                        false,
                    ),
                    MENU_DISCONNECT => (if small { "" } else { L::bar_leave.text() }, Some(NavigationIcon::Close), false, false),
                    _ => {
                        let index = id - MENU_DISPLAY;
                        let Some(label) = self.display_labels.get(index) else { return true };
                        let text = if small { format!("{}", index + 1) } else { label.clone() };
                        self.theme.paint_item(
                            item,
                            &mut text.encode_utf16().collect::<Vec<_>>(),
                            ButtonKind::Tool { selected: index == self.active_display, icon: None },
                            4,
                            false,
                        );
                        return true;
                    }
                };
                self.theme.paint_item(
                    item,
                    &mut label.encode_utf16().collect::<Vec<_>>(),
                    ButtonKind::SessionTool { icon, display: active, disconnect: id == MENU_DISCONNECT },
                    4,
                    popup,
                );
                return true;
            }
        }
        if item.itemState.0 & ODS_FOCUS.0 != 0 {
            let _ = unsafe { DrawFocusRect(dc, &r) };
        }
        true
    }
}
