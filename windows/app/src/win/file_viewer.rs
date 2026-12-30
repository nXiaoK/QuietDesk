pub(super) mod history;
pub(super) mod workspace;

use super::account::{Account, Membership};
use super::account_routes::ViewerTarget;
use super::tool_route::ToolRoute;
use super::util::{failed, wide};
use history::{Entry, Journal, Mapping, Payload, State, Target};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::file_transfer::{DistributionGrant, DistributionRequest, FileEntry, FileTransferViewer, LocalFolder, TransferOutcome};
use std::ffi::OsString;
use std::os::windows::ffi::OsStringExt;
use std::path::PathBuf;
use std::sync::Arc;
use tokio::runtime::Handle;
use tokio::sync::{oneshot, watch};
use uuid::Uuid;
use windows::Win32::Foundation::HWND;
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance, CoTaskMemFree};
use windows::Win32::UI::Controls::*;
use windows::Win32::UI::Shell::{
    FILEOPENDIALOGOPTIONS, FOS_ALLOWMULTISELECT, FOS_DONTADDTORECENT, FOS_FILEMUSTEXIST, FOS_FORCEFILESYSTEM, FOS_PATHMUSTEXIST, FOS_PICKFOLDERS,
    FileOpenDialog, IFileOpenDialog, SIGDN_FILESYSPATH,
};
use windows::Win32::UI::WindowsAndMessaging::{IDCANCEL, MB_ICONINFORMATION, MB_OK, MessageBoxW};
use windows::core::{PCWSTR, w};

const APPROVE: i32 = 227;

use quietdesk_desktop_native::journal::Source;
fn button(id: i32, text: PCWSTR) -> TASKDIALOG_BUTTON {
    TASKDIALOG_BUTTON { nButtonID: id, pszButtonText: text }
}

fn pick(owner: HWND, title: PCWSTR, options: FILEOPENDIALOGOPTIONS, multiple: bool) -> Vec<PathBuf> {
    use windows::Win32::UI::Shell::IShellItem;
    fn path(item: IShellItem) -> windows::core::Result<PathBuf> {
        unsafe {
            let value = item.GetDisplayName(SIGDN_FILESYSPATH)?;
            let path = PathBuf::from(OsString::from_wide(value.as_wide()));
            CoTaskMemFree(Some(value.0.cast()));
            Ok(path)
        }
    }

    let result = unsafe {
        (|| -> windows::core::Result<Vec<PathBuf>> {
            let picker: IFileOpenDialog = CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER)?;
            picker.SetOptions(FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST | FOS_DONTADDTORECENT | options)?;
            picker.SetTitle(title)?;
            picker.Show(Some(owner))?;
            if multiple {
                let results = picker.GetResults()?;
                (0..results.GetCount()?).map(|index| path(results.GetItemAt(index)?)).collect()
            } else {
                Ok(vec![path(picker.GetResult()?)?])
            }
        })()
    };
    match result {
        Ok(paths) => paths,
        Err(error) if error.code().0 == 0x8007_04c7_u32 as i32 => Vec::new(),
        Err(error) => {
            message(owner, &failed("打开文件选择对话框")(error).to_string());
            Vec::new()
        }
    }
}

fn pick_folder(owner: HWND, title: PCWSTR) -> Option<(PathBuf, LocalFolder)> {
    let path = pick(owner, title, FOS_PICKFOLDERS, false).pop()?;
    match LocalFolder::open(&path, Arc::new(super::clipboard_storage::WindowsStorage)) {
        Ok(folder) => Some((path, folder)),
        Err(error) => {
            message(owner, &error.to_string());
            None
        }
    }
}

fn pick_sources(owner: HWND, multiple: bool, mapping: Option<&(PathBuf, LocalFolder)>) -> Vec<Source> {
    let mut options = FOS_FILEMUSTEXIST;
    if multiple {
        options |= FOS_ALLOWMULTISELECT;
    }
    let title = if mapping.is_some() { w!("在当前映射目录内选择文件") } else { w!("选择要发送的文件") };
    let paths = pick(owner, title, options, multiple);
    if paths.len() > 1000 {
        message(owner, "一次最多分发 1000 个文件。");
        return Vec::new();
    }
    let sources: Result<Vec<_>> = paths
        .iter()
        .map(|path| {
            let parent = path.parent().ok_or_else(|| DeskError::invalid("无效的本机目录"))?;
            let folder = match mapping {
                Some((root, folder)) if parent == root => folder.clone(),
                Some(_) => return Err(DeskError::invalid("请选择本机映射目录中的文件")),
                None => LocalFolder::open(parent, Arc::new(super::clipboard_storage::WindowsStorage))?,
            };
            let name = path.file_name().and_then(|name| name.to_str()).ok_or_else(|| DeskError::invalid("无效的本机文件名"))?;
            Ok(Source { file: Arc::new(folder.source(name)?), name: name.into(), folder: parent.to_path_buf() })
        })
        .collect();
    match sources {
        Ok(sources) => sources,
        Err(error) => {
            message(owner, &error.to_string());
            Vec::new()
        }
    }
}

fn message(owner: HWND, text: &str) {
    let text = wide(text);
    unsafe { MessageBoxW(Some(owner), PCWSTR(text.as_ptr()), w!("QuietDesk · 文件传输"), MB_OK | MB_ICONINFORMATION) };
}

pub(super) struct IncomingGrant {
    id: Uuid,
    label: String,
    revoke: watch::Sender<()>,
}

pub(super) fn approve(owner: HWND, request: DistributionRequest, peer: Uuid, reply: oneshot::Sender<Option<DistributionGrant>>) -> Option<IncomingGrant> {
    if reply.is_closed() {
        return None;
    }
    let name = safe_label(&request.client_name);
    let details = format!("「{name}」请求分发 {} 个文件。\n来源设备 ID · {peer}", request.item_count);
    let (label, folder) = if let Some((path, folder)) = request.destination {
        let label = format!("接收文件{path}");
        if action(owner, &format!("{details}\n映射目录 · {label}"), &[button(APPROVE, w!("批准到映射目录"))]) != APPROVE {
            return None;
        }
        (label, folder)
    } else {
        if action(owner, &details, &[button(APPROVE, w!("选择接收目录并批准…"))]) != APPROVE || reply.is_closed() {
            return None;
        }
        let (path, folder) = pick_folder(owner, w!("选择此次分发的接收目录"))?;
        (path.display().to_string(), folder)
    };
    let (revoke, revoked) = watch::channel(());
    reply.send(Some(DistributionGrant { folder, revoked })).ok()?;
    Some(IncomingGrant { id: Uuid::new_v4(), label: format!("「{name}」 · {peer} · {label}"), revoke })
}

/// Approves without asking: into the mapped directory, or the default received folder.
pub(super) fn approve_unattended(request: DistributionRequest, peer: Uuid, reply: oneshot::Sender<Option<DistributionGrant>>) -> Option<IncomingGrant> {
    let name = safe_label(&request.client_name);
    let (label, folder) = match request.destination {
        Some((path, folder)) => (format!("接收文件{path}"), folder),
        None => {
            let path = super::clipboard_session::received_files_directory().ok()?;
            std::fs::create_dir_all(&path).ok()?;
            let folder = LocalFolder::open(&path, Arc::new(super::clipboard_storage::WindowsStorage)).ok()?;
            (path.display().to_string(), folder)
        }
    };
    let (revoke, revoked) = watch::channel(());
    reply.send(Some(DistributionGrant { folder, revoked })).ok()?;
    Some(IncomingGrant { id: Uuid::new_v4(), label: format!("「{name}」 · {peer} · {label} · 无人值守"), revoke })
}

fn safe_label(text: &str) -> String {
    text.chars().filter(|character| !character.is_control() && !matches!(character, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')).take(160).collect()
}

fn action(owner: HWND, title: &str, buttons: &[TASKDIALOG_BUTTON]) -> i32 {
    let title = wide(title);
    let config = TASKDIALOGCONFIG {
        cbSize: std::mem::size_of::<TASKDIALOGCONFIG>() as u32,
        hwndParent: owner,
        pszWindowTitle: w!("QuietDesk · 文件分发授权"),
        pszMainInstruction: PCWSTR(title.as_ptr()),
        dwFlags: TDF_ALLOW_DIALOG_CANCELLATION,
        dwCommonButtons: TDCBF_CANCEL_BUTTON,
        cButtons: buttons.len() as u32,
        pButtons: buttons.as_ptr(),
        nDefaultButton: IDCANCEL.0,
        ..Default::default()
    };
    let mut selected = IDCANCEL.0;
    if unsafe { TaskDialogIndirect(&config, Some(&mut selected), None, None) }.is_err() {
        return IDCANCEL.0;
    }
    selected
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::file_transfer::{DownloadTask, TransferAction};

    #[test]
    fn file_center_native_mapped_destination_publishes_verified_bytes() {
        use quietdesk_core::file_transfer::FileTransferHost;
        use quietdesk_core::pairing::PairingKey;
        use quietdesk_core::pairing_approval;
        use quietdesk_core::standalone_host::StandaloneHost;
        use quietdesk_core::tls::{self, Acceptor, CredentialScope};
        use std::fs;
        use std::time::Duration;
        use tokio::net::TcpListener;

        let root = std::env::temp_dir().join(format!("quietdesk-win-file-center-{}", Uuid::new_v4()));
        struct Fixture(PathBuf);
        impl Drop for Fixture {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let _fixture = Fixture(root.clone());
        let local = root.join("local");
        let received = root.join("received");
        fs::create_dir_all(&local).unwrap();
        let source = local.join("fixture.bin");
        let data = vec![0x29; 140_000];
        fs::write(&source, &data).unwrap();
        let storage = Arc::new(super::super::clipboard_storage::WindowsStorage);
        let sender = Uuid::new_v4();
        let host = FileTransferHost::new(&received, storage.clone(), "Fixture", "Windows").unwrap().with_sender_namespace(move |_| Some(sender));
        let folder = LocalFolder::open(&local, storage).unwrap();
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        runtime.block_on(async {
            tokio::time::timeout(Duration::from_secs(20), async {
                let id = Uuid::new_v4();
                let key = PairingKey::generate().unwrap();
                let next_id = Uuid::new_v4();
                let next_key = PairingKey::generate().unwrap();
                let acceptor = Acceptor::new_trusted_scoped(id, &key, CredentialScope::Full).unwrap();
                let next_acceptor = Acceptor::new_trusted_scoped(next_id, &next_key, CredentialScope::Full).unwrap();
                let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
                let port = listener.local_addr().unwrap().port();
                let server = tokio::spawn(async move {
                    let mut standalone = StandaloneHost::new(Some(host));
                    loop {
                        let (mut tcp, _) = listener.accept().await.unwrap();
                        let pairing_approval::Incoming::Trusted(credential) = pairing_approval::classify(&mut tcp).await.unwrap() else {
                            panic!("trusted fixture")
                        };
                        let selected = if credential == id {
                            &acceptor
                        } else {
                            assert_eq!(credential, next_id);
                            &next_acceptor
                        };
                        let (role, stream) = selected.accept_channel(tcp).await.unwrap();
                        standalone.accept(stream, role, credential, || true, |_| oneshot::channel().1);
                    }
                });
                let stream = tls::connect_trusted_files("127.0.0.1", port, id, &key).await.unwrap();
                let mut viewer = FileTransferViewer::connect(stream, "Native fixture").await.unwrap();
                let pause = |offset, _| if offset == 0 { TransferAction::Continue } else { TransferAction::Pause };
                let upload_id = Uuid::new_v4();
                let first = tokio::fs::File::open(&source).await.unwrap();
                assert_eq!(viewer.upload_task(first, "fixture.bin".into(), "/".into(), upload_id, false, pause).await.unwrap(), TransferOutcome::Paused);
                drop(viewer);
                let stream = tls::connect_trusted_files("127.0.0.1", port, next_id, &next_key).await.unwrap();
                let mut viewer = FileTransferViewer::connect(stream, "New authorized fixture").await.unwrap();
                let first_upload_offset = std::cell::Cell::new(None);
                let next = tokio::fs::File::open(&source).await.unwrap();
                assert_eq!(
                    viewer
                        .upload_task(next, "fixture.bin".into(), "/".into(), upload_id, true, |offset, _| {
                            if first_upload_offset.get().is_none() {
                                first_upload_offset.set(Some(offset));
                            }
                            TransferAction::Continue
                        })
                        .await
                        .unwrap(),
                    TransferOutcome::Completed(data.len() as u64)
                );
                assert!(first_upload_offset.get().is_some_and(|offset| offset > 0));
                let source_revision = viewer.list("/".into()).await.unwrap().entries.into_iter().find(|entry| entry.name == "fixture.bin").unwrap();
                let download_id = Uuid::new_v4();
                let task =
                    |folder| DownloadTask::persistent(folder, "verified.bin".into(), download_id, source_revision.size, source_revision.modified_at).unwrap();
                let mut download = task(folder.clone());
                assert_eq!(viewer.download_task("/fixture.bin".into(), &mut download, pause).await.unwrap(), TransferOutcome::Paused);
                assert!(!local.join("verified.bin").exists());
                drop(download);
                drop(viewer);
                let stream = tls::connect_trusted_files("127.0.0.1", port, id, &key).await.unwrap();
                let mut viewer = FileTransferViewer::connect(stream, "Relaunched fixture").await.unwrap();
                let mut download = task(folder);
                let first_offset = std::cell::Cell::new(None);
                let done = viewer
                    .download_task("/fixture.bin".into(), &mut download, |offset, _| {
                        if first_offset.get().is_none() {
                            first_offset.set(Some(offset));
                        }
                        TransferAction::Continue
                    })
                    .await
                    .unwrap();
                assert!(first_offset.get().is_some_and(|offset| offset > 0));
                assert_eq!(done, TransferOutcome::Completed(data.len() as u64));
                assert_eq!(fs::read(local.join("verified.bin")).unwrap(), data);
                assert_eq!(fs::read_dir(local).unwrap().count(), 2);
                server.abort();
            })
            .await
            .unwrap();
        });
    }
}
