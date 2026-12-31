//! Authenticated media datagrams and the bidirectional path challenge shared by both desktop roles.
mod retry;
use crate::datagram_transport::{self, DatagramEvent, DatagramSender, DatagramTransport};
use crate::media::{MediaControl, MediaOperation, age, cause, connection_id};
use crate::relay::MediaRecovery;
use openssl::rand::rand_bytes;
use retry::{Evidence, Failure, Recovery};
use std::collections::VecDeque;
use std::net::SocketAddr;
use std::time::Duration;
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;
use tokio::time::Instant;

const PROBE_SIZE: usize = 1024;
const MEDIA_PROBE_SIZE: usize = datagram_transport::MAX_DATAGRAM;
const PROBE_INTERVAL: Duration = Duration::from_millis(200);
const FAST_PROBE_INTERVAL: Duration = Duration::from_millis(50);
const NONCE_LIFETIME: Duration = Duration::from_secs(1);
const MAX_OUTSTANDING_PROBES: usize = (NONCE_LIFETIME.as_millis() / FAST_PROBE_INTERVAL.as_millis()) as usize;
const PROBE_TIMEOUT: Duration = Duration::from_secs(5);

pub(crate) enum PathEvent {
    Verified,
    Lost,
    FreshPong(uuid::Uuid),
    Record(u8, Vec<u8>),
}

#[derive(Default)]
struct Challenge {
    outstanding: VecDeque<([u8; 16], Instant, usize)>,
    last_size: usize,
    received: bool,
    last_pong: Option<Instant>,
    evidence: Option<Evidence>,
    relay: Option<MediaRecovery>,
}

impl Challenge {
    fn recovering(relay: Option<MediaRecovery>) -> Self {
        Self { evidence: Some(Evidence::default()), relay, ..Self::default() }
    }

    fn reset(&mut self) {
        *self = if self.evidence.is_some() { Self::recovering(self.relay.take()) } else { Self::default() };
    }

    // TCP can still be playing through a new DTLS handshake while the outer
    // lease keeps its old direct route. If only small challenges survive,
    // try the proven relay once, inside the existing five-second budget.
    fn try_relay(&mut self, now: Instant, resumed: Instant) -> bool {
        if !(Duration::from_millis(1600)..=PROBE_TIMEOUT - NONCE_LIFETIME).contains(&now.saturating_duration_since(resumed))
            || !self.received
            || !self.evidence.as_ref().is_some_and(|proof| proof.small_only(now))
            || !self.relay.as_ref().is_some_and(|relay| relay.request(now, false))
        {
            return false;
        }
        // No outstanding nonce or partial proof from direct may verify relay.
        *self = Self::recovering(None);
        true
    }

    fn ping(&mut self, now: Instant, test_media: bool, send: impl FnOnce(Vec<u8>) -> bool) {
        let mut nonce = [0; 16];
        if rand_bytes(&mut nonce).is_err() {
            return;
        }
        let size = if test_media && self.last_size == PROBE_SIZE { MEDIA_PROBE_SIZE } else { PROBE_SIZE };
        let mut bytes = vec![0; size];
        bytes[0] = 1;
        bytes[1..17].copy_from_slice(&nonce);
        if send(bytes) {
            self.last_size = size;
            self.outstanding.retain(|(_, sent, _)| now.duration_since(*sent) < NONCE_LIFETIME);
            if self.outstanding.len() == MAX_OUTSTANDING_PROBES {
                self.outstanding.pop_front();
            }
            self.outstanding.push_back((nonce, now, size));
        }
    }

    fn pong(&mut self, bytes: &[u8], now: Instant) -> Option<Duration> {
        if !matches!(bytes.len(), PROBE_SIZE | MEDIA_PROBE_SIZE) {
            return None;
        }
        let matched = self.outstanding.iter().position(|(nonce, _, size)| bytes.len() == *size && bytes[1..17] == *nonce)?;
        let (_, sent, _) = self.outstanding.remove(matched)?;
        let elapsed = now.checked_duration_since(sent)?;
        if elapsed >= NONCE_LIFETIME {
            return None;
        }
        self.last_pong = Some(now);
        if let Some(evidence) = &mut self.evidence {
            evidence.record(sent, now, bytes.len() == MEDIA_PROBE_SIZE);
        }
        Some(elapsed.max(Duration::from_millis(1)))
    }

    fn verified(&self, now: Instant) -> bool {
        self.received
            && self.last_pong.is_some_and(|seen| now.duration_since(seen) < NONCE_LIFETIME)
            && self.evidence.as_ref().is_none_or(|proof| proof.ready(now))
    }
}

#[derive(Clone, Copy)]
struct Measurement {
    rtt: Duration,
    pong: Option<Instant>,
    timed_out: bool,
}

struct PathDriver {
    send: DatagramSender,
    events: mpsc::Receiver<PathEvent>,
    paused: watch::Sender<bool>,
    fresh_probe: watch::Sender<Option<uuid::Uuid>>,
    rtt: watch::Receiver<Measurement>,
    task: JoinHandle<()>,
}

impl Drop for PathDriver {
    fn drop(&mut self) {
        self.task.abort();
    }
}

#[derive(Clone, Copy)]
struct Endpoint {
    addr: SocketAddr,
    host: bool,
    key: [u8; 32],
    session: uuid::Uuid,
    media_probe: bool,
}

pub(crate) struct DatagramPath {
    pub meter: Option<crate::viewer::DatagramMeter>,
    relayed: bool,
    credentials: Option<Endpoint>,
    recovery: Recovery,
    last_pong: Option<Instant>,
    last_loss: u8,
    retry_observation: Option<(u8, bool, Instant)>,
    listen_after: Option<Instant>,
    probe_by: Option<Instant>,
    endpoint: Option<SocketAddr>,
    pub host_observer: Option<datagram_transport::HostSocketObserver>,
    pub peer_control: crate::relay::DesktopCandidates,
    pub relay_recovery: Option<MediaRecovery>,
    driver: Option<PathDriver>,
    started: bool,
    paused: bool,
    verified: bool,
    rtt: Duration,
}

impl DatagramPath {
    pub fn new(endpoint: Option<SocketAddr>) -> Self {
        Self {
            meter: None,
            relayed: false,
            credentials: None,
            recovery: Recovery::default(),
            last_pong: None,
            last_loss: cause::CLOSED,
            retry_observation: None,
            listen_after: None,
            probe_by: None,
            endpoint,
            host_observer: None,
            peer_control: Default::default(),
            relay_recovery: None,
            driver: None,
            started: false,
            paused: false,
            verified: false,
            rtt: Duration::from_millis(50),
        }
    }

    pub fn request_relay_probes(&mut self, request: &mut MediaControl, relayed: bool) {
        self.relayed = relayed;
        request.media_probe_v1 = relayed.then_some(true);
    }

    /// Called before sending the first host offer or processing the first accepted viewer offer.
    pub fn offer(&mut self, offer: &MediaControl, host: bool) -> bool {
        if self.started || offer.operation != MediaOperation::Offer {
            return self.credentials.is_some();
        }
        self.started = true;
        let Some(endpoint) = self.endpoint else { return false };
        if !host && offer.path.as_deref() == Some("tcp") {
            return false;
        }
        let (Some(session), Some(key)) = (offer.session_id, offer.datagram_key.as_deref().and_then(|bytes| <[u8; 32]>::try_from(bytes).ok())) else {
            return false;
        };
        let target = Endpoint { addr: endpoint, host, key, session, media_probe: (host || self.relayed) && offer.media_probe_v1 == Some(true) };
        if !self.start_driver(target) {
            return false;
        }
        self.credentials = Some(target);
        true
    }

    fn start_driver(&mut self, target: Endpoint) -> bool {
        let Endpoint { addr, host, key, session, media_probe } = target;
        let io = if host {
            datagram_transport::observed_host(addr, key, session, self.host_observer.as_ref())
        } else {
            datagram_transport::viewer(addr, key, session)
        };
        let Ok(io) = io else {
            if self.credentials.is_none() {
                log::info!("media DTLS endpoint unavailable");
            }
            return false;
        };
        // The first probe may finish during the initial reliable cutover. Recovery probes have their own budget.
        self.probe_by = (!host).then(|| Instant::now() + PROBE_TIMEOUT);
        // Screen configuration and keyframe requests may await a slow driver. Keep path probes live throughout.
        let send = io.sender();
        let (events, received) = mpsc::channel(128);
        let (paused, pause_events) = watch::channel(self.paused);
        let (rtt, measured_rtt) = watch::channel(Measurement { rtt: self.rtt, pong: None, timed_out: false });
        let (fresh_probe, probes) = watch::channel(None);
        let recovering = media_probe && !host && self.recovery.deadline().is_some();
        let challenge = if recovering { Challenge::recovering(self.relay_recovery.clone()) } else { Challenge::default() };
        let task = tokio::spawn(drive(io, events, pause_events, probes, rtt, media_probe, challenge));
        self.driver = Some(PathDriver { send, events: received, paused, fresh_probe, rtt: measured_rtt, task });
        true
    }

    pub fn enabled(&self) -> bool {
        self.endpoint.is_some()
    }

    pub fn verified(&self) -> bool {
        self.verified
    }

    pub fn rtt(&self) -> Duration {
        self.driver.as_ref().map_or(self.rtt, |io| io.rtt.borrow().rtt)
    }

    pub fn last_pong(&self) -> Option<Instant> {
        self.driver.as_ref().and_then(|io| io.rtt.borrow().pong).or(self.last_pong)
    }

    pub fn last_loss(&self) -> u8 {
        self.last_loss
    }

    pub fn take_retry(&mut self) -> Option<(u8, bool, u32)> {
        let (cause, failed_probe, at) = self.retry_observation.take()?;
        Some((cause, failed_probe, age(Some(Instant::now()), at)?))
    }

    pub fn authenticated(&self) -> bool {
        self.driver.as_ref().is_some_and(|io| io.send.authenticated())
    }

    pub fn authenticated_peer(&self) -> Option<SocketAddr> {
        self.driver.as_ref()?.send.authenticated_peer()
    }

    pub fn peer_assist_secret(&self) -> Option<[u8; 32]> {
        let ep = self.credentials?;
        Some(crate::relay::peer_assist_secret(&ep.key, ep.session))
    }

    pub fn retire(&mut self) {
        self.retire_after(Failure::Other);
    }

    pub fn invalid_record(&mut self) {
        self.retire_after(Failure::InvalidRecord);
    }

    pub fn playback_interrupted(&mut self) {
        self.retire_after(Failure::Interrupted);
    }

    pub fn media_committed(&mut self, udp: bool) {
        if self.credentials.is_some_and(|ep| !ep.host && ep.media_probe) {
            self.recovery.relay_committed(udp, Instant::now());
        }
    }

    fn retire_after(&mut self, cause: Failure) {
        if let Some(driver) = self.driver.take() {
            let measurement = *driver.rtt.borrow();
            self.last_pong = measurement.pong.or(self.last_pong);
            let timed_out = measurement.timed_out || self.probe_by.is_some_and(|at| Instant::now() >= at);
            self.last_loss = match (cause, self.verified, timed_out) {
                (Failure::Liveness, true, true) => cause::NO_PONG,
                (Failure::Liveness, true, false) => cause::CLOSED,
                (Failure::Liveness, false, true) => cause::PROBE_TIMEOUT,
                (Failure::Liveness, false, false) => cause::PROBE_FAILED,
                (Failure::Interrupted, _, _) => cause::DEGRADED,
                (Failure::InvalidRecord, _, _) => cause::INVALID_RECORD,
                (Failure::Other, _, _) => cause::MEDIA_TIMEOUT,
            };
            drop(driver);
            self.schedule_probe(Instant::now(), cause);
        }
        self.probe_by = None;
        self.verified = false;
    }

    fn schedule_probe(&mut self, now: Instant, cause: Failure) {
        if self.credentials.is_some_and(|endpoint| endpoint.host) {
            // Dropping the DTLS task releases its socket on the runtime. Re-bind for the viewer's next attempt.
            self.listen_after = Some(now + PROBE_INTERVAL);
        } else {
            self.recovery.failed(now, cause);
            if let Some(target) = self.credentials {
                let trace = connection_id(target.session);
                let pong = age(self.last_pong, now);
                self.retry_observation = self.recovery.deadline().map(|at| (self.last_loss, !self.verified, at));
                let retry = self.recovery.deadline().and_then(|at| age(Some(now), at));
                log::info!("viewer UDP retry connectionID={trace} cause={} retryMs={retry:?} pongAgeMs={pong:?}", self.last_loss);
            }
        }
    }

    pub fn pause(&mut self, paused: bool) {
        self.recovery.pause(paused, Instant::now());
        if paused {
            self.probe_by = None;
        } else if self.driver.is_some() && !self.verified && self.credentials.is_some_and(|endpoint| !endpoint.host) {
            self.probe_by = Some(Instant::now() + PROBE_TIMEOUT);
        }
        self.paused = paused;
        if let Some(io) = &self.driver {
            io.paused.send_if_modified(|value| std::mem::replace(value, paused) != paused);
        }
    }

    pub fn probe_transaction(&self, id: Option<uuid::Uuid>) {
        if let Some(io) = &self.driver {
            io.fresh_probe.send_if_modified(|value| std::mem::replace(value, id) != id);
        }
    }

    pub fn send_payload(&self, kind: u8, bytes: &[u8]) -> bool {
        if bytes.len() >= datagram_transport::MAX_DATAGRAM {
            return false;
        }
        let mut record = Vec::with_capacity(1 + bytes.len());
        record.push(kind);
        record.extend_from_slice(bytes);
        self.send(record)
    }

    pub fn send(&self, record: Vec<u8>) -> bool {
        let bytes = record.len();
        let sent = self.verified && !self.paused && self.driver.as_ref().is_some_and(|io| io.send.try_send(record));
        if sent && let Some(meter) = &self.meter {
            meter(bytes, 0);
        }
        sent
    }

    pub async fn next(&mut self) -> PathEvent {
        loop {
            if self.driver.is_none() {
                let Some(target) = self.credentials else { return std::future::pending().await };
                let deadline = if target.host { self.listen_after } else { self.recovery.deadline() };
                let Some(at) = deadline.filter(|_| !self.paused) else { return std::future::pending().await };
                tokio::time::sleep_until(at).await;
                self.listen_after = None;
                if !self.start_driver(target) {
                    if target.host {
                        self.listen_after = Some(Instant::now() + Duration::from_secs(2));
                    } else {
                        self.last_loss = cause::PROBE_FAILED;
                        self.schedule_probe(Instant::now(), Failure::Other);
                    }
                }
                continue;
            }
            let io = self.driver.as_mut().expect("a datagram driver is running");
            let event = tokio::select! {
                event = io.events.recv() => event,
                _ = async { match self.probe_by {
                    Some(at) => tokio::time::sleep_until(at).await,
                    None => std::future::pending().await,
                }} => None,
            };
            self.rtt = io.rtt.borrow_and_update().rtt;
            let event =
                event.filter(|event| !matches!(event, PathEvent::Verified | PathEvent::FreshPong(_)) || (!io.events.is_closed() && io.send.authenticated()));
            match event {
                Some(PathEvent::Record(_, _) | PathEvent::FreshPong(_)) if self.paused => continue,
                Some(PathEvent::Verified) => {
                    self.verified = true;
                    self.probe_by = None;
                    self.retry_observation = None;
                    self.recovery.selected(Instant::now());
                    return PathEvent::Verified;
                }
                None | Some(PathEvent::Lost) => {
                    self.retire_after(Failure::Liveness);
                    return PathEvent::Lost;
                }
                Some(event) => {
                    if let (Some(meter), PathEvent::Record(_, bytes)) = (&self.meter, &event) {
                        meter(0, bytes.len());
                    }
                    return event;
                }
            }
        }
    }
}

async fn drive(
    mut io: DatagramTransport,
    events: mpsc::Sender<PathEvent>,
    mut pause_events: watch::Receiver<bool>,
    mut probes: watch::Receiver<Option<uuid::Uuid>>,
    measured_rtt: watch::Sender<Measurement>,
    media_probe: bool,
    mut challenge: Challenge,
) {
    let mut resumed = Instant::now();
    let mut next_ping = resumed;
    let mut ready = false;
    let mut verified = false;
    let mut paused = *pause_events.borrow_and_update();
    let mut pending_probe = *probes.borrow_and_update();
    loop {
        let incoming = tokio::select! {
            event = io.next() => event,
            changed = probes.changed() => {
                if changed.is_err() { return }
                pending_probe = *probes.borrow_and_update();
                if pending_probe.is_some() {
                    challenge.outstanding.clear();
                    next_ping = Instant::now();
                }
                continue;
            }
            changed = pause_events.changed() => {
                if changed.is_err() { return }
                paused = *pause_events.borrow_and_update();
                resumed = Instant::now();
                next_ping = resumed;
                challenge.reset();
                continue;
            }
            _ = tokio::time::sleep_until(next_ping), if ready && !paused => {
                let now = Instant::now();
                if !verified && challenge.try_relay(now, resumed) {
                    log::info!("viewer UDP recovery received only small echoes, requested a relay trial");
                    // Allow the lease tick to dispatch the release before
                    // collecting fresh, full-size echoes on the new route.
                    next_ping = now + Duration::from_millis(150);
                    continue;
                }
                let last = challenge.last_pong.unwrap_or(resumed).max(resumed);
                let age = now.duration_since(last);
                let overdue = age >= Duration::from_millis(360);
                let retry = media_probe && verified && age >= (measured_rtt.borrow().rtt * 2).clamp(Duration::from_millis(360), Duration::from_millis(600));
                next_ping = now + if pending_probe.is_some() { FAST_PROBE_INTERVAL } else if retry { Duration::from_millis(75) } else { PROBE_INTERVAL };
                challenge.ping(now, media_probe && (!verified || overdue), |ping| io.try_send(ping));
                if (verified && now.duration_since(last) >= NONCE_LIFETIME) || (!verified && now.duration_since(resumed) >= PROBE_TIMEOUT) {
                    measured_rtt.send_modify(|value| value.timed_out = true);
                    log::info!("media UDP challenge timed out");
                    break;
                }
                continue;
            }
        };
        match incoming {
            DatagramEvent::Ready => {
                log::info!("media DTLS authenticated");
                ready = true;
                resumed = Instant::now();
                next_ping = resumed;
            }
            DatagramEvent::Closed => {
                log::info!("media DTLS closed (authenticated={ready}, verified={verified})");
                break;
            }
            DatagramEvent::Data(mut bytes) => {
                let now = Instant::now();
                match bytes.first().copied() {
                    Some(1) if bytes.len() == PROBE_SIZE || (media_probe && bytes.len() == MEDIA_PROBE_SIZE) => {
                        bytes[0] = 2;
                        io.try_send(bytes);
                        challenge.received = true;
                    }
                    Some(2) if !paused => {
                        if let Some(rtt) = challenge.pong(&bytes, now) {
                            measured_rtt.send_replace(Measurement { rtt, pong: Some(now), timed_out: false });
                            if let Some(id) = pending_probe
                                && events.try_send(PathEvent::FreshPong(id)).is_ok()
                            {
                                pending_probe = None;
                            }
                        }
                    }
                    Some(kind) if verified && !paused => {
                        // Media loss is handled by NACK. A slow decoder must never hold the next pong.
                        let _ = events.try_send(PathEvent::Record(kind, bytes));
                    }
                    _ => continue,
                }
                if !paused && !verified && challenge.verified(now) {
                    verified = true;
                    challenge.evidence = None;
                    challenge.relay = None;
                    log::info!("media UDP path verified");
                    if events.send(PathEvent::Verified).await.is_err() {
                        return;
                    }
                }
            }
        }
    }
    // Dropping the sender preserves event order and reports loss after any queued records.
}

#[cfg(test)]
mod tests {
    use super::*;

    fn recovery_pair(proxy: Option<SocketAddr>, relay: Option<MediaRecovery>) -> (DatagramPath, DatagramPath, SocketAddr) {
        let address = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        let offer = MediaControl {
            operation: MediaOperation::Offer,
            session_id: Some(uuid::Uuid::new_v4()),
            datagram_key: Some(vec![7; 32]),
            media_probe_v1: Some(true),
            path: Some("udp".into()),
            ..crate::media::ViewerMedia::request()
        };
        let mut host = DatagramPath::new(Some(address));
        let mut viewer = DatagramPath::new(Some(proxy.unwrap_or(address)));
        viewer.relay_recovery = relay;
        viewer.request_relay_probes(&mut crate::media::ViewerMedia::request(), true);
        viewer.recovery.failed(Instant::now(), Failure::Other);
        assert!(host.offer(&offer, true));
        assert!(viewer.offer(&offer, false));
        (host, viewer, address)
    }

    #[tokio::test]
    async fn relayed_recovery_waits_for_sustained_full_sized_dtls_echoes() {
        let start = Instant::now();
        let (mut host, mut viewer, _) = recovery_pair(None, None);
        tokio::time::timeout(Duration::from_secs(4), async {
            assert!(matches!(host.next().await, PathEvent::Verified));
            assert!(matches!(viewer.next().await, PathEvent::Verified));
            assert!(start.elapsed() >= Duration::from_millis(600));
            assert!(viewer.send(vec![3, 123]));
            assert!(matches!(host.next().await, PathEvent::Record(3, bytes) if bytes == [3, 123]));
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn a_recovery_probe_can_leave_a_small_only_direct_route_and_reverify_udp() {
        use crate::relay::RecoveryAction;
        use tokio::net::UdpSocket;

        let proxy = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let lease = MediaRecovery::default();
        let (_host, mut viewer, server) = recovery_pair(Some(proxy.local_addr().unwrap()), Some(lease.clone()));

        // Forward actual DTLS traffic. Drop only host-to-viewer large records
        // until the authenticated peer lease consumes a release request.
        let mut client = None;
        let mut buf = [0; 2048];
        let mut blocked = 0;
        let mut released = None;
        let mut tick = tokio::time::interval(Duration::from_millis(50));
        loop {
            tokio::select! {
                _ = tick.tick() => {
                    if lease.poll(Instant::now(), released.is_none(), true) == RecoveryAction::Release {
                        assert!(blocked >= 3);
                        released = Some(Instant::now());
                    }
                }
                packet = proxy.recv_from(&mut buf) => {
                    let (n, from) = packet.unwrap();
                    let dest = if from == server {
                        const DTLS_APPLICATION_DATA: u8 = 23;
                        if released.is_none() && n > MEDIA_PROBE_SIZE && buf[0] == DTLS_APPLICATION_DATA {
                            blocked += 1;
                            continue;
                        }
                        client.expect("host responds to the viewer")
                    } else {
                        client = Some(from);
                        server
                    };
                    proxy.send_to(&buf[..n], dest).await.unwrap();
                }
                event = viewer.next() => {
                    assert!(matches!(event, PathEvent::Verified), "the original recovery window must suffice");
                    assert!(released.expect("did not leave direct").elapsed() >= Duration::from_millis(600));
                    break;
                }
            }
        }
    }

    #[test]
    fn recovery_needs_recent_small_echoes_and_an_authenticated_relay_and_must_restart_evidence() {
        use crate::relay::RecoveryAction;

        let lease = MediaRecovery::default();
        let start = Instant::now();
        let at = |ms| start + Duration::from_millis(ms);
        let mut probe = Challenge::recovering(Some(lease.clone()));
        let small = |probe: &mut Challenge, base: u64| {
            probe.received = true;
            for t in [400, 800, 1200, 1600] {
                probe.evidence.as_mut().unwrap().record(at(base + t), at(base + t + 10), false);
            }
        };
        small(&mut probe, 0);
        lease.poll(at(1700), true, false);
        assert!(!probe.try_relay(at(1700), start));
        assert_eq!(lease.poll(at(1700), true, true), RecoveryAction::Keep);
        assert!(!probe.try_relay(at(1700), at(200)));
        assert!(!probe.try_relay(at(1890), start)); // expired lease snapshot
        lease.poll(at(2200), true, true);
        assert!(!probe.try_relay(at(2200), start)); // expired echoes
        probe.reset();
        assert!(probe.evidence.is_some() && !probe.received);
        small(&mut probe, 2200);
        probe.evidence.as_mut().unwrap().record(at(3850), at(3860), true);
        lease.poll(at(3900), true, true);
        assert!(!probe.try_relay(at(3900), at(2200)));
        probe.reset();
        small(&mut probe, 3900);
        let mut echo = Vec::new();
        probe.ping(at(5600), true, |ping| {
            echo = ping;
            true
        });
        lease.poll(at(5600), true, true);
        assert!(!probe.try_relay(at(5600), start)); // no remaining probe budget
        assert!(probe.try_relay(at(5600), at(3900)));
        assert_eq!(lease.poll(at(5600), true, true), RecoveryAction::Release);
        assert!(probe.pong(&echo, at(5610)).is_none());
        assert!(!probe.received && !probe.verified(at(5610)));
        probe.reset();
        small(&mut probe, 5700);
        lease.poll(at(7400), true, true);
        assert!(!probe.try_relay(at(7400), at(5700))); // at most one release per driver
    }

    #[tokio::test]
    async fn a_slow_capture_worker_cannot_starve_the_media_path_challenges() {
        let reservation = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        let address = reservation.local_addr().unwrap();
        drop(reservation);
        let offer = MediaControl {
            operation: MediaOperation::Offer,
            session_id: Some(uuid::Uuid::new_v4()),
            datagram_key: Some(vec![7; 32]),
            path: Some("udp".into()),
            ..crate::media::ViewerMedia::request()
        };
        let mut host = DatagramPath::new(Some(address));
        let mut viewer = DatagramPath::new(Some(address));
        assert!(host.offer(&offer, true));
        assert!(viewer.offer(&offer, false));
        tokio::time::timeout(Duration::from_secs(4), async {
            assert!(matches!(viewer.next().await, PathEvent::Verified));
            assert!(matches!(host.next().await, PathEvent::Verified));
            // Neither session reads events while the encoder is reconfiguring.
            tokio::time::sleep(NONCE_LIFETIME * 2).await;
            assert!(host.rtt() < Duration::from_millis(50));
            assert!(viewer.rtt() < Duration::from_millis(50));
            assert!(viewer.send(vec![3, 123]));
            assert!(matches!(host.next().await, PathEvent::Record(3, bytes) if bytes == [3, 123]));
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn a_queued_verification_cannot_upgrade_after_the_driver_has_lost_its_peer() {
        let address = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        let offer = MediaControl {
            operation: MediaOperation::Offer,
            session_id: Some(uuid::Uuid::new_v4()),
            datagram_key: Some(vec![7; 32]),
            path: Some("udp".into()),
            ..crate::media::ViewerMedia::request()
        };
        let mut host = DatagramPath::new(Some(address));
        let mut viewer = DatagramPath::new(Some(address));
        assert!(host.offer(&offer, true));
        assert!(viewer.offer(&offer, false));
        tokio::time::timeout(Duration::from_secs(5), async {
            assert!(matches!(host.next().await, PathEvent::Verified));
            let io = viewer.driver.as_ref().unwrap();
            while io.events.is_empty() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            assert!(io.send.authenticated());
            host.retire();
            while !io.events.is_closed() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            assert!(!io.send.authenticated());
            assert!(matches!(viewer.next().await, PathEvent::Lost));
            assert!(!viewer.verified());
            let (cause, probe, retry_ms) = viewer.take_retry().expect("unverified path has a retry");
            assert!(probe && matches!(cause, cause::PROBE_TIMEOUT | cause::PROBE_FAILED));
            assert!((29_000..=30_000).contains(&retry_ms));
            assert!(viewer.take_retry().is_none());
        })
        .await
        .unwrap();
    }

    #[test]
    fn relay_media_probes_require_opt_in_and_a_matching_echo_size() {
        let mut path = DatagramPath::new(Some("127.0.0.1:51000".parse().unwrap()));
        let mut request = crate::media::ViewerMedia::request();
        path.request_relay_probes(&mut request, false);
        assert!(!serde_json::to_value(&request).unwrap().as_object().unwrap().contains_key("mediaProbeV1"));
        path.request_relay_probes(&mut request, true);
        assert_eq!(serde_json::to_value(&request).unwrap()["mediaProbeV1"], true);
        request.validate().unwrap();
        let mut host = crate::media::HostMedia::default();
        let [crate::media::HostMediaEvent::Send(offer)] = &host.control(&request, false).unwrap()[..] else { panic!("missing offer") };
        assert_eq!(offer.media_probe_v1, Some(true));
        assert_eq!(MEDIA_PROBE_SIZE, 1101);

        let mut challenge = Challenge::default();
        let mut replies = Vec::new();
        let now = Instant::now();
        for enabled in [true, true, true, false] {
            challenge.ping(now, enabled, |mut packet| {
                packet[0] = 2;
                replies.push(packet);
                true
            });
        }
        assert_eq!(replies.iter().map(Vec::len).collect::<Vec<_>>(), [1024, 1101, 1024, 1024]);
        assert_eq!(challenge.pong(&replies[1][..1024], now), None);
        assert!(challenge.pong(&replies[1], now).is_some());
        assert_eq!(challenge.pong(&replies[1], now), None);
    }

    #[test]
    fn both_directions_and_a_fresh_matching_nonce_are_required() {
        fn send_probe(challenge: &mut Challenge, at: Instant) -> Vec<u8> {
            let mut pong = None;
            challenge.ping(at, false, |mut data| {
                assert_eq!(data.len(), PROBE_SIZE);
                assert_eq!(data[0], 1);
                data[0] = 2;
                pong = Some(data);
                true
            });
            pong.unwrap()
        }

        let now = Instant::now();
        let mut challenge = Challenge::default();
        let lost = send_probe(&mut challenge, now);
        let second_at = now + PROBE_INTERVAL;
        let mut reply = send_probe(&mut challenge, second_at);
        assert_ne!(reply, lost);
        let answered = second_at + Duration::from_millis(5);
        reply[5] ^= 1;
        assert_eq!(challenge.pong(&reply, answered), None);
        reply[5] ^= 1;
        assert_eq!(challenge.pong(&reply, answered), Some(Duration::from_millis(5)));
        assert!(!challenge.verified(answered));
        challenge.received = true;
        assert!(challenge.verified(answered));
        assert_eq!(challenge.pong(&reply, answered), None);

        let delayed_at = second_at + PROBE_INTERVAL;
        let delayed = send_probe(&mut challenge, delayed_at);
        let newer = send_probe(&mut challenge, delayed_at + PROBE_INTERVAL);
        assert_ne!(delayed, newer);
        let delayed_rtt = Duration::from_millis(270);
        let later = delayed_at + delayed_rtt;
        assert_eq!(challenge.pong(&delayed, later), Some(delayed_rtt));
        let expired = later + NONCE_LIFETIME;
        assert!(!challenge.verified(expired));
        assert_eq!(challenge.pong(&newer, expired), None);
    }

    #[tokio::test]
    async fn fast_recovery_accepts_only_the_pong_to_the_new_transaction_challenge() {
        let address = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        let key = [7; 32];
        let session = uuid::Uuid::new_v4();
        let offer = MediaControl {
            operation: MediaOperation::Offer,
            session_id: Some(session),
            datagram_key: Some(key.to_vec()),
            path: Some("udp".into()),
            ..crate::media::ViewerMedia::request()
        };
        let mut host = DatagramPath::new(Some(address));
        assert!(host.offer(&offer, true));
        let mut peer = datagram_transport::viewer(address, key, session).unwrap();
        async fn ping(peer: &mut DatagramTransport) -> Vec<u8> {
            loop {
                match peer.next().await {
                    DatagramEvent::Data(bytes) if bytes.first() == Some(&1) => return bytes,
                    DatagramEvent::Closed => panic!("authenticated datagram peer closed"),
                    _ => {}
                }
            }
        }
        tokio::time::timeout(Duration::from_secs(5), async {
            assert!(matches!(peer.next().await, DatagramEvent::Ready));
            let mut previous = ping(&mut peer).await;
            assert!(peer.try_send(previous.clone())); // Other direction of the admission proof.
            previous[0] = 2;
            assert!(peer.try_send(previous));
            assert!(matches!(host.next().await, PathEvent::Verified));
            let mut old = ping(&mut peer).await;
            let id = uuid::Uuid::new_v4();
            host.probe_transaction(Some(id));
            let mut current = loop {
                let candidate = ping(&mut peer).await;
                if candidate != old {
                    break candidate;
                }
            };
            old[0] = 2;
            assert!(peer.try_send(old));
            assert!(tokio::time::timeout(Duration::from_millis(80), host.next()).await.is_err());
            current[0] = 2;
            assert!(peer.try_send(current.clone()));
            assert!(matches!(host.next().await, PathEvent::FreshPong(answer) if answer == id));
            assert!(peer.try_send(current));
            assert!(tokio::time::timeout(Duration::from_millis(80), host.next()).await.is_err());
            // A valid answer still sitting in the session queue cannot authorize an IDR after path loss.
            host.probe_transaction(Some(uuid::Uuid::new_v4()));
            loop {
                let mut next = ping(&mut peer).await;
                next[0] = 2;
                assert!(peer.try_send(next));
                if tokio::time::timeout(Duration::from_millis(30), async {
                    while host.driver.as_ref().unwrap().events.is_empty() {
                        tokio::time::sleep(Duration::from_millis(2)).await;
                    }
                })
                .await
                .is_ok()
                {
                    break;
                }
            }
            drop(peer);
            while !host.driver.as_ref().unwrap().events.is_closed() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            assert!(matches!(host.next().await, PathEvent::Lost));
        })
        .await
        .unwrap();
    }
}
