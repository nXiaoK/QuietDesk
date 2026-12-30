//! QuietDesk for Windows: shares this PC with, or controls, a machine running QuietDesk.
#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
fn main() {
    if quietdesk_windows::win::local_mute::run_guard_if_requested() {
        return;
    }
    if quietdesk_windows::win::unattended_service::run_service_if_requested()
        || quietdesk_windows::win::unattended::run_host_if_requested()
        || quietdesk_windows::win::unattended::run_setup_if_requested()
    {
        return;
    }
    if quietdesk_windows::win::update::run_special_mode_if_requested() {
        return;
    }
    quietdesk_windows::win::ui::run();
}

#[cfg(not(windows))]
fn main() {
    eprintln!("QuietDesk for Windows only runs on Windows; build it with scripts/build-windows.sh.");
    std::process::exit(1);
}
