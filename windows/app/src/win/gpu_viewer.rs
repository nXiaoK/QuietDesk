//! Media Foundation -> D3D11 video processor -> Direct2D, on one device.
//! Decoder surfaces return to the transform after the blit. The mailbox
//! and the displayed bitmap each retain their own immutable output lease.
use super::capture;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::messages::StreamSettings;
use std::mem::ManuallyDrop;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use windows::Win32::Foundation::{E_FAIL, E_INVALIDARG, E_NOTIMPL, E_POINTER, HWND, RECT};
use windows::Win32::Graphics::Direct2D::Common::*;
use windows::Win32::Graphics::Direct2D::*;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::*;
use windows::Win32::Graphics::Dxgi::*;
use windows::Win32::Media::MediaFoundation::*;
use windows::core::{Interface, Result as WinResult};

const BGRA: D2D1_PIXEL_FORMAT = D2D1_PIXEL_FORMAT { format: DXGI_FORMAT_B8G8R8A8_UNORM, alphaMode: D2D1_ALPHA_MODE_IGNORE };
const SAMPLE: DXGI_SAMPLE_DESC = DXGI_SAMPLE_DESC { Count: 1, Quality: 0 };

pub(super) struct DecoderDevice {
    device: ID3D11Device,
    _manager: IMFDXGIDeviceManager,
    processor: Option<Converter>,
    failed: Arc<AtomicBool>,
}

impl DecoderDevice {
    pub(super) fn bind(transform: &IMFTransform) -> Result<Self> {
        if unsafe { transform.GetAttributes().and_then(|attrs| attrs.GetUINT32(&MF_SA_D3D11_AWARE)) }.unwrap_or_default() == 0 {
            return Err(DeskError::platform("解码器不支持 D3D11"));
        }
        let device = capture::create_device(None)?;
        let setup = || -> WinResult<_> {
            unsafe {
                let context = device.GetImmediateContext()?;
                let threading = context.cast::<ID3D11Multithread>()?;
                let _ = threading.SetMultithreadProtected(true);
                if !threading.GetMultithreadProtected().as_bool() {
                    return Err(E_NOTIMPL.into());
                }
                context.cast::<ID3D11VideoContext1>()?;
                let (mut token, mut manager) = (0, None);
                MFCreateDXGIDeviceManager(&mut token, &mut manager)?;
                let manager = manager.ok_or(E_POINTER)?;
                manager.ResetDevice(&device, token)?;
                transform.ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, manager.as_raw() as usize)?;
                Ok(manager)
            }
        };
        let manager = setup().map_err(super::util::failed("连接 D3D11 视频解码器"))?;
        Ok(Self { device, _manager: manager, processor: None, failed: Arc::default() })
    }

    pub(super) fn convert(&mut self, sample: &IMFSample, size: (u32, u32)) -> WinResult<Arc<Surface>> {
        if self.failed.load(Ordering::Acquire) {
            return Err(E_FAIL.into());
        }
        unsafe {
            let buffer: IMFDXGIBuffer = sample.GetBufferByIndex(0)?.cast()?;
            let mut raw = std::ptr::null_mut();
            buffer.GetResource(&ID3D11Texture2D::IID, &mut raw)?;
            if raw.is_null() {
                return Err(E_POINTER.into());
            }
            let source = ID3D11Texture2D::from_raw(raw);
            let slice = buffer.GetSubresourceIndex()?;
            let mut desc = D3D11_TEXTURE2D_DESC::default();
            source.GetDesc(&mut desc);
            if !valid_input(&desc, slice, size) || source.GetDevice()? != self.device {
                return Err(E_INVALIDARG.into());
            }
            if self.processor.as_ref().is_none_or(|processor| processor.size != size) {
                self.processor = Some(Converter::new(&self.device, size)?);
            }
            self.processor.as_mut().ok_or(E_POINTER)?.blit(&self.device, &source, slice, &self.failed)
        }
    }
}

fn valid_input(desc: &D3D11_TEXTURE2D_DESC, slice: u32, (w, h): (u32, u32)) -> bool {
    desc.Format == DXGI_FORMAT_NV12
        && desc.MipLevels == 1
        && slice < desc.ArraySize
        && desc.SampleDesc.Count == 1
        && w >= 2
        && h >= 2
        && w.is_multiple_of(2)
        && h.is_multiple_of(2)
        && w <= desc.Width
        && h <= desc.Height
        && desc.Width <= StreamSettings::NATIVE_LONGEST_EDGE as u32
        && desc.Height <= StreamSettings::NATIVE_LONGEST_EDGE as u32
        && w as usize * h as usize <= StreamSettings::MAXIMUM_PIXELS
}

struct Converter {
    size: (u32, u32),
    video: ID3D11VideoDevice,
    context: ID3D11VideoContext1,
    formats: ID3D11VideoProcessorEnumerator,
    processor: ID3D11VideoProcessor,
    pool: Vec<Arc<Surface>>,
}

impl Converter {
    fn new(device: &ID3D11Device, size: (u32, u32)) -> WinResult<Self> {
        unsafe {
            let video: ID3D11VideoDevice = device.cast()?;
            let context: ID3D11VideoContext1 = device.GetImmediateContext()?.cast()?;
            let rate = DXGI_RATIONAL { Numerator: 60, Denominator: 1 };
            let formats = video.CreateVideoProcessorEnumerator(&D3D11_VIDEO_PROCESSOR_CONTENT_DESC {
                InputFrameFormat: D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE,
                InputFrameRate: rate,
                InputWidth: size.0,
                InputHeight: size.1,
                OutputFrameRate: rate,
                OutputWidth: size.0,
                OutputHeight: size.1,
                Usage: D3D11_VIDEO_USAGE_PLAYBACK_NORMAL,
            })?;
            let conversion: ID3D11VideoProcessorEnumerator1 = formats.cast()?;
            let src = DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709;
            let dst = DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
            if !conversion.CheckVideoProcessorFormatConversion(DXGI_FORMAT_NV12, src, BGRA.format, dst)?.as_bool() {
                return Err(E_NOTIMPL.into());
            }
            let processor = video.CreateVideoProcessor(&formats, 0)?;
            let rect = RECT { left: 0, top: 0, right: size.0 as i32, bottom: size.1 as i32 };
            context.VideoProcessorSetStreamFrameFormat(&processor, 0, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
            context.VideoProcessorSetStreamAutoProcessingMode(&processor, 0, false);
            context.VideoProcessorSetStreamColorSpace1(&processor, 0, src);
            context.VideoProcessorSetOutputColorSpace1(&processor, dst);
            context.VideoProcessorSetStreamSourceRect(&processor, 0, true, Some(&rect));
            context.VideoProcessorSetStreamDestRect(&processor, 0, true, Some(&rect));
            context.VideoProcessorSetOutputTargetRect(&processor, true, Some(&rect));
            Ok(Self { size, video, context, formats, processor, pool: Vec::new() })
        }
    }

    fn blit(&mut self, device: &ID3D11Device, source: &ID3D11Texture2D, slice: u32, failed: &Arc<AtomicBool>) -> WinResult<Arc<Surface>> {
        unsafe {
            let mut input = None;
            self.video.CreateVideoProcessorInputView(
                source,
                &self.formats,
                &D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC {
                    ViewDimension: D3D11_VPIV_DIMENSION_TEXTURE2D,
                    Anonymous: D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC_0 { Texture2D: D3D11_TEX2D_VPIV { MipSlice: 0, ArraySlice: slice } },
                    ..Default::default()
                },
                Some(&mut input),
            )?;
            let input = input.ok_or(E_POINTER)?;
            let surface = if let Some(available) = self.pool.iter().find(|surface| Arc::strong_count(surface) == 1) {
                available.clone()
            } else {
                // The decode staging slot, mailbox, UI and an in-progress draw
                // may each retain a different frame. Never overwrite one.
                if self.pool.len() >= 5 {
                    return Err(E_FAIL.into());
                }
                let surface = Arc::new(Surface::new(device, self, failed.clone())?);
                self.pool.push(surface.clone());
                surface
            };
            let mut stream = D3D11_VIDEO_PROCESSOR_STREAM { Enable: true.into(), pInputSurface: ManuallyDrop::new(Some(input)), ..Default::default() };
            let result = self.context.VideoProcessorBlt(&self.processor, &surface.view, 0, std::slice::from_ref(&stream));
            ManuallyDrop::drop(&mut stream.pInputSurface);
            result?;
            Ok(surface)
        }
    }
}

pub(super) struct Surface {
    device: ID3D11Device,
    texture: ID3D11Texture2D,
    view: ID3D11VideoProcessorOutputView,
    failed: Arc<AtomicBool>,
}

impl Surface {
    fn new(device: &ID3D11Device, converter: &Converter, failed: Arc<AtomicBool>) -> WinResult<Self> {
        unsafe {
            let mut texture = None;
            device.CreateTexture2D(
                &D3D11_TEXTURE2D_DESC {
                    Width: converter.size.0,
                    Height: converter.size.1,
                    MipLevels: 1,
                    ArraySize: 1,
                    Format: BGRA.format,
                    SampleDesc: SAMPLE,
                    Usage: D3D11_USAGE_DEFAULT,
                    BindFlags: (D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE).0 as u32,
                    ..Default::default()
                },
                None,
                Some(&mut texture),
            )?;
            let texture = texture.ok_or(E_POINTER)?;
            let mut view = None;
            converter.video.CreateVideoProcessorOutputView(
                &texture,
                &converter.formats,
                &D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC { ViewDimension: D3D11_VPOV_DIMENSION_TEXTURE2D, ..Default::default() },
                Some(&mut view),
            )?;
            Ok(Self { device: device.clone(), texture, view: view.ok_or(E_POINTER)?, failed })
        }
    }

    pub(super) fn disable(&self) {
        self.failed.store(true, Ordering::Release);
    }
    pub(super) fn usable(&self) -> bool {
        !self.failed.load(Ordering::Acquire)
    }

    pub(super) fn bitmap(&self, target: &ID2D1RenderTarget) -> WinResult<ID2D1Bitmap> {
        unsafe {
            let source: IDXGISurface = self.texture.cast()?;
            let properties = D2D1_BITMAP_PROPERTIES { pixelFormat: BGRA, dpiX: 96., dpiY: 96. };
            let mut bitmap = None;
            target.CreateSharedBitmap(&IDXGISurface::IID, source.as_raw(), Some(&properties), &mut bitmap)?;
            bitmap.ok_or_else(|| E_POINTER.into())
        }
    }

    /// Only requested for an authorized screenshot, thumbnail or recovery.
    pub(super) fn readback(&self, size: (usize, usize)) -> WinResult<Arc<Vec<u8>>> {
        unsafe {
            let context = self.device.GetImmediateContext()?;
            let mut desc = D3D11_TEXTURE2D_DESC::default();
            self.texture.GetDesc(&mut desc);
            if size != (desc.Width as usize, desc.Height as usize) {
                return Err(E_INVALIDARG.into());
            }
            desc.Usage = D3D11_USAGE_STAGING;
            desc.BindFlags = 0;
            desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
            let mut staging = None;
            self.device.CreateTexture2D(&desc, None, Some(&mut staging))?;
            let staging = staging.ok_or(E_POINTER)?;
            let row = size.0 * 4;
            let mut pixels = vec![0u8; row * size.1];
            context.CopyResource(&staging, &self.texture);
            let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
            context.Map(&staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))?;
            let pitch = mapped.RowPitch as usize;
            let valid = !mapped.pData.is_null() && pitch >= row && pitch.checked_mul(size.1).is_some_and(|n| n <= isize::MAX as usize);
            if valid {
                for (i, dest) in pixels.chunks_exact_mut(row).enumerate() {
                    std::ptr::copy_nonoverlapping(mapped.pData.cast::<u8>().add(i * pitch), dest.as_mut_ptr(), row);
                }
            }
            context.Unmap(&staging, 0);
            if !valid {
                return Err(E_INVALIDARG.into());
            }
            Ok(Arc::new(pixels))
        }
    }
}

/// The existing chrome, annotations and cursor still share a GDI-capable
/// Direct2D target. Only the window thread creates or presents swap chains.
pub(super) struct Presentation {
    chain: IDXGISwapChain1,
    device: ID3D11Device,
    pub(super) target: ID2D1RenderTarget,
    pub(super) brush: ID2D1SolidColorBrush,
}

impl Presentation {
    pub(super) fn matches(&self, surface: &Surface, size: D2D_SIZE_U) -> bool {
        self.device == surface.device && unsafe { self.target.GetPixelSize() } == size
    }

    pub(super) fn new(factory: &ID2D1Factory, window: HWND, surface: &Surface, size: D2D_SIZE_U) -> WinResult<Self> {
        unsafe {
            let device = surface.device.clone();
            let owner: IDXGIFactory2 = device.cast::<IDXGIDevice>()?.GetAdapter()?.GetParent()?;
            let chain = owner.CreateSwapChainForHwnd(
                &device,
                window,
                &DXGI_SWAP_CHAIN_DESC1 {
                    Width: size.width,
                    Height: size.height,
                    Format: BGRA.format,
                    SampleDesc: SAMPLE,
                    BufferUsage: DXGI_USAGE_RENDER_TARGET_OUTPUT,
                    BufferCount: 2,
                    SwapEffect: DXGI_SWAP_EFFECT_DISCARD,
                    Scaling: DXGI_SCALING_STRETCH,
                    AlphaMode: DXGI_ALPHA_MODE_IGNORE,
                    Flags: DXGI_SWAP_CHAIN_FLAG_GDI_COMPATIBLE.0 as u32,
                    ..Default::default()
                },
                None,
                None,
            )?;
            owner.MakeWindowAssociation(window, DXGI_MWA_NO_ALT_ENTER)?;
            let back: IDXGISurface = chain.GetBuffer(0)?;
            let target = factory.CreateDxgiSurfaceRenderTarget(
                &back,
                &D2D1_RENDER_TARGET_PROPERTIES {
                    pixelFormat: BGRA,
                    dpiX: 96.,
                    dpiY: 96.,
                    usage: D2D1_RENDER_TARGET_USAGE_GDI_COMPATIBLE,
                    ..Default::default()
                },
            )?;
            target.cast::<ID2D1GdiInteropRenderTarget>()?;
            let brush = target.CreateSolidColorBrush(&D2D1_COLOR_F { a: 1., ..Default::default() }, None)?;
            Ok(Self { chain, device, target, brush })
        }
    }

    pub(super) fn present(&self) -> WinResult<()> {
        unsafe { self.chain.Present(0, DXGI_PRESENT(0)).ok() }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn decoded_surface_matches_visible_nv12_aperture_and_selected_array_slice() {
        let mut desc =
            D3D11_TEXTURE2D_DESC { Width: 1920, Height: 1088, MipLevels: 1, ArraySize: 6, Format: DXGI_FORMAT_NV12, SampleDesc: SAMPLE, ..Default::default() };
        assert!(valid_input(&desc, 5, (1920, 1080)));
        assert!(!valid_input(&desc, 6, (1920, 1080)));
        assert!(!valid_input(&desc, 1, (1921, 1080)));
        assert!(!valid_input(&desc, 1, (1920, 1090)));
        desc.Format = DXGI_FORMAT_P010;
        assert!(!valid_input(&desc, 1, (1920, 1080)));
    }

    #[test]
    fn rejects_odd_empty_and_oversized_surfaces_before_using_video_views() {
        let mut desc =
            D3D11_TEXTURE2D_DESC { Width: 8192, Height: 8192, MipLevels: 1, ArraySize: 1, Format: DXGI_FORMAT_NV12, SampleDesc: SAMPLE, ..Default::default() };
        for invalid in [(0, 10), (4096, 4095), (8192, 8192), (3841, 2160)] {
            assert!(!valid_input(&desc, 0, invalid));
        }
        assert!(valid_input(&desc, 0, (3840, 2160)));
        desc.MipLevels = 2;
        assert!(!valid_input(&desc, 0, (3840, 2160)));
    }
}
