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
        fingerprint: None,
    })
}

#[test]
fn changing_an_endpoint_or_trust_setting_never_reuses_a_secret() {
    let target = "tls://example.invalid:443";
    let access = "ab".repeat(32);
    let pin = "bc".repeat(32);
    let source = Node::parse(token(), "Test".into(), target, &access, Some(&pin)).unwrap();
    let mut controller = Relays {
        editor: Some(Editor::new(Some(source.clone()), false)),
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
    assert!(controller.view(false, true).manual_dial);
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
                                editor: Some(Editor::new(None,false)),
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
                assert!(config.settings(&dir, None, false,false).is_ok());
                let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
                let port = listener.local_addr().unwrap().port();
                config.reconcile(Some(port));
                assert!(config.live.is_empty());
                assert!(config.settings(&dir, Some(true), false,false).is_ok());
                let mut config = Relays::load(&dir);
                config.enter();
                let identity = config.identity(false).unwrap().id;
                let node = config.settings.local[0].clone();
                // Same raw ID and endpoint, but the account owns a different key and trust.
                let mut inventory=Inventory::offline();
                inventory.context.owner=Some(Owner {server:"https://desk.xiaok.eu.org".into(),account:token(),device:Uuid::new_v4()});
                inventory.state=json!({"phase":"loggedIn","relayConfigs":[{"id":node.id,"name":"Cloud","address":node.address,"accessKey":"1a".repeat(32),"certSHA256":"b2".repeat(32)}]});
                config.update(&inventory);
                let page=config.view(false,true);
                assert!(page.editable && page.enabled && page.synced_enabled==Some(false));
                assert!(page.nodes.len()==2 && page.nodes[0].id!=page.nodes[1].id);
                assert!(config.probe(Some(&page.nodes[0].id)).is_ok());
                while config.pending.is_some(){sleep(Duration::from_millis(20)).await; assert!(config.poll(true).is_none());}
                assert!(config.probe(Some(&page.nodes[1].id)).is_ok());
                while config.pending.is_some(){sleep(Duration::from_millis(20)).await; config.poll(true);}
                let measured=config.view(false,true);
                assert_eq!(measured.nodes[0].failures,0);
                assert_eq!(measured.nodes[1].failures,1);
                let mut wrong = node.clone();
                wrong.pin = Some("a5".repeat(32));
                assert!(wrong.inspect(None).await.is_err());
                config.reconcile(Some(port));
                while !matches!(config.live[0].host.status(), RelayHostStatus::Online) {
                    sleep(Duration::from_millis(30)).await;
                }
                assert_eq!(config.live.len(),1);
                config.update(&Inventory::offline());
                config.reconcile(Some(port));
                assert_eq!(config.live.len(),1);
                assert!(config.live[0].identity==identity && matches!(config.live[0].host.status(),RelayHostStatus::Online));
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

#[test]
fn signed_in_local_edits_persist_without_modifying_account_routes() {
    let dir = std::env::temp_dir().join(token());
    fs::create_dir(&dir).unwrap();
    let mut config = Relays::load(&dir);
    let mut inventory = Inventory::offline();
    inventory.context.owner = Some(Owner {
        server: "https://desk.xiaok.eu.org".into(),
        account: token(),
        device: Uuid::new_v4(),
    });
    inventory.state = json!({"phase":"loggedIn","relayConfigs":[{"id":"remote","name":"Cloud","address":"tls://relay.invalid:443","accessKey":"ab".repeat(32)}]});
    config.update(&inventory);
    config.enter();
    let access = "12".repeat(32);
    assert!(
        modify(
            &mut config.draft,
            &mut config.editor,
            RelayStep::Add,
            None,
            false,
            true
        )
        .is_ok()
    );
    assert!(
        config
            .change_editor(address("tls://relay.invalid:443"), true)
            .is_ok()
    );
    assert!(config.change_editor(store(&access), true).is_ok());
    assert!(config.settings(&dir, None, false, false).is_ok());
    assert!(config.settings(&dir, Some(true), false, true).is_ok());
    let page = config.view(false, false);
    assert!(!page.enabled && page.synced_enabled == Some(true) && page.local_id != page.synced_id);
    assert!(config.settings(&dir, Some(true), false, false).is_ok());
    assert!(config.view(false, false).enabled);
    let local = &page.nodes[0].id;
    let target = |node: Node, synced| Endpoint::Relay {
        node: Box::new(node),
        id: Uuid::new_v4(),
        code: String::new(),
        synced,
    };
    let node = config.settings.local[0].clone();
    assert!(config.saved_local_target(&target(node.clone(), false)));
    assert!(!config.saved_local_target(&target(node.clone(), true)));
    let mut one_time = node;
    one_time.id = token();
    assert!(!config.saved_local_target(&target(one_time, false)));
    assert!(config.view(true, false).locked && !config.view(true, false).can_toggle);
    assert!(
        modify(
            &mut config.draft,
            &mut config.editor,
            RelayStep::Remove,
            Some(&page.nodes[1].id),
            false,
            true
        )
        .is_err()
    );
    assert!(
        modify(
            &mut config.draft,
            &mut config.editor,
            RelayStep::Toggle,
            Some(local),
            false,
            true
        )
        .is_ok()
    );
    assert!(config.settings(&dir, None, false, false).is_ok());
    assert!(!config.view(false, false).enabled);
    // Simulate an old settings file with registration still on for disabled rows.
    let mut legacy = config.settings.clone();
    legacy
        .identities
        .iter_mut()
        .find(|id| id.account.is_none())
        .unwrap()
        .enabled = true;
    private::save(&dir, FILE, &legacy).unwrap();
    let mut config = Relays::load(&dir);
    config.enter();
    config.update(&inventory);
    let page = config.view(false, false);
    assert!(!page.enabled && !page.can_toggle && page.synced_enabled == Some(true));
    assert!(page.nodes[0].disabled == Some(true) && !page.nodes[0].connect);
    assert!(page.nodes[1].connect && page.nodes[1].disabled.is_none());
    assert_eq!(config.benchmark_nodes().count(), 1);
    assert!(!serde_json::to_string(&page).unwrap().contains(&access));
    assert!(
        modify(
            &mut config.draft,
            &mut config.editor,
            RelayStep::Remove,
            Some(local),
            false,
            true
        )
        .is_ok()
    );
    assert!(config.settings(&dir, None, false, false).is_ok());
    let mut config = Relays::load(&dir);
    config.enter();
    config.update(&inventory);
    assert!(config.settings.local.is_empty() && config.available().len() == 1);
    assert_eq!(config.view(false, false).synced_enabled, Some(true));
    fs::remove_dir_all(&dir).unwrap();
}
