use super::*;
use quietdesk_core::file_transfer::{FileTransferHost, FileTransferViewer};
use quietdesk_core::standalone_host::StandaloneHost;
use tokio::time::timeout;

struct Fixture(std::path::PathBuf);
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

enum Step {
    Allow(Uuid),
    End(Uuid),
}

/// The pairing-code listener as `serve_host` runs it, with the session tools' choices arriving as steps.
async fn host(key: &PairingKey, directory: &std::path::Path) -> (u16, mpsc::UnboundedSender<Step>, tokio::task::JoinHandle<()>) {
    let mut direct = DirectFiles::default();
    let acceptor = tls::Acceptor::new_with_files(key, direct.open.clone()).unwrap();
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let files = FileTransferHost::new(directory, Arc::new(crate::win::clipboard_storage::WindowsStorage), "Fixture", "Windows").unwrap();
    let (steps, mut pending) = mpsc::unbounded_channel();
    let server = tokio::spawn(async move {
        let mut host = StandaloneHost::new(Some(files));
        let mut desktop = Vec::new();
        loop {
            tokio::select! {
                step = pending.recv() => match step {
                    Some(Step::Allow(viewer)) => direct.allow(viewer),
                    Some(Step::End(viewer)) => {
                        direct.revoke_for(viewer);
                    }
                    None => return,
                },
                accepted = listener.accept() => {
                    let account = crate::win::account_host::Host::new(Default::default());
                    match open_host_connection(accepted.unwrap().0, Some(acceptor.clone()), None, "Fixture".into(), account, false).await {
                        Ok(HostOpening::DirectFiles(stream)) => direct.serve(&mut host, stream),
                        Ok(HostOpening::Control { stream, .. }) => desktop.push(stream),
                        _ => {}
                    }
                }
            }
        }
    });
    (port, steps, server)
}

#[test]
fn a_choice_made_for_one_viewer_never_opens_files_for_the_next_one() {
    let (shown, successor) = (Uuid::new_v4(), Uuid::new_v4());
    assert_eq!(DirectFiles::approved(Some(shown), Some(shown), |_| true), Some(shown));
    // The viewer the prompt was shown for left while it was open and another took its place.
    assert_eq!(DirectFiles::approved(Some(shown), Some(successor), |_| true), None);
    assert_eq!(DirectFiles::approved(Some(shown), None, |_| true), None);
    assert_eq!(DirectFiles::approved(Some(shown), Some(shown), |_| false), None);
    assert_eq!(DirectFiles::approved(None, Some(shown), |_| true), None);
}

#[tokio::test]
async fn uploads_a_grant_left_unfinished_are_deleted_when_it_ends() {
    use quietdesk_core::file_transfer::{TransferAction, TransferOutcome};
    timeout(Duration::from_secs(30), async {
        let path = std::env::temp_dir().join(format!("quietdesk-direct-files-{}", Uuid::new_v4()));
        let _fixture = Fixture(path.clone());
        let directory = path.join("host");
        std::fs::create_dir_all(&directory).unwrap();
        let unfinished = || std::fs::read_dir(path.join(".quietdesk-upload-staging")).unwrap().count();
        let key = PairingKey::generate().unwrap();
        let (port, steps, server) = host(&key, &directory).await;
        let viewer = Uuid::new_v4();
        steps.send(Step::Allow(viewer)).unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;

        let source = path.join("sample.bin");
        std::fs::write(&source, vec![7; 550_000]).unwrap();
        let pause = |done: u64, _| if done == 0 { TransferAction::Continue } else { TransferAction::Pause };
        // One upload is paused on a channel that then closes, one on a channel that stays open, and one finishes.
        let mut closed = FileTransferViewer::connect(tls::connect_files("127.0.0.1", port, &key).await.unwrap(), "Fixture").await.unwrap();
        let file = tokio::fs::File::open(&source).await.unwrap();
        assert_eq!(closed.upload_task(file, "closed.bin".into(), "/".into(), Uuid::new_v4(), false, pause).await.unwrap(), TransferOutcome::Paused);
        drop(closed);
        let mut open = FileTransferViewer::connect(tls::connect_files("127.0.0.1", port, &key).await.unwrap(), "Fixture").await.unwrap();
        let file = tokio::fs::File::open(&source).await.unwrap();
        assert_eq!(open.upload_task(file, "open.bin".into(), "/".into(), Uuid::new_v4(), false, pause).await.unwrap(), TransferOutcome::Paused);
        assert_eq!(open.upload(&source, "/".into(), |_, _| {}).await.unwrap(), 550_000);
        assert_eq!(unfinished(), 2);

        // The next grant gets another namespace, so nothing could resume or discard these any more.
        steps.send(Step::End(viewer)).unwrap();
        let cleared = async {
            while unfinished() != 0 {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        };
        timeout(Duration::from_secs(5), cleared).await.expect("the ended grant leaves no partial upload behind");
        assert_eq!(std::fs::read(directory.join("sample.bin")).unwrap().len(), 550_000);
        assert!(!directory.join("closed.bin").exists() && !directory.join("open.bin").exists());
        server.abort();
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn a_pairing_code_alone_opens_no_file_channel_until_the_host_allows_it() {
    timeout(Duration::from_secs(30), async {
        let path = std::env::temp_dir().join(format!("quietdesk-direct-files-{}", Uuid::new_v4()));
        let _fixture = Fixture(path.clone());
        let directory = path.join("host");
        std::fs::create_dir_all(&directory).unwrap();
        let key = PairingKey::generate().unwrap();
        let (port, steps, server) = host(&key, &directory).await;
        let (viewer, other) = (Uuid::new_v4(), Uuid::new_v4());

        assert!(tls::connect_files("127.0.0.1", port, &key).await.is_err());
        // A peer that never offers the file channel pairs exactly as before, allowed or not.
        tls::connect("127.0.0.1", port, &key).await.unwrap();
        steps.send(Step::Allow(viewer)).unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        tls::connect("127.0.0.1", port, &key).await.unwrap();

        assert!(tls::connect_files("127.0.0.1", port, &PairingKey::generate().unwrap()).await.is_err());
        let stream = tls::connect_files("127.0.0.1", port, &key).await.unwrap();
        let mut files = FileTransferViewer::connect(stream, "Fixture").await.unwrap();
        assert!(files.list("/../".into()).await.is_err());
        assert!(files.list("/".into()).await.unwrap().entries.is_empty());
        let source = path.join("sample.bin");
        let content: Vec<_> = (0..550_000).map(|index| (index % 251) as u8).collect();
        std::fs::write(&source, &content).unwrap();
        assert_eq!(files.upload(&source, "/".into(), |_, _| {}).await.unwrap(), content.len() as u64);
        assert_eq!(files.list("/".into()).await.unwrap().entries.len(), 1);
        let download = path.join("download.bin");
        assert_eq!(files.download("/sample.bin".into(), &download, |_, _| {}).await.unwrap(), content.len() as u64);
        assert_eq!(openssl::sha::sha256(&std::fs::read(download).unwrap()), openssl::sha::sha256(&content));

        // Another viewer leaving changes nothing; the allowed one leaving closes the channel and turns new ones away.
        steps.send(Step::End(other)).unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(files.list("/".into()).await.is_ok());
        steps.send(Step::End(viewer)).unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(tls::connect_files("127.0.0.1", port, &key).await.is_err());
        assert!(files.list("/".into()).await.is_err());
        server.abort();
    })
    .await
    .unwrap();
}
