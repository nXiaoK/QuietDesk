use quietdesk_core::collaboration::Point;
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{PCWSTR, Result, w};

const CLASS: PCWSTR = w!("QuietDeskAnnotation");
const KEY: COLORREF = COLORREF(0x00FF00FF);
const MARK: COLORREF = COLORREF(0x001954FF);

pub(super) struct Overlay {
    window: HWND,
    bounds: RECT,
    // GWLP_USERDATA borrows the Vec header while the Overlay itself can move.
    #[expect(clippy::box_collection, reason = "Win32 requires a stable address for the Vec header")]
    points: Box<Vec<Point>>,
}

impl Overlay {
    pub fn open(bounds: RECT) -> Result<Self> {
        unsafe {
            let instance = HINSTANCE(GetModuleHandleW(None)?.0);
            RegisterClassW(&WNDCLASSW { lpfnWndProc: Some(window_proc), hInstance: instance, lpszClassName: CLASS, ..Default::default() });
            let window = CreateWindowExW(
                WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
                CLASS,
                w!("QuietDesk"),
                WS_POPUP,
                bounds.left,
                bounds.top,
                bounds.right - bounds.left,
                bounds.bottom - bounds.top,
                None,
                None,
                Some(instance),
                None,
            )?;
            let mut overlay = Self { window, bounds, points: Box::default() };
            SetWindowDisplayAffinity(window, WDA_EXCLUDEFROMCAPTURE)?;
            let mut affinity = 0;
            GetWindowDisplayAffinity(window, &mut affinity)?;
            if affinity != WDA_EXCLUDEFROMCAPTURE.0 {
                return Err(windows::core::Error::from_hresult(E_NOTIMPL));
            }
            SetLayeredWindowAttributes(window, KEY, 0, LWA_COLORKEY)?;
            SetWindowLongPtrW(window, GWLP_USERDATA, (&mut *overlay.points as *mut Vec<Point>) as isize);
            let _ = ShowWindow(window, SW_SHOWNOACTIVATE);
            Ok(overlay)
        }
    }

    pub fn bounds(&self) -> RECT {
        self.bounds
    }

    pub fn add(&mut self, points: Vec<Point>) {
        self.points.extend(points);
        let _ = unsafe { InvalidateRect(Some(self.window), None, false) };
    }
}

impl Drop for Overlay {
    fn drop(&mut self) {
        unsafe {
            SetWindowLongPtrW(self.window, GWLP_USERDATA, 0);
            let _ = DestroyWindow(self.window);
        }
    }
}

unsafe extern "system" fn window_proc(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    unsafe {
        if message != WM_PAINT {
            return DefWindowProcW(window, message, wparam, lparam);
        }
        let mut paint = PAINTSTRUCT::default();
        let dc = BeginPaint(window, &mut paint);
        let mut area = RECT::default();
        let _ = GetClientRect(window, &mut area);
        let background = CreateSolidBrush(KEY);
        let brush = CreateSolidBrush(MARK);
        FillRect(dc, &area, background);
        let points = GetWindowLongPtrW(window, GWLP_USERDATA) as *const Vec<Point>;
        if let Some(points) = points.as_ref() {
            for point in points {
                let x = (area.right - 1) * i32::from(point.x) / 10_000;
                let y = (area.bottom - 1) * i32::from(point.y) / 10_000;
                FillRect(dc, &RECT { left: x - 3, top: y - 3, right: x + 4, bottom: y + 4 }, brush);
            }
        }
        let _ = DeleteObject(background.into());
        let _ = DeleteObject(brush.into());
        let _ = EndPaint(window, &paint);
        LRESULT(0)
    }
}
