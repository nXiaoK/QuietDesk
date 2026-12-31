//! The capture thread owns all native surfaces, the active encoder and the
//! screen-to-input binding. Never publish a target until it has a first frame.
use super::*;
use crate::capture_policy::Recovery;
use std::sync::atomic::{AtomicBool, Ordering};

pub(super) struct Worker {
    owner: CaptureSession,
    stop: Arc<AtomicBool>,
    preferred: Option<u32>,
    selected: Option<u32>,
    capture: Option<ScreenCapture>,
    stream: Option<Stream>,
    subscription: Option<CaptureSubscription>,
    privacy: Option<Overlay>,
    auto_privacy_owned: bool,
    auto_privacy_attempted: bool,
    cursor: Option<CursorWorker>,
    generation: CanvasGeneration,
    mode: display_mode_session::Session,
    revision: u64,
    next_mode_poll: Instant,
    paused: bool,
    hardware: bool,
    recovery: Recovery,
    frames: Vec<EncodedFrame>,
    media: Result<MediaFoundation>,
}

impl Drop for Worker {
    fn drop(&mut self) {
        self.owner.privacy_state.set_available(false);
        *self.owner.input_display.lock().unwrap() = None;
        self.privacy = None;
        self.stream = None;
        self.capture = None;
        self.mode.release(self.owner.desktop.check().is_ok());
    }
}

pub(super) fn run(commands: Receiver<Command>, preferred: Option<u32>, lost: impl Fn() -> bool, owner: CaptureSession, stop: Arc<AtomicBool>) {
    let _com = Com::enter();
    let mut worker = Worker {
        owner,
        stop,
        preferred,
        selected: None,
        capture: None,
        stream: None,
        subscription: None,
        privacy: None,
        auto_privacy_owned: false,
        auto_privacy_attempted: false,
        cursor: None,
        generation: CanvasGeneration::default(),
        mode: display_mode_session::Session::default(),
        revision: 0,
        next_mode_poll: Instant::now(),
        paused: false,
        hardware: true,
        recovery: Recovery::default(),
        frames: Vec::new(),
        media: MediaFoundation::start(),
    };
    while !worker.stop.load(Ordering::Acquire) {
        let wait = worker.next_wake(Instant::now());
        let command = match wait {
            Some(wait) if !wait.is_zero() => {
                let start = Instant::now();
                let result = commands.recv_timeout(wait);
                if matches!(result, Err(RecvTimeoutError::Timeout))
                    && let Some(stats) = worker.stream.as_mut().and_then(|stream| stream.stats.as_mut())
                {
                    stats.timed_out(wait, start.elapsed());
                }
                result
            }
            Some(wait) => commands.recv_timeout(wait),
            None => commands.recv().map_err(|_| RecvTimeoutError::Disconnected),
        };
        if !worker.live() {
            return;
        }
        crate::win::unattended::follow_input_desktop();
        match command {
            Ok(Command::Stop) | Err(RecvTimeoutError::Disconnected) => return,
            Ok(command) => worker.dispatch(command),
            Err(RecvTimeoutError::Timeout) => {}
        }
        if !worker.live() {
            return;
        }
        worker.tick_mode();
        if let Err(error) = worker.pump() {
            if worker.capture.as_ref().is_some_and(ScreenCapture::access_lost) && worker.try_restore_dxgi() {
                continue;
            }
            log::warn!("capture interrupted: {error}");
            worker.retire();
            if !worker.live() || !lost() {
                worker.stream = None;
            }
        }
    }
}

impl Worker {
    fn live(&self) -> bool {
        !self.stop.load(Ordering::Acquire) && self.owner.desktop.check().is_ok()
    }

    fn active(&self) -> bool {
        !self.paused && self.capture.is_some() && self.stream.is_some()
    }

    fn next_wake(&mut self, now: Instant) -> Option<Duration> {
        let want_auto_privacy = self.owner.auto_privacy_curtain.load(Ordering::Acquire) && self.owner.assist.is_none() && !crate::win::unattended::active();
        if !want_auto_privacy && self.auto_privacy_owned {
            self.privacy = None;
            self.auto_privacy_owned = false;
            self.auto_privacy_attempted = false;
        } else if want_auto_privacy && self.active() && self.privacy.is_none() && !self.auto_privacy_attempted {
            self.auto_privacy_attempted = true;
            if let Some(screen) = self.capture.as_mut().filter(|s| s.is_plain_gdi())
                && let Ok(overlay) = Overlay::show(screen, self.owner.privacy_state.clone(), || false)
            {
                self.privacy = Some(overlay);
                self.auto_privacy_owned = true;
            }
        }
        let mut wait = self.stream.as_ref().filter(|_| self.active()).map(|s| s.video_wait(now));
        if let Some(overlay) = &self.privacy {
            if !self.active() || !overlay.pump() || !self.capture.as_ref().is_some_and(|s| s.display.still_at_bounds()) {
                self.privacy = None;
                self.auto_privacy_owned = false;
            } else {
                let poll = Duration::from_millis(24);
                wait = Some(wait.map_or(poll, |d| d.min(poll)));
            }
        }
        if let Some(delay) = self.mode.poll_delay() {
            let poll = self.next_mode_poll.saturating_duration_since(now).min(delay);
            wait = Some(wait.map_or(poll, |d| d.min(poll)));
        }
        self.owner.privacy_state.set_available(self.active() && self.capture.as_ref().is_some_and(ScreenCapture::is_plain_gdi));
        wait
    }

    fn tick_mode(&mut self) {
        if let Some(delay) = self.mode.poll_delay()
            && Instant::now() >= self.next_mode_poll
        {
            self.next_mode_poll = Instant::now() + delay;
            self.mode.tick(self.revision, self.active() && self.privacy.is_none(), self.selected);
        }
    }

    fn retire(&mut self) {
        *self.owner.input_display.lock().unwrap() = None;
        self.owner.privacy_state.set_available(false);
        self.privacy = None;
        self.auto_privacy_owned = false;
        self.auto_privacy_attempted = false;
        self.subscription = None;
        self.revision += 1;
        if let Some(screen) = self.capture.take()
            && !screen.is_plain_gdi()
            && screen.display.still_on_surface()
        {
            self.recovery.lost(screen.display.info.id, Instant::now());
        }
        if let Some(worker) = &self.cursor {
            let _ = worker.set_target(CursorTarget::Unavailable);
        }
    }

    fn acquire(&self, display: &Display) -> Result<ScreenCapture> {
        let open = || {
            let independent = self.cursor.is_some() && self.owner.assist.is_none();
            let auto_privacy = self.owner.auto_privacy_curtain.load(Ordering::Acquire) && self.owner.assist.is_none() && !crate::win::unattended::active();
            if auto_privacy {
                ScreenCapture::open_gdi(display, independent)
                    .and_then(ScreenCapture::ready)
                    .or_else(|_| ScreenCapture::for_cursor_mode(display, independent)?.ready())
            } else if self.recovery.prefer_gdi(display.info.id, Instant::now()) {
                log::info!("using GDI after repeated desktop duplication failures");
                ScreenCapture::open_gdi(display, independent)?.ready()
            } else {
                ScreenCapture::for_cursor_mode(display, independent)?.ready()
            }
        };
        let screen = match &self.owner.assist {
            Some(scope) => scope.perform(SessionPermission::VIEW, open).ok_or_else(stopped)??,
            None => open()?,
        };
        if !self.live() || !display.still_on_surface() {
            return Err(DeskError::platform("准备采集期间显示器布局已改变"));
        }
        Ok(screen)
    }

    fn target(&self, display: &Display) -> Result<()> {
        if let Some(cursor) = &self.cursor {
            cursor.set_target(if self.paused { CursorTarget::Paused } else { CursorTarget::Active(display.bounds) })?;
        }
        Ok(())
    }

    fn bind(&mut self, capture: ScreenCapture) {
        self.privacy = None;
        self.subscription = None;
        if capture.is_plain_gdi() {
            self.recovery.gdi_started(capture.display.info.id, Instant::now());
        }
        self.selected = Some(capture.display.info.id);
        *self.owner.input_display.lock().unwrap() = Some(capture.display.clone());
        self.capture = Some(capture);
    }

    fn can_replace_source(&self) -> bool {
        self.active()
            && self.privacy.is_none()
            && !self.owner.auto_privacy_curtain.load(Ordering::Acquire)
            && self.owner.assist.is_none()
            && self.subscription.as_ref().is_none_or(|sub| Arc::strong_count(&sub.surface) == 1)
    }

    /// Keep the media epoch and encoder only when a new duplication can
    /// produce a real frame of the same desktop on the same D3D11 device.
    fn try_restore_dxgi(&mut self) -> bool {
        if !self.can_replace_source() {
            return false;
        }
        let (Some(screen), Some(stream)) = (&self.capture, &self.stream) else { return false };
        let now = Instant::now();
        let reason = if screen.is_plain_gdi() {
            if !stream.can_capture() || !self.recovery.begin_probe(now) {
                return false;
            }
            "GDI cooldown"
        } else {
            if !screen.access_lost() || !self.recovery.begin_rebind(screen.display.info.id, now) {
                return false;
            }
            "DXGI_ERROR_ACCESS_LOST"
        };
        use crate::win::{desktop_session::display_events, unattended};
        let events = display_events();
        let desktop = unattended::desktop_moves();
        let same_desktop = || self.live() && unattended::follow_input_desktop() && desktop == unattended::desktop_moves() && screen.display.still_on_surface();
        if !same_desktop() {
            return false;
        }
        let next = match screen.retry_duplication() {
            Ok(next) => next,
            Err(error) => {
                log::warn!("could not restore desktop duplication after {reason}: {error}");
                return false;
            }
        };
        if !displays::outputs().is_ok_and(|outputs| outputs.iter().any(|display| display.same_surface(&screen.display)))
            || !same_desktop()
            || !self.can_replace_source()
            || events != display_events()
            || (stream.main10_pq() && next.scrgb.is_empty())
        {
            return false;
        }
        let stream = self.stream.as_mut().unwrap();
        // The first recovered image may also be the last one on a still desktop.
        stream.picture.has_picture = false;
        stream.picture.gpu_picture = false;
        stream.refinement.reset();
        stream.cadence.resume(Instant::now());
        self.capture = Some(next);
        self.owner.privacy_state.set_available(false);
        log::info!("restored desktop duplication after {reason} without restarting video");
        true
    }

    fn ensure_source(&mut self) -> Result<(u32, u32)> {
        if self.capture.is_none() {
            let outputs = displays::outputs()?;
            let id = self.selected.or(self.preferred);
            let display = displays::preferred(&outputs, id);
            if id.is_some_and(|id| id != display.info.id) {
                return Err(DeskError::platform("共享显示器已断开，请重新选择"));
            }
            let capture = self.acquire(display)?;
            self.target(display)?;
            self.bind(capture);
        }
        let screen = self.capture.as_ref().ok_or_else(stopped)?;
        Ok((screen.width() as u32, screen.height() as u32))
    }

    fn topology(&mut self, outputs: Vec<Display>) -> Result<HostDisplays> {
        let target = displays::preferred(&outputs, self.selected.or(self.preferred));
        if !matches!(outputs.as_slice(), [only] if self.capture.as_ref().is_some_and(|s| s.display.same_surface(only))) {
            self.privacy = None;
        }
        let needs_restart = self.capture.as_ref().map_or(self.stream.is_some(), |s| !s.display.same_surface(target));
        let id = target.info.id;
        Ok(HostDisplays { selected_display_id: id, needs_restart, displays: displays::directory(outputs, Some(id)) })
    }

    fn switch(&mut self, id: u32, settings: StreamSettings, sink: FrameSink, reply: &oneshot::Sender<Result<DisplaySwitch>>) -> Result<DisplaySwitch> {
        self.revision += 1;
        let outputs = displays::outputs()?;
        // Stage a complete replacement before disturbing the current stream.
        let staged = (|| {
            let display = outputs.iter().find(|d| d.info.id == id).ok_or_else(|| DeskError::platform("所选显示器已断开"))?;
            let same = self.capture.as_ref().is_some_and(|s| s.display.same_surface(display));
            let replacement = if same { None } else { Some(self.acquire(display)?) };
            let screen = replacement.as_ref().or(self.capture.as_ref()).ok_or_else(stopped)?;
            let codec = self.stream.as_ref().map_or(VideoCodec::H264, Stream::codec);
            let main10 = self.stream.as_ref().is_some_and(|stream| stream.main10_requested);
            let (stream, state) = open_stream(screen, settings, codec, sink, self.hardware, main10)?;
            if reply.is_closed() || !self.live() || !display.still_on_surface() {
                return Err(DeskError::platform("切换已取消或显示器布局已改变"));
            }
            Ok((replacement, stream, state, display))
        })();
        let (replacement, stream, mut state, display) = match staged {
            Ok(staged) => staged,
            Err(error)
                if self.live() && self.capture.as_ref().is_some_and(|s| s.display.still_on_surface() && outputs.iter().any(|d| d.same_surface(&s.display))) =>
            {
                return Ok(DisplaySwitch::Retained(error.to_string()));
            }
            Err(error) => return Err(error),
        };
        self.target(display)?;
        self.generation.update(display, &mut state, replacement.is_some() || self.capture.is_none())?;
        if let Some(next) = replacement {
            self.bind(next);
        }
        self.stream = Some(stream);
        Ok(DisplaySwitch::Applied(state))
    }

    fn configure(&mut self, settings: StreamSettings, codec: VideoCodec, pq: bool, sink: FrameSink) -> Result<(VideoStreamState, VideoCodec)> {
        self.revision += 1;
        self.media.as_ref().map_err(|error| DeskError::platform(error.to_string()))?;
        self.stream = None;
        let replaced = self.capture.is_none();
        self.ensure_source()?;
        let screen = self.capture.as_ref().ok_or_else(stopped)?;
        let (stream, mut state) = open_stream(screen, settings, codec, sink, self.hardware, pq)?;
        if !self.live() || !screen.display.still_on_surface() {
            return Err(stopped());
        }
        if self.owner.assist.is_none() {
            self.generation.update(&screen.display, &mut state, replaced)?;
        }
        let actual = stream.codec();
        self.stream = Some(stream);
        Ok((state, actual))
    }

    fn probe(&mut self, settings: StreamSettings, reply: oneshot::Sender<CodecSupport>) {
        // A driver can stall in activation or shutdown even after the async
        // caller times out. Bound outstanding native probes across reconnects.
        static SLOTS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(quietdesk_core::host::WINDOWS_VIEWER_LIMIT);
        let Some(screen) = self.capture.as_ref().filter(|_| self.hardware && self.media.is_ok()) else {
            return;
        };
        let Some(adapter) = screen.probe_adapter.clone() else { return };
        let Ok(slot) = SLOTS.try_acquire() else {
            self.hardware = false;
            log::warn!("encoder probes busy; using software H.264");
            return;
        };
        let hdr = !screen.scrgb.is_empty();
        let (w, h) = settings.dimensions(screen.width() as u32, screen.height() as u32);
        let started = std::thread::Builder::new().name("codec-probe".into()).spawn(move || {
            let _slot = slot;
            let _com = Com::enter();
            let Ok(_media) = MediaFoundation::start() else { return };
            let Some(device) = ScreenCapture::probe_device(&adapter) else { return };
            let available = |codec, pq| {
                if reply.is_closed() {
                    return false;
                }
                let start = Instant::now();
                let supported = HardwareEncoder::new(w, h, settings, &device, codec, pq).is_ok();
                log::debug!("pre-Hello {codec:?} (PQ={pq}) probe: {supported}, {} ms", start.elapsed().as_millis());
                supported
            };
            let hevc = available(VideoCodec::Hevc, false);
            let main10 = hevc && hdr && available(VideoCodec::Hevc, true);
            let av1 = available(VideoCodec::Av1, false);
            let _ = reply.send(CodecSupport { hevc, main10, av1 });
        });
        if let Err(error) = started {
            log::warn!("could not start optional encoder probes: {error}");
        }
    }

    fn pause(&mut self, pause: bool) -> Result<()> {
        if self.paused == pause {
            return Ok(());
        }
        self.revision += 1;
        if pause {
            self.privacy = None;
        } else if self.stream.is_some() {
            // Don't let a buffered pre-pause IDR leave a software MFT on resume.
            request_stream_key_frame(&mut self.stream, true, &mut self.hardware)?;
        }
        if let Some(cursor) = &self.cursor {
            cursor.set_target(match (pause, &self.capture) {
                (true, _) => CursorTarget::Paused,
                (false, Some(screen)) => CursorTarget::Active(screen.display.bounds),
                _ => CursorTarget::Unavailable,
            })?;
        }
        self.paused = pause;
        Ok(())
    }

    fn cursor(&mut self, output: Option<watch::Sender<Option<HostCursorSample>>>) -> Result<()> {
        self.revision += 1;
        let screen = self.capture.as_mut().ok_or_else(stopped)?;
        let target = if self.paused { CursorTarget::Paused } else { CursorTarget::Active(screen.display.bounds) };
        let next = match (&self.cursor, output) {
            (Some(worker), Some(output)) => return worker.rebind(output, target),
            (None, Some(output)) => Some(CursorWorker::start(output, target)?),
            (_, None) => None,
        };
        if next.is_some() != self.cursor.is_some() {
            self.privacy = None;
            if self.stream.is_some() {
                request_stream_key_frame(&mut self.stream, true, &mut self.hardware)?;
            }
            screen.set_cursor_mode(next.is_some())?;
        }
        self.cursor = next;
        Ok(())
    }

    fn dispatch(&mut self, command: Command) {
        match command {
            Command::MatchLocalDisplay(request) => {
                self.mode.toggle(request, self.revision, || {
                    let screen = self.capture.as_ref().filter(|_| self.owner.assist.is_none() && !self.paused && self.privacy.is_none())?;
                    let stream = self.stream.as_ref()?;
                    displays::ModeProposal::for_capture(
                        &screen.display,
                        stream.picture.size.0.max(stream.picture.size.1),
                        stream.settings.frames_per_second as u32,
                    )
                });
            }
            Command::Privacy(enable, reply) => {
                self.revision += 1;
                if !enable {
                    self.privacy = None;
                }
                if let Some(reply) = reply.filter(|r| !r.is_closed()) {
                    let result = if enable && self.privacy.is_none() && self.active() {
                        self.capture
                            .as_mut()
                            .ok_or_else(local_privacy::unavailable)
                            .and_then(|s| Overlay::show(s, self.owner.privacy_state.clone(), || reply.is_closed()))
                            .map(|overlay| self.privacy = Some(overlay))
                    } else if enable && self.privacy.is_none() {
                        Err(local_privacy::unavailable())
                    } else {
                        Ok(())
                    };
                    if reply.send(result).is_err() && enable {
                        self.privacy = None;
                    }
                }
            }
            Command::Size(reply) => {
                let _ = reply.send(self.ensure_source());
            }
            Command::InitialSize(reply) => {
                let _ = reply.send(self.ensure_source());
            }
            Command::Displays(outputs, reply) => {
                if !reply.is_closed() {
                    let _ = reply.send(self.topology(outputs));
                }
            }
            Command::SwitchDisplay(id, settings, sink, reply) => {
                if !reply.is_closed() {
                    let result = self.switch(id, settings, sink, &reply);
                    let _ = reply.send(result);
                }
            }
            Command::ProbeCodecs(settings, reply) => {
                if !reply.is_closed() {
                    self.probe(settings, reply);
                }
            }
            Command::SoftwareOnly => self.hardware = false,
            Command::Configure(settings, codec, pq, sink, reply) => {
                if !reply.is_closed() && reply.send(self.configure(settings, codec, pq, sink)).is_err() {
                    self.stream = None;
                }
            }
            Command::Bitrate(rate, reply) => {
                let _ = reply.send(self.stream.as_mut().ok_or_else(stopped).and_then(|s| s.set_bitrate(rate)));
            }
            Command::Pause(paused, reply) => {
                let _ = reply.send(self.pause(paused));
            }
            Command::KeyFrame(reply) => {
                let _ = reply.send(request_stream_key_frame(&mut self.stream, true, &mut self.hardware));
            }
            Command::Cursor(output, reply) => {
                let _ = reply.send(self.cursor(output));
            }
            Command::Stop => {}
        }
    }

    fn pump(&mut self) -> Result<()> {
        use crate::win::crash_report::Stage;
        if !self.active() {
            if let Some(stream) = &mut self.stream {
                stream.stats = None;
            }
            return Ok(());
        }
        if self.capture.as_ref().is_some_and(ScreenCapture::is_plain_gdi) && self.try_restore_dxgi() {
            return Ok(());
        }
        let screen = self.capture.as_mut().ok_or_else(stopped)?;
        if !screen.display.video_surface_current() {
            return Err(DeskError::platform("共享屏幕已改变"));
        }
        if let Some(shared) = &self.owner.shared_captures
            && self.subscription.as_ref().is_none_or(|s| !s.surface.display.same_surface(&screen.display))
        {
            self.subscription = Some(CaptureSubscription {
                surface: shared.attach(&screen.display, &self.owner.desktop),
                seen: None,
                cursor: EmbeddedPointer::default(),
                pixels: Vec::new(),
                imports: Default::default(),
            });
        }
        let stream = self.stream.as_mut().ok_or_else(stopped)?;
        let now = Instant::now();
        stream.stats.get_or_insert_with(|| VideoStats::new(now, screen.backend())).report_if_due(now, screen.backend(), stream.settings.frames_per_second);
        let _encoding = Stage::Encode.enter();
        match stream.poll(&mut self.frames, &mut self.hardware) {
            Ok(true) => {}
            Ok(false) => {
                self.stream = None;
                return Ok(());
            }
            Err(error) => {
                log::error!("encoder failed: {error}");
                self.stream = None;
                return Ok(());
            }
        }
        let slot = Instant::now();
        if !stream.video_wait(slot).is_zero() {
            return Ok(());
        }
        let frame = if !stream.cadence.wait(slot).is_zero() {
            let refined = match self.owner.assist.as_deref() {
                Some(scope) => scope.perform(SessionPermission::VIEW, || stream.refine()).ok_or_else(stopped)?,
                None => stream.refine(),
            };
            if matches!(refined, encode::Sample::Idle) {
                return Ok(());
            }
            refined
        } else {
            let _sampling = Stage::Capture.enter();
            stream.sample(slot, screen, &mut self.subscription, self.cursor.is_some(), self.owner.assist.as_deref())?
        };
        if self.stop.load(Ordering::Acquire) || self.owner.desktop.check().is_err() || !screen.display.video_surface_current() {
            return Err(stopped());
        }
        if let Some(preview) = &mut self.owner.preview
            && self.owner.assist.is_none()
            && !crate::win::unattended::active()
        {
            preview.sample(screen, self.subscription.as_ref());
        }
        match stream.submit(frame, &mut self.frames, &mut self.hardware) {
            Ok(true) => {}
            Ok(false) => self.stream = None,
            Err(error) => {
                log::error!("video encoding stopped: {error}");
                self.stream = None;
            }
        }
        Ok(())
    }
}
