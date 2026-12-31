//! The viewer's window: draws the host's picture and sends this PC's keyboard and mouse to it.

use super::account_routes::ViewerToolsRoute;
use super::app::{DisplayGeometry, Frame, ViewerLaunch, ViewerSink, ViewerTarget};
use super::canvas_style::{ButtonKind, FontRole, Surface, TextTone};
use super::clipboard;
use super::diagnostic_export::{DrawStats, UploadTiming};
use super::localization::Message as L;
use super::relative_mouse::RelativeMouse;
use super::settings::{PROFESSIONAL_QUALITY, SESSION_QUALITY_PRESETS, Settings, VIEWER_QUALITIES};
use super::util::{display_label, wide};
use super::viewer_cursor::ViewerCursor;
use super::viewer_gestures::{TouchGestures, Touchpad};
use chrome::*;
use quietdesk_core::audio::AudioLayout;
use quietdesk_core::clipboard::pdf_print::Event as PrintEvent;
use quietdesk_core::collaboration::{Point as Mark, Surface as RemoteSurface, SurfaceAction, SurfaceUpdate};
use quietdesk_core::cursor::CursorPresentationState;
use quietdesk_core::display::{DisplayWindow, RemoteDisplayInfo};
use quietdesk_core::gamepad::{POLL as GAMEPAD_POLL, Update as GamepadUpdate, ViewerDevices, WireUpdate};
use quietdesk_core::input::{CapsLockPress, DoubleClick, PcKeyEvent, ViewerInputTranslator};
use quietdesk_core::media::MediaStreamId;
use quietdesk_core::messages::{DeviceIdentity, InputKind, RemoteDesktopAction, RemoteInput, StreamSettings, VideoCodec};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::reliability::{RetryStatus, ViewerControl};
use quietdesk_core::session_permissions::SessionPermission;
use quietdesk_core::viewer::{VideoScenario, ViewerCommand, ViewerEnd, ViewerEvent};
use std::cell::Cell;
use std::collections::{BTreeSet, VecDeque};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc::{UnboundedSender, unbounded_channel};
use tokio::sync::watch;
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Direct2D::Common::*;
use windows::Win32::Graphics::Direct2D::*;
use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM;
use windows::Win32::Graphics::Gdi::{GetUpdateRect, HDC, InvalidateRect, ScreenToClient, ValidateRect};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::SystemInformation::GetTickCount64;
use windows::Win32::UI::Controls::{DRAWITEMSTRUCT, WM_MOUSELEAVE};
use windows::Win32::UI::HiDpi::GetDpiForWindow;
use windows::Win32::UI::Input::HRAWINPUT;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    EnableWindow, GetAsyncKeyState, GetCapture, GetDoubleClickTime, GetFocus, GetKeyState, MAPVK_VSC_TO_VK_EX, MapVirtualKeyW, ReleaseCapture, SetCapture,
    SetFocus, TME_LEAVE, TRACKMOUSEEVENT, TrackMouseEvent, VIRTUAL_KEY, VK_CONTROL, VK_ESCAPE, VK_F8, VK_F10, VK_LCONTROL, VK_LMENU, VK_LSHIFT, VK_LWIN,
    VK_MENU, VK_RCONTROL, VK_RETURN, VK_RMENU, VK_RSHIFT, VK_RWIN, VK_SHIFT, VK_TAB,
};
use windows::Win32::UI::Input::Pointer::*;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{PCWSTR, w};

mod applications;
mod chrome;
mod protection;
mod relays;
#[cfg(test)]
pub(super) use chrome::show_input_notice_preview;
mod reconnect;
use reconnect::RetryPanel;
mod display_overview;
mod drawer;
mod gamepad;
mod ink;
mod screenshot;
mod tools;
#[cfg(test)]
mod transition_tests;
mod unattended_pin;

const CANVAS_CLASS: PCWSTR = w!("QuietDeskCanvas");
const WM_SESSION_EVENT: u32 = WM_APP + 1;
const WM_SESSION_ENDED: u32 = WM_APP + 3;
/// The owner can now consume saved-record updates in session order.
pub const WM_CANVAS_RECORDS: u32 = WM_APP + 20;
pub const WM_CANVAS_CLOSED: u32 = WM_APP + 21;
pub const WM_CANVAS_OPEN_DISPLAY: u32 = WM_APP + 29;
pub const WM_CAPS_PREFERENCE: u32 = WM_APP + 22;
pub const WM_HUD_PREFERENCE: u32 = WM_APP + 23;
pub const WM_ID_SECRET_REQUIRED: u32 = WM_APP + 24;
const WM_ID_SECRET_PROMPT: u32 = WM_APP + 34;
const WM_UNATTENDED_PIN: u32 = WM_APP + 35;
const MOVE_TIMER: usize = 1;
const RETRY_TIMER: usize = 2;
const IDLE_TIMER: usize = 3;
const TOUCHPAD_TIMER: usize = 4;
const CONTACT_TIMER: usize = 5;
const GAMEPAD_TIMER: usize = 6;
const METRICS_TIMER: usize = 7;
const MAILBOX_TIMER: usize = 8;
const IDLE_TIMEOUT: Duration = Duration::from_secs(600);
const MOVE_INTERVAL: Duration = Duration::from_millis(8);

/// What the session threads leave for the window thread.
enum Notice {
    RecoverDecoder(quietdesk_core::media::DecodeReceipt),
    Application(Box<applications::Event>),
    Session(ViewerEvent),
    QualitySelection(Option<VideoScenario>, bool),
    AudioLayout(AudioLayout),
    Print(PrintEvent),
    Effects(quietdesk_core::messages::SessionEffectsResult),
    RelayPicker(quietdesk_core::relay_choice::Picker),
    Link(Box<quietdesk_desktop_native::session::Link>),
    DirectMedia(bool),
    LinkMetrics(Instant, quietdesk_core::viewer::LinkMetrics),
    Usage(Option<quietdesk_core::account_relay::RelayUsage>, bool),
    AccountTools(Option<ViewerToolsRoute>),
    Retry { status: RetryStatus, serial: u64, generation: u64 },
}

struct Mailbox {
    diagnostic: Arc<super::diagnostic_export::Recording>,
    local_identity: Option<DeviceIdentity>,
    window: isize,
    owner: isize,
    events: crate::native_inbox::Inbox<Notice>,
    missed_end: AtomicBool,
    picture_retired: AtomicBool,
    pin_prompt: Mutex<Option<(bool, tokio::sync::oneshot::Sender<String>)>>,
    screenshot: Mutex<screenshot::Session>,
    records: Arc<Mutex<RecordUpdates>>,
    frame: Arc<Mutex<Frame>>,
    generation: AtomicU64,
    ended: Mutex<Option<ViewerEnd>>,
    clipboard_enabled: AtomicBool,
    quality: Option<Mutex<QualityPreference>>,
}

struct QualityPreference {
    saved: Option<(uuid::Uuid, VideoScenario)>,
    peer: Option<uuid::Uuid>,
    selection: Option<(StreamSettings, Option<VideoScenario>)>,
}

impl QualityPreference {
    fn start(&mut self, peer: Option<uuid::Uuid>, settings: StreamSettings) -> (StreamSettings, Option<VideoScenario>) {
        if self.peer != peer {
            self.peer = peer;
            self.selection = None;
        }
        *self.selection.get_or_insert_with(|| {
            let scenario = self.saved.filter(|(id, _)| Some(*id) == peer).map(|(_, scenario)| scenario);
            (settings, scenario)
        })
    }
}

#[derive(Default)]
struct RecordUpdates {
    account: Option<ConnectedAccount>,
    pending: VecDeque<RecordUpdate>,
}

impl Mailbox {
    fn post(&self, message: u32) -> bool {
        unsafe { PostMessageW(Some(HWND(self.window as _)), message, WPARAM(0), LPARAM(0)).is_ok() }
    }

    fn enqueue(&self, notice: Notice) {
        let retry = matches!(notice, Notice::Retry { .. });
        self.events.send(
            notice,
            |previous, next| {
                matches!(
                    (previous, next),
                    (Notice::LinkMetrics(..), Notice::LinkMetrics(..))
                        | (Notice::DirectMedia(_), Notice::DirectMedia(_))
                        | (Notice::Session(ViewerEvent::Cursor(_)), Notice::Session(ViewerEvent::Cursor(_)))
                        | (Notice::Session(ViewerEvent::RoundTrip(_)), Notice::Session(ViewerEvent::RoundTrip(_)))
                )
            },
            retry,
            || self.post(WM_SESSION_EVENT),
        );
    }

    fn records_ready(&self) {
        let _ = unsafe { PostMessageW(Some(HWND(self.owner as _)), WM_CANVAS_RECORDS, WPARAM(self.window as usize), LPARAM(0)) };
    }

    fn video_scenario(&self) -> Option<VideoScenario> {
        self.quality.as_ref().and_then(|quality| quality.lock().unwrap().selection.and_then(|(_, scenario)| scenario))
    }
}

impl ViewerSink for Mailbox {
    fn accepts_gpu_frames(&self) -> bool {
        true
    }

    fn recover_decoder(&self, receipt: quietdesk_core::media::DecodeReceipt) {
        self.enqueue(Notice::RecoverDecoder(receipt));
    }

    fn session_tools(&self) -> bool {
        true
    }
    fn display_refresh_hz(&self) -> Option<i64> {
        super::displays::refresh_rate(HWND(self.window as _))
    }

    fn plays_audio(&self) -> bool {
        true
    }

    fn clipboard_preference(&self) -> Option<bool> {
        Some(self.clipboard_enabled.load(Ordering::Relaxed))
    }
    fn local_identity(&self) -> Option<&DeviceIdentity> {
        self.local_identity.as_ref()
    }

    fn diagnostic_control_route(&self, route: super::app::DiagnosticControlRoute) {
        self.diagnostic.control_route(route);
    }

    fn diagnostic_route_selection(&self, reason: Option<super::route_history::Reason>) {
        self.diagnostic.route_selection(reason);
    }

    fn confirms_quality(&self) -> bool {
        self.quality.is_some()
    }

    fn confirmed_quality_for_host(
        &self,
        device_id: Option<uuid::Uuid>,
        settings: StreamSettings,
        scenario: Option<VideoScenario>,
    ) -> (StreamSettings, Option<VideoScenario>) {
        let Some(quality) = &self.quality else { return (settings, scenario) };
        let peer = device_id.or_else(|| self.records.lock().unwrap().account.as_ref().map(|account| account.device.uuid));
        quality.lock().unwrap().start(peer, settings)
    }

    fn quality_selection(&self, settings: StreamSettings, scenario: Option<VideoScenario>, applied: bool) {
        if let Some(quality) = self.quality.as_ref().filter(|_| applied) {
            let peer = {
                let mut quality = quality.lock().unwrap();
                quality.selection = Some((settings, scenario));
                quality.peer
            };
            if let Some(peer) = peer {
                self.records.lock().unwrap().pending.push_back(RecordUpdate::Quality { peer, scenario });
                self.records_ready();
            }
        }
        self.enqueue(Notice::QualitySelection(scenario, applied));
    }

    fn system_audio_layout(&self, layout: AudioLayout) {
        self.enqueue(Notice::AudioLayout(layout));
    }

    fn event(&self, event: ViewerEvent) {
        if let ViewerEvent::Connected { device_id, name, .. } = &event {
            let mut records = self.records.lock().unwrap();
            let account = records.account.take();
            records.pending.push_back(RecordUpdate::Connected(ConnectedHost { account, name: name.clone(), id: *device_id }));
            drop(records);
            self.records_ready();
        }
        self.screenshot.lock().unwrap().observe(&event);
        self.enqueue(Notice::Session(event));
    }

    fn applications_negotiated(&self, caps: &quietdesk_core::capabilities::SessionCapabilities) {
        self.enqueue(Notice::Application(Box::new(applications::Event::Negotiated(caps.clone()))));
    }

    fn remote_application(&self, reply: &quietdesk_core::remote_application::ApplicationResponse, waiting: bool) {
        if !matches!(reply, quietdesk_core::remote_application::ApplicationResponse::Thumbnail { .. }) {
            self.enqueue(Notice::Application(Box::new(applications::Event::Reply(reply.clone(), waiting))));
        }
    }

    fn remote_application_ready(&self) {
        self.enqueue(Notice::Application(Box::new(applications::Event::Ready)));
    }

    fn effect_reply(&self, reply: quietdesk_core::messages::SessionEffectsResult) {
        self.enqueue(Notice::Effects(reply));
    }
    fn pdf_print_event(&self, event: PrintEvent) {
        self.enqueue(Notice::Print(event));
    }

    fn link_begin(&self, link: quietdesk_desktop_native::session::Link) {
        self.enqueue(Notice::Link(Box::new(link)));
    }
    fn relay_picker(&self, picker: quietdesk_core::relay_choice::Picker) {
        self.enqueue(Notice::RelayPicker(picker));
    }
    fn link_path(&self, direct: bool) {
        self.enqueue(Notice::DirectMedia(direct));
    }
    fn link_metrics(&self, metrics: quietdesk_core::viewer::LinkMetrics) {
        self.enqueue(Notice::LinkMetrics(Instant::now(), metrics));
    }
    fn link_usage(&self, usage: Option<quietdesk_core::account_relay::RelayUsage>, warning: bool) {
        self.enqueue(Notice::Usage(usage, warning));
    }

    fn account_identity(&self, device: quietdesk_core::account::AccountDevice, trust: Option<quietdesk_core::account::AccountCredential>) {
        self.records.lock().unwrap().account = Some(ConnectedAccount { device, trust });
    }

    fn account_tools(&self, route: Option<ViewerToolsRoute>) {
        self.enqueue(Notice::AccountTools(route));
    }

    fn unattended_pin(&self, incorrect: bool, reply: tokio::sync::oneshot::Sender<String>) {
        *self.pin_prompt.lock().unwrap() = Some((incorrect, reply));
        if !self.post(WM_UNATTENDED_PIN) {
            // Closing the reply cancels the request instead of leaving the
            // connection stuck indefinitely with no prompt to respond to.
            self.pin_prompt.lock().unwrap().take();
        }
    }

    fn id_secret_required(&self) {
        self.post(WM_ID_SECRET_PROMPT);
    }

    fn host_ended(&self) {
        self.picture_retired.store(true, Ordering::Release);
        self.generation.fetch_add(1, Ordering::AcqRel);
        self.screenshot.lock().unwrap().reset();
        request_paint(HWND(self.window as _));
    }

    fn retry(&self, status: RetryStatus) {
        {
            let mut records = self.records.lock().unwrap();
            records.account = None;
        }
        // Invalidate input even if the window thread has not yet processed its disconnect.
        let generation = {
            let mut screenshot = self.screenshot.lock().unwrap();
            screenshot.reset();
            self.generation.fetch_add(1, Ordering::AcqRel) + 1
        };
        let serial = self.frame.lock().unwrap().serial;
        self.enqueue(Notice::Retry { status, serial, generation });
    }

    fn media_receiving(&self, stream: Option<MediaStreamId>) {
        self.screenshot.lock().unwrap().media_receiving(stream);
    }

    fn frame_ready(&self, _stream: Option<quietdesk_core::media::MediaStreamId>) {
        request_paint(HWND(self.window as _));
    }
}

fn request_paint(window: HWND) {
    if !window.is_invalid() {
        let _ = unsafe { InvalidateRect(Some(window), None, false) };
    }
}

fn paint_check_due(last_check: &mut Instant, now: Instant) -> bool {
    if now.duration_since(*last_check) < Duration::from_millis(32) {
        return false;
    }
    *last_check = now;
    true
}

fn cursor_needs_paint(local_pointer: bool, shown: Option<&CursorPresentationState>, next: &CursorPresentationState) -> bool {
    let Some(shown) = shown.filter(|state| local_pointer && state.enabled && next.enabled) else { return true };
    shown.cursor_id != next.cursor_id
        || shown.epoch != next.epoch
        || shown.committed_stream() != next.committed_stream()
        || match (&shown.image, &next.image) {
            (Some(before), Some(after)) => !Arc::ptr_eq(before, after),
            (None, None) => false,
            _ => true,
        }
}

#[derive(Clone, Copy)]
enum PendingMove {
    Absolute(f64, f64),
    Relative(f64, f64),
}

impl PendingMove {
    fn relative(dx: f64, dy: f64) -> Self {
        let limit = RemoteInput::MAXIMUM_POINTER_DELTA;
        Self::Relative(dx.clamp(-limit, limit), dy.clamp(-limit, limit))
    }

    fn accumulating(self, earlier: Option<Self>) -> Self {
        match (self, earlier) {
            (Self::Relative(x, y), Some(Self::Relative(px, py))) => Self::relative(px + x, py + y),
            (latest, _) => latest,
        }
    }
}

pub(super) struct ConnectedAccount {
    pub device: quietdesk_core::account::AccountDevice,
    pub trust: Option<quietdesk_core::account::AccountCredential>,
}

pub(super) struct ConnectedHost {
    pub account: Option<ConnectedAccount>,
    pub name: String,
    pub id: Option<uuid::Uuid>,
}

pub(super) struct ViewerWindow {
    pub mode: quietdesk_desktop_native::applications::Mode,
    pub assist_stop: Option<UnboundedSender<ViewerControl>>,
    pub workspace_id: String,
    pub window: HWND,
    records: Arc<Mutex<RecordUpdates>>,
}

impl ViewerWindow {
    pub(super) fn take_record_updates(&self) -> VecDeque<RecordUpdate> {
        std::mem::take(&mut self.records.lock().unwrap().pending)
    }

    pub(super) fn assistance_receipt(&self, receipt: &quietdesk_desktop_native::assistance::Receipt) {
        unsafe {
            if !IsWindow(Some(self.window)).as_bool() {
                return;
            }
            let Some(canvas) = (GetWindowLongPtrW(self.window, GWLP_USERDATA) as *mut Canvas).as_mut() else { return };
            if !canvas.current_generation() || canvas.closing {
                return;
            }
            canvas.chrome.link.assistance_receipt(receipt);
            canvas.chrome.refresh_link();
        }
    }

    pub(super) fn apply_preferences(&self, settings: &Settings) {
        unsafe {
            if !IsWindow(Some(self.window)).as_bool() {
                return;
            }
            let Some(canvas) = (GetWindowLongPtrW(self.window, GWLP_USERDATA) as *mut Canvas).as_mut() else { return };
            canvas.shortcuts = settings.shortcuts.clone();
            canvas.forward_system_shortcuts = settings.forward_system_shortcuts;
            canvas.chrome.set_fullscreen_shortcut(&settings.shortcuts.toggle_fullscreen.accelerator_text());
            canvas.chrome.set_hud_visible(settings.show_network_hud);
            canvas.mailbox.clipboard_enabled.store(settings.clipboard, Ordering::Relaxed);
            canvas.update_clipboard_preference();
            if canvas.caps_forwarding != settings.caps_forwarding {
                canvas.release();
                canvas.caps_forwarding = settings.caps_forwarding;
                canvas.capture_keyboard();
            }
            canvas.update_input_menu();
            canvas.draw();
        }
    }
}

pub(super) enum RecordUpdate {
    Mapping(Box<ViewerToolsRoute>),
    Files,
    Connected(ConnectedHost),
    Quality { peer: uuid::Uuid, scenario: Option<VideoScenario> },
}

/// What the status bar reports once a second while connected: frames put on screen and time since the session connected.
#[derive(Default)]
struct SessionMetrics {
    connected_since: Option<Instant>,
    presented: u64,
    counted_serial: Option<u64>,
    sampled: Option<(Instant, u64)>,
}

impl SessionMetrics {
    fn connected(&mut self, now: Instant) {
        *self = Self { connected_since: Some(now), presented: 0, counted_serial: self.counted_serial, sampled: Some((now, 0)) };
    }

    fn count_frame(&mut self, serial: u64) -> bool {
        if self.counted_serial == Some(serial) {
            return false;
        }
        self.counted_serial = Some(serial);
        self.presented += 1;
        true
    }

    /// The frame rate since the previous sample and the time connected, or nothing when the session is not connected.
    fn sample(&mut self, now: Instant) -> Option<(u32, Duration)> {
        let since = self.connected_since?;
        let (previous, frames) = self.sampled.replace((now, self.presented))?;
        let seconds = now.duration_since(previous).as_secs_f64();
        let rate = if seconds > 0.0 { ((self.presented - frames) as f64 / seconds).round() as u32 } else { 0 };
        Some((rate, now.duration_since(since)))
    }
}

type DisplayGroup = Rc<std::cell::RefCell<std::collections::BTreeMap<isize, (Option<u32>, Option<u32>)>>>;

struct Canvas {
    apps: applications::Picker,
    launch: Arc<ViewerTarget>,
    launch_key: Option<PairingKey>,
    reporting: Option<(super::account::AccountSlot, quietdesk_core::connection_report::Entry)>,
    display_window: Option<DisplayWindow>,
    display_group: DisplayGroup,
    display_windows: bool,
    display_host: Option<uuid::Uuid>,
    needs_display_binding: bool,
    diagnostic: Arc<super::diagnostic_export::Recording>,
    window: HWND,
    owner: HWND,
    runtime: tokio::runtime::Handle,
    commands: UnboundedSender<ViewerControl>,
    mailbox: Arc<Mailbox>,
    generation: u64,
    target: Option<(ID2D1HwndRenderTarget, ID2D1SolidColorBrush)>,
    gpu_target: Option<super::gpu_viewer::Presentation>,
    surface: Option<Arc<super::gpu_viewer::Surface>>,
    bitmap: Option<(ID2D1Bitmap, usize, usize)>,
    uploaded_serial: Option<u64>,
    uploaded_timing: Option<UploadTiming>,
    presented_serial: Option<u64>,
    presented_at: Option<Instant>,
    screenshot_pending: bool,
    draw_stats: DrawStats,
    last_paint_check: Instant,
    session_metrics: SessionMetrics,
    uploaded_codec: Option<quietdesk_core::messages::VideoCodec>,
    uploaded_display: Option<DisplayGeometry>,
    presented_display: Option<DisplayGeometry>,
    displays: DisplayMenu,
    drawn_stream: Option<MediaStreamId>,
    presented_stream: Option<MediaStreamId>,
    annotation_canvas: Option<(u32, MediaStreamId)>,
    bound_canvas_size: Option<(usize, usize)>,
    annotations: ink::Layers,
    marking: bool,
    marker_down: bool,
    voice_out: bool,
    voice_held: bool,
    voice_in: bool,
    annotation_sequence: u64,
    annotation_time: Option<Instant>,
    contact_paced: [Option<Instant>; 2],
    pen: Vec<(u32, Mark)>,
    touches: Vec<(u32, Mark)>,
    latest_cursor: Arc<CursorPresentationState>,
    shown_cursor: Option<Arc<CursorPresentationState>>,
    cursor: ViewerCursor,
    local_pointer: bool,
    factory: ID2D1Factory,
    chrome: Chrome,
    translator: ViewerInputTranslator,
    started: Instant,
    name: String,
    connected: bool,
    tools: Option<ViewerToolsRoute>,
    can_control: bool,
    pub(super) view_only: bool,
    handoff_available: bool,
    handoff_requested: bool,
    handoff_withdrawn: bool,
    gamepad_access: Option<u64>,
    gamepad_enabled: bool,
    gamepads: ViewerDevices<windows::Gaming::Input::Gamepad>,
    gamepad_runtime: Option<gamepad::Runtime>,
    extension_tools: super::session_tools::ToolView,
    pdf_print: Option<PrintEvent>,
    session_tools: tools::Tools,
    professional_quality: bool,
    supports_quality: bool,
    quality_pending: bool,
    confirmed_quality: Option<StreamSettings>,
    /// The quality picked from the menu until the host answers it.
    chosen_quality: Option<StreamSettings>,
    quality_limited: Option<String>,
    audio_layout: AudioLayout,
    supports_pause: bool,
    supports_clipboard: bool,
    supports_audio: bool,
    audio_wanted: bool,
    audio_playing: bool,
    audio_pending: bool,
    last_clipboard_preference: Option<(bool, bool)>,
    retry: Option<RetryStatus>,
    retry_panel: RetryPanel,
    fresh_after: Option<u64>,
    held: BTreeSet<(u32, bool)>,
    withheld_keys: BTreeSet<u16>,
    caps_lock: bool,
    caps_press: CapsLockPress,
    caps_forwarding: bool,
    forward_system_shortcuts: bool,
    shortcuts: crate::shortcuts::ShortcutSettings,
    supports_input_actions: bool,
    hook: Option<HHOOK>,
    relative_supported: bool,
    relative_enabled: bool,
    relative_mouse: Option<RelativeMouse>,
    supports_gestures: bool,
    touchpad: Option<Touchpad>,
    touch_gestures: TouchGestures,
    pending_move: Option<PendingMove>,
    last_move: Instant,
    full_screen: Option<(WINDOW_STYLE, WINDOWPLACEMENT)>,
    paused: bool,
    pending_pause: Option<bool>,
    attention: Attention,
    /// The user asked for the session to end, so its ending needs no explanation.
    closing: bool,
}

thread_local! {
    /// The canvas whose window has the keyboard, for the keyboard hook of this thread.
    static FOCUSED: Cell<*mut Canvas> = const { Cell::new(std::ptr::null_mut()) };
}

/// Opens a viewer window and starts its session on `runtime`.
pub(super) fn open(
    runtime: &tokio::runtime::Handle,
    owner: HWND,
    launch: ViewerLaunch,
    settings: &Settings,
    local_identity: Option<DeviceIdentity>,
    auto_reconnect: watch::Receiver<bool>,
) -> windows::core::Result<ViewerWindow> {
    open_window(runtime, owner, launch, settings, local_identity, auto_reconnect, DisplayGroup::default())
}

// The workspace has already checked that the source belongs to its viewer window list.
pub(super) unsafe fn open_display_window(
    source: HWND,
    id: u32,
    settings: &Settings,
    auto_reconnect: watch::Receiver<bool>,
) -> windows::core::Result<Option<ViewerWindow>> {
    let Some(source) = (unsafe { (GetWindowLongPtrW(source, GWLP_USERDATA) as *const Canvas).as_ref() }) else { return Ok(None) };
    if !source.connected
        || source.launch.temporary()
        || source.launch.application_only()
        || source.closing
        || !source.display_windows
        || source.displays.pending
        || !source.current_generation()
        || !source.displays.ids.contains(&id)
        || !source.can_open_display(id)
    {
        return Ok(None);
    }
    let display = DisplayWindow { id, host: source.display_host };
    let (runtime, owner, target, key, identity, group) = (
        source.runtime.clone(),
        source.owner,
        source.launch.for_display_window(),
        source.launch_key.clone(),
        source.mailbox.local_identity.clone(),
        source.display_group.clone(),
    );
    let launch = ViewerLaunch {
        target: Arc::new(target),
        key,
        display_window: Some(display),
        saved_scenario: None,
        view_only: source.view_only,
        reporting: source.reporting.clone(),
    };
    open_window(&runtime, owner, launch, settings, identity, auto_reconnect, group).map(Some)
}

fn open_window(
    runtime: &tokio::runtime::Handle,
    owner: HWND,
    launch: ViewerLaunch,
    settings: &Settings,
    local_identity: Option<DeviceIdentity>,
    mut auto_reconnect: watch::Receiver<bool>,
    display_group: DisplayGroup,
) -> windows::core::Result<ViewerWindow> {
    let ViewerLaunch { ref target, ref key, display_window, saved_scenario, view_only, ref reporting } = launch;
    let temporary = target.temporary();
    let mode = quietdesk_desktop_native::applications::Mode { view_only, application_only: target.application_only() };
    let professional_quality = display_window.is_none() && !temporary;
    unsafe {
        let instance: HINSTANCE = GetModuleHandleW(None)?.into();
        let definition = WNDCLASSEXW {
            cbSize: size_of::<WNDCLASSEXW>() as u32,
            lpfnWndProc: Some(window_procedure),
            hInstance: instance,
            hIcon: LoadIconW(Some(instance), PCWSTR(1 as _)).unwrap_or_default(),
            hCursor: LoadCursorW(None, IDC_ARROW)?,
            lpszClassName: CANVAS_CLASS,
            ..Default::default()
        };
        // Registering twice fails harmlessly for the second window.
        RegisterClassExW(&definition);
        let factory = D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, None)?;
        let displays = DisplayMenu::new()?;
        let address = target.address_label();
        let title = wide(&format!("QuietDesk · {address}"));
        let window = CreateWindowExW(
            WINDOW_EX_STYLE(0),
            CANVAS_CLASS,
            PCWSTR(title.as_ptr()),
            WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            1280,
            800,
            None,
            None,
            Some(instance),
            None,
        )?;
        let controls = Chrome::new(window, instance, GetDpiForWindow(window).max(96), professional_quality).and_then(|chrome| {
            let retry = RetryPanel::new(window, instance, &chrome)?;
            Ok((chrome, retry, applications::Picker::new(window, instance)?))
        });
        let (mut chrome, retry_panel, apps) = match controls {
            Ok(controls) => controls,
            Err(error) => {
                let _ = DestroyWindow(window);
                return Err(error);
            }
        };
        chrome.set_hud_visible(settings.show_network_hud);
        chrome.set_fullscreen_shortcut(&settings.shortcuts.toggle_fullscreen.accelerator_text());
        let (commands, queue) = unbounded_channel();
        let frame = Arc::new(Mutex::new(Frame::default()));
        let diagnostic = Arc::new(super::diagnostic_export::Recording::begin());
        let records = Arc::new(Mutex::new(RecordUpdates::default()));
        let mailbox = Arc::new(Mailbox {
            diagnostic: diagnostic.clone(),
            local_identity,
            window: window.0 as isize,
            owner: owner.0 as isize,
            pin_prompt: Mutex::new(None),
            events: Default::default(),
            missed_end: AtomicBool::new(false),
            picture_retired: AtomicBool::new(false),
            screenshot: Mutex::default(),
            records: records.clone(),
            frame: frame.clone(),
            generation: AtomicU64::new(0),
            ended: Mutex::new(None),
            clipboard_enabled: AtomicBool::new(settings.clipboard),
            quality: professional_quality.then(|| Mutex::new(QualityPreference { saved: saved_scenario, peer: None, selection: None })),
        });
        let double_click = DoubleClick { interval: Duration::from_millis(u64::from(GetDoubleClickTime())), distance: GetSystemMetrics(SM_CXDOUBLECLK) / 2 };
        let quality = settings.viewer_quality();
        let quality = if display_window.is_some() { quality.limited_to(&quietdesk_core::host::ADDITIONAL_DISPLAY_BUDGET) } else { quality };
        let preferences = commands.clone();
        let assist_stop = temporary.then(|| commands.clone());
        let enabled = *auto_reconnect.borrow_and_update() && !temporary;
        display_group.borrow_mut().insert(window.0 as isize, (display_window.map(|display| display.id), None));
        let canvas = Box::new(Canvas {
            apps,
            launch: target.clone(),
            launch_key: key.clone(),
            reporting: reporting.clone(),
            display_window,
            display_group,
            display_windows: false,
            display_host: None,
            needs_display_binding: display_window.is_some(),
            diagnostic,
            window,
            owner,
            runtime: runtime.clone(),
            commands,
            mailbox: mailbox.clone(),
            generation: 0,
            target: None,
            gpu_target: None,
            surface: None,
            bitmap: None,
            uploaded_serial: None,
            uploaded_timing: None,
            presented_serial: None,
            presented_at: None,
            screenshot_pending: false,
            draw_stats: DrawStats::default(),
            last_paint_check: Instant::now(),
            session_metrics: SessionMetrics::default(),
            uploaded_codec: None,
            uploaded_display: None,
            presented_display: None,
            displays,
            drawn_stream: None,
            presented_stream: None,
            annotation_canvas: None,
            bound_canvas_size: None,
            annotations: Default::default(),
            marking: false,
            marker_down: false,
            voice_out: false,
            voice_held: false,
            voice_in: false,
            annotation_sequence: 0,
            annotation_time: None,
            contact_paced: [None; 2],
            pen: Vec::new(),
            touches: Vec::new(),
            latest_cursor: Arc::default(),
            shown_cursor: None,
            cursor: ViewerCursor::default(),
            local_pointer: false,
            factory,
            chrome,
            translator: ViewerInputTranslator::new(settings.pc_modifiers, double_click),
            started: Instant::now(),
            name: address.clone(),
            connected: false,
            tools: None,
            can_control: false,
            view_only,
            handoff_available: false,
            handoff_requested: false,
            handoff_withdrawn: false,
            gamepad_access: None,
            gamepad_enabled: true,
            gamepads: ViewerDevices::default(),
            gamepad_runtime: None,
            extension_tools: Default::default(),
            pdf_print: None,
            session_tools: tools::Tools::default(),
            professional_quality,
            supports_quality: false,
            quality_pending: false,
            confirmed_quality: None,
            chosen_quality: None,
            quality_limited: None,
            audio_layout: AudioLayout::Stereo,
            supports_pause: false,
            supports_clipboard: false,
            supports_audio: false,
            audio_wanted: false,
            audio_playing: false,
            audio_pending: false,
            last_clipboard_preference: None,
            retry: None,
            retry_panel,
            fresh_after: Some(0),
            held: BTreeSet::new(),
            withheld_keys: BTreeSet::new(),
            caps_lock: false,
            caps_press: CapsLockPress::default(),
            caps_forwarding: settings.caps_forwarding,
            forward_system_shortcuts: settings.forward_system_shortcuts,
            shortcuts: settings.shortcuts.clone(),
            supports_input_actions: false,
            hook: None,
            pending_move: None,
            relative_supported: false,
            relative_enabled: false,
            relative_mouse: None,
            supports_gestures: false,
            touchpad: None,
            touch_gestures: TouchGestures::default(),
            last_move: Instant::now(),
            full_screen: None,
            paused: false,
            pending_pause: None,
            attention: Attention::default(),
            closing: false,
        });
        canvas.chrome.set_connected(false);
        canvas.update_input_menu();
        canvas.chrome.enable_button(TOOL_DISPLAY, false);
        // The provisional CreateWindow dimensions are physical pixels.
        // Size the client on the assigned monitor before placing its toolbar.
        let dpi = GetDpiForWindow(window).max(96);
        let min_width = (canvas.chrome.compact_width() * 96 + dpi as i32 - 1) / dpi as i32;
        super::window_geometry::fit_initial_window(window, dpi, (1280, 800), (min_width.max(600), 320));
        canvas.layout_chrome();
        SetWindowLongPtrW(window, GWLP_USERDATA, Box::into_raw(canvas) as isize);
        // A full Win32 message queue can reject even the final session post.
        // Check only for rejected posts, never replicate delivered messages.
        SetTimer(Some(window), MAILBOX_TIMER, 1000, None);
        let _ = ShowWindow(window, SW_SHOW);
        runtime.spawn(async move {
            let session = super::app::run_prepared_viewer(launch, quality, enabled, queue, frame, mailbox.clone());
            tokio::pin!(session);
            let end = loop {
                tokio::select! {
                    end = &mut session => break end,
                    changed = auto_reconnect.changed(),if !temporary => {
                        if changed.is_err() { break session.await; }
                        let _ = preferences.send(ViewerControl::AutoReconnect(*auto_reconnect.borrow_and_update()));
                    }
                }
            };
            mailbox.screenshot.lock().unwrap().reset();
            *mailbox.ended.lock().unwrap() = Some(end);
            if !mailbox.post(WM_SESSION_ENDED) {
                mailbox.missed_end.store(true, Ordering::Release);
            }
        });
        Ok(ViewerWindow { mode, assist_stop, workspace_id: uuid::Uuid::new_v4().to_string(), window, records })
    }
}

fn message_timestamp(tick: u32, now: u64) -> Duration {
    let age = (now as u32).wrapping_sub(tick);
    Duration::from_millis(now.saturating_sub(u64::from(age)))
}

fn point(lparam: LPARAM) -> (i32, i32) {
    ((lparam.0 & 0xFFFF) as i16 as i32, ((lparam.0 >> 16) & 0xFFFF) as i16 as i32)
}

fn local_key(held: &mut BTreeSet<u16>, key: u16, down: bool) -> bool {
    if down && held.iter().any(|&k| matches!(VIRTUAL_KEY(k), VK_LCONTROL | VK_RCONTROL | VK_LSHIFT | VK_RSHIFT | VK_LMENU | VK_RMENU | VK_LWIN | VK_RWIN)) {
        held.insert(key);
    }
    if down { held.contains(&key) } else { held.remove(&key) }
}

#[derive(Default)]
struct Attention {
    away_since: Option<Instant>,
    idle: bool,
}

impl Attention {
    fn update(&mut self, now: Instant, attended: bool, minimized: bool) {
        if attended && !minimized {
            self.away_since = None;
            self.idle = false;
        } else {
            let since = self.away_since.get_or_insert(now);
            self.idle |= minimized || now.duration_since(*since) >= IDLE_TIMEOUT;
        }
    }
}

struct DisplayMenu {
    popup: Rc<Popup>,
    ids: Vec<u32>,
    directory: Vec<RemoteDisplayInfo>,
    selected: Option<DisplayGeometry>,
    pending: bool,
}

impl DisplayMenu {
    fn shows(&self, display: Option<DisplayGeometry>) -> bool {
        // The first topology can arrive after an older host already sent its opening picture.
        !self.pending && (display == self.selected || (display.is_none() && self.selected.is_some_and(|selected| selected.revision == 0)))
    }

    unsafe fn new() -> windows::core::Result<Self> {
        let popup = Rc::new(unsafe { Popup::new()? });
        Ok(Self { popup, ids: Vec::new(), directory: Vec::new(), selected: None, pending: false })
    }

    unsafe fn update(
        &mut self,
        displays: &[RemoteDisplayInfo],
        selected: Option<DisplayGeometry>,
        pending: bool,
        opens_windows: bool,
        pinned: bool,
    ) -> windows::core::Result<()> {
        self.selected = selected;
        self.pending = pending;
        self.ids.clear();
        self.directory.clear();
        unsafe {
            let popup = Popup::new()?;
            let mut ids = Vec::with_capacity(displays.len());
            for display in displays {
                let mut flags = MF_STRING;
                if Some(display.id) == selected.map(|s| s.id) {
                    flags |= MF_CHECKED;
                }
                if pinned {
                    flags |= MF_GRAYED;
                }
                let label = wide(&display_label(display).replace('&', "&&"));
                AppendMenuW(popup.0, flags, MENU_DISPLAY + ids.len(), PCWSTR(label.as_ptr()))?;
                ids.push(display.id);
            }
            if displays.len() > 1 {
                AppendMenuW(popup.0, MF_SEPARATOR, 0, PCWSTR::null())?;
                AppendMenuW(popup.0, MF_STRING, MENU_DISPLAY_PREVIEWS, L::preview_displays.wide())?;
                AppendMenuW(popup.0, MF_STRING, MENU_DISPLAY_STITCHED, L::stitched_displays.wide())?;
            }
            if opens_windows && displays.len() > 1 {
                AppendMenuW(popup.0, MF_SEPARATOR, 0, PCWSTR::null())?;
                for (index, display) in displays.iter().enumerate().filter(|(_, display)| Some(display.id) != selected.map(|s| s.id)) {
                    let label = wide(&L::open_another(display_label(display).replace('&', "&&")));
                    AppendMenuW(popup.0, MF_STRING, MENU_DISPLAY_WINDOW + index, PCWSTR(label.as_ptr()))?;
                }
            }
            self.popup = Rc::new(popup);
            self.ids = ids;
            self.directory = displays.to_vec();
            Ok(())
        }
    }
}

fn limited_quality(chosen: StreamSettings, confirmed: StreamSettings) -> Option<String> {
    let lower = confirmed.longest_edge < chosen.longest_edge || confirmed.frames_per_second < chosen.frames_per_second || confirmed.megabits < chosen.megabits;
    lower.then(|| L::negotiated_limit(L::stream_limits(confirmed)))
}

impl Canvas {
    fn surface_target(&self) -> Option<(u32, MediaStreamId)> {
        let (generation, stream) = self.annotation_canvas?;
        (self.connected
            && self.current_generation()
            && !self.closing
            && !self.paused
            && !self.displays.pending
            && self.fresh_after.is_none()
            && self.presented_stream == Some(stream)
            && self.presented_display == self.uploaded_display)
            .then_some((generation, stream))
    }

    fn talk_key(&mut self, down: bool, repeated: bool) -> bool {
        if !self.voice_held && (!self.voice_out || !self.extension_tools.allowed(SessionPermission::TALK_TO_HOST)) {
            return false;
        }
        if down && !repeated && !self.voice_held {
            self.voice_held = true;
            self.send(ViewerCommand::TalkPressed(true));
        } else if !down {
            self.stop_talk();
        }
        true
    }

    fn stop_talk(&mut self) {
        if std::mem::take(&mut self.voice_held) {
            self.send(ViewerCommand::TalkPressed(false));
        }
    }

    fn annotation_target(&self) -> Option<(u32, MediaStreamId)> {
        self.surface_target().filter(|_| self.extension_tools.allowed(SessionPermission::ANNOTATE))
    }

    fn submit_surface(&mut self, surface: RemoteSurface, action: SurfaceAction, points: Vec<Mark>) {
        let Some((canvas, stream)) = self.surface_target() else { return };
        let Some(snapshot) = self.extension_tools.snapshot else { return };
        self.annotation_sequence += 1;
        self.send(ViewerCommand::Surface(
            surface,
            SurfaceUpdate { revision: snapshot.revision, sequence: self.annotation_sequence, canvas, action, points },
            stream,
        ));
    }

    fn release_contacts(&mut self) {
        self.pen.clear();
        self.touches.clear();
        let _ = unsafe { KillTimer(Some(self.window), CONTACT_TIMER) };
    }

    fn precise_enabled(&self, surface: RemoteSurface) -> bool {
        let required = match surface {
            RemoteSurface::Pen => SessionPermission::PEN,
            RemoteSurface::Touch => SessionPermission::TOUCH,
            RemoteSurface::Annotation => return false,
        };
        !self.marking
            && !self.view_only
            && self.relative_mouse.is_none()
            && self.can_control
            && !self.handoff_withdrawn
            && self.surface_target().is_some()
            && self.extension_tools.allowed(SessionPermission::INPUT | required)
    }

    fn contact_heartbeat(&mut self) {
        for surface in [RemoteSurface::Pen, RemoteSurface::Touch] {
            let contacts = if surface == RemoteSurface::Pen { &self.pen } else { &self.touches };
            if self.precise_enabled(surface) && !contacts.is_empty() {
                let points = contacts.iter().map(|(_, point)| point.clone()).collect();
                self.submit_surface(surface, SurfaceAction::Update, points);
            }
        }
    }

    fn pointer(&mut self, message: u32, id: u32) -> bool {
        let mut kind = POINTER_INPUT_TYPE::default();
        if unsafe { GetPointerType(id, &mut kind) }.is_err() {
            return false;
        }
        let (surface, limit) = match kind {
            PT_PEN => (RemoteSurface::Pen, 1),
            PT_TOUCH => (RemoteSurface::Touch, 10),
            _ => return false,
        };
        if !self.precise_enabled(surface) {
            return false;
        }
        let mut info = POINTER_INFO::default();
        if unsafe { GetPointerInfo(id, &mut info) }.is_err() {
            return true;
        }
        let mut client = info.ptPixelLocation;
        let converted = unsafe { ScreenToClient(self.window, &mut client).as_bool() };
        let position = converted.then(|| self.fraction(client.x, client.y)).flatten();
        let up = message == WM_POINTERUP || info.pointerFlags.0 & POINTER_FLAG_CANCELED.0 != 0;
        if message == WM_POINTERDOWN && !up && position.is_some_and(Self::inside_picture) {
            unsafe {
                let _ = SetFocus(Some(self.window));
            }
        }
        let contacts = if surface == RemoteSurface::Pen { &mut self.pen } else { &mut self.touches };
        let existing = contacts.iter().position(|(key, _)| *key == id);
        let was_empty = contacts.is_empty();
        if up {
            let Some(index) = existing else { return true };
            contacts.remove(index);
        } else {
            let Some((x, y)) = position else { return true };
            if existing.is_none() && (message != WM_POINTERDOWN || !Self::inside_picture((x, y)) || contacts.len() >= limit) {
                return true;
            }
            let mut point = Mark {
                id: existing
                    .map_or_else(|| (0..limit as u8).find(|slot| contacts.iter().all(|(_, point)| point.id != *slot)).unwrap(), |index| contacts[index].1.id),
                x: (x.clamp(0.0, 1.0) * 10_000.0).round() as u16,
                y: (y.clamp(0.0, 1.0) * 10_000.0).round() as u16,
                pressure: None,
                tilt_x: None,
                tilt_y: None,
            };
            if surface == RemoteSurface::Pen {
                let mut pen = POINTER_PEN_INFO::default();
                if unsafe { GetPointerPenInfo(id, &mut pen) }.is_err() || pen.penMask & PEN_MASK_PRESSURE == 0 {
                    return true;
                }
                point.pressure = Some(((pen.pressure.min(1024) * 10_000 + 512) / 1024) as u16);
                point.tilt_x = Some(if pen.penMask & PEN_MASK_TILT_X != 0 { pen.tiltX.clamp(-90, 90) as i16 * 100 } else { 0 });
                point.tilt_y = Some(if pen.penMask & PEN_MASK_TILT_Y != 0 { pen.tiltY.clamp(-90, 90) as i16 * 100 } else { 0 });
            }
            if let Some(index) = existing {
                contacts[index].1 = point;
            } else {
                contacts.push((id, point));
            }
        }
        let action = if contacts.is_empty() {
            SurfaceAction::End
        } else if was_empty {
            SurfaceAction::Begin
        } else {
            SurfaceAction::Update
        };
        let points = contacts.iter().map(|(_, point)| point.clone()).collect();
        let index = usize::from(surface == RemoteSurface::Touch);
        if action != SurfaceAction::Update || self.contact_paced[index].is_none_or(|last| last.elapsed() >= MOVE_INTERVAL) {
            self.contact_paced[index] = Some(Instant::now());
            self.submit_surface(surface, action, points);
        }
        unsafe {
            if self.pen.is_empty() && self.touches.is_empty() {
                let _ = KillTimer(Some(self.window), CONTACT_TIMER);
            } else {
                SetTimer(Some(self.window), CONTACT_TIMER, 60, None);
            }
        }
        true
    }

    fn mark(&mut self, action: SurfaceAction, position: Option<(i32, i32)>) {
        if self.annotation_target().is_none() {
            return;
        }
        let points = if let Some((x, y)) = position {
            let Some((x, y)) = self.fraction(x, y).filter(|position| Self::inside_picture(*position)) else { return };
            if self.annotation_time.is_some_and(|last| last.elapsed() < Duration::from_millis(20)) {
                return;
            }
            self.annotation_time = Some(Instant::now());
            vec![Mark { id: 0, x: (x * 10_000.0).round() as u16, y: (y * 10_000.0).round() as u16, pressure: None, tilt_x: None, tilt_y: None }]
        } else {
            Vec::new()
        };
        if self.annotations.outgoing(action, &points) {
            self.submit_surface(RemoteSurface::Annotation, action, points);
            self.update_input_menu();
            request_paint(self.window);
        }
    }

    fn pdf_print_event(&mut self, event: PrintEvent) {
        let (action, status) = match &event {
            PrintEvent::Offer { .. } => (Some(L::drawer_pdf_open.text()), L::print_prompt.text()),
            PrintEvent::Preview { .. } => (Some(L::print_ready.text()), L::print_received.text()),
            PrintEvent::Receiving { .. } => (Some(L::drawer_pdf_cancel.text()), L::print_receiving.text()),
            PrintEvent::Closed(outcome) => (None, outcome.status()),
        };
        self.chrome.set_pdf_print(action);
        self.set_status(status);
        self.pdf_print = action.map(|_| event);
    }

    fn update_quality_menu(&self) {
        let selected = self.mailbox.video_scenario();
        let frame = self.mailbox.frame.lock().unwrap();
        let codec = match frame.codec {
            Some(VideoCodec::H264) => Some("H.264"),
            Some(VideoCodec::Hevc) => Some("HEVC"),
            Some(VideoCodec::Av1) => Some("AV1"),
            _ => None,
        };
        let picture = codec.filter(|_| self.fresh_after.is_none_or(|old| frame.serial > old)).map_or_else(
            || L::waiting_picture.text().into(),
            |codec| {
                let color = if frame.tone_mapped_pq { L::pq_to_sdr.text() } else { "SDR" };
                L::picture_info(frame.width, frame.height, codec, color)
            },
        );
        drop(frame);
        let mut rate =
            self.confirmed_quality.map_or_else(|| L::waiting_limits.text().into(), |settings| L::encode_limit(settings.frames_per_second, settings.megabits));
        if let Some(hz) = self.mailbox.display_refresh_hz() {
            rate.push_str(&L::refresh_info(hz));
        }
        let audio = if self.audio_pending {
            L::track_changing.text()
        } else if self.audio_playing && self.paused {
            L::track_paused.text()
        } else if self.audio_playing {
            match self.audio_layout {
                AudioLayout::Stereo => L::track_stereo.text(),
                AudioLayout::Surround51 => L::track_surround51.text(),
                AudioLayout::Surround71 => L::track_surround71.text(),
            }
        } else if self.supports_audio {
            L::track_disabled.text()
        } else {
            L::track_unavailable.text()
        };
        let status = if !self.supports_quality {
            L::quality_unsupported.text().into()
        } else if self.quality_pending {
            L::quality_pending.text().into()
        } else {
            PROFESSIONAL_QUALITY
                .iter()
                .find(|&&(_, scenario)| Some(scenario) == selected)
                .map_or_else(|| L::quality_standard.text().into(), |(title, _)| L::pref_scenario(title.text()))
        };
        self.chrome.set_quality_feedback(self.supports_quality && !self.quality_pending, selected, self.confirmed_quality, [&status, &picture, &rate, audio]);
    }

    fn choose_quality(&mut self, command: ViewerCommand) {
        self.quality_limited = None;
        self.chosen_quality = match &command {
            ViewerCommand::Quality(settings) | ViewerCommand::QualityPreset(settings, _) => Some(*settings),
            _ => None,
        };
        let command = if self.professional_quality && self.current_generation() {
            self.quality_pending = true;
            self.set_status(L::quality_pending.text());
            match command {
                ViewerCommand::Quality(settings) => ViewerCommand::SessionQuality { settings, preset: None },
                ViewerCommand::QualityPreset(settings, preset) => ViewerCommand::SessionQuality { settings, preset: Some(preset) },
                command => command,
            }
        } else {
            command
        };
        self.send(command);
    }

    fn send(&self, mut command: ViewerCommand) {
        let input = match &mut command {
            ViewerCommand::Input(input) => Some(input),
            ViewerCommand::FlushPointer(input) => Some(input.as_mut()),
            _ => None,
        };
        if let Some(input) = input {
            if self.apps.catalog.blocks_input() {
                return;
            }
            if self.uses_caps_actions() {
                input.independent_caps_lock = Some(true);
            }
            if self.relative_mouse.is_some()
                && matches!(input.kind, InputKind::Down | InputKind::Up | InputKind::Scroll | InputKind::Magnify | InputKind::Rotate | InputKind::SmartMagnify)
            {
                *input = input.clone().at_current_pointer();
            }
        }
        // Date the command before checking the generation so a retry cannot carry it into the next session.
        let control = command.into();
        if self.current_generation() {
            let _ = self.commands.send(control);
        }
    }

    fn uses_caps_actions(&self) -> bool {
        self.caps_forwarding && self.supports_input_actions && self.hook.is_some() && self.controlling() && self.owns_input()
    }

    fn update_clipboard_preference(&mut self) {
        if !self.connected || !self.supports_clipboard || self.closing {
            return;
        }
        let enabled = self.mailbox.clipboard_enabled.load(Ordering::Relaxed);
        let receives = enabled && !self.owns_input() && !self.paused && !self.attention.idle;
        if self.last_clipboard_preference != Some((enabled, receives)) {
            self.last_clipboard_preference = Some((enabled, receives));
            self.send(ViewerCommand::AutomaticClipboard { enabled, receives });
        }
    }

    fn account_tools(&self) -> Option<&ViewerToolsRoute> {
        if !self.connected || !self.current_generation() || self.closing {
            return None;
        }
        self.tools.as_ref().filter(|route| route.active())
    }

    /// A host that sends no permissions takes clipboard text as older versions do.
    fn clipboard_permitted(&self, direction: SessionPermission) -> bool {
        self.extension_tools.snapshot.is_none_or(|snapshot| snapshot.permissions().contains(direction))
    }

    fn update_input_menu(&self) {
        for (id, supported, selected) in [
            (MENU_VIEW_ONLY, self.can_control, self.view_only),
            (MENU_CAPS_ACTIONS, self.supports_input_actions, self.caps_forwarding),
            (MENU_GAMEPAD, self.gamepad_access.is_some(), self.gamepad_enabled),
            (MENU_RELATIVE_MOUSE, self.relative_supported, self.relative_enabled),
            (MENU_AUTO_CLIPBOARD, self.supports_clipboard, self.mailbox.clipboard_enabled.load(Ordering::Relaxed)),
            (MENU_SEND_CLIPBOARD, self.clipboard_permitted(SessionPermission::CLIPBOARD_TO_HOST), false),
            (MENU_REQUEST_CLIPBOARD, self.clipboard_permitted(SessionPermission::CLIPBOARD_TO_VIEWER), false),
            (MENU_REMOTE_AUDIO, self.supports_audio && !self.audio_pending, self.audio_playing),
            (MENU_REQUEST_CONTROL, self.handoff_available && !self.handoff_requested && (!self.can_control || self.handoff_withdrawn), false),
            (MENU_WITHDRAW_CONTROL, self.handoff_available && (self.handoff_requested || (self.can_control && !self.handoff_withdrawn)), false),
            (MENU_ANNOTATE, self.annotation_target().is_some(), self.marking),
            (MENU_CLEAR_ANNOTATION, self.annotation_target().is_some() && self.annotations.can_clear(), false),
            (MENU_TALK, self.extension_tools.allowed(SessionPermission::TALK_TO_HOST), self.voice_out),
            (MENU_LISTEN, self.extension_tools.allowed(SessionPermission::TALK_TO_VIEWER), self.voice_in),
        ] {
            self.chrome.set_action(id, self.connected && supported, selected);
        }
    }

    fn can_forward_gamepads(&self) -> bool {
        self.gamepad_runtime.is_some() && self.owns_input() && self.controlling() && !self.marking
    }

    fn send_gamepad(&self, update: GamepadUpdate) {
        if let Some(revision) = self.gamepad_access {
            self.send(ViewerCommand::Gamepad(WireUpdate { update, revision }));
        }
    }

    fn stop_gamepads(&mut self) {
        for update in self.gamepads.clear(gamepad::vibrate) {
            self.send_gamepad(update);
        }
    }

    fn update_gamepad_timer(&mut self) {
        if self.gamepad_access.is_some() && self.gamepad_enabled {
            if self.gamepad_runtime.is_none() {
                match gamepad::Runtime::start() {
                    Ok(runtime) if unsafe { SetTimer(Some(self.window), GAMEPAD_TIMER, GAMEPAD_POLL.as_millis() as u32, None) } != 0 => {
                        self.gamepad_runtime = Some(runtime);
                    }
                    _ => {
                        self.gamepad_enabled = false;
                        self.set_status(L::gamepad_unavailable.text());
                    }
                }
            }
        } else {
            self.stop_gamepads();
            let _ = unsafe { KillTimer(Some(self.window), GAMEPAD_TIMER) };
            self.gamepad_runtime.take();
        }
        self.update_input_menu();
    }

    fn poll_gamepads(&mut self) {
        if self.can_forward_gamepads()
            && let Ok(readings) = gamepad::readings()
        {
            for update in self.gamepads.poll(readings, tokio::time::Instant::now(), gamepad::vibrate) {
                self.send_gamepad(update);
            }
        } else {
            self.stop_gamepads();
        }
    }

    fn capture_relative_mouse(&mut self) {
        if !self.relative_enabled
            || !self.relative_supported
            || self.relative_mouse.is_some()
            || !self.controlling()
            || !self.owns_input()
            || self.hook.is_none()
        {
            return;
        }
        let Some((x, y, w, h)) = self.picture() else { return };
        self.flush_move();
        match RelativeMouse::capture(self.window, POINT { x: (x + w / 2.0) as i32, y: (y + h / 2.0) as i32 }) {
            Ok(mouse) => {
                self.relative_mouse = Some(mouse);
                self.update_pointer();
                self.set_status(L::mouse_locked.text());
            }
            Err(error) => {
                self.relative_enabled = false;
                self.update_input_menu();
                self.set_status(&L::mouse_lock_failed(error));
            }
        }
    }

    fn current_generation(&self) -> bool {
        self.generation == self.mailbox.generation.load(Ordering::Acquire)
    }

    fn set_device_title(&self, display: Option<&str>) {
        let mut title = format!("QuietDesk · {}", self.name.replace(char::is_control, " "));
        if let Some(display) = display {
            title.push_str(" · ");
            title.push_str(&display.replace(char::is_control, " "));
        }
        let title = wide(&title);
        let _ = unsafe { SetWindowTextW(self.window, PCWSTR(title.as_ptr())) };
        self.chrome.set_heading(&self.name);
    }

    fn set_status(&mut self, status: &str) {
        let was_shown = self.chrome.shows_status_bar();
        let was_blocked = self.chrome.shows_input_notice();
        self.refresh_status_mode();
        self.chrome.set_notice(status);
        let notice_resized = self.chrome.shows_input_notice() != was_blocked;
        if self.chrome.shows_status_bar() != was_shown || notice_resized {
            unsafe { self.layout_chrome() };
        }
        if notice_resized {
            // A stationary remote desktop may not send another frame to repaint the bands.
            request_paint(self.window);
        }
    }

    fn refresh_status_mode(&mut self) {
        let mode = if self.closing {
            Mode::Closing
        } else if self.retry.is_some() {
            Mode::Reconnecting
        } else if !self.connected {
            Mode::Connecting
        } else if self.paused {
            Mode::Paused
        } else if self.relative_mouse.is_some() {
            Mode::RelativeMouse
        } else if !self.can_control || self.view_only {
            Mode::ViewOnly
        } else if self.controlling() && self.owns_input() {
            Mode::Controlling
        } else {
            Mode::Ready
        };
        self.chrome.set_mode(mode);
    }

    fn viewport(&self) -> Option<RECT> {
        let mut client = RECT::default();
        unsafe { GetClientRect(self.window, &mut client) }.ok()?;
        Some(self.chrome.viewport(client, self.full_screen.is_some()))
    }

    unsafe fn layout_chrome(&self) {
        self.update_drawer();
        unsafe {
            let mut client = RECT::default();
            let _ = GetClientRect(self.window, &mut client);
            let full_screen = self.full_screen.is_some();
            self.chrome.layout(client, full_screen);
            self.apps.layout(self.chrome.viewport(client, full_screen), &self.chrome);
            if self.retry.is_some() {
                self.retry_panel.layout(self.chrome.viewport(client, full_screen), &self.chrome);
            }
        }
    }

    /// Where the picture lies in the client area: as large as fits, centred.
    fn picture(&self) -> Option<(f32, f32, f32, f32)> {
        self.picture_in(self.viewport()?)
    }

    fn display_in_another_window(&self, id: u32) -> bool {
        self.display_group
            .borrow()
            .iter()
            .any(|(&window, &(selected, pending))| window != self.window.0 as isize && (selected == Some(id) || pending == Some(id)))
    }

    fn can_open_display(&self, id: u32) -> bool {
        self.displays.selected.is_some_and(|selected| selected.id != id) && !self.display_in_another_window(id)
    }

    fn matches_uploaded_display(&self) -> bool {
        if self.mailbox.picture_retired.load(Ordering::Acquire) {
            return false;
        }
        if self.apps.bound() {
            return self.annotation_canvas.is_some_and(|(_, stream)| Some(stream) == self.drawn_stream)
                && self.bitmap.as_ref().is_some_and(|(_, width, height)| self.bound_canvas_size == Some((*width, *height)));
        }
        if !self.needs_display_binding {
            return self.displays.shows(self.uploaded_display);
        }
        !self.displays.pending
            && self.displays.selected.is_some_and(|display| self.display_window.is_none_or(|expected| display.id == expected.id))
            && self.annotation_canvas.is_some_and(|(_, stream)| Some(stream) == self.drawn_stream)
            && self.bitmap.as_ref().is_some_and(|(_, width, height)| self.bound_canvas_size == Some((*width, *height)))
    }

    fn picture_in(&self, viewport: RECT) -> Option<(f32, f32, f32, f32)> {
        let (width, height) = self.bitmap.as_ref().map(|(_, width, height)| (*width as f32, *height as f32))?;
        let (client_width, client_height) = ((viewport.right - viewport.left) as f32, (viewport.bottom - viewport.top) as f32);
        if client_width < 1.0 || client_height < 1.0 {
            return None;
        }
        let scale = (client_width / width).min(client_height / height);
        let (shown_width, shown_height) = (width * scale, height * scale);
        Some((viewport.left as f32 + (client_width - shown_width) / 2.0, viewport.top as f32 + (client_height - shown_height) / 2.0, shown_width, shown_height))
    }

    fn fraction(&self, x: i32, y: i32) -> Option<(f64, f64)> {
        let viewport = self.viewport()?;
        // Preserve edge dragging after capture while leaving the window's own tools and status outside the remote input area.
        if self.chrome.intercepts_pointer(x, y, viewport) && unsafe { GetCapture() } != self.window {
            return None;
        }
        if (!(viewport.top..viewport.bottom).contains(&y) || !(viewport.left..viewport.right).contains(&x)) && unsafe { GetCapture() } != self.window {
            return None;
        }
        let (left, top, width, height) = self.picture_in(viewport)?;
        Some((f64::from((x as f32 - left) / width), f64::from((y as f32 - top) / height)))
    }

    fn controlling(&self) -> bool {
        self.connected
            && !self.apps.catalog.blocks_input()
            && self.can_control
            && !self.view_only
            && !self.handoff_withdrawn
            && self.current_generation()
            && !self.closing
            && !self.attention.idle
            && !self.paused
            && self.pending_pause.is_none()
            && self.fresh_after.is_none()
            && if self.needs_display_binding || self.apps.bound() {
                self.matches_uploaded_display() && self.presented_stream == self.drawn_stream
            } else {
                self.displays.shows(self.presented_display)
            }
    }

    fn independent(&self) -> bool {
        self.shown_cursor.as_ref().is_some_and(|state| state.enabled)
    }

    fn owns_input(&self) -> bool {
        std::ptr::eq(FOCUSED.get(), self)
    }

    fn inside_picture(position: (f64, f64)) -> bool {
        (0.0..1.0).contains(&position.0) && (0.0..1.0).contains(&position.1)
    }

    fn accepts_pointer(position: (f64, f64), on_toolbar: bool, finishing_drag: bool) -> bool {
        finishing_drag || (!on_toolbar && Self::inside_picture(position))
    }

    fn pointer_in_client(&self) -> Option<(i32, i32)> {
        unsafe {
            let mut point = POINT::default();
            GetCursorPos(&mut point).ok()?;
            if WindowFromPoint(point) != self.window || !ScreenToClient(self.window, &mut point).as_bool() {
                return None;
            }
            let rect = self.viewport()?;
            ((rect.left..rect.right).contains(&point.x) && (rect.top..rect.bottom).contains(&point.y)).then_some((point.x, point.y))
        }
    }

    fn update_pointer(&mut self) -> bool {
        let position = self.pointer_in_client();
        let owns = self.controlling() && self.owns_input();
        self.local_pointer = self.relative_mouse.is_none()
            && owns
            && position.is_some_and(|(left, top)| {
                self.fraction(left, top).is_some_and(|point| Self::accepts_pointer(point, self.chrome.point_in_full_screen_dock(left, top), false))
            });
        if position.is_none() {
            return false;
        }
        let independent = self.independent();
        unsafe {
            let handle = if self.relative_mouse.is_some() {
                None
            } else if independent && self.local_pointer {
                self.cursor.handle()
            } else if self.local_pointer && self.hook.is_some() {
                None
            } else {
                LoadCursorW(None, IDC_ARROW).ok()
            };
            SetCursor(handle);
        }
        true
    }

    fn flush_move(&mut self) {
        self.send_pending_move(true);
    }

    fn send_pending_move(&mut self, flush: bool) {
        if let Some(movement) = self.pending_move.take()
            && self.controlling()
            && self.owns_input()
        {
            self.last_move = Instant::now();
            let input = match movement {
                PendingMove::Absolute(x, y) => self.translator.pointer_move(x, y),
                PendingMove::Relative(dx, dy) if self.relative_mouse.is_some() => {
                    let Some(input) = self.translator.relative_pointer_move(dx, dy) else { return };
                    input
                }
                _ => return,
            };
            self.send(if flush { ViewerCommand::FlushPointer(Box::new(input)) } else { ViewerCommand::Input(input) });
        }
    }

    fn pace_move(&mut self, movement: PendingMove) {
        self.pending_move = Some(movement.accumulating(self.pending_move.take()));
        if self.last_move.elapsed() >= MOVE_INTERVAL {
            self.send_pending_move(false);
        } else {
            unsafe { SetTimer(Some(self.window), MOVE_TIMER, MOVE_INTERVAL.as_millis() as u32, None) };
        }
    }

    unsafe fn paint_if_overdue(&mut self) {
        unsafe {
            if !self.closing
                && paint_check_due(&mut self.last_paint_check, Instant::now())
                && GetUpdateRect(self.window, None, false).as_bool()
                && IsWindowVisible(self.window).as_bool()
                && !IsIconic(self.window).as_bool()
            {
                let _ = ValidateRect(Some(self.window), None);
                self.draw();
            }
        }
    }

    fn forget_presentation(&mut self) {
        self.presented_serial = None;
        self.presented_at = None;
        self.presented_stream = None;
        self.presented_display = None;
        self.declare_picture(None);
    }

    fn discard_picture(&mut self) {
        self.forget_presentation();
        self.bitmap = None;
        self.surface = None;
        self.uploaded_serial = None;
        self.uploaded_timing = None;
        self.uploaded_codec = None;
        self.uploaded_display = None;
        self.drawn_stream = None;
    }

    fn bind_texture(&mut self, frame: &Frame, size: D2D_SIZE_U) -> windows::core::Result<()> {
        let surface = frame.texture.as_ref().ok_or(E_POINTER)?;
        if self.gpu_target.as_ref().is_none_or(|target| !target.matches(surface, size)) {
            // Release all window/back-buffer references before creating a
            // swap chain on a different device or at a different size.
            self.discard_picture();
            self.target = None;
            self.gpu_target = None;
            self.gpu_target = Some(super::gpu_viewer::Presentation::new(&self.factory, self.window, surface, size)?);
            log::info!("DXGI presentation target {}x{}", size.width, size.height);
        }
        let gpu = self.gpu_target.as_ref().ok_or(E_POINTER)?;
        let bitmap = surface.bitmap(&gpu.target)?;
        self.bitmap = Some((bitmap, frame.width, frame.height));
        self.surface = Some(surface.clone());
        Ok(())
    }

    fn uploaded(&mut self, frame: &Frame, started: Instant) {
        self.uploaded_timing = frame.timing.map(|frame| UploadTiming { frame, started, finished: Instant::now() });
        self.uploaded_serial = Some(frame.serial);
        self.uploaded_codec = frame.codec;
        self.uploaded_display = frame.display;
        self.drawn_stream = frame.stream;
    }

    /// True only after Direct2D accepted this draw at the requested size.
    /// Callers confirming a picture must also match its stream and serial.
    unsafe fn draw(&mut self) -> bool {
        unsafe {
            if self.mailbox.picture_retired.load(Ordering::Acquire) {
                self.discard_picture();
                self.gpu_target = None;
            }
            self.refresh_status_mode();
            let mut client = RECT::default();
            let _ = GetClientRect(self.window, &mut client);
            let viewport = self.chrome.viewport(client, self.full_screen.is_some());
            let size = D2D_SIZE_U { width: (client.right - client.left).max(1) as u32, height: (client.bottom - client.top).max(1) as u32 };
            let format = D2D1_PIXEL_FORMAT { format: DXGI_FORMAT_B8G8R8A8_UNORM, alphaMode: D2D1_ALPHA_MODE_IGNORE };
            let resize = self.gpu_target.as_ref().is_some_and(|target| target.target.GetPixelSize() != size);
            let upload = if self.mailbox.picture_retired.load(Ordering::Acquire) {
                None
            } else {
                self.mailbox.frame.lock().unwrap().for_upload(if resize { None } else { self.uploaded_serial })
            };
            if let Some(frame) = &upload {
                if let Some(surface) = frame.texture.as_ref().filter(|surface| surface.usable()) {
                    let started = Instant::now();
                    match self.bind_texture(frame, size) {
                        Ok(()) => self.uploaded(frame, started),
                        Err(error) => {
                            log::warn!("DXGI presentation unavailable, using the compatible target: {error}");
                            surface.disable();
                            self.discard_picture();
                            self.gpu_target = None;
                        }
                    }
                } else if self.gpu_target.is_some() {
                    self.discard_picture();
                    self.gpu_target = None;
                }
            }
            if self.target.is_none() && self.gpu_target.is_none() {
                let properties = D2D1_RENDER_TARGET_PROPERTIES {
                    pixelFormat: format,
                    dpiX: 96.0,
                    dpiY: 96.0,
                    usage: D2D1_RENDER_TARGET_USAGE_GDI_COMPATIBLE,
                    ..Default::default()
                };
                let window = D2D1_HWND_RENDER_TARGET_PROPERTIES { hwnd: self.window, pixelSize: size, presentOptions: D2D1_PRESENT_OPTIONS_IMMEDIATELY };
                match self.factory.CreateHwndRenderTarget(&properties, &window).and_then(|target| {
                    let fill = target.CreateSolidColorBrush(&D2D1_COLOR_F { a: 1.0, ..Default::default() }, None)?;
                    Ok((target, fill))
                }) {
                    Ok(target) => self.target = Some(target),
                    Err(error) => {
                        log::error!("the picture cannot be drawn: {error}");
                        self.discard_picture();
                        return false;
                    }
                }
                self.discard_picture();
            }
            let (target, chrome_brush, sized): (ID2D1RenderTarget, _, _) = if let Some(gpu) = &self.gpu_target {
                (gpu.target.clone(), gpu.brush.clone(), gpu.target.GetPixelSize() == size)
            } else if let Some((hwnd, brush)) = &self.target {
                let sized = hwnd.GetPixelSize() == size || hwnd.Resize(&size).is_ok();
                ((**hwnd).clone(), brush.clone(), sized)
            } else {
                return false;
            };
            if let Some(frame) = upload.filter(|_| self.gpu_target.is_none()) {
                let started = Instant::now();
                let Some(storage) = frame.pixels() else {
                    self.discard_picture();
                    return false;
                };
                let pixels = storage.as_ptr().cast();
                let stride = (frame.width * 4) as u32;
                let copied = if let Some((bitmap, _, _)) = self.bitmap.as_ref().filter(|(_, w, h)| (*w, *h) == (frame.width, frame.height)) {
                    bitmap.CopyFromMemory(None, pixels, stride).is_ok()
                } else {
                    let properties = D2D1_BITMAP_PROPERTIES { pixelFormat: format, dpiX: 96.0, dpiY: 96.0 };
                    let size = D2D_SIZE_U { width: frame.width as u32, height: frame.height as u32 };
                    target.CreateBitmap(size, Some(pixels), stride, &properties).map(|bitmap| self.bitmap = Some((bitmap, frame.width, frame.height))).is_ok()
                };
                if copied {
                    self.uploaded(&frame, started);
                }
            }
            let drawing = Instant::now();
            target.BeginDraw();
            target.Clear(Some(&D2D1_COLOR_F { r: 0.0, g: 0.0, b: 0.0, a: 1.0 }));
            let picture = self.matches_uploaded_display().then(|| self.picture_in(viewport)).flatten();
            if picture.is_none() && self.full_screen.is_none() {
                self.chrome.paint_placeholder(&target, &chrome_brush, viewport);
            }
            let painted = if let (Some((bitmap, _, _)), Some((left, top, width, height))) = (&self.bitmap, picture) {
                let area = D2D_RECT_F { left, top, right: left + width, bottom: top + height };
                target.DrawBitmap(bitmap, Some(&area), 1.0, D2D1_BITMAP_INTERPOLATION_MODE_LINEAR, None);
                if self.annotation_canvas.is_some_and(|(_, stream)| self.drawn_stream == Some(stream)) {
                    for (points, color) in [
                        (&self.annotations.peer, D2D1_COLOR_F { r: 1.0, g: 0.32, b: 0.1, a: 1.0 }),
                        (&self.annotations.local, D2D1_COLOR_F { r: 0.17, g: 0.84, b: 0.99, a: 1.0 }),
                    ] {
                        chrome_brush.SetColor(&color);
                        for point in points {
                            let x = left + (width - 1.0) * f32::from(point.x) / 10_000.0;
                            let y = top + (height - 1.0) * f32::from(point.y) / 10_000.0;
                            target.FillRectangle(&D2D_RECT_F { left: x - 3.0, top: y - 3.0, right: x + 4.0, bottom: y + 4.0 }, &chrome_brush);
                        }
                    }
                }
                true
            } else {
                false
            };
            self.chrome.paint_bands(&target, &chrome_brush, client, viewport);
            self.chrome.paint_link_card(&target, client, viewport, painted);
            if self.retry.is_some() {
                RetryPanel::paint(&target, &chrome_brush, viewport, &self.chrome);
            }
            let fresh = painted && self.fresh_after.zip(self.uploaded_serial).is_some_and(|(old, serial)| serial > old);
            if !self.connected || !self.matches_uploaded_display() || (self.fresh_after.is_some() && !fresh) {
                self.shown_cursor = None;
            } else if self.latest_cursor.committed_stream() == self.drawn_stream {
                self.shown_cursor = Some(self.latest_cursor.clone());
            } else if self.shown_cursor.as_ref().is_some_and(|s| s.committed_stream() != self.drawn_stream) {
                self.shown_cursor = None;
            }
            let shape = self.shown_cursor.as_ref().filter(|s| s.enabled).and_then(|s| s.image.as_ref());
            self.cursor.update(shape, GetDpiForWindow(self.window).max(96));
            self.update_pointer();
            if !self.local_pointer
                && let Some(pos) = self.shown_cursor.as_ref().filter(|s| s.enabled).and_then(|s| s.position.as_ref()).filter(|p| p.inside_display)
                && let Some(rect) = picture
                && let Err(error) = self.cursor.draw(&target, rect, pos.x, pos.y)
            {
                log::debug!("could not draw the independent cursor: {error}");
            }
            let ending = Instant::now();
            let completed = target.EndDraw(None, None).is_ok() && sized && self.gpu_target.as_ref().is_none_or(|gpu| gpu.present().is_ok());
            if !completed {
                if let Some(surface) = &self.surface {
                    surface.disable();
                    let _ = InvalidateRect(Some(self.window), None, false);
                }
                self.target = None;
                self.discard_picture();
                self.gpu_target = None;
            } else if painted {
                self.presented_stream = self.drawn_stream;
                self.declare_picture(self.presented_stream.zip(self.bitmap.as_ref()).map(|(id, (_, w, h))| (id, *w as i64, *h as i64)));
                if let Some((_, width, height)) = self.bitmap.as_ref()
                    && let Some(serial) = self.uploaded_serial.filter(|_| self.presented_serial != self.uploaded_serial)
                {
                    let submitted = Instant::now();
                    let previous = self.session_metrics.counted_serial;
                    let timing = self.uploaded_timing.take();
                    if self.session_metrics.count_frame(serial) {
                        let window = self.draw_stats.record(previous, serial, timing, drawing, ending, submitted);
                        self.diagnostic.frame(*width, *height, self.uploaded_codec, window);
                    }
                    self.presented_serial = self.uploaded_serial;
                    self.presented_at = Some(submitted);
                }
                let changed_display = self.presented_display != self.uploaded_display;
                self.presented_display = self.uploaded_display;
                if self.connected && fresh {
                    self.fresh_after = None;
                }
                if changed_display || fresh {
                    self.update_pointer();
                }
            } else {
                self.forget_presentation();
            }
            self.last_paint_check = Instant::now();
            completed
        }
    }

    /// Stops forwarding keys and tells the host to let go of everything.
    unsafe fn release(&mut self) {
        self.stop_gamepads();
        self.marker_down = false;
        self.release_contacts();
        self.caps_press.reset();
        if let Some(pad) = &mut self.touchpad {
            pad.reset();
        }
        self.touch_gestures = TouchGestures::default();
        let _ = unsafe { KillTimer(Some(self.window), TOUCHPAD_TIMER) };
        self.relative_mouse.take();
        if let Some(hook) = self.hook.take() {
            let _ = unsafe { UnhookWindowsHookEx(hook) };
        }
        if self.owns_input() {
            FOCUSED.set(std::ptr::null_mut());
        }
        self.held.clear();
        self.withheld_keys.clear();
        self.pending_move = None;
        self.translator.release_all();
        unsafe {
            let _ = KillTimer(Some(self.window), MOVE_TIMER);
            if GetCapture() == self.window {
                let _ = ReleaseCapture();
            }
        }
        if self.connected {
            self.send(ViewerCommand::ReleaseInput);
            self.update_clipboard_preference();
        }
        self.refresh_status_mode();
    }

    /// Takes the keyboard, including the shortcuts Windows would otherwise keep for itself.
    unsafe fn capture_keyboard(&mut self) {
        if !self.owns_input() && self.controlling() && unsafe { GetFocus() } == self.window {
            // A press that began while the window had no control must finish locally.
            self.withheld_keys = (8..=254).filter(|&key| unsafe { GetAsyncKeyState(i32::from(key)) } < 0).collect();
            FOCUSED.set(std::ptr::from_mut(self));
            self.hook = unsafe { SetWindowsHookExW(WH_KEYBOARD_LL, Some(keyboard_hook), None, 0) }.ok();
            if self.hook.is_none() && self.caps_forwarding && self.supports_input_actions {
                self.set_status(L::caps_hook_missing.text());
            }
            self.refresh_status_mode();
        }
        self.capture_relative_mouse();
        self.update_clipboard_preference();
    }

    /// One key event of this PC: a local shortcut, or input for the host.
    unsafe fn key(&mut self, virtual_key: u32, scan_code: u32, extended: bool, down: bool) -> bool {
        // WM_KEY messages use generic modifier keys; the hook and the physical snapshot distinguish their sides.
        let physical_key = if matches!(VIRTUAL_KEY(virtual_key as u16), VK_SHIFT | VK_CONTROL | VK_MENU) {
            unsafe { MapVirtualKeyW(scan_code | if extended { 0xe000 } else { 0 }, MAPVK_VSC_TO_VK_EX) as u16 }
        } else {
            virtual_key as u16
        };
        if local_key(&mut self.withheld_keys, physical_key, down) {
            return false;
        }
        let repeat = down && !self.held.insert((scan_code, extended));
        if !down {
            self.held.remove(&(scan_code, extended));
        }
        if physical_key == VK_F8.0 && self.talk_key(down, repeat) {
            return true;
        }
        let (control, alt, shift) = (
            self.held.contains(&(0x1D, false)) || self.held.contains(&(0x1D, true)),
            self.held.contains(&(0x38, false)) || self.held.contains(&(0x38, true)),
            self.held.contains(&(0x2A, false)) || self.held.contains(&(0x36, false)),
        );
        if control && alt && !shift && down && virtual_key == u32::from(VK_ESCAPE.0) {
            self.held.remove(&(scan_code, extended));
            unsafe {
                self.release();
                self.draw();
                self.set_status(L::click_resume.text());
            }
            return true;
        }
        if down && !repeat && self.dispatch_viewer_shortcut(control, alt, shift, virtual_key as u16) {
            self.held.remove(&(scan_code, extended));
            return true;
        }
        if scan_code == 0x3A && !extended {
            if self.uses_caps_actions() {
                if let Some(action) = self.caps_press.update(down, self.started.elapsed()) {
                    self.flush_move();
                    self.send(ViewerCommand::Input(action.remote_input()));
                }
                return true;
            }
            if down && !repeat {
                self.caps_lock = !self.caps_lock;
            }
        }
        self.flush_move();
        let event = PcKeyEvent { scan_code: scan_code as u16, extended, virtual_key: virtual_key as u16, down, repeat };
        if let Some(input) = self.translator.key(event, self.caps_lock) {
            self.send(ViewerCommand::Input(input));
        }
        true
    }

    fn dispatch_viewer_shortcut(&mut self, ctrl: bool, alt: bool, shift: bool, vk: u16) -> bool {
        if ctrl && alt && shift && vk == u16::from(b'0') && self.apps.catalog.available() {
            self.toggle_applications();
            return true;
        }
        let s = &self.shortcuts;
        if s.toggle_fullscreen.matches_vk(ctrl, alt, shift, vk) {
            let _ = unsafe { PostMessageW(Some(self.window), WM_COMMAND, WPARAM(MENU_FULL_SCREEN), LPARAM(0)) };
            return true;
        }
        if s.next_display.matches_vk(ctrl, alt, shift, vk) {
            if self.display_window.is_none() && self.displays.ids.len() > 1 {
                let current_idx = self.displays.selected.and_then(|sel| self.displays.ids.iter().position(|&id| id == sel.id)).unwrap_or(0);
                let next_idx = (current_idx + 1) % self.displays.ids.len();
                let _ = unsafe { PostMessageW(Some(self.window), WM_COMMAND, WPARAM(MENU_DISPLAY + next_idx), LPARAM(0)) };
            }
            return true;
        }
        if s.send_ctrl_alt_del.matches_vk(ctrl, alt, shift, vk) {
            if self.controlling() {
                self.flush_move();
                self.translator.release_all();
                for (sc, ext, vkey, down) in [
                    (0x1D, false, VK_LCONTROL.0, true),
                    (0x38, false, VK_LMENU.0, true),
                    (0x53, true, 0x2E, true),
                    (0x53, true, 0x2E, false),
                    (0x38, false, VK_LMENU.0, false),
                    (0x1D, false, VK_LCONTROL.0, false),
                ] {
                    if let Some(input) =
                        self.translator.key(PcKeyEvent { scan_code: sc, extended: ext, virtual_key: vkey, down, repeat: false }, self.caps_lock)
                    {
                        self.send(ViewerCommand::Input(input));
                    }
                }
                self.set_status(L::cad_sent.text());
            }
            return true;
        }
        if s.toggle_mute.matches_vk(ctrl, alt, shift, vk) {
            let _ = unsafe { PostMessageW(Some(self.window), WM_COMMAND, WPARAM(MENU_REMOTE_AUDIO), LPARAM(0)) };
            return true;
        }
        if s.open_file_transfer.matches_vk(ctrl, alt, shift, vk) {
            self.file_center();
            return true;
        }
        false
    }

    /// The existing connected-session tick also retires transient input notices.
    unsafe fn update_session_metrics(&mut self) {
        self.apps.catalog.expire();
        if self.chrome.drawer.active.get().is_some() {
            self.update_input_menu();
            self.update_drawer();
        }
        self.refresh_applications();
        if !self.connected {
            self.session_metrics = SessionMetrics::default();
            let _ = unsafe { KillTimer(Some(self.window), METRICS_TIMER) };
        }
        let now = Instant::now();
        self.chrome.set_session_metrics(self.session_metrics.sample(now));
        if self.chrome.shows_relay_picker() {
            unsafe {
                self.draw();
            }
        }
        if self.chrome.notice_expired(now) {
            self.set_status("");
        }
    }

    unsafe fn update_retry_title(&mut self) {
        if let Some(status) = &self.retry {
            let (title, reason) = reconnect::caption(status, Instant::now(), super::localization::english());
            self.set_status(&title);
            let _ = unsafe { SetWindowTextW(self.retry_panel.status, PCWSTR(wide(&title).as_ptr())) };
            let _ = unsafe { SetWindowTextW(self.retry_panel.detail, PCWSTR(wide(&reason).as_ptr())) };
        }
    }

    unsafe fn retry_event(&mut self, status: RetryStatus, serial: u64) {
        self.diagnostic.reconnecting();
        unsafe {
            self.connected = false;
            self.apps.reset();
            self.refresh_applications();
            self.supports_quality = false;
            self.quality_pending = false;
            self.confirmed_quality = None;
            self.supports_input_actions = false;
            self.supports_clipboard = false;
            self.supports_audio = false;
            self.audio_playing = false;
            self.audio_pending = false;
            self.last_clipboard_preference = None;
            self.supports_gestures = false;
            self.touchpad = None;
            self.relative_enabled = false;
            self.relative_supported = false;
            self.gamepad_access = None;
            self.update_gamepad_timer();
            self.chrome.set_connected(false);
            self.tools = None;
            let _ = KillTimer(Some(self.window), METRICS_TIMER);
            self.session_metrics = SessionMetrics::default();
            self.chrome.reset_metrics();
            self.update_input_menu();
            let _ = self.displays.update(&[], None, false, false, false);
            self.needs_display_binding = self.display_window.is_some();
            self.chrome.enable_button(TOOL_DISPLAY, false);
            self.can_control = false;
            self.handoff_available = false;
            self.handoff_requested = false;
            self.handoff_withdrawn = false;
            self.extension_tools = Default::default();
            self.pdf_print = None;
            self.chrome.set_pdf_print(None);
            self.annotation_canvas = None;
            self.bound_canvas_size = None;
            self.annotations.clear();
            self.marking = false;
            self.voice_held = false;
            self.voice_out = false;
            self.voice_in = false;
            self.annotation_sequence = 0;
            self.release();
            self.paused = false;
            self.pending_pause = None;
            self.fresh_after = Some(serial);
            self.latest_cursor = Arc::default();
            self.shown_cursor = None;
            let waiting = matches!(status, RetryStatus::Waiting { .. });
            self.retry = Some(status);
            let _ = KillTimer(Some(self.window), RETRY_TIMER);
            if waiting {
                SetTimer(Some(self.window), RETRY_TIMER, 1000, None);
            }
            let _ = EnableWindow(self.retry_panel.retry, waiting);
            self.update_retry_title();
            self.layout_chrome();
            self.retry_panel.visible(true);
            self.draw();
        }
    }

    fn reconcile_pause(&mut self) {
        if self.connected && self.supports_pause && self.pending_pause.is_none() && self.attention.idle != self.paused {
            self.pending_pause = Some(self.attention.idle);
            if !self.attention.idle {
                self.fresh_after = Some(self.mailbox.frame.lock().unwrap().serial);
            }
            self.send(ViewerCommand::Pause(self.attention.idle));
        }
    }

    unsafe fn update_attention(&mut self, active: bool, visible: bool, minimized: bool) {
        unsafe {
            let now = Instant::now();
            let was_idle = self.attention.idle;
            self.attention.update(now, active && visible, minimized);
            let _ = KillTimer(Some(self.window), IDLE_TIMER);
            if self.screenshot_pending && (!visible || minimized) {
                self.mailbox.screenshot.lock().unwrap().invalidate();
            }
            if !self.attention.idle
                && let Some(since) = self.attention.away_since
            {
                let remaining = IDLE_TIMEOUT.saturating_sub(now.duration_since(since));
                SetTimer(Some(self.window), IDLE_TIMER, remaining.as_millis().max(1) as u32, None);
            }
            if was_idle != self.attention.idle {
                if self.attention.idle {
                    self.release();
                }
                let _ = self.commands.send(ViewerControl::Idle(self.attention.idle));
                self.reconcile_pause();
                self.update_clipboard_preference();
            }
        }
    }

    unsafe fn disconnect(&mut self) {
        if !self.closing {
            self.closing = true;
            unsafe {
                let _ = KillTimer(Some(self.window), RETRY_TIMER);
                if self.retry.take().is_some() {
                    self.retry_panel.visible(false);
                }
                self.release();
            }
            self.connected = false;
            self.chrome.set_connected(false);
            self.chrome.enable_button(TOOL_DISPLAY, false);
            self.update_input_menu();
            self.refresh_status_mode();
            self.chrome.set_notice("");
            let _ = self.commands.send(ViewerCommand::Disconnect.into());
        }
    }

    unsafe fn session_event(&mut self, event: ViewerEvent) {
        self.chrome.protection.connected(&event);
        match event {
            ViewerEvent::Connected {
                application_only,
                name,
                device_id,
                can_control,
                stream,
                session_pause,
                live_settings,
                input_actions,
                relative_mouse,
                trackpad_gestures,
                clipboard_sync,
                remote_audio,
                type_text,
                desktop_actions,
                show_desktop,
                lock_screen_action,
                restart_system,
                shut_down_system,
                display_windows,
                host_platform,
                ..
            } => {
                if self.retry.take().is_some() {
                    unsafe {
                        let _ = KillTimer(Some(self.window), RETRY_TIMER);
                        self.retry_panel.visible(false);
                    }
                }
                self.annotations.begin(host_platform.as_deref());
                self.supports_quality = live_settings;
                self.confirmed_quality = Some(stream.settings);
                self.diagnostic.connected(stream, can_control, live_settings, remote_audio);
                self.name = name;
                self.connected = true;
                self.session_metrics.connected(Instant::now());
                self.chrome.set_session_metrics(self.session_metrics.sample(Instant::now()));
                unsafe { SetTimer(Some(self.window), METRICS_TIMER, 1000, None) };
                self.can_control = can_control;
                self.apps.catalog.connected(application_only, can_control, self.view_only);
                self.refresh_applications();
                self.display_windows = display_windows;
                self.display_host = device_id;
                self.needs_display_binding = self.display_window.is_some();
                self.session_tools = tools::Tools::default();
                self.session_tools.typing = type_text;
                self.session_tools.desktop = tools::DESKTOP.map(|(_, action, _)| match action {
                    RemoteDesktopAction::ShowDesktop => show_desktop,
                    RemoteDesktopAction::LockScreen => lock_screen_action,
                    RemoteDesktopAction::RestartSystem => restart_system,
                    RemoteDesktopAction::ShutDownSystem => shut_down_system,
                    _ => desktop_actions,
                });
                self.supports_pause = session_pause;
                self.supports_clipboard = clipboard_sync;
                self.supports_audio = remote_audio;
                self.audio_playing = false;
                self.audio_pending = remote_audio && self.audio_wanted;
                if self.audio_pending {
                    self.send(ViewerCommand::RemoteAudio(true));
                }
                self.update_clipboard_preference();
                self.supports_input_actions = input_actions;
                self.supports_gestures = trackpad_gestures;
                self.touchpad = Touchpad::open(self.window, trackpad_gestures).ok();
                self.relative_supported = relative_mouse;
                self.chrome.set_connected(true);
                self.chrome.enable_button(TOOL_MORE, !self.launch.temporary());
                self.chrome.set_stream(stream);
                self.update_input_menu();
                self.reconcile_pause();
                self.set_device_title(None);
                self.set_status(if !can_control {
                    L::no_control.text()
                } else if self.view_only {
                    L::view_hint.text()
                } else {
                    L::click_control.text()
                });
                unsafe {
                    self.draw();
                }
            }
            ViewerEvent::Stream { stream, error } => {
                let next = stream.canvas_generation.zip(stream.canvas_binding).map(|(generation, stream)| (generation.get(), stream));
                self.bound_canvas_size = next.map(|_| (stream.width as usize, stream.height as usize));
                if self.annotation_canvas != next {
                    self.release_contacts();
                    self.annotation_canvas = next;
                    self.annotations.clear();
                    self.marker_down = false;
                    unsafe { self.draw() };
                }
                self.confirmed_quality = Some(stream.settings);
                self.diagnostic.stream(stream);
                self.chrome.set_stream(stream);
                match error {
                    Some(error) => self.set_status(&L::quality_failed(error)),
                    None => {
                        // The host's ceiling can leave less than the menu entry names.
                        self.quality_limited = self.chosen_quality.take().and_then(|chosen| limited_quality(chosen, stream.settings));
                        let status = self.quality_limited.clone().unwrap_or_else(|| L::stream_limits(stream.settings));
                        self.set_status(&status);
                    }
                }
            }
            ViewerEvent::Displays { displays, selected, pending, error, revision, .. } => unsafe {
                let next = DisplayGeometry::selected(&displays, selected, revision);
                if self.displays.selected != next || pending.is_some() {
                    self.release();
                }
                if let Err(cause) = self.displays.update(&displays, next, pending.is_some(), self.display_windows, self.display_window.is_some()) {
                    log::warn!("could not update the display menu: {cause}");
                }
                let labels: Vec<String> =
                    displays.iter().enumerate().map(|(i, d)| if d.name.trim().is_empty() { L::display_number(i + 1) } else { d.name.clone() }).collect();
                let active_idx = selected.and_then(|id| displays.iter().position(|d| d.id == id)).unwrap_or(0);
                self.chrome.set_display_tabs(labels, active_idx);
                self.display_group.borrow_mut().insert(self.window.0 as isize, (self.display_window.map(|display| display.id).or(selected), pending));
                self.chrome.enable_button(TOOL_DISPLAY, !self.displays.ids.is_empty() && !self.displays.pending);
                if let Some(error) = error {
                    self.set_status(&L::display_failed(error));
                } else if pending.is_some() {
                    self.set_status(L::display_switching.text());
                } else if let Some(display) = displays.iter().find(|display| Some(display.id) == selected) {
                    self.set_device_title(Some(&display.name));
                    self.set_status(&L::display_viewing(display_label(display)));
                }
                self.draw();
            },
            ViewerEvent::GamepadAccess(revision) => {
                self.gamepad_access = revision;
                self.update_gamepad_timer();
            }
            ViewerEvent::GamepadFeedback(feedback) => {
                if self.can_forward_gamepads() {
                    self.gamepads.feedback(feedback, tokio::time::Instant::now(), gamepad::vibrate);
                }
            }
            ViewerEvent::ControlHandoff { available, requested, withdrawn } => {
                self.handoff_available = available;
                self.handoff_requested = requested;
                self.handoff_withdrawn = withdrawn;
                self.refresh_applications();
                self.update_drawer();
                self.update_input_menu();
            }
            ViewerEvent::Control(can_control) => {
                self.can_control = can_control;
                self.refresh_applications();
                self.update_drawer();
                if !can_control {
                    unsafe { self.release() };
                }
                self.set_status(if can_control { L::control_allowed.text() } else { L::control_disabled.text() });
                unsafe { self.draw() };
            }
            ViewerEvent::Paused { paused, error } => {
                let request = self.pending_pause.take();
                self.paused = paused;
                self.update_clipboard_preference();
                if paused && self.owns_input() {
                    unsafe { self.release() };
                }
                if let Some(error) = error {
                    self.set_status(&error);
                    if request != Some(self.attention.idle) {
                        self.reconcile_pause();
                    }
                } else {
                    self.set_status(if paused { L::paused.text() } else { L::bar_resumed.text() });
                    self.reconcile_pause();
                }
                unsafe { self.draw() };
            }
            ViewerEvent::Tool(event) => {
                self.chrome.drawer.observe(&event);
                if let quietdesk_core::session_tools::SessionToolEvent::Permissions { snapshot, .. } = &event {
                    let request = self.apps.catalog.permission(snapshot.permissions());
                    self.apply_application_request(request);
                }
                let chat_message =
                    matches!(event, quietdesk_core::session_tools::SessionToolEvent::Chat(quietdesk_core::session_chat::SessionChatEvent::Text(_)));
                if let Some(status) = self.extension_tools.apply(event) {
                    if chat_message {
                        self.set_status(if self.chrome.drawer.active.get() == Some(drawer::Tab::Chat) { "" } else { L::drawer_new_chat.text() });
                    } else {
                        self.set_status(&status);
                    }
                }
                if !self.extension_tools.allowed(SessionPermission::ANNOTATE) {
                    self.annotations.clear();
                    self.marking = false;
                    self.marker_down = false;
                }
                if !self.extension_tools.allowed(SessionPermission::TALK_TO_HOST) {
                    self.stop_talk();
                    self.voice_out = false;
                }
                if !self.extension_tools.allowed(SessionPermission::TALK_TO_VIEWER) && std::mem::take(&mut self.voice_in) {
                    self.send(ViewerCommand::ListenToVoice(false));
                }
                if (!self.pen.is_empty() && !self.precise_enabled(RemoteSurface::Pen))
                    || (!self.touches.is_empty() && !self.precise_enabled(RemoteSurface::Touch))
                {
                    unsafe { self.release() };
                }
                self.update_input_menu();
                self.chrome.set_recording_indicator(self.extension_tools.recording_indicator(true));
                unsafe {
                    self.layout_chrome();
                    self.draw();
                }
            }
            ViewerEvent::Cursor(state) => {
                let redraw = cursor_needs_paint(self.local_pointer, self.shown_cursor.as_deref(), &state);
                self.latest_cursor = state;
                if redraw {
                    request_paint(self.window);
                }
            }
            ViewerEvent::InputBlockedByElevatedWindow => self.set_status(L::input_blocked_elevated.text()),
            ViewerEvent::InputStatus(feedback) => {
                if self.uses_caps_actions() {
                    self.set_status(&feedback.message);
                }
            }
            ViewerEvent::InputActionTimeout => {
                if self.uses_caps_actions() {
                    self.set_status(L::keyboard_retry.text());
                }
            }
            ViewerEvent::RoundTrip(milliseconds) => {
                self.diagnostic.round_trip(milliseconds);
                self.chrome.set_latency(milliseconds);
            }
            ViewerEvent::MediaCommitted(_) => {}
            ViewerEvent::Annotation { stream, generation, points } => {
                if self.annotation_canvas == Some((generation, stream)) && self.extension_tools.allowed(SessionPermission::ANNOTATE) {
                    self.annotations.receive(points);
                    self.update_input_menu();
                    unsafe { self.draw() };
                }
            }
            ViewerEvent::Audio { enabled, pending, error } => {
                self.audio_playing = enabled;
                self.audio_pending = pending;
                if !pending {
                    self.audio_wanted = enabled;
                }
                self.update_input_menu();
                if let Some(error) = error {
                    self.set_status(&L::remote_audio_error(error));
                } else if pending {
                    self.set_status(if self.audio_wanted { L::remote_audio_starting.text() } else { L::remote_audio_ending.text() });
                } else {
                    self.set_status(if enabled { L::remote_audio_on.text() } else { L::remote_audio_off.text() });
                }
            }
            ViewerEvent::ClipboardStatus(status) => self.set_status(&status),
            ViewerEvent::ClipboardText(text) => match clipboard::set_text(&text) {
                Ok(()) => self.set_status(L::clipboard_received.text()),
                Err(error) => self.set_status(&error.to_string()),
            },
            ViewerEvent::TypeTextResult(result) => self.typing_result(result),
            ViewerEvent::DesktopAction(result) => self.desktop_result(result),
            ViewerEvent::SessionEffects { error: Some(error), .. } => {
                self.set_status(&L::effects_failed(error));
            }
            ViewerEvent::SessionEffects { .. } | ViewerEvent::SessionUnlock(_) => {}
        }
    }
}

unsafe extern "system" fn keyboard_hook(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    unsafe {
        let canvas = FOCUSED.get();
        if code == HC_ACTION as i32 && !canvas.is_null() {
            if !(*canvas).controlling() {
                return CallNextHookEx(None, code, wparam, lparam);
            }
            let key = &*(lparam.0 as *const KBDLLHOOKSTRUCT);
            if !(*canvas).forward_system_shortcuts && (*canvas).should_keep_system_shortcut_local(key.vkCode as u16) {
                (*canvas).release_for_local_system_shortcut();
                return CallNextHookEx(None, code, wparam, lparam);
            }
            let down = wparam.0 as u32 == WM_KEYDOWN || wparam.0 as u32 == WM_SYSKEYDOWN;
            if (*canvas).key(key.vkCode, key.scanCode & 0xFF, key.flags.0 & LLKHF_EXTENDED.0 != 0, down) {
                return LRESULT(1);
            }
        }
        CallNextHookEx(None, code, wparam, lparam)
    }
}

impl Canvas {
    fn should_keep_system_shortcut_local(&self, vk: u16) -> bool {
        if matches!(VIRTUAL_KEY(vk), VK_LWIN | VK_RWIN) {
            return true;
        }
        let win_down = unsafe { GetAsyncKeyState(i32::from(VK_LWIN.0)) < 0 || GetAsyncKeyState(i32::from(VK_RWIN.0)) < 0 };
        if win_down {
            return true;
        }
        let alt_down = self.held.contains(&(0x38, false)) || self.held.contains(&(0x38, true)) || unsafe { GetAsyncKeyState(i32::from(VK_MENU.0)) < 0 };
        let ctrl_down = self.held.contains(&(0x1D, false)) || self.held.contains(&(0x1D, true)) || unsafe { GetAsyncKeyState(i32::from(VK_CONTROL.0)) < 0 };
        alt_down && !ctrl_down && matches!(VIRTUAL_KEY(vk), VK_TAB | VK_ESCAPE | VIRTUAL_KEY(0x20))
    }

    fn release_for_local_system_shortcut(&mut self) {
        self.held.clear();
        self.translator.release_all();
        if self.connected {
            self.send(ViewerCommand::ReleaseInput);
        }
    }
}

/// Routes local toolbar navigation without consuming keystrokes while remote input is captured.
pub(super) unsafe fn dialog_message(message: &MSG) -> bool {
    if !matches!(message.message, WM_KEYDOWN | WM_SYSKEYDOWN) {
        return false;
    }
    let key = VIRTUAL_KEY(message.wParam.0 as u16);
    unsafe {
        let window = GetAncestor(message.hwnd, GA_ROOT);
        let mut class = [0; 32];
        let len = GetClassNameW(window, &mut class) as usize;
        if class.get(..len) != Some(CANVAS_CLASS.as_wide()) {
            return false;
        }
        let canvas = GetWindowLongPtrW(window, GWLP_USERDATA) as *mut Canvas;
        let Some(canvas) = canvas.as_mut() else { return false };
        if canvas.owns_input() {
            return false;
        }
        if canvas.chrome.drawer.composing(message.hwnd) {
            if key == VK_RETURN {
                if message.lParam.0 & (1 << 30) == 0 {
                    canvas.send_chat();
                }
                return true;
            }
            if !matches!(key, VK_ESCAPE | VK_TAB) {
                return false;
            }
        }
        if key == VK_ESCAPE && canvas.chrome.drawer.active.get().is_some() {
            if message.lParam.0 & (1 << 30) == 0 {
                canvas.dismiss_drawer();
            }
            return true;
        }
        if canvas.apps.catalog.visible() && (key == VK_ESCAPE || key == VK_RETURN && canvas.apps.focused(message.hwnd)) {
            if message.lParam.0 & (1 << 30) == 0 {
                canvas.choose_application(key == VK_ESCAPE);
            }
            return true;
        }
        if message.lParam.0 & (1 << 30) == 0 {
            let ctrl = GetKeyState(i32::from(VK_CONTROL.0)) < 0;
            let alt = GetKeyState(i32::from(VK_MENU.0)) < 0;
            let shift = GetKeyState(i32::from(VK_SHIFT.0)) < 0;
            if canvas.dispatch_viewer_shortcut(ctrl, alt, shift, key.0) {
                return true;
            }
        }
        if !matches!(key, VK_TAB | VK_F10 | VK_RETURN) {
            return false;
        }
        if message.hwnd != window {
            return IsDialogMessageW(window, message).as_bool();
        }
        if matches!(key, VK_TAB | VK_F10) {
            let reverse = key == VK_TAB && GetKeyState(i32::from(VK_SHIFT.0)) < 0;
            if let Ok(control) = GetNextDlgTabItem(window, None, reverse) {
                let _ = SetFocus(Some(control));
                return true;
            }
        }
        false
    }
}

unsafe fn toggle_full_screen(window: HWND, canvas: *mut Canvas) {
    use windows::Win32::Graphics::Gdi::{GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromWindow};
    unsafe {
        if let Some((style, placement)) = (*canvas).full_screen.take() {
            (*canvas).chrome.set_full_screen(false);
            SetWindowLongPtrW(window, GWL_STYLE, style.0 as isize);
            let _ = SetWindowPlacement(window, &placement);
            let _ = SetWindowPos(window, None, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED);
        } else {
            let style = WINDOW_STYLE(GetWindowLongPtrW(window, GWL_STYLE) as u32);
            let mut placement = WINDOWPLACEMENT { length: size_of::<WINDOWPLACEMENT>() as u32, ..Default::default() };
            let _ = GetWindowPlacement(window, &mut placement);
            let monitor = MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST);
            let mut info = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
            if !GetMonitorInfoW(monitor, &mut info).as_bool() {
                return;
            }
            (*canvas).full_screen = Some((style, placement));
            (*canvas).chrome.set_full_screen(true);
            SetWindowLongPtrW(window, GWL_STYLE, (style & !WS_OVERLAPPEDWINDOW).0 as isize);
            let area = info.rcMonitor;
            let _ = SetWindowPos(window, Some(HWND_TOP), area.left, area.top, area.right - area.left, area.bottom - area.top, SWP_FRAMECHANGED);
        }
        (*canvas).layout_chrome();
        (*canvas).draw();
    }
}

unsafe extern "system" fn window_procedure(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    unsafe {
        let canvas = GetWindowLongPtrW(window, GWLP_USERDATA) as *mut Canvas;
        if canvas.is_null() {
            return DefWindowProcW(window, message, wparam, lparam);
        }
        if message == WM_UNATTENDED_PIN {
            let mailbox = &(*canvas).mailbox;
            let pending = mailbox.pin_prompt.lock().unwrap().take();
            if !(*canvas).closing
                && let Some((incorrect, reply)) = pending
                && !reply.is_closed()
            {
                // The modal dialog runs a nested message loop. The canvas may close while it is open.
                if let Some(pin) = unattended_pin::request(window, incorrect) {
                    let _ = reply.send(pin);
                }
            }
            return LRESULT(0);
        }
        if message == WM_COMMAND {
            let id = wparam.0 & 0xFFFF;
            if (*canvas).apps.command(id, wparam.0 >> 16) {
                (*canvas).choose_application(false);
                return LRESULT(0);
            }
            if drawer::command(window, canvas, id, HWND(lparam.0 as _)) {
                return LRESULT(0);
            }
            (*canvas).stop_talk();
            if id == TOOL_DEVICE {
                protection::show(window, POINT { x: (*canvas).chrome.theme.scale(8), y: (*canvas).chrome.bar_bottom() });
                return LRESULT(0);
            }
            if id == TOOL_ROUTE {
                if (*canvas).owns_input() {
                    (*canvas).release();
                }
                if (*canvas).chrome.drawer.active.get().is_some() && (*canvas).viewport().is_some_and(|v| v.right < (*canvas).chrome.theme.scale(300)) {
                    (*canvas).dismiss_drawer();
                    if (*canvas).chrome.drawer.active.get().is_some() {
                        return LRESULT(0);
                    }
                }
                (*canvas).chrome.toggle_network_popover();
                (*canvas).draw();
                return LRESULT(0);
            }
            (*canvas).chrome.close_network_popover();
            if matches!(id, drawer::SYSTEM | TOOL_SOUND) {
                (*canvas).update_input_menu();
                (*canvas).refresh_tools();
                if (*canvas).professional_quality {
                    (*canvas).update_quality_menu();
                }
            }
            if id == MENU_SCREENSHOT {
                screenshot::choose_destination(window, canvas);
                return LRESULT(0);
            }
            if matches!(id, MENU_TALK | MENU_LISTEN) {
                let current = &mut *canvas;
                if id == MENU_TALK && current.extension_tools.allowed(SessionPermission::TALK_TO_HOST) {
                    current.voice_out = !current.voice_out;
                    current.stop_talk();
                    current.set_status(if current.voice_out { L::talk_key.text() } else { L::muted_here.text() });
                } else if id == MENU_LISTEN && current.extension_tools.allowed(SessionPermission::TALK_TO_VIEWER) {
                    current.voice_in = !current.voice_in;
                    current.send(ViewerCommand::ListenToVoice(current.voice_in));
                    current.set_status(if current.voice_in { L::listening_on.text() } else { L::listening_off.text() });
                }
                return LRESULT(0);
            }
            if matches!(id, MENU_REQUEST_CONTROL | MENU_WITHDRAW_CONTROL) {
                let current = &mut *canvas;
                if current.handoff_available && current.connected && current.current_generation() && !current.closing {
                    let request = id == MENU_REQUEST_CONTROL;
                    if request {
                        current.set_status(L::handoff_wait.text());
                    } else {
                        current.handoff_withdrawn = true;
                        current.release();
                        current.refresh_applications();
                        current.set_status(L::handoff_withdrawn.text());
                    }
                    current.send(ViewerCommand::ControlHandoff { request });
                }
                return LRESULT(0);
            }
            if matches!(id, MENU_ANNOTATE | MENU_CLEAR_ANNOTATION) {
                let current = &mut *canvas;
                if current.annotation_target().is_some() {
                    if id == MENU_ANNOTATE {
                        current.release();
                        current.marking = !current.marking;
                        current.set_status(if current.marking { L::marking_hint.text() } else { L::marking_done.text() });
                    } else {
                        current.mark(SurfaceAction::Clear, None);
                    }
                }
                return LRESULT(0);
            }
            if id == MENU_PDF_PRINT {
                let current = &mut *canvas;
                if current.connected
                    && current.current_generation()
                    && !current.closing
                    && let Some(event) = current.pdf_print.take()
                {
                    current.release();
                    current.chrome.set_pdf_print(None);
                    if let PrintEvent::Receiving { id } = event {
                        current.send(ViewerCommand::CancelPdfPrint(id));
                    } else {
                        super::pdf_print::open(event);
                    }
                }
                return LRESULT(0);
            }
            if tools::command(window, canvas, id) {
                return LRESULT(0);
            }
            if id == MENU_FULL_SCREEN {
                toggle_full_screen(window, canvas);
                return LRESULT(0);
            }
            if id == MENU_PIN_TOOLBAR {
                (*canvas).chrome.toggle_full_screen_pin();
                (*canvas).layout_chrome();
                (*canvas).draw();
                return LRESULT(0);
            }
            if lparam.0 != 0
                && let Some(popup) = (*canvas).chrome.popup(id, &(*canvas).displays.popup)
            {
                if (*canvas).owns_input() {
                    (*canvas).release();
                    (*canvas).draw();
                }
                if id == TOOL_DISPLAY {
                    let canvas = &*canvas;
                    for (index, &display) in canvas.displays.ids.iter().enumerate() {
                        let selectable = canvas.display_window.is_none() && !canvas.display_in_another_window(display);
                        let flags = |enabled| MF_BYCOMMAND | if enabled { MF_ENABLED } else { MF_GRAYED };
                        let _ = EnableMenuItem(popup.0, (MENU_DISPLAY + index) as u32, flags(selectable));
                        if canvas.display_windows && canvas.displays.selected.is_some_and(|selected| selected.id != display) {
                            let _ = EnableMenuItem(popup.0, (MENU_DISPLAY_WINDOW + index) as u32, flags(canvas.can_open_display(display)));
                        }
                    }
                }
                // Tracking a popup pumps window messages, including a possible session end or display-list change.
                let generation = (*canvas).generation;
                let topology = (*canvas).displays.popup.clone();
                let mailbox = (*canvas).mailbox.clone();
                let command = popup.track(window, HWND(lparam.0 as _));
                let current = GetWindowLongPtrW(window, GWLP_USERDATA) as *const Canvas;
                if let Some(command) = command
                    && std::ptr::eq(current, canvas)
                    && Arc::ptr_eq(&(*current).mailbox, &mailbox)
                    && (*current).generation == generation
                    && (*current).current_generation()
                    && !(*current).closing
                    && (id != TOOL_DISPLAY || Rc::ptr_eq(&topology, &(*current).displays.popup))
                {
                    SendMessageW(window, WM_COMMAND, Some(WPARAM(command)), None);
                }
                return LRESULT(0);
            }
        }
        if message == WM_DPICHANGED {
            (*canvas).chrome.set_dpi(wparam.0 as u16 as u32);
            (*canvas).retry_panel.apply_font(&(*canvas).chrome);
            if (*canvas).full_screen.is_none() {
                let rect = &*(lparam.0 as *const RECT);
                let _ = SetWindowPos(window, None, rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top, SWP_NOZORDER | SWP_NOACTIVATE);
            }
            (*canvas).layout_chrome();
            (*canvas).draw();
            return LRESULT(0);
        }
        let canvas = &mut *canvas;
        if matches!(message, WM_MOUSEMOVE | WM_POINTERUPDATE) {
            canvas.paint_if_overdue();
        }
        if message == WM_LBUTTONDOWN {
            let mut client = RECT::default();
            let _ = GetClientRect(window, &mut client);
            let viewport = canvas.chrome.viewport(client, canvas.full_screen.is_some());
            let (x, y) = point(lparam);
            if let Some(action) = canvas.chrome.hit_test_topbar(client, viewport, POINT { x, y }) {
                match action {
                    chrome::TopBarAction::ToggleHud => {
                        let next = !canvas.chrome.hud_visible();
                        canvas.chrome.set_hud_visible(next);
                        if IsWindow(Some(canvas.owner)).as_bool() {
                            let _ = PostMessageW(Some(canvas.owner), WM_HUD_PREFERENCE, WPARAM(usize::from(next)), LPARAM(0));
                        }
                        canvas.draw();
                    }
                    chrome::TopBarAction::SelectRelay => {
                        relays::show(window, POINT { x, y });
                    }
                    chrome::TopBarAction::ConsumePopover => {}
                    chrome::TopBarAction::DismissPopover => {
                        canvas.chrome.close_network_popover();
                        canvas.draw();
                    }
                }
                return LRESULT(0);
            }
        }
        match message {
            WM_PAINT => {
                let _ = ValidateRect(Some(window), None);
                canvas.draw();
            }
            WM_ERASEBKGND => return LRESULT(1),
            WM_DRAWITEM if lparam.0 != 0 => {
                let item = &*(lparam.0 as *const DRAWITEMSTRUCT);
                if canvas.chrome.draw_button(item) {
                    return LRESULT(1);
                }
                if [canvas.retry_panel.retry, canvas.retry_panel.cancel].contains(&item.hwndItem) {
                    let kind = if item.hwndItem == canvas.retry_panel.retry { ButtonKind::Primary } else { ButtonKind::Secondary };
                    canvas.chrome.theme.draw_button(item, kind);
                    return LRESULT(1);
                }
            }
            WM_CTLCOLOREDIT | WM_CTLCOLORLISTBOX | WM_CTLCOLORSTATIC => {
                let control = HWND(lparam.0 as _);
                let hdc = HDC(wparam.0 as _);
                if let Some(brush) = canvas.chrome.drawer.colors(&canvas.chrome.theme, control, hdc) {
                    return LRESULT(brush.0 as isize);
                }
                if let Some(brush) = canvas.chrome.status_colors(control, hdc) {
                    return LRESULT(brush.0 as isize);
                }
                if control == canvas.retry_panel.status || control == canvas.retry_panel.detail {
                    let tone = if control == canvas.retry_panel.status { TextTone::Ink } else { TextTone::Secondary };
                    let brush = canvas.chrome.theme.control_colors(hdc, Surface::Card, tone);
                    return LRESULT(brush.0 as isize);
                }
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_GETMINMAXINFO if canvas.full_screen.is_none() && lparam.0 != 0 => {
                let limits = &mut *(lparam.0 as *mut MINMAXINFO);
                let (mut frame, mut client) = (RECT::default(), RECT::default());
                let _ = GetWindowRect(window, &mut frame);
                let _ = GetClientRect(window, &mut client);
                // On a small monitor a second row is preferable to resizing
                // past the screen edge. Fullscreen uses the monitor bounds.
                let toolbar = canvas.chrome.compact_width() + (frame.right - frame.left) - client.right;
                limits.ptMinTrackSize.x = limits.ptMinTrackSize.x.max(canvas.chrome.theme.scale(600)).max(toolbar);
                limits.ptMinTrackSize.y = limits.ptMinTrackSize.y.max(canvas.chrome.theme.scale(320));
                if let Some(area) = super::window_geometry::work_area(&frame) {
                    limits.ptMinTrackSize.x = limits.ptMinTrackSize.x.min(area.right - area.left);
                    limits.ptMinTrackSize.y = limits.ptMinTrackSize.y.min(area.bottom - area.top);
                }
            }
            WM_SETTINGCHANGE | WM_SYSCOLORCHANGE | WM_THEMECHANGED => {
                canvas.chrome.refresh_palette(window);
                canvas.draw();
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_ID_SECRET_PROMPT if !canvas.closing => {
                let _ = PostMessageW(Some(canvas.owner), WM_ID_SECRET_REQUIRED, WPARAM(window.0 as usize), LPARAM(0));
            }
            WM_SESSION_EVENT => {
                let Ok(events) = canvas.mailbox.events.take() else {
                    if !canvas.closing {
                        canvas.disconnect();
                        MessageBoxW(Some(window), L::inbox_overflow.wide(), w!("QuietDesk"), MB_OK | MB_ICONWARNING);
                    }
                    return LRESULT(0);
                };
                if !canvas.closing {
                    for event in events {
                        match event {
                            Notice::Application(event) if canvas.current_generation() => canvas.application_event(*event),
                            Notice::Session(event) if canvas.current_generation() => canvas.session_event(event),
                            Notice::RecoverDecoder(receipt) if canvas.current_generation() => canvas.send(ViewerCommand::DecoderFailed(receipt)),
                            Notice::Effects(reply) if canvas.current_generation() => canvas.effects_result(reply),
                            Notice::Print(event) if canvas.current_generation() => canvas.pdf_print_event(event),
                            Notice::RelayPicker(picker) if canvas.current_generation() => canvas.chrome.picker = Some(picker),
                            Notice::Link(link) if canvas.current_generation() => {
                                canvas.chrome.link = *link;
                                canvas.chrome.refresh_link();
                            }
                            Notice::DirectMedia(direct) if canvas.current_generation() => {
                                canvas.chrome.link.peer_direct(direct);
                                canvas.chrome.refresh_link();
                            }
                            Notice::LinkMetrics(when, metrics) if canvas.current_generation() => {
                                canvas.chrome.link.sample(when, metrics);
                                canvas.chrome.refresh_link();
                            }
                            Notice::Usage(usage, warning) if canvas.current_generation() => {
                                canvas.chrome.link.usage(usage, warning);
                                canvas.chrome.refresh_link();
                                if warning {
                                    canvas.set_status(L::route_last.text());
                                }
                            }
                            Notice::AccountTools(route) if canvas.current_generation() => {
                                canvas.tools = route;
                            }
                            Notice::QualitySelection(scenario, applied) if canvas.current_generation() => {
                                canvas.quality_pending = false;
                                if applied {
                                    let message = scenario
                                        .and_then(|selected| PROFESSIONAL_QUALITY.iter().find(|&&(_, item)| item == selected))
                                        .map(|(title, _)| L::scenario_applied(title.text()))
                                        .or_else(|| canvas.quality_limited.take())
                                        .unwrap_or_else(|| L::quality_confirmed.text().into());
                                    canvas.set_status(&message);
                                } else {
                                    canvas.set_status(L::quality_kept.text());
                                }
                            }
                            Notice::AudioLayout(layout) if canvas.current_generation() => canvas.audio_layout = layout,
                            Notice::Session(_)
                            | Notice::RecoverDecoder(_)
                            | Notice::Application(_)
                            | Notice::Effects(_)
                            | Notice::Print(_)
                            | Notice::RelayPicker(_)
                            | Notice::Link(_)
                            | Notice::LinkMetrics(..)
                            | Notice::Usage(..)
                            | Notice::DirectMedia(_)
                            | Notice::AccountTools(_)
                            | Notice::QualitySelection(..)
                            | Notice::AudioLayout(_) => {}
                            Notice::Retry { status, serial, generation } => {
                                canvas.generation = generation;
                                canvas.retry_event(status, serial);
                            }
                        }
                    }
                    canvas.paint_if_overdue();
                }
            }
            WM_SESSION_ENDED => {
                let Some(end) = canvas.mailbox.ended.lock().unwrap().take() else { return LRESULT(0) };
                canvas.diagnostic.ended(!end.local_stop && !end.host_ended);
                canvas.connected = false;
                canvas.pdf_print = None;
                canvas.chrome.set_pdf_print(None);
                canvas.gamepad_access = None;
                canvas.update_gamepad_timer();
                canvas.release();
                if !canvas.closing && !end.local_stop {
                    canvas.closing = true;
                    let _ = KillTimer(Some(window), RETRY_TIMER);
                    canvas.retry_panel.visible(false);
                    let reason = match end.access_problem {
                        Some(quietdesk_core::error::AccessProblem::Denied) => L::connection_denied.text(),
                        Some(quietdesk_core::error::AccessProblem::BadSecret) => L::bad_secret.text(),
                        None if end.host_ended && end.reason == quietdesk_core::messages::HOST_ENDED_REASON => L::host_ended.text(),
                        None => super::localization::connection_error(&end.reason),
                    };
                    canvas.set_status(reason);
                    *canvas.mailbox.frame.lock().unwrap() = Frame::default();
                    canvas.discard_picture();
                    canvas.gpu_target = None;
                    canvas.draw();
                    let detail = canvas.session_tools.unconfirmed_on_disconnect().map_or_else(|| reason.to_owned(), |tool| L::no_confirmation(reason, tool));
                    let text = wide(&detail);
                    MessageBoxW(Some(window), PCWSTR(text.as_ptr()), w!("QuietDesk"), MB_OK | MB_ICONINFORMATION);
                }
                let _ = DestroyWindow(window);
            }
            WM_SIZE => {
                if !canvas.pen.is_empty()
                    || !canvas.touches.is_empty()
                    || canvas.relative_mouse.is_some()
                    || canvas.touchpad.as_ref().is_some_and(Touchpad::active)
                    || canvas.touch_gestures.active()
                {
                    canvas.release();
                }
                canvas.update_attention(GetForegroundWindow() == window, IsWindowVisible(window).as_bool(), wparam.0 as u32 == SIZE_MINIMIZED);
                if let Some(pad) = &canvas.touchpad {
                    let _ = pad.resize();
                }
                canvas.layout_chrome();
                canvas.draw();
            }
            WM_ACTIVATEAPP if wparam.0 == 0 && canvas.screenshot_pending => {
                canvas.mailbox.screenshot.lock().unwrap().invalidate();
            }
            WM_ACTIVATE => {
                let next = HWND(lparam.0 as _);
                if canvas.screenshot_pending && (wparam.0 & 0xffff) as u32 == WA_INACTIVE && !next.is_invalid() && GetAncestor(next, GA_ROOTOWNER) != window {
                    canvas.mailbox.screenshot.lock().unwrap().invalidate();
                }
                if (wparam.0 & 0xffff) as u32 == WA_INACTIVE && (canvas.relative_mouse.is_some() || (canvas.gamepad_runtime.is_some() && canvas.owns_input())) {
                    canvas.release();
                }
                canvas.update_attention((wparam.0 & 0xffff) as u32 != WA_INACTIVE, IsWindowVisible(window).as_bool(), IsIconic(window).as_bool());
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_SHOWWINDOW => {
                canvas.update_attention(GetForegroundWindow() == window, wparam.0 != 0, IsIconic(window).as_bool());
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_SETFOCUS => {
                canvas.capture_keyboard();
                canvas.draw();
            }
            WM_KILLFOCUS => {
                canvas.stop_talk();
                canvas.release();
                canvas.draw();
            }
            WM_POINTERCAPTURECHANGED if canvas.pen.iter().chain(&canvas.touches).any(|(id, _)| *id == u32::from(wparam.0 as u16)) => {
                canvas.release();
            }
            WM_CAPTURECHANGED if canvas.marker_down || !canvas.translator.pressed_buttons().is_empty() => {
                canvas.release();
                canvas.draw();
            }
            WM_SETCURSOR if (lparam.0 & 0xFFFF) as u32 == HTCLIENT => {
                let owned = canvas.local_pointer;
                let updated = canvas.update_pointer();
                if owned != canvas.local_pointer && canvas.independent() {
                    canvas.draw();
                }
                return if updated { LRESULT(1) } else { DefWindowProcW(window, message, wparam, lparam) };
            }
            WM_MOUSELEAVE => {
                canvas.draw();
            }
            DM_POINTERHITTEST if canvas.controlling() && canvas.owns_input() => {
                if let Some(anchor) = canvas.pointer_in_client().and_then(|(x, y)| canvas.fraction(x, y)).filter(|p| Canvas::inside_picture(*p))
                    && let Some(pad) = &mut canvas.touchpad
                    && pad.hit(wparam.0 as u16 as u32, anchor)
                {
                    if SetTimer(Some(window), TOUCHPAD_TIMER, 12, None) == 0 {
                        pad.reset();
                        return DefWindowProcW(window, message, wparam, lparam);
                    }
                } else {
                    return DefWindowProcW(window, message, wparam, lparam);
                }
            }
            WM_TIMER if wparam.0 == TOUCHPAD_TIMER => {
                if !canvas.controlling() || !canvas.owns_input() {
                    canvas.release();
                    return LRESULT(0);
                }
                let Some(pad) = &mut canvas.touchpad else { return LRESULT(0) };
                let anchor = pad.anchor;
                match pad.poll(GetDpiForWindow(window)) {
                    Ok((motions, active)) => {
                        if !active {
                            let _ = KillTimer(Some(window), TOUCHPAD_TIMER);
                        }
                        for motion in motions {
                            if let Some(input) = motion.input(&canvas.translator, anchor) {
                                canvas.flush_move();
                                canvas.send(ViewerCommand::Input(input));
                            }
                        }
                    }
                    Err(_) => {
                        canvas.release();
                        canvas.touchpad = None;
                    }
                }
            }
            WM_GESTURENOTIFY if canvas.supports_gestures && canvas.controlling() && canvas.owns_input() => {
                TouchGestures::configure(window);
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_GESTURE if canvas.supports_gestures && canvas.controlling() && canvas.owns_input() => {
                let handle = windows::Win32::UI::Input::Touch::HGESTUREINFO(lparam.0 as _);
                let Some((motion, mut point)) = canvas.touch_gestures.read(handle) else { return DefWindowProcW(window, message, wparam, lparam) };
                if ScreenToClient(window, &mut point).as_bool()
                    && let Some(anchor) = canvas.fraction(point.x, point.y).filter(|p| Canvas::inside_picture(*p))
                    && let Some(input) = motion.input(&canvas.translator, anchor)
                {
                    canvas.flush_move();
                    canvas.send(ViewerCommand::Input(input));
                } else {
                    canvas.release();
                }
            }
            WM_INPUT => {
                if canvas.controlling()
                    && canvas.owns_input()
                    && wparam.0 as u32 == RIM_INPUT
                    && let Some((dx, dy)) = canvas.relative_mouse.as_ref().and_then(|mouse| mouse.delta(HRAWINPUT(lparam.0 as _)))
                    && let Some((_, _, width, height)) = canvas.picture()
                    && let Some((_, video_w, video_h)) = &canvas.bitmap
                {
                    let (desktop_width, desktop_height) = DisplayGeometry::pointer_size(canvas.presented_display, (*video_w, *video_h));
                    canvas
                        .pace_move(PendingMove::relative(f64::from(dx) * desktop_width / f64::from(width), f64::from(dy) * desktop_height / f64::from(height)));
                }
                canvas.paint_if_overdue();
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_POINTERDOWN | WM_POINTERUP | WM_POINTERUPDATE => {
                if canvas.pointer(message, u32::from(wparam.0 as u16)) {
                    return LRESULT(0);
                }
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_TIMER if wparam.0 == GAMEPAD_TIMER => canvas.poll_gamepads(),
            WM_TIMER if wparam.0 == MAILBOX_TIMER => {
                if canvas.mailbox.missed_end.swap(false, Ordering::AcqRel) {
                    if !canvas.mailbox.post(WM_SESSION_ENDED) {
                        canvas.mailbox.missed_end.store(true, Ordering::Release);
                    }
                } else if !canvas.closing && canvas.mailbox.events.stranded() {
                    canvas.mailbox.post(WM_SESSION_EVENT);
                }
            }
            WM_TIMER if wparam.0 == METRICS_TIMER => canvas.update_session_metrics(),
            WM_TIMER if wparam.0 == CONTACT_TIMER => canvas.contact_heartbeat(),
            WM_MOVE | WM_ENTERSIZEMOVE | WM_ENTERMENULOOP | WM_CANCELMODE
                if canvas.relative_mouse.is_some() || !canvas.pen.is_empty() || !canvas.touches.is_empty() =>
            {
                canvas.release();
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_LBUTTONDOWN if canvas.marking => {
                if canvas.annotation_target().is_some() {
                    let _ = SetFocus(Some(window));
                    SetCapture(window);
                    canvas.marker_down = true;
                    canvas.mark(SurfaceAction::Points, Some(point(lparam)));
                }
                return LRESULT(0);
            }
            WM_LBUTTONUP if canvas.marking => {
                canvas.marker_down = false;
                if GetCapture() == window {
                    let _ = ReleaseCapture();
                }
                return LRESULT(0);
            }
            WM_MOUSEMOVE if canvas.marking => {
                if canvas.marker_down && GetCapture() == window {
                    canvas.mark(SurfaceAction::Points, Some(point(lparam)));
                }
                return LRESULT(0);
            }
            WM_MOUSEMOVE => {
                let (x, y) = point(lparam);
                if canvas.full_screen.is_some() {
                    if canvas.chrome.update_full_screen_hover(y) {
                        canvas.layout_chrome();
                        canvas.draw();
                    }
                    if canvas.chrome.point_in_full_screen_dock(x, y) {
                        return LRESULT(0);
                    }
                }
                if canvas.independent() {
                    let _ = TrackMouseEvent(&mut TRACKMOUSEEVENT {
                        cbSize: size_of::<TRACKMOUSEEVENT>() as u32,
                        dwFlags: TME_LEAVE,
                        hwndTrack: window,
                        dwHoverTime: 0,
                    });
                    let owned = canvas.local_pointer;
                    canvas.update_pointer();
                    if owned != canvas.local_pointer {
                        canvas.draw();
                    }
                }
                if !canvas.controlling() || !canvas.owns_input() || canvas.relative_mouse.is_some() {
                    return LRESULT(0);
                }
                if let Some(position) = canvas.fraction(x, y) {
                    if !Canvas::inside_picture(position) && GetCapture() != window {
                        return LRESULT(0);
                    }
                    canvas.pace_move(PendingMove::Absolute(position.0, position.1));
                }
            }
            WM_TIMER if wparam.0 == MOVE_TIMER => {
                let _ = KillTimer(Some(window), MOVE_TIMER);
                canvas.send_pending_move(false);
            }
            WM_TIMER if wparam.0 == RETRY_TIMER && !canvas.closing => canvas.update_retry_title(),
            WM_TIMER if wparam.0 == IDLE_TIMER => {
                canvas.update_attention(GetForegroundWindow() == window, IsWindowVisible(window).as_bool(), IsIconic(window).as_bool());
            }
            WM_LBUTTONDOWN | WM_LBUTTONUP | WM_RBUTTONDOWN | WM_RBUTTONUP | WM_MBUTTONDOWN | WM_MBUTTONUP | WM_XBUTTONDOWN | WM_XBUTTONUP
                if canvas.controlling() && !canvas.marking =>
            {
                let down = matches!(message, WM_LBUTTONDOWN | WM_RBUTTONDOWN | WM_MBUTTONDOWN | WM_XBUTTONDOWN);
                let dispatched = GetTickCount64();
                let pressed_at = message_timestamp(GetMessageTime() as u32, dispatched);
                let (x, y) = point(lparam);
                let button = match message {
                    WM_LBUTTONDOWN | WM_LBUTTONUP => 0,
                    WM_RBUTTONDOWN | WM_RBUTTONUP => 1,
                    WM_MBUTTONDOWN | WM_MBUTTONUP => 2,
                    _ => 2 + ((wparam.0 >> 16) & 0xFFFF) as i64,
                };
                if !down && !canvas.translator.pressed_buttons().contains(&button) {
                    return LRESULT(0);
                }
                let Some(position) = canvas.fraction(x, y) else {
                    if !down {
                        canvas.release();
                    }
                    return LRESULT(0);
                };
                if !Canvas::accepts_pointer(position, canvas.chrome.point_in_full_screen_dock(x, y), !down) {
                    return LRESULT(0);
                }
                if down {
                    let _ = SetFocus(Some(window));
                    canvas.capture_keyboard();
                    if !canvas.owns_input() {
                        return LRESULT(0);
                    }
                }
                canvas.flush_move();
                canvas.draw_stats.button(Duration::from_millis(dispatched).saturating_sub(pressed_at));
                let input = canvas.translator.button(button, down, position.0, position.1, pressed_at, (x, y));
                canvas.send(ViewerCommand::Input(input));
                if down {
                    SetCapture(window);
                } else if canvas.translator.pressed_buttons().is_empty() {
                    let _ = ReleaseCapture();
                }
            }
            WM_MOUSEWHEEL | WM_MOUSEHWHEEL if canvas.controlling() && canvas.owns_input() => {
                let notches = f64::from(((wparam.0 >> 16) & 0xFFFF) as i16) / 120.0;
                let (x, y) = point(lparam);
                let mut position = POINT { x, y };
                if !ScreenToClient(window, &mut position).as_bool() {
                    return LRESULT(0);
                }
                if let Some((fraction_x, fraction_y)) = canvas.fraction(position.x, position.y) {
                    if !Canvas::accepts_pointer((fraction_x, fraction_y), canvas.chrome.point_in_full_screen_dock(position.x, position.y), false) {
                        return LRESULT(0);
                    }
                    canvas.flush_move();
                    let (vertical, horizontal) = if message == WM_MOUSEWHEEL { (notches, 0.0) } else { (0.0, notches) };
                    canvas.send(ViewerCommand::Input(canvas.translator.wheel(vertical, horizontal, fraction_x, fraction_y)));
                }
                canvas.paint_if_overdue();
            }
            // Without the hook, keys still arrive as messages, minus the ones Windows keeps.
            WM_KEYDOWN | WM_KEYUP if canvas.hook.is_none() && wparam.0 == usize::from(VK_F8.0) && canvas.voice_out => {
                if canvas.talk_key(message == WM_KEYDOWN, lparam.0 & (1 << 30) != 0) {
                    return LRESULT(0);
                }
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_KEYDOWN | WM_SYSKEYDOWN | WM_KEYUP | WM_SYSKEYUP if canvas.hook.is_none() && canvas.controlling() && canvas.owns_input() => {
                let down = matches!(message, WM_KEYDOWN | WM_SYSKEYDOWN);
                if !canvas.key(wparam.0 as u32, ((lparam.0 >> 16) & 0xFF) as u32, lparam.0 & (1 << 24) != 0, down) {
                    return DefWindowProcW(window, message, wparam, lparam);
                }
            }
            WM_COMMAND => match wparam.0 & 0xFFFF {
                MENU_RELEASE if canvas.connected => {
                    canvas.release();
                    canvas.set_status(L::click_resume.text());
                    canvas.draw();
                }
                MENU_REMOTE_AUDIO if canvas.connected && canvas.current_generation() && canvas.supports_audio && !canvas.audio_pending && !canvas.closing => {
                    if canvas.owns_input() {
                        canvas.release();
                    }
                    canvas.audio_wanted = !canvas.audio_wanted;
                    canvas.audio_pending = true;
                    canvas.update_input_menu();
                    canvas.send(ViewerCommand::RemoteAudio(canvas.audio_wanted));
                }
                MENU_GAMEPAD if canvas.gamepad_access.is_some() && canvas.current_generation() => {
                    canvas.gamepad_enabled = !canvas.gamepad_enabled;
                    canvas.update_gamepad_timer();
                }
                MENU_RELATIVE_MOUSE if canvas.connected && canvas.current_generation() && canvas.relative_supported && !canvas.closing => {
                    canvas.release();
                    canvas.relative_enabled = !canvas.relative_enabled;
                    canvas.update_input_menu();
                    canvas.capture_keyboard();
                    if canvas.relative_enabled && canvas.relative_mouse.is_none() {
                        canvas.set_status(L::mouse_lock_hint.text());
                    }
                }
                MENU_VIEW_ONLY if canvas.connected && canvas.can_control && !canvas.closing => {
                    canvas.release();
                    canvas.view_only = !canvas.view_only;
                    canvas.refresh_applications();
                    canvas.update_input_menu();
                    canvas.set_status(if canvas.view_only { L::view_changed.text() } else { L::click_control.text() });
                    canvas.draw();
                }
                MENU_CAPS_ACTIONS if canvas.connected && canvas.current_generation() && canvas.supports_input_actions && !canvas.closing => {
                    canvas.release();
                    canvas.caps_forwarding = !canvas.caps_forwarding;
                    canvas.update_input_menu();
                    SendMessageW(canvas.owner, WM_CAPS_PREFERENCE, Some(WPARAM(usize::from(canvas.caps_forwarding))), None);
                    canvas.capture_keyboard();
                }
                MENU_AUTO_CLIPBOARD if canvas.connected && canvas.supports_clipboard && !canvas.closing => {
                    canvas.mailbox.clipboard_enabled.fetch_xor(true, Ordering::Relaxed);
                    canvas.update_input_menu();
                    canvas.update_clipboard_preference();
                }
                MENU_SEND_CLIPBOARD if canvas.connected && canvas.current_generation() && !canvas.closing => match clipboard::text() {
                    Some(text) => canvas.send(ViewerCommand::SendClipboard(text)),
                    None => canvas.set_status(L::clipboard_empty.text()),
                },
                MENU_REQUEST_CLIPBOARD if canvas.connected && !canvas.closing => canvas.send(ViewerCommand::RequestClipboard),
                MENU_PORT_MAPPING => {
                    if let Some(route) = canvas.account_tools().cloned() {
                        canvas.release();
                        canvas.mailbox.records.lock().unwrap().pending.push_back(RecordUpdate::Mapping(Box::new(route)));
                        canvas.mailbox.records_ready();
                    }
                }
                RETRY_NOW if matches!(canvas.retry, Some(RetryStatus::Waiting { .. })) && !canvas.closing => {
                    let _ = canvas.commands.send(ViewerControl::RetryNow);
                }
                CANCEL_RETRY | MENU_DISCONNECT => canvas.disconnect(),
                id @ (MENU_DISPLAY_PREVIEWS | MENU_DISPLAY_STITCHED) if canvas.connected && canvas.current_generation() && !canvas.closing => {
                    canvas.release();
                    if let Err(error) = display_overview::open(window, id == MENU_DISPLAY_STITCHED) {
                        canvas.set_status(&L::display_open_failed(error));
                    }
                }
                id if (MENU_DISPLAY_WINDOW..MENU_DISPLAY_WINDOW + quietdesk_core::display::MAX_DISPLAYS).contains(&id) => {
                    if let Some(&target) = canvas.displays.ids.get(id - MENU_DISPLAY_WINDOW) {
                        let _ = PostMessageW(Some(canvas.owner), WM_CANVAS_OPEN_DISPLAY, WPARAM(window.0 as usize), LPARAM(target as isize));
                    }
                }
                id if (MENU_DISPLAY..MENU_DISPLAY + quietdesk_core::display::MAX_DISPLAYS).contains(&id)
                    && canvas.display_window.is_none()
                    && canvas.connected
                    && canvas.current_generation()
                    && !canvas.closing
                    && !canvas.displays.pending =>
                {
                    if let Some(&target) = canvas.displays.ids.get(id - MENU_DISPLAY)
                        && Some(target) != canvas.displays.selected.map(|display| display.id)
                        && !canvas.display_in_another_window(target)
                    {
                        canvas.release();
                        canvas.mailbox.screenshot.lock().unwrap().invalidate();
                        canvas.displays.pending = true;
                        canvas.needs_display_binding = canvas.display_windows;
                        canvas.display_group.borrow_mut().insert(window.0 as isize, (canvas.displays.selected.map(|d| d.id), Some(target)));
                        canvas.chrome.enable_button(TOOL_DISPLAY, false);
                        canvas.send(ViewerCommand::SelectDisplay(target));
                    }
                }
                id if canvas.connected
                    && !canvas.closing
                    && canvas.professional_quality
                    && canvas.supports_quality
                    && !canvas.quality_pending
                    && (MENU_SCENARIO..MENU_SCENARIO + PROFESSIONAL_QUALITY.len()).contains(&id) =>
                {
                    canvas.choose_quality(ViewerCommand::VideoScenario(PROFESSIONAL_QUALITY[id - MENU_SCENARIO].1));
                }
                id if canvas.connected
                    && !canvas.closing
                    && (!canvas.professional_quality || canvas.supports_quality && !canvas.quality_pending)
                    && (MENU_PRESET..MENU_PRESET + SESSION_QUALITY_PRESETS.len()).contains(&id) =>
                {
                    let (_, settings, preset) = SESSION_QUALITY_PRESETS[id - MENU_PRESET];
                    canvas.choose_quality(ViewerCommand::QualityPreset(settings, preset.into()));
                }
                id if canvas.connected
                    && !canvas.closing
                    && (!canvas.professional_quality || canvas.supports_quality && !canvas.quality_pending)
                    && (MENU_QUALITY..MENU_QUALITY + VIEWER_QUALITIES.len()).contains(&id) =>
                {
                    let index = id - MENU_QUALITY;
                    let settings = VIEWER_QUALITIES[index].1;
                    canvas.choose_quality(match index {
                        0 => ViewerCommand::QualityPreset(settings, "dataSaver".into()),
                        _ => ViewerCommand::Quality(settings),
                    });
                }
                _ => {}
            },
            WM_CLOSE => {
                // The session ends first; its ending closes the window.
                canvas.disconnect();
                if !canvas.commands.is_closed() || canvas.mailbox.ended.lock().unwrap().is_some() {
                    return LRESULT(0);
                }
                let _ = DestroyWindow(window);
            }
            WM_NCDESTROY => {
                let _ = KillTimer(Some(window), MAILBOX_TIMER);
                canvas.diagnostic.ended(false);
                canvas.disconnect();
                canvas.release();
                SetWindowLongPtrW(window, GWLP_USERDATA, 0);
                SendMessageW(canvas.owner, WM_CANVAS_CLOSED, Some(WPARAM(window.0 as usize)), None);
                canvas.display_group.borrow_mut().remove(&(window.0 as isize));
                drop(Box::from_raw(std::ptr::from_mut(canvas)));
                return DefWindowProcW(window, message, wparam, lparam);
            }
            _ => return DefWindowProcW(window, message, wparam, lparam),
        }
        LRESULT(0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "requires an isolated Windows preview desktop with Direct2D"]
    fn host_end_retires_the_canvas_before_the_final_window_message() {
        use windows::Win32::System::Ole::{OleInitialize, OleUninitialize};

        assert_ne!(env!("QUIETDESK_WINDOWS_APP_ID"), "QuietDesk.Windows");
        assert_eq!(std::env::var("QUIETDESK_ISOLATED_DESKTOP_CHECK").as_deref(), Ok("1"));
        unsafe {
            OleInitialize(None).unwrap();
            // A parked runtime and synthetic pixels. No remote session or input.
            let runtime = tokio::runtime::Builder::new_current_thread().build().unwrap();
            let (_change, reconnect) = watch::channel(false);
            let viewer = open(
                runtime.handle(),
                HWND::default(),
                ViewerLaunch::ordinary(("127.0.0.1".into(), 1).into(), None, None),
                &Settings::default(),
                None,
                reconnect,
            )
            .unwrap();
            let pointer = GetWindowLongPtrW(viewer.window, GWLP_USERDATA) as *mut Canvas;
            assert!(!pointer.is_null());
            let mailbox = (*pointer).mailbox.clone();
            *mailbox.frame.lock().unwrap() = Frame { serial: 1, width: 2, height: 2, bgra: Arc::new(vec![128; 16]), ..Frame::default() };
            (*pointer).draw();
            assert!((*pointer).bitmap.is_some() && (*pointer).current_generation());
            assert_eq!((*pointer).uploaded_serial, Some(1));
            // Exercise the UI fence independently of the decoder clearing its frame.
            mailbox.host_ended();
            assert!(!(*pointer).current_generation() && !(*pointer).matches_uploaded_display());
            assert!(mailbox.ended.lock().unwrap().is_none());
            mailbox.frame.lock().unwrap().serial += 1;
            (*pointer).draw();
            assert!((*pointer).bitmap.is_none());
            assert!((*pointer).uploaded_serial.is_none() && (*pointer).presented_serial.is_none());
            DestroyWindow(viewer.window).unwrap();
            OleUninitialize();
        }
    }

    #[test]
    fn sustained_input_checks_for_a_starved_paint_without_polling_every_message() {
        let start = Instant::now();
        let mut checked = start;
        let checks: Vec<_> = (1..=100).filter(|millis| paint_check_due(&mut checked, start + Duration::from_millis(*millis))).collect();
        assert_eq!(checks, [32, 64, 96]);
        checked = start + Duration::from_millis(120);
        assert!(!paint_check_due(&mut checked, start + Duration::from_millis(128)));
        assert!(paint_check_due(&mut checked, start + Duration::from_millis(152)));
    }

    #[test]
    fn negotiated_quality_does_not_blame_the_host_for_a_local_cap() {
        let requested = StreamSettings::new(1920, 120, 30);
        let actual = StreamSettings::new(1920, 60, 30);
        assert_eq!(limited_quality(requested, requested), None);
        assert_eq!(limited_quality(requested, actual), Some(L::negotiated_limit(L::stream_limits(actual))));
    }

    #[test]
    fn double_clicks_use_event_spacing_across_a_clock_wrap_and_a_busy_ui() {
        let mut translator = ViewerInputTranslator::new(Default::default(), DoubleClick { interval: Duration::from_millis(500), distance: 4 });
        let wrap = 1u64 << 32;
        let mut press = |tick, now| {
            let at = message_timestamp(tick, now);
            let clicks = translator.button(0, true, 0.5, 0.5, at, (20, 30)).clicks;
            translator.button(0, false, 0.5, 0.5, at, (20, 30));
            clicks
        };
        assert_eq!(press(u32::MAX - 99, wrap + 1), 1);
        assert_eq!(press(400, wrap + 1000), 2);
        assert_eq!(press(901, wrap + 1001), 1);
    }

    #[test]
    fn chrome_and_bars_reject_new_input_but_allow_a_matching_release() {
        assert!(Canvas::accepts_pointer((0.0, 0.0), false, false));
        for (point, toolbar) in [((0.5, 0.02), true), ((-0.05, 0.5), false), ((0.5, 1.0), false), ((1.2, 0.1), true)] {
            assert!(!Canvas::accepts_pointer(point, toolbar, false));
            assert!(Canvas::accepts_pointer(point, toolbar, true));
        }
    }

    #[test]
    fn only_local_cursor_position_updates_can_skip_painting() {
        use quietdesk_core::cursor::{CursorImage, CursorPosition};
        let id = uuid::Uuid::new_v4();
        let mut shown = CursorPresentationState::default();
        shown.cursor_id = Some(id);
        shown.enabled = true;
        shown.epoch = 1;
        let mut next = shown.clone();
        next.position = Some(CursorPosition { cursor_id: id, epoch: 1, sequence: 1, inside_display: true, x: 0.25, y: 0.5 });
        assert!(!cursor_needs_paint(true, Some(&shown), &next));
        assert!(cursor_needs_paint(false, Some(&shown), &next));
        assert!(cursor_needs_paint(true, None, &next));
        next.epoch = 2;
        assert!(cursor_needs_paint(true, Some(&shown), &next));
        next.epoch = 1;
        next.image = Some(Arc::new(CursorImage::from_rgba(1, 1, 1.0, 1.0, 0.0, 0.0, &[0, 0, 0, 255]).unwrap()));
        assert!(cursor_needs_paint(true, Some(&shown), &next));
        shown.image = next.image.clone();
        assert!(!cursor_needs_paint(true, Some(&shown), &next));
        next.enabled = false;
        assert!(cursor_needs_paint(true, Some(&shown), &next));
    }

    #[test]
    fn restoring_the_same_picture_does_not_count_it_twice_or_hide_a_later_skip() {
        let start = Instant::now();
        let mut metrics = SessionMetrics::default();
        metrics.connected(start);
        assert!(metrics.count_frame(5));
        assert!(!metrics.count_frame(5));
        assert_eq!(metrics.counted_serial, Some(5));
        assert!(metrics.count_frame(7));
        assert_eq!(metrics.sample(start + Duration::from_secs(1)).unwrap().0, 2);
        metrics.connected(start + Duration::from_secs(2));
        assert!(!metrics.count_frame(7));
        assert_eq!(metrics.sample(start + Duration::from_secs(3)).unwrap().0, 0);
    }

    #[test]
    fn session_metrics_report_presented_frames_per_second_and_time_connected() {
        let start = Instant::now();
        let mut metrics = SessionMetrics::default();
        assert_eq!(metrics.sample(start), None);
        metrics.connected(start);
        metrics.presented += 30;
        assert_eq!(metrics.sample(start + Duration::from_secs(1)), Some((30, Duration::from_secs(1))));
        assert_eq!(metrics.sample(start + Duration::from_secs(2)), Some((0, Duration::from_secs(2))));
        metrics.presented += 45;
        assert_eq!(metrics.sample(start + Duration::from_millis(3500)), Some((30, Duration::from_millis(3500))));
        metrics.connected(start + Duration::from_secs(10));
        assert_eq!(metrics.sample(start + Duration::from_secs(11)), Some((0, Duration::from_secs(1))));
    }

    #[test]
    fn pacing_accumulates_relative_motion_and_replaces_absolute_motion() {
        let a = PendingMove::relative(0.75, -2.25);
        let b = PendingMove::relative(1.0, -0.75).accumulating(Some(a));
        assert!(matches!(b, PendingMove::Relative(1.75, -3.0)));
        let at_limit = PendingMove::relative(9999.0, -9999.0).accumulating(Some(b));
        assert!(matches!(at_limit, PendingMove::Relative(10000.0, -10000.0)));
        assert!(matches!(PendingMove::Absolute(0.2, 0.8).accumulating(Some(b)), PendingMove::Absolute(0.2, 0.8)));
        assert!(matches!(a.accumulating(Some(PendingMove::Absolute(0.8, 0.2))), PendingMove::Relative(0.75, -2.25)));
    }

    #[test]
    fn a_modifier_held_before_control_keeps_its_whole_chord_local() {
        let key = u16::from(b'C');
        let mut held = BTreeSet::from([VK_LCONTROL.0]);
        assert!(local_key(&mut held, key, true));
        assert!(local_key(&mut held, VK_LCONTROL.0, false));
        assert!(local_key(&mut held, key, true));
        assert!(local_key(&mut held, key, false));
        assert!(!local_key(&mut held, key, true));
    }

    #[test]
    fn only_continuous_time_away_pauses_an_attended_window() {
        let start = Instant::now();
        let mut state = Attention::default();
        state.update(start, true, false);
        let left = start + IDLE_TIMEOUT * 3;
        state.update(left, true, false);
        assert!(!state.idle);
        state.update(left, false, false);
        state.update(left + IDLE_TIMEOUT - Duration::from_millis(1), true, false);
        let left_again = left + IDLE_TIMEOUT;
        state.update(left_again, false, false);
        state.update(left_again + IDLE_TIMEOUT - Duration::from_millis(1), false, false);
        assert!(!state.idle);
        state.update(left_again + IDLE_TIMEOUT, false, false);
        assert!(state.idle);
        state.update(left_again + IDLE_TIMEOUT, true, false);
        assert!(!state.idle);
    }

    #[test]
    fn minimizing_pauses_immediately_and_restoring_focus_resumes() {
        let now = Instant::now();
        let mut state = Attention::default();
        state.update(now, true, true);
        assert!(state.idle);
        state.update(now, false, false);
        assert!(state.idle);
        state.update(now, true, false);
        assert!(!state.idle);
    }
}
