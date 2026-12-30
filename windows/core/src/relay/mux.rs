//! Client side of a relay node's `mux1` sessions: several request streams on one TLS connection,
//! resumed on a new connection after the old one is lost. Mirrors `relay/mux.go`.

use super::{RelayCredential, RelayEndpoint, RelayMessage, RelayOp, RelayTrust, connect_relay_tls, read_relay_message, write_relay_message};
use crate::error::{DeskError, Result};
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream, ReadHalf, WriteHalf};
use tokio::sync::{Notify, mpsc};
use tokio::time::Instant;

const OPEN: u8 = 1;
const DATA: u8 = 2;
const ACK: u8 = 3;
const CLOSE: u8 = 4;
const RESET: u8 = 5;
const PING: u8 = 6;
const PONG: u8 = 7;
const SYNC: u8 = 8;
const SYNC_END: u8 = 9;

const HEADER_BYTES: usize = 7;
const FRAME_BYTES: usize = 16 << 10;
const WINDOW: usize = 256 << 10;
const MAX_STREAMS: usize = 64;
const PING_EVERY: Duration = Duration::from_secs(5);
const SILENCE: Duration = Duration::from_secs(12);
/// After a network change the node has this long to answer before the transport is replaced.
const PROBE: Duration = Duration::from_secs(3);
const WRITE_TIMEOUT: Duration = Duration::from_secs(10);
/// The node keeps a session without a transport for its registration grace, 30 seconds by default.
const RESUME_FOR: Duration = Duration::from_secs(30);
const LINGER: Duration = Duration::from_secs(30);

struct Stream {
    announced: bool,
    unacked: VecDeque<u8>,
    acked: u64,
    flushed: u64,
    closing: Option<Instant>,
    close_flushed: bool,
    remote_closed: bool,
    received: u64,
    consumed: u64,
    ack_sent: u64,
    inbox: Option<mpsc::UnboundedSender<Vec<u8>>>,
    /// Wakes the stream's sender when the window opens or the stream ends.
    changed: Arc<Notify>,
}

#[derive(Default)]
struct State {
    streams: BTreeMap<u32, Stream>,
    last_id: u32,
    control: Vec<u8>,
    attached: bool,
    ready: bool,
    dead: bool,
    /// While resuming: the streams this side listed, then the offsets the node reported for them.
    listed: Vec<u32>,
    syncing: Option<HashMap<u32, u64>>,
}

impl State {
    fn queue(&mut self, kind: u8, id: u32, value: Option<u64>) {
        if self.attached {
            push_frame(&mut self.control, kind, id, value.map(u64::to_be_bytes).as_ref().map_or(&[], |bytes| &bytes[..]));
        }
    }

    fn drop_stream(&mut self, id: u32) {
        if let Some(stream) = self.streams.remove(&id) {
            stream.changed.notify_one();
        }
    }

    fn kill(&mut self) {
        self.dead = true;
        for (_, stream) in std::mem::take(&mut self.streams) {
            stream.changed.notify_one();
        }
    }
}

fn push_frame(out: &mut Vec<u8>, kind: u8, id: u32, payload: &[u8]) {
    out.push(kind);
    out.extend_from_slice(&id.to_be_bytes());
    out.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    out.extend_from_slice(payload);
}

struct Shared {
    state: Mutex<State>,
    work: Notify,
    network_changed: Notify,
}

pub(super) struct MuxClient {
    shared: Arc<Shared>,
}

impl Drop for MuxClient {
    fn drop(&mut self) {
        let mut state = self.shared.state.lock().unwrap();
        // Tell the node now, or it holds the registration and circuits for its whole grace.
        for id in state.streams.keys().copied().collect::<Vec<_>>() {
            state.queue(RESET, id, None);
        }
        state.kill();
        self.shared.work.notify_one();
    }
}

impl MuxClient {
    /// Opens a session. A relay `error` reply means the node does not offer sessions to this credential.
    pub(super) async fn connect(endpoint: &RelayEndpoint, trust: &RelayTrust, credential: &RelayCredential) -> Result<Self> {
        Self::negotiate(endpoint, trust, credential, false).await?.ok_or_else(|| DeskError::invalid("中继会话不受支持"))
    }

    pub(super) async fn negotiate(endpoint: &RelayEndpoint, trust: &RelayTrust, credential: &RelayCredential, hinted: bool) -> Result<Option<Self>> {
        let (transport, reply) = credential.open(endpoint, trust, RelayMessage::new(RelayOp::Mux), Duration::from_secs(5)).await?;
        if hinted && reply.op == RelayOp::Error && reply.error.as_deref() == Some("unsupported") {
            return Ok(None);
        }
        if hinted && reply.op == RelayOp::MuxReady {
            credential.require_capability(&reply)?;
            if !reply.capabilities.as_ref().is_some_and(|caps| caps.iter().any(|cap| cap == "mux1")) {
                return Ok(None);
            }
        }
        let (Some(session), Some(secret)) = (reply.session.filter(|id| id.len() == 64), reply.resume.filter(|secret| secret.len() == 32)) else {
            return Err(match reply.op {
                RelayOp::Error => credential.rejection(reply.error.as_deref()),
                _ => DeskError::invalid("中继会话响应无效"),
            });
        };
        if reply.op != RelayOp::MuxReady {
            return Err(DeskError::invalid("中继会话响应无效"));
        }
        let shared = Arc::new(Shared { state: Mutex::new(State::default()), work: Notify::new(), network_changed: Notify::new() });
        let (run, endpoint, trust) = (shared.clone(), endpoint.clone(), trust.clone());
        tokio::spawn(async move {
            let mut transport = Some(transport);
            let mut resumed = false;
            loop {
                let Some(current) = transport.take() else { break };
                if !drive(&run, current, resumed).await {
                    break;
                }
                resumed = true;
                transport = resume(&run, &endpoint, &trust, &session, &secret).await;
            }
            run.state.lock().unwrap().kill();
        });
        Ok(Some(Self { shared }))
    }

    /// Opens a stream that behaves like a fresh connection to the node.
    pub(super) fn open(&self) -> Option<DuplexStream> {
        let mut state = self.shared.state.lock().unwrap();
        if state.dead || state.streams.len() >= MAX_STREAMS || state.last_id == u32::MAX {
            return None;
        }
        state.last_id += 1;
        let id = state.last_id;
        let (inbox, delivered) = mpsc::unbounded_channel();
        let changed = Arc::new(Notify::new());
        state.streams.insert(
            id,
            Stream {
                announced: false,
                unacked: VecDeque::new(),
                acked: 0,
                flushed: 0,
                closing: None,
                close_flushed: false,
                remote_closed: false,
                received: 0,
                consumed: 0,
                ack_sent: 0,
                inbox: Some(inbox),
                changed: changed.clone(),
            },
        );
        drop(state);
        let (local, inner) = tokio::io::duplex(64 << 10);
        let (reader, writer) = tokio::io::split(inner);
        tokio::spawn(send(self.shared.clone(), id, reader, changed));
        tokio::spawn(deliver(self.shared.clone(), id, delivered, writer));
        self.shared.work.notify_one();
        Some(local)
    }

    /// Checks the transport at once instead of waiting for the next keepalive to go unanswered.
    pub(super) fn network_changed(&self) {
        self.shared.network_changed.notify_one();
    }
}

/// Moves what the application writes into the stream's window.
async fn send(shared: Arc<Shared>, id: u32, mut reader: ReadHalf<DuplexStream>, changed: Arc<Notify>) {
    let mut buffer = vec![0u8; FRAME_BYTES];
    let mut discard = false;
    loop {
        let room = {
            let mut state = shared.state.lock().unwrap();
            let Some(stream) = state.streams.get_mut(&id) else { return };
            if stream.remote_closed && stream.closing.is_none() {
                // The node stopped reading: answer its close and swallow what the application still writes.
                stream.closing = Some(Instant::now());
                discard = true;
                shared.work.notify_one();
            }
            if discard { FRAME_BYTES } else { (WINDOW - stream.unacked.len()).min(FRAME_BYTES) }
        };
        if room == 0 {
            changed.notified().await;
            continue;
        }
        let read = tokio::select! {
            read = reader.read(&mut buffer[..room]) => read,
            _ = changed.notified() => continue,
        };
        let mut state = shared.state.lock().unwrap();
        let Some(stream) = state.streams.get_mut(&id) else { return };
        match read {
            Ok(count) if count > 0 => {
                if !discard {
                    stream.unacked.extend(&buffer[..count]);
                    shared.work.notify_one();
                }
            }
            _ => {
                if stream.closing.is_none() {
                    stream.closing = Some(Instant::now());
                    shared.work.notify_one();
                }
                return;
            }
        }
    }
}

/// Hands received bytes to the application and acknowledges them once taken.
async fn deliver(shared: Arc<Shared>, id: u32, mut delivered: mpsc::UnboundedReceiver<Vec<u8>>, mut writer: WriteHalf<DuplexStream>) {
    let mut gone = false;
    while let Some(chunk) = delivered.recv().await {
        gone = gone || writer.write_all(&chunk).await.is_err();
        let mut state = shared.state.lock().unwrap();
        // A finished stream still owes the application what the node sent before closing.
        let Some(stream) = state.streams.get_mut(&id) else { continue };
        stream.consumed += chunk.len() as u64;
        if stream.consumed - stream.ack_sent >= (WINDOW / 4) as u64 {
            stream.ack_sent = stream.consumed;
            let consumed = stream.consumed;
            state.queue(ACK, id, Some(consumed));
            shared.work.notify_one();
        }
    }
    let _ = writer.shutdown().await;
}

/// Reconnects until the node's grace for a session without a transport has passed.
async fn resume(
    shared: &Shared,
    endpoint: &RelayEndpoint,
    trust: &RelayTrust,
    session: &str,
    secret: &[u8],
) -> Option<tokio_openssl::SslStream<tokio::net::TcpStream>> {
    let deadline = Instant::now() + RESUME_FOR;
    let mut backoff = Duration::from_millis(250);
    loop {
        // The node drops a session that holds no stream as soon as its transport is gone.
        if shared.state.lock().unwrap().streams.is_empty() {
            return None;
        }
        let attempt = async {
            let mut transport = connect_relay_tls(endpoint, trust).await?;
            let mut request = RelayMessage::new(RelayOp::Mux);
            request.session = Some(session.to_string());
            request.resume = Some(secret.to_vec());
            write_relay_message(&mut transport, &request).await?;
            let reply = read_relay_message(&mut transport, Duration::from_secs(5)).await?;
            Ok::<_, DeskError>((transport, reply.op))
        };
        match tokio::time::timeout_at(deadline, attempt).await {
            Ok(Ok((transport, RelayOp::MuxReady))) => return Some(transport),
            // The node answered and refused: the session expired or never existed there.
            Ok(Ok(_)) | Err(_) => return None,
            // A handshake cut short by the network reports like a rejected certificate; both are retried.
            Ok(Err(_)) => {}
        }
        if Instant::now() + backoff >= deadline {
            return None;
        }
        tokio::select! {
            _ = tokio::time::sleep(backoff) => {}
            _ = shared.network_changed.notified() => {}
        }
        backoff = (backoff * 2).min(Duration::from_secs(2));
    }
}

/// Serves one transport. Returns whether the session may be resumed on another.
async fn drive<T: AsyncRead + AsyncWrite>(shared: &Shared, transport: T, resumed: bool) -> bool {
    let (mut reader, mut writer) = tokio::io::split(transport);
    {
        let mut state = shared.state.lock().unwrap();
        if state.dead {
            return false;
        }
        state.attached = true;
        state.ready = !resumed;
        state.control.clear();
        state.syncing = None;
        if resumed {
            let mut control = Vec::new();
            state.listed.clear();
            for (&id, stream) in &mut state.streams {
                // Being listed announces a stream whose open frame the old transport lost.
                stream.announced = true;
                push_frame(&mut control, SYNC, id, &stream.received.to_be_bytes());
            }
            push_frame(&mut control, SYNC_END, 0, &[]);
            state.listed = state.streams.keys().copied().collect();
            state.control = control;
            state.syncing = Some(HashMap::new());
        }
    }
    let mut pending = Vec::with_capacity(HEADER_BYTES + FRAME_BYTES);
    let mut chunk = vec![0u8; 32 << 10];
    let mut silent_at = Instant::now() + SILENCE;
    let mut idle_since = None;
    let mut ping = tokio::time::interval(PING_EVERY);
    ping.tick().await;
    let resumable = loop {
        if let Err(resumable) = flush(shared, &mut writer).await {
            break resumable;
        }
        tokio::select! {
            read = reader.read(&mut chunk) => {
                let Ok(count) = read else { break true };
                if count == 0 {
                    break true;
                }
                silent_at = Instant::now() + SILENCE;
                pending.extend_from_slice(&chunk[..count]);
                let mut offset = 0;
                let mut valid = true;
                while valid && pending.len() - offset >= HEADER_BYTES {
                    let length = u16::from_be_bytes([pending[offset + 5], pending[offset + 6]]) as usize;
                    if length > FRAME_BYTES {
                        valid = false;
                    } else if pending.len() - offset < HEADER_BYTES + length {
                        break;
                    } else {
                        let id = u32::from_be_bytes(pending[offset + 1..offset + 5].try_into().unwrap());
                        let payload = &pending[offset + HEADER_BYTES..offset + HEADER_BYTES + length];
                        valid = receive(&mut shared.state.lock().unwrap(), pending[offset], id, payload);
                        offset += HEADER_BYTES + length;
                    }
                }
                if !valid {
                    break false;
                }
                pending.drain(..offset);
            }
            _ = shared.work.notified() => {}
            _ = shared.network_changed.notified() => {
                silent_at = silent_at.min(Instant::now() + PROBE);
                shared.state.lock().unwrap().queue(PING, 0, None);
            }
            _ = ping.tick() => {
                let mut state = shared.state.lock().unwrap();
                state.queue(PING, 0, None);
                let abandoned: Vec<u32> =
                    state.streams.iter().filter(|(_, stream)| stream.closing.is_some_and(|at| at.elapsed() >= LINGER)).map(|(&id, _)| id).collect();
                for id in abandoned {
                    state.queue(RESET, id, None);
                    state.drop_stream(id);
                }
                // An unused session gives its connection back to the node; the link opens another when needed.
                if !state.streams.is_empty() {
                    idle_since = None;
                } else if idle_since.get_or_insert_with(Instant::now).elapsed() >= LINGER {
                    state.kill();
                    break false;
                }
            }
            _ = tokio::time::sleep_until(silent_at) => break true,
        }
    };
    let mut state = shared.state.lock().unwrap();
    state.attached = false;
    state.ready = false;
    state.control.clear();
    state.syncing = None;
    resumable && !state.dead
}

/// Writes everything that is due. The error tells whether the session may be resumed.
async fn flush<W: AsyncWrite + Unpin>(shared: &Shared, writer: &mut W) -> std::result::Result<(), bool> {
    loop {
        let (mut out, dead) = {
            let mut state = shared.state.lock().unwrap();
            (std::mem::take(&mut state.control), state.dead)
        };
        if dead {
            if !out.is_empty() {
                let _ = tokio::time::timeout(Duration::from_secs(2), async {
                    writer.write_all(&out).await?;
                    writer.flush().await
                })
                .await;
            }
            return Err(false);
        }
        {
            let mut state = shared.state.lock().unwrap();
            if state.ready {
                let mut finished = Vec::new();
                for (&id, stream) in &mut state.streams {
                    if out.len() >= WINDOW {
                        break;
                    }
                    if !stream.announced {
                        stream.announced = true;
                        push_frame(&mut out, OPEN, id, &[]);
                    }
                    let mut start = (stream.flushed - stream.acked) as usize;
                    while start < stream.unacked.len() && out.len() < WINDOW {
                        let count = (stream.unacked.len() - start).min(FRAME_BYTES);
                        out.push(DATA);
                        out.extend_from_slice(&id.to_be_bytes());
                        out.extend_from_slice(&(count as u16).to_be_bytes());
                        out.extend(stream.unacked.range(start..start + count));
                        start += count;
                    }
                    stream.flushed = stream.acked + start as u64;
                    if stream.closing.is_some() && !stream.close_flushed && start == stream.unacked.len() {
                        stream.close_flushed = true;
                        push_frame(&mut out, CLOSE, id, &[]);
                        if stream.remote_closed {
                            finished.push(id);
                        }
                    }
                }
                for id in finished {
                    state.drop_stream(id);
                }
            }
        }
        if out.is_empty() {
            return Ok(());
        }
        match tokio::time::timeout(WRITE_TIMEOUT, async {
            writer.write_all(&out).await?;
            writer.flush().await
        })
        .await
        {
            Ok(Ok(())) => {}
            _ => return Err(true),
        }
    }
}

/// Applies one frame; `false` means the node broke the protocol and the session ends.
fn receive(state: &mut State, kind: u8, id: u32, payload: &[u8]) -> bool {
    let value = match kind {
        ACK | SYNC => match <[u8; 8]>::try_from(payload) {
            Ok(bytes) => u64::from_be_bytes(bytes),
            Err(_) => return false,
        },
        DATA => 0,
        _ if !payload.is_empty() => return false,
        _ => 0,
    };
    match kind {
        DATA => {
            let ready = state.ready;
            let Some(stream) = state.streams.get_mut(&id) else { return true };
            if !ready || stream.remote_closed || (stream.received - stream.consumed) as usize + payload.len() > WINDOW {
                return false;
            }
            stream.received += payload.len() as u64;
            // An empty frame occupies no window, so queueing it would be unbounded.
            if !payload.is_empty() && stream.inbox.as_ref().is_none_or(|inbox| inbox.send(payload.to_vec()).is_err()) {
                stream.consumed += payload.len() as u64;
            }
        }
        ACK => {
            let Some(stream) = state.streams.get_mut(&id) else { return true };
            if value < stream.acked || value > stream.flushed {
                return false;
            }
            stream.unacked.drain(..(value - stream.acked) as usize);
            stream.acked = value;
            stream.changed.notify_one();
        }
        CLOSE => {
            let Some(stream) = state.streams.get_mut(&id) else { return true };
            stream.remote_closed = true;
            stream.inbox = None;
            stream.changed.notify_one();
            if stream.closing.is_some() && stream.close_flushed {
                state.drop_stream(id);
            }
        }
        RESET => state.drop_stream(id),
        PING => state.queue(PONG, 0, None),
        PONG => {}
        SYNC => match &mut state.syncing {
            Some(offsets) if offsets.len() < MAX_STREAMS => {
                offsets.insert(id, value);
            }
            _ => return false,
        },
        SYNC_END => {
            let Some(offsets) = state.syncing.take() else { return false };
            for id in std::mem::take(&mut state.listed) {
                let Some(stream) = state.streams.get_mut(&id) else { continue };
                let Some(&received) = offsets.get(&id) else {
                    state.drop_stream(id);
                    continue;
                };
                if received < stream.acked || received > stream.acked + stream.unacked.len() as u64 {
                    return false;
                }
                stream.flushed = received;
                stream.close_flushed = false;
                // Acknowledgements lost with the old transport would leave the node waiting.
                stream.ack_sent = stream.consumed;
                let consumed = stream.consumed;
                state.queue(ACK, id, Some(consumed));
            }
            state.ready = true;
        }
        _ => return false,
    }
    true
}
