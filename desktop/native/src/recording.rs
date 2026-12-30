//! One consent-bound MP4 writer for Windows and Linux viewers.
use muxide::api::AudioCodec;
use muxide::codec::h265::HevcConfig;
use muxide::fragmented::{FragmentAudioConfig, FragmentConfig, FragmentedMuxer};
use quietdesk_core::audio::{AudioLayout, AudioPacket, FRAMES_PER_PACKET, SAMPLE_RATE};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::messages::{VideoCodec, VideoStreamState};
use quietdesk_core::session_recording::{RecordingSample, RecordingStatus};
use quietdesk_core::session_recording::{RecordingTrack, RecordingWorker, RecordingWriter};
use quietdesk_core::video::VideoPacket;
use std::fs::{self, File};
use std::io::{self, Seek, SeekFrom, Write};
use std::num::NonZeroU32;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const VIDEO_CLOCK: u32 = 90_000;
const FRAGMENT_LIMIT: usize = 4 * 1024 * 1024;
const PENDING_LIMIT: usize = 24 * 1024 * 1024;

pub fn open(track: RecordingTrack) -> Result<RecordingWriter> {
    let (writer, worker) = RecordingWriter::channel(track.ticket);
    std::thread::Builder::new()
        .name("recording-mp4".into())
        .spawn(move || run(track, worker))
        .map_err(|error| DeskError::platform(format!("无法启动录制：{error}")))?;
    Ok(writer)
}

fn run(track: RecordingTrack, mut worker: RecordingWorker) {
    let mut recording = Recorder::new(track.path, track.remote_audio);
    let mut reported = false;
    let result = loop {
        match worker.next() {
            Some(sample) => match recording.sample(sample) {
                Ok(()) => {
                    if !reported && let Some(segment) = recording.output.as_ref() {
                        reported = true;
                        let _ = worker.notices.send(RecordingStatus::Writing {
                            remote_audio: segment.audio.is_some(),
                        });
                    }
                }
                Err(error) => break Err(error),
            },
            None => break Ok(()),
        }
    };
    let outcome = recording.finish(result);
    if worker.notices.send(outcome.clone()).is_err() {
        match outcome {
            RecordingStatus::Saved { files, .. } => {
                log::info!("recording completed with {} file(s)", files.len())
            }
            RecordingStatus::Failed { files, .. } => {
                log::warn!("recording failed with {} finished file(s)", files.len())
            }
            _ => {}
        }
    }
}

struct Video {
    time: Instant,
    format: VideoStreamState,
    packet: VideoPacket,
}

struct Recorder {
    base: PathBuf,
    wants_audio: bool,
    pending: Vec<Video>,
    pending_bytes: usize,
    output: Option<Segment>,
    files: Vec<PathBuf>,
    wrote_audio: bool,
}

impl Recorder {
    fn new(base: PathBuf, wants_audio: bool) -> Self {
        Self {
            base,
            wants_audio,
            pending: Vec::new(),
            pending_bytes: 0,
            output: None,
            files: Vec::new(),
            wrote_audio: false,
        }
    }

    fn sample(&mut self, sample: RecordingSample) -> io::Result<()> {
        match sample {
            RecordingSample::Video {
                time,
                format,
                packet,
                opening,
            } => {
                if self
                    .output
                    .as_ref()
                    .is_some_and(|segment| opening || segment.changed(format, &packet))
                {
                    self.close_segment()?;
                }
                if let Some(segment) = &mut self.output {
                    return segment.video(Video {
                        time,
                        format,
                        packet,
                    });
                }
                if opening
                    || self.pending.first().is_some_and(|frame| {
                        packet.codec != frame.packet.codec
                            || (format.width, format.height)
                                != (frame.format.width, frame.format.height)
                    })
                    || packet.is_key_frame()
                {
                    self.pending.clear();
                    self.pending_bytes = 0;
                }
                if self.pending.is_empty() && !packet.is_key_frame() {
                    return Ok(());
                }
                self.pending_bytes += packet.encoded_len();
                if self.pending_bytes > PENDING_LIMIT {
                    return Err(invalid("未能及时获得匹配的远端音频轨"));
                }
                self.pending.push(Video {
                    time,
                    format,
                    packet,
                });
                if !self.wants_audio {
                    self.open_pending(None)?;
                }
            }
            RecordingSample::Audio { time, packet } if self.wants_audio => {
                if self.output.is_none() && !self.pending.is_empty() {
                    self.open_pending(Some(AudioTime {
                        epoch: packet.epoch(),
                        channels: packet.channels(),
                        surround: packet.surround_layout(),
                        first: packet.sequence(),
                        time,
                        last: None,
                    }))?;
                }
                if let Some(segment) = &mut self.output {
                    segment.audio(time, packet)?;
                }
            }
            RecordingSample::Audio { .. } => {}
        }
        Ok(())
    }

    fn open_pending(&mut self, audio: Option<AudioTime>) -> io::Result<()> {
        let file = segment_path(&self.base, self.files.len());
        let mut pending = std::mem::take(&mut self.pending).into_iter();
        let first = pending
            .next()
            .expect("opening segment starts with a complete keyframe");
        self.pending_bytes = 0;
        let mut segment = Segment::open(file, &first, audio)?;
        let result = segment
            .video(first)
            .and_then(|()| pending.try_for_each(|frame| segment.video(frame)));
        self.output = Some(segment);
        result
    }

    fn close_segment(&mut self) -> io::Result<()> {
        if let Some(mut segment) = self.output.take() {
            let result = segment.finish();
            if segment.committed > segment.initial {
                self.wrote_audio |= segment.committed_audio;
                self.files.push(segment.path.clone());
            }
            result?;
        }
        Ok(())
    }

    fn finish(mut self, result: io::Result<()>) -> RecordingStatus {
        let close = self.close_segment();
        let result = result.and(close).and_then(|()| {
            if self.files.is_empty() || self.wants_audio && !self.wrote_audio {
                Err(invalid(if self.wants_audio {
                    "没有落盘可播放的音画段"
                } else {
                    "没有落盘可播放的画面"
                }))
            } else {
                Ok(())
            }
        });
        match result {
            Ok(()) => RecordingStatus::Saved {
                files: self.files,
                remote_audio: self.wrote_audio,
            },
            Err(error) => RecordingStatus::Failed {
                files: self.files,
                error: format!("录制未完整保存：{error}"),
            },
        }
    }
}

fn segment_path(base: &Path, index: usize) -> PathBuf {
    if index == 0 {
        return base.to_owned();
    }
    let mut name = base.file_stem().unwrap_or(base.as_os_str()).to_os_string();
    name.push(format!("-{:03}.mp4", index + 1));
    base.with_file_name(name)
}

struct AudioTime {
    epoch: NonZeroU32,
    channels: u8,
    surround: Option<AudioLayout>,
    first: u64,
    time: Instant,
    last: Option<u64>,
}

struct Segment {
    path: PathBuf,
    file: File,
    muxer: FragmentedMuxer,
    format: VideoStreamState,
    codec: VideoCodec,
    parameter_sets: (Vec<u8>, Vec<u8>, Vec<u8>),
    origin: Instant,
    last_video: Option<u64>,
    audio: Option<AudioTime>,
    fragment_start: Instant,
    fragment_bytes: usize,
    fragment_video_base: Option<u64>,
    fragment_audio_base: Option<u64>,
    initial: u64,
    committed: u64,
    committed_audio: bool,
    broken: bool,
}

impl Segment {
    fn open(path: PathBuf, first: &Video, audio: Option<AudioTime>) -> io::Result<Self> {
        let Video {
            time,
            format,
            packet,
        } = first;
        let main10_pq = packet.codec == VideoCodec::Hevc
            && quietdesk_core::video::hevc_sps_is_main10_pq(&packet.sps);
        match packet.codec {
            VideoCodec::H264 if packet.sps.len() >= 4 => {}
            VideoCodec::Av1 => {}
            VideoCodec::Hevc => {
                let config =
                    HevcConfig::new(packet.vps.clone(), packet.sps.clone(), packet.pps.clone());
                if config.general_profile_tier_level().is_none()
                    || config.general_profile_idc() != if main10_pq { 2 } else { 1 }
                    || config.general_profile_space() != 0
                {
                    return Err(invalid("当前 HEVC 配置无法封装，请选择兼容的画质"));
                }
            }
            _ => return Err(invalid("无法识别录制视频格式")),
        }
        let config = FragmentConfig {
            width: u32::try_from(format.width).map_err(invalid)?,
            height: u32::try_from(format.height).map_err(invalid)?,
            timescale: VIDEO_CLOCK,
            fragment_duration_ms: 1000,
            sps: packet.sps.clone(),
            pps: packet.pps.clone(),
            vps: (!packet.vps.is_empty()).then(|| packet.vps.clone()),
            av1_sequence_header: (packet.codec == VideoCodec::Av1).then(|| packet.sps.clone()),
            vp9_config: None,
        };
        let mut muxer = if let Some(audio) = &audio {
            FragmentedMuxer::new_with_audio(
                config,
                FragmentAudioConfig {
                    codec: AudioCodec::Opus,
                    sample_rate: SAMPLE_RATE,
                    channels: audio.channels.into(),
                },
            )
        } else {
            FragmentedMuxer::new(config)
        }
        .map_err(invalid)?;
        let mut init = muxer.init_segment();
        if main10_pq {
            mark_main10_init_segment(&mut init)
                .ok_or_else(|| invalid("HEVC 录制缺少有效的配置框"))?;
        }
        if let Some(layout) = audio.as_ref().and_then(|track| track.surround) {
            mark_opus_surround_init_segment(&mut init, layout)
                .ok_or_else(|| invalid("录制文件缺少 Opus 环绕声映射配置"))?;
        }
        let mut options = File::options();
        options.create_new(true).read(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&path)?;
        if let Err(error) = file.write_all(&init) {
            drop(file);
            let _ = fs::remove_file(&path);
            return Err(error);
        }
        let initial = init.len() as u64;
        Ok(Self {
            path,
            file,
            muxer,
            format: *format,
            codec: packet.codec,
            parameter_sets: (packet.vps.clone(), packet.sps.clone(), packet.pps.clone()),
            origin: *time,
            last_video: None,
            audio,
            fragment_start: *time,
            fragment_bytes: 0,
            fragment_video_base: None,
            fragment_audio_base: None,
            initial,
            committed: initial,
            committed_audio: false,
            broken: false,
        })
    }

    fn changed(&self, format: VideoStreamState, packet: &VideoPacket) -> bool {
        packet.codec != self.codec
            || (format.width, format.height) != (self.format.width, self.format.height)
            || packet.is_key_frame()
                && (
                    packet.vps.as_slice(),
                    packet.sps.as_slice(),
                    packet.pps.as_slice(),
                ) != (
                    self.parameter_sets.0.as_slice(),
                    self.parameter_sets.1.as_slice(),
                    self.parameter_sets.2.as_slice(),
                )
    }

    fn video(&mut self, frame: Video) -> io::Result<()> {
        let pts = clock(self.origin, frame.time, VIDEO_CLOCK)
            .max(self.last_video.map_or(0, |last| last + 1));
        self.muxer
            .write_video(pts, pts, &frame.packet.avcc, frame.packet.is_key_frame())
            .map_err(invalid)?;
        self.last_video = Some(pts);
        self.fragment_video_base.get_or_insert(pts);
        self.fragment_bytes += frame.packet.avcc.len();
        if self.fragment_bytes >= FRAGMENT_LIMIT
            || frame.time.saturating_duration_since(self.fragment_start) >= Duration::from_secs(1)
        {
            self.flush()?;
            self.fragment_start = frame.time;
        }
        Ok(())
    }

    fn audio(&mut self, time: Instant, packet: AudioPacket) -> io::Result<()> {
        let Some(audio) = &mut self.audio else {
            return Ok(());
        };
        if packet.epoch() != audio.epoch || packet.channels() != audio.channels {
            return Err(invalid("远端音频格式已改变，请重新开始录制"));
        }
        let sequence = packet.sequence();
        if sequence < audio.first || audio.last.is_some_and(|last| sequence <= last) {
            return Ok(());
        }
        let data = packet.opus_payload();
        if !packet.has_session_duration() {
            return Err(invalid("远端音频数据包时基不兼容"));
        }
        let offset = (sequence - audio.first)
            .checked_mul(FRAMES_PER_PACKET as u64)
            .ok_or_else(|| invalid("远端音频序列超出范围"))?;
        let pts = clock(self.origin, audio.time, SAMPLE_RATE)
            .checked_add(offset)
            .ok_or_else(|| invalid("远端音频时间戳超出范围"))?;
        if pts.abs_diff(clock(self.origin, time, SAMPLE_RATE)) > u64::from(SAMPLE_RATE) * 5 {
            return Err(invalid("远端音频时间戳与接收时钟偏差过大"));
        }
        self.muxer.write_audio(pts, pts, data).map_err(invalid)?;
        audio.last = Some(sequence);
        self.fragment_bytes += data.len();
        self.fragment_audio_base.get_or_insert(pts);
        if self.fragment_bytes >= FRAGMENT_LIMIT
            || time.saturating_duration_since(self.fragment_start) >= Duration::from_secs(1)
        {
            self.flush()?;
            self.fragment_start = time;
        }
        Ok(())
    }

    fn flush(&mut self) -> io::Result<()> {
        if let Some(mut fragment) = self.muxer.flush_segment() {
            set_fragment_clock(
                &mut fragment,
                self.fragment_video_base,
                self.fragment_audio_base,
            )?;
            if let Err(error) = self.file.write_all(&fragment) {
                self.broken = true;
                return match self
                    .file
                    .set_len(self.committed)
                    .and_then(|()| self.file.seek(SeekFrom::Start(self.committed)).map(drop))
                {
                    Ok(()) => Err(error),
                    Err(rollback) => {
                        self.committed = 0;
                        Err(io::Error::other(format!(
                            "{error} · 无法截断不完整片段：{rollback}"
                        )))
                    }
                };
            }
            self.committed += fragment.len() as u64;
            self.committed_audio |= self.fragment_audio_base.is_some();
        }
        self.fragment_bytes = 0;
        self.fragment_video_base = None;
        self.fragment_audio_base = None;
        Ok(())
    }

    fn finish(&mut self) -> io::Result<()> {
        let flush = if self.broken { Ok(()) } else { self.flush() };
        let sync = self.file.sync_all();
        if sync.is_err() {
            self.committed = 0;
        }
        if self.committed <= self.initial {
            let _ = fs::remove_file(&self.path);
        }
        flush.and(sync)
    }
}

// Muxide extrapolates tfdt from the previous fragment, which loses initial
// audio offset and gaps between fragments. Retain the actual input clocks.
fn set_fragment_clock(bytes: &mut [u8], video: Option<u64>, audio: Option<u64>) -> io::Result<()> {
    let mut outer = boxes(bytes);
    let moof = outer
        .next()
        .filter(|(kind, _)| kind == b"moof")
        .ok_or_else(|| invalid("缺少 MP4 片段头"))?
        .1;
    let mut tracks = [video, audio]
        .into_iter()
        .enumerate()
        .filter_map(|(i, time)| time.map(|time| (i, time)));
    for (kind, track) in boxes(moof) {
        if kind != *b"traf" {
            continue;
        }
        let (index, time) = tracks
            .next()
            .ok_or_else(|| invalid("MP4 片段包含未知轨道"))?;
        for (kind, field) in boxes(track) {
            match &kind {
                b"tfdt" if field.len() == 12 && field[0] == 1 => {
                    field[4..12].copy_from_slice(&time.to_be_bytes())
                }
                // The wire fixes each audio packet at 20 ms. In particular this
                // supplies duration for a fragment with only one Opus sample.
                b"trun" if index == 1 && field.len() >= 28 => {
                    let last = field.len() - 16;
                    field[last..last + 4]
                        .copy_from_slice(&(FRAMES_PER_PACKET as u32).to_be_bytes());
                }
                _ => {}
            }
        }
    }
    Ok(())
}

// muxide carries SPS/VPS color information but hard-codes 8-bit depth in hvcC.
fn mark_main10_init_segment(init: &mut [u8]) -> Option<()> {
    let mut data = init;
    for kind in [b"moov", b"trak", b"mdia", b"minf", b"stbl", b"stsd"] {
        data = boxes(data).find_map(|(name, bytes)| (&name == kind).then_some(bytes))?;
    }
    let entry =
        boxes(data.get_mut(8..)?).find_map(|(name, bytes)| (&name == b"hvc1").then_some(bytes))?;
    let config = boxes(entry.get_mut(78..)?)
        .find_map(|(name, bytes)| (&name == b"hvcC").then_some(bytes))?;
    config.get_mut(17..19)?.copy_from_slice(&[0xfa, 0xfa]);
    Some(())
}

// muxide 0.5 emits mapping family 1 with placeholder stream counts and channel order.
fn mark_opus_surround_init_segment(init: &mut [u8], layout: AudioLayout) -> Option<()> {
    let moov = boxes(init).find_map(|(name, bytes)| (&name == b"moov").then_some(bytes))?;
    for (_, track) in boxes(moov).filter(|(name, _)| name == b"trak") {
        let mut data = track;
        for kind in [b"mdia", b"minf", b"stbl", b"stsd"] {
            data = boxes(data).find_map(|(name, bytes)| (&name == kind).then_some(bytes))?;
        }
        if let Some(entry) =
            boxes(data.get_mut(8..)?).find_map(|(name, bytes)| (&name == b"Opus").then_some(bytes))
        {
            let config = boxes(entry.get_mut(28..)?)
                .find_map(|(name, bytes)| (&name == b"dOps").then_some(bytes))?;
            let mapping = layout.opus_surround_mapping();
            if config.get(10) == Some(&1) && config.len() == 11 + mapping.len() {
                config[11..].copy_from_slice(&mapping);
                return Some(());
            }
            return None;
        }
    }
    None
}

fn boxes(mut data: &mut [u8]) -> impl Iterator<Item = ([u8; 4], &mut [u8])> {
    std::iter::from_fn(move || {
        let header = data.get(..8)?;
        let size = u32::from_be_bytes(header[..4].try_into().unwrap()) as usize;
        if size < 8 || size > data.len() {
            return None;
        }
        let (segment, remaining) = std::mem::take(&mut data).split_at_mut(size);
        data = remaining;
        Some((segment[4..8].try_into().unwrap(), &mut segment[8..]))
    })
}

fn clock(origin: Instant, time: Instant, rate: u32) -> u64 {
    (time.saturating_duration_since(origin).as_micros() * u128::from(rate) / 1_000_000) as u64
}

fn invalid(error: impl std::fmt::Display) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, error.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::audio::{AudioEncoder, INTERLEAVED_SAMPLES};
    use quietdesk_core::messages::StreamSettings;
    use quietdesk_core::video::{FrameAssembler, annex_b_units};

    fn fixture(path: &Path, codec: VideoCodec) -> Vec<VideoPacket> {
        let bytes = fs::read(path).unwrap();
        let mut assembler = FrameAssembler::new(codec);
        let mut frame = Vec::new();
        let mut output = Vec::new();
        for unit in annex_b_units(&bytes) {
            let delimiter = match codec {
                VideoCodec::H264 => unit[0] & 31 == 9,
                VideoCodec::Hevc => unit[0] >> 1 & 63 == 35,
                VideoCodec::Av1 | VideoCodec::Unknown => unreachable!(),
            };
            if delimiter && let Some(packet) = assembler.assemble(&frame).unwrap() {
                output.push(VideoPacket::from_encoded(output.len() as u32, packet));
                frame.clear();
            }
            frame.extend_from_slice(&[0, 0, 0, 1]);
            frame.extend_from_slice(unit);
        }
        if let Some(packet) = assembler.assemble(&frame).unwrap() {
            output.push(VideoPacket::from_encoded(output.len() as u32, packet));
        }
        assert_eq!(output.len(), 45);
        output
    }

    fn feed(
        recording: &mut Recorder,
        video: Vec<VideoPacket>,
        format: VideoStreamState,
        origin: Instant,
        encoder: &mut AudioEncoder,
        with_audio: bool,
    ) -> io::Result<()> {
        let mut next_audio = 100;
        for (index, packet) in video.into_iter().enumerate() {
            let video_ms = index as u64 * 1000 / 30;
            recording.sample(RecordingSample::Video {
                time: origin + Duration::from_millis(video_ms),
                format,
                packet,
                opening: index == 0,
            })?;
            while with_audio && next_audio <= video_ms {
                let mut tone = [0.0; INTERLEAVED_SAMPLES];
                let (frames, _) = tone.as_chunks_mut::<2>();
                for (index, stereo) in frames.iter_mut().enumerate() {
                    let phase = std::f32::consts::TAU
                        * 440.0
                        * (next_audio as f32 / 1000.0 + index as f32 / SAMPLE_RATE as f32);
                    stereo.fill(phase.sin() * 0.2);
                }
                recording.sample(RecordingSample::Audio {
                    time: origin + Duration::from_millis(next_audio),
                    packet: encoder.encode(&tone).unwrap(),
                })?;
                next_audio += 20;
            }
        }
        Ok(())
    }

    #[test]
    fn records_main10_pq_with_the_correct_configuration_box() {
        let bytes = include_bytes!("../../../windows/core/src/video/fixtures/main10-p3-pq.hevc");
        let opening = FrameAssembler::new(VideoCodec::Hevc)
            .assemble(bytes)
            .unwrap()
            .unwrap();
        let packet = VideoPacket::from_encoded(0, opening);
        let path = if let Some(directory) = std::env::var_os("QUIETDESK_RECORDING_FIXTURE") {
            PathBuf::from(directory).join("main10-pq.mp4")
        } else {
            std::env::temp_dir().join(format!("quietdesk-main10-{}.mp4", std::process::id()))
        };
        let time = Instant::now();
        let format = VideoStreamState {
            canvas_generation: None,
            canvas_binding: None,
            width: 64,
            height: 64,
            settings: StreamSettings::new(1280, 30, 3),
        };
        let mut recorder = Recorder::new(path.clone(), false);
        recorder
            .sample(RecordingSample::Video {
                time,
                format,
                packet,
                opening: true,
            })
            .unwrap();
        assert!(matches!(
            recorder.finish(Ok(())),
            RecordingStatus::Saved { .. }
        ));
        let file = fs::read(&path).unwrap();
        let config = file.windows(4).position(|word| word == b"hvcC").unwrap() + 4;
        assert_eq!(file[config + 1] & 31, 2);
        assert_eq!(file[config + 17..config + 19], [0xfa, 0xfa]);
        if std::env::var_os("QUIETDESK_RECORDING_FIXTURE").is_none() {
            fs::remove_file(path).unwrap();
        }
    }

    #[test]
    fn records_surround_with_an_explicit_opus_decoder_mapping() {
        let bytes = include_bytes!("../../../windows/core/src/video/fixtures/main10-p3-pq.hevc");
        let format = VideoStreamState {
            canvas_generation: None,
            canvas_binding: None,
            width: 64,
            height: 64,
            settings: StreamSettings::new(1280, 30, 3),
        };
        for (layout, mapping) in [
            (AudioLayout::Surround51, &[4, 2, 0, 4, 1, 2, 3, 5][..]),
            (AudioLayout::Surround71, &[5, 3, 0, 6, 1, 2, 3, 4, 5, 7][..]),
        ] {
            let channels = layout.channels();
            let directory = std::env::var_os("QUIETDESK_RECORDING_FIXTURE");
            let path = if let Some(directory) = &directory {
                PathBuf::from(directory).join(format!("surround-{channels}.mp4"))
            } else {
                std::env::temp_dir().join(format!(
                    "quietdesk-surround-{channels}-{}.mp4",
                    std::process::id()
                ))
            };
            let time = Instant::now();
            let mut recorder = Recorder::new(path.clone(), true);
            let opening = FrameAssembler::new(VideoCodec::Hevc)
                .assemble(bytes)
                .unwrap()
                .unwrap();
            recorder
                .sample(RecordingSample::Video {
                    time,
                    format,
                    packet: VideoPacket::from_encoded(0, opening),
                    opening: true,
                })
                .unwrap();
            let mut encoder = AudioEncoder::with_layout(NonZeroU32::MIN, true, layout).unwrap();
            let mut pcm = vec![0.0; FRAMES_PER_PACKET * channels];
            for chunk in 0..30 {
                for (frame, samples) in pcm.chunks_exact_mut(channels).enumerate() {
                    for (sample, frequency) in samples
                        .iter_mut()
                        .zip([400.0, 550.0, 700.0, 100.0, 850.0, 1_000.0, 1_150.0, 1_300.0])
                    {
                        let position =
                            (chunk * FRAMES_PER_PACKET + frame) as f32 / SAMPLE_RATE as f32;
                        *sample = 0.2 * (std::f32::consts::TAU * frequency * position).sin();
                    }
                }
                let packet = encoder.encode(&pcm).unwrap();
                recorder
                    .sample(RecordingSample::Audio {
                        time: time + Duration::from_millis(chunk as u64 * 20),
                        packet,
                    })
                    .unwrap();
            }
            assert!(matches!(
                recorder.finish(Ok(())),
                RecordingStatus::Saved {
                    remote_audio: true,
                    ..
                }
            ));
            let file = fs::read(&path).unwrap();
            let config = file.windows(4).position(|word| word == b"dOps").unwrap() + 4;
            assert_eq!(file[config + 1], channels as u8);
            assert_eq!(file[config + 10], 1);
            assert_eq!(&file[config + 11..config + 11 + mapping.len()], mapping);
            if directory.is_none() {
                fs::remove_file(path).unwrap();
            }
        }
    }

    #[test]
    #[ignore = "run through scripts/run-windows-recording-checks.sh with synthetic external codec fixtures"]
    fn writes_playable_audio_video_segments_across_codec_and_resolution_changes() {
        let root = PathBuf::from(std::env::var_os("QUIETDESK_RECORDING_FIXTURE").unwrap());
        let start = Instant::now();
        let mut audio = AudioEncoder::new(NonZeroU32::MIN, false).unwrap();
        let mut recorder = Recorder::new(root.join("synthetic.mp4"), true);
        let first = VideoStreamState {
            canvas_generation: None,
            canvas_binding: None,
            width: 320,
            height: 180,
            settings: StreamSettings::new(1280, 30, 3),
        };
        let second = VideoStreamState {
            width: 640,
            height: 360,
            ..first
        };
        feed(
            &mut recorder,
            fixture(&root.join("intro.h264"), VideoCodec::H264),
            first,
            start,
            &mut audio,
            true,
        )
        .unwrap();
        feed(
            &mut recorder,
            fixture(&root.join("repeat.hevc"), VideoCodec::Hevc),
            second,
            start + Duration::from_millis(1500),
            &mut audio,
            true,
        )
        .unwrap();
        assert_eq!(
            recorder.finish(Ok(())),
            RecordingStatus::Saved {
                files: vec![root.join("synthetic.mp4"), root.join("synthetic-002.mp4")],
                remote_audio: true
            }
        );
    }

    #[test]
    #[ignore = "run with a process-scoped file-size limit through scripts/run-windows-recording-checks.sh"]
    fn filesystem_write_failure_is_reported_and_retains_completed_fragments() {
        let root = PathBuf::from(std::env::var_os("QUIETDESK_RECORDING_FIXTURE").unwrap());
        let start = Instant::now();
        let format = VideoStreamState {
            canvas_generation: None,
            canvas_binding: None,
            width: 320,
            height: 180,
            settings: StreamSettings::new(1280, 30, 3),
        };
        let mut audio = AudioEncoder::new(NonZeroU32::MIN, false).unwrap();
        let path = root.join("limited.mp4");
        let mut recorder = Recorder::new(path.clone(), false);
        let result = feed(
            &mut recorder,
            fixture(&root.join("intro.h264"), VideoCodec::H264),
            format,
            start,
            &mut audio,
            false,
        );
        let RecordingStatus::Failed { files, error } = recorder.finish(result) else {
            panic!("file-size limit did not reach the recorder")
        };
        assert!(error.contains("File too large"), "{error}");
        assert_eq!(files, vec![path]);
    }
}
