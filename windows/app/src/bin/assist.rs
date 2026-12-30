#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
fn main() {
    quietdesk_windows::win::assistance::run();
}

#[cfg(not(windows))]
fn main() {
    eprintln!("QuietDesk Assist requires Windows.");
}
