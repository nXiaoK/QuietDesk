//! Browser generations are ephemeral. A transfer owns its folder, route
//! and approval, so switching panes or pages cannot redirect it.
use super::{
    tools::{Peer, Route},
    *,
};
use quietdesk_core::{
    error::{DeskError, Result as CoreResult},
    file_transfer::{FileTransferViewer, LocalFolder, TransferOutcome},
    traffic::Tool,
};
use quietdesk_desktop_native::{
    browser::{Browser, Location, Pane},
    journal::{self, Binding, Payload, State},
    queue::{Job, Operation as Progress, Queue},
    spending::Approval,
    transfer::disk,
};
use rpc::{FileSide, FileStep, FileTargetStep, Operation};
use std::path::Path;
use tokio::{runtime::Handle, sync::oneshot, task::AbortHandle};
use wire::files::HISTORY_PAGE;
mod actions;
pub(super) mod picker;
mod transfer;
mod view;
use transfer::{Delivery, SourceSet};

#[derive(Clone, serde::Serialize, serde::Deserialize, PartialEq)]
pub(super) enum Identity {
    Account {
        owner: Owner,
        target: Uuid,
        cutoff: i64,
    },
    Paired {
        owner: Option<Owner>,
        tag: [u8; 32],
    },
}
impl Binding for Identity {
    fn folder(path: &Path) -> CoreResult<LocalFolder> {
        LocalFolder::local(path)
    }
}
impl Identity {
    fn visible(&self, owner: Option<&Owner>) -> bool {
        match self {
            Self::Account { owner: member, .. } => Some(member) == owner,
            Self::Paired { owner: member, .. } => member.as_ref() == owner,
        }
    }
}
type Journal = journal::Journal<Identity>;
type Record = journal::Entry<Identity>;
type Ui<T = ()> = Result<T, Failure>;

fn ended() -> DeskError {
    DeskError::invalid("File session ended")
}
fn message(en: bool, zh: &str, english: &str) -> String {
    if en { english } else { zh }.into()
}

async fn client(route: &Route) -> CoreResult<FileTransferViewer> {
    FileTransferViewer::connect(route.stream(Tool::Files).await?, &computer()).await
}

struct Session {
    id: String,
    route: Route,
    target: Identity,
    grid: Browser,
}

enum Loaded {
    Session(Box<Session>),
    Pane(FileSide, Box<Pane>),
    Changed,
    Cancelled,
    Picked(actions::Picked),
}
struct Loading {
    side: Option<FileSide>,
    abort: AbortHandle,
    peer: Option<Peer>,
    receiver: oneshot::Receiver<CoreResult<Loaded>>,
}
impl Drop for Loading {
    fn drop(&mut self) {
        self.abort.abort()
    }
}
struct Guard {
    job: Uuid,
    peer: Peer,
    route: Option<Route>,
    _active: oneshot::Sender<()>,
}
#[derive(Default)]
pub(super) struct Center {
    directory: PathBuf,
    session: Option<Session>,
    loading: Option<Loading>,
    queue: Queue,
    guards: Vec<Guard>,
    history: Option<Journal>,
    reading: Option<oneshot::Receiver<CoreResult<Journal>>>,
    history_page: usize,
    status: Option<String>,
    error: Option<String>,
    reload: bool,
}
impl Center {
    pub fn new(directory: PathBuf) -> Self {
        Self {
            directory,
            reload: true,
            ..Default::default()
        }
    }
    pub fn active(&self) -> bool {
        self.queue.active()
    }
    pub fn leave(&mut self) {
        self.loading = None;
        self.session = None;
        self.history = None;
        self.reading = None;
        self.history_page = 0;
        self.status = None;
        self.error = None;
        self.reload = true;
    }
    pub fn revoke(&mut self) {
        self.leave();
        self.queue.revoke();
        self.guards.clear();
    }
    pub fn read(&self, input: &rpc::FileRead, en: bool) -> Ui<rpc::FileBlock> {
        self.session.as_ref().ok_or("stale")?.grid.read(input, en)
    }
    fn refresh_history(&mut self) {
        if !self.reload || self.reading.is_some() || self.active() {
            return;
        }
        self.reload = false;
        let file = self.directory.join("file-transfer-history.json");
        let (tx, rx) = oneshot::channel();
        self.reading = Some(rx);
        tokio::task::spawn_blocking(move || {
            let _ = tx.send(Journal::load(file));
        });
    }
    fn load(
        &mut self,
        peer: Option<Peer>,
        side: Option<FileSide>,
        work: impl Future<Output = CoreResult<Loaded>> + 'static,
    ) -> Ui {
        if self.loading.is_some() {
            return Err("busy".into());
        }
        let (tx, receiver) = oneshot::channel();
        let abort = tokio::task::spawn_local(async move {
            let _ = tx.send(work.await);
        })
        .abort_handle();
        self.loading = Some(Loading {
            side,
            peer,
            receiver,
            abort,
        });
        self.status = None;
        self.error = None;
        Ok(())
    }
    fn start(&mut self, peer: Peer, owner: Option<Owner>, approval: Approval, en: bool) -> Ui {
        if self.session.is_some() {
            return Err("busy".into());
        }
        self.load(Some(peer.clone()), None, async move {
            let route = peer.open(Tool::Files, approval, en).await?;
            let target = route.binding(owner.as_ref())?;
            let remote = Pane::remote(client(&route).await?.list(String::new()).await?);
            let local = disk(|| {
                let path = preferences::downloads().map_err(|_| ended())?;
                Pane::local(Location::selected(path.clone(), LocalFolder::local(&path)?))
            })
            .await
            .unwrap_or_else(|_| Pane::empty());
            Ok(Loaded::Session(Box::new(Session {
                id: token(),
                route,
                target,
                grid: Browser { local, remote },
            })))
        })
    }
    pub fn tick(&mut self, inventory: &Inventory, en: bool, approval: Approval) {
        use oneshot::error::TryRecvError::Empty;
        self.guards.retain(|job| {
            self.queue.contains(job.job)
                && job.peer.valid(inventory)
                && job
                    .route
                    .as_ref()
                    .is_none_or(|route| route.valid(inventory))
        });
        if self.session.as_ref().is_some_and(|s| {
            !s.route.valid(inventory) || !s.target.visible(inventory.context.owner.as_ref())
        }) || self
            .loading
            .as_ref()
            .and_then(|l| l.peer.as_ref())
            .is_some_and(|p| !p.valid(inventory))
        {
            self.leave();
            self.error = Some(message(
                en,
                "文件授权已失效，请重新选择设备。",
                "File access expired. Select a device again.",
            ));
        }
        if let Some(result) = self.queue.poll() {
            self.reading = None;
            self.reload = true;
            match result {
                Ok(v) => {
                    self.status = Some(match v {
                        TransferOutcome::Completed(_) => {
                            message(en, "传输完成", "Transfer complete")
                        }
                        TransferOutcome::Cancelled => message(en, "已取消", "Cancelled"),
                        TransferOutcome::Paused => message(
                            en,
                            "已暂停，可从传输记录继续。",
                            "Paused. Resume from transfer history.",
                        ),
                    })
                }
                Err(e) => self.error = Some(transfer::describe(e, en)),
            }
        }
        if let Some(rx) = &mut self.reading {
            match rx.try_recv() {
                Err(Empty) => {}
                value => {
                    self.reading = None;
                    match value {
                        Ok(Ok(h)) => self.history = Some(h),
                        _ => {
                            self.error = Some(message(
                                en,
                                "读取文件传输记录失败。",
                                "Cannot read file history.",
                            ))
                        }
                    }
                }
            }
        }
        let Some(loading) = &mut self.loading else {
            return;
        };
        let result = match loading.receiver.try_recv() {
            Err(Empty) => return,
            Ok(r) => r,
            Err(_) => Err(ended()),
        };
        self.loading = None;
        match result {
            Ok(Loaded::Session(s))
                if s.route.valid(inventory)
                    && s.target.visible(inventory.context.owner.as_ref()) =>
            {
                self.session = Some(*s)
            }
            Ok(Loaded::Session(_)) => {
                self.error = Some(message(en, "授权已过期", "Authorization expired."))
            }
            Ok(Loaded::Pane(side, pane)) => {
                if let Some(s) = &mut self.session {
                    match side {
                        FileSide::Local => s.grid.local = *pane,
                        FileSide::Remote => s.grid.remote = *pane,
                    }
                }
                self.reload = true;
            }
            Ok(Loaded::Picked(input)) => {
                if self.picked(input, inventory, approval, en).is_err() {
                    self.error = Some(message(
                        en,
                        "文件队列已满或设备已变化。",
                        "The queue is full or a device changed.",
                    ));
                }
            }
            Ok(Loaded::Changed) => {
                self.reading = None;
                self.reload = true;
                self.history = None;
            }
            Ok(Loaded::Cancelled) => {}
            Err(e) => self.error = Some(transfer::describe(e, en)),
        }
    }
}

impl Desk {
    pub fn browse_files(&mut self, peer: Peer) -> Ui {
        self.open(Page::Files);
        self.files.start(
            peer,
            self.account.context.owner.clone(),
            self.spend.clone(),
            self.prefs.english(),
        )
    }
    pub fn peer_files(&mut self, id: &str) -> Ui {
        let peer = self
            .tool_peers()
            .into_iter()
            .find(|p| p.id == id)
            .ok_or("stale")?;
        self.browse_files(peer)
    }
}
#[cfg(test)]
mod tests;
