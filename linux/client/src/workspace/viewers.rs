//! Each SDL process owns its event loop. Only the workspace owns the account,
//! and a viewer pipe may only operate on that viewer's route and leases.
mod identity;
pub(super) mod navigation;
use super::records::{Device, Remember};
use super::{Context, Owner, clean, membership};
use crate::desktop::child::{Endpoint, Launch};
use identity::Gate;
use quietdesk_core::account::{AccountBridge, AccountBridgeError};
use quietdesk_desktop_native::assistance::Media;
use quietdesk_workspace_protocol::{Session, receive, rpc::Failure, send};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::HashSet;
use std::io::BufReader;
use std::process::{Child, ChildStdout, Command, Stdio};
use std::sync::mpsc::{SyncSender, sync_channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Call {
    id: u64,
    op: String,
    params: Value,
}

fn denied() -> AccountBridgeError {
    AccountBridgeError {
        code: "invalid".into(),
        message: "Session scope expired".into(),
    }
}

struct Grant {
    requests: Arc<Mutex<navigation::Requests>>,
    identity: Option<Arc<Mutex<Gate>>>,
    context: Context,
    device: Option<Uuid>,
    handshakes: HashSet<String>,
    circuits: HashSet<String>,
}

impl Grant {
    fn matches(&self, op: &str, p: &Value) -> bool {
        if let Some(gate) = &self.identity
            && gate.lock().is_ok_and(|g| g.accepts(op, p))
        {
            return true;
        }
        let target = self
            .device
            .is_some_and(|id| p["uuid"].as_str().and_then(|v| v.parse::<Uuid>().ok()) == Some(id));
        match op {
            "account.connectionReports.submit" => true,
            "relay.nodes" | "relay.switch" => {
                target
                    && self.identity.is_none()
                    && p.as_object().is_some_and(|map| {
                        map.keys()
                            .all(|k| matches!(k.as_str(), "uuid" | "node" | "exchange"))
                    })
            }
            "account.routes" | "relay.viewerTicket" | "relay.exchange.start" => {
                target && p["session"].is_null()
            }
            "qdax.viewer.start" => target && p["mode"] == "account",
            "qdax.viewer.step" | "qdax.cancel" => p["session"]
                .as_str()
                .is_some_and(|id| self.handshakes.contains(id)),
            "relay.exchange.status" | "relay.exchange.stop" => p["handle"]
                .as_str()
                .is_some_and(|id| self.circuits.contains(id)),
            _ => false,
        }
    }

    fn invoke(&mut self, op: &str, p: Value) -> Result<Value, AccountBridgeError> {
        let bridge = self.context.bridge.as_ref().ok_or_else(denied)?;
        let snapshot = bridge.request("account.state", json!({}))?;
        if self.context.owner.is_none() || membership(&snapshot) != self.context.owner {
            return Err(denied());
        }
        if op != "session.end"
            && self
                .identity
                .as_ref()
                .is_some_and(|g| !g.lock().is_ok_and(|gate| gate.current(&snapshot)))
        {
            return Err(denied());
        }
        if op == "account.state" {
            // Return only the reporting flags and the current target's
            // switch capability. No other device, node or account directory.
            let features = &snapshot["server"]["features"];
            let mut devices = vec![];
            if let Some(id) = self.device
                && let Some(d) = snapshot["devices"].as_array().and_then(|list| {
                    list.iter()
                        .find(|d| d["uuid"] == id.to_string() && d["self"] != true)
                })
            {
                devices.push(
                    json!({"uuid":id,"nid":d["nid"],"status":d["status"],"relaySwitchable":d["relaySwitchable"]}),
                );
            }
            let switch_session = self
                .identity
                .as_ref()
                .and_then(|g| g.lock().ok()?.switch_session().cloned());
            return Ok(
                json!({"phase":snapshot["phase"],"devices":devices,"directoryEpoch":snapshot["directoryEpoch"],
                "switchSession":switch_session,
                "peerCutoff":self.device.map(|id| super::tools::cutoff(&snapshot,id)),
                "server":{"features":{
                "connectionReports":features["connectionReports"],
                "platformRelay":features["platformRelay"], "clientRouteSwitch":features["clientRouteSwitch"],
                "exchangeRelay":features["exchangeRelay"],"idRelaySwitch":features["idRelaySwitch"]
            }},"connectionReportRevision":snapshot["connectionReportRevision"]}),
            );
        }
        if !self.matches(op, &p) || self.handshakes.len() > 32 || self.circuits.len() > 32 {
            return Err(denied());
        }
        let value = bridge.request(op, p.clone())?;
        if let Some(gate) = &self.identity {
            gate.lock().map_err(|_| denied())?.register(op, &value)?;
        }
        match op {
            "qdax.viewer.start" => {
                self.handshakes
                    .insert(value["session"].as_str().ok_or_else(denied)?.into());
            }
            "qdax.cancel" | "qdax.viewer.step" if op == "qdax.cancel" || value["done"] == true => {
                self.handshakes
                    .remove(p["session"].as_str().unwrap_or_default());
            }
            "relay.exchange.start" => {
                self.circuits
                    .insert(value["handle"].as_str().ok_or_else(denied)?.into());
            }
            "relay.exchange.stop" => {
                self.circuits
                    .remove(p["handle"].as_str().unwrap_or_default());
            }
            _ => {}
        }
        Ok(value)
    }

    fn serve(
        mut self,
        out: ChildStdout,
        tx: SyncSender<Value>,
        state: Arc<Mutex<(Session, Media)>>,
        connected: SyncSender<(String, String)>,
        preview: Arc<Mutex<Preview>>,
        history: super::diagnostics::Sink,
    ) {
        let mut sent = false;
        let mut input = BufReader::new(out);
        while let Ok(data) = receive(&mut input, 1024 * 1024) {
            let Ok(Call { id, op, params }) = serde_json::from_slice(&data) else {
                break;
            };
            if id == 0 {
                if op == "window.quality" {
                    history.publish(params);
                    continue;
                }
                if op == "window.preview" {
                    if let Ok(mut slot) = preview.lock() {
                        slot.accept(&params)
                    }
                    continue;
                }
                if op == "window.tools" {
                    if let Ok(mut pending) = self.requests.lock() {
                        pending.request(&params);
                    }
                    continue;
                }
                if params["connected"] != true
                    && let Ok(mut slot) = preview.lock()
                {
                    slot.clear()
                }
                if op != "window.state" {
                    break;
                }
                if let Ok(mut pending) = self.requests.lock() {
                    pending.observe(&params)
                }
                if let Ok(mut state) = state.lock() {
                    let (session, media) = &mut *state;
                    *media = Media {
                        viewing: params["viewing"] == true,
                        control: params["control"] == true,
                        camera: params["camera"] == true,
                    };
                    let name = clean(&params["host"]);
                    if !name.is_empty() {
                        session.title = name;
                    }
                    if !sent && params["connected"] == true {
                        let _ =
                            connected.try_send((session.title.clone(), clean(&params["route"])));
                        sent = true;
                    }
                    let status = [clean(&params["route"]), clean(&params["status"])]
                        .into_iter()
                        .filter(|s| !s.is_empty())
                        .collect::<Vec<_>>()
                        .join(" · ");
                    session.status = (!status.is_empty()).then_some(status);
                }
                continue;
            }
            let reply = match self.invoke(&op, params) {
                Ok(value) => json!({"id":id,"result":value}),
                Err(error) => json!({"id":id,"error":error}),
            };
            if tx.send(reply).is_err() {
                break;
            }
        }
    }
}

impl Drop for Grant {
    fn drop(&mut self) {
        if let Some(bridge) = &self.context.bridge {
            if let Some(gate) = &self.identity
                && let Some(end) = gate.lock().ok().and_then(|mut state| state.abandon())
                && bridge
                    .request("account.state", json!({}))
                    .is_ok_and(|s| membership(&s) == self.context.owner)
            {
                let _ = bridge.request("session.end", end);
            }
            for id in self.handshakes.drain() {
                let _ = bridge.request("qdax.cancel", json!({"session":id}));
            }
            for handle in self.circuits.drain() {
                let _ = bridge.request("relay.exchange.stop", json!({"handle":handle}));
            }
        }
    }
}

#[derive(Default)]
struct Preview {
    request: Option<(Uuid, Instant)>,
    data: Option<(String, Instant)>,
}
impl Preview {
    fn clear(&mut self) {
        *self = Self::default()
    }
    fn accept(&mut self, value: &Value) {
        let Some((id, start)) = self.request else {
            return;
        };
        if value["id"] != id.to_string() || start.elapsed() > Duration::from_secs(2) {
            return;
        }
        self.data = value["image"]
            .as_str()
            .filter(|s| {
                s.len() <= 174764
                    && s.starts_with("iVBORw0KGgo")
                    && s.len() % 4 == 0
                    && s.bytes()
                        .all(|c| c.is_ascii_alphanumeric() || b"/+=".contains(&c))
            })
            .map(|s| (s.to_owned(), Instant::now()));
    }
    fn get(&mut self, input: &SyncSender<Value>) -> Option<String> {
        if self
            .request
            .is_none_or(|(_, start)| start.elapsed() >= Duration::from_millis(900))
        {
            let id = Uuid::new_v4();
            if input
                .try_send(json!({"id":0,"result":{"preview":id}}))
                .is_ok()
            {
                self.request = Some((id, Instant::now()));
            }
        }
        if self
            .data
            .as_ref()
            .is_some_and(|(_, time)| time.elapsed() > Duration::from_secs(2))
        {
            self.data = None
        }
        self.data.as_ref().map(|(image, _)| image.clone())
    }
}
pub(super) struct Viewer {
    local_peer: Option<super::tools::Peer>,
    requests: Arc<Mutex<navigation::Requests>>,
    identity: Option<Arc<Mutex<Gate>>>,
    preview: Arc<Mutex<Preview>>,
    pub key: Option<Device>,
    pub node: Option<Box<crate::desktop::relay::Node>>,
    // A child keeps its own private copy of the relay for reconnects. Freeze
    // edits until that child exits, including while it is reconnecting.
    pub saved_local_relay: bool,
    pending: Option<Remember>,
    connected: std::sync::mpsc::Receiver<(String, String)>,
    pub id: String,
    temporary: bool,
    sent_receipt: Option<quietdesk_desktop_native::assistance::Receipt>,
    owner: Option<Owner>,
    state: Arc<Mutex<(Session, Media)>>,
    child: Child,
    input: SyncSender<Value>,
    closing: Option<Instant>,
}

impl Viewer {
    pub fn clear_preview(&self) {
        if let Ok(mut slot) = self.preview.lock() {
            slot.clear()
        }
    }
    pub fn preview(&self) -> Option<String> {
        if self.closing.is_some() {
            return None;
        }
        self.preview.lock().ok()?.get(&self.input)
    }
    pub fn connected(&mut self) -> Option<(Remember, String, String)> {
        let (name, route) = self.connected.try_recv().ok()?;
        let mut request = self.pending.take()?;
        if let Remember::Cross(_, remote) = &mut request {
            *remote = Some(
                self.identity
                    .as_ref()?
                    .lock()
                    .ok()?
                    .remote(self.owner.as_ref()?)?,
            )
        }
        Some((request, name, route))
    }
    pub fn open(
        context: Context,
        launch: Launch,
        title: String,
        pending: Option<Remember>,
        history: super::diagnostics::Sink,
        saved_local_relay: bool,
    ) -> crate::Result<Self> {
        let identity = match &launch.target {
            Endpoint::Identity(info) => Some(Arc::new(Mutex::new(Gate::new(info)))),
            _ => None,
        };
        let device = match &launch.target {
            Endpoint::Account { id } => Some(*id),
            _ => None,
        };
        let node = match &launch.target {
            Endpoint::Relay {
                node, synced: true, ..
            } => Some(node.clone()),
            _ => None,
        };
        let mut child = Command::new(std::env::current_exe()?)
            .args(["view", "--workspace-session"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()?;
        let mut writer = child.stdin.take().unwrap();
        let output = child.stdout.take().unwrap();
        let (input, rx) = sync_channel::<Value>(32);
        let id = Uuid::new_v4().to_string();
        let temporary = matches!(&launch.target, Endpoint::Assistance(_));
        let state = Arc::new(Mutex::new((
            Session {
                id: id.clone(),
                title,
                status: None,
            },
            Media::default(),
        )));
        let (connected, rx_connected) = sync_channel(1);
        let preview = Arc::new(Mutex::new(Preview::default()));
        let requests = Arc::new(Mutex::new(navigation::Requests::default()));
        let viewer = Self {
            saved_local_relay,
            requests: requests.clone(),
            local_peer: navigation::local_peer(&launch, &context),
            preview: preview.clone(),
            pending,
            connected: rx_connected,
            key: device
                .zip(context.owner.clone())
                .map(|(id, member)| Device::Member(member, id)),
            id,
            temporary,
            sent_receipt: None,
            identity: identity.clone(),
            owner: (temporary || device.is_some() || node.is_some() || identity.is_some())
                .then(|| context.owner.clone())
                .flatten(),
            node,
            state: state.clone(),
            child,
            input: input.clone(),
            closing: None,
        };
        send(&mut writer, &launch, 8192)?;
        std::thread::Builder::new()
            .name("workspace-viewer-out".into())
            .spawn(move || {
                for reply in rx {
                    if send(&mut writer, &reply, 8 * 1024 * 1024).is_err() {
                        break;
                    }
                }
            })?;
        std::thread::Builder::new()
            .name("workspace-viewer-in".into())
            .spawn(move || {
                Grant {
                    requests,
                    identity,
                    context,
                    device,
                    handshakes: HashSet::new(),
                    circuits: HashSet::new(),
                }
                .serve(output, input, state, connected, preview, history)
            })?;
        Ok(viewer)
    }

    pub fn alive(&mut self, inventory: &super::Inventory) -> bool {
        let owner = &inventory.context.owner;
        if let Some(gate) = &self.identity
            && !gate.lock().is_ok_and(|g| g.current(&inventory.state))
        {
            self.end()
        }
        if self.owner.is_some() && &self.owner != owner && self.closing.is_none() {
            self.end();
        }
        if self.closing.is_some_and(|start| {
            start.elapsed()
                > if self.temporary {
                    Duration::from_millis(200)
                } else {
                    Duration::from_secs(5)
                }
        }) {
            return false;
        }
        matches!(self.child.try_wait(), Ok(None))
    }

    pub fn snapshot(&self) -> Option<Session> {
        self.state.lock().ok().map(|view| view.0.clone())
    }
    pub fn refresh_assistance(&mut self, data: quietdesk_desktop_native::assistance::Receipt) {
        if self.temporary
            && self.closing.is_none()
            && self.sent_receipt.as_ref() != Some(&data)
            && self
                .input
                .try_send(json!({"id":0,"result":{"receipt":&data}}))
                .is_ok()
        {
            self.sent_receipt = Some(data);
        }
    }

    pub fn assistance(&self) -> Option<Media> {
        if !self.temporary || self.closing.is_some() {
            return None;
        }
        self.state.lock().ok().map(|view| view.1)
    }

    pub fn action(viewers: &mut [Self], id: &str, end: bool) -> Result<(), Failure> {
        let viewer = viewers
            .iter_mut()
            .find(|v| v.id == id && v.closing.is_none())
            .ok_or("stale")?;
        if end {
            viewer.end();
        } else {
            viewer
                .input
                .try_send(json!({"id":0,"result":"focus"}))
                .map_err(|_| "busy")?;
        }
        Ok(())
    }

    pub fn end(&mut self) {
        if self.closing.is_some() {
            return;
        }
        self.clear_preview();
        let _ = self.input.try_send(json!({"id":0,"result":"end"}));
        self.closing = Some(Instant::now());
    }
}

impl Drop for Viewer {
    fn drop(&mut self) {
        if matches!(self.child.try_wait(), Ok(None)) {
            let _ = self.child.kill();
        }
        let _ = self.child.wait();
    }
}

#[test]
fn session_only_controls_its_own_connections() {
    let id = Uuid::new_v4();
    let grant = Grant {
        requests: Default::default(),
        identity: None,
        context: Context::default(),
        device: Some(id),
        handshakes: ["abc".into()].into(),
        circuits: ["lease".into()].into(),
    };
    assert!(grant.matches("account.routes", &json!({"uuid":id})));
    assert!(!grant.matches("account.routes", &json!({"uuid":Uuid::new_v4()})));
    assert!(!grant.matches("account.logout", &json!({})));
    for operation in ["relay.nodes", "relay.switch"] {
        assert!(grant.matches(operation, &json!({"uuid":id,"node":"ra","exchange":true})));
        assert!(!grant.matches(operation, &json!({"uuid":Uuid::new_v4(),"node":"ra"})));
        assert!(!grant.matches(operation, &json!({"uuid":id,"session":"unrelated"})));
    }
    assert!(!grant.matches("qdax.viewer.start", &json!({"mode":"code","uuid":id})));
    assert!(grant.matches("qdax.cancel", &json!({"session":"abc"})));
    assert!(grant.matches("relay.exchange.stop", &json!({"handle":"lease"})));
    assert!(!grant.matches("relay.exchange.stop", &json!({"handle":"abc"})));
}

#[test]
fn lost_focus_drops_the_last_frame_and_invalidates_late_previews() {
    let mut preview = Preview::default();
    let (tx, rx) = sync_channel(1);
    assert!(preview.get(&tx).is_none());
    let request = rx.recv().unwrap();
    let reply = json!({"id":request["result"]["preview"],"image":"iVBORw0KGgo="});
    preview.accept(&reply);
    assert!(preview.get(&tx).is_some());
    preview.clear();
    preview.accept(&reply);
    assert!(preview.get(&tx).is_none());
    let next = rx.recv().unwrap();
    preview.accept(&json!({"id":next["result"]["preview"],"image":"https://remote.example/image"}));
    assert!(preview.get(&tx).is_none());
}

#[cfg(test)]
pub(crate) fn fixture_id_viewer(
    kernel: Arc<crate::account::Bridge>,
    login: &crate::desktop::identity::Identity,
) -> Arc<dyn AccountBridge> {
    struct Scoped(Mutex<Grant>);
    impl AccountBridge for Scoped {
        fn request(&self, op: &str, params: Value) -> Result<Value, AccountBridgeError> {
            self.0.lock().unwrap().invoke(op, params)
        }
    }
    let owner = membership(&kernel.request("account.state", json!({})).unwrap());
    assert!(owner.is_some());
    let gate = Gate::new(login);
    Arc::new(Scoped(Mutex::new(Grant {
        requests: Default::default(),
        identity: Some(Arc::new(Mutex::new(gate))),
        device: None,
        context: Context {
            bridge: Some(kernel),
            owner,
        },
        handshakes: HashSet::new(),
        circuits: HashSet::new(),
    })))
}
