//! Keep a newly opened session canvas within the monitor’s available area.
use windows::Win32::Foundation::{HWND, RECT};
use windows::Win32::UI::HiDpi::AdjustWindowRectExForDpi;
use windows::Win32::UI::WindowsAndMessaging::*;

const FRAME_STYLE: WINDOW_STYLE = WINDOW_STYLE(WS_OVERLAPPEDWINDOW.0 | WS_CLIPCHILDREN.0);

pub(super) fn window_frame(dpi: u32, width: i32, height: i32) -> RECT {
    let mut rect = RECT { right: (width * dpi as i32 + 48) / 96, bottom: (height * dpi as i32 + 48) / 96, ..Default::default() };
    let _ = unsafe { AdjustWindowRectExForDpi(&mut rect, FRAME_STYLE, false, WINDOW_EX_STYLE(0), dpi) };
    rect
}

/// The monitor Windows assigns to a new window can have a different scale
/// from the system DPI. Use its real frame insets, including custom themes.
fn outer_size(window: HWND, dpi: u32, width: i32, height: i32) -> (i32, i32) {
    let mut outer = RECT::default();
    let mut client = RECT::default();
    if unsafe { GetWindowRect(window, &mut outer).is_ok() && GetClientRect(window, &mut client).is_ok() }
        && client.right > 0
        && client.bottom > 0
        && !unsafe { IsIconic(window).as_bool() }
    {
        let inset_x = (outer.right - outer.left - client.right).max(0);
        let inset_y = (outer.bottom - outer.top - client.bottom).max(0);
        ((width * dpi as i32 + 48) / 96 + inset_x, (height * dpi as i32 + 48) / 96 + inset_y)
    } else {
        let frame = window_frame(dpi, width, height);
        (frame.right - frame.left, frame.bottom - frame.top)
    }
}

pub(super) fn work_area(rect: &RECT) -> Option<RECT> {
    use windows::Win32::Graphics::Gdi::{GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromRect};
    let mut monitor = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
    let ok = unsafe { GetMonitorInfoW(MonitorFromRect(rect, MONITOR_DEFAULTTONEAREST), &mut monitor) };
    let area = monitor.rcWork;
    (ok.as_bool() && area.right > area.left && area.bottom > area.top).then_some(area)
}

fn position_window(window: HWND, requested: RECT) {
    let mut w = requested.right - requested.left;
    let mut h = requested.bottom - requested.top;
    let (mut x, mut y) = (requested.left, requested.top);
    if let Some(area) = work_area(&requested) {
        w = w.min(area.right - area.left);
        h = h.min(area.bottom - area.top);
        x = x.clamp(area.left, area.right - w);
        y = y.clamp(area.top, area.bottom - h);
    }
    let _ = unsafe { SetWindowPos(window, None, x, y, w, h, SWP_NOZORDER | SWP_NOACTIVATE) };
}

pub(super) fn fit_initial_window(window: HWND, dpi: u32, desired: (i32, i32), minimum: (i32, i32)) {
    let mut initial = RECT::default();
    if unsafe { GetWindowRect(window, &mut initial) }.is_ok() {
        let (w, h) = outer_size(window, dpi, desired.0.max(minimum.0), desired.1.max(minimum.1));
        position_window(window, RECT { right: initial.left + w, bottom: initial.top + h, ..initial });
    }
}
