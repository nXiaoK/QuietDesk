use crate::clipboard::storage::PortableStorage;
use crate::file_transfer::{DistributionGrant, FileTransferHost, FileTransferViewer, LocalFolder};
use crate::pairing::PairingKey;
use crate::pairing_approval::{self, Incoming};
use crate::standalone_host::StandaloneHost;
use crate::tls::{self, Acceptor, CredentialScope};
use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::Duration;
use tokio::net::TcpListener;
use tokio::sync::{oneshot, watch};
use uuid::Uuid;

struct Fixture(PathBuf);

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

struct RunningHost(Child);

impl Drop for RunningHost {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[tokio::test]
#[ignore = "requires QUIETDESK_MAC_FILE_FIXTURE compiled from AppChecks/WindowsFileCenterInterop.swift"]
async fn swift_and_rust_exchange_files_and_approve_distribution_in_both_directions() {
    // macOS aliases its temporary directory through /var. Use an ordinary workspace
    // directory so the fixture exercises the same no-symlink policy as a shared folder.
    let work = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../work");
    std::fs::create_dir_all(&work).unwrap();
    let fixture = Fixture(work.canonicalize().unwrap().join(format!("quietdesk-file-interop-{}", Uuid::new_v4())));
    let mac = fixture.0.join("mac");
    let rust = fixture.0.join("rust");
    let approved = fixture.0.join("approved");
    for path in [&mac, &rust, &approved] {
        std::fs::create_dir_all(path).unwrap();
    }
    for root in [&mac, &rust] {
        let folder = root.join("large");
        std::fs::create_dir(&folder).unwrap();
        for index in 0..2100 {
            std::fs::write(folder.join(format!("{}-{index:04}", "row".repeat(36))), []).unwrap();
        }
    }
    std::fs::create_dir(rust.join("mapped")).unwrap();
    let contents: Vec<_> = (0..140_000).map(|index| (index % 251) as u8).collect();
    let source = rust.join("rust-source.bin");
    std::fs::write(&source, &contents).unwrap();

    // Constants identify this isolated loopback fixture only.
    let id = Uuid::new_v4();
    let key = PairingKey::from_bytes([0x55; 32]);
    let swift = std::env::var_os("QUIETDESK_MAC_FILE_FIXTURE").unwrap();
    let command = |mode: &str| {
        let mut command = Command::new(&swift);
        command.args([mode, &id.to_string(), &key.code()]).arg(&mac);
        command
    };
    let mut host = RunningHost(command("host").stdout(Stdio::piped()).spawn().unwrap());
    let mut line = String::new();
    BufReader::new(host.0.stdout.take().unwrap()).read_line(&mut line).unwrap();
    let port = line.trim().parse().unwrap();
    let stream = tls::connect_trusted_files("127.0.0.1", port, id, &key).await.unwrap();
    let mut viewer = FileTransferViewer::connect(stream, "Rust fixture").await.unwrap();
    // Exercise the macOS peer heartbeat while the Windows side has no active operation.
    tokio::time::sleep(Duration::from_millis(1200)).await;
    let roots = viewer.list(String::new()).await.unwrap().entries;
    assert_eq!(roots.len(), 1);
    let remote_folder = &roots[0].path;
    let all = viewer.list(format!("{remote_folder}/large")).await.unwrap();
    assert!(!all.truncated && all.entries.len() == 2100 && all.entries.last().unwrap().name.ends_with("-2099"));
    let tree = viewer.manifest(format!("{remote_folder}/large")).await.unwrap();
    assert_eq!(tree.len(), 2101);
    assert_eq!(viewer.ensure_directory(remote_folder.clone(), "remote".into()).await.unwrap().path, format!("{remote_folder}/remote"));
    viewer.upload(&source, remote_folder.clone(), |_, _| {}).await.unwrap();
    let received = rust.join("rust-download.bin");
    let remote_file = viewer.list(remote_folder.clone()).await.unwrap().entries.into_iter().find(|item| item.name == "rust-source.bin").unwrap();
    viewer.download(remote_file.path, &received, |_, _| {}).await.unwrap();
    assert_eq!(std::fs::read(received).unwrap(), contents);
    drop(viewer);

    let stream = tls::connect_trusted_files("127.0.0.1", port, id, &key).await.unwrap();
    let mut viewer = FileTransferViewer::connect_distribution(stream, "Rust fixture").await.unwrap();
    let destination = viewer.request_distribution(1).await.unwrap();
    let batch = rust.join("rust-distribution.bin");
    std::fs::write(&batch, &contents).unwrap();
    viewer.upload(&batch, destination, |_, _| {}).await.unwrap();
    assert_eq!(std::fs::read(mac.join("rust-distribution.bin")).unwrap(), contents);
    drop(viewer);
    drop(host);

    let acceptor = Acceptor::new_trusted_scoped(id, &key, CredentialScope::Full).unwrap();
    let folder = LocalFolder::open(&approved, Arc::new(PortableStorage)).unwrap();
    let (keep_approval, revoked) = watch::channel(());
    let host = FileTransferHost::local(&rust, "Rust fixture", "Windows").unwrap().with_distribution(move |_| {
        let (reply, decision) = oneshot::channel();
        assert!(reply.send(Some(DistributionGrant { folder: folder.clone(), revoked: revoked.clone() })).is_ok());
        decision
    });
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port().to_string();
    let worker = tokio::spawn(async move {
        let mut standalone = StandaloneHost::new(Some(host));
        loop {
            let (mut tcp, _) = listener.accept().await.unwrap();
            assert!(matches!(pairing_approval::classify(&mut tcp).await.unwrap(), Incoming::Trusted(peer) if peer == id));
            let (role, stream) = acceptor.accept_channel(tcp).await.unwrap();
            standalone.accept(stream, role, id, || true, |_| oneshot::channel().1);
        }
    });
    let mut viewer = command("viewer");
    viewer.arg(port);
    let status = tokio::task::spawn_blocking(move || viewer.status().unwrap()).await.unwrap();
    assert!(status.success());
    assert_eq!(std::fs::read(rust.join("mac-upload.bin")).unwrap(), contents);
    assert_eq!(std::fs::read(rust.join("mapped/mac-distribution.bin")).unwrap(), contents);
    assert_eq!(std::fs::read_dir(approved).unwrap().count(), 0);
    drop(keep_approval);
    worker.abort();
}
