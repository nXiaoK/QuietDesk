//! Interop fixture only. A Swift test supplies two synthetic IDRs and a fresh
//! pairing code over a private pipe. There is no desktop, device or input sink.
use crate::{emit, input_lines, read_recording};
use quietdesk_core::PairingKey;
use quietdesk_core::capabilities::{SessionCapabilities, SessionCapability};
use quietdesk_core::desktop_handoff::{Action, Approval, Handoff, LocalLease, Stamp, Stop};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::media::{Gate, HostFrame, HostMedia, HostMediaEvent, MediaControl, MediaFeedback, MediaFrame, MediaOperation};
use quietdesk_core::session_permissions::SessionPermission as Rights;
use quietdesk_core::tls::{Acceptor, SecureStream};
use quietdesk_core::video::EncodedFrame;
use quietdesk_core::wire::{Message, MessageKind, read_message};
use serde_json::json;
use std::collections::HashMap;
use std::time::{Duration, Instant};
use tokio::io::AsyncWriteExt;
use tokio::net::TcpListener;
use uuid::Uuid;

fn invalid() -> DeskError {
    DeskError::invalid("unexpected desktop transition fixture state")
}

struct Host {
    socket: SecureStream,
    caps: SessionCapabilities,
    media: HostMedia,
}

impl Host {
    async fn send(&mut self, message: Message) -> Result<()> {
        self.socket.write_all(&message.framed()?).await?;
        Ok(())
    }

    async fn next(&mut self, kind: MessageKind) -> Result<Message> {
        loop {
            let incoming = read_message(&mut self.socket).await?.ok_or_else(invalid)?;
            match incoming.kind {
                MessageKind::Ping => self.send(Message::new(MessageKind::Pong, incoming.payload)).await?,
                MessageKind::MediaFeedback => {
                    let (_, replies) = self.media.feedback(&MediaFeedback::decode(&incoming.payload)?);
                    if !replies.is_empty() {
                        return Err(invalid());
                    }
                }
                received if received == kind => return Ok(incoming),
                _ => return Err(invalid()),
            }
        }
    }

    async fn media_step(&mut self) -> Result<()> {
        let mut control = MediaControl::read(&self.next(MessageKind::MediaControl).await?)?;
        // Exercise the full prepare/ready/commit handshake for both sources.
        if control.operation == MediaOperation::Request {
            control.fast_recovery = None;
        }
        for event in self.media.control(&control, false)? {
            if let HostMediaEvent::Send(reply) = event {
                self.send(reply.message()?).await?;
            }
        }
        Ok(())
    }

    async fn sync(&mut self, session: &mut Handoff, expected: Rights) -> Result<Stamp> {
        let state = session.state();
        if state.permissions.permissions() != expected {
            return Err(invalid());
        }
        self.send(state.permissions.message(&self.caps)?.ok_or_else(invalid)?).await?;
        Ok(state.stamp)
    }

    async fn confirm(&mut self, session: &mut Handoff, lease: Option<LocalLease>) -> Result<()> {
        self.send(session.request_confirmation().ok_or_else(invalid)?).await?;
        let reply = self.next(MessageKind::DesktopTransition).await?;
        if !session.acknowledge(&reply, || lease.ok_or(Stop::WrongSource)) {
            return Err(invalid());
        }
        Ok(())
    }

    async fn present(&mut self, session: &mut Handoff, lease: LocalLease, picture: EncodedFrame) -> Result<Stamp> {
        while self.media.preparing().is_none() {
            self.media_step().await?;
        }
        let stream = self.media.preparing().ok_or_else(invalid)?;
        let before = session.state().stamp;
        if !session.attach(before, lease, stream) {
            return Err(invalid());
        }
        let view = self.sync(session, Rights::VIEW).await?;
        let ready = self.media.prepared().ok_or_else(invalid)?;
        self.send(ready.message()?).await?;
        while self.media.gate() != Gate::One {
            self.media_step().await?;
        }
        // Sequence one deliberately recurs. Only the new stream may be confirmed.
        let HostFrame::Media(message) = self.media.frame(1, picture)? else {
            return Err(invalid());
        };
        let header = MediaFrame::decode(&message.payload)?.header;
        let ticket = session.enqueue(view, Action::Frame(header)).ok_or_else(invalid)?;
        if !session.perform(ticket, || Ok(lease), |action| action == Action::Frame(header)) {
            return Err(invalid());
        }
        self.send(message).await?;
        while self.media.gate() != Gate::Open {
            self.media_step().await?;
        }
        if !session.committed(view, header) || session.enqueue(view, Action::Input).is_some() {
            return Err(invalid());
        }
        self.confirm(session, Some(lease)).await?;
        self.sync(session, Rights::VIEW | Rights::INPUT).await
    }
}

pub async fn run(options: &HashMap<String, String>) -> Result<()> {
    tokio::time::timeout(Duration::from_secs(25), exercise(options)).await.map_err(|_| DeskError::platform("desktop transition fixture timed out"))?
}

async fn exercise(options: &HashMap<String, String>) -> Result<()> {
    let picture = |name: &str| read_recording(options.get(name).ok_or_else(invalid)?)?.into_iter().next().ok_or_else(invalid);
    let (first, second) = (picture("recording")?, picture("second-recording")?);
    let mut pipe = input_lines();
    let key = pipe.recv().await.ok_or_else(invalid)?;
    let acceptor = Acceptor::new(&PairingKey::parse(key["code"].as_str().ok_or_else(invalid)?)?)?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    emit(json!({"event":"listening","port":listener.local_addr()?.port()}));
    let (tcp, _) = listener.accept().await?;
    drop(listener);
    let caps = SessionCapabilities::host(true, &[SessionCapability::SessionPermissions, SessionCapability::DesktopTransitionV1]);
    let mut host = Host { socket: acceptor.accept(tcp).await?, caps, media: HostMedia::default() };
    let offer = host.next(MessageKind::CapabilityOffer).await?;
    let response = host.caps.receive(&offer.payload)?.ok_or_else(invalid)?;
    host.send(response).await?;

    let grants = Rights::VIEW | Rights::INPUT;
    let approval = Approval {
        controller: Uuid::new_v4(),
        machine: Uuid::new_v4(),
        machine_version: 1,
        boot: Uuid::new_v4(),
        user: Uuid::new_v4(),
        grant: Uuid::new_v4(),
        initial_grants: grants,
        continued_grants: grants,
    };
    let expires = Instant::now() + Duration::from_secs(20);
    let lease = LocalLease { approval, source: Uuid::new_v4(), expires };
    let mut session = Handoff::new(&host.caps, approval, expires, Duration::from_secs(10)).ok_or_else(invalid)?;
    let initial = host.sync(&mut session, Rights::default()).await?;
    let old = host.present(&mut session, lease, first).await?;
    let stale = session.enqueue(old, Action::Input).ok_or_else(invalid)?;
    let mut recovery = vec![];
    if !session.begin_change(old, || {
        recovery = host.media.interrupted().1;
        recovery.len() == 1
    }) {
        return Err(invalid());
    }
    let blank = host.sync(&mut session, Rights::default()).await?;
    if session.enqueue(blank, Action::Input).is_some() {
        return Err(invalid());
    }
    host.confirm(&mut session, None).await?;
    host.send(recovery.remove(0).message()?).await?;
    let fresh = LocalLease { source: Uuid::new_v4(), ..lease };
    let active = host.present(&mut session, fresh, second).await?;
    if active.session_id != initial.session_id || active.surface_epoch != 2 || session.perform(stale, || Ok(lease), |_| true) {
        return Err(invalid());
    }
    session.stop(Stop::Revoked);
    host.sync(&mut session, Rights::default()).await?;
    if pipe.recv().await.ok_or_else(invalid)?["finished"] != true {
        return Err(invalid());
    }
    emit(json!({"event":"completed", "session":active.session_id}));
    Ok(())
}
