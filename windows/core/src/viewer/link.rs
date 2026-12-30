use super::{Duration, Instant, MediaPath, VideoCodec, VideoPacket};

/// Local measurements for one authenticated viewer attempt. Payload rates
/// exclude TLS, TCP and IP framing. They are neither capacity estimates nor
/// a substitute for an acknowledged relay receipt.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LinkMetrics {
    pub path: Option<MediaPath>,
    pub codec: Option<VideoCodec>,
    pub received_bytes: u64,
    pub receive_mbps: f64,
    pub video_mbps: f64,
    pub udp_rtt_ms: Option<f64>,
    /// Fraction of delivered UDP data fragments that needed repair (NACK
    /// after reordering grace, or recovered by FEC). Never inferred from FPS.
    pub repair_ratio: Option<f64>,
}

pub(super) struct Meter {
    start: Instant,
    total: u64,
    received: u64,
    picture: u64,
    codec: Option<VideoCodec>,
    legacy: bool,
}

impl Meter {
    pub fn new(start: Instant) -> Self {
        Self { start, total: 0, received: 0, picture: 0, codec: None, legacy: false }
    }

    pub fn deadline(&self) -> Instant {
        self.start + Duration::from_secs(1)
    }

    pub fn receive(&mut self, bytes: usize) {
        self.received = self.received.saturating_add(bytes as u64);
        self.total = self.total.saturating_add(bytes as u64);
    }

    pub fn video(&mut self, packet: &VideoPacket, legacy: bool) {
        self.codec = Some(packet.codec);
        self.legacy = legacy;
        self.picture = self.picture.saturating_add(packet.encoded_len() as u64);
    }

    pub fn camera(&mut self, jpeg_bytes: usize) {
        self.codec = None;
        self.legacy = true;
        self.picture = self.picture.saturating_add(jpeg_bytes as u64);
    }

    pub fn sample(&mut self, now: Instant, committed: Option<MediaPath>, pong: Option<(Instant, Duration)>, fragments: (u64, u64)) -> LinkMetrics {
        let seconds = now.saturating_duration_since(self.start).as_secs_f64();
        let mbps = |bytes: u64| if seconds > 0.0 { bytes as f64 * 8e-6 / seconds } else { 0.0 };
        let path = committed.or(self.legacy.then_some(MediaPath::Shared));
        let udp = path == Some(MediaPath::Udp);
        let metrics = LinkMetrics {
            path,
            codec: self.codec,
            received_bytes: self.total,
            receive_mbps: mbps(self.received),
            video_mbps: mbps(self.picture),
            udp_rtt_ms: pong
                .filter(|(at, _)| udp && now.saturating_duration_since(*at) < Duration::from_secs(15))
                .map(|(_, duration)| duration.as_secs_f64() * 1000.0),
            repair_ratio: (udp && fragments.0 > 0 && fragments.1 <= fragments.0).then(|| fragments.1 as f64 / fragments.0 as f64),
        };
        self.start = now;
        self.received = 0;
        self.picture = 0;
        metrics
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::video::EncodedFrame;

    #[test]
    fn received_payload_is_distinct_from_picture_and_charges() {
        let start = Instant::now();
        let mut meter = Meter::new(start);
        assert_eq!(meter.deadline(), start + Duration::from_secs(1));
        meter.receive(200_000);
        meter.receive(50_000);
        let frame = VideoPacket::h264(1, EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![1; 124_992] });
        meter.video(&frame, true);
        let sample = meter.sample(start + Duration::from_secs(2), None, Some((start, Duration::from_millis(3))), (10, 2));
        assert_eq!(sample.path, Some(MediaPath::Shared));
        assert_eq!(sample.codec, Some(VideoCodec::H264));
        assert_eq!(sample.video_mbps, 0.5);
        assert_eq!(sample.receive_mbps, 1.0);
        assert_eq!(sample.received_bytes, 250_000);
        assert_eq!((sample.udp_rtt_ms, sample.repair_ratio), (None, None));
        let idle = meter.sample(start + Duration::from_secs(3), None, None, (0, 0));
        assert_eq!((idle.video_mbps, idle.receive_mbps, idle.received_bytes), (0.0, 0.0, 250_000));
    }

    #[test]
    fn assistance_images_count_the_validated_jpeg_and_omit_fictional_video_codec() {
        let now = Instant::now();
        let mut meter = Meter::new(now);
        meter.receive(125_016);
        meter.camera(125_000);
        let sample = meter.sample(now + Duration::from_secs(1), None, None, (0, 0));
        assert_eq!((sample.received_bytes, sample.video_mbps, sample.codec), (125_016, 1.0, None));
        assert_eq!(sample.path, Some(MediaPath::Shared));
        assert!(sample.receive_mbps > sample.video_mbps);
    }

    #[test]
    fn only_a_committed_udp_path_with_current_measurements_has_udp_data() {
        let start = Instant::now();
        let mut meter = Meter::new(start);
        let pong = Some((start, Duration::from_millis(31)));
        let probe = meter.sample(start + Duration::from_secs(1), None, pong, (100, 10));
        assert_eq!((probe.path, probe.udp_rtt_ms, probe.repair_ratio), (None, None, None));
        let committed = meter.sample(start + Duration::from_secs(2), Some(MediaPath::Udp), pong, (100, 3));
        assert_eq!((committed.udp_rtt_ms, committed.repair_ratio), (Some(31.0), Some(0.03)));
        let expired = meter.sample(start + Duration::from_secs(16), Some(MediaPath::Udp), pong, (0, 0));
        assert_eq!((expired.udp_rtt_ms, expired.repair_ratio), (None, None));
        let fallback = meter.sample(start + Duration::from_secs(17), Some(MediaPath::Tcp), None, (10, 3));
        assert_eq!((fallback.path, fallback.udp_rtt_ms, fallback.repair_ratio), (Some(MediaPath::Tcp), None, None));
    }
}
