//! Only relay-observed IPv4 mappings contribute port hints. Keep real IPv6,
//! interface and learned addresses separate from the prediction budget.
use super::{MAX_PEER_CANDIDATES, RelayCandidate, RelayCandidateKind, RemoteEntry};
use std::net::{IpAddr, SocketAddr};

pub(super) const MAX_REMOTES: usize = 24;

impl RemoteEntry {
    pub(super) fn new(addr: SocketAddr, kind: RelayCandidateKind, now_s: f64) -> Self {
        Self { addr, kind, due_s: now_s, sent: 0, rtt_s: None, last_reply_s: -1e9 }
    }
}

fn is_public(addr: SocketAddr) -> bool {
    match addr.ip() {
        IpAddr::V4(ip) => {
            let [a, b, _, _] = ip.octets();
            !ip.is_private() && !ip.is_loopback() && (1..224).contains(&a) && !(a == 100 && (64..=127).contains(&b) || a == 198 && (18..=19).contains(&b))
        }
        IpAddr::V6(ip) => ip.octets()[0] & 0xe0 == 0x20,
    }
}

pub(super) fn signalled(candidates: &[RelayCandidate], now_s: f64, allow_loopback: bool) -> Vec<RemoteEntry> {
    let mut merged: Vec<RemoteEntry> = Vec::new();
    let mut observed = Vec::new();
    for c in candidates.iter().take(MAX_PEER_CANDIDATES) {
        if c.kind == RelayCandidateKind::Prflx || c.port == 0 {
            continue;
        }
        let Some(ip) = RelayCandidate::canonical_ip(&c.address, allow_loopback && c.kind == RelayCandidateKind::Srflx) else { continue };
        let addr = SocketAddr::new(ip, c.port);
        if c.kind == RelayCandidateKind::Srflx && ip.is_ipv4() {
            observed.push(addr);
        }
        if !merged.iter().any(|r| r.addr == addr) {
            merged.push(RemoteEntry::new(addr, c.kind, now_s));
        }
    }
    let [first, .., last] = observed.as_slice() else { return merged };
    if !observed.iter().all(|a| a.ip() == first.ip() && a.port() >= 1024) || observed.iter().all(|a| a == first) {
        return merged;
    }
    let steps: Vec<_> = observed.windows(2).map(|p| i32::from(p[1].port()) - i32::from(p[0].port())).collect();
    let step = steps[0];
    let linear = steps.iter().all(|s| (1..=16).contains(s)) && steps.iter().max().unwrap() - steps.iter().min().unwrap() <= 2;
    let port = i32::from(last.port());
    let mut offsets = if linear { vec![step, 2 * step, 3 * step, 4 * step] } else { vec![1, -1, 2, -2, 3, -3] };
    let valid = |d: &i32| (1024..=65535).contains(&(port + d));
    offsets.retain(valid);
    offsets.truncate(4);
    offsets.retain(|d| !observed.iter().any(|a| i32::from(a.port()) == port + d));
    let first_hint = linear || observed.len() == 2 && is_public(*last) && step.abs() <= 128 && valid(&step);
    if first_hint && !linear && !offsets.is_empty() {
        let count = offsets.len();
        offsets.retain(|&d| d != step);
        offsets.insert(0, step);
        offsets.truncate(count);
    }
    for (i, d) in offsets.into_iter().enumerate() {
        let addr = SocketAddr::new(last.ip(), (port + d) as u16);
        if !merged.iter().any(|r| r.addr == addr) {
            let entry = RemoteEntry::new(addr, RelayCandidateKind::Srflx, now_s);
            if i == 0 && first_hint {
                merged.insert(0, entry);
            } else {
                merged.push(entry);
            }
        }
    }
    merged
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::relay::{PeerAction, RelayPeerAgent, RelayPeerAssistMode};

    fn mapping(address: &str, port: u16) -> RelayCandidate {
        RelayCandidate { kind: RelayCandidateKind::Srflx, address: address.into(), port }
    }

    #[test]
    fn signed_hint_uses_an_existing_slot_and_leaves_real_addresses_available() {
        let v4 = "198.51.100.10";
        for step in [1, 4, 16, 17, 64, -1, -4, -71, -100, 101, 128, -128] {
            let first = 40_000;
            let list = [mapping(v4, first as u16), mapping("2001:db8::1", 53_000), mapping(v4, (first + step) as u16)];
            let expected: SocketAddr = format!("{v4}:{}", first + step * 2).parse().unwrap();
            let remotes = signalled(&list, 0.0, false);
            assert_eq!(remotes[0].addr, expected);
            assert!(remotes.len() <= list.len() + 4);
            assert!(remotes.iter().any(|r| r.addr.is_ipv6()));
            for side in [0, 1] {
                let mut agent = RelayPeerAgent::new(side, [7; 16], [8; 32], RelayPeerAssistMode::On, false).unwrap();
                let actions = agent.update_candidates(&list, 0.0);
                let first = actions.into_iter().find_map(|action| match action {
                    PeerAction::SendDirect(_, dest) => Some(dest),
                    _ => None,
                });
                assert_eq!(first, Some(expected));
            }
        }
    }

    #[test]
    fn no_prediction_across_addresses_or_address_families_or_privileged_ports() {
        let v4 = "203.0.113.4";
        for list in [
            [mapping(v4, 20_000), mapping("203.0.113.5", 20_004)],
            [mapping(v4, 20_000), mapping("2001:db8::4", 20_004)],
            [mapping(v4, 950), mapping(v4, 1_025)],
        ] {
            assert_eq!(signalled(&list, 0.0, false).len(), 2);
        }
        for (host, a, b) in [(v4, 40_000, 40_129), (v4, 65_430, 65_530), (v4, 1_150, 1_050), ("192.168.1.4", 40_000, 39_900)] {
            let remotes = signalled(&[mapping(host, a), mapping(host, b)], 0.0, false);
            assert_eq!(remotes[0].addr.port(), a);
            assert!(remotes.len() <= 6 && remotes.iter().all(|r| r.addr.port() >= 1024));
        }
    }
}

#[cfg(test)]
mod refresh_tests {
    use super::super::{PeerAction, PeerPhase, RelayPeerAgent, RelayPeerAssistMode, RelayPeerPathState};
    use super::*;

    fn agent(side: u8) -> RelayPeerAgent {
        RelayPeerAgent::new(side, [1; 16], [2; 32], RelayPeerAssistMode::On, false).unwrap()
    }

    fn peer(port: u16) -> RelayCandidate {
        RelayCandidate { kind: RelayCandidateKind::Srflx, address: "203.0.113.1".into(), port }
    }

    #[test]
    fn delayed_signalling_nominates_even_if_a_direct_challenge_already_taught_the_only_address() {
        let mut viewer = agent(0);
        let mut host = agent(1);
        let dest = "203.0.113.1:40000".parse().unwrap();
        let origin = "198.51.100.1:41000".parse().unwrap();
        let probe = |actions: Vec<PeerAction>| {
            actions
                .into_iter()
                .find_map(|a| match a {
                    PeerAction::SendDirect(bytes, _) => Some(bytes),
                    _ => None,
                })
                .unwrap()
        };
        let hello = probe(host.send_check(Some(origin), 0.0, false));
        let check = probe(viewer.receive(&hello, Some(dest), 0.01).1);
        let reply = probe(host.receive(&check, Some(origin), 0.02).1);
        viewer.receive(&reply, Some(dest), 0.03);
        assert!(viewer.verified(dest));
        assert!(viewer.update_candidates(&[], 0.04).is_empty());
        assert_eq!(viewer.state(), RelayPeerPathState::Relay);
        let started = viewer.update_candidates(&[peer(40000)], 0.1);
        assert!(started.iter().any(|a| matches!(a, PeerAction::SendViaRelay(_))));
        assert_eq!(viewer.state(), RelayPeerPathState::Checking);
        assert_eq!(viewer.remotes[0].kind, RelayCandidateKind::Srflx);
        assert!(viewer.update_candidates(&[peer(40000)], 0.2).is_empty());
    }

    #[test]
    fn refreshing_during_retry_preserves_verified_targets_deadlines_and_backoff() {
        let mut viewer = agent(0);
        viewer.update_candidates(&[peer(40000)], 0.0);
        viewer.tick(5.0);
        viewer.tick(35.0);
        for i in 1..5 {
            assert!(viewer.update_candidates(&[peer(40000), peer(40000 + i)], 35.0 + f64::from(i)).is_empty());
        }
        viewer.tick(40.0);
        assert_eq!(viewer.state(), RelayPeerPathState::Unreachable);
        assert!(viewer.tick(99.0).is_empty());
        viewer.tick(100.0);
        viewer.remotes.iter_mut().find(|r| r.addr.port() == 40000).unwrap().rtt_s = Some(0.02);
        viewer.phase = PeerPhase::Checking { started_s: 100.0, first_ok_s: Some(100.1) };
        viewer.update_candidates(&[peer(40000), peer(40008)], 100.2);
        assert!(viewer.verified("203.0.113.1:40000".parse().unwrap()));
        viewer.tick(100.6);
        assert!(matches!(viewer.phase, PeerPhase::Nominating { .. }));
        viewer.update_candidates(&[peer(40000), peer(40012)], 100.62);
        assert!(matches!(viewer.phase, PeerPhase::Nominating { .. }));
    }

    #[test]
    fn recent_rebinding_gets_one_quick_retry_only_after_the_old_path_fails() {
        let mut viewer = agent(0);
        viewer.update_candidates(&[peer(40000)], 0.0);
        let original = viewer.remotes[0].addr;
        viewer.selected = Some(original);
        viewer.phase = PeerPhase::Direct { since_s: 1.0 };
        viewer.last_direct_recv_s = 10.0;
        viewer.update_candidates(&[peer(41000)], 10.1);
        assert_eq!(viewer.selected(), Some(original));
        viewer.tick(11.0);
        assert!(viewer.selected().is_none());
        assert!(viewer.tick(11.9).is_empty());
        assert!(viewer.tick(12.0).iter().any(|a| matches!(a, PeerAction::SendDirect(_, addr) if addr.port()==41000)));
        viewer.tick(17.0);
        assert!(viewer.tick(18.0).is_empty());
        assert_eq!(viewer.state(), RelayPeerPathState::Unreachable);
    }

    #[test]
    fn proved_mapping_can_replace_the_oldest_unselected_learned_target() {
        let mut host = agent(1);
        host.update_candidates(&[peer(40000)], 0.0);
        for i in 1..MAX_REMOTES {
            let addr = format!("198.51.100.1:{}", 30000 + i).parse().unwrap();
            let idx = host.index_for_verified(addr, i as f64).unwrap();
            host.remotes[idx].last_reply_s = i as f64;
        }
        let selected = host.remotes[1].addr;
        host.selected = Some(selected);
        let fresh = "203.0.113.5:60000".parse().unwrap();
        assert!(host.index_for_verified(fresh, 30.0).is_some());
        assert_eq!(host.remotes.len(), MAX_REMOTES);
        assert!(host.remotes.iter().any(|r| r.addr == selected));
        assert!(host.remotes.iter().any(|r| r.kind == RelayCandidateKind::Srflx));
    }
}
