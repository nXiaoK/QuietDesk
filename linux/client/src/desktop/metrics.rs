//! Local transport observations. Count only bytes actually accepted or
//! produced by the authenticated application stream. This is deliberately
//! separate from relay receipts, which are settled by the service.
use serde::{Deserialize, Serialize};
use std::{
    io,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    task::{Context, Poll},
    time::Instant,
};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

#[derive(Default)]
struct Bytes {
    sent: AtomicU64,
    received: AtomicU64,
}
pub(super) struct Measured<S> {
    stream: S,
    bytes: Arc<Bytes>,
}
impl<S: AsyncRead + Unpin> AsyncRead for Measured<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let before = buf.filled().len();
        let result = Pin::new(&mut self.stream).poll_read(cx, buf);
        if matches!(result, Poll::Ready(Ok(()))) {
            self.bytes
                .received
                .fetch_add((buf.filled().len() - before) as u64, Ordering::Relaxed);
        }
        result
    }
}
impl<S: AsyncWrite + Unpin> AsyncWrite for Measured<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        let result = Pin::new(&mut self.stream).poll_write(cx, buf);
        if let Poll::Ready(Ok(n)) = result {
            self.bytes.sent.fetch_add(n as u64, Ordering::Relaxed);
        }
        result
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_shutdown(cx)
    }
}

#[derive(Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum PathKind {
    Direct,
    Owned,
    Community,
    Platform,
    Manual,
    Relay,
}
impl From<quietdesk_desktop_native::session::Path> for PathKind {
    fn from(value: quietdesk_desktop_native::session::Path) -> Self {
        use quietdesk_desktop_native::session::Path;
        match value {
            Path::Direct | Path::Lan | Path::Reverse | Path::Internet => Self::Direct,
            Path::Manual => Self::Manual,
            Path::Community => Self::Community,
            Path::Owned => Self::Owned,
            Path::Platform => Self::Platform,
            Path::PendingRelay => Self::Relay,
        }
    }
}

#[derive(Default, Clone, Copy, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Period {
    pub elapsed: f64,
    pub sent: u64,
    pub received: u64,
    pub frames: u64,
    sum: f64,
    count: u64,
}
impl Period {
    pub fn bytes(&self) -> u64 {
        self.sent.saturating_add(self.received)
    }
    pub fn rtt(&self) -> Option<f64> {
        (self.count > 0).then(|| self.sum / self.count as f64)
    }
    pub fn mbps(&self) -> Option<f64> {
        (self.elapsed > 0.).then(|| self.bytes() as f64 * 8. / self.elapsed / 1_000_000.)
    }
    pub fn fps(&self) -> Option<f64> {
        (self.elapsed > 0.).then(|| self.frames as f64 / self.elapsed)
    }
    fn merge(self, other: Self) -> Self {
        Self {
            elapsed: self.elapsed + other.elapsed,
            sent: self.sent.saturating_add(other.sent),
            received: self.received.saturating_add(other.received),
            frames: self.frames.saturating_add(other.frames),
            sum: self.sum + other.sum,
            count: self.count.saturating_add(other.count),
        }
    }
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Report {
    pub path: PathKind,
    pub samples: Vec<Period>,
}
impl Report {
    pub fn total(&self) -> Period {
        self.samples
            .iter()
            .copied()
            .fold(Period::default(), Period::merge)
    }
    pub fn valid(&self) -> bool {
        !self.samples.is_empty()
            && self.samples.len() <= 120
            && self.samples.iter().all(|p| {
                p.elapsed.is_finite()
                    && p.elapsed >= 1e-9
                    && p.elapsed <= 31_536_000.
                    && p.frames <= u32::MAX as u64
                    && p.count <= u32::MAX as u64
                    && p.sum.is_finite()
                    && p.sum >= 0.
                    && p.sum <= p.count as f64 * 300_000.
            })
    }
    fn record(&mut self, sample: Period) {
        if self.samples.len() == 120 {
            self.samples = self
                .samples
                .as_chunks::<2>()
                .0
                .iter()
                .map(|v| v[0].merge(v[1]))
                .collect()
        }
        self.samples.push(sample)
    }
}

pub(super) struct Meter {
    bytes: Arc<Bytes>,
    pub connected: bool,
    previous: (u64, u64),
    start: Instant,
    interval: f64,
    current: Period,
    pub report: Report,
}
impl Meter {
    pub fn attach<S>(stream: S, path: PathKind) -> (Measured<S>, Self) {
        let bytes = Arc::new(Bytes::default());
        let stream = Measured {
            stream,
            bytes: bytes.clone(),
        };
        (
            stream,
            Self {
                bytes,
                connected: false,
                previous: (0, 0),
                start: Instant::now(),
                interval: 2.,
                current: Period::default(),
                report: Report {
                    path,
                    samples: vec![],
                },
            },
        )
    }
    pub fn datagram_meter(&self) -> quietdesk_core::viewer::DatagramMeter {
        let bytes = self.bytes.clone();
        Arc::new(move |sent, received| {
            bytes.sent.fetch_add(sent as u64, Ordering::Relaxed);
            bytes.received.fetch_add(received as u64, Ordering::Relaxed);
        })
    }

    pub fn frame(&mut self) {
        self.current.frames += 1;
        self.record(false);
    }
    pub fn rtt(&mut self, ms: f64) {
        if ms.is_finite() && (0.0..=300_000.).contains(&ms) {
            self.current.sum += ms;
            self.current.count += 1;
        }
        self.record(false);
    }
    pub fn record(&mut self, final_sample: bool) {
        let now = Instant::now();
        let seconds = now.duration_since(self.start).as_secs_f64();
        if seconds == 0. || !final_sample && seconds < self.interval {
            return;
        }
        let sent = self.bytes.sent.load(Ordering::Relaxed);
        let received = self.bytes.received.load(Ordering::Relaxed);
        self.current.elapsed = seconds;
        self.current.sent = sent.saturating_sub(self.previous.0);
        self.current.received = received.saturating_sub(self.previous.1);
        self.previous = (sent, received);
        if self.report.samples.len() == 120 {
            self.interval *= 2.;
        }
        self.report.record(self.current);
        self.current = Period::default();
        self.start = now;
    }
    pub fn finish(mut self) -> Option<Report> {
        if !self.connected {
            return None;
        }
        self.record(true);
        if self.report.samples.len() > 1
            && self.report.samples.last().is_some_and(|v| v.elapsed < 0.5)
        {
            let tail = self.report.samples.pop().unwrap();
            let previous = self.report.samples.last_mut().unwrap();
            *previous = previous.merge(tail);
        }
        self.report.valid().then_some(self.report)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    #[tokio::test]
    async fn only_successful_io_counts_and_missing_rtt_is_not_synthesized() {
        let (stream, mut peer) = tokio::io::duplex(10);
        let (mut io, mut meter) = Meter::attach(stream, PathKind::Direct);
        meter.connected = true;
        peer.write_all(b"12345").await.unwrap();
        let mut buffer = [0; 8];
        io.read_exact(&mut buffer[..5]).await.unwrap();
        io.write_all(b"1234567").await.unwrap();
        meter.frame();
        meter.rtt(f64::INFINITY);
        drop(peer);
        assert!(io.write_all(b"fail").await.is_err());
        let total = meter.finish().unwrap().total();
        assert_eq!((total.sent, total.received, total.frames), (7, 5, 1));
        assert!(total.rtt().is_none());
    }
    #[test]
    fn direct_media_is_counted_once_and_never_leaks_into_the_next_attempt() {
        let (_, mut meter) = Meter::attach((), PathKind::Direct);
        meter.connected = true;
        let observe = meter.datagram_meter();
        observe(0, 1101);
        observe(45, 0);
        let total = meter.finish().unwrap().total();
        assert_eq!((total.sent, total.received), (45, 1101));
        let (_, next) = Meter::attach((), PathKind::Direct);
        observe(10, 20);
        assert_eq!(next.bytes.received.load(Ordering::Relaxed), 0);
    }
    #[test]
    fn merging_old_buckets_keeps_totals_and_weighted_latency() {
        let mut report = Report {
            path: PathKind::Community,
            samples: vec![],
        };
        for _ in 0..481 {
            report.record(Period {
                elapsed: 2.,
                sent: 1,
                received: 2,
                frames: 30,
                sum: 45.,
                count: 3,
            })
        }
        let total = report.total();
        assert!(report.valid());
        assert_eq!(total.rtt(), Some(15.));
        assert_eq!(total.bytes(), 481 * 3);
        assert_eq!(total.fps(), Some(15.));
        assert!(report.samples.len() <= 120);
        assert!(Meter::attach((), PathKind::Direct).1.finish().is_none());
    }
}
