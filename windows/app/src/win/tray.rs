//! The main window owns the notification icon and the desktop's single running copy.
use super::localization::Message as L;
use super::util::wide;
use quietdesk_workspace_protocol::tray::Item;
pub(super) use quietdesk_workspace_protocol::tray::{Action, Model, Participant};
use std::cell::Cell;
use windows::Win32::Foundation::*;
use windows::Win32::System::Threading::{CreateMutexExW, MUTEX_MODIFY_STATE, ReleaseMutex, SYNCHRONIZATION_SYNCHRONIZE, WaitForSingleObject};
use windows::Win32::UI::Shell::{
    NIF_ICON, NIF_MESSAGE, NIF_SHOWTIP, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_MODIFY, NIM_SETVERSION, NIN_SELECT, NOTIFYICON_VERSION_4, NOTIFYICONDATAW,
    Shell_NotifyIconW,
};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{PCWSTR, w};

pub(super) const CALLBACK: u32 = WM_APP + 60;
pub(super) const REOPEN: u32 = WM_APP + 61;
pub(super) const EXIT: usize = 0x1f10;
const NIN_KEYSELECT: u32 = NIN_SELECT | 1;

pub(super) struct Instance(HANDLE);

impl Instance {
    pub fn acquire(class_name: &str, background: bool) -> windows::core::Result<Option<Self>> {
        let name = wide(&format!("Local\\{class_name}"));
        let class_name = wide(class_name);
        let class = PCWSTR(class_name.as_ptr());
        let access = SYNCHRONIZATION_SYNCHRONIZE | MUTEX_MODIFY_STATE;
        unsafe {
            let mutex = match CreateMutexExW(None, PCWSTR(name.as_ptr()), 0, access.0) {
                Ok(mutex) => mutex,
                Err(error) if error.code() == ERROR_ACCESS_DENIED.to_hresult() && FindWindowW(class, None).is_ok() => {
                    if !background {
                        Self::activate(class);
                    }
                    return Ok(None);
                }
                Err(error) => return Err(error),
            };
            for _ in 0..100 {
                match WaitForSingleObject(mutex, 0) {
                    WAIT_OBJECT_0 | WAIT_ABANDONED => return Ok(Some(Self(mutex))),
                    WAIT_TIMEOUT if background || Self::activate(class) => break,
                    WAIT_TIMEOUT => std::thread::sleep(std::time::Duration::from_millis(50)),
                    _ => {
                        let error = windows::core::Error::from_thread();
                        let _ = CloseHandle(mutex);
                        return Err(error);
                    }
                }
            }
            let _ = CloseHandle(mutex);
        }
        Ok(None)
    }

    fn activate(class: PCWSTR) -> bool {
        unsafe {
            let Ok(window) = FindWindowW(class, None) else { return false };
            let mut pid = 0;
            GetWindowThreadProcessId(window, Some(&mut pid));
            let _ = AllowSetForegroundWindow(pid);
            let _ = PostMessageW(Some(window), REOPEN, WPARAM(0), LPARAM(0));
            true
        }
    }
}

impl Drop for Instance {
    fn drop(&mut self) {
        unsafe {
            let _ = ReleaseMutex(self.0);
            let _ = CloseHandle(self.0);
        }
    }
}

pub(super) struct Tray {
    window: HWND,
    icon: HICON,
    taskbar_created: u32,
    displayed: Cell<Option<bool>>,
}

impl Tray {
    pub fn new(window: HWND, icon: HICON) -> Self {
        unsafe {
            // Keep an explicit exit command available even if Explorer is unavailable.
            let menu = GetSystemMenu(window, false);
            let _ = AppendMenuW(menu, MF_SEPARATOR, 0, None);
            let _ = AppendMenuW(menu, MF_STRING, EXIT, L::quit_app.wide());
            Self { window, icon, taskbar_created: RegisterWindowMessageW(w!("TaskbarCreated")), displayed: Cell::new(None) }
        }
    }

    pub fn explorer_restarted(&self, message: u32) -> bool {
        if message != 0 && message == self.taskbar_created {
            self.displayed.set(None);
            return true;
        }
        false
    }

    fn data(&self) -> NOTIFYICONDATAW {
        NOTIFYICONDATAW { cbSize: size_of::<NOTIFYICONDATAW>() as u32, hWnd: self.window, uID: 1, ..Default::default() }
    }

    pub fn refresh(&self, sharing: bool) -> bool {
        if self.displayed.get() == Some(sharing) {
            return true;
        }
        let mut data = self.data();
        data.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP | NIF_SHOWTIP;
        data.uCallbackMessage = CALLBACK;
        data.hIcon = self.icon;
        let status = if sharing { L::sharing_on } else { L::share_inactive };
        let tip = wide(&format!("QuietDesk · {}", status.text()));
        data.szTip[..tip.len()].copy_from_slice(&tip);
        unsafe {
            if !Shell_NotifyIconW(NIM_MODIFY, &data).as_bool() {
                if !Shell_NotifyIconW(NIM_ADD, &data).as_bool() {
                    self.displayed.set(None);
                    return false;
                }
                data.Anonymous.uVersion = NOTIFYICON_VERSION_4;
                let _ = Shell_NotifyIconW(NIM_SETVERSION, &data);
            }
        }
        self.displayed.set(Some(sharing));
        true
    }

    pub fn remove(&self) {
        if self.displayed.take().is_some() {
            let _ = unsafe { Shell_NotifyIconW(NIM_DELETE, &self.data()) };
        }
    }

    pub fn click(&self, event: LPARAM, model: Model) -> Option<Action> {
        match event.0 as u16 as u32 {
            NIN_SELECT | NIN_KEYSELECT | WM_LBUTTONUP => Some(Action::Show),
            WM_CONTEXTMENU | WM_RBUTTONUP => self.menu(model),
            _ => None,
        }
    }

    fn menu(&self, model: Model) -> Option<Action> {
        let mut actions = Vec::new();
        let menu = create_menu(model.items(), &mut actions).ok()?;
        unsafe {
            let mut point = POINT::default();
            let _ = GetCursorPos(&mut point);
            let _ = SetForegroundWindow(self.window);
            let action = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, point.x, point.y, None, self.window, None);
            let _ = DestroyMenu(menu);
            let _ = PostMessageW(Some(self.window), WM_NULL, WPARAM(0), LPARAM(0));
            actions.get((action.0 as usize).checked_sub(1)?).cloned()
        }
    }
}

fn create_menu(items: Vec<Item>, actions: &mut Vec<Action>) -> windows::core::Result<HMENU> {
    unsafe {
        let menu = CreatePopupMenu()?;
        for item in items {
            let result = match item {
                Item::Button(title, action) => {
                    actions.push(action);
                    AppendMenuW(menu, MF_STRING, actions.len(), PCWSTR(wide(title).as_ptr()))
                }
                Item::Separator => AppendMenuW(menu, MF_SEPARATOR, 0, None),
                Item::Group(title, children) => create_menu(children, actions).and_then(|sub| {
                    // No user-supplied accelerator, tab or keyboard hint.
                    let label = wide(&quietdesk_core::messages::device_display_name(&title).replace('&', "&&"));
                    let result = AppendMenuW(menu, MF_POPUP, sub.0 as usize, PCWSTR(label.as_ptr()));
                    if result.is_err() {
                        let _ = DestroyMenu(sub);
                    }
                    result
                }),
            };
            if let Err(error) = result {
                let _ = DestroyMenu(menu);
                return Err(error);
            }
        }
        Ok(menu)
    }
}

#[test]
fn menu_keeps_session_and_guest_commands_separate_and_escapes_mnemonics() {
    let model = Model {
        english: true,
        requested: true,
        sessions: vec![("out".into(), "A & B\tCtrl+K\nfoo".into())],
        guests: vec![Participant { id: "in".into(), name: "C".into(), controls: false }],
    };
    let mut actions = Vec::new();
    let menu = create_menu(model.items(), &mut actions).unwrap();
    unsafe {
        let mut label = [0u16; 128];
        let count = GetMenuStringW(menu, 6, Some(&mut label), MF_BYPOSITION);
        DestroyMenu(menu).unwrap();
        assert_eq!(String::from_utf16_lossy(&label[..count as usize]), "Session · A && B Ctrl+K foo");
    }
    assert!(actions.contains(&Action::Disconnect("out".into())));
    assert!(actions.contains(&Action::Remove("in".into())));
    assert!(!actions.contains(&Action::Remove("out".into())));
    assert!(matches!(actions.last(), Some(Action::Quit)));
}
