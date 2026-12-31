//! The pixels of one display: desktop duplication where the system offers it, GDI otherwise.

use super::displays::{self, Display};
use super::host_cursor::CursorIcon;
use super::util::failed;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::pixel::{PointerKind, PointerShape};
use std::ffi::c_void;
use std::time::{Duration, Instant};
use windows::Win32::Foundation::{HMODULE, POINT, RECT};
use windows::Win32::Graphics::Direct3D::{D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_UNKNOWN};
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::{
    DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020, DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_FORMAT_R16G16B16A16_FLOAT, DXGI_MODE_ROTATION_IDENTITY,
    DXGI_MODE_ROTATION_UNSPECIFIED, DXGI_SAMPLE_DESC,
};
use windows::Win32::Graphics::Dxgi::*;
use windows::Win32::Graphics::Gdi::*;
use windows::core::Interface;

/// A pointer image and where its top-left corner is on the display.
pub struct Pointer {
    pub shape: PointerShape,
    pub x: i32,
    pub y: i32,
    pub hotspot: (i32, i32),
}

struct Duplication {
    desktop: u32,
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    // Release an invalid interface before trying to duplicate the same output again.
    duplication: Option<IDXGIOutputDuplication>,
    staging: ID3D11Texture2D,
    advanced_color: bool,
    gpu: Option<GpuCapture>,
    shape: Option<PointerShape>,
    position: Option<POINT>,
    fallback: Option<Gdi>,
    frame_from_gdi: bool,
    timed_out: bool,
}

struct GpuCapture {
    texture: ID3D11Texture2D,
    current: bool,
}

impl Duplication {
    fn interface(&self) -> Result<&IDXGIOutputDuplication> {
        self.duplication.as_ref().ok_or_else(|| DeskError::platform("桌面复制接口已失效"))
    }

    fn failure(&mut self, step: &str, error: windows::core::Error) -> DeskError {
        if error.code() == DXGI_ERROR_ACCESS_LOST {
            self.duplication = None;
        }
        failed(step)(error)
    }

    fn read_pixels(&self, frame: &mut [u8], scrgb: &mut Vec<[f32; 3]>, row_bytes: usize) -> Result<()> {
        let mut desc = D3D11_TEXTURE2D_DESC::default();
        unsafe { self.staging.GetDesc(&mut desc) };
        let is_float = desc.Format == DXGI_FORMAT_R16G16B16A16_FLOAT;
        let source_bytes = if is_float { row_bytes * 2 } else { row_bytes };
        unsafe {
            let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
            self.context.Map(&self.staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped)).map_err(failed("读取桌面画面"))?;
            let pitch = mapped.RowPitch as usize;
            if pitch < source_bytes || mapped.pData.is_null() {
                self.context.Unmap(&self.staging, 0);
                return Err(DeskError::platform("GPU 返回的 BGRA 布局无效"));
            }
            scrgb.clear();
            if is_float {
                scrgb.reserve(frame.len() / 4);
            }
            for (row, target) in frame.chunks_exact_mut(row_bytes).enumerate() {
                let line = std::slice::from_raw_parts(mapped.pData.cast::<u8>().add(row * pitch), source_bytes);
                if is_float {
                    for (input, output) in line.as_chunks::<8>().0.iter().zip(target.as_chunks_mut::<4>().0) {
                        let rgb = [0, 2, 4].map(|i| finite_half(u16::from_le_bytes([input[i], input[i + 1]])));
                        scrgb.push(rgb);
                        output.copy_from_slice(&quietdesk_core::pixel::hdr::scrgb_to_sdr(rgb));
                    }
                } else {
                    target.copy_from_slice(line);
                }
            }
            self.context.Unmap(&self.staging, 0);
            Ok(())
        }
    }
}

// DXGI float surfaces store IEEE binary16 scRGB. Discard non-finite samples before conversion.
fn finite_half(word: u16) -> f32 {
    let fraction = u32::from(word & 1023);
    let exponent = u32::from(word >> 10 & 31);
    let sign = u32::from(word & 0x8000) << 16;
    match exponent {
        0 => (fraction as f32) * if sign == 0 { 1.0 / 16_777_216.0 } else { -1.0 / 16_777_216.0 },
        31 => 0.0,
        _ => f32::from_bits(sign | ((exponent + 112) << 23) | (fraction << 13)),
    }
}

struct Gdi {
    device: Option<ID3D11Device>,
    screen: HDC,
    surface: DibSurface,
    /// `unattended::desktop_moves` when `screen` was opened.
    desktop: u32,
}

pub(super) fn create_device(adapter: Option<&IDXGIAdapter>) -> Result<ID3D11Device> {
    let driver = if adapter.is_some() { D3D_DRIVER_TYPE_UNKNOWN } else { D3D_DRIVER_TYPE_HARDWARE };
    let bgra = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
    let create = |flags| {
        let mut device = None;
        unsafe { D3D11CreateDevice(adapter, driver, HMODULE::default(), flags, None, D3D11_SDK_VERSION, Some(&mut device), None, None) }
            .map_err(failed("创建 Direct3D 设备"))?;
        device.ok_or_else(|| DeskError::platform("没有 Direct3D 设备"))
    };
    create(bgra | D3D11_CREATE_DEVICE_VIDEO_SUPPORT).or_else(|_| create(bgra))
}

impl Gdi {
    fn monitor_adapter(monitor: HMONITOR) -> Option<IDXGIAdapter> {
        unsafe {
            let factory = CreateDXGIFactory1::<IDXGIFactory1>().ok()?;
            for i in 0.. {
                let Ok(adapter) = factory.EnumAdapters(i) else { break };
                for j in 0.. {
                    let Ok(output) = adapter.EnumOutputs(j) else { break };
                    if output.GetDesc().is_ok_and(|desc| desc.Monitor == monitor) {
                        return Some(adapter);
                    }
                }
            }
            None
        }
    }

    fn open(bounds: RECT) -> Result<Self> {
        let surface = DibSurface::new(bounds.right - bounds.left, bounds.bottom - bounds.top)?;
        let screen = unsafe { GetDC(None) };
        if screen.is_invalid() {
            return Err(DeskError::platform("无法获取桌面设备上下文"));
        }
        Ok(Self { device: None, screen, surface, desktop: super::unattended::desktop_moves() })
    }

    fn copy_desktop(&mut self, display: &Display) -> Result<()> {
        let desktop = super::unattended::desktop_moves();
        if desktop != self.desktop {
            let screen = unsafe { GetDC(None) };
            if screen.is_invalid() {
                return Err(DeskError::platform("无法获取桌面设备上下文"));
            }
            unsafe { ReleaseDC(None, self.screen) };
            (self.screen, self.desktop) = (screen, desktop);
        }
        let bounds = display.bounds;
        unsafe {
            BitBlt(
                self.surface.dc,
                0,
                0,
                bounds.right - bounds.left,
                bounds.bottom - bounds.top,
                Some(self.screen),
                bounds.left,
                bounds.top,
                SRCCOPY | CAPTUREBLT,
            )
            .map_err(failed("复制屏幕"))?;
        }
        if !display.still_at_bounds() {
            return Err(DeskError::platform("共享显示器的位置或尺寸已改变"));
        }
        Ok(())
    }

    fn grab(&mut self, display: &Display, independent: bool, first: bool, frame: &mut [u8]) -> Result<bool> {
        self.copy_desktop(display)?;
        if !independent {
            CursorIcon::draw_embedded(self.surface.dc, display.bounds);
        }
        let captured = self.surface.pixels()?;
        if !first && captured == frame {
            return Ok(false);
        }
        frame.copy_from_slice(captured);
        Ok(true)
    }
}

fn should_copy_dxgi(acquired: bool, presented: bool, first: bool, frame_from_gdi: bool) -> bool {
    acquired && (presented || first || frame_from_gdi)
}

/// A top-down 32-bit DIB selected into its own memory DC.
pub(super) struct DibSurface {
    pub(super) dc: HDC,
    bitmap: HBITMAP,
    bits: *mut c_void,
    bytes: usize,
}

impl DibSurface {
    pub(super) fn new(width: i32, height: i32) -> Result<Self> {
        let pixels = i64::from(width) * i64::from(height);
        if width <= 0 || height <= 0 || pixels > isize::MAX as i64 / 4 {
            return Err(DeskError::platform("位图尺寸无效"));
        }
        let bytes = pixels as usize * 4;
        unsafe {
            let dc = CreateCompatibleDC(None);
            if dc.is_invalid() {
                return Err(DeskError::platform("无法创建内存设备上下文"));
            }
            let mut surface = Self { dc, bitmap: HBITMAP::default(), bits: std::ptr::null_mut(), bytes };
            let header = BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: width,
                biHeight: -height,
                biPlanes: 1,
                biBitCount: 32,
                ..Default::default()
            };
            let layout = BITMAPINFO { bmiHeader: header, ..Default::default() };
            surface.bitmap = CreateDIBSection(Some(dc), &layout, DIB_RGB_COLORS, &mut surface.bits, None, 0).map_err(failed("创建位图"))?;
            if surface.bits.is_null() || SelectObject(dc, surface.bitmap.into()).is_invalid() {
                return Err(DeskError::platform("无法选入位图"));
            }
            Ok(surface)
        }
    }

    pub(super) fn pixels(&mut self) -> Result<&mut [u8]> {
        unsafe {
            GdiFlush().ok().map_err(failed("读取位图"))?;
            Ok(std::slice::from_raw_parts_mut(self.bits.cast(), self.bytes))
        }
    }
}

impl Drop for DibSurface {
    fn drop(&mut self) {
        unsafe {
            let _ = DeleteDC(self.dc);
            if !self.bitmap.is_invalid() {
                let _ = DeleteObject(self.bitmap.into());
            }
        }
    }
}

impl Drop for Gdi {
    fn drop(&mut self) {
        unsafe { ReleaseDC(None, self.screen) };
    }
}

enum Source {
    Duplication(Duplication),
    Gdi(Gdi),
}

pub struct ScreenCapture {
    source: Source,
    pub(super) probe_adapter: Option<IDXGIAdapter>,
    pub(super) display: Display,
    /// Top-down BGRA rows of `width * 4` bytes.
    pub frame: Vec<u8>,
    pub(super) scrgb: Vec<[f32; 3]>,
    has_frame: bool,
    independent: bool,
    accumulated_frames: u32,
}

// The capture thread is the only user of these handles and COM objects.
unsafe impl Send for ScreenCapture {}

impl ScreenCapture {
    pub fn width(&self) -> usize {
        (self.display.bounds.right - self.display.bounds.left) as usize
    }

    pub fn height(&self) -> usize {
        (self.display.bounds.bottom - self.display.bounds.top) as usize
    }

    pub fn has_frame(&self) -> bool {
        self.has_frame
    }

    /// Opens the primary display.
    pub fn open() -> Result<Self> {
        Self::open_display(displays::preferred(&displays::outputs()?, None))
    }

    fn open_display(display: &Display) -> Result<Self> {
        match Self::open_duplication(display, None) {
            Ok(capture) => Ok(capture),
            Err(error) => {
                log::warn!("desktop duplication is unavailable, capturing with GDI: {error}");
                Self::open_gdi(display, false)
            }
        }
    }

    pub(super) fn for_cursor_mode(display: &Display, independent: bool) -> Result<Self> {
        let mut screen = Self::open_display(display)?;
        screen.independent = independent;
        Ok(screen)
    }

    pub(super) fn set_cursor_mode(&mut self, independent: bool) -> Result<()> {
        if self.independent == independent {
            return Ok(());
        }
        match &self.source {
            Source::Gdi(_) if !independent => {
                *self = Self::open_display(&self.display)?.ready()?;
            }
            Source::Duplication(_) if !independent => {
                self.disable_gpu_capture()?;
                self.independent = false;
                if !self.has_frame {
                    self.grab_source(0, true, false, &mut Duration::default())?;
                }
            }
            Source::Duplication(source) if !source.frame_from_gdi => self.independent = true,
            _ => {
                // Only GDI surfaces can retain a cursor painted by the previous mode.
                self.grab_source(0, true, true, &mut Duration::default())?;
                self.independent = true;
            }
        }
        Ok(())
    }

    fn first_picture(self) -> Result<Self> {
        let mut capture = self;
        if !capture.grab_source(250, true, capture.independent, &mut Duration::default())? {
            return Err(DeskError::platform("尚未收到所选显示器的桌面画面"));
        }
        Ok(capture)
    }

    pub(super) fn ready(self) -> Result<Self> {
        if self.has_frame {
            return Ok(self);
        }
        let fallback = matches!(self.source, Source::Duplication(_)).then(|| (self.display.clone(), self.independent));
        match self.first_picture() {
            Err(error) if let Some((display, independent)) = fallback => {
                log::warn!("desktop duplication did not produce an opening picture, trying GDI: {error}");
                Self::open_gdi(&display, independent)?.first_picture()
            }
            result => result,
        }
    }

    pub(super) fn access_lost(&self) -> bool {
        matches!(&self.source, Source::Duplication(source) if source.duplication.is_none() && source.desktop == super::unattended::desktop_moves())
    }

    /// Stage a replacement on the encoder's device. Unlike ready(), this must
    /// observe a real DXGI frame, never a still-desktop GDI substitute.
    pub(super) fn retry_duplication(&self) -> Result<Self> {
        let mut next = Self::open_duplication(&self.display, self.gpu_device())?;
        next.independent = self.independent;
        if !next.grab(50)? || !next.has_frame() {
            return Err(DeskError::platform("DXGI 尚未恢复桌面画面"));
        }
        Ok(next)
    }

    fn open_duplication(display: &Display, existing: Option<&ID3D11Device>) -> Result<Self> {
        unsafe {
            let factory: IDXGIFactory1 = CreateDXGIFactory1().map_err(failed("创建 DXGI 工厂"))?;
            let mut adapter_index = 0;
            while let Ok(adapter) = factory.EnumAdapters1(adapter_index) {
                adapter_index += 1;
                let mut output_index = 0;
                while let Ok(output) = adapter.EnumOutputs(output_index) {
                    output_index += 1;
                    let description = output.GetDesc().map_err(failed("读取显示器信息"))?;
                    let bounds = description.DesktopCoordinates;
                    if !description.AttachedToDesktop.as_bool() || description.Monitor != display.monitor() || bounds != display.bounds {
                        continue;
                    }
                    let device = match existing {
                        Some(device) => {
                            let owner = device.cast::<IDXGIDevice>().and_then(|d| d.GetAdapter()).and_then(|a| a.GetDesc()).map_err(failed("读取采集显卡"))?;
                            if owner.AdapterLuid != adapter.GetDesc().map_err(failed("读取显示器显卡"))?.AdapterLuid {
                                return Err(DeskError::platform("显示器显卡已改变"));
                            }
                            device.clone()
                        }
                        None => create_device(Some(&adapter))?,
                    };
                    let context = device.GetImmediateContext().map_err(failed("读取 Direct3D 采集上下文"))?;
                    let hdr_output = output
                        .cast::<IDXGIOutput6>()
                        .and_then(|output| output.GetDesc1())
                        .is_ok_and(|desc| desc.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020);
                    let advanced = hdr_output
                        .then(|| {
                            output
                                .cast::<IDXGIOutput5>()
                                .and_then(|output| output.DuplicateOutput1(&device, 0, &[DXGI_FORMAT_R16G16B16A16_FLOAT, DXGI_FORMAT_B8G8R8A8_UNORM]))
                        })
                        .and_then(std::result::Result::ok);
                    let advanced_color = advanced.is_some();
                    let duplication = match advanced {
                        Some(duplication) => duplication,
                        None => output.cast::<IDXGIOutput1>().map_err(failed("读取显示器接口"))?.DuplicateOutput(&device).map_err(failed("复制桌面"))?,
                    };
                    let mode = duplication.GetDesc();
                    if mode.Rotation != DXGI_MODE_ROTATION_IDENTITY && mode.Rotation != DXGI_MODE_ROTATION_UNSPECIFIED {
                        return Err(DeskError::platform("显示器已旋转，改用 GDI 采集"));
                    }
                    let (width, height) = ((bounds.right - bounds.left) as u32, (bounds.bottom - bounds.top) as u32);
                    if (mode.ModeDesc.Width, mode.ModeDesc.Height) != (width, height) {
                        return Err(DeskError::platform("DXGI 桌面帧尺寸与显示器不符"));
                    }
                    let layout = D3D11_TEXTURE2D_DESC {
                        Width: width,
                        Height: height,
                        MipLevels: 1,
                        ArraySize: 1,
                        Format: mode.ModeDesc.Format,
                        SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                        Usage: D3D11_USAGE_STAGING,
                        CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                        ..Default::default()
                    };
                    let mut staging = None;
                    device.CreateTexture2D(&layout, None, Some(&mut staging)).map_err(failed("创建回读纹理"))?;
                    let staging = staging.ok_or_else(|| DeskError::platform("没有回读纹理"))?;
                    let source = Source::Duplication(Duplication {
                        desktop: super::unattended::desktop_moves(),
                        device,
                        context,
                        duplication: Some(duplication),
                        staging,
                        advanced_color,
                        gpu: None,
                        shape: None,
                        position: None,
                        fallback: None,
                        frame_from_gdi: false,
                        timed_out: false,
                    });
                    return Ok(Self {
                        source,
                        probe_adapter: Some(adapter.into()),
                        display: display.clone(),
                        frame: vec![0; (width * height * 4) as usize],
                        scrgb: Vec::new(),
                        has_frame: false,
                        independent: false,
                        accumulated_frames: 0,
                    });
                }
            }
        }
        Err(DeskError::platform("没有找到所选显示器的 DXGI 输出"))
    }

    pub(super) fn open_gdi(display: &Display, independent: bool) -> Result<Self> {
        let mut gdi = Gdi::open(display.bounds)?;
        let (device, probe_adapter) = crate::capture_policy::gdi_encoding_device(
            Gdi::monitor_adapter(display.monitor()),
            |adapter| create_device(adapter).ok(),
            |device| unsafe { device.cast::<IDXGIDevice>().ok()?.GetAdapter().ok() },
        );
        gdi.device = device;
        let frame = vec![0; gdi.surface.bytes];
        Ok(Self {
            source: Source::Gdi(gdi),
            probe_adapter,
            display: display.clone(),
            frame,
            scrgb: Vec::new(),
            has_frame: false,
            independent,
            accumulated_frames: 0,
        })
    }

    /// Waits up to `wait_milliseconds` for the screen or pointer to change. `Ok(true)` means `frame` or the
    /// pointer differs from the last call; an error means the capture has to be opened again.
    pub fn grab(&mut self, wait_milliseconds: u32) -> Result<bool> {
        self.grab_timed(wait_milliseconds, &mut Duration::default())
    }

    pub(super) fn acquisition_timed_out(&self) -> bool {
        matches!(&self.source, Source::Duplication(source) if source.timed_out)
    }

    pub(super) fn accumulated_frames(&self) -> u32 {
        self.accumulated_frames
    }

    pub(super) fn is_plain_gdi(&self) -> bool {
        matches!(self.source, Source::Gdi(_))
    }

    pub(super) fn privacy_probe(&mut self, points: [(i32, i32); 2]) -> Result<[[u8; 3]; 2]> {
        let width = self.width();
        let Source::Gdi(source) = &mut self.source else { return Err(super::local_privacy::unavailable()) };
        // Use the exact GDI source and flags of the outgoing stream, with no synthetic cursor painted on the sample.
        source.copy_desktop(&self.display)?;
        let pixels = source.surface.pixels()?;
        Ok(points.map(|(x, y)| {
            let offset = ((y - self.display.bounds.top) as usize * width + (x - self.display.bounds.left) as usize) * 4;
            [pixels[offset], pixels[offset + 1], pixels[offset + 2]]
        }))
    }

    pub(super) fn backend(&self) -> &'static str {
        match self.source {
            Source::Duplication(ref source) if !source.frame_from_gdi => "dxgi",
            _ => "gdi",
        }
    }

    /// A probe that outlives the Hello deadline must not retain the capture
    /// surface or use the immediate context that is encoding the real desktop.
    pub(super) fn probe_device(adapter: &IDXGIAdapter) -> Option<ID3D11Device> {
        create_device(Some(adapter)).ok()
    }

    pub(super) fn gpu_device(&self) -> Option<&ID3D11Device> {
        match &self.source {
            Source::Duplication(source) => Some(&source.device),
            Source::Gdi(gdi) => gdi.device.as_ref(),
        }
    }

    pub(super) fn gpu_scaling_device(&self, pq: bool) -> Option<&ID3D11Device> {
        match &self.source {
            Source::Duplication(source) if self.independent && !source.frame_from_gdi && source.advanced_color == pq && (!pq || !self.scrgb.is_empty()) => {
                Some(&source.device)
            }
            _ => None,
        }
    }

    pub(super) fn enable_gpu_capture(&mut self, pq: bool) -> Result<()> {
        let row_bytes = self.width() as u32 * 4;
        let Source::Duplication(source) = &mut self.source else { return Err(DeskError::platform("GPU 处理需要 DXGI 桌面采集")) };
        if source.gpu.is_some() {
            return Ok(());
        }
        unsafe {
            let mut desc = D3D11_TEXTURE2D_DESC::default();
            source.staging.GetDesc(&mut desc);
            desc.Usage = D3D11_USAGE_DEFAULT;
            desc.CPUAccessFlags = 0;
            // FP16 rows are twice the width of the SDR preview. Seed a still
            // HDR desktop from the original staging texture, never from BGRA.
            if pq {
                if desc.Format != DXGI_FORMAT_R16G16B16A16_FLOAT || self.scrgb.is_empty() || source.frame_from_gdi {
                    return Err(DeskError::platform("当前桌面没有 HDR 原始纹理"));
                }
                desc.BindFlags = D3D11_BIND_SHADER_RESOURCE.0 as u32;
            } else if desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM {
                return Err(DeskError::platform("当前桌面不是 BGRA 纹理"));
            }
            let initial = D3D11_SUBRESOURCE_DATA { pSysMem: self.frame.as_ptr().cast(), SysMemPitch: row_bytes, ..Default::default() };
            let mut texture = None;
            source
                .device
                .CreateTexture2D(&desc, (self.has_frame && !pq).then_some(&initial as *const _), Some(&mut texture))
                .map_err(failed("创建设备桌面纹理"))?;
            let texture = texture.ok_or_else(|| DeskError::platform("没有设备桌面纹理"))?;
            if pq && self.has_frame {
                source.context.CopyResource(&texture, &source.staging);
            }
            source.gpu = Some(GpuCapture { texture, current: self.has_frame });
        }
        Ok(())
    }

    pub(super) fn gpu_frame(&self) -> Option<&ID3D11Texture2D> {
        let Source::Duplication(source) = &self.source else { return None };
        source.gpu.as_ref().filter(|gpu| gpu.current).map(|gpu| &gpu.texture)
    }

    /// Read only a committed local surface. GPU capture stays enabled and
    /// keeps the encoder texture. The existing staging path validates pitch
    /// and converts HDR when needed, just as it does for CPU encoders.
    pub(super) fn board_pixels(&mut self) -> Option<&[u8]> {
        if !self.has_frame {
            return None;
        }
        let row_bytes = self.width() * 4;
        if let Source::Duplication(source) = &self.source
            && let Some(gpu) = source.gpu.as_ref().filter(|gpu| gpu.current)
        {
            unsafe { source.context.CopyResource(&source.staging, &gpu.texture) };
            source.read_pixels(&mut self.frame, &mut self.scrgb, row_bytes).ok()?;
        }
        Some(&self.frame)
    }

    pub(super) fn disable_gpu_capture(&mut self) -> Result<()> {
        let row_bytes = self.width() * 4;
        let Source::Duplication(source) = &mut self.source else { return Ok(()) };
        if let Some(gpu) = source.gpu.take().filter(|gpu| gpu.current) {
            unsafe { source.context.CopyResource(&source.staging, &gpu.texture) };
            if let Err(error) = source.read_pixels(&mut self.frame, &mut self.scrgb, row_bytes) {
                self.has_frame = false;
                return Err(error);
            }
        }
        Ok(())
    }

    pub(super) fn grab_timed(&mut self, wait_milliseconds: u32, waited: &mut Duration) -> Result<bool> {
        self.grab_source(wait_milliseconds, false, self.independent, waited)
    }

    pub(super) fn refresh_local_picture(&mut self, waited: &mut Duration) -> Result<bool> {
        self.grab_source(0, true, self.independent, waited)
    }

    pub(super) fn grab_shared_picture(&mut self, refresh: bool, waited: &mut Duration) -> Result<bool> {
        self.grab_source(0, refresh, true, waited)
    }

    fn grab_source(&mut self, wait_milliseconds: u32, refresh_surface: bool, independent: bool, waited: &mut Duration) -> Result<bool> {
        let row_bytes = self.width() * 4;
        self.accumulated_frames = 0;
        let first = !self.has_frame || refresh_surface;
        match &mut self.source {
            Source::Duplication(source) => unsafe {
                let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
                let mut resource = None;
                let duplication = source.interface()?;
                let start = Instant::now();
                let acquired = duplication.AcquireNextFrame(wait_milliseconds, &mut info, &mut resource);
                *waited += start.elapsed();
                let acquired = match acquired {
                    Ok(()) => true,
                    Err(error) if error.code() == DXGI_ERROR_WAIT_TIMEOUT => false,
                    Err(error) => return Err(source.failure("获取桌面画面", error)),
                };
                source.timed_out = !acquired;
                self.accumulated_frames = if acquired { info.AccumulatedFrames } else { 0 };
                let mut changed = false;
                if acquired && info.LastMouseUpdateTime != 0 {
                    source.position = info.PointerPosition.Visible.as_bool().then_some(info.PointerPosition.Position);
                    changed = !independent;
                }
                if acquired && info.PointerShapeBufferSize > 0 {
                    let mut data = vec![0u8; info.PointerShapeBufferSize as usize];
                    let (mut used, mut shape) = (0, DXGI_OUTDUPL_POINTER_SHAPE_INFO::default());
                    if source.interface()?.GetFramePointerShape(data.len() as u32, data.as_mut_ptr().cast(), &mut used, &mut shape).is_ok() {
                        let kind = match shape.Type {
                            1 => Some(PointerKind::Monochrome),
                            2 => Some(PointerKind::Color),
                            4 => Some(PointerKind::MaskedColor),
                            _ => None,
                        };
                        let rows = if kind == Some(PointerKind::Monochrome) { shape.Height / 2 } else { shape.Height };
                        let image =
                            kind.map(|kind| PointerShape { kind, width: shape.Width as usize, height: rows as usize, pitch: shape.Pitch as usize, data });
                        source.shape = image.filter(PointerShape::is_complete);
                    }
                }
                let copied = if should_copy_dxgi(acquired, info.LastPresentTime != 0, first, source.frame_from_gdi) {
                    resource.and_then(|resource| resource.cast::<ID3D11Texture2D>().ok()).map(|texture| {
                        let mut incoming = D3D11_TEXTURE2D_DESC::default();
                        let mut staging = D3D11_TEXTURE2D_DESC::default();
                        texture.GetDesc(&mut incoming);
                        source.staging.GetDesc(&mut staging);
                        if (incoming.Width, incoming.Height) != (staging.Width, staging.Height)
                            || !matches!(incoming.Format, DXGI_FORMAT_B8G8R8A8_UNORM | DXGI_FORMAT_R16G16B16A16_FLOAT)
                        {
                            return Err(DeskError::platform("桌面采集格式已改变"));
                        }
                        if incoming.Format != staging.Format {
                            // Re-enter the CPU path for this first sample so
                            // the stream can renegotiate a lost HDR desktop.
                            source.gpu = None;
                        }
                        if let Some(gpu) = source.gpu.as_mut().filter(|_| independent) {
                            source.context.CopyResource(&gpu.texture, &texture);
                            gpu.current = true;
                            return Ok(());
                        }
                        if incoming.Format != staging.Format {
                            staging.Format = incoming.Format;
                            let mut replacement = None;
                            source.device.CreateTexture2D(&staging, None, Some(&mut replacement)).map_err(failed("更新桌面回读格式"))?;
                            source.staging = replacement.ok_or_else(|| DeskError::platform("没有回读纹理"))?;
                        }
                        source.context.CopyResource(&source.staging, &texture);
                        source.read_pixels(&mut self.frame, &mut self.scrgb, row_bytes)?;
                        if let Some(gpu) = &mut source.gpu {
                            gpu.current = false;
                        }
                        Ok(())
                    })
                } else {
                    None
                };
                if acquired && let Err(error) = source.interface()?.ReleaseFrame() {
                    return Err(source.failure("释放桌面画面", error));
                }
                if refresh_surface && copied.is_none() && self.scrgb.is_empty() {
                    let fallback = match &mut source.fallback {
                        Some(fallback) => fallback,
                        None => source.fallback.insert(Gdi::open(self.display.bounds)?),
                    };
                    let changed = fallback.grab(&self.display, independent, first || !source.frame_from_gdi, &mut self.frame)?;
                    source.frame_from_gdi = true;
                    self.scrgb.clear();
                    if let Some(gpu) = &mut source.gpu {
                        gpu.current = false;
                    }
                    self.has_frame = true;
                    return Ok(changed);
                }
                match copied {
                    Some(Ok(())) => {
                        source.frame_from_gdi = false;
                        self.has_frame = true;
                        Ok(true)
                    }
                    Some(Err(error)) => Err(error),
                    None => Ok(changed && !refresh_surface),
                }
            },
            Source::Gdi(source) => {
                if wait_milliseconds != 0 {
                    let start = Instant::now();
                    std::thread::sleep(Duration::from_millis(u64::from(wait_milliseconds.min(15))));
                    *waited += start.elapsed();
                }
                let changed = source.grab(&self.display, independent, first, &mut self.frame)?;
                self.has_frame = true;
                Ok(changed)
            }
        }
    }

    /// The pointer to draw over `frame`, when the capture delivers it separately.
    pub fn pointer(&self) -> Option<Pointer> {
        if self.independent {
            return None;
        }
        let Source::Duplication(source) = &self.source else { return None };
        if source.frame_from_gdi {
            return None;
        }
        // Desktop duplication reports where the shape's top-left corner is, not where its hot spot is.
        let position = source.position?;
        Some(Pointer { shape: source.shape.clone()?, x: position.x, y: position.y, hotspot: (0, 0) })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "requires a separate Windows preview on a DXGI desktop"]
    fn gdi_probe_and_access_lost_reopen_keep_device_and_cursor_mode() {
        assert_ne!(env!("QUIETDESK_WINDOWS_APP_ID"), "QuietDesk.Windows");
        assert_eq!(std::env::var("QUIETDESK_ISOLATED_DESKTOP_CHECK").as_deref(), Ok("1"));
        let _com = super::super::util::Com::enter();
        let displays = displays::outputs().unwrap();
        let gdi = ScreenCapture::open_gdi(&displays[0], true).unwrap().ready().unwrap();
        let mut screen = gdi.retry_duplication().unwrap();
        let Source::Duplication(source) = &mut screen.source else { panic!("GDI substituted for DXGI") };
        let _ = source.failure("acquire", DXGI_ERROR_WAIT_TIMEOUT.into());
        assert!(!screen.access_lost());
        let Source::Duplication(source) = &mut screen.source else { unreachable!() };
        let _ = source.failure("acquire", DXGI_ERROR_ACCESS_LOST.into());
        assert!(screen.access_lost());
        let recovered = screen.retry_duplication().unwrap();
        assert!(recovered.independent && recovered.has_frame());
        assert_eq!(recovered.backend(), "dxgi");
        assert_eq!(recovered.gpu_device(), gdi.gpu_device());
    }

    #[test]
    fn first_acquisition_after_gdi_restores_dxgi_even_on_pointer_only_updates() {
        assert!(!should_copy_dxgi(false, false, true, true));
        assert!(should_copy_dxgi(true, false, false, true));
        assert!(!should_copy_dxgi(true, false, false, false));
        assert!(should_copy_dxgi(true, true, false, false));
        assert!(should_copy_dxgi(true, false, true, false));
    }
}
