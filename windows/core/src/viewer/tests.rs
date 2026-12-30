use super::*;
use crate::media::{FeedbackKind, HostMedia, HostMediaEvent, MediaFeedback, MediaFrame, MediaOperation};
use crate::peer::{self, PeerConfig};
use crate::video::EncodedFrame;

struct Decoder;

impl ViewerPlatform for Decoder {
    fn session_capabilities(&self) -> &[SessionCapability] {
        &[SessionCapability::QualityPreset]
    }
    fn video(&mut self, _: VideoPacket) -> Result<()> {
        Ok(())
    }
    fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
        Ok(())
    }
    fn event(&mut self, _: ViewerEvent) {}
}

async fn next(events: &mut mpsc::Receiver<PeerEvent>) -> Message {
    loop {
        match events.recv().await.unwrap() {
            PeerEvent::Message(message) => return message,
            PeerEvent::RoundTrip(_) | PeerEvent::AssistanceInput(..) => {}
            PeerEvent::Closed(error) => panic!("session ended before expected message: {error}"),
        }
    }
}

#[tokio::test]
async fn application_only_requires_a_matching_hello_before_route_confirmation() {
    for requested in [true, false] {
        for enforced in [true, false] {
            let (mut stream, mut viewer) = tokio::io::duplex(2048);
            let hello = serde_json::json!({
                "version":1, "name":"Synthetic Mac", "width":640, "height":480, "canControl":true, "hostPlatform":"macos",
                "settings":{"megabits":12,"longestEdge":1920,"framesPerSecond":30},
                "mediaTransportV1":true, "capabilityNegotiationV1":true, "applicationOnlyV1":enforced
            });
            stream.write_all(&Message::json(MessageKind::Hello, &hello).unwrap().framed().unwrap()).await.unwrap();
            assert_eq!(read_viewer_hello(&mut viewer, requested).await.is_ok(), !requested || enforced);
        }
    }
}

#[tokio::test]
async fn privacy_changes_need_input_and_only_matching_replies_complete_the_card() {
    struct Status(mpsc::UnboundedSender<ViewerEvent>, mpsc::UnboundedSender<SessionEffectsResult>);
    impl ViewerPlatform for Status {
        fn video(&mut self, _: VideoPacket) -> Result<()> {
            unreachable!()
        }
        fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
            unreachable!()
        }
        fn event(&mut self, event: ViewerEvent) {
            self.0.send(event).unwrap();
        }
        fn effect_reply(&mut self, reply: SessionEffectsResult) {
            self.1.send(reply).unwrap();
        }
    }
    for allowed in [false, true] {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut requests) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let (tx, mut rx) = mpsc::unbounded_channel();
        let mut platform = Status(notices, tx);
        let quality = StreamSettings::new(1920, 30, 8);
        let exchange = async {
            let hello = serde_json::json!({
                "version":1,"name":"preview","width":1280,"height":720,"settings":quality,
                "canControl":allowed,"sessionEffects":true
            });
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            while !matches!(events.recv().await.unwrap(), ViewerEvent::Connected { .. }) {}
            let id = Uuid::new_v4();
            let state = SessionEffectsState { muted: true, privacy: true, lock_on_disconnect: true, dim_built_in_display: true };
            input.send(ViewerCommand::RequestEffects(SessionEffectsRequest { id, state })).unwrap();
            if allowed {
                let request = loop {
                    let m = next(&mut requests).await;
                    if m.kind == MessageKind::SessionEffectsRequest {
                        break m.read_json::<SessionEffectsRequest>().unwrap();
                    }
                };
                assert_eq!(request.id, id);
                assert!(request.state.muted && request.state.privacy && !request.state.lock_on_disconnect && !request.state.dim_built_in_display);
                let send = |id, state| {
                    host.send(&Message::json(MessageKind::SessionEffectsResult, &SessionEffectsResult { id, state, error: None }).unwrap()).unwrap()
                };
                send(Some(Uuid::new_v4()), state);
                send(None, SessionEffectsState::default());
                assert_eq!(rx.recv().await.unwrap().id, None);
                send(Some(id), request.state);
                assert_eq!(rx.recv().await.unwrap().state, request.state);
                send(Some(id), state);
                send(None, SessionEffectsState::default());
                assert_eq!(rx.recv().await.unwrap().state, SessionEffectsState::default());
            } else {
                let denied = rx.recv().await.unwrap();
                assert!(denied.error.is_some() && denied.id == Some(id) && !denied.state.privacy);
            }
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) =
            tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(run(viewer, incoming, &mut platform, quality, commands, acks), exchange) })
                .await
                .unwrap();
        assert!(end.local_stop);
    }
}

#[tokio::test]
async fn terminal_requires_bilateral_support_and_the_original_desktop_grant() {
    use crate::session_permissions::{SessionPermissionBinding, SessionPermissionGate};

    struct TerminalViewer(mpsc::UnboundedSender<ViewerEvent>, mpsc::UnboundedSender<Uuid>);
    impl ViewerPlatform for TerminalViewer {
        fn session_capabilities(&self) -> &[SessionCapability] {
            &[SessionCapability::SessionPermissions, SessionCapability::InteractiveTerminal]
        }
        fn video(&mut self, _: VideoPacket) -> Result<()> {
            unreachable!()
        }
        fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
            unreachable!()
        }
        fn terminal_frame(&mut self, id: Uuid, _: &[u8]) {
            self.1.send(id).unwrap()
        }
        fn event(&mut self, event: ViewerEvent) {
            self.0.send(event).unwrap()
        }
    }
    for enabled in [false, true] {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut requests) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let (tx, mut rx) = mpsc::unbounded_channel();
        let mut platform = TerminalViewer(notices, tx);
        let quality = StreamSettings::new(1920, 30, 8);
        let exchange = async {
            let hello = serde_json::json!({
                "version": 1, "name": "synthetic", "width": 1280, "height": 720,
                "settings": quality, "canControl": true, "capabilityNegotiationV1": true,"hostPlatform":"macos"
            });
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            let offer = next(&mut requests).await;
            let mut local = vec![SessionCapability::SessionPermissions];
            if enabled {
                local.push(SessionCapability::InteractiveTerminal)
            }
            let mut capabilities = SessionCapabilities::host(true, &local);
            host.send(&capabilities.receive(&offer.payload).unwrap().unwrap()).unwrap();
            let id = Uuid::new_v4();
            let gate = SessionPermissionGate::new(
                SessionPermissionBinding { session_id: id, actor_id: "viewer".into(), target_id: "host".into() },
                SessionPermission::VIEW,
                None,
            );
            let payload = serde_json::to_vec(&serde_json::json!({"id":Uuid::new_v4(),"operation":{"request":{}}})).unwrap();
            let send = |session_id| input.send(ViewerCommand::Terminal(TerminalFrame { session_id, payload: payload.clone() })).unwrap();
            assert!(!format!("{:?}", TerminalFrame { session_id: id, payload: payload.clone() }).contains("request"));
            for permission in [SessionPermission::VIEW, SessionPermission::VIEW | SessionPermission::INPUT, SessionPermission::VIEW] {
                gate.replace(permission);
                host.send(&gate.snapshot().message(&capabilities).unwrap().unwrap()).unwrap();
                while !matches!(events.recv().await.unwrap(), ViewerEvent::Tool(SessionToolEvent::Permissions { .. })) {}
                send(Uuid::new_v4());
                send(id);
                input.send(ViewerCommand::ReleaseInput).unwrap();
                host.send(&Message::new(MessageKind::TerminalSession, payload.clone())).unwrap();
                let mut forwarded = 0;
                loop {
                    let msg = next(&mut requests).await;
                    if msg.kind == MessageKind::ReleaseInput {
                        break;
                    }
                    assert_eq!(msg.kind, MessageKind::TerminalSession);
                    forwarded += 1;
                }
                let allowed = enabled && permission.contains(SessionPermission::INPUT);
                assert_eq!(forwarded, usize::from(allowed));
                if allowed {
                    assert_eq!(rx.recv().await.unwrap(), id)
                } else {
                    assert!(tokio::time::timeout(Duration::from_millis(35), rx.recv()).await.is_err())
                }
            }
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) =
            tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(run(viewer, incoming, &mut platform, quality, commands, acks), exchange) })
                .await
                .unwrap();
        assert!(end.local_stop);
    }
}

#[tokio::test]
async fn withdrawn_viewer_input_waits_for_a_new_handoff_grant() {
    use crate::messages::InputKind;
    use crate::session_permissions::{SessionPermissionBinding, SessionPermissionGate};

    struct HandoffViewer(mpsc::UnboundedSender<ViewerEvent>);
    impl ViewerPlatform for HandoffViewer {
        fn session_capabilities(&self) -> &[SessionCapability] {
            &[SessionCapability::SessionPermissions, SessionCapability::ControlHandoff]
        }
        fn video(&mut self, _: VideoPacket) -> Result<()> {
            unreachable!()
        }
        fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
            unreachable!()
        }
        fn event(&mut self, event: ViewerEvent) {
            self.0.send(event).unwrap();
        }
    }

    let (left, right) = tokio::io::duplex(8192);
    let (host, mut requests) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (input, commands) = mpsc::unbounded_channel();
    let (_decoder, acks) = mpsc::unbounded_channel();
    let (notices, mut events) = mpsc::unbounded_channel();
    let mut platform = HandoffViewer(notices);
    let quality = StreamSettings::new(1920, 30, 8);

    let exchange = async {
        let hello = serde_json::json!({
            "version": 1, "name": "synthetic", "width": 1280, "height": 720,
            "settings": quality, "canControl": true, "capabilityNegotiationV1": true
        });
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        let offer = next(&mut requests).await;
        let mut capabilities = SessionCapabilities::host(true, &[SessionCapability::SessionPermissions, SessionCapability::ControlHandoff]);
        host.send(&capabilities.receive(&offer.payload).unwrap().unwrap()).unwrap();
        let gate = SessionPermissionGate::new(
            SessionPermissionBinding { session_id: Uuid::new_v4(), actor_id: "viewer".into(), target_id: "host".into() },
            SessionPermission::VIEW | SessionPermission::INPUT,
            None,
        );
        host.send(&gate.snapshot().message(&capabilities).unwrap().unwrap()).unwrap();
        while !matches!(events.recv().await, Some(ViewerEvent::Tool(SessionToolEvent::Permissions { .. }))) {}

        input.send(ViewerCommand::ControlHandoff { request: false }).unwrap();
        assert_eq!(next(&mut requests).await.kind, MessageKind::ReleaseInput);
        assert!(matches!(next(&mut requests).await.read_json().unwrap(), ControlHandoffSignal::Withdraw));

        input.send(ViewerCommand::ControlHandoff { request: true }).unwrap();
        input.send(ViewerCommand::Input(RemoteInput::new(InputKind::Down))).unwrap();
        assert!(matches!(next(&mut requests).await.read_json().unwrap(), ControlHandoffSignal::Request));
        assert!(tokio::time::timeout(Duration::from_millis(40), next(&mut requests)).await.is_err());

        host.send(&Message::json(MessageKind::ControlHandoff, &ControlHandoffSignal::Grant).unwrap()).unwrap();
        while !matches!(events.recv().await, Some(ViewerEvent::ControlHandoff { requested: false, withdrawn: false, .. })) {}
        input.send(ViewerCommand::Input(RemoteInput::new(InputKind::Down))).unwrap();
        assert_eq!(next(&mut requests).await.kind, MessageKind::Input);
        input.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) =
        tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut platform, quality, commands, acks), exchange) })
            .await
            .unwrap();
    assert!(end.local_stop);
}

#[tokio::test]
async fn relay_cap_applies_to_startup_and_queued_settings_only_after_negotiation() {
    struct Limited;
    impl ViewerPlatform for Limited {
        fn video(&mut self, _: VideoPacket) -> Result<()> {
            unreachable!()
        }
        fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
            unreachable!()
        }
        fn relay_video_limit(&self, committed_udp: bool) -> Option<i64> {
            assert!(!committed_udp);
            Some(6)
        }
        fn event(&mut self, _: ViewerEvent) {}
    }
    for adaptive in [false, true] {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut requests) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let initial = StreamSettings::new(1920, 30, 12);
        let exchange = async {
            let hello = serde_json::json!({
                "version": 1, "name": "host", "width": 1920, "height": 1080, "settings": initial,
                "canControl": false, "liveSettings": true, "initialStreamNegotiationV1": true,
                "mediaTransportV1": true, "extendedVideoSettings": true, "adaptiveVideoV1": adaptive
            });
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            assert_eq!(next(&mut requests).await.kind, MessageKind::MediaControl);
            let first: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
            assert_eq!(first.settings.megabits, if adaptive { 6 } else { 12 });
            input.send(ViewerCommand::Quality(StreamSettings::new(1280, 30, 8))).unwrap();
            let applied = StreamSettingsResult {
                id: first.id,
                state: VideoStreamState { canvas_generation: None, canvas_binding: None, settings: first.settings, width: 1920, height: 1080 },
                codec: None,
                chroma_subsampling: None,
                restarts_stream: None,
                error: None,
            };
            host.send(&Message::json(MessageKind::StreamSettingsResult, &applied).unwrap()).unwrap();
            let second: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
            assert_ne!(first.id, second.id);
            assert_eq!(second.settings, StreamSettings::new(1280, 30, if adaptive { 6 } else { 8 }));
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        let mut platform = Limited;
        let (end, ()) =
            tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut platform, initial, commands, acks), exchange) })
                .await
                .unwrap();
        assert!(end.local_stop);
    }
}

#[tokio::test]
async fn selected_preset_is_tagged_only_after_agreement() {
    for negotiated in [false, true] {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut requests) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let initial = StreamSettings::new(1920, 30, 8);
        let mut capabilities = SessionCapabilities::host(negotiated, &[SessionCapability::QualityPreset]);
        let exchange = async {
            let mut hello = serde_json::json!({
                "version": 1, "name": "host", "width": 1920, "height": 1080,
                "settings": initial, "canControl": false, "liveSettings": true,
                "initialStreamNegotiationV1": true
            });
            if negotiated {
                hello["capabilityNegotiationV1"] = true.into();
            }
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            if negotiated {
                let offer = next(&mut requests).await;
                assert_eq!(offer.kind, MessageKind::CapabilityOffer);
                host.send(&capabilities.receive(&offer.payload).unwrap().unwrap()).unwrap();
            }
            let first: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
            let applied = StreamSettingsResult {
                id: first.id,
                state: VideoStreamState { canvas_generation: None, canvas_binding: None, settings: initial, width: 1920, height: 1080 },
                codec: None,
                chroma_subsampling: None,
                restarts_stream: None,
                error: None,
            };
            host.send(&Message::json(MessageKind::StreamSettingsResult, &applied).unwrap()).unwrap();
            let chosen = StreamSettings::new(1920, 30, 4);
            input.send(ViewerCommand::QualityPreset(chosen, "android.smooth".into())).unwrap();
            let request = next(&mut requests).await;
            let body: serde_json::Value = request.read_json().unwrap();
            let request: StreamSettingsRequest = request.read_json().unwrap();
            assert_eq!(request.settings, StreamSettings::new(1920, 30, 3));
            assert_eq!(body["presetID"].as_str(), negotiated.then_some("android.smooth"));
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        let mut platform = Decoder;
        let (end, ()) =
            tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut platform, initial, commands, acks), exchange) })
                .await
                .unwrap();
        assert!(end.local_stop);
    }
}

#[tokio::test]
async fn professional_request_is_capped_and_only_a_confirmed_selection_is_remembered() {
    struct Observer(mpsc::UnboundedSender<(StreamSettings, Option<VideoScenario>, bool)>, Arc<std::sync::atomic::AtomicI64>);
    impl ViewerPlatform for Observer {
        fn session_capabilities(&self) -> &[SessionCapability] {
            &[SessionCapability::QualityPreset]
        }
        fn video_capabilities(&self) -> ViewerVideoCapabilities {
            ViewerVideoCapabilities {
                main10_pq: true,
                display_refresh_hz: Some(self.1.load(std::sync::atomic::Ordering::Relaxed)),
                decoders: vec![
                    DecoderCapability { codec: VideoCodec::H264, maximum_frame_rate: 60, maximum_megabits: 100 },
                    DecoderCapability { codec: VideoCodec::Hevc, maximum_frame_rate: 60, maximum_megabits: 100 },
                ],
            }
        }
        fn video(&mut self, _: VideoPacket) -> Result<()> {
            unreachable!()
        }
        fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
            unreachable!()
        }
        fn quality_selection(&mut self, settings: StreamSettings, scenario: Option<VideoScenario>, applied: bool) {
            self.0.send((settings, scenario, applied)).unwrap();
        }
        fn event(&mut self, _: ViewerEvent) {}
    }

    for (modern, restore) in [(false, false), (true, false), (true, true)] {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut requests) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut outcomes) = mpsc::unbounded_channel();
        let refresh = Arc::new(std::sync::atomic::AtomicI64::new(120));
        let mut platform = Observer(notices, refresh.clone());
        let initial = StreamSettings::new(1920, 30, 8);
        let ceiling = StreamSettings::new(2560, 60, 20);
        let exchange = async {
            let mut hello = serde_json::json!({
                "version":1,"name":"synthetic","width":1920,"height":1080,"settings":initial,
                "canControl":false,"liveSettings":true
            });
            if modern {
                hello["capabilityNegotiationV1"] = true.into();
                hello["hevcVideoV1"] = true.into();
                hello["extendedVideoSettings"] = true.into();
                hello["highRefreshVideoSettings"] = true.into();
                hello["higherFrameRateVideoV1"] = true.into();
                hello["maximumVideoSettings"] = serde_json::to_value(ceiling).unwrap();
                hello["main10EncodeColorV1"] = serde_json::to_value(crate::messages::VideoColorProfile::main10_pq()).unwrap();
            }
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            let receive = |message: Message| message.read_json::<StreamSettingsRequest>().unwrap();
            let reply = |request: StreamSettingsRequest, settings, error: Option<&str>| {
                host.send(
                    &Message::json(
                        MessageKind::StreamSettingsResult,
                        &serde_json::json!({
                            "id":request.id,"state":{"width":1920,"height":1080,"settings":settings},
                            "codec":request.codec,"error":error
                        }),
                    )
                    .unwrap(),
                )
                .unwrap();
            };
            if modern {
                let offer = next(&mut requests).await;
                let mut caps = SessionCapabilities::host(true, &[SessionCapability::QualityPreset]);
                host.send(&caps.receive(&offer.payload).unwrap().unwrap()).unwrap();
                let baseline = receive(next(&mut requests).await);
                assert!(serde_json::to_value(&baseline).unwrap().get("presetID").is_none());
                let initial_settings = baseline.settings;
                reply(baseline, initial_settings, None);
                if restore {
                    let named = receive(next(&mut requests).await);
                    assert_eq!(serde_json::to_value(&named).unwrap()["presetID"], "clearOffice");
                    assert_eq!(named.settings, initial_settings);
                    reply(named, initial_settings, None);
                }
            }
            input.send(ViewerCommand::VideoScenario(VideoScenario::DesignGradient)).unwrap();
            let gradient = receive(next(&mut requests).await);
            assert_eq!(serde_json::to_value(&gradient).unwrap()["presetID"].as_str(), modern.then_some("designGradient"));
            assert_eq!(gradient.codec, modern.then_some(VideoCodec::Hevc));
            assert_eq!(gradient.main10_decode_color_v1.is_some(), modern);
            assert_eq!(gradient.chroma_subsampling, None);
            let applied = if modern { ceiling } else { StreamSettings::new(3840, 30, 12) };
            assert_eq!(gradient.settings, applied);
            reply(gradient, applied, None);
            assert_eq!(outcomes.recv().await, Some((initial, Some(VideoScenario::DesignGradient), true)));

            refresh.store(30, std::sync::atomic::Ordering::Relaxed);
            input.send(ViewerCommand::VideoScenario(VideoScenario::HighRefresh)).unwrap();
            let motion = receive(next(&mut requests).await);
            assert_eq!(motion.settings, if modern { StreamSettings::new(1920, 30, 20) } else { StreamSettings::new(1920, 30, 12) });
            assert!(motion.main10_decode_color_v1.is_none());
            reply(motion, applied, Some("synthetic encoder refusal"));
            assert_eq!(outcomes.recv().await, Some((initial, Some(VideoScenario::DesignGradient), false)));

            let custom = StreamSettings::new(1280, 30, 4);
            input.send(ViewerCommand::SessionQuality { settings: custom, preset: None }).unwrap();
            let requested = receive(next(&mut requests).await);
            let applied_custom = requested.settings;
            reply(requested, applied_custom, None);
            assert_eq!(outcomes.recv().await, Some((custom, None, true)));
            input.send(ViewerCommand::Quality(initial)).unwrap();
            let rejected = receive(next(&mut requests).await);
            reply(rejected, applied_custom, Some("synthetic refusal"));
            assert_eq!(outcomes.recv().await, Some((custom, None, false)));

            input.send(ViewerCommand::VideoScenario(VideoScenario::ClearOffice)).unwrap();
            let office = receive(next(&mut requests).await);
            assert!(office.main10_decode_color_v1.is_none());
            input.send(ViewerCommand::Disconnect).unwrap();
            // The office request intentionally never receives a result.
        };
        let attempt = Attempt::new(initial, commands).with_confirmed_quality(initial, restore.then_some(VideoScenario::ClearOffice));
        let (end, ()) =
            tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run_attempt(viewer, incoming, &mut platform, attempt, acks), exchange) })
                .await
                .unwrap();
        assert!(end.local_stop);
        assert!(outcomes.try_recv().is_err());
    }
}

#[tokio::test]
async fn an_unknown_profile_is_retried_once_and_playback_and_manual_changes_continue_in_h264() {
    check_named_codec_fallback(VideoCodec::Hevc, false).await;
}

#[tokio::test]
async fn a_decoder_failure_requests_h264_and_preserves_manual_quality() {
    check_named_codec_fallback(VideoCodec::Hevc, true).await;
}

#[tokio::test]
async fn av1_reconnect_renegotiates_and_decode_failure_falls_back() {
    for _ in 0..2 {
        check_named_codec_fallback(VideoCodec::Av1, true).await;
    }
}

async fn check_named_codec_fallback(codec: VideoCodec, decoder_failure: bool) {
    struct ReceivingViewer(mpsc::UnboundedSender<VideoCodec>, VideoCodec);
    impl ViewerPlatform for ReceivingViewer {
        fn video_capabilities(&self) -> ViewerVideoCapabilities {
            let mut caps = ViewerVideoCapabilities::default();
            caps.decoders.push(DecoderCapability { codec: self.1, maximum_megabits: 100, maximum_frame_rate: 60 });
            caps
        }
        fn video(&mut self, packet: VideoPacket) -> Result<()> {
            self.0.send(packet.codec).unwrap();
            Ok(())
        }
        fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
            unreachable!()
        }
        fn event(&mut self, _: ViewerEvent) {}
    }
    let (client, server) = tokio::io::duplex(4096);
    let (viewer, incoming) = peer::spawn(client, PeerConfig::default());
    let (host, mut requests) = peer::spawn(server, PeerConfig::default());
    let (control, commands) = mpsc::unbounded_channel();
    let (acks, receivers) = mpsc::unbounded_channel();
    let (pictures, mut decoded) = mpsc::unbounded_channel();
    let mut platform = ReceivingViewer(pictures, codec);
    let desired = StreamSettings::new(3840, 60, 30);
    let limit = StreamSettings::new(1920, 30, 12);
    let reply = |id: Uuid, codec: &str, settings| {
        Message::json(
            MessageKind::StreamSettingsResult,
            &serde_json::json!({
                "id":id,"codec":codec,"state":{"settings":settings,"width":640,"height":360}
            }),
        )
        .unwrap()
    };
    let exchange = async {
        let hello = serde_json::json!({"version":1,"name":"host","width":640,"height":360,
            "settings":limit,"maximumVideoSettings":limit,"canControl":false,
            "hevcVideoV1":codec == VideoCodec::Hevc,"av1VideoV1":codec == VideoCodec::Av1,"liveSettings":true,"initialStreamNegotiationV1":true,
            "extendedVideoSettings":true,"highRefreshVideoSettings":true});
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        let initial: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
        assert_eq!((initial.codec, initial.settings), (Some(codec), limit));
        control.send(ViewerCommand::Quality(StreamSettings::new(1280, 60, 30))).unwrap();
        if decoder_failure {
            if codec == VideoCodec::Av1 {
                let data = include_bytes!("../../../../android/app/src/main/res/raw/viewer_av1_probe.obu");
                let mut assembler = crate::video::FrameAssembler::new(codec);
                let mut frame = assembler.assemble(data).unwrap().unwrap();
                // Damage the coded picture while retaining the OBU envelope, as a
                // decoder failure happens after a packet has passed wire validation.
                frame.avcc[6..].fill(0);
                let packet = VideoPacket::from_encoded(1, frame);
                host.send(&Message::new(MessageKind::Video, packet.encode().unwrap())).unwrap();
                assert_eq!(decoded.recv().await, Some(codec));
            }
            let failure = if codec == VideoCodec::Av1 { DecodeReceipt::Av1Failed } else { DecodeReceipt::HevcFailed };
            acks.send(failure).unwrap();
        } else {
            host.send(&reply(initial.id, "future-profile", limit)).unwrap();
        }
        let fallback: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
        assert_eq!(fallback.codec, Some(VideoCodec::H264));
        assert_ne!(initial.id, fallback.id);
        // A result for the retired ID must not cancel the H.264 request.
        host.send(&reply(initial.id, "future-profile", limit)).unwrap();
        host.send(&reply(fallback.id, "h264", fallback.settings)).unwrap();
        let packet =
            VideoPacket::h264(1, EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67], pps: vec![0x68], avcc: vec![0, 0, 0, 1, 0x65] });
        host.send(&Message::new(MessageKind::Video, packet.encode().unwrap())).unwrap();
        assert_eq!(decoded.recv().await, Some(VideoCodec::H264));
        let manual = StreamSettings::new(1920, 15, 8);
        control.send(ViewerCommand::Quality(manual)).unwrap();
        loop {
            let request: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
            assert_eq!(request.codec, None);
            if request.settings == manual {
                break;
            }
            // A click racing the first fallback reply can be queued until its acknowledgement.
            assert_eq!(request.settings, StreamSettings::new(1280, 30, 12));
            host.send(&reply(request.id, "h264", request.settings)).unwrap();
        }
        control.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) =
        tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut platform, desired, commands, receivers), exchange) })
            .await
            .unwrap();
    assert!(end.local_stop);
}

struct Observer(mpsc::UnboundedSender<ViewerEvent>, bool);
impl ViewerPlatform for Observer {
    fn session_capabilities(&self) -> &[SessionCapability] {
        &[SessionCapability::QualityPreset, SessionCapability::InputBlockNotice]
    }
    fn tracks_tool_replies(&self) -> bool {
        self.1
    }
    fn video(&mut self, _: VideoPacket) -> Result<()> {
        unreachable!()
    }
    fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
        unreachable!()
    }
    fn event(&mut self, event: ViewerEvent) {
        self.0.send(event).unwrap();
    }
}

#[tokio::test]
async fn unknown_block_reason_is_ignored_before_a_known_notice_on_the_same_connection() {
    let (left, right) = tokio::io::duplex(8192);
    let (host, mut requests) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (input, commands) = mpsc::unbounded_channel();
    let (_decoder, acks) = mpsc::unbounded_channel();
    let (notices, mut events) = mpsc::unbounded_channel();
    let mut observer = Observer(notices, true);
    let quality = StreamSettings::new(1920, 30, 8);
    let exchange = async {
        let hello = serde_json::json!({"version":1,"name":"host","width":1280,"height":720,"settings":quality,"canControl":true,
            "capabilityNegotiationV1":true,"controlStatusUpdates":true});
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        assert!(matches!(events.recv().await.unwrap(), ViewerEvent::Connected { .. }));
        let offer = next(&mut requests).await;
        assert_eq!(offer.kind, MessageKind::CapabilityOffer);
        let mut caps = SessionCapabilities::host(true, &[SessionCapability::InputBlockNotice]);
        host.send(&caps.receive(&offer.payload).unwrap().unwrap()).unwrap();
        for reason in [255, 1] {
            host.send(&Message::new(MessageKind::InputBlockNotice, vec![reason])).unwrap();
            host.send(&Message::json(MessageKind::ControlStatus, &ControlStatus { can_control: true }).unwrap()).unwrap();
            let mut count = 0;
            loop {
                match events.recv().await.unwrap() {
                    ViewerEvent::Control(true) => break,
                    ViewerEvent::InputBlockedByElevatedWindow => count += 1,
                    _ => {}
                }
            }
            assert_eq!(count, usize::from(reason == 1));
        }
        input.send(ViewerCommand::Disconnect).unwrap();
    };
    tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
        .await
        .unwrap();
}

#[tokio::test]
async fn preset_selection_sends_explicit_settings_and_a_negotiated_tag() {
    for negotiated in [false, true] {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut requests) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let mut observer = Observer(notices, true);
        let quality = StreamSettings::new(1920, 30, 8);
        let preset = StreamSettings::new(1280, 30, 3);
        let exchange = async {
            let hello = serde_json::json!({
                "version": 1, "name": "host", "width": 1280, "height": 720,
                "settings": quality, "canControl": true, "liveSettings": true,
                "capabilityNegotiationV1": negotiated, "controlStatusUpdates": true
            });
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            assert!(matches!(events.recv().await.unwrap(), ViewerEvent::Connected { .. }));
            if negotiated {
                let offer = next(&mut requests).await;
                assert_eq!(offer.kind, MessageKind::CapabilityOffer);
                let mut caps = SessionCapabilities::host(true, &[SessionCapability::QualityPreset]);
                host.send(&caps.receive(&offer.payload).unwrap().unwrap()).unwrap();
                host.send(&Message::json(MessageKind::ControlStatus, &ControlStatus { can_control: true }).unwrap()).unwrap();
                while !matches!(events.recv().await.unwrap(), ViewerEvent::Control(true)) {}
            }
            input.send(ViewerCommand::QualityPreset(preset, "dataSaver".into())).unwrap();
            loop {
                let request = next(&mut requests).await;
                if request.kind == MessageKind::StreamSettingsRequest {
                    let json: serde_json::Value = request.read_json().unwrap();
                    assert_eq!(json["settings"], serde_json::to_value(preset).unwrap());
                    assert_eq!(json["presetID"].as_str(), negotiated.then_some("dataSaver"));
                    break;
                }
            }
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
            .await
            .unwrap();
    }
}

#[tokio::test]
async fn system_actions_are_sent_only_when_advertised() {
    let (left, right) = tokio::io::duplex(8192);
    let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (input, commands) = mpsc::unbounded_channel();
    let (_decoder, acks) = mpsc::unbounded_channel();
    let (notices, mut events) = mpsc::unbounded_channel();
    let mut observer = Observer(notices, true);
    let quality = StreamSettings::new(1920, 30, 8);
    let exchange = async {
        let hello = serde_json::json!({
            "version": 1, "name": "host", "width": 1280, "height": 720,
            "settings": quality, "canControl": true, "desktopActionsV1": true, "lockScreenActionV1": true
        });
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        assert!(matches!(
            events.recv().await.unwrap(),
            ViewerEvent::Connected { lock_screen_action: true, restart_system: false, shut_down_system: false, .. }
        ));
        input.send(ViewerCommand::DesktopAction(RemoteDesktopAction::RestartSystem)).unwrap();
        input.send(ViewerCommand::DesktopAction(RemoteDesktopAction::ShutDownSystem)).unwrap();
        let lock = DesktopActionRequest { id: Uuid::new_v4(), action: RemoteDesktopAction::LockScreen };
        input.send(ViewerCommand::DesktopRequest(lock.clone())).unwrap();
        let request: DesktopActionRequest = next(&mut from_viewer).await.read_json().unwrap();
        assert_eq!(request, lock);
        let response = DesktopActionResult::new(request.id, None);
        host.send(&Message::json(MessageKind::DesktopActionResult, &response).unwrap()).unwrap();
        loop {
            if let ViewerEvent::DesktopAction(result) = events.recv().await.unwrap()
                && result.id == request.id
            {
                assert_eq!(result.power_outcome(), Some(DesktopPowerOutcome::Unconfirmed));
                break;
            }
        }
        input.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) =
        tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
            .await
            .unwrap();
    assert!(end.local_stop);
}

#[tokio::test]
async fn show_desktop_requires_its_own_host_capability() {
    for (platform, supported) in [(None, false), (Some("windows"), true)] {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let mut observer = Observer(notices, true);
        let quality = StreamSettings::new(1920, 30, 8);
        let exchange = async {
            let mut hello = serde_json::json!({
                "version": 1, "name": "host", "width": 1280, "height": 720,
                "settings": quality, "canControl": true, "desktopActionsV1": true
            });
            if let Some(platform) = platform {
                hello["hostPlatform"] = platform.into();
                hello["showDesktopV1"] = supported.into();
            }
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            let ViewerEvent::Connected { desktop_actions, show_desktop, host_platform, .. } = events.recv().await.unwrap() else {
                panic!("expected a connected viewer");
            };
            assert!(desktop_actions);
            assert_eq!(show_desktop, supported);
            assert_eq!(host_platform.as_deref(), platform);
            input.send(ViewerCommand::DesktopAction(RemoteDesktopAction::ShowDesktop)).unwrap();
            if supported {
                let desktop: DesktopActionRequest = next(&mut from_viewer).await.read_json().unwrap();
                assert_eq!(desktop.action, RemoteDesktopAction::ShowDesktop);
                let reply = DesktopActionResult::new(desktop.id, None);
                host.send(&Message::json(MessageKind::DesktopActionResult, &reply).unwrap()).unwrap();
            }
            loop {
                if let ViewerEvent::DesktopAction(result) = events.recv().await.unwrap() {
                    assert_eq!(result.error.is_none(), supported);
                    break;
                }
            }
            input.send(ViewerCommand::DesktopAction(RemoteDesktopAction::MissionControl)).unwrap();
            let windows: DesktopActionRequest = next(&mut from_viewer).await.read_json().unwrap();
            assert_eq!(windows.action, RemoteDesktopAction::MissionControl);
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) =
            tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
                .await
                .unwrap();
        assert!(end.local_stop);
    }
}

#[tokio::test]
async fn a_viewer_without_reply_tracking_can_send_continuous_ime_text() {
    let (left, right) = tokio::io::duplex(8192);
    let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (input, commands) = mpsc::unbounded_channel();
    let (_decoder, acks) = mpsc::unbounded_channel();
    let (notices, mut events) = mpsc::unbounded_channel();
    let mut observer = Observer(notices, false);
    let quality = StreamSettings::new(1920, 30, 8);
    let exchange = async {
        let hello = serde_json::json!({
            "version": 1, "name": "synthetic", "width": 1280, "height": 720,
            "settings": quality, "canControl": true, "typeTextV1": true
        });
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        assert!(matches!(events.recv().await.unwrap(), ViewerEvent::Connected { .. }));
        for text in ["甲", "乙"] {
            input.send(ViewerCommand::TypeText { text: text.into(), submit_return: false }).unwrap();
        }
        for text in ["甲", "乙"] {
            let request: TypeTextRequest = next(&mut from_viewer).await.read_json().unwrap();
            assert_eq!(request.text, text);
        }
        input.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) =
        tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
            .await
            .unwrap();
    assert!(end.local_stop);
}

#[tokio::test(start_paused = true)]
async fn tool_receipts_match_the_active_request_and_revocation_stops_new_commands() {
    let (left, right) = tokio::io::duplex(8192);
    let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig { heartbeat: Duration::from_millis(10), ..PeerConfig::default() });
    let (input, commands) = mpsc::unbounded_channel();
    let (_decoder, acks) = mpsc::unbounded_channel();
    let (notices, mut events) = mpsc::unbounded_channel();
    let mut observer = Observer(notices, true);
    let quality = StreamSettings::new(1920, 30, 8);
    let exchange = async {
        let hello = serde_json::json!({
            "version": 1, "name": "synthetic", "width": 1280, "height": 720,
            "settings": quality, "canControl": true, "controlStatusUpdates": true,
            "desktopActionsV1": true, "restartSystemV1": true, "typeTextV1": true
        });
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        assert!(matches!(events.recv().await.unwrap(), ViewerEvent::Connected { .. }));
        assert_eq!(next(&mut from_viewer).await.kind, MessageKind::ControlStatus);
        input.send(ViewerCommand::TypeText { text: "AZ".into(), submit_return: false }).unwrap();
        let typed: TypeTextRequest = next(&mut from_viewer).await.read_json().unwrap();
        input.send(ViewerCommand::CancelTypeText).unwrap();
        let cancel: TypeTextRequest = next(&mut from_viewer).await.read_json().unwrap();
        assert_eq!(cancel, TypeTextRequest::cancel(typed.id));

        let mut receipt = TypeTextResult { id: Uuid::new_v4(), typed_count: 0, cancelled: false, error: None };
        host.send(&Message::json(MessageKind::TypeTextResult, &receipt).unwrap()).unwrap();
        receipt.id = typed.id;
        receipt.cancelled = true;
        receipt.typed_count = 1;
        host.send(&Message::json(MessageKind::TypeTextResult, &receipt).unwrap()).unwrap();
        loop {
            if let ViewerEvent::TypeTextResult(result) = events.recv().await.unwrap() {
                assert_eq!(result, receipt);
                break;
            }
        }

        host.send(&Message::json(MessageKind::ControlStatus, &ControlStatus { can_control: false }).unwrap()).unwrap();
        loop {
            if let ViewerEvent::Control(can_control) = events.recv().await.unwrap() {
                assert!(!can_control);
                break;
            }
        }
        // Allow a heartbeat result to queue before the local action rejection.
        tokio::time::sleep(Duration::from_millis(20)).await;
        input.send(ViewerCommand::DesktopAction(RemoteDesktopAction::RestartSystem)).unwrap();
        loop {
            if let ViewerEvent::DesktopAction(result) = events.recv().await.unwrap() {
                assert_eq!(result.power_outcome(), Some(DesktopPowerOutcome::Denied));
                break;
            }
        }
        assert!(tokio::time::timeout(Duration::from_millis(100), next(&mut from_viewer)).await.is_err());
        input.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) =
        tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
            .await
            .unwrap();
    assert!(end.local_stop);
}

#[tokio::test]
async fn pointer_capabilities_are_independent_and_sequence_numbers_follow_wire_order() {
    use crate::messages::{InputKind, ScrollPhase};
    for (supported, gestures) in [(false, false), (false, true), (true, false), (true, true)] {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let mut observer = Observer(notices, true);
        let quality = StreamSettings::new(1920, 30, 8);
        let exchange = async {
            let mut hello = serde_json::json!({"version":1,"name":"host","width":1280,"height":720,"settings":quality,"canControl":true});
            if supported {
                hello["relativeMouseV1"] = serde_json::Value::Bool(true);
            }
            if gestures {
                hello["trackpadGesturesV1"] = serde_json::Value::Bool(true);
            }
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            assert!(
                matches!(events.recv().await.unwrap(), ViewerEvent::Connected{relative_mouse,trackpad_gestures,..} if relative_mouse==supported && trackpad_gestures==gestures)
            );
            let mut relative = RemoteInput::new(InputKind::Move).at_current_pointer();
            relative.pointer_delta_x = Some(3.0);
            relative.pointer_delta_y = Some(-4.0);
            input.send(ViewerCommand::Input(relative)).unwrap();
            input.send(ViewerCommand::ReleaseInput).unwrap();
            input.send(ViewerCommand::Input(RemoteInput::new(InputKind::Down))).unwrap();
            if supported {
                let movement: RemoteInput = next(&mut from_viewer).await.read_json().unwrap();
                assert_eq!((movement.pointer_sequence, movement.relative_mouse), (Some(1), Some(true)));
            }
            assert_eq!(next(&mut from_viewer).await.kind, MessageKind::ReleaseInput);
            let absolute: RemoteInput = next(&mut from_viewer).await.read_json().unwrap();
            assert_eq!((absolute.kind, absolute.relative_mouse, absolute.pointer_sequence), (InputKind::Down, None, Some(if supported { 2 } else { 1 })));
            input.send(ViewerCommand::Input(RemoteInput::new(InputKind::SmartMagnify))).unwrap();
            let mut scroll = RemoteInput::new(InputKind::Scroll);
            scroll.delta_y = -0.75;
            scroll.scroll_phase = Some(ScrollPhase::Changed);
            input.send(ViewerCommand::Input(scroll)).unwrap();
            if gestures {
                let smart: RemoteInput = next(&mut from_viewer).await.read_json().unwrap();
                assert_eq!(smart.kind, InputKind::SmartMagnify);
            }
            let scroll: RemoteInput = next(&mut from_viewer).await.read_json().unwrap();
            assert_eq!((scroll.kind, scroll.delta_y, scroll.scroll_phase), (InputKind::Scroll, -0.75, Some(ScrollPhase::Changed)));
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) =
            tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run(viewer, incoming, &mut observer, quality, commands, acks), exchange) })
                .await
                .unwrap();
        assert!(end.local_stop);
    }
}

#[tokio::test(start_paused = true)]
async fn cancelled_and_expired_input_status_cannot_be_assigned_to_a_later_press() {
    let (left, right) = tokio::io::duplex(64 * 1024);
    let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
    host.order_input_echoes(MessageKind::Ping);
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (input, commands) = mpsc::unbounded_channel();
    let (_decoder, acks) = mpsc::unbounded_channel();
    let (notices, mut events) = mpsc::unbounded_channel();
    let mut observer = Observer(notices, true);
    let quality = StreamSettings::new(1920, 30, 8);
    let session = run(viewer, incoming, &mut observer, quality, commands, acks);
    let exchange = async {
        let hello = serde_json::json!({"version":1,"name":"host","width":1280,"height":720,"settings":quality,"canControl":true,"inputActions":true});
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        assert!(matches!(events.recv().await.unwrap(), ViewerEvent::Connected { input_actions: true, .. }));
        let press = || input.send(ViewerCommand::Input(crate::messages::InputAction::ToggleCapsLock.remote_input())).unwrap();
        let status = |text: &str| {
            let feedback = InputFeedback { message: text.into(), caps_locked: true };
            host.send(&Message::json(MessageKind::InputStatus, &feedback).unwrap()).unwrap();
            feedback
        };
        for expire in [false, true] {
            press();
            assert_eq!(next(&mut from_viewer).await.kind, MessageKind::Input);
            press();
            input.send(ViewerCommand::RequestClipboard).unwrap();
            assert_eq!(next(&mut from_viewer).await.kind, MessageKind::RequestClipboard, "the second action waits for feedback");
            if expire {
                tokio::time::advance(INPUT_REPLY_TIMEOUT).await;
                loop {
                    match events.recv().await.unwrap() {
                        ViewerEvent::InputActionTimeout => break,
                        ViewerEvent::RoundTrip(_) => {}
                        other => panic!("expected input timeout, got {other:?}"),
                    }
                }
            } else {
                input.send(ViewerCommand::ReleaseInput).unwrap();
            }
            assert_eq!(next(&mut from_viewer).await.kind, MessageKind::ReleaseInput);
            let fence = next(&mut from_viewer).await;
            assert_eq!(fence.kind, MessageKind::Ping);
            press();
            assert_eq!(next(&mut from_viewer).await.kind, MessageKind::Input);
            if expire {
                host.send(&Message::new(MessageKind::Pong, input_echo(1).to_vec())).unwrap();
            }
            status("过期");
            host.send(&Message::new(MessageKind::Pong, fence.payload)).unwrap();
            let current = status("当前");
            loop {
                match events.recv().await.unwrap() {
                    ViewerEvent::InputStatus(actual) => {
                        assert_eq!(actual, current);
                        break;
                    }
                    ViewerEvent::RoundTrip(_) => {}
                    other => panic!("unexpected input feedback: {other:?}"),
                }
            }
        }
        input.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) = tokio::time::timeout(Duration::from_secs(20), async { tokio::join!(session, exchange) }).await.unwrap();
    assert!(end.local_stop);
}

#[tokio::test(start_paused = true)]
async fn pause_and_resume_require_a_matching_reply_even_while_heartbeats_continue() {
    for missing in [Some(true), Some(false), None] {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (input, commands) = mpsc::unbounded_channel();
        let (_decoder, acks) = mpsc::unbounded_channel();
        let (notices, mut events) = mpsc::unbounded_channel();
        let mut observer = Observer(notices, true);
        let quality = StreamSettings::new(1920, 30, 8);
        let session = run(viewer, incoming, &mut observer, quality, commands, acks);
        let exchange = async {
            let hello = serde_json::json!({"version":1,"name":"host","width":1280,"height":720,"settings":quality,"canControl":true,"sessionPause":true});
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            assert!(matches!(events.recv().await.unwrap(), ViewerEvent::Connected { session_pause: true, .. }));
            let press = || input.send(ViewerCommand::Input(RemoteInput::new(crate::messages::InputKind::KeyDown))).unwrap();
            for paused in [true, false] {
                input.send(ViewerCommand::Pause(paused)).unwrap();
                let message = next(&mut from_viewer).await;
                assert_eq!(message.kind, MessageKind::SessionPauseRequest);
                let request: SessionPauseRequest = message.read_json().unwrap();
                assert_eq!(request.paused, paused);
                let wrong = missing == Some(paused);
                let result = SessionPauseResult { id: if wrong { Uuid::new_v4() } else { request.id }, paused, error: None };
                host.send(&Message::json(MessageKind::SessionPauseResult, &result).unwrap()).unwrap();
                if wrong {
                    tokio::time::sleep(PAUSE_REPLY_TIMEOUT - Duration::from_secs(1)).await;
                    press();
                    input.send(ViewerCommand::Pause(!paused)).unwrap();
                    input.send(ViewerCommand::ReleaseInput).unwrap();
                    assert_eq!(next(&mut from_viewer).await.kind, MessageKind::ReleaseInput);
                    return;
                }
                while !matches!(events.recv().await.unwrap(), ViewerEvent::Paused { paused: current, error: None } if current == paused) {}
            }
            tokio::time::sleep(PAUSE_REPLY_TIMEOUT + Duration::from_secs(1)).await;
            press();
            assert_eq!(next(&mut from_viewer).await.kind, MessageKind::Input);
            input.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) = tokio::time::timeout(Duration::from_secs(25), async { tokio::join!(session, exchange) }).await.unwrap();
        if missing.is_some() {
            assert!(end.reason.contains("暂停或恢复画面超时"), "{}", end.reason);
            assert!(end.should_retry(true));
            assert!(!end.should_retry(false));
        } else {
            assert!(end.local_stop);
        }
    }
}

#[tokio::test(start_paused = true)]
async fn a_display_timeout_keeps_the_session_and_ignores_the_late_result() {
    let (left, right) = tokio::io::duplex(64 * 1024);
    let (host, mut from_viewer) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (input, commands) = mpsc::unbounded_channel();
    let (_decoder, acks) = mpsc::unbounded_channel();
    let (notices, mut events) = mpsc::unbounded_channel();
    let mut observer = Observer(notices, true);
    let quality = StreamSettings::new(1920, 30, 8);
    let session = run(viewer, incoming, &mut observer, quality, commands, acks);
    let exchange = async {
        let screens = vec![RemoteDisplayInfo::new(1, "主屏", 1280, 720, true), RemoteDisplayInfo::new(2, "副屏", 720, 1280, false)];
        let hello = serde_json::json!({"version":1,"name":"host","width":1280,"height":720,"settings":quality,
            "canControl":true,"displaySwitchingV1":true,"inputActions":true});
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        assert_eq!(DisplayControl::read(&next(&mut from_viewer).await).unwrap(), DisplayControl::Subscribe);
        let updated = DisplayControl::State {
            displays: screens.clone(),
            selected: 1,
            video_state: Some(VideoStreamState { canvas_generation: None, canvas_binding: None, settings: quality, width: 1280, height: 720 }),
        }
        .message()
        .unwrap();
        host.send(&updated).unwrap();
        while !matches!(events.recv().await.unwrap(), ViewerEvent::Displays { selected: Some(1), revision: 0, .. }) {}
        host.send(&updated).unwrap();
        while !matches!(events.recv().await.unwrap(), ViewerEvent::Displays { selected: Some(1), revision: 1, .. }) {}
        input.send(ViewerCommand::SelectDisplay(2)).unwrap();
        assert_eq!(next(&mut from_viewer).await.kind, MessageKind::ReleaseInput);
        let DisplayControl::Select { id, .. } = DisplayControl::read(&next(&mut from_viewer).await).unwrap() else { panic!("expected a display request") };
        while !matches!(events.recv().await.unwrap(), ViewerEvent::Displays { pending: Some(2), .. }) {}
        input.send(ViewerCommand::Input(crate::messages::InputAction::SwitchInputSource.remote_input())).unwrap();
        input.send(ViewerCommand::Input(RemoteInput::new(crate::messages::InputKind::KeyDown))).unwrap();
        input.send(ViewerCommand::RequestClipboard).unwrap();
        assert_eq!(next(&mut from_viewer).await.kind, MessageKind::RequestClipboard);
        tokio::time::advance(Duration::from_secs(15)).await;
        while !matches!(events.recv().await.unwrap(), ViewerEvent::Displays { selected: Some(1), pending: None, error: Some(_), .. }) {}
        host.send(
            &DisplayControl::Result {
                id,
                selected: 2,
                displays: screens.clone(),
                video_state: VideoStreamState { canvas_generation: None, canvas_binding: None, settings: quality, width: 720, height: 1280 },
                error: None,
            }
            .message()
            .unwrap(),
        )
        .unwrap();
        host.send(&DisplayControl::State { displays: screens, selected: 1, video_state: None }.message().unwrap()).unwrap();
        loop {
            match events.recv().await.unwrap() {
                ViewerEvent::Displays { selected: Some(1), revision: 1, .. } => break,
                ViewerEvent::RoundTrip(_) => {}
                unexpected => panic!("late display result changed the viewer: {unexpected:?}"),
            }
        }
        input.send(ViewerCommand::SelectDisplay(2)).unwrap();
        assert_eq!(next(&mut from_viewer).await.kind, MessageKind::ReleaseInput);
        let DisplayControl::Select { id: retry, .. } = DisplayControl::read(&next(&mut from_viewer).await).unwrap() else {
            panic!("expected a second request")
        };
        assert_ne!(id, retry);
        input.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) = tokio::time::timeout(Duration::from_secs(40), async { tokio::join!(session, exchange) }).await.unwrap();
    assert!(end.local_stop);
}

#[tokio::test]
async fn a_queued_host_ending_survives_a_concurrent_decoder_failure() {
    let (stream, _other) = tokio::io::duplex(4096);
    let (peer, _transport) = peer::spawn(stream, PeerConfig::default());
    let (events, incoming) = mpsc::channel(4);
    let quality = StreamSettings::new(1920, 30, 8);
    let hello = serde_json::json!({"version": 1, "name": "host", "width": 640, "height": 360,
        "settings": quality, "canControl": false, "sessionTerminationV1": true});
    let (_controls, commands) = mpsc::unbounded_channel();
    let (_decoder, acknowledgements) = mpsc::unbounded_channel();
    let termination = SessionTermination { operation: TerminationOperation::Ended, desktop: None };
    events.try_send(PeerEvent::Message(Message::json(MessageKind::Hello, &hello).unwrap())).unwrap();
    let packet = VideoPacket::h264(1, EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67], pps: vec![0x68], avcc: vec![0, 0, 0, 1, 0x65] });
    events.try_send(PeerEvent::Message(Message::new(MessageKind::Video, packet.encode().unwrap()))).unwrap();
    events.try_send(PeerEvent::Message(Message::json(MessageKind::SessionTermination, &termination).unwrap())).unwrap();

    #[derive(Default)]
    struct FailedDecoder(usize);
    impl ViewerPlatform for FailedDecoder {
        fn host_ended(&mut self) {
            self.0 += 1;
        }
        fn video(&mut self, _: VideoPacket) -> Result<()> {
            Err(DeskError::platform("解码已停止"))
        }
        fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
            unreachable!()
        }
        fn event(&mut self, _: ViewerEvent) {}
    }
    let mut decoder = FailedDecoder::default();
    let end = run(peer, incoming, &mut decoder, quality, commands, acknowledgements).await;
    assert_eq!(decoder.0, 1);
    assert!(end.host_ended);
    assert!(!end.retryable);
    assert_eq!(end.reason, HOST_ENDED_REASON);
}

#[tokio::test]
async fn authenticated_audio_datagrams_and_reliable_frames_feed_the_same_requested_playback_epoch() {
    use crate::audio::{AudioControl, AudioEncoder, AudioState, INTERLEAVED_SAMPLES};
    use crate::audio_session::{PlaybackEvent, PlaybackWorker};
    use std::num::NonZeroU32;

    struct Output(Option<tokio::sync::oneshot::Sender<PlaybackWorker>>);
    impl ViewerPlatform for Output {
        fn supports_audio_playback(&self) -> bool {
            true
        }
        fn start_audio_playback(&mut self, _: NonZeroU32, paused: bool) -> Result<AudioPlayback> {
            let (handle, worker) = AudioPlayback::channel(paused);
            assert!(self.0.take().unwrap().send(worker).is_ok());
            Ok(handle)
        }
        fn event(&mut self, _: ViewerEvent) {}
        fn video(&mut self, _: VideoPacket) -> Result<()> {
            unreachable!()
        }
        fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
            unreachable!()
        }
    }

    let address = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let mut path = DatagramPath::new(Some(address));
    let (left, right) = tokio::io::duplex(64 * 1024);
    let (host, mut messages) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (controls, queue) = mpsc::unbounded_channel();
    let (_decoder, acknowledgements) = mpsc::unbounded_channel();
    let (output, worker) = tokio::sync::oneshot::channel();
    let mut platform = Output(Some(output));
    let quality = StreamSettings::new(1920, 30, 8);
    let session = Attempt::new(quality, queue).with_datagrams(address).run(viewer, incoming, &mut platform, acknowledgements);
    let exchange = async {
        let hello = serde_json::json!({"version":1,"name":"host","width":640,"height":360,"settings":quality,"canControl":false,"remoteAudioV1":true,"mediaTransportV1":true});
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        let request = MediaControl::read(&next(&mut messages).await).unwrap();
        assert_eq!(request.datagram_audio, Some(true));
        let mut media = HostMedia::default();
        media.set_udp_available(true);
        let Some(HostMediaEvent::Send(mut offer)) = media.control(&request, false).unwrap().pop() else { panic!("expected offer") };
        offer.datagram_audio = Some(true);
        assert!(path.offer(&offer, true));
        host.send(&offer.message().unwrap()).unwrap();
        assert!(matches!(path.next().await, PathEvent::Verified));
        controls.send(ViewerCommand::RemoteAudio(true)).unwrap();
        let id = loop {
            let message = next(&mut messages).await;
            if message.kind == MessageKind::AudioControl {
                let AudioControl::Request { request_id, enabled: true, .. } = AudioControl::read(&message).unwrap() else { panic!("expected audio enable") };
                break request_id;
            }
        };
        let epoch = NonZeroU32::new(15).unwrap();
        let state = AudioState::Enabled { epoch, magic_cookie: None, redundant_opus: true, layout: crate::audio::AudioLayout::Stereo };
        host.send(&AudioControl::Status { request_id: Some(id), state }.message().unwrap()).unwrap();
        let mut worker = worker.await.unwrap();
        worker.events.send(PlaybackEvent::Ready).await.unwrap();
        let mut codec = AudioEncoder::new(epoch, true).unwrap();
        let earlier = AudioEncoder::new(NonZeroU32::new(14).unwrap(), false).unwrap().encode(&[0.0; INTERLEAVED_SAMPLES]).unwrap();
        assert!(path.send(earlier.datagram()));
        let first = codec.encode(&[0.0; INTERLEAVED_SAMPLES]).unwrap();
        assert!(path.send(first.datagram()));
        assert_eq!(worker.packets.recv().await.unwrap(), first);
        let next_frame = codec.encode(&[0.0; INTERLEAVED_SAMPLES]).unwrap();
        host.send(&next_frame.message()).unwrap();
        assert_eq!(worker.packets.recv().await.unwrap(), next_frame);
        assert!(path.send(vec![audio::DATAGRAM_KIND, 0]));
    };
    let (end, ()) = tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(session, exchange) }).await.unwrap();
    assert!(end.reason.contains("远端音频数据包长度无效"));
}

#[tokio::test]
async fn the_viewer_repairs_a_missing_keyframe_fragment_and_falls_back_when_dtls_stops() {
    use crate::media::HostFrame;
    use crate::media::fragment::RepairCache;

    struct Output(mpsc::UnboundedSender<VideoPacket>);
    impl ViewerPlatform for Output {
        fn video(&mut self, _: VideoPacket) -> Result<()> {
            unreachable!()
        }
        fn media_video(&mut self, packet: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
            self.0.send(packet).unwrap();
            Ok(())
        }
        fn event(&mut self, _: ViewerEvent) {}
    }

    async fn feedback(path: &mut DatagramPath, kind: FeedbackKind, frame_id: u64) -> MediaFeedback {
        loop {
            let PathEvent::Record(4, bytes) = path.next().await else { panic!("the verified datagram path closed") };
            let feedback = MediaFeedback::decode(&bytes[1..]).unwrap();
            if feedback.kind == kind && feedback.header.frame_id == frame_id {
                return feedback;
            }
        }
    }

    let address = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let mut path = DatagramPath::new(Some(address));
    let (left, right) = tokio::io::duplex(64 * 1024);
    let (host, mut messages) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (commands, queue) = mpsc::unbounded_channel();
    let (decoder, acknowledgements) = mpsc::unbounded_channel();
    let (output, mut pictures) = mpsc::unbounded_channel();
    let mut platform = Output(output);
    let quality = StreamSettings::new(1920, 30, 8);
    let session = Attempt::new(quality, queue).with_datagrams(address).run(viewer, incoming, &mut platform, acknowledgements);
    let exchange = async {
        let hello = serde_json::json!({"version":1, "name":"host", "width":640, "height":360, "settings":quality, "canControl":false, "mediaTransportV1":true});
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        let request = MediaControl::read(&next(&mut messages).await).unwrap();
        assert_eq!(request.marked_repairs, Some(true));
        let mut media = HostMedia::default();
        media.set_udp_available(true);
        let Some(HostMediaEvent::Send(offer)) = media.control(&request, false).unwrap().pop() else { panic!("expected offer") };
        assert!(path.offer(&offer, true));
        host.send(&offer.message().unwrap()).unwrap();
        assert!(matches!(path.next().await, PathEvent::Verified));
        media.set_udp_verified(true);
        let prepare = MediaControl::read(&next(&mut messages).await).unwrap();
        assert_eq!(prepare.path.as_deref(), Some("udp"));
        media.control(&prepare, false).unwrap();
        let stream = media.preparing().unwrap();
        host.send(&media.prepared().unwrap().message().unwrap()).unwrap();
        let ready = MediaControl::read(&next(&mut messages).await).unwrap();
        media.control(&ready, false).unwrap();
        let mut avcc = 1500u32.to_be_bytes().to_vec();
        avcc.push(0x65);
        avcc.resize(1504, 7);
        let encoded = EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67], pps: vec![0x68], avcc };
        let HostFrame::Datagram(frame) = media.frame(3, encoded).unwrap() else { panic!("expected UDP IDR") };
        let now = Instant::now();
        let mut cache = RepairCache::new(stream);
        let parts = cache.insert(&frame, now, now + Duration::from_secs(2)).unwrap();
        assert_eq!(parts.len(), 2);
        let record = |kind: u8, index: usize| [vec![kind], parts[index].record()].concat();
        assert!(path.send(record(3, 1)));
        let missing = feedback(&mut path, FeedbackKind::Nack, 1).await;
        assert_eq!(missing.missing_ranges(), [crate::media::FragmentRange { first: 0, count: 1 }]);
        assert!(path.send(record(5, 0)));
        assert_eq!(feedback(&mut path, FeedbackKind::Reassembled, 1).await.header, frame.header);
        assert_eq!(pictures.recv().await.unwrap(), frame.packet);
        decoder.send(DecodeReceipt::Media(stream, 3)).unwrap();
        assert_eq!(feedback(&mut path, FeedbackKind::Decoded, 1).await.header, frame.header);
        let decoded_ready = MediaControl::read(&next(&mut messages).await).unwrap();
        assert_eq!(decoded_ready.operation, MediaOperation::DecodedReady);
        let Some(HostMediaEvent::Send(commit)) = media.control(&decoded_ready, false).unwrap().pop() else { panic!("expected commit") };
        host.send(&commit.message().unwrap()).unwrap();
        let committed = MediaControl::read(&next(&mut messages).await).unwrap();
        assert_eq!(committed.operation, MediaOperation::Committed);
        media.control(&committed, false).unwrap();
        let mut buffered = None;
        for sequence in 4..=12 {
            let delta = EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![0, 0, 0, 2, 0x41, sequence as u8] };
            let HostFrame::Datagram(source) = media.frame(sequence, delta).unwrap() else { panic!("expected UDP P frame") };
            let now = Instant::now();
            let parts = cache.insert(&source, now, now + Duration::from_secs(2)).unwrap();
            assert!(path.send([vec![3], parts[0].record()].concat()));
            cache.submitted(source.header, 0, now);
            assert_eq!(pictures.recv().await.unwrap(), source.packet);
            // This decoder produces the buffered picture only after receiving the following access unit.
            if let Some(previous) = buffered.replace(sequence) {
                decoder.send(DecodeReceipt::Media(stream, previous)).unwrap();
                let ack = feedback(&mut path, FeedbackKind::Decoded, source.header.frame_id - 1).await;
                cache.feedback(&ack, Instant::now(), path.rtt());
                assert_eq!(media.feedback(&ack), (1, vec![]));
            }
        }
        path.retire();
        let fallback = MediaControl::read(&next(&mut messages).await).unwrap();
        assert_eq!((fallback.operation, fallback.path.as_deref()), (MediaOperation::Prepare, Some("shared")));
        assert!(fallback.transport_epoch.unwrap() > stream.transport_epoch);
        commands.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) = tokio::time::timeout(Duration::from_secs(15), async { tokio::join!(session, exchange) }).await.unwrap();
    assert!(end.local_stop);
}

#[tokio::test]
async fn a_refused_udp_transaction_releases_its_probe_while_reliable_video_continues() {
    let address = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let (left, right) = tokio::io::duplex(64 * 1024);
    let (host, mut messages) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (commands, queue) = mpsc::unbounded_channel();
    let (_decoder, acknowledgements) = mpsc::unbounded_channel();
    let quality = StreamSettings::new(1920, 30, 8);
    let mut decoder = Decoder;
    let session = Attempt::new(quality, queue).with_datagrams(address).run(viewer, incoming, &mut decoder, acknowledgements);
    let exchange = async {
        let hello = serde_json::json!({"version":1, "name":"host", "width":640, "height":360, "settings":quality, "canControl":false, "mediaTransportV1":true});
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        let request = MediaControl::read(&next(&mut messages).await).unwrap();
        let mut media = HostMedia::default();
        media.set_udp_available(true);
        let Some(HostMediaEvent::Send(offer)) = media.control(&request, false).unwrap().pop() else { panic!("expected offer") };
        let mut path = DatagramPath::new(Some(address));
        assert!(path.offer(&offer, true));
        host.send(&offer.message().unwrap()).unwrap();
        assert!(matches!(path.next().await, PathEvent::Verified));
        let prepare = MediaControl::read(&next(&mut messages).await).unwrap();
        assert_eq!(prepare.path.as_deref(), Some("udp"));
        host.send(&MediaControl { operation: MediaOperation::Abort, switch_cause: None, ..prepare }.message().unwrap()).unwrap();
        let fallback = MediaControl::read(&next(&mut messages).await).unwrap();
        assert_eq!((fallback.operation, fallback.path.as_deref()), (MediaOperation::Prepare, Some("shared")));
        assert!(matches!(path.next().await, PathEvent::Lost));
        commands.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) = tokio::time::timeout(Duration::from_secs(6), async { tokio::join!(session, exchange) }).await.unwrap();
    assert!(end.local_stop);
}

#[tokio::test]
async fn initial_cursor_negotiation_skips_the_post_commit_switch_and_falls_back_for_older_hosts() {
    #[derive(Default)]
    struct CursorDecoder {
        enabled_on: Option<MediaStreamId>,
    }
    impl ViewerPlatform for CursorDecoder {
        fn video(&mut self, _: VideoPacket) -> Result<()> {
            unreachable!()
        }
        fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
            Ok(())
        }
        fn event(&mut self, event: ViewerEvent) {
            if let ViewerEvent::Cursor(cursor) = event
                && cursor.enabled
            {
                self.enabled_on = cursor.committed_stream();
            }
        }
    }
    let original = StreamSettings::new(1920, 30, 8);
    let changed = StreamSettings::new(1280, 30, 6);
    for (supports_initial, desired, reject_initial) in [(true, original, false), (true, changed, false), (false, original, false), (true, changed, true)] {
        let (left, right) = tokio::io::duplex(16 * 1024);
        let (host, mut events) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (commands, queue) = mpsc::unbounded_channel();
        let (decoder, acknowledgements) = mpsc::unbounded_channel();
        let mut platform = CursorDecoder::default();
        let exchange = async {
            let mut hello = serde_json::json!({"version":1,"name":"host","width":640,"height":360,"settings":original,
                "canControl":true,"liveSettings":true,"extendedVideoSettings":true,"mediaTransportV1":true,"independentCursorV1":true,"initialStreamNegotiationV1":true});
            if supports_initial {
                hello["initialCursorNegotiationV1"] = true.into();
            }
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            let capabilities = MediaControl::read(&next(&mut events).await).unwrap();
            let first = next(&mut events).await;
            assert_eq!(first.kind, MessageKind::StreamSettingsRequest);
            let payload: serde_json::Value = first.read_json().unwrap();
            let settings: StreamSettingsRequest = first.read_json().unwrap();
            assert_eq!(settings.settings, desired);
            assert_eq!(payload.get("independentCursor").and_then(|value| value.as_bool()), supports_initial.then_some(true));
            assert_eq!(payload.get("cursorRequestID").is_some(), supports_initial);
            let cursor = Uuid::new_v4();
            if let Some(id) = settings.cursor_request_id.filter(|_| !reject_initial) {
                // macOS can confirm the cursor mode before its initial settings reply.
                host.send(&CursorControl::status(id, cursor, 1, true, None).message().unwrap()).unwrap();
            }
            let result = StreamSettingsResult {
                id: settings.id,
                state: VideoStreamState {
                    canvas_generation: None,
                    canvas_binding: None,
                    settings: if reject_initial { original } else { desired },
                    width: 640,
                    height: 360,
                },
                error: reject_initial.then(|| "settings unavailable".into()),
                codec: None,
                chroma_subsampling: None,
                restarts_stream: Some(false),
            };
            host.send(&Message::json(MessageKind::StreamSettingsResult, &result).unwrap()).unwrap();
            let mut media = HostMedia::default();
            let Some(HostMediaEvent::Send(offer)) = media.control(&capabilities, false).unwrap().pop() else { panic!("expected offer") };
            host.send(&offer.message().unwrap()).unwrap();
            let prepare = MediaControl::read(&next(&mut events).await).unwrap();
            media.control(&prepare, false).unwrap();
            let stream = media.preparing().unwrap();
            if supports_initial && !reject_initial {
                host.send(&CursorControl::binding(cursor, 1, true, stream).message().unwrap()).unwrap();
            }
            host.send(&media.prepared().unwrap().message().unwrap()).unwrap();
            let ready = MediaControl::read(&next(&mut events).await).unwrap();
            assert_eq!(media.control(&ready, false).unwrap(), vec![HostMediaEvent::ProduceKeyFrame]);
            let frame = EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67], pps: vec![0x68], avcc: vec![0, 0, 0, 1, 0x65] };
            let crate::media::HostFrame::Media(frame) = media.frame(1, frame).unwrap() else { panic!("expected shared IDR") };
            host.send(&frame).unwrap();
            assert_eq!(MediaFeedback::decode(&next(&mut events).await.payload).unwrap().kind, FeedbackKind::Reassembled);
            decoder.send(DecodeReceipt::Media(stream, 1)).unwrap();
            assert_eq!(MediaFeedback::decode(&next(&mut events).await.payload).unwrap().kind, FeedbackKind::Decoded);
            let decoded_ready = MediaControl::read(&next(&mut events).await).unwrap();
            let Some(HostMediaEvent::Send(commit)) = media.control(&decoded_ready, false).unwrap().pop() else { panic!("expected commit") };
            host.send(&commit.message().unwrap()).unwrap();
            assert_eq!(MediaControl::read(&next(&mut events).await).unwrap().operation, MediaOperation::Committed);
            if !supports_initial || reject_initial {
                let separate = CursorControl::read(&next(&mut events).await).unwrap();
                assert_eq!(separate.operation, CursorOperation::Request);
                assert_ne!(separate.request_id, settings.cursor_request_id);
            }
            // Subsequent quality changes must never send another initial cursor selection.
            commands.send(ViewerCommand::Quality(StreamSettings::new(1280, 30, 5))).unwrap();
            let later = next(&mut events).await;
            assert_eq!(later.kind, MessageKind::StreamSettingsRequest);
            let later: StreamSettingsRequest = later.read_json().unwrap();
            assert_eq!((later.cursor_request_id, later.independent_cursor), (None, None));
            commands.send(ViewerCommand::Disconnect).unwrap();
            stream
        };
        let (end, stream) = tokio::time::timeout(Duration::from_secs(5), async {
            tokio::join!(run(viewer, incoming, &mut platform, desired, queue, acknowledgements), exchange)
        })
        .await
        .unwrap();
        assert!(end.local_stop);
        assert_eq!(platform.enabled_on, (supports_initial && !reject_initial).then_some(stream));
    }
}

#[tokio::test]
async fn a_declined_quality_change_keeps_a_session_whose_canvas_came_with_the_display_list() {
    let (left, right) = tokio::io::duplex(64 * 1024);
    let (host, mut events) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (commands, queue) = mpsc::unbounded_channel();
    let (_decoder, acknowledgements) = mpsc::unbounded_channel();
    let quality = StreamSettings::new(1920, 30, 8);
    let mut platform = Decoder;
    let session = run(viewer, incoming, &mut platform, quality, queue, acknowledgements);
    let exchange = async {
        let hello = serde_json::json!({"version": 1, "name": "host", "width": 640, "height": 360, "settings": quality,
            "canControl": false, "liveSettings": true, "extendedVideoSettings": true, "displaySwitchingV1": true});
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        let current = VideoStreamState { canvas_generation: None, canvas_binding: None, settings: quality, width: 640, height: 360 };
        let canvas = VideoStreamState { canvas_generation: std::num::NonZeroU32::new(1), ..current };
        let displays = vec![RemoteDisplayInfo::new(1, "Main", 640, 360, true)];
        host.send(&DisplayControl::State { displays, selected: 1, video_state: Some(canvas) }.message().unwrap()).unwrap();
        for lower in [StreamSettings::new(1280, 30, 5), StreamSettings::new(1280, 30, 3)] {
            commands.send(ViewerCommand::Quality(lower)).unwrap();
            let request: StreamSettingsRequest = loop {
                let message = next(&mut events).await;
                if message.kind == MessageKind::StreamSettingsRequest {
                    break message.read_json().unwrap();
                }
            };
            assert_eq!(request.settings, lower);
            // macOS answers a change it cannot take with the settings it kept and no canvas.
            let declined = StreamSettingsResult {
                id: request.id,
                state: current,
                error: Some("busy".into()),
                codec: None,
                chroma_subsampling: None,
                restarts_stream: Some(false),
            };
            host.send(&Message::json(MessageKind::StreamSettingsResult, &declined).unwrap()).unwrap();
        }
        commands.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) = tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(session, exchange) }).await.unwrap();
    assert!(end.local_stop);
}

#[tokio::test]
async fn decode_window_is_opt_in_for_windows_desktop_viewing_a_mac() {
    for (platform, desktop) in [(Some("macos"), true), (Some("macos"), false), (Some("windows"), true), (None, true)] {
        let (left, right) = tokio::io::duplex(8192);
        let (host, mut messages) = peer::spawn(left, PeerConfig::default());
        let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
        let (commands, queue) = mpsc::unbounded_channel();
        let (_decoder, acknowledgements) = mpsc::unbounded_channel();
        let quality = StreamSettings::new(1920, 60, 12);
        let attempt = Attempt::new(quality, queue);
        let attempt = if desktop { attempt.with_confirmed_quality(quality, None) } else { attempt };
        let mut decoder = Decoder;
        let session = attempt.run(viewer, incoming, &mut decoder, acknowledgements);
        let exchange = async {
            let hello = serde_json::json!({"version":1, "name":"host", "width":640, "height":360, "settings":quality,
                "canControl":false, "hostPlatform":platform, "mediaTransportV1":true, "extendedVideoSettings":true, "highRefreshVideoSettings":true});
            host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
            let message = next(&mut messages).await;
            let request = MediaControl::read(&message).unwrap();
            let expected = cfg!(windows) && desktop && platform == Some("macos");
            assert_eq!(request.dynamic_frame_window, Some(true));
            assert_eq!(request.decode_window_v1, expected.then_some(true));
            let json: serde_json::Value = message.read_json().unwrap();
            assert_eq!(json.get("decodeWindowV1").is_some(), expected);
            commands.send(ViewerCommand::Disconnect).unwrap();
        };
        let (end, ()) = tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(session, exchange) }).await.unwrap();
        assert!(end.local_stop);
    }
}

#[tokio::test]
async fn delayed_legacy_decode_cannot_confirm_a_media_keyframe_reusing_its_sequence() {
    let (left, right) = tokio::io::duplex(64 * 1024);
    let (host, mut events) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (commands, queue) = mpsc::unbounded_channel();
    let (decoder, acknowledgements) = mpsc::unbounded_channel();
    let quality = StreamSettings::new(1920, 30, 8);
    let mut platform = Decoder;
    let session = run(viewer, incoming, &mut platform, quality, queue, acknowledgements);
    let exchange = async {
        let hello = serde_json::json!({"version": 1, "name": "host", "width": 640, "height": 360,
            "settings": quality, "canControl": false, "mediaTransportV1": true});
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        let request = MediaControl::read(&next(&mut events).await).unwrap();
        let packet = VideoPacket::h264(
            17,
            EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![0x67, 1], pps: vec![0x68, 2], avcc: vec![0, 0, 0, 2, 0x65, 3] },
        );
        host.send(&Message::new(MessageKind::Video, packet.encode().unwrap())).unwrap();
        let mut media = HostMedia::default();
        let Some(HostMediaEvent::Send(offer)) = media.control(&request, false).unwrap().pop() else { panic!("expected offer") };
        host.send(&offer.message().unwrap()).unwrap();
        let prepare = MediaControl::read(&next(&mut events).await).unwrap();
        media.control(&prepare, false).unwrap();
        let stream = media.preparing().unwrap();
        host.send(&media.prepared().unwrap().message().unwrap()).unwrap();
        assert_eq!(MediaControl::read(&next(&mut events).await).unwrap().operation, MediaOperation::Ready);
        host.send(&MediaFrame::new(stream, 1, packet).unwrap().message().unwrap()).unwrap();
        assert_eq!(MediaFeedback::decode(&next(&mut events).await.payload).unwrap().kind, FeedbackKind::Reassembled);

        decoder.send(DecodeReceipt::Legacy(17)).unwrap();
        assert_eq!(next(&mut events).await, Message::new(MessageKind::Acknowledgement, 17u32.to_be_bytes().to_vec()));
        decoder.send(DecodeReceipt::Media(stream, 17)).unwrap();
        assert_eq!(MediaFeedback::decode(&next(&mut events).await.payload).unwrap().kind, FeedbackKind::Decoded);
        assert_eq!(MediaControl::read(&next(&mut events).await).unwrap().operation, MediaOperation::DecodedReady);
        commands.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) = tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(session, exchange) }).await.unwrap();
    assert!(!end.retryable);
}

#[tokio::test]
async fn negotiated_motion_uses_dtls_while_flushes_buttons_and_scroll_share_one_reliable_sequence() {
    use crate::messages::InputKind;
    let address = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let (left, right) = tokio::io::duplex(64 * 1024);
    let (host, mut messages) = peer::spawn(left, PeerConfig::default());
    let (viewer, incoming) = peer::spawn(right, PeerConfig::default());
    let (commands, queue) = mpsc::unbounded_channel();
    let (_decoder, acknowledgements) = mpsc::unbounded_channel();
    let (observer, mut events) = mpsc::unbounded_channel();
    let mut observer = Observer(observer, false);
    let quality = StreamSettings::new(1920, 30, 8);
    let session = Attempt::new(quality, queue).with_datagrams(address).run(viewer, incoming, &mut observer, acknowledgements);
    let exchange = async {
        let hello = serde_json::json!({"version":1,"name":"host","width":640,"height":360,"settings":quality,
            "canControl":true,"controlStatusUpdates":true,"mediaTransportV1":true});
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        assert_eq!(next(&mut messages).await.kind, MessageKind::ControlStatus);
        let request = MediaControl::read(&next(&mut messages).await).unwrap();
        assert_eq!(request.datagram_interactive, Some(true));
        commands.send(ViewerCommand::Input(RemoteInput::new(InputKind::Move))).unwrap();
        let first: RemoteInput = next(&mut messages).await.read_json().unwrap();
        assert_eq!((first.kind, first.pointer_sequence), (InputKind::Move, Some(1)));
        let mut media = HostMedia::default();
        media.set_udp_available(true);
        let Some(HostMediaEvent::Send(offer)) = media.control(&request, false).unwrap().pop() else { panic!("expected offer") };
        assert_eq!(offer.datagram_interactive, Some(true));
        let mut path = DatagramPath::new(Some(address));
        assert!(path.offer(&offer, true));
        host.send(&offer.message().unwrap()).unwrap();
        assert!(matches!(path.next().await, PathEvent::Verified));
        let prepare = MediaControl::read(&next(&mut messages).await).unwrap();
        assert_eq!(prepare.path.as_deref(), Some("udp"));
        for command in [
            ViewerCommand::Input(RemoteInput::new(InputKind::Move)),
            ViewerCommand::FlushPointer(Box::new(RemoteInput::new(InputKind::Move))),
            ViewerCommand::Input(RemoteInput::new(InputKind::Down)),
            ViewerCommand::Input(RemoteInput::new(InputKind::Drag)),
            ViewerCommand::Input(RemoteInput::new(InputKind::Scroll)),
            ViewerCommand::Input(RemoteInput::new(InputKind::Up)),
            ViewerCommand::Input(RemoteInput::new(InputKind::KeyDown)),
        ] {
            commands.send(command).unwrap();
        }
        for (kind, sequence) in
            [(InputKind::Move, Some(3)), (InputKind::Down, Some(4)), (InputKind::Scroll, Some(6)), (InputKind::Up, Some(7)), (InputKind::KeyDown, None)]
        {
            let message = next(&mut messages).await;
            assert_eq!(message.kind, MessageKind::Input);
            let input: RemoteInput = message.read_json().unwrap();
            assert_eq!((input.kind, input.pointer_sequence), (kind, sequence));
        }
        for (kind, sequence) in [(InputKind::Move, 2), (InputKind::Drag, 5)] {
            let PathEvent::Record(7, bytes) = path.next().await else { panic!("expected interactive UDP record") };
            let input: RemoteInput = serde_json::from_slice(&bytes[1..]).unwrap();
            assert_eq!((input.kind, input.pointer_sequence), (kind, Some(sequence)));
        }
        host.send(&Message::json(MessageKind::ControlStatus, &ControlStatus { can_control: false }).unwrap()).unwrap();
        while !matches!(events.recv().await.unwrap(), ViewerEvent::Control(false)) {}
        commands.send(ViewerCommand::Input(RemoteInput::new(InputKind::Move))).unwrap();
        commands.send(ViewerCommand::ReleaseInput).unwrap();
        assert_eq!(next(&mut messages).await.kind, MessageKind::ReleaseInput);
        assert!(tokio::time::timeout(Duration::from_millis(50), path.next()).await.is_err());
        path.retire();
        loop {
            let next = MediaControl::read(&next(&mut messages).await).unwrap();
            if next.operation == MediaOperation::Prepare {
                assert_eq!(next.path.as_deref(), Some("shared"));
                break;
            }
        }
        host.send(&Message::json(MessageKind::ControlStatus, &ControlStatus { can_control: true }).unwrap()).unwrap();
        while !matches!(events.recv().await.unwrap(), ViewerEvent::Control(true)) {}
        commands.send(ViewerCommand::Input(RemoteInput::new(InputKind::Move))).unwrap();
        let reliable: RemoteInput = next(&mut messages).await.read_json().unwrap();
        assert_eq!((reliable.kind, reliable.pointer_sequence), (InputKind::Move, Some(8)));
        commands.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) = tokio::time::timeout(Duration::from_secs(7), async { tokio::join!(session, exchange) }).await.unwrap();
    assert!(end.local_stop);
}

#[tokio::test]
async fn codec_picker_uses_common_decoders_and_only_accepts_matching_replies() {
    struct Picker(mpsc::UnboundedSender<CodecMenu>);
    impl ViewerPlatform for Picker {
        fn video_capabilities(&self) -> ViewerVideoCapabilities {
            let mut caps = ViewerVideoCapabilities::default();
            caps.decoders.push(DecoderCapability { codec: VideoCodec::Hevc, maximum_megabits: 15, maximum_frame_rate: 30 });
            caps
        }
        fn video(&mut self, _: VideoPacket) -> Result<()> {
            unreachable!()
        }
        fn media_video(&mut self, _: VideoPacket, _: MediaStreamId, _: bool) -> Result<()> {
            unreachable!()
        }
        fn codec_menu(&mut self, menu: CodecMenu) {
            self.0.send(menu).unwrap();
        }
        fn event(&mut self, _: ViewerEvent) {}
    }
    let (client, server) = tokio::io::duplex(8192);
    let (viewer, incoming) = peer::spawn(client, PeerConfig::default());
    let (host, mut requests) = peer::spawn(server, PeerConfig::default());
    let (input, commands) = mpsc::unbounded_channel();
    let (acks, receivers) = mpsc::unbounded_channel();
    let (events, mut menus) = mpsc::unbounded_channel();
    let mut platform = Picker(events);
    let settings = StreamSettings::new(1920, 30, 8);
    let reply = |id: Uuid, codec: VideoCodec, error: Option<&str>| {
        host.send(
            &Message::json(
                MessageKind::StreamSettingsResult,
                &serde_json::json!({
                    "id":id,"codec":codec,"state":{"settings":settings,"width":640,"height":360},"error":error
                }),
            )
            .unwrap(),
        )
        .unwrap()
    };
    let exchange = async {
        let hello = serde_json::json!({"version":1,"name":"fixture","width":640,"height":360,
            "settings":settings,"maximumVideoSettings":StreamSettings::new(2560,60,20),"canControl":false,
            "hevcVideoV1":true,"av1VideoV1":true,"liveSettings":true,"initialStreamNegotiationV1":true,
            "extendedVideoSettings":true,"highRefreshVideoSettings":true});
        host.send(&Message::json(MessageKind::Hello, &hello).unwrap()).unwrap();
        let options = menus.recv().await.unwrap();
        assert_eq!(options.choices.len(), 2);
        assert_eq!(options.choices[0].maximum, StreamSettings::new(2560, 60, 20));
        assert_eq!(options.choices[1].maximum, StreamSettings::new(2560, 30, 15));
        assert!(options.selected.is_none());
        let initial: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
        assert_eq!(initial.codec, Some(VideoCodec::Hevc));
        reply(initial.id, VideoCodec::Hevc, None);
        assert_eq!(menus.recv().await.unwrap().applied, VideoCodec::Hevc);
        input.send(ViewerCommand::SelectCodec(Some(VideoCodec::Av1))).unwrap();
        assert!(menus.recv().await.unwrap().declined);
        input.send(ViewerCommand::SelectCodec(Some(VideoCodec::H264))).unwrap();
        let draft = menus.recv().await.unwrap();
        assert!(draft.pending && draft.selected.is_none());
        let h264: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
        assert_eq!(h264.codec, Some(VideoCodec::H264));
        reply(initial.id, VideoCodec::Hevc, None);
        reply(h264.id, VideoCodec::H264, None);
        let accepted = menus.recv().await.unwrap();
        assert!(!accepted.pending && !accepted.declined);
        assert_eq!((accepted.selected, accepted.applied), (Some(VideoCodec::H264), VideoCodec::H264));
        input.send(ViewerCommand::SelectCodec(None)).unwrap();
        assert!(menus.recv().await.unwrap().pending);
        let automatic: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
        assert_eq!(automatic.codec, Some(VideoCodec::Hevc));
        reply(automatic.id, VideoCodec::H264, Some("declined"));
        let rejected = menus.recv().await.unwrap();
        assert!(rejected.declined && !rejected.pending && rejected.selected == Some(VideoCodec::H264));
        input.send(ViewerCommand::SelectCodec(Some(VideoCodec::Hevc))).unwrap();
        assert!(menus.recv().await.unwrap().pending);
        let named: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
        reply(named.id, VideoCodec::Hevc, None);
        assert_eq!(menus.recv().await.unwrap().selected, Some(VideoCodec::Hevc));
        acks.send(DecodeReceipt::HevcFailed).unwrap();
        assert!(menus.recv().await.unwrap().pending);
        let fallback: StreamSettingsRequest = next(&mut requests).await.read_json().unwrap();
        assert_eq!(fallback.codec, Some(VideoCodec::H264));
        reply(fallback.id, VideoCodec::H264, None);
        let recovered = menus.recv().await.unwrap();
        assert!(recovered.selected.is_none() && recovered.declined && !recovered.pending);
        assert_eq!(recovered.choices.len(), 1);
        input.send(ViewerCommand::Disconnect).unwrap();
    };
    let (end, ()) =
        tokio::time::timeout(Duration::from_secs(4), async { tokio::join!(run(viewer, incoming, &mut platform, settings, commands, receivers), exchange) })
            .await
            .unwrap();
    assert!(end.local_stop);
}
