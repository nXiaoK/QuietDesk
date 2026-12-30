//! Opt-in WinCheck fixture. The native host admission and account control transport
//! are real. An in-memory payload stands in for desktop capture in Wine.
use super::{HostOpening, open_host_connection};
use crate::session_runtime::network_runtime;
use crate::win::account::{Account, AccountSlot, ShareState};
use crate::win::account_helper::{ViewerRoute, ViewerTarget};
use crate::win::account_host::Host;
use crate::win::account_routes;
use crate::win::route_history::Reason;
use quietdesk_core::account::{AccountBridge, AccountRoute, DeviceId, RoutePlan};
use quietdesk_core::account_exchange::{HostExchangeResult, UnattendedAnswer, serve_unattended};
use quietdesk_core::display::{DisplayControl, RemoteDisplayInfo};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::messages::{Hello, StreamSettings};
use quietdesk_core::outbound_proxy;
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::pairing_approval::{Incoming, classify};
use quietdesk_core::reliability;
use quietdesk_core::tls::SecureStream;
use quietdesk_core::unattended_password::{PIN_INVALID, PIN_REQUIRED};
use quietdesk_core::viewer::ViewerCommand;
use quietdesk_core::wire::{self, Message, MessageKind};
use serde::Deserialize;
use serde_json::json;
use std::net::Ipv4Addr;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;
use tokio::task::JoinSet;
use uuid::Uuid;

const PRIMARY: Ipv4Addr = Ipv4Addr::new(198, 18, 0, 1);
const SECONDARY: Ipv4Addr = Ipv4Addr::new(198, 18, 0, 2);
const QUALITY: StreamSettings = StreamSettings::new(1280, 30, 3);

#[derive(Deserialize)]
struct Fixture {
    origin: String,
    fingerprint: String,
}

pub fn verify_account_failover(manifest: &str, password: &str) -> std::result::Result<(), String> {
    let fixture: Fixture = serde_json::from_str(manifest).map_err(|_| "invalid account failover manifest")?;
    if !fixture.origin.starts_with("https://127.0.0.1:") {
        return Err("account failover requires an isolated loopback service".into());
    }
    let root = std::env::temp_dir().join(format!("QuietDesk-AccountFailover-{}", Uuid::new_v4()));
    let result = network_runtime().block_on(async {
        let mut accounts = Vec::new();
        let result = tokio::time::timeout(Duration::from_secs(80), async {
            for (role, username) in [("host", "fixture-account"), ("viewer", "fixture-account"), ("outsider", "fixture-outsider")] {
                let account = Account::new_in(
                    root.join(role),
                    *PairingKey::generate().map_err(|error| error.to_string())?.bytes(),
                    format!("Synthetic {role}"),
                    "",
                    false,
                    ShareState::default(),
                    None,
                )
                .map_err(|error| error.message)?;
                accounts.push(account);
                login(accounts.last().unwrap(), &fixture, username, password).await?;
            }
            check(&accounts[0], &accounts[1], &accounts[2]).await
        })
        .await
        .map_err(|_| "ordinary account failover check timed out".to_owned())
        .and_then(|result| result);
        outbound_proxy::configure(&json!({}));
        for account in accounts {
            account.stop();
        }
        result
    });
    let cleanup = crate::win::account::remove_check_directory(root).map_err(|error| error.to_string());
    result.and(cleanup)
}

async fn login(account: &Account, fixture: &Fixture, username: &str, password: &str) -> std::result::Result<(), String> {
    account.request("account.server.set", json!({"url":fixture.origin,"fingerprint":fixture.fingerprint})).map_err(|error| error.message)?;
    account.request("account.login.password", json!({"username":username,"password":password})).map_err(|error| error.message)?;
    account.wake();
    while account.snapshot().and_then(|state| state.membership()).is_none() {
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    Ok(())
}

async fn serve_lane(listener: TcpListener, host: Host, device: Uuid, accepts: Arc<AtomicUsize>, lane: Ipv4Addr) -> Result<()> {
    let hello = Message::json(
        MessageKind::Hello,
        &json!({
            "version": wire::VERSION, "name": "Synthetic account failover host", "deviceID": device,
            "width": 1280, "height": 720, "canControl": false, "settings": QUALITY,
        }),
    )?
    .framed()?;
    let selected = u32::from(lane.octets()[3]);
    let display = DisplayControl::State { displays: vec![RemoteDisplayInfo::new(selected, "Synthetic display", 1280, 720, true)], selected, video_state: None }
        .message()?
        .framed()?;
    let mut clients = JoinSet::new();
    loop {
        tokio::select! {
            result = listener.accept() => {
                let (tcp, _) = result?;
                accepts.fetch_add(1, Relaxed);
                let host = host.clone();
                let hello = hello.clone();
                let display = display.clone();
                clients.spawn(async move {
                    match open_host_connection(tcp, None, None, "Synthetic account host".into(), host.clone(), false).await? {
                        HostOpening::AccountExchange(tcp) => host.exchange(tcp, None, None, |_| {}).await,
                        HostOpening::Control { mut stream, grant: Some(_) } => {
                            stream.write_all(&hello).await?;
                            let subscription = wire::read_message(&mut stream).await?.ok_or_else(|| DeskError::invalid("missing display subscription"))?;
                            if subscription.kind != MessageKind::DisplayControl || DisplayControl::read(&subscription)? != DisplayControl::Subscribe {
                                return Err(DeskError::invalid("expected display subscription"));
                            }
                            stream.write_all(&display).await?;
                            tokio::io::copy(&mut stream, &mut tokio::io::sink()).await?;
                            Ok(())
                        }
                        _ => Err(DeskError::invalid("unexpected fixture host entry")),
                    }
                });
            }
            _ = clients.join_next(), if !clients.is_empty() => {}
        }
    }
}

async fn prove_payload(stream: &mut SecureStream, message: Message, route: &account_routes::ViewerRoute, device: Uuid, lane: Ipv4Addr) -> Result<()> {
    let hello: Hello = message.read_json()?;
    if hello.device_id != Some(device) || route.device.uuid != device || !route.valid() {
        return Err(DeskError::invalid("ordinary account transport returned a different target or invalid grant"));
    }
    stream.write_all(&DisplayControl::Subscribe.message()?.framed()?).await?;
    let update = wire::read_message(stream).await?.ok_or_else(|| DeskError::invalid("missing synthetic display state"))?;
    if update.kind != MessageKind::DisplayControl
        || !matches!(DisplayControl::read(&update)?, DisplayControl::State { selected, displays, .. }
            if selected == u32::from(lane.octets()[3])
                && displays == [RemoteDisplayInfo::new(selected, "Synthetic display", 1280, 720, true)])
    {
        return Err(DeskError::invalid("synthetic display state did not come from the expected lane"));
    }
    Ok(())
}

async fn check(host: &Account, viewer: &Account, outsider: &Account) -> std::result::Result<(), String> {
    let peer = host.snapshot().ok_or("missing host snapshot")?.device.clone();
    let nid = DeviceId::parse(&peer.nid.to_string()).map_err(|error| error.to_string())?;
    let membership = viewer.snapshot().and_then(|state| state.membership()).ok_or("missing viewer membership")?;
    let target = |uuid| ViewerTarget::account(account_routes::ViewerTarget::new(viewer.clone(), membership.clone(), nid, Some(uuid), None, None));
    let primary = TcpListener::bind((PRIMARY, 0)).await.map_err(|error| error.to_string())?;
    let port = primary.local_addr().map_err(|error| error.to_string())?.port();
    let backup = TcpListener::bind((SECONDARY, port)).await.map_err(|error| error.to_string())?;
    let slot = AccountSlot::fixture(host.clone());
    slot.share(ShareState { sharing: true, port, udp: false, lan: vec![PRIMARY.into(), SECONDARY.into()] });
    // Report the fixture prefix explicitly. Wine interface enumeration varies by runner.
    viewer
        .request("account.host.set", json!({"sharing":false,"port":0,"udp":false,"lan":[],"lanPrefixes":["198.18.0.0/24"]}))
        .map_err(|error| error.message)?;
    let server = Host::new(slot);
    let a = Arc::new(AtomicUsize::new(0));
    let b = Arc::new(AtomicUsize::new(0));
    let mut lanes = JoinSet::new();

    tokio::time::timeout(Duration::from_secs(30), async {
        loop {
            if viewer.peer_cutoff(&membership, peer.uuid).is_some()
                && let Ok(reply) = viewer.request("account.routes", json!({"nid":peer.nid,"ticketRelay":true}))
            {
                let plan = serde_json::from_value::<RoutePlan>(reply).map_err(|error| error.to_string())?;
                let expected = [PRIMARY, SECONDARY].map(|lane| AccountRoute::Lan { host: lane.into(), port });
                if matches!(plan, RoutePlan::Account { target, routes } if target.uuid == peer.uuid && target.nid == nid && routes == expected) {
                    return Ok(());
                }
                return Err("ordinary account directory published unexpected candidates".to_owned());
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .map_err(|_| "ordinary account directory did not publish both LAN candidates")??;

    check_pin_prompt(&target(peer.uuid), &primary, host).await?;
    let stop_primary = lanes.spawn(serve_lane(primary, server.clone(), peer.uuid, a.clone(), PRIMARY));
    lanes.spawn(serve_lane(backup, server, peer.uuid, b.clone(), SECONDARY));
    let started = Instant::now();
    let viewer_target = target(peer.uuid);
    let (mut stream, hello, route) = connect(&viewer_target).await.map_err(|error| format!("primary connection: {error}"))?;
    prove_payload(&mut stream, hello, &route, peer.uuid, PRIMARY).await.map_err(|error| error.to_string())?;
    if route.selection != Some(Reason::ConfiguredOrder) || a.load(Relaxed) != 2 || b.load(Relaxed) != 0 {
        return Err("the ordinary account connection did not initially select only the primary".into());
    }
    println!("PASS ordinary account baseline lane=A diagnostic={} business_data_ms={}", route.label(), started.elapsed().as_millis());

    let wrong = target(Uuid::new_v4()).connect_prepared(None, None).await;
    if !matches!(wrong, Err(DeskError::Invalid(ref message)) if message.contains("目标与保存的设备不一致")) || a.load(Relaxed) != 2 || b.load(Relaxed) != 0
    {
        return Err("wrong saved target was not rejected before opening a route".into());
    }
    let tcp = TcpStream::connect((PRIMARY, port)).await.map_err(|error| error.to_string())?;
    use quietdesk_core::account_exchange::{ExchangeError, ViewerExchangeError, request_account};
    let outsider_result = request_account(tcp, outsider, peer.uuid).await;
    let Err(ViewerExchangeError::InvalidHostReply(ExchangeError::Bridge(rejection))) = outsider_result else {
        return Err("a different account did not reject the host certificate during QDAX".into());
    };
    if rejection.code != "handshake" || a.load(Relaxed) != 3 || b.load(Relaxed) != 0 {
        return Err(format!("unexpected foreign account outcome: {}", rejection.message));
    }
    println!("PASS wrong saved target refused before dialing and foreign account refused at QDAX host proof diagnostic={}", rejection.message);

    let outage = Instant::now();
    stop_primary.abort();
    if wire::read_message(&mut stream).await.is_ok_and(|message| message.is_some()) {
        return Err("primary stream remained readable after outage".into());
    }
    let interruption = outage.elapsed();
    let stopped = lanes.join_next().await;
    if !stopped.is_some_and(|result| result.is_err_and(|error| error.is_cancelled())) {
        return Err("primary fixture listener did not close".into());
    }
    drop((stream, route));
    let reopened = Instant::now();
    let (mut stream, hello, route) = connect(&viewer_target).await.map_err(|error| format!("secondary connection: {error}"))?;
    prove_payload(&mut stream, hello, &route, peer.uuid, SECONDARY).await.map_err(|error| error.to_string())?;
    if route.selection != Some(Reason::ConnectionFailed) || b.load(Relaxed) != 2 {
        return Err("backup was not selected after a failed attempt on the prior route".into());
    }
    println!(
        "PASS ordinary account failover lane=B diagnostic={} loss_ms={} retry_to_business_data_ms={} outage_to_business_data_ms={}",
        route.label(),
        interruption.as_millis(),
        reopened.elapsed().as_millis(),
        outage.elapsed().as_millis()
    );

    check_proxy_and_cancel(&target(peer.uuid), port, &b).await
}

async fn check_pin_prompt(target: &ViewerTarget, listener: &TcpListener, host: &Account) -> std::result::Result<(), String> {
    const WRONG: &str = "004271";
    let serving = async {
        for (expected, reason) in [("", PIN_REQUIRED), (WRONG, PIN_INVALID)] {
            let (mut tcp, _) = listener.accept().await.map_err(|error| error.to_string())?;
            if classify(&mut tcp).await.map_err(|error| error.to_string())? != Incoming::Exchange {
                return Err("the unattended attempt did not open QDAX".to_owned());
            }
            let result = serve_unattended(tcp, host, |decision| async move {
                if decision.peer.same_account && decision.unattended_pin.as_deref() == Some(expected) {
                    UnattendedAnswer::Reject(reason)
                } else {
                    UnattendedAnswer::Deny
                }
            })
            .await
            .map_err(|error| error.to_string())?;
            if result != (HostExchangeResult::Rejected { reason: reason.into() }) {
                return Err("unexpected account identity or PIN in the encrypted exchange".into());
            }
        }
        Ok(())
    };
    let connecting = async {
        let ask = |incorrect: bool, reply: tokio::sync::oneshot::Sender<String>| {
            if !incorrect {
                let _ = reply.send(WRONG.into());
            }
        };
        match target.connect_prepared(None, Some(&ask)).await {
            Err(DeskError::Invalid(message)) if message == crate::win::localization::Message::pin_cancelled.text() => Ok(()),
            _ => Err("cancelling the incorrect-PIN prompt did not end the account attempt".to_owned()),
        }
    };
    tokio::try_join!(serving, connecting)?;
    println!("PASS desktop PIN challenge, incorrect password retry and cancellation");
    Ok(())
}

async fn connect(target: &ViewerTarget) -> Result<(SecureStream, Message, Box<account_routes::ViewerRoute>)> {
    let connection = target.connect_prepared(None, None).await?;
    let (ViewerRoute::Account(route), Some(hello)) = (connection.route, connection.initial_hello) else {
        return Err(DeskError::invalid("the product entry did not open an ordinary account connection"));
    };
    Ok((connection.stream, hello, route))
}

async fn proxy_request(listener: &TcpListener, lane: Ipv4Addr, port: u16) -> std::result::Result<TcpStream, String> {
    let (tcp, _) = listener.accept().await.map_err(|error| error.to_string())?;
    let mut stream = BufReader::new(tcp);
    let mut line = String::new();
    stream.read_line(&mut line).await.map_err(|error| error.to_string())?;
    if line.trim_end() != format!("CONNECT {lane}:{port} HTTP/1.1") {
        return Err("mandatory proxy received an unexpected CONNECT target".into());
    }
    loop {
        line.clear();
        if stream.read_line(&mut line).await.map_err(|error| error.to_string())? == 0 || line == "\r\n" {
            break;
        }
    }
    Ok(stream.into_inner())
}

async fn check_proxy_and_cancel(target: &ViewerTarget, port: u16, backup_accepts: &AtomicUsize) -> std::result::Result<(), String> {
    let proxy = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.map_err(|error| error.to_string())?;
    let proxy_port = proxy.local_addr().map_err(|error| error.to_string())?.port();
    outbound_proxy::configure(&json!({"direct":{"protocol":"connect","host":"127.0.0.1","port":proxy_port}}));
    let baseline = backup_accepts.load(Relaxed);
    let (connection, observed) = tokio::join!(target.connect_prepared(None, None), async {
        for lane in [PRIMARY, SECONDARY] {
            proxy_request(&proxy, lane, port).await?.write_all(b"HTTP/1.1 502 Bad Gateway\r\n\r\n").await.map_err(|error| error.to_string())?;
        }
        Ok::<_, String>(())
    });
    observed?;
    let Err(error) = connection else {
        return Err("mandatory proxy failure fell through to the direct connection".into());
    };
    if !matches!(&error, DeskError::Network(message) if message.contains("代理隧道")) || backup_accepts.load(Relaxed) != baseline {
        return Err(format!("unexpected mandatory proxy outcome: {error}"));
    }
    println!("PASS mandatory proxy saw both lanes, zero direct backup accepts, diagnostic={error}");

    let (commands, controls) = mpsc::unbounded_channel();
    let connect_calls = AtomicUsize::new(0);
    let (end, stopped) = tokio::try_join!(
        async {
            Ok::<_, String>(
                reliability::run(
                    QUALITY,
                    true,
                    controls,
                    |_| {},
                    || {
                        connect_calls.fetch_add(1, Relaxed);
                        target.connect_prepared(None, None)
                    },
                    |_, _| async { panic!("cancelled attempt unexpectedly started a session") },
                )
                .await,
            )
        },
        async {
            let mut stalled = proxy_request(&proxy, PRIMARY, port).await?;
            let started = Instant::now();
            commands.send(ViewerCommand::Disconnect.into()).map_err(|error| error.to_string())?;
            let mut byte = [0];
            use tokio::io::AsyncReadExt;
            if stalled.read(&mut byte).await.map_err(|error| error.to_string())? != 0 {
                return Err("proxy tunnel remained open after cancellation".into());
            }
            Ok::<_, String>(started.elapsed())
        }
    )?;
    if !end.local_stop
        || connect_calls.load(Relaxed) != 1
        || backup_accepts.load(Relaxed) != baseline
        || tokio::time::timeout(Duration::from_millis(1250), proxy.accept()).await.is_ok()
    {
        return Err("cancellation allowed a new route or reconnect attempt".into());
    }
    println!("PASS cancelled while first CONNECT was pending, socket_close_ms={}, no new attempts during 1250 ms", stopped.as_millis());
    Ok(())
}
