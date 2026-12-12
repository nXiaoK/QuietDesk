//! A framed, heartbeat-supervised connection, the counterpart of `Peer` in
//! `Sources/QuietDeskCore/Transport.swift`.

use crate::error::{DeskError, Result};
use crate::messages::RemoteInput;
use crate::session_permissions::SessionPermissionTicket;
use crate::temporary_assistance::AssistScope;
use crate::video_pacing::VideoPacer;
use crate::wire::{self, MAXIMUM_MESSAGE_BYTES, Message, MessageKind};
use std::io;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio::sync::{mpsc, watch};
use tokio::time::Instant;

#[derive(Clone, Copy, Debug)]
pub struct PeerConfig {
    /// How often a ping is sent, and how often silence is checked.
    pub heartbeat: Duration,
    /// Silence longer than this closes the connection. Both sides ping, so a live path is never silent.
    pub idle_timeout: Duration,
}

impl Default for PeerConfig {
    fn default() -> Self {
        Self { heartbeat: Duration::from_secs(5), idle_timeout: Duration::from_secs(30) }
    }
}

pub(crate) fn microphone_poll() -> tokio::time::Interval {
    let mut interval = tokio::time::interval(Duration::from_millis(10));
    interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    interval
}

#[derive(Debug)]
pub enum PeerEvent {
    Message(Message),
    AssistanceInput(Box<RemoteInput>, SessionPermissionTicket),
    /// Round trip of an application heartbeat in milliseconds, queueing on both sides included.
    RoundTrip(f64),
    /// Always the last event.
    Closed(DeskError),
}

enum Delivery {
    Ordered,
    ReliableInput(Instant),
    PacedVideo(u32),
    Realtime(Box<dyn FnOnce() -> bool + Send>),
}

impl Delivery {
    fn at_enqueue(self, kind: MessageKind) -> Self {
        if cfg!(windows) && kind == MessageKind::Input && matches!(self, Self::Ordered) { Self::ReliableInput(Instant::now()) } else { self }
    }
}

#[derive(Default)]
struct InputSendStats {
    count: u64,
    queue_total: Duration,
    queue_peak: Duration,
    write_total: Duration,
    write_peak: Duration,
}

impl InputSendStats {
    async fn write(&mut self, writer: &mut (impl AsyncWrite + Unpin), bytes: &[u8], queued: Instant) -> io::Result<()> {
        let started = Instant::now();
        writer.write_all(bytes).await?;
        let write = started.elapsed();
        let queue = started.duration_since(queued);
        self.count += 1;
        self.queue_total += queue;
        self.queue_peak = self.queue_peak.max(queue);
        self.write_total += write;
        self.write_peak = self.write_peak.max(write);
        Ok(())
    }

    fn take_report(&mut self) -> Option<String> {
        if self.count == 0 {
            return None;
        }
        let stats = std::mem::take(self);
        let ms = |duration: Duration| duration.as_secs_f64() * 1000.0;
        Some(format!(
            "viewer input send stats count={} queue_avg_ms={:.3} queue_peak_ms={:.3} write_avg_ms={:.3} write_peak_ms={:.3}",
            stats.count,
            ms(stats.queue_total) / stats.count as f64,
            ms(stats.queue_peak),
            ms(stats.write_total) / stats.count as f64,
            ms(stats.write_peak),
        ))
    }
}

enum Outgoing {
    Message {
        bytes: Vec<u8>,
        delivery: Delivery,
    },
    /// Send what is queued, then close; with a reason when the connection itself gave up.
    Close(Option<DeskError>),
    Final(Vec<u8>),
}

struct Shared {
    ordered_ping_kind: AtomicU8,
    retiring: AtomicBool,
    pending_bytes: AtomicUsize,
    last_received: Mutex<Instant>,
    ping: Mutex<Option<(u64, Instant)>>,
}

/// Queues messages for sending. Clones share one connection.
#[derive(Clone)]
pub struct PeerHandle {
    outgoing: mpsc::UnboundedSender<Outgoing>,
    shared: Arc<Shared>,
    finished: watch::Receiver<bool>,
    abort: watch::Sender<bool>,
}

impl PeerHandle {
    /// A released Mac finishes the preceding input/release handler before echoing the next ping.
    /// The two Rust roles order these echoes with input, while ordinary heartbeats stay on the I/O task.
    pub(crate) fn order_input_echoes(&self, kind: MessageKind) {
        self.shared.ordered_ping_kind.store(kind as u8, Ordering::Release);
    }

    /// Queues a message behind those already queued. An error means the message itself cannot be sent;
    /// a connection that has closed drops it, and `PeerEvent::Closed` tells the session why it closed.
    pub fn send(&self, message: &Message) -> Result<()> {
        self.enqueue(message, Delivery::Ordered)
    }

    /// The sender owns consent for the current unmuted interval. Dropping it invalidates queued periods.
    pub fn send_microphone_period(&self, message: &Message, consent: &Arc<()>) -> Result<()> {
        debug_assert_eq!(message.kind, MessageKind::SessionMicrophone);
        // Four 20 ms PCM periods fit within this control-channel budget.
        if self.queued_send_bytes() + message.payload.len() + 5 <= 8 * 1024 {
            let consent = Arc::downgrade(consent);
            self.send_realtime(message, move || consent.strong_count() != 0)?;
        }
        Ok(())
    }

    /// Drops a queued real-time sample if it is stale by the time writing can begin.
    pub fn send_realtime(&self, message: &Message, fresh: impl FnOnce() -> bool + Send + 'static) -> Result<()> {
        self.enqueue(message, Delivery::Realtime(Box::new(fresh)))
    }

    /// Dedicated video connections may pace media without delaying input on the control connection.
    pub(crate) fn send_video(&self, message: &Message, megabits: u32) -> Result<()> {
        debug_assert_eq!(message.kind, MessageKind::MediaFrame);
        self.enqueue(message, Delivery::PacedVideo(megabits))
    }

    fn enqueue(&self, message: &Message, delivery: Delivery) -> Result<()> {
        let bytes = message.framed()?;
        // Video is paced by acknowledgements, so a queue this deep means the path has stalled.
        if self.shared.pending_bytes.fetch_add(bytes.len(), Ordering::Relaxed) + bytes.len() > MAXIMUM_MESSAGE_BYTES * 2 {
            let _ = self.outgoing.send(Outgoing::Close(Some(DeskError::Network("网络发送队列已满".to_string()))));
        } else {
            let delivery = delivery.at_enqueue(message.kind);
            let _ = self.outgoing.send(Outgoing::Message { bytes, delivery });
        }
        Ok(())
    }

    pub(crate) fn queued_send_bytes(&self) -> usize {
        self.shared.pending_bytes.load(Ordering::Relaxed)
    }

    /// Sends what is queued, then closes the connection.
    pub fn close(&self) {
        let _ = self.outgoing.send(Outgoing::Close(None));
    }

    /// Discards queued messages and closes the transport immediately.
    pub fn abort(&self) {
        self.abort.send_replace(true);
    }

    /// Sends a final control notice ahead of queued traffic. The caller bounds any in-flight write.
    pub(crate) fn retire_with_notice(&self, message: &Message) -> Result<()> {
        let bytes = message.framed()?;
        self.shared.retiring.store(true, Ordering::Release);
        let _ = self.outgoing.send(Outgoing::Final(bytes));
        Ok(())
    }

    /// Completes once the connection has closed and everything it could still send or receive is done.
    pub async fn finished(&self) {
        let _ = self.finished.clone().wait_for(|finished| *finished).await;
    }
}

pub(crate) fn input_echo(sequence: u32) -> [u8; 8] {
    let mut bytes = *b"QDIN0000";
    bytes[4..].copy_from_slice(&sequence.to_be_bytes());
    bytes
}

struct ActivityReader<R> {
    inner: R,
    shared: Arc<Shared>,
}

impl<R: AsyncRead + Unpin> AsyncRead for ActivityReader<R> {
    fn poll_read(mut self: Pin<&mut Self>, context: &mut Context<'_>, buffer: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        let before = buffer.filled().len();
        let result = Pin::new(&mut self.inner).poll_read(context, buffer);
        if buffer.filled().len() > before {
            *self.shared.last_received.lock().unwrap() = Instant::now();
        }
        result
    }
}

/// After this side stops sending, how long the other side has to finish what it was sending.
const LINGER: Duration = Duration::from_millis(500);

/// Starts the connection's tasks on the current runtime. Events end with `PeerEvent::Closed`.
pub fn spawn<S>(stream: S, config: PeerConfig) -> (PeerHandle, mpsc::Receiver<PeerEvent>)
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    spawn_with_initial_message(stream, config, None)
}

/// Starts a peer after its caller has already read the first application message.
pub fn spawn_with_initial_message<S>(stream: S, config: PeerConfig, initial_message: Option<Message>) -> (PeerHandle, mpsc::Receiver<PeerEvent>)
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    spawn_peer(stream, config, initial_message, None)
}

pub fn spawn_assistance<S>(stream: S, config: PeerConfig, scope: Arc<AssistScope>) -> (PeerHandle, mpsc::Receiver<PeerEvent>)
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    spawn_peer(stream, config, None, Some(scope))
}

fn spawn_peer<S>(stream: S, config: PeerConfig, initial_message: Option<Message>, assist: Option<Arc<AssistScope>>) -> (PeerHandle, mpsc::Receiver<PeerEvent>)
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let (reader, mut writer) = tokio::io::split(stream);
    let (outgoing, mut queued) = mpsc::unbounded_channel();
    // A full channel stops reading, which lets TCP push back on a peer that sends faster than the session consumes.
    let (events, incoming) = mpsc::channel(32);
    if let Some(message) = initial_message {
        events.try_send(PeerEvent::Message(message)).expect("the newly created peer queue has room");
    }
    let (finish, finished) = watch::channel(false);
    let (abort, mut aborted) = watch::channel(false);
    let shared = Arc::new(Shared {
        ordered_ping_kind: AtomicU8::new(0),
        retiring: AtomicBool::new(false),
        pending_bytes: AtomicUsize::new(0),
        last_received: Mutex::new(Instant::now()),
        ping: Mutex::new(None),
    });
    let handle = PeerHandle { outgoing, shared: shared.clone(), finished, abort };

    let read_handle = handle.clone();
    let read_events = events.clone();
    let mut reading = tokio::spawn(async move {
        let mut reader = ActivityReader { inner: reader, shared: read_handle.shared.clone() };
        loop {
            let message = match wire::read_message(&mut reader).await {
                Ok(Some(message)) => message,
                Ok(None) => return DeskError::Network("对方已断开连接".to_string()),
                Err(error) => return error,
            };
            let ordered = read_handle.shared.ordered_ping_kind.load(Ordering::Acquire) == message.kind as u8
                && message.payload.len() == 8
                && message.payload.starts_with(b"QDIN");
            match message.kind {
                MessageKind::Ping if !ordered => {
                    let echo = if message.payload.len() == 8 { message.payload } else { Vec::new() };
                    let _ = read_handle.send(&Message::new(MessageKind::Pong, echo));
                }
                MessageKind::Pong if !ordered => {
                    let sent = read_handle.shared.ping.lock().unwrap().take_if(|(identifier, _)| identifier.to_be_bytes()[..] == message.payload[..]);
                    if let Some((_, sent)) = sent {
                        let _ = read_events.send(PeerEvent::RoundTrip(sent.elapsed().as_secs_f64() * 1000.0)).await;
                    }
                }
                _ => {
                    let event = if let Some(scope) = &assist
                        && message.kind == MessageKind::Input
                    {
                        let Some(ticket) = scope.authorize_input() else { continue };
                        let input: RemoteInput = match message.read_json() {
                            Ok(input) => input,
                            Err(error) => return error,
                        };
                        if let Err(error) = input.validate() {
                            return error;
                        }
                        PeerEvent::AssistanceInput(Box::new(input), ticket)
                    } else {
                        PeerEvent::Message(message)
                    };
                    // A retiring host drops its session inbox while the viewer can still be
                    // acknowledging video. Keep draining input until the final write closes.
                    if read_events.send(event).await.is_err() && !read_handle.shared.retiring.load(Ordering::Acquire) {
                        return DeskError::Network("已断开连接".to_string());
                    }
                }
            }
        }
    });

    let read_abort = reading.abort_handle();
    tokio::spawn(async move {
        let drive = async {
            let mut heartbeat = tokio::time::interval(config.heartbeat);
            let mut sequence = 0u64;
            let mut pacer = None;
            let mut input_stats = InputSendStats::default();
            let stopped = loop {
                tokio::select! {
                    next = queued.recv() => match next {
                        Some(Outgoing::Message { bytes, delivery }) => {
                            if shared.retiring.load(Ordering::Acquire) {
                                shared.pending_bytes.fetch_sub(bytes.len(), Ordering::Relaxed);
                                continue;
                            }
                            let written = match delivery {
                                Delivery::PacedVideo(target) => {
                                    let now = Instant::now();
                                    let pacing = pacer.get_or_insert_with(|| VideoPacer::at(target, now));
                                    pacing.set_target(target, now);
                                    pacing.write(&mut writer, &bytes).await
                                }
                                Delivery::Ordered => writer.write_all(&bytes).await,
                                Delivery::ReliableInput(queued) => input_stats.write(&mut writer, &bytes, queued).await,
                                Delivery::Realtime(fresh) => {
                                    if !fresh() {
                                        shared.pending_bytes.fetch_sub(bytes.len(), Ordering::Relaxed);
                                        continue;
                                    }
                                    writer.write_all(&bytes).await
                                }
                            };
                            shared.pending_bytes.fetch_sub(bytes.len(), Ordering::Relaxed);
                            if let Err(error) = written { break Err(DeskError::from(error)); }
                        }
                        Some(Outgoing::Final(bytes)) => {
                            let sent = writer.write_all(&bytes).await;
                            break Err(sent.err().map_or_else(|| DeskError::Network("已断开连接".into()), DeskError::from));
                        }
                        Some(Outgoing::Close(_)) if shared.retiring.load(Ordering::Acquire) => continue,
                        Some(Outgoing::Close(reason)) => break Err(reason.unwrap_or_else(|| DeskError::Network("已断开连接".to_string()))),
                        None => break Err(DeskError::Network("已断开连接".to_string())),
                    },
                    ended = &mut reading => break Ok(ended.unwrap_or_else(|_| DeskError::Network("已断开连接".to_string()))),
                    _ = heartbeat.tick() => {
                        if shared.last_received.lock().unwrap().elapsed() > config.idle_timeout {
                            break Err(DeskError::Network(format!("连接超过 {} 秒无数据", config.idle_timeout.as_secs())));
                        }
                        sequence += 1;
                        let payload = {
                            let mut ping = shared.ping.lock().unwrap();
                            // An unanswered ping keeps its start time, so a slow answer still measures the real delay.
                            let (identifier, _) = *ping.get_or_insert((sequence, Instant::now()));
                            identifier.to_be_bytes().to_vec()
                        };
                        let bytes = Message::new(MessageKind::Ping, payload).framed().expect("a ping fits a frame");
                        if let Err(error) = writer.write_all(&bytes).await { break Err(DeskError::from(error)); }
                        if sequence > 1 && let Some(report) = input_stats.take_report() {
                            log::info!("{report}");
                        }
                    }
                }
            };
            let _ = writer.shutdown().await;
            let reason = match stopped {
                Ok(read_reason) => read_reason,
                Err(reason) => {
                    // The other side may still be sending its last messages, such as the notice that it ended the
                    // session. They reach the session before the closing event; a side that never finishes is cut off.
                    if tokio::time::timeout(LINGER, &mut reading).await.is_err() {
                        reading.abort();
                    }
                    reason
                }
            };
            let _ = events.send(PeerEvent::Closed(reason)).await;
        };
        tokio::select! {
            () = drive => {},
            _ = aborted.wait_for(|stop| *stop) => read_abort.abort(),
        }
        let _ = finish.send(true);
    });

    (handle, incoming)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncReadExt;

    fn fast() -> PeerConfig {
        PeerConfig { heartbeat: Duration::from_millis(20), idle_timeout: Duration::from_millis(200) }
    }

    #[test]
    fn only_windows_reliable_inputs_are_timed() {
        assert_eq!(matches!(Delivery::Ordered.at_enqueue(MessageKind::Input), Delivery::ReliableInput(_)), cfg!(windows));
        for kind in [MessageKind::ReleaseInput, MessageKind::InputStatus, MessageKind::Ping, MessageKind::Video, MessageKind::SessionMicrophone] {
            assert!(matches!(Delivery::Ordered.at_enqueue(kind), Delivery::Ordered));
        }
        assert!(matches!(Delivery::Realtime(Box::new(|| true)).at_enqueue(MessageKind::Input), Delivery::Realtime(_)));
        assert!(matches!(Delivery::PacedVideo(12).at_enqueue(MessageKind::MediaFrame), Delivery::PacedVideo(12)));
    }

    #[tokio::test(start_paused = true)]
    async fn reliable_input_reports_separate_queue_and_write_times_only_for_completed_writes() {
        let (mut writer, mut reader) = tokio::io::duplex(2);
        let mut stats = InputSendStats::default();
        assert!(stats.take_report().is_none());
        let queued = Instant::now();
        tokio::time::advance(Duration::from_millis(4)).await;
        let read = async {
            tokio::time::advance(Duration::from_millis(6)).await;
            let mut bytes = [0; 3];
            reader.read_exact(&mut bytes).await.unwrap();
            assert_eq!(bytes, [1, 2, 3]);
        };
        let (written, ()) = tokio::join!(biased; stats.write(&mut writer, &[1, 2, 3], queued), read);
        written.unwrap();
        let queued = Instant::now();
        tokio::time::advance(Duration::from_millis(2)).await;
        stats.write(&mut writer, &[4], queued).await.unwrap();
        assert_eq!(reader.read_u8().await.unwrap(), 4);
        drop(reader);
        assert!(stats.write(&mut writer, &[5], Instant::now()).await.is_err());
        assert_eq!(
            stats.take_report().as_deref(),
            Some("viewer input send stats count=2 queue_avg_ms=3.000 queue_peak_ms=4.000 write_avg_ms=3.000 write_peak_ms=6.000")
        );
        assert!(stats.take_report().is_none());
    }

    #[tokio::test]
    async fn retiring_an_auxiliary_channel_interrupts_a_stalled_write() {
        let (local, mut unread) = tokio::io::duplex(16);
        let (peer, _events) = spawn(local, fast());
        peer.send(&Message::new(MessageKind::MediaFrame, vec![0; 8192])).unwrap();
        let mut header = [0; 4];
        unread.read_exact(&mut header).await.unwrap();
        peer.abort();
        tokio::time::timeout(Duration::from_secs(1), peer.finished()).await.unwrap();
        let mut remaining = Vec::new();
        unread.read_to_end(&mut remaining).await.unwrap();
        assert!(remaining.len() <= 16);
    }

    async fn next_message(events: &mut mpsc::Receiver<PeerEvent>) -> Option<Message> {
        loop {
            match events.recv().await? {
                PeerEvent::Message(message) => return Some(message),
                PeerEvent::RoundTrip(_) | PeerEvent::AssistanceInput(..) => {}
                PeerEvent::Closed(_) => return None,
            }
        }
    }

    #[tokio::test]
    async fn messages_arrive_in_order_and_heartbeats_measure_the_round_trip() {
        let (left, right) = tokio::io::duplex(64 * 1024);
        let (sender, mut sender_events) = spawn(left, fast());
        let (_receiver, mut receiver_events) = spawn(right, fast());
        for number in 0..5u8 {
            sender.send(&Message::new(MessageKind::Input, vec![number])).unwrap();
        }
        for number in 0..5u8 {
            assert_eq!(next_message(&mut receiver_events).await.unwrap().payload, vec![number]);
        }
        let round_trip = loop {
            match sender_events.recv().await.unwrap() {
                PeerEvent::RoundTrip(milliseconds) => break milliseconds,
                PeerEvent::Message(_) | PeerEvent::AssistanceInput(..) => {}
                PeerEvent::Closed(reason) => panic!("closed: {reason}"),
            }
        };
        assert!((0.0..1000.0).contains(&round_trip));
    }

    #[tokio::test]
    async fn paused_microphone_discards_queued_periods_without_interrupting_the_desktop() {
        let (left, right) = tokio::io::duplex(16);
        let (sender, _events) = spawn(left, PeerConfig::default());
        let desktop = Message::new(MessageKind::Input, vec![7; 512]);
        sender.send(&desktop).unwrap();
        tokio::task::yield_now().await;

        let packet = |tag, sample: Option<u8>| {
            let mut payload = vec![tag];
            payload.extend_from_slice(&1u64.to_be_bytes());
            if let Some(value) = sample {
                payload.resize(9 + 1920, value);
            }
            Message::new(MessageKind::SessionMicrophone, payload)
        };
        let old = Arc::new(());
        for _ in 0..10 {
            sender.send_microphone_period(&packet(4, Some(1)), &old).unwrap();
        }
        assert!(sender.queued_send_bytes() > 1920 && sender.queued_send_bytes() <= 8 * 1024);
        drop(old);
        let mute = packet(5, None);
        let resume = packet(6, None);
        sender.send(&mute).unwrap();
        sender.send(&resume).unwrap();

        let (_peer, mut incoming) = spawn(right, PeerConfig::default());
        tokio::time::timeout(Duration::from_secs(3), async {
            for expected in [desktop, mute, resume] {
                assert_eq!(next_message(&mut incoming).await.unwrap(), expected);
            }
            let current = Arc::new(());
            let live = packet(4, Some(9));
            sender.send_microphone_period(&live, &current).unwrap();
            assert_eq!(next_message(&mut incoming).await.unwrap().payload, live.payload);
        })
        .await
        .unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn a_large_dedicated_frame_is_paced_and_reassembled_before_its_successor() {
        let (left, right) = tokio::io::duplex(256 * 1024);
        let (sender, _sender_events) = spawn(left, PeerConfig::default());
        let (_receiver, mut received) = spawn(right, PeerConfig::default());
        let start = Instant::now();
        let first = Message::new(MessageKind::MediaFrame, vec![0xab; 192 * 1024]);
        let second = Message::new(MessageKind::MediaFrame, vec![1, 2]);
        sender.send_video(&first, 1).unwrap();
        sender.send_video(&second, 8).unwrap();
        assert_eq!(next_message(&mut received).await.unwrap().payload, first.payload);
        assert!(start.elapsed() >= Duration::from_millis(26));
        assert_eq!(next_message(&mut received).await.unwrap().payload, second.payload);
    }

    #[tokio::test]
    async fn desktop_retirement_discards_queued_media_and_sends_only_the_final_notice() {
        let (left, right) = tokio::io::duplex(64 * 1024);
        let (sender, _) = spawn(left, fast());
        let (_receiver, mut events) = spawn(right, fast());
        sender.send(&Message::new(MessageKind::Video, vec![0; 8192])).unwrap();
        let notice = Message::empty(MessageKind::SessionTermination);
        sender.retire_with_notice(&notice).unwrap();
        assert_eq!(next_message(&mut events).await.unwrap().kind, MessageKind::SessionTermination);
        assert!(next_message(&mut events).await.is_none());
    }

    #[tokio::test]
    async fn a_retiring_host_delivers_its_notice_while_the_viewer_acknowledges_video() {
        let (local, mut viewer) = tokio::io::duplex(16);
        let (host, events) = spawn(local, PeerConfig::default());
        assert_eq!(wire::read_message(&mut viewer).await.unwrap().unwrap().kind, MessageKind::Ping);

        let video = Message::new(MessageKind::Video, vec![0; 128]);
        host.send(&video).unwrap();
        let size = viewer.read_u32().await.unwrap();
        assert_eq!(size as usize, video.payload.len() + 1);
        let notice = Message::empty(MessageKind::SessionTermination);
        host.retire_with_notice(&notice).unwrap();
        drop(events); // The host session has returned, with a video write still in flight.

        let ack = Message::new(MessageKind::Acknowledgement, vec![0; 4]).framed().unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            for _ in 0..8 {
                viewer.write_all(&ack).await.unwrap();
            }
            let mut body = vec![0; size as usize];
            viewer.read_exact(&mut body).await.unwrap();
            assert_eq!(body, video.framed().unwrap()[4..]);
            assert_eq!(wire::read_message(&mut viewer).await.unwrap(), Some(notice));
        })
        .await
        .expect("pending acknowledgements must not prevent delivery of the final notice");
    }

    #[tokio::test]
    async fn retiring_a_talk_epoch_drops_its_sample_behind_a_blocked_camera_write() {
        let (left, right) = tokio::io::duplex(64);
        let (sender, _events) = spawn(left, PeerConfig::default());
        let camera = Message::new(MessageKind::CameraJpeg, vec![0; 256]);
        let frame = Message::new(MessageKind::TalkFrame, vec![1; 30]);
        let stop = Message::empty(MessageKind::TalkControl);
        let live = Arc::new(AtomicBool::new(true));
        sender.send(&camera).unwrap();
        tokio::task::yield_now().await;
        let send_live = live.clone();
        sender.send_realtime(&frame, move || send_live.load(Ordering::Acquire)).unwrap();
        live.store(false, Ordering::Release);
        sender.send(&stop).unwrap();
        let (_peer, mut incoming) = spawn(right, PeerConfig::default());
        tokio::time::timeout(Duration::from_secs(2), async {
            assert_eq!(next_message(&mut incoming).await.unwrap(), camera);
            assert_eq!(next_message(&mut incoming).await.unwrap(), stop);
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn close_delivers_queued_messages_then_ends_both_sides() {
        let (left, right) = tokio::io::duplex(64 * 1024);
        let (sender, mut sender_events) = spawn(left, fast());
        let (_receiver, mut receiver_events) = spawn(right, fast());
        sender.send(&Message::empty(MessageKind::ReleaseInput)).unwrap();
        sender.close();
        assert_eq!(next_message(&mut receiver_events).await.unwrap().kind, MessageKind::ReleaseInput);
        assert!(next_message(&mut receiver_events).await.is_none());
        assert!(next_message(&mut sender_events).await.is_none());
        sender.finished().await;
        // A message for a closed connection is dropped; only one that cannot be framed is an error.
        sender.send(&Message::empty(MessageKind::ReleaseInput)).unwrap();
        assert!(sender.send(&Message::new(MessageKind::Video, vec![0; MAXIMUM_MESSAGE_BYTES])).is_err());
    }

    #[tokio::test]
    async fn a_silent_peer_times_out_and_a_ping_is_answered_with_its_payload() {
        let (left, mut raw) = tokio::io::duplex(64 * 1024);
        let (_handle, mut events) = spawn(left, fast());
        raw.write_all(&Message::new(MessageKind::Ping, vec![1, 2, 3, 4, 5, 6, 7, 8]).framed().unwrap()).await.unwrap();
        let mut seen_pong = false;
        // Read what the peer writes without ever answering its own pings.
        let reader = async {
            loop {
                let mut header = [0u8; 5];
                if raw.read_exact(&mut header).await.is_err() {
                    break;
                }
                let mut payload = vec![0u8; u32::from_be_bytes(header[..4].try_into().unwrap()) as usize - 1];
                raw.read_exact(&mut payload).await.unwrap();
                if header[4] == MessageKind::Pong as u8 {
                    assert_eq!(payload, [1, 2, 3, 4, 5, 6, 7, 8]);
                    seen_pong = true;
                }
            }
        };
        let closed = async {
            loop {
                if let PeerEvent::Closed(reason) = events.recv().await.unwrap() {
                    break reason;
                }
            }
        };
        let (_, reason) = tokio::join!(reader, closed);
        assert!(seen_pong);
        assert!(reason.to_string().contains("无数据"));
    }

    #[tokio::test]
    async fn an_unknown_message_kind_closes_the_connection() {
        let (left, mut raw) = tokio::io::duplex(1024);
        let (_handle, mut events) = spawn(left, fast());
        raw.write_all(&[0, 0, 0, 1, 99]).await.unwrap();
        let reason = loop {
            if let PeerEvent::Closed(reason) = events.recv().await.unwrap() {
                break reason;
            }
        };
        assert!(matches!(reason, DeskError::Invalid(_)));
    }
}
