//! Test-only peer adapter for scripts/check-relay-peer-interop.py. No network I/O.
use quietdesk_core::relay::{
    PeerAction, RelayCandidate, RelayCandidateKind, RelayPeerAgent, RelayPeerAssistMode, base64_decode, base64_encode, peer_assist_secret,
};
use std::io::{self, BufRead, Write};
use std::net::{Ipv4Addr, SocketAddr};
use uuid::Uuid;

fn main() {
    let mut args = std::env::args().skip(1);
    let side = args.next().unwrap().parse::<u8>().unwrap();
    let mode = if args.next().unwrap() == "on" { RelayPeerAssistMode::Automatic } else { RelayPeerAssistMode::Off };
    let generation = args.next().unwrap().parse::<u8>().unwrap();
    let secret = peer_assist_secret(&[0x5a; 32], Uuid::parse_str("550e8400-e29b-41d4-a716-446655440000").unwrap());
    let mut peer = RelayPeerAgent::new(side, [generation; 16], secret, mode, true).unwrap();
    for line in io::stdin().lock().lines() {
        let line = line.unwrap();
        let mut fields = line.split_whitespace();
        let now = fields.next().unwrap().parse::<f64>().unwrap() / 1000.0;
        let candidate = fields.next().unwrap().parse::<u16>().unwrap();
        let mut actions = Vec::new();
        if fields.next() == Some("1") {
            actions.extend(peer.network_changed(now));
        }
        if candidate != 0 {
            actions.extend(peer.update_candidates(&[RelayCandidate { kind: RelayCandidateKind::Srflx, address: "127.0.0.1".into(), port: candidate }], now));
        }
        let mut received = 0;
        for token in fields {
            let (source, body) = token.split_once(':').unwrap();
            let port = source.parse::<u16>().unwrap();
            let from = (port != 0).then(|| SocketAddr::from((Ipv4Addr::LOCALHOST, port)));
            let (payload, output) = peer.receive(&base64_decode(body).unwrap(), from, now);
            if let Some(payload) = payload {
                assert_eq!(payload, b"frame");
                received += 1;
            }
            actions.extend(output);
        }
        actions.extend(peer.tick(now));
        if side == 1
            && let Some((packet, target)) = peer.seal_data(b"frame")
        {
            actions.push(PeerAction::SendDirect(packet, target));
        }
        print!("{} {}", peer.selected().map_or(0, |a| a.port()), received);
        for action in actions {
            let (port, body) = match action {
                PeerAction::SendDirect(data, target) => (target.port(), data),
                PeerAction::SendViaRelay(data) => (0, data),
                PeerAction::StateChanged(_) => continue,
            };
            print!(" {port}:{}", base64_encode(&body));
        }
        println!();
        io::stdout().flush().unwrap();
    }
}
