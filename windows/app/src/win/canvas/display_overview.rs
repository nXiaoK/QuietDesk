//! A local, read-only window over the currently presented display sessions.

use super::*;
use windows::Win32::Graphics::Gdi::*;

const CLASS: PCWSTR = w!("QuietDeskDisplayOverview");
const REFRESH: usize = 1;
const OVERVIEW: PCWSTR = w!("QuietDesk.DisplayOverview");

pub(super) unsafe fn open(source: HWND, stitched: bool) -> windows::core::Result<()> {
    unsafe {
        let previous = HWND(GetPropW(source, OVERVIEW).0);
        if !previous.is_invalid() {
            let _ = DestroyWindow(previous);
        }
        let instance: HINSTANCE = GetModuleHandleW(None)?.into();
        RegisterClassW(&WNDCLASSW {
            hInstance: instance,
            hCursor: LoadCursorW(None, IDC_ARROW)?,
            lpfnWndProc: Some(procedure),
            lpszClassName: CLASS,
            ..Default::default()
        });
        let title = if stitched { w!("QuietDesk · 拼接观看") } else { w!("QuietDesk · 显示器缩略图") };
        let window = CreateWindowExW(
            WS_EX_TOOLWINDOW,
            CLASS,
            title,
            WS_OVERLAPPEDWINDOW,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            800,
            560,
            Some(source),
            None,
            Some(instance),
            Some(usize::from(stitched) as _),
        )?;
        if let Err(error) = SetPropW(source, OVERVIEW, Some(HANDLE(window.0))) {
            let _ = DestroyWindow(window);
            return Err(error);
        }
        SetTimer(Some(window), REFRESH, 500, None);
        let _ = ShowWindow(window, SW_SHOW);
        Ok(())
    }
}

unsafe extern "system" fn procedure(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    unsafe {
        match message {
            WM_NCCREATE => {
                let info = &*(lparam.0 as *const CREATESTRUCTW);
                SetWindowLongPtrW(window, GWLP_USERDATA, info.lpCreateParams as isize);
                LRESULT(1)
            }
            WM_TIMER if wparam.0 == REFRESH => {
                let _ = InvalidateRect(Some(window), None, false);
                LRESULT(0)
            }
            WM_PAINT => {
                let mut paint = PAINTSTRUCT::default();
                let dc = BeginPaint(window, &mut paint);
                let mut area = RECT::default();
                let _ = GetClientRect(window, &mut area);
                let stitched = GetWindowLongPtrW(window, GWLP_USERDATA) != 0;
                let owner = GetWindow(window, GW_OWNER).ok();
                let source = owner.and_then(|owner| (GetWindowLongPtrW(owner, GWLP_USERDATA) as *const Canvas).as_ref());
                draw(dc, area, stitched, source);
                let _ = EndPaint(window, &paint);
                LRESULT(0)
            }
            WM_KEYDOWN if wparam.0 == usize::from(VK_ESCAPE.0) => {
                let _ = DestroyWindow(window);
                LRESULT(0)
            }
            WM_DESTROY => {
                let _ = KillTimer(Some(window), REFRESH);
                if let Ok(source) = GetWindow(window, GW_OWNER) {
                    let _ = RemovePropW(source, OVERVIEW);
                }
                LRESULT(0)
            }
            _ => DefWindowProcW(window, message, wparam, lparam),
        }
    }
}

fn overlaps(a: RECT, b: RECT) -> bool {
    a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom
}

fn stitched_rectangles(displays: &[RemoteDisplayInfo], area: RECT) -> Option<Vec<RECT>> {
    let rectangles = displays
        .iter()
        .map(|display| display.bounds.map(|bounds| RECT { left: bounds.x, top: bounds.y, right: bounds.x + bounds.width, bottom: bounds.y + bounds.height }))
        .collect::<Option<Vec<_>>>()?;
    let first = *rectangles.first()?;
    let mut union = first;
    for (index, &rect) in rectangles.iter().enumerate() {
        if rectangles[..index].iter().any(|&other| overlaps(rect, other)) {
            return None;
        }
        union.left = union.left.min(rect.left);
        union.top = union.top.min(rect.top);
        union.right = union.right.max(rect.right);
        union.bottom = union.bottom.max(rect.bottom);
    }
    let width = f64::from(union.right - union.left);
    let height = f64::from(union.bottom - union.top);
    let available_width = f64::from(area.right - area.left);
    let available_height = f64::from(area.bottom - area.top);
    let scale = (available_width / width).min(available_height / height);
    let left = f64::from(area.left) + (available_width - width * scale) / 2.0;
    let top = f64::from(area.top) + (available_height - height * scale) / 2.0;
    let x = |value| (left + f64::from(value - union.left) * scale).round() as i32;
    let y = |value| (top + f64::from(value - union.top) * scale).round() as i32;
    let layout: Vec<_> =
        rectangles.into_iter().map(|rect| RECT { left: x(rect.left), top: y(rect.top), right: x(rect.right), bottom: y(rect.bottom) }).collect();
    layout.iter().all(|rect| rect.right - rect.left >= 4 && rect.bottom - rect.top >= 24).then_some(layout)
}

fn fit(area: RECT, width: i32, height: i32) -> RECT {
    let (available_width, available_height) = (area.right - area.left, area.bottom - area.top);
    let scale = (f64::from(available_width) / f64::from(width)).min(f64::from(available_height) / f64::from(height));
    let (w, h) = ((f64::from(width) * scale).round() as i32, (f64::from(height) * scale).round() as i32);
    let (left, top) = (area.left + (available_width - w) / 2, area.top + (available_height - h) / 2);
    RECT { left, top, right: left + w, bottom: top + h }
}

unsafe fn label(dc: HDC, text: &str, mut area: RECT, centered: bool) {
    let mut text: Vec<_> = text.encode_utf16().collect();
    unsafe {
        DrawTextW(dc, &mut text, &mut area, DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX | if centered { DT_CENTER } else { DT_LEFT });
    }
}

unsafe fn draw(dc: HDC, client: RECT, stitched: bool, source: Option<&Canvas>) {
    unsafe {
        let _ = FillRect(dc, &client, HBRUSH(GetStockObject(BLACK_BRUSH).0));
        SetBkMode(dc, TRANSPARENT);
        SetTextColor(dc, COLORREF(0x00ffffff));
        let _ = SelectObject(dc, GetStockObject(DEFAULT_GUI_FONT));
        let header = RECT { left: 16, top: 8, right: client.right - 16, bottom: 36 };
        let Some(source) = source.filter(|source| source.can_preview_displays()) else {
            label(dc, "未取得画面", header, false);
            return;
        };
        let displays = &source.displays.directory;
        let area = RECT { left: 16, top: 44, right: client.right - 16, bottom: client.bottom - 12 };
        if displays.is_empty() || area.right <= area.left || area.bottom <= area.top {
            return;
        }
        let stitched_rects = stitched.then(|| stitched_rectangles(displays, area)).flatten();
        label(
            dc,
            if stitched && stitched_rects.is_none() {
                "远端布局不可用，已改用缩略图排列。"
            } else {
                "仅观看 · 可从会话的屏幕菜单打开其他屏幕 · Esc 返回"
            },
            header,
            false,
        );
        let columns = if displays.len() <= 4 { 2 } else { 4 };
        let rows = displays.len().div_ceil(columns as usize) as i32;
        let cell_width = (area.right - area.left) / columns;
        let cell_height = (area.bottom - area.top) / rows;
        let members = source.display_group.borrow();
        for (index, display) in displays.iter().enumerate() {
            let mut rect = if let Some(rects) = &stitched_rects {
                rects[index]
            } else {
                let left = area.left + index as i32 % columns * cell_width;
                let top = area.top + index as i32 / columns * cell_height;
                RECT { left, top, right: left + cell_width - 8, bottom: top + cell_height - 8 }
            };
            if rect.right - rect.left < 4 || rect.bottom - rect.top < 4 {
                continue;
            }
            FrameRect(dc, &rect, HBRUSH(GetStockObject(GRAY_BRUSH).0));
            let title = RECT { bottom: (rect.top + 20).min(rect.bottom), ..rect };
            rect.top = title.bottom;
            let displayed = members.iter().find_map(|(&handle, &(selected, pending))| {
                if selected != Some(display.id) || pending.is_some() {
                    return None;
                }
                let canvas = (GetWindowLongPtrW(HWND(handle as _), GWLP_USERDATA) as *const Canvas).as_ref()?;
                canvas.preview_pixels(display)
            });
            if let Some((pixels, width, height)) = displayed {
                let picture = fit(rect, width, height);
                let info = BITMAPINFO {
                    bmiHeader: BITMAPINFOHEADER {
                        biSize: size_of::<BITMAPINFOHEADER>() as u32,
                        biWidth: width,
                        biHeight: -height,
                        biPlanes: 1,
                        biBitCount: 32,
                        biCompression: BI_RGB.0,
                        ..Default::default()
                    },
                    ..Default::default()
                };
                SetStretchBltMode(dc, HALFTONE);
                StretchDIBits(
                    dc,
                    picture.left,
                    picture.top,
                    picture.right - picture.left,
                    picture.bottom - picture.top,
                    0,
                    0,
                    width,
                    height,
                    Some(pixels.as_ptr().cast()),
                    &info,
                    DIB_RGB_COLORS,
                    SRCCOPY,
                );
            } else {
                label(dc, "未取得画面", rect, true);
            }
            label(dc, &display_label(display), title, true);
        }
    }
}

impl Canvas {
    fn can_preview_displays(&self) -> bool {
        self.connected
            && !self.closing
            && self.current_generation()
            && self.extension_tools.snapshot.is_none_or(|snapshot| snapshot.permissions().contains(SessionPermission::VIEW))
    }

    fn preview_pixels(&self, display: &RemoteDisplayInfo) -> Option<(Vec<u8>, i32, i32)> {
        if !self.can_preview_displays()
            || self.paused
            || self.pending_pause.is_some()
            || self.fresh_after.is_some()
            || self.displays.pending
            || !self.displays.directory.contains(display)
            || !self.presented_display.is_some_and(|presented| presented.id == display.id && Some(presented) == self.displays.selected)
            || !self.matches_uploaded_display()
            || !self.presented_at.is_some_and(|time| time.elapsed() < Duration::from_secs(3))
        {
            return None;
        }
        let frame = self.mailbox.frame.lock().ok()?.clone();
        if Some(frame.serial) != self.presented_serial
            || frame.display != self.presented_display
            || frame.stream != self.presented_stream
            || frame.width == 0
            || frame.height == 0
        {
            return None;
        }
        let scale = (640.0 / frame.width.max(frame.height) as f64).min(1.0);
        let width = (frame.width as f64 * scale).round().max(1.0) as usize;
        let height = (frame.height as f64 * scale).round().max(1.0) as usize;
        let mut pixels = Vec::with_capacity(width * height * 4);
        for y in 0..height {
            let row = y * frame.height / height * frame.width;
            for x in 0..width {
                let offset = (row + x * frame.width / width) * 4;
                pixels.extend_from_slice(&frame.bgra[offset..offset + 4]);
            }
        }
        Some((pixels, width as i32, height as i32))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::display::RemoteDisplayBounds;

    #[test]
    fn stitching_uses_desktop_coordinates_and_falls_back_without_layout() {
        let mut main = RemoteDisplayInfo::new(10, "Retina", 3200, 2400, true);
        let mut portrait = RemoteDisplayInfo::new(20, "Portrait", 900, 1200, false);
        let viewport = RECT { left: 0, top: 0, right: 500, bottom: 288 };
        main.bounds = Some(RemoteDisplayBounds { x: 0, y: 0, width: 1600, height: 1200 });
        assert!(stitched_rectangles(&[main.clone(), portrait.clone()], viewport).is_none());
        portrait.bounds = Some(RemoteDisplayBounds { x: -900, y: -240, width: 900, height: 1200 });
        let rectangles = stitched_rectangles(&[main, portrait], viewport).unwrap();
        assert_eq!(rectangles[0], RECT { left: 180, top: 48, right: 500, bottom: 288 });
        assert_eq!(rectangles[1], RECT { left: 0, top: 0, right: 180, bottom: 240 });
    }
}
