//! Keyboard and mouse input for the shared display, through `SendInput`.

use super::gesture_host::GestureHost;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::host::InputActionOutcome;
use quietdesk_core::input::{InjectOp, MouseButton};
use quietdesk_core::keymap::PcKey;
use quietdesk_core::messages::{InputAction, InputFeedback, RemoteDesktopAction};
use std::collections::BTreeSet;
use std::ffi::OsString;
use std::fs::OpenOptions;
use std::os::windows::{ffi::OsStringExt, fs::OpenOptionsExt, io::AsRawHandle};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{OnceLock, mpsc};
use std::time::Duration;
use windows::Win32::Devices::DeviceAndDriverInstallation::*;
use windows::Win32::Devices::HumanInterfaceDevice::{
    GUID_DEVINTERFACE_KEYBOARD, IOCTL_KEYBOARD_QUERY_INDICATORS, KEYBOARD_CAPS_LOCK_ON, KEYBOARD_INDICATOR_PARAMETERS,
};
use windows::Win32::Foundation::{
    CloseHandle, ERROR_ACCESS_DENIED, ERROR_NOT_ALL_ASSIGNED, ERROR_SUCCESS, GetLastError, HANDLE, HWND, LUID, POINT, RECT, SetLastError,
};
use windows::Win32::Security::{
    AdjustTokenPrivileges, GetTokenInformation, LUID_AND_ATTRIBUTES, LookupPrivilegeValueW, SE_PRIVILEGE_ENABLED, SE_SHUTDOWN_NAME, TOKEN_ADJUST_PRIVILEGES,
    TOKEN_ELEVATION, TOKEN_PRIVILEGES, TOKEN_QUERY, TokenElevation,
};
use windows::Win32::System::IO::DeviceIoControl;
use windows::Win32::System::RemoteDesktop::{ProcessIdToSessionId, WTSGetActiveConsoleSessionId};
use windows::Win32::System::Shutdown::{
    EWX_FORCEIFHUNG, EWX_POWEROFF, EWX_REBOOT, EXIT_WINDOWS_FLAGS, ExitWindowsEx, LockWorkStation, SHTDN_REASON_FLAG_PLANNED, SHTDN_REASON_MAJOR_OTHER,
    SHTDN_REASON_MINOR_OTHER,
};
use windows::Win32::System::Threading::{GetCurrentProcess, OpenProcess, OpenProcessToken, PROCESS_QUERY_LIMITED_INFORMATION};
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::{
    GUITHREADINFO, GetClipCursor, GetCursorPos, GetForegroundWindow, GetGUIThreadInfo, GetSystemMetrics, GetWindowThreadProcessId, SM_CXVIRTUALSCREEN,
    SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN, WindowFromPoint,
};
use windows::core::PCWSTR;

const READ_TIMEOUT: Duration = Duration::from_millis(300);
static INDICATOR_READER: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(1);
static PROCESS_ELEVATED: OnceLock<bool> = OnceLock::new();
static UIPI_BLOCKED_EVENTS: AtomicU64 = AtomicU64::new(0);

fn token_is_elevated(process: HANDLE) -> Option<bool> {
    let mut token = HANDLE::default();
    if unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut token) }.is_err() {
        return None;
    }
    let mut elevation = TOKEN_ELEVATION::default();
    let mut returned = 0u32;
    let ok = unsafe {
        GetTokenInformation(token, TokenElevation, Some(std::ptr::from_mut(&mut elevation).cast()), size_of::<TOKEN_ELEVATION>() as u32, &mut returned)
    };
    let _ = unsafe { CloseHandle(token) };
    ok.ok().map(|()| elevation.TokenIsElevated != 0)
}

pub(super) fn is_process_elevated() -> bool {
    *PROCESS_ELEVATED.get_or_init(|| token_is_elevated(unsafe { GetCurrentProcess() }).unwrap_or(false))
}

pub(super) fn uipi_blocked_count() -> u64 {
    UIPI_BLOCKED_EVENTS.load(Ordering::Relaxed)
}

#[derive(Default)]
pub(super) struct InputMonitor {
    foreground: WindowElevation,
    pointer: WindowElevation,
    last_warning: Option<std::time::Instant>,
    pub(super) blocked: bool,
}

#[derive(Default)]
struct WindowElevation {
    cached: Option<(usize, u32, bool)>,
}

fn blocked_by_uipi(own: bool, foreground: bool, pointer: bool, down: bool) -> bool {
    !own && (foreground || (down && pointer))
}

impl InputMonitor {
    pub(super) fn check(&mut self, operations: &[InjectOp], display: Option<RECT>) {
        self.blocked = false;
        if operations.is_empty() || is_process_elevated() {
            return;
        }
        let foreground = self.foreground.elevated(unsafe { GetForegroundWindow() });
        let down = operations.iter().any(|op| matches!(op, InjectOp::Button { down: true, .. }));
        let pointer = !foreground
            && down
            && display.is_some_and(|rect| {
                // Absolute movement and button-down can share a single SendInput call.
                let point = operations
                    .iter()
                    .rev()
                    .find_map(|op| match *op {
                        InjectOp::Move { x, y } => Some(display_point(rect, x, y)),
                        _ => None,
                    })
                    .or_else(|| {
                        let mut cursor = POINT::default();
                        unsafe { GetCursorPos(&mut cursor) }.ok().map(|()| cursor)
                    });
                point.is_some_and(|p| self.pointer.elevated(unsafe { WindowFromPoint(p) }))
            });
        self.blocked = blocked_by_uipi(false, foreground, pointer, down);
        if self.blocked {
            UIPI_BLOCKED_EVENTS.fetch_add(1, Ordering::Relaxed);
            if self.last_warning.is_none_or(|last| last.elapsed() >= Duration::from_secs(10)) {
                self.last_warning = Some(std::time::Instant::now());
                log::warn!("Remote input blocked by Windows UIPI while QuietDesk runs without administrator privileges");
            }
        }
    }
}

impl WindowElevation {
    fn elevated(&mut self, window: HWND) -> bool {
        if window.is_invalid() {
            self.cached = None;
            return false;
        }
        let mut pid = 0u32;
        unsafe { GetWindowThreadProcessId(window, Some(&mut pid)) };
        if pid == 0 || pid == std::process::id() {
            self.cached = None;
            return false;
        }
        if let Some((hwnd, owner, elevated)) = self.cached
            && hwnd == window.0 as usize
            && owner == pid
        {
            return elevated;
        }
        let elevated = match unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) } {
            Ok(process) => {
                let elevated = token_is_elevated(process).unwrap_or(true);
                let _ = unsafe { CloseHandle(process) };
                elevated
            }
            Err(_) => unsafe { GetLastError() == ERROR_ACCESS_DENIED },
        };
        self.cached = Some((window.0 as usize, pid, elevated));
        elevated
    }
}

fn local_console() -> bool {
    let mut session = 0;
    unsafe { ProcessIdToSessionId(std::process::id(), &mut session).is_ok() && WTSGetActiveConsoleSessionId() == session }
}

fn indicators() -> Result<bool> {
    if !local_console() {
        return Err(DeskError::platform("无法读取当前远端会话的大写锁定状态"));
    }
    let flags = CM_GET_DEVICE_INTERFACE_LIST_PRESENT;
    let mut count = 0;
    if unsafe { CM_Get_Device_Interface_List_SizeW(&mut count, &GUID_DEVINTERFACE_KEYBOARD, PCWSTR::null(), flags) } != CR_SUCCESS {
        return Err(DeskError::platform("无法枚举远端键盘"));
    }
    let mut paths = vec![0u16; count as usize];
    if unsafe { CM_Get_Device_Interface_ListW(&GUID_DEVINTERFACE_KEYBOARD, PCWSTR::null(), &mut paths, flags) } != CR_SUCCESS {
        return Err(DeskError::platform("无法读取远端键盘列表，请重试"));
    }
    let mut caps = None;
    for path in paths.split(|unit| *unit == 0).take_while(|p| !p.is_empty()) {
        // Indicator queries need no data access. Keep the system's existing keyboard handles shared.
        let Ok(device) = OpenOptions::new().access_mode(0).open(OsString::from_wide(path)) else { continue };
        let mut state = KEYBOARD_INDICATOR_PARAMETERS::default();
        let mut returned = 0;
        let result = unsafe {
            DeviceIoControl(
                HANDLE(device.as_raw_handle()),
                IOCTL_KEYBOARD_QUERY_INDICATORS,
                None,
                0,
                Some(std::ptr::from_mut(&mut state).cast()),
                size_of_val(&state) as u32,
                Some(&mut returned),
                None,
            )
        };
        if result.is_ok() && returned as usize == size_of_val(&state) {
            let locked = u32::from(state.LedFlags) & KEYBOARD_CAPS_LOCK_ON != 0;
            if caps.replace(locked).is_some_and(|old| old != locked) {
                return Err(DeskError::platform("远端键盘的大写锁定状态不一致"));
            }
        }
    }
    caps.ok_or_else(|| DeskError::platform("当前会话无法读取键盘的大写锁定指示"))
}

fn read_indicators(report: impl FnOnce(Result<bool>) + Send + 'static) -> Result<()> {
    let slot = INDICATOR_READER.try_acquire().map_err(|_| DeskError::platform("远端键盘尚未响应"))?;
    std::thread::Builder::new()
        .name("keyboard-indicators".into())
        .spawn(move || {
            let result = indicators();
            drop(slot);
            report(result);
        })
        .map(|_| ())
        .map_err(|e| DeskError::platform(format!("无法读取远端键盘状态：{e}")))
}

pub(super) fn supports_input_actions() -> bool {
    let (report, result) = mpsc::channel();
    read_indicators(move |read| {
        let _ = report.send(read.is_ok());
    })
    .is_ok()
        && result.recv_timeout(READ_TIMEOUT).unwrap_or(false)
}

async fn caps_locked() -> Result<bool> {
    let (report, reading) = tokio::sync::oneshot::channel();
    read_indicators(move |read| {
        let _ = report.send(read);
    })?;
    tokio::time::timeout(READ_TIMEOUT, reading)
        .await
        .map_err(|_| DeskError::platform("读取远端大写锁定超时"))?
        .map_err(|_| DeskError::platform("远端键盘状态读取已停止"))?
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Focus {
    window: isize,
    focus: isize,
    thread: u32,
}

impl Focus {
    fn current() -> Option<Self> {
        unsafe {
            let window = GetForegroundWindow();
            if window.is_invalid() {
                return None;
            }
            let thread = GetWindowThreadProcessId(window, None);
            let mut info = GUITHREADINFO { cbSize: size_of::<GUITHREADINFO>() as u32, ..Default::default() };
            if thread == 0 || GetGUIThreadInfo(thread, &mut info).is_err() || info.hwndFocus.is_invalid() || GetForegroundWindow() != window {
                return None;
            }
            Some(Self { window: window.0 as isize, focus: info.hwndFocus.0 as isize, thread })
        }
    }

    fn layout(self) -> Option<isize> {
        let layout = unsafe { GetKeyboardLayout(self.thread) };
        (!layout.is_invalid()).then_some(layout.0 as isize)
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Shortcut {
    Caps,
    NextLayout,
}

impl Shortcut {
    fn for_action(action: InputAction, locked: bool) -> Self {
        if action == InputAction::ToggleCapsLock || locked { Self::Caps } else { Self::NextLayout }
    }

    fn events(self) -> &'static [(VIRTUAL_KEY, bool)] {
        match self {
            Self::Caps => &[(VK_CAPITAL, true), (VK_CAPITAL, false)],
            Self::NextLayout => &[(VK_LWIN, true), (VK_SPACE, true), (VK_SPACE, false), (VK_LWIN, false)],
        }
    }

    fn send(self, submit: impl FnMut(&[(VIRTUAL_KEY, bool)]) -> usize) -> Result<()> {
        send_shortcut(self.events(), submit)
    }
}

fn send_shortcut(events: &[(VIRTUAL_KEY, bool)], mut submit: impl FnMut(&[(VIRTUAL_KEY, bool)]) -> usize) -> Result<()> {
    let count = submit(events);
    if count == events.len() {
        return Ok(());
    }
    // Only undo key-downs in the accepted prefix. Never repeat a toggle or the shortcut.
    let mut held = Vec::new();
    for &(key, down) in &events[..count] {
        if down {
            held.push(key);
        } else {
            held.retain(|k| *k != key);
        }
    }
    let releases: Vec<_> = held.into_iter().rev().map(|k| (k, false)).collect();
    let mut pending = &releases[..];
    while !pending.is_empty() {
        let released = submit(pending);
        if released == 0 {
            return Err(DeskError::platform("远端系统未接受快捷键释放，请检查远端键盘"));
        }
        pending = &pending[released..];
    }
    Err(DeskError::platform("远端系统未完整接受快捷键"))
}

fn send_keys(events: &[(VIRTUAL_KEY, bool)]) -> usize {
    let inputs: Vec<_> = events
        .iter()
        .map(|&(k, down)| {
            let pressed = match k {
                VK_LWIN => quietdesk_core::keymap::pc::LEFT_WINDOWS,
                VK_LCONTROL => quietdesk_core::keymap::pc::LEFT_CONTROL,
                VK_LEFT => PcKey::Scan { code: 0x4B, extended: true },
                VK_RIGHT => PcKey::Scan { code: 0x4D, extended: true },
                _ => PcKey::Virtual(k.0),
            };
            key(pressed, down)
        })
        .collect();
    super::unattended::follow_input_desktop();
    unsafe { SendInput(&inputs, size_of::<INPUT>() as i32) as usize }
}

fn desktop_shortcut(action: RemoteDesktopAction) -> Option<&'static [(VIRTUAL_KEY, bool)]> {
    Some(match action {
        RemoteDesktopAction::PreviousSpace => {
            &[(VK_LWIN, true), (VK_LCONTROL, true), (VK_LEFT, true), (VK_LEFT, false), (VK_LCONTROL, false), (VK_LWIN, false)]
        }
        RemoteDesktopAction::NextSpace => &[(VK_LWIN, true), (VK_LCONTROL, true), (VK_RIGHT, true), (VK_RIGHT, false), (VK_LCONTROL, false), (VK_LWIN, false)],
        RemoteDesktopAction::MissionControl => &[(VK_LWIN, true), (VK_TAB, true), (VK_TAB, false), (VK_LWIN, false)],
        RemoteDesktopAction::ShowDesktop => &[(VK_LWIN, true), (VK_D, true), (VK_D, false), (VK_LWIN, false)],
        RemoteDesktopAction::LockScreen | RemoteDesktopAction::RestartSystem | RemoteDesktopAction::ShutDownSystem => return None,
    })
}

fn modifiers_held() -> bool {
    [VK_SHIFT, VK_CONTROL, VK_MENU, VK_LWIN, VK_RWIN].iter().any(|vk| unsafe { GetAsyncKeyState(i32::from(vk.0)) } < 0)
}

pub(super) fn desktop_action(action: RemoteDesktopAction) -> Result<()> {
    match action {
        RemoteDesktopAction::LockScreen => unsafe { LockWorkStation() }.map_err(|e| DeskError::platform(format!("无法锁定远端桌面：{e}"))),
        RemoteDesktopAction::RestartSystem => system_power(EWX_REBOOT),
        RemoteDesktopAction::ShutDownSystem => system_power(EWX_POWEROFF),
        _ => {
            if modifiers_held() {
                return Err(DeskError::platform("远端键盘有修饰键尚未松开"));
            }
            let shortcut = desktop_shortcut(action).ok_or_else(|| DeskError::platform("当前系统不支持该远端操作"))?;
            send_shortcut(shortcut, send_keys)
        }
    }
}

fn power_flags(action: EXIT_WINDOWS_FLAGS) -> EXIT_WINDOWS_FLAGS {
    action | EWX_FORCEIFHUNG
}

fn system_power(flags: EXIT_WINDOWS_FLAGS) -> Result<()> {
    unsafe {
        let mut token = HANDLE::default();
        OpenProcessToken(GetCurrentProcess(), TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY, &mut token)
            .map_err(|e| DeskError::platform(format!("无法获取关机权限：{e}")))?;
        let privilege = (|| {
            let mut luid = LUID::default();
            LookupPrivilegeValueW(PCWSTR::null(), SE_SHUTDOWN_NAME, &mut luid).map_err(|e| DeskError::platform(format!("无法查找关机权限：{e}")))?;
            let state = TOKEN_PRIVILEGES { PrivilegeCount: 1, Privileges: [LUID_AND_ATTRIBUTES { Luid: luid, Attributes: SE_PRIVILEGE_ENABLED }] };
            SetLastError(ERROR_SUCCESS);
            AdjustTokenPrivileges(token, false, Some(&state), 0, None, None).map_err(|e| DeskError::platform(format!("无法启用关机权限：{e}")))?;
            if GetLastError() == ERROR_NOT_ALL_ASSIGNED {
                return Err(DeskError::platform(format!("无法启用关机权限（系统错误 {}）", ERROR_NOT_ALL_ASSIGNED.0)));
            }
            Ok(())
        })();
        let _ = CloseHandle(token);
        privilege?;
        ExitWindowsEx(power_flags(flags), SHTDN_REASON_MAJOR_OTHER | SHTDN_REASON_MINOR_OTHER | SHTDN_REASON_FLAG_PLANNED)
            .map_err(|e| DeskError::platform(format!("无法请求系统关机或重启：{e}")))
    }
}

fn text_inputs(text: &str, submit_return: bool) -> Vec<INPUT> {
    let mut inputs = Vec::with_capacity(text.len() * 2 + 2);
    for unit in text.encode_utf16() {
        match unit {
            0x0A => inputs.extend([key(PcKey::Virtual(VK_RETURN.0), true), key(PcKey::Virtual(VK_RETURN.0), false)]),
            0x09 => inputs.extend([key(PcKey::Virtual(VK_TAB.0), true), key(PcKey::Virtual(VK_TAB.0), false)]),
            _ => inputs.extend(
                [KEYEVENTF_UNICODE, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP]
                    .map(|flags| INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: KEYBDINPUT { wScan: unit, dwFlags: flags, ..Default::default() } } }),
            ),
        }
    }
    if submit_return {
        inputs.extend([key(PcKey::Virtual(VK_RETURN.0), true), key(PcKey::Virtual(VK_RETURN.0), false)]);
    }
    inputs
}

pub(super) fn type_text(text: &str, submit_return: bool) -> Result<usize> {
    let focus = Focus::current().ok_or_else(|| DeskError::platform("请先在远端选中输入位置"))?;
    let inputs = text_inputs(text, submit_return);
    if modifiers_held() || Focus::current() != Some(focus) {
        return Err(DeskError::platform("远端输入位置已改变或有修饰键尚未松开"));
    }
    super::unattended::follow_input_desktop();
    let accepted = unsafe { SendInput(&inputs, size_of::<INPUT>() as i32) } as usize;
    if accepted == inputs.len() {
        return Ok(text.chars().count());
    }
    // All edges are adjacent down/up pairs. Only release the trailing accepted down.
    if !accepted.is_multiple_of(2) {
        let _ = unsafe { SendInput(&inputs[accepted..accepted + 1], size_of::<INPUT>() as i32) };
    }
    Err(DeskError::platform("远端系统未完整接受文字键入，请检查输入位置"))
}

fn feedback(message: &str, caps_locked: bool) -> InputFeedback {
    InputFeedback { message: message.into(), caps_locked }
}

fn unconfirmed(reason: &str, caps_locked: bool) -> InputActionOutcome {
    InputActionOutcome::Unconfirmed(InputFeedback { message: format!("{reason}，请点击远端输入位置后继续"), caps_locked })
}

fn observed(shortcut: Shortcut, before: bool, caps: bool, changed_layout: bool, last: bool) -> Option<InputActionOutcome> {
    use InputActionOutcome::Confirmed;
    match shortcut {
        Shortcut::Caps if before != caps => Some(Confirmed(feedback(if caps { "远端大写锁定已开启" } else { "远端大写锁定已关闭" }, caps))),
        Shortcut::NextLayout if before != caps => Some(unconfirmed("切换输入法时远端大写锁定状态发生了变化", caps)),
        Shortcut::NextLayout if changed_layout => Some(Confirmed(feedback("远端键盘布局已切换", caps))),
        Shortcut::Caps if last => Some(unconfirmed("远端大写锁定状态未改变", caps)),
        Shortcut::NextLayout if last => Some(unconfirmed("已发送 Win+Space，无法确认当前输入法", caps)),
        _ => None,
    }
}

pub(super) async fn input_action(action: InputAction, display_available: impl Fn() -> bool + Send) -> Result<InputActionOutcome> {
    let original = Focus::current().ok_or_else(|| DeskError::platform("请先在远端选中输入位置"))?;
    let before = caps_locked().await?;
    if !local_console() {
        return Err(DeskError::platform("远端控制台会话已改变"));
    }
    if Focus::current() != Some(original) || !display_available() {
        return Ok(unconfirmed("远端输入位置已改变", before));
    }
    if [VK_SHIFT, VK_CONTROL, VK_MENU, VK_LWIN, VK_RWIN, VK_SPACE, VK_CAPITAL].iter().any(|vk| unsafe { GetAsyncKeyState(i32::from(vk.0)) } < 0) {
        return Ok(unconfirmed("远端键盘有按键尚未松开", before));
    }
    let shortcut = Shortcut::for_action(action, before);
    let original_layout = original.layout();
    if let Err(error) = shortcut.send(send_keys) {
        return Ok(unconfirmed(&error.to_string(), caps_locked().await?));
    }
    let deadline = tokio::time::Instant::now() + Duration::from_millis(280);
    loop {
        tokio::time::sleep(Duration::from_millis(40)).await;
        let caps = caps_locked().await?;
        if Focus::current() != Some(original) || !display_available() {
            return Ok(unconfirmed("远端输入位置已改变", caps));
        }
        let changed_layout = original_layout.zip(original.layout()).is_some_and(|(a, b)| a != b);
        if let Some(outcome) = observed(shortcut, before, caps, changed_layout, tokio::time::Instant::now() >= deadline) {
            return Ok(outcome);
        }
    }
}

fn key(key: PcKey, down: bool) -> INPUT {
    let release = if down { KEYBD_EVENT_FLAGS(0) } else { KEYEVENTF_KEYUP };
    let input = match key {
        PcKey::Scan { code, extended } => {
            let prefix = if extended { KEYEVENTF_EXTENDEDKEY } else { KEYBD_EVENT_FLAGS(0) };
            KEYBDINPUT { wScan: code, dwFlags: KEYEVENTF_SCANCODE | prefix | release, ..Default::default() }
        }
        PcKey::Virtual(code) => KEYBDINPUT { wVk: VIRTUAL_KEY(code), dwFlags: release, ..Default::default() },
    };
    INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: input } }
}

fn mouse(flags: MOUSE_EVENT_FLAGS, data: i32, position: (i32, i32)) -> INPUT {
    INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 { mi: MOUSEINPUT { dx: position.0, dy: position.1, mouseData: data as u32, dwFlags: flags, ..Default::default() } },
    }
}

pub(super) fn contains(display: RECT, p: POINT) -> bool {
    (display.left..display.right).contains(&p.x) && (display.top..display.bottom).contains(&p.y)
}

pub(super) fn display_point(rect: RECT, x: f64, y: f64) -> POINT {
    POINT {
        x: rect.left + (x * f64::from(rect.right - rect.left - 1)).round() as i32,
        y: rect.top + (y * f64::from(rect.bottom - rect.top - 1)).round() as i32,
    }
}

fn normalized_pixel(pixel: i32, min: i32, end: i32, origin: i32, extent: i32) -> Option<i32> {
    // A normalized coordinate selects a pixel bin. On very wide desktops not every pixel is representable.
    let extent = u64::try_from(extent).ok().filter(|e| *e != 0)?;
    let offset = |v: i32| (i64::from(v) - i64::from(origin)).clamp(0, extent as i64) as u64;
    let low = (offset(min) * 65536).div_ceil(extent);
    let high = (offset(end) * 65536).div_ceil(extent);
    if low >= high {
        return None;
    }
    let center = ((offset(pixel) * 2 + 1) * 32768) / extent;
    Some(center.clamp(low, high - 1) as i32)
}

/// Every monitor: a pointer steered without a picture may cross to any of them.
pub(super) fn virtual_desktop() -> RECT {
    unsafe {
        let (left, top) = (GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN));
        RECT { left, top, right: left + GetSystemMetrics(SM_CXVIRTUALSCREEN), bottom: top + GetSystemMetrics(SM_CYVIRTUALSCREEN) }
    }
}

fn cursor_clip() -> Option<RECT> {
    let mut clip = RECT::default();
    unsafe {
        GetClipCursor(&mut clip).ok()?;
    }
    Some(clip)
}

fn absolute_move(p: POINT, display: RECT, clip: RECT) -> Option<INPUT> {
    // The system may have confined the cursor to a different screen or window.
    unsafe {
        let x = normalized_pixel(
            p.x,
            display.left.max(clip.left),
            display.right.min(clip.right),
            GetSystemMetrics(SM_XVIRTUALSCREEN),
            GetSystemMetrics(SM_CXVIRTUALSCREEN),
        )?;
        let y = normalized_pixel(
            p.y,
            display.top.max(clip.top),
            display.bottom.min(clip.bottom),
            GetSystemMetrics(SM_YVIRTUALSCREEN),
            GetSystemMetrics(SM_CYVIRTUALSCREEN),
        )?;
        Some(mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK, 0, (x, y)))
    }
}

struct RelativePointer {
    point: POINT,
    confined: bool,
    clip: RECT,
}

impl RelativePointer {
    fn new(display: RECT, point: POINT, clip: RECT) -> Option<Self> {
        if !contains(display, point) || !contains(clip, point) {
            return None;
        }
        let confined = display.left <= clip.left && display.top <= clip.top && clip.right <= display.right && clip.bottom <= display.bottom;
        Some(Self { point, confined, clip })
    }

    fn current(display: RECT) -> Option<Self> {
        let mut point = POINT::default();
        unsafe {
            GetCursorPos(&mut point).ok()?;
        }
        Self::new(display, point, cursor_clip()?)
    }

    fn movement(&self, display: RECT, dx: i32, dy: i32, absolute: impl FnOnce(POINT) -> Option<INPUT>) -> Option<INPUT> {
        if self.confined {
            // Windows may accelerate relative movement. An existing system or game clip keeps it on this display.
            return Some(mouse(MOUSEEVENTF_MOVE, 0, (dx, dy)));
        }
        absolute(POINT {
            x: self.point.x.saturating_add(dx).clamp(display.left, display.right - 1),
            y: self.point.y.saturating_add(dy).clamp(display.top, display.bottom - 1),
        })
    }
}

#[derive(Default)]
pub(super) struct MouseButtons {
    held: BTreeSet<MouseButton>,
    pending_releases: BTreeSet<MouseButton>,
}

impl MouseButtons {
    fn submit(&mut self, button: MouseButton, down: bool, on_target: bool, submit: impl FnOnce() -> bool) -> bool {
        // A rejected press has no corresponding release, including when the monitor has since disappeared.
        if self.held.contains(&button) == down || (down && !on_target) {
            return false;
        }
        if !submit() {
            if !down {
                self.pending_releases.insert(button);
            }
            return false;
        }
        if down {
            self.held.insert(button);
        } else {
            self.held.remove(&button);
            self.pending_releases.remove(&button);
        }
        true
    }

    pub(super) fn release_all(&mut self) {
        self.release(self.held.clone());
    }

    fn retry_releases(&mut self) {
        let pending = std::mem::take(&mut self.pending_releases);
        self.release(pending);
    }

    fn release(&mut self, buttons: BTreeSet<MouseButton>) {
        for button in buttons {
            self.submit(button, false, false, || send(&mut vec![button_input(button, false)]));
        }
    }
}

fn button_input(button: MouseButton, down: bool) -> INPUT {
    let (flags, data) = match (button, down) {
        (MouseButton::Left, true) => (MOUSEEVENTF_LEFTDOWN, 0),
        (MouseButton::Left, false) => (MOUSEEVENTF_LEFTUP, 0),
        (MouseButton::Right, true) => (MOUSEEVENTF_RIGHTDOWN, 0),
        (MouseButton::Right, false) => (MOUSEEVENTF_RIGHTUP, 0),
        (MouseButton::Middle, true) => (MOUSEEVENTF_MIDDLEDOWN, 0),
        (MouseButton::Middle, false) => (MOUSEEVENTF_MIDDLEUP, 0),
        (MouseButton::X1, true) => (MOUSEEVENTF_XDOWN, 1),
        (MouseButton::X1, false) => (MOUSEEVENTF_XUP, 1),
        (MouseButton::X2, true) => (MOUSEEVENTF_XDOWN, 2),
        (MouseButton::X2, false) => (MOUSEEVENTF_XUP, 2),
    };

    mouse(flags, data, (0, 0))
}

/// Injects operations in order. A missing display still permits releasing held input.
pub(super) fn inject(operations: &[InjectOp], display: Option<RECT>, buttons: &mut MouseButtons, gestures: &mut GestureHost) -> bool {
    // Revocation can arrive with an empty batch after the peer's previous button-up failed.
    buttons.retry_releases();
    let mut inputs = Vec::with_capacity(operations.len() + 1);
    let mut on_target = display.is_some();
    let mut anchor = None;
    let mut complete = on_target;
    let rect = display.unwrap_or_default();
    for operation in operations {
        if display.is_none()
            && !matches!(
                operation,
                InjectOp::Key { down: false, .. } | InjectOp::Button { down: false, .. } | InjectOp::CancelGestures | InjectOp::Gesture { .. }
            )
        {
            continue;
        }
        match *operation {
            InjectOp::Key { key: pressed, down } => {
                if !super::unattended::secure_attention(pressed, down) {
                    inputs.push(key(pressed, down));
                }
            }
            InjectOp::Move { x, y } => {
                let point = display_point(rect, x, y);
                let moved = cursor_clip().and_then(|clip| absolute_move(point, rect, clip));
                on_target = moved.is_some();
                complete &= on_target;
                inputs.extend(moved);
            }
            InjectOp::RelativeMove { dx, dy } => {
                let movement = RelativePointer::current(rect).and_then(|p| p.movement(rect, dx, dy, |point| absolute_move(point, rect, p.clip)));
                on_target = movement.is_some();
                complete &= on_target;
                inputs.extend(movement);
            }
            InjectOp::CurrentPointer => {
                let current = RelativePointer::current(rect);
                on_target = current.is_some_and(|p| {
                    if p.confined {
                        return true;
                    }
                    // Anchor the button or wheel and deliver it in the same SendInput batch.
                    anchor = absolute_move(p.point, rect, p.clip);
                    anchor.is_some()
                });
                complete &= on_target;
            }
            InjectOp::Button { button, down } => {
                complete &= buttons.submit(button, down, on_target, || {
                    inputs.extend(anchor.take());
                    inputs.push(button_input(button, down));
                    send(&mut inputs)
                });
            }
            InjectOp::Wheel { vertical, horizontal } if on_target => {
                inputs.extend(anchor.take());
                if vertical != 0 {
                    inputs.push(mouse(MOUSEEVENTF_WHEEL, vertical, (0, 0)));
                }
                if horizontal != 0 {
                    inputs.push(mouse(MOUSEEVENTF_HWHEEL, horizontal, (0, 0)));
                }
            }
            InjectOp::Wheel { .. } => {}
            InjectOp::Gesture { gesture, phase, x, y, relative } => {
                complete &= send(&mut inputs);
                complete &= gestures.gesture(gesture, phase, x, y, relative, display);
            }
            InjectOp::CancelGestures => {
                complete &= gestures.cancel();
            }
            InjectOp::CapsLock(wanted) => {
                // The lock state is read when the events before it have been delivered.
                complete &= send(&mut inputs);
                if (unsafe { GetKeyState(i32::from(VK_CAPITAL.0)) } & 1 != 0) != wanted {
                    let caps_lock = PcKey::Scan { code: 0x3A, extended: false };
                    inputs.extend([key(caps_lock, true), key(caps_lock, false)]);
                }
            }
        }
    }
    if !on_target {
        buttons.release_all();
    }
    complete & send(&mut inputs)
}

pub(super) fn release_keys(operations: &[InjectOp]) {
    let mut keys = operations
        .iter()
        .filter_map(|op| match *op {
            InjectOp::Key { key: pressed, down: false } => {
                super::unattended::secure_attention(pressed, false);
                Some(key(pressed, false))
            }
            _ => None,
        })
        .collect();
    send(&mut keys);
}

fn send(inputs: &mut Vec<INPUT>) -> bool {
    if inputs.is_empty() {
        return true;
    }
    super::unattended::follow_input_desktop();
    let sent = unsafe { SendInput(inputs, size_of::<INPUT>() as i32) } as usize;
    let complete = sent == inputs.len();
    if !complete {
        log::warn!("{} of {} input events were not accepted", inputs.len() - sent, inputs.len());
    }
    inputs.clear();
    complete
}

#[cfg(test)]
mod tests {
    #[test]
    fn elevated_foreground_blocks_everything_but_hover_only_blocks_presses() {
        for own in [false, true] {
            for down in [false, true] {
                for pointer in [false, true] {
                    assert_eq!(super::blocked_by_uipi(own, true, pointer, down), !own);
                    assert_eq!(super::blocked_by_uipi(own, false, pointer, down), !own && pointer && down);
                }
            }
        }
    }

    use super::*;
    use InputAction::{SwitchInputSource, ToggleCapsLock};
    use InputActionOutcome::{Confirmed, Unconfirmed};

    #[test]
    fn remote_power_forces_hung_apps_for_both_actions() {
        assert_eq!(power_flags(EWX_REBOOT), EWX_REBOOT | EWX_FORCEIFHUNG);
        assert_eq!(power_flags(EWX_POWEROFF), EWX_POWEROFF | EWX_FORCEIFHUNG);
    }

    #[test]
    fn desktop_shortcuts_use_the_windows_shell_controls() {
        assert_eq!(desktop_shortcut(RemoteDesktopAction::ShowDesktop), Some(&[(VK_LWIN, true), (VK_D, true), (VK_D, false), (VK_LWIN, false)][..]));
        assert_eq!(desktop_shortcut(RemoteDesktopAction::MissionControl), Some(&[(VK_LWIN, true), (VK_TAB, true), (VK_TAB, false), (VK_LWIN, false)][..]));
        for (action, arrow) in [(RemoteDesktopAction::PreviousSpace, VK_LEFT), (RemoteDesktopAction::NextSpace, VK_RIGHT)] {
            assert_eq!(
                desktop_shortcut(action),
                Some(&[(VK_LWIN, true), (VK_LCONTROL, true), (arrow, true), (arrow, false), (VK_LCONTROL, false), (VK_LWIN, false)][..])
            );
        }
    }

    #[test]
    fn text_injection_builds_balanced_unicode_and_control_key_pairs() {
        let inputs = text_inputs("你😀\t\n", true);
        let pairs: Vec<_> = inputs
            .iter()
            .map(|input| {
                assert_eq!(input.r#type, INPUT_KEYBOARD);
                let keyboard = unsafe { input.Anonymous.ki };
                (keyboard.wVk, keyboard.wScan, keyboard.dwFlags)
            })
            .collect();
        let unicode = KEYEVENTF_UNICODE;
        let up = KEYEVENTF_KEYUP;
        assert_eq!(
            pairs,
            [
                (VIRTUAL_KEY(0), 0x4F60, unicode),
                (VIRTUAL_KEY(0), 0x4F60, unicode | up),
                (VIRTUAL_KEY(0), 0xD83D, unicode),
                (VIRTUAL_KEY(0), 0xD83D, unicode | up),
                (VIRTUAL_KEY(0), 0xDE00, unicode),
                (VIRTUAL_KEY(0), 0xDE00, unicode | up),
                (VK_TAB, 0, KEYBD_EVENT_FLAGS(0)),
                (VK_TAB, 0, up),
                (VK_RETURN, 0, KEYBD_EVENT_FLAGS(0)),
                (VK_RETURN, 0, up),
                (VK_RETURN, 0, KEYBD_EVENT_FLAGS(0)),
                (VK_RETURN, 0, up),
            ]
        );
    }

    #[test]
    fn relative_mouse_keeps_full_native_delta_inside_an_existing_clip() {
        let display = RECT { left: -1200, right: 0, top: 40, bottom: 1020 };
        let point = POINT { x: -1, y: 40 };
        let pointer = RelativePointer::new(display, point, display).unwrap();
        let input = pointer.movement(display, 950, -600, |_| panic!("relative move was positioned absolutely")).unwrap();
        let m = unsafe { input.Anonymous.mi };
        assert_eq!((m.dwFlags, m.dx, m.dy), (MOUSEEVENTF_MOVE, 950, -600));
    }

    #[test]
    fn unlocked_multiscreen_pointer_stays_in_shared_pixels_and_stops_after_local_takeover() {
        let display = RECT { left: -1200, right: 0, top: 40, bottom: 1020 };
        let desktop = RECT { left: -1200, right: 1920, top: 0, bottom: 1080 };
        let pointer = RelativePointer::new(display, POINT { x: -5, y: 44 }, desktop).unwrap();
        let mut actual = None;
        pointer.movement(display, 200, -100, |p| {
            actual = Some(p);
            None
        });
        assert_eq!(actual, Some(POINT { x: -1, y: 40 }));
        assert!(RelativePointer::new(display, POINT { x: 0, y: 50 }, desktop).is_none());
    }

    #[test]
    fn absolute_coordinates_land_on_shared_pixel_across_virtual_desktop_boundaries() {
        for (origin, extent, min, end) in [(-1960, 5100, -40, 1900), (-64000, 84000, -1921, 0)] {
            for pixel in [min, min + 1, end - 2, end - 1] {
                let encoded = normalized_pixel(pixel, min, end, origin, extent).unwrap();
                let landed = i64::from(origin) + i64::from(encoded) * i64::from(extent) / 65536;
                assert!((i64::from(min)..i64::from(end)).contains(&landed));
                assert!((landed - i64::from(pixel)).abs() <= 1);
            }
        }
        assert!(normalized_pixel(0, 500, 499, 0, 3000).is_none());
    }

    #[test]
    fn only_accepted_button_downs_can_be_released_after_capture_is_lost() {
        let mut buttons = MouseButtons::default();
        let b = MouseButton::Left;
        assert!(!buttons.submit(b, true, false, || panic!("off-display press")));
        assert!(!buttons.submit(b, true, true, || false));
        assert!(!buttons.submit(b, false, false, || panic!("release of a rejected press")));
        assert!(buttons.submit(b, true, true, || true));
        assert!(!buttons.submit(b, false, false, || false));
        assert!(buttons.pending_releases.contains(&b));
        assert!(buttons.submit(b, false, false, || true));
        assert!(buttons.pending_releases.is_empty());
        assert!(!buttons.submit(b, false, true, || panic!("already released")));
    }

    #[test]
    fn short_press_closes_caps_before_it_cycles_the_input_source() {
        assert!(Shortcut::for_action(SwitchInputSource, true) == Shortcut::Caps);
        assert!(Shortcut::for_action(SwitchInputSource, false) == Shortcut::NextLayout);
        assert!(Shortcut::for_action(ToggleCapsLock, false) == Shortcut::Caps);
        assert!(Shortcut::for_action(ToggleCapsLock, true) == Shortcut::Caps);
    }

    #[test]
    fn partial_shortcuts_release_only_the_keys_that_went_down() {
        let events = Shortcut::NextLayout.events();
        for (accepted, remaining) in
            [(0, vec![]), (1, vec![(VK_LWIN, false)]), (2, vec![(VK_SPACE, false), (VK_LWIN, false)]), (3, vec![(VK_LWIN, false)]), (4, vec![])]
        {
            let mut releases = vec![];
            let result = Shortcut::NextLayout.send(|batch| {
                if batch == events {
                    return accepted;
                }
                // The driver accepts just one key-up at a time.
                releases.push(batch[0]);
                1
            });
            assert_eq!(result.is_ok(), accepted == events.len());
            assert_eq!(releases, remaining);
        }
    }

    #[test]
    fn failure_to_release_an_accepted_key_is_reported() {
        let error = Shortcut::Caps.send(|events| usize::from(events == Shortcut::Caps.events())).unwrap_err();
        assert!(error.to_string().contains("未接受快捷键释放"));
    }

    #[test]
    fn input_feedback_requires_an_observed_change() {
        assert!(observed(Shortcut::Caps, true, true, false, false).is_none());
        let Some(Confirmed(caps)) = observed(Shortcut::Caps, true, false, false, false) else { panic!("missing Caps confirmation") };
        assert!(!caps.caps_locked);
        assert!(matches!(observed(Shortcut::Caps, false, false, false, true), Some(Unconfirmed(_))));
        assert!(matches!(observed(Shortcut::NextLayout, false, false, true, false), Some(Confirmed(_))));
        assert!(matches!(observed(Shortcut::NextLayout, false, true, true, false), Some(Unconfirmed(_))));
        let Some(Unconfirmed(status)) = observed(Shortcut::NextLayout, false, false, false, true) else {
            panic!("same HKL cannot confirm TSF profile changes")
        };
        assert!(status.message.contains("已发送 Win+Space"));
        assert!(status.message.ends_with("请点击远端输入位置后继续"));
    }
}
