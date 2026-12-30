use openssl::sha::Sha256;
use quietdesk_core::error::{DeskError, Result};
use std::ffi::OsString;
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom};
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::fs::OpenOptionsExt;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::path::{Component, Path, PathBuf, Prefix};
use std::sync::atomic::{AtomicBool, Ordering};
use windows::Win32::Foundation::{ERROR_INVALID_FUNCTION, ERROR_INVALID_PARAMETER, ERROR_NOT_SUPPORTED, HANDLE, HWND, WAIT_TIMEOUT};
use windows::Win32::Storage::FileSystem::{
    BY_HANDLE_FILE_INFORMATION, FILE_ID_INFO, FILE_NAME_NORMALIZED, FILE_SHARE_READ, FileIdInfo, GetDriveTypeW, GetFileInformationByHandle,
    GetFileInformationByHandleEx, GetFinalPathNameByHandleW, GetVolumeInformationByHandleW,
};
use windows::Win32::System::Threading::{
    CREATE_SUSPENDED, CreateProcessW, PROCESS_INFORMATION, PROCESS_NAME_WIN32, QueryFullProcessImageNameW, ResumeThread, STARTUPINFOW, TerminateProcess,
    WaitForSingleObject,
};
use windows::Win32::UI::Controls::Dialogs::*;
use windows::core::{PCWSTR, PWSTR, w};

const DRIVE_FIXED: u32 = 3;

pub(super) struct LocalApplication {
    path: PathBuf,
    identity: FileIdentity,
    // Whole-file SHA-256 binds the registration to these bytes. Authenticode publisher trust requires signature verification.
    fingerprint: [u8; 32],
}

#[derive(Debug, PartialEq)]
enum FileIdentity {
    Extended(FILE_ID_INFO),
    Ntfs(u32, u64),
}

pub(super) struct LaunchedApplication {
    process: OwnedHandle,
    pid: u32,
}

impl LaunchedApplication {
    pub(super) fn owns(&self, pid: u32) -> bool {
        pid == self.pid && self.running()
    }

    pub(super) fn running(&self) -> bool {
        unsafe { WaitForSingleObject(HANDLE(self.process.as_raw_handle()), 0) == WAIT_TIMEOUT }
    }
}

pub(super) fn pick(owner: HWND) -> Result<Option<PathBuf>> {
    let mut path = vec![0; 32768];
    let mut dialog = OPENFILENAMEW {
        lStructSize: size_of::<OPENFILENAMEW>() as u32,
        hwndOwner: owner,
        lpstrFilter: w!("Windows 应用 (*.exe)\0*.exe\0"),
        lpstrFile: PWSTR(path.as_mut_ptr()),
        nMaxFile: path.len() as u32,
        lpstrTitle: w!("登记本机应用"),
        Flags: OFN_EXPLORER | OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR | OFN_NODEREFERENCELINKS,
        ..Default::default()
    };
    if unsafe { GetOpenFileNameW(&mut dialog).as_bool() } {
        let end = path.iter().position(|unit| *unit == 0).unwrap_or(path.len());
        return Ok(Some(PathBuf::from(OsString::from_wide(&path[..end]))));
    }
    if unsafe { CommDlgExtendedError().0 } == 0 { Ok(None) } else { Err(DeskError::platform("无法打开本机应用选择器。")) }
}

fn local_executable(path: &Path) -> bool {
    let Some(Component::Prefix(prefix)) = path.components().next() else { return false };
    let (Prefix::Disk(drive) | Prefix::VerbatimDisk(drive)) = prefix.kind() else { return false };
    let root = [u16::from(drive), b':' as u16, b'\\' as u16, 0];
    path.is_absolute()
        && unsafe { GetDriveTypeW(PCWSTR(root.as_ptr())) } == DRIVE_FIXED
        && path.extension().is_some_and(|ext| ext.eq_ignore_ascii_case("exe"))
        && !path
            .components()
            .any(|part| matches!(part, Component::Normal(name) if name.encode_wide().any(|unit| unit == u16::from(b'"') || unit == u16::from(b':'))))
}

fn open_image(path: &Path) -> io::Result<(File, PathBuf)> {
    let invalid = || io::Error::new(io::ErrorKind::InvalidInput, "expected an executable on a local fixed drive");
    if !local_executable(path) {
        return Err(invalid());
    }
    // Bind the normalized path to the same open image whose bytes and identity will be checked.
    let file = OpenOptions::new().read(true).share_mode(FILE_SHARE_READ.0).open(path)?;
    let mut path = vec![0; 32768];
    // GetFinalPathNameByHandleW uses DOS volume names by default.
    let len = unsafe { GetFinalPathNameByHandleW(HANDLE(file.as_raw_handle()), &mut path, FILE_NAME_NORMALIZED) } as usize;
    if len == 0 {
        return Err(io::Error::last_os_error());
    }
    if len >= path.len() {
        return Err(invalid());
    }
    let path = PathBuf::from(OsString::from_wide(&path[..len]));
    if !local_executable(&path) {
        return Err(invalid());
    }
    Ok((file, path))
}

fn file_identity(file: &File) -> io::Result<FileIdentity> {
    let handle = HANDLE(file.as_raw_handle());
    let mut extended = FILE_ID_INFO::default();
    match unsafe { GetFileInformationByHandleEx(handle, FileIdInfo, (&mut extended as *mut FILE_ID_INFO).cast(), size_of::<FILE_ID_INFO>() as u32) } {
        Ok(()) if extended.FileId.Identifier != [0; 16] => return Ok(FileIdentity::Extended(extended)),
        Ok(()) => {}
        Err(error) if [ERROR_INVALID_FUNCTION, ERROR_INVALID_PARAMETER, ERROR_NOT_SUPPORTED].iter().any(|code| code.to_hresult() == error.code()) => {}
        Err(error) => return Err(error.into()),
    }
    // The legacy identifier is sufficient on NTFS. ReFS and unknown file systems require FileIdInfo.
    let unsupported = || io::Error::new(io::ErrorKind::Unsupported, "unable to verify a stable file identifier");
    let mut fs = [0; 16];
    unsafe { GetVolumeInformationByHandleW(handle, None, None, None, None, Some(&mut fs)) }?;
    if fs[..5] != [b'N' as u16, b'T' as u16, b'F' as u16, b'S' as u16, 0] {
        return Err(unsupported());
    }
    let mut info = BY_HANDLE_FILE_INFORMATION::default();
    unsafe { GetFileInformationByHandle(handle, &mut info) }?;
    let index = (u64::from(info.nFileIndexHigh) << 32) | u64::from(info.nFileIndexLow);
    if index == 0 {
        return Err(unsupported());
    }
    Ok(FileIdentity::Ntfs(info.dwVolumeSerialNumber, index))
}

fn file_fingerprint(file: &mut File, cancelled: impl Fn() -> bool) -> io::Result<Option<[u8; 32]>> {
    file.seek(SeekFrom::Start(0))?;
    let mut hash = Sha256::new();
    let mut buffer = [0; 64 * 1024];
    while !cancelled() {
        let count = file.read(&mut buffer)?;
        if count == 0 {
            return Ok(Some(hash.finish()));
        }
        hash.update(&buffer[..count]);
    }
    Ok(None)
}

fn gui_image(file: &mut File) -> io::Result<bool> {
    let mut dos = [0; 64];
    file.read_exact(&mut dos)?;
    if &dos[..2] != b"MZ" {
        return Ok(false);
    }
    file.seek(SeekFrom::Start(u64::from(u32::from_le_bytes(dos[60..64].try_into().unwrap()))))?;
    let mut pe = [0; 24 + 70];
    file.read_exact(&mut pe)?;
    let characteristics = u16::from_le_bytes([pe[22], pe[23]]);
    Ok(&pe[..4] == b"PE\x00\x00"
        && u16::from_le_bytes([pe[20], pe[21]]) >= 70
        && characteristics & 0x2002 == 0x0002
        && matches!(u16::from_le_bytes([pe[24], pe[25]]), 0x10b | 0x20b)
        && u16::from_le_bytes([pe[92], pe[93]]) == 2) // IMAGE_SUBSYSTEM_WINDOWS_GUI
}

fn wide_path(path: &Path) -> Vec<u16> {
    path.as_os_str().encode_wide().chain([0]).collect()
}

impl LocalApplication {
    pub(super) fn register(path: &Path, cancelled: &AtomicBool) -> Result<Self> {
        let invalid = || DeskError::invalid("请选择本机固定磁盘上的 Windows 图形应用（.exe）。");
        let (mut image, path) = open_image(path).map_err(|_| invalid())?;
        if !gui_image(&mut image).unwrap_or(false) {
            return Err(invalid());
        }
        let identity = file_identity(&image).map_err(|_| invalid())?;
        let fingerprint = file_fingerprint(&mut image, || cancelled.load(Ordering::Acquire))
            .map_err(|_| invalid())?
            .ok_or_else(|| DeskError::invalid("本机应用登记已取消。"))?;
        Ok(Self { path, identity, fingerprint })
    }

    pub(super) fn path(&self) -> &Path {
        &self.path
    }

    fn verified_image(&self, cancelled: impl Fn() -> bool) -> io::Result<Option<File>> {
        if cancelled() {
            return Ok(None);
        }
        let changed = || io::Error::new(io::ErrorKind::InvalidData, "the registered application image has changed");
        let (mut image, resolved) = open_image(&self.path)?;
        if resolved != self.path || file_identity(&image)? != self.identity {
            return Err(changed());
        }
        let Some(fingerprint) = file_fingerprint(&mut image, cancelled)? else { return Ok(None) };
        if fingerprint != self.fingerprint {
            return Err(changed());
        }
        Ok(Some(image))
    }

    pub(super) fn launch(&self, cancelled: &AtomicBool) -> Result<Option<LaunchedApplication>> {
        let is_cancelled = || cancelled.load(Ordering::Acquire);
        let unavailable = || DeskError::platform("无法打开已登记的应用。请结束协助，核对后重新登记。");
        let Some(image) = self.verified_image(is_cancelled).map_err(|_| unavailable())? else { return Ok(None) };
        let path = wide_path(&self.path);
        let quote = u16::from(b'"');
        let mut argv0: Vec<u16> = [quote].into_iter().chain(path[..path.len() - 1].iter().copied()).chain([quote, 0]).collect();
        let directory = wide_path(self.path.parent().unwrap());
        let startup = STARTUPINFOW { cb: size_of::<STARTUPINFOW>() as u32, ..Default::default() };
        let mut created = PROCESS_INFORMATION::default();
        if is_cancelled() {
            return Ok(None);
        }
        unsafe {
            CreateProcessW(
                PCWSTR(path.as_ptr()),
                Some(PWSTR(argv0.as_mut_ptr())),
                None,
                None,
                false,
                CREATE_SUSPENDED,
                None,
                PCWSTR(directory.as_ptr()),
                &startup,
                &mut created,
            )
        }
        .map_err(|_| unavailable())?;
        let (process, thread) = unsafe { (OwnedHandle::from_raw_handle(created.hProcess.0), OwnedHandle::from_raw_handle(created.hThread.0)) };
        let mut path = vec![0u16; 32768];
        let mut len = path.len() as u32;
        // Verify the native process image before any application code can run.
        let verified = !is_cancelled()
            && unsafe { QueryFullProcessImageNameW(created.hProcess, PROCESS_NAME_WIN32, PWSTR(path.as_mut_ptr()), &mut len) }.is_ok()
            && open_image(Path::new(&OsString::from_wide(&path[..len as usize])))
                .is_ok_and(|(file, path)| path == self.path && file_identity(&file).is_ok_and(|identity| identity == self.identity));
        if is_cancelled() {
            let _ = unsafe { TerminateProcess(created.hProcess, 1) };
            return Ok(None);
        }
        if !verified || unsafe { ResumeThread(HANDLE(thread.as_raw_handle())) } != 1 {
            let _ = unsafe { TerminateProcess(created.hProcess, 1) };
            return Err(unavailable());
        }
        drop(image); // Keep the original image locked until the verified process is running.
        Ok(Some(LaunchedApplication { process, pid: created.dwProcessId }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use std::fs;

    struct Fixture(PathBuf);

    impl Fixture {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!("quietdesk-registered-image-{}", uuid::Uuid::new_v4()));
            fs::create_dir(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn synthetic_image() -> Vec<u8> {
        let mut image = vec![0; 128 * 1024];
        image[..2].copy_from_slice(b"MZ");
        image[60] = 64; // PE header offset
        image[64..68].copy_from_slice(b"PE\0\0");
        image[84] = 70; // optional header size
        image[86] = 2; // executable image
        image[88..90].copy_from_slice(&0x20bu16.to_le_bytes());
        image[156] = 2; // Windows GUI subsystem
        image
    }

    #[test]
    fn registration_allows_in_place_update_but_requires_reregistration_to_use_it() {
        let fixture = Fixture::new();
        let path = fixture.0.join("demo.exe");
        let mut bytes = synthetic_image();
        fs::write(&path, &bytes).unwrap();
        let app = LocalApplication::register(&path, &AtomicBool::default()).unwrap();
        let verified = app.verified_image(|| false).unwrap().unwrap();
        assert!(OpenOptions::new().write(true).open(&path).is_err());
        drop(verified);

        *bytes.last_mut().unwrap() = 1;
        fs::write(&path, &bytes).unwrap();
        assert_eq!(file_identity(&File::open(&path).unwrap()).unwrap(), app.identity);
        assert_eq!(app.verified_image(|| false).unwrap_err().kind(), io::ErrorKind::InvalidData);
        let updated = LocalApplication::register(&path, &AtomicBool::default()).unwrap();
        assert!(updated.verified_image(|| false).unwrap().is_some());
    }

    #[test]
    fn registration_rejects_byte_identical_replacement_at_same_path() {
        let fixture = Fixture::new();
        let path = fixture.0.join("demo.exe");
        let replacement = fixture.0.join("replacement.exe");
        let old = fixture.0.join("old.exe");
        let bytes = synthetic_image();
        fs::write(&path, &bytes).unwrap();
        fs::write(&replacement, &bytes).unwrap();
        let app = LocalApplication::register(&path, &AtomicBool::default()).unwrap();
        fs::rename(&path, &old).unwrap();
        fs::rename(&replacement, &path).unwrap();
        assert_eq!(app.verified_image(|| false).unwrap_err().kind(), io::ErrorKind::InvalidData);
    }

    #[test]
    fn cancellation_during_fingerprint_releases_image_and_preserves_registration() {
        let fixture = Fixture::new();
        let path = fixture.0.join("demo.exe");
        let bytes = synthetic_image();
        fs::write(&path, &bytes).unwrap();
        let app = LocalApplication::register(&path, &AtomicBool::default()).unwrap();
        let checks = Cell::new(0);
        let cancelled = || {
            checks.set(checks.get() + 1);
            checks.get() == 3
        };
        assert!(app.verified_image(cancelled).unwrap().is_none());
        assert!(app.launch(&AtomicBool::new(true)).unwrap().is_none());
        assert!(LocalApplication::register(&path, &AtomicBool::new(true)).is_err());
        fs::write(&path, &bytes).unwrap();
        assert!(app.verified_image(|| false).unwrap().is_some());
    }
}
