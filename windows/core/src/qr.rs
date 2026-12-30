//! Self-contained ISO/IEC 18004 QR code generator (Byte mode, Error Correction Level M, Versions 1..=18).
//! Runs completely offline with zero external dependencies so pairing credentials never leave memory.

use crate::error::{DeskError, Result};

/// Level M table for Versions 1..=18: `(ec_codewords_per_block, num_error_correction_blocks)`.
const LEVEL_M_SPECS: [(usize, usize); 18] = [
    (10, 1),
    (16, 1),
    (26, 1),
    (18, 2),
    (24, 2),
    (16, 4),
    (18, 4),
    (22, 4),
    (22, 5),
    (26, 5),
    (30, 5),
    (22, 8),
    (22, 9),
    (24, 9),
    (24, 10),
    (28, 10),
    (28, 11),
    (26, 13),
];

const ALIGNMENT_CENTERS: [&[usize]; 18] = [
    &[],
    &[6, 18],
    &[6, 22],
    &[6, 26],
    &[6, 30],
    &[6, 34],
    &[6, 22, 38],
    &[6, 24, 42],
    &[6, 26, 46],
    &[6, 28, 50],
    &[6, 30, 54],
    &[6, 32, 58],
    &[6, 34, 62],
    &[6, 26, 46, 66],
    &[6, 26, 48, 70],
    &[6, 26, 50, 74],
    &[6, 30, 54, 78],
    &[6, 30, 56, 82],
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QrMatrix {
    size: usize,
    modules: Vec<bool>,
}

impl QrMatrix {
    pub fn encode_bytes(payload: &[u8]) -> Result<Self> {
        if payload.is_empty() || payload.len() > 512 {
            return Err(DeskError::invalid("二维码内容长度超出范围"));
        }
        let mut chosen = None;
        for version in 1..=LEVEL_M_SPECS.len() {
            let (ec_per_block, num_blocks) = LEVEL_M_SPECS[version - 1];
            let total_codewords = raw_data_modules(version) / 8;
            let data_codewords = total_codewords - ec_per_block * num_blocks;
            let count_bits = if version <= 9 { 8 } else { 16 };
            let needed_bits = 4 + count_bits + payload.len() * 8;
            if needed_bits <= data_codewords * 8 {
                chosen = Some((version, data_codewords, count_bits, ec_per_block, num_blocks));
                break;
            }
        }
        let Some((version, data_codewords, count_bits, ec_per_block, num_blocks)) = chosen else {
            return Err(DeskError::invalid("二维码内容过长"));
        };

        let mut bits = Vec::with_capacity(data_codewords * 8);
        push_bits(&mut bits, 0b0100, 4); // Byte mode indicator
        push_bits(&mut bits, payload.len() as u32, count_bits);
        for &byte in payload {
            push_bits(&mut bits, u32::from(byte), 8);
        }
        let capacity_bits = data_codewords * 8;
        let terminator = (capacity_bits - bits.len()).min(4);
        push_bits(&mut bits, 0, terminator);
        while bits.len() % 8 != 0 {
            bits.push(false);
        }
        let mut data_bytes = Vec::with_capacity(data_codewords);
        for chunk in bits.as_chunks::<8>().0 {
            let mut value = 0u8;
            for &bit in chunk {
                value = (value << 1) | u8::from(bit);
            }
            data_bytes.push(value);
        }
        for pad in [0xECu8, 0x11u8].into_iter().cycle() {
            if data_bytes.len() >= data_codewords {
                break;
            }
            data_bytes.push(pad);
        }

        let all_codewords = interleave_with_ecc(&data_bytes, ec_per_block, num_blocks);
        let size = 17 + version * 4;
        let mut base_modules = vec![false; size * size];
        let mut is_function = vec![false; size * size];
        draw_function_patterns(version, size, &mut base_modules, &mut is_function);
        draw_codewords(size, &all_codewords, &mut base_modules, &is_function);

        let mut best_mask = 0u8;
        let mut best_penalty = u32::MAX;
        let mut best_modules = Vec::new();
        for mask in 0u8..8 {
            let mut candidate = base_modules.clone();
            apply_mask(size, mask, &mut candidate, &is_function);
            draw_format_bits(size, mask, &mut candidate);
            let score = penalty_score(size, &candidate);
            if score < best_penalty {
                best_penalty = score;
                best_mask = mask;
                best_modules = candidate;
            }
        }
        let _ = best_mask;
        Ok(Self { size, modules: best_modules })
    }

    pub fn size(&self) -> usize {
        self.size
    }

    pub fn get(&self, x: usize, y: usize) -> bool {
        x < self.size && y < self.size && self.modules[y * self.size + x]
    }
}

fn push_bits(out: &mut Vec<bool>, value: u32, count: usize) {
    for shift in (0..count).rev() {
        out.push(((value >> shift) & 1) != 0);
    }
}

fn raw_data_modules(version: usize) -> usize {
    let size = 17 + version * 4;
    let mut total = size * size;
    total -= 3 * 64; // Three 8x8 finder + separator regions
    total -= 2 * (size - 16); // Two timing lines
    total -= 31; // Two format info regions + dark module
    let align_count = ALIGNMENT_CENTERS[version - 1].len();
    if align_count > 0 {
        let boxes = align_count * align_count - 3;
        total -= boxes * 25;
        if align_count >= 2 {
            total += (align_count - 2) * 2 * 5; // Overlap between interior alignment patterns and timing lines
        }
    }
    if version >= 7 {
        total -= 2 * 18; // Two 3x6 version info blocks
    }
    total
}

fn gf_mul(mut x: u8, mut y: u8) -> u8 {
    let mut z = 0u8;
    for _ in 0..8 {
        if (y & 1) != 0 {
            z ^= x;
        }
        y >>= 1;
        let carry = (x & 0x80) != 0;
        x <<= 1;
        if carry {
            x ^= 0x1D;
        }
    }
    z
}

fn rs_generator(degree: usize) -> Vec<u8> {
    let mut poly = vec![0u8; degree];
    poly[degree - 1] = 1;
    let mut root = 1u8;
    for _ in 0..degree {
        for i in 0..degree {
            poly[i] = gf_mul(poly[i], root);
            if i + 1 < degree {
                poly[i] ^= poly[i + 1];
            }
        }
        root = gf_mul(root, 0x02);
    }
    poly
}

fn rs_remainder(data: &[u8], generator: &[u8]) -> Vec<u8> {
    let mut rem = vec![0u8; generator.len()];
    for &byte in data {
        let factor = byte ^ rem[0];
        rem.rotate_left(1);
        rem[generator.len() - 1] = 0;
        for (slot, &coeff) in rem.iter_mut().zip(generator.iter()) {
            *slot ^= gf_mul(coeff, factor);
        }
    }
    rem
}

fn interleave_with_ecc(data: &[u8], ec_per_block: usize, num_blocks: usize) -> Vec<u8> {
    let short_len = data.len() / num_blocks;
    let num_long = data.len() % num_blocks;
    let num_short = num_blocks - num_long;
    let generator = rs_generator(ec_per_block);

    let mut data_blocks = Vec::with_capacity(num_blocks);
    let mut ecc_blocks = Vec::with_capacity(num_blocks);
    let mut offset = 0;
    for block_idx in 0..num_blocks {
        let len = short_len + usize::from(block_idx >= num_short);
        let slice = &data[offset..offset + len];
        offset += len;
        ecc_blocks.push(rs_remainder(slice, &generator));
        data_blocks.push(slice);
    }

    let max_data_len = short_len + usize::from(num_long > 0);
    let mut result = Vec::with_capacity(data.len() + ec_per_block * num_blocks);
    for col in 0..max_data_len {
        for block in &data_blocks {
            if col < block.len() {
                result.push(block[col]);
            }
        }
    }
    for col in 0..ec_per_block {
        for ecc in &ecc_blocks {
            result.push(ecc[col]);
        }
    }
    result
}

fn set_func(size: usize, x: usize, y: usize, dark: bool, modules: &mut [bool], is_function: &mut [bool]) {
    let idx = y * size + x;
    modules[idx] = dark;
    is_function[idx] = true;
}

fn draw_finder(size: usize, cx: isize, cy: isize, modules: &mut [bool], is_function: &mut [bool]) {
    for dy in -4..=4 {
        for dx in -4..=4 {
            let x = cx + dx;
            let y = cy + dy;
            if x >= 0 && x < size as isize && y >= 0 && y < size as isize {
                let dist = dx.abs().max(dy.abs());
                let dark = dist != 2 && dist != 4;
                set_func(size, x as usize, y as usize, dark, modules, is_function);
            }
        }
    }
}

fn draw_alignment(size: usize, cx: usize, cy: usize, modules: &mut [bool], is_function: &mut [bool]) {
    for dy in -2isize..=2 {
        for dx in -2isize..=2 {
            let dist = dx.abs().max(dy.abs());
            set_func(size, (cx as isize + dx) as usize, (cy as isize + dy) as usize, dist != 1, modules, is_function);
        }
    }
}

fn draw_function_patterns(version: usize, size: usize, modules: &mut [bool], is_function: &mut [bool]) {
    for i in 0..size {
        set_func(size, 6, i, i % 2 == 0, modules, is_function);
        set_func(size, i, 6, i % 2 == 0, modules, is_function);
    }
    draw_finder(size, 3, 3, modules, is_function);
    draw_finder(size, size as isize - 4, 3, modules, is_function);
    draw_finder(size, 3, size as isize - 4, modules, is_function);

    let centers = ALIGNMENT_CENTERS[version - 1];
    for (iy, &cy) in centers.iter().enumerate() {
        for (ix, &cx) in centers.iter().enumerate() {
            let overlaps_finder = (ix == 0 && iy == 0) || (ix == 0 && iy == centers.len() - 1) || (ix == centers.len() - 1 && iy == 0);
            if !overlaps_finder {
                draw_alignment(size, cx, cy, modules, is_function);
            }
        }
    }

    // Reserve format information slots and fixed dark module.
    for i in 0..=8 {
        if i != 6 {
            set_func(size, 8, i, false, modules, is_function);
            set_func(size, i, 8, false, modules, is_function);
        }
    }
    for i in 0..8 {
        set_func(size, size - 1 - i, 8, false, modules, is_function);
    }
    for i in 0..7 {
        set_func(size, 8, size - 1 - i, false, modules, is_function);
    }
    set_func(size, 8, size - 8, true, modules, is_function);

    if version >= 7 {
        let mut rem = version as u32;
        for _ in 0..12 {
            rem = (rem << 1) ^ ((rem >> 11) * 0x1F25);
        }
        let bits = ((version as u32) << 12) | rem;
        for i in 0..18 {
            let dark = ((bits >> i) & 1) != 0;
            let a = size - 11 + (i % 3);
            let b = i / 3;
            set_func(size, b, a, dark, modules, is_function);
            set_func(size, a, b, dark, modules, is_function);
        }
    }
}

fn draw_codewords(size: usize, codewords: &[u8], modules: &mut [bool], is_function: &[bool]) {
    let mut bit_idx = 0usize;
    let total_bits = codewords.len() * 8;
    let mut right = size as isize - 1;
    let mut upward = true;
    while right >= 1 {
        if right == 6 {
            right -= 1;
        }
        for step in 0..size {
            let y = if upward { size - 1 - step } else { step };
            for dx in 0..2 {
                let x = (right - dx) as usize;
                if !is_function[y * size + x] {
                    let dark = if bit_idx < total_bits { ((codewords[bit_idx / 8] >> (7 - (bit_idx % 8))) & 1) != 0 } else { false };
                    modules[y * size + x] = dark;
                    bit_idx += 1;
                }
            }
        }
        upward = !upward;
        right -= 2;
    }
}

fn apply_mask(size: usize, mask: u8, modules: &mut [bool], is_function: &[bool]) {
    for y in 0..size {
        for x in 0..size {
            let idx = y * size + x;
            if is_function[idx] {
                continue;
            }
            let invert = match mask {
                0 => (x + y) % 2 == 0,
                1 => y % 2 == 0,
                2 => x % 3 == 0,
                3 => (x + y) % 3 == 0,
                4 => (y / 2 + x / 3) % 2 == 0,
                5 => (x * y) % 2 + (x * y) % 3 == 0,
                6 => ((x * y) % 2 + (x * y) % 3) % 2 == 0,
                _ => ((x + y) % 2 + (x * y) % 3) % 2 == 0,
            };
            if invert {
                modules[idx] = !modules[idx];
            }
        }
    }
}

fn draw_format_bits(size: usize, mask: u8, modules: &mut [bool]) {
    // Error correction level M indicator bits are 00, so 5-bit data is `(0b00 << 3) | mask`.
    let data = u32::from(mask & 0b111);
    let mut rem = data;
    for _ in 0..10 {
        rem = (rem << 1) ^ ((rem >> 9) * 0x537);
    }
    let bits = ((data << 10) | rem) ^ 0x5412;
    let bit = |i: usize| ((bits >> i) & 1) != 0;

    for i in 0..=5 {
        modules[i * size + 8] = bit(i);
    }
    modules[7 * size + 8] = bit(6);
    modules[8 * size + 8] = bit(7);
    modules[8 * size + 7] = bit(8);
    for i in 9..=14 {
        modules[8 * size + (14 - i)] = bit(i);
    }

    for i in 0..8 {
        modules[8 * size + (size - 1 - i)] = bit(i);
    }
    for i in 8..15 {
        modules[(size - 15 + i) * size + 8] = bit(i);
    }
    modules[(size - 8) * size + 8] = true;
}

fn penalty_score(size: usize, modules: &[bool]) -> u32 {
    let at = |x: usize, y: usize| modules[y * size + x];
    let mut penalty = 0u32;

    // N1 + N3 on rows and columns.
    for major in 0..size {
        for horizontal in [true, false] {
            let line = |i: usize| if horizontal { at(i, major) } else { at(major, i) };
            let mut run_color = line(0);
            let mut run_len = 1usize;
            for i in 1..size {
                let c = line(i);
                if c == run_color {
                    run_len += 1;
                } else {
                    if run_len >= 5 {
                        penalty += 3 + (run_len as u32 - 5);
                    }
                    run_color = c;
                    run_len = 1;
                }
            }
            if run_len >= 5 {
                penalty += 3 + (run_len as u32 - 5);
            }

            // Finder-like 1:1:3:1:1 with 4-light quiet zone on either side.
            for start in 0..=size.saturating_sub(7) {
                let pattern = [true, false, true, true, true, false, true];
                if (0..7).all(|k| line(start + k) == pattern[k]) {
                    let left_quiet = start >= 4 && (start - 4..start).all(|k| !line(k));
                    let right_quiet = start + 11 <= size && (start + 7..start + 11).all(|k| !line(k));
                    if left_quiet || right_quiet {
                        penalty += 40;
                    }
                }
            }
        }
    }

    // N2: 2x2 same-color blocks.
    for y in 0..size - 1 {
        for x in 0..size - 1 {
            let c = at(x, y);
            if at(x + 1, y) == c && at(x, y + 1) == c && at(x + 1, y + 1) == c {
                penalty += 3;
            }
        }
    }

    // N4: dark module balance.
    let dark_count = modules.iter().filter(|&&m| m).count() as i32;
    let total = (size * size) as i32;
    let k = ((dark_count * 20 - total * 10).abs() + total - 1) / total - 1;
    if k > 0 {
        penalty += (k as u32) * 10;
    }
    penalty
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::invitation::ConnectionInvitation;
    use crate::pairing::PairingKey;

    #[test]
    fn encodes_short_and_invitation_payloads_with_structural_invariants() {
        let small = QrMatrix::encode_bytes(b"HELLO").unwrap();
        assert_eq!(small.size(), 21); // Version 1
        assert!(small.get(0, 0) && small.get(6, 0) && small.get(0, 6) && small.get(3, 3));
        assert!(!small.get(1, 1) && !small.get(7, 0));

        let key = PairingKey::generate().unwrap();
        for addr in ["192.168.1.10", "2001:db8::5", "studio.local"] {
            let inv = ConnectionInvitation::new(addr, 5908, &key).unwrap();
            let qr = QrMatrix::encode_bytes(inv.text().as_bytes()).unwrap();
            // ~105-125 bytes maps to Version 6 (41x41) or Version 7 (45x45) or Version 8 (49x49).
            assert!((41..=49).contains(&qr.size()), "unexpected size {} for {}", qr.size(), addr);
            // Fixed dark module and top-right / bottom-left finder corners.
            let n = qr.size();
            assert!(qr.get(8, n - 8));
            assert!(qr.get(n - 1, 0) && qr.get(0, n - 1));
        }
    }
}
