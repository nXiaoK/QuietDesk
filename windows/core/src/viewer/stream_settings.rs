//! Viewer quality transactions. Keep pending user settings, automatic rate
//! decisions and the negotiated relay ceiling on the same session.
use super::{
    DeskError, Instant, MediaPath, Message, MessageKind, Result, Selection, SessionPermission, SettingsRequest, StreamSettings, StreamSettingsRequest,
    VideoCodec, VideoScenario, ViewerMedia, ViewerPlatform, ViewerSession,
};

impl<P: ViewerPlatform> ViewerSession<'_, P> {
    pub(super) fn selection(&self, settings: StreamSettings) -> Result<Selection> {
        if let Some(selected) = self.codec.desired.and_then(|codec| self.specific_codec(codec, settings)) {
            return Ok(selected);
        }
        self.video_capabilities
            .select(self.hello.as_ref().expect("quality negotiation follows the host hello"), settings, self.allow_advanced, self.scenario)
            .ok_or_else(|| DeskError::platform("没有双方都支持的视频解码格式"))
    }

    fn relay_video_limit(&self) -> Option<i64> {
        self.adaptive.as_ref()?;
        let udp = self.media.as_ref().and_then(ViewerMedia::committed_path) == Some(MediaPath::Udp);
        let cap = self.platform.relay_video_limit(udp)?;
        let rates =
            if self.hello.as_ref()?.extended_video_settings == Some(true) { &StreamSettings::BIT_RATES[..] } else { &StreamSettings::LEGACY_BIT_RATES[..] };
        rates.iter().rev().copied().find(|&r| r <= cap)
    }

    /// Asks for the desired quality when it differs from the stream and no request is in flight.
    pub(super) fn request_settings(&mut self) -> Result<()> {
        if self.hello.as_ref().is_none_or(|hello| hello.live_settings != Some(true)) || self.pending_settings.is_some() {
            return Ok(());
        }
        let mut desired = self.selection(self.desired)?;
        if let Some(limit) = self.relay_video_limit() {
            desired.settings.megabits = desired.settings.megabits.min(limit);
        }
        if self.stream.is_some_and(|stream| stream.settings == desired.settings)
            && self.applied_codec == desired.codec
            && self.applied_main10_request == desired.main10_pq
            && !self.negotiated_preset_due
            && self.scenario == self.confirmed_quality.1
        {
            return self.finish_manual_quality(true);
        }
        let request = StreamSettingsRequest::new(desired.settings);
        self.send_settings(request, desired, false)
    }

    pub(super) fn send_selection(&mut self, selection: Selection, automatic: bool) -> Result<()> {
        self.send_settings(StreamSettingsRequest::new(selection.settings), selection, automatic)
    }

    pub(super) fn send_settings(&mut self, mut request: StreamSettingsRequest, mut selection: Selection, automatic: bool) -> Result<()> {
        // Apply the latest limit to the wire request, preserving the saved choice and adaptive ceiling.
        let limit = self.relay_video_limit();
        if let Some(cap) = limit {
            selection.settings.megabits = selection.settings.megabits.min(cap);
            request.settings = selection.settings;
        }
        let named_codec = self.hello.as_ref().is_some_and(|hello| hello.hevc_video_v1 == Some(true) || hello.av1_video_v1 == Some(true));
        request.codec =
            (named_codec && (selection.codec != VideoCodec::H264 || self.awaiting_h264 || self.applied_codec != VideoCodec::H264)).then_some(selection.codec);
        if selection.main10_pq {
            request.main10_decode_color_v1 = Some(crate::messages::VideoColorProfile::main10_pq());
        }
        if !automatic {
            self.negotiated_preset_due = false;
            request.set_preset_id(self.scenario.map(VideoScenario::id).or(self.desired_preset.as_deref()), &self.capabilities);
        }
        request.in_place_bitrate_v1 = self.adaptive.is_some().then_some(true);
        self.pending_settings = Some(SettingsRequest {
            id: request.id,
            sent: Instant::now(),
            selection,
            relay_limit: limit,
            automatic,
            quality_revision: self.quality_revision,
            cursor_request_id: request.cursor_request_id,
        });
        self.peer.send(&Message::json(MessageKind::StreamSettingsRequest, &request)?)
    }

    pub(super) fn sample_quality(&mut self) -> Result<()> {
        let stream = self.stream.expect("adaptive samples belong to a committed video stream");
        let limit = self.relay_video_limit();
        let can_view = self.permits(SessionPermission::VIEW);
        let quality = self.adaptive.as_mut().expect("only an adaptive session schedules quality samples");
        let udp_rtt = if self.datagrams.verified() && self.media.as_ref().is_some_and(|media| media.frame_path() == MediaPath::Udp) {
            Some(self.datagrams.rtt())
        } else {
            None
        };
        let ready = can_view && self.pending_settings.is_none() && self.display_request.is_none() && self.pending_pause.is_none();
        let suggested = quality.sample(stream.settings, udp_rtt, ready, Instant::now());
        if ready && let Some(megabits) = quality.limited_suggestion(stream.settings.megabits, suggested, limit) {
            let preferred = StreamSettings { megabits, ..stream.settings };
            let selection = if self.scenario.is_some() {
                Selection { settings: preferred, codec: self.applied_codec, main10_pq: self.applied_main10_request }
            } else {
                self.selection(preferred)?
            };
            if selection.settings != stream.settings || selection.codec != self.applied_codec {
                if self.scenario.is_none() {
                    self.desired = selection.settings;
                }
                log::info!("viewer adapting video bitrate: {} to {} Mbps", stream.settings.megabits, selection.settings.megabits);
                return self.send_selection(selection, true);
            }
        }
        Ok(())
    }

    pub(super) fn choose_quality(&mut self, settings: StreamSettings, preset: Option<String>, scenario: Option<VideoScenario>) -> Result<()> {
        settings.validate_control_values()?;
        if self.hello.as_ref().is_some_and(|hello| hello.live_settings != Some(true)) {
            return Ok(());
        }
        if scenario.is_some() && (self.display_window.is_some() || !self.permits(SessionPermission::VIEW)) {
            self.platform.quality_selection(self.confirmed_quality.0, self.confirmed_quality.1, false);
            return Ok(());
        }
        if self.confirm_quality {
            self.video_capabilities = self.platform.video_capabilities();
        }
        self.manual_quality |= self.confirm_quality || scenario.is_some() || self.scenario.is_some() || self.confirmed_quality.1.is_some();
        self.quality_revision = self.quality_revision.wrapping_add(1);
        self.desired = settings;
        self.desired_preset = preset;
        self.scenario = scenario;
        self.update_quality_ceiling()?;
        self.request_settings()
    }

    pub(super) fn update_quality_ceiling(&mut self) -> Result<()> {
        if self.hello.is_some() {
            let selection = self.selection(self.desired)?;
            if let Some(adaptive) = &mut self.adaptive {
                adaptive.choose(selection.settings.megabits, Instant::now());
            }
        }
        Ok(())
    }

    pub(super) fn finish_manual_quality(&mut self, succeeded: bool) -> Result<()> {
        self.finish_codec(succeeded);
        if succeeded {
            self.confirmed_quality = (self.desired, self.scenario);
        } else if self.manual_quality {
            (self.desired, self.scenario) = self.confirmed_quality;
            self.desired_preset = None;
            self.update_quality_ceiling()?;
        }
        if std::mem::take(&mut self.manual_quality) {
            self.platform.quality_selection(self.confirmed_quality.0, self.confirmed_quality.1, succeeded);
        }
        Ok(())
    }
}
