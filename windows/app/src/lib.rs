//! QuietDesk for Windows: capture, codecs, input and windows around `quietdesk-core`.
#[cfg(all(test, not(windows)))]
#[path = "win/desktop_gate.rs"]
mod desktop_gate;
#[cfg(any(windows, test))]
mod display_modes;

#[cfg(windows)]
mod unattended_install;
#[cfg(windows)]
pub mod win;

#[cfg(any(windows, test))]
mod playback;

#[cfg(any(windows, test))]
mod capture_policy;

#[cfg(any(windows, test))]
mod native_inbox;

#[cfg(any(windows, test))]
mod session_runtime;

#[cfg(any(windows, test))]
pub mod shortcuts;

#[cfg(any(windows, test))]
mod sleep_policy;

#[cfg(any(windows, test))]
mod viewer_layout;
