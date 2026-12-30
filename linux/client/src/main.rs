mod account;
#[cfg(feature = "desktop")]
mod desktop;
#[cfg(feature = "desktop")]
mod session_chat;
#[cfg(feature = "desktop")]
mod session_microphone;
#[cfg(feature = "desktop")]
mod share;
mod telemetry;
mod updates;
#[cfg(feature = "desktop")]
mod workspace;

use quietdesk_core::{PairingKey, account::AccountBridge, messages::Hello, tls, viewer};
use serde::Deserialize;
use serde_json::json;
use std::error::Error;
use std::io::{self, BufRead, IsTerminal, Read};
use std::time::{Duration, Instant};

type Result<T> = std::result::Result<T, Box<dyn Error>>;

const USAGE: &str = "\
QuietDesk for Linux

  quietdesk --version
  quietdesk update check [stable|beta]
  quietdesk lan probe HOST PORT
  quietdesk account login USERNAME
  quietdesk account status
  quietdesk account telemetry [status|on https://desk.xiaok.eu.org|off]
  quietdesk account telemetry connections [status|on https://desk.xiaok.eu.org|off]
  quietdesk account logout
  quietdesk account probe UUID

LAN probe reads a pairing code from stdin and checks the host handshake.
Account login uses https://desk.xiaok.eu.org. It reads a password and an optional second line with the TOTP.
Account probe reads the host's unattended password and checks the handshake with that device.
Both diagnostics are off by default. Run each telemetry command with status to review its scope.
Pipe secrets on stdin to keep them out of process arguments and terminal echo.";

#[derive(Deserialize)]
struct Version {
    version: String,
    build: u64,
}

fn version() -> Version {
    let mut version: Version = serde_json::from_str(include_str!("../../../version.json"))
        .expect("valid repository version.json");
    // A release build is given the version allocated to it.
    if let Some(release) = option_env!("QUIETDESK_VERSION") {
        version.version = release.into();
    }
    if let Some(build) = option_env!("QUIETDESK_BUILD_NUMBER").and_then(|build| build.parse().ok())
    {
        version.build = build;
    }
    version
}

fn secret(input: &mut impl BufRead, limit: u64) -> Result<String> {
    let mut value = String::new();
    input.take(limit + 2).read_line(&mut value)?;
    if value.ends_with('\n') {
        value.pop();
        if value.ends_with('\r') {
            value.pop();
        }
    }
    if value.len() as u64 > limit {
        return Err("输入的密钥过长".into());
    }
    Ok(value)
}

fn secret_input() -> Result<io::StdinLock<'static>> {
    if io::stdin().is_terminal() {
        return Err("请通过标准输入传入密钥。请参阅 quietdesk --help。".into());
    }
    Ok(io::stdin().lock())
}

fn lan_probe(host: &str, port: &str) -> Result<()> {
    let port = port.parse::<u16>()?;
    if port == 0 {
        return Err("端口必须为 1 至 65535".into());
    }
    let code = secret(&mut secret_input()?, 256)?;
    let key = PairingKey::parse(&code)?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    runtime.block_on(async {
        let mut stream = tls::dial_device(host, port, &key, None).await?;
        // The host only answers once its user approved the request.
        eprintln!("配对码有效，正在等待被控端批准（最长 30 秒）…");
        let message = viewer::read_initial_hello(&mut stream).await?;
        let hello: Hello = message.read_json()?;
        println!(
            "{}",
            json!({"name": hello.name, "width": hello.width, "height": hello.height})
        );
        Ok(())
    })
}

#[derive(Deserialize)]
struct LoginState {
    phase: String,
    login: LoginProgress,
}

#[derive(Deserialize)]
struct LoginProgress {
    stage: String,
    #[serde(default)]
    message: String,
    error: Option<quietdesk_core::account::AccountBridgeError>,
}

fn login(bridge: &account::Bridge, username: &str, password: String, totp: String) -> Result<()> {
    bridge.request(
        "account.login.password",
        json!({ "username": username, "password": password, "totp": totp }),
    )?;
    let deadline = Instant::now() + Duration::from_secs(120);
    let mut stage = String::new();
    loop {
        let snapshot = bridge.request("account.state", json!({}))?;
        let state: LoginState = serde_json::from_value(snapshot)?;
        match state.phase.as_str() {
            "loggedIn" => {
                println!("已登录");
                return Ok(());
            }
            "loggedOut" => {
                return Err(state
                    .login
                    .error
                    .map_or_else(
                        || "已取消登录".into(),
                        |error| format!("{}: {}", error.code, error.message),
                    )
                    .into());
            }
            _ if state.login.stage != "waitingApproval" && Instant::now() >= deadline => {
                bridge.request("account.login.cancel", json!({}))?;
                return Err("登录超时".into());
            }
            _ => {}
        }
        if state.login.stage != stage {
            stage = state.login.stage;
            if !state.login.message.is_empty() {
                eprintln!("{}", state.login.message);
            }
        }
        std::thread::sleep(Duration::from_millis(250));
    }
}

fn run(args: &[&str]) -> Result<()> {
    // Reject legacy account configuration before starting a helper or stopping a service.
    if matches!(
        args,
        ["account", "server", ..] | ["unattended", "account", "server", ..]
    ) {
        return Err(INVALID.into());
    }
    #[cfg(feature = "desktop")]
    if !matches!(
        args,
        ["--version" | "--help" | "-h"]
            | ["update", ..]
            | ["unattended", ..]
            | ["view", "--workspace-session"]
    ) {
        workspace::install_proxies()?;
    }
    match args {
        #[cfg(feature = "desktop")]
        [] | ["workbench"] => workspace::open(None)?,
        #[cfg(feature = "desktop")]
        ["workbench", "--login"] => workspace::login()?,
        #[cfg(not(feature = "desktop"))]
        [] => run(&["--help"])?,
        ["--help"] | ["-h"] => {
            println!("{USAGE}");
            #[cfg(feature = "desktop")]
            println!(
                "\n  quietdesk [workbench]\n  quietdesk view --terminal-menu\n  quietdesk view [--microphone-source PIPEWIRE_SERIAL] [address HOST PORT | invite | account UUID]\n\n  quietdesk share [--session-microphone] [IP:PORT]\n\nAddress and invite read their pairing secret from stdin.\n\n{}",
                share::unattended::USAGE
            );
        }
        ["--version"] => {
            let version = version();
            println!("QuietDesk {} ({})", version.version, version.build);
        }
        ["update", "check", options @ ..] => updates::check(options)?,
        ["lan", "probe", host, port] => lan_probe(host, port)?,
        #[cfg(feature = "desktop")]
        ["unattended", args @ ..] => share::unattended::run(args)?,
        #[cfg(feature = "desktop")]
        ["share", args @ ..] => share::run(args)?,
        #[cfg(feature = "desktop")]
        ["view"] => workspace::open(None)?,
        #[cfg(feature = "desktop")]
        ["view", args @ ..] => desktop::run(args)?,
        #[cfg(not(feature = "desktop"))]
        ["view" | "share" | "unattended", ..] => {
            return Err("此版本仅包含命令行工具。请安装桌面版。".into());
        }
        #[cfg(feature = "desktop")]
        ["account", "probe", id] => desktop::probe(id)?,
        ["account", "login" | "status" | "logout" | "telemetry", ..] => {
            account_command(&args[1..], &account::Bridge::open()?)?
        }
        _ => return Err(INVALID.into()),
    }
    Ok(())
}

const INVALID: &str = "无效命令。请参阅 quietdesk --help。";

/// The account commands, on the account `bridge` holds open.
fn account_command(args: &[&str], bridge: &account::Bridge) -> Result<()> {
    match args {
        ["telemetry", rest @ ..] => {
            if let Some(enabled) = telemetry::command(rest, bridge)? {
                bridge.set_reporting_hint(enabled)?;
            }
        }
        ["login", username] => {
            let mut input = secret_input()?;
            let password = secret(&mut input, 512)?;
            let totp = secret(&mut input, 32)?;
            login(bridge, username, password, totp)?;
        }
        ["status"] => {
            let state = bridge.request("account.state", json!({}))?;
            println!(
                "{}",
                json!({
                    "phase": state["phase"],
                    "server": state["server"]["url"],
                    "account": state["account"],
                    "device": state["device"],
                })
            );
        }
        ["logout"] => {
            bridge.request("account.logout", json!({}))?;
            let _ = bridge.set_reporting_hint(false);
            println!("已退出账号");
        }
        _ => return Err(INVALID.into()),
    }
    Ok(())
}

fn main() -> std::process::ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    if let Err(error) = run(&args) {
        eprintln!("quietdesk: {error}");
        return std::process::ExitCode::FAILURE;
    }
    std::process::ExitCode::SUCCESS
}

#[test]
fn configuration_commands_are_rejected_before_helper_or_service_startup() {
    assert!(!USAGE.contains("account server"));
    for args in [
        &["account", "server", "https://other.invalid"][..],
        &[
            "unattended",
            "account",
            "server",
            "https://other.invalid",
            "fingerprint",
        ],
    ] {
        assert_eq!(run(args).unwrap_err().to_string(), INVALID);
    }
}

#[test]
#[ignore = "requires a disposable TLS service and a fixture-only account helper"]
fn isolated_account_login_and_reporting() {
    let root = std::path::PathBuf::from(std::env::var("QUIETDESK_ISOLATED_ACCOUNT").unwrap());
    assert!(root.is_absolute() && !root.exists());
    let url = std::env::var("QUIETDESK_MOBILE_ACCOUNT_URL").unwrap();
    let pin = std::env::var("QUIETDESK_MOBILE_ACCOUNT_FINGERPRINT").unwrap();
    assert!(
        url.strip_prefix("https://127.0.0.1:")
            .is_some_and(|p| p.parse::<u16>().is_ok_and(|p| p > 0))
    );
    let open = || account::Bridge::open_fixture(root.clone(), "Linux QA", &[]).unwrap();
    let state = |bridge: &account::Bridge| bridge.request("account.state", json!({})).unwrap();
    let bridge = open();
    let response = bridge
        .request("account.server.set", json!({"url":url}))
        .unwrap();
    assert!(response["needsPin"] == true && response["fingerprint"] == pin);
    bridge
        .request("account.server.set", json!({"url":url, "fingerprint":pin}))
        .unwrap();
    assert!(state(&bridge)["server"]["url"] == url);
    let username = std::env::var("QUIETDESK_MOBILE_ACCOUNT_USERNAME").unwrap();
    assert!(
        login(
            &bridge,
            &username,
            "incorrect synthetic password".into(),
            String::new()
        )
        .is_err()
    );
    assert!(state(&bridge)["phase"] == "loggedOut");
    let password = std::env::var("QUIETDESK_MOBILE_ACCOUNT_PASSWORD").unwrap();
    login(&bridge, &username, password, String::new()).unwrap();
    drop(bridge);
    let bridge = open();
    let snapshot = state(&bridge);
    assert!(snapshot["phase"] == "loggedIn" && snapshot["account"]["username"] == username);
    assert!((100_000_000..=999_999_999).contains(&snapshot["device"]["nid"].as_u64().unwrap()));
    assert!(snapshot["server"]["features"]["connectionReports"] == true);
    assert!(snapshot["server"]["features"]["clientIncidents"] == true);
    let enabled = |field: &str| {
        state(&bridge)[field]
            .as_str()
            .is_some_and(quietdesk_core::connection_report::valid_revision)
    };
    assert!(!enabled("connectionReportRevision"));
    assert!(
        account_command(
            &["telemetry", "connections", "on", "https://other.invalid"],
            &bridge
        )
        .is_err()
    );
    let hint = root.join("connection-reports.enabled");
    for expected in [true, false, true] {
        if expected {
            account_command(&["telemetry", "connections", "on", &url], &bridge).unwrap();
        } else {
            account_command(&["telemetry", "connections", "off"], &bridge).unwrap();
        }
        assert_eq!(enabled("connectionReportRevision"), expected);
        assert!(!enabled("telemetryRevision"));
        assert_eq!(hint.is_file(), expected);
    }
    account_command(&["logout"], &bridge).unwrap();
    assert!(!hint.exists());
    drop(bridge);
    let after = state(&open());
    assert!(after["phase"] == "loggedOut" && after["account"].is_null());
}
