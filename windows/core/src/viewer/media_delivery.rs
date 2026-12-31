//! Receive and commit media on the viewer session's event loop. The same
//! queue orders datagram timers, decode receipts and reliable control.
use super::{
    Arc, AudioPacket, AuxiliaryEvent, AuxiliaryRole, DecodeReceipt, DeskError, Duration, FeedbackKind, Instant, MediaFeedback, MediaPath, Message, MessageKind,
    PathEvent, ReceiveEvent, Receiver, ReceivingDatagrams, Result, VideoCodec, VideoPacket, ViewerEvent, ViewerMedia, ViewerMediaEvent, ViewerPlatform,
    ViewerSession, audio,
};

impl<P: ViewerPlatform> ViewerSession<'_, P> {
    pub(super) fn auxiliary_event(&mut self, event: AuxiliaryEvent) -> Result<()> {
        if let (Some(meter), AuxiliaryEvent::Message(_, message)) = (&mut self.link, &event) {
            meter.receive(message.payload.len());
        }
        match event {
            AuxiliaryEvent::Bound(AuxiliaryRole::Video) | AuxiliaryEvent::Lost(AuxiliaryRole::Video) => {
                self.update_media(|media| media.set_video_bound(matches!(event, AuxiliaryEvent::Bound(_)), Instant::now()))
            }
            AuxiliaryEvent::Message(AuxiliaryRole::Video, message) => {
                let update =
                    self.media.as_mut().ok_or_else(|| DeskError::invalid("媒体会话尚未协商"))?.frame_on(MediaPath::Tcp, &message.payload, Instant::now());
                match update {
                    Ok(events) => self.apply_media_events(events),
                    Err(_) => {
                        self.auxiliary.close(AuxiliaryRole::Video);
                        self.update_media(|media| media.set_video_bound(false, Instant::now()))
                    }
                }
            }
            AuxiliaryEvent::Message(role, message) => {
                if !self.clipboard.as_ref().is_some_and(|copy| copy.receive(message).is_ok()) {
                    self.auxiliary.close(role);
                }
                Ok(())
            }
            _ => Ok(()),
        }
    }

    pub(super) fn datagram_event(&mut self, event: PathEvent) -> Result<()> {
        if let (Some(meter), PathEvent::Record(_, data)) = (&mut self.link, &event) {
            meter.receive(data.len());
        }
        match event {
            PathEvent::Verified => {
                let bridge = self.platform.relay_bridge();
                self.datagrams.relay_recovery = bridge.map(|bridge| bridge.media_recovery());
                if let Some(media) = self.media.as_mut() {
                    media.relay_recovery.clone_from(&self.datagrams.relay_recovery);
                }
                if let Some(secret) = self.datagrams.peer_assist_secret() {
                    if let Some(bridge) = bridge {
                        bridge.authorize(self.datagrams.peer_control.grant(secret).with_report(&self.report));
                    } else {
                        self.platform.datagram_authenticated(secret);
                    }
                }
                self.update_media(|media| media.set_udp_verified(true, Instant::now()))
            }
            PathEvent::Lost => self.lose_datagrams(self.datagrams.last_loss()),
            PathEvent::Record(crate::reliable_input::ACK, data)
                if self.datagrams.authenticated() && self.media.as_ref().is_some_and(ViewerMedia::reliable_inputs) =>
            {
                let outputs = self.reliable_inputs.acknowledge(&data[1..], Instant::now())?;
                self.send_reliable_outputs(outputs)
            }
            PathEvent::Record(6, mut data)
                if self.hello.as_ref().is_some_and(|hello| hello.independent_cursor_v1 == Some(true))
                    && self.media.as_ref().is_some_and(ViewerMedia::interactive_datagrams)
                    && self.datagrams.authenticated() =>
            {
                self.receive_cursor(Message::new(MessageKind::CursorPosition, data.split_off(1)))
            }
            PathEvent::Record(audio::DATAGRAM_KIND, data) if self.media.as_ref().is_some_and(ViewerMedia::receives_datagram_audio) => {
                let packet = AudioPacket::read_system(&data[1..], self.audio.surround_supported)?;
                if self.paused { Ok(()) } else { self.play_audio(packet) }
            }
            PathEvent::Record(kind @ (3 | 5 | 8 | 10 | crate::media::fragment::INTERLEAVED_KIND), data) => {
                let parity = matches!(kind, 8 | 10);
                if (parity || kind == crate::media::fragment::INTERLEAVED_KIND) && !self.media.as_ref().is_some_and(|media| media.accepts_fec(kind)) {
                    return Ok(());
                }
                let Some(receiver) = &mut self.udp_receiver else { return Ok(()) };
                let now = Instant::now();
                let timed = self.media.as_ref().is_some_and(ViewerMedia::timed_fragments);
                let events = if parity { receiver.frames.parity(kind, &data[1..], now) } else { receiver.frames.push_record(kind, &data[1..], now, timed) };
                match events {
                    Ok(events) => self.receive_datagrams(events),
                    Err(_) => self.lose_datagrams(crate::media::cause::INVALID_RECORD),
                }
            }
            _ => Ok(()),
        }
    }

    fn lose_datagrams(&mut self, cause: u8) -> Result<()> {
        self.flush_reliable_inputs()?;
        if cause == crate::media::cause::INVALID_RECORD {
            self.datagrams.invalid_record();
        }
        self.update_media(|media| media.update_udp(false, Instant::now(), cause))
    }

    pub(super) fn poll_datagrams(&mut self) -> Result<()> {
        let Some(receiver) = &mut self.udp_receiver else { return Ok(()) };
        let now = Instant::now();
        receiver.poll_at = now + Duration::from_millis(10);
        let rtt = self.datagrams.rtt();
        receiver.frames.set_round_trip(rtt);
        if self.media.as_ref().is_some_and(|media| media.udp_recovery_stalled(&receiver.frames, now, rtt)) {
            return self.update_media(|media| media.udp_delivery_failed(now));
        }
        let events = receiver.frames.poll(now);
        self.receive_datagrams(events)
    }

    fn sync_datagram_receiver(&mut self) {
        let stream = self.media.as_ref().filter(|media| media.frame_path() == MediaPath::Udp).and_then(ViewerMedia::receiving_stream);
        if stream != self.udp_receiver.as_ref().map(|receiver| receiver.stream) {
            self.udp_receiver = stream.map(|stream| {
                let capacity = self.media.as_ref().expect("an active datagram stream has a media session").receive_capacity();
                ReceivingDatagrams { frames: Receiver::with_capacity(stream, capacity), stream, poll_at: Instant::now() }
            });
        }
    }

    fn send_datagram_feedback(&self, feedback: &MediaFeedback) {
        let payload = feedback.message().payload;
        let mut datagram = Vec::with_capacity(1 + payload.len());
        datagram.push(4);
        datagram.extend_from_slice(&payload);
        // NACK and cumulative decode status are repeated by the receiver if the send queue is full.
        self.datagrams.send(datagram);
    }

    fn receive_datagrams(&mut self, events: Vec<ReceiveEvent>) -> Result<()> {
        for event in events {
            match event {
                ReceiveEvent::Frame(frame) => self.update_media(|media| media.assembled_frame(frame, Instant::now()))?,
                ReceiveEvent::Feedback(feedback) => {
                    self.send_datagram_feedback(&feedback);
                    if feedback.kind == FeedbackKind::Reassembled
                        && !feedback.header.is_idr
                        && let Some(quality) = &mut self.adaptive
                        && let Some(delay) = self.udp_receiver.as_ref().and_then(|rx| rx.frames.queue_delay(feedback.header))
                    {
                        quality.original_delay(feedback.header.stream, delay);
                    }
                    if let Some(media) = &mut self.media {
                        media.observe_repair(feedback.kind, Instant::now());
                    }
                    if feedback.kind == FeedbackKind::Nack
                        && let Some(quality) = &mut self.adaptive
                    {
                        quality.repair_requested(feedback.header.stream);
                    }
                    if feedback.kind == FeedbackKind::Expired {
                        return self.update_media(|media| media.udp_delivery_failed(Instant::now()));
                    }
                }
            }
        }
        Ok(())
    }

    pub(super) fn update_media(&mut self, update: impl FnOnce(&mut ViewerMedia) -> Result<Vec<ViewerMediaEvent>>) -> Result<()> {
        let media = self.media.as_mut().ok_or_else(|| DeskError::invalid("当前连接未协商媒体会话"))?;
        media.note_pong(self.datagrams.last_pong());
        let events = update(media)?;
        self.apply_media_events(events)
    }

    fn apply_media_events(&mut self, events: Vec<ViewerMediaEvent>) -> Result<()> {
        self.platform.media_receiving(self.media.as_ref().and_then(ViewerMedia::receiving_stream));
        if let Some(quality) = &mut self.adaptive {
            quality.use_stream(self.media.as_ref().and_then(ViewerMedia::quality_route), Instant::now());
        }
        self.sync_datagram_receiver();
        let mut after_commit = Vec::new();
        for event in events {
            match event {
                ViewerMediaEvent::Send(message) => {
                    if message.kind == MessageKind::MediaControl {
                        self.flush_reliable_inputs()?;
                    }
                    self.peer.send(&message)?;
                }
                ViewerMediaEvent::DatagramPrepare(record) => {
                    self.datagrams.send(record);
                }
                ViewerMediaEvent::DatagramFeedback(feedback) => {
                    self.send_datagram_feedback(&feedback);
                    if feedback.kind == FeedbackKind::Decoded
                        && let Some(receiver) = &mut self.udp_receiver
                    {
                        let ready = receiver.frames.decoded(feedback.header, Instant::now());
                        self.receive_datagrams(ready)?;
                    }
                }
                ViewerMediaEvent::Video(packet, stream, first_in_stream) => {
                    if !packet.is_key_frame()
                        && let Some(quality) = &mut self.adaptive
                    {
                        quality.received(stream, packet.avcc.len());
                    }
                    if self.accepts_packet(&packet, first_in_stream)? {
                        if let Some(meter) = &mut self.link {
                            meter.video(&packet, false);
                        }
                        self.record_video(&packet, first_in_stream)?;
                        self.platform.media_video(packet, stream, first_in_stream)?;
                    }
                }
                ViewerMediaEvent::Committed(stream) => {
                    self.datagrams.media_committed(self.media.as_ref().and_then(ViewerMedia::committed_path) == Some(MediaPath::Udp));
                    if self.cursor.commit(stream) {
                        self.platform.event(ViewerEvent::Cursor(Arc::new(self.cursor.clone())));
                    }
                    self.platform.media_committed(stream)?;
                    if let Some(receiver) = &mut self.udp_receiver {
                        after_commit = receiver.frames.committed(stream, Instant::now());
                    }
                }
            }
        }
        if self.datagrams.verified()
            && let Some(media) = self.media.as_ref().filter(|media| !media.udp_verified())
        {
            if media.lost_udp_playback() {
                self.datagrams.playback_interrupted();
            } else {
                self.datagrams.retire();
            }
        }
        if let Some(media) = &mut self.media {
            if let Some((cause, failed_probe, delay)) = self.datagrams.take_retry() {
                media.record_retry(cause, failed_probe, delay);
            }
            for observation in media.observations() {
                self.report.media(observation);
                self.platform.media_path_observation(&observation);
            }
        }
        self.receive_datagrams(after_commit)?;
        // The host must receive committed before a request that interrupts capture to change cursor mode.
        self.request_cursor()
    }

    pub(super) fn decoded(&mut self, receipt: DecodeReceipt) -> Result<()> {
        if matches!(receipt, DecodeReceipt::HevcFailed | DecodeReceipt::Av1Failed) {
            if !self.allow_advanced {
                return Ok(());
            }
            self.allow_advanced = false;
            self.awaiting_h264 = true;
            self.codec_menu(false);
            // A pending request can also carry initial cursor negotiation. Keep its
            // acknowledgement independent of the replacement quality request.
            let fallback = self.selection(self.desired)?;
            return self.send_selection(fallback, false);
        }
        self.report.video_frame(matches!(receipt, DecodeReceipt::Legacy(_)));
        if let Some(media) = &mut self.media {
            let events = media.decoded(receipt)?;
            return self.apply_media_events(events);
        }
        if let DecodeReceipt::Legacy(sequence) = receipt {
            self.peer.send(&Message::new(MessageKind::Acknowledgement, sequence.to_be_bytes().to_vec()))?;
        }
        Ok(())
    }

    pub(super) fn accepts_packet(&mut self, packet: &VideoPacket, opening: bool) -> Result<bool> {
        if self.awaiting_h264 || self.application.needs_selection() {
            return Ok(false);
        }
        // The first media keyframe can arrive before the initial settings result.
        let requested = self.pending_settings.as_ref().is_some_and(|pending| pending.selection.codec == packet.codec);
        let decodable = self.video_capabilities.decoders.iter().any(|decoder| decoder.codec == packet.codec);
        if decodable && opening && packet.is_key_frame() && packet.codec == VideoCodec::H264 && matches!(self.applied_codec, VideoCodec::Hevc | VideoCodec::Av1)
        {
            self.allow_advanced = false;
            self.applied_codec = VideoCodec::H264;
            self.finish_codec(false);
            return Ok(true);
        }
        if decodable && (packet.codec == self.applied_codec || requested) {
            return Ok(true);
        }
        Err(DeskError::invalid("视频帧使用了未协商的解码格式"))
    }
}
