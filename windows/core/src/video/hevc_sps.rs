use super::h264_sps::{Bits, unescape};
use super::{MAXIMUM_PARAMETER_SET_BYTES, hevc_nal_type};

/// Reads HEVC SPS syntax up to the VUI video signal description (H.265 7.3.2.2.1 and E.2.1).
pub fn hevc_sps_is_main10_pq(sps: &[u8]) -> bool {
    if sps.len() > MAXIMUM_PARAMETER_SET_BYTES || hevc_nal_type(sps) != Some(33) {
        return false;
    }
    let Some(rbsp) = unescape(&sps[2..]) else { return false };
    main10_pq(&mut Bits::new(&rbsp)).is_some()
}

fn main10_pq(bits: &mut Bits<'_>) -> Option<()> {
    bits.skip(4)?;
    let layers = bits.read(3)? as usize;
    let temporal_id_nested = bits.flag()?;
    if layers > 6 || layers == 0 && !temporal_id_nested {
        return None;
    }
    // profile_tier_level: each profile record has 88 bits, independent of profile.
    if bits.read(8)? & 0xdf != 2 {
        return None;
    }
    bits.skip(88)?;
    let mut flags = [0; 6];
    for flag in &mut flags[..layers] {
        *flag = bits.read(2)?;
    }
    if layers > 0 {
        bits.skip((8 - layers) * 2)?;
    }
    for flag in &flags[..layers] {
        bits.skip(88 * usize::from(flag & 2 != 0) + 8 * usize::from(flag & 1 != 0))?;
    }
    if bits.golomb()? > 15 || bits.golomb()? != 1 {
        return None;
    }
    bits.golomb()?; // width
    bits.golomb()?; // height
    if bits.flag()? {
        skip_golomb(bits, 4)?;
    }
    if bits.golomb()? != 2 || bits.golomb()? != 2 {
        return None;
    }
    let poc = bits.golomb()?;
    if poc > 12 {
        return None;
    }
    let ordering_layers = if bits.flag()? { layers + 1 } else { 1 };
    skip_golomb(bits, 3 * ordering_layers + 6)?;
    if bits.flag()? && bits.flag()? {
        for size in 0..4 {
            for _ in 0..if size == 3 { 2 } else { 6 } {
                if bits.flag()? {
                    skip_golomb(bits, [16, 64, 65, 65][size])?;
                } else {
                    bits.golomb()?;
                }
            }
        }
    }
    bits.skip(2)?; // amp_enabled_flag, sample_adaptive_offset_enabled_flag
    if bits.flag()? {
        bits.skip(8)?;
        skip_golomb(bits, 2)?;
        bits.skip(1)?;
    }
    skip_short_term_sets(bits)?;
    if bits.flag()? {
        let count = bits.golomb()?;
        if count > 32 {
            return None;
        }
        bits.skip(count as usize * (poc as usize + 5))?;
    }
    bits.skip(2)?;
    if !bits.flag()? {
        return None;
    }
    if bits.flag()? && bits.read(8)? == 255 {
        bits.skip(32)?;
    }
    if bits.flag()? {
        bits.skip(1)?;
    }
    if !bits.flag()? {
        return None;
    }
    bits.skip(3)?;
    // P3-D65 / ST 2084 / BT.709 matrix, full range. The platform decoder validates the SPS itself.
    (bits.flag()? && bits.flag()? && bits.read(24)? == 0x0c1001).then_some(())
}

fn skip_golomb(bits: &mut Bits<'_>, count: usize) -> Option<()> {
    for _ in 0..count {
        bits.golomb()?;
    }
    Some(())
}

fn skip_short_term_sets(bits: &mut Bits<'_>) -> Option<()> {
    let sets = bits.golomb()?;
    if sets > 64 {
        return None;
    }
    let mut previous = 0;
    for index in 0..sets {
        if index != 0 && bits.flag()? {
            bits.skip(1)?;
            bits.golomb()?;
            let mut current = 0;
            for _ in 0..=previous {
                if bits.flag()? || bits.flag()? {
                    current += 1;
                }
            }
            previous = current;
        } else {
            previous = bits.golomb()?.checked_add(bits.golomb()?)?;
            if previous > 64 {
                return None;
            }
            for _ in 0..previous {
                bits.golomb()?;
                bits.skip(1)?;
            }
        }
    }
    Some(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::video::annex_b_units;

    #[test]
    fn apple_main10_sps_requires_the_complete_color_description() {
        let fixture = include_bytes!("fixtures/main10-p3-pq.hevc");
        let sps = annex_b_units(fixture).into_iter().find(|nal| hevc_nal_type(nal) == Some(33)).unwrap();
        assert!(hevc_sps_is_main10_pq(sps));
        assert!(!hevc_sps_is_main10_pq(&sps[..16]));
        let sdr = include_bytes!("../../../../android/app/src/main/res/raw/viewer_hevc_probe.hevc");
        assert!(annex_b_units(sdr).into_iter().all(|unit| !hevc_sps_is_main10_pq(unit)));
    }
}
