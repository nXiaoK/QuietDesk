//! Native session entry points shared by the workspace, viewer windows and WinCheck.
#[cfg(test)]
mod datagram_tests;
mod diagnostics;
mod host;
#[cfg(test)]
mod live_checks;
#[test]
#[ignore = "uses real input in a disposable Windows test VM only"]
fn isolated_remote_mouse_and_video() {
    live_checks::input::exercise(false);
}
#[test]
#[ignore = "uses a separate preview host and real input in a disposable Windows test VM only"]
fn isolated_remote_window_host() {
    live_checks::window::exercise();
}
mod viewer;

pub use super::account::verify_helper as verify_account_helper;
pub use super::account_helper::ViewerTarget;
pub use super::account_synced_relay::verify_relay_sync;
pub use super::diagnostic_export::ControlRoute as DiagnosticControlRoute;
pub use super::route_history::Reason as DiagnosticRouteSelection;
pub use crate::session_runtime::network_runtime;
pub use diagnostics::{verify_account_host, verify_id_connection};
pub use host::{ConnectionApproval, HostActivity, HostNotice, MappingConsent, Participant, serve_host, verify_account_failover};
pub(super) use host::{acquire_local_consent, serve_host_with_account};
use quietdesk_core::clipboard::{Exchange, Role};
use quietdesk_core::clipboard_session::SessionClipboard;
use std::sync::Arc;
#[cfg(test)]
pub(super) use viewer::PreviewDecoder;
pub use viewer::{DisplayGeometry, Frame, ViewerSink, run_viewer};
pub(super) use viewer::{ViewerLaunch, run_prepared_viewer};

pub(in crate::win) fn open_clipboard(role: Role, enabled: bool) -> Option<SessionClipboard> {
    use crate::win::clipboard_session::{NativeClipboard, storage_root};
    use crate::win::clipboard_storage::WindowsStorage;

    let exchange = Exchange::with_storage(role, storage_root().ok()?, enabled, true, Arc::new(WindowsStorage)).ok()?;
    let owner = NativeClipboard::start(exchange.input.clone(), false).ok()?;
    Some(SessionClipboard::new(exchange, move |action| owner.action(action)))
}

/// The name viewers see for this PC.
pub fn computer_name() -> String {
    std::env::var("COMPUTERNAME").ok().filter(|name| !name.is_empty()).unwrap_or_else(|| "Windows 电脑".to_string())
}

/// Where the log goes, and what the log must never contain: pairing codes, addresses, clipboard text or keys.
pub fn start_logging() {
    start_file_logging(local_logs(), "quietdesk", "info", true);
    super::crash_report::install();
    log::info!("QuietDesk for Windows {} (build {})", env!("QUIETDESK_VERSION"), env!("QUIETDESK_BUILD_NUMBER"));
}

pub(super) fn local_logs() -> std::path::PathBuf {
    log_directory(std::path::Path::new(&std::env::var_os("LOCALAPPDATA").unwrap_or_else(|| ".".into())))
}

pub(super) fn log_directory(local: &std::path::Path) -> std::path::PathBuf {
    local.join("QuietDesk").join("logs")
}

#[test]
fn logs_follow_the_selected_profile() {
    use std::path::Path;
    for root in ["user", "UnattendedState/Local"] {
        assert_eq!(log_directory(Path::new(root)), Path::new(root).join("QuietDesk/logs"));
    }
}

pub(super) fn start_file_logging(directory: std::path::PathBuf, basename: &str, filter: &str, background_cleanup: bool) {
    use flexi_logger::{Cleanup, Criterion, FileSpec, Logger, Naming};
    let started = Logger::try_with_str(filter).and_then(|logger| {
        logger
            .log_to_file(FileSpec::default().directory(&directory).basename(basename))
            .rotate(Criterion::Size(2 * 1024 * 1024), Naming::Numbers, Cleanup::KeepLogFiles(3))
            .cleanup_in_background_thread(background_cleanup)
            .format_for_files(flexi_logger::detailed_format)
            .start()
    });
    match started {
        // The handle lives as long as the process; dropping it would stop the logger.
        Ok(handle) => std::mem::forget(handle),
        Err(error) => eprintln!("logging is unavailable: {error}"),
    }
}
