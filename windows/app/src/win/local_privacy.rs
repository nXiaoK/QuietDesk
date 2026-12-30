//! A visible local cover and a separate exit button. The capture thread owns both windows.
use super::{capture::ScreenCapture, displays, util::failed};
use quietdesk_core::error::{DeskError, Result};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use windows::Win32::Foundation::{COLORREF, HINSTANCE, HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{PCWSTR, w};

const CLASS: PCWSTR = w!("QuietDeskLocalPrivacy");
const COVER: isize = 1;
const EXIT: isize = 2;
const WITNESS_FIRST: isize = 3;
const WITNESS_SECOND: isize = 4;

#[derive(Default)]
pub(super) struct PrivacyState {
    available: AtomicBool,
    active: AtomicBool,
}

impl PrivacyState {
    pub(super) fn available(&self) -> bool {
        self.available.load(Ordering::Acquire)
    }

    pub(super) fn active(&self) -> bool {
        self.active.load(Ordering::Acquire)
    }

    pub(super) fn set_available(&self, available: bool) {
        self.available.store(available, Ordering::Release);
    }
}

pub(super) struct Overlay {
    cover: Window,
    exit: Window,
    state: Arc<PrivacyState>,
    bounds: RECT,
}

impl Overlay {
    pub(super) fn show(screen: &mut ScreenCapture, state: Arc<PrivacyState>, cancelled: impl Fn() -> bool) -> Result<Self> {
        let bounds = screen.display.bounds;
        if !screen.is_plain_gdi() || !single_surface(screen) {
            return Err(unavailable());
        }
        let instance: HINSTANCE = unsafe { GetModuleHandleW(None) }.map_err(failed("注册本机隐私屏"))?.into();
        let class = WNDCLASSW { lpfnWndProc: Some(window_proc), hInstance: instance, lpszClassName: CLASS, ..Default::default() };
        if unsafe { RegisterClassW(&class) } == 0
            && windows::core::Error::from_thread().code() != windows::Win32::Foundation::ERROR_CLASS_ALREADY_EXISTS.to_hresult()
        {
            return Err(unavailable());
        }
        let exit_bounds = RECT { left: bounds.left + 20, top: bounds.top + 20, right: bounds.left + 260, bottom: bounds.top + 72 };
        if exit_bounds.right >= bounds.right || exit_bounds.bottom >= bounds.bottom {
            return Err(unavailable());
        }
        let center = (bounds.left + (bounds.right - bounds.left) / 2, bounds.top + (bounds.bottom - bounds.top) / 4);
        let corner = (exit_bounds.left + 10, exit_bounds.top + 10);
        let point_rect = |(x, y)| RECT { left: x - 4, top: y - 4, right: x + 4, bottom: y + 4 };
        let marker = Window::new(instance, WITNESS_FIRST, point_rect(center), false)?;
        let button_marker = Window::new(instance, WITNESS_FIRST, point_rect(corner), false)?;
        let cover = Window::new(instance, COVER, bounds, true)?;
        let exit = Window::new(instance, EXIT, exit_bounds, true)?;
        marker.show()?;
        button_marker.show()?;
        let points = [center, corner];
        verify_pixels(screen, points, [WITNESS_FIRST; 2], &cancelled)?;
        cover.show()?;
        exit.show()?;
        // Capturing the visible windows before exclusion proves that both surfaces were drawn above the witnesses.
        verify_pixels(screen, points, [COVER, EXIT], &cancelled)?;
        cover.exclude()?;
        exit.exclude()?;
        // A cached picture or a black replacement cannot match the new content behind the excluded windows.
        marker.paint_as(WITNESS_SECOND);
        button_marker.paint_as(WITNESS_SECOND);
        verify_pixels(screen, points, [WITNESS_SECOND; 2], &cancelled)?;
        if !cover.visible_at(bounds) || !exit.visible_at(exit_bounds) || !single_surface(screen) {
            return Err(unavailable());
        }
        drop(marker);
        drop(button_marker);
        let overlay = Self { cover, exit, state, bounds };
        if cancelled() || !overlay.pump() {
            return Err(unavailable());
        }
        overlay.state.active.store(true, Ordering::Release);
        Ok(overlay)
    }

    pub(super) fn pump(&self) -> bool {
        unsafe {
            let mut message = MSG::default();
            while PeekMessageW(&mut message, None, 0, 0, PM_REMOVE).as_bool() {
                let _ = TranslateMessage(&message);
                DispatchMessageW(&message);
            }
            if !self.cover.visible_at(self.bounds) || !IsWindowVisible(self.exit.0).as_bool() {
                return false;
            }
            // A different topmost window or a shell surface can interrupt the local cover.
            let mut window = self.cover.0;
            while let Ok(above) = GetWindow(window, GW_HWNDPREV) {
                window = above;
                if window == self.exit.0 || !IsWindowVisible(window).as_bool() || IsIconic(window).as_bool() {
                    continue;
                }
                let mut bounds = RECT::default();
                if GetWindowRect(window, &mut bounds).is_ok()
                    && bounds.left < self.bounds.right
                    && bounds.right > self.bounds.left
                    && bounds.top < self.bounds.bottom
                    && bounds.bottom > self.bounds.top
                {
                    return false;
                }
            }
            true
        }
    }
}

impl Drop for Overlay {
    fn drop(&mut self) {
        unsafe {
            let _ = ShowWindow(self.cover.0, SW_HIDE);
            let _ = ShowWindow(self.exit.0, SW_HIDE);
        }
        self.state.active.store(false, Ordering::Release);
    }
}

pub(super) fn unavailable() -> DeskError {
    DeskError::platform("本机隐私屏不可用：需要单个显示器，且当前 GDI 采集必须通过窗口排除自测")
}

pub(super) fn single_surface(screen: &ScreenCapture) -> bool {
    displays::outputs().is_ok_and(|outputs| matches!(outputs.as_slice(), [display] if screen.display.same_surface(display)))
}

fn verify_pixels(screen: &mut ScreenCapture, points: [(i32, i32); 2], modes: [isize; 2], cancelled: &impl Fn() -> bool) -> Result<()> {
    let expected = modes.map(|mode| {
        let rgb = paint_color(mode).0.to_le_bytes();
        [rgb[2], rgb[1], rgb[0]]
    });
    let deadline = Instant::now() + Duration::from_millis(300);
    while !cancelled() {
        if screen.privacy_probe(points)? == expected {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err(unavailable());
        }
        std::thread::sleep(Duration::from_millis(16));
    }
    Err(unavailable())
}

struct Window(HWND);

impl Window {
    fn new(instance: HINSTANCE, mode: isize, bounds: RECT, layered: bool) -> Result<Self> {
        let mut style = WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE;
        if layered {
            style |= WS_EX_LAYERED;
        }
        if mode == COVER {
            style |= WS_EX_TRANSPARENT;
        }
        let window = Self(
            unsafe {
                CreateWindowExW(
                    style,
                    CLASS,
                    w!("QuietDesk · 正在共享"),
                    WS_POPUP,
                    bounds.left,
                    bounds.top,
                    bounds.right - bounds.left,
                    bounds.bottom - bounds.top,
                    None,
                    None,
                    Some(instance),
                    None,
                )
            }
            .map_err(failed("创建本机隐私屏"))?,
        );
        window.paint_as(mode);
        if layered {
            unsafe {
                SetLayeredWindowAttributes(window.0, COLORREF(0), 255, LWA_ALPHA).map_err(failed("显示本机隐私屏"))?;
            }
        }
        Ok(window)
    }

    fn exclude(&self) -> Result<()> {
        let mut affinity = 0;
        unsafe {
            SetWindowDisplayAffinity(self.0, WDA_EXCLUDEFROMCAPTURE).map_err(failed("设置隐私屏采集排除"))?;
            GetWindowDisplayAffinity(self.0, &mut affinity).map_err(failed("验证隐私屏采集排除"))?;
        }
        if affinity != WDA_EXCLUDEFROMCAPTURE.0 {
            return Err(unavailable());
        }
        Ok(())
    }

    fn paint_as(&self, mode: isize) {
        unsafe {
            SetWindowLongPtrW(self.0, GWLP_USERDATA, mode);
            let _ = InvalidateRect(Some(self.0), None, false);
            let _ = UpdateWindow(self.0);
        }
    }

    fn show(&self) -> Result<()> {
        unsafe {
            SetWindowPos(self.0, Some(HWND_TOPMOST), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW)
                .map_err(failed("显示本机隐私屏"))?;
            let _ = UpdateWindow(self.0);
        }
        Ok(())
    }

    fn visible_at(&self, bounds: RECT) -> bool {
        let mut actual = RECT::default();
        unsafe { IsWindowVisible(self.0).as_bool() && GetWindowRect(self.0, &mut actual).is_ok() && actual == bounds }
    }
}

impl Drop for Window {
    fn drop(&mut self) {
        unsafe {
            let _ = DestroyWindow(self.0);
        }
    }
}

fn paint_color(mode: isize) -> COLORREF {
    COLORREF(match mode {
        WITNESS_FIRST => 0x00E7_13B3,
        WITNESS_SECOND => 0x0017_E567,
        EXIT => 0x0080_3D18,
        _ => 0x0026_1D16,
    })
}

unsafe extern "system" fn window_proc(hwnd: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    unsafe {
        match message {
            WM_PAINT => {
                let mode = GetWindowLongPtrW(hwnd, GWLP_USERDATA);
                let mut paint = PAINTSTRUCT::default();
                let dc = BeginPaint(hwnd, &mut paint);
                let brush = CreateSolidBrush(paint_color(mode));
                FillRect(dc, &paint.rcPaint, brush);
                let _ = DeleteObject(brush.into());
                if mode == COVER || mode == EXIT {
                    let mut text: Vec<u16> = if mode == COVER { "QuietDesk · 正在共享 · 本机隐私屏" } else { "退出本机隐私屏" }.encode_utf16().collect();
                    let mut bounds = RECT::default();
                    let _ = GetClientRect(hwnd, &mut bounds);
                    SetBkMode(dc, TRANSPARENT);
                    SetTextColor(dc, COLORREF(0x00FF_FFFF));
                    DrawTextW(dc, &mut text, &mut bounds, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
                }
                let _ = EndPaint(hwnd, &paint);
                LRESULT(0)
            }
            WM_CLOSE | WM_DISPLAYCHANGE => {
                let _ = ShowWindow(hwnd, SW_HIDE);
                LRESULT(0)
            }
            WM_LBUTTONUP if GetWindowLongPtrW(hwnd, GWLP_USERDATA) == EXIT => {
                let _ = ShowWindow(hwnd, SW_HIDE);
                LRESULT(0)
            }
            _ => DefWindowProcW(hwnd, message, wparam, lparam),
        }
    }
}
