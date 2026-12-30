#![cfg(feature = "desktop")]
//! End-to-end synthetic macOS app-only peer. Runs only inside an isolated
//! virtual display, using an in-memory TLS PSK and an inherited native pipe.
use openssl::ssl::{AlpnError, Ssl, SslContextBuilder, SslMethod, SslStream, SslVersion};
use quietdesk_core::{
    PairingKey,
    capabilities::{SessionCapabilities, SessionCapability},
    wire::{Message, MessageKind as Kind},
};
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Read, Write},
    net::{TcpListener, TcpStream},
    process::{Child, Command, Stdio},
    thread,
    time::Duration,
};
use uuid::Uuid;

struct Window(Child);
impl Drop for Window {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
fn next(stream: &mut SslStream<TcpStream>, expected: Kind) -> Message {
    for _ in 0..30 {
        let mut prefix = [0; 4];
        stream.read_exact(&mut prefix).unwrap();
        let len = u32::from_be_bytes(prefix) as usize;
        assert!((1..=65536).contains(&len));
        let mut bytes = vec![0; len];
        stream.read_exact(&mut bytes).unwrap();
        let kind = Kind::from_number(bytes[0]).unwrap();
        assert_ne!(kind, Kind::Input, "local picker keys must stay local");
        let message = Message::new(kind, bytes[1..].to_vec());
        if kind == expected {
            return message;
        }
        if kind == Kind::Ping {
            send(stream, Message::new(Kind::Pong, message.payload));
        }
    }
    panic!("missing viewer command")
}
fn send(stream: &mut SslStream<TcpStream>, message: Message) {
    stream.write_all(&message.framed().unwrap()).unwrap();
}
#[test]
#[ignore = "requires a disposable Xvfb, SDL and xdotool"]
fn isolated_application_window_picker() {
    assert_eq!(
        std::env::var("QUIETDESK_ISOLATED_X11_CHECK").as_deref(),
        Ok("1")
    );
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let key = PairingKey::generate().unwrap();
    let port = listener.local_addr().unwrap().port();
    let mut window = Window(
        Command::new(env!("CARGO_BIN_EXE_quietdesk"))
            .args(["view", "--workspace-session"])
            .env("QUIETDESK_SOFTWARE_DECODE", "1")
            .env("SDL_RENDER_DRIVER", "software")
            .env("SDL_AUDIODRIVER", "dummy")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let mut writer = window.0.stdin.take().unwrap();
    let stdout = window.0.stdout.take().unwrap();
    writeln!(
        writer,
        "{}",
        json!({"target":{"Paired":{"host":"127.0.0.1","port":port,"code":key.code()}},
        "application_only":true,"english":true,"view_only":true,"auto_reconnect":false})
    )
    .unwrap();
    let (end, rx) = std::sync::mpsc::channel();
    thread::spawn(move || {
        for line in BufReader::new(stdout)
            .lines()
            .map_while(std::result::Result::ok)
        {
            let msg: Value = serde_json::from_str(&line).unwrap();
            if rx.try_recv().is_ok() {
                break;
            }
            if msg["op"] == "account.state" {
                writeln!(
                    writer,
                    "{}",
                    json!({"id":msg["id"],"result":{"phase":"loggedOut"}})
                )
                .unwrap();
            }
        }
    });
    let (tcp, _) = listener.accept().unwrap();
    tcp.set_read_timeout(Some(Duration::from_secs(6))).unwrap();
    let mut config = SslContextBuilder::new(SslMethod::tls_server()).unwrap();
    config
        .set_max_proto_version(Some(SslVersion::TLS1_2))
        .unwrap();
    config
        .set_min_proto_version(Some(SslVersion::TLS1_2))
        .unwrap();
    config.set_cipher_list("PSK-AES128-GCM-SHA256").unwrap();
    config.set_psk_server_callback(move |_, identity, out| {
        if identity != Some(b"quietdesk-v1" as &[u8]) || out.len() < 32 {
            return Ok(0);
        }
        out[..32].copy_from_slice(key.bytes());
        Ok(32)
    });
    config.set_alpn_select_callback(|_, protocols| {
        openssl::ssl::select_next_proto(b"\x0fquietdesk-app/1", protocols)
            .ok_or(AlpnError::ALERT_FATAL)
    });
    let mut stream = Ssl::new(&config.build()).unwrap().accept(tcp).unwrap();
    assert_eq!(
        stream.ssl().selected_alpn_protocol(),
        Some(b"quietdesk-app/1" as &[u8])
    );
    let hello = json!({"version":1,"name":"Synthetic Mac","width":640,"height":480,"canControl":true,"hostPlatform":"macos",
        "settings":{"megabits":8,"longestEdge":1920,"framesPerSecond":30},
        "mediaTransportV1":true,"capabilityNegotiationV1":true,"applicationOnlyV1":true});
    send(&mut stream, Message::json(Kind::Hello, &hello).unwrap());
    use SessionCapability::*;
    let offer = next(&mut stream, Kind::CapabilityOffer);
    let mut caps = SessionCapabilities::host(
        true,
        &[SessionPermissions, RemoteApplication, ApplicationOnly],
    );
    send(&mut stream, caps.receive(&offer.payload).unwrap().unwrap());
    assert!(caps.supports(ApplicationOnly));
    send(
        &mut stream,
        Message::json(
            Kind::SessionPermissions,
            &json!({"sessionID":Uuid::new_v4(),"revision":1,"grants":3}),
        )
        .unwrap(),
    );
    let list: Value = next(&mut stream, Kind::RemoteApplication)
        .read_json()
        .unwrap();
    assert_eq!(list["operation"], "list");
    let app = Uuid::new_v4();
    let document = Uuid::new_v4();
    let response = json!({"operation":"catalog","id":list["id"],"applications":[{"id":app,"name":"Notes","key":"a".repeat(32),
        "windows":[{"id":document,"title":"Synthetic document"}]}]});
    send(
        &mut stream,
        Message::json(Kind::RemoteApplication, &response).unwrap(),
    );
    thread::sleep(Duration::from_millis(420));
    assert!(
        Command::new("xdotool")
            .args([
                "search",
                "--onlyvisible",
                "--name",
                "^QuietDesk",
                "windowfocus",
                "--sync",
                "key",
                "--delay",
                "70",
                "Home",
                "Down",
                "Down",
                "Return"
            ])
            .status()
            .unwrap()
            .success()
    );
    let selected: Value = next(&mut stream, Kind::RemoteApplication)
        .read_json()
        .unwrap();
    assert_eq!(selected["operation"], "select");
    assert_eq!(selected["applicationID"], app.to_string());
    assert_eq!(selected["windowID"], document.to_string());
    assert_eq!(selected["activate"], false);
    let _ = end.send(());
}

#[tokio::test]
#[ignore = "isolated SDL window with synthetic frames, no real workspace or file selection"]
async fn isolated_tool_buttons_open_only_the_current_workspace_page() {
    use quietdesk_core::tls::Acceptor;
    use tokio::io::AsyncWriteExt;
    assert_eq!(
        std::env::var("QUIETDESK_ISOLATED_X11_CHECK").as_deref(),
        Ok("1")
    );
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
        .await
        .unwrap();
    let port = listener.local_addr().unwrap().port();
    let key = PairingKey::generate().unwrap();
    let mut window = Window(
        Command::new(env!("CARGO_BIN_EXE_quietdesk"))
            .args(["view", "--workspace-session"])
            .env("QUIETDESK_SOFTWARE_DECODE", "1")
            .env("SDL_RENDER_DRIVER", "software")
            .env("SDL_AUDIODRIVER", "dummy")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let mut writer = window.0.stdin.take().unwrap();
    let stdout = window.0.stdout.take().unwrap();
    writeln!(writer,"{}",json!({"target":{"Paired":{"host":"127.0.0.1","port":port,"code":key.code()}},"english":true,"view_only":true,"auto_reconnect":false})).unwrap();
    let (tx, events) = std::sync::mpsc::channel();
    thread::spawn(move || {
        for line in BufReader::new(stdout)
            .lines()
            .map_while(std::result::Result::ok)
        {
            let msg: Value = serde_json::from_str(&line).unwrap();
            if msg["op"] == "account.state" {
                if writeln!(
                    writer,
                    "{}",
                    json!({"id":msg["id"],"result":{"phase":"loggedOut"}})
                )
                .is_err()
                {
                    break;
                }
            } else if (msg["op"] == "window.tools"
                || msg["op"] == "window.state" && msg["params"]["connected"] == true)
                && tx.send(msg).is_err()
            {
                break;
            }
        }
    });
    let mut stream = Acceptor::new(&key)
        .unwrap()
        .accept(listener.accept().await.unwrap().0)
        .await
        .unwrap();
    let fixture: Value =
        serde_json::from_str(include_str!("../../../protocol/fixtures/rwp-01/swift.json")).unwrap();
    let hello: Vec<u8> = serde_json::from_value(fixture["legacyHello"].clone()).unwrap();
    stream.write_all(&hello).await.unwrap();
    let wait = || {
        events
            .recv_timeout(Duration::from_secs(4))
            .expect("viewer event")
    };
    let state = wait();
    assert_eq!(state["params"]["tools"], 1);
    let click = |x: &str, y: &str| {
        assert!(
            Command::new("xdotool")
                .args([
                    "search",
                    "--onlyvisible",
                    "--name",
                    "^QuietDesk$",
                    "windowfocus",
                    "--sync",
                    "mousemove",
                    "--window",
                    "%1",
                    x,
                    y,
                    "click",
                    "1"
                ])
                .status()
                .unwrap()
                .success()
        );
        thread::sleep(Duration::from_millis(100));
    };
    for (tab_y, button_y, page) in [("70", "146", "files"), ("106", "220", "mappings")] {
        click("979", "21");
        click("980", tab_y);
        click("841", button_y);
        let message = loop {
            let m = wait();
            if m["op"] == "window.tools" {
                break m;
            }
        };
        assert_eq!(
            message,
            json!({"id":0,"op":"window.tools","params":{"generation":1,"page":page}})
        );
    }
}
