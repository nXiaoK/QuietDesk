//! Screenshot fixture using the session's real Direct2D bands and native status controls.
use super::super::{
    D2D_SIZE_U, D2D1_ALPHA_MODE_IGNORE, D2D1_FACTORY_TYPE_SINGLE_THREADED, D2D1_HWND_RENDER_TARGET_PROPERTIES, D2D1_PIXEL_FORMAT,
    D2D1_PRESENT_OPTIONS_IMMEDIATELY, D2D1_RENDER_TARGET_PROPERTIES, D2D1_RENDER_TARGET_USAGE_GDI_COMPATIBLE, D2D1CreateFactory, DXGI_FORMAT_B8G8R8A8_UNORM,
    GetDpiForWindow, GetModuleHandleW,
};
use super::*;
use windows::Win32::Graphics::Direct2D::ID2D1Factory;
use windows::Win32::Graphics::Gdi::{HFONT, MapWindowPoints, UpdateWindow};

unsafe extern "system" fn preview_proc(hwnd: HWND, message: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    unsafe {
        if message == WM_DRAWITEM
            && l.0 != 0
            && let Some(chrome) = (GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const Chrome).as_ref()
            && chrome.draw_button(&*(l.0 as *const DRAWITEMSTRUCT))
        {
            return LRESULT(1);
        }
        if message == WM_CTLCOLORSTATIC
            && let Some(chrome) = (GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const Chrome).as_ref()
            && let Some(brush) = chrome.status_colors(HWND(l.0 as _), HDC(w.0 as _))
        {
            return LRESULT(brush.0 as isize);
        }
        DefWindowProcW(hwnd, message, w, l)
    }
}

fn bounds(parent: HWND, child: HWND) -> RECT {
    unsafe {
        let mut rect = RECT::default();
        GetWindowRect(child, &mut rect).unwrap();
        MapWindowPoints(None, Some(parent), std::slice::from_raw_parts_mut(std::ptr::from_mut(&mut rect).cast::<POINT>(), 2));
        rect
    }
}

fn check_layout(parent: HWND, chrome: &Chrome, client: RECT) {
    unsafe {
        let label = chrome.input_notice;
        assert!(IsWindowVisible(label).as_bool());
        let rect = bounds(parent, label);
        let status = bounds(parent, chrome.status);
        assert!(
            rect.left >= 0 && rect.top >= status.bottom && rect.right <= client.right && rect.bottom <= client.bottom,
            "notice {rect:?}, status {status:?}, client {client:?}"
        );
        assert_eq!(rect.left, client.right - rect.right);
        let mut text = vec![0; GetWindowTextLengthW(label) as usize + 1];
        let len = GetWindowTextW(label, &mut text) as usize;
        text.truncate(len);
        assert_eq!(String::from_utf16(&text).unwrap(), L::input_blocked_elevated.text());
        let font = HFONT(SendMessageW(label, WM_GETFONT, None, None).0 as _);
        assert!(!font.is_invalid());
        let dc = GetDC(Some(label));
        let old = SelectObject(dc, font.into());
        let mut area = RECT { right: rect.right - rect.left, ..Default::default() };
        let needed = DrawTextW(dc, &mut text, &mut area, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
        SelectObject(dc, old);
        ReleaseDC(Some(label), dc);
        assert!(needed > 0 && needed <= rect.bottom - rect.top, "text requires {needed}px in {rect:?}");
    }
}

pub(in crate::win) fn show_input_notice_preview() {
    unsafe {
        let instance = HINSTANCE(GetModuleHandleW(None).unwrap().0);
        let class = w!("QuietDesk.InputNoticePreview");
        let definition = WNDCLASSW { lpfnWndProc: Some(preview_proc), hInstance: instance, lpszClassName: class, ..Default::default() };
        assert_ne!(RegisterClassW(&definition), 0);
        let parent = CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
            class,
            w!("QuietDesk lab viewer"),
            WS_POPUP | WS_CLIPCHILDREN,
            16,
            16,
            600,
            400,
            None,
            None,
            Some(instance),
            None,
        )
        .unwrap();
        let mut chrome = Chrome::new(parent, instance, GetDpiForWindow(parent), false).unwrap();
        chrome.set_heading("QuietDesk lab");
        chrome.set_connected(true);
        chrome.set_mode(Mode::Controlling);
        // No session timer here: hold each sample for the full screenshot interval.
        chrome.set_notice(L::input_blocked_elevated.text());
        let factory: ID2D1Factory = D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, None).unwrap();
        SetWindowLongPtrW(parent, GWLP_USERDATA, std::ptr::from_ref(&chrome) as isize);
        for width in [600, 1100] {
            let px = |v| chrome.theme.scale(v);
            SetWindowPos(parent, Some(HWND_TOPMOST), px(12), px(12), px(width), px(400), SWP_SHOWWINDOW).unwrap();
            let mut client = RECT::default();
            GetClientRect(parent, &mut client).unwrap();
            assert_eq!(client.right, px(width));
            chrome.layout(client, false);
            let viewport = chrome.viewport(client, false);
            let props = D2D1_RENDER_TARGET_PROPERTIES {
                pixelFormat: D2D1_PIXEL_FORMAT { format: DXGI_FORMAT_B8G8R8A8_UNORM, alphaMode: D2D1_ALPHA_MODE_IGNORE },
                dpiX: 96.,
                dpiY: 96.,
                usage: D2D1_RENDER_TARGET_USAGE_GDI_COMPATIBLE,
                ..Default::default()
            };
            let window = D2D1_HWND_RENDER_TARGET_PROPERTIES {
                hwnd: parent,
                pixelSize: D2D_SIZE_U { width: client.right as u32, height: client.bottom as u32 },
                presentOptions: D2D1_PRESENT_OPTIONS_IMMEDIATELY,
            };
            let target = factory.CreateHwndRenderTarget(&props, &window).unwrap();
            let brush = target.CreateSolidColorBrush(&D2D1_COLOR_F { a: 1., ..Default::default() }, None).unwrap();
            let paint = || {
                target.BeginDraw();
                target.Clear(Some(&D2D1_COLOR_F { r: 0.10, g: 0.13, b: 0.17, a: 1. }));
                chrome.paint_bands(&target, &brush, client, viewport);
                target.EndDraw(None, None).unwrap();
                for control in [chrome.status, chrome.input_notice].into_iter().chain(chrome.bar.buttons.iter().map(|(_, h)| *h)) {
                    let _ = InvalidateRect(Some(control), None, true);
                    let _ = UpdateWindow(control);
                }
            };
            paint();
            check_layout(parent, &chrome, client);
            println!("QD_NOTICE_VIEW width={}", client.right);
            let start = Instant::now();
            while start.elapsed() < Duration::from_secs(10) {
                let mut msg = MSG::default();
                while PeekMessageW(&mut msg, Some(parent), 0, 0, PM_REMOVE).as_bool() {
                    DispatchMessageW(&msg);
                    if msg.hwnd == parent && msg.message == WM_PAINT {
                        paint();
                    }
                }
                std::thread::sleep(Duration::from_millis(10));
            }
        }
        SetWindowLongPtrW(parent, GWLP_USERDATA, 0);
        DestroyWindow(parent).unwrap();
        UnregisterClassW(class, Some(instance)).unwrap();
    }
}
