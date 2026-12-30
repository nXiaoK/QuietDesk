//! Windows PDF rendering and interactive spool submission for an approved session job.
use super::desktop_session::DesktopLease;
use super::ui::{LocalHardwareConsent, local_hardware_approval_event};
use super::util::wide;
use quietdesk_core::clipboard::pdf_print::{Decision, Event, Outcome};
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
    sync::{Mutex, Weak},
};
use windows::Data::Pdf::{PdfDocument, PdfPageRenderOptions};
use windows::Graphics::Imaging::{BitmapAlphaMode, BitmapDecoder, BitmapPixelFormat, BitmapTransform, ColorManagementMode, ExifOrientationMode};
use windows::Storage::Streams::{DataWriter, InMemoryRandomAccessStream};
use windows::UI::Color;
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::Storage::Xps::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Memory::{GlobalLock, GlobalSize, GlobalUnlock};
use windows::Win32::System::WinRT::{RO_INIT_MULTITHREADED, RoInitialize, RoUninitialize};
use windows::Win32::UI::Controls::{Dialogs::*, *};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{Array, Error, PCWSTR, Result, w};

const MAX_PAGES: u32 = 256;
const PREVIEW_WIDTH: i32 = 640;
const PREVIEW_HEIGHT: i32 = 470;
const PREVIOUS: usize = 1;
const NEXT: usize = 2;
const PRINT: usize = 3;
const CANCEL: usize = 4;
static PREVIEW: Mutex<()> = Mutex::new(());
thread_local! { static CURRENT_JOB: RefCell<Option<SpoolAccess>> = const { RefCell::new(None) }; }

struct SpoolAccess {
    access: PrintAccess,
    action: Rc<Cell<usize>>,
}

impl SpoolAccess {
    fn live(&self) -> bool {
        self.action.get() != CANCEL && self.access.live()
    }
}

struct SpoolGuard;

impl Drop for SpoolGuard {
    fn drop(&mut self) {
        CURRENT_JOB.with(|job| *job.borrow_mut() = None);
    }
}

#[derive(Clone)]
struct PrintAccess {
    token: Weak<()>,
    desktop: DesktopLease,
}

impl PrintAccess {
    fn new(token: Weak<()>) -> Self {
        Self { token, desktop: DesktopLease::acquire() }
    }

    fn live(&self) -> bool {
        self.token.strong_count() != 0 && self.desktop.check().is_ok()
    }
}

pub(super) fn open(event: Event) {
    let _ = std::thread::Builder::new().name("session-pdf".into()).spawn(move || match event {
        Event::Offer { name, bytes, active, decision } => {
            let text = format!("{name}\n{bytes} 字节");
            let accepted = confirm(None, "接收此会话的 PDF？", &text, &PrintAccess::new(active));
            let _ = decision.send(if accepted { Decision::Accept } else { Decision::End(Outcome::Cancelled) });
        }
        Event::Preview { name, pdf, active, decision } => {
            let active = PrintAccess::new(active);
            let outcome = if active.live() {
                match PREVIEW.try_lock() {
                    Ok(_permit) => review(&name, pdf, &active).unwrap_or(Outcome::Failed),
                    Err(_) => Outcome::Failed,
                }
            } else {
                Outcome::Cancelled
            };
            let _ = decision.send(Decision::End(outcome));
        }
        Event::Receiving { .. } | Event::Closed(_) => {}
    });
}

fn confirm(owner: Option<HWND>, title: &str, text: &str, active: &PrintAccess) -> bool {
    if !active.live() {
        return false;
    }
    let title = wide(title);
    let text = wide(text);
    let consent = LocalHardwareConsent { expired: &|| !active.live() };
    let config = TASKDIALOGCONFIG {
        cbSize: size_of::<TASKDIALOGCONFIG>() as u32,
        hwndParent: owner.unwrap_or_default(),
        dwFlags: TDF_CALLBACK_TIMER | TDF_ALLOW_DIALOG_CANCELLATION | TDF_SIZE_TO_CONTENT,
        dwCommonButtons: TDCBF_YES_BUTTON | TDCBF_NO_BUTTON,
        pszWindowTitle: w!("QuietDesk PDF 打印"),
        pszMainInstruction: PCWSTR(title.as_ptr()),
        pszContent: PCWSTR(text.as_ptr()),
        nDefaultButton: IDNO.0,
        pfCallback: Some(local_hardware_approval_event),
        lpCallbackData: std::ptr::from_ref(&consent) as isize,
        ..Default::default()
    };
    let mut button = 0;
    unsafe { TaskDialogIndirect(&config, Some(&mut button), None, None) }.is_ok() && button == IDYES.0 && active.live()
}

struct Apartment;

impl Drop for Apartment {
    fn drop(&mut self) {
        unsafe { RoUninitialize() };
    }
}

fn load(pdf: Vec<u8>) -> Result<PdfDocument> {
    let stream = InMemoryRandomAccessStream::new()?;
    let writer = DataWriter::CreateDataWriter(&stream.GetOutputStreamAt(0)?)?;
    writer.WriteBytes(&pdf)?;
    drop(pdf);
    writer.StoreAsync()?.join()?;
    writer.DetachStream()?;
    stream.Seek(0)?;
    PdfDocument::LoadFromStreamAsync(&stream)?.join()
}

struct Raster {
    width: i32,
    height: i32,
    pixels: Array<u8>,
}

fn fit(width: f32, height: f32, max_width: i32, max_height: i32) -> Option<(i32, i32)> {
    if !(width.is_finite() && height.is_finite() && width > 0.0 && height > 0.0 && max_width > 0 && max_height > 0) {
        return None;
    }
    let scale = (max_width as f64 / width as f64).min(max_height as f64 / height as f64);
    Some((((width as f64 * scale).round() as i32).max(1), ((height as f64 * scale).round() as i32).max(1)))
}

fn render(document: &PdfDocument, page: u32, max_width: i32, max_height: i32) -> Result<Raster> {
    let page = document.GetPage(page)?;
    let size = page.Size()?;
    let (width, height) = fit(size.Width, size.Height, max_width, max_height).ok_or_else(|| Error::from_hresult(E_INVALIDARG))?;
    let options = PdfPageRenderOptions::new()?;
    options.SetDestinationWidth(width as u32)?;
    options.SetDestinationHeight(height as u32)?;
    options.SetBackgroundColor(Color { A: 255, R: 255, G: 255, B: 255 })?;
    options.SetIsIgnoringHighContrast(true)?;
    let stream = InMemoryRandomAccessStream::new()?;
    let rendered = page.RenderWithOptionsToStreamAsync(&stream, &options)?.join();
    let _ = page.Close();
    rendered?;
    stream.Seek(0)?;
    let frame = BitmapDecoder::CreateAsync(&stream)?.join()?;
    if frame.PixelWidth()? != width as u32 || frame.PixelHeight()? != height as u32 {
        return Err(Error::from_hresult(E_FAIL));
    }
    let pixels = frame
        .GetPixelDataTransformedAsync(
            BitmapPixelFormat::Bgra8,
            BitmapAlphaMode::Ignore,
            &BitmapTransform::new()?,
            ExifOrientationMode::IgnoreExifOrientation,
            ColorManagementMode::DoNotColorManage,
        )?
        .join()?
        .DetachPixelData()?;
    if pixels.len() != width as usize * height as usize * 4 {
        return Err(Error::from_hresult(E_FAIL));
    }
    Ok(Raster { width, height, pixels })
}

impl Raster {
    fn draw(&self, dc: HDC, left: i32, top: i32, width: i32, height: i32) -> bool {
        let bitmap = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: self.width,
                biHeight: -self.height,
                biPlanes: 1,
                biBitCount: 32,
                ..Default::default()
            },
            ..Default::default()
        };
        let Some((w, h)) = fit(self.width as f32, self.height as f32, width, height) else { return false };
        unsafe {
            StretchDIBits(
                dc,
                left + (width - w) / 2,
                top + (height - h) / 2,
                w,
                h,
                0,
                0,
                self.width,
                self.height,
                Some(self.pixels.as_ptr().cast()),
                &bitmap,
                DIB_RGB_COLORS,
                SRCCOPY,
            ) > 0
        }
    }
}

struct Preview<'a> {
    active: &'a PrintAccess,
    action: Rc<Cell<usize>>,
    raster: RefCell<Raster>,
}

unsafe extern "system" fn preview_proc(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    unsafe {
        let preview = GetWindowLongPtrW(window, GWLP_USERDATA) as *const Preview<'_>;
        if let Some(preview) = preview.as_ref() {
            match message {
                WM_COMMAND => {
                    let action = wparam.0 & 0xFFFF;
                    if (PREVIOUS..=CANCEL).contains(&action) {
                        preview.action.set(action);
                    }
                    return LRESULT(0);
                }
                WM_CLOSE => {
                    preview.action.set(CANCEL);
                    return LRESULT(0);
                }
                WM_TIMER if !preview.active.live() => preview.action.set(CANCEL),
                WM_PAINT => {
                    let mut paint = PAINTSTRUCT::default();
                    let dc = BeginPaint(window, &mut paint);
                    preview.raster.borrow().draw(dc, 12, 10, PREVIEW_WIDTH - 24, PREVIEW_HEIGHT - 16);
                    let _ = EndPaint(window, &paint);
                    return LRESULT(0);
                }
                _ => {}
            }
        }
        DefWindowProcW(window, message, wparam, lparam)
    }
}

struct PreviewWindow(HWND);

impl Drop for PreviewWindow {
    fn drop(&mut self) {
        unsafe {
            SetWindowLongPtrW(self.0, GWLP_USERDATA, 0);
            let _ = DestroyWindow(self.0);
        }
    }
}

fn review(name: &str, pdf: Vec<u8>, active: &PrintAccess) -> Result<Outcome> {
    unsafe { RoInitialize(RO_INIT_MULTITHREADED)? };
    let _apartment = Apartment;
    let document = load(pdf)?;
    let pages = document.PageCount()?;
    if document.IsPasswordProtected()? || !(1..=MAX_PAGES).contains(&pages) {
        return Ok(Outcome::Failed);
    }
    if !active.live() {
        return Ok(Outcome::Cancelled);
    }

    let mut page = 0;
    let preview = Preview { active, action: Rc::new(Cell::new(0)), raster: RefCell::new(render(&document, page, PREVIEW_WIDTH - 24, PREVIEW_HEIGHT - 16)?) };
    unsafe {
        let instance: HINSTANCE = GetModuleHandleW(None)?.into();
        let class = w!("QuietDeskSessionPdfPreview");
        static REGISTER: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
        if !REGISTER.get_or_init(|| {
            RegisterClassW(&WNDCLASSW {
                lpfnWndProc: Some(preview_proc),
                hInstance: instance,
                lpszClassName: class,
                hCursor: LoadCursorW(None, IDC_ARROW).unwrap_or_default(),
                hbrBackground: GetSysColorBrush(COLOR_WINDOW),
                ..Default::default()
            }) != 0
        }) {
            return Err(Error::from_hresult(E_FAIL));
        }
        let style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU;
        let mut bounds = RECT { right: PREVIEW_WIDTH, bottom: PREVIEW_HEIGHT + 50, ..Default::default() };
        AdjustWindowRectEx(&mut bounds, style, false, WINDOW_EX_STYLE(0))?;
        let window = PreviewWindow(CreateWindowExW(
            WINDOW_EX_STYLE(0),
            class,
            w!("QuietDesk PDF 预览"),
            style,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            bounds.right - bounds.left,
            bounds.bottom - bounds.top,
            None,
            None,
            Some(instance),
            None,
        )?);
        let hwnd = window.0;
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, std::ptr::from_ref(&preview) as isize);
        for (id, label, left, width) in
            [(PREVIOUS, w!("上一页"), 12, 76), (NEXT, w!("下一页"), 98, 76), (PRINT, w!("打开系统打印…"), 362, 144), (CANCEL, w!("取消"), 516, 110)]
        {
            let button = CreateWindowExW(
                WINDOW_EX_STYLE(0),
                w!("BUTTON"),
                label,
                WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                left,
                PREVIEW_HEIGHT,
                width,
                34,
                Some(hwnd),
                Some(HMENU(id as _)),
                Some(instance),
                None,
            )?;
            SendMessageW(button, WM_SETFONT, Some(WPARAM(GetStockObject(DEFAULT_GUI_FONT).0 as usize)), None);
        }
        if SetTimer(Some(hwnd), 1, 150, None) == 0 {
            return Err(Error::from_thread());
        }
        let _ = ShowWindow(hwnd, SW_SHOW);
        let mut msg = MSG::default();
        while active.live() {
            let title = wide(&format!("{name} · PDF 预览 · {} / {pages}", page + 1));
            SetWindowTextW(hwnd, PCWSTR(title.as_ptr()))?;
            preview.action.set(0);
            while preview.action.get() == 0 {
                if GetMessageW(&mut msg, None, 0, 0).0 <= 0 {
                    return Ok(Outcome::Cancelled);
                }
                if !IsDialogMessageW(hwnd, &msg).as_bool() {
                    let _ = TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }
            }
            let next = match preview.action.get() {
                PREVIOUS if page > 0 => page - 1,
                NEXT if page + 1 < pages => page + 1,
                PRINT if active.live() => return pick_printer(hwnd, &document, name, pages, &preview),
                CANCEL => return Ok(Outcome::Cancelled),
                _ => continue,
            };
            *preview.raster.borrow_mut() = render(&document, next, PREVIEW_WIDTH - 24, PREVIEW_HEIGHT - 16)?;
            page = next;
            let _ = InvalidateRect(Some(hwnd), None, true);
        }
    }
    Ok(Outcome::Cancelled)
}

struct Printer(PRINTDLGW);

impl Drop for Printer {
    fn drop(&mut self) {
        unsafe {
            if !self.0.hDC.is_invalid() {
                let _ = DeleteDC(self.0.hDC);
            }
            for handle in [self.0.hDevMode, self.0.hDevNames] {
                if !handle.is_invalid() {
                    let _ = GlobalFree(Some(handle));
                }
            }
        }
    }
}

unsafe extern "system" fn print_hook(window: HWND, message: u32, _: WPARAM, _: LPARAM) -> usize {
    unsafe {
        let cancel = (message == WM_INITDIALOG && SetTimer(Some(window), 1, 150, None) == 0) || (message == WM_TIMER && !spool_allowed());
        if cancel {
            let _ = PostMessageW(Some(window), WM_COMMAND, WPARAM(IDCANCEL.0 as usize), LPARAM(0));
        }
    }
    0
}

fn printer_name(handle: HGLOBAL) -> Result<String> {
    unsafe {
        let length = GlobalSize(handle) / size_of::<u16>();
        let ptr = GlobalLock(handle).cast::<u16>();
        if ptr.is_null() {
            return Err(Error::from_hresult(E_FAIL));
        }
        let data = std::slice::from_raw_parts(ptr, length);
        // DEVNAMES stores the device name offset in UTF-16 code units.
        let name = data
            .get(1)
            .and_then(|offset| data.get(usize::from(*offset)..))
            .and_then(|device| device.iter().position(|unit| *unit == 0).map(|end| String::from_utf16_lossy(&device[..end])));
        let _ = GlobalUnlock(handle);
        name.filter(|name| !name.is_empty()).ok_or_else(|| Error::from_hresult(E_INVALIDARG))
    }
}

fn spool_allowed() -> bool {
    CURRENT_JOB.with(|job| job.borrow().as_ref().is_some_and(SpoolAccess::live))
}

unsafe extern "system" fn print_alive(_: HDC, _: i32) -> windows::core::BOOL {
    unsafe {
        let mut msg = MSG::default();
        while PeekMessageW(&mut msg, None, 0, 0, PM_REMOVE).as_bool() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    spool_allowed().into()
}

fn pick_printer(owner: HWND, document: &PdfDocument, name: &str, pages: u32, preview: &Preview<'_>) -> Result<Outcome> {
    let active = preview.active;
    CURRENT_JOB.with(|job| *job.borrow_mut() = Some(SpoolAccess { access: active.clone(), action: preview.action.clone() }));
    let _guard = SpoolGuard;
    let mut printer = Printer(PRINTDLGW {
        lStructSize: size_of::<PRINTDLGW>() as u32,
        hwndOwner: owner,
        Flags: PD_RETURNDC | PD_USEDEVMODECOPIESANDCOLLATE | PD_NOSELECTION | PD_HIDEPRINTTOFILE | PD_ENABLEPRINTHOOK,
        nFromPage: 1,
        nToPage: pages as u16,
        nMinPage: 1,
        nMaxPage: pages as u16,
        nCopies: 1,
        lpfnPrintHook: Some(print_hook),
        ..Default::default()
    });
    if !unsafe { PrintDlgW(&mut printer.0) }.as_bool() {
        return Ok(if !active.live() || unsafe { CommDlgExtendedError() }.0 == 0 { Outcome::Cancelled } else { Outcome::Failed });
    }
    let destination = printer_name(printer.0.hDevNames)?;
    let (first, last) = if printer.0.Flags.contains(PD_PAGENUMS) { (u32::from(printer.0.nFromPage), u32::from(printer.0.nToPage)) } else { (1, pages) };
    if first == 0 || last < first || last > pages {
        return Ok(Outcome::Failed);
    }
    if !confirm(Some(owner), "将 PDF 提交到所选打印队列？", &format!("{destination}\n{name} · 第 {first}–{last} 页"), active) {
        return Ok(Outcome::Cancelled);
    }

    let dc = printer.0.hDC;
    unsafe {
        SetWindowTextW(owner, w!("QuietDesk · 正在提交 PDF"))?;
        for id in [PREVIOUS, NEXT, PRINT] {
            if let Ok(button) = GetDlgItem(Some(owner), id as i32) {
                let _ = windows::Win32::UI::Input::KeyboardAndMouse::EnableWindow(button, false);
            }
        }
    }
    let name = wide(name);
    let info = DOCINFOW { cbSize: size_of::<DOCINFOW>() as i32, lpszDocName: PCWSTR(name.as_ptr()), ..Default::default() };
    let result = unsafe {
        let width = GetDeviceCaps(Some(dc), HORZRES);
        let height = GetDeviceCaps(Some(dc), VERTRES);
        let dpi_x = GetDeviceCaps(Some(dc), LOGPIXELSX).max(1);
        let dpi_y = GetDeviceCaps(Some(dc), LOGPIXELSY).max(1);
        let render_width = ((i64::from(width) * 300 / i64::from(dpi_x)).clamp(1, 3600)) as i32;
        let render_height = ((i64::from(height) * 300 / i64::from(dpi_y)).clamp(1, 3600)) as i32;
        if spool_allowed() && width > 0 && height > 0 && SetAbortProc(dc, Some(print_alive)) > 0 && StartDocW(dc, &info) > 0 {
            let rendered = (first - 1..last).all(|page| {
                print_alive(dc, 0).as_bool()
                    && render(document, page, render_width, render_height)
                        .is_ok_and(|raster| print_alive(dc, 0).as_bool() && StartPage(dc) > 0 && raster.draw(dc, 0, 0, width, height) && EndPage(dc) > 0)
            });
            if rendered && print_alive(dc, 0).as_bool() && EndDoc(dc) > 0 {
                Outcome::Submitted
            } else {
                if AbortDoc(dc) > 0 && !spool_allowed() { Outcome::Cancelled } else { Outcome::Failed }
            }
        } else {
            Outcome::Failed
        }
    };
    Ok(result)
}
