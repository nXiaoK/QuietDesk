use super::L;
use quietdesk_core::unattended_password;
use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Controls::EM_SETLIMITTEXT;
use windows::Win32::UI::Input::KeyboardAndMouse::EnableWindow;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::PCWSTR;

struct Prompt {
    incorrect: bool,
    answer: Option<String>,
}

pub(super) fn request(parent: HWND, incorrect: bool) -> Option<String> {
    let instance = unsafe { GetModuleHandleW(None) }.ok()?;
    let mut prompt = Prompt { incorrect, answer: None };
    unsafe {
        DialogBoxParamW(Some(instance.into()), PCWSTR(210usize as _), Some(parent), Some(dialog_proc), LPARAM(std::ptr::from_mut(&mut prompt) as isize));
    }
    prompt.answer
}

unsafe extern "system" fn dialog_proc(dialog: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> isize {
    unsafe {
        match message {
            WM_INITDIALOG => {
                SetWindowLongPtrW(dialog, GWLP_USERDATA, lparam.0);
                let incorrect = (*(lparam.0 as *const Prompt)).incorrect;
                let _ = SetWindowTextW(dialog, L::unattended_pin.wide());
                let _ = SetDlgItemTextW(dialog, 502, if incorrect { L::invalid_pin } else { L::enter_pin }.wide());
                let _ = SetDlgItemTextW(dialog, IDOK.0, L::connect.wide());
                let _ = SetDlgItemTextW(dialog, IDCANCEL.0, L::cancel.wide());
                SendDlgItemMessageW(dialog, 501, EM_SETLIMITTEXT, WPARAM(6), LPARAM(0));
                1
            }
            WM_COMMAND if (wparam.0 as u16 == 501 && (wparam.0 >> 16) as u32 == EN_CHANGE) || wparam.0 as u16 == IDOK.0 as u16 => {
                let mut digits = [0u16; 7];
                let count = GetDlgItemTextW(dialog, 501, &mut digits) as usize;
                let pin = String::from_utf16_lossy(&digits[..count]);
                let valid = unattended_password::valid(&pin);
                if let Ok(button) = GetDlgItem(Some(dialog), IDOK.0) {
                    let _ = EnableWindow(button, valid);
                }
                if valid && wparam.0 as u16 == IDOK.0 as u16 {
                    (*(GetWindowLongPtrW(dialog, GWLP_USERDATA) as *mut Prompt)).answer = Some(pin);
                    let _ = EndDialog(dialog, IDOK.0 as isize);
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
