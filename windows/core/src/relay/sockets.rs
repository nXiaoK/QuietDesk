//! Each advertised family has a receiving socket for the entire lease. The
//! relay observations, direct probes and media use that socket's bound port.
use super::{RelayCandidate, RelayCandidateKind, RelayEndpoint};
use crate::datagram_transport::tune_media_socket;
use crate::error::{DeskError, Result};
use socket2::{Domain, Socket, Type};
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::time::Duration;
use tokio::net::{UdpSocket, lookup_host};
use tokio::time::Instant;

fn wildcard(v6: bool) -> SocketAddr {
    if v6 { (Ipv6Addr::UNSPECIFIED, 0).into() } else { (Ipv4Addr::UNSPECIFIED, 0).into() }
}

// Route lookup only. Never send a packet on the temporary socket.
pub(super) fn source_for(target: SocketAddr) -> Option<IpAddr> {
    let probe = std::net::UdpSocket::bind(wildcard(target.is_ipv6())).ok()?;
    probe.connect(target).ok()?;
    Some(probe.local_addr().ok()?.ip())
}

fn bind(v6: bool) -> io::Result<UdpSocket> {
    let socket = Socket::new(if v6 { Domain::IPV6 } else { Domain::IPV4 }, Type::DGRAM, None)?;
    if v6 {
        socket.set_only_v6(true)?;
    }
    socket.set_nonblocking(true)?;
    socket.bind(&wildcard(v6).into())?;
    let socket = UdpSocket::from_std(socket.into())?;
    tune_media_socket((&socket).into());
    Ok(socket)
}

pub(super) struct RelaySockets {
    sockets: [Option<UdpSocket>; 2],
    retry_at: [Option<Instant>; 2],
    targets: Vec<SocketAddr>,
    active: usize,
    sent: [Option<SocketAddr>; 2],
}

impl RelaySockets {
    pub async fn open(endpoint: &RelayEndpoint, peers: bool) -> Result<Self> {
        let targets = tokio::time::timeout(Duration::from_secs(5), lookup_host((endpoint.host.as_str(), endpoint.port)))
            .await
            .map_err(|_| DeskError::Network("解析中继节点 UDP 地址超时".into()))??;
        Self::from_targets(targets, endpoint.is_loopback(), peers)
    }

    fn from_targets(targets: impl Iterator<Item = SocketAddr>, loopback: bool, peers: bool) -> Result<Self> {
        let mut choices = Vec::new();
        for addr in targets.take(64) {
            let Some(ip) = RelayCandidate::canonical_ip(&addr.ip().to_string(), loopback) else { continue };
            let addr = SocketAddr::new(ip, addr.port());
            if addr.port() > 0 && !choices.contains(&addr) {
                choices.push(addr);
            }
        }
        // Keep the resolver preference, but give the other family the second
        // attempt even if the first family has several DNS records.
        if let Some(first) = choices.first()
            && let Some(index) = choices.iter().position(|a| a.is_ipv6() != first.is_ipv6())
        {
            choices[1..=index].rotate_right(1);
        }
        choices.truncate(4);
        let sockets = [false, true].map(|v6| if peers || choices.iter().any(|a| a.is_ipv6() == v6) { bind(v6).ok() } else { None });
        choices.retain(|addr| sockets[usize::from(addr.is_ipv6())].is_some());
        if choices.is_empty() {
            return Err(DeskError::Network("没有可用的中继 UDP 地址或套接字".into()));
        }
        Ok(Self { sockets, retry_at: [None; 2], targets: choices, active: 0, sent: [None; 2] })
    }

    pub fn current(&self) -> SocketAddr {
        self.targets[self.active]
    }

    pub fn count(&self) -> usize {
        self.targets.len()
    }

    pub fn advance(&mut self) {
        self.active = (self.active + 1) % self.targets.len();
    }

    /// Call only after an authenticated, fresh downlink. A load balancer may
    /// reply from another IP. Never install a packet's source as a target.
    pub fn confirm(&mut self, source: SocketAddr) {
        let Some(last) = self.sent[usize::from(source.is_ipv6())] else { return };
        if let Some(i) = self.targets.iter().position(|addr| *addr == source).or_else(|| self.targets.iter().position(|addr| *addr == last)) {
            self.active = i;
        }
    }

    pub fn local_candidates(&self) -> Vec<RelayCandidate> {
        // If the node is single-stack the peer may still have a direct route
        // over the other family. Documentation addresses only query the OS route.
        let mut result = Vec::new();
        for (family, fallback) in [(0, SocketAddr::from(([192, 0, 2, 1], 80))), (1, SocketAddr::from(([0x2001, 0xdb8, 0, 0, 0, 0, 0, 1], 80)))] {
            let Some(local) = self.sockets[family].as_ref().and_then(|s| s.local_addr().ok()) else { continue };
            let target = self.targets.iter().find(|addr| addr.is_ipv6() == local.is_ipv6() && !addr.ip().is_loopback()).copied().unwrap_or(fallback);
            if let Some(address) = source_for(target).and_then(|ip| RelayCandidate::canonical_ip(&ip.to_string(), false)) {
                result.push(RelayCandidate { kind: RelayCandidateKind::Host, address: address.to_string(), port: local.port() });
            }
        }
        result
    }

    pub fn supports(&self, candidate: &RelayCandidate) -> bool {
        RelayCandidate::canonical_ip(&candidate.address, true).is_some_and(|ip| self.sockets[usize::from(ip.is_ipv6())].is_some())
    }

    pub async fn send_to(&self, buf: &[u8], addr: SocketAddr) -> io::Result<usize> {
        let socket = self.sockets[usize::from(addr.is_ipv6())].as_ref().ok_or(io::ErrorKind::AddrNotAvailable)?;
        socket.send_to(buf, addr).await
    }

    pub async fn send_relay(&mut self, buf: &[u8]) -> io::Result<()> {
        for attempt in 0..self.count() {
            let target = self.current();
            match self.send_to(buf, target).await {
                Ok(_) => {
                    self.sent[usize::from(target.is_ipv6())] = Some(target);
                    return Ok(());
                }
                Err(e) if attempt + 1 == self.count() => return Err(e),
                Err(_) => self.advance(),
            }
        }
        unreachable!("a lease always has at least one target")
    }

    async fn readable(&self, family: usize) -> io::Result<usize> {
        let Some(socket) = &self.sockets[family] else { return std::future::pending().await };
        if let Some(deadline) = self.retry_at[family] {
            tokio::time::sleep_until(deadline).await;
        }
        socket.readable().await?;
        Ok(family)
    }

    pub async fn recv_from(&mut self, buf: &mut [u8]) -> io::Result<(usize, SocketAddr)> {
        loop {
            let family = tokio::select! {
                result = self.readable(0) => result?,
                result = self.readable(1) => result?,
            };
            self.retry_at[family] = None;
            match self.sockets[family].as_ref().unwrap().try_recv_from(buf) {
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => continue,
                // An ICMP response to one failed peer check (especially on
                // WinSock) must not tear down either family or the lease.
                Err(e) if transient(&e) => self.retry_at[family] = Some(Instant::now() + Duration::from_millis(2)),
                result => return result,
            }
        }
    }
}

pub(super) fn transient(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::ConnectionRefused
            | io::ErrorKind::ConnectionReset
            | io::ErrorKind::Interrupted
            | io::ErrorKind::HostUnreachable
            | io::ErrorKind::NetworkUnreachable
            | io::ErrorKind::TimedOut
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::relay::{LeaseKey, RelayDatagram, udp::DatagramLease};
    use tokio::time::timeout;

    #[tokio::test]
    async fn family_choice_uses_filtered_bounded_targets_and_live_ports() {
        let targets = ["0.0.0.0:9", "[::]:9", "224.0.0.1:9", "127.0.0.1:0"];
        assert!(RelaySockets::from_targets(targets.into_iter().map(|s| s.parse().unwrap()), true, true).is_err());
        let v4: SocketAddr = "127.0.0.1:9".parse().unwrap();
        let v6: SocketAddr = "[::1]:9".parse().unwrap();
        let mut sockets =
            RelaySockets::from_targets([v4, "[::ffff:127.0.0.1]:9".parse().unwrap(), "127.0.0.1:10".parse().unwrap(), v6, v4].into_iter(), true, true).unwrap();
        assert_eq!(sockets.targets, [v4, v6, "127.0.0.1:10".parse().unwrap()]);
        assert_eq!(sockets.current(), v4);
        sockets.advance();
        assert_eq!(sockets.current(), v6);
        let one = RelaySockets::from_targets([v4].into_iter(), true, false).unwrap();
        assert!(one.sockets[1].is_none());
        for active in [&sockets, &one] {
            for candidate in active.local_candidates() {
                let local = active.sockets[usize::from(candidate.address.contains(':'))].as_ref().unwrap().local_addr().unwrap();
                assert_eq!(candidate.port, local.port());
                assert!(candidate.port > 0);
            }
        }
    }

    async fn receive(node: &UdpSocket, key: &LeaseKey) -> (RelayDatagram, SocketAddr) {
        let mut buf = [0u8; 2048];
        let (len, src) = timeout(Duration::from_secs(2), node.recv_from(&mut buf)).await.unwrap().unwrap();
        (RelayDatagram::decode(&buf[..len], key).unwrap(), src)
    }

    #[tokio::test]
    async fn silent_first_address_switches_family_then_only_verified_downlink_pins() {
        let v4 = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let v6 = UdpSocket::bind((Ipv6Addr::LOCALHOST, 0)).await.unwrap();
        let id = [3; 16];
        let key = LeaseKey { key: [4; 32], short: true };
        for (first, second) in [(&v4, &v6), (&v6, &v4)] {
            for side in [0, 1] {
                let addresses = [first.local_addr().unwrap(), second.local_addr().unwrap()];
                let socket = RelaySockets::from_targets(addresses.into_iter(), true, true).unwrap();
                let mut lease = DatagramLease::new(socket, side, id, key, None);
                let mut hello = vec![0; 25];
                hello[..3].copy_from_slice(&[22, 0xfe, 0xfd]);
                hello[13] = 1;
                if side == 1 {
                    hello.clear();
                }
                lease.register(&hello).await.unwrap();
                let (initial, source) = receive(first, &key).await;
                assert_eq!((initial.sequence, initial.payload), (1, hello.clone()));
                lease.announce().await;
                let (retry, working) = receive(second, &key).await;
                assert_ne!(source.is_ipv6(), working.is_ipv6());
                assert_eq!((retry.sequence, retry.payload), (2, hello));
                assert!(lease.receive(b"QDR1bad", addresses[0]).await.is_none());
                assert!(!lease.registered);
                // A delayed response reaches the original family while
                // the retry timer has already moved on to the other address.
                lease.announce().await;
                assert_eq!(receive(first, &key).await.1, source);
                let reply = RelayDatagram { side, downstream: true, sequence: 1, id, payload: vec![9] }.encode_for(&key).unwrap();
                second.send_to(&reply, working).await.unwrap();
                let mut buf = [0; 2048];
                let (len, src) = timeout(Duration::from_secs(2), lease.socket.recv_from(&mut buf)).await.unwrap().unwrap();
                assert_eq!(lease.receive(&buf[..len], src).await, Some(vec![9]));
                assert!(lease.registered);
                assert_eq!(lease.socket.current(), addresses[1]);
                assert!(lease.announce_at > Instant::now() + Duration::from_secs(10));
                assert_eq!(lease.receive(&reply, addresses[0]).await, None);
                lease.announce().await;
                let (keepalive, port) = receive(second, &key).await;
                assert_eq!(port, working);
                assert!(keepalive.payload.is_empty());
            }
        }
    }

    #[tokio::test]
    async fn multiple_targets_never_replay_established_payload_on_a_retry() {
        let first = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let second = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let key = LeaseKey { key: [2; 32], short: false };
        let socket = RelaySockets::from_targets([first.local_addr().unwrap(), second.local_addr().unwrap()].into_iter(), true, false).unwrap();
        let mut lease = DatagramLease::new(socket, 0, [3; 16], key, None);
        lease.register(b"frame").await.unwrap();
        let (payload, source) = receive(&first, &key).await;
        assert_eq!(payload.payload, b"frame");
        lease.announce().await;
        let (binding, same) = receive(&second, &key).await;
        assert!(binding.payload.is_empty());
        assert_eq!(source, same);
        let mut alternate = second.local_addr().unwrap();
        alternate.set_port(1);
        lease.socket.confirm(alternate);
        assert_eq!(lease.socket.current(), second.local_addr().unwrap());
        assert!(transient(&io::ErrorKind::ConnectionReset.into()));
        assert!(!transient(&io::ErrorKind::PermissionDenied.into()));
    }
}
