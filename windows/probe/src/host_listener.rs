//! TCP and UDP have independent ephemeral port spaces. A free TCP port alone
//! can silently turn a UDP interop check into a TCP fallback.
use std::io;
use std::net::{Ipv4Addr, SocketAddr, UdpSocket};
use tokio::net::TcpListener;

const BIND_ATTEMPTS: usize = 8;

pub(crate) async fn bind(datagrams: bool) -> io::Result<(TcpListener, Option<UdpSocket>)> {
    bind_with(datagrams, UdpSocket::bind).await
}

async fn bind_with(datagrams: bool, mut reserve: impl FnMut(SocketAddr) -> io::Result<UdpSocket>) -> io::Result<(TcpListener, Option<UdpSocket>)> {
    let mut remaining = BIND_ATTEMPTS;
    loop {
        remaining -= 1;
        let tcp = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        if !datagrams {
            return Ok((tcp, None));
        }
        match reserve(tcp.local_addr()?) {
            Ok(udp) => return Ok((tcp, Some(udp))),
            Err(error) if error.kind() == io::ErrorKind::AddrInUse && remaining > 0 => continue,
            Err(error) => return Err(error),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn occupied_udp_port_is_replaced_before_announcing_the_tcp_endpoint() {
        let mut occupied = None;
        let (tcp, udp) = bind_with(true, |addr| {
            if occupied.is_none() {
                occupied = Some(UdpSocket::bind(addr)?);
            }
            UdpSocket::bind(addr)
        })
        .await
        .unwrap();
        let selected = tcp.local_addr().unwrap();
        assert_ne!(selected, occupied.unwrap().local_addr().unwrap());
        assert_eq!(selected, udp.as_ref().unwrap().local_addr().unwrap());
        assert_eq!(UdpSocket::bind(selected).unwrap_err().kind(), io::ErrorKind::AddrInUse);
        drop(udp);
        UdpSocket::bind(selected).unwrap();
    }

    #[tokio::test]
    async fn tcp_only_and_non_collision_errors_do_not_retry_udp() {
        let (_, udp) = bind_with(false, |_| panic!("UDP was disabled")).await.unwrap();
        assert!(udp.is_none());
        let mut attempts = 0;
        let failure = bind_with(true, |_| {
            attempts += 1;
            Err(io::ErrorKind::PermissionDenied.into())
        })
        .await;
        assert_eq!(failure.unwrap_err().kind(), io::ErrorKind::PermissionDenied);
        assert_eq!(attempts, 1);
    }

    #[tokio::test]
    async fn persistent_conflicts_fail_without_silently_disabling_datagrams() {
        let mut attempts = 0;
        let failure = bind_with(true, |_| {
            attempts += 1;
            Err(io::ErrorKind::AddrInUse.into())
        })
        .await;
        assert_eq!(failure.unwrap_err().kind(), io::ErrorKind::AddrInUse);
        assert_eq!(attempts, BIND_ATTEMPTS);
    }
}
