use super::{EXP, approved_exchange};
use openssl::asn1::Asn1Time;
use openssl::bn::BigNum;
use openssl::hash::MessageDigest;
use openssl::pkey::{PKey, Private};
use openssl::sign::Signer;
use openssl::ssl::{Ssl, SslAcceptor, SslMethod};
use openssl::x509::extension::{BasicConstraints, ExtendedKeyUsage, SubjectAlternativeName};
use openssl::x509::{X509, X509NameBuilder};
use quietdesk_core::account::{AccountCredential, ExchangeResult};
use quietdesk_core::account_exchange::{HostExchangeResult, request_account, serve};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::pairing_approval::{Incoming, classify};
use quietdesk_core::relay::{
    RelayCredential, RelayEndpoint, RelayHostConfig, RelayHostRegistration, RelayHostStatus, RelayPeerAssistMode, RelayPeerPathState, RelayTrust,
    RelayViewerBridge, RelayViewerConfig, inspect_relay_node,
};
use quietdesk_core::tls::{self, AuxiliaryRole, CredentialScope};
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::fs;
use std::io::{BufRead, BufReader, Read};
use std::net::{Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, mpsc};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, copy};
use tokio::net::{TcpListener, TcpStream, UdpSocket};
use tokio::sync::watch;
use tokio::task::JoinSet;
use tokio::time::{sleep, timeout};
use tokio_openssl::SslStream;
use uuid::Uuid;

const ISSUER: &str = "12345678123456781234567812345678";
const NODE: &str = "rfixture";
const KID: &str = "key1";
const WAIT: Duration = Duration::from_secs(12);

fn work_dir() -> PathBuf {
    std::env::var_os("QUIETDESK_RELAY_TEST_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")).join("../../work/rust-relay-ticket"))
}

fn relay_program() -> &'static Path {
    static PROGRAM: OnceLock<PathBuf> = OnceLock::new();
    PROGRAM.get_or_init(|| {
        let work = work_dir();
        fs::create_dir_all(&work).unwrap();
        let target = work.canonicalize().unwrap().join(format!("quietdesk-relay{}", std::env::consts::EXE_SUFFIX));
        let module = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../relay");
        let status = Command::new("go")
            .args(["-C"])
            .arg(module)
            .args(["build", "-mod=readonly", "-o"])
            .arg(&target)
            .arg("./cmd/quietdesk-relay")
            .status()
            .expect("Go toolchain is required for the real relay fixture");
        assert!(status.success(), "building the Go relay fixture failed");
        target
    })
}

struct FixtureDir(PathBuf);

impl FixtureDir {
    fn new() -> Self {
        let path = work_dir().join(Uuid::new_v4().to_string());
        fs::create_dir_all(&path).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        Self(path.canonicalize().unwrap())
    }

    fn write(&self, name: &str, bytes: impl AsRef<[u8]>) -> PathBuf {
        let file = self.0.join(name);
        fs::write(&file, bytes).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
        }
        file
    }
}

impl Drop for FixtureDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct RelayChild(Child);

impl Drop for RelayChild {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

struct Identity {
    leaf: X509,
    key: PKey<Private>,
}

impl Identity {
    fn new() -> Self {
        let issuer_key = PKey::generate_ed25519().unwrap();
        let issuer = certificate(&issuer_key, None, "Synthetic relay issuer", 1);
        let key = PKey::generate_ed25519().unwrap();
        let leaf = certificate(&key, Some((&issuer, &issuer_key)), "Synthetic relay", 2);
        Self { leaf, key }
    }

    fn pin(&self) -> RelayTrust {
        let digest = self.leaf.digest(MessageDigest::sha256()).unwrap();
        let hex = digest.iter().map(|byte| format!("{byte:02x}")).collect::<String>();
        RelayTrust::from_fingerprint(Some(&hex)).unwrap()
    }
}

fn certificate(key: &PKey<Private>, issuer: Option<(&X509, &PKey<Private>)>, name: &str, serial: u32) -> X509 {
    let mut subject = X509NameBuilder::new().unwrap();
    subject.append_entry_by_text("CN", name).unwrap();
    let subject = subject.build();
    let mut cert = X509::builder().unwrap();
    cert.set_version(2).unwrap();
    cert.set_serial_number(&BigNum::from_u32(serial).unwrap().to_asn1_integer().unwrap()).unwrap();
    cert.set_subject_name(&subject).unwrap();
    cert.set_issuer_name(issuer.map_or(subject.as_ref(), |(issuer, _)| issuer.subject_name())).unwrap();
    cert.set_pubkey(key).unwrap();
    cert.set_not_before(&Asn1Time::days_from_now(0).unwrap()).unwrap();
    cert.set_not_after(&Asn1Time::days_from_now(1).unwrap()).unwrap();
    if let Some((ca, _)) = issuer {
        let san = SubjectAlternativeName::new().ip("127.0.0.1").build(&cert.x509v3_context(Some(ca), None)).unwrap();
        cert.append_extension(san).unwrap();
        cert.append_extension(ExtendedKeyUsage::new().server_auth().build().unwrap()).unwrap();
    } else {
        cert.append_extension(BasicConstraints::new().critical().ca().build().unwrap()).unwrap();
    }
    cert.sign(issuer.map_or(key, |(_, issuer_key)| issuer_key), MessageDigest::null()).unwrap();
    cert.build()
}

fn start_relay(directory: &FixtureDir, identity: &Identity, signer: Option<&PKey<Private>>) -> (RelayChild, RelayEndpoint) {
    let mut command = Command::new(relay_program());
    let leaf = directory.write("node.pem", identity.leaf.to_pem().unwrap());
    let private_key = directory.write("node-key.pem", identity.key.private_key_to_pem_pkcs8().unwrap());
    command.args(["--listen", "127.0.0.1:0", "--health", "", "--cert"]).arg(leaf).arg("--key").arg(private_key);
    match signer {
        Some(signer) => {
            let public = directory.write("ticket-public", format!("{KID} {}\n", base64url(&signer.raw_public_key().unwrap())));
            command.arg("--ticket-key-file").arg(public).args(["--ticket-issuer", ISSUER, "--node-id", NODE]);
        }
        None => {
            let access = directory.write("access", "42".repeat(32));
            command.arg("--access-key-file").arg(access).arg("--state").arg(directory.0.join("state.json"));
        }
    }
    command.stdout(Stdio::piped()).stderr(Stdio::piped());
    for _ in 0..8 {
        let mut child = RelayChild(command.spawn().expect("start isolated Go relay"));
        let output = child.0.stdout.take().unwrap();
        let (ready, listening) = mpsc::channel();
        std::thread::spawn(move || {
            let mut line = String::new();
            let _ = ready.send(BufReader::new(output).read_line(&mut line).map(|_| line));
        });
        let reply = listening.recv_timeout(WAIT).expect("Go relay did not report its loopback listener").unwrap();
        if let Some(address) = reply.trim().strip_prefix("QuietDesk relay listening on ") {
            return (child, RelayEndpoint::parse(address).unwrap());
        }
        assert!(reply.is_empty(), "Go relay listener address missing");
        let mut error = String::new();
        child.0.stderr.take().unwrap().read_to_string(&mut error).unwrap();
        // Windows words a taken port differently.
        let taken = error.contains("address already in use") || error.contains("Only one usage of each socket address");
        assert!(taken, "Go relay exited without opening its listener: {error}");
    }
    panic!("could not bind the Go relay's paired TCP and UDP ports");
}

fn base64url(bytes: &[u8]) -> String {
    openssl::base64::encode_block(bytes).trim_end_matches('=').replace('+', "-").replace('/', "_")
}

#[derive(Clone, Copy)]
enum NextTicket {
    Expired,
    WrongTarget,
}

struct Tickets {
    calls: Arc<AtomicUsize>,
    next: Arc<Mutex<VecDeque<NextTicket>>>,
    credential: RelayCredential,
}

impl Tickets {
    fn new(signer: &PKey<Private>, device: Uuid, target: Option<Uuid>) -> Self {
        let signer = signer.clone();
        let calls = Arc::new(AtomicUsize::new(0));
        let next = Arc::new(Mutex::new(VecDeque::new()));
        let count = calls.clone();
        let pending = next.clone();
        let credential = RelayCredential::ticket(move || {
            let signer = signer.clone();
            count.fetch_add(1, Ordering::SeqCst);
            let plan = pending.lock().unwrap().pop_front();
            async move {
                let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
                let expires = if matches!(plan, Some(NextTicket::Expired)) { now - 2 } else { now + 60 };
                let mut claims =
                    json!({"v":1,"kid":KID,"iss":ISSUER,"k":if target.is_some() {"viewer"} else {"host"},"node":NODE,"dev":device,"exp":expires,"kbps":0});
                if let Some(target) = target {
                    claims["tgt"] = json!(if matches!(plan, Some(NextTicket::WrongTarget)) { Uuid::new_v4() } else { target });
                }
                let payload = serde_json::to_vec(&claims).unwrap();
                let proof = [b"QuietDesk relay ticket v1\n".as_slice(), &payload].concat();
                let signature = Signer::new_without_digest(&signer).unwrap().sign_oneshot_to_vec(&proof).unwrap();
                Ok(format!("QDT1.{}.{}", base64url(&payload), base64url(&signature)))
            }
        });
        Self { calls, next, credential }
    }

    fn count(&self) -> usize {
        self.calls.load(Ordering::SeqCst)
    }

    fn use_next(&self, ticket: NextTicket) {
        self.next.lock().unwrap().push_back(ticket);
    }
}

fn viewer_config(endpoint: RelayEndpoint, trust: RelayTrust, credential: RelayCredential, device_id: Uuid) -> RelayViewerConfig {
    RelayViewerConfig { endpoint, credential, trust, device_id, udp_enabled: true, peer_assist: RelayPeerAssistMode::Off, on_peer_path: None }
}

async fn echo(stream: &mut (impl AsyncRead + AsyncWrite + Unpin), data: &[u8]) {
    stream.write_all(data).await.unwrap();
    let mut received = vec![0; data.len()];
    stream.read_exact(&mut received).await.unwrap();
    assert_eq!(received, data);
}

async fn reject_circuit(bridge: &RelayViewerBridge) {
    let mut socket = TcpStream::connect((Ipv4Addr::LOCALHOST, bridge.local_port())).await.unwrap();
    let mut byte = [0];
    match socket.read(&mut byte).await {
        Ok(0) => {}
        Err(error) if error.kind() == std::io::ErrorKind::ConnectionReset => {}
        _ => panic!("an unauthorized relay circuit remained open"),
    }
    assert_eq!(bridge.last_error().as_deref(), Some("中继节点不支持或未接受账号票据"));
}

async fn desktop_listeners() -> (TcpListener, UdpSocket) {
    for _ in 0..8 {
        let tcp = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        match UdpSocket::bind(tcp.local_addr().unwrap()).await {
            Ok(udp) => return (tcp, udp),
            Err(error) if error.kind() == std::io::ErrorKind::AddrInUse => continue,
            Err(error) => panic!("cannot bind the synthetic desktop UDP listener: {error}"),
        }
    }
    panic!("could not bind a paired synthetic desktop port");
}

#[tokio::test]
async fn additional_relay_matches_owned_sockets_and_only_retires_when_idle() {
    use quietdesk_core::account::{AccountBridge, AccountBridgeError, AccountRelayRoute};
    use quietdesk_core::account_relay::AdditionalRelayHosts;
    struct Host {
        reply: Value,
        active: watch::Sender<bool>,
    }
    impl AccountBridge for Host {
        fn request(&self, op: &str, params: Value) -> std::result::Result<Value, AccountBridgeError> {
            assert_eq!(params["node"], NODE);
            match op {
                "relay.extraHostTicket" => Ok(self.reply.clone()),
                "relay.extraHostStatus" => {
                    assert_eq!(params["relayEpoch"], 12);
                    self.active.send_replace(params["online"].as_bool().unwrap());
                    Ok(json!({"ok":true}))
                }
                _ => panic!("unexpected operation: {op}"),
            }
        }
    }
    let dir = FixtureDir::new();
    let identity = Identity::new();
    let signer = PKey::generate_ed25519().unwrap();
    let (_relay, endpoint) = start_relay(&dir, &identity, Some(&signer));
    timeout(WAIT, async {
        let host = Uuid::new_v4();
        let viewer = Tickets::new(&signer, Uuid::new_v4(), Some(host));
        let (listener, _) = desktop_listeners().await;
        let expires = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() + 60;
        let payload = serde_json::to_vec(&json!({"v":1,"kid":KID,"iss":ISSUER,"k":"host","node":NODE,"dev":host,"exp":expires,"kbps":0})).unwrap();
        let proof = [b"QuietDesk relay ticket v1\n".as_slice(), &payload].concat();
        let signature = Signer::new_without_digest(&signer).unwrap().sign_oneshot_to_vec(&proof).unwrap();
        let ticket = format!("QDT1.{}.{}", base64url(&payload), base64url(&signature));
        let pin = identity.leaf.digest(MessageDigest::sha256()).unwrap().iter().map(|b| format!("{b:02x}")).collect::<String>();
        let reply = json!({"node":NODE,"deviceID":host,"endpoint":format!("tls://127.0.0.1:{}",endpoint.port),
            "certSHA256":pin,"ownerKey":openssl::base64::encode_block(&[11;32]),"ticket":ticket});
        let mut primary: AccountRelayRoute = serde_json::from_value(reply.clone()).unwrap();
        primary.node = "rprimary".into();
        let (active, mut state) = watch::channel(false);
        let kernel = Arc::new(Host { reply, active });
        let extras = AdditionalRelayHosts::new(kernel, &primary, 12, listener.local_addr().unwrap().port(), RelayPeerAssistMode::Off);
        extras.prepare(&[primary.node.clone(), "bad".into(), NODE.into(), NODE.into()]);
        state.wait_for(|v| *v).await.unwrap();
        extras.prepare(&[]);
        let bridge = RelayViewerBridge::start(viewer_config(endpoint, identity.pin(), viewer.credential, host)).await.unwrap();
        let mut source = bridge.connect_tcp().await.unwrap();
        let (mut peer, addr) = listener.accept().await.unwrap();
        assert!(extras.registration_for(SocketAddr::from((Ipv4Addr::LOCALHOST, 0))).is_none());
        let reg = extras.registration_for(addr).expect("not recognized as an additional account circuit");
        assert!(!reg.stop_if_idle(Duration::ZERO).await);
        source.write_all(b"live").await.unwrap();
        let mut marker = [0; 4];
        peer.read_exact(&mut marker).await.unwrap();
        assert_eq!(&marker, b"live");
        drop(source);
        drop(peer);
        bridge.stop();
        while reg.owns_local_endpoint(addr) {
            sleep(Duration::from_millis(10)).await;
        }
        assert!(!reg.stop_if_idle(Duration::from_secs(20)).await);
        while !reg.stop_if_idle(Duration::ZERO).await {
            sleep(Duration::from_millis(10)).await;
        }
        state.wait_for(|v| !*v).await.unwrap();
        assert!(extras.registration_for(addr).is_none());
        extras.clear();
    })
    .await
    .expect("additional registration did not retire");
}

#[tokio::test]
async fn go_relay_ticket_renews_circuits_on_the_same_qdax_route_without_interrupting_other_transports() {
    let directory = FixtureDir::new();
    let identity = Identity::new();
    let signer = PKey::generate_ed25519().unwrap();
    let (_relay, endpoint) = start_relay(&directory, &identity, Some(&signer));
    timeout(WAIT, async {
        let host_id = Uuid::new_v4();
        let viewer_id = Uuid::new_v4();
        let host = Tickets::new(&signer, host_id, None);
        let viewer = Tickets::new(&signer, viewer_id, Some(host_id));
        let (listener, udp) = desktop_listeners().await;
        let grant = AccountCredential { id: Uuid::new_v4(), key: PairingKey::generate().unwrap(), scope: CredentialScope::Full, exp: EXP, persistent: false };
        let (viewer_kernel, host_kernel) = approved_exchange(host_id, &grant);
        let host_grant = grant.clone();
        let local_port = listener.local_addr().unwrap().port();
        let udp_host = tokio::spawn(async move {
            let mut buffer = [0; 128];
            while let Ok((count, sender)) = udp.recv_from(&mut buffer).await {
                if count > 0 {
                    udp.send_to(&buffer[..count], sender).await.unwrap();
                }
            }
        });
        host.use_next(NextTicket::Expired);
        let registration = Arc::new(RelayHostRegistration::start(RelayHostConfig {
            endpoint: endpoint.clone(),
            credential: host.credential.clone(),
            trust: identity.pin(),
            device_id: host_id,
            owner_key: [19; 32],
            local_port,
            peer_assist: RelayPeerAssistMode::On,
            on_status: None,
            on_peer_path: None,
        }));
        let direct = TcpStream::connect((Ipv4Addr::LOCALHOST, local_port)).await.unwrap();
        let (accepted, address) = listener.accept().await.unwrap();
        assert!(!registration.owns_local_endpoint(address));
        drop((direct, accepted));
        let host_registration = registration.clone();
        let tcp_host = tokio::spawn(async move {
            let (mut exchange, address) = listener.accept().await.unwrap();
            assert!(host_registration.owns_local_endpoint(address));
            let mut addresses = vec![address];
            assert_eq!(classify(&mut exchange).await.unwrap(), Incoming::Exchange);
            let response = serve(exchange, &host_kernel, async |_| Ok(Some(host_grant.clone()))).await.unwrap();
            assert_eq!(response, HostExchangeResult::Approved);
            host_kernel.verify();
            let acceptor = tls::Acceptor::new_trusted(host_grant.id, &host_grant.key).unwrap();
            let mut echoes = JoinSet::new();
            for role in [None, Some(AuxiliaryRole::Video)] {
                let (mut local, address) = listener.accept().await.unwrap();
                assert!(host_registration.owns_local_endpoint(address));
                addresses.push(address);
                assert_eq!(classify(&mut local).await.unwrap(), Incoming::Trusted(host_grant.id));
                let (negotiated, stream) = acceptor.accept_role(local).await.unwrap();
                assert_eq!(negotiated, role);
                echoes.spawn(async move {
                    let (mut reader, mut writer) = tokio::io::split(stream);
                    let _ = copy(&mut reader, &mut writer).await;
                });
            }
            while let Some(result) = echoes.join_next().await {
                result.unwrap();
            }
            addresses
        });
        loop {
            match registration.status() {
                RelayHostStatus::Online => break,
                RelayHostStatus::Connecting => {}
                RelayHostStatus::Failed(message) => assert_eq!(message, "中继节点不支持或未接受账号票据"),
            }
            sleep(Duration::from_millis(15)).await;
        }
        let (path, mut paths) = watch::channel(RelayPeerPathState::Relay);
        let mut config = viewer_config(endpoint, identity.pin(), viewer.credential.clone(), host_id);
        config.peer_assist = RelayPeerAssistMode::On;
        config.on_peer_path = Some(Arc::new(move |state| {
            path.send_replace(state);
        }));
        let bridge = RelayViewerBridge::start(config).await.unwrap();
        let bridge_addr: SocketAddr = (Ipv4Addr::LOCALHOST, bridge.local_port()).into();
        let raw = TcpStream::connect(bridge_addr).await.unwrap();
        let result = request_account(raw, &viewer_kernel, host_id).await.unwrap();
        let ExchangeResult::Approved { credential, host: target } = result else { panic!("account grant missing") };
        assert_eq!(target.uuid, host_id);
        assert_eq!(credential, grant);
        viewer_kernel.verify();

        let mut control = tls::connect_trusted_on(bridge.connect_tcp().await.unwrap(), credential.id, &credential.key).await.unwrap();
        echo(&mut control, b"account control").await;

        let media = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        media.connect(bridge_addr).await.unwrap();
        media.send(b"initial media").await.unwrap();
        let mut received = [0; 64];
        let count = media.recv(&mut received).await.unwrap();
        assert_eq!(&received[..count], b"initial media");
        registration.enable_peer_assist([77; 32]);
        bridge.enable_peer_assist([77; 32]);
        let _ = paths.wait_for(|state| matches!(state, RelayPeerPathState::Direct(_))).await.unwrap();

        // Opened beside control, so it rides the bridge's second session; that session takes a ticket too.
        let mut video = tls::connect_trusted_auxiliary(bridge_addr, credential.id, &credential.key, AuxiliaryRole::Video).await.unwrap();
        echo(&mut video, b"new video circuit").await;
        viewer.use_next(NextTicket::Expired);
        reject_circuit(&bridge).await;
        echo(&mut control, b"control still open").await;
        echo(&mut video, b"video still open").await;
        viewer.use_next(NextTicket::WrongTarget);
        let error = bridge.connect_tcp().await.unwrap_err();
        assert_eq!(error.to_string(), "中继节点不支持或未接受账号票据");
        media.send(b"lease still open").await.unwrap();
        let count = media.recv(&mut received).await.unwrap();
        assert_eq!(&received[..count], b"lease still open");
        assert_eq!(viewer.count(), 9, "info, session, QDAX, control, datagram, bulk session, video, expired, wrong target");
        assert_eq!(host.count(), 7, "expired registration, refreshed registration, two sessions and three successful accepts");

        drop(video);
        drop(control);
        bridge.stop();
        registration.stop();
        let addresses = tcp_host.await.unwrap();
        while addresses.iter().any(|address| registration.owns_local_endpoint(*address)) {
            sleep(Duration::from_millis(5)).await;
        }
        udp_host.abort();
    })
    .await
    .expect("real relay ticket circuits and UDP lease timed out");
}

#[tokio::test]
async fn fingerprint_and_endpoint_are_verified_before_calling_the_ticket_provider() {
    let directory = FixtureDir::new();
    let identity = Identity::new();
    let signer = PKey::generate_ed25519().unwrap();
    let (_relay, endpoint) = start_relay(&directory, &identity, Some(&signer));
    let viewer = Tickets::new(&signer, Uuid::new_v4(), Some(Uuid::new_v4()));
    let wrong = inspect_relay_node(&endpoint, &viewer.credential, &RelayTrust::Fingerprint([0; 32]), None).await;
    assert!(wrong.err().unwrap().to_string().contains("指纹"));
    let hostname = RelayEndpoint::parse(&format!("tls://localhost:{}", endpoint.port)).unwrap();
    let wrong = inspect_relay_node(&hostname, &viewer.credential, &identity.pin(), None).await;
    assert!(wrong.err().unwrap().to_string().contains("目标 IP/域名"));
    assert_eq!(viewer.count(), 0);
    let info = inspect_relay_node(&endpoint, &viewer.credential, &identity.pin(), None).await.unwrap();
    assert!(info.capabilities.iter().any(|cap| cap == "ticket"));
    assert_eq!(viewer.count(), 1);
}

#[tokio::test]
async fn access_key_only_relay_rejects_ticket_authentication_with_no_downgrade() {
    let directory = FixtureDir::new();
    let identity = Identity::new();
    let (_relay, endpoint) = start_relay(&directory, &identity, None);
    let signer = PKey::generate_ed25519().unwrap();
    let target = Uuid::new_v4();
    let viewer = Tickets::new(&signer, Uuid::new_v4(), Some(target));
    let config = viewer_config(endpoint.clone(), identity.pin(), viewer.credential.clone(), target);
    let error = RelayViewerBridge::start(config).await.err().expect("ticket-only credentials cannot open this node");
    assert_eq!(error.to_string(), "中继节点不支持或未接受账号票据");
    assert_eq!(viewer.count(), 1);
    let info = inspect_relay_node(&endpoint, &RelayCredential::AccessKey([0x42; 32]), &identity.pin(), None).await.unwrap();
    assert!(!info.capabilities.iter().any(|cap| cap == "ticket"));
}

#[tokio::test]
async fn authenticated_node_info_without_the_ticket_capability_fails_before_publishing_the_bridge() {
    let identity = Identity::new();
    let signer = PKey::generate_ed25519().unwrap();
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let endpoint = RelayEndpoint::parse(&listener.local_addr().unwrap().to_string()).unwrap();
    let mut acceptor = SslAcceptor::mozilla_intermediate(SslMethod::tls_server()).unwrap();
    acceptor.set_certificate(&identity.leaf).unwrap();
    acceptor.set_private_key(&identity.key).unwrap();
    let acceptor = acceptor.build();
    let node = tokio::spawn(async move {
        let (tcp, _) = listener.accept().await.unwrap();
        let ssl = Ssl::new(acceptor.context()).unwrap();
        let mut tcp = SslStream::new(ssl, tcp).unwrap();
        Pin::new(&mut tcp).accept().await.unwrap();
        let len = tcp.read_u32().await.unwrap() as usize;
        assert!(len <= 8192);
        let mut bytes = vec![0; len];
        tcp.read_exact(&mut bytes).await.unwrap();
        let request: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(request["op"], "info");
        assert!(request["ticket"].is_string() && request.get("accessKey").is_none());
        let reply = serde_json::to_vec(&json!({"version":1,"op":"nodeInfo","capabilities":["tcp","info"]})).unwrap();
        tcp.write_u32(reply.len() as u32).await.unwrap();
        tcp.write_all(&reply).await.unwrap();
        tcp.flush().await.unwrap();
    });
    let target = Uuid::new_v4();
    let viewer = Tickets::new(&signer, Uuid::new_v4(), Some(target));
    let result = RelayViewerBridge::start(viewer_config(endpoint, identity.pin(), viewer.credential, target)).await;
    assert_eq!(result.err().unwrap().to_string(), "此中继节点不支持账号票据，请升级节点");
    timeout(WAIT, node).await.unwrap().unwrap();
}

fn circuit_relay(directory: &FixtureDir, identity: &Identity, host: Uuid) -> (RelayChild, RelayEndpoint, RelayCredential, RelayCredential) {
    // The access-key server requires POSIX permissions for its ownership database.
    // Ticket registrations exercise the same circuit and resume paths without that file on Windows.
    if cfg!(windows) {
        let signer = PKey::generate_ed25519().unwrap();
        let (relay, endpoint) = start_relay(directory, identity, Some(&signer));
        let registration = Tickets::new(&signer, host, None);
        let viewer = Tickets::new(&signer, Uuid::new_v4(), Some(host));
        (relay, endpoint, registration.credential, viewer.credential)
    } else {
        let (relay, endpoint) = start_relay(directory, identity, None);
        let credential = RelayCredential::AccessKey([0x42; 32]);
        (relay, endpoint, credential.clone(), credential)
    }
}

#[tokio::test]
async fn viewer_udp_bridge_recovers_on_demand_after_offline_without_reopening_tcp() {
    let directory = FixtureDir::new();
    let identity = Identity::new();
    let signer = PKey::generate_ed25519().unwrap();
    let (_relay, endpoint) = start_relay(&directory, &identity, Some(&signer));
    let host_id = Uuid::new_v4();
    let host = Tickets::new(&signer, host_id, None);
    let viewer = Tickets::new(&signer, Uuid::new_v4(), Some(host_id));
    timeout(WAIT, async {
        let mut cfg = viewer_config(endpoint.clone(), identity.pin(), viewer.credential.clone(), host_id);
        cfg.peer_assist = RelayPeerAssistMode::On;
        let bridge = RelayViewerBridge::start(cfg).await.unwrap();
        let bridge_addr = (Ipv4Addr::LOCALHOST, bridge.local_port());
        let client = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        client.send_to(b"while offline", bridge_addr).await.unwrap();
        while bridge.last_error().is_none() {
            sleep(Duration::from_millis(20)).await;
        }
        assert!(UdpSocket::bind(bridge_addr).await.is_err(), "failed lease released the bridge's port");
        let queries = viewer.count();
        bridge.notify_network_changed();
        sleep(Duration::from_millis(450)).await;
        assert_eq!(queries, viewer.count(), "idle bridge requested another ticket");

        let (listener, udp) = desktop_listeners().await;
        let registration = RelayHostRegistration::start(RelayHostConfig {
            endpoint,
            credential: host.credential,
            device_id: host_id,
            owner_key: [22; 32],
            local_port: listener.local_addr().unwrap().port(),
            trust: identity.pin(),
            peer_assist: RelayPeerAssistMode::Automatic,
            on_status: None,
            on_peer_path: None,
        });
        while registration.status() != RelayHostStatus::Online {
            sleep(Duration::from_millis(20)).await;
        }
        let mut control = bridge.connect_tcp().await.unwrap();
        let (mut desktop, _) = listener.accept().await.unwrap();
        let queries = viewer.count();
        let mut buf = [0; 64];
        client.send_to(b"again", bridge_addr).await.unwrap();
        let (n, from) = udp.recv_from(&mut buf).await.unwrap();
        assert_eq!(&buf[..n], b"again");
        udp.send_to(b"delivered", from).await.unwrap();
        let (n, _) = client.recv_from(&mut buf).await.unwrap();
        assert_eq!(&buf[..n], b"delivered");
        assert_eq!(viewer.count(), queries + 1);
        desktop.write_all(b"tcp").await.unwrap();
        control.read_exact(&mut buf[..3]).await.unwrap();
        assert_eq!(&buf[..3], b"tcp");
        bridge.stop();
        while UdpSocket::bind(bridge_addr).await.is_err() {
            sleep(Duration::from_millis(20)).await;
        }
        registration.stop();
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn rejected_udp_ticket_stops_requests_even_when_the_network_changes() {
    let directory = FixtureDir::new();
    let identity = Identity::new();
    let signer = PKey::generate_ed25519().unwrap();
    let (_relay, endpoint) = start_relay(&directory, &identity, Some(&signer));
    let target = Uuid::new_v4();
    let viewer = Tickets::new(&signer, Uuid::new_v4(), Some(target));
    timeout(WAIT, async {
        let bridge = RelayViewerBridge::start_with_mux_hint(viewer_config(endpoint, identity.pin(), viewer.credential.clone(), target), true).await.unwrap();
        viewer.use_next(NextTicket::WrongTarget);
        let addr = (Ipv4Addr::LOCALHOST, bridge.local_port());
        let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        socket.send_to(b"first", addr).await.unwrap();
        while bridge.last_error().is_none() {
            sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(bridge.last_error().as_deref(), Some("中继节点不支持或未接受账号票据"));
        let queries = viewer.count();
        bridge.notify_network_changed();
        socket.send_to(b"again", addr).await.unwrap();
        sleep(Duration::from_millis(550)).await;
        assert_eq!(queries, viewer.count());
        bridge.stop();
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn established_circuit_survives_a_dropped_host_registration() {
    let directory = FixtureDir::new();
    let identity = Identity::new();
    let host_id = Uuid::new_v4();
    let (_relay, endpoint, credential, viewer_credential) = circuit_relay(&directory, &identity, host_id);
    timeout(WAIT, async {
        // Only the host's connections cross this proxy; its first one is the registration.
        let proxy = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let proxied = RelayEndpoint { host: endpoint.host.clone(), port: proxy.local_addr().unwrap().port() };
        let upstream = (Ipv4Addr::LOCALHOST, endpoint.port);
        let (first, registration_link) = tokio::sync::oneshot::channel();
        tokio::spawn(async move {
            let mut first = Some(first);
            while let Ok((mut inbound, _)) = proxy.accept().await {
                let link = tokio::spawn(async move {
                    let mut outbound = TcpStream::connect(upstream).await.unwrap();
                    let _ = tokio::io::copy_bidirectional(&mut inbound, &mut outbound).await;
                });
                if let Some(first) = first.take() {
                    let _ = first.send(link);
                }
            }
        });
        let (listener, _udp) = desktop_listeners().await;
        let (status, mut statuses) = watch::channel(0usize);
        let registration = RelayHostRegistration::start(RelayHostConfig {
            endpoint: proxied,
            credential: credential.clone(),
            trust: identity.pin(),
            device_id: host_id,
            owner_key: [23; 32],
            local_port: listener.local_addr().unwrap().port(),
            peer_assist: RelayPeerAssistMode::Off,
            on_status: Some(Arc::new(move |state| {
                if state == RelayHostStatus::Online {
                    status.send_modify(|count| *count += 1);
                }
            })),
            on_peer_path: None,
        });
        statuses.wait_for(|count| *count == 1).await.unwrap();
        let mut config = viewer_config(endpoint.clone(), identity.pin(), viewer_credential, host_id);
        config.udp_enabled = false;
        let bridge = RelayViewerBridge::start(config).await.unwrap();
        let mut viewer = bridge.connect_tcp().await.unwrap();
        let (mut desktop, _) = listener.accept().await.unwrap();
        viewer.write_all(b"before").await.unwrap();
        let mut received = [0; 6];
        desktop.read_exact(&mut received).await.unwrap();
        assert_eq!(&received, b"before");

        registration_link.await.unwrap().abort();
        statuses.wait_for(|count| *count == 2).await.unwrap();
        desktop.write_all(b"after!").await.unwrap();
        viewer.read_exact(&mut received).await.unwrap();
        assert_eq!(&received, b"after!");
        bridge.stop();
        registration.stop();
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn host_requests_share_one_session_that_resumes_on_a_new_connection() {
    let directory = FixtureDir::new();
    let identity = Identity::new();
    let host_id = Uuid::new_v4();
    let (_relay, endpoint, credential, viewer_credential) = circuit_relay(&directory, &identity, host_id);
    timeout(WAIT, async {
        // Only the host's connections cross this proxy, which counts them and can cut them all.
        let proxy = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let proxied = RelayEndpoint { host: endpoint.host.clone(), port: proxy.local_addr().unwrap().port() };
        let upstream = (Ipv4Addr::LOCALHOST, endpoint.port);
        let links = Arc::new(Mutex::new(Vec::new()));
        let opened = Arc::new(AtomicUsize::new(0));
        let (accepted, counted) = (links.clone(), opened.clone());
        tokio::spawn(async move {
            while let Ok((mut inbound, _)) = proxy.accept().await {
                counted.fetch_add(1, Ordering::SeqCst);
                accepted.lock().unwrap().push(tokio::spawn(async move {
                    let mut outbound = TcpStream::connect(upstream).await.unwrap();
                    let _ = tokio::io::copy_bidirectional(&mut inbound, &mut outbound).await;
                }));
            }
        });
        let (listener, _udp) = desktop_listeners().await;
        let (status, mut statuses) = watch::channel(0usize);
        let registration = RelayHostRegistration::start(RelayHostConfig {
            endpoint: proxied,
            credential: credential.clone(),
            trust: identity.pin(),
            device_id: host_id,
            owner_key: [23; 32],
            local_port: listener.local_addr().unwrap().port(),
            peer_assist: RelayPeerAssistMode::Off,
            on_status: Some(Arc::new(move |state| {
                if state == RelayHostStatus::Online {
                    status.send_modify(|count| *count += 1);
                }
            })),
            on_peer_path: None,
        });
        statuses.wait_for(|count| *count == 1).await.unwrap();
        // The node's info reply tells the viewer about sessions; the host learnt it when registering.
        inspect_relay_node(&endpoint, &viewer_credential, &identity.pin(), None).await.unwrap();
        let mut config = viewer_config(endpoint.clone(), identity.pin(), viewer_credential, host_id);
        config.udp_enabled = false;
        let bridge = RelayViewerBridge::start(config).await.unwrap();
        let mut circuits = Vec::new();
        for _ in 0..2 {
            let mut viewer = bridge.connect_tcp().await.unwrap();
            let (mut desktop, _) = listener.accept().await.unwrap();
            viewer.write_all(b"before").await.unwrap();
            let mut received = [0; 6];
            desktop.read_exact(&mut received).await.unwrap();
            assert_eq!(&received, b"before");
            circuits.push((viewer, desktop));
        }
        // The registration's own connection, a session for the first circuit and one for the circuit hinted as bulk.
        assert_eq!(opened.load(Ordering::SeqCst), 3);

        for link in links.lock().unwrap().drain(..) {
            link.abort();
        }
        // More than one window, written while the host has no connection to the node.
        let payload: Vec<u8> = (0..600_000u32).map(|index| (index % 251) as u8).collect();
        for (viewer, desktop) in &mut circuits {
            let sent = payload.clone();
            let (mut reader, mut writer) = viewer.split();
            let (_, echoed) = tokio::join!(
                async {
                    writer.write_all(&sent).await.unwrap();
                },
                async {
                    let mut arrived = vec![0; payload.len()];
                    desktop.read_exact(&mut arrived).await.unwrap();
                    desktop.write_all(b"after!").await.unwrap();
                    arrived
                }
            );
            assert!(echoed == payload, "bytes were lost, repeated or reordered across the resume");
            let mut received = [0; 6];
            reader.read_exact(&mut received).await.unwrap();
            assert_eq!(&received, b"after!");
        }
        statuses.wait_for(|count| *count == 2).await.unwrap();
        // One connection resumed each session; the new registration is a stream on the first.
        assert_eq!(opened.load(Ordering::SeqCst), 5);
        let mut viewer = bridge.connect_tcp().await.unwrap();
        let (mut desktop, _) = listener.accept().await.unwrap();
        viewer.write_all(b"again!").await.unwrap();
        let mut received = [0; 6];
        desktop.read_exact(&mut received).await.unwrap();
        assert_eq!(&received, b"again!");
        assert_eq!(opened.load(Ordering::SeqCst), 5);
        bridge.stop();
        registration.stop();
        // Stopping releases the registration at once; the node would otherwise hold it for its grace.
        let (status, mut statuses) = watch::channel(false);
        let again = RelayHostRegistration::start(RelayHostConfig {
            endpoint,
            credential,
            trust: identity.pin(),
            device_id: host_id,
            owner_key: [23; 32],
            local_port: listener.local_addr().unwrap().port(),
            peer_assist: RelayPeerAssistMode::Off,
            on_status: Some(Arc::new(move |state| {
                status.send_replace(state == RelayHostStatus::Online);
            })),
            on_peer_path: None,
        });
        timeout(Duration::from_secs(3), statuses.wait_for(|online| *online)).await.unwrap().unwrap();
        again.stop();
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn each_desktop_has_its_own_authenticated_peer_lease_even_after_a_quick_reconnect() {
    let directory = FixtureDir::new();
    let identity = Identity::new();
    let host_id = Uuid::new_v4();
    let (_relay, endpoint, host, viewer) = circuit_relay(&directory, &identity, host_id);
    timeout(WAIT, async {
        let (listener, udp) = desktop_listeners().await;
        let registration = RelayHostRegistration::start(RelayHostConfig {
            endpoint: endpoint.clone(),
            credential: host,
            device_id: host_id,
            owner_key: [22; 32],
            local_port: listener.local_addr().unwrap().port(),
            trust: identity.pin(),
            peer_assist: RelayPeerAssistMode::On,
            on_status: None,
            on_peer_path: None,
        });
        while registration.status() != RelayHostStatus::Online {
            sleep(Duration::from_millis(20)).await;
        }
        let mut clients = Vec::new();
        let mut traces = std::collections::HashSet::new();
        for i in 1..=3u8 {
            let mut cfg = viewer_config(endpoint.clone(), identity.pin(), viewer.clone(), host_id);
            let (tx, mut rx) = watch::channel(RelayPeerPathState::Relay);
            cfg.peer_assist = RelayPeerAssistMode::On;
            cfg.on_peer_path = Some(Arc::new(move |path| {
                let _ = tx.send(path);
            }));
            let bridge = RelayViewerBridge::start(cfg).await.unwrap();
            let (events, latest) = watch::channel(None);
            bridge.observe_peer(Some(Arc::new(move |entry| {
                events.send_replace(Some(entry));
            })));
            let client = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            client.connect((Ipv4Addr::LOCALHOST, bridge.local_port())).await.unwrap();
            let mut buf = [0; 64];
            client.send(&[i]).await.unwrap();
            let (n, from) = udp.recv_from(&mut buf).await.unwrap();
            assert_eq!(&buf[..n], &[i]);
            udp.send_to(&[i + 10], from).await.unwrap();
            let n = client.recv(&mut buf).await.unwrap();
            assert_eq!(&buf[..n], &[i + 10]);
            // Neither a different socket nor an unscoped update when
            // multiple desktops coexist may claim this lease first.
            let observer = registration.assist_observer().unwrap();
            observer(client.local_addr().unwrap(), [111; 32].into());
            if i == 3 {
                registration.enable_peer_assist([100; 32]);
            }
            observer(from, [i; 32].into());
            bridge.enable_peer_assist([i; 32]);
            assert!(
                timeout(Duration::from_secs(3), rx.wait_for(|path| matches!(path, RelayPeerPathState::Direct(_)))).await.is_ok_and(|r| r.is_ok()),
                "desktop {i} never completed nomination"
            );
            let entry = latest.borrow().expect("direct path must publish a peer observation");
            assert_eq!(entry.state, rx.borrow().label());
            assert_eq!(entry.reason, 11);
            assert!(!entry.status_only);
            assert!(entry.peer_trace > 0 && traces.insert(entry.peer_trace));
            let values = serde_json::to_value(entry).unwrap();
            assert_eq!(values["nomination"], true);
            for key in ["checksIssued", "checksSent", "targets", "directReplies"] {
                assert!(values[key].as_u64().unwrap() > 0, "{key} missing from {values}");
            }
            bridge.observe_peer(None);
            if i == 1 {
                bridge.stop();
                sleep(Duration::from_millis(80)).await;
            } else {
                clients.push((bridge, client, from, rx));
            }
        }
        for (bridge, client, from, rx) in clients {
            assert!(matches!(*rx.borrow(), RelayPeerPathState::Direct(_)));
            let mut buf = [0; 64];
            udp.send_to(b"frame", from).await.unwrap();
            let n = client.recv(&mut buf).await.unwrap();
            assert_eq!(&buf[..n], b"frame");
            bridge.stop();
        }
        registration.stop();
    })
    .await
    .unwrap();
}
