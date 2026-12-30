use super::{
    CHUNK, Control, DataFrame, FileEntry, FileKind, MAX_CHUNK, MAX_DIRECTORY, MAX_REQUEST, MAX_RESPONSE, MAX_TREE, TreeEntry, VERSION, WINDOW, protocol_error,
    storage::{self, Directory, Root},
};
use super::{FileStream, LocalFolder, Permission, hash_prefix, verify_digest};
use crate::clipboard::StorageBackend;
use crate::error::{DeskError, Result};
use crate::tls::SecureStream;
use crate::wire::{Message, MessageKind};
use openssl::sha::Sha256;
use std::collections::{HashMap, HashSet, VecDeque};
use std::io::{ErrorKind, SeekFrom};
use std::path::Path;
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, SystemTime};
use tokio::fs::File;
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use tokio::sync::Semaphore;
use tokio::sync::{oneshot, watch};
use uuid::Uuid;

const MAX_CHANNELS: usize = 16;
const COMPLETED_LIMIT: usize = 512;

type DistributionApproval = dyn Fn(DistributionRequest) -> oneshot::Receiver<Option<DistributionGrant>> + Send + Sync;

pub struct FileTransferHost {
    root: Arc<Root>,
    name: String,
    platform: &'static str,
    channels: Semaphore,
    completed: Mutex<Completed>,
    sender_namespace: Option<Box<dyn Fn(Uuid) -> Option<Uuid> + Send + Sync>>,
    approve_distribution: Option<Box<DistributionApproval>>,
    temporary: Mutex<HashMap<Uuid, Weak<TemporaryUploads>>>,
}

/// Unfinished uploads of a credential that is never used again. They are deleted once this handle and every
/// channel of the credential are gone, because nothing could resume or discard them afterwards.
pub struct TemporaryUploads {
    staging: Directory,
    names: Mutex<HashSet<String>>,
}

impl Drop for TemporaryUploads {
    fn drop(&mut self) {
        for name in self.names.get_mut().unwrap().drain() {
            if let Ok(file) = self.staging.partial(&name, false) {
                let _ = self.staging.remove_partial(&name, &file);
            }
        }
    }
}

#[derive(Debug)]
pub struct DistributionRequest {
    pub credential: Uuid,
    pub client_name: String,
    pub item_count: usize,
    pub destination: Option<(String, LocalFolder)>,
}

#[derive(Debug)]
pub struct DistributionGrant {
    pub folder: LocalFolder,
    pub revoked: watch::Receiver<()>,
}

#[derive(Default)]
struct Completed {
    requests: HashMap<(Uuid, Uuid), UploadRequest>,
    sequence: VecDeque<(Uuid, Uuid)>,
}

#[derive(Clone, PartialEq)]
struct UploadRequest {
    directory: String,
    path: String,
    bytes: u64,
    modified: Option<f64>,
    overwrite: bool,
}

struct Upload {
    id: Uuid,
    request: UploadRequest,
    directory: Directory,
    staging_dir: Directory,
    name: String,
    staging: String,
    final_path: String,
    file: File,
    offset: u64,
}

struct Download {
    id: Uuid,
    file: File,
    size: u64,
    sent: u64,
    acknowledged: u64,
    window: u64,
    digest: Option<Sha256>,
}

enum Transfer {
    Upload(Upload),
    Download(Download),
}

struct Session {
    root: Arc<Root>,
    transfer: Option<Transfer>,
    inactive: Option<Uuid>,
    checksums: bool,
    namespace: Uuid,
    partial: Option<GrantPartial>,
    distribution_items: Option<(usize, std::collections::HashSet<Uuid>)>,
    /// Dropped after `transfer`, whose open file would otherwise keep its partial from being deleted.
    temporary: Option<Arc<TemporaryUploads>>,
}

struct GrantPartial {
    directory: Directory,
    name: String,
}

impl Drop for GrantPartial {
    fn drop(&mut self) {
        if let Ok(file) = self.directory.partial(&self.name, false) {
            let _ = self.directory.remove_partial(&self.name, &file);
        }
    }
}

impl FileTransferHost {
    pub fn with_sender_namespace(mut self, namespace: impl Fn(Uuid) -> Option<Uuid> + Send + Sync + 'static) -> Self {
        self.sender_namespace = Some(Box::new(namespace));
        self
    }

    pub fn with_distribution(mut self, approve: impl Fn(DistributionRequest) -> oneshot::Receiver<Option<DistributionGrant>> + Send + Sync + 'static) -> Self {
        self.approve_distribution = Some(Box::new(approve));
        self
    }

    /// Marks `credential` as one that will not come back; keep the result for as long as it may open channels.
    pub fn temporary_uploads(&self, credential: Uuid) -> Arc<TemporaryUploads> {
        let mut temporary = self.temporary.lock().unwrap();
        temporary.retain(|_, uploads| uploads.strong_count() > 0);
        if let Some(uploads) = temporary.get(&credential).and_then(Weak::upgrade) {
            return uploads;
        }
        let uploads = Arc::new(TemporaryUploads { staging: self.root.staging.clone(), names: Mutex::default() });
        temporary.insert(credential, Arc::downgrade(&uploads));
        uploads
    }

    pub fn new(path: &Path, backend: Arc<dyn StorageBackend>, name: &str, platform: &'static str) -> Result<Self> {
        Ok(Self {
            root: Arc::new(Root::new(path, backend)?),
            name: name.chars().take(128).collect(),
            platform,
            channels: Semaphore::new(MAX_CHANNELS),
            completed: Mutex::default(),
            sender_namespace: None,
            approve_distribution: None,
            temporary: Mutex::default(),
        })
    }

    #[cfg(unix)]
    pub fn local(path: &Path, name: &str, platform: &'static str) -> Result<Self> {
        Self::new(path, Arc::new(crate::clipboard::storage::PortableStorage), name, platform)
    }

    pub(crate) async fn serve(&self, stream: SecureStream, credential: Uuid, permission: Permission) -> Result<()> {
        let mut stream = FileStream::new(stream, MAX_CHUNK + 25);
        let Ok(_permit) = self.channels.try_acquire() else {
            return Control::Rejected { reason: "文件传输连接已满".into() }.send(&mut stream).await;
        };
        let hello = tokio::time::timeout(Duration::from_secs(10), stream.read()).await.map_err(|_| protocol_error())??;
        let Some(hello) = hello else { return Ok(()) };
        let Control::Hello { client_version: VERSION, client_name, distribution, checksums, .. } = Control::decode(hello, MAX_REQUEST)? else {
            return Control::Rejected { reason: "文件传输协议版本不兼容".into() }.send(&mut stream).await;
        };
        if client_name.len() > 512 {
            return Err(protocol_error());
        }
        let distribution = distribution == Some(true);
        let checksums = checksums == Some(true);
        Control::Welcome {
            server_version: VERSION,
            host_name: self.name.clone(),
            platform: self.platform.into(),
            scope_title: "仅限接收文件目录".into(),
            distribution: (distribution && self.approve_distribution.is_some() && checksums).then_some(true),
            checksums: checksums.then_some(true),
        }
        .send(&mut stream)
        .await?;
        let namespace = self.sender_namespace.as_ref().and_then(|resolve| resolve(credential)).unwrap_or(credential);
        let temporary = self.temporary.lock().unwrap().get(&credential).and_then(Weak::upgrade);
        let mut session =
            Session { root: self.root.clone(), namespace, checksums, transfer: None, inactive: None, partial: None, distribution_items: None, temporary };
        let mut grant = None;
        if distribution {
            let Some(approve) = self.approve_distribution.as_ref().filter(|_| checksums) else { return Ok(()) };
            let Control::RequestDistribution { id, destination, item_count } = Control::decode(read_control(&mut stream).await?, MAX_REQUEST)? else {
                return Err(protocol_error());
            };
            if !(1..=1000).contains(&item_count) {
                return operation(Err(DeskError::invalid("分发文件数量无效")), id, &mut stream).await;
            }
            let destination = if let Some(path) = destination {
                let export = self.root.clone();
                match disk(move || export.directory(&path).map(|directory| (path, LocalFolder { directory }))).await {
                    Ok(mapped) => Some(mapped),
                    Err(error) => return operation(Err(error), id, &mut stream).await,
                }
            } else {
                None
            };
            let decision = approve(DistributionRequest { credential, client_name, item_count, destination: destination.clone() });
            let selected = tokio::select! {
                result = tokio::time::timeout(Duration::from_secs(120), decision) => result.ok().and_then(|result| result.ok()).flatten(),
                _ = stream.read() => return Ok(()),
            };
            let Some(selected) = selected else {
                return operation(Err(DeskError::invalid("接收端未批准此次分发")), id, &mut stream).await;
            };
            require_permission(&permission)?;
            let (destination, folder) = destination.unwrap_or_else(|| ("/".into(), selected.folder));
            session.root = Arc::new(Root::scoped(folder.directory, destination.clone()));
            session.namespace = Uuid::new_v4();
            session.distribution_items = Some((item_count, Default::default()));
            grant = Some(selected.revoked);
            Control::DistributionApproved { id, destination }.send(&mut stream).await?;
        }
        let permission: Permission =
            if let Some(revoked) = grant.clone() { Arc::new(move || permission() && matches!(revoked.has_changed(), Ok(false))) } else { permission };
        loop {
            let read = stream.read();
            let message = if let Some(revoked) = grant.as_mut() {
                tokio::select! {
                    biased;
                    _ = revoked.changed() => {
                        return Control::DistributionRevoked { reason: "接收端已撤销分发批准".into() }.send(&mut stream).await;
                    }
                    message = read => message?,
                }
            } else {
                read.await?
            };
            let Some(message) = message else { return Ok(()) };
            require_permission(&permission)?;
            if message.kind == MessageKind::FileData {
                let frame = DataFrame::decode(&message)?;
                if let Some(Transfer::Upload(upload)) = session.transfer.as_mut()
                    && upload.id == frame.id
                {
                    let result = upload.write(frame.offset, frame.bytes).await;
                    match result {
                        Ok(()) => Control::UploadAck { id: frame.id, received_offset: upload.offset }.send(&mut stream).await?,
                        Err(error) => session.fail(frame.id, error, &mut stream).await?,
                    }
                } else if session.inactive != Some(frame.id) {
                    return Err(protocol_error());
                }
                continue;
            }
            let control = Control::decode(message, MAX_REQUEST)?;
            if distribution
                && !matches!(
                    control,
                    Control::UploadBegin { overwrite: false, .. }
                        | Control::UploadFinish { .. }
                        | Control::TransferStop { .. }
                        | Control::DiscardUpload { .. }
                        | Control::EnsureDirectory { .. }
                )
            {
                return Err(protocol_error());
            }
            self.receive(control, &mut session, &mut stream, &permission).await?;
        }
    }

    async fn receive(&self, control: Control, session: &mut Session, stream: &mut FileStream, permission: &Permission) -> Result<()> {
        let ensure = matches!(&control, Control::EnsureDirectory { .. });
        match control {
            Control::ListDirectory { id, path, paged } => {
                let root = session.root.clone();
                match disk(move || list(&root, id, path, paged == Some(true))).await {
                    Ok(parts) => {
                        for part in parts {
                            require_permission(permission)?;
                            part.send(stream).await?;
                        }
                    }
                    Err(error) => operation(Err(error), id, stream).await?,
                }
            }
            Control::CreateDirectory { id, parent_path, name } | Control::EnsureDirectory { id, parent_path, name } => {
                let root = session.root.clone();
                let permission = permission.clone();
                let response = disk(move || {
                    storage::name(&name)?;
                    let path = storage::append(&parent_path, &name)?;
                    let parent = root.directory(&parent_path)?;
                    require_permission(&permission)?;
                    if ensure {
                        parent.child(&name, true).map_err(storage::disk_error)?;
                    } else {
                        parent.mkdir(&name).map_err(storage::disk_error)?;
                    }
                    let info = parent.info(&name).map_err(storage::disk_error)?;
                    Ok(Control::DirectoryCreated { id, entry: storage::entry(name, path, &info) })
                })
                .await;
                operation(response, id, stream).await?;
            }
            Control::StatTree { id, source_path } => {
                let root = session.root.clone();
                match disk(move || tree(&root, &source_path)).await {
                    Ok((name, entries)) => manifest(stream, id, name, entries).await?,
                    Err(error) => operation(Err(error), id, stream).await?,
                }
            }
            Control::UploadBegin { id, destination_directory, relative_path, total_bytes, modified_at, resume_if_partial, overwrite } => {
                let request = UploadRequest { directory: destination_directory, path: relative_path, bytes: total_bytes, modified: modified_at, overwrite };
                if let Err(error) = self.begin_upload(session, stream, id, request, resume_if_partial, permission.clone()).await {
                    session.fail(id, error, stream).await?;
                }
            }
            Control::UploadFinish { id, sha256 } => {
                if session.inactive == Some(id) {
                    return Ok(());
                }
                let Some(Transfer::Upload(upload)) = session.take(id) else {
                    return session.fail(id, protocol_error(), stream).await;
                };
                let request = upload.request.clone();
                match upload.publish(permission.clone(), session.checksums, sha256).await {
                    Ok(path) => {
                        session.partial = None;
                        if session.distribution_items.is_none() {
                            let key = (session.namespace, id);
                            let mut completed = self.completed.lock().unwrap();
                            if completed.sequence.len() == COMPLETED_LIMIT
                                && let Some(oldest) = completed.sequence.pop_front()
                            {
                                completed.requests.remove(&oldest);
                            }
                            completed.sequence.push_back(key);
                            completed.requests.insert(key, request.clone());
                        }
                        session.inactive = Some(id);
                        Control::TransferCompleted { id, final_path: path, bytes: request.bytes }.send(stream).await?;
                    }
                    Err(error) => session.fail(id, error, stream).await?,
                }
            }
            Control::DownloadBegin { id, source_path, resume_offset, window_bytes } => {
                if let Err(error) = session.begin_download(stream, id, source_path, resume_offset, window_bytes).await {
                    session.fail(id, error, stream).await?;
                }
            }
            Control::DownloadAck { id, received_offset } => {
                if session.inactive == Some(id) {
                    return Ok(());
                }
                let result = match session.transfer.as_mut() {
                    Some(Transfer::Download(download)) if download.id == id => {
                        if (download.acknowledged..=download.sent).contains(&received_offset) {
                            download.acknowledged = received_offset;
                            download.pump(stream).await
                        } else {
                            Err(protocol_error())
                        }
                    }
                    _ => Err(protocol_error()),
                };
                match result {
                    Ok(true) => {
                        session.transfer = None;
                        session.inactive = Some(id);
                    }
                    Ok(false) => {}
                    Err(error) => session.fail(id, error, stream).await?,
                }
            }
            Control::TransferStop { id, delete_partial } => {
                let failure = match session.take(id) {
                    Some(Transfer::Upload(upload)) if delete_partial => {
                        let permission = permission.clone();
                        upload.discard(permission).await.err().map(|error| error.to_string())
                    }
                    _ => None,
                };
                session.inactive = Some(id);
                Control::TransferStopped { id, failure }.send(stream).await?;
            }
            Control::DiscardUpload { id, destination_directory, relative_path } => {
                let namespace = session.namespace;
                let result = match session.require_idle() {
                    Ok(()) => {
                        let root = session.root.clone();
                        let permission = permission.clone();
                        disk(move || discard(&root, namespace, id, &destination_directory, &relative_path, &permission)).await
                    }
                    Err(error) => Err(error),
                };
                match result {
                    Ok(()) => Control::TransferStopped { id, failure: None }.send(stream).await?,
                    Err(error) => session.fail(id, error, stream).await?,
                }
            }
            _ => return Err(protocol_error()),
        }
        Ok(())
    }

    async fn begin_upload(
        &self,
        session: &mut Session,
        stream: &mut FileStream,
        id: Uuid,
        request: UploadRequest,
        resume: bool,
        permission: Permission,
    ) -> Result<()> {
        session.require_idle()?;
        if let Some((limit, seen)) = &mut session.distribution_items {
            if seen.len() >= *limit && !seen.contains(&id) {
                return Err(DeskError::invalid("分发任务已达到批准的文件数量"));
            }
            seen.insert(id);
        }
        let completed = self.completed.lock().unwrap().requests.get(&(session.namespace, id)).cloned();
        if let Some(completed) = completed {
            if !resume || completed != request {
                return Err(protocol_error());
            }
            let final_path = storage::append(&request.directory, &request.path)?;
            return Control::TransferCompleted { id, final_path, bytes: request.bytes }.send(stream).await;
        }
        let root = session.root.clone();
        let namespace = session.namespace;
        let mut upload = disk(move || Upload::open(&root, namespace, id, request, resume, &permission)).await?;
        if session.distribution_items.is_some() && session.partial.as_ref().is_none_or(|old| old.name != upload.staging) {
            session.partial = Some(GrantPartial { directory: upload.staging_dir.clone(), name: upload.staging.clone() });
        }
        if let Some(temporary) = session.temporary.as_ref().filter(|_| session.distribution_items.is_none()) {
            temporary.names.lock().unwrap().insert(upload.staging.clone());
        }
        upload.file.seek(SeekFrom::Start(upload.offset)).await?;
        let resume_offset = upload.offset;
        session.transfer = Some(Transfer::Upload(upload));
        session.inactive = None;
        Control::UploadReady { id, resume_offset, window_bytes: WINDOW }.send(stream).await
    }
}

impl Session {
    async fn begin_download(&mut self, stream: &mut FileStream, id: Uuid, path: String, offset: u64, window: u32) -> Result<()> {
        self.require_idle()?;
        if !(1..=WINDOW).contains(&window) {
            return Err(protocol_error());
        }
        let root = self.root.clone();
        let (file, info) = disk(move || {
            let (directory, leaf) = root.item(&path)?;
            storage::read_file(&directory, leaf)
        })
        .await?;
        if offset > info.size {
            return Err(protocol_error());
        }
        let mut file = File::from_std(file);
        let digest = if self.checksums {
            Some(hash_prefix(&mut file, offset).await?)
        } else {
            file.seek(SeekFrom::Start(offset)).await?;
            None
        };
        let mut download = Download { id, file, size: info.size, sent: offset, acknowledged: offset, window: u64::from(window), digest };
        Control::DownloadReady { id, total_bytes: info.size, resume_offset: offset, modified_at: info.modified_at }.send(stream).await?;
        if download.pump(stream).await? {
            self.inactive = Some(id);
        } else {
            self.transfer = Some(Transfer::Download(download));
            self.inactive = None;
        }
        Ok(())
    }

    fn require_idle(&self) -> Result<()> {
        if self.transfer.is_some() {
            return Err(DeskError::invalid("此连接已有文件正在传输"));
        }
        Ok(())
    }

    fn take(&mut self, id: Uuid) -> Option<Transfer> {
        let matches_id = match self.transfer.as_ref() {
            Some(Transfer::Upload(upload)) => upload.id == id,
            Some(Transfer::Download(download)) => download.id == id,
            None => false,
        };
        if matches_id { self.transfer.take() } else { None }
    }

    async fn fail(&mut self, id: Uuid, error: DeskError, stream: &mut FileStream) -> Result<()> {
        self.take(id);
        self.inactive = Some(id);
        Control::TransferFailed { id, message: error.to_string() }.send(stream).await
    }
}

impl Upload {
    fn open(root: &Root, namespace: Uuid, id: Uuid, request: UploadRequest, resume: bool, permission: &Permission) -> Result<Self> {
        if request.bytes > i64::MAX as u64 || request.modified.is_some_and(|date| !date.is_finite()) {
            return Err(protocol_error());
        }
        require_permission(permission)?;
        let (directory, name, final_path) = root.destination(&request.directory, &request.path, true)?;
        let name = name.to_owned();
        let staging = partial_name(namespace, id, &final_path);
        let staging_dir = root.staging.clone();
        let mut previous = existing(&staging_dir, &staging)?;
        if !resume && let Some(file) = previous.take() {
            staging_dir.remove_partial(&staging, &file).map_err(storage::disk_error)?;
        }
        let offset = previous.as_ref().map(|file| file.metadata().map(|meta| meta.len())).transpose().map_err(storage::disk_error)?.unwrap_or(0);
        if offset > request.bytes {
            return Err(protocol_error());
        }
        if directory.available().map_err(storage::disk_error)? < request.bytes - offset + 16 * 1024 * 1024 {
            return Err(DeskError::invalid("目标磁盘空间不足"));
        }
        let file = match previous {
            Some(file) => file,
            None => staging_dir.partial(&staging, true).map_err(storage::disk_error)?,
        };
        Ok(Self { id, request, directory, staging_dir, name, staging, final_path, file: File::from_std(file), offset })
    }

    async fn write(&mut self, offset: u64, bytes: &[u8]) -> Result<()> {
        if offset != self.offset || bytes.len() as u64 > self.request.bytes - self.offset {
            return Err(protocol_error());
        }
        self.file.write_all(bytes).await?;
        self.file.flush().await?;
        self.offset += bytes.len() as u64;
        Ok(())
    }

    async fn publish(mut self, permission: Permission, checksums: bool, expected: Option<String>) -> Result<String> {
        if self.offset != self.request.bytes {
            return Err(protocol_error());
        }
        if checksums {
            let digest = hash_prefix(&mut self.file, self.offset).await?;
            if let Err(error) = verify_digest(expected.as_deref(), digest) {
                self.discard(permission).await?;
                return Err(error);
            }
        }
        let file = self.file.into_std().await;
        disk(move || {
            if let Some(modified) = self.request.modified {
                let time =
                    Duration::try_from_secs_f64(modified.abs())
                        .ok()
                        .and_then(|offset| {
                            if modified.is_sign_negative() { SystemTime::UNIX_EPOCH.checked_sub(offset) } else { SystemTime::UNIX_EPOCH.checked_add(offset) }
                        })
                        .ok_or_else(protocol_error)?;
                file.set_modified(time).map_err(storage::disk_error)?;
            }
            file.sync_all().map_err(storage::disk_error)?;
            require_permission(&permission)?;
            match self.staging_dir.publish(&self.staging, &file, &self.directory, &self.name, self.request.overwrite) {
                Ok(()) => Ok(self.final_path),
                Err(error) => {
                    let _ = self.staging_dir.remove_partial(&self.staging, &file);
                    Err(storage::disk_error(error))
                }
            }
        })
        .await
    }

    async fn discard(mut self, permission: Permission) -> Result<()> {
        self.file.flush().await?;
        let file = self.file.into_std().await;
        disk(move || {
            require_permission(&permission)?;
            self.staging_dir.remove_partial(&self.staging, &file).map_err(storage::disk_error)
        })
        .await
    }
}

impl Download {
    async fn pump(&mut self, stream: &mut FileStream) -> Result<bool> {
        let available = (self.window - (self.sent - self.acknowledged)).min(self.size - self.sent);
        let mut buffer = vec![0; CHUNK.min(available as usize)];
        let mut remaining = available;
        while remaining != 0 {
            let length = buffer.len().min(remaining as usize);
            self.file.read_exact(&mut buffer[..length]).await?;
            DataFrame { id: self.id, offset: self.sent, bytes: &buffer[..length] }.send(stream).await?;
            if let Some(digest) = &mut self.digest {
                digest.update(&buffer[..length]);
            }
            self.sent += length as u64;
            remaining -= length as u64;
        }
        let complete = self.acknowledged == self.size;
        if complete {
            Control::DownloadEof { id: self.id, sha256: self.digest.take().map(|digest| openssl::base64::encode_block(&digest.finish())) }.send(stream).await?;
        }
        Ok(complete)
    }
}

async fn operation(result: Result<Control>, id: Uuid, stream: &mut FileStream) -> Result<()> {
    result.unwrap_or_else(|error| Control::OperationFailed { id, message: error.to_string() }).send(stream).await
}

async fn disk<T: Send + 'static>(work: impl FnOnce() -> Result<T> + Send + 'static) -> Result<T> {
    tokio::task::spawn_blocking(work).await.map_err(|_| DeskError::platform("文件操作任务已停止"))?
}

fn partial_name(namespace: Uuid, id: Uuid, path: &str) -> String {
    let digest = openssl::sha::sha256(path.as_bytes());
    let path_id = Uuid::from_bytes(digest[..16].try_into().expect("half of SHA-256 has sixteen bytes"));
    format!("{namespace}.{id}.{path_id}.qdpart")
}

fn existing(directory: &Directory, staging: &str) -> Result<Option<std::fs::File>> {
    match directory.partial(staging, false) {
        Ok(file) => Ok(Some(file)),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(storage::disk_error(error)),
    }
}

fn discard(root: &Root, namespace: Uuid, id: Uuid, directory: &str, relative: &str, permission: &Permission) -> Result<()> {
    let (_, _, path) = root.destination(directory, relative, false)?;
    let staging = partial_name(namespace, id, &path);
    if let Some(file) = existing(&root.staging, &staging)? {
        require_permission(permission)?;
        root.staging.remove_partial(&staging, &file).map_err(storage::disk_error)?;
    }
    Ok(())
}

fn require_permission(permission: &Permission) -> Result<()> {
    if permission() { Ok(()) } else { Err(DeskError::invalid("文件连接已撤销")) }
}

fn list(root: &Root, id: Uuid, path: String, paged: bool) -> Result<Vec<Control>> {
    let (display_name, parent_path, kind, entries, truncated) = if path.is_empty() {
        (
            "此电脑".into(),
            None,
            true,
            vec![FileEntry {
                name: "接收文件".into(), path: "/".into(), kind: FileKind::Directory, size: 0, modified_at: None, type_label: "文件夹".into()
            }],
            false,
        )
    } else {
        let directory = root.directory(&path)?;
        let display_name = path.rsplit('/').next().filter(|value| !value.is_empty()).unwrap_or("接收文件").to_owned();
        let parent = if path == "/" { "" } else { path.rsplit_once('/').map_or("/", |(parent, _)| if parent.is_empty() { "/" } else { parent }) };
        let mut entries = Vec::new();
        let mut truncated = false;
        let mut names = directory.names(MAX_DIRECTORY + 1).map_err(storage::disk_error)?;
        names.sort_unstable();
        for child in names {
            let Ok(info) = directory.info(&child) else {
                continue;
            };
            let Ok(path) = storage::append(&path, &child) else {
                continue;
            };
            if entries.len() == MAX_DIRECTORY {
                truncated = true;
                break;
            }
            entries.push(storage::entry(child, path, &info));
        }
        entries.sort_by_key(|entry| entry.kind == FileKind::File);
        (display_name, Some(parent.into()), false, entries, truncated)
    };
    let limit = MAX_RESPONSE.checked_sub(2048 + path.len() * 4).ok_or_else(protocol_error)?;
    let mut parts = Vec::new();
    let mut batch = Vec::new();
    let mut offset = 0;
    let mut remaining = limit;
    let mut truncated = truncated;
    for entry in entries {
        let cost = serde_json::to_vec(&entry).map_err(|_| protocol_error())?.len() + 1;
        if cost > limit {
            return Err(protocol_error());
        }
        if cost > remaining {
            if !paged {
                truncated = true;
                break;
            }
            let count = batch.len();
            parts.push(Control::DirectoryPage { id, offset, entries: std::mem::take(&mut batch) });
            offset += count;
            remaining = limit;
        }
        remaining -= cost;
        batch.push(entry);
    }
    parts.push(Control::DirectoryListing { id, path, display_name, parent_path, is_virtual_root: kind, entries: batch, truncated });
    Ok(parts)
}

fn tree(root: &Root, path: &str) -> Result<(String, Vec<TreeEntry>)> {
    let (directory, name, display) = if path == "/" {
        (root.directory("/")?, ".", "接收文件")
    } else {
        let (directory, name) = root.item(path)?;
        (directory, name, name)
    };
    Ok((display.into(), walk(directory, name)?))
}

pub(super) fn walk(directory: Directory, name: &str) -> Result<Vec<TreeEntry>> {
    let mut pending = vec![(directory, name.to_owned(), String::new())];
    let mut entries = Vec::new();
    while let Some((directory, name, relative)) = pending.pop() {
        let info = directory.info(&name).map_err(storage::disk_error)?;
        let is_directory = info.kind == FileKind::Directory;
        if is_directory {
            let folder = directory.child(&name, false).map_err(storage::disk_error)?;
            let limit = MAX_TREE - entries.len() - pending.len();
            let mut names = folder.names(limit).map_err(storage::disk_error)?;
            if names.len() == limit {
                return Err(DeskError::invalid("文件清单超过 50000 项"));
            }
            names.sort_unstable();
            for child in names.into_iter().rev() {
                if folder.info(&child).is_err() {
                    continue;
                }
                let child_path = if relative.is_empty() { child.clone() } else { storage::append(&relative, &child)? };
                pending.push((folder.clone(), child, child_path));
            }
        }
        entries.push(TreeEntry { relative_path: relative, is_directory, size: info.size, modified_at: info.modified_at });
    }
    Ok(entries)
}

async fn manifest(stream: &mut FileStream, id: Uuid, root_name: String, entries: Vec<TreeEntry>) -> Result<()> {
    let mut page = Vec::new();
    let mut remaining = MAX_RESPONSE - 2048;
    for entry in entries {
        let cost = serde_json::to_vec(&entry).map_err(|_| protocol_error())?.len() + 1;
        if cost > remaining {
            Control::TreeManifestPage { id, root_name: root_name.clone(), entries: std::mem::take(&mut page), last: false }.send(stream).await?;
            remaining = MAX_RESPONSE - 2048;
        }
        remaining -= cost;
        page.push(entry);
    }
    Control::TreeManifestPage { id, root_name, entries: page, last: true }.send(stream).await
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};

    #[tokio::test]
    async fn scoped_distribution_and_resumable_files_on_loopback() {
        use super::super::{DownloadTask, FileTransferViewer, TransferAction, TransferOutcome};
        use crate::clipboard::storage::PortableStorage;
        use crate::{pairing::PairingKey, pairing_approval, tls};
        use tokio::net::TcpListener;

        tokio::time::timeout(Duration::from_secs(20), async {
            let base = std::env::temp_dir().join(format!("quietdesk-files-{}", Uuid::new_v4()));
            struct Fixture(std::path::PathBuf);
            impl Drop for Fixture {
                fn drop(&mut self) {
                    let _ = std::fs::remove_dir_all(&self.0);
                }
            }
            let _fixture = Fixture(base.clone());
            let export = base.join("default");
            let incoming = base.join("approved");
            let destination = base.join("download");
            std::fs::create_dir_all(&incoming).unwrap();
            std::fs::create_dir(&destination).unwrap();
            std::os::unix::fs::symlink(&export, incoming.join("escape")).unwrap();
            let folder = LocalFolder::open(&incoming, Arc::new(PortableStorage)).unwrap();
            let local = LocalFolder::open(&destination, Arc::new(PortableStorage)).unwrap();
            let (approvals, mut requests) = tokio::sync::mpsc::unbounded_channel();
            let host = Arc::new(FileTransferHost::local(&export, "Fixture", "Windows").unwrap().with_distribution(move |request| {
                let (reply, decision) = oneshot::channel();
                let _ = approvals.send((request, reply));
                decision
            }));
            let credential = Uuid::new_v4();
            let other_credential = Uuid::new_v4();
            let key = PairingKey::generate().unwrap();
            let acceptor = tls::Acceptor::new_trusted_scoped(credential, &key, tls::CredentialScope::Full).unwrap();
            let other_acceptor = tls::Acceptor::new_trusted_scoped(other_credential, &key, tls::CredentialScope::Full).unwrap();
            let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let server = tokio::spawn(async move {
                let mut connections = tokio::task::JoinSet::new();
                for _ in 0..6 {
                    let (mut tcp, _) = listener.accept().await.unwrap();
                    let pairing_approval::Incoming::Trusted(id) = pairing_approval::classify(&mut tcp).await.unwrap() else {
                        panic!("expected an authenticated file credential");
                    };
                    let acceptor = match id {
                        id if id == credential => &acceptor,
                        id if id == other_credential => &other_acceptor,
                        _ => panic!("unexpected fixture peer"),
                    };
                    let (role, stream) = acceptor.accept_channel(tcp).await.unwrap();
                    assert_eq!(role, tls::ChannelRole::Files);
                    let host = host.clone();
                    connections.spawn(async move { host.serve(stream, id, Arc::new(|| true)).await });
                }
                while connections.join_next().await.is_some() {}
            });
            let connect = || tls::connect_trusted_files("127.0.0.1", port, credential, &key);

            let mut legacy = FileStream::new(connect().await.unwrap(), MAX_RESPONSE + 1);
            Control::Hello { client_version: VERSION, client_name: "Old".into(), device_id: None, distribution: None, checksums: None }
                .send(&mut legacy)
                .await
                .unwrap();
            assert!(matches!(
                Control::decode(legacy.read().await.unwrap().unwrap(), MAX_RESPONSE).unwrap(),
                Control::Welcome { checksums: None, distribution: None, .. }
            ));
            // The legacy request remains one bounded frame even when the
            // same directory streams across several frames for a new viewer.
            let folder_name="large";
            std::fs::create_dir(export.join(folder_name)).unwrap();
            for i in 0..1900 {
                std::fs::write(export.join(folder_name).join(format!("{}-{i:04}", "long".repeat(26))), []).unwrap();
            }
            Control::ListDirectory{id:Uuid::new_v4(),path:"/large".into(),paged:None}.send(&mut legacy).await.unwrap();
            assert!(matches!(Control::decode(legacy.read().await.unwrap().unwrap(),MAX_RESPONSE).unwrap(), Control::DirectoryListing{entries,truncated:true,..} if !entries.is_empty()&&entries.len()<1900));
            let legacy_id = Uuid::new_v4();
            Control::UploadBegin {
                id: legacy_id,
                destination_directory: "/".into(),
                relative_path: "legacy.bin".into(),
                total_bytes: 3,
                modified_at: None,
                resume_if_partial: false,
                overwrite: false,
            }
            .send(&mut legacy)
            .await
            .unwrap();
            legacy.read().await.unwrap().unwrap();
            DataFrame { id: legacy_id, offset: 0, bytes: b"old" }.send(&mut legacy).await.unwrap();
            legacy.read().await.unwrap().unwrap();
            Control::UploadFinish { id: legacy_id, sha256: None }.send(&mut legacy).await.unwrap();
            assert!(matches!(Control::decode(legacy.read().await.unwrap().unwrap(), MAX_RESPONSE).unwrap(), Control::TransferCompleted { .. }));
            assert_eq!(std::fs::read(export.join("legacy.bin")).unwrap(), b"old");
            drop(legacy);

            let contents = vec![0x6a; CHUNK + 37];
            let source = base.join("source.bin");
            std::fs::write(&source, &contents).unwrap();
            let go = |_, _| TransferAction::Continue;
            let pause = |done, _| if done > 0 { TransferAction::Pause } else { TransferAction::Continue };
            let mut viewer = FileTransferViewer::connect(connect().await.unwrap(), "New").await.unwrap();
            let full=viewer.list("/large".into()).await.unwrap();
            assert_eq!(full.entries.len(),1900);
            assert!(!full.truncated);
            assert!(full.entries.last().unwrap().name.ends_with("-1899"));
            let tree = viewer.manifest("/large".into()).await.unwrap();
            assert_eq!(tree.len(), 1901);
            assert!(tree[0].is_directory && tree[0].relative_path.is_empty());
            for _ in 0..2 {
                let item = viewer.ensure_directory("/large".into(), "nested".into()).await.unwrap();
                assert_eq!(item.path, "/large/nested");
            }
            assert!(viewer.ensure_directory("/large".into(), "..".into()).await.is_err());
            let id = Uuid::new_v4();
            assert_eq!(
                viewer.upload_task(File::open(&source).await.unwrap(), "sent.bin".into(), "/".into(), id, false, pause).await.unwrap(),
                TransferOutcome::Paused
            );
            assert!(!export.join("sent.bin").exists());
            drop(viewer);
            let mut viewer = FileTransferViewer::connect(connect().await.unwrap(), "New").await.unwrap();
            assert_eq!(
                viewer.upload_task(File::open(&source).await.unwrap(), "sent.bin".into(), "/".into(), id, true, go).await.unwrap(),
                TransferOutcome::Completed(contents.len() as u64)
            );
            assert_eq!(std::fs::read(export.join("sent.bin")).unwrap(), contents);

            let mut task = DownloadTask::new(local, "received.bin".into()).unwrap();
            assert_eq!(viewer.download_task("/sent.bin".into(), &mut task, pause).await.unwrap(), TransferOutcome::Paused);
            assert!(!destination.join("received.bin").exists());
            assert_eq!(viewer.download_task("/sent.bin".into(), &mut task, go).await.unwrap(), TransferOutcome::Completed(contents.len() as u64));
            assert_eq!(std::fs::read(destination.join("received.bin")).unwrap(), contents);
            drop(viewer);

            let mut raw = FileStream::new(connect().await.unwrap(), MAX_RESPONSE + 1);
            Control::Hello { client_version: VERSION, client_name: "Checksum".into(), device_id: None, distribution: None, checksums: Some(true) }
                .send(&mut raw)
                .await
                .unwrap();
            raw.read().await.unwrap().unwrap();
            let id = Uuid::new_v4();
            Control::UploadBegin {
                id,
                destination_directory: "/".into(),
                relative_path: "corrupt.bin".into(),
                total_bytes: 3,
                modified_at: None,
                resume_if_partial: false,
                overwrite: false,
            }
            .send(&mut raw)
            .await
            .unwrap();
            raw.read().await.unwrap().unwrap();
            DataFrame { id, offset: 0, bytes: b"abc" }.send(&mut raw).await.unwrap();
            raw.read().await.unwrap().unwrap();
            Control::UploadFinish { id, sha256: Some(openssl::base64::encode_block(&[0; 32])) }.send(&mut raw).await.unwrap();
            assert!(matches!(Control::decode(raw.read().await.unwrap().unwrap(), MAX_RESPONSE).unwrap(), Control::TransferFailed { .. }));
            assert!(!export.join("corrupt.bin").exists());
            assert_eq!(std::fs::read_dir(base.join(".quietdesk-upload-staging")).unwrap().count(), 0);
            drop(raw);

            let mut first = FileTransferViewer::connect_distribution(connect().await.unwrap(), "First").await.unwrap();
            let second = tls::connect_trusted_files("127.0.0.1", port, other_credential, &key).await.unwrap();
            let mut second = FileTransferViewer::connect_distribution(second, "Second").await.unwrap();
            let (revoker, revoked) = watch::channel(());
            let decisions = async {
                for _ in 0..2 {
                    let (request, reply) = requests.recv().await.unwrap();
                    let approved = request.credential == credential;
                    assert_eq!(request.client_name, if approved { "First" } else { "Second" });
                    reply.send(approved.then(|| DistributionGrant { folder: folder.clone(), revoked: revoked.clone() })).ok().unwrap();
                }
            };
            let (first_result, second_result, ()) = tokio::join!(first.request_distribution(3), second.request_distribution(3), decisions);
            assert_eq!(first_result.unwrap(), "/");
            assert!(second_result.is_err());
            std::fs::write(incoming.join("conflict.bin"), b"existing").unwrap();
            assert!(first.upload_task(File::open(&source).await.unwrap(), "conflict.bin".into(), "/".into(), Uuid::new_v4(), false, go).await.is_err());
            assert_eq!(std::fs::read(incoming.join("conflict.bin")).unwrap(), b"existing");
            assert!(first.upload_task(File::open(&source).await.unwrap(), "escape.bin".into(), "/escape".into(), Uuid::new_v4(), false, go).await.is_err());
            assert_eq!(
                first.upload_task(File::open(&source).await.unwrap(), "revoked.bin".into(), "/".into(), Uuid::new_v4(), false, pause).await.unwrap(),
                TransferOutcome::Paused
            );
            drop(revoker);
            assert!(first.list("/".into()).await.is_err());
            assert!(!incoming.join("revoked.bin").exists());
            drop(first);
            drop(second);
            server.await.unwrap();
            assert_eq!(std::fs::read_dir(&incoming).unwrap().count(), 2);
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn revoking_permission_prevents_publication_of_a_staged_upload() {
        let base = std::env::temp_dir().join(format!("quietdesk-staging-{}", Uuid::new_v4()));
        struct Fixture(std::path::PathBuf);
        impl Drop for Fixture {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        let _fixture = Fixture(base.clone());
        let export = base.join("export");
        let host = FileTransferHost::local(&export, "Fixture", "Test").unwrap();
        let active = Arc::new(AtomicBool::new(true));
        let flag = active.clone();
        let permission: Permission = Arc::new(move || flag.load(Ordering::Acquire));
        let request = UploadRequest { directory: "/".into(), path: "test.bin".into(), bytes: 3, modified: None, overwrite: false };
        let mut upload = Upload::open(&host.root, Uuid::new_v4(), Uuid::new_v4(), request, false, &permission).unwrap();
        upload.write(0, b"abc").await.unwrap();
        assert_eq!(std::fs::read_dir(&export).unwrap().count(), 0);
        active.store(false, Ordering::Release);
        assert!(upload.publish(permission, false, None).await.is_err());
        assert!(!export.join("test.bin").exists());
    }
}

async fn read_control(stream: &mut FileStream) -> Result<Message> {
    tokio::time::timeout(Duration::from_secs(10), stream.read()).await.map_err(|_| protocol_error())??.ok_or_else(protocol_error)
}
