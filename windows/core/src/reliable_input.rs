//! Optional reliableInputV1. The desktop TLS connection and the negotiated
//! DTLS media association share one counter for the life of this attempt.
//! No frame, modifier, key or position is logged by the retransmission layer.
use crate::datagram_transport::MAX_DATAGRAM;
use crate::error::{DeskError, Result};
use crate::messages::{InputKind, RemoteInput};
use std::collections::{BTreeMap, VecDeque};
use std::time::Duration;
use tokio::time::Instant;

pub(crate) const INPUT: u8 = 12;
pub(crate) const ACK: u8 = 13;
const BODY: usize = MAX_DATAGRAM - 1;
const MAX_PENDING: usize = 128;
const RECEIVE_WINDOW: u64 = 256;
const INITIAL_COOLDOWN: Duration = Duration::from_secs(5);

/// Transport metadata is separate from platform commands, so local bridges
/// cannot supply stale session IDs and the hot UI event stays compact.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct WireInput {
    #[serde(flatten)]
    pub input: RemoteInput,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reliable_sequence: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input_stream_v1: Option<crate::media::MediaStreamId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub application_epoch: Option<uuid::Uuid>,
}

impl WireInput {
    pub fn validate(&self) -> Result<()> {
        if self.reliable_sequence == Some(0)
            || (self.reliable_sequence.is_some() && matches!(self.input.kind, InputKind::Move | InputKind::Drag | InputKind::SwitchInputSource))
            || self.input_stream_v1.is_some_and(|stream| stream.transport_epoch == 0 || stream.codec_epoch == 0 || stream.session_id.is_nil())
        {
            return Err(DeskError::invalid("远端输入次序或画面标识无效"));
        }
        self.input.validate()
    }
}

pub(crate) fn parse(mut bytes: &[u8]) -> Result<Vec<WireInput>> {
    let malformed = || DeskError::invalid("可靠输入数据报无效");
    if bytes.is_empty() || bytes.len() > BODY {
        return Err(malformed());
    }
    let mut events = Vec::new();
    while !bytes.is_empty() {
        let (length, rest) = bytes.split_first_chunk::<2>().ok_or_else(malformed)?;
        let (payload, rest) = rest.split_at_checked(u16::from_be_bytes(*length) as usize).ok_or_else(malformed)?;
        let input: WireInput = serde_json::from_slice(payload).map_err(|_| malformed())?;
        input.validate()?;
        if input.reliable_sequence.is_none() {
            return Err(malformed());
        }
        events.push(input);
        bytes = rest;
    }
    Ok(events)
}

#[derive(Default)]
pub(crate) struct Receiver {
    through: u64,
    waiting: BTreeMap<u64, WireInput>,
}

impl Receiver {
    pub fn acknowledgement(&self) -> [u8; 8] {
        self.through.to_be_bytes()
    }

    pub fn accept(&mut self, input: WireInput) -> Vec<WireInput> {
        let Some(sequence) = input.reliable_sequence else { return Vec::new() };
        if sequence <= self.through || sequence - self.through > RECEIVE_WINDOW {
            return Vec::new();
        }
        self.waiting.entry(sequence).or_insert(input);
        let mut ready = Vec::new();
        while let Some(next) = self.through.checked_add(1).and_then(|seq| self.waiting.remove(&seq)) {
            self.through += 1;
            ready.push(next);
        }
        ready
    }

    /// Events which were waiting for a missing predecessor must not be
    /// applied to another display or after control has been re-granted.
    pub fn discard_waiting(&mut self) {
        if let Some((&last, _)) = self.waiting.last_key_value() {
            self.through = last;
        }
        self.waiting.clear();
    }
}

#[derive(Debug, PartialEq)]
pub(crate) enum Output {
    Datagram(Vec<u8>),
    Control(Vec<u8>),
}

struct Entry {
    sequence: u64,
    bytes: Vec<u8>,
    first: Instant,
    sent: Instant,
    repeated: bool,
}

pub(crate) struct Sender {
    last: u64,
    pending: VecDeque<Entry>,
    samples: VecDeque<bool>,
    cooldown: Duration,
    until: Option<Instant>,
    healthy_since: Option<Instant>,
}

impl Default for Sender {
    fn default() -> Self {
        Self { last: 0, pending: VecDeque::new(), samples: VecDeque::new(), cooldown: INITIAL_COOLDOWN, until: None, healthy_since: None }
    }
}

fn append(packet: &mut Vec<u8>, bytes: &[u8]) {
    packet.extend_from_slice(&(bytes.len() as u16).to_be_bytes());
    packet.extend_from_slice(bytes);
}

fn timers(rtt: Duration) -> (Duration, Duration) {
    let rtt = rtt.min(Duration::from_secs(1));
    let timeout = (rtt + rtt / 2 + Duration::from_millis(10)).clamp(Duration::from_millis(20), Duration::from_millis(200));
    (timeout, (rtt * 6).max(Duration::from_millis(300)))
}

impl Sender {
    pub fn sequence(&self) -> Result<u64> {
        self.last.checked_add(1).ok_or_else(|| DeskError::invalid("输入序号已用尽，请重新连接"))
    }

    pub fn send(&mut self, payload: Vec<u8>, datagrams: bool, now: Instant) -> Result<Vec<Output>> {
        self.last = self.sequence()?;
        if !datagrams || self.until.is_some_and(|until| now < until) || payload.len() + 2 > BODY {
            self.healthy_since = None;
            let mut outputs = self.handoff();
            outputs.push(Output::Control(payload));
            return Ok(outputs);
        }
        self.healthy_since.get_or_insert(now);
        let protect = self.samples.iter().rev().take(16).any(|&lost| lost) || self.pending.iter().any(|entry| entry.repeated);
        let mut packet = Vec::new();
        if protect
            && let Some(previous) = self.pending.back()
            && previous.bytes.len() + payload.len() + 4 <= BODY
        {
            append(&mut packet, &previous.bytes);
        }
        append(&mut packet, &payload);
        self.pending.push_back(Entry { sequence: self.last, bytes: payload, first: now, sent: now, repeated: false });
        if self.pending.len() > MAX_PENDING {
            return Ok(self.fallback(now));
        }
        Ok(vec![Output::Datagram(packet)])
    }

    pub fn handoff(&mut self) -> Vec<Output> {
        self.pending.drain(..).map(|entry| Output::Control(entry.bytes)).collect()
    }

    fn fallback(&mut self, now: Instant) -> Vec<Output> {
        self.until = Some(now + self.cooldown);
        self.cooldown = (self.cooldown * 2).min(Duration::from_secs(60));
        self.samples.clear();
        self.healthy_since = None;
        self.handoff()
    }

    pub fn acknowledge(&mut self, bytes: &[u8], now: Instant) -> Result<Vec<Output>> {
        let sequence = u64::from_be_bytes(bytes.try_into().map_err(|_| DeskError::invalid("可靠输入确认无效"))?);
        if sequence > self.last || self.pending.front().is_none_or(|entry| entry.sequence > sequence) {
            return Ok(Vec::new());
        }
        while self.pending.front().is_some_and(|entry| entry.sequence <= sequence) {
            self.samples.push_back(self.pending.pop_front().unwrap().repeated);
            if self.samples.len() > 30 {
                self.samples.pop_front();
            }
        }
        if self.samples.len() >= 10 && self.samples.iter().filter(|&&lost| lost).count() * 10 >= self.samples.len() * 3 {
            return Ok(self.fallback(now));
        }
        if self.healthy_since.is_some_and(|since| now.saturating_duration_since(since) >= Duration::from_secs(30)) {
            self.cooldown = INITIAL_COOLDOWN;
        }
        Ok(Vec::new())
    }

    /// No idle polling. A retry wakes only for an outstanding input.
    pub fn deadline(&self, rtt: Duration) -> Option<Instant> {
        let first = self.pending.front()?;
        let (timeout, fallback) = timers(rtt);
        let earliest = self.pending.iter().map(|entry| entry.sent).min()?;
        Some((earliest + timeout).min(first.first + fallback))
    }

    pub fn retry(&mut self, now: Instant, rtt: Duration, available: bool) -> Vec<Output> {
        if !available {
            return self.handoff();
        }
        let Some(first) = self.pending.front() else { return Vec::new() };
        let (timeout, fallback) = timers(rtt);
        if now.saturating_duration_since(first.first) >= fallback {
            return self.fallback(now);
        }
        let mut due: Vec<_> = self.pending.iter_mut().filter(|entry| now.saturating_duration_since(entry.sent) >= timeout).collect();
        due.sort_unstable_by_key(|entry| (entry.sent, entry.sequence));
        let mut packet = Vec::new();
        let mut result = Vec::new();
        for entry in due {
            if packet.len() + entry.bytes.len() + 2 > BODY {
                result.push(Output::Datagram(std::mem::take(&mut packet)));
                if result.len() == 3 {
                    return result;
                }
            }
            append(&mut packet, &entry.bytes);
            entry.sent = now;
            entry.repeated = true;
        }
        if !packet.is_empty() {
            result.push(Output::Datagram(packet));
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn event(sequence: u64) -> WireInput {
        WireInput { input: RemoteInput::new(InputKind::KeyDown), reliable_sequence: Some(sequence), input_stream_v1: None, application_epoch: None }
    }

    #[test]
    fn legacy_json_is_unchanged_and_stream_bound_handoff_preserves_the_exact_identity() {
        let input = RemoteInput::new(InputKind::Down);
        let legacy = WireInput { input: input.clone(), reliable_sequence: None, input_stream_v1: None, application_epoch: None };
        assert_eq!(serde_json::to_vec(&legacy).unwrap(), serde_json::to_vec(&input).unwrap());
        let mut extended = legacy.clone();
        let stream = crate::media::MediaStreamId { session_id: uuid::Uuid::new_v4(), transport_epoch: 7, codec_epoch: 9 };
        extended.input_stream_v1 = Some(stream);
        extended.reliable_sequence = Some(1);
        let encoded = serde_json::to_value(&extended).unwrap();
        assert_eq!(encoded["reliableSequence"], 1);
        assert_eq!(encoded["inputStreamV1"]["sessionID"], stream.session_id.to_string());
        assert_eq!(encoded["inputStreamV1"]["codecEpoch"], 9);
        let mut sender = Sender::default();
        sender.send(serde_json::to_vec(&extended).unwrap(), true, Instant::now()).unwrap();
        let Output::Control(bytes) = sender.handoff().pop().unwrap() else { panic!("missing handoff") };
        assert_eq!(serde_json::from_slice::<WireInput>(&bytes).unwrap(), extended);
        assert_eq!(serde_json::from_slice::<RemoteInput>(&bytes).unwrap(), input);
        extended.input_stream_v1.as_mut().unwrap().codec_epoch = 0;
        assert!(extended.validate().is_err());
        let mut invalid = legacy;
        invalid.reliable_sequence = Some(0);
        assert!(invalid.validate().is_err());
    }

    #[test]
    fn reorders_and_deduplicates_both_paths_and_fences_releases() {
        let mut receiver = Receiver::default();
        assert!(receiver.accept(event(257)).is_empty());
        assert!(receiver.accept(event(2)).is_empty());
        assert_eq!(receiver.accept(event(1)), [event(1), event(2)]);
        assert_eq!(receiver.acknowledgement(), 2u64.to_be_bytes());
        assert!(receiver.accept(event(2)).is_empty());
        assert!(receiver.accept(event(4)).is_empty());
        receiver.discard_waiting();
        assert!(receiver.accept(event(3)).is_empty());
        assert_eq!(receiver.accept(event(5)), [event(5)]);
    }

    #[test]
    fn swift_length_prefix_and_ack_are_network_order_and_malformed_batches_are_atomic() {
        let mut bytes = Vec::new();
        append(&mut bytes, &serde_json::to_vec(&event(7)).unwrap());
        let length = bytes.len();
        assert_eq!(u16::from_be_bytes([bytes[0], bytes[1]]) as usize, length - 2);
        assert_eq!(parse(&bytes).unwrap(), [event(7)]);
        for end in 0..length {
            assert!(parse(&bytes[..end]).is_err());
        }
        let mut bad = event(8);
        bad.input.kind = InputKind::SwitchInputSource;
        append(&mut bytes, &serde_json::to_vec(&bad).unwrap());
        assert!(parse(&bytes).is_err());
        assert!(parse(&vec![0; BODY + 1]).is_err());
        assert!(Sender::default().acknowledge(&[0; 7], Instant::now()).is_err());
    }

    #[test]
    fn failed_path_hands_off_in_order_and_recovers_without_reusing_ids() {
        let mut sender = Sender::default();
        let start = Instant::now();
        let rtt = Duration::from_millis(30);
        let at = |ms| start + Duration::from_millis(ms);
        for seq in 1..=3 {
            assert_eq!(sender.sequence().unwrap(), seq);
            let encoded = serde_json::to_vec(&event(seq)).unwrap();
            let packet = sender.send(encoded, true, start).unwrap();
            assert!(matches!(&packet[..], [Output::Datagram(bytes)] if parse(bytes).unwrap() == [event(seq)]));
        }
        assert_eq!(sender.deadline(rtt), Some(at(55)));
        assert!(sender.acknowledge(&8u64.to_be_bytes(), at(35)).unwrap().is_empty());
        sender.acknowledge(&1u64.to_be_bytes(), at(40)).unwrap();
        assert_eq!(sender.retry(at(55), rtt, true).len(), 1);
        let fallback = sender.retry(at(301), rtt, true);
        assert_eq!(fallback, [Output::Control(serde_json::to_vec(&event(2)).unwrap()), Output::Control(serde_json::to_vec(&event(3)).unwrap())]);
        assert!(sender.deadline(rtt).is_none());
        assert!(matches!(sender.send(vec![1], true, at(500)).unwrap()[0], Output::Control(_)));
        assert!(matches!(sender.send(vec![2], true, at(5500)).unwrap()[0], Output::Datagram(_)));
        assert_eq!(sender.retry(at(5510), rtt, false), [Output::Control(vec![2])]);
        assert_eq!(sender.sequence().unwrap(), 6);
    }

    #[test]
    fn bounded_repairs_do_not_starve_later_keys_or_delay_the_oldest_timeout() {
        let mut sender = Sender::default();
        let start = Instant::now();
        for _ in 0..5 {
            sender.send(vec![1; BODY - 2], true, start).unwrap();
        }
        let later = start + Duration::from_millis(25);
        assert_eq!(sender.retry(later, Duration::ZERO, true).len(), 3);
        assert_eq!(sender.retry(later, Duration::ZERO, true).len(), 2);
        for _ in 5..128 {
            sender.send(vec![1], true, later).unwrap();
        }
        assert_eq!(sender.send(vec![1], true, later).unwrap().len(), 129);
        assert!(sender.deadline(Duration::ZERO).is_none());
    }
}
