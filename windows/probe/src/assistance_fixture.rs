use crate::{emit, input_lines};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::host::{self, FrameSink, HostCommand, HostOptions, HostPlatform};
use quietdesk_core::input::InjectOp;
use quietdesk_core::messages::{StreamSettings, VideoStreamState};
use quietdesk_core::peer::{self, PeerConfig};
use quietdesk_core::relay::RelayHostStatus;
use quietdesk_core::temporary_assistance::{AssistHostRoute, AssistScope};
use quietdesk_core::video::{EncodedFrame, VideoPacket};
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

struct FixtureHost(Option<FrameSink>);

impl HostPlatform for FixtureHost {
    fn display_size(&mut self) -> Result<(u32, u32)> {
        Ok((32, 32))
    }

    async fn configure(&mut self, settings: StreamSettings, frames: FrameSink) -> Result<VideoStreamState> {
        let fixture: Value = serde_json::from_str(include_str!("../../../protocol/fixtures/rwp-01/swift.json")).unwrap();
        let bytes: Vec<u8> = serde_json::from_value(fixture["legacyFirstFrame"].clone()).unwrap();
        let packet = VideoPacket::decode(&bytes[5..])?;
        frames.submit(EncodedFrame { codec: packet.codec, vps: packet.vps, sps: packet.sps, pps: packet.pps, avcc: packet.avcc });
        self.0 = Some(frames);
        Ok(VideoStreamState { canvas_generation: None, canvas_binding: None, width: 32, height: 32, settings })
    }

    async fn request_key_frame(&mut self) -> Result<()> {
        Ok(())
    }
    async fn set_paused(&mut self, _: bool) -> Result<()> {
        Ok(())
    }

    fn inject(&mut self, operations: &[InjectOp]) -> bool {
        if !operations.is_empty() {
            emit(json!("input"));
        }
        true
    }

    fn clipboard_text(&mut self) -> Option<String> {
        panic!("the guest has no clipboard")
    }
    fn set_clipboard_text(&mut self, _: &str) -> Result<()> {
        panic!("the guest has no clipboard")
    }
    fn stop(&mut self) {}
}

pub async fn run() -> Result<()> {
    let mut input = input_lines();
    let handoff = input.recv().await.ok_or_else(|| DeskError::invalid("missing test handoff"))?;
    let route: AssistHostRoute = serde_json::from_value(handoff).map_err(|_| DeskError::invalid("invalid test handoff"))?;
    let scope = Arc::new(AssistScope::new(route.session, "synthetic-invitation".into(), false, Instant::now() + Duration::from_secs(10)));
    let transport = route.register().await?;
    while transport.status() != RelayHostStatus::Online {
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    emit(json!("ready"));
    let stream = transport.accept().await?;
    let (peer, incoming) = peer::spawn_assistance(stream, PeerConfig::default(), scope.clone());
    let (command, commands) = mpsc::unbounded_channel();
    let mut platform = FixtureHost(None);
    let settings = StreamSettings::new(1280, 15, 3);
    let options = HostOptions {
        name: "Synthetic assistance".into(),
        device_id: None,
        allow_control: false,
        clipboard: false,
        preferred: settings,
        limit: settings,
        modifiers: Default::default(),
        preferred_display: None,
    };
    let host = host::run_temporary_assistance(peer, incoming, &mut platform, options, commands, |_| {}, &scope);
    let actions = async {
        while let Some(value) = input.recv().await {
            match value.as_str() {
                Some("control") => {
                    let _ = command.send(HostCommand::AllowControl(true));
                }
                Some("withdraw") => {
                    let _ = command.send(HostCommand::AllowControl(false));
                }
                Some("extend") => {
                    if scope.gate.renew(Instant::now() + Duration::from_secs(30)) {
                        emit(json!("extended"));
                    }
                }
                Some("disconnect") => return true,
                Some("end") => break,
                _ => {}
            }
        }
        false
    };
    let wait_for_exit = tokio::select! { _ = host => false, wait = actions => wait };
    if wait_for_exit {
        // Keep the runtime alive while registration shutdown sends the mux resets.
        // The parent ends the fixture only after the viewer has observed EOF.
        drop(transport);
        if input.recv().await.as_ref().and_then(Value::as_str) != Some("end") {
            return Err(DeskError::invalid("missing fixture exit acknowledgement"));
        }
    }
    Ok(())
}
