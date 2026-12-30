use super::localization::Message as L;
use quietdesk_core::session_chat::SessionChatEvent;
use quietdesk_core::session_permissions::{SessionPermission, SessionPermissionSnapshot};
use quietdesk_core::session_recording::RecordingStatus;
use quietdesk_core::session_system_summary::{SessionSummaryFailure, SessionSummaryOutcome, SessionSystemSummary};
use quietdesk_core::session_tools::SessionToolEvent;
use windows::core::w;
#[derive(Clone, Default)]
pub(super) struct ToolView {
    pub snapshot: Option<SessionPermissionSnapshot>,
    pub chat: bool,
    pub summary: bool,
    pub recording: bool,
    pub annotation: bool,
    pub pen: bool,
    pub touch: bool,
    pub talk_to_host: bool,
    pub talk_to_viewer: bool,
    pub recording_status: Option<RecordingStatus>,
    /// Host side only: the pairing-code file channel is open for this session.
    pub direct_files: bool,
    /// Host side only: the viewer these tools act on, as the worker named it.
    pub owner: Option<uuid::Uuid>,
    pub board: Option<quietdesk_desktop_native::session::board::Board>,
    pub input_suspended: Option<std::sync::Arc<std::sync::Mutex<bool>>>,
    awaiting_finalize: bool,
    pub local_chat: bool,
    pub peer_chat: bool,
    pub messages: std::collections::VecDeque<(bool, String)>,
    facts: Option<SessionSystemSummary>,
}

impl ToolView {
    pub fn allowed(&self, permission: SessionPermission) -> bool {
        self.snapshot.is_some_and(|snapshot| snapshot.permissions().contains(permission))
    }

    fn append_message(&mut self, incoming: bool, text: String) {
        if !self.local_chat || !self.allowed(SessionPermission::CHAT) {
            return;
        }
        if self.messages.len() == 100 {
            self.messages.pop_front();
        }
        self.messages.push_back((incoming, text));
    }

    pub fn apply(&mut self, event: SessionToolEvent) -> Option<String> {
        match event {
            SessionToolEvent::Permissions { snapshot, chat, summary, recording, annotation, pen, touch, talk_to_host, talk_to_viewer } => {
                self.snapshot = Some(snapshot);
                self.chat = chat;
                self.summary = summary;
                self.recording = recording;
                self.annotation = annotation;
                self.pen = pen;
                self.touch = touch;
                self.talk_to_host = talk_to_host;
                self.talk_to_viewer = talk_to_viewer;
                if !self.allowed(SessionPermission::CHAT) {
                    self.local_chat = false;
                    self.peer_chat = false;
                    self.messages.clear();
                }
                if !self.allowed(SessionPermission::SYSTEM_SUMMARY) {
                    self.facts = None;
                }
                None
            }
            SessionToolEvent::ChatSent(text) => {
                self.append_message(false, text);
                None
            }
            SessionToolEvent::LocalChatConsent(allowed) => {
                self.local_chat = allowed;
                if !allowed {
                    self.messages.clear();
                }
                None
            }
            SessionToolEvent::Chat(SessionChatEvent::PeerConsent(allowed)) => {
                self.peer_chat = allowed;
                Some(if allowed { L::peer_chat_on.text() } else { L::peer_chat_off.text() }.into())
            }
            SessionToolEvent::Chat(SessionChatEvent::Text(text)) => {
                self.append_message(true, text);
                Some(L::chat_arrived.text().into())
            }
            SessionToolEvent::SummaryTimedOut => Some(L::summary_timeout.text().into()),
            SessionToolEvent::Summary(result) => match result {
                Ok(summary) => {
                    let notice = summary_text(&summary);
                    self.facts = Some(summary);
                    Some(notice)
                }
                Err(SessionSummaryFailure::Denied) => Some(L::summary_rejected.text().into()),
                Err(SessionSummaryFailure::Unavailable) => Some(L::summary_unavailable.text().into()),
            },
            SessionToolEvent::Recording(status) => {
                let notice = match &status {
                    RecordingStatus::Requested { remote_audio, .. } => {
                        Some(if *remote_audio { L::record_requested_audio.text() } else { L::record_requested.text() }.into())
                    }
                    RecordingStatus::Waiting => Some(L::record_waiting.text().into()),
                    RecordingStatus::Denied => Some(L::record_declined.text().into()),
                    RecordingStatus::Approved => Some(L::record_accepted.text().into()),
                    RecordingStatus::Writing { remote_audio } => {
                        Some(if *remote_audio { L::recording_both.text() } else { L::recording_picture.text() }.into())
                    }
                    RecordingStatus::Stopped => Some(L::record_ended.text().into()),
                    RecordingStatus::Saved { files, remote_audio } => {
                        Some(L::saved_recording(files.len(), if *remote_audio { L::record_type_both.text() } else { L::record_type_picture.text() }))
                    }
                    RecordingStatus::Failed { files, error } => Some(if files.is_empty() { error.clone() } else { L::saved_partial(error, files.len()) }),
                };
                self.awaiting_finalize = match &status {
                    RecordingStatus::Approved | RecordingStatus::Writing { .. } => true,
                    RecordingStatus::Saved { .. } | RecordingStatus::Failed { .. } => false,
                    _ => self.awaiting_finalize,
                };
                self.recording_status = Some(status);
                notice
            }
            SessionToolEvent::Status(status) => Some(status),
            SessionToolEvent::Closed => {
                *self = Self::default();
                None
            }
        }
    }

    pub fn can_start_recording(&self) -> bool {
        !self.awaiting_finalize && !self.can_stop_recording() && self.recording && self.allowed(SessionPermission::RECORDING)
    }
    pub fn can_stop_recording(&self) -> bool {
        matches!(self.recording_status, Some(RecordingStatus::Waiting | RecordingStatus::Approved | RecordingStatus::Writing { .. }))
    }
    pub fn recording_description(&self) -> String {
        let mut lines = vec![L::drawer_approval.text().to_owned()];
        if let Some(status) = self.recording_indicator(true) {
            lines.push(status.to_owned());
        }
        if let Some(RecordingStatus::Saved { files, .. } | RecordingStatus::Failed { files, .. }) = &self.recording_status {
            lines.extend(files.iter().map(|path| path.display().to_string()));
            if let Some(RecordingStatus::Failed { error, .. }) = &self.recording_status {
                lines.push(error.clone());
            }
        }
        lines.join("\r\n")
    }
    pub fn system_description(&self) -> Option<String> {
        self.facts.as_ref().map(summary_text)
    }
}

fn summary_text(summary: &SessionSystemSummary) -> String {
    [
        summary.os_version.clone(),
        summary.architecture.clone(),
        summary.hardware_model.clone(),
        summary.logical_processors.map(L::cpu_info),
        summary.memory_mib.map(L::ram_info),
    ]
    .into_iter()
    .flatten()
    .collect::<Vec<_>>()
    .join(" · ")
}

pub(super) fn system_summary() -> SessionSummaryOutcome {
    use windows::Win32::Foundation::HANDLE;
    use windows::Win32::System::LibraryLoader::{GetModuleHandleW, GetProcAddress};
    use windows::Win32::System::SystemInformation::*;
    use windows::Win32::System::Threading::{ALL_PROCESSOR_GROUPS, GetActiveProcessorCount, GetCurrentProcess};
    use windows::core::{BOOL, s};

    let mut memory = MEMORYSTATUSEX { dwLength: std::mem::size_of::<MEMORYSTATUSEX>() as u32, ..Default::default() };
    let memory_mib =
        unsafe { GlobalMemoryStatusEx(&mut memory) }.ok().and_then(|()| u32::try_from(memory.ullTotalPhys / (1024 * 1024)).ok()).filter(|mib| *mib > 0);
    let architecture = unsafe {
        type NativeMachine = unsafe extern "system" fn(HANDLE, *mut IMAGE_FILE_MACHINE, *mut IMAGE_FILE_MACHINE) -> BOOL;
        GetModuleHandleW(w!("kernel32.dll")).ok().and_then(|library| GetProcAddress(library, s!("IsWow64Process2"))).and_then(|query| {
            let query: NativeMachine = std::mem::transmute(query);
            let mut process = IMAGE_FILE_MACHINE_UNKNOWN;
            let mut native = IMAGE_FILE_MACHINE_UNKNOWN;
            query(GetCurrentProcess(), &mut process, &mut native).as_bool().then_some(native)
        })
    }
    .and_then(|native| match native {
        IMAGE_FILE_MACHINE_AMD64 => Some("x86-64".into()),
        IMAGE_FILE_MACHINE_ARM64 => Some("ARM64".into()),
        IMAGE_FILE_MACHINE_I386 => Some("x86".into()),
        _ => None,
    });
    let count = unsafe { GetActiveProcessorCount(ALL_PROCESSOR_GROUPS) };
    let logical_processors = (count > 0).then_some(count);
    if architecture.is_none() && logical_processors.is_none() && memory_mib.is_none() {
        return Err(SessionSummaryFailure::Unavailable);
    }
    Ok(SessionSystemSummary { architecture, logical_processors, memory_mib, ..Default::default() })
}

impl ToolView {
    pub fn recording_indicator(&self, viewer: bool) -> Option<&'static str> {
        match self.recording_status.as_ref()? {
            RecordingStatus::Requested { .. } => Some(L::record_pending.text()),
            RecordingStatus::Waiting => Some(L::rec_wait.text()),
            RecordingStatus::Approved if viewer => Some(L::rec_allowed.text()),
            RecordingStatus::Approved => Some(L::record_allowed.text()),
            RecordingStatus::Writing { .. } => Some(L::rec_writing.text()),
            RecordingStatus::Stopped if viewer && self.awaiting_finalize => Some(L::rec_ending.text()),
            _ => None,
        }
    }

    /// Whether the host may open (`true`) or close the pairing-code file channel; nothing to offer without a viewer to open it for.
    fn direct_files_choice(&self) -> Option<bool> {
        if self.direct_files { Some(false) } else { self.owner.map(|_| true) }
    }

    pub(in crate::win) fn host_choices(&self) -> Vec<(&'static str, Choice)> {
        let mut choices = Vec::new();
        self.chat_choices(&mut choices);
        if let Some(allow) = self.direct_files_choice() {
            choices.push((if allow { L::allow_files.text() } else { L::revoke_files.text() }, Choice::AllowDirectFiles(allow)));
        }
        if self.annotation {
            let allowed = self.allowed(SessionPermission::ANNOTATE);
            choices.push((if allowed { L::revoke_annotation.text() } else { L::allow_annotation.text() }, Choice::AllowAnnotation(!allowed)));
        }
        if self.allowed(SessionPermission::INPUT) {
            if self.pen {
                let allowed = self.allowed(SessionPermission::PEN);
                choices.push((if allowed { L::revoke_pen.text() } else { L::allow_pen.text() }, Choice::AllowPen(!allowed)));
            }
            if self.touch {
                let allowed = self.allowed(SessionPermission::TOUCH);
                choices.push((if allowed { L::revoke_touch.text() } else { L::allow_touch.text() }, Choice::AllowTouch(!allowed)));
            }
        }
        if self.talk_to_host {
            let allowed = self.allowed(SessionPermission::TALK_TO_HOST);
            choices.push((if allowed { L::revoke_speech.text() } else { L::allow_speech.text() }, Choice::AllowTalkToHost(!allowed)));
        }
        if self.talk_to_viewer {
            let allowed = self.allowed(SessionPermission::TALK_TO_VIEWER);
            choices.push((if allowed { L::revoke_talk.text() } else { L::allow_talk.text() }, Choice::AllowTalkToViewer(!allowed)));
        }
        let summary_allowed = self.allowed(SessionPermission::SYSTEM_SUMMARY);
        if self.summary {
            let text = if summary_allowed { L::revoke_summary.text() } else { L::allow_summary.text() };
            choices.push((text, Choice::Summary));
        }
        if self.allowed(SessionPermission::VIEW) {
            let allowed = self.allowed(SessionPermission::SCREENSHOT);
            choices.push((if allowed { L::revoke_shots.text() } else { L::allow_shots.text() }, Choice::AllowScreenshot(!allowed)));
        }
        if self.recording {
            let allowed = self.allowed(SessionPermission::RECORDING);
            let label = if allowed { L::revoke_recording.text() } else { L::allow_recording.text() };
            choices.push((label, Choice::AllowRecording(!allowed)));
            match self.recording_status.as_ref() {
                Some(RecordingStatus::Requested { ticket, .. }) => {
                    choices.insert(0, (L::agree_record.text(), Choice::DecideRecording(*ticket, true)));
                    choices.insert(1, (L::deny_record.text(), Choice::DecideRecording(*ticket, false)));
                }
                Some(RecordingStatus::Approved) => choices.push((L::end_record.text(), Choice::StopRecording)),
                _ => {}
            }
        }
        choices
    }

    pub(in crate::win) fn host_action(&self, choice: Choice, message: Option<String>) -> Option<HostChoice> {
        use quietdesk_core::session_tools::HostToolCommand as Command;
        let summary_allowed = self.allowed(SessionPermission::SYSTEM_SUMMARY);
        let command = match choice {
            Choice::AllowDirectFiles(allow) => return Some(HostChoice::DirectFiles(allow)),
            Choice::ChatConsent(allow) => Some(Command::ChatConsent(allow)),
            Choice::ChatText => message.map(Command::ChatText),
            Choice::Summary => Some(Command::AllowSummary(!summary_allowed)),
            Choice::AllowAnnotation(allow) => Some(Command::AllowAnnotation(allow)),
            Choice::AllowPen(allow) => Some(Command::AllowPen(allow)),
            Choice::AllowTouch(allow) => Some(Command::AllowTouch(allow)),
            Choice::AllowTalkToHost(allow) => Some(Command::AllowTalkToHost(allow)),
            Choice::AllowTalkToViewer(allow) => Some(Command::AllowTalkToViewer(allow)),
            Choice::AllowRecording(allow) => Some(Command::AllowRecording(allow)),
            Choice::AllowScreenshot(allow) => Some(Command::AllowScreenshot(allow)),
            Choice::DecideRecording(ticket, allow) => Some(Command::DecideRecording(ticket, allow)),
            Choice::StopRecording => Some(Command::StopRecording),
        };
        command.map(HostChoice::Tool)
    }

    fn chat_choices(&self, choices: &mut Vec<(&'static str, Choice)>) {
        if self.chat && self.allowed(SessionPermission::CHAT) {
            let text = if self.local_chat { L::chat_stop.text() } else { L::chat_start.text() };
            choices.push((text, Choice::ChatConsent(!self.local_chat)));
            if self.local_chat && self.peer_chat {
                choices.push((L::send_chat_text.text(), Choice::ChatText));
            }
        }
    }
}

/// What the person sharing this PC picked in the session tools.
pub enum HostChoice {
    Tool(quietdesk_core::session_tools::HostToolCommand),
    /// Open or close the pairing-code file channel for this session.
    DirectFiles(bool),
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(in crate::win) enum Choice {
    AllowDirectFiles(bool),
    ChatConsent(bool),
    ChatText,
    Summary,
    StopRecording,
    AllowRecording(bool),
    AllowScreenshot(bool),
    AllowAnnotation(bool),
    AllowPen(bool),
    AllowTouch(bool),
    AllowTalkToHost(bool),
    AllowTalkToViewer(bool),
    DecideRecording(quietdesk_core::recording_consent::RecordingTicket, bool),
}

#[cfg(test)]
mod tests {
    use super::ToolView;

    #[test]
    fn file_transfer_is_offered_only_with_a_viewer_to_open_it_for() {
        let mut view = ToolView::default();
        assert_eq!(view.direct_files_choice(), None);
        view.owner = Some(uuid::Uuid::new_v4());
        assert_eq!(view.direct_files_choice(), Some(true));
        view.direct_files = true;
        assert_eq!(view.direct_files_choice(), Some(false));
        // A grant that is still open can always be closed.
        view.owner = None;
        assert_eq!(view.direct_files_choice(), Some(false));
    }
}
