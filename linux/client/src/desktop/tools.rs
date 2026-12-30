use super::*;
use crate::session_chat::Chat;
use quietdesk_core::{
    messages::TypeTextResult,
    session_permissions::SessionPermission as Grant,
    session_tools::{SessionToolCommand as Command, SessionToolEvent as Event},
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Editor {
    Chat,
    Typing,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Tool {
    Consent(bool),
    Summary,
    Submit(Editor),
    CancelType,
}

#[derive(Default)]
pub(super) struct Tools {
    pub chat: Chat,
    pub summary: bool,
    pub facts: Vec<String>,
    pub summary_pending: bool,
    pub text: String,
    pub typing: bool,
    pub cancelling: bool,
    pub feedback: String,
    pub chat_hint: String,
}
impl View {
    pub fn can_type(&self) -> bool {
        self.input_allowed()
            && self.connected
            && self.type_text
            && self.assist.is_none()
            && self.frame.is_some()
            && self.permits(Grant::VIEW)
    }
    pub fn can_summarize(&self) -> bool {
        self.desktop_target()
            && self.tools.summary
            && !self.tools.summary_pending
            && self.permits(Grant::SYSTEM_SUMMARY | Grant::VIEW)
    }
    pub fn can_edit(&self, editor: Editor) -> bool {
        match editor {
            Editor::Chat => self.desktop_target() && self.tools.chat.ready(),
            Editor::Typing => self.can_type() && !self.tools.typing,
        }
    }
    pub fn can_submit(&self, editor: Editor) -> bool {
        self.can_edit(editor)
            && match editor {
                Editor::Chat => self.tools.chat.can_send(),
                Editor::Typing => TypeTextRequest::validate_text(&self.tools.text).is_ok(),
            }
    }
    pub fn compose(&mut self, editor: Editor, value: Option<&str>) {
        if !self.can_edit(editor) {
            return;
        }
        let text = match editor {
            Editor::Chat => &mut self.tools.chat.draft,
            Editor::Typing => &mut self.tools.text,
        };
        let Some(value) = value else {
            text.pop();
            return;
        };
        let candidate = format!("{text}{value}");
        let valid = match editor {
            Editor::Chat => candidate.len() <= 1024 && !candidate.chars().any(char::is_control),
            Editor::Typing => TypeTextRequest::validate_text(&candidate).is_ok(),
        };
        if valid {
            *text = candidate
        } else {
            match editor {
                Editor::Chat => {
                    self.tools.chat_hint = self
                        .text(
                            "最多 1024 字节，请检查消息内容",
                            "Check the message. Limit 1,024 bytes.",
                        )
                        .into()
                }
                Editor::Typing => {
                    self.tools.feedback = self
                        .text(
                            "请使用最多 512 个有效字符",
                            "Enter up to 512 valid characters",
                        )
                        .into()
                }
            }
        }
    }
    pub fn tool_action(&mut self, tool: Tool) -> Option<ViewerCommand> {
        if !self.connected {
            return None;
        }
        let cmd = match tool {
            Tool::Consent(on)
                if self.desktop_target()
                    && self.tools.chat.available
                    && self.tools.chat.local != on =>
            {
                Command::ChatConsent(on)
            }
            Tool::Summary if self.can_summarize() => {
                self.tools.summary_pending = true;
                self.tools.facts.clear();
                Command::Summary
            }
            Tool::Submit(Editor::Chat) if self.can_submit(Editor::Chat) => {
                self.tools.chat_hint.clear();
                Command::ChatText(self.tools.chat.submit()?)
            }
            Tool::Submit(Editor::Typing) if self.can_submit(Editor::Typing) => {
                self.tools.typing = true;
                self.tools.feedback.clear();
                return Some(ViewerCommand::TypeText {
                    text: self.tools.text.clone(),
                    submit_return: false,
                });
            }
            Tool::CancelType if self.tools.typing && !self.tools.cancelling => {
                self.tools.cancelling = true;
                return Some(ViewerCommand::CancelTypeText);
            }
            _ => return None,
        };
        Some(ViewerCommand::Tool(cmd))
    }
    pub fn typing_result(&mut self, result: &TypeTextResult) {
        if !self.tools.typing {
            return;
        }
        self.tools.typing = false;
        self.tools.cancelling = false;
        let label = if result.error.is_some() {
            self.text("未完成，已键入", "Incomplete · Typed")
        } else if result.cancelled {
            self.text("已取消，已键入", "Cancelled · Typed")
        } else {
            self.text("已键入", "Typed")
        };
        self.tools.text.clear();
        self.tools.feedback = format!(
            "{label} {} {}",
            result.typed_count,
            self.text("字符", "characters")
        );
    }
    pub fn observe_tools(&mut self, event: &Event) {
        let en = self.controls.english;
        let t = |zh, english| if en { english } else { zh };
        let tools = &mut self.tools;
        tools.chat.observe(event);
        match event {
            Event::Permissions {
                snapshot, summary, ..
            } => {
                let grants = snapshot.permissions();
                tools.summary = *summary;
                if !grants.contains(Grant::VIEW | Grant::SYSTEM_SUMMARY) || !summary {
                    tools.facts.clear();
                    tools.summary_pending = false;
                }
                if !grants.contains(Grant::INPUT | Grant::VIEW) {
                    tools.text.clear();
                }
                if !tools.chat.available {
                    tools.chat_hint.clear()
                }
            }
            Event::Summary(result) => {
                tools.summary_pending = false;
                tools.facts.clear();
                if tools.summary
                    && self.access.snapshot.is_some_and(|v| {
                        v.permissions()
                            .contains(Grant::SYSTEM_SUMMARY | Grant::VIEW)
                    })
                {
                    if let Ok(data) = result {
                        tools.facts.extend(
                            [&data.os_version, &data.architecture, &data.hardware_model]
                                .into_iter()
                                .filter_map(|v| v.as_ref().map(|line| clean(line, 120))),
                        );
                        if let Some(count) = data.logical_processors {
                            tools.facts.push(format!(
                                "{count} {}",
                                t("个逻辑处理器", "logical processors")
                            ));
                        }
                        if let Some(mib) = data.memory_mib {
                            tools.facts.push(format!("{mib} MiB {}", t("内存", "RAM")));
                        }
                    } else {
                        tools
                            .facts
                            .push(t("对方未提供系统摘要", "Host did not provide a summary").into())
                    }
                }
            }
            Event::SummaryTimedOut => {
                tools.summary_pending = false;
                tools.facts = vec![t("系统摘要请求超时", "Summary request timed out").into()];
            }
            Event::Status(message) if message.contains("聊天") => {
                tools.chat_hint = t(
                    "等待双方开启聊天或稍后重试",
                    "Wait for both sides or try again shortly",
                )
                .into()
            }
            Event::Closed => *tools = Tools::default(),
            _ => {}
        }
    }
}
