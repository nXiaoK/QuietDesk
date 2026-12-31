//! Run with scripts/tests/linux-session-microphone.py --transport in a private
//! PipeWire graph. No desktop sharing, input or login service is involved.
use super::*;
use quietdesk_core::{
    PairingKey,
    peer::{self, PeerConfig, PeerEvent},
    tls,
};
use std::{
    path::{Path, PathBuf},
    process::Command,
};
use tokio::sync::mpsc;

struct Endpoint {
    mic: Microphone,
    tx: PeerHandle,
    rx: mpsc::Receiver<PeerEvent>,
}

impl Endpoint {
    fn action(&mut self, action: Action) {
        self.mic.panel.lock().unwrap().action = Some((self.mic.id, action));
        self.tick();
    }

    fn tick(&mut self) {
        self.mic.update(&self.tx, None);
        while let Ok(event) = self.rx.try_recv() {
            match event {
                PeerEvent::Message(message) if message.kind == MessageKind::SessionMicrophone => {
                    self.mic.update(&self.tx, Some(&message.payload));
                }
                PeerEvent::RoundTrip(_) => {}
                _ => panic!("unexpected event in synthetic microphone session"),
            }
        }
    }
}

async fn pump(viewer: &mut Endpoint, host: &mut Endpoint, status: Status, marker: Option<&Path>) {
    let deadline = Instant::now() + Duration::from_secs(16);
    loop {
        viewer.tick();
        host.tick();
        if viewer.mic.status == status
            && host.mic.status == status
            && marker.is_none_or(Path::is_file)
        {
            return;
        }
        assert!(
            Instant::now() < deadline,
            "mic state {status:?} not reached, viewer {:?}, host {:?}",
            viewer.mic.status,
            host.mic.status
        );
        tokio::time::sleep(Duration::from_millis(8)).await;
    }
}

fn fixture() -> (CString, PathBuf) {
    assert_eq!(
        std::env::var("QUIETDESK_ISOLATED_PIPEWIRE_CHECK").as_deref(),
        Ok("1")
    );
    assert!(!Path::new("/dev/snd").exists());
    let runtime = PathBuf::from(std::env::var_os("PIPEWIRE_RUNTIME_DIR").unwrap());
    assert!(runtime.join("synthetic-only").is_file());
    let dump = Command::new("pw-dump").output().unwrap();
    assert!(dump.status.success());
    let objects = serde_json::from_slice::<Vec<serde_json::Value>>(&dump.stdout).unwrap();
    let sources = objects
        .iter()
        .map(|node| &node["info"]["props"])
        .filter(|props| props["media.class"] == "Audio/Source")
        .collect::<Vec<_>>();
    assert_eq!(sources.len(), 1);
    let source = sources[0];
    assert_eq!(source["node.name"], "rwp75_synthetic");
    assert_eq!(source["node.virtual"], true);
    let serial = source["object.serial"].as_u64().unwrap();
    (CString::new(serial.to_string()).unwrap(), runtime)
}

#[tokio::test]
#[ignore = "requires an isolated PipeWire graph and external synthetic recorder"]
async fn isolated_pipewire() {
    let (serial, runtime) = fixture();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let key = PairingKey::generate().unwrap();
    let acceptor = tls::Acceptor::new(&key).unwrap();
    let server = async {
        let (socket, _) = listener.accept().await.unwrap();
        acceptor.accept(socket).await.unwrap()
    };
    let (incoming, outgoing) = tokio::join!(server, tls::connect("127.0.0.1", port, &key));
    let (tx, rx) = peer::spawn(incoming, PeerConfig::default());
    let mut host = Endpoint {
        mic: Microphone::receiver(Panel::default()),
        tx,
        rx,
    };
    let (tx, rx) = peer::spawn(outgoing.unwrap(), PeerConfig::default());
    let mut viewer = Endpoint {
        mic: Microphone::sender(Panel::default(), serial),
        tx,
        rx,
    };
    pump(&mut viewer, &mut host, Status::Ready, None).await;
    viewer.action(Action::Request);
    pump(&mut viewer, &mut host, Status::Pending, None).await;
    let old_id = host.mic.id;
    assert!(host.mic.device.is_none() && viewer.mic.device.is_none());
    host.action(Action::Stop);
    pump(&mut viewer, &mut host, Status::Stopped, None).await;

    viewer.action(Action::Request);
    pump(&mut viewer, &mut host, Status::Pending, None).await;
    host.mic.panel.lock().unwrap().action = Some((old_id, Action::Accept));
    host.tick();
    assert_eq!(host.mic.status, Status::Pending);
    assert!(host.mic.device.is_none() && viewer.mic.device.is_none());
    host.action(Action::Accept);
    pump(
        &mut viewer,
        &mut host,
        Status::Live,
        Some(&runtime.join("mute")),
    )
    .await;
    viewer.action(Action::ToggleMute);
    pump(
        &mut viewer,
        &mut host,
        Status::Muted,
        Some(&runtime.join("resume")),
    )
    .await;
    assert!(viewer.mic.send_consent.is_none());
    viewer.action(Action::ToggleMute);
    pump(
        &mut viewer,
        &mut host,
        Status::Live,
        Some(&runtime.join("revoke")),
    )
    .await;
    host.action(Action::Stop);
    pump(
        &mut viewer,
        &mut host,
        Status::Stopped,
        Some(&runtime.join("removed")),
    )
    .await;
    assert!(host.mic.device.is_none() && viewer.mic.device.is_none());
    assert!(viewer.mic.send_consent.is_none());

    viewer.action(Action::Request);
    pump(&mut viewer, &mut host, Status::Pending, None).await;
    host.action(Action::Accept);
    pump(
        &mut viewer,
        &mut host,
        Status::Live,
        Some(&runtime.join("disconnect")),
    )
    .await;
    drop(viewer.mic);
    let deadline = Instant::now() + Duration::from_secs(4);
    while host.mic.status != Status::Stopped {
        host.tick();
        assert!(
            Instant::now() < deadline,
            "device was not released when viewer left"
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert!(host.mic.device.is_none());
    viewer.tx.close();
    host.tx.close();
}
