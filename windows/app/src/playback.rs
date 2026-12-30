//! One producer (the authenticated connection) and one decoder per attempt.
//! A decoder can finish a native call after cancellation. Publication and
//! cancellation serialize on the same lock, including for legacy video.
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::media::{DecodeReceipt, MediaStreamId, window};
use quietdesk_core::video::VideoPacket;
use std::collections::VecDeque;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Instant;

pub(crate) enum Command<D> {
    Packet { packet: VideoPacket, receipt: DecodeReceipt, first: bool, display: Option<D>, queued: Instant, depth: usize },
    Commit(MediaStreamId),
}

impl<D> Command<D> {
    fn bytes(&self) -> usize {
        match self {
            Self::Packet { packet, .. } => packet.encoded_len(),
            Self::Commit(_) => 0,
        }
    }

    fn stream(&self) -> Option<MediaStreamId> {
        match self {
            Self::Packet { receipt: DecodeReceipt::Media(id, _), .. } | Self::Commit(id) => Some(*id),
            _ => None,
        }
    }
}

struct Inbox<D> {
    pending: VecDeque<Command<D>>,
    // Includes the packet already handed to the decoder until its next recv().
    bytes: usize,
    decoding: usize,
    packets: usize,
    receiving: Option<MediaStreamId>,
    closed: bool,
}

pub(crate) struct Queue<D> {
    inbox: Mutex<Inbox<D>>,
    signal: Condvar,
    limit: usize,
}

/// Install before spawning the thread. In particular, dropping a future while
/// probing a decoder must also release a worker that is about to enter recv().
pub(crate) struct AttemptGuard<D>(pub Arc<Queue<D>>);

impl<D> Drop for AttemptGuard<D> {
    fn drop(&mut self) {
        self.0.close();
    }
}

impl<D> Queue<D> {
    pub(crate) fn new(limit: usize) -> Self {
        let inbox = Inbox { pending: VecDeque::new(), bytes: 0, decoding: 0, packets: 0, receiving: None, closed: false };
        Self { inbox: Mutex::new(inbox), signal: Condvar::new(), limit }
    }

    pub(crate) fn receiving(&self, stream: Option<MediaStreamId>) {
        let mut inbox = self.inbox.lock().unwrap();
        if inbox.closed || inbox.receiving == stream {
            return;
        }
        inbox.receiving = stream;
        // The control connection may keep sending legacy frames until commit.
        inbox.pending.retain(|c| c.stream().is_none());
        inbox.bytes = inbox.decoding + inbox.pending.iter().map(Command::bytes).sum::<usize>();
        inbox.packets = inbox.pending.len();
    }

    pub(crate) fn send(&self, mut command: Command<D>) -> Result<()> {
        let mut inbox = self.inbox.lock().unwrap();
        if inbox.closed {
            return Err(DeskError::platform("视频解码已停止"));
        }
        if command.stream().is_some_and(|id| inbox.receiving != Some(id)) {
            return Ok(());
        }
        let size = command.bytes();
        if size > self.limit.saturating_sub(inbox.bytes) {
            return Err(DeskError::platform("视频解码字节队列已满"));
        }
        match &mut command {
            Command::Packet { depth, .. } => {
                if inbox.packets >= window::MAX_DYNAMIC_FRAMES {
                    return Err(DeskError::platform("视频解码队列已满"));
                }
                inbox.packets += 1;
                *depth = inbox.packets;
            }
            // One slot reserved for committing the decoded opening keyframe.
            Command::Commit(_) if inbox.pending.len() > inbox.packets => return Err(DeskError::invalid("重复的媒体流提交")),
            Command::Commit(_) => {}
        }
        inbox.bytes += size;
        inbox.pending.push_back(command);
        self.signal.notify_one();
        Ok(())
    }

    pub(crate) fn recv(&self) -> Option<Command<D>> {
        let mut inbox = self.inbox.lock().unwrap();
        inbox.bytes -= inbox.decoding;
        inbox.decoding = 0;
        let mut inbox = self.signal.wait_while(inbox, |i| !i.closed && i.pending.is_empty()).unwrap();
        let next = inbox.pending.pop_front()?;
        if matches!(next, Command::Packet { .. }) {
            inbox.packets -= 1;
        }
        inbox.decoding = next.bytes();
        Some(next)
    }

    pub(crate) fn while_current<T>(&self, stream: MediaStreamId, apply: impl FnOnce() -> T) -> Option<T> {
        let inbox = self.inbox.lock().unwrap();
        (!inbox.closed && inbox.receiving == Some(stream)).then(apply)
    }

    pub(crate) fn while_open<T>(&self, apply: impl FnOnce() -> T) -> Option<T> {
        let inbox = self.inbox.lock().unwrap();
        (!inbox.closed).then(apply)
    }

    pub(crate) fn close(&self) {
        let mut inbox = self.inbox.lock().unwrap();
        inbox.closed = true;
        inbox.receiving = None;
        inbox.pending.clear();
        inbox.bytes = inbox.decoding;
        inbox.packets = 0;
        self.signal.notify_all();
    }
}

/// Match the delayed output of an MFT with the metadata that came with its input.
/// Missing timestamps on the repeated opening IDR are unambiguous. Never guess
/// for reordered frames, or acknowledge output belonging to a different input.
pub(crate) struct Samples<T>(VecDeque<(i64, T)>);

impl<T> Samples<T> {
    pub(crate) fn new() -> Self {
        Self(VecDeque::new())
    }

    pub(crate) fn push(&mut self, time: i64, value: T) -> Result<()> {
        if self.0.len() >= window::MAX_DYNAMIC_FRAMES {
            return Err(DeskError::platform("解码器没有及时返回视频帧"));
        }
        self.0.push_back((time, value));
        Ok(())
    }

    pub(crate) fn complete(&mut self, time: Option<i64>, opening: bool) -> Option<T> {
        let pos = match time {
            Some(t) => self.0.iter().position(|(tag, _)| *tag == t)?,
            None if opening => 0,
            None => return None,
        };
        let (_, sample) = self.0.remove(pos)?;
        if opening {
            self.0.clear();
        }
        Some(sample)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::{messages::VideoCodec, video::EncodedFrame};
    use std::time::Duration;

    fn id(epoch: u32) -> MediaStreamId {
        MediaStreamId { session_id: Default::default(), transport_epoch: 1, codec_epoch: epoch }
    }

    fn packet(epoch: u32) -> Command<()> {
        let packet = VideoPacket::h264(1, EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![0; 32] });
        let receipt = if epoch == 0 { DecodeReceipt::Legacy(1) } else { DecodeReceipt::Media(id(epoch), 1) };
        Command::Packet { packet, receipt, first: true, display: None, queued: Instant::now(), depth: 0 }
    }

    #[test]
    fn cancellation_during_startup_or_wait_wakes_the_consumer() {
        for early in [true, false] {
            let queue = Arc::new(Queue::<()>::new(1000));
            let mut lease = Some(AttemptGuard(queue.clone()));
            if early {
                lease.take();
            }
            let (tx, rx) = std::sync::mpsc::channel();
            let reader = queue.clone();
            let worker = std::thread::spawn(move || tx.send(reader.recv().is_none()).unwrap());
            drop(lease);
            assert!(rx.recv_timeout(Duration::from_secs(2)).unwrap());
            worker.join().unwrap();
            assert!(queue.send(packet(0)).is_err());
            assert!(queue.while_open(|| panic!("late legacy frame")).is_none());
        }
    }

    #[test]
    fn old_frame_and_commit_cannot_consume_the_replacement_budget() {
        let queue = Queue::new(2 * packet(1).bytes());
        queue.receiving(Some(id(1)));
        queue.send(packet(1)).unwrap();
        let in_flight = queue.recv().unwrap();
        queue.send(packet(1)).unwrap();
        queue.send(Command::Commit(id(1))).unwrap();
        queue.receiving(Some(id(2)));
        queue.send(packet(1)).unwrap();
        queue.send(Command::Commit(id(1))).unwrap();
        queue.send(packet(2)).unwrap();
        assert!(queue.send(packet(2)).is_err());
        assert!(queue.while_current(id(1), || panic!("old ack")).is_none());
        drop(in_flight);
        let next = queue.recv().unwrap();
        assert_eq!(next.stream(), Some(id(2)));
        let Command::Packet { first, display, queued, depth, .. } = next else { panic!("missing replacement") };
        assert!(first && display.is_none() && queued <= Instant::now());
        assert_eq!(depth, 1);
        queue.send(packet(2)).unwrap();
        queue.close();
        assert!(queue.while_current(id(2), || panic!("late ack")).is_none());
        assert!(queue.recv().is_none());
    }

    #[test]
    fn commit_has_a_reserved_slot_and_cannot_flood_the_queue() {
        let queue = Queue::new(usize::MAX);
        queue.receiving(Some(id(1)));
        for _ in 0..window::MAX_DYNAMIC_FRAMES {
            queue.send(packet(1)).unwrap();
        }
        assert!(queue.send(packet(1)).is_err());
        queue.send(Command::Commit(id(1))).unwrap();
        assert!(queue.send(Command::Commit(id(1))).is_err());
    }

    #[test]
    fn delayed_frames_keep_their_original_display_and_ack_once() {
        let mut samples = Samples::new();
        for time in 0..3 {
            samples.push(time, "opening").unwrap();
        }
        assert_eq!(samples.complete(None, true), Some("opening"));
        assert_eq!(samples.complete(Some(2), false), None);
        samples.push(3, "left").unwrap();
        samples.push(4, "right").unwrap();
        assert_eq!(samples.complete(None, false), None);
        assert_eq!(samples.complete(Some(4), false), Some("right"));
        assert_eq!(samples.complete(Some(3), false), Some("left"));
        assert_eq!(samples.complete(Some(3), false), None);
        for time in 0..window::MAX_DYNAMIC_FRAMES {
            samples.push(time as i64, "blocked").unwrap();
        }
        assert!(samples.push(100, "blocked").is_err());
    }
}
