use super::Plane;
use std::sync::LazyLock;

const M1: f32 = 2610.0 / 16384.0;
const M2: f32 = 2523.0 / 32.0;
const C1: f32 = 3424.0 / 4096.0;
const C2: f32 = 2413.0 / 128.0;
const C3: f32 = 2392.0 / 128.0;

fn pq_to_linear(value: f32) -> f32 {
    let p = value.powf(1.0 / M2);
    // scRGB reference white is 80 cd/m².
    125.0 * ((p - C1).max(0.0) / (C2 - C3 * p)).powf(1.0 / M1)
}

fn linear_to_pq(value: f32) -> f32 {
    let p = (value / 125.0).powf(M1);
    ((C1 + C2 * p) / (1.0 + C3 * p)).powf(M2)
}

const TABLE: usize = 4096;
static LINEAR: LazyLock<[f32; TABLE + 1]> = LazyLock::new(|| std::array::from_fn(|i| pq_to_linear(i as f32 / TABLE as f32)));
static PQ: LazyLock<[f32; TABLE + 1]> = LazyLock::new(|| std::array::from_fn(|i| linear_to_pq((i as f32 / TABLE as f32).powi(2) * 125.0)));
static SRGB: LazyLock<[u8; TABLE + 1]> = LazyLock::new(|| {
    std::array::from_fn(|i| {
        let v = i as f32 / TABLE as f32;
        let encoded = if v <= 0.0031308 { 12.92 * v } else { 1.055 * v.powf(1.0 / 2.4) - 0.055 };
        (255.0 * encoded).round() as u8
    })
});

fn lookup(table: &[f32; TABLE + 1], value: f32) -> f32 {
    let index = value.clamp(0.0, 1.0) * TABLE as f32;
    let low = index as usize;
    let fraction = index - low as f32;
    table[low] + fraction * (table[(low + 1).min(TABLE)] - table[low])
}

fn from_p3([r, g, b]: [f32; 3]) -> [f32; 3] {
    [1.22494 * r - 0.22494 * g, -0.042057 * r + 1.042057 * g, -0.019638 * r - 0.078636 * g + 1.098274 * b]
}

fn to_p3([r, g, b]: [f32; 3]) -> [f32; 3] {
    [0.822462 * r + 0.177538 * g, 0.033194 * r + 0.966806 * g, 0.017083 * r + 0.072397 * g + 0.910520 * b]
}

pub fn scrgb_to_sdr([r, g, b]: [f32; 3]) -> [u8; 4] {
    let peak = r.max(g).max(b);
    // Keep SDR contrast below the shoulder and compress highlights without clipping each channel.
    let scale = if peak > 0.75 { (1.0 - 0.0625 / (peak - 0.5)) / peak } else { 1.0 };
    let srgb = |v: f32| SRGB[((v * scale).clamp(0.0, 1.0) * TABLE as f32).round() as usize];
    [srgb(b), srgb(g), srgb(r), 255]
}

fn p010_code(data: &[u8], offset: usize) -> f32 {
    f32::from(u16::from_le_bytes([data[offset], data[offset + 1]]) >> 6)
}

/// Main10 full-range PQ in P010 layout to the SDR canvas and its existing compositing path.
pub fn p010_to_bgra(luma: Plane, chroma: Plane, width: usize, height: usize, bgra: &mut [u8]) {
    for row in 0..height {
        let y_line = &luma.data[row * luma.stride..];
        let uv_line = &chroma.data[row / 2 * chroma.stride..];
        for col in 0..width {
            let y = p010_code(y_line, col * 2) / 1023.0;
            let uv = col / 2 * 4;
            let cb = (p010_code(uv_line, uv) - 512.0) / 1023.0;
            let cr = (p010_code(uv_line, uv + 2) - 512.0) / 1023.0;
            let p3 = [y + 1.5748 * cr, y - 0.187324 * cb - 0.468124 * cr, y + 1.8556 * cb].map(|channel| lookup(&LINEAR, channel));
            let index = (row * width + col) * 4;
            bgra[index..index + 4].copy_from_slice(&scrgb_to_sdr(from_p3(p3)));
        }
    }
}

/// Converts a scaled scRGB picture into full-range P010. Average chroma over each 2×2 block.
pub fn scrgb_to_p010(size: (usize, usize), mut rgb: impl FnMut(usize, usize) -> [f32; 3], output: &mut [u8]) {
    let (width, height) = size;
    let (luma, chroma) = output.split_at_mut(width * height * 2);
    let store = |bytes: &mut [u8], index: usize, code: f32| {
        let word = (code.round().clamp(0.0, 1023.0) as u16) << 6;
        bytes[index * 2..index * 2 + 2].copy_from_slice(&word.to_le_bytes());
    };
    for y in (0..height).step_by(2) {
        for x in (0..width).step_by(2) {
            let (mut cb, mut cr) = (0.0, 0.0);
            for dy in 0..2 {
                for dx in 0..2 {
                    let [r, g, b] = to_p3(rgb(x + dx, y + dy)).map(|v| lookup(&PQ, (v.max(0.0) / 125.0).sqrt()));
                    let l = 0.2126 * r + 0.7152 * g + 0.0722 * b;
                    store(luma, (y + dy) * width + x + dx, 1023.0 * l);
                    cb += (b - l) / 1.8556;
                    cr += (r - l) / 1.5748;
                }
            }
            let i = y / 2 * width + x;
            store(chroma, i, 512.0 + cb * (1023.0 / 4.0));
            store(chroma, i + 1, 512.0 + cr * (1023.0 / 4.0));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn grayscale_text_and_mixed_color_survive_the_p010_and_sdr_paths() {
        let (width, height) = (16, 4);
        let sample = |x: usize, y: usize| match x {
            0..=7 => [x as f32 * 0.5; 3],
            8..=11 => {
                if x == 9 || y == 1 {
                    [1.0; 3]
                } else {
                    [0.0; 3]
                }
            }
            _ => [0.4, 0.1, 0.2],
        };
        let mut p010 = vec![0; width * height * 3];
        scrgb_to_p010((width, height), sample, &mut p010);
        let mut bgra = vec![0; width * height * 4];
        let (y, uv) = p010.split_at(width * height * 2);
        p010_to_bgra(Plane { data: y, stride: width * 2 }, Plane { data: uv, stride: width * 2 }, width, height, &mut bgra);
        let bytes = |x, y| &bgra[(y * width + x) * 4..][..4];
        for x in 0..7 {
            assert!(bytes(x, 0)[0] < bytes(x + 1, 0)[0]);
        }
        assert!(bytes(9, 0)[0] > 220 && bytes(8, 0)[0] < 2);
        let expected = scrgb_to_sdr(sample(12, 0));
        for (actual, expected) in bytes(12, 0).iter().zip(expected) {
            assert!(actual.abs_diff(expected) <= 2);
        }
    }
}
