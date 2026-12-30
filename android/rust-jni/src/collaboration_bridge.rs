use super::*;
use quietdesk_core::audio::{AudioEncoder, AudioPacket};
use std::sync::atomic::AtomicBool;
use std::time::Instant;
use tokio::sync::Semaphore;

#[derive(Default)]
pub(super) struct Voice {
    pub(super) epoch: u32,
    pub(super) capture: Option<(AudioEncoder, Arc<AtomicBool>)>,
    pub(super) play: Option<(u32, AudioPlayout)>,
    pub(super) pcm: VecDeque<Vec<f32>>,
}

impl Voice {
    pub(super) fn apply(&mut self, effect: Effect) -> Option<Value> {
        match effect {
            Effect::StartTalk(epoch) => {
                self.pcm.clear();
                self.play = NonZeroU32::new(epoch)
                    .and_then(|epoch| AudioPlayout::new(epoch).ok())
                    .map(|playout| (epoch, playout));
                self.play
                    .as_ref()
                    .map(|_| json!({"event": "collaborationVoice", "epoch": epoch}))
            }
            Effect::Play(packet) => {
                if let Some((_, playout)) = &mut self.play
                    && packet.has_session_duration()
                {
                    playout.push(packet, self.pcm.len());
                    while let Ok(Some(pcm)) = playout.next(self.pcm.len()) {
                        self.pcm.push_back(pcm.to_vec());
                    }
                }
                None
            }
            Effect::StopTalk => {
                self.pcm.clear();
                self.play = None;
                Some(json!({"event": "collaborationVoice", "epoch": 0}))
            }
            _ => None,
        }
    }

    pub(super) fn stop_capture(&mut self) -> Option<u32> {
        let (_, live) = self.capture.take()?;
        live.store(false, Ordering::Release);
        Some(self.epoch)
    }
}

fn lookup(handle: jlong) -> Option<Arc<ViewerBridgeSession>> {
    VIEWERS.lock().unwrap().get(&(handle as u64)).cloned()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerStartTalk(
    _env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    revision: jlong,
) -> jlong {
    let Some(session) = lookup(handle) else {
        return 0;
    };
    let mut shared = session.shared.lock().unwrap();
    if shared.voice.capture.is_some()
        || !shared.permissions.is_some_and(|snapshot| {
            snapshot.revision == revision as u64
                && snapshot
                    .permissions()
                    .contains(SessionPermission::VIEW | SessionPermission::TALK_TO_HOST)
        })
    {
        return 0;
    }
    let Some(epoch) = shared.voice.epoch.checked_add(1).and_then(NonZeroU32::new) else {
        return 0;
    };
    let Ok(encoder) = AudioEncoder::new(epoch, false) else {
        return 0;
    };
    let live = Arc::new(AtomicBool::new(true));
    let command = CollaborationCommand::TalkStart {
        revision: revision as u64,
        epoch: epoch.get(),
        live: live.clone(),
    };
    if session
        .command_tx
        .send(ViewerCommand::Collaboration(command).into())
        .is_err()
    {
        return 0;
    }
    shared.voice.epoch = epoch.get();
    shared.voice.capture = Some((encoder, live));
    jlong::from(epoch.get())
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerStopTalk(
    _env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    epoch: jlong,
) {
    let Some(session) = lookup(handle) else {
        return;
    };
    let mut shared = session.shared.lock().unwrap();
    if jlong::from(shared.voice.epoch) == epoch
        && let Some(epoch) = shared.voice.stop_capture()
    {
        let _ = session
            .command_tx
            .send(ViewerCommand::Collaboration(CollaborationCommand::TalkStop(epoch)).into());
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerSendTalkPcm(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    epoch: jlong,
    bytes: jbyteArray,
) -> jboolean {
    let captured = Instant::now();
    let Some(session) = lookup(handle) else {
        return 0;
    };
    let mut shared = session.shared.lock().unwrap();
    if jlong::from(shared.voice.epoch) != epoch {
        return 0;
    }
    let Some((encoder, live)) = shared.voice.capture.as_mut() else {
        return 0;
    };
    if !live.load(Ordering::Acquire) {
        return 0;
    }
    let Ok(slot) = session.voice_slot.clone().try_acquire_owned() else {
        return 1;
    };
    let Some(bytes) = (unsafe { read_jbyte_array(env, bytes, INTERLEAVED_SAMPLES) }) else {
        return 0;
    };
    let Some(packet) = encode_mono(encoder, &bytes) else {
        return 0;
    };
    let command = CollaborationCommand::TalkSample {
        packet,
        captured,
        _slot: slot,
    };
    jboolean::from(
        session
            .command_tx
            .send(ViewerCommand::Collaboration(command).into())
            .is_ok(),
    )
}

pub(super) fn encode_mono(encoder: &mut AudioEncoder, bytes: &[u8]) -> Option<AudioPacket> {
    if bytes.len() != INTERLEAVED_SAMPLES {
        return None;
    }
    let mut pcm = [0.0; INTERLEAVED_SAMPLES];
    for (&sample, stereo) in bytes
        .as_chunks::<2>()
        .0
        .iter()
        .zip(pcm.as_chunks_mut::<2>().0)
    {
        stereo.fill(f32::from(i16::from_ne_bytes(sample)) / 32768.0);
    }
    encoder.encode(&pcm).ok()
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_viewerPopTalkPcm(
    env: *mut JNIEnv,
    _class: jclass,
    handle: jlong,
    epoch: jlong,
) -> jfloatArray {
    let pcm = lookup(handle).and_then(|session| {
        let mut shared = session.shared.lock().unwrap();
        if shared
            .voice
            .play
            .as_ref()
            .is_some_and(|(current, _)| jlong::from(*current) == epoch)
        {
            shared.voice.pcm.pop_front()
        } else {
            None
        }
    });
    pcm.map_or(std::ptr::null_mut(), |pcm| unsafe {
        make_jfloat_array(env, &pcm)
    })
}

pub(super) fn sample_slot() -> Arc<Semaphore> {
    Arc::new(Semaphore::new(1))
}
