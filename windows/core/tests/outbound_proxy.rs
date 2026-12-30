use quietdesk_core::{
    outbound_proxy::{Scope, configure, connect},
    pairing::PairingKey,
    relay::base64_encode,
    tls::{self, Acceptor},
};
use serde_json::Value;
use serde_json::json;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

const WAIT: Duration = Duration::from_secs(2);

#[tokio::test]
async fn scoped_tunnels_keep_remote_dns_authentication_and_fail_closed() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let proxy = listener.local_addr().unwrap();
    configure(&json!({"relay": {
        "protocol": "connect", "host": proxy.ip(), "port": proxy.port(),
        "username": "fixture-user", "password": "fixture-secret"
    }}));

    for (host, authority, code) in [("unresolved.invalid", "unresolved.invalid:5908", 407), ("2001:db8::7", "[2001:db8::7]:5908", 200)] {
        let fixture = async {
            let mut stream = listener.accept().await.unwrap().0;
            let expected = format!(
                "CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\nProxy-Authorization: Basic {}\r\n\r\n",
                base64_encode(b"fixture-user:fixture-secret"),
            );
            let mut request = vec![0; expected.len()];
            stream.read_exact(&mut request).await.unwrap();
            assert_eq!(request, expected.as_bytes());
            stream.write_all(format!("HTTP/1.1 {code} Fixture\r\n").as_bytes()).await.unwrap();
            stream.write_all(b"\r\nnext").await.unwrap();
        };
        let ((), result) = tokio::time::timeout(WAIT, async { tokio::join!(fixture, connect(Scope::Relay, host, 5908, WAIT)) }).await.unwrap();
        if code == 407 {
            assert!(result.unwrap_err().to_string().contains("407"));
        } else {
            let mut content = [0; 4];
            result.unwrap().read_exact(&mut content).await.unwrap();
            assert_eq!(&content, b"next");
        }
    }

    let destination = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let dest_port = destination.local_addr().unwrap().port();
    assert!(connect(Scope::Direct, "127.0.0.1", dest_port, WAIT).await.is_ok());
    let _ = destination.accept().await.unwrap();
    drop(listener);

    assert!(connect(Scope::Relay, "127.0.0.1", dest_port, WAIT).await.is_err());
    assert!(tokio::time::timeout(Duration::from_millis(50), destination.accept()).await.is_err());

    let listener = TcpListener::bind(proxy).await.unwrap();
    configure(&json!({"relay": {
        "protocol": "socks5", "host": proxy.ip(), "port": proxy.port(),
        "username": "user", "password": "secret"
    }}));
    for status in [1, 0] {
        let fixture = async {
            let mut stream = listener.accept().await.unwrap().0;
            let mut methods = [0; 3];
            stream.read_exact(&mut methods).await.unwrap();
            assert_eq!(methods, [5, 1, 2]);
            stream.write_all(&[5, 2]).await.unwrap();
            let mut credentials = [0; 13];
            stream.read_exact(&mut credentials).await.unwrap();
            assert_eq!(&credentials, b"\x01\x04user\x06secret");
            stream.write_all(&[1, status]).await.unwrap();
            if status == 0 {
                let mut target = [0; 25];
                stream.read_exact(&mut target).await.unwrap();
                assert_eq!(&target, b"\x05\x01\x00\x03\x12unresolved.invalid\x17\x14");
                stream.write_all(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00").await.unwrap();
            }
        };
        let ((), result) = tokio::time::timeout(WAIT, async { tokio::join!(fixture, connect(Scope::Relay, "unresolved.invalid", 5908, WAIT)) }).await.unwrap();
        if status == 0 {
            assert!(result.is_ok());
        } else {
            assert!(result.unwrap_err().to_string().contains("认证失败"));
        }
    }
    configure(&json!({"direct": {
        "protocol": "connect", "host": proxy.ip(), "port": proxy.port()
    }}));
    let key = PairingKey::from_bytes([21; 32]);
    let acceptor = Acceptor::new(&key).unwrap();
    let authority = b"CONNECT endpoint.invalid:5908 HTTP/1.1\r\nHost: endpoint.invalid:5908\r\n\r\n";
    for viewer_key in [key, PairingKey::from_bytes([42; 32])] {
        let accepted = async {
            let mut tcp = listener.accept().await.unwrap().0;
            let mut request = vec![0; authority.len()];
            tcp.read_exact(&mut request).await.unwrap();
            assert_eq!(request, authority);
            tcp.write_all(b"HTTP/1.1 200 OK\r\n\r\n").await.unwrap();
            acceptor.accept(tcp).await
        };
        let (host, viewer) =
            tokio::time::timeout(WAIT, async { tokio::join!(accepted, tls::dial_device("endpoint.invalid", 5908, &viewer_key, None)) }).await.unwrap();
        let expected = viewer_key.bytes() == &[21; 32];
        assert_eq!(host.is_ok(), expected);
        assert_eq!(viewer.is_ok(), expected);
    }
    configure(&Value::Null);
}
