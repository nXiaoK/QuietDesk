use crate::capabilities::{SessionCapabilities, SessionCapability};
use crate::error::Result;
use crate::peer::PeerHandle;
use crate::recording_consent::{RecordingConsent, RecordingConsentEvent, RecordingRole, RecordingTicket};
use crate::session_chat::{SessionChat, SessionChatEvent};
use crate::session_permissions::{
    SessionPermission, SessionPermissionBinding, SessionPermissionGate, SessionPermissionMirror, SessionPermissionSnapshot, SessionPermissionTicket,
};
use crate::session_recording::{RecordingSample, RecordingStatus, RecordingTrack, RecordingWriter};
use crate::session_system_summary::{SessionSummaryFailure, SessionSummaryOutcome, SessionSystemSummaryQuery, SessionSystemSummaryRequest};
use crate::wire::{Message, MessageKind};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};
use uuid::Uuid;

pub const INTERACTIVE_CAPABILITIES: &[SessionCapability] = &[
    SessionCapability::SessionPermissions,
    SessionCapability::TextChat,
    SessionCapability::SystemSummary,
    SessionCapability::QualityPreset,
    SessionCapability::RecordingConsent,
];

#[derive(Clone, Debug, PartialEq)]
pub enum SessionToolEvent {
    Permissions {
        snapshot: SessionPermissionSnapshot,
        chat: bool,
        summary: bool,
        recording: bool,
        annotation: bool,
        pen: bool,
        touch: bool,
        talk_to_host: bool,
        talk_to_viewer: bool,
    },
    Chat(SessionChatEvent),
    LocalChatConsent(bool),
    ChatSent(String),
    Summary(SessionSummaryOutcome),
    SummaryTimedOut,
    Recording(RecordingStatus),
    Status(String),
    Closed,
}

#[derive(Debug)]
pub enum SessionToolCommand {
    ChatConsent(bool),
    ChatText(String),
    Summary,
    StartRecording { path: PathBuf, remote_audio: bool },
    StartPlatformRecording,
    StopRecording,
}

#[derive(Debug)]
pub enum HostToolCommand {
    ChatConsent(bool),
    ChatText(String),
    AllowSummary(bool),
    AllowAnnotation(bool),
    Annotate(crate::media::MediaStreamId, crate::collaboration::SurfaceUpdate),
    AllowPen(bool),
    AllowTouch(bool),
    AllowTalkToHost(bool),
    AllowTalkToViewer(bool),
    TalkPressed(bool),
    AllowRecording(bool),
    AllowScreenshot(bool),
    DecideRecording(RecordingTicket, bool),
    StopRecordingTicket(RecordingTicket),
    StopRecording,
}

pub(crate) struct HostTools {
    binding: SessionPermissionBinding,
    gate: Arc<SessionPermissionGate>,
    shared_policy: bool,
    chat: Option<SessionChat>,
    cached_summary: Option<SessionSummaryOutcome>,
    recording: Option<RecordingConsent>,
    pending_recording: Option<(RecordingTicket, SessionPermissionTicket)>,
}

const CLIPBOARD_GRANT: SessionPermission = SessionPermission::CLIPBOARD_TO_HOST
    .union(SessionPermission::CLIPBOARD_TO_VIEWER)
    .union(SessionPermission::FILES_TO_HOST)
    .union(SessionPermission::FILES_TO_VIEWER);
const CONTROL_GRANT: SessionPermission = SessionPermission::INPUT.union(SessionPermission::POWER);

fn control_grants(input: bool, clipboard: bool) -> SessionPermission {
    let mut grants = SessionPermission::default();
    if input {
        grants = grants | CONTROL_GRANT;
    }
    if clipboard {
        grants = grants | CLIPBOARD_GRANT;
    }
    grants
}

impl HostTools {
    pub fn new(actor_id: String, target_id: String, input: bool, clipboard: bool) -> Self {
        let binding = SessionPermissionBinding { session_id: Uuid::new_v4(), actor_id, target_id };
        let gate = Arc::new(SessionPermissionGate::new(
            binding.clone(),
            control_grants(input, clipboard) | SessionPermission::VIEW | SessionPermission::CHAT | SessionPermission::RECORDING,
            None,
        ));
        Self::new_with_gate(binding, gate, false)
    }

    pub fn shared(binding: SessionPermissionBinding, gate: Arc<SessionPermissionGate>) -> Self {
        Self::new_with_gate(binding, gate, true)
    }

    fn new_with_gate(binding: SessionPermissionBinding, gate: Arc<SessionPermissionGate>, shared_policy: bool) -> Self {
        Self { binding, gate, shared_policy, chat: None, cached_summary: None, recording: None, pending_recording: None }
    }

    pub fn end(&self) {
        self.gate.end();
    }

    pub fn negotiated(&mut self, caps: &SessionCapabilities) {
        self.chat = SessionChat::new(self.binding.session_id, caps);
        self.recording = RecordingConsent::new(self.binding.session_id, RecordingRole::Host, caps);
    }

    pub fn snapshot(&self) -> SessionPermissionSnapshot {
        self.gate.snapshot()
    }

    pub fn event(&self, snapshot: SessionPermissionSnapshot, caps: &SessionCapabilities) -> SessionToolEvent {
        SessionToolEvent::Permissions {
            snapshot,
            chat: self.chat.is_some(),
            summary: caps.supports(SessionCapability::SystemSummary),
            recording: self.recording.is_some(),
            annotation: caps.supports(SessionCapability::Annotation),
            pen: caps.supports(SessionCapability::PenInput),
            touch: caps.supports(SessionCapability::TouchInput),
            talk_to_host: caps.supports(SessionCapability::TalkToHost),
            talk_to_viewer: caps.supports(SessionCapability::TalkToViewer),
        }
    }

    pub fn update(&mut self, input: bool, clipboard: bool) {
        if !self.shared_policy {
            let managed = CONTROL_GRANT | CLIPBOARD_GRANT;
            let contacts = SessionPermission::PEN | SessionPermission::TOUCH;
            self.gate.replace_grants(if input { managed } else { managed | contacts }, control_grants(input, clipboard));
        }
    }

    pub fn allow_collaboration(&mut self, permission: SessionPermission, allowed: bool) {
        self.gate.set_grant(permission, allowed);
    }

    pub fn allow_summary(&mut self, allowed: bool) {
        self.gate.set_grant(SessionPermission::SYSTEM_SUMMARY, allowed);
    }

    pub fn allow_recording(&mut self, allowed: bool) {
        self.gate.set_grant(SessionPermission::RECORDING, allowed);
    }

    /// Off until the person sharing turns it on; a policy owned elsewhere is left alone.
    pub fn allow_screenshot(&mut self, allowed: bool) {
        if !self.shared_policy {
            self.gate.set_grant(SessionPermission::SCREENSHOT, allowed);
        }
    }

    pub fn has_shared_policy(&self) -> bool {
        self.shared_policy
    }

    pub fn authorize(&self, required: SessionPermission) -> Option<SessionPermissionTicket> {
        self.gate.authorize(required, &self.binding)
    }

    pub fn commit<T>(&self, ticket: &SessionPermissionTicket, required: SessionPermission, effect: impl FnOnce() -> T) -> Option<T> {
        self.gate.perform(ticket, required, effect)
    }

    fn perform<T>(&self, required: SessionPermission, effect: impl FnOnce() -> T) -> Option<T> {
        let ticket = self.gate.authorize(required, &self.binding)?;
        self.gate.perform(&ticket, required, effect)
    }

    pub fn receive_chat(&mut self, message: &Message) -> Result<Option<SessionToolEvent>> {
        let Some(chat) = &mut self.chat else { return Ok(None) };
        let event = chat.receive(message, Instant::now())?;
        if let Some(SessionChatEvent::Text(text)) = event {
            return Ok(self.perform(SessionPermission::CHAT, || SessionToolEvent::Chat(SessionChatEvent::Text(text))));
        }
        Ok(event.map(SessionToolEvent::Chat))
    }

    pub fn command_chat(&mut self, command: HostToolCommand, peer: &PeerHandle) -> Result<Option<SessionToolEvent>> {
        let Some(chat) = &mut self.chat else { return Ok(None) };
        match command {
            HostToolCommand::ChatConsent(allow) => {
                if self.shared_policy {
                    if self.gate.snapshot().permissions().contains(SessionPermission::CHAT) != allow {
                        return Ok(None);
                    }
                    if !allow {
                        chat.reset_consent();
                    }
                }
                peer.send(&chat.set_consent(allow)?)?;
                Ok(Some(SessionToolEvent::LocalChatConsent(allow)))
            }
            HostToolCommand::ChatText(text) => {
                let required = SessionPermission::CHAT;
                let packet =
                    self.gate.authorize(required, &self.binding).and_then(|ticket| self.gate.perform(&ticket, required, || send_chat(chat, &text, peer)));
                Ok(packet.unwrap_or_else(|| Some(SessionToolEvent::Status("当前会话未开放聊天".into()))))
            }
            _ => unreachable!("handled by the host policy owner"),
        }
    }

    pub fn recording_message(&mut self, message: &Message, paused: bool, accepts_audio: bool, peer: &PeerHandle) -> Result<Option<RecordingStatus>> {
        let Some(recording) = &mut self.recording else { return Ok(None) };
        let now = Instant::now();
        match recording.receive(message, now)? {
            Some(RecordingConsentEvent::Requested { ticket, remote_audio }) => {
                let policy = (!paused && (!remote_audio || accepts_audio)).then(|| self.gate.authorize(RECORDING_GRANT, &self.binding)).flatten();
                if let Some(policy) = policy {
                    self.pending_recording = Some((ticket, policy));
                    Ok(Some(RecordingStatus::Requested { ticket, remote_audio }))
                } else {
                    peer.send(&recording.decide(ticket, false, now)?.expect("a newly received request can be declined"))?;
                    Ok(None)
                }
            }
            Some(RecordingConsentEvent::Stopped) => {
                self.pending_recording = None;
                Ok(Some(RecordingStatus::Stopped))
            }
            _ => Ok(None),
        }
    }

    pub fn decide_recording(&mut self, ticket: RecordingTicket, allowed: bool, peer: &PeerHandle) -> Result<Option<RecordingStatus>> {
        let Some((_, policy)) = self.pending_recording.take_if(|(pending, _)| *pending == ticket) else { return Ok(None) };
        let recording = self.recording.as_mut().expect("pending request belongs to a negotiated recording");
        let decide = |recording: &mut RecordingConsent, allowed| {
            let Some(message) = recording.decide(ticket, allowed, Instant::now())? else { return Ok(None) };
            peer.send(&message)?;
            Ok(Some(if allowed { RecordingStatus::Approved } else { RecordingStatus::Stopped }))
        };
        if allowed && let Some(result) = self.gate.perform(&policy, RECORDING_GRANT, || decide(recording, true)) { result } else { decide(recording, false) }
    }

    pub fn matches_recording(&self, ticket: RecordingTicket) -> bool {
        self.pending_recording.as_ref().is_some_and(|(pending, _)| *pending == ticket)
            || self.recording.as_ref().and_then(RecordingConsent::ticket) == Some(ticket)
    }

    pub fn stop_recording(&mut self, peer: &PeerHandle, expired: bool) -> Result<Option<RecordingStatus>> {
        let Some(recording) = &mut self.recording else { return Ok(None) };
        let message = if expired { recording.expire(Instant::now())? } else { recording.stop()? };
        if let Some(message) = message {
            self.pending_recording = None;
            peer.send(&message)?;
            return Ok(Some(RecordingStatus::Stopped));
        }
        Ok(None)
    }

    pub fn deadline(&self) -> Option<Instant> {
        self.recording.as_ref().and_then(RecordingConsent::deadline)
    }

    pub fn summary(&mut self, message: &Message, caps: &SessionCapabilities, collect: impl FnOnce() -> SessionSummaryOutcome, peer: &PeerHandle) -> Result<()> {
        if !caps.supports(SessionCapability::SystemSummary) {
            return Ok(());
        }
        let request = SessionSystemSummaryRequest::receive(message, self.binding.session_id, caps)?;
        let required = SessionPermission::SYSTEM_SUMMARY;
        let Some(ticket) = self.gate.authorize(required, &self.binding) else {
            return peer.send(&request.reply(Err(SessionSummaryFailure::Denied))?);
        };
        let facts = self.cached_summary.get_or_insert_with(collect);
        if let Some(result) = self.gate.perform(&ticket, required, || peer.send(&request.reply(facts.clone())?)) {
            result
        } else {
            peer.send(&request.reply(Err(SessionSummaryFailure::Denied))?)
        }
    }
}

#[derive(Default)]
pub(crate) struct ViewerTools {
    mirror: SessionPermissionMirror,
    chat: Option<SessionChat>,
    summary: Option<SessionSystemSummaryQuery>,
    consent: Option<RecordingConsent>,
    destination: Option<(Option<PathBuf>, bool)>,
    awaiting_frame: Option<Instant>,
    pub writer: Option<RecordingWriter>,
    stopped_with_error: Option<String>,
}

impl ViewerTools {
    pub fn snapshot(&self) -> Option<SessionPermissionSnapshot> {
        self.mirror.snapshot()
    }

    pub fn allowed(&self, permission: SessionPermission) -> bool {
        self.mirror.snapshot().is_some_and(|snapshot| snapshot.permissions().contains(permission))
    }

    pub fn receive(&mut self, message: Message, caps: &SessionCapabilities, peer: &PeerHandle) -> Result<Option<SessionToolEvent>> {
        let result = match message.kind {
            MessageKind::SessionPermissions if caps.supports(SessionCapability::SessionPermissions) => {
                let initial = self.mirror.snapshot().is_none();
                let removed = self.mirror.receive(&message, caps)?;
                let snapshot = self.mirror.snapshot().unwrap();
                if initial {
                    self.chat = SessionChat::new(snapshot.session_id, caps);
                    self.summary = SessionSystemSummaryQuery::new(snapshot.session_id, caps);
                    self.consent = RecordingConsent::new(snapshot.session_id, RecordingRole::Viewer, caps);
                }
                if removed.contains(SessionPermission::CHAT)
                    && let Some(chat) = &mut self.chat
                {
                    chat.reset_consent();
                    peer.send(&chat.set_consent(false)?)?;
                }
                if removed.contains(SessionPermission::SYSTEM_SUMMARY)
                    && let Some(summary) = &mut self.summary
                {
                    summary.cancel();
                }
                Some(SessionToolEvent::Permissions {
                    snapshot,
                    chat: self.chat.is_some(),
                    summary: self.summary.is_some(),
                    recording: self.consent.is_some(),
                    annotation: caps.supports(SessionCapability::Annotation),
                    pen: caps.supports(SessionCapability::PenInput),
                    touch: caps.supports(SessionCapability::TouchInput),
                    talk_to_host: caps.supports(SessionCapability::TalkToHost),
                    talk_to_viewer: caps.supports(SessionCapability::TalkToViewer),
                })
            }
            MessageKind::SessionChat => {
                let allowed = self.allowed(SessionPermission::CHAT);
                match &mut self.chat {
                    Some(chat) => chat
                        .receive(&message, Instant::now())?
                        .filter(|event| allowed || matches!(event, SessionChatEvent::PeerConsent(_)))
                        .map(SessionToolEvent::Chat),
                    None => None,
                }
            }
            MessageKind::SessionSystemSummaryResult => match &mut self.summary {
                Some(summary) => summary.receive(&message, Instant::now())?.map(SessionToolEvent::Summary),
                None => None,
            },
            _ => None,
        };
        Ok(result)
    }

    pub fn command(&mut self, command: SessionToolCommand, peer: &PeerHandle) -> Result<Option<SessionToolEvent>> {
        let now = Instant::now();
        let result = match command {
            SessionToolCommand::ChatConsent(allow) if !allow || self.allowed(SessionPermission::CHAT) => {
                if let Some(chat) = &mut self.chat {
                    peer.send(&chat.set_consent(allow)?)?;
                    Some(SessionToolEvent::LocalChatConsent(allow))
                } else {
                    None
                }
            }
            SessionToolCommand::ChatText(text) if self.allowed(SessionPermission::CHAT) => self.chat.as_mut().and_then(|chat| send_chat(chat, &text, peer)),
            SessionToolCommand::Summary if !self.allowed(SessionPermission::SYSTEM_SUMMARY) => {
                Some(SessionToolEvent::Summary(Err(SessionSummaryFailure::Denied)))
            }
            SessionToolCommand::Summary => {
                if let Some(query) = &mut self.summary
                    && let Some(message) = query.request(Uuid::new_v4(), now)?
                {
                    peer.send(&message)?;
                    Some(SessionToolEvent::Status("等待系统摘要…".into()))
                } else {
                    None
                }
            }
            _ => Some(SessionToolEvent::Status("当前会话未开放此工具".into())),
        };
        Ok(result)
    }

    pub fn deadline(&self) -> Option<Instant> {
        [self.summary.as_ref().and_then(SessionSystemSummaryQuery::deadline), self.consent.as_ref().and_then(RecordingConsent::deadline), self.awaiting_frame]
            .into_iter()
            .flatten()
            .min()
    }

    pub fn expire_summary(&mut self) -> Option<SessionToolEvent> {
        self.summary.as_mut()?.expire(Instant::now()).then_some(SessionToolEvent::SummaryTimedOut)
    }
}

const RECORDING_GRANT: SessionPermission = SessionPermission::VIEW.union(SessionPermission::RECORDING);

impl ViewerTools {
    pub fn start_recording(&mut self, path: Option<PathBuf>, remote_audio: bool, peer: &PeerHandle) -> Result<Option<RecordingStatus>> {
        if !self.allowed(RECORDING_GRANT) || self.consent.is_none() {
            return Ok(Some(RecordingStatus::Denied));
        }
        if self.writer.is_some() {
            return Ok(None);
        }
        let consent = self.consent.as_mut().unwrap();
        let Some(message) = consent.request(remote_audio, Instant::now())? else { return Ok(None) };
        peer.send(&message)?;
        self.destination = Some((path, remote_audio));
        Ok(Some(RecordingStatus::Waiting))
    }

    pub fn receive_recording(
        &mut self,
        message: &Message,
        peer: &PeerHandle,
        open: impl FnOnce(RecordingTrack) -> Result<RecordingWriter>,
    ) -> Result<Option<RecordingStatus>> {
        let Some(consent) = &mut self.consent else { return Ok(None) };
        match consent.receive(message, Instant::now())? {
            Some(RecordingConsentEvent::Decided(true)) => {
                let (path, remote_audio) = self.destination.take().expect("approval belongs to a pending destination");
                let Some(path) = path else { return Ok(Some(RecordingStatus::Approved)) };
                let ticket = consent.ticket().expect("approval supplies a ticket");
                match consent.write_sample(ticket, false, || open(RecordingTrack { path, remote_audio, ticket })) {
                    Some(Ok(writer)) => {
                        self.writer = Some(writer);
                        self.awaiting_frame = Some(Instant::now() + Duration::from_secs(15));
                        Ok(Some(RecordingStatus::Approved))
                    }
                    Some(Err(error)) => {
                        self.stop_recording(peer)?;
                        Ok(Some(RecordingStatus::Failed { files: Vec::new(), error: error.to_string() }))
                    }
                    None => Ok(None),
                }
            }
            Some(RecordingConsentEvent::Decided(false)) => {
                self.stop_recording(peer)?;
                Ok(Some(RecordingStatus::Denied))
            }
            Some(RecordingConsentEvent::Stopped) => {
                self.stop_recording(peer)?;
                Ok(Some(RecordingStatus::Stopped))
            }
            _ => Ok(None),
        }
    }

    pub fn stop_recording(&mut self, peer: &PeerHandle) -> Result<Option<RecordingStatus>> {
        let pending = self.destination.take().is_some();
        self.awaiting_frame = None;
        let message = self.consent.as_mut().map(RecordingConsent::stop).transpose()?.flatten();
        if let Some(writer) = &mut self.writer {
            writer.stop();
        }
        let active = pending || self.writer.is_some() || message.is_some();
        if let Some(message) = message {
            peer.send(&message)?;
        }
        Ok(active.then_some(RecordingStatus::Stopped))
    }

    pub fn audio_stopped(&mut self, peer: &PeerHandle) -> Result<Option<RecordingStatus>> {
        let pending_audio = self.destination.as_ref().is_some_and(|(_, audio)| *audio);
        let recording_audio = self.consent.as_ref().and_then(|consent| consent.write_sample(consent.ticket()?, true, || ())).is_some();
        if pending_audio || recording_audio {
            let error = "远端声音已停止，录制随之结束".to_string();
            let stopped = self.stop_recording(peer)?;
            if recording_audio {
                self.stopped_with_error = Some(error);
                Ok(stopped)
            } else {
                Ok(Some(RecordingStatus::Failed { files: Vec::new(), error }))
            }
        } else {
            Ok(None)
        }
    }

    pub fn cancel_on_policy(&mut self, peer: &PeerHandle) -> Result<Option<RecordingStatus>> {
        if self.allowed(RECORDING_GRANT) { Ok(None) } else { self.stop_recording(peer) }
    }

    pub fn expire_recording(&mut self, peer: &PeerHandle) -> Result<Option<RecordingStatus>> {
        let now = Instant::now();
        if let Some(consent) = &mut self.consent
            && let Some(message) = consent.expire(now)?
        {
            peer.send(&message)?;
            self.destination = None;
            return Ok(Some(RecordingStatus::Failed { files: Vec::new(), error: "录制请求已超时".into() }));
        }
        if self.awaiting_frame.is_some_and(|deadline| now >= deadline) {
            self.stopped_with_error = Some("没有收到可录制的关键帧".into());
            return self.stop_recording(peer);
        }
        Ok(None)
    }

    pub fn platform_video_sample<T>(&self, write: impl FnOnce() -> T) -> Option<T> {
        if self.writer.is_some() {
            return None;
        }
        let consent = self.consent.as_ref()?;
        consent.write_sample(consent.ticket()?, false, write)
    }

    pub fn sample(&mut self, remote_audio: bool, make_sample: impl FnOnce() -> RecordingSample, peer: &PeerHandle) -> Result<Option<RecordingStatus>> {
        let Some((consent, writer)) = self.consent.as_ref().zip(self.writer.as_ref()) else { return Ok(None) };
        let Some(ticket) = consent.ticket() else { return Ok(None) };
        if let Some(Err(error)) = consent.write_sample(ticket, remote_audio, || writer.submit(make_sample())) {
            self.stopped_with_error = Some(error.to_string());
            return self.stop_recording(peer);
        }
        Ok(None)
    }

    pub async fn next_recording_notice(writer: &mut Option<RecordingWriter>) -> RecordingStatus {
        match writer {
            Some(writer) => {
                writer.notices.recv().await.unwrap_or_else(|| RecordingStatus::Failed { files: Vec::new(), error: "录制线程意外结束".into() })
            }
            None => std::future::pending().await,
        }
    }

    pub fn recording_notice(&mut self, notice: RecordingStatus, peer: &PeerHandle) -> Result<Option<RecordingStatus>> {
        match notice {
            RecordingStatus::Writing { .. } => {
                if self.consent.as_ref().and_then(RecordingConsent::ticket).is_none() {
                    return Ok(None);
                }
                self.awaiting_frame = None;
            }
            RecordingStatus::Saved { .. } | RecordingStatus::Failed { .. } => {
                self.stop_recording(peer)?;
                self.writer = None;
                if let Some(error) = self.stopped_with_error.take() {
                    return match notice {
                        RecordingStatus::Saved { files, .. } => Ok(Some(RecordingStatus::Failed { files, error })),
                        RecordingStatus::Failed { files, error: detail } => Ok(Some(RecordingStatus::Failed { files, error: format!("{error} · {detail}") })),
                        _ => unreachable!(),
                    };
                }
            }
            _ => {}
        }
        Ok(Some(notice))
    }
}

fn send_chat(chat: &mut SessionChat, text: &str, peer: &PeerHandle) -> Option<SessionToolEvent> {
    match chat.send(text, Instant::now()) {
        Ok(Some(message)) => Some(match peer.send(&message) {
            Ok(()) => SessionToolEvent::ChatSent(text.into()),
            Err(error) => SessionToolEvent::Status(error.to_string()),
        }),
        Ok(None) => Some(SessionToolEvent::Status("请等待双方开启聊天，或稍后再发".into())),
        Err(error) => Some(SessionToolEvent::Status(error.to_string())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{self, FrameSink, HostCommand, HostEvent, HostOptions, HostPlatform};
    use crate::input::InjectOp;
    use crate::keymap::MacModifierMapping;
    use crate::messages::{DesktopActionRequest, DesktopActionResult, DesktopPowerOutcome, RemoteDesktopAction, StreamSettings, VideoStreamState};
    use crate::peer::{self, PeerConfig, PeerEvent};
    use std::time::Duration;
    use tokio::sync::mpsc;

    struct Host {
        power_submissions: usize,
        collections: usize,
        sink: Option<FrameSink>,
    }

    impl HostPlatform for Host {
        fn session_capabilities(&self) -> &[SessionCapability] {
            &[SessionCapability::SessionPermissions, SessionCapability::SystemSummary, SessionCapability::PowerActionOutcome]
        }

        fn session_tool_binding(&self) -> Option<(String, String)> {
            Some(("synthetic-viewer".into(), "synthetic-host".into()))
        }

        fn display_size(&mut self) -> Result<(u32, u32)> {
            Ok((640, 360))
        }

        async fn configure(&mut self, settings: StreamSettings, sink: FrameSink) -> Result<VideoStreamState> {
            self.sink = Some(sink);
            Ok(VideoStreamState { canvas_generation: None, canvas_binding: None, width: 640, height: 360, settings })
        }

        async fn request_key_frame(&mut self) -> Result<()> {
            Ok(())
        }

        async fn set_paused(&mut self, _: bool) -> Result<()> {
            Ok(())
        }

        fn inject(&mut self, _: &[InjectOp]) -> bool {
            true
        }

        fn clipboard_text(&mut self) -> Option<String> {
            None
        }

        fn set_clipboard_text(&mut self, _: &str) -> Result<()> {
            Ok(())
        }

        fn stop(&mut self) {}

        fn supports_desktop_actions(&self) -> bool {
            true
        }

        fn supports_system_action(&self, _: RemoteDesktopAction) -> bool {
            true
        }

        fn desktop_action(&mut self, _: RemoteDesktopAction) -> Result<()> {
            self.power_submissions += 1;
            Ok(())
        }

        fn system_summary(&mut self) -> SessionSummaryOutcome {
            self.collections += 1;
            Ok(crate::session_system_summary::SessionSystemSummary { logical_processors: Some(4), ..Default::default() })
        }
    }

    async fn next(input: &mut mpsc::Receiver<PeerEvent>, kind: MessageKind) -> Message {
        loop {
            match input.recv().await.unwrap() {
                PeerEvent::Message(message) if message.kind == kind => return message,
                PeerEvent::Closed(reason) => panic!("session ended early: {reason}"),
                _ => {}
            }
        }
    }

    #[tokio::test]
    async fn a_view_only_connection_can_request_summary_only_after_local_grant_and_cannot_submit_power() {
        let (left, right) = tokio::io::duplex(8192);
        let (host_peer, incoming) = peer::spawn(left, PeerConfig::default());
        let (viewer, mut replies) = peer::spawn(right, PeerConfig::default());
        let (commands, host_commands) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let mut host = Host { power_submissions: 0, collections: 0, sink: None };
        let settings = StreamSettings::new(1920, 30, 8);
        let options = HostOptions {
            name: "synthetic".into(),
            device_id: None,
            allow_control: false,
            clipboard: false,
            preferred: settings,
            limit: settings,
            modifiers: MacModifierMapping::Standard,
            preferred_display: None,
        };
        let exchange = async {
            next(&mut replies, MessageKind::Hello).await;
            let mut caps = SessionCapabilities::viewer(
                true,
                &[SessionCapability::SessionPermissions, SessionCapability::SystemSummary, SessionCapability::PowerActionOutcome],
            );
            viewer.send(&caps.initial_offer().unwrap()).unwrap();
            caps.receive(&next(&mut replies, MessageKind::CapabilityOffer).await.payload).unwrap();
            let mut mirror = SessionPermissionMirror::default();
            mirror.receive(&next(&mut replies, MessageKind::SessionPermissions).await, &caps).unwrap();
            let session = mirror.snapshot().unwrap();
            assert!(!session.permissions().contains(SessionPermission::POWER));

            let mut summary = SessionSystemSummaryQuery::new(session.session_id, &caps).unwrap();
            let query = |summary: &mut SessionSystemSummaryQuery| {
                viewer.send(&summary.request(Uuid::new_v4(), Instant::now()).unwrap().unwrap()).unwrap();
            };
            query(&mut summary);
            let refused = summary.receive(&next(&mut replies, MessageKind::SessionSystemSummaryResult).await, Instant::now()).unwrap();
            assert_eq!(refused, Some(Err(SessionSummaryFailure::Denied)));

            // Wait for the stream so the final action gate, rather than media startup, decides.
            while !matches!(events.recv().await.unwrap(), HostEvent::Streaming(_)) {}
            let power = DesktopActionRequest { id: Uuid::new_v4(), action: RemoteDesktopAction::RestartSystem };
            viewer.send(&Message::json(MessageKind::DesktopActionRequest, &power).unwrap()).unwrap();
            let result: DesktopActionResult = next(&mut replies, MessageKind::DesktopActionResult).await.read_json().unwrap();
            assert_eq!(result.negotiated_power_outcome(&power, &caps), Some(DesktopPowerOutcome::Denied));

            commands.send(HostCommand::Tool(session.session_id, HostToolCommand::AllowSummary(true))).unwrap();
            mirror.receive(&next(&mut replies, MessageKind::SessionPermissions).await, &caps).unwrap();
            query(&mut summary);
            let granted = summary.receive(&next(&mut replies, MessageKind::SessionSystemSummaryResult).await, Instant::now()).unwrap();
            assert_eq!(granted.unwrap().unwrap().logical_processors, Some(4));
            commands.send(HostCommand::Tool(session.session_id, HostToolCommand::AllowSummary(false))).unwrap();
            mirror.receive(&next(&mut replies, MessageKind::SessionPermissions).await, &caps).unwrap();
            query(&mut summary);
            let withdrawn = summary.receive(&next(&mut replies, MessageKind::SessionSystemSummaryResult).await, Instant::now()).unwrap();
            assert_eq!(withdrawn, Some(Err(SessionSummaryFailure::Denied)));
            commands.send(HostCommand::End).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(3), async {
            tokio::join!(
                host::run(host_peer, incoming, &mut host, options, host_commands, |event| {
                    let _ = notices.send(event);
                }),
                exchange
            )
        })
        .await
        .unwrap();
        assert_eq!(host.power_submissions, 0);
        assert_eq!(host.collections, 1);
    }
}

#[cfg(test)]
mod recording_tests {
    use super::*;
    use crate::messages::{StreamSettings, VideoCodec, VideoStreamState};
    use crate::peer::{self, PeerConfig, PeerEvent};
    use crate::recording_consent::RecordingConsentEvent::Requested;
    use crate::video::VideoPacket;

    async fn request(incoming: &mut tokio::sync::mpsc::Receiver<PeerEvent>, host: &mut RecordingConsent) -> RecordingTicket {
        let message = loop {
            match incoming.recv().await {
                Some(PeerEvent::Message(message)) if message.kind == MessageKind::RecordingRequest => break message,
                Some(PeerEvent::Closed(_)) | None => panic!("missing recording request"),
                _ => {}
            }
        };
        let Some(Requested { ticket, .. }) = host.receive(&message, Instant::now()).unwrap() else { panic!("wrong recording request") };
        ticket
    }

    #[tokio::test]
    async fn a_denied_recording_does_not_open_storage_and_withdrawal_discards_queued_samples() {
        let (left, right) = tokio::io::duplex(8192);
        let (_host_peer, mut incoming) = peer::spawn(left, PeerConfig::default());
        let (viewer_peer, _incoming) = peer::spawn(right, PeerConfig::default());
        let mut host_caps = SessionCapabilities::host(true, INTERACTIVE_CAPABILITIES);
        let mut viewer_caps = SessionCapabilities::viewer(true, INTERACTIVE_CAPABILITIES);
        let reply = host_caps.receive(&viewer_caps.initial_offer().unwrap().payload).unwrap().unwrap();
        viewer_caps.receive(&reply.payload).unwrap();

        let mut host_policy = HostTools::new("fixture-actor".into(), "fixture-target".into(), true, false);
        host_policy.negotiated(&host_caps);
        let snapshot = host_policy.snapshot();
        let mut host = RecordingConsent::new(snapshot.session_id, RecordingRole::Host, &host_caps).unwrap();
        let mut viewer = ViewerTools::default();
        viewer.receive(snapshot.message(&host_caps).unwrap().unwrap(), &viewer_caps, &viewer_peer).unwrap();
        let path = PathBuf::from("unused-synthetic-path.mp4");

        viewer.start_recording(Some(path.clone()), false, &viewer_peer).unwrap();
        viewer.sample(false, || panic!("pending recording constructed a sample"), &viewer_peer).unwrap();
        let denied = request(&mut incoming, &mut host).await;
        let response = host.decide(denied, false, Instant::now()).unwrap().unwrap();
        assert!(matches!(
            viewer.receive_recording(&response, &viewer_peer, |_| panic!("denied recording opened storage")).unwrap(),
            Some(RecordingStatus::Denied)
        ));

        viewer.start_recording(Some(path), false, &viewer_peer).unwrap();
        let approved = request(&mut incoming, &mut host).await;
        let response = host.decide(approved, true, Instant::now()).unwrap().unwrap();
        let mut worker = None;
        viewer
            .receive_recording(&response, &viewer_peer, |track| {
                let (writer, target) = RecordingWriter::channel(track.ticket);
                worker = Some(target);
                Ok(writer)
            })
            .unwrap();
        viewer
            .sample(
                false,
                || RecordingSample::Video {
                    time: Instant::now(),
                    format: VideoStreamState {
                        canvas_generation: None,
                        canvas_binding: None,
                        settings: StreamSettings::new(1280, 30, 3),
                        width: 640,
                        height: 360,
                    },
                    packet: VideoPacket { sequence: 1, codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![] },
                    opening: true,
                },
                &viewer_peer,
            )
            .unwrap();

        host_policy.allow_recording(false);
        host_policy.update(true, false);
        viewer.receive(host_policy.snapshot().message(&host_caps).unwrap().unwrap(), &viewer_caps, &viewer_peer).unwrap();
        assert_eq!(viewer.cancel_on_policy(&viewer_peer).unwrap(), Some(RecordingStatus::Stopped));
        viewer.sample(false, || panic!("revoked recording constructed another sample"), &viewer_peer).unwrap();
        let mut worker = worker.unwrap();
        assert!(std::thread::spawn(move || worker.next().is_none()).join().unwrap());
    }
}
