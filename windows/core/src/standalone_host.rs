use crate::file_transfer::FileTransferHost;
use crate::port_mapping::{PortMappingTarget, host::PortMappingHost};
use crate::tls::{ChannelRole, SecureStream};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::time::Duration;
use tokio::sync::oneshot;
use tokio::task::JoinSet;
use uuid::Uuid;

pub struct StandaloneHost {
    mapping: Arc<PortMappingHost>,
    files: Option<Arc<FileTransferHost>>,
    connections: JoinSet<()>,
}

struct ChannelLifetime(Arc<AtomicBool>);

impl Drop for ChannelLifetime {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::file_transfer::FileTransferViewer;
    use crate::pairing::PairingKey;
    use crate::pairing_approval::{Incoming, classify};
    use crate::port_mapping::{PortMappingState, PortMappingViewer, PortMappingViewerConfig};
    use crate::tls::{self, Acceptor, CredentialScope};
    use std::sync::atomic::{AtomicBool, Ordering};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};
    use tokio::time::timeout;

    #[tokio::test]
    async fn full_only_standalone_files_and_exact_approved_mapping() {
        timeout(Duration::from_secs(20), async {
            let path = std::env::temp_dir().join(format!("quietdesk-files-{}", Uuid::new_v4()));
            let host_dir = path.join("host");
            std::fs::create_dir_all(&host_dir).unwrap();
            std::os::unix::fs::symlink(&path, host_dir.join("outside")).unwrap();
            struct Fixture(std::path::PathBuf);
            impl Drop for Fixture {
                fn drop(&mut self) {
                    let _ = std::fs::remove_dir_all(&self.0);
                }
            }
            let _fixture = Fixture(path.clone());
            let full = Uuid::new_v4();
            let desktop = Uuid::new_v4();
            let key = PairingKey::generate().unwrap();
            let full_acceptor = Acceptor::new_trusted_scoped(full, &key, CredentialScope::Full).unwrap();
            let desktop_acceptor = Acceptor::new_trusted(desktop, &key).unwrap();
            let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let echo = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
            let target = PortMappingTarget::new("127.0.0.1", echo.local_addr().unwrap().port()).unwrap();
            let fixture_echo = tokio::spawn(async move {
                let (mut stream, _) = echo.accept().await.unwrap();
                let (mut read, mut write) = stream.split();
                tokio::io::copy(&mut read, &mut write).await.unwrap();
            });
            let approved = target.clone();
            let live = Arc::new(AtomicBool::new(true));
            let host_live = live.clone();
            let server = tokio::spawn(async move {
                let mut host = StandaloneHost::new(Some(FileTransferHost::local(&host_dir, "Fixture", "Test").unwrap()));
                loop {
                    let (mut tcp, _) = listener.accept().await.unwrap();
                    let Ok(Incoming::Trusted(id)) = classify(&mut tcp).await else {
                        continue;
                    };
                    let acceptor = match id {
                        value if value == full => &full_acceptor,
                        value if value == desktop => &desktop_acceptor,
                        _ => continue,
                    };
                    if let Ok((role, stream)) = acceptor.accept_channel(tcp).await {
                        let (approved, live) = (approved.clone(), host_live.clone());
                        host.accept(
                            stream,
                            role,
                            id,
                            move || live.load(Ordering::Acquire),
                            move |request| {
                                let (reply, decision) = oneshot::channel();
                                reply.send(request == approved).unwrap();
                                decision
                            },
                        );
                    }
                }
            });
            assert!(tls::connect_trusted_files("127.0.0.1", port, desktop, &key).await.is_err());
            assert!(tls::connect_trusted_port_mapping("127.0.0.1", port, desktop, &key, CredentialScope::Full).await.is_err());
            let stream = tls::connect_trusted_files("127.0.0.1", port, full, &key).await.unwrap();
            let mut files = FileTransferViewer::connect(stream, "Fixture").await.unwrap();
            assert!(files.list("/../".into()).await.is_err());
            assert!(files.list("/outside".into()).await.is_err());
            assert!(files.list("/".into()).await.unwrap().entries.is_empty());
            let source = path.join("sample.bin");
            let content: Vec<_> = (0..550_000).map(|index| (index % 251) as u8).collect();
            std::fs::write(&source, &content).unwrap();
            assert_eq!(files.upload_cancellable(&source, "/".into(), |done, _| done > 0).await.unwrap(), None);
            assert!(files.list("/".into()).await.unwrap().entries.is_empty());
            assert_eq!(files.upload(&source, "/".into(), |_, _| {}).await.unwrap(), content.len() as u64);
            let download = path.join("download.bin");
            assert_eq!(files.download_cancellable("/sample.bin".into(), &download, |done, _| done > 0).await.unwrap(), None);
            assert!(!download.exists());
            assert!(!std::fs::read_dir(&path).unwrap().flatten().any(|item| item.path().extension().is_some_and(|ext| ext == "qdpart")));
            assert_eq!(files.download("/sample.bin".into(), &download, |_, _| {}).await.unwrap(), content.len() as u64);
            assert_eq!(openssl::sha::sha256(&std::fs::read(download).unwrap()), openssl::sha::sha256(&content));
            let mapping = |target| {
                PortMappingViewer::start_trusted(
                    PortMappingViewerConfig {
                        remote_host: "127.0.0.1".into(),
                        remote_port: port,
                        target,
                        key: key.clone(),
                        local_port: 0,
                        device_id: None,
                        on_state: None,
                    },
                    full,
                    CredentialScope::Full,
                )
            };
            let denied = mapping(PortMappingTarget::new("127.0.0.1", if target.port() == 1 { 2 } else { 1 }).unwrap());
            wait_for(|| matches!(denied.current_state(), PortMappingState::Failed(_))).await;
            let allowed = mapping(target);
            wait_for(|| matches!(allowed.current_state(), PortMappingState::Listening { .. })).await;
            let mut pipe = TcpStream::connect(("127.0.0.1", allowed.bound_local_port())).await.unwrap();
            pipe.write_all(b"approved loopback only").await.unwrap();
            let mut result = [0; 22];
            pipe.read_exact(&mut result).await.unwrap();
            assert_eq!(&result, b"approved loopback only");
            live.store(false, Ordering::Release);
            let mut byte = [0; 1];
            assert_eq!(pipe.read(&mut byte).await.unwrap(), 0);
            assert!(files.list("/".into()).await.is_err());
            server.abort();
            fixture_echo.abort();
        })
        .await
        .unwrap();
    }

    async fn wait_for(condition: impl Fn() -> bool) {
        while !condition() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }
}

impl StandaloneHost {
    pub fn new(files: Option<FileTransferHost>) -> Self {
        Self { mapping: Arc::default(), files: files.map(Arc::new), connections: JoinSet::new() }
    }

    /// See [`FileTransferHost::temporary_uploads`]; `None` when this host serves no files.
    pub fn temporary_uploads(&self, credential: Uuid) -> Option<Arc<crate::file_transfer::TemporaryUploads>> {
        self.files.as_ref().map(|files| files.temporary_uploads(credential))
    }

    pub fn accept(
        &mut self,
        stream: SecureStream,
        role: ChannelRole,
        credential: Uuid,
        valid: impl Fn() -> bool + Send + Sync + 'static,
        approve: impl FnOnce(PortMappingTarget) -> oneshot::Receiver<bool> + Send + 'static,
    ) {
        while self.connections.try_join_next().is_some() {}
        if self.connections.len() >= 56 || !valid() {
            return;
        }
        let mapping = self.mapping.clone();
        let files = self.files.clone();
        self.connections.spawn(async move {
            let lifetime = ChannelLifetime(Arc::new(AtomicBool::new(true)));
            let alive = lifetime.0.clone();
            let permission: crate::file_transfer::Permission = Arc::new(move || alive.load(Ordering::Acquire) && valid());
            let service = async {
                match role {
                    ChannelRole::Mapping => {
                        let _ = mapping.serve(stream, credential, approve).await;
                    }
                    ChannelRole::Files => {
                        if let Some(files) = files {
                            let _ = files.serve(stream, credential, permission.clone()).await;
                        }
                    }
                    _ => {}
                }
            };
            let invalidated = async {
                while permission() {
                    tokio::time::sleep(Duration::from_millis(500)).await;
                }
            };
            tokio::select! { biased; () = invalidated => {}, () = service => {} }
        });
    }
}
