use super::*;
use crate::media::FeedbackKind;
use std::collections::BTreeMap;
use tokio::time::Instant;

#[derive(Debug)]
pub enum ReceiveEvent {
    Feedback(MediaFeedback),
    Frame(MediaFrame),
}

#[derive(Clone, Copy, Default)]
struct FragmentTiming {
    exposed_at: Option<Instant>,
    repaired: bool,
}

#[derive(Default)]
struct Interleaved {
    start: usize,
    next: Option<(usize, usize)>,
}

#[derive(Clone, Copy)]
struct Stamp {
    sent: u64,
    arrived: Instant,
}

struct Assembly {
    header: MediaFrameHeader,
    data: Vec<u8>,
    received: Vec<bool>,
    timing: Vec<FragmentTiming>,
    exposed: usize,
    group: Option<Interleaved>,
    originals: Option<(Stamp, Stamp)>,
    count: usize,
    first: Instant,
    progress: Instant,
    data_progress: Instant,
    last_nack: Option<Instant>,
    complete: Option<Instant>,
    fec: Option<Box<fec::Stored>>,
}

impl Assembly {
    fn new(header: MediaFrameHeader, bytes: usize, count: usize, now: Instant) -> Self {
        Self {
            header,
            data: vec![0; bytes],
            received: vec![false; count],
            timing: vec![FragmentTiming::default(); count],
            exposed: 0,
            group: None,
            originals: None,
            count: 0,
            first: now,
            progress: now,
            data_progress: now,
            last_nack: None,
            complete: None,
            fec: None,
        }
    }

    fn expose(&mut self, end: usize, now: Instant) {
        if end > self.exposed {
            for fragment in &mut self.timing[self.exposed..end] {
                fragment.exposed_at = Some(now);
            }
            self.exposed = end;
        }
    }

    fn expose_block(&mut self, start: usize, end: usize, now: Instant) {
        for part in &mut self.timing[start..end] {
            part.exposed_at.get_or_insert(now);
        }
        self.exposed = self.exposed.max(end);
    }

    /// A large index in a stripe does not mean lower columns are missing.
    /// Wait until that block's parity arrives, the next group starts, or
    /// progress actually stalls. Existing deadlines must not be restarted.
    fn interleaved_original(&mut self, index: usize, now: Instant) {
        let count = self.received.len();
        let mut group = self.group.take().unwrap_or_else(|| Interleaved { start: 0, next: fec::next_group(0, count) });
        while let Some((block, end)) = group.next.filter(|&(_, end)| index >= end) {
            self.expose_block(group.start, end, now);
            group = Interleaved { start: end, next: fec::next_group(block, count) };
        }
        self.group = Some(group);
    }

    fn record_original(&mut self, sent: u64, now: Instant) {
        if sent == 0 {
            return;
        }
        let stamp = Stamp { sent, arrived: now };
        let (_, last) = self.originals.get_or_insert((stamp, stamp));
        if sent > last.sent {
            *last = stamp;
        }
    }

    fn add(&mut self, index: usize, payload: &[u8], now: Instant) -> Result<bool> {
        let start = index * PAYLOAD;
        let slice = &mut self.data[start..start + payload.len()];
        if self.received[index] {
            if slice != payload {
                return Err(DeskError::invalid("重复媒体分片内容冲突"));
            }
            return Ok(false);
        }
        slice.copy_from_slice(payload);
        self.received[index] = true;
        self.count += 1;
        if self.group.is_none() {
            self.expose(index + 1, now);
        }
        self.progress = now;
        self.data_progress = now;
        if self.count == self.received.len() {
            self.complete = Some(now);
        }
        Ok(true)
    }

    fn repair(&mut self, touched: usize, now: Instant) -> Result<()> {
        let Some(fec) = self.fec.as_ref().filter(|_| self.complete.is_none()) else { return Ok(()) };
        for (i, shard) in fec.recover(touched, &self.data, &self.received)? {
            let length = PAYLOAD.min(self.data.len() - i * PAYLOAD);
            if shard[length..].iter().any(|&b| b != 0) {
                return Err(DeskError::invalid("媒体纠错恢复尾部非零"));
            }
            if self.add(i, &shard[..length], now)? {
                self.timing[i].repaired = true;
            }
        }
        Ok(())
    }

    fn missing(&mut self, now: Instant) -> Option<MediaFeedback> {
        if self.complete.is_some() || self.last_nack.is_some_and(|last| now - last < NACK_INTERVAL) {
            return None;
        }
        let stalled = now - self.progress >= NACK_INTERVAL;
        let end = if stalled { self.received.len() } else { self.exposed };
        let due = |i: usize| !self.received[i] && (stalled || self.timing[i].exposed_at.is_some_and(|since| now - since >= REORDER_DELAY));
        let mut ranges = Vec::new();
        let mut i = 0;
        while i < end && ranges.len() < 64 {
            if !due(i) {
                i += 1;
                continue;
            }
            let first = i;
            while i < end && due(i) {
                i += 1;
            }
            ranges.push(FragmentRange { first: first as u16, count: (i - first) as u16 });
        }
        if ranges.is_empty() {
            return None;
        }
        for range in &ranges {
            let first = usize::from(range.first);
            for part in &mut self.timing[first..first + usize::from(range.count)] {
                part.repaired = true;
            }
        }
        self.last_nack = Some(now);
        Some(MediaFeedback::nack(self.header, ranges).expect("disjoint ranges inside one bounded frame"))
    }
}

enum Slot {
    Gap { since: Instant, last_nack: Option<Instant> },
    Parts(Box<Assembly>),
}

pub struct Receiver {
    capacity: usize,
    stream: MediaStreamId,
    /// Oldest frame still charged to the receive window.
    first_unconfirmed: u64,
    /// First access unit not yet delivered to the decoder in reference order.
    next_delivery: u64,
    committed: bool,
    gap_started: Option<Instant>,
    slots: BTreeMap<u64, Slot>,
    buffered: usize,
    last_decoded: Option<(MediaFrameHeader, Instant)>,
    failed: bool,
    p_ttl: Duration,
    delivered: (u64, u64),
}

impl Receiver {
    pub fn new(stream: MediaStreamId) -> Self {
        Self::with_capacity(stream, STATIC_FRAMES)
    }

    pub(crate) fn with_capacity(stream: MediaStreamId, capacity: usize) -> Self {
        Self {
            capacity,
            stream,
            first_unconfirmed: 1,
            next_delivery: 1,
            committed: false,
            gap_started: None,
            slots: BTreeMap::new(),
            buffered: 0,
            last_decoded: None,
            failed: false,
            p_ttl: Duration::from_millis(250),
            delivered: (0, 0),
        }
    }

    /// Count unique data fragments of delivered access units only. A
    /// recovered fragment that was also NACKed is counted exactly once.
    pub(crate) fn take_delivery(&mut self) -> (u64, u64) {
        std::mem::take(&mut self.delivered)
    }

    pub fn set_round_trip(&mut self, rtt: Duration) {
        self.p_ttl = (rtt.min(DECODE_TIMEOUT) * 3 + Duration::from_millis(80)).clamp(Duration::from_millis(250), DECODE_TIMEOUT);
    }

    /// Match the Apple viewer's interruption window. Only new data (including
    /// recovered shards) advances progress. Duplicates and pongs do not.
    pub(crate) fn recovery_stalled(&self, started: Instant, now: Instant, rtt: Duration) -> bool {
        if self.next_delivery != 1 || self.committed || self.failed {
            return false;
        }
        let ms = Duration::from_millis;
        let rtt = rtt.clamp(ms(20), ms(500));
        let elapsed = now.saturating_duration_since(started);
        let a = match self.slots.get(&1) {
            Some(Slot::Parts(a)) if a.count > 0 => a,
            _ => return elapsed >= ms(450).max(rtt * 4 + ms(150)),
        };
        if a.complete.is_some() {
            return false;
        }
        let close = a.count * 10 >= a.received.len() * 9;
        let idle = ms(200).max(rtt * 2 + ms(50)) + if close { rtt } else { Duration::ZERO };
        let limit = ms(1100).max(rtt * 5 + ms(300)) + if close { ms(200).max(rtt * 2) } else { Duration::ZERO };
        elapsed >= limit || (elapsed >= ms(400).max(rtt * 3) && now.saturating_duration_since(a.data_progress) >= idle)
    }

    fn fail(&mut self, header: MediaFrameHeader) -> Vec<ReceiveEvent> {
        self.failed = true;
        self.slots.clear();
        self.buffered = 0;
        vec![ReceiveEvent::Feedback(MediaFeedback::new(FeedbackKind::Expired, header).expect("no missing ranges"))]
    }

    fn gap_header(&self, id: u64) -> MediaFrameHeader {
        MediaFrameHeader { stream: self.stream, frame_id: id, is_idr: id == 1 }
    }

    fn expired(&self, now: Instant) -> Option<MediaFrameHeader> {
        self.slots.iter().find_map(|(id, slot)| match slot {
            Slot::Gap { .. } if *id == self.next_delivery => {
                let h = self.gap_header(*id);
                self.gap_started.filter(|since| now - *since >= if h.is_idr { DECODE_TIMEOUT } else { self.p_ttl }).map(|_| h)
            }
            Slot::Gap { .. } => None,
            Slot::Parts(a) => {
                let expired = if let Some(complete) = a.complete {
                    now - complete >= DECODE_TIMEOUT
                } else {
                    let ttl = if a.header.is_idr { DECODE_TIMEOUT } else { self.p_ttl };
                    let active = !a.header.is_idr && a.count > 4 && now - a.progress < NACK_INTERVAL * 2;
                    now - a.first >= ttl + if active { ttl.min(a.progress - a.first) } else { Duration::ZERO }
                };
                expired.then_some(a.header)
            }
        })
    }

    fn deliver(&mut self, now: Instant) -> Vec<ReceiveEvent> {
        let mut events = Vec::new();
        while self.next_delivery == 1 || self.committed {
            let Some(Slot::Parts(assembly)) = self.slots.get(&self.next_delivery) else { break };
            if assembly.complete.is_none() {
                break;
            }
            let header = assembly.header;
            if self.next_delivery == 1 && !header.is_idr {
                return self.fail(header);
            }
            let Ok(frame) = MediaFrame::from_packet_bytes(header, &assembly.data) else { return self.fail(header) };
            self.delivered.0 = self.delivered.0.saturating_add(assembly.count as u64);
            self.delivered.1 = self.delivered.1.saturating_add(assembly.timing.iter().filter(|timing| timing.repaired).count() as u64);
            self.next_delivery += 1;
            events.push(ReceiveEvent::Frame(frame));
        }
        if matches!(self.slots.get(&self.next_delivery), Some(Slot::Gap { .. })) {
            self.gap_started.get_or_insert(now);
        } else {
            self.gap_started = None;
        }
        events
    }

    /// The application published the decoded opening IDR. Dependent inputs may now be submitted.
    pub fn committed(&mut self, stream: MediaStreamId, now: Instant) -> Vec<ReceiveEvent> {
        if stream != self.stream || self.failed || self.committed || self.first_unconfirmed == 1 {
            return Vec::new();
        }
        if let Some(header) = self.expired(now) {
            return self.fail(header);
        }
        self.committed = true;
        self.deliver(now)
    }

    /// Early feedback for old, expired or inconsistent records. A fresh frame reserves
    /// its full advertised size before storing either original data or a parity shard.
    fn prepare(&mut self, header: MediaFrameHeader, bytes: usize, count: usize, now: Instant) -> Option<Vec<ReceiveEvent>> {
        if self.failed || header.stream != self.stream {
            return Some(Vec::new());
        }
        if let Some(h) = self.expired(now) {
            return Some(self.fail(h));
        }
        let id = header.frame_id;
        if id < self.first_unconfirmed {
            return Some(
                self.last_decoded.map(|(h, _)| ReceiveEvent::Feedback(MediaFeedback::new(FeedbackKind::Decoded, h).expect("no ranges"))).into_iter().collect(),
            );
        }
        if id == u64::MAX || id - self.first_unconfirmed >= self.capacity as u64 {
            return Some(self.fail(header));
        }
        if let Some(Slot::Parts(a)) = self.slots.get(&id) {
            if a.header != header || a.data.len() != bytes {
                return Some(self.fail(header));
            }
        } else {
            if bytes > BYTE_BUDGET - self.buffered {
                return Some(self.fail(header));
            }
            for missing in self.first_unconfirmed..id {
                self.slots.entry(missing).or_insert(Slot::Gap { since: now, last_nack: None });
            }
            let mut assembly = Assembly::new(header, bytes, count, now);
            if matches!(self.slots.get(&id), Some(Slot::Gap { last_nack: Some(_), .. })) {
                assembly.timing[0].repaired = true;
            }
            self.slots.insert(id, Slot::Parts(Box::new(assembly)));
            self.buffered += bytes;
            if id == self.next_delivery {
                self.gap_started = None;
            } else if matches!(self.slots.get(&self.next_delivery), Some(Slot::Gap { .. })) {
                self.gap_started.get_or_insert(now);
            }
        }
        None
    }

    fn progress(&mut self, header: MediaFrameHeader, index: usize, now: Instant) -> Result<Vec<ReceiveEvent>> {
        let Some(Slot::Parts(a)) = self.slots.get_mut(&header.frame_id) else { unreachable!() };
        if a.repair(index, now).is_err() {
            return Ok(self.fail(header));
        }
        if a.complete.is_none() {
            return Ok(Vec::new());
        }
        let mut events = self.deliver(now);
        if !self.failed {
            events.insert(0, ReceiveEvent::Feedback(MediaFeedback::new(FeedbackKind::Reassembled, header)?));
        }
        Ok(events)
    }

    pub fn push(&mut self, record: &[u8], now: Instant) -> Result<Vec<ReceiveEvent>> {
        self.push_record(3, record, now, false)
    }

    /// Relative elapsed times cancel the two devices' clock offset. Exclude
    /// repairs, duplicate copies, stale streams and untrusted long intervals.
    pub(crate) fn queue_delay(&self, header: MediaFrameHeader) -> Option<Duration> {
        let Slot::Parts(a) = self.slots.get(&header.frame_id)? else { return None };
        if a.header != header || a.complete.is_none() {
            return None;
        }
        let (first, last) = a.originals?;
        let sent = last.sent.checked_sub(first.sent)?;
        let elapsed = last.arrived.checked_duration_since(first.arrived)?;
        if !(1..=5_000_000).contains(&sent) || elapsed > DECODE_TIMEOUT {
            return None;
        }
        Some(elapsed.saturating_sub(Duration::from_micros(sent)))
    }

    pub(crate) fn push_record(&mut self, kind: u8, record: &[u8], now: Instant, timed: bool) -> Result<Vec<ReceiveEvent>> {
        let f = Incoming::read(record)?;
        if kind == INTERLEAVED_KIND && !(2..=fec::MAX_PROTECTED_FRAGMENTS).contains(&f.count) {
            return Err(DeskError::invalid("交织分片数量无效"));
        }
        if let Some(events) = self.prepare(f.header, f.bytes, f.count, now) {
            return Ok(events);
        }
        let Some(Slot::Parts(a)) = self.slots.get_mut(&f.header.frame_id) else { unreachable!() };
        if kind == INTERLEAVED_KIND && !a.received[f.index] {
            a.interleaved_original(f.index, now);
        }
        match a.add(f.index, f.payload, now) {
            Err(_) => Ok(self.fail(f.header)),
            Ok(false) => Ok(Vec::new()),
            Ok(true) => {
                if kind == 5 {
                    a.timing[f.index].repaired = true;
                } else if timed {
                    a.record_original(f.sequence, now);
                }
                self.progress(f.header, f.index, now)
            }
        }
    }

    /// Called only for a negotiated outer kind (8 XOR or 10 block FEC).
    pub fn parity(&mut self, kind: u8, bytes: &[u8], now: Instant) -> Result<Vec<ReceiveEvent>> {
        let record = fec::Record::read(kind, bytes)?;
        let header = record.header;
        if let Some(events) = self.prepare(header, record.bytes, record.count, now) {
            return Ok(events);
        }
        let Some(Slot::Parts(a)) = self.slots.get_mut(&header.frame_id) else { unreachable!() };
        let budget = BYTE_BUDGET - self.buffered;
        match a.fec.get_or_insert_with(Box::default).add(&record, budget) {
            Err(_) => return Ok(self.fail(header)),
            Ok(false) => return Ok(Vec::new()),
            Ok(true) => self.buffered += PAYLOAD,
        }
        if a.complete.is_some() {
            return Ok(Vec::new());
        }
        let end = record.exposed_end();
        if a.group.is_some() {
            a.expose_block(record.exposed_start(), end, now);
        } else {
            a.expose(end, now);
        }
        a.progress = now;
        self.progress(header, end - 1, now)
    }

    /// ViewerMedia confirmed a contiguous prefix from actual decoder callbacks and sent its ACK.
    pub fn decoded(&mut self, header: MediaFrameHeader, now: Instant) -> Vec<ReceiveEvent> {
        if self.failed || header.stream != self.stream || !(self.first_unconfirmed..self.next_delivery).contains(&header.frame_id) {
            return Vec::new();
        }
        if let Some(h) = self.expired(now) {
            return self.fail(h);
        }
        if !matches!(self.slots.get(&header.frame_id), Some(Slot::Parts(a)) if a.header == header) {
            return Vec::new();
        }
        for id in self.first_unconfirmed..=header.frame_id {
            let Some(Slot::Parts(assembly)) = self.slots.remove(&id) else { unreachable!("submitted access units form a contiguous prefix") };
            self.buffered -= assembly.data.len() + assembly.fec.as_deref().map_or(0, |fec| fec.bytes);
        }
        self.first_unconfirmed = header.frame_id + 1;
        self.last_decoded = Some((header, now));
        Vec::new()
    }

    pub fn poll(&mut self, now: Instant) -> Vec<ReceiveEvent> {
        if self.failed {
            return Vec::new();
        }
        if let Some(header) = self.expired(now) {
            return self.fail(header);
        }
        let mut events = Vec::new();
        for (&id, slot) in &mut self.slots {
            let feedback = match slot {
                Slot::Parts(a) => a.missing(now),
                Slot::Gap { since, last_nack } if now - *since >= REORDER_DELAY && last_nack.is_none_or(|last| now - last >= NACK_INTERVAL) => {
                    *last_nack = Some(now);
                    let header = MediaFrameHeader { stream: self.stream, frame_id: id, is_idr: id == 1 };
                    Some(MediaFeedback::nack(header, vec![FragmentRange { first: 0, count: 1 }]).expect("one missing fragment"))
                }
                Slot::Gap { .. } => None,
            };
            if let Some(f) = feedback {
                events.push(ReceiveEvent::Feedback(f));
            }
        }
        if let Some((h, last)) = self.last_decoded.as_mut()
            && now - *last >= Duration::from_millis(20)
        {
            *last = now;
            events.push(ReceiveEvent::Feedback(MediaFeedback::new(FeedbackKind::Decoded, *h).expect("no ranges")));
        }
        events
    }
}
