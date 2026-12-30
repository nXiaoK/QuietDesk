//! Opt-in integration checks for a disposable, isolated Windows desktop.
//! The test pair shares one process and uses a fresh in-memory key. No
//! clipboard exchange, account or saved device identity. Input tests also
//! require a second explicit opt-in and a dedicated foreground window.
mod cadence;
mod elevated;
pub(super) mod input;
mod power;
mod restart;
pub(super) mod window;
use super::{Frame, HostNotice, ViewerSink, network_runtime, run_viewer, serve_host_with_account};
use quietdesk_core::keymap::MacModifierMapping;
use quietdesk_core::viewer::ViewerCommand;
use quietdesk_core::{
    PairingKey,
    host::{HostCommand, HostOptions},
    media::MediaStreamId,
    messages::StreamSettings,
    reliability::{RetryStatus, ViewerControl},
    viewer::ViewerEvent,
};
use std::net::Ipv4Addr;
use std::{
    net::SocketAddr,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::time::timeout;
use tokio::{net::TcpListener, sync::mpsc};

const SETTINGS: StreamSettings = StreamSettings::new(1280, 30, 4);

#[derive(Debug)]
enum Signal {
    Listening(u16),
    Frame(MediaStreamId),
    Committed(MediaStreamId),
    Settings(StreamSettings),
    Paused(bool),
    Participants(usize),
    PictureRetired,
    Released,
    Retry(RetryStatus),
    Blocked,
    DesktopAction(quietdesk_core::messages::DesktopActionResult),
    Failure(String),
}

struct View(mpsc::UnboundedSender<Signal>);

impl ViewerSink for View {
    fn host_ended(&self) {
        let _ = self.0.send(Signal::PictureRetired);
    }

    fn retry(&self, status: RetryStatus) {
        let _ = self.0.send(Signal::Retry(status));
    }

    fn event(&self, event: ViewerEvent) {
        let signal = match event {
            ViewerEvent::InputBlockedByElevatedWindow => Signal::Blocked,
            ViewerEvent::DesktopAction(result) => Signal::DesktopAction(result),
            ViewerEvent::Cursor(state) => return cadence::INDEPENDENT.store(state.enabled, std::sync::atomic::Ordering::Relaxed),
            ViewerEvent::MediaCommitted(id) => Signal::Committed(id),
            ViewerEvent::Stream { stream, error: None } => Signal::Settings(stream.settings),
            ViewerEvent::Stream { error: Some(error), .. } => Signal::Failure(error),
            ViewerEvent::Paused { paused, error: None } => Signal::Paused(paused),
            ViewerEvent::Paused { error: Some(error), .. } => Signal::Failure(error),
            _ => return,
        };
        let _ = self.0.send(signal);
    }

    fn frame_ready(&self, stream: Option<MediaStreamId>) {
        let _ = self.0.send(match stream {
            Some(id) => Signal::Frame(id),
            None => Signal::Failure("expected negotiated media".into()),
        });
    }
}

struct Monitor {
    signals: mpsc::UnboundedReceiver<Signal>,
    current: Option<MediaStreamId>,
}

impl Monitor {
    async fn wait(&mut self, label: &str, until: impl Fn(&Signal) -> bool) -> Signal {
        timeout(Duration::from_secs(12), async {
            loop {
                let signal = self.signals.recv().await.expect("session ended early");
                let reached = until(&signal);
                match &signal {
                    Signal::Retry(status) if !reached => panic!("unexpected reconnect while waiting for {label}: {status:?}"),
                    Signal::Retry(_) => self.current = None,
                    Signal::Failure(error) => panic!("{label} failed: {error}"),
                    Signal::Frame(id) => assert_eq!(self.current, Some(*id), "uncommitted or retired picture"),
                    Signal::Committed(id) => self.current = Some(*id),
                    _ => {}
                }
                if reached {
                    return signal;
                }
            }
        })
        .await
        .unwrap_or_else(|_| panic!("timed out waiting for {label}"))
    }
}

fn isolated() {
    assert_ne!(env!("QUIETDESK_WINDOWS_APP_ID"), "QuietDesk.Windows", "requires a separate preview app ID");
    assert_eq!(std::env::var("QUIETDESK_ISOLATED_DESKTOP_CHECK").as_deref(), Ok("1"));
}

fn listen(port: u16, key: PairingKey, send: &mpsc::UnboundedSender<Signal>) -> (mpsc::UnboundedSender<HostCommand>, tokio::task::JoinHandle<()>) {
    listen_with_control(port, key, send, false)
}

fn listen_with_control(
    port: u16,
    key: PairingKey,
    send: &mpsc::UnboundedSender<Signal>,
    allow_control: bool,
) -> (mpsc::UnboundedSender<HostCommand>, tokio::task::JoinHandle<()>) {
    listen_with_settings(port, key, send, allow_control, SETTINGS)
}

fn listen_with_settings(
    port: u16,
    key: PairingKey,
    send: &mpsc::UnboundedSender<Signal>,
    allow_control: bool,
    settings: StreamSettings,
) -> (mpsc::UnboundedSender<HostCommand>, tokio::task::JoinHandle<()>) {
    let options = HostOptions {
        name: "QuietDesk loopback".into(),
        device_id: None,
        allow_control,
        clipboard: false,
        preferred: settings,
        limit: settings,
        modifiers: MacModifierMapping::CommandAsControl,
        preferred_display: None,
    };
    let (host, requests) = mpsc::unbounded_channel();
    let notices = send.clone();
    let listener = network_runtime().spawn(serve_host_with_account(
        SocketAddr::from((Ipv4Addr::LOCALHOST, port)),
        Some(key),
        Arc::new(Mutex::new(options)),
        requests,
        Arc::default(),
        Default::default(),
        None,
        None,
        move |notice| {
            let signal = match notice {
                HostNotice::Listening(socket) => {
                    let address = socket.local_addr().unwrap();
                    assert!(address.ip().is_loopback());
                    Signal::Listening(address.port())
                }
                HostNotice::Failed(message) | HostNotice::Interrupted(message) => Signal::Failure(message),
                HostNotice::Participants { viewers, .. } if !allow_control && viewers.iter().any(|viewer| viewer.controls) => {
                    Signal::Failure("a view-only session acquired input".into())
                }
                HostNotice::Participants { viewers, .. } => Signal::Participants(viewers.len()),
                HostNotice::Ended(_) => Signal::Released,
                _ => return,
            };
            let _ = notices.send(signal);
        },
    ));
    (host, listener)
}

#[test]
#[ignore = "requires an isolated, interactive Windows preview desktop"]
fn the_second_viewer_keeps_streaming_after_the_first_leaves() {
    isolated();
    let runtime = network_runtime();
    runtime.block_on(async {
        let key = PairingKey::generate().unwrap();
        let (send, signals) = mpsc::unbounded_channel();
        let mut server = Monitor { signals, current: None };
        let (host, listener) = listen(0, key.clone(), &send);
        let Signal::Listening(port) = server.wait("listener", |s| matches!(s, Signal::Listening(_))).await else { unreachable!() };
        let open = || {
            let (commands, queue) = mpsc::unbounded_channel();
            let (events, signals) = mpsc::unbounded_channel();
            let frame = Arc::new(Mutex::new(Frame::default()));
            let viewer =
                runtime.spawn(run_viewer((Ipv4Addr::LOCALHOST.to_string(), port), key.clone(), SETTINGS, true, queue, frame.clone(), Arc::new(View(events))));
            (commands, viewer, frame, Monitor { signals, current: None })
        };
        let (first, primary, old, mut a) = open();
        a.wait("first viewer", |s| matches!(s, Signal::Frame(_))).await;
        let (second, remaining, frame, mut b) = open();
        server.wait("two viewers", |s| matches!(s, Signal::Participants(2))).await;
        b.wait("second viewer", |s| matches!(s, Signal::Frame(_))).await;
        assert_ne!(a.current.unwrap().session_id, b.current.unwrap().session_id);

        first.send(ViewerCommand::Disconnect.into()).unwrap();
        let end = timeout(Duration::from_secs(8), primary).await.unwrap().unwrap();
        assert!(end.local_stop && !end.should_retry(true));
        server.wait("first viewer left", |s| matches!(s, Signal::Participants(1))).await;
        let retired = old.lock().unwrap().serial;

        // Resume requires a fresh picture even on a completely static desktop.
        second.send(ViewerCommand::Pause(true).into()).unwrap();
        b.wait("second viewer paused", |s| matches!(s, Signal::Paused(true))).await;
        let before = frame.lock().unwrap().serial;
        second.send(ViewerCommand::Pause(false).into()).unwrap();
        b.wait("second viewer resumed", |s| matches!(s, Signal::Paused(false))).await;
        b.wait("independent picture", |s| matches!(s, Signal::Frame(_))).await;
        assert!(frame.lock().unwrap().serial > before);
        assert_eq!(old.lock().unwrap().serial, retired);
        host.send(HostCommand::End).unwrap();
        let end = timeout(Duration::from_secs(8), remaining).await.unwrap().unwrap();
        assert!(end.host_ended && !end.should_retry(true));
        server.wait("last viewer left", |s| matches!(s, Signal::Participants(0))).await;
        server.wait("host release", |s| matches!(s, Signal::Released)).await;
        drop(host);
        timeout(Duration::from_secs(6), listener).await.unwrap().unwrap();
    });
}

#[test]
#[ignore = "requires an isolated, interactive Windows preview desktop and serial execution"]
fn desktop_interruption_discards_real_pictures_and_requires_a_fresh_connection() {
    use crate::win::desktop_session::{DesktopLease, invalidate_for_test};
    use quietdesk_core::messages::DesktopWait;

    isolated();
    let runtime = network_runtime();
    runtime.block_on(async {
        let key = PairingKey::generate().unwrap();
        let (send, signals) = mpsc::unbounded_channel();
        let mut server = Monitor { signals, current: None };
        let (host, listener) = listen(0, key.clone(), &send);
        let Signal::Listening(port) = server.wait("listener", |s| matches!(s, Signal::Listening(_))).await else { unreachable!() };
        let frame = Arc::new(Mutex::new(Frame::default()));
        let mut previous = None;
        for interrupt in [true, false] {
            let (commands, queue) = mpsc::unbounded_channel();
            let (events, signals) = mpsc::unbounded_channel();
            let mut client = Monitor { signals, current: None };
            let viewer =
                runtime.spawn(run_viewer((Ipv4Addr::LOCALHOST.to_string(), port), key.clone(), SETTINGS, true, queue, frame.clone(), Arc::new(View(events))));
            let Signal::Frame(stream) = client.wait("real picture", |s| matches!(s, Signal::Frame(_))).await else { unreachable!() };
            assert_ne!(previous, Some(stream.session_id));
            previous = Some(stream.session_id);
            assert!(frame.lock().unwrap().for_upload(None).is_some());
            if interrupt {
                let old = DesktopLease::acquire();
                old.check().expect("current desktop");
                // No change to the Windows desktop, lock state, input or privileges.
                invalidate_for_test();
                client.wait("immediate frame retirement", |s| matches!(s, Signal::PictureRetired)).await;
                {
                    let retired = frame.lock().unwrap();
                    assert!(retired.bgra.is_empty() && retired.stream.is_none() && retired.display.is_none() && retired.for_upload(None).is_none());
                }
                let end = timeout(Duration::from_secs(8), viewer).await.expect("desktop interruption caused a retry").unwrap();
                assert!(end.host_ended && !end.local_stop && !end.should_retry(true));
                assert_eq!(end.reason, DesktopWait::Unavailable.message());
                assert!(commands.is_closed());
                while let Ok(event) = client.signals.try_recv() {
                    assert!(!matches!(event, Signal::Retry(_) | Signal::Frame(_) | Signal::PictureRetired));
                }
                timeout(Duration::from_secs(5), async {
                    while DesktopLease::acquire().initial_status().is_err() {
                        tokio::time::sleep(Duration::from_millis(50)).await;
                    }
                })
                .await
                .expect("ordinary desktop did not become ready again");
                assert!(old.check().is_err());
                assert!(frame.lock().unwrap().bgra.is_empty());
            } else {
                commands.send(ViewerCommand::Disconnect.into()).unwrap();
                let end = timeout(Duration::from_secs(8), viewer).await.unwrap().unwrap();
                assert!(end.local_stop && !end.should_retry(true));
            }
            server.wait("host release", |s| matches!(s, Signal::Released)).await;
        }
        drop(host);
        timeout(Duration::from_secs(6), listener).await.unwrap().unwrap();
    });
}

#[test]
#[ignore = "requires an isolated, interactive Windows preview desktop"]
fn simultaneous_windows_roles_pause_resume_and_release() {
    isolated();
    let runtime = network_runtime();
    runtime.block_on(async {
        let key = PairingKey::generate().unwrap();
        let (send, signals) = mpsc::unbounded_channel();
        let mut monitor = Monitor { signals, current: None };
        let (host, listener) = listen(0, key.clone(), &send);
        let Signal::Listening(port) = monitor.wait("listener", |s| matches!(s, Signal::Listening(_))).await else { unreachable!() };
        // Keep the host alive. Reuse the same frame, as the canvas does when it reconnects.
        let frame = Arc::new(Mutex::new(Frame::default()));
        for local_stop in [true, false] {
            monitor.current = None;
            let before = frame.lock().unwrap().serial;
            let (commands, events) = mpsc::unbounded_channel();
            let session = runtime.spawn(run_viewer(
                (Ipv4Addr::LOCALHOST.to_string(), port),
                key.clone(),
                SETTINGS,
                true,
                events,
                frame.clone(),
                Arc::new(View(send.clone())),
            ));
            monitor.wait("committed first picture", |s| matches!(s, Signal::Frame(_))).await;
            {
                let shown = frame.lock().unwrap();
                assert!(shown.serial > before && shown.width > 0 && shown.height > 0);
                assert!(shown.display.is_some());
            }
            if local_stop {
                for paused in [true, false] {
                    commands.send(ViewerCommand::Pause(paused).into()).unwrap();
                    monitor.wait("pause acknowledgement", |s| matches!(s, Signal::Paused(value) if *value == paused)).await;
                    if paused {
                        tokio::time::sleep(Duration::from_millis(350)).await;
                    }
                }
                monitor.wait("picture after resume", |s| matches!(s, Signal::Frame(_))).await;
                commands.send(ViewerCommand::Disconnect.into()).unwrap();
            } else {
                host.send(HostCommand::End).unwrap();
            }
            let end = timeout(Duration::from_secs(8), session).await.expect("viewer did not stop").unwrap();
            assert_eq!(end.local_stop, local_stop, "{}", end.reason);
            assert_eq!(end.host_ended, !local_stop, "{}", end.reason);
            assert!(!end.should_retry(true));
            monitor.wait("host release", |s| matches!(s, Signal::Released)).await;
            let stopped = frame.lock().unwrap().serial;
            tokio::time::sleep(Duration::from_millis(100)).await;
            assert_eq!(stopped, frame.lock().unwrap().serial);
        }
        drop(host);
        timeout(Duration::from_secs(6), listener).await.expect("listener did not stop").unwrap();
        TcpListener::bind((Ipv4Addr::LOCALHOST, port)).await.expect("listener still owns its port");
    });
}

#[test]
#[ignore = "requires an isolated Windows preview"]
fn disconnect_during_windows_handshake_releases_the_socket() {
    isolated();
    let runtime = network_runtime();
    runtime.block_on(async {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (commands, queue) = mpsc::unbounded_channel();
        let (send, _signals) = mpsc::unbounded_channel();
        let session = runtime.spawn(run_viewer(
            (Ipv4Addr::LOCALHOST.to_string(), port),
            PairingKey::generate().unwrap(),
            SETTINGS,
            true,
            queue,
            Arc::default(),
            Arc::new(View(send)),
        ));
        let (mut peer, _) = timeout(Duration::from_secs(5), listener.accept()).await.unwrap().unwrap();
        commands.send(ViewerCommand::Disconnect.into()).unwrap();
        let end = timeout(Duration::from_secs(2), session).await.unwrap().unwrap();
        assert!(end.local_stop && !end.should_retry(true));
        let closed = timeout(Duration::from_secs(2), tokio::io::copy(&mut peer, &mut tokio::io::sink())).await.unwrap();
        if let Err(error) = closed {
            assert_eq!(error.kind(), std::io::ErrorKind::ConnectionReset);
        }
    });
}

#[test]
#[ignore = "requires an isolated, interactive Windows preview desktop"]
fn dropped_sharing_tasks_release_the_live_connection_and_recover_in_place() {
    isolated();
    let runtime = network_runtime();
    runtime.block_on(async {
        let key = PairingKey::generate().unwrap();
        let (send, signals) = mpsc::unbounded_channel();
        let mut monitor = Monitor { signals, current: None };
        let (mut host, mut listener) = listen(0, key.clone(), &send);
        let Signal::Listening(port) = monitor.wait("listener", |s| matches!(s, Signal::Listening(_))).await else { unreachable!() };
        let frame = Arc::new(Mutex::new(Frame::default()));
        let (commands, queue) = mpsc::unbounded_channel();
        let session =
            runtime.spawn(run_viewer((Ipv4Addr::LOCALHOST.to_string(), port), key.clone(), SETTINGS, true, queue, frame.clone(), Arc::new(View(send.clone()))));
        monitor.wait("first picture", |s| matches!(s, Signal::Frame(_))).await;
        for attempt in 1..=3 {
            // Simulate loss of the host process. No End command, no graceful goodbye.
            listener.abort();
            assert!(listener.await.unwrap_err().is_cancelled());
            assert!(host.is_closed());
            monitor.wait("unexpected loss", |s| matches!(s, Signal::Retry(RetryStatus::Waiting { attempt: n, .. }) if *n == attempt)).await;
            let (before, old) = {
                let shown = frame.lock().unwrap();
                (shown.serial, shown.stream.unwrap())
            };
            if attempt == 3 {
                commands.send(ViewerCommand::Disconnect.into()).unwrap();
                let end = timeout(Duration::from_secs(2), session).await.expect("cancel was ignored").unwrap();
                assert!(end.local_stop && !end.should_retry(true));
                assert_eq!(before, frame.lock().unwrap().serial);
                break;
            }
            commands.send(ViewerControl::Idle(true)).unwrap();
            monitor.wait("background deferral", |s| matches!(s, Signal::Retry(RetryStatus::Deferred { .. }))).await;
            (host, listener) = listen(port, key.clone(), &send);
            monitor.wait("rebind same port", |s| matches!(s, Signal::Listening(r) if *r == port)).await;
            // Stay in the background beyond the first reconnect deadline.
            tokio::time::sleep(Duration::from_millis(if attempt == 1 { 1200 } else { 150 })).await;
            assert_eq!(before, frame.lock().unwrap().serial, "old decoder published during recovery");
            commands.send(if attempt == 1 { ViewerControl::Idle(false) } else { ViewerControl::RetryNow }).unwrap();
            monitor.wait("retry", |s| matches!(s, Signal::Retry(RetryStatus::Connecting { attempt: n }) if *n == attempt)).await;
            if attempt == 2 {
                commands.send(ViewerControl::Idle(false)).unwrap();
            }
            monitor.wait("new committed picture", |s| matches!(s, Signal::Frame(_))).await;
            let shown = frame.lock().unwrap();
            assert!(shown.serial > before);
            assert_ne!(old.session_id, shown.stream.unwrap().session_id);
        }
    });
}
