//! JSON control messages. Field names and optionality follow `Sources/QuietDeskCore`; a field the other
//! side does not know is ignored there, and a field missing here keeps the older behaviour.

use crate::capabilities::{SessionCapabilities, SessionCapability};
use crate::display::{self, RemoteDisplayInfo};
use crate::error::{DeskError, Result};
use crate::media::MediaStreamId;
use crate::session_permissions::SessionPermission;
use crate::wire;
use serde::{Deserialize, Serialize};
use unicode_segmentation::UnicodeSegmentation;
use uuid::Uuid;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StreamSettings {
    pub longest_edge: i64,
    pub frames_per_second: i64,
    pub megabits: i64,
}

impl StreamSettings {
    pub const LEGACY_LONGEST_EDGES: [i64; 4] = [1280, 1920, 2560, 3840];
    pub const NATIVE_LONGEST_EDGE: i64 = 8192;
    pub const FRAME_RATES: [i64; 10] = [10, 15, 30, 60, 75, 90, 120, 144, 165, 240];
    pub const LEGACY_BIT_RATES: [i64; 6] = [1, 2, 3, 5, 8, 12];
    pub const BIT_RATES: [i64; 18] = [1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 25, 30, 40, 50, 60, 80, 100];
    pub const MAXIMUM_PIXELS: usize = 36_000_000;

    pub const fn new(longest_edge: i64, frames_per_second: i64, megabits: i64) -> Self {
        Self { longest_edge, frames_per_second, megabits }
    }

    /// Values a stream settings request or result may carry.
    pub fn validate_control_values(&self) -> Result<()> {
        let edge = Self::LEGACY_LONGEST_EDGES.contains(&self.longest_edge) || self.longest_edge == Self::NATIVE_LONGEST_EDGE;
        if edge && Self::FRAME_RATES.contains(&self.frames_per_second) && Self::BIT_RATES.contains(&self.megabits) {
            Ok(())
        } else {
            Err(DeskError::invalid("不支持的画质参数"))
        }
    }

    /// The values every released viewer accepts in `Hello.settings`.
    pub fn legacy_compatible(&self) -> Self {
        Self::new(self.longest_edge.min(3840), self.frames_per_second.min(30), self.megabits.min(12))
    }

    pub fn extended_compatible(&self) -> Self {
        Self::new(self.longest_edge, self.frames_per_second.min(30), self.megabits.min(30))
    }

    pub fn high_refresh_compatible(&self) -> Self {
        Self::new(self.longest_edge, self.frames_per_second.min(60), self.megabits)
    }

    /// Lowers each value to the nearest allowed value that does not exceed `limit`.
    pub fn limited_to(&self, limit: &Self) -> Self {
        fn cap(value: i64, limit: i64, allowed: &[i64]) -> i64 {
            let ceiling = value.min(limit);
            allowed.iter().copied().filter(|candidate| *candidate <= ceiling).max().unwrap_or(allowed[0])
        }
        let mut edges = Self::LEGACY_LONGEST_EDGES.to_vec();
        edges.push(Self::NATIVE_LONGEST_EDGE);
        Self::new(
            cap(self.longest_edge, limit.longest_edge, &edges),
            cap(self.frames_per_second, limit.frames_per_second, &Self::FRAME_RATES),
            cap(self.megabits, limit.megabits, &Self::BIT_RATES),
        )
    }

    /// The encoded size for a source of `width` by `height`: never enlarged, even on both axes.
    pub fn dimensions(&self, width: u32, height: u32) -> (u32, u32) {
        let (source_width, source_height) = (f64::from(width.max(1)), f64::from(height.max(1)));
        let edge = self.longest_edge.min(Self::NATIVE_LONGEST_EDGE) as f64;
        let scale = 1f64.min(edge / source_width.max(source_height)).min((Self::MAXIMUM_PIXELS as f64 / (source_width * source_height)).sqrt());
        let even = |value: u32| (((f64::from(value) * scale) as u32) / 2 * 2).max(2);
        (even(width), even(height))
    }

    pub fn summary(&self) -> String {
        let edge = if self.longest_edge == Self::NATIVE_LONGEST_EDGE { "原分辨率".to_string() } else { self.longest_edge.to_string() };
        format!("{edge} / {} fps / {} Mbps", self.frames_per_second, self.megabits)
    }
}

/// The first message of a session, sent by the host once it knows the size it will encode.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Hello {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub capability_negotiation_v1: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub application_only_v1: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub application_input_actions_v1: Option<bool>,
    pub version: i64,
    pub name: String,
    #[serde(rename = "deviceID", default, with = "uuid::serde::hyphenated::option", skip_serializing_if = "Option::is_none")]
    pub device_id: Option<Uuid>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device_identity_exchange: Option<bool>,
    pub width: i64,
    pub height: i64,
    pub settings: StreamSettings,
    pub can_control: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_actions: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clipboard_sync: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remote_audio_v1: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub physical_file_paste_v1: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relative_mouse_v1: Option<bool>,
    /// A pause may keep keyboard and pointer input while picture and sound stop.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input_only_v1: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub trackpad_gestures_v1: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_settings: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub control_status_updates: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub extended_video_settings: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preferred_settings: Option<StreamSettings>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub high_refresh_video_settings: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preferred_high_refresh_settings: Option<StreamSettings>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub higher_frame_rate_video_v1: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hevc_video_v1: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub main10_encode_color_v1: Option<VideoColorProfile>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub av1_video_v1: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub maximum_video_settings: Option<StreamSettings>,
    #[serde(rename = "adaptiveVideoV1", default, skip_serializing_if = "Option::is_none")]
    pub adaptive_video_v1: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_pause: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub media_transport_v1: Option<bool>,
    #[serde(rename = "independentCursorV1", default, skip_serializing_if = "Option::is_none")]
    pub independent_cursor_v1: Option<bool>,
    #[serde(rename = "relayTransportV1", default, skip_serializing_if = "Option::is_none")]
    pub relay_transport_v1: Option<bool>,
    #[serde(rename = "relayDeviceID", default, with = "uuid::serde::hyphenated::option", skip_serializing_if = "Option::is_none")]
    pub relay_device_id: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_termination_v1: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub initial_stream_negotiation_v1: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub initial_cursor_negotiation_v1: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub display_switching_v1: Option<bool>,
    #[serde(rename = "displayWindowsV1", skip_serializing_if = "Option::is_none")]
    pub display_windows_v1: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub displays: Option<Vec<RemoteDisplayInfo>>,
    #[serde(rename = "selectedDisplayID", skip_serializing_if = "Option::is_none")]
    pub selected_display_id: Option<u32>,
    #[serde(rename = "typeTextV1", default, skip_serializing_if = "Option::is_none")]
    pub type_text_v1: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_effects: Option<bool>,
    #[serde(rename = "sessionLockV1", default, skip_serializing_if = "Option::is_none")]
    pub session_lock_v1: Option<bool>,
    #[serde(rename = "displayDimmingV1", default, skip_serializing_if = "Option::is_none")]
    pub display_dimming_v1: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub built_in_display_dimmable: Option<bool>,
    #[serde(rename = "sessionUnlockV1", default, skip_serializing_if = "Option::is_none")]
    pub session_unlock_v1: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub screen_locked: Option<bool>,
    #[serde(rename = "desktopActionsV1", default, skip_serializing_if = "Option::is_none")]
    pub desktop_actions_v1: Option<bool>,
    #[serde(rename = "showDesktopV1", default, skip_serializing_if = "Option::is_none")]
    pub show_desktop_v1: Option<bool>,
    #[serde(rename = "lockScreenActionV1", default, skip_serializing_if = "Option::is_none")]
    pub lock_screen_action_v1: Option<bool>,
    #[serde(rename = "restartSystemV1", default, skip_serializing_if = "Option::is_none")]
    pub restart_system_v1: Option<bool>,
    #[serde(rename = "shutDownSystemV1", default, skip_serializing_if = "Option::is_none")]
    pub shut_down_system_v1: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_platform: Option<String>,
}

/// A label and identifier supplied by a peer after the pairing handshake.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceIdentity {
    #[serde(with = "uuid::serde::hyphenated")]
    pub id: Uuid,
    pub name: String,
}

pub fn device_display_name(name: &str) -> String {
    let separator =
        |c: char| c.is_control() || c.is_whitespace() || matches!(c, '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}');
    let single_line = name.split(separator).filter(|word| !word.is_empty()).collect::<Vec<_>>().join(" ");
    let label = single_line.graphemes(true).take(80).collect::<String>();
    if label.is_empty() { "未命名设备".into() } else { label.trim_end().into() }
}

impl DeviceIdentity {
    pub(crate) fn message(&self) -> Result<wire::Message> {
        let mut identity = Self { id: self.id, name: device_display_name(&self.name) };
        let message = wire::Message::json(wire::MessageKind::DeviceIdentity, &identity)?;
        if message.payload.len() <= wire::MAXIMUM_CONTROL_BYTES {
            return Ok(message);
        }
        // A single grapheme can contain an arbitrary number of combining characters.
        identity.name = device_display_name("");
        wire::Message::json(wire::MessageKind::DeviceIdentity, &identity)
    }
}

impl Hello {
    pub fn supports_application_input_actions(&self) -> bool {
        self.application_input_actions_v1 == Some(true) && self.host_platform.as_deref() == Some("macos") && self.capability_negotiation_v1 == Some(true)
    }

    pub fn supports_input_actions(&self) -> bool {
        self.input_actions == Some(true) || (self.application_only_v1 == Some(true) && self.supports_application_input_actions())
    }

    pub fn announce_capabilities(mut self) -> Result<(wire::Message, bool)> {
        self.capability_negotiation_v1 = Some(true);
        let mut extended = wire::Message::json(wire::MessageKind::Hello, &self)?;
        if extended.payload.len() > wire::MAXIMUM_CONTROL_BYTES && self.maximum_video_settings.take().is_some() {
            extended = wire::Message::json(wire::MessageKind::Hello, &self)?;
        }
        if extended.payload.len() <= wire::MAXIMUM_CONTROL_BYTES {
            return Ok((extended, true));
        }
        self.capability_negotiation_v1 = None;
        Ok((wire::Message::json(wire::MessageKind::Hello, &self)?, false))
    }

    pub fn validate(&self) -> Result<()> {
        let size = (2..=8192).contains(&self.width) && (2..=8192).contains(&self.height) && self.width * self.height <= StreamSettings::MAXIMUM_PIXELS as i64;
        if self.version != wire::VERSION || !size || !(1..=60).contains(&self.settings.frames_per_second) || !(1..=30).contains(&self.settings.megabits) {
            return Err(DeskError::invalid("远端版本或画面参数不兼容"));
        }
        if self.application_only_v1 == Some(true)
            && (self.host_platform.as_deref() != Some("macos")
                || self.media_transport_v1 != Some(true)
                || self.capability_negotiation_v1 != Some(true)
                || self.displays.is_some()
                || self.selected_display_id.is_some()
                || [
                    self.display_switching_v1,
                    self.display_windows_v1,
                    self.desktop_actions_v1,
                    self.input_only_v1,
                    self.input_actions,
                    self.clipboard_sync,
                    self.session_unlock_v1,
                    self.session_effects,
                    self.remote_audio_v1,
                    self.session_lock_v1,
                    self.relative_mouse_v1,
                ]
                .contains(&Some(true)))
        {
            return Err(DeskError::invalid("仅应用会话声明无效"));
        }
        if let Some(limit) = self.maximum_video_settings {
            limit.validate_control_values()?;
        }
        for preferred in [
            self.preferred_settings.filter(|_| self.extended_video_settings == Some(true)),
            self.preferred_high_refresh_settings.filter(|_| self.high_refresh_video_settings == Some(true)),
        ]
        .into_iter()
        .flatten()
        {
            preferred.validate_control_values()?;
            if preferred.frames_per_second > 60 {
                return Err(DeskError::invalid("兼容画质字段的帧率不能超过 60 fps"));
            }
        }
        if let Some(displays) = &self.displays {
            display::validate_list(displays, self.selected_display_id)?;
        } else if self.selected_display_id == Some(0) {
            return Err(DeskError::invalid("远端当前共享显示器标识无效"));
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ControlStatus {
    pub can_control: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VideoStreamState {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub canvas_generation: Option<std::num::NonZeroU32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub canvas_binding: Option<MediaStreamId>,
    pub settings: StreamSettings,
    pub width: i64,
    pub height: i64,
}

impl VideoStreamState {
    pub fn validate(&self) -> Result<()> {
        self.settings.validate_control_values()?;
        if self
            .canvas_binding
            .is_some_and(|binding| self.canvas_generation.is_none() || binding.transport_epoch == 0 || binding.codec_epoch == 0 || binding.session_id.is_nil())
        {
            return Err(DeskError::invalid("画布的媒体流绑定无效"));
        }
        let even = |value: i64| (2..=8192).contains(&value) && value % 2 == 0;
        if even(self.width) && even(self.height) && self.width * self.height <= StreamSettings::MAXIMUM_PIXELS as i64 {
            Ok(())
        } else {
            Err(DeskError::invalid("画质回复的分辨率无效"))
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum VideoCodec {
    H264,
    Hevc,
    Av1,
    #[serde(other)]
    Unknown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ChromaSubsampling {
    Yuv420,
    Yuv444,
    #[serde(other)]
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VideoColorProfile {
    pub primaries: String,
    pub transfer: String,
    pub matrix: String,
    pub range: String,
    pub bit_depth: u8,
}

impl VideoColorProfile {
    pub fn main10_pq() -> Self {
        Self { primaries: "p3-d65".into(), transfer: "pq".into(), matrix: "bt709".into(), range: "full".into(), bit_depth: 10 }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StreamSettingsRequest {
    pub id: Uuid,
    pub settings: StreamSettings,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub codec: Option<VideoCodec>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chroma_subsampling: Option<ChromaSubsampling>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub main10_decode_color_v1: Option<VideoColorProfile>,
    #[serde(rename = "cursorRequestID", default, skip_serializing_if = "Option::is_none")]
    pub cursor_request_id: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub independent_cursor: Option<bool>,
    #[serde(rename = "inPlaceBitrateV1", default, skip_serializing_if = "Option::is_none")]
    pub in_place_bitrate_v1: Option<bool>,
    #[serde(rename = "presetID", default, skip_serializing_if = "Option::is_none")]
    preset_id: Option<String>,
}

impl StreamSettingsRequest {
    pub fn new(settings: StreamSettings) -> Self {
        Self {
            id: Uuid::new_v4(),
            settings,
            codec: None,
            chroma_subsampling: None,
            main10_decode_color_v1: None,
            cursor_request_id: None,
            independent_cursor: None,
            in_place_bitrate_v1: None,
            preset_id: None,
        }
    }

    /// Tag a request with its selected preset. The concrete settings remain authoritative.
    pub fn set_preset_id(&mut self, id: Option<&str>, capabilities: &SessionCapabilities) {
        self.preset_id = Self::preset_identifier(id, capabilities).map(str::to_owned);
    }

    pub fn negotiated_preset_id(&self, capabilities: &SessionCapabilities) -> Option<&str> {
        Self::preset_identifier(self.preset_id.as_deref(), capabilities)
    }

    fn preset_identifier<'a>(id: Option<&'a str>, capabilities: &SessionCapabilities) -> Option<&'a str> {
        id.filter(|id| {
            capabilities.supports(SessionCapability::QualityPreset)
                && (1..=64).contains(&id.len())
                && id.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.'))
        })
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StreamSettingsResult {
    pub id: Uuid,
    pub state: VideoStreamState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// Echoed only to a request that named a codec; missing means H.264.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub codec: Option<VideoCodec>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chroma_subsampling: Option<ChromaSubsampling>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub restarts_stream: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionPauseRequest {
    pub id: Uuid,
    pub paused: bool,
    /// Sent only to hosts that advertise `inputOnlyV1`: pause picture and sound but keep accepting input.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keep_input: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionPauseResult {
    pub id: Uuid,
    pub paused: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TerminationOperation {
    Subscribe,
    Ended,
}

/// A host that advertised `sessionTerminationV1` tells a subscribed viewer when its user ends the session.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionTermination {
    pub operation: TerminationOperation,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub desktop: Option<DesktopWait>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DesktopWait {
    Locked,
    Protected,
    SignedOut,
    SessionChanged,
    SystemEnding,
    Suspended,
    Resumed,
    #[serde(other)]
    Unavailable,
}

impl DesktopWait {
    pub fn message(self) -> &'static str {
        match self {
            Self::Locked => "等待现场用户解锁被控端后重新连接",
            Self::Protected => "等待现场用户完成系统批准或返回普通 Windows 桌面后重新连接",
            Self::SignedOut => "被控端用户正在注销，等待登录后重新授权",
            Self::SessionChanged => "被控端已切换登录会话，请返回原会话后重新连接",
            Self::SystemEnding => "Windows 正在结束系统会话，等待系统恢复后重新连接",
            Self::Suspended => "Windows 正在休眠，等待唤醒后重新连接",
            Self::Resumed => "Windows 已从休眠恢复，请重新连接并验证授权",
            Self::Unavailable => "无法确认被控端桌面状态，等待现场用户检查后重新连接",
        }
    }
}

pub const HOST_ENDED_REASON: &str = "被控端已结束本次连接";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum InputKind {
    Move,
    Drag,
    Down,
    Up,
    Scroll,
    Magnify,
    Rotate,
    SmartMagnify,
    KeyDown,
    KeyUp,
    Flags,
    SwitchInputSource,
    ToggleCapsLock,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InputAction {
    SwitchInputSource,
    ToggleCapsLock,
}

impl InputAction {
    pub fn remote_input(self) -> RemoteInput {
        let mut input = RemoteInput::new(match self {
            Self::SwitchInputSource => InputKind::SwitchInputSource,
            Self::ToggleCapsLock => InputKind::ToggleCapsLock,
        });
        input.independent_caps_lock = Some(true);
        input
    }
}

impl InputKind {
    pub(crate) fn is_gesture(self) -> bool {
        matches!(self, Self::Magnify | Self::Rotate | Self::SmartMagnify)
    }

    pub(crate) fn is_pointer(self) -> bool {
        matches!(self, Self::Move | Self::Drag | Self::Down | Self::Up | Self::Scroll) || self.is_gesture()
    }

    pub fn action(self) -> Option<InputAction> {
        match self {
            Self::SwitchInputSource => Some(InputAction::SwitchInputSource),
            Self::ToggleCapsLock => Some(InputAction::ToggleCapsLock),
            _ => None,
        }
    }
}

macro_rules! wire_phase {
    ($name:ident { $($variant:ident = $code:literal),+ }) => {
        #[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
        #[serde(try_from = "u8", into = "u8")]
        #[repr(u8)]
        pub enum $name { $($variant = $code),+ }

        impl From<$name> for u8 {
            fn from(phase: $name) -> Self { phase as u8 }
        }

        impl TryFrom<u8> for $name {
            type Error = &'static str;
            fn try_from(value: u8) -> std::result::Result<Self, Self::Error> {
                match value {
                    $($code => Ok(Self::$variant),)+
                    _ => Err("远端触控板阶段无效"),
                }
            }
        }
    };
}

wire_phase!(ScrollPhase { Began = 1, Changed = 2, Ended = 4, Cancelled = 8, MayBegin = 128 });
wire_phase!(MomentumPhase { Began = 1, Changed = 2, Ended = 3 });

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum TrackpadGesture {
    Magnify(f64),
    Rotate(f64),
    SmartMagnify,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InputFeedback {
    pub message: String,
    pub caps_locked: bool,
}

/// One pointer or keyboard event. Positions are fractions of the shared display, key codes are macOS
/// virtual key codes and `flags` are `NSEvent.ModifierFlags` bits, whichever platform sends them.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteInput {
    pub kind: InputKind,
    pub x: f64,
    pub y: f64,
    pub button: i64,
    pub key_code: u16,
    pub flags: u64,
    pub delta_x: f64,
    pub delta_y: f64,
    pub clicks: i64,
    pub is_repeat: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub independent_caps_lock: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relative_mouse: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pointer_delta_x: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pointer_delta_y: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pointer_sequence: Option<u64>,
    /// Line deltas of a wheel without precise deltas; `delta_x`/`delta_y` then carry the pixel equivalent.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line_delta_x: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line_delta_y: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scroll_phase: Option<ScrollPhase>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub momentum_phase: Option<MomentumPhase>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub magnification: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rotation: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub gesture_phase: Option<ScrollPhase>,
}

impl RemoteInput {
    pub const MAXIMUM_LINE_DELTA: f64 = 250.0;
    pub const MAXIMUM_PIXEL_DELTA: f64 = 3000.0;
    pub const MAXIMUM_POINTER_DELTA: f64 = 10_000.0;
    pub const MAXIMUM_MAGNIFICATION: f64 = 10.0;
    pub const MAXIMUM_ROTATION: f64 = 3600.0;
    pub const MAXIMUM_BUTTON: i64 = 31;
    pub const MAXIMUM_KEY_CODE: u16 = 127;

    pub fn new(kind: InputKind) -> Self {
        Self {
            kind,
            x: 0.0,
            y: 0.0,
            button: 0,
            key_code: 0,
            flags: 0,
            delta_x: 0.0,
            delta_y: 0.0,
            clicks: 1,
            is_repeat: false,
            independent_caps_lock: None,
            relative_mouse: None,
            pointer_delta_x: None,
            pointer_delta_y: None,
            pointer_sequence: None,
            line_delta_x: None,
            line_delta_y: None,
            scroll_phase: None,
            momentum_phase: None,
            magnification: None,
            rotation: None,
            gesture_phase: None,
        }
    }

    pub(crate) fn is_sequenced_motion(&self) -> bool {
        matches!(self.kind, InputKind::Move | InputKind::Drag) && self.pointer_sequence.is_some()
    }

    /// Use the host's current pointer instead of a normalized picture position.
    pub fn at_current_pointer(mut self) -> Self {
        self.x = 0.5;
        self.y = 0.5;
        self.relative_mouse = Some(true);
        self
    }

    pub fn validate(&self) -> Result<()> {
        let unit = |value: f64| value.is_finite() && (0.0..=1.0).contains(&value);
        let bounded = |value: f64, limit: f64| value.is_finite() && value.abs() <= limit;
        let motion = matches!(self.kind, InputKind::Move | InputKind::Drag);
        if self.pointer_sequence == Some(0) || (!self.kind.is_pointer() && (self.pointer_sequence.is_some() || self.relative_mouse.is_some())) {
            return Err(DeskError::invalid("远端指针参数无效"));
        }
        let valid_delta = match (self.pointer_delta_x, self.pointer_delta_y) {
            (None, None) => !motion || self.relative_mouse != Some(true),
            (Some(x), Some(y)) => motion && bounded(x, Self::MAXIMUM_POINTER_DELTA) && bounded(y, Self::MAXIMUM_POINTER_DELTA),
            _ => false,
        };
        if !valid_delta {
            return Err(DeskError::invalid("远端指针增量参数无效"));
        }
        let phased_scroll = self.scroll_phase.is_some() || self.momentum_phase.is_some();
        let scroll = match (self.line_delta_x, self.line_delta_y) {
            (None, None) => !phased_scroll || self.kind == InputKind::Scroll,
            (Some(x), Some(y)) => {
                self.kind == InputKind::Scroll && !phased_scroll && bounded(x, Self::MAXIMUM_LINE_DELTA) && bounded(y, Self::MAXIMUM_LINE_DELTA)
            }
            _ => false,
        };
        let gesture = match (self.kind, self.magnification, self.rotation) {
            (InputKind::Magnify, Some(v), None) => bounded(v, Self::MAXIMUM_MAGNIFICATION),
            (InputKind::Rotate, None, Some(v)) => bounded(v, Self::MAXIMUM_ROTATION),
            (InputKind::SmartMagnify, None, None) => true,
            (kind, None, None) => !kind.is_gesture() && self.gesture_phase.is_none(),
            _ => false,
        };
        if unit(self.x)
            && unit(self.y)
            && (0..=Self::MAXIMUM_BUTTON).contains(&self.button)
            && self.key_code <= Self::MAXIMUM_KEY_CODE
            && (0..=3).contains(&self.clicks)
            && bounded(self.delta_x, Self::MAXIMUM_PIXEL_DELTA)
            && bounded(self.delta_y, Self::MAXIMUM_PIXEL_DELTA)
            && scroll
            && gesture
        {
            Ok(())
        } else {
            Err(DeskError::invalid("远端输入参数无效"))
        }
    }
}

/// Simulated keystroke text payload (`MessageKind::TypeTextRequest`), matching `RemoteTextTyping.swift`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TypeTextRequest {
    #[serde(with = "uuid::serde::hyphenated")]
    pub id: Uuid,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub text: String,
    #[serde(default, skip_serializing_if = "is_false")]
    pub submit_return: bool,
    #[serde(default, skip_serializing_if = "is_false")]
    pub cancel: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub application_epoch: Option<Uuid>,
}

fn is_false(value: &bool) -> bool {
    !*value
}

impl TypeTextRequest {
    pub const MAXIMUM_CHARACTER_COUNT: usize = 512;
    pub const MAXIMUM_UTF8_BYTES: usize = 2048;

    pub fn new(text: &str, submit_return: bool) -> Result<Self> {
        let normalized = text.replace("\r\n", "\n").replace('\r', "\n");
        Self::validate_text(&normalized)?;
        Ok(Self { id: Uuid::new_v4(), text: normalized, submit_return, cancel: false, application_epoch: None })
    }

    pub fn cancel(id: Uuid) -> Self {
        Self { id, text: String::new(), submit_return: false, cancel: true, application_epoch: None }
    }

    pub fn validate(&self) -> Result<()> {
        if self.cancel {
            if self.text.is_empty() && !self.submit_return { Ok(()) } else { Err(DeskError::invalid("取消模拟键入请求字段无效")) }
        } else {
            Self::validate_text(&self.text)
        }
    }

    pub fn validate_text(normalized: &str) -> Result<()> {
        if normalized.is_empty() {
            return Err(DeskError::invalid("要模拟键入的文字不能为空"));
        }
        if normalized.len() > Self::MAXIMUM_UTF8_BYTES || normalized.chars().count() > Self::MAXIMUM_CHARACTER_COUNT {
            return Err(DeskError::invalid("模拟键入单次最多支持 512 个字符（不超过 2048 字节）"));
        }
        for ch in normalized.chars() {
            if ch == '\n' || ch == '\t' {
                continue;
            }
            let forbidden = ch.is_control()
                || matches!(
                    ch,
                    '\u{00AD}'
                        | '\u{061C}'
                        | '\u{180E}'
                        | '\u{200B}'..='\u{200F}'
                        | '\u{2028}'..='\u{202F}'
                        | '\u{2060}'..='\u{206F}'
                        | '\u{FEFF}'
                        | '\u{FFF9}'..='\u{FFFB}'
                );
            if forbidden {
                return Err(DeskError::invalid("模拟键入内容包含不允许的控制字符或不可见格式符"));
            }
        }
        Ok(())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TypeTextResult {
    #[serde(with = "uuid::serde::hyphenated")]
    pub id: Uuid,
    pub typed_count: usize,
    #[serde(default)]
    pub cancelled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

impl TypeTextResult {
    pub fn validate(&self) -> Result<()> {
        if self.typed_count > TypeTextRequest::MAXIMUM_CHARACTER_COUNT {
            return Err(DeskError::invalid("模拟键入结果计数超出范围"));
        }
        if let Some(err) = &self.error
            && (err.is_empty() || err.chars().count() > 240)
        {
            return Err(DeskError::invalid("模拟键入错误说明长度无效"));
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionEffectsState {
    pub muted: bool,
    pub privacy: bool,
    #[serde(default)]
    pub lock_on_disconnect: bool,
    #[serde(default)]
    pub dim_built_in_display: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionEffectsRequest {
    #[serde(with = "uuid::serde::hyphenated")]
    pub id: Uuid,
    pub state: SessionEffectsState,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionEffectsResult {
    #[serde(default, with = "uuid::serde::hyphenated::option", skip_serializing_if = "Option::is_none")]
    pub id: Option<Uuid>,
    pub state: SessionEffectsState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionUnlockRequest {
    #[serde(with = "uuid::serde::hyphenated")]
    pub id: Uuid,
    pub password: String,
}

impl SessionUnlockRequest {
    pub const MAXIMUM_PASSWORD_LENGTH: usize = 128;

    pub fn new(password: &str) -> Result<Self> {
        Self::validate_password(password)?;
        Ok(Self { id: Uuid::new_v4(), password: password.to_owned() })
    }

    pub fn validate_password(password: &str) -> Result<()> {
        if password.is_empty() || password.chars().count() > Self::MAXIMUM_PASSWORD_LENGTH {
            return Err(DeskError::invalid("锁屏密码为空或超过 128 个字符"));
        }
        let has_control = password.chars().any(|c| {
            c.is_control()
                || matches!(
                    c,
                    '\u{00AD}'
                        | '\u{061C}'
                        | '\u{180E}'
                        | '\u{200B}'..='\u{200F}'
                        | '\u{2028}'..='\u{202F}'
                        | '\u{2060}'..='\u{206F}'
                        | '\u{FEFF}'
                        | '\u{FFF9}'..='\u{FFFB}'
                )
        });
        if has_control {
            return Err(DeskError::invalid("锁屏密码含有不允许的控制字符或格式符"));
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionUnlockOutcome {
    Unlocked,
    NotLocked,
    Failed,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionUnlockResult {
    #[serde(with = "uuid::serde::hyphenated")]
    pub id: Uuid,
    pub outcome: SessionUnlockOutcome,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RemoteDesktopAction {
    PreviousSpace,
    NextSpace,
    MissionControl,
    ShowDesktop,
    LockScreen,
    RestartSystem,
    ShutDownSystem,
}

impl RemoteDesktopAction {
    pub fn is_power_action(self) -> bool {
        matches!(self, Self::LockScreen | Self::RestartSystem | Self::ShutDownSystem)
    }

    pub fn required_session_permissions(self) -> SessionPermission {
        if self.is_power_action() { SessionPermission::INPUT | SessionPermission::POWER } else { SessionPermission::INPUT }
    }

    pub fn supported_by(self, hello: &Hello) -> bool {
        if hello.desktop_actions_v1 != Some(true) {
            return false;
        }
        match self {
            Self::PreviousSpace | Self::NextSpace | Self::MissionControl => true,
            Self::ShowDesktop => hello.show_desktop_v1 == Some(true),
            Self::LockScreen => hello.lock_screen_action_v1 == Some(true),
            Self::RestartSystem => hello.restart_system_v1 == Some(true),
            Self::ShutDownSystem => hello.shut_down_system_v1 == Some(true),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DesktopActionRequest {
    #[serde(with = "uuid::serde::hyphenated")]
    pub id: Uuid,
    pub action: RemoteDesktopAction,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DesktopPowerOutcome {
    Submitted,
    Denied,
    Failed,
    #[serde(other)]
    Unconfirmed,
}

impl DesktopPowerOutcome {
    pub(crate) fn fallback_error(self) -> Option<&'static str> {
        match self {
            Self::Submitted => None,
            Self::Denied => Some("被控端拒绝电源操作"),
            Self::Failed => Some("电源操作提交失败"),
            Self::Unconfirmed => Some("电源操作提交结果未确认"),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DesktopActionResult {
    #[serde(with = "uuid::serde::hyphenated")]
    pub id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    power_outcome: Option<DesktopPowerOutcome>,
}

impl DesktopActionResult {
    pub fn new(id: Uuid, error: Option<String>) -> Self {
        Self { id, error, power_outcome: None }
    }

    pub fn power_outcome(&self) -> Option<DesktopPowerOutcome> {
        self.power_outcome
    }

    pub(crate) fn local_power_result(id: Uuid, outcome: DesktopPowerOutcome, error: Option<String>) -> Self {
        Self { id, error: error.or_else(|| outcome.fallback_error().map(str::to_owned)), power_outcome: Some(outcome) }
    }

    pub fn for_power_action(request: &DesktopActionRequest, outcome: DesktopPowerOutcome, error: Option<String>, capabilities: &SessionCapabilities) -> Self {
        let is_power = request.action.is_power_action();
        let fallback = if is_power { outcome.fallback_error() } else { None };
        Self {
            id: request.id,
            error: error.or_else(|| fallback.map(str::to_owned)),
            power_outcome: (is_power && capabilities.supports(SessionCapability::PowerActionOutcome)).then_some(outcome),
        }
    }

    pub fn negotiated_power_outcome(&self, request: &DesktopActionRequest, capabilities: &SessionCapabilities) -> Option<DesktopPowerOutcome> {
        if self.id != request.id || !request.action.is_power_action() || !capabilities.supports(SessionCapability::PowerActionOutcome) {
            return None;
        }
        match self.power_outcome {
            Some(DesktopPowerOutcome::Submitted) if self.error.is_some() => Some(DesktopPowerOutcome::Unconfirmed),
            outcome => outcome,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dimensions_match_the_macos_rounding() {
        // (longest edge, source width, source height, width, height) as StreamSettings.dimensions computes them in Swift.
        let expected = [
            (1920, 3840, 2160, 1920, 1080),
            (1920, 2560, 1440, 1920, 1080),
            (1920, 1366, 768, 1366, 768),
            (1920, 1367, 769, 1366, 768),
            (1280, 3024, 1964, 1280, 830),
            (8192, 8192, 8192, 6000, 6000),
            (2560, 3456, 2234, 2560, 1654),
            (1920, 5120, 2880, 1920, 1080),
            (3840, 5120, 1440, 3840, 1080),
            (1280, 1920, 1200, 1280, 800),
            (2560, 3840, 2400, 2560, 1600),
            (1920, 3440, 1440, 1920, 802),
            (1920, 1080, 1920, 1080, 1920),
            (1280, 2880, 1800, 1280, 800),
            (1920, 3024, 1964, 1920, 1246),
            (2560, 3024, 1964, 2560, 1662),
            (1280, 3456, 2234, 1280, 826),
            (1920, 2880, 1864, 1920, 1242),
        ];
        for (edge, source_width, source_height, width, height) in expected {
            assert_eq!(StreamSettings::new(edge, 30, 8).dimensions(source_width, source_height), (width, height));
        }
    }

    #[test]
    fn limits_pick_allowed_values_only() {
        let limit = StreamSettings::new(2560, 60, 30);
        assert_eq!(StreamSettings::new(8192, 240, 100).limited_to(&limit), limit);
        assert_eq!(StreamSettings::new(1920, 30, 8).limited_to(&limit), StreamSettings::new(1920, 30, 8));
        let odd_limit = StreamSettings::new(3000, 50, 7);
        assert_eq!(StreamSettings::new(8192, 240, 100).limited_to(&odd_limit), StreamSettings::new(2560, 30, 6));
    }

    #[test]
    fn hello_omits_unset_capabilities_and_reads_unknown_fields() {
        let hello = Hello {
            capability_negotiation_v1: None,
            application_only_v1: None,
            application_input_actions_v1: None,
            version: 1,
            name: "PC".into(),
            device_id: None,
            device_identity_exchange: None,
            width: 1920,
            height: 1080,
            settings: StreamSettings::new(1920, 30, 8),
            can_control: true,
            input_actions: None,
            clipboard_sync: None,
            remote_audio_v1: None,
            physical_file_paste_v1: None,
            relative_mouse_v1: None,
            input_only_v1: None,
            trackpad_gestures_v1: None,
            live_settings: Some(true),
            control_status_updates: None,
            extended_video_settings: None,
            preferred_settings: None,
            high_refresh_video_settings: None,
            preferred_high_refresh_settings: None,
            higher_frame_rate_video_v1: None,
            hevc_video_v1: None,
            main10_encode_color_v1: None,
            av1_video_v1: None,
            maximum_video_settings: None,
            adaptive_video_v1: None,
            session_pause: None,
            media_transport_v1: None,
            independent_cursor_v1: None,
            relay_transport_v1: None,
            relay_device_id: None,
            session_termination_v1: None,
            initial_stream_negotiation_v1: None,
            initial_cursor_negotiation_v1: None,
            display_switching_v1: None,
            display_windows_v1: None,
            displays: None,
            selected_display_id: None,
            type_text_v1: None,
            session_effects: None,
            session_lock_v1: None,
            display_dimming_v1: None,
            built_in_display_dimmable: None,
            session_unlock_v1: None,
            screen_locked: None,
            desktop_actions_v1: None,
            show_desktop_v1: None,
            lock_screen_action_v1: None,
            restart_system_v1: None,
            shut_down_system_v1: None,
            host_platform: None,
        };
        let json = serde_json::to_string(&hello).unwrap();
        assert_eq!(
            json,
            r#"{"version":1,"name":"PC","width":1920,"height":1080,"settings":{"longestEdge":1920,"framesPerSecond":30,"megabits":8},"canControl":true,"liveSettings":true}"#
        );
        let from_mac = r#"{"version":1,"name":"Mac","width":2,"height":2,"canControl":false,"mediaTransportV1":true,
            "relayTransportV1":true,"relayDeviceID":"11111111-2222-3333-4444-555555555555",
            "settings":{"megabits":3,"longestEdge":1920,"framesPerSecond":15},"displays":[{"id":1,"name":"外接屏","width":1920,"height":1080,"isMain":true}],"sessionTerminationV1":true}"#;
        let parsed: Hello = serde_json::from_str(from_mac).unwrap();
        assert_eq!(parsed.media_transport_v1, Some(true));
        assert_eq!(parsed.relay_transport_v1, Some(true));
        assert_eq!(parsed.relay_device_id, Some(Uuid::parse_str("11111111-2222-3333-4444-555555555555").unwrap()));
        assert_eq!(parsed.session_termination_v1, Some(true));
        assert_eq!(parsed.live_settings, None);
        parsed.validate().unwrap();
        let roundtrip = serde_json::to_string(&parsed).unwrap();
        assert!(roundtrip.contains(r#""relayTransportV1":true"#));
        assert!(roundtrip.contains(r#""relayDeviceID":"11111111-2222-3333-4444-555555555555""#));
    }

    #[test]
    fn application_only_requires_negotiation_and_rejects_desktop_features() {
        let mut hello: Hello = serde_json::from_str(
            r#"{"version":1,"name":"Mac","width":640,"height":480,"canControl":true,"hostPlatform":"macos",
                "settings":{"megabits":12,"longestEdge":1920,"framesPerSecond":30},
                "mediaTransportV1":true,"capabilityNegotiationV1":true,"applicationOnlyV1":true}"#,
        )
        .unwrap();
        hello.validate().unwrap();
        assert_eq!(hello.application_only_v1, Some(true));
        assert!(!hello.supports_input_actions());
        hello.application_input_actions_v1 = Some(true);
        hello.validate().unwrap();
        assert!(hello.supports_input_actions());
        assert_eq!(hello.input_actions, None);
        hello.input_actions = Some(true);
        assert!(hello.validate().is_err());
        hello.input_actions = None;
        hello.desktop_actions_v1 = Some(true);
        assert!(hello.validate().is_err());
        hello.desktop_actions_v1 = None;
        hello.capability_negotiation_v1 = None;
        assert!(hello.validate().is_err());
    }

    #[test]
    fn hello_rejects_values_released_viewers_reject() {
        let mut hello: Hello = serde_json::from_str(
            r#"{"version":1,"name":"Mac","width":1920,"height":1080,"canControl":true,
                "settings":{"megabits":12,"longestEdge":1920,"framesPerSecond":30}}"#,
        )
        .unwrap();
        hello.validate().unwrap();
        hello.settings.megabits = 60;
        assert!(hello.validate().is_err());
        hello.settings.megabits = 12;
        hello.version = 2;
        assert!(hello.validate().is_err());
    }

    #[test]
    fn device_identity_accepts_the_same_uuid_text_as_swift() {
        let canonical = "12345678-1234-4234-9234-123456789ABC";
        for value in [canonical.to_owned(), canonical.to_lowercase(), Uuid::nil().to_string()] {
            let identity: DeviceIdentity = serde_json::from_value(serde_json::json!({"id":value,"name":"Mac"})).unwrap();
            assert_eq!(identity.id, Uuid::parse_str(&value).unwrap());
        }
        let base = serde_json::json!({"version":1,"name":"host","width":1280,"height":720,"settings":StreamSettings::new(1920,30,8),"canControl":false});
        for invalid in [
            serde_json::json!(canonical.replace('-', "")),
            serde_json::json!(format!("{{{canonical}}}")),
            serde_json::json!(format!("urn:uuid:{canonical}")),
            serde_json::json!(vec![0u8; 16]),
        ] {
            let mut hello = base.clone();
            hello["deviceID"] = invalid.clone();
            assert!(serde_json::from_value::<Hello>(hello).is_err());
            assert!(serde_json::from_value::<DeviceIdentity>(serde_json::json!({"id":invalid,"name":"Mac"})).is_err());
        }
        assert!(serde_json::from_value::<DeviceIdentity>(serde_json::json!({"id":canonical})).is_err());
        assert!(serde_json::from_value::<DeviceIdentity>(serde_json::json!({"name":"Mac"})).is_err());
    }

    #[test]
    fn device_labels_fit_the_control_message_and_keep_whole_graphemes() {
        assert_eq!(device_display_name(" \n 工作站\0   本地\u{202e}标签  "), "工作站 本地 标签");
        assert_eq!(device_display_name("\r\u{200e}  "), "未命名设备");
        let glyph = "👩‍💻";
        assert_eq!(device_display_name(&glyph.repeat(81)), glyph.repeat(80));
        let identity = DeviceIdentity { id: Uuid::new_v4(), name: format!("x{}", "\u{301}".repeat(3000)) };
        let sent: DeviceIdentity = identity.message().unwrap().read_json().unwrap();
        assert_eq!(sent.id, identity.id);
        assert_eq!(sent.name, "未命名设备");
    }

    #[test]
    fn input_uses_the_macos_field_names_and_requires_all_base_fields() {
        let mut input = RemoteInput::new(InputKind::KeyDown);
        input.key_code = 8;
        input.flags = 1 << 20;
        assert_eq!(
            serde_json::to_string(&input).unwrap(),
            r#"{"kind":"keyDown","x":0.0,"y":0.0,"button":0,"keyCode":8,"flags":1048576,"deltaX":0.0,"deltaY":0.0,"clicks":1,"isRepeat":false}"#
        );
        let from_mac = r#"{"kind":"scroll","x":0.5,"y":1,"button":0,"keyCode":0,"flags":256,"deltaX":0,"deltaY":-36,
            "clicks":1,"isRepeat":false,"lineDeltaX":0,"lineDeltaY":-3,"pointerSequence":7}"#;
        let parsed: RemoteInput = serde_json::from_str(from_mac).unwrap();
        assert_eq!(parsed.kind, InputKind::Scroll);
        assert_eq!(parsed.line_delta_y, Some(-3.0));
        parsed.validate().unwrap();
        assert!(serde_json::from_str::<RemoteInput>(r#"{"kind":"keyDown","keyCode":8}"#).is_err());
        assert!(serde_json::from_str::<RemoteInput>(&from_mac.replace("scroll", "teleport")).is_err());
    }

    #[test]
    fn input_validation_bounds_what_the_host_injects() {
        let mut input = RemoteInput::new(InputKind::Move);
        input.x = 1.5;
        assert!(input.validate().is_err());
        input.x = f64::NAN;
        assert!(input.validate().is_err());
        input.x = 1.0;
        input.validate().unwrap();
        input.key_code = 128;
        assert!(input.validate().is_err());
        input.key_code = 0;
        input.line_delta_x = Some(1.0);
        assert!(input.validate().is_err());
    }

    #[test]
    fn relative_motion_requires_two_bounded_finite_deltas_and_a_pointer_kind() {
        let mut input = RemoteInput::new(InputKind::Move).at_current_pointer();
        assert!(input.validate().is_err());
        input.pointer_delta_x = Some(-RemoteInput::MAXIMUM_POINTER_DELTA);
        assert!(input.validate().is_err());
        for invalid in [f64::INFINITY, f64::NAN, RemoteInput::MAXIMUM_POINTER_DELTA + 1.0] {
            input.pointer_delta_y = Some(invalid);
            assert!(input.validate().is_err());
        }
        input.pointer_delta_y = Some(0.0);
        assert!(input.validate().is_ok());
        input.relative_mouse = None;
        assert!(input.validate().is_ok(), "Swift can send deltas alongside absolute motion");
        input.kind = InputKind::Down;
        assert!(input.validate().is_err());
        input.pointer_delta_x = None;
        input.pointer_delta_y = None;
        input.pointer_sequence = Some(0);
        assert!(input.validate().is_err());
        input.pointer_sequence = Some(u64::MAX);
        assert!(input.validate().is_ok());
        input.kind = InputKind::Flags;
        assert!(input.validate().is_err());
        input.pointer_sequence = None;
        input.relative_mouse = Some(false);
        assert!(input.validate().is_err());
    }

    #[test]
    fn phase_numbers_and_gesture_payloads_match_swift() {
        let mut gesture = RemoteInput::new(InputKind::Rotate);
        gesture.rotation = Some(-18.5);
        gesture.gesture_phase = Some(ScrollPhase::MayBegin);
        gesture.validate().unwrap();
        let mut json = serde_json::to_value(&gesture).unwrap();
        assert_eq!(json["gesturePhase"], 128);
        assert_eq!(json["rotation"], -18.5);
        json["gesturePhase"] = serde_json::json!(3);
        assert!(serde_json::from_value::<RemoteInput>(json).is_err());
        gesture.magnification = Some(0.0);
        assert!(gesture.validate().is_err());
        gesture.rotation = None;
        gesture.kind = InputKind::Magnify;
        for value in [f64::NAN, RemoteInput::MAXIMUM_MAGNIFICATION + 0.01] {
            gesture.magnification = Some(value);
            assert!(gesture.validate().is_err());
        }
        gesture.magnification = None;
        assert!(gesture.validate().is_err());
        gesture.kind = InputKind::SmartMagnify;
        assert!(gesture.validate().is_ok());
        gesture.kind = InputKind::KeyDown;
        assert!(gesture.validate().is_err());
        let mut scroll = RemoteInput::new(InputKind::Scroll);
        scroll.momentum_phase = Some(MomentumPhase::Ended);
        assert_eq!(serde_json::to_value(&scroll).unwrap()["momentumPhase"], 3);
        scroll.line_delta_x = Some(0.0);
        scroll.line_delta_y = Some(1.0);
        assert!(scroll.validate().is_err());
        scroll.line_delta_x = None;
        scroll.line_delta_y = None;
        scroll.kind = InputKind::Move;
        assert!(scroll.validate().is_err());
    }

    #[test]
    fn termination_and_identifiers_use_the_macos_spelling() {
        let subscribe = SessionTermination { operation: TerminationOperation::Subscribe, desktop: None };
        assert_eq!(serde_json::to_string(&subscribe).unwrap(), r#"{"operation":"subscribe"}"#);
        let request: StreamSettingsRequest = serde_json::from_str(
            r#"{"id":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F","settings":{"longestEdge":8192,"framesPerSecond":60,"megabits":100},
                "codec":"hevc","chromaSubsampling":"yuv444","cursorRequestID":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F","independentCursor":true}"#,
        )
        .unwrap();
        assert_eq!(request.codec, Some(VideoCodec::Hevc));
        assert_eq!(request.chroma_subsampling, Some(ChromaSubsampling::Yuv444));
        request.settings.validate_control_values().unwrap();
    }
}
