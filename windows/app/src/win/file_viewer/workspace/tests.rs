use super::*;
use crate::win::tool_route::Paired;
use quietdesk_core::{file_transfer::FileTransferHost, pairing::PairingKey, standalone_host::StandaloneHost, tls};
use std::fs;
use std::sync::atomic::AtomicBool;
use std::time::Duration;
use tokio::net::TcpListener;

async fn idle(center: &mut Center) {
    while center.loading.is_some() || center.transferring() {
        tokio::time::sleep(Duration::from_millis(5)).await;
        center.poll();
    }
    assert!(center.error.is_none(), "{:?}", center.error);
}

fn command(center: &mut Center, operation: rpc::Operation) {
    if let Err(error) = center.perform(HWND::default(), &Handle::current(), None, &mut vec![], operation) {
        panic!("file operation failed: {}", error.code)
    }
}

fn select(center: &mut Center, path: PathBuf) {
    let folder = LocalFolder::open(&path, Arc::new(WindowsStorage)).unwrap();
    assert!(center.select_folder(&Handle::current(), Location::selected(path, folder)).is_ok());
}

fn move_remote(center: &mut Center, action: rpc::FileNav, index: Option<usize>) {
    let directory = center.session.as_ref().unwrap().grid.remote.id().to_owned();
    command(center, rpc::Operation::BrowseFiles(rpc::FileMove { directory, side: FileSide::Remote, action, index, location: None, name: None }));
}

fn transfer(center: &mut Center, side: FileSide) {
    let grid = &center.session.as_ref().unwrap().grid;
    let directory = grid.pane(side).id().to_owned();
    let destination = grid.pane(if side == FileSide::Local { FileSide::Remote } else { FileSide::Local }).id().to_owned();
    command(center, rpc::Operation::TransferItems(rpc::FileSelection { side, directory, destination, selection: "1".into() }))
}

#[tokio::test]
#[ignore = "requires a disposable Windows profile and a loopback test network"]
async fn windows_file_center_pairs_streams_folders_both_ways_and_preserves_grids() {
    assert_eq!(std::env::var("QUIETDESK_ISOLATED_FILE_CHECK").as_deref(), Ok("1"));
    tokio::time::timeout(Duration::from_secs(60), async {
        let root = std::env::temp_dir().join(format!("qd-windows-{}", Uuid::new_v4()));
        struct Fixture(PathBuf);
        impl Drop for Fixture {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let _cleanup = Fixture(root.clone());
        let export = root.join("export");
        let local = root.join("local");
        let downloads = root.join("downloads");
        fs::create_dir_all(local.join("folder/child/empty")).unwrap();
        fs::create_dir_all(&downloads).unwrap();
        let original = vec![0x3b; 300_123];
        fs::write(local.join("folder/child/example.bin"), &original).unwrap();
        let key = PairingKey::generate().unwrap();
        let acceptor = tls::Acceptor::new_with_files(&key, Arc::new(AtomicBool::new(true))).unwrap();
        let host = FileTransferHost::new(&export, Arc::new(WindowsStorage), "Fixture", "Windows").unwrap();
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let worker = tokio::spawn(async move {
            let mut host = StandaloneHost::new(Some(host));
            let id = Uuid::new_v4();
            loop {
                let (tcp, _) = listener.accept().await.unwrap();
                let (role, stream) = acceptor.accept_channel(tcp).await.unwrap();
                host.accept(stream, role, id, || true, |_| tokio::sync::oneshot::channel().1);
            }
        });
        let mut center = Center::default();
        let target = Paired::direct("127.0.0.1".into(), port, key).unwrap();
        assert!(center.paired(&Handle::current(), "loopback".into(), target).is_ok());
        idle(&mut center).await;
        move_remote(&mut center, rpc::FileNav::Enter, Some(0));
        idle(&mut center).await;
        select(&mut center, local);
        idle(&mut center).await;
        transfer(&mut center, FileSide::Local);
        let active = center.view(None, &[]);
        assert!(active.session.is_some_and(|s| s.remote.is_some() && s.local.is_some()) && active.queue.count == 1);
        // A live directory request is independent of the in-flight upload.
        move_remote(&mut center, rpc::FileNav::Refresh, None);
        idle(&mut center).await;
        assert_eq!(fs::read(export.join("folder/child/example.bin")).unwrap(), original);
        assert!(export.join("folder/child/empty").is_dir());
        move_remote(&mut center, rpc::FileNav::Refresh, None);
        idle(&mut center).await;
        select(&mut center, downloads.clone());
        idle(&mut center).await;
        transfer(&mut center, FileSide::Remote);
        idle(&mut center).await;
        assert_eq!(fs::read(downloads.join("folder/child/example.bin")).unwrap(), original);
        assert!(downloads.join("folder/child/empty").is_dir());
        let target = center.session.as_ref().unwrap().target.clone();
        let journal = super::super::history::open().unwrap();
        assert_eq!(journal.tasks.iter().filter(|entry| entry.target == target && entry.state == State::Completed).count(), 2);
        worker.abort();
    })
    .await
    .unwrap();
}
