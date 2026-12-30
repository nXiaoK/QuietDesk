use super::*;
use std::sync::mpsc::{self, Receiver, SyncSender, TryRecvError};

#[derive(Clone, PartialEq, serde::Serialize, serde::Deserialize)]
pub(super) struct Owner {
    pub server: String,
    pub account: String,
    pub device: Uuid,
}

pub(super) fn membership(state: &Value) -> Option<Owner> {
    if state["phase"] != "loggedIn" {
        return None;
    }
    let server = state["server"]["url"].as_str()?.to_owned();
    let account = state["account"]["id"].as_str()?.to_owned();
    let device = state["device"]["uuid"].as_str()?.parse::<Uuid>().ok()?;
    if account.is_empty() || server.is_empty() || device.is_nil() {
        return None;
    }
    Some(Owner {
        server,
        account,
        device,
    })
}

#[derive(Clone, Default)]
pub(super) struct Context {
    pub bridge: Option<Arc<Bridge>>,
    pub owner: Option<Owner>,
}

impl Context {
    pub fn request(&self, method: &str, params: Value, en: bool) -> Result<Value, String> {
        let fail = |zh: &str, eng: &str| if en { eng.to_owned() } else { zh.to_owned() };
        let bridge = self
            .bridge
            .as_ref()
            .ok_or_else(|| fail("账号助手不可用", "Account helper unavailable"))?;
        let error = |e: quietdesk_core::account::AccountBridgeError| {
            if en {
                match e.code.as_str() {
                    "network" => "Account service is unreachable.",
                    "invalid" => "Check the input.",
                    "not_logged_in" => "Sign in again.",
                    _ => "The account request failed. Check the server and permissions.",
                }
                .to_owned()
            } else {
                e.message
            }
        };
        let state = bridge.request("account.state", json!({})).map_err(error)?;
        if membership(&state) != self.owner {
            return Err(fail("账号已变化", "Account changed"));
        }
        bridge.request(method, params).map_err(error)
    }
}

struct Watch {
    notify: SyncSender<()>,
    receiver: Receiver<(Arc<Bridge>, Value)>,
}

impl Watch {
    fn start() -> Self {
        let (notify, wake) = mpsc::sync_channel(1);
        let (tx, receiver) = mpsc::sync_channel(2);
        std::thread::spawn(move || {
            let Ok(bridge) = Bridge::open().map(Arc::new) else {
                return;
            };
            let mut rev = None;
            loop {
                let request = rev.map_or(json!({}), |since: u64| json!({"since":since}));
                let Ok(state) = bridge.request("account.state", request) else {
                    break;
                };
                if state["unchanged"] != true {
                    let Some(next) = state["rev"].as_u64() else {
                        break;
                    };
                    rev = Some(next);
                    if tx.send((bridge.clone(), state)).is_err() {
                        break;
                    }
                }
                if matches!(
                    wake.recv_timeout(Duration::from_millis(480)),
                    Err(mpsc::RecvTimeoutError::Disconnected)
                ) {
                    break;
                }
            }
        });
        Self { notify, receiver }
    }
}

pub(super) struct Inventory {
    watch: Option<Watch>,
    pub context: Context,
    pub state: Value,
    pub waiting: bool,
    pub disconnected: bool,
}

impl Inventory {
    #[cfg(test)]
    pub fn offline() -> Self {
        Self {
            watch: None,
            context: Default::default(),
            state: Value::Null,
            waiting: false,
            disconnected: false,
        }
    }

    pub fn start() -> Self {
        Self {
            watch: Some(Watch::start()),
            context: Context::default(),
            state: Value::Null,
            waiting: true,
            disconnected: false,
        }
    }
    pub fn refresh(&mut self) {
        if let Some(watch) = &self.watch {
            let _ = watch.notify.try_send(());
        } else {
            *self = Self::start();
        }
    }
    pub fn tick(&mut self) -> bool {
        let Some(watch) = &self.watch else {
            return false;
        };
        match watch.receiver.try_recv() {
            Ok((bridge, state)) => {
                self.waiting = false;
                self.context = Context {
                    owner: membership(&state),
                    bridge: Some(bridge),
                };
                self.state = state;
            }
            Err(TryRecvError::Empty) => return false,
            Err(TryRecvError::Disconnected) => {
                self.watch = None;
                self.waiting = false;
                self.disconnected = true;
                self.context = Context::default();
                self.state = Value::Null;
            }
        }
        true
    }

    pub fn peers(&self) -> impl Iterator<Item = &Value> {
        self.state["devices"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|p| {
                self.context.owner.is_some() && p["self"] != true && p["representedBy"].is_null()
            })
            .filter(|p| peer_id(p).is_some())
    }

    pub fn name(&self) -> Option<String> {
        let me = &self.state["account"];
        [clean(&me["displayName"]), clean(&me["username"])]
            .into_iter()
            .find(|s| !s.is_empty())
    }
}

pub(super) fn peer_id(peer: &Value) -> Option<Uuid> {
    peer["uuid"]
        .as_str()?
        .parse::<Uuid>()
        .ok()
        .filter(|id| !id.is_nil())
}

pub(super) fn device_id(peer: &Value) -> Option<String> {
    let id = peer["nid"]
        .as_u64()
        .filter(|n| (100_000_000..=999_999_999).contains(n))?
        .to_string();
    Some(format!("{} {} {}", &id[..3], &id[3..6], &id[6..]))
}

pub(super) fn can_connect(peer: &Value) -> bool {
    peer["online"] == true
        && peer["status"] == "connectable"
        && peer["self"] != true
        && peer["representedBy"].is_null()
}

#[test]
fn only_live_authorized_peers_are_connectable() {
    let mut row =
        json!({"uuid":Uuid::new_v4(),"nid":123456789,"online":true,"status":"notSharing"});
    assert!(!can_connect(&row));
    assert_eq!(device_id(&row).as_deref(), Some("123 456 789"));
    row["status"] = json!("connectable");
    assert!(can_connect(&row));
    row["representedBy"] = json!(Uuid::new_v4());
    assert!(!can_connect(&row));
    row["nid"] = json!(1234);
    assert!(device_id(&row).is_none());
}
