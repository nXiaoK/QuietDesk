//! Same-display, same-desktop-generation GPU snapshots for concurrent viewers.
//! A handle stays in process. Each encoder reads only its own local texture.
use super::util::failed;
use quietdesk_core::error::{DeskError, Result};
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::sync::{Arc, Weak};
use windows::Win32::Foundation::{HANDLE, LUID, S_OK};
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::*;
use windows::Win32::Graphics::Dxgi::{DXGI_SHARED_RESOURCE_READ, IDXGIDevice, IDXGIKeyedMutex, IDXGIResource1};
use windows::core::{HRESULT, Interface, PCWSTR};

const MAX_SURFACES: usize = 3;
const WAIT_MS: u32 = 3;

fn unavailable() -> DeskError {
    DeskError::platform("共享采集纹理不可用")
}

fn adapter(device: &ID3D11Device) -> Result<LUID> {
    unsafe { device.cast::<IDXGIDevice>().and_then(|d| d.GetAdapter()).and_then(|a| a.GetDesc()) }
        .map(|desc| desc.AdapterLuid)
        .map_err(failed("读取共享采集显卡"))
}

fn valid(desc: &D3D11_TEXTURE2D_DESC) -> bool {
    desc.Width != 0
        && desc.Height != 0
        && desc.MipLevels == 1
        && desc.ArraySize == 1
        && desc.SampleDesc == (DXGI_SAMPLE_DESC { Count: 1, Quality: 0 })
        && matches!(desc.Format, DXGI_FORMAT_B8G8R8A8_UNORM | DXGI_FORMAT_R16G16B16A16_FLOAT)
}

fn same_image(a: &D3D11_TEXTURE2D_DESC, b: &D3D11_TEXTURE2D_DESC) -> bool {
    valid(a) && valid(b) && (a.Width, a.Height, a.Format) == (b.Width, b.Height, b.Format)
}

fn description(texture: &ID3D11Texture2D) -> D3D11_TEXTURE2D_DESC {
    let mut desc = D3D11_TEXTURE2D_DESC::default();
    unsafe {
        texture.GetDesc(&mut desc);
    }
    desc
}

fn acquired(code: HRESULT) -> bool {
    code == S_OK
}

/// AcquireSync also returns positive WAIT_TIMEOUT and WAIT_ABANDONED.
/// The projected Result<()> erases that distinction. Only S_OK owns the lock.
fn synchronized_copy(device: &ID3D11Device, shared: &ID3D11Texture2D, local: &ID3D11Texture2D, publish: bool) -> Result<()> {
    let sync = shared.cast::<IDXGIKeyedMutex>().map_err(failed("打开共享纹理同步对象"))?;
    let context = unsafe { device.GetImmediateContext() }.map_err(failed("读取本地采集上下文"))?;
    unsafe {
        let status = (sync.vtable().AcquireSync)(sync.as_raw(), 0, if publish { 0 } else { WAIT_MS });
        if !acquired(status) {
            return Err(unavailable());
        }
        if publish {
            context.CopyResource(shared, local);
        } else {
            context.CopyResource(local, shared);
        }
        context.Flush();
        sync.ReleaseSync(0).map_err(failed("释放共享纹理同步对象"))?;
        device.GetDeviceRemovedReason().map_err(failed("复制共享桌面画面"))?;
    }
    Ok(())
}

pub(super) struct Snapshot {
    texture: ID3D11Texture2D,
    handle: OwnedHandle,
    device: ID3D11Device,
    adapter: LUID,
    layout: D3D11_TEXTURE2D_DESC,
}

impl Snapshot {
    fn create(device: &ID3D11Device, mut desc: D3D11_TEXTURE2D_DESC) -> Result<Self> {
        if !valid(&desc) {
            return Err(unavailable());
        }
        desc.BindFlags = (D3D11_BIND_RENDER_TARGET.0 | D3D11_BIND_SHADER_RESOURCE.0) as u32;
        desc.MiscFlags = (D3D11_RESOURCE_MISC_SHARED_NTHANDLE.0 | D3D11_RESOURCE_MISC_SHARED_KEYEDMUTEX.0) as u32;
        desc.CPUAccessFlags = 0;
        desc.Usage = D3D11_USAGE_DEFAULT;
        let mut texture = None;
        unsafe { device.CreateTexture2D(&desc, None, Some(&mut texture)) }.map_err(failed("创建共享采集纹理"))?;
        let texture = texture.ok_or_else(unavailable)?;
        let resource = texture.cast::<IDXGIResource1>().map_err(failed("读取共享纹理资源"))?;
        let handle = unsafe { resource.CreateSharedHandle(None, DXGI_SHARED_RESOURCE_READ.0, PCWSTR::null()) }.map_err(failed("为会话创建只读共享纹理"))?;
        if handle.is_invalid() {
            return Err(unavailable());
        }
        let handle = unsafe { OwnedHandle::from_raw_handle(handle.0) };
        Ok(Self { texture, handle, device: device.clone(), adapter: adapter(device)?, layout: desc })
    }
}

fn reserve<T>(slots: &mut Vec<Arc<T>>, create: impl FnOnce() -> Result<T>) -> Result<Arc<T>> {
    // Only the pool can publish a new strong reference. Viewers holding a
    // frame, including a delayed preview, pin it until their copy completes.
    if let Some(available) = slots.iter().find(|entry| Arc::strong_count(entry) == 1) {
        return Ok(available.clone());
    }
    if slots.len() >= MAX_SURFACES {
        return Err(unavailable());
    }
    let entry = Arc::new(create()?);
    slots.push(entry.clone());
    Ok(entry)
}

#[derive(Default)]
pub(super) struct TextureExchange {
    slots: Vec<Arc<Snapshot>>,
    imports: Vec<(Weak<Snapshot>, ID3D11Texture2D)>,
}

impl TextureExchange {
    pub(super) fn clear(&mut self) {
        self.slots.clear();
        self.imports.clear();
    }

    pub(super) fn publish(&mut self, source: &ID3D11Texture2D) -> Result<Arc<Snapshot>> {
        let device = unsafe { source.GetDevice() }.map_err(failed("读取采集纹理设备"))?;
        let desc = description(source);
        self.slots.retain(|slot| slot.device == device && same_image(&slot.layout, &desc));
        let slot = reserve(&mut self.slots, || Snapshot::create(&device, desc))?;
        synchronized_copy(&device, &slot.texture, source, true)?;
        Ok(slot)
    }

    pub(super) fn receive(&mut self, source: &Arc<Snapshot>, target: &ID3D11Texture2D) -> Result<()> {
        if !same_image(&source.layout, &description(target)) {
            return Err(unavailable());
        }
        let device = unsafe { target.GetDevice() }.map_err(failed("读取观看端纹理设备"))?;
        let identity = Arc::downgrade(source);
        self.imports.retain(|(slot, texture)| slot.strong_count() != 0 && unsafe { texture.GetDevice() }.is_ok_and(|owner| owner == device));
        let imported = if let Some((_, texture)) = self.imports.iter().find(|(id, _)| id.ptr_eq(&identity)) {
            texture.clone()
        } else {
            if adapter(&device)? != source.adapter {
                return Err(unavailable());
            }
            let access = device.cast::<ID3D11Device1>().map_err(failed("读取共享纹理接口"))?;
            let handle = HANDLE(source.handle.as_raw_handle());
            let texture: ID3D11Texture2D = unsafe { access.OpenSharedResource1(handle) }.map_err(failed("打开会话共享画面"))?;
            if !same_image(&source.layout, &description(&texture)) {
                return Err(unavailable());
            }
            if self.imports.len() == MAX_SURFACES {
                self.imports.remove(0);
            }
            self.imports.push((identity, texture.clone()));
            texture
        };
        synchronized_copy(&device, &imported, target, false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::Win32::Foundation::{E_FAIL, WAIT_ABANDONED, WAIT_TIMEOUT};
    #[test]
    fn timeout_abandonment_and_failed_lock_never_allow_a_copy() {
        assert!(acquired(S_OK));
        for code in [HRESULT(WAIT_ABANDONED.0 as i32), HRESULT(WAIT_TIMEOUT.0 as i32), E_FAIL] {
            assert!(!acquired(code));
        }
    }

    #[test]
    fn mixed_colors_changed_dimensions_and_array_textures_are_rejected() {
        let desc = D3D11_TEXTURE2D_DESC {
            Width: 1920,
            Height: 1080,
            Format: DXGI_FORMAT_B8G8R8A8_UNORM,
            ArraySize: 1,
            MipLevels: 1,
            SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            ..Default::default()
        };
        assert!(same_image(&desc, &desc));
        for other in [
            D3D11_TEXTURE2D_DESC { Width: 1280, ..desc },
            D3D11_TEXTURE2D_DESC { Format: DXGI_FORMAT_R16G16B16A16_FLOAT, ..desc },
            D3D11_TEXTURE2D_DESC { ArraySize: 2, ..desc },
            D3D11_TEXTURE2D_DESC { Format: DXGI_FORMAT_P010, ..desc },
        ] {
            assert!(!same_image(&desc, &other));
        }
    }

    #[test]
    #[ignore = "requires two D3D11 devices on the same adapter supporting NT shared handles"]
    fn hardware_snapshots_are_read_only_and_independent_across_devices() {
        fn make(device: &ID3D11Device, byte: u8) -> ID3D11Texture2D {
            let source = [byte; 16 * 16 * 4];
            let desc = D3D11_TEXTURE2D_DESC {
                Width: 16,
                Height: 16,
                Format: DXGI_FORMAT_B8G8R8A8_UNORM,
                MipLevels: 1,
                ArraySize: 1,
                SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                Usage: D3D11_USAGE_DEFAULT,
                ..Default::default()
            };
            let data = D3D11_SUBRESOURCE_DATA { pSysMem: source.as_ptr().cast(), SysMemPitch: 64, ..Default::default() };
            let mut texture = None;
            unsafe { device.CreateTexture2D(&desc, Some(&data), Some(&mut texture)) }.unwrap();
            texture.unwrap()
        }
        fn verify(device: &ID3D11Device, local: &ID3D11Texture2D, expected: u8) {
            let mut desc = description(local);
            desc.Usage = D3D11_USAGE_STAGING;
            desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
            let mut staging = None;
            unsafe {
                device.CreateTexture2D(&desc, None, Some(&mut staging)).unwrap();
                let staging = staging.unwrap();
                let context = device.GetImmediateContext().unwrap();
                context.CopyResource(&staging, local);
                let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
                context.Map(&staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped)).unwrap();
                let valid = mapped.RowPitch >= 64
                    && !mapped.pData.is_null()
                    && (0..16).all(|row| std::slice::from_raw_parts(mapped.pData.cast::<u8>().add(row * mapped.RowPitch as usize), 64) == [expected; 64]);
                context.Unmap(&staging, 0);
                assert!(valid);
            }
        }
        let producer = crate::win::capture::create_device(None).unwrap();
        let adapter = unsafe { producer.cast::<IDXGIDevice>().unwrap().GetAdapter() }.unwrap();
        let consumer = crate::win::capture::create_device(Some(&adapter)).unwrap();
        let a = make(&consumer, 0);
        let b = make(&consumer, 0);
        let mut exports = TextureExchange::default();
        let mut imports = TextureExchange::default();
        let prior = exports.publish(&make(&producer, 36)).unwrap();
        let current = exports.publish(&make(&producer, 152)).unwrap();
        imports.receive(&current, &b).unwrap();
        imports.receive(&prior, &a).unwrap();
        drop(current);
        let later = exports.publish(&make(&producer, 211)).unwrap();
        verify(&consumer, &a, 36);
        verify(&consumer, &b, 152);
        imports.receive(&later, &b).unwrap();
        verify(&consumer, &b, 211);
        verify(&consumer, &a, 36);
    }

    #[test]
    fn slow_consumer_never_observes_a_reused_frame_or_unbounded_surface_growth() {
        let mut slots = Vec::new();
        let first = reserve(&mut slots, || Ok(1)).unwrap();
        let held = first.clone();
        drop(first);
        let second = reserve(&mut slots, || Ok(2)).unwrap();
        let third = reserve(&mut slots, || Ok(3)).unwrap();
        assert!(reserve(&mut slots, || Ok(4)).is_err());
        drop(second);
        let recycled = reserve(&mut slots, || panic!("slot should have been reused")).unwrap();
        assert_eq!((*held, *recycled, *third, slots.len()), (1, 2, 3, MAX_SURFACES));
    }
}
