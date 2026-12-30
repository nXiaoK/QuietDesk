//! Opt-in WinCheck diagnostics for account and device-ID connections.
use super::host::ACCOUNT_GRANT_ENDED;
use super::{HostActivity, HostNotice, network_runtime, serve_host_with_account};
use crate::win::approved_connections::ApprovedConnections;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::host::HostOptions;
use quietdesk_core::messages::StreamSettings;
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::tls;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;
use tokio::time::Instant;

/// Checks real account admission and revocation in an isolated diagnostic process.
pub fn verify_account_host(origin: &str, password: &str) -> std::result::Result<(), String> {
    use crate::win::account::{Account, AccountSlot, Phase, ShareState};
    use quietdesk_core::account::{AccountBridge, ExchangeResult};
    use serde_json::json;

    if !origin.starts_with("http://127.0.0.1:") {
        return Err("账号检查需要独立回环服务".into());
    }
    let root = std::env::temp_dir().join(format!("QuietDesk-AccountSessionCheck-{}", uuid::Uuid::new_v4()));
    let result = (|| {
        let login = |role: &str| -> std::result::Result<Account, String> {
            let key = *PairingKey::generate().map_err(|error| error.to_string())?.bytes();
            let account =
                Account::new_in(root.join(role), key, format!("{role} fixture"), origin, true, ShareState::default(), None).map_err(|error| error.message)?;
            account.request("account.login.password", json!({"username":"fixture-account","password":password})).map_err(|error| error.message)?;
            account.wake();
            let deadline = std::time::Instant::now() + Duration::from_secs(25);
            while std::time::Instant::now() < deadline {
                if account.snapshot().is_some_and(|state| state.phase == Phase::LoggedIn) {
                    return Ok(account);
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            account.stop();
            Err(format!("{role} 账号检查无法登录"))
        };
        let host = login("host")?;
        let viewer = login("viewer")?;
        let host_id = host.snapshot().expect("account logged in").device.uuid;
        let viewer_id = viewer.snapshot().expect("account logged in").device.uuid;
        let result = network_runtime().block_on(async {
            let (commands, receiver) = mpsc::unbounded_channel();
            let (events, mut event) = mpsc::unbounded_channel();
            let options = HostOptions {
                name: "Account fixture".into(),
                device_id: None,
                allow_control: false,
                clipboard: false,
                preferred: StreamSettings::new(1280, 30, 3),
                limit: StreamSettings::new(1280, 30, 3),
                modifiers: quietdesk_core::keymap::MacModifierMapping::CommandAsControl,
                preferred_display: None,
            };
            let activity = Arc::new(HostActivity::default());
            let host_task = tokio::spawn(serve_host_with_account(
                SocketAddr::from(([0; 4], 0)),
                None,
                Arc::new(Mutex::new(options)),
                receiver,
                activity.clone(),
                AccountSlot::fixture(host.clone()),
                None,
                None,
                move |notice| {
                    let _ = events.send(notice);
                },
            ));
            let checked = async {
                let Some(HostNotice::Listening(listener)) = event.recv().await else {
                    return Err("账号被控检查没有启动监听".into());
                };
                let port = listener.local_addr().map_err(|error| error.to_string())?.port();
                host.request("account.host.set", json!({"sharing":true,"port":port,"udp":false,"lan":[]})).map_err(|error| error.message)?;
                drop(listener);
                let legacy = PairingKey::generate().map_err(|error| error.to_string())?;
                if tls::connect("127.0.0.1", port, &legacy).await.is_ok() {
                    return Err("无配对码的主机接受了旧 TLS 入口".into());
                }
                let exchange = || async {
                    let tcp = TcpStream::connect(("127.0.0.1", port)).await.map_err(|error| error.to_string())?;
                    let account = quietdesk_core::account_exchange::request_account(tcp, &viewer, host_id).await.map_err(|error| error.to_string())?;
                    match account {
                        ExchangeResult::Approved { credential, .. } => Ok(credential),
                        _ => Err("同账号握手未获授权".to_owned()),
                    }
                };
                let credential = exchange().await?;
                verify_standalone_channels(&credential, port, &root, &mut event).await.map_err(|error| error.to_string())?;
                if activity.connected() {
                    return Err("独立通道启动了桌面捕获".into());
                }
                let connect = |credential: quietdesk_core::account::AccountCredential| async move {
                    let mut stream = tls::connect_trusted("127.0.0.1", port, credential.id, &credential.key).await.map_err(|error| error.to_string())?;
                    let _ = quietdesk_core::viewer::read_initial_hello(&mut stream).await.map_err(|error| error.to_string())?;
                    Ok::<_, String>(stream)
                };
                let stream = connect(credential.clone()).await?;
                if !activity.connected() {
                    return Err("账号会话没有进入已连接状态".into());
                }
                let second = exchange().await?;
                if second.id == credential.id || !activity.connected() {
                    return Err("已有会话期间的账号握手未正确独立完成".into());
                }
                host.request("account.settings.set", json!({"accountDirect":false})).map_err(|error| error.message)?;
                host.request("account.settings.set", json!({"accountDirect":true})).map_err(|error| error.message)?;
                while let Some(notice) = event.recv().await {
                    if let HostNotice::Ended(reason) = notice {
                        if reason != ACCOUNT_GRANT_ENDED {
                            return Err("关闭直连后未按撤销凭据结束会话".into());
                        }
                        break;
                    }
                }
                for old in [credential, second] {
                    if tls::connect_trusted("127.0.0.1", port, old.id, &old.key).await.is_ok() {
                        return Err("重新启用直连恢复了旧会话凭据".into());
                    }
                }
                drop(stream);
                let credential = exchange().await?;
                let stream = connect(credential.clone()).await?;
                host.request("account.devices.remove", json!({"uuid":viewer_id})).map_err(|error| error.message)?;
                let mut revoked = false;
                while let Some(notice) = event.recv().await {
                    if let HostNotice::Ended(reason) = notice {
                        revoked = reason == ACCOUNT_GRANT_ENDED;
                        break;
                    }
                }
                if !revoked || activity.connected() || tls::connect_trusted("127.0.0.1", port, credential.id, &credential.key).await.is_ok() {
                    return Err("已撤销设备仍可使用旧账号会话凭据".into());
                }
                drop(stream);
                Ok::<_, String>(())
            };
            let result = tokio::time::timeout(Duration::from_secs(35), checked).await.unwrap_or_else(|_| Err("账号被控撤销检查超时".into()));
            drop(commands);
            let _ = tokio::time::timeout(Duration::from_secs(5), host_task).await;
            result
        });
        viewer.stop();
        host.stop();
        result
    })();
    let cleanup = crate::win::account::remove_check_directory(root);
    match (result, cleanup) {
        (Err(error), _) => Err(error),
        (Ok(()), Err(error)) => Err(format!("无法清理隔离账号会话检查：{error}")),
        (Ok(()), Ok(())) => Ok(()),
    }
}

async fn verify_standalone_channels(
    credential: &quietdesk_core::account::AccountCredential,
    port: u16,
    fixture: &std::path::Path,
    event: &mut mpsc::UnboundedReceiver<HostNotice>,
) -> Result<()> {
    use quietdesk_core::file_transfer::FileTransferViewer;
    use quietdesk_core::port_mapping::{PortMappingState, PortMappingTarget, PortMappingViewer, PortMappingViewerConfig};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use uuid::Uuid;

    let name = format!("wincheck-{}.bin", Uuid::new_v4());
    let received = crate::win::clipboard_session::storage_root()?.with_file_name("Files").join("Received").join(&name);
    struct Uploaded(std::path::PathBuf);
    impl Drop for Uploaded {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }
    let _uploaded = Uploaded(received);
    let source = fixture.join(&name);
    let bytes: Vec<_> = (0..290_011).map(|index| (index % 251) as u8).collect();
    tokio::fs::write(&source, &bytes).await?;
    let stream = tls::connect_trusted_files("127.0.0.1", port, credential.id, &credential.key).await?;
    let mut files = FileTransferViewer::connect(stream, "WinCheck").await?;
    files.upload(&source, "/".into(), |_, _| {}).await?;
    let downloaded = fixture.join("standalone-download.bin");
    files.download(format!("/{name}"), &downloaded, |_, _| {}).await?;
    if openssl::sha::sha256(&tokio::fs::read(&downloaded).await?) != openssl::sha::sha256(&bytes) {
        return Err(DeskError::invalid("独立文件通道 SHA-256 检查失败"));
    }

    let echo = TcpListener::bind(("127.0.0.1", 0)).await?;
    let target = PortMappingTarget::new("127.0.0.1", echo.local_addr()?.port())?;
    let mapping = PortMappingViewer::start_trusted(
        PortMappingViewerConfig {
            remote_host: "127.0.0.1".into(),
            remote_port: port,
            key: credential.key.clone(),
            target: target.clone(),
            local_port: 0,
            device_id: None,
            on_state: None,
        },
        credential.id,
        credential.scope,
    );
    loop {
        match event.recv().await {
            Some(HostNotice::MappingApproval { target: requested, reply, .. }) if requested == target => {
                let _ = reply.send(true);
                break;
            }
            Some(_) => {}
            None => return Err(DeskError::invalid("未收到端口映射审批")),
        }
    }
    loop {
        match mapping.current_state() {
            PortMappingState::Listening { .. } => break,
            PortMappingState::Failed(reason) => return Err(DeskError::invalid(reason)),
            _ => tokio::time::sleep(Duration::from_millis(20)).await,
        }
    }
    let mut pipe = TcpStream::connect(("127.0.0.1", mapping.bound_local_port())).await?;
    let exercise = async {
        pipe.write_all(b"loopback mapping").await?;
        let mut answer = [0; 16];
        pipe.read_exact(&mut answer).await?;
        if &answer == b"loopback mapping" { Ok(()) } else { Err(DeskError::invalid("端口映射数据不匹配")) }
    };
    let service = async {
        let (mut conn, _) = echo.accept().await?;
        let mut bytes = [0; 16];
        conn.read_exact(&mut bytes).await?;
        conn.write_all(&bytes).await?;
        Ok::<(), DeskError>(())
    };
    tokio::try_join!(exercise, service)?;
    Ok(())
}

/// Exercises the packaged listener, account helper, relay route and DPAPI without opening the workstation UI.
pub fn verify_id_connection(manifest: &str, host_password: &str, viewer_password: &str) -> std::result::Result<(), String> {
    use crate::win::account::{Account, AccountSlot, Phase, ShareState};
    use crate::win::account_host::ApprovalChoice;
    use crate::win::account_routes::ViewerTarget as AccountTarget;
    use crate::win::settings::SavedIdTrust;
    use quietdesk_core::account::{AccountBridge, DeviceId};
    use quietdesk_core::tls::CredentialScope;
    use serde::Deserialize;
    use serde_json::json;

    #[derive(Deserialize)]
    struct Accounts {
        host: String,
        viewer: String,
    }

    #[derive(Deserialize)]
    struct Fixture {
        origin: String,
        fingerprint: String,
        accounts: Accounts,
    }

    let fixture: Fixture = serde_json::from_str(manifest).map_err(|_| "设备 ID 检查缺少测试服务配置".to_owned())?;
    if !fixture.origin.starts_with("https://127.0.0.1:") {
        return Err("设备 ID 检查需要独立回环服务".into());
    }
    let root = std::env::temp_dir().join(format!("QuietDesk-IdSessionCheck-{}", uuid::Uuid::new_v4()));
    let result = (|| {
        let login = |role: &str, username: &str, password: &str| -> std::result::Result<Account, String> {
            let key = *PairingKey::generate().map_err(|error| error.to_string())?.bytes();
            let account =
                Account::new_in(root.join(role), key, format!("{role} ID fixture"), "", false, ShareState::default(), None).map_err(|error| error.message)?;
            account.request("account.server.set", json!({"url":fixture.origin,"fingerprint":fixture.fingerprint})).map_err(|error| error.message)?;
            account.request("account.login.password", json!({"username":username,"password":password})).map_err(|error| error.message)?;
            account.wake();
            let deadline = std::time::Instant::now() + Duration::from_secs(25);
            while std::time::Instant::now() < deadline {
                if account.snapshot().is_some_and(|state| state.phase == Phase::LoggedIn) {
                    return Ok(account);
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            account.stop();
            Err(format!("{role} 测试账号无法登录"))
        };
        let host = login("host", &fixture.accounts.host, host_password)?;
        let viewer = login("viewer", &fixture.accounts.viewer, viewer_password)?;
        let result = network_runtime().block_on(async {
            let (commands, receiver) = mpsc::unbounded_channel();
            let (events, mut event) = mpsc::unbounded_channel();
            let options = HostOptions {
                name: "Synthetic Windows ID host".into(),
                device_id: None,
                allow_control: false,
                clipboard: false,
                preferred: StreamSettings::new(1280, 30, 3),
                limit: StreamSettings::new(1280, 30, 3),
                modifiers: quietdesk_core::keymap::MacModifierMapping::CommandAsControl,
                preferred_display: None,
            };
            let host_slot = AccountSlot::fixture(host.clone());
            let host_task = tokio::spawn(serve_host_with_account(
                SocketAddr::from(([0; 4], 0)),
                None,
                Arc::new(Mutex::new(options)),
                receiver,
                Arc::new(HostActivity::default()),
                host_slot.clone(),
                None,
                None,
                move |notice| {
                    let _ = events.send(notice);
                },
            ));
            let checked = async {
                let Some(HostNotice::Listening(listener)) = event.recv().await else {
                    return Err("设备 ID 检查没有启动共享监听".into());
                };
                let port = listener.local_addr().map_err(|error| error.to_string())?.port();
                host_slot.share(ShareState { sharing: true, port, udp: false, lan: Vec::new() });
                host.request("idconnect.set", json!({"permission":"confirm","lockAfterSession":false})).map_err(|error| error.message)?;
                host.wake();
                let (nid, code) = loop {
                    if let Some(state) = host.snapshot()
                        && let Some(id) = state.id_connect.as_ref()
                        && id.available
                        && id.permission == "confirm"
                        && !id.code.is_empty()
                    {
                        break (DeviceId::parse(&state.device.nid.to_string()).map_err(|error| error.to_string())?, id.code.clone());
                    }
                    tokio::time::sleep(Duration::from_millis(75)).await;
                };
                let deadline = Instant::now() + Duration::from_secs(20);
                loop {
                    match crate::win::account_relay::host_relay_online(host.clone()).await {
                        Ok(true) => break,
                        _ if Instant::now() < deadline => tokio::time::sleep(Duration::from_millis(500)).await,
                        Ok(false) => return Err("中继没有登记 Windows 被控端".into()),
                        Err(error) => return Err(format!("无法验证 Windows 被控端的中继登记：{error}")),
                    }
                }
                let member = viewer.snapshot().and_then(|state| state.membership()).ok_or_else(|| "测试主控未登录".to_owned())?;
                let open = async {
                    for attempt in 0..3 {
                        let target = AccountTarget::new(viewer.clone(), member.clone(), nid, None, Some(code.clone()), None);
                        match target.connect(None).await {
                            Ok(connected) => return Ok(connected),
                            Err(DeskError::Network(error)) if attempt < 2 => {
                                log::debug!("waiting for the synthetic host relay: {error}");
                                tokio::time::sleep(Duration::from_millis(500)).await;
                            }
                            Err(error) => return Err(error.to_string()),
                        }
                    }
                    unreachable!("the final attempt returns its result")
                };
                tokio::pin!(open);
                let mut confirms = 0;
                let (stream, _, route) = loop {
                    tokio::select! {
                        result = &mut open => break result?,
                        notice = event.recv() => {
                            let Some(notice) = notice else { return Err("Windows 被控事件通道过早关闭".to_owned()); };
                            if let HostNotice::AccountApproval(approval) = notice {
                                if approval.account.is_none() || approval.visitor.as_ref().is_none_or(|visit| {
                                    host.snapshot().and_then(|state| state.membership()).as_ref() != Some(&visit.owner)
                                }) {
                                    return Err("ID 确认没有绑定本机账号和已验证来访".to_owned());
                                }
                                confirms += 1;
                                let _ = approval.reply.send(ApprovalChoice::Trust);
                            }
                        }
                    }
                };
                if confirms != 1 || route.credential.scope != CredentialScope::Desktop || !route.credential.persistent || !route.label().starts_with("平台中继")
                {
                    return Err("Windows ID 会话未使用经确认的桌面凭据与平台中继".into());
                }
                let id = route.credential.id;
                let peer = route.device.uuid;
                let record = SavedIdTrust::store(member.clone(), peer, &route.credential).map_err(|error| error.to_string())?;
                let encoded = serde_json::to_string(&record).map_err(|error| error.to_string())?;
                if encoded.contains(&route.credential.key.code()) || encoded.contains(&code) {
                    return Err("持久化记录包含明文验证码或密钥".into());
                }
                let saved: SavedIdTrust = serde_json::from_str(&encoded).map_err(|error| error.to_string())?;
                let credential = saved.load(&member, peer).ok_or_else(|| "DPAPI 无法读取受信任的 ID 凭据".to_owned())?;
                drop(stream);
                drop(route);
                loop {
                    match event.recv().await {
                        Some(HostNotice::Ended(_)) => break,
                        None => return Err("初次连接结束前被控事件通道已关闭".into()),
                        _ => {}
                    }
                }
                let target = AccountTarget::new(viewer.clone(), member.clone(), nid, Some(peer), None, Some(credential));
                let (stream, _, route) = target.connect(None).await.map_err(|error| error.to_string())?;
                if route.credential.id != id {
                    return Err("Windows 未用受信任凭据进入新的账号会话".into());
                }
                ApprovedConnections::for_account().and_then(|store| store.revoke(id)).map_err(|error| error.to_string())?;
                while let Some(notice) = event.recv().await {
                    match notice {
                        HostNotice::AccountApproval(_) => return Err("长期凭据重连触发了重复确认".into()),
                        HostNotice::Ended(reason) => {
                            if reason != ACCOUNT_GRANT_ENDED {
                                return Err("撤销后会话没有以账号授权撤销结束".into());
                            }
                            drop(stream);
                            drop(route);
                            let result = target.connect(None).await;
                            if !matches!(result, Err(DeskError::Pairing(_))) || !target.take_secret_required() {
                                return Err("撤销后没有回到验证码入口".into());
                            }
                            return Ok(());
                        }
                        _ => {}
                    }
                }
                Err("Windows 被控事件通道过早关闭".into())
            };
            let result = tokio::time::timeout(Duration::from_secs(70), checked).await;
            drop(commands);
            let _ = tokio::time::timeout(Duration::from_secs(8), host_task).await;
            result.unwrap_or_else(|_| Err("Windows 设备 ID 回环检查超时".into()))
        });
        host.stop();
        viewer.stop();
        result
    })();
    let _ = crate::win::account::remove_check_directory(root);
    result
}
