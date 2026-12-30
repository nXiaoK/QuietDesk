use super::*;
mod assistance;
mod tools;
use crate::account::Bridge;
use quietdesk_core::{
    PairingKey,
    account::{AccountRelayRoute, ExchangeMode},
    account_exchange,
    pairing_approval::{self, Incoming},
    relay::{
        RelayCredential, RelayEndpoint, RelayHostConfig, RelayHostRegistration, RelayHostStatus,
        RelayPeerAssistMode, RelayTrust,
    },
    tls,
    update::decode_base64_strict,
    wire::MessageKind,
};
use serde_json::Value;
use std::time::Duration;
use std::{fs, path::Path};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    time::{sleep, timeout},
};

fn call(bridge: &Bridge, op: &str, params: Value) -> Value {
    bridge
        .request(op, params)
        .unwrap_or_else(|e| panic!("Fixture operation {op} returned {}", e.code))
}
async fn login(root: &Path, role: &str, header: &Value) -> Arc<Bridge> {
    let bridge = Arc::new(
        Bridge::open_fixture(
            root.join(role),
            "Linux QA",
            &["host", "viewer", "qdax1", "scope-full1"],
        )
        .unwrap(),
    );
    call(
        &bridge,
        "account.server.set",
        json!({"url":header["origin"],"fingerprint":header["fingerprint"]}),
    );
    call(
        &bridge,
        "account.login.password",
        json!({"username":header["accounts"][role],"password":header["credentials"][role]}),
    );
    timeout(Duration::from_secs(20), async {
        loop {
            let state = call(&bridge, "account.state", json!({}));
            if state["phase"] == "loggedIn" {
                break;
            }
            assert!(state["login"]["stage"] != "failed");
            sleep(Duration::from_millis(80)).await
        }
    })
    .await
    .unwrap();
    bridge
}

async fn register(host: Arc<Bridge>, port: u16) -> RelayHostRegistration {
    call(
        &host,
        "account.host.set",
        json!({"sharing":true,"port":port,"udp":false,"lan":[]}),
    );
    let info = call(&host, "relay.hostTicket", json!({}));
    let owner = info["ownerKey"]
        .as_str()
        .and_then(decode_base64_strict)
        .and_then(|bytes| bytes.try_into().ok())
        .unwrap();
    let route: AccountRelayRoute = serde_json::from_value(info).unwrap();
    let issuer = host.clone();
    let expected = route.clone();
    let registration = RelayHostRegistration::start(RelayHostConfig {
        endpoint: RelayEndpoint::parse(&route.endpoint).unwrap(),
        credential: RelayCredential::ticket(move || {
            let host = issuer.clone();
            let route = expected.clone();
            async move {
                let reply = call(&host, "relay.hostTicket", json!({}));
                let new: AccountRelayRoute = serde_json::from_value(reply.clone()).unwrap();
                if new.node != route.node
                    || new.device_id != route.device_id
                    || new.endpoint != route.endpoint
                    || new.cert_sha256 != route.cert_sha256
                {
                    return Err(invalid());
                }
                Ok(reply["ticket"].as_str().unwrap().to_owned())
            }
        }),
        owner_key: owner,
        device_id: route.device_id,
        local_port: port,
        trust: RelayTrust::from_fingerprint(route.cert_sha256.as_deref()).unwrap(),
        on_status: None,
        on_peer_path: None,
        peer_assist: RelayPeerAssistMode::Off,
    });
    loop {
        match registration.status() {
            RelayHostStatus::Online => break,
            RelayHostStatus::Connecting => sleep(Duration::from_millis(50)).await,
            RelayHostStatus::Failed(_) => panic!("test relay unavailable"),
        }
    }
    call(
        &host,
        "relay.hostStatus",
        json!({"node":route.node,"online":true}),
    );
    registration
}

async fn serve(host: Arc<Bridge>, listener: TcpListener, registration: RelayHostRegistration) {
    let (mut tcp, remote) = listener.accept().await.unwrap();
    assert!(registration.owns_local_endpoint(remote));
    assert!(matches!(
        pairing_approval::classify(&mut tcp).await.unwrap(),
        Incoming::Exchange
    ));
    let mut granted = None;
    account_exchange::serve(tcp, host.as_ref(), |decision| {
        let record = &mut granted;
        async move {
            assert!(
                decision.mode == ExchangeMode::Code && decision.scope == CredentialScope::Desktop
            );
            let credential = AccountCredential {
                id: Uuid::new_v4(),
                key: PairingKey::generate().unwrap(),
                scope: decision.scope,
                exp: decision.exp,
                persistent: false,
            };
            *record = Some((credential.clone(), decision.session.unwrap()));
            Ok(Some(credential))
        }
    })
    .await
    .unwrap();
    let (credential, session) = granted.unwrap();
    let (mut tcp, remote) = listener.accept().await.unwrap();
    assert!(registration.owns_local_endpoint(remote));
    assert!(
        matches!(pairing_approval::classify(&mut tcp).await.unwrap(),Incoming::Trusted(id) if id==credential.id)
    );
    let (role, mut tls) = tls::Acceptor::new_trusted(credential.id, &credential.key)
        .unwrap()
        .accept_role(tcp)
        .await
        .unwrap();
    assert!(role.is_none());
    call(
        &host,
        "session.begin",
        json!({"session":session,"role":"host","route":"relay"}),
    );
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../../../protocol/fixtures/rwp-01/swift.json"
    ))
    .unwrap();
    let hello: Vec<u8> = serde_json::from_value(fixture["legacyHello"].clone()).unwrap();
    tls.write_all(&hello).await.unwrap();
    assert_eq!(tls.read_u8().await.unwrap(), 57);
    tls.write_u8(58).await.unwrap();
    let _ = tls.read_u8().await;
    let _ = host.request(
        "session.end",
        json!({"session":session,"result":"ok","seconds":1}),
    );
}

#[tokio::test]
#[ignore = "requires the isolated real ID account service and application bridge"]
async fn isolated_real_id_route_to_authorized_desktop() {
    let root = std::path::PathBuf::from(std::env::var("QUIETDESK_ISOLATED_ID").unwrap());
    let data: Value =
        serde_json::from_slice(&fs::read(root.join("fixture.json")).unwrap()).unwrap();
    assert!(
        data["origin"]
            .as_str()
            .unwrap()
            .starts_with("https://127.0.0.1:")
    );
    timeout(Duration::from_secs(65), async {
        let host = login(&root, "host", &data).await;
        let viewer = login(&root, "viewer", &data).await;
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let registration = register(host.clone(), listener.local_addr().unwrap().port()).await;
        let host_data = call(&host, "account.state", json!({}));
        let nid = serde_json::from_value(host_data["device"]["nid"].clone()).unwrap();
        let secret = host_data["idConnect"]["code"]
            .as_str()
            .filter(|s| !s.is_empty())
            .expect("ID code")
            .to_string();
        let task = tokio::spawn(serve(host, listener, registration));
        let mut request = Identity {
            nid,
            secret,
            expected: None,
            trusted: None,
        };
        let scoped = crate::workspace::fixture_id_viewer(viewer, &request);
        assert!(scoped.request("account.logout", json!({})).is_err());
        let mut connection = request
            .connect(scoped, false)
            .await
            .expect("cross-account ID connection");
        assert!(
            connection
                .hello
                .take()
                .is_some_and(|h| h.kind == MessageKind::Hello)
        );
        assert!(request.secret.is_empty() && request.trusted.is_none());
        assert!(
            request.expected == serde_json::from_value(host_data["device"]["uuid"].clone()).ok()
        );
        assert!(request.validate().is_err());
        connection.stream.write_u8(57).await.unwrap();
        assert_eq!(connection.stream.read_u8().await.unwrap(), 58);
        connection.lease.as_mut().unwrap().complete(true);
        drop(connection);
        task.await.unwrap();
    })
    .await
    .unwrap();
}
#[test]
fn persistent_file_privileges_are_not_suitable_for_a_code_login() {
    let mut login = Identity {
        nid: DeviceId::try_from(123456789).unwrap(),
        secret: String::new(),
        expected: Some(Uuid::new_v4()),
        trusted: Some(AccountCredential {
            id: Uuid::new_v4(),
            key: PairingKey::generate().unwrap(),
            scope: CredentialScope::Full,
            exp: 0,
            persistent: true,
        }),
    };
    assert!(login.validate().is_err());
    login.trusted.as_mut().unwrap().scope = CredentialScope::Desktop;
    assert!(login.validate().is_ok());
    login.expected = None;
    assert!(login.validate().is_err());
}

#[tokio::test]
#[ignore = "requires disposable Go accounts and a private Xvfb"]
async fn isolated_attended_id_live_picture_and_revoke() {
    use crate::share::attended::{Attended, Phase, account_fixture};
    use quietdesk_core::{
        messages::Hello,
        video::VideoPacket,
        wire::{Message, read_message},
    };
    use quietdesk_workspace_protocol::rpc::{PromptChoice, VisitAnswer};
    let root = std::path::PathBuf::from(std::env::var("QUIETDESK_ISOLATED_ID").unwrap());
    let data: Value =
        serde_json::from_slice(&fs::read(root.join("fixture.json")).unwrap()).unwrap();
    assert!(
        data["origin"]
            .as_str()
            .unwrap()
            .starts_with("https://127.0.0.1:")
    );
    timeout(Duration::from_secs(60), async {
        let host = login(&root, "host", &data).await;
        let viewer = login(&root, "viewer", &data).await;
        let address = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap();
        let ui = Attended::new(address, false, true);
        let serve = account_fixture(&ui, address, host.clone());
        let visit = async {
            let (access, state) = loop {
                sleep(Duration::from_millis(60)).await;
                let Some(access) = ui.read().access.clone() else {
                    continue;
                };
                let state = call(&host, "account.state", json!({}));
                access.observe(&state);
                if access.registered() && state["idConnect"]["available"] == true {
                    break (access, state);
                }
            };
            let nid = serde_json::from_value(state["device"]["nid"].clone()).unwrap();
            let secret = state["idConnect"]["code"]
                .as_str()
                .filter(|s| !s.is_empty())
                .unwrap()
                .to_owned();
            let mut login = Identity {
                nid,
                secret,
                expected: None,
                trusted: None,
            };
            let scoped = crate::workspace::fixture_id_viewer(viewer, &login);
            let consent = async {
                let prompt = loop {
                    if let Some(req) = ui.read().prompt.clone() {
                        break req;
                    }
                    sleep(Duration::from_millis(20)).await;
                };
                assert!(prompt.peer.contains("ID "));
                assert!(prompt.mapping.is_none() && prompt.folder.is_none());
                assert!(!ui.answer(VisitAnswer {
                    id: prompt.id.clone(),
                    choice: PromptChoice::Files
                }));
                assert!(!ui.answer(VisitAnswer {
                    id: prompt.id.clone(),
                    choice: PromptChoice::Mapping
                }));
                assert!(!ui.answer(VisitAnswer {
                    id: Uuid::new_v4().to_string(),
                    choice: PromptChoice::Control
                }));
                assert!(ui.answer(VisitAnswer {
                    id: prompt.id,
                    choice: PromptChoice::View
                }));
            };
            let (result, _) = tokio::join!(login.connect(scoped, false), consent);
            let mut conn = result.unwrap();
            let hello: Hello = conn.hello.take().unwrap().read_json().unwrap();
            assert!(!hello.can_control && hello.width > 0 && hello.height > 0);
            assert!(ui.read().phase == Phase::Viewing);
            let picture = timeout(Duration::from_secs(10), async {
                loop {
                    let frame = read_message(&mut conn.stream).await.unwrap().unwrap();
                    match frame.kind {
                        MessageKind::Ping => conn
                            .stream
                            .write_all(
                                &Message::new(MessageKind::Pong, frame.payload)
                                    .framed()
                                    .unwrap(),
                            )
                            .await
                            .unwrap(),
                        MessageKind::Video => break VideoPacket::decode(&frame.payload).unwrap(),
                        _ => {}
                    }
                }
            })
            .await
            .expect("No picture on the approved channel");
            assert!(picture.is_key_frame());
            conn.stream
                .write_all(
                    &Message::new(
                        MessageKind::Acknowledgement,
                        picture.sequence.to_be_bytes().to_vec(),
                    )
                    .framed()
                    .unwrap(),
                )
                .await
                .unwrap();
            let mut revoked = state;
            revoked["endedSessions"] = json!([conn.lease.as_ref().unwrap().id]);
            access.observe(&revoked);
            timeout(Duration::from_secs(5), async {
                while ui.read().phase != Phase::Listening {
                    sleep(Duration::from_millis(20)).await
                }
            })
            .await
            .unwrap();
            conn.lease.as_mut().unwrap().complete(true);
            drop(conn);
            let this_host = revoked["device"]["uuid"].as_str().unwrap().parse().unwrap();
            tools::check(&root, &data, &ui, address, this_host).await;
            let mut changed = revoked.clone();
            changed["account"]["id"] = json!(Uuid::new_v4());
            access.observe(&changed);
            assert!(!access.valid());
            access.observe(&revoked);
            assert!(!access.valid());
            ui.stop();
            access
        };
        let (served, access) = tokio::join!(serve, visit);
        served.unwrap();
        assert!(!access.valid() && !access.registered());
        assert!(call(&host, "account.state", json!({}))["idConnect"]["available"] == false);
    })
    .await
    .unwrap();
}
