//! One control session's DTLS listener or client, with one application message per UDP datagram.
use crate::error::{DeskError, Result};
use foreign_types::ForeignTypeRef;
use openssl::error::ErrorStack;
use openssl::hash::MessageDigest;
use openssl::pkey::{PKey, Private};
use openssl::sign::Signer;
use openssl::ssl::{ErrorCode, Ssl, SslContext, SslMethod, SslOptions, SslSessionCacheMode, SslStream, SslVersion};
use std::collections::VecDeque;
use std::ffi::{c_int, c_void};
use std::io::{self, Read, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use tokio::net::UdpSocket;
use tokio::sync::mpsc;
use tokio::task::JoinHandle;
use tokio::time::{Instant, timeout_at};
use uuid::Uuid;

unsafe extern "C" {
    fn BIO_ADDR_new() -> *mut c_void;
    fn BIO_ADDR_free(ap: *mut c_void);
    fn DTLSv1_listen(s: *mut openssl_sys::SSL, client: *mut c_void) -> c_int;
}

struct BioAddr(*mut c_void);

impl BioAddr {
    fn new() -> Option<Self> {
        let ptr = unsafe { BIO_ADDR_new() };
        (!ptr.is_null()).then_some(Self(ptr))
    }

    fn as_mut_ptr(&mut self) -> *mut c_void {
        self.0
    }
}

impl Drop for BioAddr {
    fn drop(&mut self) {
        unsafe { BIO_ADDR_free(self.0) };
    }
}

type CookiePeer = Arc<Mutex<Option<SocketAddr>>>;

pub const MAX_DATAGRAM: usize = 1 + crate::media::fragment::MAX_RECORD_BYTES;
const WIRE_LIMIT: usize = 2048;
const LINK_MTU: u32 = 1200;
const QUEUE: usize = 1024;
const CONTROL_BACKLOG: usize = 32;
const AUDIO_BACKLOG: usize = 5;
const HANDSHAKE: Duration = Duration::from_secs(2);
const MAX_CANDIDATES: usize = 4;

pub enum DatagramEvent {
    Ready,
    Data(Vec<u8>),
    Closed,
}

pub type HostSocketObserver = Arc<dyn Fn(bool, Arc<std::net::UdpSocket>) + Send + Sync>;

struct HostBinding {
    observer: HostSocketObserver,
    socket: Arc<std::net::UdpSocket>,
}

impl Drop for HostBinding {
    fn drop(&mut self) {
        (self.observer)(false, self.socket.clone());
    }
}

pub struct DatagramTransport {
    binding: Option<HostBinding>,
    events: mpsc::Receiver<DatagramEvent>,
    sender: DatagramSender,
    task: JoinHandle<()>,
}

impl DatagramTransport {
    pub async fn next(&mut self) -> DatagramEvent {
        self.events.recv().await.unwrap_or(DatagramEvent::Closed)
    }

    pub(crate) fn sender(&self) -> DatagramSender {
        self.sender.clone()
    }

    pub fn try_send(&self, data: Vec<u8>) -> bool {
        self.sender.try_send(data)
    }
}

#[derive(Default)]
struct Authentication {
    active: AtomicBool,
    peer: OnceLock<SocketAddr>,
}

#[derive(Clone)]
pub(crate) struct DatagramSender {
    outgoing: mpsc::Sender<Box<[u8]>>,
    control: mpsc::Sender<Box<[u8]>>,
    audio: mpsc::Sender<Box<[u8]>>,
    ready: Arc<Authentication>,
}

struct OutgoingDatagrams {
    control: mpsc::Receiver<Box<[u8]>>,
    audio: mpsc::Receiver<Box<[u8]>>,
    other: mpsc::Receiver<Box<[u8]>>,
}

impl OutgoingDatagrams {
    async fn recv(&mut self) -> Option<Box<[u8]>> {
        tokio::select! {
            biased;
            packet = self.control.recv() => packet,
            packet = self.audio.recv() => packet,
            packet = self.other.recv() => packet,
        }
    }
}

impl DatagramSender {
    fn channel(ready: Arc<Authentication>) -> (Self, OutgoingDatagrams) {
        let (control, control_rx) = mpsc::channel(CONTROL_BACKLOG);
        let (audio, audio_rx) = mpsc::channel(AUDIO_BACKLOG);
        let (outgoing, other_rx) = mpsc::channel(QUEUE - AUDIO_BACKLOG);
        (Self { outgoing, control, audio, ready }, OutgoingDatagrams { control: control_rx, audio: audio_rx, other: other_rx })
    }

    pub(crate) fn authenticated(&self) -> bool {
        self.ready.active.load(Ordering::Acquire) && !self.outgoing.is_closed()
    }

    pub(crate) fn authenticated_peer(&self) -> Option<SocketAddr> {
        self.ready.peer.get().copied().filter(|_| self.authenticated())
    }

    /// Returns true for an enqueued application datagram.
    pub(crate) fn try_send(&self, data: Vec<u8>) -> bool {
        if !self.authenticated() || !(1..=MAX_DATAGRAM).contains(&data.len()) {
            return false;
        }
        // Audio gets five 20 ms slots within the existing datagram budget.
        let destination = match data[0] {
            1 | 2 | 4 | 11 | 12 | 13 => &self.control,
            crate::audio::DATAGRAM_KIND => &self.audio,
            _ => &self.outgoing,
        };
        destination.try_send(data.into_boxed_slice()).is_ok()
    }
}

impl Drop for DatagramTransport {
    fn drop(&mut self) {
        self.sender.ready.active.store(false, Ordering::Release);
        self.task.abort();
    }
}

pub fn host(local: SocketAddr, key: [u8; 32], id: Uuid) -> Result<DatagramTransport> {
    start(local, None, key, id, None)
}

pub fn viewer(remote: SocketAddr, key: [u8; 32], id: Uuid) -> Result<DatagramTransport> {
    let any = if remote.is_ipv4() { IpAddr::V4(Ipv4Addr::UNSPECIFIED) } else { IpAddr::V6(Ipv6Addr::UNSPECIFIED) };
    start(SocketAddr::new(any, 0), Some(remote), key, id, None)
}

trait PacketSocket: Send + Sync + 'static {
    fn recv_from<'a>(&'a self, buf: &'a mut [u8]) -> impl std::future::Future<Output = io::Result<(usize, SocketAddr)>> + Send + 'a;
    fn send_to<'a>(&'a self, buf: &'a [u8], target: SocketAddr) -> impl std::future::Future<Output = io::Result<usize>> + Send + 'a;
}

impl PacketSocket for UdpSocket {
    async fn recv_from(&self, buf: &mut [u8]) -> io::Result<(usize, SocketAddr)> {
        UdpSocket::recv_from(self, buf).await
    }

    async fn send_to(&self, buf: &[u8], target: SocketAddr) -> io::Result<usize> {
        UdpSocket::send_to(self, buf, target).await
    }
}

pub(crate) fn observed_host(local: SocketAddr, key: [u8; 32], id: Uuid, observer: Option<&HostSocketObserver>) -> Result<DatagramTransport> {
    start(local, None, key, id, observer)
}

// Size both ends of the relay bridge as well as direct DTLS. Kernel caps vary
// by host, so a rejected request must never make the path unavailable.
pub(crate) fn tune_media_socket(socket: socket2::SockRef<'_>) {
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawSocket;
        use windows_sys::Win32::Networking::WinSock::{SIO_UDP_CONNRESET, WSAIoctl};
        let disabled = 0u32;
        let mut returned = 0;
        unsafe {
            WSAIoctl(
                socket.as_raw_socket() as usize,
                SIO_UDP_CONNRESET,
                std::ptr::addr_of!(disabled).cast(),
                4,
                std::ptr::null_mut(),
                0,
                &mut returned,
                std::ptr::null_mut(),
                None,
            );
        }
    }
    const TARGET: usize = 2 * 1024 * 1024;
    for (current, set_size) in [
        (socket.recv_buffer_size(), socket2::Socket::set_recv_buffer_size as fn(&socket2::Socket, usize) -> io::Result<()>),
        (socket.send_buffer_size(), socket2::Socket::set_send_buffer_size),
    ] {
        let original = current.unwrap_or_default();
        let mut bytes = TARGET;
        while bytes > original && bytes >= 128 * 1024 {
            if set_size(&socket, bytes).is_ok() {
                break;
            }
            bytes /= 2;
        }
    }
}

fn start(local: SocketAddr, remote: Option<SocketAddr>, key: [u8; 32], id: Uuid, observer: Option<&HostSocketObserver>) -> Result<DatagramTransport> {
    let socket = std::net::UdpSocket::bind(local)?;
    tune_media_socket((&socket).into());
    socket.set_nonblocking(true)?;
    let bound = observer.map(|observe| socket.try_clone().map(|handle| (observe.clone(), Arc::new(handle)))).transpose()?;
    let mut transport = start_with_socket(UdpSocket::from_std(socket)?, remote, key, id)?;
    if let Some((observer, socket)) = bound {
        observer(true, socket.clone());
        transport.binding = Some(HostBinding { observer, socket });
    }
    Ok(transport)
}

fn start_with_socket<S: PacketSocket>(socket: S, remote: Option<SocketAddr>, key: [u8; 32], id: Uuid) -> Result<DatagramTransport> {
    let cookie_peer: CookiePeer = Arc::new(Mutex::new(None));
    let context = context(remote.is_none(), key, id, cookie_peer.clone()).map_err(|_| DeskError::platform("无法配置媒体 DTLS"))?;
    let (events, received) = mpsc::channel(QUEUE);
    let ready = Arc::new(Authentication::default());
    let (sender, outgoing) = DatagramSender::channel(ready.clone());
    let task = tokio::spawn(async move {
        run(socket, context, cookie_peer, remote, &events, outgoing, &ready).await;
        ready.active.store(false, Ordering::Release);
    });
    Ok(DatagramTransport { binding: None, events: received, sender, task })
}

fn cookie_digest(mac_key: &PKey<Private>, addr: SocketAddr) -> std::result::Result<[u8; 16], ErrorStack> {
    let mut signer = Signer::new(MessageDigest::sha256(), mac_key)?;
    match addr {
        SocketAddr::V4(v4) => {
            signer.update(&[4])?;
            signer.update(&v4.ip().octets())?;
            signer.update(&v4.port().to_be_bytes())?;
        }
        SocketAddr::V6(v6) => {
            signer.update(&[6])?;
            signer.update(&v6.ip().octets())?;
            signer.update(&v6.port().to_be_bytes())?;
        }
    }
    let mut full = [0u8; 64];
    let len = signer.sign(&mut full)?;
    let mut out = [0u8; 16];
    out.copy_from_slice(&full[..len.min(16)]);
    Ok(out)
}

fn context(server: bool, key: [u8; 32], id: Uuid, cookie_peer: CookiePeer) -> std::result::Result<SslContext, openssl::error::ErrorStack> {
    let method = if server { SslMethod::dtls_server() } else { SslMethod::dtls_client() };
    let mut builder = SslContext::builder(method)?;
    builder.set_min_proto_version(Some(SslVersion::DTLS1_2))?;
    builder.set_max_proto_version(Some(SslVersion::DTLS1_2))?;
    builder.set_cipher_list("PSK-AES128-GCM-SHA256")?;
    builder.set_options(SslOptions::NO_TICKET | SslOptions::NO_QUERY_MTU | SslOptions::NO_RENEGOTIATION);
    builder.set_session_cache_mode(SslSessionCacheMode::OFF);
    let identity = id.hyphenated().encode_upper(&mut Uuid::encode_buffer()).as_bytes().to_owned();
    if server {
        let mut secret = [0u8; 32];
        openssl::rand::rand_bytes(&mut secret)?;
        let mac_key = PKey::hmac(&secret)?;
        builder.set_options(SslOptions::COOKIE_EXCHANGE);
        let gen_peer = cookie_peer.clone();
        let gen_key = mac_key.clone();
        builder.set_cookie_generate_cb(move |_, dest| {
            let Some(addr) = *gen_peer.lock().unwrap() else {
                return Err(ErrorStack::get());
            };
            let cookie = cookie_digest(&gen_key, addr)?;
            if dest.len() < cookie.len() {
                return Err(ErrorStack::get());
            }
            dest[..cookie.len()].copy_from_slice(&cookie);
            Ok(cookie.len())
        });
        builder.set_cookie_verify_cb(move |_, offered| {
            let Some(addr) = *cookie_peer.lock().unwrap() else {
                return false;
            };
            let Ok(expected) = cookie_digest(&mac_key, addr) else {
                return false;
            };
            offered.len() == expected.len() && openssl::memcmp::eq(offered, &expected)
        });
        builder.set_psk_server_callback(move |_, offered, psk| {
            if offered != Some(&identity) || psk.len() < key.len() {
                return Ok(0);
            }
            psk[..key.len()].copy_from_slice(&key);
            Ok(key.len())
        });
    } else {
        builder.set_psk_client_callback(move |_, _, name, psk| {
            if name.len() <= identity.len() || psk.len() < key.len() {
                return Ok(0);
            }
            name[..identity.len()].copy_from_slice(&identity);
            name[identity.len()] = 0;
            psk[..key.len()].copy_from_slice(&key);
            Ok(key.len())
        });
    }
    Ok(builder.build())
}

#[derive(Default)]
struct Wire {
    received: Vec<u8>,
    flight: VecDeque<Vec<u8>>,
}

impl Read for Wire {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        if self.received.is_empty() {
            return Err(io::ErrorKind::WouldBlock.into());
        }
        let len = self.received.len();
        let dest = output.get_mut(..len).ok_or(io::ErrorKind::InvalidData)?;
        dest.copy_from_slice(&self.received);
        self.received.clear();
        Ok(len)
    }
}

impl Write for Wire {
    fn write(&mut self, packet: &[u8]) -> io::Result<usize> {
        if packet.is_empty() || packet.len() > WIRE_LIMIT || self.flight.len() >= 16 {
            return Err(io::ErrorKind::InvalidData.into());
        }
        self.flight.push_back(packet.to_vec());
        Ok(packet.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

struct Peer {
    addr: SocketAddr,
    ssl: SslStream<Wire>,
    expires: Instant,
    timer: Option<Instant>,
    authenticated: bool,
}

fn wants_io(e: &openssl::ssl::Error) -> bool {
    matches!(e.code(), ErrorCode::WANT_READ | ErrorCode::WANT_WRITE)
}

impl Peer {
    fn new(addr: SocketAddr, ctx: &SslContext, server: bool) -> Option<Self> {
        let mut ssl = Ssl::new(ctx).ok()?;
        ssl.set_mtu(LINK_MTU).ok()?;
        if server {
            ssl.set_accept_state();
        } else {
            ssl.set_connect_state();
        }
        Some(Self { addr, ssl: SslStream::new(ssl, Wire::default()).ok()?, expires: Instant::now() + HANDSHAKE, timer: None, authenticated: false })
    }

    fn deadline(&self) -> Option<Instant> {
        if self.authenticated { self.timer } else { Some(self.timer.map_or(self.expires, |t| t.min(self.expires))) }
    }

    fn refresh_timer(&mut self) -> Option<()> {
        // The vendored OpenSSL exposes its own next DTLS retransmission deadline since version 3.2.
        let mut tv = std::mem::MaybeUninit::uninit();
        let mut infinite = 0;
        if unsafe { openssl_sys::SSL_get_event_timeout(self.ssl.ssl().as_ptr(), tv.as_mut_ptr(), &mut infinite) } != 1 {
            return None;
        }
        self.timer = if infinite != 0 {
            None
        } else {
            let tv = unsafe { tv.assume_init() };
            let delay = Duration::from_secs(tv.tv_sec.try_into().ok()?) + Duration::from_micros(tv.tv_usec.try_into().ok()?);
            Some(Instant::now().checked_add(delay)?)
        };
        Some(())
    }

    async fn flush<S: PacketSocket>(&mut self, socket: &S) -> Option<()> {
        flush_flight(socket, self.addr, &mut self.ssl.get_mut().flight).await
    }

    async fn advance<S: PacketSocket>(
        &mut self,
        socket: &S,
        events: &mpsc::Sender<DatagramEvent>,
        ready: &Authentication,
        cookie_peer: &CookiePeer,
    ) -> Option<()> {
        let now = Instant::now();
        if !self.authenticated && now >= self.expires {
            return None;
        }
        if self.timer.is_some_and(|at| at <= now) && unsafe { openssl_sys::SSL_handle_events(self.ssl.ssl().as_ptr()) } != 1 {
            return None;
        }
        if !self.authenticated {
            let handshake = {
                *cookie_peer.lock().unwrap() = Some(self.addr);
                let res = self.ssl.do_handshake();
                *cookie_peer.lock().unwrap() = None;
                res
            };
            match handshake {
                Ok(()) => {
                    self.flush(socket).await?;
                    // Never associate a host lease with an unauthenticated
                    // ClientHello or with the last address seen on the socket.
                    ready.peer.set(self.addr).ok()?;
                    self.authenticated = true;
                    ready.active.store(true, Ordering::Release);
                    events.try_send(DatagramEvent::Ready).ok()?;
                }
                Err(e) if wants_io(&e) => {
                    self.flush(socket).await?;
                    return self.refresh_timer();
                }
                Err(_) => return None,
            }
        }
        let mut plain = [0; MAX_DATAGRAM + 1];
        loop {
            match self.ssl.ssl_read(&mut plain) {
                Ok(n) if (1..=MAX_DATAGRAM).contains(&n) => {
                    // A full media queue drops this UDP message. The control socket has its own budget.
                    let _ = events.try_send(DatagramEvent::Data(plain[..n].to_vec()));
                }
                Err(e) if wants_io(&e) => break,
                _ => return None,
            }
        }
        self.flush(socket).await?;
        self.refresh_timer()
    }
}

// Only a DTLS ClientHello can run stateless cookie listen. OpenSSL verifies the cookie, then the handshake and PSK.
pub(crate) fn initial_hello(packet: &[u8]) -> bool {
    packet.len() >= 25 && packet[0] == 22 && packet[1] == 0xfe && matches!(packet[2], 0xfd | 0xff) && packet[3..5] == [0, 0] && packet[13] == 1
}

fn new_server_stream(ctx: &SslContext) -> Option<SslStream<Wire>> {
    let mut ssl = Ssl::new(ctx).ok()?;
    ssl.set_mtu(LINK_MTU).ok()?;
    ssl.set_accept_state();
    SslStream::new(ssl, Wire::default()).ok()
}

async fn flush_flight<S: PacketSocket>(socket: &S, addr: SocketAddr, flight: &mut VecDeque<Vec<u8>>) -> Option<()> {
    let deadline = Instant::now() + Duration::from_millis(20);
    while let Some(packet) = flight.pop_front() {
        match timeout_at(deadline, socket.send_to(&packet, addr)).await {
            Ok(Ok(len)) if len == packet.len() => {}
            Ok(Err(error))
                if matches!(
                    error.kind(),
                    io::ErrorKind::ConnectionReset | io::ErrorKind::ConnectionRefused | io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
                ) =>
            {
                continue;
            }
            Ok(_) => return None,
            Err(_) => {
                // Treat send backpressure past the 20 ms bound as packet loss; DTLS timers and media NACK/FEC recover.
                flight.clear();
                return Some(());
            }
        }
    }
    Some(())
}

fn send_hello_verify(ctx: &SslContext, cookie_peer: &CookiePeer, packet: &[u8], addr: SocketAddr) -> VecDeque<Vec<u8>> {
    let Some(mut verifier) = new_server_stream(ctx) else {
        return VecDeque::new();
    };
    verifier.get_mut().received.extend_from_slice(packet);
    *cookie_peer.lock().unwrap() = Some(addr);
    let _ = verifier.do_handshake();
    *cookie_peer.lock().unwrap() = None;
    std::mem::take(&mut verifier.get_mut().flight)
}

fn dtls_listen(listen_ssl: &mut SslStream<Wire>, cookie_peer: &CookiePeer, packet: &[u8], addr: SocketAddr) -> Option<c_int> {
    let mut client_addr = BioAddr::new()?;
    let received = &mut listen_ssl.get_mut().received;
    received.clear();
    received.extend_from_slice(packet);
    *cookie_peer.lock().unwrap() = Some(addr);
    // DTLSv1_listen reads the buffered ClientHello via Wire::read without retaining state
    // across sources when returning 0 (initial or invalid cookie -> HelloVerifyRequest).
    let res = unsafe { DTLSv1_listen(listen_ssl.ssl().as_ptr(), client_addr.as_mut_ptr()) };
    *cookie_peer.lock().unwrap() = None;
    listen_ssl.get_mut().received.clear();
    Some(res)
}

async fn run<S: PacketSocket>(
    socket: S,
    context: SslContext,
    cookie_peer: CookiePeer,
    remote: Option<SocketAddr>,
    events: &mpsc::Sender<DatagramEvent>,
    mut outgoing: OutgoingDatagrams,
    ready: &Authentication,
) {
    let mut peers = Vec::with_capacity(MAX_CANDIDATES);
    let mut listener = if remote.is_none() {
        let Some(stream) = new_server_stream(&context) else { return };
        Some(stream)
    } else {
        None
    };
    if let Some(addr) = remote {
        let Some(mut first) = Peer::new(addr, &context, false) else { return };
        if first.advance(&socket, events, ready, &cookie_peer).await.is_none() {
            return;
        }
        peers.push(first);
    }
    // A full-sized receive buffer distinguishes an oversized UDP message from a truncated valid one on WinSock.
    let mut wire = vec![0; u16::MAX as usize + 1];
    let mut admissions = VecDeque::<(Instant, IpAddr)>::new();
    let mut stateless_replies = VecDeque::<Instant>::new();
    loop {
        let next = peers.iter().filter_map(Peer::deadline).min();
        let index = tokio::select! {
            datagram = socket.recv_from(&mut wire) => {
                let (len, addr) = match datagram {
                    Ok((len, addr)) if (1..=WIRE_LIMIT).contains(&len) => (len, addr),
                    Ok(_) => continue,
                    Err(error) if matches!(error.kind(), io::ErrorKind::ConnectionRefused | io::ErrorKind::ConnectionReset) => continue,
                    Err(_) => return,
                };
                if let Some(i) = peers.iter().position(|p| p.addr == addr) {
                    let received = &mut peers[i].ssl.get_mut().received;
                    received.clear();
                    received.extend_from_slice(&wire[..len]);
                    i
                } else {
                    if remote.is_some() || ready.active.load(Ordering::Acquire) || !initial_hello(&wire[..len]) { continue; }
                    let Some(listen_ssl) = listener.as_mut() else { continue };
                    let Some(listen_res) = dtls_listen(listen_ssl, &cookie_peer, &wire[..len], addr) else { return };
                    if listen_res < 0 {
                        listen_ssl.get_mut().flight.clear();
                        let Some(fresh) = new_server_stream(&context) else { return };
                        listener = Some(fresh);
                        continue;
                    }
                    if listen_res == 0 {
                        let mut hvr_flight = std::mem::take(&mut listen_ssl.get_mut().flight);
                        let now = Instant::now();
                        while stateless_replies.front().is_some_and(|time| now.duration_since(*time) >= Duration::from_secs(1)) {
                            stateless_replies.pop_front();
                        }
                        if stateless_replies.len() < 1024 {
                            // DTLSv1_listen echoes a retransmitted ClientHello record sequence (e.g. 1) into
                            // HelloVerifyRequest while resetting the promoted server write sequence to 1, which
                            // trips the client's replay window on ServerHello. Fresh server handshake state uses 0.
                            let fresh_hvr = send_hello_verify(&context, &cookie_peer, &wire[..len], addr);
                            if fresh_hvr.front().is_some_and(|pkt| pkt.first() == Some(&22)) {
                                hvr_flight = fresh_hvr;
                            }
                            if !hvr_flight.is_empty() {
                                stateless_replies.push_back(now);
                                let _ = flush_flight(&socket, addr, &mut hvr_flight).await;
                            }
                        }
                        continue;
                    }
                    // Cookie return trip passed; enforce candidate slot and rate limits before promoting to Peer.
                    let now = Instant::now();
                    while admissions.front().is_some_and(|(time, _)| now.duration_since(*time) >= Duration::from_secs(1)) { admissions.pop_front(); }
                    let Some(fresh) = new_server_stream(&context) else { return };
                    let promoted = std::mem::replace(listen_ssl, fresh);
                    if peers.len() >= MAX_CANDIDATES || admissions.len() >= 16 || admissions.iter().filter(|(_, ip)| *ip == addr.ip()).count() >= 4 ||
                        peers.iter().filter(|p| p.addr.ip() == addr.ip()).count() >= 2 { continue; }
                    // DTLSv1_listen resets the SSL object via SSL_clear, so re-apply LINK_MTU before do_handshake.
                    if unsafe { openssl::ssl::SslRef::from_ptr_mut(promoted.ssl().as_ptr()) }.set_mtu(LINK_MTU).is_err() { continue; }
                    admissions.push_back((now, addr.ip()));
                    peers.push(Peer { addr, ssl: promoted, expires: now + HANDSHAKE, timer: None, authenticated: false });
                    peers.len() - 1
                }
            }
            _ = async {
                match next { Some(at) => tokio::time::sleep_until(at).await, None => std::future::pending().await }
            } => {
                let Some(index) = peers.iter().position(|p| p.deadline().is_some_and(|at| at <= Instant::now())) else { continue };
                index
            }
            packet = outgoing.recv() => {
                let Some(packet) = packet else { return };
                let Some(peer) = peers.first_mut().filter(|p| p.authenticated) else { continue };
                if peer.ssl.ssl_write(&packet).ok() != Some(packet.len()) || peer.flush(&socket).await.is_none() { return; }
                if peer.refresh_timer().is_none() { return; }
                continue;
            }
        };
        let previously_ready = peers[index].authenticated;
        if peers[index].advance(&socket, events, ready, &cookie_peer).await.is_none() {
            if remote.is_some() || peers[index].authenticated {
                return;
            }
            peers.swap_remove(index);
        } else if !previously_ready && peers[index].authenticated {
            let active = peers.swap_remove(index);
            peers.clear();
            peers.push(active);
        }
    }
}

#[cfg(test)]
mod tests;
