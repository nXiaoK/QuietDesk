//! Same-account screen wall viewer. The transport is private so the only
//! outbound message available after admission is a paced frame acknowledgement.
use crate::error::{DeskError, Result};
use crate::messages::{Hello, StreamSettings, TerminationOperation, VideoCodec, device_display_name};
use crate::pairing::PairingKey;
use crate::tls::{self, SecureStream};
use crate::video::{VideoPacket, h264_coded_size, nal_units};
use crate::wire::{self, Message, MessageKind};
use serde::Deserialize;
use std::time::Duration;
use tokio::io::AsyncWriteExt;
use tokio::net::TcpStream;
use tokio::time::{Instant, sleep_until, timeout};
use uuid::Uuid;

pub const MAX_DEVICES: usize = 16;
pub const SETTINGS: StreamSettings = StreamSettings::new(480, 2, 1);
const MAX_PACKET: usize = 64 * 1024;

pub struct Viewer {
    stream: SecureStream,
    pub name: String,
    pub width: u32,
    pub height: u32,
    first: bool,
    pending: Option<(u32, Instant)>,
    english: bool,
}

#[derive(Deserialize)]
struct Ending {
    operation: TerminationOperation,
    #[serde(rename = "wallFailure")]
    failure: Option<String>,
}

fn ended(message: &Message, english: bool) -> DeskError {
    let reason = match message.read_json::<Ending>() {
        Ok(Ending { operation: TerminationOperation::Ended, failure }) => failure,
        _ => return DeskError::invalid(if english { "Invalid termination notice" } else { "屏幕墙结束消息无效" }),
    };
    let (zh, en) = match reason.as_deref() {
        Some("approvalUnavailable") => ("对方暂时无法批准观看", "Remote approval unavailable"),
        Some("approvalNotGranted") => ("对方未同意观看请求，或请求已超时", "Approval denied or timed out"),
        Some("approvalExpired") => ("屏幕墙授权已失效，请重新请求", "Approval expired. Request again."),
        Some("captureUnavailable") => ("对方无法采集或编码屏幕", "Screen capture or encoding unavailable"),
        Some("frameTooLarge") => ("对方画面超出屏幕墙帧大小限制", "Frame exceeds screen wall limit"),
        _ => ("观看已结束", "Viewing ended"),
    };
    DeskError::invalid(if english { en } else { zh })
}

async fn receive(stream: &mut SecureStream, wait: Option<Duration>, english: bool) -> Result<Message> {
    let read = wire::read_message_limited(stream, MAX_PACKET + 1);
    // A completely static desktop can legitimately stop producing frames.
    // Once admitted, let revocation, disconnection or local pause close it.
    let message = match wait {
        Some(wait) => {
            timeout(wait, read).await.map_err(|_| DeskError::invalid(if english { "Timed out waiting for screen wall" } else { "等待屏幕墙超时" }))??
        }
        None => read.await?,
    }
    .ok_or_else(|| DeskError::invalid(if english { "Viewing ended" } else { "观看已结束" }))?;
    if message.kind == MessageKind::SessionTermination {
        return Err(ended(&message, english));
    }
    Ok(message)
}

fn admission(message: &Message, expected: Option<Uuid>) -> Result<Hello> {
    if message.kind != MessageKind::Hello {
        return Err(DeskError::invalid("未获授权的屏幕墙画面"));
    }
    let hello: Hello = message.read_json()?;
    hello.validate()?;
    if hello.can_control
        || hello.settings != SETTINGS
        || hello.width > SETTINGS.longest_edge
        || hello.height > SETTINGS.longest_edge
        || expected.is_some() && expected != hello.relay_device_id
        || hello.application_only_v1 == Some(true)
    {
        return Err(DeskError::invalid("屏幕墙主机或画面参数不匹配"));
    }
    Ok(hello)
}

fn valid_sps(sps: &[u8]) -> bool {
    h264_coded_size(sps).is_some_and(|(w, h)| w <= SETTINGS.longest_edge as u64 && h <= SETTINGS.longest_edge as u64)
}

fn frame(message: &Message, first: bool) -> Result<VideoPacket> {
    let invalid = || DeskError::invalid("屏幕墙视频格式无效");
    if message.kind != MessageKind::Video || message.payload.len() > MAX_PACKET {
        return Err(invalid());
    }
    let packet = VideoPacket::decode(&message.payload)?;
    if packet.codec != VideoCodec::H264 || first && !packet.is_key_frame() {
        return Err(invalid());
    }
    if packet.is_key_frame() && (!valid_sps(&packet.sps) || packet.pps.first().map(|b| b & 31) != Some(8)) {
        return Err(invalid());
    }
    for unit in [&packet.sps[..], &packet.pps[..]].into_iter().filter(|u| !u.is_empty()).chain(nal_units(&packet.avcc)?) {
        if unit.windows(3).any(|s| s == [0, 0, 1]) || unit[0] & 0x80 != 0 {
            return Err(invalid());
        }
        match unit[0] & 31 {
            1 | 5 | 6 | 8 | 9 | 12 => {}
            7 if valid_sps(unit) => {}
            _ => return Err(invalid()),
        }
    }
    Ok(packet)
}

impl Viewer {
    /// A separate local approval must precede the restricted hello.
    pub async fn open(tcp: TcpStream, id: Uuid, key: &PairingKey, expected: Option<Uuid>, english: bool) -> Result<Self> {
        let mut stream = tls::wall(tcp, id, key).await?;
        let hello = admission(&receive(&mut stream, Some(Duration::from_secs(75)), english).await?, expected)?;
        Ok(Self { stream, name: device_display_name(&hello.name), width: hello.width as u32, height: hello.height as u32, first: true, pending: None, english })
    }

    pub async fn next_frame(&mut self) -> Result<VideoPacket> {
        if self.pending.is_some() {
            return Err(DeskError::invalid("上一帧尚未确认"));
        }
        let message = receive(&mut self.stream, self.first.then_some(Duration::from_secs(12)), self.english).await?;
        let packet = frame(&message, self.first)?;
        self.first = false;
        self.pending = Some((packet.sequence, Instant::now() + Duration::from_millis(1000 / SETTINGS.frames_per_second as u64)));
        Ok(packet)
    }

    pub async fn acknowledge(&mut self) -> Result<()> {
        let (seq, deadline) = self.pending.take().ok_or_else(|| DeskError::invalid("没有待确认的画面"))?;
        sleep_until(deadline).await;
        let message = Message::new(MessageKind::Acknowledgement, seq.to_be_bytes().to_vec()).framed()?;
        timeout(Duration::from_secs(5), self.stream.write_all(&message)).await.map_err(|_| DeskError::invalid("屏幕墙确认超时"))??;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn requires_approved_view_only_and_bound_media_parameters() {
        let id = Uuid::new_v4();
        let mut hello = json!({"version":1,"name":"Fixture","width":480,"height":270,"canControl":false,"settings":SETTINGS,"relayDeviceID":id});
        let request = |value: &serde_json::Value| Message::json(MessageKind::Hello, value).unwrap();
        assert!(admission(&request(&hello), Some(id)).is_ok());
        assert!(admission(&request(&hello), Some(Uuid::new_v4())).is_err());
        hello["canControl"] = true.into();
        assert!(admission(&request(&hello), None).is_err());
        hello["canControl"] = false.into();
        hello["width"] = 481.into();
        assert!(admission(&request(&hello), None).is_err());
        hello["width"] = 480.into();
        hello["settings"]["framesPerSecond"] = 60.into();
        assert!(admission(&request(&hello), None).is_err());
        let mut notice = Message::json(MessageKind::SessionTermination, &json!({"operation":"ended","wallFailure":"approvalNotGranted"})).unwrap();
        assert!(ended(&notice, true).to_string().contains("denied"));
        assert!(admission(&notice, None).is_err());
        notice.kind = MessageKind::Video;
        assert!(frame(&notice, false).is_err());
        assert!(frame(&Message::new(MessageKind::Video, vec![0; MAX_PACKET + 1]), false).is_err());
    }
}
