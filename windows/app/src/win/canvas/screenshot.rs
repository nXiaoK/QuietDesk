//! Saves the decoded host frame confirmed by Direct2D, including any host watermark.
use super::*;
use quietdesk_core::session_permissions::SessionPermissionSnapshot;
use quietdesk_core::session_tools::SessionToolEvent;
use std::io::{self, Write};
use std::path::Path;

const REQUIRED: SessionPermission = SessionPermission::VIEW.union(SessionPermission::SCREENSHOT);

/// Updated before posting window messages so a modal save picker cannot hide a pending revocation.
#[derive(Default)]
pub(super) struct Session {
    permission: Option<SessionPermissionSnapshot>,
    receiving: Option<MediaStreamId>,
    display: Option<DisplayGeometry>,
    display_pending: bool,
    canvas: Option<quietdesk_core::messages::VideoStreamState>,
    revision: u64,
}

impl Session {
    pub(super) fn observe(&mut self, event: &ViewerEvent) {
        match event {
            ViewerEvent::Tool(SessionToolEvent::Permissions { snapshot, .. }) => self.permission = Some(*snapshot),
            ViewerEvent::Tool(SessionToolEvent::Closed) => self.reset(),
            ViewerEvent::Displays { canvas, displays, selected, pending, revision, .. } => {
                let display = DisplayGeometry::selected(displays, *selected, *revision);
                let pending = pending.is_some();
                let bound = canvas.filter(|state| state.canvas_generation.is_some() && state.canvas_binding.is_some());
                if self.canvas != bound || self.display != display || self.display_pending != pending {
                    self.canvas = bound;
                    self.display = display;
                    self.display_pending = pending;
                    self.invalidate();
                }
            }
            // A binding notice precedes its display snapshot. In-place quality receipts can omit the binding.
            ViewerEvent::Stream { stream, .. }
                if stream.canvas_binding.is_some()
                    && self.canvas.is_some_and(|old| {
                        (old.canvas_generation, old.canvas_binding, old.width, old.height)
                            != (stream.canvas_generation, stream.canvas_binding, stream.width, stream.height)
                    }) =>
            {
                self.canvas = None;
                self.invalidate();
            }
            ViewerEvent::Paused { .. } => self.invalidate(),
            _ => {}
        }
    }

    pub(super) fn media_receiving(&mut self, stream: Option<MediaStreamId>) {
        if self.receiving != stream {
            self.receiving = stream;
            self.invalidate();
        }
    }

    pub(super) fn invalidate(&mut self) {
        self.revision += 1;
    }

    pub(super) fn reset(&mut self) {
        *self = Self { revision: self.revision + 1, ..Self::default() };
    }

    fn permits(&self, snapshot: Option<SessionPermissionSnapshot>) -> bool {
        self.permission == snapshot && snapshot.is_some_and(|permission| permission.permissions().contains(REQUIRED))
    }

    fn confirms(&self, frame: &Frame) -> bool {
        !self.display_pending
            && self.display.is_some()
            && self.display == frame.display
            && frame.stream == self.receiving
            && self
                .canvas
                .is_some_and(|canvas| canvas.canvas_binding == frame.stream && canvas.width == frame.width as i64 && canvas.height == frame.height as i64)
    }
}

struct Capture {
    generation: u64,
    revision: u64,
    permission: Option<SessionPermissionSnapshot>,
    width: usize,
    height: usize,
    pixels: Arc<Vec<u8>>,
}

impl ViewerWindow {
    /// Called on the Win32 window owner thread for the selected device while the
    /// workspace has focus. Never reads the desktop, a file or the clipboard.
    pub(in crate::win) fn device_preview(&self) -> Option<String> {
        let canvas = unsafe {
            if !IsWindow(Some(self.window)).as_bool() || !IsWindowVisible(self.window).as_bool() || IsIconic(self.window).as_bool() {
                return None;
            }
            (GetWindowLongPtrW(self.window, GWLP_USERDATA) as *const Canvas).as_ref()?
        };
        if !canvas.connected || !canvas.current_generation() || canvas.closing || canvas.paused || canvas.pending_pause.is_some() {
            return None;
        }
        let capture = canvas.current_capture()?;
        let pixels = capture.pixels.as_slice();
        if capture.width.checked_mul(capture.height)?.checked_mul(4)? != pixels.len() || pixels.is_empty() {
            return None;
        }
        let edge = capture.width.max(capture.height);
        let w = (capture.width * edge.min(200) / edge).max(1);
        let h = (capture.height * edge.min(200) / edge).max(1);
        let mut thumbnail = Vec::with_capacity(w * h * 4);
        for y in 0..h {
            for x in 0..w {
                let offset = (y * capture.height / h * capture.width + x * capture.width / w) * 4;
                thumbnail.extend_from_slice(&pixels[offset..offset + 4]);
            }
        }
        let png = encode_png(w, h, &thumbnail).ok()?;
        let session = canvas.mailbox.screenshot.lock().ok()?;
        if session.revision != capture.revision || !session.permits(capture.permission) || !canvas.current_generation() || png.len() > 128 * 1024 {
            return None;
        }
        Some(quietdesk_core::relay::base64_encode(&png))
    }
}

impl Canvas {
    fn screenshot_visible(&self) -> bool {
        unsafe { IsWindowVisible(self.window).as_bool() && !IsIconic(self.window).as_bool() && GetForegroundWindow() == self.window }
    }

    fn screenshot_active(&self) -> bool {
        self.connected && self.current_generation() && !self.closing && self.screenshot_visible() && !self.paused && self.pending_pause.is_none()
    }

    pub(super) fn screenshot_available(&self) -> bool {
        !self.screenshot_pending && self.screenshot_active() && self.mailbox.screenshot.lock().unwrap().permits(self.extension_tools.snapshot)
    }

    fn capture_screenshot(&self) -> Option<Capture> {
        if !self.screenshot_active() {
            return None;
        }
        self.current_capture()
    }

    fn current_capture(&self) -> Option<Capture> {
        if self.fresh_after.is_some() || !self.matches_uploaded_display() || !self.presented_at.is_some_and(|time| time.elapsed() < Duration::from_secs(3)) {
            return None;
        }
        let state = self.mailbox.screenshot.lock().unwrap();
        let frame = self.mailbox.frame.lock().unwrap().clone();
        let permission = self.extension_tools.snapshot;
        if !(state.permits(permission)
            && state.confirms(&frame)
            && Some(frame.serial) == self.presented_serial
            && frame.display == self.presented_display
            && frame.stream == self.presented_stream)
        {
            return None;
        }
        let revision = state.revision;
        drop(state);
        let pixels = frame.pixels()?;
        // Readback may have waited on the GPU. Don't hold either mailbox
        // lock during that wait, or miss a concurrent revocation.
        let state = self.mailbox.screenshot.lock().unwrap();
        (state.revision == revision && state.permits(permission) && state.confirms(&frame)).then_some(Capture {
            generation: self.generation,
            revision,
            permission,
            width: frame.width,
            height: frame.height,
            pixels,
        })
    }

    fn finish_screenshot(&self, capture: &Capture, path: &Path, png: &[u8]) -> Option<io::Result<()>> {
        let session = self.mailbox.screenshot.lock().unwrap();
        // A subsequent frame in the same stream does not invalidate the captured image.
        (self.screenshot_active() && self.generation == capture.generation && session.revision == capture.revision && session.permits(capture.permission))
            .then(|| write_png(path, png))
    }
}

pub(super) unsafe fn choose_destination(window: HWND, canvas: *mut Canvas) {
    use windows::Win32::Foundation::ERROR_CANCELLED;

    unsafe {
        let (mailbox, capture) = {
            let current = &mut *canvas;
            if current.screenshot_pending {
                return;
            }
            if !current.screenshot_available() {
                current.set_status(L::screenshot_unavailable.text());
                return;
            }
            current.release();
            current.draw();
            let Some(capture) = current.capture_screenshot() else {
                current.set_status(L::screenshot_stale.text());
                return;
            };
            current.screenshot_pending = true;
            (current.mailbox.clone(), capture)
        };
        let path = super::super::util::save_destination_overwrite(window, L::save_screenshot.wide(), w!("QuietDesk-Screenshot.png"), w!("png"));

        // The native picker pumps window messages, including session closure and display changes.
        let current = GetWindowLongPtrW(window, GWLP_USERDATA) as *mut Canvas;
        if current.is_null() || !Arc::ptr_eq(&mailbox, &(*current).mailbox) {
            return;
        }
        let current = &mut *current;
        current.screenshot_pending = false;
        let message = match path {
            Ok(path) => match encode_png(capture.width, capture.height, &capture.pixels)
                .map_err(io::Error::other)
                .map(|png| current.finish_screenshot(&capture, &path, &png))
            {
                Ok(Some(Ok(()))) => L::screenshot_done(path.display()),
                Ok(None) => L::screenshot_changed.text().into(),
                Ok(Some(Err(error))) | Err(error) => L::screenshot_failed(path.display(), error),
            },
            Err(error) if error.code() == ERROR_CANCELLED.to_hresult() => {
                current.set_status(L::screenshot_cancelled.text());
                return;
            }
            Err(error) => L::screenshot_picker_failed(error),
        };
        current.set_status(&message.replace('\n', " "));
        let text = wide(&message);
        MessageBoxW(Some(window), PCWSTR(text.as_ptr()), L::save_screenshot.wide(), MB_OK);
    }
}

fn encode_png(width: usize, height: usize, bgra: &[u8]) -> Result<Vec<u8>, png::EncodingError> {
    let mut rgb = Vec::with_capacity(width * height * 3);
    for &[b, g, r, _] in bgra.as_chunks::<4>().0 {
        rgb.extend_from_slice(&[r, g, b]);
    }
    let mut output = Vec::new();
    let mut encoder = png::Encoder::new(&mut output, width as u32, height as u32);
    encoder.set_color(png::ColorType::Rgb);
    encoder.set_compression(png::Compression::Fast);
    let mut writer = encoder.write_header()?;
    writer.write_image_data(&rgb)?;
    writer.finish()?;
    Ok(output)
}

fn write_png(path: &Path, png: &[u8]) -> io::Result<()> {
    let staging = path.with_file_name(format!(".quietdesk-screenshot-{}.tmp", uuid::Uuid::new_v4()));
    let mut file = std::fs::File::create_new(&staging)?;
    let written = file.write_all(png).and_then(|()| file.sync_all());
    drop(file);
    let result = written.and_then(|()| super::super::update::move_file_atomic(&staging, path, true).map_err(io::Error::other));
    if result.is_err() {
        let _ = std::fs::remove_file(staging);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::messages::{StreamSettings, VideoStreamState};
    use quietdesk_core::session_permissions::{SessionPermissionBinding, SessionPermissionGate};
    use std::io::Cursor;
    use std::num::NonZeroU32;
    use uuid::Uuid;
    use windows::Win32::System::Ole::{OleInitialize, OleUninitialize};

    fn grant(mailbox: &Mailbox, gate: &SessionPermissionGate, permissions: SessionPermission) {
        gate.replace(permissions);
        mailbox.event(ViewerEvent::Tool(SessionToolEvent::Permissions {
            snapshot: gate.snapshot(),
            chat: false,
            summary: false,
            recording: false,
            annotation: false,
            pen: false,
            touch: false,
            talk_to_host: false,
            talk_to_viewer: false,
        }));
    }

    fn stream_state(stream: MediaStreamId, generation: u32) -> VideoStreamState {
        VideoStreamState {
            canvas_generation: NonZeroU32::new(generation),
            canvas_binding: Some(stream),
            settings: StreamSettings::new(1280, 30, 5),
            width: 2,
            height: 2,
        }
    }

    fn declare_stream(mailbox: &Mailbox, stream: VideoStreamState) {
        mailbox.event(ViewerEvent::Stream { stream, error: None });
    }

    fn declare_display(mailbox: &Mailbox, displays: &[RemoteDisplayInfo], pending: Option<u32>, revision: u64, canvas: Option<VideoStreamState>) {
        mailbox.event(ViewerEvent::Displays { displays: displays.to_vec(), selected: Some(1), pending, revision, canvas, error: None });
    }

    #[test]
    #[ignore = "requires an isolated Windows or Wine desktop"]
    fn professional_quality_menu_reports_only_received_media() {
        unsafe {
            let runtime = tokio::runtime::Builder::new_current_thread().build().unwrap();
            let (_change, reconnect) = watch::channel(false);
            let scenario = VideoScenario::DesignGradient;
            let host = Uuid::new_v4();
            let owner = CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!(""), WINDOW_STYLE(0), 0, 0, 0, 0, Some(HWND_MESSAGE), None, None, None).unwrap();
            // Keep the runtime parked, with only synthetic media and no connection.
            let viewer = open(
                runtime.handle(),
                owner,
                ViewerLaunch::ordinary(("127.0.0.1".into(), 1).into(), None, Some((host, scenario))),
                &Settings::default(),
                None,
                reconnect,
            )
            .unwrap();
            let canvas = GetWindowLongPtrW(viewer.window, GWLP_USERDATA) as *mut Canvas;
            let mailbox = (*canvas).mailbox.clone();
            let initial = StreamSettings::new(1920, 60, 12);
            assert_eq!(mailbox.confirmed_quality_for_host(Some(Uuid::new_v4()), initial, None), (initial, None));
            (*canvas).connected = true;
            (*canvas).supports_quality = true;
            (*canvas).supports_audio = true;
            SendMessageW(viewer.window, WM_COMMAND, Some(WPARAM(MENU_PRESET)), None);
            assert!((*canvas).quality_pending, "a fixed quality preset waits for the host even with no professional preset selected");
            mailbox.quality_selection(initial, None, false);
            SendMessageW(viewer.window, WM_SESSION_EVENT, None, None);
            assert!(!(*canvas).quality_pending);
            assert_eq!(mailbox.confirmed_quality_for_host(Some(host), initial, None), (initial, Some(scenario)));
            let media = MediaStreamId { session_id: Uuid::new_v4(), transport_epoch: 1, codec_epoch: 1 };
            let stale = stream_state(media, 1);
            declare_stream(&mailbox, VideoStreamState { settings: initial, ..stale });
            let displays = [RemoteDisplayInfo::new(1, "Synthetic display", 1920, 1080, true)];
            declare_display(&mailbox, &displays, None, 1, Some(stale));
            SendMessageW(viewer.window, WM_SESSION_EVENT, None, None);
            let popup = (*canvas).chrome.popup(TOOL_QUALITY, &(*canvas).displays.popup).unwrap();
            let line = |index| {
                let mut buffer = [0u16; 160];
                let length = GetMenuStringW(popup.0, (QUALITY_FEEDBACK + index) as u32, Some(&mut buffer), MF_BYCOMMAND);
                String::from_utf16_lossy(&buffer[..length as usize])
            };
            (*canvas).update_quality_menu();
            assert_eq!(line(1), L::waiting_picture.text());
            assert!(line(2).contains(&L::encode_limit(60, 12)));
            assert_eq!(line(3), L::track_disabled.text());

            *mailbox.frame.lock().unwrap() =
                Frame { codec: Some(VideoCodec::Hevc), width: 1920, height: 1080, tone_mapped_pq: true, serial: 1, ..Frame::default() };
            (*canvas).audio_playing = true;
            (*canvas).audio_layout = AudioLayout::Surround51;
            (*canvas).update_quality_menu();
            assert_eq!(line(1), L::picture_info(1920, 1080, "HEVC", L::pq_to_sdr.text()));
            assert_eq!(line(3), L::track_surround51.text());
            assert_eq!(GetMenuState(popup.0, (MENU_SCENARIO + 2) as u32, MF_BYCOMMAND) & MF_CHECKED.0, MF_CHECKED.0);

            SendMessageW(viewer.window, WM_COMMAND, Some(WPARAM(MENU_QUALITY + 1)), None);
            (*canvas).audio_pending = true;
            (*canvas).update_quality_menu();
            assert_eq!(line(0), L::quality_pending.text());
            assert_eq!(line(3), L::track_changing.text());
            assert_ne!(GetMenuState(popup.0, MENU_SCENARIO as u32, MF_BYCOMMAND) & MF_GRAYED.0, 0);
            let professional = StreamSettings::new(2560, 30, 30);
            mailbox.quality_selection(professional, Some(scenario), true);
            mailbox.quality_selection(SESSION_QUALITY_PRESETS[2].1, None, false);
            mailbox.retry(RetryStatus::Connecting { attempt: 1 });
            assert_eq!(mailbox.confirmed_quality_for_host(Some(host), initial, None), (professional, Some(scenario)));
            let accepted = VIEWER_QUALITIES[1].1;
            mailbox.quality_selection(accepted, None, true);
            mailbox.retry(RetryStatus::Connecting { attempt: 2 });
            assert_eq!(mailbox.confirmed_quality_for_host(Some(host), initial, None), (accepted, None));
            let mut notice = MSG::default();
            assert!(PeekMessageW(&mut notice, Some(owner), WM_CANVAS_RECORDS, WM_CANVAS_RECORDS, PM_REMOVE).as_bool());
            assert_eq!(notice.wParam.0, viewer.window.0 as usize);
            DestroyWindow(viewer.window).unwrap();
            let updates = viewer.take_record_updates();
            let mut updates = updates.into_iter();
            assert!(matches!(updates.next(), Some(RecordUpdate::Quality { peer, scenario: Some(value) }) if peer == host && value == scenario));
            assert!(matches!(updates.next(), Some(RecordUpdate::Quality { peer, scenario: None }) if peer == host));
            assert!(updates.next().is_none());
            DestroyWindow(owner).unwrap();
        }
    }

    static CANCELLED_PICKER: AtomicBool = AtomicBool::new(false);

    unsafe extern "system" fn cancel_picker(_: HWND, _: u32, timer: usize, _: u32) {
        unsafe {
            let foreground = GetForegroundWindow();
            if !foreground.is_invalid() && GetAncestor(foreground, GA_ROOTOWNER) != foreground {
                let _ = KillTimer(None, timer);
                PostMessageW(Some(foreground), WM_CLOSE, WPARAM(0), LPARAM(0)).unwrap();
                CANCELLED_PICKER.store(true, Ordering::Relaxed);
            }
        }
    }

    #[test]
    #[ignore = "requires a private Windows or Wine desktop for the real canvas and native save picker"]
    fn synthetic_viewer_screenshot_on_isolated_desktop() {
        unsafe {
            OleInitialize(None).unwrap();
            let runtime = tokio::runtime::Builder::new_current_thread().build().unwrap();
            let (_change, reconnect) = watch::channel(false);
            // The runtime stays parked. No host connection, local capture or clipboard is started.
            let viewer = open(
                runtime.handle(),
                HWND::default(),
                ViewerLaunch::ordinary(("127.0.0.1".into(), 1).into(), None, None),
                &Settings::default(),
                None,
                reconnect,
            )
            .unwrap();
            let window = viewer.window;
            SetForegroundWindow(window).ok().unwrap();
            let pointer = GetWindowLongPtrW(window, GWLP_USERDATA) as *mut Canvas;
            (*pointer).connected = true;
            let mailbox = (*pointer).mailbox.clone();
            let stream = MediaStreamId { session_id: Uuid::new_v4(), transport_epoch: 1, codec_epoch: 1 };
            let displays = vec![RemoteDisplayInfo::new(1, "Primary", 1280, 720, true), RemoteDisplayInfo::new(2, "Secondary", 1280, 720, false)];
            let selected = DisplayGeometry::selected(&displays, Some(1), 0);
            let declared = stream_state(stream, 1);
            declare_stream(&mailbox, declared);
            declare_display(&mailbox, &displays, None, 0, Some(declared));
            mailbox.media_receiving(Some(stream));
            // Synthetic marker pixels stand in for the pixels already watermarked by the host.
            *mailbox.frame.lock().unwrap() = Frame {
                stream: Some(stream),
                display: selected,
                serial: 1,
                width: 2,
                height: 2,
                bgra: Arc::new(vec![0, 0, 250, 255, 9, 8, 7, 0, 6, 5, 4, 255, 3, 2, 1, 255]),
                ..Frame::default()
            };
            SendMessageW(window, WM_SESSION_EVENT, None, None);
            (*pointer).draw();
            assert!((*pointer).capture_screenshot().is_none(), "session has no permission snapshot");

            let gate = SessionPermissionGate::new(
                SessionPermissionBinding { session_id: stream.session_id, actor_id: "viewer".into(), target_id: "host".into() },
                SessionPermission::VIEW,
                None,
            );
            for permission in [SessionPermission::VIEW, SessionPermission::VIEW | SessionPermission::INPUT, SessionPermission::SCREENSHOT] {
                grant(&mailbox, &gate, permission);
                SendMessageW(window, WM_SESSION_EVENT, None, None);
                assert!((*pointer).capture_screenshot().is_none());
            }
            grant(&mailbox, &gate, REQUIRED);
            SendMessageW(window, WM_SESSION_EVENT, None, None);

            for (state, reason) in [
                (None, "display has no presentation declaration"),
                (Some(VideoStreamState { canvas_binding: None, ..declared }), "declaration has no media binding"),
                (Some(VideoStreamState { canvas_generation: None, ..declared }), "declaration has no canvas generation"),
                (Some(VideoStreamState { width: 4, ..declared }), "declared and decoded sizes differ"),
            ] {
                declare_display(&mailbox, &displays, None, 0, state);
                SendMessageW(window, WM_SESSION_EVENT, None, None);
                assert!((*pointer).capture_screenshot().is_none(), "{reason}");
            }
            declare_stream(&mailbox, declared);
            declare_display(&mailbox, &displays, None, 0, Some(declared));
            SendMessageW(window, WM_SESSION_EVENT, None, None);
            for (geometry, reason) in [
                (None, "decoded frame has no display geometry"),
                (DisplayGeometry::selected(&displays, Some(2), 0), "decoded frame is from another display with the same dimensions"),
            ] {
                {
                    let mut frame = mailbox.frame.lock().unwrap();
                    frame.display = geometry;
                    frame.serial += 1;
                }
                (*pointer).draw();
                assert!((*pointer).capture_screenshot().is_none(), "{reason}");
            }
            {
                let mut frame = mailbox.frame.lock().unwrap();
                frame.display = selected;
                frame.serial += 1;
            }
            assert!((*pointer).capture_screenshot().is_none(), "updated display frame has not been drawn");
            (*pointer).draw();
            let capture = (*pointer).capture_screenshot().expect("ordinary view-only session grants screenshot independently");
            assert!(!(*pointer).can_control);

            let dir = std::env::temp_dir().join(format!("QuietDesk-screenshot-check-{}", Uuid::new_v4()));
            std::fs::create_dir(&dir).unwrap();
            let output = dir.join("标记.png");
            let png = encode_png(capture.width, capture.height, &capture.pixels).unwrap();
            (*pointer).finish_screenshot(&capture, &output, &png).unwrap().unwrap();
            let mut image = png::Decoder::new(Cursor::new(std::fs::read(&output).unwrap())).read_info().unwrap();
            let mut pixels = vec![0; image.output_buffer_size().unwrap()];
            image.next_frame(&mut pixels).unwrap();
            assert_eq!(pixels, [250, 0, 0, 7, 8, 9, 4, 5, 6, 1, 2, 3]);
            let directory_destination = dir.join("directory.png");
            std::fs::create_dir(&directory_destination).unwrap();
            assert!((*pointer).finish_screenshot(&capture, &directory_destination, &png).unwrap().is_err());
            assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 2);
            assert_eq!(std::fs::read(&output).unwrap(), png);

            declare_stream(&mailbox, VideoStreamState { canvas_generation: None, canvas_binding: None, ..declared });
            SendMessageW(window, WM_SESSION_EVENT, None, None);
            assert!((*pointer).capture_screenshot().is_some(), "an unbound in-place quality reply preserves the authoritative display binding");

            grant(&mailbox, &gate, SessionPermission::VIEW);
            assert!((*pointer).finish_screenshot(&capture, &output, &png).is_none(), "revocation pending in window queue");
            grant(&mailbox, &gate, REQUIRED);
            SendMessageW(window, WM_SESSION_EVENT, None, None);
            assert!((*pointer).finish_screenshot(&capture, &output, &png).is_none(), "new snapshot does not authorize an old capture");
            let capture = (*pointer).capture_screenshot().unwrap();

            let next = MediaStreamId { codec_epoch: 2, ..stream };
            let next_declaration = stream_state(next, 2);
            assert_eq!((*pointer).presented_stream, Some(stream));
            declare_stream(&mailbox, next_declaration);
            assert_eq!((*pointer).presented_stream, Some(stream), "window thread has not consumed the new declaration");
            assert!((*pointer).capture_screenshot().is_none(), "same-sized old stream is still presented after the new host binding arrived");
            let stale_destination = dir.join("stale.png");
            assert!((*pointer).finish_screenshot(&capture, &stale_destination, &png).is_none(), "an open picker holds the old stream capture");
            assert!(!stale_destination.exists());
            declare_display(&mailbox, &displays, None, 1, Some(next_declaration));
            SendMessageW(window, WM_SESSION_EVENT, None, None);
            mailbox.media_receiving(Some(next));
            assert!((*pointer).capture_screenshot().is_none(), "same-sized retired stream");
            {
                let mut frame = mailbox.frame.lock().unwrap();
                frame.stream = Some(next);
                frame.display = DisplayGeometry::selected(&displays, Some(1), 1);
                frame.serial += 1;
            }
            assert!((*pointer).capture_screenshot().is_none(), "newly bound media has not reached the display");
            (*pointer).draw();
            let capture = (*pointer).capture_screenshot().expect("new host binding and matching presented frame restore capture");
            declare_display(&mailbox, &displays, Some(2), 1, Some(next_declaration));
            assert!((*pointer).finish_screenshot(&capture, &output, &png).is_none(), "a display transition is pending");
            declare_display(&mailbox, &displays, None, 1, Some(next_declaration));
            SendMessageW(window, WM_SESSION_EVENT, None, None);
            let capture = (*pointer).capture_screenshot().unwrap();
            // Open the real menu command and cancel its system dialog without touching the clipboard.
            let timer = SetTimer(None, 0, 100, Some(cancel_picker));
            assert_ne!(timer, 0);
            SendMessageW(window, WM_COMMAND, Some(WPARAM(MENU_SCREENSHOT)), None);
            let _ = KillTimer(None, timer);
            assert!(CANCELLED_PICKER.load(Ordering::Relaxed), "native save dialog was visible and closed");
            assert!(!(*pointer).screenshot_pending);
            assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 2);

            let _ = ShowWindow(window, SW_HIDE);
            assert!((*pointer).finish_screenshot(&capture, &output, &png).is_none(), "window is hidden");
            let _ = ShowWindow(window, SW_SHOW);
            SetForegroundWindow(window).ok().unwrap();
            mailbox.retry(RetryStatus::Connecting { attempt: 1 });
            assert!((*pointer).finish_screenshot(&capture, &output, &png).is_none(), "reconnect invalidates the previous session generation");
            mailbox.event(ViewerEvent::Tool(SessionToolEvent::Closed));
            assert!((*pointer).capture_screenshot().is_none());
            std::fs::remove_dir_all(dir).unwrap();
            DestroyWindow(window).unwrap();
            OleUninitialize();
        }
    }
}
