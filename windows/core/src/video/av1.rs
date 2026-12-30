//! Single-layer AV1 low-overhead temporal units. The sequence header travels
//! separately on shown keyframes, so each recovery picture starts a fresh decoder.

use super::{EncodedFrame, MAXIMUM_PARAMETER_SET_BYTES};
use crate::error::{DeskError, Result};
use crate::messages::VideoCodec;

fn invalid() -> DeskError {
    DeskError::invalid("AV1 OBU 无效")
}

fn next_obu(stream: &[u8]) -> Result<(u8, &[u8], &[u8])> {
    let header = *stream.first().ok_or_else(invalid)?;
    // Single-layer streams use zero extension IDs. Sizes are AV1 leb128 (at most 8 bytes).
    if header & 0x83 != 2 || (header & 4 != 0 && stream.get(1) != Some(&0)) {
        return Err(invalid());
    }
    let start = 1 + usize::from(header & 4 != 0);
    let mut length = 0u64;
    for (index, byte) in stream.iter().skip(start).take(8).copied().enumerate() {
        length |= u64::from(byte & 127) << (7 * index);
        if byte & 128 == 0 {
            let payload = start + index + 1;
            if length > (stream.len() - payload) as u64 {
                return Err(invalid());
            }
            let end = payload + length as usize;
            let data = &stream[payload..end];
            return Ok(((header >> 3) & 15, data, &stream[end..]));
        }
    }
    Err(invalid())
}

// An ISO BMFF sample may omit the size of its last OBU. The wire format
// always carries sizes, including when the platform encoder omitted one.
fn size_final_obu(bytes: &[u8]) -> Result<Vec<u8>> {
    let mut remaining = bytes;
    while let Some(&header) = remaining.first() {
        if header & 2 != 0 {
            (_, _, remaining) = next_obu(remaining)?;
            continue;
        }
        let header_len = 1 + usize::from(header & 4 != 0);
        let payload = remaining.get(header_len..).ok_or_else(invalid)?;
        let start = bytes.len() - remaining.len();
        let mut sized = bytes[..start + header_len].to_vec();
        sized[start] |= 2;
        let mut size = payload.len();
        while size >= 128 {
            sized.push((size as u8 & 127) | 128);
            size >>= 7;
        }
        sized.push(size as u8);
        sized.extend_from_slice(payload);
        return Ok(sized);
    }
    Err(invalid())
}

pub(super) fn decoder_bytes(sequence: &[u8], bytes: &[u8]) -> Vec<u8> {
    if sequence.is_empty() {
        return bytes.to_vec();
    }
    let delimiter = match next_obu(bytes) {
        Ok((2, _, remaining)) => bytes.len() - remaining.len(),
        _ => 0,
    };
    [&bytes[..delimiter], sequence, &bytes[delimiter..]].concat()
}

fn sequence_header(obu: &[u8]) -> Result<()> {
    let (kind, payload, rest) = next_obu(obu)?;
    // Main profile, normal sequence header. The reduced-still-picture form
    // has a different uncompressed frame header and is outside this stream profile.
    if kind != 1 || !rest.is_empty() || payload.first().is_none_or(|byte| byte & 0xf8 != 0) {
        return Err(invalid());
    }
    Ok(())
}

#[derive(Default)]
struct TemporalUnit<'a> {
    sequence: Option<&'a [u8]>,
    key: Option<bool>,
}

fn inspect(mut bytes: &[u8]) -> Result<TemporalUnit<'_>> {
    let mut unit = TemporalUnit::default();
    while !bytes.is_empty() {
        let (kind, payload, rest) = next_obu(bytes)?;
        match kind {
            1 if unit.sequence.is_none() && unit.key.is_none() => unit.sequence = Some(&bytes[..bytes.len() - rest.len()]),
            3 | 6 if unit.key.is_none() => {
                let header = *payload.first().ok_or_else(invalid)?;
                // show_existing_frame, frame_type (KEY_FRAME = 0), show_frame.
                unit.key = Some(header & 0xf0 == 0x10);
            }
            2 | 4 | 5 | 15 => {}
            _ => return Err(invalid()),
        }
        bytes = rest;
    }
    Ok(unit)
}

pub(super) fn check(sequence: &[u8], bytes: &[u8]) -> Result<bool> {
    let unit = inspect(bytes)?;
    let key = unit.key.ok_or_else(invalid)?;
    if unit.sequence.is_some() || key == sequence.is_empty() {
        return Err(invalid());
    }
    if key {
        sequence_header(sequence)?;
    }
    Ok(key)
}

pub(super) fn remember(sequence: &mut Vec<u8>, bytes: &[u8]) {
    // Some transforms expose an av1C record rather than raw configOBUs.
    let bytes = if bytes.first() == Some(&0x81) && bytes.len() >= 4 { &bytes[4..] } else { bytes };
    if let Ok(unit) = inspect(bytes)
        && let Some(header) = unit.sequence.filter(|header| header.len() <= MAXIMUM_PARAMETER_SET_BYTES)
        && sequence_header(header).is_ok()
    {
        sequence.clear();
        sequence.extend_from_slice(header);
    }
}

pub(super) fn assemble(sequence: &mut Vec<u8>, bytes: &[u8]) -> Result<Option<EncodedFrame>> {
    let normalized;
    let (bytes, unit) = match inspect(bytes) {
        Ok(unit) => (bytes, unit),
        Err(_) => {
            normalized = size_final_obu(bytes)?;
            let bytes = normalized.as_slice();
            (bytes, inspect(bytes)?)
        }
    };
    if let Some(header) = unit.sequence {
        sequence_header(header)?;
        if header.len() > MAXIMUM_PARAMETER_SET_BYTES || unit.key == Some(false) {
            return Err(invalid());
        }
        sequence.clear();
        sequence.extend_from_slice(header);
    }
    let Some(key) = unit.key else { return Ok(None) };
    if key && sequence.is_empty() {
        return Err(invalid());
    }
    let avcc = if let Some(header) = unit.sequence {
        let start = header.as_ptr() as usize - bytes.as_ptr() as usize;
        [&bytes[..start], &bytes[start + header.len()..]].concat()
    } else {
        bytes.to_vec()
    };
    Ok(Some(EncodedFrame { codec: VideoCodec::Av1, vps: Vec::new(), sps: if key { sequence.clone() } else { Vec::new() }, pps: Vec::new(), avcc }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::{MediaFrame, MediaStreamId};
    use crate::video::{FrameAssembler, VideoPacket};

    #[test]
    fn real_opening_picture_reassembles_after_a_media_epoch_change() {
        let bytes = include_bytes!("../../../../android/app/src/main/res/raw/viewer_av1_probe.obu");
        let mut assembler = FrameAssembler::new(VideoCodec::Av1);
        let first = VideoPacket::from_encoded(1, assembler.assemble(bytes).unwrap().unwrap());
        let (_, _, picture) = next_obu(&first.avcc).unwrap();
        let (_, tile_payload, _) = next_obu(picture).unwrap();
        let without_size = [&first.avcc[..first.avcc.len() - picture.len()], &[picture[0] & !2], tile_payload].concat();
        let after_restart = VideoPacket::from_encoded(2, assembler.assemble(&without_size).unwrap().unwrap());
        let session_id = uuid::Uuid::new_v4();
        for (codec_epoch, packet) in [(1, first), (2, after_restart)] {
            let stream = MediaStreamId { session_id, transport_epoch: 1, codec_epoch };
            let wire = MediaFrame::new(stream, 1, packet).unwrap().message().unwrap();
            let frame = MediaFrame::decode(&wire.payload).unwrap();
            assert!(frame.header.is_idr);
            assert_eq!(frame.packet.decoder_bytes().unwrap(), bytes);
            assert!(frame.packet.annex_b().is_err());
            let mut missing = frame.packet;
            missing.sps.clear();
            assert!(MediaFrame::new(stream, 1, missing).is_err());
        }
        assert!(assembler.assemble(&bytes[..bytes.len() - 1]).is_err());
    }
}
