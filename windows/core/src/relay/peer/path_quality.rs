//! Viewer comparison of the authenticated outer paths. Probes stay inside
//! QDP1, never duplicate video, and cannot nominate a route on their own.
use super::{RelayCandidateKind, RelayPeerAssistMode, RemoteEntry};
use std::collections::VecDeque;

#[derive(Default)]
struct ProbeHistory {
    rtt: Option<f64>,
    last_reply: Option<f64>,
    samples: VecDeque<bool>,
}

impl ProbeHistory {
    fn record(&mut self, sample: Option<f64>, now: f64, limit: usize) {
        if let Some(rtt) = sample {
            self.rtt = Some(self.rtt.map_or(rtt, |old| old * 0.75 + rtt * 0.25));
            self.last_reply = Some(now);
        }
        if self.samples.len() == limit {
            self.samples.pop_front();
        }
        self.samples.push_back(sample.is_some());
    }

    fn loss(&self) -> f64 {
        self.samples.iter().filter(|ok| !**ok).count() as f64 / self.samples.len().max(1) as f64
    }
}

#[derive(Default)]
pub(super) struct PathQuality {
    direct: ProbeHistory,
    relay: ProbeHistory,
    last_probe: Option<f64>,
    degraded_since: Option<f64>,
}

pub(super) enum Choice {
    Wait,
    Nominate,
    PreferRelay,
}

fn slower(direct: f64, relay: f64) -> bool {
    direct > relay + (relay * 0.3).max(0.020)
}

impl PathQuality {
    pub fn due(&mut self, now: f64, checking: bool) -> bool {
        let interval = if checking { 0.25 } else { 1.0 };
        if self.last_probe.is_some_and(|last| now - last < interval) {
            return false;
        }
        self.last_probe = Some(now);
        true
    }

    pub fn record(&mut self, direct: bool, rtt: Option<f64>, now: f64) {
        if direct {
            self.direct.record(rtt, now, 40);
        } else {
            self.relay.record(rtt, now, 20);
        }
    }

    pub fn selected(&mut self, rtt: Option<f64>) {
        self.direct = ProbeHistory { rtt, ..Default::default() };
        self.degraded_since = None;
    }

    pub(super) fn recent_relay(&self, now: f64) -> Option<f64> {
        self.relay.rtt.filter(|_| self.relay.last_reply.is_some_and(|at| now - at <= 3.0))
    }

    pub fn choice(&self, mode: RelayPeerAssistMode, best: &RemoteEntry, settled: bool, first: f64, now: f64) -> Choice {
        let Some(direct) = best.rtt_s else { return Choice::Wait };
        let grace = now - first < 0.3;
        if !settled && grace {
            return Choice::Wait;
        }
        let fast_lan = best.kind == RelayCandidateKind::Host && matches!(best.addr.ip(),std::net::IpAddr::V4(ip) if ip.is_private()) && direct <= 0.05;
        if mode == RelayPeerAssistMode::On || fast_lan {
            return Choice::Nominate;
        }
        match self.recent_relay(now) {
            None if now - first < 1.0 => Choice::Wait,
            Some(relay) if slower(direct, relay) => {
                if grace {
                    Choice::Wait
                } else {
                    Choice::PreferRelay
                }
            }
            _ => Choice::Nominate,
        }
    }

    pub fn degraded(&mut self, now: f64) -> bool {
        let Some((direct, relay)) = self.direct.rtt.zip(self.recent_relay(now)) else {
            self.degraded_since = None;
            return false;
        };
        let loss = self.direct.loss();
        let lossy = self.direct.samples.len() >= 10 && self.relay.samples.len() >= 5 && loss >= 0.1 && loss > self.relay.loss() + 0.05;
        let slow = slower(direct, relay);
        if !(slow || lossy) {
            self.degraded_since = None;
            return false;
        }
        // Preserve the long window for recurring bursts, but require a
        // recent miss before downgrading on packet loss alone.
        now - *self.degraded_since.get_or_insert(now) >= 5.0 && (slow || self.direct.samples.iter().rev().take(10).any(|ok| !ok))
    }
}

#[cfg(test)]
mod tests {
    use super::super::{PeerAction, PeerPhase, QdpKind, RelayCandidateKind, RelayPeerAgent, RelayPeerAssistMode, RelayPeerPathState, RemoteEntry};
    use std::net::SocketAddr;

    fn candidate(mode: RelayPeerAssistMode, kind: RelayCandidateKind, rtt_s: f64) -> RelayPeerAgent {
        let mut viewer = RelayPeerAgent::new(0, [1; 16], [2; 32], mode, false).unwrap();
        let dest: SocketAddr = "192.168.1.3:51111".parse().unwrap();
        viewer.remotes.push(RemoteEntry::new(dest, kind, 0.0));
        viewer.start_attempt(0.0);
        viewer.remotes[0].rtt_s = Some(rtt_s);
        viewer.phase = PeerPhase::Checking { started_s: 0.0, first_ok_s: Some(rtt_s) };
        viewer
    }

    fn relay_ack(viewer: &mut RelayPeerAgent) {
        let mut host = RelayPeerAgent::new(1, [1; 16], [2; 32], RelayPeerAssistMode::On, false).unwrap();
        let sent = viewer.send_check(None, 0.12, true);
        let PeerAction::SendViaRelay(check) = &sent[0] else { panic!("missing relay check") };
        let reply = host.receive(check, None, 0.125).1;
        let PeerAction::SendViaRelay(ack) = &reply[0] else { panic!("missing relay reply") };
        viewer.receive(ack, None, 0.13);
    }

    #[test]
    fn compares_authenticated_round_trips_after_grace_and_reevaluates() {
        let mut viewer = candidate(RelayPeerAssistMode::Automatic, RelayCandidateKind::Srflx, 0.1);
        relay_ack(&mut viewer);
        viewer.tick(0.14);
        assert!(matches!(viewer.phase, PeerPhase::Checking { .. }));
        viewer.tick(0.45);
        assert_eq!(viewer.state(), RelayPeerPathState::RelayFaster);
        assert!(viewer.tick(60.4).is_empty());
        viewer.tick(60.5);
        assert_eq!(viewer.state(), RelayPeerPathState::Checking);
    }

    #[test]
    fn missing_relay_stats_never_prevent_nomination_and_fast_lan_or_explicit_on_skip_wait() {
        let mut viewer = candidate(RelayPeerAssistMode::Automatic, RelayCandidateKind::Srflx, 0.05);
        viewer.tick(0.2);
        assert!(matches!(viewer.phase, PeerPhase::Checking { .. }));
        viewer.tick(1.1);
        assert!(matches!(viewer.phase, PeerPhase::Nominating { .. }));
        for (mode, kind, rtt) in [
            (RelayPeerAssistMode::On, RelayCandidateKind::Srflx, 0.1),
            (RelayPeerAssistMode::Automatic, RelayCandidateKind::Host, 0.045),
            (RelayPeerAssistMode::Automatic, RelayCandidateKind::Srflx, 0.028),
        ] {
            let mut viewer = candidate(mode, kind, rtt);
            relay_ack(&mut viewer);
            viewer.tick(0.14);
            assert!(matches!(viewer.phase, PeerPhase::Nominating { .. }));
        }
    }

    #[test]
    fn direct_mode_probes_relay_without_sending_desktop_content_through_it() {
        let mut viewer = candidate(RelayPeerAssistMode::Automatic, RelayCandidateKind::Srflx, 0.03);
        viewer.selected = Some(viewer.remotes[0].addr);
        viewer.phase = PeerPhase::Direct { since_s: 0.5 };
        viewer.last_direct_recv_s = 1.4;
        let mut host = RelayPeerAgent::new(1, [1; 16], [2; 32], RelayPeerAssistMode::On, false).unwrap();
        let relayed: Vec<_> = viewer
            .tick(1.5)
            .into_iter()
            .filter_map(|a| match a {
                PeerAction::SendViaRelay(data) => host.open(&data, true),
                _ => None,
            })
            .collect();
        assert_eq!(relayed.len(), 1);
        assert_eq!(relayed[0].0, QdpKind::Check);
        assert_eq!(relayed[0].1.len(), 8);
    }

    #[test]
    fn recovered_keepalives_do_not_turn_an_isolated_outage_into_sustained_loss() {
        let mut quality = super::PathQuality::default();
        for i in 0..32 {
            let now = f64::from(i) * 0.25;
            quality.record(false, Some(0.08), now);
            quality.record(true, (!(6..10).contains(&i)).then_some(0.03), now);
            assert!(!quality.degraded(now), "healthy direct probe {i} triggered a downgrade");
        }
    }

    #[test]
    fn only_the_viewer_can_release_a_direct_stream_to_a_live_relay() {
        for mode in [RelayPeerAssistMode::Automatic, RelayPeerAssistMode::On] {
            let mut viewer = candidate(mode, RelayCandidateKind::Srflx, 0.03);
            viewer.selected = Some(viewer.remotes[0].addr);
            viewer.phase = PeerPhase::Direct { since_s: 0.5 };
            viewer.state = RelayPeerPathState::Direct(RelayCandidateKind::Srflx);
            let mut host = RelayPeerAgent::new(1, [1; 16], [2; 32], mode, false).unwrap();
            assert!(viewer.direct_media_failed(1.0).is_empty());
            viewer.quality.record(false, Some(0.05), 1.0);
            assert!(viewer.direct_media_failed(4.1).is_empty());
            viewer.quality.record(false, Some(0.05), 4.2);
            let actions = viewer.direct_media_failed(4.3);
            assert_eq!(actions.len(), 3);
            let PeerAction::SendViaRelay(release) = &actions[0] else { panic!("missing release") };
            assert_eq!(host.open(release, true).unwrap().0, QdpKind::Release);
            assert!(viewer.selected.is_none());
            assert!(viewer.direct_media_failed(4.4).is_empty());
            assert!(viewer.tick(60.0).is_empty());
            assert!(!viewer.tick(65.0).is_empty());
        }
    }

    #[test]
    fn only_sustained_degradation_with_current_relay_proof_releases_the_direct_path() {
        for lossy in [true, false] {
            let mut viewer = candidate(RelayPeerAssistMode::Automatic, RelayCandidateKind::Srflx, 0.03);
            viewer.selected = Some(viewer.remotes[0].addr);
            viewer.phase = PeerPhase::Direct { since_s: 0.5 };
            viewer.state = RelayPeerPathState::Direct(RelayCandidateKind::Srflx);
            for i in 0..10 {
                viewer.quality.record(
                    true,
                    if lossy && i % 5 == 0 {
                        None
                    } else if lossy {
                        Some(0.01)
                    } else {
                        Some(0.1)
                    },
                    1.0,
                );
                viewer.quality.record(false, Some(0.01), 1.0);
            }
            // An outage on the relay must not retire an otherwise live direct path.
            for second in 1..=12 {
                let now = f64::from(second);
                if second >= 7 {
                    viewer.quality.record(false, Some(0.01), now);
                }
                viewer.last_direct_recv_s = now;
                viewer.last_keepalive_s = now;
                viewer.last_renominate_s = now;
                let actions = viewer.tick(now);
                // This fixture supplies the samples above. A successful
                // probe cannot also be recorded as an unanswered timeout.
                viewer.pending.clear();
                if second < 12 {
                    assert!(viewer.selected().is_some());
                } else {
                    assert!(viewer.selected().is_none());
                    assert_eq!(viewer.state(), RelayPeerPathState::RelayFaster);
                    assert!(actions.iter().any(|a| matches!(a,PeerAction::SendDirect(d,_) if d[5]==QdpKind::Release as u8)));
                    assert!(actions.iter().any(|a| matches!(a,PeerAction::SendViaRelay(d) if d[5]&0x7f==QdpKind::Release as u8)));
                }
            }
        }
    }
}
