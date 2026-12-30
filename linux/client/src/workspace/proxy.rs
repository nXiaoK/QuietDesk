//! The active set is frozen at process start. Editor changes are applied
//! together at the next launch, including new account and viewer processes.
use super::*;
use quietdesk_core::outbound_proxy::{self, Profile, Scope};
use quietdesk_desktop_native::proxy;
use std::{path::Path, sync::OnceLock};

static ACTIVE: OnceLock<Value> = OnceLock::new();

fn file(scope: Scope) -> &'static str {
    match scope {
        Scope::Account => "proxy-account.qdv",
        Scope::Relay => "proxy-relay.qdv",
        Scope::Direct => "proxy-direct.qdv",
    }
}
fn load(dir: &Path) -> Value {
    let mut scopes = json!({});
    for scope in Scope::ALL {
        // A present but unreadable scope must remain required. An invalid
        // profile is rejected by the core before any socket is opened.
        match private::load::<Option<Value>>(dir, file(scope)) {
            Ok(None) => {}
            Ok(Some(value)) => scopes[scope.id()] = value,
            Err(_) => scopes[scope.id()] = Value::Null,
        }
    }
    scopes
}
pub(crate) fn install() -> crate::Result<()> {
    let dir = crate::account::state_directory()?;
    let scopes = ACTIVE.get_or_init(|| load(&dir));
    outbound_proxy::configure(scopes);
    Ok(())
}
pub(super) fn child() -> Value {
    let mut scopes = json!({});
    if let Some(active) = ACTIVE.get() {
        for key in ["direct", "relay"] {
            if let Some(value) = active.get(key) {
                scopes[key] = value.clone()
            }
        }
    }
    scopes
}
fn view(values: &Value) -> rpc::ProxyState {
    let profiles = Scope::ALL
        .into_iter()
        .map(|scope| {
            let config = values.get(scope.id());
            let fields = config.and_then(|v| {
                Profile::parse(v.clone()).ok()?;
                Some((
                    v["protocol"].as_str()?.to_owned(),
                    v["host"].as_str()?.to_owned(),
                    v["port"].as_u64()?.to_string(),
                    v["username"].as_str().is_some_and(|x| !x.is_empty()),
                ))
            });
            proxy::project(scope, config.is_some(), fields)
        })
        .collect();
    rpc::ProxyState { profiles }
}
impl Desk {
    pub fn proxy_state(&mut self) -> rpc::ProxyState {
        self.proxy
            .get_or_insert_with(|| view(&load(&self.directory)))
            .clone()
    }
    pub fn save_proxy(&mut self, op: rpc::Operation) -> Result<(), Failure> {
        let rpc::Operation::SaveProxy(input) = op else {
            return Err("stale".into());
        };
        let scope = proxy::scope(input.profile.scope);
        let draft = proxy::validate(input, self.prefs.english())?;
        private::save(&self.directory, file(scope), &draft).map_err(|_| {
            Failure::reason(self.t("代理配置保存失败。", "Cannot save the proxy settings."))
        })?;
        self.proxy = None;
        self.message = Some(
            self.t(
                "已保存，重新打开 QuietDesk 后生效。",
                "Saved. Relaunch QuietDesk to apply.",
            )
            .into(),
        );
        Ok(())
    }
}
#[test]
fn each_profile_is_private_and_a_damaged_record_is_never_treated_as_disabled() {
    let dir = std::env::temp_dir().join(token());
    DirBuilder::new().mode(0o700).create(&dir).unwrap();
    let value = json!({"protocol":"socks5","host":"localhost","port":1080,"username":"private-test-user","password":"private-test-secret"});
    private::save(&dir, file(Scope::Direct), &value).unwrap();
    let profiles = load(&dir);
    assert!(profiles.get("account").is_none() && profiles.get("relay").is_none());
    let data = serde_json::to_string(&view(&profiles)).unwrap();
    assert!(!data.contains("private-test") && data.contains("localhost"));
    fs::write(dir.join(file(Scope::Direct)), b"damaged").unwrap();
    let settings = load(&dir);
    assert!(settings.get("direct").is_some());
    assert!(
        view(&settings)
            .profiles
            .iter()
            .any(|profile| profile.unreadable && profile.profile.enabled)
    );
    fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
#[ignore = "uses a process-wide policy override and a private loopback listener"]
async fn isolated_proxy_requires_the_tunnel_for_direct_connections() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;
    assert_eq!(
        std::env::var("QUIETDESK_ISOLATED_PROXY").as_deref(),
        Ok("1")
    );
    let direct = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let proxy = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let dest = direct.local_addr().unwrap();
    let config = json!({"direct":{"protocol":"connect","host":"127.0.0.1","port":proxy.local_addr().unwrap().port()},"relay":null,"account":null});
    outbound_proxy::configure(&config);
    assert!(outbound_proxy::account_startup().is_err());
    let proxy_task = tokio::spawn(async move {
        let (mut tcp, _) = proxy.accept().await.unwrap();
        let mut bytes = vec![];
        while !bytes.ends_with(b"\r\n\r\n") {
            bytes.push(tcp.read_u8().await.unwrap());
            assert!(bytes.len() < 2048)
        }
        assert!(bytes.starts_with(format!("CONNECT {dest} ").as_bytes()));
        tcp.write_all(b"HTTP/1.1 403 Forbidden\r\n\r\n")
            .await
            .unwrap();
    });
    let link = tls_test(&dest).await;
    assert!(link.is_err());
    proxy_task.await.unwrap();
    assert!(
        outbound_proxy::connect(
            Scope::Relay,
            "127.0.0.1",
            dest.port(),
            Duration::from_secs(1)
        )
        .await
        .is_err()
    );
    assert!(
        tokio::time::timeout(Duration::from_millis(100), direct.accept())
            .await
            .is_err()
    );
    outbound_proxy::configure(&json!({}));
}
#[cfg(test)]
async fn tls_test(
    addr: &std::net::SocketAddr,
) -> quietdesk_core::error::Result<quietdesk_core::tls::SecureStream> {
    quietdesk_core::tls::dial_device(
        &addr.ip().to_string(),
        addr.port(),
        &quietdesk_core::PairingKey::generate()?,
        None,
    )
    .await
}
