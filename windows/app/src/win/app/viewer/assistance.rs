use super::*;
use windows::Win32::Graphics::Imaging::{
    CLSID_WICImagingFactory, GUID_ContainerFormatJpeg, GUID_WICPixelFormat32bppBGRA, IWICImagingFactory, WICConvertBitmapSource, WICDecodeMetadataCacheOnDemand,
};
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoUninitialize};

struct Apartment;
impl Drop for Apartment {
    fn drop(&mut self) {
        unsafe { CoUninitialize() }
    }
}

fn decode_camera(jpeg: &[u8], (w, h): (u16, u16)) -> windows::core::Result<Frame> {
    if !(1..=640).contains(&w) || !(1..=640).contains(&h) || jpeg.len() > 96 * 1024 || !jpeg.starts_with(&[0xff, 0xd8]) {
        return Err(windows::core::Error::empty());
    }
    // IWICStream references this call's image buffer; release every COM
    // object on this thread before the buffer can be dropped.
    unsafe {
        let _apartment = if CoInitializeEx(None, COINIT_MULTITHREADED).is_ok() { Some(Apartment) } else { None };
        let factory: IWICImagingFactory = CoCreateInstance(&CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER)?;
        let stream = factory.CreateStream()?;
        stream.InitializeFromMemory(jpeg)?;
        let decoder = factory.CreateDecoderFromStream(&stream, std::ptr::null(), WICDecodeMetadataCacheOnDemand)?;
        if decoder.GetContainerFormat()? != GUID_ContainerFormatJpeg || decoder.GetFrameCount()? != 1 {
            return Err(windows::core::Error::empty());
        }
        let source = decoder.GetFrame(0)?;
        let (mut width, mut height) = (0, 0);
        source.GetSize(&mut width, &mut height)?;
        if (width, height) != (u32::from(w), u32::from(h)) {
            return Err(windows::core::Error::empty());
        }
        let image = WICConvertBitmapSource(&GUID_WICPixelFormat32bppBGRA, &source)?;
        let mut bgra = vec![0u8; (width * height * 4) as usize];
        image.CopyPixels(std::ptr::null(), width * 4, &mut bgra)?;
        Ok(Frame { width: width as usize, height: height as usize, bgra: Arc::new(bgra), ..Default::default() })
    }
}

impl<S: ViewerSink> quietdesk_core::viewer::assistance::Platform for WindowsViewer<S> {
    fn camera(&mut self, jpeg: &[u8], dimensions: (u16, u16)) -> Result<()> {
        let mut next = decode_camera(jpeg, dimensions).map_err(|_| DeskError::invalid("无法解码现场摄像画面"))?;
        self.frame.lock().unwrap().present(&mut next);
        self.sink.frame_ready(None);
        Ok(())
    }
    fn assistance_state(&mut self, viewing: bool, control: bool, camera: bool) {
        if let Some(link) = &self.temporary
            && let Ok(mut status) = link.media.lock()
        {
            *status = quietdesk_desktop_native::assistance::Media { viewing, control, camera };
        }
    }
}

#[test]
fn camera_fixture_is_bgra_and_never_changes_the_announced_extent() {
    let jpeg = openssl::base64::decode_block(include_str!("../../../../../../protocol/fixtures/assist-camera.b64").trim()).unwrap();
    let frame = decode_camera(&jpeg, (16, 12)).unwrap();
    assert!(frame.bgra[0] > frame.bgra[2] && frame.bgra[3] == 255);
    assert!(decode_camera(&jpeg, (12, 16)).is_err());
    assert!(decode_camera(&jpeg, (641, 12)).is_err());
    assert!(decode_camera(&jpeg[..2], (16, 12)).is_err());
}
