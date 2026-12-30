use crate::account_viewer::{self, FileRoute};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::file_transfer::{FileEntry, FileListing, FileTransferViewer};
use quietdesk_core::traffic::TrafficQuote;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::{mpsc, oneshot};
use tokio::task::AbortHandle;
use uuid::Uuid;

const MAX_OPEN: usize = 8;
static NEXT: AtomicU64 = AtomicU64::new(1);
static SESSIONS: std::sync::LazyLock<Mutex<HashMap<u64, Session>>> =
    std::sync::LazyLock::new(|| Mutex::new(HashMap::new()));

struct Session {
    command: mpsc::Sender<Operation>,
    state: Arc<Mutex<Status>>,
    task: AbortHandle,
}

impl Drop for Session {
    fn drop(&mut self) {
        self.task.abort();
    }
}

pub(crate) struct Status {
    pending: Option<oneshot::Sender<(bool, bool)>>,
    sizes: HashMap<String, u64>,
    revision: u64,
    committed: Option<(u64, u64)>,
    cancel: bool,
    update: Update,
}

impl Status {
    fn publish(&mut self, update: Update) {
        self.revision += 1;
        if let Update::UploadCommitted { bytes } = update {
            self.committed = Some((self.revision, bytes));
        }
        self.update = update;
    }

    // A quick refresh can replace UploadCommitted before the next UI poll.
    fn committed_since(&self, since: u64) -> Option<u64> {
        self.committed
            .filter(|(at, _)| *at > since)
            .map(|(_, bytes)| bytes)
    }

    fn progress(&mut self, update: Update) -> bool {
        self.publish(update);
        self.cancel
    }
}

#[derive(Serialize)]
#[serde(tag = "status", rename_all = "camelCase")]
enum Update {
    Confirm {
        quote: Box<TrafficQuote>,
    },
    Connecting,
    Listing {
        path: String,
        parent: Option<String>,
        entries: Vec<FileEntry>,
        truncated: bool,
    },
    Uploading {
        bytes: u64,
        total: u64,
    },
    UploadCommitted {
        bytes: u64,
    },
    Cancelled,
    Downloading {
        bytes: u64,
        total: u64,
    },
    Downloaded {
        bytes: u64,
    },
    Failed {
        error: String,
    },
}

fn publish(state: &Mutex<Status>, update: Update) {
    state.lock().unwrap().publish(update);
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum Command {
    Approve {
        handle: u64,
        revision: u64,
        accepted: bool,
        second: bool,
    },
    Open {
        peer: Uuid,
    },
    State {
        handle: u64,
        since: u64,
    },
    Operate {
        handle: u64,
        operation: Operation,
    },
    Cancel {
        handle: u64,
    },
    Close {
        handle: u64,
    },
}

#[derive(Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
enum Operation {
    List { path: String },
    Upload { source: PathBuf, directory: String },
    Download { path: String, destination: PathBuf },
}

pub fn execute(input: &str) -> String {
    let Ok(command) = serde_json::from_str(input) else {
        return json!({ "ok": false, "error": "文件传输命令无效" }).to_string();
    };
    let mut sessions = SESSIONS.lock().unwrap();
    match command {
        Command::Approve {
            handle,
            revision,
            accepted,
            second,
        } => {
            let ok = sessions.get(&handle).is_some_and(|session| {
                let mut status = session.state.lock().unwrap();
                status.revision == revision
                    && status
                        .pending
                        .take()
                        .is_some_and(|sender| sender.send((accepted, second)).is_ok())
            });
            json!({"ok":ok}).to_string()
        }
        Command::Open { peer } if sessions.len() < MAX_OPEN => {
            let handle = NEXT.fetch_add(1, Ordering::Relaxed);
            let (command, next) = mpsc::channel(1);
            let state = Arc::new(Mutex::new(Status {
                pending: None,
                sizes: HashMap::new(),
                revision: 1,
                committed: None,
                cancel: false,
                update: Update::Connecting,
            }));
            let output = state.clone();
            let task = crate::RUNTIME.spawn(async move {
                if let Err(error) = run(peer, next, &output).await {
                    let mut snapshot = output.lock().unwrap();
                    let error = match snapshot.update {
                        Update::UploadCommitted { .. } => {
                            format!("上传已完成，但无法刷新目录。{error}")
                        }
                        Update::Uploading { .. } => format!("无法确认上传结果。{error}"),
                        _ => error.to_string(),
                    };
                    snapshot.publish(Update::Failed { error });
                }
            });
            sessions.insert(
                handle,
                Session {
                    command,
                    state,
                    task: task.abort_handle(),
                },
            );
            json!({ "ok": true, "handle": handle }).to_string()
        }
        Command::Open { .. } => json!({ "ok": false, "error": "文件连接过多" }).to_string(),
        Command::Close { handle } => {
            sessions.remove(&handle);
            json!({ "ok": true }).to_string()
        }
        Command::State { handle, since } => {
            if let Some(session) = sessions.get(&handle) {
                let state = session.state.lock().unwrap();
                if state.revision == since {
                    return json!({ "ok": true, "revision": since }).to_string();
                }
                json!({ "ok": true, "revision": state.revision, "update": state.update,
                    "committedBytes": state.committed_since(since) })
                .to_string()
            } else {
                json!({ "ok": false, "error": "文件连接已关闭" }).to_string()
            }
        }
        Command::Cancel { handle } => {
            if let Some(session) = sessions.get(&handle) {
                let mut status = session.state.lock().unwrap();
                status.cancel = true;
                if let Some(sender) = status.pending.take() {
                    let _ = sender.send((false, false));
                }
                return json!({ "ok": true }).to_string();
            }
            json!({ "ok": false }).to_string()
        }
        Command::Operate { handle, operation } => {
            let queued = sessions.get(&handle).is_some_and(|session| {
                let mut status = session.state.lock().unwrap();
                if session.command.try_send(operation).is_err() {
                    return false;
                }
                status.cancel = false;
                true
            });
            json!({ "ok": queued }).to_string()
        }
    }
}

pub(crate) async fn confirm(updates: &Mutex<Status>, quote: TrafficQuote) -> Result<(bool, bool)> {
    let (tx, rx) = oneshot::channel();
    {
        let mut state = updates.lock().unwrap();
        if state.cancel || state.pending.is_some() {
            return Ok((false, false));
        }
        state.pending = Some(tx);
        state.publish(Update::Confirm {
            quote: Box::new(quote),
        });
    }
    match tokio::time::timeout(std::time::Duration::from_secs(90), rx).await {
        Ok(Ok(answer)) => Ok(answer),
        _ => {
            updates.lock().unwrap().pending = None;
            Ok((false, false))
        }
    }
}

async fn confirm_transfer(
    route: &FileRoute,
    updates: &Mutex<Status>,
    size: Option<u64>,
) -> Result<bool> {
    if let Some(q) = route.quote(size).await? {
        let required = q.second;
        let (approved, again) = confirm(updates, q).await?;
        if !approved || required && !again {
            publish(updates, Update::Cancelled);
            return Ok(false);
        }
    }
    Ok(true)
}

async fn run(
    peer: Uuid,
    commands: mpsc::Receiver<Operation>,
    updates: &Mutex<Status>,
) -> Result<()> {
    let route = account_viewer::files(peer, updates).await?;
    tokio::select! {
        biased;
        _ = route.invalidated() => Err(DeskError::invalid("账号权限或文件连接已到期")),
        result = operate(&route, commands, updates) => result,
    }
}

async fn operate(
    route: &FileRoute,
    mut commands: mpsc::Receiver<Operation>,
    updates: &Mutex<Status>,
) -> Result<()> {
    let stream = route.connect().await?;
    let mut viewer = FileTransferViewer::connect(stream, "QuietDesk Android").await?;
    let listing = viewer.list(String::new()).await?;
    publish_listing(updates, listing);
    while let Some(operation) = commands.recv().await {
        match operation {
            Operation::List { path } => publish_listing(updates, viewer.list(path).await?),
            Operation::Upload { source, directory } => {
                let size = tokio::fs::metadata(&source).await?.len();
                if !confirm_transfer(route, updates, Some(size)).await? {
                    continue;
                }
                let sent = viewer
                    .upload_cancellable(&source, directory.clone(), |bytes, total| {
                        updates
                            .lock()
                            .unwrap()
                            .progress(Update::Uploading { bytes, total })
                    })
                    .await?;
                if let Some(bytes) = sent {
                    publish(updates, Update::UploadCommitted { bytes });
                    publish_listing(updates, viewer.list(directory).await?);
                } else {
                    publish(updates, Update::Cancelled);
                }
            }
            Operation::Download { path, destination } => {
                let size = updates.lock().unwrap().sizes.get(&path).copied();
                if !confirm_transfer(route, updates, size).await? {
                    continue;
                }
                let received = viewer
                    .download_cancellable(path, &destination, |bytes, total| {
                        updates
                            .lock()
                            .unwrap()
                            .progress(Update::Downloading { bytes, total })
                    })
                    .await?;
                publish(
                    updates,
                    match received {
                        Some(bytes) => Update::Downloaded { bytes },
                        None => Update::Cancelled,
                    },
                );
            }
        }
    }
    Ok(())
}

fn publish_listing(state: &Mutex<Status>, listing: FileListing) {
    state.lock().unwrap().sizes = listing
        .entries
        .iter()
        .map(|entry| (entry.path.clone(), entry.size))
        .collect();
    publish(
        state,
        Update::Listing {
            path: listing.path,
            parent: listing.parent,
            entries: listing.entries,
            truncated: listing.truncated,
        },
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn upload_ack_survives_refresh_failure_once() {
        let mut status = Status {
            pending: None,
            sizes: HashMap::new(),
            revision: 1,
            committed: None,
            cancel: false,
            update: Update::Connecting,
        };
        status.publish(Update::UploadCommitted { bytes: 0 });
        status.publish(Update::Failed {
            error: "refresh".into(),
        });
        assert_eq!(status.committed_since(1), Some(0));
        assert_eq!(status.committed_since(2), None);
        status.cancel = true;
        assert!(status.progress(Update::Uploading { bytes: 1, total: 4 }));
        status.publish(Update::Cancelled);
        assert_eq!(status.committed_since(3), None);
    }
}
