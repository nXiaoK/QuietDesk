//! Schedules original fragments, period-limited repairs and negotiated parity for one video epoch.
mod fec_policy;

use crate::datagram_path::DatagramPath;
use crate::error::{DeskError, Result};
use crate::media::fragment::fec::{self, ParityBlock};
use crate::media::fragment::{BYTE_BUDGET, MAX_RECORD_BYTES, OutgoingFragment, PAYLOAD, RepairCache, SendEvent};
use crate::media::{FeedbackKind, FragmentFeatures, MediaFeedback, MediaFrame, MediaFrameHeader, MediaStreamId};
use crate::messages::StreamSettings;
use crate::video_pacing::ByteCredit;
use fec_policy::FrameLoad;
pub(crate) use fec_policy::LossHistory;
use std::collections::VecDeque;
use std::time::Duration;
use tokio::time::Instant;

const INTERLEAVED_KIND: u8 = 14;

enum Pending {
    Fragment { fragment: OutgoingFragment, repair: bool, interleaved: bool, prefix: u16 },
    Block { header: MediaFrameHeader, block: ParityBlock, row: usize, bytes: usize },
}

impl Pending {
    fn header(&self) -> MediaFrameHeader {
        match self {
            Self::Fragment { fragment, .. } => fragment.header(),
            Self::Block { header, .. } => *header,
        }
    }

    fn bytes(&self) -> usize {
        match self {
            Self::Fragment { fragment, .. } => fragment.wire_len(),
            Self::Block { bytes, .. } => *bytes,
        }
    }
}

pub(crate) struct DatagramFrames {
    pub stream: MediaStreamId,
    cache: RepairCache,
    pending: VecDeque<Pending>,
    pending_bytes: usize,
    pacing: ByteCredit,
    // Frames queued under the previous setting keep their submission deadlines.
    pace_change_after: Option<u64>,
    sequence_origin: Instant,
    last_original_stamp: u64,
    next_send: Instant,
    next_poll: Instant,
    settings: StreamSettings,
    features: FragmentFeatures,
    loss: LossHistory,
}

impl DatagramFrames {
    fn pacing_limits(megabits: i64) -> (f64, f64) {
        let rate = (megabits.max(1) as f64 * 1.25).min(200.0) * 125_000.0;
        let burst = (rate * 0.008).clamp(((MAX_RECORD_BYTES + 1) * 4) as f64, 65_536.0);
        (rate, burst)
    }

    pub fn new(stream: MediaStreamId, settings: StreamSettings, features: FragmentFeatures, now: Instant, loss: LossHistory) -> Self {
        let settings = StreamSettings { megabits: settings.megabits.max(1), frames_per_second: settings.frames_per_second.max(1), ..settings };
        let (rate, burst) = Self::pacing_limits(settings.megabits);
        Self {
            pacing: ByteCredit::new(rate, burst, now),
            pace_change_after: None,
            stream,
            cache: RepairCache::new(stream),
            pending: VecDeque::new(),
            pending_bytes: 0,
            sequence_origin: now,
            last_original_stamp: 0,
            next_send: now,
            next_poll: now,
            settings,
            features,
            loss,
        }
    }

    pub fn into_loss_history(self) -> LossHistory {
        self.loss
    }

    pub fn set_capacity(&mut self, capacity: usize) {
        self.cache.set_capacity(capacity);
    }

    pub fn set_bitrate(&mut self, megabits: i64, now: Instant) {
        self.settings.megabits = megabits;
        self.pace_change_after = self.pending.back().map(|item| item.header().frame_id);
        if self.pace_change_after.is_none() {
            let (rate, burst) = Self::pacing_limits(megabits);
            self.pacing.retarget(rate, burst, now);
            self.next_send = now;
        }
    }

    pub fn insert(&mut self, frame: MediaFrame, now: Instant, rtt: Duration) -> Result<Duration> {
        let header = frame.header;
        let load = FrameLoad { key: header.is_idr, payload_bytes: frame.packet.encoded_len(), queued: self.pending_bytes, rtt };
        let protection = self.loss.protection(self.features, self.settings, load, now);
        let count = load.payload_bytes.div_ceil(PAYLOAD);
        let originals = load.payload_bytes + count * (MAX_RECORD_BYTES + 1 - PAYLOAD);
        let shard_bytes = protection.map_or(0, fec::Protection::wire_len);
        let parity = protection.map_or(0, |mode| fec::parity_shard_count(count, mode) * shard_bytes);
        let bytes = originals + parity;
        if bytes > BYTE_BUDGET - self.pending_bytes {
            return Err(DeskError::invalid("媒体数据报发送队列已满"));
        }
        let rate = Self::pacing_limits(self.settings.megabits).0;
        let serialization = Duration::from_secs_f64(bytes as f64 / rate);
        let wire_time = self.pacing.duration(self.pending_bytes).max(Duration::from_secs_f64(self.pending_bytes as f64 / rate)) + serialization;
        let minimum = if header.is_idr { Duration::from_secs(1) } else { Duration::from_millis(250) };
        let ttl = (wire_time + rtt * 3 + Duration::from_millis(80)).clamp(minimum, Duration::from_secs(5));
        let fragments = self.cache.insert(&frame, now, now + ttl)?;
        let blocks = match protection {
            Some(mode) => fec::plan(&fragments, mode)?,
            None => Vec::new(),
        };
        if blocks.is_empty() {
            for fragment in fragments {
                self.pending.push_back(Pending::Fragment { prefix: fragment.index() + 1, fragment, repair: false, interleaved: false });
            }
        } else {
            let interleaved = self.features.interleaved_fec && blocks.len() > 1;
            let mut start = 0;
            while start < blocks.len() {
                let end = if !interleaved {
                    start + 1
                } else if blocks.len() - start < 8 {
                    blocks.len()
                } else {
                    start + 4
                };
                let group = &blocks[start..end];
                let longest = group[0].data_count();
                let last_long = group.iter().rposition(|block| block.data_count() == longest).unwrap();
                for row in 0..longest + group[0].shard_count() {
                    for (index, block) in group.iter().enumerate() {
                        let count = block.data_count();
                        if row < count {
                            let fragment = fragments[usize::from(block.after_index()) + 1 - count + row].clone();
                            let prefix = if !interleaved {
                                fragment.index() + 1
                            } else if row + 1 == longest && index == last_long {
                                blocks[end - 1].after_index() + 1
                            } else {
                                0
                            };
                            self.pending.push_back(Pending::Fragment { fragment, repair: false, interleaved, prefix });
                        } else if row - count < block.shard_count() {
                            self.pending.push_back(Pending::Block { header, block: block.clone(), row: row - count, bytes: shard_bytes });
                        }
                    }
                }
                start = end;
            }
        }
        self.pending_bytes += bytes;
        Ok(serialization)
    }

    pub fn backlog_duration(&self) -> Duration {
        self.pacing.duration(self.pending_bytes)
    }

    pub fn deadline(&self) -> Instant {
        if self.pending.is_empty() { self.next_poll } else { self.next_send.min(self.next_poll) }
    }

    fn update(&mut self, event: Option<SendEvent>, now: Instant, tail_probe: bool) -> bool {
        match event {
            Some(SendEvent::Expired(_)) => return false,
            Some(SendEvent::Repair(fragments)) => {
                let bytes: usize = fragments.iter().map(OutgoingFragment::wire_len).sum();
                if bytes > BYTE_BUDGET - self.pending_bytes {
                    return false;
                }
                self.loss.note_repair(now, if tail_probe { 0 } else { fragments.len() });
                self.pending_bytes += bytes;
                for fragment in fragments.into_iter().rev() {
                    self.pending.push_front(Pending::Fragment { fragment, repair: true, prefix: 0, interleaved: false });
                }
            }
            None => {}
        }
        true
    }

    pub fn fully_submitted(&self, header: MediaFrameHeader) -> bool {
        self.stream == header.stream && self.cache.fully_submitted(header)
    }

    pub fn needed_no_repair(&self, header: MediaFrameHeader) -> bool {
        self.cache.needed_no_repair(header)
    }

    pub fn feedback(&mut self, feedback: &MediaFeedback, now: Instant, rtt: Duration) -> bool {
        if feedback.header.stream != self.stream {
            return true;
        }
        let event = self.cache.feedback(feedback, now, rtt);
        if matches!(feedback.kind, FeedbackKind::Decoded | FeedbackKind::Reassembled) {
            self.pending.retain(|pending| {
                let keep = self.cache.needs_fragments(pending.header());
                if !keep {
                    self.pending_bytes -= pending.bytes();
                }
                keep
            });
        }
        self.update(event, now, false)
    }

    pub fn pump(&mut self, path: &DatagramPath, now: Instant) -> bool {
        if now >= self.next_poll {
            self.next_poll = now + Duration::from_millis(20);
            let event = self.cache.poll(now, path.rtt());
            if !self.update(event, now, true) {
                return false;
            }
        }
        if now < self.next_send {
            return true;
        }
        self.send_batch(now, |datagram| path.send(datagram));
        true
    }

    fn send_batch(&mut self, now: Instant, mut send: impl FnMut(Vec<u8>) -> bool) {
        self.next_send = now;
        while let Some(pending) = self.pending.front() {
            if self.pace_change_after.is_some_and(|previous| pending.header().frame_id > previous) {
                self.pace_change_after = None;
                let (rate, burst) = Self::pacing_limits(self.settings.megabits);
                self.pacing.retarget(rate, burst, now);
            }
            let size = pending.bytes();
            if let Some(delay) = self.pacing.wait(size, now) {
                self.next_send = now + delay.max(Duration::from_micros(200));
                break;
            }
            let mut stamp = None;
            let datagram = match pending {
                Pending::Fragment { fragment, repair, interleaved, .. } => {
                    let mut datagram = Vec::with_capacity(fragment.wire_len());
                    datagram.push(if *repair && self.features.marked_repairs {
                        5
                    } else if *interleaved {
                        INTERLEAVED_KIND
                    } else {
                        3
                    });
                    datagram.extend_from_slice(&fragment.record());
                    if !repair && self.features.timed_fragments {
                        let micros = now.saturating_duration_since(self.sequence_origin).as_micros() as u64;
                        let value = (self.last_original_stamp + 1).max(micros);
                        let offset = 1 + crate::media::HEADER_BYTES;
                        datagram[offset..offset + 8].copy_from_slice(&value.to_be_bytes());
                        stamp = Some(value);
                    }
                    datagram
                }
                Pending::Block { block, row, .. } => block.encode_row(*row).datagram(),
            };
            if !send(datagram) {
                self.next_send = now + Duration::from_millis(1);
                break;
            }
            if let Some(value) = stamp {
                self.last_original_stamp = value;
            }
            if let Pending::Fragment { fragment, prefix, .. } = pending
                && *prefix > 0
            {
                self.cache.submit_prefix(fragment.header(), *prefix, now);
            }
            self.pending.pop_front();
            self.pending_bytes -= size;
            self.pacing.submitted(size);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::FragmentRange;
    use crate::video::{EncodedFrame, VideoPacket};
    use uuid::Uuid;

    #[test]
    fn pacing_keeps_small_bursts_and_caps_high_rates_at_64_kib() {
        assert_eq!(DatagramFrames::pacing_limits(20).1, 25_000.0);
        assert_eq!(DatagramFrames::pacing_limits(40).1, 50_000.0);
        assert_eq!(DatagramFrames::pacing_limits(60).1, 65_536.0);
        assert_eq!(DatagramFrames::pacing_limits(100).1, 65_536.0);
    }

    #[test]
    fn bitrate_change_paces_new_frames_without_delaying_already_queued_originals() {
        let now = Instant::now();
        let stream = MediaStreamId { session_id: Uuid::new_v4(), transport_epoch: 1, codec_epoch: 1 };
        let mut queue = DatagramFrames::new(stream, StreamSettings::new(1920, 60, 12), FragmentFeatures::default(), now, LossHistory::default());
        let frame = |id, nal, sps, pps| {
            let mut avcc = 8_400_u32.to_be_bytes().to_vec();
            avcc.push(nal);
            avcc.resize(8_404, 1);
            let packet = VideoPacket::h264(id as u32, EncodedFrame { codec: crate::messages::VideoCodec::H264, vps: vec![], avcc, sps, pps });
            MediaFrame::new(stream, id, packet).unwrap()
        };
        let old = frame(1, 0x65, vec![0x67], vec![0x68]);
        let next = frame(2, 0x41, vec![], vec![]);
        let (old_header, next_header) = (old.header, next.header);
        let old_serialization = queue.insert(old, now, Duration::ZERO).unwrap();
        queue.set_bitrate(1, now);
        let next_serialization = queue.insert(next, now, Duration::ZERO).unwrap();
        assert!(next_serialization > old_serialization * 8);
        queue.send_batch(now, |_| true);
        assert!(queue.fully_submitted(old_header));
        assert!(!queue.fully_submitted(next_header));
        while !queue.pending.is_empty() {
            queue.send_batch(queue.next_send, |_| true);
        }
        assert!(queue.fully_submitted(next_header));
    }

    #[test]
    fn a_full_socket_retries_originals_and_only_accepted_fragments_can_be_acknowledged() {
        let stream = MediaStreamId { session_id: Uuid::new_v4(), transport_epoch: 1, codec_epoch: 1 };
        let now = Instant::now();
        let mut avcc = 8_400_u32.to_be_bytes().to_vec();
        avcc.push(0x65);
        avcc.resize(8_404, 1);
        let packet = VideoPacket::h264(1, EncodedFrame { codec: crate::messages::VideoCodec::H264, vps: vec![], avcc, sps: vec![0x67], pps: vec![0x68] });
        let frame = MediaFrame::new(stream, 1, packet).unwrap();
        let header = frame.header;
        for marked in [true, false] {
            let mut queue = DatagramFrames::new(
                stream,
                StreamSettings::new(1920, 30, 1),
                FragmentFeatures { marked_repairs: marked, ..FragmentFeatures::default() },
                now,
                LossHistory::default(),
            );
            queue.insert(frame.clone(), now, Duration::ZERO).unwrap();
            let total = queue.pending.len();
            queue.send_batch(now, |_| false);
            assert_eq!(queue.pending.len(), total);
            assert_eq!(queue.next_send, now + Duration::from_millis(1));
            queue.send_batch(now, |d| d[0] == 3);
            assert_eq!(queue.pending.len(), total - 4);
            assert!(queue.next_send >= now + Duration::from_millis(4));
            let ack = MediaFeedback::new(FeedbackKind::Decoded, header).unwrap();
            assert!(queue.feedback(&ack, now, Duration::ZERO));
            assert_eq!(queue.pending.len(), total - 4);
            assert!(!queue.fully_submitted(header));
            let mixed = MediaFeedback::nack(header, vec![FragmentRange { first: 0, count: 1 }, FragmentRange { first: 3, count: 2 }]).unwrap();
            assert!(queue.feedback(&mixed, now, Duration::ZERO));
            assert_eq!(queue.pending.len(), total - 3);
            assert!(matches!(queue.pending.front(), Some(Pending::Fragment { fragment, .. }) if fragment.index() == 0));
            while !queue.pending.is_empty() {
                queue.send_batch(queue.next_send, |_| true);
            }
            assert!(queue.fully_submitted(header));
            let later = queue.next_send + Duration::from_millis(40);
            let nack = MediaFeedback::nack(header, vec![FragmentRange { first: 2, count: 1 }]).unwrap();
            assert!(queue.feedback(&nack, later, Duration::ZERO));
            let mut repair = Vec::new();
            queue.send_batch(later, |d| {
                repair.push(d);
                true
            });
            assert_eq!(repair.len(), 1);
            assert_eq!(repair[0][0], if marked { 5 } else { 3 });
            assert!(queue.feedback(&ack, later, Duration::ZERO));
            assert!(queue.pending.is_empty());
        }
    }

    #[test]
    fn parity_is_paced_after_its_own_block_and_never_acknowledges_an_original() {
        let stream = MediaStreamId { session_id: Uuid::new_v4(), transport_epoch: 1, codec_epoch: 1 };
        let settings = StreamSettings::new(1920, 60, 8);
        let features = FragmentFeatures { marked_repairs: true, xor: true, block_limit: 4096, ..Default::default() };
        let now = Instant::now();
        let mut queue = DatagramFrames::new(stream, settings, features, now, LossHistory::default());
        let size: usize = 14 * PAYLOAD - 200;
        let mut avcc = (size as u32).to_be_bytes().to_vec();
        avcc.push(0x65);
        avcc.resize(4 + size, 1);
        let f = MediaFrame::new(
            stream,
            1,
            VideoPacket::h264(1, EncodedFrame { codec: crate::messages::VideoCodec::H264, vps: vec![], avcc, sps: vec![0x67], pps: vec![0x68] }),
        )
        .unwrap();
        let header = f.header;
        let original_bytes = f.packet.encoded_len() + 14 * (MAX_RECORD_BYTES + 1 - PAYLOAD);
        let mut timed = DatagramFrames::new(
            stream,
            StreamSettings::new(1920, 30, 100),
            FragmentFeatures { timed_fragments: true, interleaved_fec: true, ..features },
            now,
            LossHistory::default(),
        );
        timed.insert(f.clone(), now, Duration::ZERO).unwrap();
        timed.send_batch(now, |_| false);
        assert_eq!(timed.last_original_stamp, 0);
        let mut indices = Vec::new();
        timed.send_batch(now + Duration::from_millis(2), |d| {
            assert_eq!(d[0], 14);
            assert_eq!(u64::from_be_bytes(d[38..46].try_into().unwrap()), 2000 + indices.len() as u64);
            indices.push(u16::from_be_bytes([d[50], d[51]]));
            indices.len() < 14
        });
        assert_eq!(indices, [0, 7, 1, 8, 2, 9, 3, 10, 4, 11, 5, 12, 6, 13]);
        let nack = MediaFeedback::nack(header, vec![FragmentRange { first: 0, count: 1 }]).unwrap();
        assert!(timed.feedback(&nack, now, Duration::ZERO));
        assert!(timed.needed_no_repair(header));
        let mut kinds = Vec::new();
        timed.send_batch(now + Duration::from_millis(3), |d| {
            kinds.push(d[0]);
            true
        });
        assert_eq!(kinds, [14, 10, 10]);
        assert!(timed.fully_submitted(header));
        assert_eq!(timed.last_original_stamp, 3000);
        assert_eq!(timed.pending_bytes, 0);
        queue.insert(f, now, Duration::ZERO).unwrap();
        let shard_bytes = fec::Protection::Block { parity_per_block: 1 }.wire_len();
        assert_eq!(queue.pending_bytes, original_bytes + 2 * shard_bytes);
        let mut wire = Vec::new();
        queue.send_batch(now, |d| {
            if d[0] != 10 {
                wire.push(d);
                true
            } else {
                false
            }
        });
        assert_eq!(wire.len(), 7);
        assert!(!queue.fully_submitted(header));
        let remaining = queue.pending_bytes;
        queue.send_batch(queue.next_send, |d| {
            assert_eq!(d[0], 10);
            false
        });
        assert_eq!(queue.pending_bytes, remaining);
        let mut reject_last = false;
        while !queue.fully_submitted(header) {
            queue.send_batch(queue.next_send, |d| {
                if reject_last && d[0] == 10 {
                    return false;
                }
                reject_last |= d[0] == 10;
                wire.push(d);
                true
            });
        }
        assert!(queue.fully_submitted(header));
        assert_eq!(wire.iter().map(|r| r[0]).collect::<Vec<_>>(), [vec![3; 7], vec![10], vec![3; 7]].concat());
        assert_eq!(wire[7].len(), shard_bytes);
        assert_eq!(queue.pending_bytes, shard_bytes);
        let received = MediaFeedback::new(FeedbackKind::Reassembled, header).unwrap();
        assert!(queue.feedback(&received, now, Duration::ZERO));
        assert_eq!(queue.pending_bytes, 0);
        assert!(queue.pending.is_empty());
    }
}
