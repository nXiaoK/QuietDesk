#[cfg(windows)]
mod host;
#[cfg(windows)]
pub use host::{AssistanceHost, LaunchError};

/// The local panel's coarse assistance state.
#[derive(Clone, Copy, Debug, Eq, PartialEq, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum State {
    Ready,
    Starting,
    Waiting,
    Confirmation,
    Approved,
    Connected,
    Stopping,
    Denied,
    Revoked,
    Expired,
    Ended,
    Closed,
    #[serde(other)]
    Unknown,
}
