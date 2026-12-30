use super::{CHUNK, Control, DataFrame, FileEntry, FileStream, MAX_RESPONSE, VERSION, hash_prefix, protocol_error, storage, verify_digest};
use crate::clipboard::StorageBackend;
use crate::error::{DeskError, Result};
use crate::tls::SecureStream;
use crate::wire::{Message, MessageKind};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::fs::{File, OpenOptions};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use uuid::Uuid;

pub struct FileListing {
    pub path: String,
    pub parent: Option<String>,
    pub entries: Vec<FileEntry>,
    pub truncated: bool,
}

#[derive(Clone)]
pub struct LocalFolder {
    pub(super) directory: storage::Directory,
}

impl std::fmt::Debug for LocalFolder {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.debug_struct("LocalFolder").finish_non_exhaustive()
    }
}

impl LocalFolder {
    pub fn open(path: &Path, backend: Arc<dyn StorageBackend>) -> Result<Self> {
        backend.local_path(path).map_err(storage::disk_error)?;
        Ok(Self { directory: storage::Directory::open(path, backend).map_err(storage::disk_error)? })
    }

    pub fn source(&self, name: &str) -> Result<std::fs::File> {
        storage::name(name)?;
        storage::read_file(&self.directory, name).map(|(file, _)| file)
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum TransferAction {
    Continue,
    Pause,
    Cancel,
}

#[derive(Debug, PartialEq, Eq)]
pub enum TransferOutcome {
    Completed(u64),
    Paused,
    Cancelled,
}

pub struct DownloadTask {
    folder: LocalFolder,
    name: String,
    id: Uuid,
    revision: Option<(u64, Option<f64>)>,
    staged: bool,
    persistent: bool,
}

impl DownloadTask {
    pub fn new(folder: LocalFolder, name: String) -> Result<Self> {
        storage::name(&name)?;
        Ok(Self { folder, name, id: Uuid::new_v4(), revision: None, staged: false, persistent: false })
    }

    pub fn persistent(folder: LocalFolder, name: String, id: Uuid, size: u64, modified: Option<f64>) -> Result<Self> {
        let mut task = Self::new(folder, name)?;
        task.id = id;
        let part = task.staging();
        task.staged = match task.folder.directory.partial(&part, false) {
            Ok(_) => true,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => false,
            Err(error) => return Err(storage::disk_error(error)),
        };
        task.revision = Some((size, modified));
        task.persistent = true;
        Ok(task)
    }

    pub fn discard(&self) -> Result<()> {
        let part = self.staging();
        let directory = &self.folder.directory;
        match directory.partial(&part, false) {
            Ok(file) => directory.remove_partial(&part, &file).map_err(storage::disk_error),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(storage::disk_error(error)),
        }
    }

    fn staging(&self) -> String {
        format!(".{}.qdpart", self.id)
    }
}

impl Drop for DownloadTask {
    fn drop(&mut self) {
        if !self.persistent {
            let _ = self.discard();
        }
    }
}

pub struct FileTransferViewer {
    stream: Option<FileStream>,
    active_upload: Option<Uuid>,
    checksums: bool,
    distribution: bool,
}

impl FileTransferViewer {
    pub async fn connect(stream: SecureStream, client_name: &str) -> Result<Self> {
        Self::open(stream, client_name, false).await
    }

    pub async fn connect_distribution(stream: SecureStream, client_name: &str) -> Result<Self> {
        Self::open(stream, client_name, true).await
    }

    async fn open(stream: SecureStream, client_name: &str, distribution: bool) -> Result<Self> {
        let mut viewer = Self { stream: Some(FileStream::new(stream, MAX_RESPONSE + 1)), active_upload: None, checksums: false, distribution: false };
        Control::Hello {
            client_version: VERSION,
            client_name: client_name.chars().take(128).collect(),
            device_id: None,
            distribution: distribution.then_some(true),
            checksums: Some(true),
        }
        .send(viewer.stream())
        .await?;
        match viewer.receive().await? {
            Control::Welcome { server_version: VERSION, distribution: supported, checksums, .. } => {
                viewer.checksums = checksums == Some(true);
                viewer.distribution = distribution && supported == Some(true) && viewer.checksums;
                if distribution && !viewer.distribution {
                    return Err(DeskError::invalid("对端不支持带校验的独立分发批准"));
                }
                Ok(viewer)
            }
            Control::Rejected { reason } => Err(DeskError::invalid(reason)),
            _ => Err(protocol_error()),
        }
    }

    pub async fn request_distribution(&mut self, item_count: usize) -> Result<String> {
        self.request_distribution_at(item_count, None).await
    }

    pub async fn request_distribution_at(&mut self, item_count: usize, destination: Option<String>) -> Result<String> {
        if !self.distribution {
            return Err(protocol_error());
        }
        let id = Uuid::new_v4();
        Control::RequestDistribution { id, destination, item_count }.send(self.stream()).await?;
        let reply = control_reply(self.read_with_timeout(Duration::from_secs(120)).await?)?;
        match reply {
            Control::DistributionApproved { id: reply, destination } if reply == id => {
                if destination != "/" {
                    storage::components(destination.strip_prefix('/').ok_or_else(protocol_error)?)?;
                }
                Ok(destination)
            }
            _ => Err(protocol_error()),
        }
    }

    pub fn supports_resume(&self) -> bool {
        self.checksums
    }

    pub async fn list(&mut self, path: String) -> Result<FileListing> {
        let id = Uuid::new_v4();
        Control::ListDirectory { id, path, paged: Some(true) }.send(self.stream()).await?;
        let mut all = Vec::new();
        let mut size = 0_usize;
        loop {
            let (rows, final_page) = match self.receive().await? {
                Control::DirectoryPage { id: reply, offset, entries } if reply == id && offset == all.len() && !entries.is_empty() => (entries, None),
                Control::DirectoryListing { id: reply, path, parent_path, entries, truncated, is_virtual_root, .. }
                    if reply == id && is_virtual_root == path.is_empty() =>
                {
                    (entries, Some((path, parent_path, truncated)))
                }
                _ => return Err(protocol_error()),
            };
            if rows.len() > super::MAX_DIRECTORY - all.len() {
                return Err(protocol_error());
            }
            size += rows.iter().map(|row| row.path.len() + row.name.len() + row.type_label.len()).sum::<usize>();
            if size > 48 * 1024 * 1024 {
                return Err(protocol_error());
            }
            all.extend(rows);
            if let Some((path, parent, truncated)) = final_page {
                let mut seen = std::collections::HashSet::new();
                if all.iter().any(|v| !seen.insert(&v.path)) {
                    return Err(protocol_error());
                }
                return Ok(FileListing { path, parent, entries: all, truncated });
            }
        }
    }

    pub async fn create_directory(&mut self, parent_path: String, name: String) -> Result<FileEntry> {
        super::storage::name(&name)?;
        let id = Uuid::new_v4();
        Control::CreateDirectory { id, parent_path, name }.send(self.stream()).await?;
        match self.receive().await? {
            Control::DirectoryCreated { id: reply, entry } if reply == id => Ok(entry),
            _ => Err(protocol_error()),
        }
    }

    pub async fn upload(&mut self, source: &Path, destination_directory: String, progress: impl Fn(u64, u64)) -> Result<u64> {
        self.upload_cancellable(source, destination_directory, |done, total| {
            progress(done, total);
            false
        })
        .await?
        .ok_or_else(protocol_error)
    }

    /// Returns None only after the host acknowledges cancellation of this single-use transfer.
    pub async fn upload_cancellable(&mut self, source: &Path, destination_directory: String, should_cancel: impl Fn(u64, u64) -> bool) -> Result<Option<u64>> {
        let name = source.file_name().and_then(|name| name.to_str()).ok_or_else(protocol_error)?.to_owned();
        storage::name(&name)?;
        let file = File::open(source).await?;
        let id = Uuid::new_v4();
        self.active_upload = Some(id);
        let result = self
            .upload_task(file, name, destination_directory, id, false, |done, total| {
                if should_cancel(done, total) { TransferAction::Cancel } else { TransferAction::Continue }
            })
            .await?;
        self.active_upload = None;
        match result {
            TransferOutcome::Completed(bytes) => Ok(Some(bytes)),
            TransferOutcome::Cancelled => Ok(None),
            TransferOutcome::Paused => Err(protocol_error()),
        }
    }

    pub async fn upload_task(
        &mut self,
        mut file: File,
        name: String,
        destination_directory: String,
        id: Uuid,
        resume: bool,
        progress: impl Fn(u64, u64) -> TransferAction,
    ) -> Result<TransferOutcome> {
        let meta = file.metadata().await?;
        if !meta.is_file() || meta.len() > i64::MAX as u64 || (resume && !self.checksums) {
            return Err(protocol_error());
        }
        let total_bytes = meta.len();
        Control::UploadBegin { id, destination_directory, relative_path: name, total_bytes, modified_at: None, resume_if_partial: resume, overwrite: false }
            .send(self.stream())
            .await?;
        let (mut offset, window) = match self.receive().await? {
            Control::UploadReady { id: reply, resume_offset, window_bytes }
                if reply == id && (resume || resume_offset == 0) && resume_offset <= total_bytes && (1..=super::WINDOW).contains(&window_bytes) =>
            {
                (resume_offset, window_bytes)
            }
            Control::TransferCompleted { id: reply, bytes, .. } if resume && reply == id && bytes == total_bytes => {
                return Ok(TransferOutcome::Completed(bytes));
            }
            _ => return Err(protocol_error()),
        };
        let mut digest = if self.checksums {
            Some(hash_prefix(&mut file, offset).await?)
        } else {
            file.rewind().await?;
            None
        };
        let mut buffer = vec![0; CHUNK.min(window as usize)];
        loop {
            let action = progress(offset, total_bytes);
            if action != TransferAction::Continue {
                return self.stop(id, action).await;
            }
            if offset == total_bytes {
                break;
            }
            let length = (buffer.len() as u64).min(total_bytes - offset) as usize;
            file.read_exact(&mut buffer[..length]).await?;
            if let Some(digest) = &mut digest {
                digest.update(&buffer[..length]);
            }
            DataFrame { id, offset, bytes: &buffer[..length] }.send(self.stream()).await?;
            offset += length as u64;
            match self.receive().await? {
                Control::UploadAck { id: reply, received_offset } if reply == id && received_offset == offset => {}
                _ => return Err(protocol_error()),
            }
        }
        let sha256 = digest.map(|digest| openssl::base64::encode_block(&digest.finish()));
        Control::UploadFinish { id, sha256 }.send(self.stream()).await?;
        match self.receive().await? {
            Control::TransferCompleted { id: reply, bytes, .. } if reply == id && bytes == total_bytes => Ok(TransferOutcome::Completed(bytes)),
            _ => Err(protocol_error()),
        }
    }

    pub async fn discard_upload(&mut self, id: Uuid, destination_directory: String, relative_path: String) -> Result<()> {
        Control::DiscardUpload { id, destination_directory, relative_path }.send(self.stream()).await?;
        self.wait_stopped(id).await
    }

    pub async fn download_task(&mut self, source: String, task: &mut DownloadTask, progress: impl Fn(u64, u64) -> TransferAction) -> Result<TransferOutcome> {
        let part = task.staging();
        let directory = &task.folder.directory;
        let file = directory.partial(&part, !task.staged).map_err(storage::disk_error)?;
        task.staged = true;
        let mut file = File::from_std(file);
        let result = self.receive_download(source, task.id, &mut file, &mut task.revision, progress).await?;
        if let TransferOutcome::Completed(_) = result {
            file.sync_all().await?;
            let file = file.into_std().await;
            directory.publish(&part, &file, directory, &task.name, false).map_err(storage::disk_error)?;
        }
        Ok(result)
    }

    pub async fn download(&mut self, source_path: String, destination: &Path, progress: impl Fn(u64, u64)) -> Result<u64> {
        self.download_cancellable(source_path, destination, |done, total| {
            progress(done, total);
            false
        })
        .await?
        .ok_or_else(protocol_error)
    }

    /// A cancelled transfer drops the staging file without publishing a destination.
    pub async fn download_cancellable(&mut self, source_path: String, destination: &Path, should_cancel: impl Fn(u64, u64) -> bool) -> Result<Option<u64>> {
        let id = Uuid::new_v4();
        let staging = destination.with_file_name(format!(".{id}.qdpart"));
        let mut file = OpenOptions::new().read(true).write(true).create_new(true).open(&staging).await?;
        let mut staging = Staging(Some(staging));
        let result =
            self.receive_download(source_path, id, &mut file, &mut None, |done, total| {
                if should_cancel(done, total) { TransferAction::Cancel } else { TransferAction::Continue }
            })
            .await?;
        let bytes = match result {
            TransferOutcome::Completed(bytes) => bytes,
            TransferOutcome::Cancelled => return Ok(None),
            TransferOutcome::Paused => return Err(protocol_error()),
        };
        file.sync_all().await?;
        drop(file);
        let partial = staging.0.as_ref().expect("download staging file");
        #[cfg(any(target_os = "android", windows))]
        publish_download(partial, destination)?;
        #[cfg(not(any(target_os = "android", windows)))]
        {
            tokio::fs::hard_link(partial, destination).await?;
            tokio::fs::remove_file(partial).await?;
        }
        staging.0.take();
        Ok(Some(bytes))
    }

    async fn receive_download(
        &mut self,
        source_path: String,
        id: Uuid,
        file: &mut File,
        revision: &mut Option<(u64, Option<f64>)>,
        progress: impl Fn(u64, u64) -> TransferAction,
    ) -> Result<TransferOutcome> {
        let mut offset = file.metadata().await?.len();
        if revision.is_some() && !self.checksums && offset != 0 {
            return Err(protocol_error());
        }
        let mut digest = if self.checksums { Some(hash_prefix(file, offset).await?) } else { None };
        Control::DownloadBegin { id, source_path, resume_offset: offset, window_bytes: CHUNK as u32 }.send(self.stream()).await?;
        let size = match self.receive().await? {
            Control::DownloadReady { id: reply, total_bytes, resume_offset, modified_at, .. }
                if reply == id && resume_offset == offset && (offset..=i64::MAX as u64).contains(&total_bytes) =>
            {
                if revision.is_some_and(|prior| prior != (total_bytes, modified_at)) {
                    return Err(DeskError::invalid("远端文件在暂停后已变化"));
                }
                *revision = Some((total_bytes, modified_at));
                total_bytes
            }
            _ => return Err(protocol_error()),
        };
        loop {
            let action = progress(offset, size);
            if action != TransferAction::Continue {
                return self.stop(id, action).await;
            }
            let message = self.read().await?;
            if message.kind == MessageKind::FileData {
                let frame = DataFrame::decode(&message)?;
                if frame.id != id || frame.offset != offset || frame.bytes.len() as u64 > size - offset {
                    return Err(protocol_error());
                }
                file.write_all(frame.bytes).await?;
                file.flush().await?;
                if let Some(digest) = &mut digest {
                    digest.update(frame.bytes);
                }
                offset += frame.bytes.len() as u64;
                Control::DownloadAck { id, received_offset: offset }.send(self.stream()).await?;
                continue;
            }
            match control_reply(message)? {
                Control::DownloadEof { id: reply, sha256 } if reply == id && offset == size => {
                    if let Some(digest) = digest {
                        verify_digest(sha256.as_deref(), digest)?;
                    }
                    return Ok(TransferOutcome::Completed(offset));
                }
                _ => return Err(protocol_error()),
            }
        }
    }

    async fn stop(&mut self, id: Uuid, action: TransferAction) -> Result<TransferOutcome> {
        let retain = action == TransferAction::Pause && self.checksums;
        Control::TransferStop { id, delete_partial: !retain }.send(self.stream()).await?;
        self.wait_stopped(id).await?;
        if action == TransferAction::Pause && !retain {
            return Err(DeskError::invalid("对端不支持带校验的续传，已取消此任务"));
        }
        Ok(if retain { TransferOutcome::Paused } else { TransferOutcome::Cancelled })
    }

    async fn wait_stopped(&mut self, id: Uuid) -> Result<()> {
        // At most a download window and EOF can already be in flight.
        let mut remaining = super::WINDOW as usize;
        loop {
            let message = self.read().await?;
            if message.kind == MessageKind::FileData {
                let frame = DataFrame::decode(&message)?;
                if frame.id != id {
                    return Err(protocol_error());
                }
                remaining = remaining.checked_sub(frame.bytes.len()).ok_or_else(protocol_error)?;
                continue;
            }
            match control_reply(message)? {
                Control::TransferStopped { id: reply, failure } if reply == id => return failure.map_or(Ok(()), |error| Err(DeskError::invalid(error))),
                Control::DownloadEof { id: reply, .. } if reply == id => {}
                _ => return Err(protocol_error()),
            }
        }
    }

    pub(super) async fn receive(&mut self) -> Result<Control> {
        control_reply(self.read().await?)
    }

    async fn read(&mut self) -> Result<Message> {
        self.read_with_timeout(Duration::from_secs(30)).await
    }

    async fn read_with_timeout(&mut self, timeout: Duration) -> Result<Message> {
        tokio::time::timeout(timeout, self.stream().read())
            .await
            .map_err(|_| DeskError::Network("等待文件传输响应超时".into()))??
            .ok_or_else(|| DeskError::Network("被控端已关闭文件传输".into()))
    }

    pub(super) fn stream(&mut self) -> &mut FileStream {
        self.stream.as_mut().expect("viewer stream is available until drop")
    }
}

impl Drop for FileTransferViewer {
    fn drop(&mut self) {
        if let (Some(id), Some(mut stream), Ok(runtime)) = (self.active_upload, self.stream.take(), tokio::runtime::Handle::try_current()) {
            runtime.spawn(async move {
                let stop = Control::TransferStop { id, delete_partial: true };
                let _ = tokio::time::timeout(Duration::from_secs(1), stop.send(&mut stream)).await;
            });
        }
    }
}

#[cfg(target_os = "android")]
fn publish_download(partial: &Path, destination: &Path) -> std::io::Result<()> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;

    let partial = CString::new(partial.as_os_str().as_bytes())?;
    let destination = CString::new(destination.as_os_str().as_bytes())?;
    super::storage::rename_noreplace(libc::AT_FDCWD, &partial, libc::AT_FDCWD, &destination)
}

#[cfg(windows)]
fn publish_download(partial: &Path, destination: &Path) -> std::io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::MoveFileExW;

    let partial: Vec<_> = partial.as_os_str().encode_wide().chain(Some(0)).collect();
    let destination: Vec<_> = destination.as_os_str().encode_wide().chain(Some(0)).collect();
    if unsafe { MoveFileExW(partial.as_ptr(), destination.as_ptr(), 0) } == 0 { Err(std::io::Error::last_os_error()) } else { Ok(()) }
}

fn control_reply(message: Message) -> Result<Control> {
    match Control::decode(message, MAX_RESPONSE)? {
        Control::OperationFailed { message, .. } | Control::TransferFailed { message, .. } | Control::DistributionRevoked { reason: message } => {
            Err(DeskError::invalid(message))
        }
        reply => Ok(reply),
    }
}

struct Staging(Option<PathBuf>);

impl Drop for Staging {
    fn drop(&mut self) {
        if let Some(path) = &self.0 {
            let _ = std::fs::remove_file(path);
        }
    }
}
