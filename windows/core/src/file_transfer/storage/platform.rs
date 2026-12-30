use super::{FileKind, Info, StorageBackend};
use std::ffi::{CStr, CString};
use std::fs::File;
use std::io;
use std::mem::MaybeUninit;
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, UNIX_EPOCH};

const DIRECTORY: libc::c_int = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
const FILE: libc::c_int = libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC;

#[derive(Clone)]
pub(in crate::file_transfer) struct Directory(Arc<File>);

impl Directory {
    pub fn open(path: &Path, _: Arc<dyn StorageBackend>) -> io::Result<Self> {
        let path = CString::new(path.as_os_str().as_bytes())?;
        open(unsafe { libc::open(path.as_ptr(), DIRECTORY) }).map(|dir| Self(Arc::new(dir)))
    }

    pub fn child(&self, name: &str, create: bool) -> io::Result<Self> {
        if create
            && let Err(error) = self.mkdir(name)
            && error.kind() != io::ErrorKind::AlreadyExists
        {
            return Err(error);
        }
        self.open_at(name, DIRECTORY).map(|dir| Self(Arc::new(dir)))
    }

    pub fn mkdir(&self, name: &str) -> io::Result<()> {
        let name = cstring(name);
        status(unsafe { libc::mkdirat(self.0.as_raw_fd(), name.as_ptr(), 0o700) })
    }

    pub fn info(&self, name: &str) -> io::Result<Info> {
        let name = cstring(name);
        let mut info = MaybeUninit::<libc::stat>::uninit();
        status(unsafe { libc::fstatat(self.0.as_raw_fd(), name.as_ptr(), info.as_mut_ptr(), libc::AT_SYMLINK_NOFOLLOW) })?;
        let info = unsafe { info.assume_init() };
        let (kind, size) = match info.st_mode & libc::S_IFMT {
            libc::S_IFREG => (FileKind::File, info.st_size as u64),
            libc::S_IFDIR => (FileKind::Directory, 0),
            _ => return Err(io::ErrorKind::InvalidData.into()),
        };
        let seconds = Duration::from_secs(info.st_mtime.unsigned_abs());
        let time = if info.st_mtime < 0 { UNIX_EPOCH.checked_sub(seconds) } else { UNIX_EPOCH.checked_add(seconds) };
        let modified_at = time.and_then(|time| time.checked_add(Duration::from_nanos(info.st_mtime_nsec as u64))).map(super::seconds);
        Ok(Info { kind, size, modified_at })
    }

    pub fn names(&self, maximum: usize) -> io::Result<Vec<String>> {
        use std::os::fd::IntoRawFd;
        let fd = self.open_at(".", DIRECTORY)?.into_raw_fd();
        let dir = unsafe { libc::fdopendir(fd) };
        if dir.is_null() {
            let error = io::Error::last_os_error();
            unsafe { libc::close(fd) };
            return Err(error);
        }
        struct ReadDir(*mut libc::DIR);
        impl Drop for ReadDir {
            fn drop(&mut self) {
                unsafe { libc::closedir(self.0) };
            }
        }
        let dir = ReadDir(dir);
        let mut names = Vec::new();
        while names.len() < maximum {
            let item = unsafe { libc::readdir(dir.0) };
            if item.is_null() {
                break;
            }
            let name = unsafe { CStr::from_ptr((*item).d_name.as_ptr()) };
            if let Ok(name) = name.to_str()
                && super::name(name).is_ok()
            {
                names.push(name.into());
            }
        }
        Ok(names)
    }

    pub fn read(&self, name: &str) -> io::Result<File> {
        self.open_at(name, libc::O_RDONLY | FILE)
    }

    pub fn partial(&self, name: &str, create: bool) -> io::Result<File> {
        let flags = libc::O_RDWR | FILE | if create { libc::O_CREAT | libc::O_EXCL } else { 0 };
        let file = self.open_at(name, flags)?;
        partial_stat(&file)?;
        status(unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) })?;
        Ok(file)
    }

    pub fn available(&self) -> io::Result<u64> {
        let mut fs = MaybeUninit::<libc::statvfs>::uninit();
        status(unsafe { libc::fstatvfs(self.0.as_raw_fd(), fs.as_mut_ptr()) })?;
        let fs = unsafe { fs.assume_init() };
        Ok((u128::from(fs.f_bavail) * u128::from(fs.f_frsize)).min(u128::from(u64::MAX)) as u64)
    }

    pub fn remove_partial(&self, part_name: &str, file: &File) -> io::Result<()> {
        let partial = cstring(part_name);
        self.verify_partial(&partial, file)?;
        status(unsafe { libc::unlinkat(self.0.as_raw_fd(), partial.as_ptr(), 0) })
    }

    pub fn publish(&self, part_name: &str, file: &File, destination: &Self, name: &str, overwrite: bool) -> io::Result<()> {
        let partial = cstring(part_name);
        self.verify_partial(&partial, file)?;
        let name = cstring(name);
        let from = self.0.as_raw_fd();
        let into = destination.0.as_raw_fd();
        if overwrite {
            return status(unsafe { libc::renameat(from, partial.as_ptr(), into, name.as_ptr()) });
        }
        #[cfg(target_os = "android")]
        {
            rename_noreplace(from, &partial, into, &name)
        }
        #[cfg(not(target_os = "android"))]
        {
            status(unsafe { libc::linkat(from, partial.as_ptr(), into, name.as_ptr(), 0) })?;
            status(unsafe { libc::unlinkat(from, partial.as_ptr(), 0) })
        }
    }

    fn verify_partial(&self, name: &CStr, file: &File) -> io::Result<()> {
        let held = partial_stat(file)?;
        let mut named = MaybeUninit::<libc::stat>::uninit();
        status(unsafe { libc::fstatat(self.0.as_raw_fd(), name.as_ptr(), named.as_mut_ptr(), libc::AT_SYMLINK_NOFOLLOW) })?;
        let named = unsafe { named.assume_init() };
        if named.st_dev != held.st_dev || named.st_ino != held.st_ino || named.st_nlink != 1 {
            return Err(io::ErrorKind::InvalidData.into());
        }
        Ok(())
    }

    fn open_at(&self, name: &str, flags: libc::c_int) -> io::Result<File> {
        let name = cstring(name);
        open(unsafe { libc::openat(self.0.as_raw_fd(), name.as_ptr(), flags, 0o600 as libc::c_int) })
    }
}

#[cfg(target_os = "android")]
pub(in crate::file_transfer) fn rename_noreplace(from_fd: libc::c_int, from: &CStr, to_fd: libc::c_int, to: &CStr) -> io::Result<()> {
    let result = unsafe { libc::syscall(libc::SYS_renameat2, from_fd, from.as_ptr(), to_fd, to.as_ptr(), libc::RENAME_NOREPLACE) };
    if result == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
}

fn partial_stat(file: &File) -> io::Result<libc::stat> {
    let mut info = MaybeUninit::<libc::stat>::uninit();
    status(unsafe { libc::fstat(file.as_raw_fd(), info.as_mut_ptr()) })?;
    let info = unsafe { info.assume_init() };
    if info.st_mode & libc::S_IFMT != libc::S_IFREG || info.st_nlink != 1 || info.st_uid != unsafe { libc::geteuid() } {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(info)
}

fn cstring(name: &str) -> CString {
    CString::new(name).expect("validated filename")
}

fn open(fd: libc::c_int) -> io::Result<File> {
    if fd < 0 { Err(io::Error::last_os_error()) } else { Ok(unsafe { File::from_raw_fd(fd) }) }
}

fn status(value: libc::c_int) -> io::Result<()> {
    if value == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
}
