//! Offline grayscale QR code detector and decoder (ISO/IEC 18004 Versions 1..=18, Byte mode, EC levels L/M/Q/H)
//! for camera Y-plane frames on Android without Google Play Services or external dependencies.

use std::cmp::Ordering;

/// `(ec_codewords_per_block, num_blocks)` indexed by `[ec_index][version - 1]`,
/// where `ec_index` matches format indicator bits: `0 = M (00)`, `1 = L (01)`, `2 = H (10)`, `3 = Q (11)`.
const EC_SPECS: [[(usize, usize); 18]; 4] = [
    // 0 (00): Level M
    [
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
    ],
    // 1 (01): Level L
    [
        (7, 1),
        (10, 1),
        (15, 1),
        (20, 1),
        (26, 1),
        (18, 2),
        (20, 2),
        (24, 2),
        (30, 2),
        (18, 4),
        (20, 4),
        (24, 4),
        (26, 4),
        (30, 4),
        (22, 6),
        (24, 6),
        (28, 6),
        (30, 6),
    ],
    // 2 (10): Level H
    [
        (17, 1),
        (28, 1),
        (22, 2),
        (16, 4),
        (22, 4),
        (28, 4),
        (26, 5),
        (26, 6),
        (24, 8),
        (28, 8),
        (24, 11),
        (28, 11),
        (22, 16),
        (24, 16),
        (24, 18),
        (30, 16),
        (28, 19),
        (28, 21),
    ],
    // 3 (11): Level Q
    [
        (13, 1),
        (22, 1),
        (18, 2),
        (26, 2),
        (18, 4),
        (24, 4),
        (18, 6),
        (22, 6),
        (20, 8),
        (24, 8),
        (28, 8),
        (26, 10),
        (24, 12),
        (20, 16),
        (30, 12),
        (24, 17),
        (28, 16),
        (28, 18),
    ],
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

#[derive(Clone, Copy, Debug)]
struct FinderCenter {
    x: f64,
    y: f64,
    module_size: f64,
    hits: usize,
}

/// Decodes a UTF-8 QR code from an 8-bit grayscale buffer (`y_plane`), returning `Some(text)` when found.
pub fn decode_luminance(y_plane: &[u8], width: usize, height: usize, row_stride: usize) -> Option<String> {
    if width < 29 || height < 29 || row_stride < width || y_plane.len() < row_stride.checked_mul(height - 1)?.checked_add(width)? {
        return None;
    }
    let bitmap = adaptive_threshold(y_plane, width, height, row_stride);
    let centers = find_finder_patterns(&bitmap, width, height);
    if centers.len() < 3 {
        return None;
    }

    // Try top candidates (up to 6 strongest finder centers).
    let limit = centers.len().min(6);
    for i in 0..limit {
        for j in (i + 1)..limit {
            for k in (j + 1)..limit {
                if let Some((tl, tr, bl)) = order_finder_triple(centers[i], centers[j], centers[k])
                    && let Some(decoded) = extract_and_decode(&bitmap, width, height, tl, tr, bl)
                {
                    return Some(decoded);
                }
            }
        }
    }
    None
}

/// Decodes directly from a sampled `size x size` boolean module matrix.
pub fn decode_matrix(size: usize, modules: &[bool]) -> Option<String> {
    if size < 21 || !(size - 17).is_multiple_of(4) || modules.len() != size * size {
        return None;
    }
    let version = (size - 17) / 4;
    if !(1..=18).contains(&version) {
        return None;
    }
    let (ec_index, mask) = read_format_info(size, modules)?;
    let is_function = build_function_mask(version, size);
    let mut unmasked = modules.to_vec();
    for y in 0..size {
        for x in 0..size {
            let idx = y * size + x;
            if !is_function[idx] && mask_bit(mask, x, y) {
                unmasked[idx] = !unmasked[idx];
            }
        }
    }
    let raw_codewords = read_codewords(size, &unmasked, &is_function);
    let (ec_per_block, num_blocks) = EC_SPECS[ec_index][version - 1];
    let total_cw = raw_codewords.len();
    if total_cw <= ec_per_block * num_blocks {
        return None;
    }
    let data_bytes = deinterleave_and_correct(&raw_codewords, ec_per_block, num_blocks)?;
    parse_byte_mode_payload(version, &data_bytes)
}

fn adaptive_threshold(y_plane: &[u8], width: usize, height: usize, stride: usize) -> Vec<bool> {
    let block = 16usize;
    let gw = width.div_ceil(block);
    let gh = height.div_ceil(block);
    let mut means = vec![128u8; gw * gh];
    for by in 0..gh {
        let y0 = by * block;
        let y1 = (y0 + block).min(height);
        for bx in 0..gw {
            let x0 = bx * block;
            let x1 = (x0 + block).min(width);
            let mut sum = 0u32;
            let mut min_v = 255u8;
            let mut max_v = 0u8;
            for y in y0..y1 {
                let row = &y_plane[y * stride + x0..y * stride + x1];
                for &v in row {
                    sum += u32::from(v);
                    min_v = min_v.min(v);
                    max_v = max_v.max(v);
                }
            }
            let count = ((x1 - x0) * (y1 - y0)) as u32;
            let avg = (sum / count) as u8;
            means[by * gw + bx] = if max_v.saturating_sub(min_v) <= 18 { min_v / 2 } else { avg.saturating_sub(4) };
        }
    }

    let mut out = vec![false; width * height];
    for y in 0..height {
        let by = (y / block).clamp(0, gh - 1);
        for x in 0..width {
            let bx = (x / block).clamp(0, gw - 1);
            let mut sum = 0u32;
            let mut n = 0u32;
            for ny in by.saturating_sub(1)..=(by + 1).min(gh - 1) {
                for nx in bx.saturating_sub(1)..=(bx + 1).min(gw - 1) {
                    sum += u32::from(means[ny * gw + nx]);
                    n += 1;
                }
            }
            let thresh = (sum / n) as u8;
            out[y * width + x] = y_plane[y * stride + x] <= thresh;
        }
    }
    out
}

fn ratio_matches(counts: &[usize; 5]) -> bool {
    let total: usize = counts.iter().sum();
    if total < 7 || counts.contains(&0) {
        return false;
    }
    // Scale by 16 for integer precision: unit = total * 16 / 7.
    let unit = (total * 16) / 7;
    let max_var = unit * 3 / 4; // 75% tolerance for slight camera blur/tilt
    let check = |c: usize, mult: usize| (c * 16).abs_diff(unit * mult) <= max_var * mult.max(1);
    check(counts[0], 1) && check(counts[1], 1) && check(counts[2], 3) && check(counts[3], 1) && check(counts[4], 1)
}

fn cross_check_vertical(bitmap: &[bool], width: usize, height: usize, start_y: usize, center_x: usize, max_count: usize, total_h: usize) -> Option<f64> {
    if center_x >= width || start_y >= height || !bitmap[start_y * width + center_x] {
        return None;
    }
    let mut counts = [0usize; 5];
    let mut y = start_y;
    while bitmap[y * width + center_x] {
        counts[2] += 1;
        if y == 0 {
            return None;
        }
        y -= 1;
    }
    while !bitmap[y * width + center_x] && counts[1] <= max_count {
        counts[1] += 1;
        if y == 0 {
            return None;
        }
        y -= 1;
    }
    if counts[1] > max_count {
        return None;
    }
    while bitmap[y * width + center_x] && counts[0] <= max_count {
        counts[0] += 1;
        if y == 0 {
            break;
        }
        y -= 1;
    }
    if counts[0] > max_count {
        return None;
    }

    y = start_y + 1;
    while y < height && bitmap[y * width + center_x] {
        counts[2] += 1;
        y += 1;
    }
    if y >= height {
        return None;
    }
    while y < height && !bitmap[y * width + center_x] && counts[3] <= max_count {
        counts[3] += 1;
        y += 1;
    }
    if y >= height || counts[3] > max_count {
        return None;
    }
    while y < height && bitmap[y * width + center_x] && counts[4] <= max_count {
        counts[4] += 1;
        y += 1;
    }
    if counts[4] > max_count {
        return None;
    }
    let total_v: usize = counts.iter().sum();
    if total_v.abs_diff(total_h) * 5 >= total_h * 2 || !ratio_matches(&counts) {
        return None;
    }
    Some(y as f64 - counts[4] as f64 - counts[3] as f64 - counts[2] as f64 / 2.0)
}

fn find_finder_patterns(bitmap: &[bool], width: usize, height: usize) -> Vec<FinderCenter> {
    let mut centers: Vec<FinderCenter> = Vec::new();
    let step = (height / 240).max(1);
    for y in (0..height).step_by(step) {
        let mut counts = [0usize; 5];
        let mut state = 0usize;
        for x in 0..width {
            if bitmap[y * width + x] {
                if state & 1 == 1 {
                    state += 1;
                }
                counts[state] += 1;
            } else if state & 1 == 1 {
                counts[state] += 1;
            } else if state == 4 {
                if ratio_matches(&counts) {
                    let total_h: usize = counts.iter().sum();
                    let cx = x as f64 - counts[4] as f64 - counts[3] as f64 - counts[2] as f64 / 2.0;
                    if let Some(cy) = cross_check_vertical(bitmap, width, height, y, cx as usize, counts[2] * 2, total_h) {
                        let module = (total_h as f64) / 7.0;
                        merge_center(&mut centers, cx, cy, module);
                    }
                }
                counts = [counts[2], counts[3], counts[4], 1, 0];
                state = 3;
            } else {
                state += 1;
                counts[state] += 1;
            }
        }
        if state == 4 && ratio_matches(&counts) {
            let total_h: usize = counts.iter().sum();
            let cx = width as f64 - counts[4] as f64 - counts[3] as f64 - counts[2] as f64 / 2.0;
            if let Some(cy) = cross_check_vertical(bitmap, width, height, y, cx as usize, counts[2] * 2, total_h) {
                merge_center(&mut centers, cx, cy, (total_h as f64) / 7.0);
            }
        }
    }
    centers.sort_by_key(|a| std::cmp::Reverse(a.hits));
    centers
}

fn merge_center(centers: &mut Vec<FinderCenter>, cx: f64, cy: f64, module: f64) {
    for existing in centers.iter_mut() {
        let dist = (existing.x - cx).hypot(existing.y - cy);
        let smaller_module = existing.module_size.min(module);
        // Keep nearby data patterns with longer runs from shifting a true finder center.
        if dist <= smaller_module && (existing.module_size - module).abs() <= smaller_module / 2.0 {
            let n = existing.hits as f64;
            existing.x = (existing.x * n + cx) / (n + 1.0);
            existing.y = (existing.y * n + cy) / (n + 1.0);
            existing.module_size = (existing.module_size * n + module) / (n + 1.0);
            existing.hits += 1;
            return;
        }
    }
    centers.push(FinderCenter { x: cx, y: cy, module_size: module, hits: 1 });
}

fn order_finder_triple(a: FinderCenter, b: FinderCenter, c: FinderCenter) -> Option<(FinderCenter, FinderCenter, FinderCenter)> {
    let d_ab = (a.x - b.x).hypot(a.y - b.y);
    let d_bc = (b.x - c.x).hypot(b.y - c.y);
    let d_ac = (a.x - c.x).hypot(a.y - c.y);

    // Longest side is opposite the top-left corner.
    let (tl, mut p1, mut p2, s1, s2, hyp) = if d_bc >= d_ab && d_bc >= d_ac {
        (a, b, c, d_ab, d_ac, d_bc)
    } else if d_ac >= d_ab && d_ac >= d_bc {
        (b, a, c, d_ab, d_bc, d_ac)
    } else {
        (c, a, b, d_ac, d_bc, d_ab)
    };

    if s1 < 10.0 || s2 < 10.0 || (s1 - s2).abs() > s1.max(s2) * 0.35 {
        return None;
    }
    // Right-triangle check: hyp ~ sqrt(s1^2 + s2^2).
    let expected_hyp = s1.hypot(s2);
    if (hyp - expected_hyp).abs() > expected_hyp * 0.25 {
        return None;
    }

    // Cross product `(p1 - tl) x (p2 - tl)`: positive in image coords (y down) means p1 is TR and p2 is BL.
    let cross = (p1.x - tl.x) * (p2.y - tl.y) - (p1.y - tl.y) * (p2.x - tl.x);
    if cross < 0.0 {
        std::mem::swap(&mut p1, &mut p2);
    }
    Some((tl, p1, p2))
}

fn find_alignment_near(bitmap: &[bool], width: usize, height: usize, est_x: f64, est_y: f64, module: f64) -> Option<(f64, f64)> {
    let radius = (module * 4.5).ceil() as isize;
    let cx0 = est_x.round() as isize;
    let cy0 = est_y.round() as isize;
    let mut best: Option<(f64, f64, f64)> = None;

    for dy in -radius..=radius {
        let y = cy0 + dy;
        if y < 2 || y >= height as isize - 2 {
            continue;
        }
        let yu = y as usize;
        let x_min = (cx0 - radius).max(2) as usize;
        let x_max = (cx0 + radius).min(width as isize - 3) as usize;
        if x_min >= x_max {
            continue;
        }
        let mut counts = [0usize; 3];
        let mut state = 0usize;
        for x in x_min..=x_max {
            let dark = bitmap[yu * width + x];
            if !dark {
                if state == 1 {
                    state = 2;
                }
                counts[state] += 1;
            } else if state == 1 {
                counts[1] += 1;
            } else if state == 2 {
                let total = counts[0] + counts[1] + counts[2];
                if counts[0] > 0
                    && counts[1] > 0
                    && counts[2] > 0
                    && (counts[0] as f64 - module).abs() <= module * 0.85
                    && (counts[1] as f64 - module).abs() <= module * 0.85
                    && (counts[2] as f64 - module).abs() <= module * 0.85
                {
                    let ax = x as f64 - counts[2] as f64 - counts[1] as f64 / 2.0;
                    if let Some(ay) = verify_alignment_vertical(bitmap, width, height, yu, ax as usize, module, total) {
                        let dist = (ax - est_x).hypot(ay - est_y);
                        if best.is_none_or(|b| dist < b.2) {
                            best = Some((ax, ay, dist));
                        }
                    }
                }
                counts = [counts[2], 1, 0];
                state = 1;
            } else {
                state = 1;
                counts[1] = 1;
            }
        }
    }
    best.map(|(x, y, _)| (x, y))
}

fn verify_alignment_vertical(bitmap: &[bool], width: usize, height: usize, y0: usize, x: usize, module: f64, _total_h: usize) -> Option<f64> {
    if x >= width || !bitmap[y0 * width + x] {
        return None;
    }
    let max_c = (module * 2.2).ceil() as usize + 1;
    let mut c = [0usize; 3];
    let mut y = y0;
    while bitmap[y * width + x] && c[1] <= max_c {
        c[1] += 1;
        if y == 0 {
            return None;
        }
        y -= 1;
    }
    while !bitmap[y * width + x] && c[0] <= max_c {
        c[0] += 1;
        if y == 0 {
            break;
        }
        y -= 1;
    }
    y = y0 + 1;
    while y < height && bitmap[y * width + x] && c[1] <= max_c {
        c[1] += 1;
        y += 1;
    }
    while y < height && !bitmap[y * width + x] && c[2] <= max_c {
        c[2] += 1;
        y += 1;
    }
    if c.contains(&0)
        || (c[0] as f64 - module).abs() > module * 0.85
        || (c[1] as f64 - module).abs() > module * 0.85
        || (c[2] as f64 - module).abs() > module * 0.85
    {
        return None;
    }
    Some(y as f64 - c[2] as f64 - c[1] as f64 / 2.0)
}

fn solve_homography(src: [(f64, f64); 4], dst: [(f64, f64); 4]) -> Option<[f64; 9]> {
    let mut a = [[0.0f64; 9]; 8];
    for i in 0..4 {
        let (x, y) = src[i];
        let (u, v) = dst[i];
        a[i * 2] = [x, y, 1.0, 0.0, 0.0, 0.0, -x * u, -y * u, u];
        a[i * 2 + 1] = [0.0, 0.0, 0.0, x, y, 1.0, -x * v, -y * v, v];
    }
    for col in 0..8 {
        let mut pivot = col;
        for row in (col + 1)..8 {
            if a[row][col].abs() > a[pivot][col].abs() {
                pivot = row;
            }
        }
        if a[pivot][col].abs() < 1e-9 {
            return None;
        }
        a.swap(col, pivot);
        let div = a[col][col];
        for item in a[col].iter_mut().skip(col) {
            *item /= div;
        }
        for row in 0..8 {
            if row != col {
                let factor = a[row][col];
                for c in col..9 {
                    a[row][c] -= factor * a[col][c];
                }
            }
        }
    }
    Some([a[0][8], a[1][8], a[2][8], a[3][8], a[4][8], a[5][8], a[6][8], a[7][8], 1.0])
}

fn extract_and_decode(bitmap: &[bool], width: usize, height: usize, tl: FinderCenter, tr: FinderCenter, bl: FinderCenter) -> Option<String> {
    let avg_module = (tl.module_size + tr.module_size + bl.module_size) / 3.0;
    let dist_top = (tr.x - tl.x).hypot(tr.y - tl.y);
    let dist_left = (bl.x - tl.x).hypot(bl.y - tl.y);
    let est_dim = (((dist_top + dist_left) / (2.0 * avg_module)).round() as isize) + 7;
    let base_version = ((est_dim - 17 + 2).div_euclid(4)).clamp(1, 18) as usize;

    for candidate_v in [base_version, base_version.saturating_sub(1).max(1), (base_version + 1).min(18)] {
        let size = 17 + candidate_v * 4;
        let span = (size - 7) as f64;
        let est_br_x = tl.x + (tr.x - tl.x) * ((span - 3.0) / span) + (bl.x - tl.x) * ((span - 3.0) / span);
        let est_br_y = tl.y + (tr.y - tl.y) * ((span - 3.0) / span) + (bl.y - tl.y) * ((span - 3.0) / span);

        let h = if candidate_v >= 2 {
            let align = find_alignment_near(bitmap, width, height, est_br_x, est_br_y, avg_module).unwrap_or((est_br_x, est_br_y));
            solve_homography(
                [(3.5, 3.5), (size as f64 - 3.5, 3.5), (3.5, size as f64 - 3.5), (size as f64 - 6.5, size as f64 - 6.5)],
                [(tl.x, tl.y), (tr.x, tr.y), (bl.x, bl.y), align],
            )?
        } else {
            let br = (tl.x + (tr.x - tl.x) + (bl.x - tl.x), tl.y + (tr.y - tl.y) + (bl.y - tl.y));
            solve_homography(
                [(3.5, 3.5), (size as f64 - 3.5, 3.5), (3.5, size as f64 - 3.5), (size as f64 - 3.5, size as f64 - 3.5)],
                [(tl.x, tl.y), (tr.x, tr.y), (bl.x, bl.y), br],
            )?
        };

        let mut sampled = vec![false; size * size];
        for my in 0..size {
            let v = my as f64 + 0.5;
            for mx in 0..size {
                let u = mx as f64 + 0.5;
                let denom = h[6] * u + h[7] * v + h[8];
                if denom.abs() < 1e-6 {
                    continue;
                }
                let px = ((h[0] * u + h[1] * v + h[2]) / denom).round() as isize;
                let py = ((h[3] * u + h[4] * v + h[5]) / denom).round() as isize;
                if px >= 0 && px < width as isize && py >= 0 && py < height as isize {
                    sampled[my * size + mx] = bitmap[py as usize * width + px as usize];
                }
            }
        }
        if let Some(text) = decode_matrix(size, &sampled) {
            return Some(text);
        }
    }
    None
}

fn read_format_info(size: usize, modules: &[bool]) -> Option<(usize, u8)> {
    let mut f1 = 0u32;
    let set_bit = |acc: &mut u32, idx: usize, dark: bool| {
        if dark {
            *acc |= 1 << idx;
        }
    };
    for i in 0..=5 {
        set_bit(&mut f1, i, modules[i * size + 8]);
    }
    set_bit(&mut f1, 6, modules[7 * size + 8]);
    set_bit(&mut f1, 7, modules[8 * size + 8]);
    set_bit(&mut f1, 8, modules[8 * size + 7]);
    for i in 9..=14 {
        set_bit(&mut f1, i, modules[8 * size + (14 - i)]);
    }

    let mut f2 = 0u32;
    for i in 0..8 {
        set_bit(&mut f2, i, modules[8 * size + (size - 1 - i)]);
    }
    for i in 8..15 {
        set_bit(&mut f2, i, modules[(size - 15 + i) * size + 8]);
    }

    let mut best: Option<(u32, usize, u8)> = None;
    for data in 0u32..32 {
        let mut rem = data;
        for _ in 0..10 {
            rem = (rem << 1) ^ ((rem >> 9) * 0x537);
        }
        let encoded = ((data << 10) | rem) ^ 0x5412;
        for observed in [f1, f2] {
            let dist = (encoded ^ observed).count_ones();
            if dist <= 3 && best.is_none_or(|b| dist < b.0) {
                best = Some((dist, (data >> 3) as usize, (data & 0b111) as u8));
            }
        }
    }
    best.map(|(_, ec, mask)| (ec, mask))
}

fn build_function_mask(version: usize, size: usize) -> Vec<bool> {
    let mut is_fn = vec![false; size * size];
    for i in 0..size {
        is_fn[i * size + 6] = true;
        is_fn[6 * size + i] = true;
    }
    for (cx, cy) in [(3isize, 3isize), (size as isize - 4, 3), (3, size as isize - 4)] {
        for dy in -4..=4 {
            for dx in -4..=4 {
                let x = cx + dx;
                let y = cy + dy;
                if x >= 0 && x < size as isize && y >= 0 && y < size as isize {
                    is_fn[y as usize * size + x as usize] = true;
                }
            }
        }
    }
    let centers = ALIGNMENT_CENTERS[version - 1];
    for (iy, &cy) in centers.iter().enumerate() {
        for (ix, &cx) in centers.iter().enumerate() {
            let overlaps = (ix == 0 && iy == 0) || (ix == 0 && iy == centers.len() - 1) || (ix == centers.len() - 1 && iy == 0);
            if !overlaps {
                for dy in -2isize..=2 {
                    for dx in -2isize..=2 {
                        is_fn[(cy as isize + dy) as usize * size + (cx as isize + dx) as usize] = true;
                    }
                }
            }
        }
    }
    for i in 0..=8 {
        if i != 6 {
            is_fn[i * size + 8] = true;
            is_fn[8 * size + i] = true;
        }
    }
    for i in 0..8 {
        is_fn[8 * size + (size - 1 - i)] = true;
    }
    for i in 0..=7 {
        is_fn[(size - 1 - i) * size + 8] = true;
    }
    if version >= 7 {
        for i in 0..18 {
            let a = size - 11 + (i % 3);
            let b = i / 3;
            is_fn[a * size + b] = true;
            is_fn[b * size + a] = true;
        }
    }
    is_fn
}

fn mask_bit(mask: u8, x: usize, y: usize) -> bool {
    match mask {
        0 => (x + y).is_multiple_of(2),
        1 => y.is_multiple_of(2),
        2 => x.is_multiple_of(3),
        3 => (x + y).is_multiple_of(3),
        4 => (y / 2 + x / 3).is_multiple_of(2),
        5 => (x * y) % 2 + (x * y) % 3 == 0,
        6 => ((x * y) % 2 + (x * y) % 3).is_multiple_of(2),
        _ => ((x + y) % 2 + (x * y) % 3).is_multiple_of(2),
    }
}

fn read_codewords(size: usize, modules: &[bool], is_function: &[bool]) -> Vec<u8> {
    let mut bits = Vec::with_capacity(size * size);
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
                    bits.push(modules[y * size + x]);
                }
            }
        }
        upward = !upward;
        right -= 2;
    }
    bits.as_chunks::<8>().0.iter().map(|chunk| chunk.iter().fold(0u8, |acc, &b| (acc << 1) | u8::from(b))).collect()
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

fn gf_pow(mut base: u8, mut exp: usize) -> u8 {
    let mut acc = 1u8;
    while exp > 0 {
        if exp & 1 == 1 {
            acc = gf_mul(acc, base);
        }
        base = gf_mul(base, base);
        exp >>= 1;
    }
    acc
}

fn gf_inv(x: u8) -> u8 {
    gf_pow(x, 254)
}

fn rs_correct_block(block: &mut [u8], ec_len: usize) -> bool {
    let n = block.len();
    let mut syndromes = vec![0u8; ec_len];
    let mut all_zero = true;
    for (i, slot) in syndromes.iter_mut().enumerate() {
        let root = gf_pow(0x02, i);
        let mut eval = 0u8;
        for &b in block.iter() {
            eval = gf_mul(eval, root) ^ b;
        }
        *slot = eval;
        if eval != 0 {
            all_zero = false;
        }
    }
    if all_zero {
        return true;
    }

    // Berlekamp-Massey error locator polynomial C(x).
    let mut c = vec![0u8; ec_len + 1];
    let mut b_poly = vec![0u8; ec_len + 1];
    c[0] = 1;
    b_poly[0] = 1;
    let mut l = 0usize;
    let mut m = 1usize;
    let mut b_scalar = 1u8;

    for step in 0..ec_len {
        let mut discrepancy = syndromes[step];
        for i in 1..=l {
            discrepancy ^= gf_mul(c[i], syndromes[step - i]);
        }
        if discrepancy == 0 {
            m += 1;
        } else {
            let prev_c = c.clone();
            let scale = gf_mul(discrepancy, gf_inv(b_scalar));
            for i in 0..=(ec_len - m) {
                c[i + m] ^= gf_mul(scale, b_poly[i]);
            }
            if 2 * l <= step {
                l = step + 1 - l;
                b_poly = prev_c;
                b_scalar = discrepancy;
                m = 1;
            } else {
                m += 1;
            }
        }
    }
    if l * 2 > ec_len {
        return false;
    }

    // Chien search for error positions.
    let mut err_positions = Vec::with_capacity(l);
    for pos in 0..n {
        let x_inv = gf_inv(gf_pow(0x02, pos));
        let mut sum = 0u8;
        let mut term = 1u8;
        for &coeff in c.iter().take(l + 1) {
            sum ^= gf_mul(coeff, term);
            term = gf_mul(term, x_inv);
        }
        if sum == 0 {
            err_positions.push(pos);
        }
    }
    if err_positions.len() != l {
        return false;
    }

    // Error evaluator polynomial Omega(x) = S(x) * C(x) mod x^ec_len.
    let mut omega = vec![0u8; ec_len];
    for i in 0..ec_len {
        for j in 0..=i.min(l) {
            omega[i] ^= gf_mul(syndromes[i - j], c[j]);
        }
    }

    // Forney's algorithm.
    for &pos in &err_positions {
        let x = gf_pow(0x02, pos);
        let x_inv = gf_inv(x);
        let mut num = 0u8;
        let mut p = 1u8;
        for &w in &omega {
            num ^= gf_mul(w, p);
            p = gf_mul(p, x_inv);
        }
        num = gf_mul(num, x);

        let mut den = 0u8;
        let mut p2 = 1u8;
        for i in (1..=l).step_by(2) {
            den ^= gf_mul(c[i], p2);
            p2 = gf_mul(p2, gf_mul(x_inv, x_inv));
        }
        if den == 0 {
            return false;
        }
        let magnitude = gf_mul(num, gf_inv(den));
        block[n - 1 - pos] ^= magnitude;
    }

    // Verify corrected syndromes are all zero.
    for i in 0..ec_len {
        let root = gf_pow(0x02, i);
        let eval = block.iter().fold(0u8, |acc, &b| gf_mul(acc, root) ^ b);
        if eval != 0 {
            return false;
        }
    }
    true
}

fn deinterleave_and_correct(codewords: &[u8], ec_per_block: usize, num_blocks: usize) -> Option<Vec<u8>> {
    let total_data = codewords.len().checked_sub(ec_per_block * num_blocks)?;
    let short_len = total_data / num_blocks;
    let num_long = total_data % num_blocks;
    let num_short = num_blocks - num_long;
    let max_data_len = short_len + usize::from(num_long > 0);

    let mut blocks: Vec<Vec<u8>> = (0..num_blocks).map(|idx| Vec::with_capacity(short_len + usize::from(idx >= num_short) + ec_per_block)).collect();

    let mut cursor = 0usize;
    for col in 0..max_data_len {
        for (idx, blk) in blocks.iter_mut().enumerate() {
            let cap = short_len + usize::from(idx >= num_short);
            if col < cap {
                blk.push(*codewords.get(cursor)?);
                cursor += 1;
            }
        }
    }
    for _ in 0..ec_per_block {
        for blk in &mut blocks {
            blk.push(*codewords.get(cursor)?);
            cursor += 1;
        }
    }

    let mut data_out = Vec::with_capacity(total_data);
    for (idx, mut blk) in blocks.into_iter().enumerate() {
        if !rs_correct_block(&mut blk, ec_per_block) {
            return None;
        }
        let data_len = short_len + usize::from(idx >= num_short);
        data_out.extend_from_slice(&blk[..data_len]);
    }
    Some(data_out)
}

fn parse_byte_mode_payload(version: usize, data_bytes: &[u8]) -> Option<String> {
    let mut bits = Vec::with_capacity(data_bytes.len() * 8);
    for &b in data_bytes {
        for shift in (0..8).rev() {
            bits.push(((b >> shift) & 1) != 0);
        }
    }
    let take = |offset: &mut usize, n: usize| -> Option<usize> {
        if *offset + n > bits.len() {
            return None;
        }
        let val = bits[*offset..*offset + n].iter().fold(0usize, |acc, &b| (acc << 1) | usize::from(b));
        *offset += n;
        Some(val)
    };

    let mut cursor = 0usize;
    let mut result = Vec::new();
    while cursor + 4 <= bits.len() {
        let mode = take(&mut cursor, 4)?;
        match mode.cmp(&0b0100) {
            Ordering::Less if mode == 0 => break, // Terminator 0000
            Ordering::Equal => {
                let count_bits = if version <= 9 { 8 } else { 16 };
                let byte_len = take(&mut cursor, count_bits)?;
                if cursor + byte_len * 8 > bits.len() {
                    return None;
                }
                for _ in 0..byte_len {
                    result.push(take(&mut cursor, 8)? as u8);
                }
            }
            _ => return None,
        }
    }
    String::from_utf8(result).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::invitation::ConnectionInvitation;
    use crate::pairing::PairingKey;
    use crate::qr::QrMatrix;

    #[test]
    fn decodes_rendered_luminance_with_margins_gradients_and_symbol_errors() {
        // This fixture places a second finder-like pattern next to the IPv6 QR's top-right corner.
        let key = PairingKey::parse("5D16694E-47C7A57D-CD884B7B-C19E0754-442074FF-51EBFE52-534A1A1F-AB3B6D6F").unwrap();
        for addr in ["192.168.1.10", "2001:db8::5", "studio.local"] {
            let inv = ConnectionInvitation::new(addr, 5908, &key).unwrap();
            let qr = QrMatrix::encode_bytes(inv.text().as_bytes()).unwrap();

            // 1. Corrupt several modules in the matrix to exercise Reed-Solomon error correction.
            let n = qr.size();
            let mut damaged: Vec<bool> = (0..n * n).map(|i| qr.get(i % n, i / n)).collect();
            for flip in [n * 12 + 15, n * 20 + 22, n * 30 + 18] {
                damaged[flip] = !damaged[flip];
            }
            assert_eq!(decode_matrix(n, &damaged).as_deref(), Some(inv.text().as_str()));

            // 2. Render into a synthetic camera Y-plane with uneven lighting gradient and stride padding.
            let scale = 6usize;
            let margin = 10usize;
            let width = (n + margin * 2) * scale + 13;
            let height = (n + margin * 2) * scale + 9;
            let stride = width + 32;
            let mut y_plane = vec![220u8; stride * height];
            for py in 0..height {
                for px in 0..width {
                    let bg = (200 + ((px + py) % 45)) as u8;
                    let mx = (px / scale).wrapping_sub(margin);
                    let my = (py / scale).wrapping_sub(margin);
                    let dark = mx < n && my < n && qr.get(mx, my);
                    y_plane[py * stride + px] = if dark { 28 } else { bg };
                }
            }
            assert_eq!(decode_luminance(&y_plane, width, height, stride).as_deref(), Some(inv.text().as_str()), "failed luminance decode for {addr}");
        }
    }
}
