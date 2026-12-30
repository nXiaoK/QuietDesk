//! A file service is opened explicitly for one attended sharing cycle.
//! The webview never supplies a path. Old connections use a separate
//! grant so stopping and immediately reopening cannot revive them.
use super::*;
use quietdesk_core::{
    file_transfer::{
        DistributionGrant, DistributionRequest, FileTransferHost, LocalFolder, TemporaryUploads,
    },
    messages::device_display_name,
    standalone_host::StandaloneHost,
    tls::ChannelRole,
};
use quietdesk_workspace_protocol::rpc::{FileRecord, FileService, FileTargetStep as Step};
use std::path::PathBuf;
use tokio::sync::oneshot;
use uuid::Uuid;

struct Request {
    detail: DistributionRequest,
    reply: oneshot::Sender<Option<DistributionGrant>>,
}
enum Answer {
    Pending(oneshot::Sender<Option<DistributionGrant>>),
    Accepted(watch::Sender<()>),
}
struct Item {
    id: String,
    name: String,
    count: usize,
    destination: String,
    folder: LocalFolder,
    answer: Answer,
}
impl Item {
    fn live(&self) -> bool {
        match &self.answer {
            Answer::Pending(tx) => !tx.is_closed(),
            Answer::Accepted(tx) => tx.receiver_count() > 0,
        }
    }
}

pub(crate) struct Folder {
    path: PathBuf,
    selected: LocalFolder,
    backend: FileTransferHost,
    requests: mpsc::Receiver<Request>,
}
impl Folder {
    pub fn prepare(path: PathBuf, computer: String) -> quietdesk_core::error::Result<Self> {
        let selected = LocalFolder::local(&path)?;
        let (tx, requests) = mpsc::channel(16);
        let backend =
            FileTransferHost::local(&path, &computer, "Linux")?.with_distribution(move |detail| {
                let (reply, rx) = oneshot::channel();
                let _ = tx.try_send(Request { detail, reply });
                rx
            });
        Ok(Self {
            path,
            selected,
            backend,
            requests,
        })
    }
}

type Authorized = Arc<dyn Fn() -> bool + Send + Sync>;
struct AccountUploads {
    _cleanup: Arc<TemporaryUploads>,
    valid: Authorized,
}
struct Export {
    accounts: std::collections::HashMap<Uuid, AccountUploads>,
    id: Uuid,
    live: Arc<AtomicBool>,
    host: StandaloneHost,
    _uploads: Option<Arc<TemporaryUploads>>,
    path: PathBuf,
    selected: LocalFolder,
    requests: mpsc::Receiver<Request>,
    items: Vec<Item>,
}
impl Drop for Export {
    fn drop(&mut self) {
        self.live.store(false, Ordering::Release);
    }
}

#[derive(Default)]
pub(crate) struct Files {
    pub(super) open: Arc<AtomicBool>,
    prepared: Option<Folder>,
    export: Option<Export>,
}
impl Files {
    pub fn select(&mut self, folder: Folder) {
        self.close();
        self.prepared = Some(folder);
    }
    pub fn close(&mut self) {
        self.open.store(false, Ordering::Release);
        self.export = None;
        self.prepared = None;
    }
    pub fn enable(&mut self) -> bool {
        let Some(folder) = self.prepared.take() else {
            return false;
        };
        self.close();
        let id = Uuid::new_v4();
        let host = StandaloneHost::new(Some(folder.backend));
        let uploads = host.temporary_uploads(id);
        self.export = Some(Export {
            accounts: Default::default(),
            id,
            live: Arc::new(AtomicBool::new(true)),
            host,
            _uploads: uploads,
            path: folder.path,
            selected: folder.selected,
            requests: folder.requests,
            items: vec![],
        });
        self.open.store(true, Ordering::Release);
        true
    }
    pub(super) fn generation(&self) -> Option<Uuid> {
        self.export.as_ref().map(|e| e.id)
    }
    pub(super) fn serve(&mut self, generation: Option<Uuid>, stream: tls::SecureStream) {
        let Some(export) = self.export.as_mut().filter(|e| Some(e.id) == generation) else {
            return;
        };
        let live = export.live.clone();
        export.host.accept(
            stream,
            ChannelRole::Files,
            export.id,
            move || live.load(Ordering::Acquire),
            |_| oneshot::channel().1,
        )
    }
    pub(super) fn account(
        &mut self,
        generation: Uuid,
        stream: tls::SecureStream,
        id: Uuid,
        valid: Authorized,
    ) {
        let Some(export) = self.export.as_mut().filter(|e| e.id == generation) else {
            return;
        };
        export.accounts.retain(|_, g| (g.valid)());
        if let std::collections::hash_map::Entry::Vacant(slot) = export.accounts.entry(id) {
            let Some(cleanup) = export.host.temporary_uploads(id) else {
                return;
            };
            slot.insert(AccountUploads {
                _cleanup: cleanup,
                valid: valid.clone(),
            });
        }
        let live = export.live.clone();
        export.host.accept(
            stream,
            ChannelRole::Files,
            id,
            move || live.load(Ordering::Acquire) && valid(),
            |_| oneshot::channel().1,
        );
    }
    pub fn view(&self, en: bool) -> FileService {
        let path = self
            .export
            .as_ref()
            .map(|e| &e.path)
            .or_else(|| self.prepared.as_ref().map(|f| &f.path));
        let enabled = self.export.is_some();
        let status = match (en, enabled) {
            (true, true) => "On for this sharing session",
            (true, false) => "Off",
            (false, true) => "仅本轮共享有效",
            (false, false) => "已关闭",
        };
        FileService {
            enabled,
            accepting: false,
            limited: true,
            folder: path.map(|p| p.display().to_string()),
            status: status.into(),
        }
    }
    pub fn poll(&mut self) -> bool {
        let Some(export) = &mut self.export else {
            return false;
        };
        export.items.retain(Item::live);
        let mut changed = false;
        while let Ok(Request { detail, reply }) = export.requests.try_recv() {
            if reply.is_closed() || export.items.len() >= 16 {
                continue;
            }
            let (destination, folder) = detail
                .destination
                .unwrap_or_else(|| ("/".into(), export.selected.clone()));
            export.items.push(Item {
                id: Uuid::new_v4().to_string(),
                name: device_display_name(&detail.client_name),
                count: detail.item_count,
                destination,
                folder,
                answer: Answer::Pending(reply),
            });
            changed = true;
        }
        changed
    }
    pub fn approvals(&self, en: bool, can_grant: bool) -> Vec<FileRecord> {
        let Some(export) = &self.export else {
            return vec![];
        };
        export
            .items
            .iter()
            .filter(|e| e.live())
            .map(|e| {
                let steps = match &e.answer {
                    Answer::Pending(_) if can_grant => vec![Step::Approve, Step::Deny],
                    Answer::Pending(_) => vec![Step::Deny],
                    Answer::Accepted(_) => vec![Step::Revoke],
                };
                let path = format!("{}{}", export.path.display(), e.destination);
                let detail = if en {
                    format!("{} items · {}", e.count, path)
                } else {
                    format!("{} 个项目 · {}", e.count, path)
                };
                FileRecord {
                    id: e.id.clone(),
                    name: e.name.clone(),
                    detail,
                    steps,
                }
            })
            .collect()
    }
    pub fn answer(&mut self, id: &str, step: Step, can_grant: bool) -> bool {
        let Some(export) = &mut self.export else {
            return false;
        };
        let Some(i) = export.items.iter().position(|e| e.id == id && e.live()) else {
            return false;
        };
        if !matches!(
            (&export.items[i].answer, step),
            (Answer::Pending(_), Step::Approve | Step::Deny) | (Answer::Accepted(_), Step::Revoke)
        ) || (step == Step::Approve && !can_grant)
        {
            return false;
        }
        let mut item = export.items.remove(i);
        if let Answer::Pending(tx) = item.answer {
            if step == Step::Deny {
                return tx.send(None).is_ok();
            }
            let (stop, revoked) = watch::channel(());
            if tx
                .send(Some(DistributionGrant {
                    folder: item.folder.clone(),
                    revoked,
                }))
                .is_err()
            {
                return false;
            }
            item.answer = Answer::Accepted(stop);
            export.items.push(item);
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::file_transfer::FileTransferViewer;
    #[tokio::test]
    async fn folder_scope_approvals_and_generation_are_tied_to_this_share() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let address = listener.local_addr().unwrap();
        let ui = Attended::new(address, false, false);
        let key = PairingKey::generate().unwrap();
        let accept =
            Arc::new(tls::Acceptor::new_with_files(&key, ui.read().files.open.clone()).unwrap());
        ui.listening(&key, "");
        let root = std::env::temp_dir().join(Uuid::new_v4().to_string());
        let path = root.join("shared");
        std::fs::create_dir_all(&path).unwrap();
        std::fs::write(path.join("offered"), "transfer").unwrap();
        std::os::unix::fs::symlink(&root, path.join("outside")).unwrap();
        let service = access::accept(&listener, &accept, &ui, &key, false, &|| None);
        let client = async {
            let dial = || tls::connect_files("127.0.0.1", address.port(), &key);
            assert!(dial().await.is_err());
            let open = || {
                ui.files()
                    .select(Folder::prepare(path.clone(), "Test".into()).unwrap());
                assert!(!ui.files().view(true).enabled);
                assert!(ui.files().enable());
                ui.files().generation().unwrap()
            };
            let first = open();
            let mut client = FileTransferViewer::connect(dial().await.unwrap(), "Test")
                .await
                .unwrap();
            assert!(client.list("/outside".into()).await.is_err());
            assert_eq!(client.list("/".into()).await.unwrap().entries.len(), 1);
            for allow in [false, true] {
                let mut pending =
                    FileTransferViewer::connect_distribution(dial().await.unwrap(), "Sender")
                        .await
                        .unwrap();
                let result = pending.request_distribution(2);
                let respond = async {
                    while !ui.files().poll() {
                        time::sleep(TICK).await;
                    }
                    let offer = ui.files().approvals(true, true).pop().unwrap();
                    assert_eq!(offer.name, "Sender");
                    assert!(!ui.files().answer(&offer.id, Step::Approve, false));
                    assert!(ui.files().answer(
                        &offer.id,
                        if allow { Step::Approve } else { Step::Deny },
                        true
                    ));
                    assert!(!ui.files().answer(&offer.id, Step::Approve, true));
                    offer.id
                };
                let (outcome, id) = tokio::join!(result, respond);
                assert_eq!(outcome.is_ok(), allow);
                if allow {
                    assert!(ui.files().answer(&id, Step::Revoke, true));
                }
            }
            ui.files().close();
            assert!(client.list("/".into()).await.is_err());
            assert!(dial().await.is_err());
            assert_ne!(first, open());
            ui.stop();
            assert!(ui.files().generation().is_none());
        };
        let (served, ()) = time::timeout(Duration::from_secs(12), async {
            tokio::join!(service, client)
        })
        .await
        .unwrap();
        assert!(served.unwrap().is_none());
        std::fs::remove_dir_all(root).unwrap();
    }
}
