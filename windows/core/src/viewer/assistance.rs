//! Temporary assistance has a smaller protocol than a saved desktop.
//! Never use the ordinary viewer's clipboard, file, device identity,
//! microphone, power or input fallback when a capability is absent.
use super::*;
use crate::session_permissions::SessionPermissionMirror;
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy)]
pub struct Scope {
    pub session: Uuid,
    pub allow_control: bool,
}
pub trait Platform: ViewerPlatform {
    /// Decode as JPEG only. Recheck the dimensions before publishing.
    fn camera(&mut self, jpeg: &[u8], dimensions: (u16, u16)) -> Result<()>;
    fn assistance_state(&mut self, viewing: bool, control: bool, camera: bool);
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum CameraAction {
    Started,
    Ready,
    Stopped,
    Failed,
}
#[derive(Serialize, Deserialize)]
struct CameraControl {
    action: CameraAction,
    id: Uuid,
}

fn invalid() -> DeskError {
    DeskError::invalid("临时协助授权或会话数据无效")
}

/// Bound the decoded image before giving any compressed data to a native
/// decoder. Only 8-bit baseline/extended/progressive, one or three channels.
fn jpeg_size(data: &[u8]) -> Option<(u16, u16)> {
    if data.len() > 96 * 1024 || !data.starts_with(&[0xff, 0xd8]) || !data.ends_with(&[0xff, 0xd9]) {
        return None;
    }
    let mut cursor = 2;
    let mut size = None;
    while cursor < data.len() {
        if *data.get(cursor)? != 0xff {
            return None;
        }
        while *data.get(cursor)? == 0xff {
            cursor += 1;
        }
        let marker = *data.get(cursor)?;
        cursor += 1;
        let length = u16::from_be_bytes(data.get(cursor..cursor + 2)?.try_into().ok()?) as usize;
        if length < 2 {
            return None;
        }
        let segment = data.get(cursor + 2..cursor + length)?;
        match marker {
            0xc0..=0xc2 => {
                if size.is_some() || segment.len() < 6 || segment[0] != 8 || !matches!(segment[5], 1 | 3) || segment.len() != 6 + 3 * usize::from(segment[5]) {
                    return None;
                }
                let w = u16::from_be_bytes([segment[3], segment[4]]);
                let h = u16::from_be_bytes([segment[1], segment[2]]);
                if !(1..=640).contains(&w) || !(1..=640).contains(&h) {
                    return None;
                }
                size = Some((w, h));
            }
            0xda => return size,
            0xc4 | 0xdb | 0xdd | 0xe0..=0xef | 0xfe => {}
            _ => return None,
        }
        cursor += length;
    }
    None
}

struct Link {
    scope: Scope,
    hello: Option<Hello>,
    capabilities: SessionCapabilities,
    permissions: SessionPermissionMirror,
    camera: bool,
    source: Option<Uuid>,
    control: bool,
    viewing: bool,
    deadline: Option<Instant>,
    meter: Option<link::Meter>,
}
impl Link {
    fn new(scope: Scope) -> Self {
        Self {
            scope,
            hello: None,
            capabilities: SessionCapabilities::viewer(false, &[]),
            permissions: Default::default(),
            camera: false,
            source: None,
            control: false,
            viewing: false,
            meter: None,
            deadline: Some(Instant::now() + Duration::from_secs(12)),
        }
    }
    fn can_view(&self) -> bool {
        self.permissions.snapshot().is_some_and(|s| s.session_id == self.scope.session && s.permissions().contains(SessionPermission::VIEW))
    }
    fn connected(&self, hello: &Hello) -> ViewerEvent {
        ViewerEvent::Connected {
            application_only: false,
            name: device_display_name(&hello.name),
            device_id: None,
            can_control: self.control,
            stream: VideoStreamState { canvas_generation: None, canvas_binding: None, settings: hello.settings, width: hello.width, height: hello.height },
            live_settings: false,
            session_pause: false,
            input_actions: false,
            application_input_actions: false,
            relative_mouse: false,
            trackpad_gestures: false,
            clipboard_sync: false,
            remote_audio: false,
            type_text: false,
            session_effects: false,
            session_lock: false,
            display_dimming: false,
            built_in_display_dimmable: false,
            session_unlock: false,
            screen_locked: false,
            desktop_actions: false,
            show_desktop: false,
            lock_screen_action: false,
            restart_system: false,
            shut_down_system: false,
            host_platform: hello.host_platform.clone(),
            display_windows: false,
        }
    }
    fn update(&mut self, platform: &mut impl Platform) {
        platform.assistance_state(self.viewing, self.control, self.camera);
    }
    fn message(&mut self, msg: Message, peer: &PeerHandle, platform: &mut impl Platform, attempt: &Attempt) -> Result<()> {
        if let Some(meter) = &mut self.meter {
            meter.receive(msg.payload.len());
        }
        let Some(hello) = self.hello.as_ref() else {
            let hello = initial_hello(&msg)?;
            if self.scope.session.is_nil() || hello.application_only_v1 == Some(true) {
                return Err(invalid());
            }
            self.capabilities = SessionCapabilities::viewer(
                hello.capability_negotiation_v1 == Some(true),
                &[SessionCapability::SessionPermissions, SessionCapability::LocalCamera],
            );
            peer.send(&self.capabilities.initial_offer().ok_or_else(invalid)?)?;
            self.hello = Some(hello);
            return Ok(());
        };
        match msg.kind {
            MessageKind::Hello => return Err(invalid()),
            MessageKind::CapabilityOffer => {
                self.capabilities.receive(&msg.payload)?;
                if !self.capabilities.supports(SessionCapability::SessionPermissions) {
                    return Err(invalid());
                }
                self.camera = self.capabilities.supports(SessionCapability::LocalCamera);
            }
            MessageKind::SessionPermissions => {
                let first = self.permissions.snapshot().is_none();
                self.permissions.receive(&msg, &self.capabilities)?;
                if !self.can_view() {
                    return Err(invalid());
                }
                let permissions = self.permissions.snapshot().ok_or_else(invalid)?.permissions();
                let allowed = self.scope.allow_control && !self.camera && permissions.contains(SessionPermission::INPUT);
                if !allowed && self.control {
                    peer.send(&Message::empty(MessageKind::ReleaseInput))?;
                }
                self.control = allowed;
                if first {
                    let _ = attempt.progress.hello.set(std::time::Instant::now());
                    attempt.report.assistance_connected((!self.camera).then_some(hello));
                    platform.event(self.connected(hello));
                    if self.camera {
                        self.watchdog();
                    } else {
                        self.deadline = None;
                    }
                } else {
                    platform.event(ViewerEvent::Control(self.control));
                }
                self.update(platform);
            }
            MessageKind::Video if !self.camera && self.can_view() => {
                let packet = VideoPacket::decode(&msg.payload)?;
                if packet.codec != VideoCodec::H264 {
                    return Err(invalid());
                }
                if let Some(meter) = &mut self.meter {
                    meter.video(&packet, true);
                }
                platform.video(packet)?;
            }
            MessageKind::CameraControl if self.camera && self.can_view() => {
                if msg.payload.len() > 256 {
                    return Err(invalid());
                }
                let control: CameraControl = msg.read_json()?;
                if control.id.is_nil() {
                    return Err(invalid());
                }
                match control.action {
                    CameraAction::Started => {
                        self.source = Some(control.id);
                        self.ready(peer, control.id)?;
                    }
                    CameraAction::Failed | CameraAction::Stopped if self.source == Some(control.id) => {
                        return Err(DeskError::Network("现场摄像头共享已停止".into()));
                    }
                    _ => {}
                }
            }
            MessageKind::CameraJpeg if self.camera && self.can_view() => {
                let Some(id) = self.source.filter(|id| msg.payload.starts_with(id.as_bytes())) else { return Ok(()) };
                let jpeg = &msg.payload[16..];
                let size = jpeg_size(jpeg).ok_or_else(invalid)?;
                platform.camera(jpeg, size)?;
                if let Some(meter) = &mut self.meter {
                    meter.camera(jpeg.len());
                }
                self.frame(platform, attempt);
                self.ready(peer, id)?;
            }
            MessageKind::SessionTermination => {
                let end: SessionTermination = msg.read_json()?;
                if end.operation == TerminationOperation::Ended {
                    return Err(DeskError::Network(HOST_ENDED_REASON.into()));
                }
            }
            _ => {}
        }
        Ok(())
    }
    fn frame(&mut self, platform: &mut impl Platform, attempt: &Attempt) {
        if !self.viewing && self.can_view() {
            self.viewing = true;
            self.update(platform);
            attempt.report.first_frame();
        }
    }
    fn watchdog(&mut self) {
        self.deadline = Some(Instant::now() + Duration::from_secs(5));
    }
    fn ready(&mut self, peer: &PeerHandle, id: Uuid) -> Result<()> {
        self.watchdog();
        peer.send(&Message::json(MessageKind::CameraControl, &CameraControl { action: CameraAction::Ready, id })?)
    }
    fn input(&self, peer: &PeerHandle, input: RemoteInput) -> Result<()> {
        if self.control
            && self.can_view()
            && self.viewing
            && input.kind.action().is_none()
            && !input.kind.is_gesture()
            && input.relative_mouse != Some(true)
            && input.validate().is_ok()
        {
            peer.send(&Message::json(MessageKind::Input, &input)?)?;
        }
        Ok(())
    }
}

pub async fn run(
    scope: Scope,
    mut attempt: Attempt,
    peer: PeerHandle,
    mut incoming: mpsc::Receiver<PeerEvent>,
    platform: &mut impl Platform,
    mut receipts: mpsc::UnboundedReceiver<DecodeReceipt>,
) -> ViewerEnd {
    let mut link = Link::new(scope);
    link.meter = platform.collects_link_metrics().then(|| link::Meter::new(Instant::now()));
    let mut end = loop {
        let deadline = link.deadline;
        let sample = link.meter.as_ref().map(link::Meter::deadline);
        let result = tokio::select! {
            _ = tokio::time::sleep_until(sample.unwrap_or_else(Instant::now)), if sample.is_some() => {
                if let Some(meter) = &mut link.meter {
                    platform.link_metrics(meter.sample(Instant::now(), None, None, (0, 0)));
                }
                Ok(())
            }
            _=async{if let Some(until)=deadline{tokio::time::sleep_until(until).await}else{std::future::pending::<()>().await}}=>Err(DeskError::Network("临时协助画面超时".into())),
            command=attempt.commands.recv()=>match command{
                Some(ViewerCommand::Input(input))=>link.input(&peer,input),
                Some(ViewerCommand::FlushPointer(input))=>link.input(&peer,*input),
                Some(ViewerCommand::ReleaseInput) if link.control=>peer.send(&Message::empty(MessageKind::ReleaseInput)),
                Some(ViewerCommand::Disconnect)|None=>break ViewerEnd::stopped("已断开连接"),
                Some(ViewerCommand::DecoderFailed(_))=>Err(DeskError::platform("无法解码临时协助画面")),
                _=>Ok(()),
            },
            receipt=receipts.recv()=>match receipt{
                Some(DecodeReceipt::Legacy(sequence)) if !link.camera && link.can_view()=>{
                    link.frame(platform,&attempt);
                    peer.send(&Message::new(MessageKind::Acknowledgement,sequence.to_be_bytes().to_vec()))
                }
                _=>Err(invalid()),
            },
            event=incoming.recv()=>match event{
                Some(PeerEvent::Message(message))=>link.message(message,&peer,platform,&attempt),
                Some(PeerEvent::RoundTrip(ms))=>{attempt.report.round_trip(ms);platform.event(ViewerEvent::RoundTrip(ms));Ok(())}
                Some(PeerEvent::Closed(e))=>Err(e),
                _=>Err(invalid()),
            },
        };
        if let Err(error) = result {
            break ViewerEnd::from(error);
        }
    };
    if link.control {
        let _ = peer.send(&Message::empty(MessageKind::ReleaseInput));
    }
    platform.assistance_state(false, false, false);
    platform.host_ended();
    end.retryable = false;
    end.host_ended = !end.local_stop;
    peer.close();
    end
}

#[cfg(test)]
mod tests;
