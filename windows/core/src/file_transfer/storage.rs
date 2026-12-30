use super::{FileEntry, FileKind};
use crate::clipboard::{StorageBackend, validate_filename};
use crate::error::{DeskError, Result};
use std::fs::{self, File, Metadata};
use std::io;
use std::path::Path;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

#[cfg(unix)]
mod platform;
#[cfg(windows)]
#[path = "storage/windows.rs"]
mod platform;

pub(super) use platform::Directory;
#[cfg(target_os = "android")]
pub(super) use platform::rename_noreplace;

const UPLOAD_STAGING: &str = ".quietdesk-upload-staging";

pub(super) struct Root {
    directory: Directory,
    prefix: String,
    pub staging: Directory,
}

impl Root {
    pub fn scoped(directory: Directory, prefix: String) -> Self {
        Self { staging: directory.clone(), directory, prefix }
    }

    pub fn new(path: &Path, backend: Arc<dyn StorageBackend>) -> Result<Self> {
        let parent_path = path.parent().filter(|parent| !parent.as_os_str().is_empty()).ok_or_else(path_error)?;
        let export = path.file_name().and_then(|name| name.to_str()).ok_or_else(path_error)?;
        if export.eq_ignore_ascii_case(UPLOAD_STAGING) {
            return Err(path_error());
        }
        backend.local_path(path).map_err(disk_error)?;
        fs::create_dir_all(parent_path).map_err(disk_error)?;
        let parent = Directory::open(parent_path, backend).map_err(disk_error)?;
        let directory = parent.child(export, true).map_err(disk_error)?;
        let staging = parent.child(UPLOAD_STAGING, true).map_err(disk_error)?;
        Ok(Self { directory, staging, prefix: "/".into() })
    }

    pub fn directory(&self, path: &str) -> Result<Directory> {
        let mut directory = self.directory.clone();
        if path == self.prefix {
            return Ok(directory);
        }
        let path = path.strip_prefix(self.prefix.trim_end_matches('/')).and_then(|path| path.strip_prefix('/')).ok_or_else(path_error)?;
        for component in components(path)? {
            directory = directory.child(component, false).map_err(disk_error)?;
        }
        Ok(directory)
    }

    pub fn item<'a>(&self, path: &'a str) -> Result<(Directory, &'a str)> {
        let (parent, leaf) = path.rsplit_once('/').ok_or_else(path_error)?;
        name(leaf)?;
        Ok((self.directory(if parent.is_empty() { "/" } else { parent })?, leaf))
    }

    pub fn destination<'a>(&self, directory: &str, relative: &'a str, create: bool) -> Result<(Directory, &'a str, String)> {
        let parts = components(relative)?;
        let mut current = self.directory(directory)?;
        for part in &parts[..parts.len() - 1] {
            current = current.child(part, create).map_err(disk_error)?;
        }
        Ok((current, parts[parts.len() - 1], append(directory, relative)?))
    }
}

pub(super) fn append(parent: &str, leaf: &str) -> Result<String> {
    let path = format!("{}/{leaf}", parent.trim_end_matches('/'));
    if path.len() > 3072 {
        return Err(path_error());
    }
    Ok(path)
}

pub(super) fn components(path: &str) -> Result<Vec<&str>> {
    if path.len() > 3072 {
        return Err(path_error());
    }
    path.split('/')
        .map(|part| {
            name(part)?;
            Ok(part)
        })
        .collect()
}

pub(super) fn name(value: &str) -> Result<()> {
    validate_filename(value)?;
    if value.len() > 255 || value == "." || value == ".." || value.to_ascii_lowercase().ends_with(".qdpart") {
        return Err(path_error());
    }
    Ok(())
}

pub(super) fn entry(name: String, path: String, info: &Info) -> FileEntry {
    FileEntry {
        name,
        path,
        kind: info.kind,
        size: info.size,
        modified_at: info.modified_at,
        type_label: if info.kind == FileKind::File { "文件" } else { "文件夹" }.into(),
    }
}

pub(super) struct Info {
    pub kind: FileKind,
    pub size: u64,
    pub modified_at: Option<f64>,
}

impl Info {
    pub fn from_metadata(metadata: &Metadata) -> io::Result<Self> {
        let (kind, size) = if metadata.is_file() {
            (FileKind::File, metadata.len())
        } else if metadata.is_dir() {
            (FileKind::Directory, 0)
        } else {
            return Err(io::ErrorKind::InvalidData.into());
        };
        Ok(Self { kind, size, modified_at: metadata.modified().ok().map(seconds) })
    }
}

pub(super) fn read_file(directory: &Directory, name: &str) -> Result<(File, Info)> {
    let file = directory.read(name).map_err(disk_error)?;
    let info = Info::from_metadata(&file.metadata().map_err(disk_error)?).map_err(disk_error)?;
    if info.kind != FileKind::File {
        return Err(path_error());
    }
    Ok((file, info))
}

fn seconds(time: SystemTime) -> f64 {
    time.duration_since(UNIX_EPOCH).map_or_else(|e| -e.duration().as_secs_f64(), |d| d.as_secs_f64())
}

pub(super) fn disk_error(error: io::Error) -> DeskError {
    DeskError::platform(format!("文件操作失败（{}）", error.kind()))
}

fn path_error() -> DeskError {
    DeskError::invalid("文件路径无效或超出允许的访问范围")
}
