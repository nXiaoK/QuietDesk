//! Windows file center. Browsing, transfer and journal ownership are separate:
//! a transfer holds a route and a folder, never the live directory grids.
use super::{
    Account, Arc, DeskError, Entry, FileEntry, FileTransferViewer, HWND, Handle, IncomingGrant, Journal, LocalFolder, Mapping, Membership, PathBuf, Payload,
    Result, Source, State, Target, ToolRoute, TransferOutcome, Uuid, ViewerTarget, pick_folder, pick_sources, w,
};
use crate::win::account::{DeviceStatus, Snapshot};
use crate::win::clipboard_storage::WindowsStorage;
use crate::win::localization::english;
use crate::win::ui::desktop::panels::t;
use quietdesk_core::traffic::Tool;
use quietdesk_desktop_native::browser::{Browser, Location, Pane};
use quietdesk_workspace_protocol::{
    rpc,
    rpc::{Failure, FileSide, FileStep, FileTargetStep},
};
use std::sync::mpsc::{Receiver, TryRecvError, channel};
use tokio::task::AbortHandle;

mod actions;
#[cfg(test)]
mod jobs;
mod projection;
mod transfers;
use quietdesk_desktop_native::queue::{Job, Operation, Queue};

type UiResult<T = ()> = std::result::Result<T, Failure>;

struct Session {
    id: Uuid,
    route: ToolRoute,
    target: Target,
    title: String,
    grid: Browser,
}

enum Loaded {
    Open(Box<Session>),
    Pane(FileSide, Box<Pane>),
}

struct Loading {
    side: Option<FileSide>,
    reply: Receiver<Result<Loaded>>,
    abort: AbortHandle,
}

impl Drop for Loading {
    fn drop(&mut self) {
        self.abort.abort();
    }
}

#[derive(Default)]
pub(in crate::win) struct Center {
    session: Option<Session>,
    loading: Option<Loading>,
    queue: Queue,
    error: Option<String>,
    status: Option<String>,
    member: Option<Membership>,
    history_page: usize,
    history: Option<Journal>,
    reading: Option<Receiver<Result<Journal>>>,
    reload: bool,
}

impl Center {
    pub(in crate::win) fn leave(&mut self) {
        self.session = None;
        self.loading = None;
        self.error = None;
        self.status = None;
        self.history = None;
        self.reading = None;
        self.history_page = 0;
        self.reload = true;
    }

    fn load<F: Future<Output = Result<Loaded>> + Send + 'static>(&mut self, runtime: &Handle, side: Option<FileSide>, task: F) -> UiResult {
        if self.loading.is_some() {
            return Err("busy".into());
        }
        let (sender, reply) = channel();
        let abort = runtime
            .spawn(async move {
                let _ = sender.send(task.await);
            })
            .abort_handle();
        self.loading = Some(Loading { side, reply, abort });
        self.error = None;
        self.status = None;
        Ok(())
    }

    pub(in crate::win) fn transferring(&self) -> bool {
        self.queue.active()
    }

    pub(in crate::win) fn poll(&mut self) {
        if let Some(outcome) = self.queue.poll() {
            self.reading = None;
            self.reload = true;
            match outcome {
                Ok(value) => {
                    self.status = Some(
                        match value {
                            TransferOutcome::Completed(_) => t("传输完成", "Transfer complete"),
                            TransferOutcome::Cancelled => t("已取消", "Cancelled"),
                            TransferOutcome::Paused => t("已暂停，可在传输记录中继续。", "Paused. Resume from transfer history."),
                        }
                        .into(),
                    )
                }
                Err(error) => self.error = Some(error.to_string()),
            }
        }
        if let Some(rx) = &self.reading {
            match rx.try_recv() {
                Err(TryRecvError::Empty) => {}
                Ok(Ok(history)) => {
                    self.history = Some(history);
                    self.reading = None;
                }
                _ => {
                    self.error = Some(t("读取传输历史失败。", "Could not read transfer history.").into());
                    self.reading = None;
                }
            }
        }
        let Some(task) = &self.loading else { return };
        match task.reply.try_recv() {
            Err(TryRecvError::Empty) => return,
            Err(TryRecvError::Disconnected) => self.error = Some(t("浏览已中断", "Folder loading interrupted").into()),
            Ok(Err(error)) => self.error = Some(error.to_string()),
            Ok(Ok(Loaded::Open(session))) => self.session = Some(*session),
            Ok(Ok(Loaded::Pane(side, pane))) => {
                if let Some(session) = &mut self.session {
                    match side {
                        FileSide::Local => session.grid.local = *pane,
                        FileSide::Remote => session.grid.remote = *pane,
                    }
                }
            }
        }
        self.loading = None;
    }

    pub(in crate::win) fn synchronize(&mut self, account: Option<&Account>) -> Option<Arc<Snapshot>> {
        self.poll();
        let state = account.and_then(Account::current_snapshot);
        let member = state.as_ref().and_then(|state| state.membership());
        if self.member != member {
            if self.member.is_some() {
                self.leave();
                self.queue.revoke()
            }
            self.member = member;
            self.reload = true;
        }
        if self.session.as_ref().is_some_and(|s| !s.target.visible(self.member.as_ref()) || !s.route.active()) {
            self.session = None;
            self.loading = None;
            self.error = Some(t("文件会话已结束，请重新选择设备。", "The file session ended. Choose a device again.").into());
        }
        state
    }

    fn refresh_history(&mut self) {
        if self.reading.is_some() || !self.reload || self.queue.active() {
            return;
        }
        self.reload = false;
        let (tx, rx) = channel();
        self.reading = Some(rx);
        if std::thread::Builder::new()
            .name("quietdesk-file-history".into())
            .spawn(move || {
                let path = crate::win::settings::data_directory().join("file-transfer-history.json");
                let _ = tx.send(Journal::load(path));
            })
            .is_err()
        {
            self.reading = None;
            self.error = Some(t("读取传输历史失败。", "Cannot load history.").into());
        }
    }

    pub(in crate::win) fn browse(&mut self, runtime: &Handle, target: ViewerTarget, title: String) -> std::result::Result<(), &'static str> {
        self.start(runtime, title, async move { Ok(ToolRoute::account(target.open_account_tools(Tool::Files).await?)) }).map_err(|_| "busy")
    }

    pub(in crate::win) fn paired(&mut self, runtime: &Handle, title: String, endpoint: crate::win::tool_route::Paired) -> UiResult {
        self.start(runtime, title, endpoint.open())
    }

    fn start(&mut self, runtime: &Handle, title: String, opening: impl Future<Output = Result<ToolRoute>> + Send + 'static) -> UiResult {
        self.poll();
        self.load(runtime, None, async move {
            let route = opening.await?;
            let target = route.file_history_target().ok_or_else(ended)?;
            let listing = tokio::select! {
                biased;
                ()=route.closed()=>return Err(ended()),
                list=async{client(&route).await?.list(String::new()).await}=>list?,
            };
            Ok(Loaded::Open(Box::new(Session {
                id: Uuid::new_v4(),
                route,
                target,
                title,
                grid: Browser { local: Pane::empty(), remote: Pane::remote(listing) },
            })))
        })
    }

    pub(in crate::win) fn read(&mut self, account: Option<Account>, query: &rpc::FileRead) -> UiResult<rpc::FileBlock> {
        self.synchronize(account.as_ref());
        self.session.as_ref().ok_or("stale")?.grid.read(query, english())
    }
}

fn ended() -> DeskError {
    DeskError::invalid(t("文件授权已结束", "File authorization ended."))
}
async fn client(route: &ToolRoute) -> Result<FileTransferViewer> {
    FileTransferViewer::connect(route.connect_files().await?, &crate::win::app::computer_name()).await
}

#[cfg(test)]
mod tests;
