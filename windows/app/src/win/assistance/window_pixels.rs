/// Pack only the active columns of a selected surface. D3D can pad rows to a larger pitch.
pub(crate) fn pack_window_rows<'a>(width: usize, height: usize, pixels: &mut Vec<u8>, row: impl Fn(usize) -> &'a [u8]) {
    let row_bytes = width * 4;
    pixels.resize(row_bytes * height, 0);
    for (y, destination) in pixels.chunks_exact_mut(row_bytes).enumerate() {
        destination.copy_from_slice(row(y));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn simulated_occlusion_does_not_supply_pixels_or_padding() {
        let guest_notes = [9, 71, 213, 255];
        let private_overlay = [217, 31, 4, 255];
        let selected_surface = [guest_notes, guest_notes, private_overlay, guest_notes, guest_notes].concat();
        let simulated_desktop = [guest_notes, private_overlay, guest_notes, private_overlay].concat();
        let mut frame = vec![];
        pack_window_rows(2, 2, &mut frame, |y| &selected_surface[y * 12..y * 12 + 8]);
        assert_eq!(frame, guest_notes.repeat(4));
        assert_ne!(frame, simulated_desktop);
    }
}
