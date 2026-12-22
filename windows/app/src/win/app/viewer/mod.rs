//! One viewer lifetime, with separate network attempts, decoder state and committed frames.
use super::{DiagnosticControlRoute, DiagnosticRouteSelection, TailnetRoute, ViewerTarget, open_clipboard};
use crate::win::codec::{MediaFoundation, Picture, VideoDecoder};
use crate::win::diagnostic_export::{DecodeTiming, FrameTiming};
use crate::win::util::Com;
use quietdesk_core::clipboard::Role;
use quietdesk_core::clipboard::pdf_print;
use quietdesk_core::clipboard_session::SessionClipboard;
use quietdesk_core::connection_report::{Entry as ReportEntry, Reason as ReportReason, Role as ReportRole};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::media::{DecodeReceipt, MediaStreamId, window};
use quietdesk_core::messages::{DeviceIdentity, StreamSettings, VideoCodec};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::peer::{self, PeerConfig};
use quietdesk_core::pixel::nv12_to_bgra;
use quietdesk_core::reliability::{self, Attempt, RetryStatus, ViewerControl};
use quietdesk_core::tls;
use quietdesk_core::video::VideoPacket;
use quietdesk_core::viewer::{DecoderCapability, VideoScenario, ViewerEnd, ViewerEvent, ViewerPlatform, ViewerVideoCapabilities};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant as WallInstant};
use tokio::sync::{mpsc, oneshot};

/// The latest decoded picture, shared between the decode thread and the window that draws it.
#[derive(Clone, Default)]
pub struct Frame {
    pub stream: Option<MediaStreamId>,
    pub codec: Option<quietdesk_core::messages::VideoCodec>,
    pub display: Option<DisplayGeometry>,
    pub tone_mapped_pq: bool,
    pub width: usize,
    pub height: usize,
    /// Rows of `width * 4` bytes, top down.
    pub bgra: Arc<Vec<u8>>,
    /// Counts pictures, so a reader can tell whether it has drawn this one.
    pub serial: u64,
    pub(in crate::win) timing: Option<FrameTiming>,
}

/// Identifies the displayed coordinate space even when two monitors encode to the same video size.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DisplayGeometry {
    pub id: u32,
    pub revision: u64,
    width: u32,
    height: u32,
    bounds: Option<quietdesk_core::display::RemoteDisplayBounds>,
}

impl DisplayGeometry {
    pub(in crate::win) fn pointer_size(display: Option<Self>, video: (usize, usize)) -> (f64, f64) {
        match display.and_then(|geometry| geometry.bounds) {
            Some(bounds) if bounds.width > 0 && bounds.height > 0 => (f64::from(bounds.width), f64::from(bounds.height)),
            _ => (video.0 as f64, video.1 as f64),
        }
    }

    pub fn selected(displays: &[quietdesk_core::display::RemoteDisplayInfo], selected: Option<u32>, revision: u64) -> Option<Self> {
        displays.iter().find(|display| Some(display.id) == selected).map(|display| Self {
            id: display.id,
            width: display.width,
            height: display.height,
            bounds: display.bounds,
            revision,
        })
    }
}

impl Frame {
    fn update(&mut self, picture: Picture<'_>) {
        let converting = WallInstant::now();
        self.width = picture.width;
        self.height = picture.height;
        if Arc::get_mut(&mut self.bgra).is_none() {
            self.bgra = Arc::default();
        }
        let pixels = Arc::get_mut(&mut self.bgra).unwrap();
        pixels.resize(self.width * self.height * 4, 0);
        self.tone_mapped_pq = picture.main10_pq;
        if picture.main10_pq {
            quietdesk_core::pixel::hdr::p010_to_bgra(picture.luma, picture.chroma, self.width, self.height, pixels);
        } else {
            nv12_to_bgra(picture.luma, picture.chroma, self.width, self.height, picture.color, pixels);
        }
        let converted = WallInstant::now();
        self.timing = Some(FrameTiming { decode: None, converting, converted, published: converted });
    }

    pub(in crate::win) fn for_upload(&self, uploaded: Option<u64>) -> Option<Self> {
        (uploaded != Some(self.serial) && self.width > 0 && self.height > 0 && self.bgra.len() == self.width * self.height * 4).then(|| self.clone())
    }

    fn present(&mut self, next: &mut Self) {
        next.serial = self.serial + 1;
        if let Some(timing) = &mut next.timing {
            timing.published = WallInstant::now();
        }
        std::mem::swap(self, next);
    }
}

/// Where a viewer session reports to. Called from the network and decode threads.
pub trait ViewerSink: Send + Sync + 'static {
    fn session_tools(&self) -> bool {
        false
    }
    fn display_refresh_hz(&self) -> Option<i64> {
        None
    }
    fn plays_audio(&self) -> bool {
        false
    }
    fn clipboard_preference(&self) -> Option<bool> {
        None
    }
    fn local_identity(&self) -> Option<&DeviceIdentity> {
        None
    }
    fn confirms_quality(&self) -> bool {
        false
    }
    fn confirmed_quality_for_host(
        &self,
        _: Option<uuid::Uuid>,
        settings: StreamSettings,
        scenario: Option<VideoScenario>,
    ) -> (StreamSettings, Option<VideoScenario>) {
        (settings, scenario)
    }
    fn quality_selection(&self, _: StreamSettings, _: Option<VideoScenario>, _: bool) {}
    fn system_audio_layout(&self, _: quietdesk_core::audio::AudioLayout) {}
    fn event(&self, event: ViewerEvent);
    fn pdf_print_event(&self, _event: pdf_print::Event) {}
    fn tailnet_route(&self, _: Option<TailnetRoute>) {}
    fn diagnostic_control_route(&self, _: DiagnosticControlRoute) {}
    fn diagnostic_route_selection(&self, _: Option<DiagnosticRouteSelection>) {}
    fn account_route(&self, _: String) {}
    fn account_tools(&self, _: Option<crate::win::account_routes::ViewerToolsRoute>) {}
    fn account_identity(&self, _: quietdesk_core::account::AccountDevice, _: Option<quietdesk_core::account::AccountCredential>) {}
    fn id_secret_required(&self) {}
    fn unattended_pin(&self, _incorrect: bool, _reply: oneshot::Sender<String>) {}
    fn retry(&self, status: RetryStatus);
    /// A final notice from the host has retired the shared frame.
    fn host_ended(&self) {}
    fn media_receiving(&self, _stream: Option<MediaStreamId>) {}
    /// `frame` holds a new picture.
    fn frame_ready(&self, stream: Option<MediaStreamId>);
}

struct WindowsViewer<S: ViewerSink> {
    packets: Arc<DecodeQueue>,
    frame: Arc<Mutex<Frame>>,
    hevc_decodable: bool,
    main10_pq: bool,
    av1_decodable: bool,
    sink: Arc<S>,
    display: Option<DisplayGeometry>,
    media_display: Option<DisplayGeometry>,
    bound_display_stream: Option<MediaStreamId>,
    display_window: Option<quietdesk_core::display::DisplayWindow>,
    relay: Option<Arc<quietdesk_core::relay::RelayViewerBridge>>,
    pdf_print: bool,
    observe_round_trip: Option<crate::win::route_history::RoundTripObserver>,
}

type DecodeCommand = crate::playback::Command<DisplayGeometry>;
type DecodeQueue = crate::playback::Queue<DisplayGeometry>;
mod decoder;
#[cfg(test)]
mod preview_decoder;
#[cfg(test)]
use decoder::present_opening;
#[cfg(test)]
pub(in crate::win) use preview_decoder::PreviewDecoder;

impl<S: ViewerSink> ViewerPlatform for WindowsViewer<S> {
    fn host_ended(&mut self) {
        // Decoder publications test this queue while holding the frame lock.
        // Close it first, then release both locks before notifying the UI.
        self.packets.close();
        *self.frame.lock().unwrap() = Frame::default();
        self.sink.host_ended();
    }

    fn requests_presentation_binding(&self) -> bool {
        self.sink.session_tools()
    }

    fn display_window(&self) -> Option<quietdesk_core::display::DisplayWindow> {
        self.display_window
    }

    fn start_voice_capture(&mut self, epoch: std::num::NonZeroU32) -> Result<quietdesk_core::audio_session::AudioCapture> {
        crate::win::audio::start_microphone(epoch)
    }

    fn session_capabilities(&self) -> &[quietdesk_core::capabilities::SessionCapability] {
        if self.sink.session_tools() {
            use quietdesk_core::capabilities::SessionCapability::*;
            const TOOLS: &[quietdesk_core::capabilities::SessionCapability] = &[
                SurroundSystemAudio,
                InputBlockNotice,
                SessionPermissions,
                TextChat,
                SystemSummary,
                QualityPreset,
                RecordingConsent,
                Annotation,
                PenInput,
                TouchInput,
                TalkToHost,
                TalkToViewer,
                Gamepad,
                ControlHandoff,
                SessionPDFPrint,
                SessionPrintQueue,
            ];
            let start = usize::from(!self.sink.plays_audio());
            let end = TOOLS.len() - if self.pdf_print { 0 } else { 2 };
            &TOOLS[start..end]
        } else if self.sink.plays_audio() {
            use quietdesk_core::capabilities::SessionCapability::*;
            &[QualityPreset, SurroundSystemAudio, InputBlockNotice]
        } else {
            use quietdesk_core::capabilities::SessionCapability::*;
            &[QualityPreset, InputBlockNotice]
        }
    }
    fn pdf_print_event(&mut self, event: pdf_print::Event) {
        self.sink.pdf_print_event(event);
    }

    fn tracks_tool_replies(&self) -> bool {
        true
    }

    fn open_recording(&mut self, track: quietdesk_core::session_recording::RecordingTrack) -> Result<quietdesk_core::session_recording::RecordingWriter> {
        crate::recording::open(track)
    }

    fn video_capabilities(&self) -> ViewerVideoCapabilities {
        let mut caps =
            ViewerVideoCapabilities { display_refresh_hz: self.sink.display_refresh_hz(), main10_pq: self.main10_pq, ..ViewerVideoCapabilities::default() };
        if self.hevc_decodable {
            caps.decoders.push(DecoderCapability { codec: VideoCodec::Hevc, maximum_frame_rate: 60, maximum_megabits: 100 });
        }
        if self.av1_decodable {
            caps.decoders.push(DecoderCapability { codec: VideoCodec::Av1, maximum_frame_rate: 60, maximum_megabits: 100 });
        }
        caps
    }

    fn relay_bridge(&self) -> Option<&quietdesk_core::relay::RelayViewerBridge> {
        self.relay.as_deref()
    }

    fn system_audio_output_layout(&self) -> quietdesk_core::audio::AudioLayout {
        crate::win::audio::output_layout()
    }
    fn start_system_audio_playback(
        &mut self,
        epoch: std::num::NonZeroU32,
        paused: bool,
        layout: quietdesk_core::audio::AudioLayout,
    ) -> Result<quietdesk_core::audio_session::AudioPlayback> {
        crate::win::audio::start_system_playback(epoch, paused, layout)
    }
    fn supports_audio_playback(&self) -> bool {
        self.sink.plays_audio()
    }
    fn start_audio_playback(&mut self, epoch: std::num::NonZeroU32, paused: bool) -> Result<quietdesk_core::audio_session::AudioPlayback> {
        crate::win::audio::start_playback(epoch, paused)
    }
    fn open_clipboard(&mut self) -> Option<SessionClipboard> {
        open_clipboard(Role::Viewer, self.sink.clipboard_preference()?)
    }
    fn local_identity(&self) -> Option<&DeviceIdentity> {
        self.sink.local_identity()
    }
    fn video(&mut self, packet: VideoPacket) -> Result<()> {
        let receipt = DecodeReceipt::Legacy(packet.sequence);
        self.packets.send(DecodeCommand::Packet { packet, receipt, first: false, display: self.display, queued: WallInstant::now(), depth: 0 })
    }

    fn media_receiving(&mut self, stream: Option<MediaStreamId>) {
        self.sink.media_receiving(stream);
        self.packets.receiving(stream);
    }

    fn media_video(&mut self, packet: VideoPacket, stream: MediaStreamId, first: bool) -> Result<()> {
        let receipt = DecodeReceipt::Media(stream, packet.sequence);
        if first || self.bound_display_stream == Some(stream) {
            // Display metadata can arrive after the first packet on the media connection.
            self.media_display = self.display;
        }
        self.packets.send(DecodeCommand::Packet { packet, receipt, first, display: self.media_display, queued: WallInstant::now(), depth: 0 })
    }

    fn media_committed(&mut self, stream: MediaStreamId) -> Result<()> {
        self.packets.send(DecodeCommand::Commit(stream))
    }

    fn confirmed_quality_for_host(
        &mut self,
        device_id: Option<uuid::Uuid>,
        settings: StreamSettings,
        scenario: Option<VideoScenario>,
    ) -> (StreamSettings, Option<VideoScenario>) {
        self.sink.confirmed_quality_for_host(device_id, settings, scenario)
    }

    fn quality_selection(&mut self, settings: StreamSettings, scenario: Option<VideoScenario>, applied: bool) {
        self.sink.quality_selection(settings, scenario, applied);
    }

    fn system_audio_layout(&mut self, layout: quietdesk_core::audio::AudioLayout) {
        self.sink.system_audio_layout(layout);
    }

    fn event(&mut self, event: ViewerEvent) {
        if let ViewerEvent::Displays { canvas, displays, selected, revision, .. } = &event {
            self.bound_display_stream = canvas.and_then(|state| state.canvas_binding);
            self.display = DisplayGeometry::selected(displays, *selected, *revision);
            if *revision == 0 && self.media_display.is_none() {
                self.media_display = self.display;
            }
        }
        if let ViewerEvent::RoundTrip(ms) = &event
            && let Some(observe) = &self.observe_round_trip
        {
            observe(*ms);
        }
        self.sink.event(event);
    }
}

/// Connects to a host and runs the session until it ends. Pictures appear in `frame`.
pub async fn run_viewer<S: ViewerSink>(
    target: impl Into<ViewerTarget>,
    key: PairingKey,
    quality: StreamSettings,
    auto_reconnect: bool,
    controls: mpsc::UnboundedReceiver<ViewerControl>,
    frame: Arc<Mutex<Frame>>,
    sink: Arc<S>,
) -> ViewerEnd {
    let launch = ViewerLaunch::ordinary(target.into(), Some(key), None);
    run_prepared_viewer(launch, quality, auto_reconnect, controls, frame, sink).await
}

pub(in crate::win) struct ViewerLaunch {
    pub target: Arc<ViewerTarget>,
    pub key: Option<PairingKey>,
    pub display_window: Option<quietdesk_core::display::DisplayWindow>,
    pub saved_scenario: Option<(uuid::Uuid, VideoScenario)>,
    pub view_only: bool,
    pub reporting: Option<(crate::win::account::AccountSlot, ReportEntry)>,
}

impl ViewerLaunch {
    pub(in crate::win) fn ordinary(target: ViewerTarget, key: Option<PairingKey>, saved_scenario: Option<(uuid::Uuid, VideoScenario)>) -> Self {
        Self { target: Arc::new(target), key, display_window: None, saved_scenario, view_only: false, reporting: None }
    }

    pub(in crate::win) fn with_preferences(mut self, view_only: bool, account: &crate::win::account::AccountSlot, entry: ReportEntry) -> Self {
        self.view_only = view_only;
        self.reporting = Some((account.clone(), entry));
        self
    }
}

pub(in crate::win) async fn run_prepared_viewer<S: ViewerSink>(
    launch: ViewerLaunch,
    quality: StreamSettings,
    auto_reconnect: bool,
    controls: mpsc::UnboundedReceiver<ViewerControl>,
    frame: Arc<Mutex<Frame>>,
    sink: Arc<S>,
) -> ViewerEnd {
    let _activity = crate::win::crash_report::viewing();
    let ViewerLaunch { target, key, display_window, reporting, .. } = launch;
    let report = reporting.map(|(slot, entry)| slot.begin_report(ReportRole::Viewer, entry)).unwrap_or_default();
    let end = reliability::run(
        quality,
        auto_reconnect,
        controls,
        |status| sink.retry(status),
        || async {
            let ask = |incorrect, reply| sink.unattended_pin(incorrect, reply);
            let result = target.connect_prepared(key.as_ref(), Some(&ask)).await;
            if result.is_err() && target.take_secret_required() {
                sink.id_secret_required();
            }
            result
        },
        |connection, attempt| {
            use crate::win::tailnet::ViewerRoute;
            let control = match &connection.route {
                ViewerRoute::Direct => DiagnosticControlRoute::Direct,
                ViewerRoute::SelfHostedRelay(_) => DiagnosticControlRoute::Relay,
                ViewerRoute::Tailnet(..) => DiagnosticControlRoute::Tailnet,
                ViewerRoute::Account(route) => route.diagnostic_control_route(),
            };
            let attempt = attempt.with_report(report.select(control));
            let attempt = if sink.confirms_quality() { attempt.with_confirmed_quality(quality, None) } else { attempt };
            let attempt = match (connection.stream.get_ref().peer_addr(), &connection.route, key.as_ref()) {
                (_, crate::win::tailnet::ViewerRoute::Direct, _) if quietdesk_core::outbound_proxy::required(quietdesk_core::outbound_proxy::Scope::Direct) => {
                    attempt
                }
                (_, crate::win::tailnet::ViewerRoute::Account(route), _) if route.proxied_direct() => attempt,
                (Ok(addr), crate::win::tailnet::ViewerRoute::SelfHostedRelay(_), Some(key))
                    if quietdesk_core::outbound_proxy::required(quietdesk_core::outbound_proxy::Scope::Relay) =>
                {
                    attempt.with_auxiliary(addr, key.clone())
                }
                (Ok(addr), crate::win::tailnet::ViewerRoute::Account(route), _) if route.proxied_relay() => {
                    attempt.with_trusted_auxiliary(addr, route.credential.id, route.credential.key.clone())
                }
                (Ok(addr), crate::win::tailnet::ViewerRoute::Account(route), _) => {
                    attempt.with_trusted_auxiliary(addr, route.credential.id, route.credential.key.clone()).with_datagrams(route.datagram_endpoint())
                }
                (Ok(addr), _, Some(key)) => attempt.with_auxiliary(addr, key.clone()).with_datagrams(addr),
                _ => attempt,
            };
            let (frame, sink) = (frame.clone(), sink.clone());
            async move {
                sink.diagnostic_control_route(control);
                let _timer = crate::win::timer_resolution::TimerResolution::acquire();
                let options = ViewerSessionOptions {
                    display_window,
                    observe_round_trip: match &connection.route {
                        ViewerRoute::Account(route) => route.observe(),
                        ViewerRoute::SelfHostedRelay(route) => route.observe(),
                        _ => None,
                    },
                    route_allows_print: match &connection.route {
                        ViewerRoute::Account(route) => route.allows_pdf_print(),
                        _ => true,
                    },
                };
                match connection.route {
                    ViewerRoute::Account(mut route) => {
                        let mut label = route.label();
                        sink.account_route(label.clone());
                        sink.account_identity(route.device.clone(), route.credential.persistent.then(|| route.credential.clone()));
                        sink.account_tools(route.tools());
                        sink.diagnostic_route_selection(route.selection);
                        let session = viewer_session(connection.stream, connection.initial_hello, attempt, frame, sink.clone(), route.relay(), options);
                        let valid = async {
                            while route.valid() {
                                tokio::time::sleep(Duration::from_secs(1)).await;
                            }
                        };
                        let labels = async {
                            loop {
                                let current = route.observed_label().await;
                                if current != label {
                                    label = current;
                                    sink.account_route(label.clone());
                                }
                                tokio::time::sleep(Duration::from_secs(1)).await;
                            }
                        };
                        let end = tokio::select! {
                            end = session => end,
                            () = valid => crate::win::account_routes::ViewerRoute::revoked_result(),
                            () = labels => crate::win::account_routes::ViewerRoute::revoked_result(),
                        };
                        sink.account_tools(None);
                        route.report(&end);
                        end
                    }
                    ViewerRoute::SelfHostedRelay(route) => {
                        sink.diagnostic_route_selection(route.selection);
                        sink.tailnet_route(None);
                        let mut label = if quietdesk_core::outbound_proxy::required(quietdesk_core::outbound_proxy::Scope::Relay) {
                            format!("{} · 出站代理 · 代理端 DNS", route.label)
                        } else {
                            route.label.clone()
                        };
                        if let Some(reason) = route.selection {
                            label.push_str(" · ");
                            label.push_str(reason.label());
                        }
                        sink.account_route(label);
                        let session = viewer_session(connection.stream, connection.initial_hello, attempt, frame, sink, Some(route.bridge.clone()), options);
                        let end = tokio::select! {
                            end = session => end,
                            () = route.withdrawn() => ViewerEnd {
                                reason: "账号中继配置已撤销或更改".into(), access_problem: None,
                                host_ended: false, retryable: false, local_stop: false,
                            },
                        };
                        route.ended(&end);
                        end
                    }
                    ViewerRoute::Direct => {
                        sink.tailnet_route(None);
                        if quietdesk_core::outbound_proxy::required(quietdesk_core::outbound_proxy::Scope::Direct) {
                            sink.account_route("设备直连 · 出站代理 · 代理端 DNS".into());
                        }
                        viewer_session(connection.stream, connection.initial_hello, attempt, frame, sink, None, options).await
                    }
                    ViewerRoute::Tailnet(bridge, mut previous) => {
                        sink.tailnet_route(Some(bridge.route(previous.clone())));
                        let session = viewer_session(connection.stream, connection.initial_hello, attempt, frame, sink.clone(), None, options);
                        let updates = async {
                            loop {
                                tokio::time::sleep(std::time::Duration::from_secs(4)).await;
                                let current = bridge.peer_route().await;
                                if current != previous {
                                    sink.tailnet_route(Some(bridge.route(current.clone())));
                                    previous = current;
                                }
                            }
                        };
                        tokio::select! {
                            end = session => end,
                            () = updates => unreachable!("route updates stop when the session ends"),
                        }
                    }
                }
            }
        },
    )
    .await;
    report.finish(ReportReason::viewer(&end)).await;
    end
}

struct ViewerSessionOptions {
    display_window: Option<quietdesk_core::display::DisplayWindow>,
    route_allows_print: bool,
    observe_round_trip: Option<crate::win::route_history::RoundTripObserver>,
}

async fn viewer_session<S: ViewerSink>(
    stream: tls::SecureStream,
    initial_hello: Option<quietdesk_core::wire::Message>,
    attempt: Attempt,
    frame: Arc<Mutex<Frame>>,
    sink: Arc<S>,
    relay: Option<Arc<quietdesk_core::relay::RelayViewerBridge>>,
    options: ViewerSessionOptions,
) -> ViewerEnd {
    let packets = Arc::new(DecodeQueue::new(window::MAX_BUFFERED_BYTES));
    let lease = crate::playback::AttemptGuard(packets.clone());
    let (acknowledgements, acknowledged) = mpsc::unbounded_channel();
    let (finished, mut decode_result) = tokio::sync::oneshot::channel();
    let (ready, decode_ready) = tokio::sync::oneshot::channel();
    let (decode_queue, decode_sink, decode_frame) = (packets.clone(), sink.clone(), frame.clone());
    let decoding = std::thread::Builder::new().name("decode".to_string()).spawn(move || {
        let result = decoder::run(&decode_queue, acknowledgements, decode_frame, decode_sink, ready);
        decode_queue.close();
        if let Err(error) = &result {
            log::error!("decoding stopped: {error}");
        }
        let _ = finished.send(result);
    });
    if let Err(error) = decoding {
        return ViewerEnd {
            reason: format!("无法启动解码线程：{error}"), access_problem: None, host_ended: false, retryable: false, local_stop: false
        };
    }
    // Startup failures can take time to tear down a driver too. Bound both
    // paths by the same deadline and let the user leave before either returns.
    let startup = tokio::time::timeout(Duration::from_secs(8), async {
        match decode_ready.await {
            Ok(caps) => Ok(caps),
            Err(_) => match (&mut decode_result).await {
                Ok(Err(error)) => Err(error),
                _ => Err(DeskError::platform("视频解码已停止")),
            },
        }
    });
    let (hevc_decodable, av1_decodable, main10_pq) = match attempt.prepare(startup).await {
        Ok(Ok(Ok(caps))) => caps,
        Ok(Ok(Err(error))) => return error.into(),
        Ok(Err(_)) => return DeskError::platform("启动视频解码器超时，请检查媒体功能包和显卡驱动").into(),
        Err(stopped) => return stopped,
    };
    let (peer, incoming) = peer::spawn_with_initial_message(stream, PeerConfig::default(), initial_hello);
    let transport = crate::session_runtime::Transport(peer);
    let ViewerSessionOptions { display_window, route_allows_print, observe_round_trip } = options;
    let pdf_print = route_allows_print && display_window.is_none() && !crate::managed::is_managed_app();
    let mut platform = WindowsViewer {
        packets,
        frame,
        hevc_decodable,
        main10_pq,
        av1_decodable,
        sink,
        display: None,
        media_display: None,
        bound_display_stream: None,
        relay,
        display_window,
        pdf_print,
        observe_round_trip,
    };
    let mut end = attempt.run(transport.0.clone(), incoming, &mut platform, acknowledged).await;
    drop(lease);
    // The driver may still be draining. It no longer owns publication rights.
    let budget = Duration::from_secs(2);
    let (_, decode_result) = tokio::join!(transport.finish(budget), tokio::time::timeout(budget, decode_result));
    if end.retryable
        && let Ok(Ok(Err(error))) = decode_result
    {
        end = error.into();
    }
    end
}

#[cfg(test)]
mod display_tests;
