//! Only the Tauri child receives a workspace feed. No localhost HTTP
//! server and no WebView access to the account helper or SDL pipes.
use quietdesk_workspace_protocol::{self as wire, Event, Request, WindowCommand};
use serde::Serialize;
use std::io::{BufReader, Write};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{Receiver, SyncSender, sync_channel};
use std::time::Instant;

pub(super) enum Incoming {
    Call(Instant, Request),
    Event(Event),
    Stroke(Instant, wire::Stroke),
    Disconnected,
}

pub(super) struct Pipe {
    child: Child,
    incoming: Receiver<Incoming>,
    output: SyncSender<Vec<u8>>,
    pub ready: bool,
    pub visible: bool,
    pub focused: bool,
    pub start: Instant,
    pub feed: wire::Feed,
}

impl Pipe {
    pub fn spawn() -> crate::Result<Self> {
        let exe = std::env::current_exe()?;
        let helper = exe
            .parent()
            .ok_or("Missing application directory")?
            .join("../lib/quietdesk/QuietDeskWorkspace");
        let mut child = Command::new(helper)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()?;
        let mut writer = child.stdin.take().unwrap();
        let mut reader = BufReader::new(child.stdout.take().unwrap());
        let (output, rx) = sync_channel::<Vec<u8>>(16);
        let (messages, incoming) = sync_channel(64);
        let pipe = Self {
            child,
            incoming,
            output,
            ready: false,
            visible: true,
            focused: false,
            start: Instant::now(),
            feed: wire::Feed::default(),
        };
        std::thread::Builder::new()
            .name("workspace-replies".into())
            .spawn(move || {
                for data in rx {
                    if writer.write_all(&data).is_err() {
                        break;
                    }
                }
            })?;
        std::thread::Builder::new()
            .name("workspace-requests".into())
            .spawn(move || {
                while let Ok(data) = wire::receive(&mut reader, wire::MAX_REQUEST) {
                    let item = if let Ok(wire::Lifecycle { event }) = serde_json::from_slice(&data)
                    {
                        Incoming::Event(event)
                    } else if let Ok(wire::BoardInput { stroke }) = serde_json::from_slice(&data) {
                        Incoming::Stroke(Instant::now(), stroke)
                    } else if let Ok(request) = serde_json::from_slice::<Request>(&data) {
                        Incoming::Call(Instant::now(), request)
                    } else {
                        break;
                    };
                    if messages.send(item).is_err() {
                        return;
                    }
                }
                let _ = messages.send(Incoming::Disconnected);
            })?;
        Ok(pipe)
    }
    pub fn next(&self) -> Option<Incoming> {
        self.incoming.try_recv().ok()
    }
    pub fn send(&self, value: &impl Serialize) -> crate::Result<()> {
        self.output
            .try_send(wire::encode(value, wire::MAX_REPLY)?)
            .map_err(|_| "Workspace stopped accepting updates".into())
    }
    pub fn control(&self, window: WindowCommand) -> crate::Result<()> {
        self.send(&wire::Control { window })
    }
    pub fn show(&mut self) -> crate::Result<()> {
        self.visible = true;
        if self.ready {
            self.control(WindowCommand::Show)?;
        }
        Ok(())
    }
}

impl Drop for Pipe {
    fn drop(&mut self) {
        let _ = self.control(WindowCommand::Exit);
        for _ in 0..30 {
            if !matches!(self.child.try_wait(), Ok(None)) {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
