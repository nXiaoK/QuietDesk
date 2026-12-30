use quietdesk_core::{PairingKey, tls::Acceptor};
use serde::Deserialize;
use serde_json::Value;
use std::io::Write;
use std::process::{Command, Stdio};
use std::time::Duration;
use tokio::io::AsyncWriteExt;
use tokio::net::TcpListener;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LegacySample {
    legacy_hello: Vec<u8>,
}

#[tokio::test]
async fn cli_authenticates_and_reads_the_frozen_swift_legacy_hello() {
    let fixture: LegacySample =
        serde_json::from_str(include_str!("../../../protocol/fixtures/rwp-01/swift.json")).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port().to_string();
    let key = PairingKey::generate().unwrap();
    let acceptor = Acceptor::new(&key).unwrap();

    let client = std::env::var_os("QUIETDESK_LAN_CHECK_CLIENT")
        .unwrap_or_else(|| env!("CARGO_BIN_EXE_quietdesk").into());
    let cli = tokio::task::spawn_blocking(move || {
        let mut child = Command::new(client)
            .args(["lan", "probe", "127.0.0.1", &port])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        writeln!(child.stdin.take().unwrap(), "{}", key.code()).unwrap();
        child.wait_with_output().unwrap()
    });
    tokio::time::timeout(Duration::from_secs(5), async {
        let (tcp, _) = listener.accept().await.unwrap();
        let mut stream = acceptor.accept(tcp).await.unwrap();
        stream.write_all(&fixture.legacy_hello).await.unwrap();
        let output = cli.await.unwrap();
        assert!(output.status.success());
        let hello: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(hello["name"], "RWP-01");
    })
    .await
    .unwrap();
}
