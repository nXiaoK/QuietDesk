//! Per-attempt codec preference. Only confirmed choices survive a rejected
//! request. A new connection probes both ends again and starts in Auto.
use super::{Result, Selection, SessionPermission, StreamSettings, VideoCodec, ViewerPlatform, ViewerSession};
use serde::Serialize;

#[derive(Clone, Copy, Debug, Serialize)]
pub struct CodecLimit {
    pub codec: VideoCodec,
    pub maximum: StreamSettings,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CodecMenu {
    pub choices: Vec<CodecLimit>,
    pub extended: bool,
    pub selected: Option<VideoCodec>,
    pub applied: VideoCodec,
    pub pending: bool,
    pub declined: bool,
}

#[derive(Default)]
pub(super) struct Preference {
    pub(super) desired: Option<VideoCodec>,
    selected: Option<VideoCodec>,
    pending: bool,
}

impl<P: ViewerPlatform> ViewerSession<'_, P> {
    pub(super) fn specific_codec(&self, codec: VideoCodec, settings: StreamSettings) -> Option<Selection> {
        self.video_capabilities.select_codec(self.hello.as_ref()?, settings, self.allow_advanced, codec, self.scenario)
    }

    pub(super) fn codec_menu(&mut self, declined: bool) {
        let Some(hello) = self.hello.as_ref() else { return };
        if hello.live_settings != Some(true) || self.display_window.is_some() {
            return;
        }
        let maximum = StreamSettings::new(StreamSettings::NATIVE_LONGEST_EDGE, 240, 100);
        let choices = [VideoCodec::H264, VideoCodec::Hevc, VideoCodec::Av1]
            .into_iter()
            .filter_map(|codec| self.specific_codec(codec, maximum).map(|selected| CodecLimit { codec, maximum: selected.settings }))
            .collect();
        self.platform.codec_menu(CodecMenu {
            choices,
            extended: hello.extended_video_settings == Some(true),
            selected: self.codec.selected,
            applied: self.applied_codec,
            pending: self.codec.pending || self.awaiting_h264,
            declined,
        });
    }

    pub(super) fn choose_codec(&mut self, codec: Option<VideoCodec>) -> Result<()> {
        if self.hello.as_ref().is_none_or(|h| h.live_settings != Some(true))
            || self.display_window.is_some()
            || self.awaiting_h264
            || !self.permits(SessionPermission::VIEW)
            || codec.is_some_and(|value| self.specific_codec(value, self.desired).is_none())
        {
            self.codec_menu(true);
            return Ok(());
        }
        self.codec.desired = codec;
        self.codec.pending = true;
        self.quality_revision = self.quality_revision.wrapping_add(1);
        self.codec_menu(false);
        self.update_quality_ceiling()?;
        self.request_settings()
    }

    pub(super) fn finish_codec(&mut self, success: bool) {
        let requested = self.codec.pending;
        let accepted = success && self.codec.desired.is_none_or(|codec| codec == self.applied_codec);
        if requested {
            self.codec.pending = false;
            if accepted {
                self.codec.selected = self.codec.desired;
            } else {
                self.codec.desired = self.codec.selected;
            }
        }
        let invalidated = self.codec.selected.is_some_and(|codec| self.specific_codec(codec, self.desired).is_none());
        if invalidated {
            self.codec = Preference::default();
        }
        self.codec_menu(invalidated || (requested && !accepted));
    }
}
