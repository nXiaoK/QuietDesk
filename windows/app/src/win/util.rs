use quietdesk_core::DeskError;
use quietdesk_core::display::RemoteDisplayInfo;
use windows::Win32::Foundation::HWND;
use windows::Win32::System::Com::{COINIT_MULTITHREADED, CoInitializeEx, CoUninitialize};
use windows::core::PCWSTR;

/// A NUL-terminated UTF-16 copy for Win32 calls.
pub fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16().chain(Some(0)).collect()
}

pub fn from_wide(text: &[u16]) -> String {
    String::from_utf16_lossy(&text[..text.iter().position(|unit| *unit == 0).unwrap_or(text.len())])
}

pub fn display_label(display: &RemoteDisplayInfo) -> String {
    let name = display.name.replace(char::is_control, " ");
    let main = if display.is_main { super::localization::Message::primary_suffix.text() } else { "" };
    format!("{name}{main} · {} × {}", display.width, display.height)
}

/// A system failure with the step that hit it, for the user and the log.
pub fn failed(step: &str) -> impl Fn(windows::core::Error) -> DeskError + '_ {
    move |error| DeskError::platform(format!("{step}失败：{}（0x{:08X}）", error.message().trim(), error.code().0))
}

/// COM for the current thread, released when dropped.
pub struct Com;

impl Com {
    pub fn enter() -> Self {
        // A thread already initialised another way keeps working for the free-threaded objects used here.
        let _ = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
        Self
    }
}

impl Drop for Com {
    fn drop(&mut self) {
        unsafe { CoUninitialize() };
    }
}

use windows::Win32::UI::Shell::{FILEOPENDIALOGOPTIONS, FOS_OVERWRITEPROMPT};

pub(super) fn save_destination(owner: HWND, title: PCWSTR, filename: PCWSTR, extension: PCWSTR) -> windows::core::Result<std::path::PathBuf> {
    save_destination_with_options(owner, title, filename, extension, FILEOPENDIALOGOPTIONS::default())
}

pub(super) fn save_destination_overwrite(owner: HWND, title: PCWSTR, filename: PCWSTR, extension: PCWSTR) -> windows::core::Result<std::path::PathBuf> {
    save_destination_with_options(owner, title, filename, extension, FOS_OVERWRITEPROMPT)
}

fn save_destination_with_options(
    owner: HWND,
    title: PCWSTR,
    filename: PCWSTR,
    extension: PCWSTR,
    extra: FILEOPENDIALOGOPTIONS,
) -> windows::core::Result<std::path::PathBuf> {
    use std::os::windows::ffi::OsStringExt;
    use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance, CoTaskMemFree};
    use windows::Win32::UI::Shell::{FOS_DONTADDTORECENT, FOS_FORCEFILESYSTEM, FOS_PATHMUSTEXIST, FileSaveDialog, IFileSaveDialog, SIGDN_FILESYSPATH};
    unsafe {
        let picker: IFileSaveDialog = CoCreateInstance(&FileSaveDialog, None, CLSCTX_INPROC_SERVER)?;
        picker.SetOptions(FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST | FOS_DONTADDTORECENT | extra)?;
        picker.SetTitle(title)?;
        picker.SetFileName(filename)?;
        picker.SetDefaultExtension(extension)?;
        picker.Show(Some(owner))?;
        let value = picker.GetResult()?.GetDisplayName(SIGDN_FILESYSPATH)?;
        let path = std::path::PathBuf::from(std::ffi::OsString::from_wide(value.as_wide()));
        CoTaskMemFree(Some(value.0.cast()));
        Ok(path)
    }
}
