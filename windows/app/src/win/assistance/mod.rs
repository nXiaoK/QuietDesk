mod host_sdk;
mod local_app;
mod session;
mod window_capture;
mod window_host;
mod window_pixels;

use super::util::{from_wide, wide};
use host_sdk::HostSdk;
use local_app::{LaunchedApplication, LocalApplication};
use quietdesk_assist_sdk::State;
use quietdesk_core::error::Result as DeskResult;
use session::{Decision, Identity, Update};
use std::cell::RefCell;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, TryRecvError, channel};
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, watch};
use window_capture::WindowChoice;
use windows::Win32::Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::Graphics::Gdi::{COLOR_WINDOW, DEFAULT_GUI_FONT, GetStockObject, HBRUSH};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::SystemServices::SS_NOPREFIX;
use windows::Win32::UI::Input::KeyboardAndMouse::{EnableWindow, IsWindowEnabled, SetFocus, VK_ESCAPE};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{PCWSTR, w};

fn hidden_character(c: char) -> bool {
    c.is_control()
        || matches!(
            c,
            '\u{00AD}' | '\u{034F}' | '\u{061C}' | '\u{115F}' | '\u{1160}' | '\u{17B4}' | '\u{17B5}' | '\u{180E}'
                | '\u{200B}'..='\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2060}'..='\u{206F}' | '\u{3164}' | '\u{FEFF}' | '\u{FFA0}'
        )
}

const CLASS: PCWSTR = w!("QuietDeskPortableAssistance");
const JOIN: u16 = 1;
const CREATE: u16 = 2;
const VIEW: u16 = 3;
const CONTROL: u16 = 4;
const END: u16 = 5;
const VIEW_WINDOW: u16 = 6;
const WINDOWS: u16 = 7;
const REGISTER_APP: u16 = 9;
const REMOVE_APP: u16 = 10;
const OPEN_APP: u16 = 11;

struct Session {
    decisions: mpsc::UnboundedSender<Decision>,
    stop: watch::Sender<Option<&'static str>>,
    updates: Receiver<Update>,
}

struct RegistrationCheck {
    result: Receiver<DeskResult<LocalApplication>>,
    cancelled: Arc<AtomicBool>,
}

impl Drop for RegistrationCheck {
    fn drop(&mut self) {
        self.cancelled.store(true, Ordering::Release);
    }
}

struct Window {
    window: HWND,
    server: HWND,
    code: HWND,
    join: HWND,
    create: HWND,
    view: HWND,
    view_window: HWND,
    picker: HWND,
    app_path: HWND,
    register_app: HWND,
    remove_app: HWND,
    open_app: HWND,
    registered_app: Option<Arc<LocalApplication>>,
    picking_app: bool,
    app_registration: Option<RegistrationCheck>,
    app_launch: Option<Receiver<DeskResult<Option<LaunchedApplication>>>>,
    launch_permission: Option<Arc<AtomicBool>>,
    launched_app: Option<Arc<LaunchedApplication>>,
    candidates: Option<Vec<WindowChoice>>,
    window_mode: bool,
    desktop_attempted: bool,
    control: HWND,
    end: HWND,
    status: HWND,
    session: Option<Session>,
    host: Option<HostSdk>,
    sdk_state: State,
    exit_requested: bool,
    close_at: Option<Instant>,
    live_control: Option<bool>,
    identity: Option<Identity>,
}

thread_local! { static WINDOW: RefCell<Option<Window>> = const { RefCell::new(None) }; }

fn text(window: HWND) -> String {
    unsafe {
        let mut buffer = vec![0; 1 + GetWindowTextLengthW(window) as usize];
        GetWindowTextW(window, &mut buffer);
        from_wide(&buffer)
    }
}

fn label(window: HWND, value: &str) {
    unsafe {
        let _ = SetWindowTextW(window, PCWSTR(wide(value).as_ptr()));
    }
}

fn enabled(window: HWND, enabled: bool) {
    unsafe {
        let _ = EnableWindow(window, enabled);
    }
}

impl Window {
    fn show(&self) {
        unsafe {
            let _ = ShowWindow(self.window, SW_SHOW);
        }
    }

    fn poll_host(&mut self) {
        if let Some(mut host) = self.host.take() {
            if host.poll(self) {
                self.host = Some(host);
            } else {
                self.request_close();
            }
        }
    }

    fn idle_actions(&self, available: bool) {
        for handle in [self.server, self.code, self.join, self.create] {
            enabled(handle, available);
        }
        let registration_available = available && !self.picking_app && self.app_registration.is_none();
        enabled(self.register_app, registration_available);
        enabled(self.remove_app, registration_available && self.registered_app.is_some());
    }

    fn choices(&self, view: bool, control: bool) {
        enabled(self.view, view);
        enabled(self.view_window, view);
        enabled(
            self.open_app,
            view && !self.desktop_attempted
                && self.registered_app.is_some()
                && self.launch_permission.as_ref().is_some_and(|cancelled| !cancelled.load(Ordering::Acquire))
                && self.identity.as_ref().is_some_and(|identity| !identity.technician_label().trim().is_empty()),
        );
        enabled(self.control, control);
    }

    fn sharing_status(&self, status: &str) {
        if let Some(identity) = &self.identity {
            label(self.status, &format!("技术员  {}\r\n{status}", identity.technician_label()));
        } else {
            label(self.status, status);
        }
    }

    fn set_identity(&mut self, identity: Option<Identity>) {
        self.identity = identity;
    }

    fn hide_picker(&mut self) {
        self.candidates = None;
        unsafe {
            let _ = ShowWindow(self.picker, SW_HIDE);
        }
        label(self.view_window, "共享一个窗口…");
    }

    fn display_registration(&self) {
        label(
            self.app_path,
            &self.registered_app.as_ref().map_or_else(
                || "可选：登记本机图形应用，登记保留到退出。".to_owned(),
                |app| {
                    let path = app.path().to_string_lossy();
                    path.strip_prefix(r"\\?\").unwrap_or(&path).to_owned()
                },
            ),
        );
    }

    fn finish_picking_application(&mut self, picked: DeskResult<Option<PathBuf>>) {
        self.picking_app = false;
        self.poll_host();
        if self.exit_requested || self.session.is_some() {
            return;
        }
        match picked {
            Ok(Some(path)) => {
                let (result, pending) = channel();
                let cancelled = Arc::new(AtomicBool::default());
                let worker_cancelled = cancelled.clone();
                if std::thread::Builder::new()
                    .name("assist-app-registration".into())
                    .spawn(move || {
                        let _ = result.send(LocalApplication::register(&path, &worker_cancelled));
                    })
                    .is_ok()
                {
                    self.app_registration = Some(RegistrationCheck { result: pending, cancelled });
                    label(self.status, "正在核验所选应用…");
                } else {
                    label(self.status, "无法核验所选应用。");
                }
            }
            Ok(None) => {}
            Err(error) => label(self.status, &error.to_string()),
        }
        self.idle_actions(true);
    }

    fn open_application(&mut self) {
        if self.launched_app.is_some() {
            self.populate_picker();
            return;
        }
        if self.app_launch.is_some() {
            return;
        }
        let (Some(application), Some(cancelled)) = (self.registered_app.clone(), self.launch_permission.clone()) else { return };
        if cancelled.load(Ordering::Acquire) {
            return;
        }
        let (result, pending) = channel();
        if std::thread::Builder::new()
            .name("assist-app-launch".into())
            .spawn(move || {
                let _ = result.send(application.launch(&cancelled));
            })
            .is_err()
        {
            self.stop_with("无法打开已登记的应用，协助已结束。");
            return;
        }
        self.app_launch = Some(pending);
        self.window_mode = true;
        self.choices(false, false);
        self.sharing_status("正在核验并打开已登记的应用…");
        label(self.end, "取消协助");
    }

    fn cancel_app_launch(&mut self) {
        if let Some(cancelled) = self.launch_permission.take() {
            cancelled.store(true, Ordering::Release);
        }
        self.app_launch = None;
    }

    fn poll_application_work(&mut self) {
        if let Some(pending) = &self.app_registration {
            let result = pending.result.try_recv();
            if !matches!(result, Err(TryRecvError::Empty)) {
                self.app_registration = None;
                match result {
                    Ok(Ok(app)) => {
                        self.registered_app = Some(Arc::new(app));
                        self.display_registration();
                        label(self.status, "已登记本机应用。");
                    }
                    Ok(Err(error)) => label(self.status, &error.to_string()),
                    Err(_) => label(self.status, "无法核验所选应用。"),
                }
                self.idle_actions(true);
            }
        }
        if let Some(pending) = &self.app_launch {
            let result = pending.try_recv();
            if !matches!(result, Err(TryRecvError::Empty)) {
                self.app_launch = None;
                if self.launch_permission.as_ref().is_some_and(|cancelled| cancelled.load(Ordering::Acquire)) {
                    return;
                }
                match result {
                    Ok(Ok(Some(process))) => {
                        self.launched_app = Some(Arc::new(process));
                        label(self.open_app, "刷新应用窗口");
                        self.populate_picker();
                    }
                    Ok(Ok(None)) => {}
                    Ok(Err(error)) => {
                        self.stop_with("无法打开已登记的应用，协助已结束。");
                        label(self.status, &error.to_string());
                    }
                    Err(_) => self.stop_with("无法打开已登记的应用，协助已结束。"),
                }
            }
        }
    }

    fn select_window(&mut self) -> Option<Decision> {
        let identity = self.identity.clone()?;
        let app_cancelled = if self.launched_app.is_some() {
            let cancelled = self.launch_permission.clone()?;
            if cancelled.load(Ordering::Acquire) {
                return None;
            }
            Some(cancelled)
        } else {
            None
        };
        if let Some(entries) = &mut self.candidates {
            let index = unsafe { SendMessageW(self.picker, CB_GETCURSEL, None, None) }.0 as usize;
            if index >= entries.len() {
                return None;
            }
            let selected = entries.swap_remove(index);
            self.window_mode = true;
            self.hide_picker();
            self.choices(false, false);
            self.sharing_status(&format!("正在确认所选窗口…\r\n{}", selected.label()));
            label(self.end, "停止共享");
            return Some(Decision::ViewWindow { choice: selected, identity, app_cancelled });
        }
        self.populate_picker();
        None
    }

    fn populate_picker(&mut self) {
        self.hide_picker();
        let (mut entries, ambiguous) = window_capture::choices_for_app(self.window, self.launched_app.as_ref());
        if entries.is_empty() {
            if self.launched_app.is_some() {
                let status = if ambiguous {
                    "有同名且位置相同的窗口。请移动其中一个窗口后刷新。"
                } else {
                    "应用窗口尚未出现。打开应用窗口后，请刷新列表。"
                };
                self.sharing_status(status);
                enabled(self.view_window, false);
                enabled(self.open_app, true);
                label(self.end, "取消协助");
            } else if ambiguous {
                self.stop_with("无法区分同名窗口，协助已结束。请移动其中一个窗口后重试。");
            } else {
                self.stop_with("没有可共享的窗口，协助已结束。");
            }
            return;
        }
        unsafe {
            SendMessageW(self.picker, CB_RESETCONTENT, None, None);
            entries.retain(|choice| {
                let item = wide(choice.label());
                SendMessageW(self.picker, CB_ADDSTRING, None, Some(LPARAM(item.as_ptr() as isize))).0 >= 0
            });
        }
        if entries.is_empty() {
            self.stop_with("无法显示可共享窗口，协助已结束。");
            return;
        }
        self.candidates = Some(entries);
        let status = if ambiguous {
            "请选择一个窗口并确认，仅允许观看。列表已省略无法区分的同名窗口。"
        } else {
            "请选择一个窗口并确认，仅允许观看。"
        };
        self.sharing_status(status);
        self.choices(false, false);
        enabled(self.open_app, self.launched_app.is_some());
        label(self.view_window, "确认共享窗口");
        label(self.end, "取消协助");
        unsafe {
            let _ = ShowWindow(self.picker, SW_SHOW);
            let _ = SetFocus(Some(self.picker));
            if self.launched_app.is_none() {
                SendMessageW(self.picker, CB_SHOWDROPDOWN, Some(WPARAM(1)), None);
            }
        }
    }

    fn start(&mut self, joining: bool) {
        let server = text(self.server).trim().to_owned();
        let code = if joining { text(self.code).trim().to_owned() } else { String::new() };
        if server.is_empty() || joining && code.is_empty() {
            label(self.status, "请输入技术员提供的账号服务器地址和协助码。");
            return;
        }
        let (decisions, inbox) = mpsc::unbounded_channel();
        let (stop, stopping) = watch::channel(None);
        let (ui, updates) = channel();
        let worker =
            std::thread::Builder::new().name("assistance".into()).spawn(move || match tokio::runtime::Builder::new_current_thread().enable_all().build() {
                Ok(runtime) => runtime.block_on(session::run(server, code, inbox, stopping, ui)),
                Err(_) => {
                    let _ = ui.send(Update::Finished(State::Ended, "无法启动临时协助。".into()));
                }
            });
        if worker.is_err() {
            label(self.status, "无法启动临时协助。");
            return;
        }
        if self.app_registration.take().is_some() {
            self.display_registration();
        }
        self.session = Some(Session { decisions, stop, updates });
        self.sdk_state = State::Starting;
        self.idle_actions(false);
        enabled(self.end, true);
        label(self.code, "");
        label(self.status, "正在连接账号服务器…");
    }

    fn stop(&mut self) {
        self.stop_with("已取消或结束协助");
    }

    fn stop_with(&mut self, reason: &'static str) {
        if let Some(session) = &self.session
            && session.stop.borrow().is_none()
        {
            session.stop.send_replace(Some(reason));
            self.cancel_app_launch();
            self.sdk_state = State::Stopping;
            enabled(self.picker, false);
            self.choices(false, false);
            enabled(self.end, false);
            label(self.status, "正在结束协助…");
        }
    }

    fn request_close(&mut self) {
        self.exit_requested = true;
        self.close_at = None;
        self.app_registration = None;
        self.idle_actions(false);
        self.stop();
    }

    fn tick(&mut self) {
        self.update_session();
        if self.close_at.is_some_and(|deadline| Instant::now() >= deadline) {
            self.request_close();
        }
        self.poll_host();
        self.poll_application_work();
        if self.exit_requested && self.session.is_none() && self.host.as_ref().is_none_or(|host| !host.is_ending()) {
            unsafe {
                let _ = DestroyWindow(self.window);
            }
        }
    }

    fn update_session(&mut self) {
        let Some(session) = &self.session else { return };
        if self.window_mode && session.stop.borrow().is_none() {
            if !window_capture::visible(self.window) {
                self.stop_with("协助窗口已隐藏，共享已停止。");
            } else if self.launched_app.as_ref().is_some_and(|app| !app.running()) {
                self.stop_with("已打开的应用已退出，协助已结束。");
            }
        }
        while let Some(session) = &self.session {
            let update = match session.updates.try_recv() {
                Ok(update) => update,
                Err(std::sync::mpsc::TryRecvError::Empty) => return,
                Err(std::sync::mpsc::TryRecvError::Disconnected) => Update::Finished(State::Ended, "临时协助已停止。".into()),
            };
            if session.stop.borrow().is_some() && !matches!(update, Update::Finished(..)) {
                continue;
            }
            match update {
                Update::Waiting(code) => {
                    if self.app_launch.is_some() || self.launched_app.is_some() {
                        self.stop_with("邀请已变更，协助已结束。");
                        continue;
                    }
                    self.sdk_state = State::Waiting;
                    label(self.status, "等待技术员领取。请通过你信任的渠道把协助码发给技术员。");
                    label(self.code, &code);
                }
                Update::Confirm { identity, error, app_cancelled } => {
                    self.sdk_state = State::Confirmation;
                    if self.candidates.is_some() || self.window_mode {
                        let different_app_approval = (self.app_launch.is_some() || self.launched_app.is_some())
                            && self.launch_permission.as_ref().is_some_and(|previous| !Arc::ptr_eq(previous, &app_cancelled));
                        if self.identity.as_ref() != Some(&identity) || different_app_approval {
                            self.stop_with("技术员已更换，协助已结束。");
                        }
                        continue;
                    }
                    if self.desktop_attempted && error.is_none() {
                        continue;
                    }
                    if self.identity.as_ref() != Some(&identity) {
                        self.set_identity(Some(identity));
                    }
                    self.launch_permission = Some(app_cancelled);
                    label(self.code, "");
                    let prompt = error.as_deref().unwrap_or("请先核对技术员身份，再选择是否允许观看。此时尚未共享。");
                    self.sharing_status(prompt);
                    self.choices(true, false);
                    enabled(self.view_window, !self.desktop_attempted);
                    label(self.end, "拒绝／结束");
                }
                Update::Connecting => {
                    self.sdk_state = State::Approved;
                    self.choices(false, false);
                    label(self.end, if self.window_mode { "停止共享" } else { "结束协助" });
                    let connecting = if self.window_mode { "正在连接，所选窗口仅允许观看。" } else { "正在建立加密连接。" };
                    self.sharing_status(connecting);
                }
                Update::Viewing(control) => {
                    self.sdk_state = State::Connected;
                    self.live_control = Some(control);
                    self.choices(false, true);
                    label(self.control, if control { "收回键鼠控制" } else { "允许键鼠控制" });
                    let status = if control { "正在共享屏幕，已允许键鼠控制。" } else { "正在共享屏幕，仅允许观看。" };
                    self.sharing_status(status);
                }
                Update::ViewingWindow(title) => {
                    self.sdk_state = State::Connected;
                    let status = format!("正在共享窗口（仅观看）\r\n{title}\r\n选择“停止共享”即可结束。");
                    self.sharing_status(&status);
                    label(self.end, "停止共享");
                }
                Update::Finished(state, reason) => {
                    self.sdk_state = state;
                    let completed = self.live_control.take().is_some() || self.identity.is_some() || session.stop.borrow().is_some();
                    self.session = None;
                    self.cancel_app_launch();
                    self.hide_picker();
                    self.window_mode = false;
                    self.launched_app = None;
                    label(self.open_app, "打开已登记应用");
                    self.desktop_attempted = false;
                    self.set_identity(None);
                    self.choices(false, false);
                    self.idle_actions(!completed && !self.exit_requested);
                    enabled(self.end, false);
                    label(self.code, "");
                    label(self.control, "允许键鼠控制");
                    label(self.end, "结束协助");
                    label(self.status, &reason);
                    if completed && !self.exit_requested {
                        self.close_at = Some(Instant::now() + Duration::from_secs(2));
                    }
                    return;
                }
            }
        }
    }

    fn action(&mut self, id: u16) {
        if self.exit_requested {
            return;
        }
        if id == OPEN_APP || id == VIEW_WINDOW {
            self.update_session();
            self.poll_host();
            if self.exit_requested {
                return;
            }
        }
        if let Some(session) = &self.session {
            if session.stop.borrow().is_some() {
                return;
            }
            if id == OPEN_APP && unsafe { IsWindowVisible(self.window).as_bool() && IsWindowEnabled(self.open_app).as_bool() } {
                self.open_application();
                return;
            }
            if id == VIEW_WINDOW && unsafe { IsWindowEnabled(self.view_window).as_bool() } {
                if let Some(choice) = self.select_window() {
                    let _ = self.session.as_ref().unwrap().decisions.send(choice);
                }
                return;
            }
            let choice = match id {
                VIEW if unsafe { IsWindowEnabled(self.view).as_bool() } => {
                    self.desktop_attempted = true;
                    self.choices(false, false);
                    let Some(identity) = &self.identity else { return };
                    Decision::View(identity.clone())
                }
                CONTROL if !self.window_mode && unsafe { IsWindowEnabled(self.control).as_bool() } => {
                    self.choices(false, false);
                    let Some(allowed) = self.live_control else { return };
                    Decision::SetControl(!allowed)
                }
                END => {
                    if unsafe { IsWindowEnabled(self.view).as_bool() } {
                        let _ = session.decisions.send(Decision::Deny);
                        self.choices(false, false);
                        label(self.end, "结束协助");
                    } else {
                        self.stop();
                    }
                    return;
                }
                _ => return,
            };
            let _ = session.decisions.send(choice);
        } else if self.close_at.is_none() {
            match id {
                JOIN | CREATE => self.start(id == JOIN),
                REMOVE_APP if unsafe { IsWindowEnabled(self.remove_app).as_bool() } => {
                    self.registered_app = None;
                    self.display_registration();
                    self.idle_actions(true);
                }
                _ => {}
            }
        }
    }
}

unsafe extern "system" fn procedure(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if message == WM_COMMAND && wparam.0 == usize::from(REGISTER_APP) {
        let can_register = WINDOW.with(|shared| {
            let Ok(mut shared) = shared.try_borrow_mut() else { return false };
            let Some(state) = shared.as_mut() else { return false };
            if state.picking_app || lparam.0 != state.register_app.0 as isize || !unsafe { IsWindowEnabled(state.register_app).as_bool() } {
                return false;
            }
            state.picking_app = true;
            true
        });
        // The native dialog runs a nested message loop. Keep SDK and close handling available.
        if can_register {
            let picked = local_app::pick(window);
            WINDOW.with(|shared| {
                let mut shared = shared.borrow_mut();
                if let Some(state) = shared.as_mut() {
                    state.finish_picking_application(picked);
                }
            });
        }
        return LRESULT(0);
    }
    match message {
        WM_COMMAND | WM_TIMER | WM_CLOSE => {
            let handled = WINDOW.with(|shared| {
                let Ok(mut shared) = shared.try_borrow_mut() else {
                    if message == WM_CLOSE {
                        let _ = unsafe { PostMessageW(Some(window), WM_CLOSE, wparam, lparam) };
                        return true;
                    }
                    return false;
                };
                let Some(state) = shared.as_mut() else {
                    return false;
                };
                match message {
                    WM_COMMAND if wparam.0 >> 16 == 0 => {
                        let id = wparam.0 as u16;
                        let source = match id {
                            OPEN_APP => Some(state.open_app),
                            REMOVE_APP => Some(state.remove_app),
                            _ => None,
                        };
                        if source.is_none_or(|button| lparam.0 == button.0 as isize) {
                            state.action(id);
                        }
                    }
                    WM_COMMAND if wparam.0 as u16 == WINDOWS && lparam.0 == state.picker.0 as isize && state.candidates.is_some() => {
                        let notification = (wparam.0 >> 16) as u32;
                        if notification == CBN_SELENDCANCEL && state.launched_app.is_none() {
                            state.stop();
                        } else if matches!(notification, CBN_SELCHANGE | CBN_CLOSEUP) {
                            let selected = unsafe { SendMessageW(state.picker, CB_GETCURSEL, None, None) }.0 >= 0;
                            enabled(state.view_window, selected && unsafe { IsWindowEnabled(state.picker).as_bool() });
                        }
                    }
                    WM_TIMER => state.tick(),
                    WM_CLOSE => state.request_close(),
                    _ => return false,
                }
                true
            });
            if handled {
                return LRESULT(0);
            }
        }
        WM_DESTROY => {
            unsafe {
                PostQuitMessage(0);
            }
            return LRESULT(0);
        }
        _ => {}
    }
    unsafe { DefWindowProcW(window, message, wparam, lparam) }
}

pub fn run() {
    let mut args = std::env::args_os().skip(1);
    let host = match args.next() {
        Some(arg) if arg == "--host-sdk-v1" && args.next().is_none() => match HostSdk::connect() {
            Some(host) => Some(host),
            None => return,
        },
        Some(arg) if arg.to_string_lossy().starts_with("--host-sdk-") => return,
        _ => None,
    };
    let embedded = host.is_some();
    if launch(host).is_err() && !embedded {
        unsafe {
            MessageBoxW(None, w!("无法打开临时协助窗口。"), w!("QuietDesk 临时协助"), MB_ICONERROR);
        }
    }
}

fn launch(host: Option<HostSdk>) -> windows::core::Result<()> {
    let mut state = build_window()?;
    let window = state.window;
    state.host = host;
    if state.host.is_none() {
        state.show();
    }
    WINDOW.with(|shared| *shared.borrow_mut() = Some(state));
    unsafe {
        if SetTimer(Some(window), 1, 75, None) == 0 {
            return Err(windows::core::Error::from_thread());
        }
        let mut message = MSG::default();
        while GetMessageW(&mut message, None, 0, 0).0 > 0 {
            if message.message == WM_KEYDOWN
                && message.wParam.0 == usize::from(VK_ESCAPE.0)
                && WINDOW.with(|shared| {
                    shared.borrow_mut().as_mut().is_some_and(|state| {
                        if state.candidates.is_none() && state.app_launch.is_none() && state.launched_app.is_none() {
                            return false;
                        }
                        state.stop();
                        true
                    })
                })
            {
                continue;
            }
            if !IsDialogMessageW(window, &message).as_bool() {
                let _ = TranslateMessage(&message);
                DispatchMessageW(&message);
            }
        }
        Ok(())
    }
}

fn build_window() -> windows::core::Result<Window> {
    unsafe {
        let module = HINSTANCE(GetModuleHandleW(None)?.0);
        let cursor = LoadCursorW(None, IDC_ARROW)?;
        let class = WNDCLASSW {
            hInstance: module,
            hCursor: cursor,
            hbrBackground: HBRUSH((COLOR_WINDOW.0 + 1) as usize as *mut _),
            lpfnWndProc: Some(procedure),
            lpszClassName: CLASS,
            ..Default::default()
        };
        RegisterClassW(&class);
        let window = CreateWindowExW(
            WS_EX_TOPMOST,
            CLASS,
            w!("QuietDesk 临时协助"),
            WS_CAPTION | WS_SYSMENU,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            545,
            476,
            None,
            None,
            Some(module),
            None,
        )?;
        let child = |class, title, style, x, y, width, height, id: u16| {
            let handle = CreateWindowExW(
                WINDOW_EX_STYLE::default(),
                class,
                title,
                WS_CHILD | WS_VISIBLE | style,
                x,
                y,
                width,
                height,
                Some(window),
                (id != 0).then_some(HMENU(id as usize as *mut _)),
                Some(module),
                None,
            )?;
            let font = GetStockObject(DEFAULT_GUI_FONT);
            SendMessageW(handle, WM_SETFONT, Some(WPARAM(font.0 as usize)), Some(LPARAM(1)));
            Ok::<_, windows::core::Error>(handle)
        };
        let static_style = WINDOW_STYLE::default();
        let literal_text = WINDOW_STYLE(SS_NOPREFIX.0);
        let edit_style = WINDOW_STYLE(ES_AUTOHSCROLL as u32) | WS_BORDER | WS_TABSTOP;
        child(w!("STATIC"), w!("技术员提供的账号服务器（HTTPS）"), static_style, 20, 18, 490, 20, 0)?;
        let server = child(w!("EDIT"), w!(""), edit_style, 20, 40, 490, 25, 0)?;
        child(w!("STATIC"), w!("协助码"), static_style, 20, 76, 490, 20, 0)?;
        let code = child(w!("EDIT"), w!(""), edit_style, 20, 98, 490, 25, 0)?;
        let button = |title, x, y, width, id| child(w!("BUTTON"), title, WS_TABSTOP, x, y, width, 29, id);
        let join = button(w!("领取邀请"), 20, 137, 126, JOIN)?;
        let create = button(w!("生成协助码"), 155, 137, 126, CREATE)?;
        let status = child(w!("STATIC"), w!("打开技术员的邀请，或生成一个协助码。"), literal_text, 20, 182, 490, 83, 0)?;
        let (picker_top, actions_top) = (261, 308);
        let picker = child(w!("COMBOBOX"), w!(""), WINDOW_STYLE(CBS_DROPDOWNLIST as u32) | WS_TABSTOP | WS_VSCROLL, 20, picker_top, 490, 200, WINDOWS)?;
        let view = button(w!("观看整个屏幕"), 20, actions_top, 112, VIEW)?;
        let view_window = button(w!("共享一个窗口…"), 138, actions_top, 119, VIEW_WINDOW)?;
        let control = button(w!("允许键鼠控制"), 263, actions_top, 116, CONTROL)?;
        let end = button(w!("结束协助"), 385, actions_top, 125, END)?;
        let app_path = child(w!("EDIT"), w!(""), edit_style | WINDOW_STYLE(ES_READONLY as u32), 20, actions_top + 38, 490, 23, 0)?;
        let register_app = button(w!("登记／更换本机应用…"), 20, actions_top + 67, 158, REGISTER_APP)?;
        let remove_app = button(w!("移除登记"), 185, actions_top + 67, 95, REMOVE_APP)?;
        let open_app = button(w!("打开已登记应用"), 287, actions_top + 67, 223, OPEN_APP)?;
        let _ = ShowWindow(picker, SW_HIDE);
        let mut state = Window {
            window,
            server,
            code,
            join,
            create,
            view,
            view_window,
            picker,
            app_path,
            register_app,
            remove_app,
            open_app,
            registered_app: None,
            picking_app: false,
            app_registration: None,
            app_launch: None,
            launch_permission: None,
            launched_app: None,
            candidates: None,
            window_mode: false,
            desktop_attempted: false,
            control,
            end,
            status,
            session: None,
            host: None,
            sdk_state: State::Ready,
            exit_requested: false,
            close_at: None,
            live_control: None,
            identity: None,
        };
        state.set_identity(None);
        state.choices(false, false);
        state.idle_actions(true);
        state.display_registration();
        enabled(state.end, false);
        Ok(state)
    }
}
