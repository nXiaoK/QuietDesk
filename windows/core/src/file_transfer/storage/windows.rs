use super::{Info, StorageBackend};
use std::fs::{self, File, OpenOptions};
use std::io;
use std::mem::{size_of, size_of_val};
use std::os::windows::ffi::OsStrExt;
use std::os::windows::fs::OpenOptionsExt;
use std::os::windows::io::AsRawHandle;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use windows_sys::Win32::Foundation::{GENERIC_READ, GENERIC_WRITE};
use windows_sys::Win32::Storage::FileSystem::{
    BY_HANDLE_FILE_INFORMATION, DELETE, FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT, FILE_DISPOSITION_INFO, FILE_FLAG_BACKUP_SEMANTICS,
    FILE_FLAG_OPEN_REPARSE_POINT, FILE_READ_ATTRIBUTES, FILE_RENAME_INFO, FILE_SHARE_READ, FILE_SHARE_WRITE, FILE_TRAVERSE, FileDispositionInfo,
    FileRenameInfo, GetFileInformationByHandle, SetFileInformationByHandle,
};

#[derive(Clone)]
pub(in crate::file_transfer) struct Directory(Arc<DirectoryInner>);

struct DirectoryInner {
    path: PathBuf,
    backend: Arc<dyn StorageBackend>,
    _handle: File,
    _parent: Option<Directory>,
}

impl Directory {
    pub fn open(path: &Path, backend: Arc<dyn StorageBackend>) -> io::Result<Self> {
        let parent = path.parent().filter(|parent| parent.has_root()).map(|parent| Self::open(parent, backend.clone())).transpose()?;
        Self::hold(path.to_owned(), backend, parent)
    }

    fn hold(path: PathBuf, backend: Arc<dyn StorageBackend>, parent: Option<Self>) -> io::Result<Self> {
        let handle = OpenOptions::new()
            .access_mode(FILE_TRAVERSE | FILE_READ_ATTRIBUTES)
            .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE)
            .custom_flags(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT)
            .open(&path)?;
        let metadata = handle.metadata()?;
        if !metadata.is_dir() || backend.is_link(&metadata) {
            return Err(io::ErrorKind::InvalidData.into());
        }
        Ok(Self(Arc::new(DirectoryInner { path, backend, _handle: handle, _parent: parent })))
    }

    pub fn child(&self, name: &str, create: bool) -> io::Result<Self> {
        if create
            && let Err(error) = self.mkdir(name)
            && error.kind() != io::ErrorKind::AlreadyExists
        {
            return Err(error);
        }
        Self::hold(self.0.path.join(name), self.0.backend.clone(), Some(self.clone()))
    }

    pub fn mkdir(&self, name: &str) -> io::Result<()> {
        fs::create_dir(self.0.path.join(name))
    }

    pub fn info(&self, name: &str) -> io::Result<Info> {
        let meta = fs::symlink_metadata(self.0.path.join(name))?;
        if self.0.backend.is_link(&meta) {
            return Err(io::ErrorKind::InvalidData.into());
        }
        Info::from_metadata(&meta)
    }

    pub fn names(&self, maximum: usize) -> io::Result<Vec<String>> {
        let mut names = Vec::new();
        for item in fs::read_dir(&self.0.path)? {
            if let Ok(name) = item?.file_name().into_string()
                && super::name(&name).is_ok()
            {
                names.push(name);
                if names.len() == maximum {
                    break;
                }
            }
        }
        Ok(names)
    }

    pub fn read(&self, name: &str) -> io::Result<File> {
        let file = self.0.backend.open_source(&self.0.path.join(name))?;
        if self.0.backend.is_link(&file.metadata()?) {
            return Err(io::ErrorKind::InvalidData.into());
        }
        Ok(file)
    }

    pub fn partial(&self, name: &str, create: bool) -> io::Result<File> {
        let path = self.0.path.join(name);
        let file = OpenOptions::new()
            .access_mode(GENERIC_READ | GENERIC_WRITE | DELETE | FILE_READ_ATTRIBUTES)
            .write(true)
            .create_new(create)
            .share_mode(0)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
            .open(&path)?;
        let mut info = BY_HANDLE_FILE_INFORMATION::default();
        win32(unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) })?;
        if info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) != 0 || info.nNumberOfLinks != 1 {
            return Err(io::ErrorKind::InvalidData.into());
        }
        Ok(file)
    }

    pub fn available(&self) -> io::Result<u64> {
        self.0.backend.available_bytes(&self.0.path)
    }

    pub fn remove_partial(&self, _part_name: &str, file: &File) -> io::Result<()> {
        let info = FILE_DISPOSITION_INFO { DeleteFile: true };
        win32(unsafe { SetFileInformationByHandle(file.as_raw_handle(), FileDispositionInfo, std::ptr::from_ref(&info).cast(), size_of_val(&info) as u32) })
    }

    pub fn publish(&self, _part_name: &str, file: &File, destination: &Self, name: &str, overwrite: bool) -> io::Result<()> {
        let path = destination.0.path.join(name);
        let name: Vec<u16> = path.as_os_str().encode_wide().collect();
        let name_bytes = size_of_val(name.as_slice());
        let size = size_of::<FILE_RENAME_INFO>() + name_bytes;
        let mut buffer = vec![0usize; size.div_ceil(size_of::<usize>())];
        let info = buffer.as_mut_ptr().cast::<FILE_RENAME_INFO>();
        unsafe {
            (*info).Anonymous.ReplaceIfExists = overwrite;
            (*info).RootDirectory = std::ptr::null_mut();
            (*info).FileNameLength = name_bytes as u32;
            std::ptr::copy_nonoverlapping(name.as_ptr(), (&raw mut (*info).FileName).cast::<u16>(), name.len());
            win32(SetFileInformationByHandle(file.as_raw_handle(), FileRenameInfo, info.cast(), size as u32))
        }
    }
}

fn win32(status: i32) -> io::Result<()> {
    if status == 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
}
