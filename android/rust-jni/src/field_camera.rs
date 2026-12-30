use crate::account_bridge::{self, Kernel, account_error};
use crate::assistance::{Desktop, Owner, Status, expiry, lease_expired, request, status};
use crate::collaboration_bridge::{Voice, encode_mono, sample_slot};
use crate::jni_ffi::{
    JNIEnv, jboolean, jbyteArray, jclass, jlong, jstring, make_jstring, read_jbyte_array,
    read_jstring,
};
use crate::jni_ffi::{jfloatArray, make_jfloat_array};
use crate::{INTERLEAVED_SAMPLES, NEXT_HANDLE, RUNTIME};
use quietdesk_core::audio::{AudioEncoder, AudioPacket};
use quietdesk_core::capabilities::{SessionCapabilities, SessionCapability::*};
use quietdesk_core::collaboration::{Access, Effect, Packet, Receiver, TalkAction, TalkControl};
use quietdesk_core::connection_report::{
    ConnectionReport, Control as ReportControl, Entry, Reason, Role,
};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::peer::{self, PeerEvent, PeerHandle};
use quietdesk_core::session_permissions::SessionPermission as Grant;
use quietdesk_core::temporary_assistance::{AssistHostRoute, AssistScope};
use quietdesk_core::wire::{Message, MessageKind, VERSION};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{HashMap, VecDeque};
use std::num::NonZeroU32;
use std::sync::{
    Arc, LazyLock, Mutex,
    atomic::{AtomicBool, Ordering},
};
use std::time::{Duration, Instant};
use tokio::sync::{Notify, OwnedSemaphorePermit, Semaphore, mpsc, watch};
use uuid::Uuid;

const MAX_JPEG: usize = 96 * 1024;
static SESSIONS: LazyLock<Mutex<HashMap<u64, Arc<Session>>>> = LazyLock::new(Default::default);

type HostStatus = Status<AssistHostRoute>;

enum Command {
    Decision { allow: bool, technician: String },
    Reset { frozen: bool },
    Frame(Vec<u8>),
}

struct Session {
    report: ConnectionReport,
    stop: watch::Sender<bool>,
    command: mpsc::Sender<Command>,
    events: Mutex<VecDeque<Value>>,
    voice: Mutex<FieldVoice>,
    voice_changed: Notify,
    voice_slot: Arc<Semaphore>,
}

impl Session {
    fn publish(&self, event: Value) {
        self.events.lock().unwrap().push_back(event);
    }
}

const TALK_GRANTS: Grant = Grant::TALK_TO_HOST.union(Grant::TALK_TO_VIEWER);

#[derive(Default)]
struct FieldVoice {
    audio: Voice,
    wanted: bool,
    revoke_pending: bool,
    revision: Option<u64>,
    sample: Option<(AudioPacket, Instant, OwnedSemaphorePermit)>,
}

impl FieldVoice {
    fn stop_capture(&mut self) {
        self.audio.stop_capture();
        self.sample = None;
    }

    fn configure_revision(&mut self, revision: Option<u64>) {
        if self.revision != revision {
            self.stop_capture();
            self.audio.apply(Effect::StopTalk);
            self.revision = revision;
        }
    }
}

fn send_talk_control(
    peer: &PeerHandle,
    revision: u64,
    epoch: u32,
    action: TalkAction,
) -> Result<()> {
    peer.send(
        &Packet::TalkControl(TalkControl {
            revision,
            epoch,
            action,
        })
        .message()?,
    )
}

struct Guest {
    kernel: Arc<Kernel>,
    owner: Owner,
    handle: u64,
}

impl Guest {
    async fn call(&self, body: Value) -> Result<HostStatus> {
        status(
            request(
                &self.kernel,
                self.owner,
                "assist.guest.request",
                json!({"handle": self.handle, "request": body}),
            )
            .await
            .map_err(account_error)?,
        )
    }

    async fn action(&self, action: &str, invite: &str) -> Result<HostStatus> {
        let reply = self
            .call(json!({"action": action, "invite": invite}))
            .await?;
        if reply.invite != invite {
            return Err(DeskError::invalid("协助邀请不匹配"));
        }
        Ok(reply)
    }
}

impl Drop for Guest {
    fn drop(&mut self) {
        // Cleanup also runs if the account owner changed or the request was cancelled.
        let kernel = self.kernel.clone();
        let handle = self.handle;
        RUNTIME.spawn_blocking(move || {
            use quietdesk_core::account::AccountBridge;
            let _ = kernel.request("assist.guest.close", json!({"handle": handle}));
        });
    }
}

fn start(code: Option<String>) -> u64 {
    let Ok(kernel) = account_bridge::active() else {
        return 0;
    };
    let mut states = kernel.states();
    let Some(owner) = states.borrow().owner() else {
        return 0;
    };
    if !states.borrow().temporary_assist() {
        return 0;
    }
    let (stop, mut stopped) = watch::channel(false);
    let (command, mut commands) = mpsc::channel(8);
    let report = kernel.begin_report(Role::Host, Entry::Assist);
    let session = Arc::new(Session {
        report: report.select(ReportControl::Relay),
        stop,
        command,
        events: Default::default(),
        voice: Default::default(),
        voice_changed: Notify::new(),
        voice_slot: sample_slot(),
    });
    let id = NEXT_HANDLE.fetch_add(1, Ordering::Relaxed);
    SESSIONS.lock().unwrap().insert(id, session.clone());
    RUNTIME.spawn(async move {
        let result = async {
            let opened = request(&kernel, owner, "assist.guest.open", json!({})).await.map_err(account_error)?;
            let handle = opened["handle"].as_u64().ok_or_else(|| DeskError::invalid("无法开启临时协助"))?;
            let guest = Guest { kernel, owner, handle };
            if *stopped.borrow() { return Ok(()); }
            let body = match code {
                Some(code) => json!({"action": "claim", "code": code}),
                None => request(&guest.kernel, owner, "assist.invitation.new", json!({})).await.map_err(account_error)?,
            };
            if *stopped.borrow() { return Ok(()); }
            let initial = guest.call(body.clone()).await?;
            let invite = initial.invite.clone();
            let result = tokio::select! {
                biased;
                _ = stopped.wait_for(|value| *value) => Ok(()),
                _ = states.wait_for(|state| state.owner() != Some(owner)) => Err(DeskError::invalid("账号已更改")),
                result = confirm(&session, &guest, initial, body["code"].as_str(), &mut commands) => result,
            };
            tokio::spawn(async move {
                let _ = guest.action("close", &invite).await;
            });
            result
        }.await;
        report.finish(result.as_ref().err().map_or(Reason::Local, Reason::error)).await;
        session.voice.lock().unwrap().configure_revision(None);
        let mut events = session.events.lock().unwrap();
        events.clear();
        events.push_back(json!({"event":"ended","message": ending(&result)}));
    });
    id
}

fn ending(result: &Result<()>) -> String {
    match result {
        Ok(()) => "摄像协助已结束".into(),
        Err(error) => error.to_string(),
    }
}

async fn confirm(
    session: &Session,
    guest: &Guest,
    mut latest: HostStatus,
    code: Option<&str>,
    commands: &mut mpsc::Receiver<Command>,
) -> Result<()> {
    let invite = latest.invite.clone();
    let mut next_event = Value::Null;
    loop {
        let technician = latest.technician.as_deref().unwrap_or("");
        let event = match latest.state.as_str() {
            "waiting" => json!({"event":"waiting","code":code}),
            "confirmation" if !technician.trim().is_empty() => {
                json!({"event":"confirm","technician":technician})
            }
            "confirmation" => return Err(DeskError::invalid("无法核对技术员身份")),
            _ => return Err(latest.ended()),
        };
        if next_event != event {
            session.publish(event.clone());
            next_event = event;
        }
        let next = tokio::select! {
            _ = tokio::time::sleep(latest.interval()) => guest.action("status", &invite).await?,
            cmd = commands.recv(), if latest.state == "confirmation" => {
                let Some(Command::Decision { allow, technician: shown }) = cmd else { return Ok(()) };
                if shown != technician {
                    return Err(DeskError::invalid("技术员已更换，请重新发起邀请"));
                }
                let decision = if allow { "view" } else { "deny" };
                let reply = guest.call(json!({"action":"decide","invite":invite,"decision":decision})).await?;
                if !allow { return Err(DeskError::invalid("已拒绝摄像协助")); }
                if reply.invite != invite || reply.state != "approved" { return Err(reply.ended()); }
                session.publish(json!({"event":"connecting"}));
                let sent = Instant::now();
                let handoff = guest.action("handoff", &invite).await?;
                if handoff.state != "approved" { return Err(handoff.ended()); }
                return live(session, guest, handoff, sent, commands).await;
            }
        };
        latest = next;
    }
}

async fn live(
    session: &Session,
    guest: &Guest,
    mut latest: HostStatus,
    sent: Instant,
    commands: &mut mpsc::Receiver<Command>,
) -> Result<()> {
    let initial_deadline = latest.deadline(sent)?;
    let route = latest
        .handoff
        .take()
        .ok_or_else(|| DeskError::invalid("临时协助未提供连接凭据"))?;
    let scope = AssistScope::new(
        route.session,
        latest.invite.clone(),
        false,
        initial_deadline,
    );
    let (lease_tx, lease) = watch::channel(initial_deadline);
    let (admitted, authenticated) = watch::channel(false);
    let renew = async {
        loop {
            tokio::time::sleep(latest.interval()).await;
            let sent = Instant::now();
            let action = if *authenticated.borrow() && latest.state != "connected" {
                "connected"
            } else {
                "status"
            };
            let next = guest.action(action, &latest.invite).await?;
            if !next.live() {
                return Err(next.ended());
            }
            let deadline = next.deadline(sent)?;
            if !scope.gate.renew(deadline) {
                return Err(lease_expired());
            }
            let previous = *lease_tx.borrow();
            lease_tx.send_replace(deadline.max(previous));
            latest = next;
        }
    };
    let camera = async {
        let relay = route.register().await?;
        let stream = tokio::time::timeout(Duration::from_secs(12), relay.accept())
            .await
            .map_err(|_| DeskError::invalid("等待技术员连接超时"))??;
        serve(stream, &scope, session, commands, admitted).await
    };
    let result = tokio::select! {
        biased;
        result = expiry(lease) => result,
        result = renew => result,
        result = camera => result,
    };
    scope.gate.end();
    result
}

#[derive(Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Action {
    Started,
    Ready,
    Stopped,
    Failed,
}

#[derive(Serialize, Deserialize)]
struct Control {
    action: Action,
    id: Uuid,
}

fn control(peer: &PeerHandle, action: Action, id: Uuid) -> Result<()> {
    peer.send(&Message::json(
        MessageKind::CameraControl,
        &Control { action, id },
    )?)
}

async fn serve<S>(
    stream: S,
    scope: &AssistScope,
    session: &Session,
    commands: &mut mpsc::Receiver<Command>,
    admitted: watch::Sender<bool>,
) -> Result<()>
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let (peer, mut incoming) = peer::spawn(stream, Default::default());
    let connection = Desktop(peer);
    let peer = &connection.0;
    peer.send(&Message::json(
        MessageKind::Hello,
        &json!({
            "version":VERSION,"name":"QuietDesk Android","hostPlatform":"android","width":640,
            "height":480,"settings":quietdesk_core::messages::StreamSettings::new(640, 5, 1),
            "canControl":false,"capabilityNegotiationV1":true
        }),
    )?)?;
    let mut capabilities = SessionCapabilities::host(
        true,
        &[
            SessionPermissions,
            LocalCamera,
            Annotation,
            TalkToHost,
            TalkToViewer,
        ],
    );
    let offer = tokio::time::timeout(Duration::from_secs(4), incoming.recv())
        .await
        .ok()
        .flatten()
        .and_then(|event| match event {
            PeerEvent::Message(message) if message.kind == MessageKind::CapabilityOffer => {
                Some(message)
            }
            _ => None,
        })
        .ok_or_else(|| DeskError::invalid("技术员客户端不支持现场摄像协助"))?;
    let response = capabilities
        .receive(&offer.payload)
        .map_err(|error| DeskError::invalid(error.to_string()))?;
    if !capabilities.supports(SessionPermissions) || !capabilities.supports(LocalCamera) {
        return Err(DeskError::invalid("技术员客户端不支持现场摄像协助"));
    }
    peer.send(&response.expect("host capability response"))?;
    let mut receiver = Receiver::new(Access::new(&capabilities));
    let voice_supported = capabilities.supports(TalkToHost) && capabilities.supports(TalkToViewer);
    let mut configured_revision = None;
    let mut sending = None;
    let mut last_start: Option<Instant> = None;
    let mut id = Uuid::new_v4();
    let mut ready = false;
    let mut frozen = false;
    let mut frozen_sent = false;
    let mut frozen_refresh = tokio::time::interval(Duration::from_secs(1));
    frozen_refresh.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut last_jpeg: Option<Vec<u8>> = None;
    let started = Instant::now();
    let mut announce_reset = true;
    session.report.assistance_connected(None);
    admitted.send_replace(true);
    session.publish(json!({"event":"admitted","voice":voice_supported}));
    loop {
        {
            let mut voice = session.voice.lock().unwrap();
            let mut camera_grants = Grant::VIEW;
            if frozen && capabilities.supports(Annotation) {
                camera_grants = camera_grants | Grant::ANNOTATE;
            }
            let revoked = std::mem::take(&mut voice.revoke_pending);
            let grants = if voice_supported && voice.wanted && !revoked {
                camera_grants | TALK_GRANTS
            } else {
                camera_grants
            };
            if revoked && voice.wanted {
                session.voice_changed.notify_one();
            }
            let previous = scope.gate.snapshot();
            if !previous.permissions().contains(Grant::VIEW) {
                return Err(lease_expired());
            }
            if previous.permissions() != grants {
                scope.gate.replace(grants);
            }
            let snapshot = scope.gate.snapshot();
            let now = started.elapsed().as_millis() as u64;
            if configured_revision != Some(snapshot.revision) {
                // Retire the old playout epoch even when a freeze only changes annotation.
                receiver.configure(Some(snapshot), camera_grants, u32::from(frozen));
                receiver.configure(Some(snapshot), grants, u32::from(frozen));
                voice.configure_revision(grants.contains(TALK_GRANTS).then_some(snapshot.revision));
                configured_revision = Some(snapshot.revision);
                if let Some(message) = snapshot.message(&capabilities)? {
                    peer.send(&message)?;
                }
            }
            if announce_reset {
                control(peer, Action::Started, id)?;
                announce_reset = false;
            }
            for effect in receiver.expire(now) {
                voice.audio.apply(effect);
            }
            let capture = voice.audio.capture.as_ref().and_then(|(_, live)| {
                voice
                    .revision
                    .map(|revision| ((revision, voice.audio.epoch), live.clone()))
            });
            if sending != capture.as_ref().map(|(identity, _)| *identity) {
                if let Some((revision, epoch)) = sending.take() {
                    send_talk_control(peer, revision, epoch, TalkAction::Stop)?;
                }
                if let Some(((revision, epoch), _)) = &capture {
                    if last_start.is_some_and(|last| last.elapsed() < Duration::from_millis(50)) {
                        voice.stop_capture();
                    } else {
                        send_talk_control(peer, *revision, *epoch, TalkAction::Start)?;
                        sending = Some((*revision, *epoch));
                        last_start = Some(Instant::now());
                    }
                }
            }
            if let Some((packet, time, slot)) = voice.sample.take()
                && let Some(((revision, epoch), live)) = capture
                && sending == Some((revision, epoch))
            {
                peer.send_realtime(
                    &Packet::TalkFrame { revision, packet }.message()?,
                    move || {
                        let _slot = slot;
                        live.load(Ordering::Acquire) && time.elapsed() <= Duration::from_millis(80)
                    },
                )?;
            }
        }
        enum Next {
            Peer(Option<PeerEvent>),
            Local(Option<Command>),
            RefreshFrozen,
        }
        let until_expiry = receiver
            .next_expiry()
            .map(|deadline| started + Duration::from_millis(deadline));
        let next = tokio::select! {
            event = incoming.recv() => Next::Peer(event),
            command = commands.recv() => Next::Local(command),
            _ = frozen_refresh.tick(), if frozen && ready => Next::RefreshFrozen,
            _ = session.voice_changed.notified() => continue,
            _ = async {
                match until_expiry {
                    Some(deadline) => tokio::time::sleep_until(deadline.into()).await,
                    None => std::future::pending().await,
                }
            } => continue,
        };
        if let Next::Local(Some(Command::Reset { frozen: requested })) = next {
            if !scope.gate.snapshot().permissions().contains(Grant::VIEW) {
                return Err(lease_expired());
            }
            let new_frozen = requested && !frozen && last_jpeg.is_some();
            control(peer, Action::Stopped, id)?;
            id = Uuid::new_v4();
            ready = false;
            if !new_frozen {
                last_jpeg = None;
            }
            frozen = new_frozen;
            frozen_sent = false;
            frozen_refresh.reset_immediately();
            session.publish(json!({"event":"reset","frozen":frozen}));
            announce_reset = true;
            continue;
        }
        scope
            .perform(Grant::VIEW, || -> Result<()> {
                match next {
                    Next::Peer(Some(PeerEvent::Message(message)))
                        if message.kind == MessageKind::CameraControl =>
                    {
                        if message.payload.len() > 256 {
                            return Err(DeskError::invalid("摄像控制消息无效"));
                        }
                        let reply: Control = message.read_json()?;
                        if reply.id == id {
                            match reply.action {
                                Action::Ready if !ready => {
                                    ready = true;
                                    if !frozen {
                                        session.publish(json!({"event":"ready"}));
                                    }
                                }
                                Action::Failed | Action::Stopped => {
                                    return Err(DeskError::invalid("技术员已停止查看"));
                                }
                                _ => {}
                            }
                        }
                    }
                    Next::Peer(Some(PeerEvent::Message(message)))
                        if message.kind == MessageKind::AnnotationUpdate
                            && frozen
                            && frozen_sent
                            && message.payload.len() <= 4096 =>
                    {
                        for effect in
                            receiver.receive(&message, started.elapsed().as_millis() as u64)?
                        {
                            match effect {
                                Effect::Draw(points) => {
                                    session.publish(json!({"event":"mark","points":points}))
                                }
                                Effect::Clear => session.publish(json!({"event":"clear"})),
                                _ => {}
                            }
                        }
                    }
                    Next::Peer(Some(PeerEvent::Message(message)))
                        if matches!(
                            message.kind,
                            MessageKind::TalkControl | MessageKind::TalkFrame
                        ) && message.payload.len() <= 4096 =>
                    {
                        let mut voice = session.voice.lock().unwrap();
                        if voice.wanted
                            && voice.revision.is_some()
                            && let Ok(effects) =
                                receiver.receive(&message, started.elapsed().as_millis() as u64)
                        {
                            for effect in effects {
                                voice.audio.apply(effect);
                            }
                        }
                    }
                    Next::Peer(Some(PeerEvent::Closed(error))) => return Err(error),
                    Next::Peer(None) | Next::Local(None) => {
                        return Err(DeskError::invalid("摄像协助连接已结束"));
                    }
                    Next::RefreshFrozen => {
                        // The Mac refreshes its camera watchdog only after decoding a JPEG.
                        if let Some(jpeg) = last_jpeg.as_deref() {
                            send_frame(peer, id, jpeg)?;
                            ready = false;
                            frozen_sent = true;
                        }
                    }
                    Next::Local(Some(Command::Frame(jpeg))) if !frozen && ready => {
                        send_frame(peer, id, &jpeg)?;
                        session.report.first_frame();
                        last_jpeg = Some(jpeg);
                        ready = false;
                    }
                    _ => {}
                }
                Ok(())
            })
            .ok_or_else(lease_expired)??;
    }
}

fn send_frame(peer: &PeerHandle, id: Uuid, jpeg: &[u8]) -> Result<()> {
    let mut payload = Vec::with_capacity(16 + jpeg.len());
    payload.extend_from_slice(id.as_bytes());
    payload.extend_from_slice(jpeg);
    peer.send(&Message::new(MessageKind::CameraJpeg, payload))
}

fn lookup(handle: jlong) -> Option<Arc<Session>> {
    SESSIONS.lock().unwrap().get(&(handle as u64)).cloned()
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_fieldCameraStart(
    env: *mut JNIEnv,
    _: jclass,
    input: jstring,
) -> jlong {
    start(unsafe { read_jstring(env, input) }.filter(|code| !code.is_empty())) as jlong
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_fieldCameraPoll(
    env: *mut JNIEnv,
    _: jclass,
    handle: jlong,
) -> jstring {
    let events = lookup(handle)
        .map(|session| {
            let mut events = session.events.lock().unwrap();
            let count = events.len().min(64);
            events.drain(..count).collect::<Vec<_>>()
        })
        .unwrap_or_default();
    unsafe { make_jstring(env, &json!(events).to_string()) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_fieldCameraDecision(
    env: *mut JNIEnv,
    _: jclass,
    handle: jlong,
    allow: jboolean,
    technician: jstring,
) -> jboolean {
    let Some(technician) = (unsafe { read_jstring(env, technician) }) else {
        return 0;
    };
    u8::from(lookup(handle).is_some_and(|s| {
        s.command
            .try_send(Command::Decision {
                allow: allow != 0,
                technician,
            })
            .is_ok()
    }))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_fieldCameraReset(
    _: *mut JNIEnv,
    _: jclass,
    handle: jlong,
    frozen: jboolean,
) -> jboolean {
    u8::from(lookup(handle).is_some_and(|s| {
        s.command
            .try_send(Command::Reset {
                frozen: frozen != 0,
            })
            .is_ok()
    }))
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_fieldCameraFrame(
    env: *mut JNIEnv,
    _: jclass,
    handle: jlong,
    bytes: jbyteArray,
) -> jboolean {
    let Some(jpeg) = (unsafe { read_jbyte_array(env, bytes, MAX_JPEG) }) else {
        return 0;
    };
    u8::from(
        !jpeg.is_empty()
            && lookup(handle).is_some_and(|s| s.command.try_send(Command::Frame(jpeg)).is_ok()),
    )
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_fieldCameraStop(
    _: *mut JNIEnv,
    _: jclass,
    handle: jlong,
) {
    if let Some(session) = SESSIONS.lock().unwrap().remove(&(handle as u64)) {
        session.stop.send_replace(true);
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_fieldCameraVoice(
    _: *mut JNIEnv,
    _: jclass,
    handle: jlong,
    enabled: jboolean,
) {
    if let Some(session) = lookup(handle) {
        let mut voice = session.voice.lock().unwrap();
        voice.wanted = enabled != 0;
        if !voice.wanted {
            voice.revoke_pending |= voice.revision.is_some();
            voice.configure_revision(None);
        }
        session.voice_changed.notify_one();
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_fieldCameraVoiceEpoch(
    _: *mut JNIEnv,
    _: jclass,
    handle: jlong,
) -> jlong {
    lookup(handle).map_or(0, |session| {
        let voice = session.voice.lock().unwrap();
        voice
            .audio
            .play
            .as_ref()
            .map_or(0, |(epoch, _)| jlong::from(*epoch))
    })
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_fieldCameraStartTalk(
    _: *mut JNIEnv,
    _: jclass,
    handle: jlong,
) -> jlong {
    let Some(session) = lookup(handle) else {
        return 0;
    };
    let mut voice = session.voice.lock().unwrap();
    if voice.revision.is_none() || voice.audio.capture.is_some() {
        return 0;
    }
    let Some(epoch) = voice.audio.epoch.checked_add(1).and_then(NonZeroU32::new) else {
        return 0;
    };
    let Ok(encoder) = AudioEncoder::new(epoch, false) else {
        return 0;
    };
    voice.audio.epoch = epoch.get();
    voice.audio.capture = Some((encoder, Arc::new(AtomicBool::new(true))));
    session.voice_changed.notify_one();
    jlong::from(epoch.get())
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_fieldCameraStopTalk(
    _: *mut JNIEnv,
    _: jclass,
    handle: jlong,
    epoch: jlong,
) {
    if let Some(session) = lookup(handle) {
        let mut voice = session.voice.lock().unwrap();
        if jlong::from(voice.audio.epoch) == epoch {
            voice.stop_capture();
            session.voice_changed.notify_one();
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_fieldCameraSendTalkPcm(
    env: *mut JNIEnv,
    _: jclass,
    handle: jlong,
    epoch: jlong,
    bytes: jbyteArray,
) -> jboolean {
    let captured = Instant::now();
    let Some(session) = lookup(handle) else {
        return 0;
    };
    let mut voice = session.voice.lock().unwrap();
    if jlong::from(voice.audio.epoch) != epoch {
        return 0;
    }
    let Some((encoder, _)) = voice.audio.capture.as_mut() else {
        return 0;
    };
    let Ok(slot) = session.voice_slot.clone().try_acquire_owned() else {
        return 1;
    };
    let Some(pcm) = (unsafe { read_jbyte_array(env, bytes, INTERLEAVED_SAMPLES) }) else {
        return 0;
    };
    let Some(packet) = encode_mono(encoder, &pcm) else {
        return 0;
    };
    voice.sample = Some((packet, captured, slot));
    session.voice_changed.notify_one();
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_fieldCameraPopTalkPcm(
    env: *mut JNIEnv,
    _: jclass,
    handle: jlong,
    epoch: jlong,
) -> jfloatArray {
    lookup(handle)
        .and_then(|session| {
            let mut voice = session.voice.lock().unwrap();
            if voice
                .audio
                .play
                .as_ref()
                .is_some_and(|(current, _)| jlong::from(*current) == epoch)
            {
                voice.audio.pcm.pop_front()
            } else {
                None
            }
        })
        .map_or(std::ptr::null_mut(), |pcm| unsafe {
            make_jfloat_array(env, &pcm)
        })
}
