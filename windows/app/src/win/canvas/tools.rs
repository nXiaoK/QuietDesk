use super::{Canvas, GWLP_USERDATA, GetWindowLongPtrW, HWND, WPARAM};
use super::{L, SessionPermission, chrome::MENU_PORT_MAPPING};
use crate::win::util::wide;
use quietdesk_core::messages::{RemoteDesktopAction, TypeTextRequest};
use quietdesk_core::viewer::ViewerCommand;
use std::sync::Arc;
use windows::Win32::Foundation::{HINSTANCE, LPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Controls::EM_SETLIMITTEXT;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::PCWSTR;

pub(super) const TYPE_TEXT: usize = 120;
pub(super) const CANCEL_TYPING: usize = 121;
pub(super) const DESKTOP: [(usize, RemoteDesktopAction, L); 7] = [
    (122, RemoteDesktopAction::PreviousSpace, L::desktop_previous),
    (123, RemoteDesktopAction::NextSpace, L::desktop_next),
    (124, RemoteDesktopAction::MissionControl, L::desktop_windows),
    (125, RemoteDesktopAction::ShowDesktop, L::desktop_reveal),
    (126, RemoteDesktopAction::LockScreen, L::desktop_lock),
    (127, RemoteDesktopAction::RestartSystem, L::desktop_restart),
    (128, RemoteDesktopAction::ShutDownSystem, L::desktop_shutdown),
];

#[derive(Default)]
pub(super) struct Tools {
    pub(super) typing: bool,
    pub(super) desktop: [bool; DESKTOP.len()],
    pending_typing: bool,
    cancelling: bool,
    pending_desktop: Option<usize>,
}

impl Tools {
    pub(super) fn unconfirmed_on_disconnect(&self) -> Option<&'static str> {
        self.pending_desktop.map(|index| DESKTOP[index].2.text()).or(self.pending_typing.then_some(L::type_remote.text()))
    }
}

impl Canvas {
    fn tools_unavailable(&self) -> Option<&'static str> {
        if !self.connected || !self.current_generation() || self.closing {
            Some(L::needs_connection.text())
        } else if !self.can_control || self.handoff_withdrawn {
            Some(L::no_control.text())
        } else if self.apps.catalog.blocks_input()
            || self.extension_tools.snapshot.is_some_and(|s| !s.permissions().contains(SessionPermission::VIEW | SessionPermission::INPUT))
        {
            Some(L::tool_grant.text())
        } else if self.view_only {
            Some(L::tool_view_only.text())
        } else if self.paused || self.pending_pause.is_some() {
            Some(L::tool_paused.text())
        } else {
            None
        }
    }

    pub(super) fn tool_unavailable(&self, id: usize) -> Option<&'static str> {
        self.tools_unavailable().or_else(|| {
            if id == TYPE_TEXT {
                return if !self.session_tools.typing {
                    Some(L::unsupported_tool.text())
                } else if self.session_tools.pending_typing {
                    Some(L::pending_typing.text())
                } else {
                    None
                };
            }
            let index = DESKTOP.iter().position(|&(item, _, _)| item == id)?;
            let permissions = DESKTOP[index].1.required_session_permissions();
            if self.apps.bound() || self.extension_tools.snapshot.is_some_and(|s| !s.permissions().contains(permissions)) {
                Some(L::tool_grant.text())
            } else if !self.session_tools.desktop[index] {
                Some(L::unsupported_tool.text())
            } else if self.session_tools.pending_desktop.is_some() {
                Some(L::pending_action.text())
            } else {
                None
            }
        })
    }

    pub(super) fn refresh_tools(&self) {
        let mapping_reason = if !self.connected || !self.current_generation() || self.closing {
            Some(L::needs_connection.text())
        } else if self.account_tools().is_none() {
            Some(L::mapping_missing.text())
        } else {
            None
        };
        self.chrome.set_tool(MENU_PORT_MAPPING, L::tool_map.text(), mapping_reason);
        self.chrome.set_tool(TYPE_TEXT, L::drawer_typing.text(), self.tool_unavailable(TYPE_TEXT));
        for (id, _, label) in DESKTOP {
            self.chrome.set_tool(id, label.text(), self.tool_unavailable(id));
        }
        let reason = if self.session_tools.cancelling {
            Some(L::cancel_requested.text())
        } else if !self.session_tools.pending_typing || !self.connected || !self.current_generation() {
            Some(L::no_pending_text.text())
        } else {
            None
        };
        self.chrome.set_tool(CANCEL_TYPING, L::cancel_text.text(), reason);
    }

    pub(super) fn typing_result(&mut self, result: quietdesk_core::messages::TypeTextResult) {
        self.session_tools.pending_typing = false;
        self.session_tools.cancelling = false;
        self.set_status(&if let Some(error) = result.error {
            if result.typed_count == 0 { L::type_error(error) } else { L::type_partial(result.typed_count, error) }
        } else if result.cancelled {
            L::type_cancelled(result.typed_count)
        } else {
            L::type_done(result.typed_count)
        });
    }

    pub(super) fn desktop_result(&mut self, result: quietdesk_core::messages::DesktopActionResult) {
        let Some(index) = self.session_tools.pending_desktop.take() else { return };
        let (_, action, label) = DESKTOP[index];
        let label = label.text();
        self.set_status(&if let Some(error) = result.error {
            let error: String = error.chars().filter(|c| !c.is_control()).take(240).collect();
            L::action_error(label, error)
        } else if action.is_power_action() {
            L::power_submitted(label)
        } else {
            L::action_done(label)
        });
    }
}

pub(super) unsafe fn command(window: HWND, canvas: *mut Canvas, id: usize) -> bool {
    if id == CANCEL_TYPING {
        let canvas = unsafe { &mut *canvas };
        if canvas.current_generation() && canvas.connected && canvas.session_tools.pending_typing && !canvas.session_tools.cancelling {
            canvas.send(ViewerCommand::CancelTypeText);
            canvas.session_tools.cancelling = true;
            canvas.set_status(L::wait_cancel.text());
        }
        return true;
    }
    let desktop = DESKTOP.iter().position(|&(item, _, _)| item == id);
    if id != TYPE_TEXT && desktop.is_none() {
        return false;
    }

    let (mailbox, generation, name, revision, display) = unsafe {
        let canvas = &mut *canvas;
        if let Some(reason) = canvas.tool_unavailable(id) {
            canvas.set_status(reason);
            return true;
        }
        canvas.release();
        (canvas.mailbox.clone(), canvas.generation, canvas.name.replace(char::is_control, " "), canvas.apps.catalog.revision(), canvas.presented_display)
    };
    let command = if let Some(index) = desktop {
        let (_, action, label) = DESKTOP[index];
        let confirmed = if action.is_power_action() { confirm_power(window, &name, label.text(), action) } else { Ok(true) };
        confirmed.map(|yes| yes.then_some(ViewerCommand::DesktopAction(action)))
    } else {
        typing_dialog(window).map(|text| text.map(|text| ViewerCommand::TypeText { text, submit_return: false }))
    };

    // Modal dialogs dispatch session events. Re-read the window and session before sending.
    let current = unsafe { GetWindowLongPtrW(window, GWLP_USERDATA) as *mut Canvas };
    if current != canvas {
        return true;
    }
    let canvas = unsafe { &mut *current };
    if !Arc::ptr_eq(&mailbox, &canvas.mailbox) || canvas.generation != generation {
        return true;
    }
    let command = match command {
        Ok(command) => command,
        Err(error) => {
            canvas.set_status(&L::action_unavailable(error));
            return true;
        }
    };
    if let Some(command) = command {
        // An application switch, display change or revoke/regrant must never redirect pending text or power actions.
        if canvas.apps.catalog.revision() != revision || canvas.presented_display != display {
            canvas.set_status(L::tool_scope.text());
            return true;
        }
        if let Some(reason) = canvas.tool_unavailable(id) {
            canvas.set_status(reason);
            return true;
        }
        canvas.send(command);
        if let Some(index) = desktop {
            canvas.session_tools.pending_desktop = Some(index);
            canvas.set_status(L::wait_action.text());
        } else {
            canvas.session_tools.pending_typing = true;
            canvas.set_status(L::wait_type.text());
        }
    } else {
        canvas.set_status(L::tool_cancelled.text());
    }
    true
}

fn power_warning(action: RemoteDesktopAction) -> &'static str {
    match action {
        RemoteDesktopAction::RestartSystem | RemoteDesktopAction::ShutDownSystem => L::power_warning.text(),
        _ => L::lock_warning.text(),
    }
}

fn confirm_power(parent: HWND, name: &str, label: &str, action: RemoteDesktopAction) -> windows::core::Result<bool> {
    let prompt = wide(&L::power_question(name, label, power_warning(action)));
    let answer = unsafe { MessageBoxW(Some(parent), PCWSTR(prompt.as_ptr()), L::power_title.wide(), MB_YESNO | MB_DEFBUTTON2 | MB_ICONWARNING) };
    if answer.0 == 0 { Err(windows::core::Error::from_thread()) } else { Ok(answer == IDYES) }
}

fn typing_dialog(parent: HWND) -> windows::core::Result<Option<String>> {
    let mut text = String::new();
    let instance = unsafe { GetModuleHandleW(None) }?;
    let result = unsafe {
        DialogBoxParamW(Some(HINSTANCE(instance.0)), PCWSTR(201usize as _), Some(parent), Some(typing_proc), LPARAM((&mut text as *mut String) as isize))
    };
    if result == -1 { Err(windows::core::Error::from_thread()) } else { Ok((result == IDOK.0 as isize).then_some(text)) }
}

unsafe extern "system" fn typing_proc(dialog: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> isize {
    unsafe {
        match message {
            WM_INITDIALOG => {
                SetWindowLongPtrW(dialog, GWLP_USERDATA, lparam.0);
                let _ = SetWindowTextW(dialog, L::type_remote.wide());
                for (id, label) in [(503, L::typing_hint), (IDOK.0, L::chat_send), (IDCANCEL.0, L::cancel)] {
                    let _ = SetDlgItemTextW(dialog, id, label.wide());
                }
                SendDlgItemMessageW(dialog, 501, EM_SETLIMITTEXT, WPARAM(2048), LPARAM(0));
                1
            }
            WM_COMMAND if wparam.0 as u16 == IDOK.0 as u16 => {
                let mut buffer = [0u16; 2049];
                let len = GetDlgItemTextW(dialog, 501, &mut buffer) as usize;
                let text = String::from_utf16_lossy(&buffer[..len]);
                match TypeTextRequest::new(&text, false) {
                    Ok(request) => {
                        *(GetWindowLongPtrW(dialog, GWLP_USERDATA) as *mut String) = request.text;
                        let _ = EndDialog(dialog, IDOK.0 as isize);
                    }
                    Err(_) => {
                        let text = text.replace("\r\n", "\n");
                        let label = if text.is_empty() {
                            L::type_empty
                        } else if text.len() > TypeTextRequest::MAXIMUM_UTF8_BYTES || text.chars().count() > TypeTextRequest::MAXIMUM_CHARACTER_COUNT {
                            L::type_large
                        } else {
                            L::type_invalid
                        };
                        let _ = SetDlgItemTextW(dialog, 502, label.wide());
                    }
                }
                1
            }
            WM_CLOSE | WM_COMMAND if message == WM_CLOSE || wparam.0 as u16 == IDCANCEL.0 as u16 => {
                let _ = EndDialog(dialog, IDCANCEL.0 as isize);
                1
            }
            _ => 0,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_restart_and_shutdown_warn_about_forced_closure() {
        assert_eq!(power_warning(RemoteDesktopAction::LockScreen), L::lock_warning.text());
        for action in [RemoteDesktopAction::RestartSystem, RemoteDesktopAction::ShutDownSystem] {
            let warning = power_warning(action);
            if crate::win::localization::english() {
                assert!(warning.contains("Unsaved work"));
                assert!(warning.contains("Windows hosts will force close"));
            } else {
                assert!(warning.contains("未保存的内容可能丢失"));
                assert!(warning.contains("被控端是 Windows 时，阻止关机的程序会被强制关闭"));
            }
        }
    }

    #[test]
    #[ignore = "opens an isolated typing dialog without attaching a session"]
    fn typing_dialog_has_localized_labels_and_cancels() {
        use std::cell::Cell;
        use windows::Win32::UI::Input::KeyboardAndMouse::GetActiveWindow;
        thread_local! {static CHECKED:Cell<bool>=const {Cell::new(false)};}
        unsafe extern "system" fn close_test(_: HWND, _: u32, timer: usize, _: u32) {
            unsafe {
                let dialog = GetActiveWindow();
                if GetDlgItem(Some(dialog), 501).is_err() {
                    return;
                }
                let _ = KillTimer(None, timer);
                let mut buf = [0u16; 128];
                let len = GetWindowTextW(dialog, &mut buf) as usize;
                let title = String::from_utf16_lossy(&buf[..len]);
                let matches = [(503, L::typing_hint), (IDOK.0, L::chat_send), (IDCANCEL.0, L::cancel)].into_iter().all(|(id, expected)| {
                    let len = GetDlgItemTextW(dialog, id, &mut buf) as usize;
                    String::from_utf16_lossy(&buf[..len]) == expected.text()
                });
                CHECKED.set(matches && title == L::type_remote.text());
                let _ = PostMessageW(Some(dialog), WM_COMMAND, WPARAM(IDCANCEL.0 as usize), LPARAM(0));
            }
        }
        let timer = unsafe { SetTimer(None, 0, 100, Some(close_test)) };
        assert_ne!(timer, 0);
        let result = typing_dialog(HWND::default());
        let _ = unsafe { KillTimer(None, timer) };
        assert!(result.unwrap().is_none());
        assert!(CHECKED.get());
    }

    #[test]
    #[ignore = "opens a confirmation dialog on an isolated interactive desktop"]
    fn power_confirmation_defaults_to_no_and_returns_cancelled() {
        use windows::Win32::UI::Input::KeyboardAndMouse::{GetActiveWindow, GetFocus};

        unsafe extern "system" fn choose_default(_: HWND, _: u32, timer: usize, _: u32) {
            unsafe {
                let dialog = GetActiveWindow();
                let Ok(no_button) = GetDlgItem(Some(dialog), IDNO.0) else { return };
                let mut text = [0; 64];
                let count = GetWindowTextW(dialog, &mut text) as usize;
                if String::from_utf16_lossy(&text[..count]) != L::power_title.text() {
                    return;
                }
                let _ = KillTimer(None, timer);
                let id = if GetFocus() == no_button { IDNO } else { IDYES };
                let _ = PostMessageW(Some(dialog), WM_COMMAND, WPARAM(id.0 as usize), LPARAM(0));
            }
        }

        // This only opens the confirmation dialog. The test never queues a session command.
        let timer = unsafe { SetTimer(None, 0, 100, Some(choose_default)) };
        assert_ne!(timer, 0);
        let result = confirm_power(HWND::default(), "SYNTHETIC", L::desktop_restart.text(), RemoteDesktopAction::RestartSystem);
        let _ = unsafe { KillTimer(None, timer) };
        assert!(!result.unwrap());
    }
}
