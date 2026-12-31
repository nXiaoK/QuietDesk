//! Optional FP16 desktop -> scaled, full-range P010 on the encoder device.
//! The first conversion is a small synthetic color chart. Never sample a
//! user's desktop to decide whether the adapter supports this path.
use super::util::failed;
use quietdesk_core::error::{DeskError, Result};
use std::ffi::c_void;
use std::ptr;
use std::sync::OnceLock;
use windows::Win32::Foundation::{FreeLibrary, HMODULE};
use windows::Win32::Graphics::Direct3D::ID3DBlob;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::*;
use windows::Win32::System::LibraryLoader::{GetProcAddress, LOAD_LIBRARY_SEARCH_SYSTEM32, LoadLibraryExW};
use windows::core::{HRESULT, Interface, PCSTR, s, w};

const SOURCE: &[u8] = include_bytes!("gpu_p010.hlsl");
const CHART: usize = 16;
const SAMPLE: DXGI_SAMPLE_DESC = DXGI_SAMPLE_DESC { Count: 1, Quality: 0 };
type Compile = unsafe extern "system" fn(
    *const c_void,
    usize,
    PCSTR,
    *const c_void,
    *mut c_void,
    PCSTR,
    PCSTR,
    u32,
    u32,
    *mut Option<ID3DBlob>,
    *mut Option<ID3DBlob>,
) -> HRESULT;

fn compile() -> Option<[Vec<u8>; 2]> {
    // Do not add a mandatory loader dependency to the CPU-only client.
    struct Library(HMODULE);
    impl Drop for Library {
        fn drop(&mut self) {
            unsafe {
                let _ = FreeLibrary(self.0);
            }
        }
    }
    unsafe {
        let lib = Library(LoadLibraryExW(w!("d3dcompiler_47.dll"), None, LOAD_LIBRARY_SEARCH_SYSTEM32).ok()?);
        let entry = GetProcAddress(lib.0, s!("D3DCompile"))?;
        let compile: Compile = std::mem::transmute(entry);
        let build = |name| {
            let mut code = None;
            compile(
                SOURCE.as_ptr().cast(),
                SOURCE.len(),
                PCSTR::null(),
                ptr::null(),
                ptr::null_mut(),
                name,
                s!("cs_5_0"),
                1 << 13,
                0,
                &mut code,
                ptr::null_mut(),
            )
            .ok()
            .ok()?;
            let code = code?;
            Some(std::slice::from_raw_parts(code.GetBufferPointer().cast::<u8>(), code.GetBufferSize()).to_vec())
        };
        Some([build(s!("Split"))?, build(s!("CopyChroma"))?])
    }
}

fn unavailable() -> DeskError {
    DeskError::platform("当前设备不支持 P010 纹理转换")
}

fn layout(size: (u32, u32), format: DXGI_FORMAT, bind: u32) -> D3D11_TEXTURE2D_DESC {
    D3D11_TEXTURE2D_DESC {
        Width: size.0,
        Height: size.1,
        MipLevels: 1,
        ArraySize: 1,
        Format: format,
        SampleDesc: SAMPLE,
        Usage: D3D11_USAGE_DEFAULT,
        BindFlags: bind,
        ..Default::default()
    }
}

fn texture(device: &ID3D11Device, desc: &D3D11_TEXTURE2D_DESC) -> Result<ID3D11Texture2D> {
    let mut value = None;
    unsafe { device.CreateTexture2D(desc, None, Some(&mut value)) }.map_err(failed("创建 HDR 转换表面"))?;
    value.ok_or_else(unavailable)
}

fn write_view(device: &ID3D11Device, texture: &ID3D11Texture2D, format: DXGI_FORMAT) -> Result<ID3D11UnorderedAccessView> {
    let view = D3D11_UNORDERED_ACCESS_VIEW_DESC {
        Format: format,
        ViewDimension: D3D11_UAV_DIMENSION_TEXTURE2D,
        Anonymous: D3D11_UNORDERED_ACCESS_VIEW_DESC_0 { Texture2D: D3D11_TEX2D_UAV { MipSlice: 0 } },
    };
    let mut output = None;
    unsafe { device.CreateUnorderedAccessView(texture, Some(&view), Some(&mut output)) }.map_err(failed("绑定 P010 输出平面"))?;
    output.ok_or_else(unavailable)
}

fn read_view(device: &ID3D11Device, texture: &ID3D11Texture2D) -> Result<ID3D11ShaderResourceView> {
    let mut input = None;
    unsafe { device.CreateShaderResourceView(texture, None, Some(&mut input)) }.map_err(failed("绑定 HDR 输入纹理"))?;
    input.ok_or_else(unavailable)
}

struct Planes {
    size: (u32, u32),
    output: ID3D11Texture2D,
    y: ID3D11UnorderedAccessView,
    uv: ID3D11UnorderedAccessView,
    scratch: ID3D11UnorderedAccessView,
    saved: ID3D11ShaderResourceView,
}

impl Planes {
    fn new(device: &ID3D11Device, size: (u32, u32)) -> Result<Self> {
        if size.0 == 0 || size.1 == 0 || (size.0 | size.1) & 1 != 0 {
            return Err(unavailable());
        }
        let write = D3D11_BIND_UNORDERED_ACCESS.0 as u32;
        let output = texture(device, &layout(size, DXGI_FORMAT_P010, write))?;
        let scratch = texture(device, &layout((size.0 / 2, size.1 / 2), DXGI_FORMAT_R16G16_UINT, write | D3D11_BIND_SHADER_RESOURCE.0 as u32))?;
        Ok(Self {
            size,
            y: write_view(device, &output, DXGI_FORMAT_R16_UINT)?,
            uv: write_view(device, &output, DXGI_FORMAT_R16G16_UINT)?,
            scratch: write_view(device, &scratch, DXGI_FORMAT_R16G16_UINT)?,
            saved: read_view(device, &scratch)?,
            output,
        })
    }
}

pub(super) struct HdrConverter {
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    record: ID3D11DeviceContext,
    split: ID3D11ComputeShader,
    copy: ID3D11ComputeShader,
    // Cached commands reference one capture texture only. Re-record after
    // any source change, including a cursor-mode transition or a rebind.
    recorded: Option<(ID3D11Texture2D, ID3D11CommandList)>,
    planes: Planes,
}

impl HdrConverter {
    pub(super) fn new(device: &ID3D11Device, size: (u32, u32)) -> Result<Self> {
        static PROGRAM: OnceLock<Option<[Vec<u8>; 2]>> = OnceLock::new();
        let [split, copy] = PROGRAM.get_or_init(compile).as_ref().ok_or_else(unavailable)?;
        let shader = |code: &[u8]| {
            let mut value = None;
            unsafe { device.CreateComputeShader(code, None, Some(&mut value)) }.map_err(failed("加载 HDR 转换着色器"))?;
            value.ok_or_else(unavailable)
        };
        let context = unsafe { device.GetImmediateContext() }.map_err(failed("读取 HDR 设备上下文"))?;
        let mut record = None;
        unsafe { device.CreateDeferredContext(0, Some(&mut record)) }.map_err(failed("创建 HDR 命令上下文"))?;
        let mut converter = Self {
            device: device.clone(),
            context,
            record: record.ok_or_else(unavailable)?,
            split: shader(split)?,
            copy: shader(copy)?,
            recorded: None,
            planes: Planes::new(device, (CHART as u32, CHART as u32))?,
        };
        converter.verify()?;
        converter.recorded = None;
        converter.planes = Planes::new(device, size)?;
        Ok(converter)
    }

    pub(super) fn device(&self) -> &ID3D11Device {
        &self.device
    }
    pub(super) fn texture(&self) -> &ID3D11Texture2D {
        &self.planes.output
    }

    fn record(&self, input: &ID3D11Texture2D) -> Result<ID3D11CommandList> {
        let mut desc = D3D11_TEXTURE2D_DESC::default();
        unsafe { input.GetDesc(&mut desc) };
        if desc.Format != DXGI_FORMAT_R16G16B16A16_FLOAT
            || desc.ArraySize != 1
            || desc.MipLevels != 1
            || desc.SampleDesc != SAMPLE
            || unsafe { input.GetDevice() }.map_err(failed("读取 HDR 纹理设备"))? != self.device
        {
            return Err(unavailable());
        }
        let source = read_view(&self.device, input)?;
        let output = &self.planes;
        let groups = (output.size.0.div_ceil(16), output.size.1.div_ceil(16));
        let mut commands = None;
        unsafe {
            let ctx = &self.record;
            ctx.CSSetShader(&self.split, None);
            ctx.CSSetShaderResources(0, Some(&[Some(source)]));
            let views = [Some(output.y.clone()), Some(output.scratch.clone())];
            ctx.CSSetUnorderedAccessViews(0, 2, Some(views.as_ptr()), None);
            ctx.Dispatch(groups.0, groups.1, 1);
            ctx.CSSetUnorderedAccessViews(0, 2, Some([None, None].as_ptr()), None);
            ctx.CSSetShader(&self.copy, None);
            ctx.CSSetShaderResources(0, Some(&[None, Some(output.saved.clone())]));
            ctx.CSSetUnorderedAccessViews(1, 1, Some(&Some(output.uv.clone())), None);
            ctx.Dispatch(groups.0, groups.1, 1);
            ctx.FinishCommandList(false, Some(&mut commands)).map_err(failed("录制 HDR 转换命令"))?;
        }
        commands.ok_or_else(unavailable)
    }

    pub(super) fn convert(&mut self, source: &ID3D11Texture2D) -> Result<()> {
        if self.recorded.as_ref().is_none_or(|(prior, _)| prior.as_raw() != source.as_raw()) {
            self.recorded = Some((source.clone(), self.record(source)?));
        }
        let (_, commands) = self.recorded.as_ref().ok_or_else(unavailable)?;
        unsafe {
            self.context.ExecuteCommandList(commands, true);
            self.device.GetDeviceRemovedReason().map_err(failed("执行 HDR 画面转换"))?;
        }
        Ok(())
    }

    fn verify(&mut self) -> Result<()> {
        let half = [0u16, 0x3400, 0x3800, 0x3c00, 0x4000, 0x4400];
        let levels = [0.0, 0.25, 0.5, 1.0, 2.0, 4.0];
        let pattern = |x: usize, y: usize| [x / 2 % 6, y / 2 % 6, (x + y) / 3 % 6];
        let mut pixels = Vec::with_capacity(CHART * CHART);
        for y in 0..CHART {
            for x in 0..CHART {
                let [r, g, b] = pattern(x, y).map(|i| half[i]);
                pixels.push([r, g, b, 0x3c00]);
            }
        }
        let mut expected = vec![0; CHART * CHART * 3];
        quietdesk_core::pixel::hdr::scrgb_to_p010((CHART, CHART), |x, y| pattern(x, y).map(|i| levels[i]), &mut expected);
        let desc = layout(self.planes.size, DXGI_FORMAT_R16G16B16A16_FLOAT, D3D11_BIND_SHADER_RESOURCE.0 as u32);
        let data = D3D11_SUBRESOURCE_DATA { pSysMem: pixels.as_ptr().cast(), SysMemPitch: (CHART * 8) as u32, ..Default::default() };
        let mut chart = None;
        unsafe { self.device.CreateTexture2D(&desc, Some(&data), Some(&mut chart)) }.map_err(failed("创建 HDR 校验图"))?;
        self.convert(&chart.ok_or_else(unavailable)?)?;
        let staging = texture(
            &self.device,
            &D3D11_TEXTURE2D_DESC {
                Usage: D3D11_USAGE_STAGING,
                CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                ..layout(self.planes.size, DXGI_FORMAT_P010, 0)
            },
        )?;
        let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
        unsafe {
            self.context.CopyResource(&staging, self.texture());
            self.context.Map(&staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped)).map_err(failed("检查 HDR 输出"))?;
        }
        let pitch = mapped.RowPitch as usize;
        let valid = !mapped.pData.is_null()
            && pitch >= CHART * 2
            && expected.as_chunks::<{ CHART * 2 }>().0.iter().enumerate().all(|(row, reference)| {
                let bytes = unsafe { std::slice::from_raw_parts(mapped.pData.cast::<u8>().add(row * pitch), reference.len()) };
                matches_codes(reference, bytes)
            });
        unsafe {
            self.context.Unmap(&staging, 0);
        }
        if valid { Ok(()) } else { Err(DeskError::platform("显卡 P010 颜色自检未通过")) }
    }
}

fn matches_codes(expected: &[u8], actual: &[u8]) -> bool {
    expected.len() == actual.len()
        && expected.len().is_multiple_of(2)
        && expected.as_chunks::<2>().0.iter().zip(actual.as_chunks::<2>().0).all(|(a, b)| {
            let word = u16::from_le_bytes(*b);
            word & 63 == 0 && u16::from_le_bytes(*a).abs_diff(word) <= 2 * 64
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn p010_chart_rejects_wrong_alignment_and_overlarge_color_errors() {
        let codes = |words: &[u16]| words.iter().flat_map(|v| v.to_le_bytes()).collect::<Vec<_>>();
        let expected = codes(&[0, 512 << 6, 1023 << 6]);
        assert!(matches_codes(&expected, &codes(&[0, 510 << 6, 1023 << 6])));
        assert!(!matches_codes(&expected, &codes(&[1, 512 << 6, 1023 << 6])));
        assert!(!matches_codes(&expected, &codes(&[0, 515 << 6, 1023 << 6])));
        assert!(!matches_codes(&expected, &expected[..4]));
    }

    #[test]
    #[ignore = "requires Windows system FXC"]
    fn compile_embedded_p010_shaders() {
        assert!(compile().is_some());
    }

    #[test]
    #[ignore = "requires Windows D3D11 planar UAV writes"]
    fn hardware_p010_shader_matches_reference_on_both_planes() {
        let device = crate::win::capture::create_device(None).unwrap();
        HdrConverter::new(&device, (1920, 1080)).unwrap();
    }
}
