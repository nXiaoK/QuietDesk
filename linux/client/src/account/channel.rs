//! The Go helper executes concurrent requests and can return them out of
//! order. Only writes share a lock. A viewer waiting for a relay or approval
//! must not hold up directory updates, other sessions or cancellation.
use crate::Result;
use quietdesk_core::account::AccountBridgeError;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::sync::{Arc, Mutex, mpsc};
use std::time::Duration;

#[derive(Deserialize)]
pub(super) struct Reply {
    id: u64,
    pub result: Option<Value>,
    pub error: Option<AccountBridgeError>,
}

type Pending = Arc<Mutex<Option<HashMap<u64, mpsc::Sender<Reply>>>>>;

pub(crate) struct Channel {
    writer: Mutex<(u64, Box<dyn Write + Send>)>,
    pending: Pending,
}

const MAX_REQUEST: usize = 1024 * 1024;
const MAX_RESPONSE: u64 = 8 * 1024 * 1024;

impl Channel {
    pub fn open(
        writer: impl Write + Send + 'static,
        reader: impl Read + Send + 'static,
    ) -> io::Result<Self> {
        Self::with_events(writer, reader, |_| false)
    }

    pub(crate) fn with_events(
        writer: impl Write + Send + 'static,
        reader: impl Read + Send + 'static,
        event: impl Fn(Option<Value>) -> bool + Send + 'static,
    ) -> io::Result<Self> {
        let pending: Pending = Arc::new(Mutex::new(Some(HashMap::new())));
        let incoming = pending.clone();
        std::thread::Builder::new()
            .name("quietdesk-account-replies".into())
            .spawn(move || {
                let mut reader = BufReader::new(reader);
                loop {
                    let mut data = Vec::new();
                    let read = reader
                        .by_ref()
                        .take(MAX_RESPONSE)
                        .read_until(b'\n', &mut data);
                    if read.is_err() || data.last() != Some(&b'\n') {
                        break;
                    }
                    let Ok(reply) = serde_json::from_slice::<Reply>(&data) else {
                        break;
                    };
                    if reply.id == 0 {
                        if reply.error.is_some() || reply.result.is_none() || !event(reply.result) {
                            break;
                        }
                        continue;
                    }
                    let Ok(mut lock) = incoming.lock() else {
                        return;
                    };
                    let Some(waiters) = lock.as_mut() else { return };
                    // A late reply to an expired request is not reusable.
                    if let Some(target) = waiters.remove(&reply.id) {
                        let _ = target.send(reply);
                    }
                }
                event(None);
                if let Ok(mut lock) = incoming.lock() {
                    // EOF or malformed framing invalidates the whole stream.
                    lock.take();
                }
            })?;
        Ok(Self {
            writer: Mutex::new((1, Box::new(writer))),
            pending,
        })
    }

    pub(super) fn exchange(&self, op: &str, params: Value) -> Result<Reply> {
        let (send, receive) = mpsc::channel();
        let id = {
            let mut writer = self.writer.lock().map_err(|_| "Account pipe unavailable")?;
            let id = writer.0;
            writer.0 = id.checked_add(1).ok_or("Account pipe exhausted")?;
            let mut frame = serde_json::to_vec(&json!({"id":id,"op":op,"params":params}))?;
            if frame.len() > MAX_REQUEST {
                return Err("Account request too large".into());
            }
            frame.push(b'\n');
            {
                let mut lock = self
                    .pending
                    .lock()
                    .map_err(|_| "Account pipe unavailable")?;
                let waiters = lock.as_mut().ok_or("Account helper disconnected")?;
                if waiters.len() >= 128 {
                    return Err("Account helper busy".into());
                }
                waiters.insert(id, send);
            }
            if let Err(error) = writer.1.write_all(&frame).and_then(|_| writer.1.flush()) {
                if let Ok(mut lock) = self.pending.lock() {
                    lock.take();
                }
                return Err(error.into());
            }
            id
        };
        match receive.recv_timeout(Duration::from_secs(120)) {
            Ok(reply) => Ok(reply),
            Err(error) => {
                if let Ok(mut lock) = self.pending.lock()
                    && let Some(waiters) = lock.as_mut()
                {
                    waiters.remove(&id);
                }
                Err(error.into())
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::net::UnixStream;

    fn pair() -> (Arc<Channel>, BufReader<UnixStream>) {
        let (host, peer) = UnixStream::pair().unwrap();
        peer.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        (
            Arc::new(Channel::open(host.try_clone().unwrap(), host).unwrap()),
            BufReader::new(peer),
        )
    }
    fn next(peer: &mut BufReader<UnixStream>) -> Value {
        let mut line = String::new();
        peer.read_line(&mut line).unwrap();
        serde_json::from_str(&line).unwrap()
    }

    #[test]
    fn session_request_can_stay_open_during_directory_refresh() {
        let (pipe, mut peer) = pair();
        let session = pipe.clone();
        let first = std::thread::spawn(move || {
            session
                .exchange("account.routes", json!({}))
                .unwrap()
                .result
        });
        let a = next(&mut peer);
        let refresh = std::thread::spawn(move || {
            pipe.exchange("account.state", json!({"since":10}))
                .unwrap()
                .result
        });
        let b = next(&mut peer);
        assert_eq!(b["op"], "account.state");
        assert_ne!(a["id"], b["id"]);
        writeln!(
            peer.get_mut(),
            "{}",
            json!({"id":b["id"],"result":{"rev":11}})
        )
        .unwrap();
        assert_eq!(refresh.join().unwrap(), Some(json!({"rev":11})));
        assert!(!first.is_finished());
        writeln!(
            peer.get_mut(),
            "{}",
            json!({"id":a["id"],"result":{"routes":[]}})
        )
        .unwrap();
        assert_eq!(first.join().unwrap(), Some(json!({"routes":[]})));
    }

    #[test]
    fn truncated_reply_fails_all_waiters_and_blocks_further_writes() {
        let (pipe, mut peer) = pair();
        let task = pipe.clone();
        let caller = std::thread::spawn(move || task.exchange("account.state", json!({})).is_err());
        next(&mut peer);
        peer.get_mut().write_all(b"{\"id\":1").unwrap();
        drop(peer);
        assert!(caller.join().unwrap());
        assert!(pipe.exchange("account.state", json!({})).is_err());
    }
}
