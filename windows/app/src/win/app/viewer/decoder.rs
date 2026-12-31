//! Media Foundation transforms live on this thread. A newly decoded IDR is
//! staged separately from the last committed frame until the peer commits it.
use super::{
    Com, DecodeCommand, DecodeQueue, DecodeReceipt, DecodeTiming, DeskError, DisplayGeometry, Frame, MediaFoundation, MediaStreamId, Result, VideoCodec,
    VideoDecoder, VideoPacket, ViewerEvent, ViewerSink, WallInstant, mpsc,
};
use crate::playback::Samples;
use std::sync::{Arc, Mutex};

struct Transform {
    codec: VideoCodec,
    decoder: VideoDecoder,
    display: Option<DisplayGeometry>,
}

struct Input {
    packet: VideoPacket,
    receipt: DecodeReceipt,
    display: Option<DisplayGeometry>,
    timing: DecodeTiming,
}

struct Output<'a, S> {
    queue: &'a DecodeQueue,
    visible: Arc<Mutex<Frame>>,
    sink: Arc<S>,
    ack: mpsc::UnboundedSender<DecodeReceipt>,
    staging: Frame,
    legacy: Frame,
    candidate: Option<MediaStreamId>,
}

pub(super) fn present_opening(
    queue: &DecodeQueue,
    frame: &Mutex<Frame>,
    candidate: &mut Option<MediaStreamId>,
    output: &mut Frame,
    stream: MediaStreamId,
) -> Result<bool> {
    let mut visible = frame.lock().unwrap();
    queue
        .while_current(stream, || {
            if *candidate != Some(stream) || output.stream != Some(stream) {
                return Err(DeskError::platform("媒体流缺少已解码的首帧"));
            }
            *candidate = None;
            visible.present(output);
            Ok(())
        })
        .transpose()
        .map(|swap| swap.is_some())
}

impl<S: ViewerSink> Output<'_, S> {
    fn commit(&mut self, stream: MediaStreamId) -> Result<()> {
        if present_opening(self.queue, &self.visible, &mut self.candidate, &mut self.staging, stream)? {
            self.queue.while_current(stream, || {
                self.sink.event(ViewerEvent::MediaCommitted(stream));
                self.sink.frame_ready(Some(stream));
            });
        }
        Ok(())
    }

    fn legacy(&mut self, transform: &mut Transform, input: &Input, opening: bool) -> Result<()> {
        let _stage = crate::win::crash_report::Stage::Decode.enter();
        let mut decoded = false;
        let packet = &input.packet;
        transform.decoder.decode(&packet.decoder_bytes()?, &packet.sps, |picture| {
            decoded = true;
            self.legacy.update(picture);
            self.legacy.stream = None;
            self.legacy.codec = Some(packet.codec);
            self.legacy.display = input.display;
            let mut visible = self.visible.lock().unwrap();
            self.queue.while_open(|| {
                visible.present(&mut self.legacy);
            });
            drop(visible);
            self.queue.while_open(|| self.sink.frame_ready(None));
        })?;
        if opening && packet.codec != VideoCodec::H264 && !decoded {
            return Err(DeskError::platform("视频解码器未能输出首帧"));
        }
        self.queue.while_open(|| self.ack.send(input.receipt));
        Ok(())
    }

    fn media(&mut self, lane: &mut Media, input: &Input, opening: bool) -> Result<()> {
        let _stage = crate::win::crash_report::Stage::Decode.enter();
        let packet = &input.packet;
        let bytes = packet.decoder_bytes()?;
        let decoder = &mut lane.transform.decoder;
        let stream = lane.stream;
        // Some H.264 transforms buffer the initial IDR. Additional copies
        // occupy separate MFT timestamps but represent a single wire receipt.
        let attempts = if opening && packet.codec == VideoCodec::H264 { 3 } else { 1 };
        for _ in 0..attempts {
            if self.queue.while_current(stream, || ()).is_none() {
                return Ok(());
            }
            lane.pending.push(decoder.next_sample_time(), (input.receipt, input.timing, input.display))?;
            decoder.decode_media(&bytes, &packet.sps, |picture| {
                let Some((receipt, timing, display)) = lane.pending.complete(picture.time(), opening) else { return };
                self.staging.stream = Some(stream);
                self.staging.codec = Some(packet.codec);
                self.staging.display = display;
                self.staging.update_media(picture);
                if let Some(frame) = &mut self.staging.timing {
                    frame.decode = Some(timing);
                }
                if opening {
                    self.queue.while_current(stream, || {
                        self.candidate = Some(stream);
                        let _ = self.ack.send(receipt);
                    });
                } else {
                    let mut visible = self.visible.lock().unwrap();
                    self.queue.while_current(stream, || {
                        visible.present(&mut self.staging);
                        let _ = self.ack.send(receipt);
                    });
                    drop(visible);
                    self.queue.while_current(stream, || self.sink.frame_ready(Some(stream)));
                }
            })?;
            if !opening || self.candidate == Some(stream) {
                return Ok(());
            }
        }
        Err(DeskError::platform("视频解码器未能输出媒体关键帧"))
    }
}

struct Media {
    stream: MediaStreamId,
    transform: Transform,
    pending: Samples<(DecodeReceipt, DecodeTiming, Option<DisplayGeometry>)>,
}

pub(super) fn run<S: ViewerSink>(
    packets: &DecodeQueue,
    acknowledgements: mpsc::UnboundedSender<DecodeReceipt>,
    frame: Arc<Mutex<Frame>>,
    sink: Arc<S>,
    ready: tokio::sync::oneshot::Sender<(bool, bool, bool)>,
) -> Result<()> {
    let _com = Com::enter();
    let _media = MediaFoundation::start()?;
    let mut first_decoder = Some(VideoDecoder::new()?);
    let hevc = VideoDecoder::probe_codec(VideoCodec::Hevc, false, |_| true);
    let main10 = hevc.as_ref().and_then(|_| {
        VideoDecoder::probe_codec(VideoCodec::Hevc, true, |picture| {
            let mut rendered = Frame::default();
            // The fixture is neutral 128/1023 PQ. A range conversion or an 8-bit surface changes these codes.
            let y = u16::from_le_bytes(picture.luma.data[..2].try_into().unwrap()) >> 6;
            let uv = u16::from_le_bytes(picture.chroma.data[..2].try_into().unwrap()) >> 6;
            rendered.update(picture);
            y.abs_diff(128) <= 2
                && uv.abs_diff(514) <= 2
                && rendered.bgra.as_chunks::<4>().0.iter().all(|&[b, g, r, a]| (20..=60).contains(&b) && b.abs_diff(g) <= 6 && b.abs_diff(r) <= 6 && a == 255)
        })
    });
    let av1 = VideoDecoder::probe_codec(VideoCodec::Av1, false, |_| true);
    if ready.send((hevc.is_some(), av1.is_some(), main10.is_some())).is_err() {
        return Ok(());
    }

    let mut try_gpu = sink.accepts_gpu_frames() && std::env::var_os("QUIETDESK_DISABLE_GPU_VIEWER").is_none();
    let mut recovering = None;
    let mut output =
        Output { queue: packets, visible: frame, sink, ack: acknowledgements, staging: Frame::default(), legacy: Frame::default(), candidate: None };
    let mut legacy: Option<Transform> = None;
    let mut media: Option<Media> = None;
    let mut baseline_only = false;
    let mut create = |codec, pq, display| -> Result<Transform> {
        let decoder = match codec {
            VideoCodec::H264 => first_decoder.take().map_or_else(VideoDecoder::new, Ok)?,
            VideoCodec::Hevc | VideoCodec::Av1 => {
                let factory = if codec == VideoCodec::Av1 {
                    &av1
                } else if pq {
                    &main10
                } else {
                    &hevc
                };
                VideoDecoder::open_codec(factory.as_ref().ok_or_else(|| DeskError::platform("视频解码器不可用"))?, codec, pq)?
            }
            _ => return Err(DeskError::platform("不支持的视频解码格式")),
        };
        Ok(Transform { codec, decoder, display })
    };
    while let Some(command) = packets.recv() {
        let (input, first) = match command {
            DecodeCommand::Commit(id) => {
                output.commit(id)?;
                continue;
            }
            DecodeCommand::Packet { packet, receipt, first, display, queued, depth } => {
                let timing = DecodeTiming { queued, started: WallInstant::now(), depth };
                (Input { packet, receipt, display, timing }, first)
            }
        };
        let codec = input.packet.codec;
        if baseline_only && codec != VideoCodec::H264 {
            continue;
        }
        let profile = (!input.packet.sps.is_empty()).then(|| codec == VideoCodec::Hevc && quietdesk_core::video::hevc_sps_is_main10_pq(&input.packet.sps));
        let compatible = |t: &Transform| t.codec == codec && profile.is_none_or(|pq| t.decoder.main10_pq == pq);
        let result = (|| match input.receipt {
            DecodeReceipt::Legacy(_) => {
                let opening = legacy.as_ref().is_none_or(|t| !compatible(t) || t.display != input.display);
                if opening {
                    legacy = Some(create(codec, profile.unwrap_or(false), input.display)?);
                }
                output.legacy(legacy.as_mut().ok_or_else(|| DeskError::platform("视频解码未启动"))?, &input, opening)
            }
            DecodeReceipt::Media(id, _) => {
                if packets.while_current(id, || ()).is_none() {
                    return Ok(());
                }
                if first {
                    output.candidate = None;
                    media = None;
                    recovering = None;
                    let advanced = profile == Some(true) || (codec == VideoCodec::H264 && quietdesk_core::video::h264_sps_is_display_p3(&input.packet.sps));
                    let hardware = if try_gpu && !advanced {
                        let factory = match codec {
                            VideoCodec::Av1 => av1.as_ref(),
                            VideoCodec::Hevc => hevc.as_ref(),
                            _ => None,
                        };
                        match VideoDecoder::gpu(codec, factory) {
                            Ok(decoder) => Some(Transform { codec, decoder, display: input.display }),
                            Err(error) => {
                                log::info!("D3D11 decode unavailable: {error}");
                                try_gpu = false;
                                None
                            }
                        }
                    } else {
                        None
                    };
                    let transform = match hardware {
                        Some(transform) => transform,
                        None => create(codec, profile.unwrap_or(false), input.display)?,
                    };
                    media = Some(Media { stream: id, transform, pending: Samples::new() });
                }
                if recovering == Some(id) {
                    return Ok(());
                }
                let lane = media
                    .as_mut()
                    .filter(|lane| lane.stream == id && compatible(&lane.transform))
                    .ok_or_else(|| DeskError::invalid("媒体流未打开或格式改变"))?;
                let result = output.media(lane, &input, first);
                if first && result.is_ok() && lane.transform.decoder.gpu_bound() && output.candidate == Some(id) {
                    log::info!("D3D11 decoded opening {codec:?} frame to a GPU texture");
                }
                if let Err(error) = &result
                    && lane.transform.decoder.gpu_bound()
                {
                    // No compressed reference may be skipped. Retry the opening
                    // IDR locally or wait for a fresh stream on a running lane.
                    log::warn!("D3D11 decode retired: {error}");
                    try_gpu = false;
                    if first && output.candidate != Some(id) {
                        lane.transform = create(codec, profile.unwrap_or(false), input.display)?;
                        lane.pending = Samples::new();
                        return output.media(lane, &input, true);
                    }
                    recovering = Some(id);
                    packets.while_current(id, || output.sink.recover_decoder(input.receipt));
                    return Ok(());
                }
                result
            }
            _ => Err(DeskError::invalid("无效的视频请求")),
        })();
        if let Err(error) = result {
            let fallback = || {
                if codec == VideoCodec::H264 {
                    return Err(error);
                }
                log::warn!("{codec:?} decoding stopped: {error}");
                let failed = if codec == VideoCodec::Av1 { DecodeReceipt::Av1Failed } else { DecodeReceipt::HevcFailed };
                let _ = output.ack.send(failed);
                Ok(())
            };
            let applied = match input.receipt {
                DecodeReceipt::Media(id, _) => packets.while_current(id, fallback),
                _ => packets.while_open(fallback),
            };
            if applied.transpose()?.is_some() {
                baseline_only = true;
                legacy = legacy.filter(|t| t.codec == VideoCodec::H264);
                media = media.filter(|lane| lane.transform.codec == VideoCodec::H264);
            }
        }
    }
    Ok(())
}
