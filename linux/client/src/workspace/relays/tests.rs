use super::*;
use quietdesk_core::tls;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    time::{sleep, timeout},
};

fn change(action: RelayStep, id: Option<String>) -> Operation {
    Operation::ChangeRelay(rpc::RelayChange { action, id })
}
fn address(target: &str) -> Operation {
    Operation::SetRelayAddress(rpc::RelayAddress {
        name: "Fixture".into(),
        address: target.into(),
    })
}
fn store(value: &str) -> Operation {
    Operation::StoreRelay(rpc::RelaySecret {
        access: value.into(),
    })
}

#[test]
fn changing_an_endpoint_or_trust_setting_never_reuses_a_secret() {
    let target = "tls://example.invalid:443";
    let access = "ab".repeat(32);
    let pin = "bc".repeat(32);
    let source = Node::parse(token(), "Test".into(), target, &access, Some(&pin)).unwrap();
    let mut controller = Relays {
        offline: true,
        editor: Some(Editor::new(Some(source.clone()))),
        ..Default::default()
    };
    assert!(
        controller
            .change_editor(address("tls://other.invalid:444"), true)
            .is_ok()
    );
    assert!(controller.change_editor(store(""), true).is_err());
    assert!(
        controller
            .change_editor(change(RelayStep::ReturnToAddress, None), true)
            .is_ok()
    );
    assert!(controller.change_editor(address(target), true).is_ok());
    assert!(
        controller
            .change_editor(change(RelayStep::SystemTrust, None), true)
            .is_ok()
    );
    assert!(controller.change_editor(store(""), true).is_err());
    assert!(controller.change_editor(store(&access), true).is_ok());
    assert!(controller.changed);
    assert!(
        !serde_json::to_string(&controller.view(false, true))
            .unwrap()
            .contains(&access)
    );
    controller.leave();
    assert!(controller.draft.is_empty());
    let mut inv = Inventory::offline();
    inv.context.owner = Some(Owner {
        server: "https://example.invalid".into(),
        account: token(),
        device: Uuid::new_v4(),
    });
    inv.state = json!({"phase":"loggedIn","relayConfigs":[{"id":"first","address":target,"accessKey":access,"name":"Synced"}]});
    controller.update(&inv);
    assert!(!controller.view(false, true).manual_dial);
    assert_eq!(controller.available().len(), 1);
    assert!(controller.available()[0].id == "first");
    controller.update(&Inventory::offline());
    assert!(controller.available().is_empty());
}
#[tokio::test]
#[ignore = "requires a local isolated Go relay and temporary credentials"]
async fn offline_relay_registration_certificate_gate_pairing_and_shutdown() {
    tokio::task::LocalSet::new()
        .run_until(async {
            timeout(Duration::from_secs(30), async {
                let dir = PathBuf::from(std::env::var("QUIETDESK_ISOLATED_RELAY").unwrap());
                let access = fs::read_to_string(dir.join("access.txt")).unwrap();
                let endpoint = "tls://127.0.0.1:56564";
                let mut config = Relays {
                    offline: true,
                    editor: Some(Editor::new(None)),
                    ..Default::default()
                };
                assert!(config.change_editor(address(endpoint), true).is_ok());
                assert!(
                    config
                        .change_editor(change(RelayStep::FetchCertificate, None), true)
                        .is_ok()
                );
                while config.editor.as_ref().unwrap().view.fetching {
                    sleep(Duration::from_millis(10)).await;
                    assert!(config.poll(true).is_none());
                }
                let pin = config
                    .editor
                    .as_ref()
                    .unwrap()
                    .view
                    .candidate
                    .clone()
                    .unwrap();
                let expected = quietdesk_core::relay::RelayNodeCertificate::from_bytes(
                    &fs::read(dir.join("test.pem")).unwrap(),
                )
                .unwrap();
                assert!(pin == expected.fingerprint_sha256().replace(':', ""));
                assert!(
                    config
                        .change_editor(
                            change(RelayStep::AcceptCertificate, Some("wrong".into())),
                            true
                        )
                        .is_err()
                );
                assert!(config.change_editor(store(&access), true).is_err());
                assert!(
                    config
                        .change_editor(
                            change(RelayStep::AcceptCertificate, Some(pin.clone())),
                            true
                        )
                        .is_ok()
                );
                assert!(config.change_editor(store(&access), true).is_ok());
                assert!(config.settings(&dir, None, false).is_ok());
                let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
                let port = listener.local_addr().unwrap().port();
                config.reconcile(Some(port));
                assert!(config.live.is_empty());
                assert!(config.settings(&dir, Some(true), false).is_ok());
                let mut config = Relays::load(&dir);
                config.offline = true;
                let identity = config.current().unwrap().id;
                let node = config.available()[0].clone();
                let mut wrong = node.clone();
                wrong.pin = Some("a5".repeat(32));
                assert!(wrong.inspect(None).await.is_err());
                config.reconcile(Some(port));
                while !matches!(config.live[0].host.status(), RelayHostStatus::Online) {
                    sleep(Duration::from_millis(30)).await;
                }
                let check = node.inspect(Some(identity)).await.unwrap();
                assert!(check.device_online == Some(true) && check.latency_ms > 0.);
                let key = PairingKey::generate().unwrap();
                let accept = tls::Acceptor::new(&key).unwrap();
                let files=tls::Acceptor::new_with_files(&key,Arc::new(std::sync::atomic::AtomicBool::new(true))).unwrap();
                let echo = tokio::spawn(async move {
                    let (tcp, addr) = listener.accept().await.unwrap();
                    assert!(addr.ip().is_loopback());
                    let mut stream = accept.accept(tcp).await.unwrap();
                    let mut message = [0u8; 12];
                    stream.read_exact(&mut message).await.unwrap();
                    stream.write_all(&message).await.unwrap();
                    stream.shutdown().await.unwrap();
                    let (tcp,_)=listener.accept().await.unwrap();
                    let (kind,mut stream)=files.accept_channel(tcp).await.unwrap();
                    assert_eq!(kind,tls::ChannelRole::Files);
                    stream.write_all(b"test files").await.unwrap();
                    stream.shutdown().await.unwrap();
                });
                let field = rpc::RelayConnect {
                    id: None,
                    address: Some(endpoint.into()),
                    access: Some(access),
                    fingerprint: Some(pin),
                    code: key.code(),
                    device: identity.to_string(),
                    view_only: true,
                };
                let (Endpoint::Relay { node, id, code, .. }, _) =
                    dial(None, field, true).ok().unwrap()
                else {
                    unreachable!()
                };
                let (tcp, lease) = node.connect(id).await.unwrap();
                let mut conn = tls::connect_on(tcp, &PairingKey::parse(&code).unwrap())
                    .await
                    .unwrap();
                conn.write_all(b"private test").await.unwrap();
                let mut bytes = [0; 12];
                conn.read_exact(&mut bytes).await.unwrap();
                assert_eq!(&bytes, b"private test");
                drop(conn);
                drop(lease);
                let owner=Owner{server:"https://example.invalid".into(),account:token(),device:Uuid::new_v4()};
                let file=tools::Peer::synced(owner.clone(),node.clone(),id,key);
                let mut inventory=Inventory::offline();
                inventory.context.owner=Some(owner);
                inventory.state=json!({"relayConfigs":[{"id":node.id,"name":node.name,"address":node.address,"certSHA256":node.pin,"accessKey":fs::read_to_string(dir.join("access.txt")).unwrap().trim()}]});
                assert!(file.valid(&inventory));
                use quietdesk_core::traffic::Tool;
                let lease=file.open(Tool::Files,Default::default(),true).await.unwrap();
                assert!(lease.binding(inventory.context.owner.as_ref()).is_ok());
                assert!(lease.binding(None).is_err());
                let mut stream=lease.stream(Tool::Files).await.unwrap();
                let mut msg=[0u8;10];
                stream.read_exact(&mut msg).await.unwrap();
                assert_eq!(&msg,b"test files");
                echo.await.unwrap();
                inventory.state["relayConfigs"]=json!([]);
                assert!(!lease.valid(&inventory));
                drop(stream);
                drop(lease);
                config.reconcile(None);
                assert!(config.live.is_empty());
                while node.inspect(Some(identity)).await.unwrap().device_online != Some(false) {
                    sleep(Duration::from_millis(50)).await;
                }
            })
            .await
            .unwrap()
        })
        .await;
}
