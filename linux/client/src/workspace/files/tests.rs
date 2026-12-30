use super::*;
use quietdesk_core::{
    PairingKey, file_transfer::FileTransferHost, invitation::ConnectionInvitation,
    standalone_host::StandaloneHost, tls,
};
use std::sync::atomic::AtomicBool;
use tokio::{
    net::TcpListener,
    time::{sleep, timeout},
};

struct Fixture(PathBuf);
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
async fn idle(center: &mut Center) {
    let inventory = Inventory::offline();
    loop {
        center.tick(&inventory, true, Approval::default());
        assert!(center.error.is_none(), "{:?}", center.error);
        center.refresh_history();
        if center.loading.is_none() && !center.active() && center.reading.is_none() {
            return;
        }
        sleep(Duration::from_millis(2)).await;
    }
}
fn perform(center: &mut Center, op: Operation) -> Ui {
    let worker = Delivery::new(center, None, Approval::default(), true);
    center.perform(op, &[], worker)
}
fn remote(center: &mut Center, action: rpc::FileNav) {
    let directory = center.session.as_ref().unwrap().grid.remote.id().into();
    assert!(
        perform(
            center,
            Operation::BrowseFiles(rpc::FileMove {
                directory,
                side: FileSide::Remote,
                action,
                index: Some(0),
                name: None,
                location: None
            })
        )
        .is_ok()
    );
}
fn selection(center: &Center, side: FileSide) -> rpc::FileSelection {
    let grid = &center.session.as_ref().unwrap().grid;
    let (from, to) = if side == FileSide::Local {
        (&grid.local, &grid.remote)
    } else {
        (&grid.remote, &grid.local)
    };
    rpc::FileSelection {
        side,
        directory: from.id().into(),
        destination: to.id().into(),
        selection: "1".into(),
    }
}
fn select(center: &mut Center, path: &Path) {
    let folder = LocalFolder::local(path).unwrap();
    center.session.as_mut().unwrap().grid.local =
        Pane::local(Location::selected(path.to_owned(), folder)).unwrap();
}
async fn interrupt(center: &mut Center, step: rpc::FileTaskStep) {
    loop {
        let row = center.queue.view().tasks.remove(0);
        if row.transferred.is_some_and(|n| n != "0") {
            assert!(
                perform(
                    center,
                    Operation::FileTask(rpc::FileTaskCommand { id: row.id, step })
                )
                .is_ok()
            );
            return;
        }
        tokio::task::yield_now().await;
    }
}
#[tokio::test]
async fn file_browser_reauthorizes_each_direction_resumes_and_cleans_cancelled_files() {
    tokio::task::LocalSet::new()
        .run_until(async {
            timeout(Duration::from_secs(40), async {
                let dir = std::env::temp_dir()
                    .canonicalize()
                    .unwrap()
                    .join(format!("qd-file-check-{}", token()));
                let _cleanup = Fixture(dir.clone());
                let source = dir.join("send");
                let export = dir.join("export");
                let dest = dir.join("receive");
                fs::create_dir_all(source.join("tree/中文/empty")).unwrap();
                fs::create_dir_all(&dest).unwrap();
                let payload = vec![95u8; 3_456_782];
                fs::write(source.join("tree/中文/example.bin"), &payload).unwrap();
                let key = PairingKey::generate().unwrap();
                let acceptor =
                    tls::Acceptor::new_with_files(&key, Arc::new(AtomicBool::new(true))).unwrap();
                let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
                let port = listener.local_addr().unwrap().port();
                let peer =
                    Peer::paired(ConnectionInvitation::new("127.0.0.1", port, &key).unwrap());
                use quietdesk_core::file_transfer::DistributionGrant;
                let send_to = dir.join("distribution");
                fs::create_dir(&send_to).unwrap();
                let target = LocalFolder::local(&send_to).unwrap();
                let (_source, revoked) = tokio::sync::watch::channel(());
                let service = FileTransferHost::local(&export, "Fixture", "Linux")
                    .unwrap()
                    .with_distribution(move |request| {
                        let (tx, rx) = oneshot::channel();
                        if request.item_count == 1 {
                            let _ = tx.send(Some(DistributionGrant {
                                folder: target.clone(),
                                revoked: revoked.clone(),
                            }));
                        }
                        rx
                    });
                let host = tokio::spawn(async move {
                    let id = Uuid::new_v4();
                    let mut server = StandaloneHost::new(Some(service));
                    while let Ok((tcp, _)) = listener.accept().await {
                        let (role, stream) = acceptor.accept_channel(tcp).await.unwrap();
                        server.accept(stream, role, id, || true, |_| oneshot::channel().1);
                    }
                });
                let mut center = Center::new(dir.clone());
                assert!(
                    center
                        .start(peer.clone(), None, Approval::default(), true)
                        .is_ok()
                );
                idle(&mut center).await;
                select(&mut center, &source);
                remote(&mut center, rpc::FileNav::Enter);
                idle(&mut center).await;
                let stale = selection(&center, FileSide::Local);
                remote(&mut center, rpc::FileNav::Refresh);
                idle(&mut center).await;
                assert!(perform(&mut center, Operation::TransferItems(stale)).is_err());
                let send = selection(&center, FileSide::Local);
                let rows = center
                    .read(
                        &rpc::FileRead {
                            side: FileSide::Local,
                            directory: send.directory.clone(),
                            offset: 0,
                        },
                        true,
                    )
                    .ok()
                    .unwrap();
                assert_eq!(rows.rows[0].name, "tree");
                assert!(perform(&mut center, Operation::TransferItems(send)).is_ok());
                remote(&mut center, rpc::FileNav::Refresh);
                interrupt(&mut center, rpc::FileTaskStep::Pause).await;
                idle(&mut center).await;
                assert!(!export.join("tree/中文/example.bin").exists());
                let row = center
                    .history
                    .as_ref()
                    .unwrap()
                    .tasks
                    .last()
                    .unwrap()
                    .clone();
                assert!(row.state == State::Interrupted);
                let old_target = row.target.clone();
                let resume = || {
                    Operation::FileTarget(rpc::FileFocus {
                        id: row.id.to_string(),
                        step: FileTargetStep::Resume,
                    })
                };
                center.leave();
                idle(&mut center).await;
                assert!(perform(&mut center, resume()).is_err());
                assert!(
                    center
                        .start(peer.clone(), None, Approval::default(), true)
                        .is_ok()
                );
                idle(&mut center).await;
                assert!(center.session.as_ref().unwrap().target == old_target);
                assert!(perform(&mut center, resume()).is_ok());
                center.leave();
                assert!(center.active());
                idle(&mut center).await;
                assert!(export.join("tree/中文/empty").is_dir());
                assert_eq!(
                    fs::read(export.join("tree/中文/example.bin")).unwrap(),
                    payload
                );
                assert!(center.start(peer, None, Approval::default(), true).is_ok());
                idle(&mut center).await;
                remote(&mut center, rpc::FileNav::Enter);
                idle(&mut center).await;
                select(&mut center, &dest);
                let receive = selection(&center, FileSide::Remote);
                assert!(perform(&mut center, Operation::TransferItems(receive.clone())).is_ok());
                interrupt(&mut center, rpc::FileTaskStep::Cancel).await;
                idle(&mut center).await;
                assert!(
                    center.history.as_ref().unwrap().tasks.last().unwrap().state
                        == State::Cancelled
                );
                assert!(fs::read_dir(dest.join("tree/中文")).unwrap().all(|e| {
                    !e.unwrap()
                        .file_name()
                        .to_string_lossy()
                        .ends_with(".qdpart")
                }));
                assert!(perform(&mut center, Operation::TransferItems(receive)).is_ok());
                idle(&mut center).await;
                assert_eq!(
                    fs::read(dest.join("tree/中文/example.bin")).unwrap(),
                    payload
                );
                assert!(dest.join("tree/中文/empty").is_dir());
                let journal = Journal::open_at(&dir).unwrap();
                assert_eq!(
                    journal
                        .tasks
                        .iter()
                        .filter(|t| t.state == State::Completed)
                        .count(),
                    2
                );
                assert!(
                    !fs::read_to_string(dir.join("file-transfer-history.json"))
                        .unwrap()
                        .contains(&key.code())
                );
                drop(journal);
                let root = source.join("tree/中文");
                let item = quietdesk_desktop_native::journal::Source {
                    file: Arc::new(
                        LocalFolder::local(&root)
                            .unwrap()
                            .source("example.bin")
                            .unwrap(),
                    ),
                    name: "example.bin".into(),
                    folder: root,
                };
                let worker = Delivery::new(&center, None, Approval::default(), true);
                let route = center.session.as_ref().unwrap().route.clone();
                assert!(
                    worker
                        .enqueue(
                            &mut center,
                            route.peer.clone(),
                            Some(route),
                            SourceSet::Picked {
                                sources: vec![item],
                                remote: None
                            },
                            "Distribution".into(),
                            true
                        )
                        .is_ok()
                );
                idle(&mut center).await;
                assert_eq!(fs::read(send_to.join("example.bin")).unwrap(), payload);
                let other = Peer::paired(
                    ConnectionInvitation::new("127.0.0.1", port, &PairingKey::generate().unwrap())
                        .unwrap(),
                )
                .open(Tool::Files, Approval::default(), true)
                .await
                .unwrap()
                .binding(None)
                .unwrap();
                assert!(other != old_target);
                host.abort();
            })
            .await
            .unwrap();
        })
        .await;
}
