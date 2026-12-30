use super::*;
use crate::share::{attended::Attended, files::Folder};
use quietdesk_core::{
    account::{AccountCredential, ExchangeResult},
    file_transfer::FileTransferViewer,
    port_mapping::{
        PortMappingState, PortMappingTarget, PortMappingViewer, PortMappingViewerConfig,
    },
    tls,
};
use quietdesk_workspace_protocol::rpc::{PromptChoice as Choice, VisitAnswer, VisitPrompt};
use std::net::SocketAddr;
use tokio::net::TcpStream;

async fn prompt(ui: &Attended) -> VisitPrompt {
    timeout(Duration::from_secs(8), async {
        loop {
            if let Some(approval) = ui.read().prompt.clone() {
                return approval;
            }
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("Missing local tool prompt")
}

async fn obtain(
    ui: &Attended,
    address: SocketAddr,
    client: &Bridge,
    host: Uuid,
    choice: Choice,
) -> AccountCredential {
    let tcp = TcpStream::connect(address).await.unwrap();
    let request = account_exchange::request_account_unattended(tcp, client, host, "");
    let decide = async {
        let p = prompt(ui).await;
        assert!(p.folder.is_some() && p.mapping == Some(true) && p.target.is_none());
        assert!(!ui.answer(VisitAnswer {
            id: p.id.clone(),
            choice: Choice::AllowTarget
        }));
        assert!(ui.answer(VisitAnswer { id: p.id, choice }));
    };
    let (result, ()) = tokio::join!(request, decide);
    let ExchangeResult::Approved { credential, .. } = result.unwrap() else {
        panic!("Expected tool approval");
    };
    assert!(credential.scope == CredentialScope::Full && !credential.persistent);
    credential
}

pub(super) async fn check(
    root: &Path,
    data: &Value,
    ui: &Attended,
    address: SocketAddr,
    host: Uuid,
) {
    let other = root.join("other-device");
    fs::create_dir(&other).unwrap();
    let viewer = login(&other, "host", data).await;
    let shared = root.join("shared");
    fs::create_dir(&shared).unwrap();
    fs::write(shared.join("note.txt"), "fixture").unwrap();
    ui.files()
        .select(Folder::prepare(shared, "Test".into()).unwrap());
    assert!(ui.files().enable());

    let c = obtain(ui, address, &viewer, host, Choice::Files).await;
    let ip = "127.0.0.1";
    let port = address.port();
    if let Ok(mut denied) = tls::connect_trusted(ip, port, c.id, &c.key).await {
        assert!(
            quietdesk_core::viewer::read_initial_hello(&mut denied)
                .await
                .is_err()
        );
    }
    for _ in 0..2 {
        let stream = tls::connect_trusted_files(ip, port, c.id, &c.key)
            .await
            .unwrap();
        let mut file = FileTransferViewer::connect(stream, "Test").await.unwrap();
        assert_eq!(
            file.list("/".into()).await.unwrap().entries[0].name,
            "note.txt"
        );
    }
    let c = obtain(ui, address, &viewer, host, Choice::Mapping).await;
    if let Ok(denied) = tls::connect_trusted_files(ip, port, c.id, &c.key).await {
        assert!(FileTransferViewer::connect(denied, "Test").await.is_err());
    }
    let echo = TcpListener::bind((ip, 0)).await.unwrap();
    let dest = echo.local_addr().unwrap();
    for grant in [false, true] {
        let mapping = PortMappingViewer::start_trusted(
            PortMappingViewerConfig {
                remote_host: ip.into(),
                remote_port: port,
                key: c.key.clone(),
                target: PortMappingTarget::new(ip, dest.port()).unwrap(),
                local_port: 0,
                device_id: None,
                on_state: None,
            },
            c.id,
            c.scope,
        );
        let p = prompt(ui).await;
        assert!(
            p.target == Some(dest.to_string())
                && p.folder.is_none()
                && p.mapping.is_none()
                && !p.allow_input
        );
        assert!(!ui.answer(VisitAnswer {
            id: p.id.clone(),
            choice: Choice::View
        }));
        assert!(ui.answer(VisitAnswer {
            id: p.id,
            choice: if grant {
                Choice::AllowTarget
            } else {
                Choice::Deny
            }
        }));
        timeout(Duration::from_secs(5), async {
            loop {
                match mapping.current_state() {
                    PortMappingState::Listening { .. } => {
                        assert!(grant);
                        break;
                    }
                    PortMappingState::Failed(_) => {
                        assert!(!grant);
                        break;
                    }
                    _ => sleep(Duration::from_millis(20)).await,
                }
            }
        })
        .await
        .unwrap();
        if grant {
            let mut local = TcpStream::connect((ip, mapping.bound_local_port()))
                .await
                .unwrap();
            local.write_all(b"private").await.unwrap();
            let (mut endpoint, _) = echo.accept().await.unwrap();
            let mut msg = [0u8; 7];
            endpoint.read_exact(&mut msg).await.unwrap();
            assert_eq!(&msg, b"private");
            endpoint.write_all(&msg).await.unwrap();
            local.read_exact(&mut msg).await.unwrap();
            assert_eq!(&msg, b"private");
        }
        mapping.stop();
    }
    ui.files().close();
}
