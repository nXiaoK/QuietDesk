use super::menus::Menu;
use super::*;

#[derive(Default, Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::desktop) enum Tab {
    #[default]
    Chat,
    Files,
    Capture,
    Devices,
}
impl Tab {
    const ALL: [Self; 4] = [Self::Chat, Self::Files, Self::Capture, Self::Devices];
    pub(super) fn adjacent(self, next: bool) -> Self {
        let i = Self::ALL.iter().position(|v| *v == self).unwrap_or(0);
        Self::ALL[(i + if next { 1 } else { 3 }) % 4]
    }
    fn text(self, en: bool) -> &'static str {
        let (a, b) = match self {
            Self::Chat => ("聊天与标注", "Chat & annotate"),
            Self::Files => ("文件与剪贴板", "Files & clipboard"),
            Self::Capture => ("录制与截图", "Record & capture"),
            Self::Devices => ("外设与终端", "Devices & terminal"),
        };
        if en { b } else { a }
    }
}
impl Chrome {
    pub(in crate::desktop) fn edit_event(
        &mut self,
        view: &mut View,
        event: &Event,
    ) -> Option<ViewerCommand> {
        let editor = self.edit?;
        if self.generation != view.generation
            || self.panel != Some(Panel::Tools)
            || !view.can_edit(editor)
        {
            self.edit = None;
            return None;
        }
        self.invalidate();
        match event.code {
            0 => {
                if let Ok(text) = unsafe { CStr::from_ptr(event.text.as_ptr()) }.to_str() {
                    view.compose(editor, Some(text))
                }
            }
            1 => view.compose(editor, None),
            2 if editor == Editor::Chat => return view.tool_action(Tool::Submit(editor)),
            _ => {}
        }
        None
    }
    pub(super) fn tool_rows(&self, v: &View) -> Menu {
        use capture::Operation as Op;
        let en = v.controls.english;
        let t = |zh, english| if en { english } else { zh };
        let mut m = Menu::new(t("会话工具", "Session tools"));
        match self.tab {
            Tab::Chat => {
                let chat = &v.tools.chat;
                let label = if chat.local {
                    t("关闭聊天", "Turn off chat")
                } else {
                    t("开启聊天", "Enable chat")
                };
                m.toggle(
                    label,
                    Action::Tool(Tool::Consent(!chat.local)),
                    chat.local,
                    v.desktop_target() && chat.available,
                );
                m.toggle(
                    if v.board.marking {
                        t("退出标注", "Exit annotation")
                    } else {
                        t("标注画面", "Annotate picture")
                    },
                    Action::Mark,
                    v.board.marking,
                    v.can_mark(),
                );
                m.row(
                    t("清除画面标注", "Clear annotations"),
                    0,
                    Action::ClearMarks,
                    v.can_mark() && v.board.can_clear(),
                );
                if !v.tools.chat_hint.is_empty() {
                    m.title(&v.tools.chat_hint)
                } else if !v.desktop_target() || !chat.available {
                    m.title(t(
                        "对方未开放会话聊天",
                        "Chat is unavailable for this target",
                    ))
                } else if !chat.ready() {
                    m.title(if chat.local {
                        t("等待对方开启聊天", "Waiting for the other side")
                    } else {
                        t("双方开启后可发送消息", "Both sides need to enable chat")
                    })
                }
            }
            Tab::Files => {
                if v.controls.workspace {
                    m.row(
                        t("打开文件中心…", "Open file center…"),
                        0,
                        Action::Workspace { mapping: false },
                        v.desktop_target() && !v.applications.blocks_input(),
                    );
                }
                m.row(
                    t("发送剪贴板文字…", "Send clipboard text…"),
                    0,
                    Action::Shortcut(4),
                    v.clipboard_allowed(true),
                );
                let receive = if v.clipboard.is_some() {
                    t("复制收到的文本…", "Copy received text…")
                } else {
                    t("请求远端剪贴板", "Request clipboard text")
                };
                m.row(receive, 0, Action::Shortcut(5), v.clipboard_allowed(false));
            }
            Tab::Capture => {
                for (label, op) in [
                    (t("保存截图…", "Save screenshot…"), Op::Picture),
                    (t("录制画面…", "Record video…"), Op::Video),
                    (
                        t("录制画面和远端声音…", "Record video and remote sound…"),
                        Op::Sound,
                    ),
                    (t("停止或取消录制", "Stop or cancel recording"), Op::Stop),
                ] {
                    m.row(label, 0, Action::Capture(op), v.can_save(op))
                }
                let message = v.capture.message(en);
                if !message.is_empty() {
                    m.title(message)
                } else {
                    m.title(t(
                        "录制需对方同意，不录制本机麦克风",
                        "Host approval required. Local mic is excluded.",
                    ))
                }
            }
            Tab::Devices => {
                m.row(
                    t("切换远程应用", "Switch remote apps"),
                    15,
                    Action::Shortcut(10),
                    v.applications.available(),
                );
                m.row(
                    t("模拟键入…", "Type remote text…"),
                    0,
                    Action::Edit(Editor::Typing),
                    v.can_edit(Editor::Typing),
                );
                if v.controls.workspace {
                    m.row(
                        t("TCP 端口映射…", "TCP port mapping…"),
                        0,
                        Action::Workspace { mapping: true },
                        v.desktop_target() && !v.applications.blocks_input(),
                    );
                }
                if v.tools.typing {
                    m.row(
                        t("取消键入", "Cancel typing"),
                        8,
                        Action::Tool(Tool::CancelType),
                        !v.tools.cancelling,
                    );
                }
                if !v.tools.feedback.is_empty() {
                    m.title(&v.tools.feedback)
                }
                let label = if v.tools.summary_pending {
                    t("等待对方的系统摘要…", "Waiting for system summary…")
                } else {
                    t("请求系统摘要", "Request system summary")
                };
                m.row(label, 0, Action::Tool(Tool::Summary), v.can_summarize());
                for line in &v.tools.facts {
                    m.row(line, 0, Action::Nothing, true);
                }
            }
        }
        m
    }

    pub(super) fn draw_tabs(&self, s: &mut Scene, v: &View, x: i32, w: i32) {
        let col = (w - 54) / 2;
        for (i, tab) in Tab::ALL.into_iter().enumerate() {
            let rect = Rect(
                x + 8 + i as i32 % 2 * col,
                HEADER + 7 + i as i32 / 2 * 33,
                col - 3,
                31,
            );
            let selected = self.tab == tab;
            let label = tab.text(v.controls.english);
            let text = if tab == Tab::Chat && v.tools.chat.unread {
                format!("● {label}")
            } else {
                label.to_owned()
            };
            s.add(
                2,
                Cell::new(rect, &text)
                    .style(CENTER | ROUND | SMALL)
                    .fill(if selected { TINT } else { 0 })
                    .ink(if selected { BLUE } else { INK })
                    .action(Action::Tab(tab)),
            );
        }
        s.add(
            2,
            Cell::new(Rect(x + w - 43, HEADER + 7, 36, 32), "")
                .icon(8)
                .ink(MUTED)
                .action(Action::Dismiss),
        );
        s.add(
            2,
            Cell::new(Rect(x + 9, HEADER + 77, w - 20, 1), "").fill(LINE),
        );
    }
    pub(super) fn composer(&self) -> Option<Editor> {
        match self.tab {
            Tab::Chat => Some(Editor::Chat),
            Tab::Devices if self.edit == Some(Editor::Typing) => Some(Editor::Typing),
            _ => None,
        }
    }
    pub(super) fn draw_composer(&mut self, s: &mut Scene, v: &View, rect: Rect) {
        let Rect(x, top, w, h) = rect;
        let Some(editor) = self.composer() else {
            return;
        };
        let writing = self.edit == Some(editor);
        let ready = v.can_edit(editor);
        let submit = v.can_submit(editor);
        let (draft, placeholder, send) = match editor {
            Editor::Chat => (
                &v.tools.chat.draft,
                v.text("输入消息…", "Message…"),
                v.text("发送", "Send"),
            ),
            Editor::Typing => (
                &v.tools.text,
                v.text("输入文字，不追加回车", "Text without Return"),
                v.text("键入", "Type"),
            ),
        };
        let mut display = if draft.is_empty() {
            placeholder.to_owned()
        } else {
            draft.clone()
        };
        if writing {
            display.push('│')
        }
        let first = if ready {
            Action::Edit(editor)
        } else {
            Action::Nothing
        };
        let action = if submit {
            Action::Tool(Tool::Submit(editor))
        } else {
            Action::Nothing
        };
        let focus = s.keyboard.len();
        let selected = self.cursor;
        s.keyboard.extend([first, action]);
        s.add(
            2,
            Cell::new(Rect(x + 9, h - 48, w - 96, 39), "")
                .style(ROUND)
                .fill(if writing || selected == Some(focus) {
                    BLUE
                } else {
                    LINE
                })
                .action(first),
        );
        s.add(
            2,
            Cell::new(Rect(x + 10, h - 47, w - 98, 37), &display)
                .style(ROUND | SMALL | MIDDLE)
                .fill(if ready { WHITE } else { BAR })
                .ink(if draft.is_empty() { MUTED } else { INK })
                .action(first),
        );
        s.add(
            2,
            Cell::new(Rect(x + w - 80, h - 48, 70, 39), send)
                .style(ROUND | CENTER | BOLD)
                .fill(if selected == Some(focus + 1) {
                    INK
                } else if submit {
                    BLUE
                } else {
                    LINE
                })
                .ink(if submit { WHITE } else { MUTED })
                .action(action),
        );
        if editor == Editor::Chat && ready {
            self.bubbles(s, v, Rect(x, top, w, h - top - 60));
        }
    }

    fn bubbles(&mut self, s: &mut Scene, v: &View, rect: Rect) {
        let Rect(x, top, w, height) = rect;
        let cap = (height / 24).max(0) as usize;
        if cap == 0 {
            return;
        }
        self.messages.layout(v, w - 84);
        let lines = &self.messages.lines;
        self.history = self.history.min(lines.len().saturating_sub(cap));
        let mut visible = lines.iter().rev().skip(self.history).take(cap).peekable();
        let mut bottom = top + height;
        while let Some(line) = visible.next() {
            let mut group = vec![line];
            while visible.peek().is_some_and(|n| n.message == line.message) {
                group.push(visible.next().unwrap());
            }
            let y = bottom - (group.len() as i32) * 24;
            let x = x + if line.other { 12 } else { 49 };
            s.add(
                2,
                Cell::new(Rect(x, y, w - 61, bottom - y - 3), "")
                    .fill(if line.other { BAR } else { TINT })
                    .style(ROUND),
            );
            for (i, row) in group.iter().rev().enumerate() {
                s.add(
                    2,
                    Cell::new(Rect(x, y + i as i32 * 24, w - 61, 21), &row.text)
                        .style(SMALL | if row.other { 0 } else { END }),
                );
            }
            bottom = y;
        }
    }
}
#[derive(Default)]
pub(super) struct Messages {
    width: i32,
    source: std::collections::VecDeque<(bool, String)>,
    lines: Vec<Line>,
}
struct Line {
    message: usize,
    other: bool,
    text: String,
}
impl Messages {
    fn layout(&mut self, v: &View, width: i32) {
        let messages = &v.tools.chat.lines;
        if self.width == width && self.source == *messages {
            return;
        }
        let append = self.width == width
            && self.source.len() < messages.len()
            && self
                .source
                .iter()
                .eq(messages.iter().take(self.source.len()));
        let start = if append {
            self.source.len()
        } else {
            self.lines.clear();
            0
        };
        self.source.clone_from(messages);
        self.width = width;
        for (index, (other, text)) in messages.iter().enumerate().skip(start) {
            let name = if *other {
                v.text("对方", "Peer")
            } else {
                v.text("我", "Me")
            };
            let message: String = text
                .chars()
                .map(|c| if c.is_control() && c != '\n' { ' ' } else { c })
                .collect();
            let body = format!("{name}  {message}");
            let data = CString::new(body.as_str()).unwrap_or_default();
            let mut offsets = vec![0; body.len() + 1];
            let count = unsafe {
                qd_text_lines(
                    data.as_ptr(),
                    width,
                    offsets.as_mut_ptr(),
                    offsets.len() as i32,
                )
            };
            offsets.truncate(count.max(0) as usize);
            offsets.push(body.len() as i32);
            for positions in offsets.windows(2) {
                if let Some(line) = body.get(positions[0] as usize..positions[1] as usize) {
                    self.lines.push(Line {
                        message: index,
                        other: *other,
                        text: line.trim_end().into(),
                    })
                }
            }
        }
    }
}
