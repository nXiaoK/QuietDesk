//! Stable codes shared with the Swift media session. Observations never feed
//! back into routing decisions and contain no device, endpoint or raw session ID.
use super::{MediaPath, RoutedStream};
use serde::Serialize;
use std::collections::VecDeque;
use tokio::time::Instant;
use uuid::Uuid;

pub(crate) mod cause {
    pub const INITIAL: u8 = 1;
    pub const RECOVERY: u8 = 2;
    pub const RETRY: u8 = 3;
    pub const CLOSED: u8 = 4;
    pub const RELAY_HANDSHAKE: u8 = 5;
    pub const INVALID_RECORD: u8 = 6;
    pub const INITIAL_PROBE: u8 = 10;
    pub const RECOVERY_PROBE: u8 = 11;
    pub const PROBE_TIMEOUT: u8 = 12;
    pub const PROBE_FAILED: u8 = 13;
    pub const NO_PONG: u8 = 14;
    pub const MEDIA_TIMEOUT: u8 = 15;
    pub const DEGRADED: u8 = 16;

    pub(crate) fn known(code: &u8) -> bool {
        matches!(code, 1..=6 | 10..=17)
    }
}

pub(crate) fn connection_id(session: Uuid) -> u32 {
    let digest = openssl::sha::sha256(format!("QuietDesk media trace v1/{session}").as_bytes());
    (u32::from_be_bytes(digest[..4].try_into().unwrap()) & i32::MAX as u32).max(1)
}

pub(crate) fn age(at: Option<Instant>, now: Instant) -> Option<u32> {
    at.map(|start| now.saturating_duration_since(start).as_millis().min(86_400_000) as u32)
}

#[derive(Clone, Copy, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaPathObservation {
    #[serde(rename = "connectionID")]
    pub connection_id: u32,
    pub phase: u8,
    pub epoch: u32,
    pub path: u8,
    pub cause: Option<u8>,
    pub failure: Option<u8>,
    pub retry_ms: Option<u32>,
    pub pong_age_ms: Option<u32>,
    pub video_age_ms: Option<u32>,
    pub decode_age_ms: Option<u32>,
    pub feedback_age_ms: Option<u32>,
    pub repair_age_ms: Option<u32>,
    pub expired_age_ms: Option<u32>,
}

impl MediaPathObservation {
    pub(crate) fn is_disruption(self) -> bool {
        matches!(self.phase, phase::REQUESTED | phase::RETRY_SCHEDULED) && matches!(self.cause, Some(cause::NO_PONG | cause::MEDIA_TIMEOUT | cause::DEGRADED))
    }
}

#[derive(Default)]
pub(super) struct Progress {
    pub host_report: crate::connection_report::ConnectionReport,
    pub pong: Option<Instant>,
    pub video: Option<Instant>,
    pub decode: Option<Instant>,
    pub feedback: Option<Instant>,
    pub repair: Option<Instant>,
    pub expired: Option<Instant>,
    pub pending: VecDeque<MediaPathObservation>,
}

impl Progress {
    fn snapshot(&self, route: RoutedStream, phase: u8, failure: Option<u8>, retry_ms: Option<u32>) -> MediaPathObservation {
        let now = Instant::now();
        MediaPathObservation {
            connection_id: connection_id(route.stream.session_id),
            epoch: route.stream.transport_epoch,
            phase,
            failure,
            retry_ms,
            path: match route.path {
                MediaPath::Udp => 1,
                MediaPath::Tcp => 2,
                MediaPath::Shared => 3,
            },
            cause: route.cause,
            pong_age_ms: age(self.pong, now),
            video_age_ms: age(self.video, now),
            decode_age_ms: age(self.decode, now),
            feedback_age_ms: age(self.feedback, now),
            repair_age_ms: age(self.repair, now),
            expired_age_ms: age(self.expired, now),
        }
    }

    pub(super) fn host(&self, route: RoutedStream, phase: u8, failure: Option<u8>) {
        let event = self.snapshot(route, phase, failure, None);
        self.host_report.media(event);
        log::info!("host media {event:?}");
    }

    pub(super) fn viewer(&mut self, route: RoutedStream, phase: u8, failure: Option<u8>, retry_ms: Option<u32>) {
        let entry = self.snapshot(route, phase, failure, retry_ms);
        log::info!("viewer media {entry:?}");
        if self.pending.len() == 8 {
            self.pending.pop_front();
        }
        self.pending.push_back(entry);
    }
}

pub(super) mod phase {
    pub const REQUESTED: u8 = 1;
    pub const COMMITTED: u8 = 2;
    pub const ABORTED: u8 = 3;
    pub const PROBE_FAILED: u8 = 5;
    pub const RETRY_SCHEDULED: u8 = 6;
}

pub(super) mod failure {
    pub const CANCELLED: u8 = 1;
    pub const REMOTE: u8 = 2;
    pub const DELIVERY: u8 = 3;
    pub const TIMEOUT: u8 = 4;
    pub const DECODER: u8 = 5;
    pub const UNAVAILABLE: u8 = 6;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn media_trace_is_short_scoped_and_matches_swift() {
        let session = Uuid::parse_str("12345678-1234-5678-9abc-def012345678").unwrap();
        assert_eq!(connection_id(session), 829710127);
        let now = Instant::now();
        assert_eq!(age(None, now), None);
        assert_eq!(age(Some(now + std::time::Duration::from_secs(1)), now), Some(0));
        assert_eq!(age(Some(now), now + std::time::Duration::from_secs(90_000)), Some(86_400_000));
    }
}
