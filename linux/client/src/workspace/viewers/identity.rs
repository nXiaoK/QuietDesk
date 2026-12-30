//! Parent-side scope for one ID window. The child can request only
//! its original number and sessions returned for that number.
use super::*;
use crate::desktop::identity::Identity;
use crate::workspace::records::Remote;
use quietdesk_core::{
    account::{AccountCredential, AccountDevice, AccountRoute, DeviceId, RoutePlan, SessionId},
    tls::CredentialScope,
};

struct Plan {
    id: SessionId,
    relays: Vec<Uuid>,
    switchable: bool,
    started: Option<Instant>,
}

pub(super) struct Gate {
    nid: DeviceId,
    expected: Option<Uuid>,
    plan: Option<Plan>,
    can_verify: bool,
    verified: Option<(Uuid, Option<AccountCredential>)>,
}
impl Gate {
    pub fn new(input: &Identity) -> Self {
        Self {
            nid: input.nid,
            expected: input.expected,
            plan: None,
            can_verify: !input.secret.is_empty(),
            verified: input
                .expected
                .zip(input.trusted.clone())
                .map(|(id, c)| (id, Some(c))),
        }
    }
    pub fn accepts(&self, op: &str, p: &Value) -> bool {
        let number = p["nid"].as_u64() == Some(u32::from(self.nid).into());
        if op == "account.routes" {
            return self.plan.is_none() && number && p["uuid"].is_null() && p["tool"].is_null();
        }
        let Some(plan) = &self.plan else { return false };
        if p["session"] != plan.id.as_str() {
            return false;
        }
        match op {
            "relay.nodes" | "relay.switch" => {
                self.switch_session().is_some()
                    && p["uuid"].as_str().and_then(|s| s.parse::<Uuid>().ok()) == self.expected
                    && p.as_object().is_some_and(|map| {
                        map.keys()
                            .all(|k| matches!(k.as_str(), "uuid" | "session" | "node" | "exchange"))
                    })
            }
            "qdax.viewer.start" => {
                number
                    && self.can_verify
                    && p["mode"] == "code"
                    && p["uuid"].is_null()
                    && plan.started.is_none()
            }
            "relay.viewerTicket" => p["uuid"].is_null() && p["traffic"].is_null(),
            "relay.exchange.start" => {
                p["uuid"]
                    .as_str()
                    .and_then(|s| s.parse::<Uuid>().ok())
                    .is_some_and(|d| plan.relays.contains(&d))
                    && p["traffic"].is_null()
            }
            "session.begin" => {
                self.verified.is_some()
                    && plan.started.is_none()
                    && p["role"] == "viewer"
                    && matches!(p["route"].as_str(), Some("relay" | "lan" | "publicDirect"))
            }
            "session.end" => true,
            _ => false,
        }
    }
    pub fn switch_session(&self) -> Option<&SessionId> {
        let plan = self.plan.as_ref()?;
        let (peer, _) = self.verified.as_ref()?;
        (plan.started.is_some()
            && plan.switchable
            && self.expected == Some(*peer)
            && plan.relays.contains(peer))
        .then_some(&plan.id)
    }
    pub fn current(&self, snapshot: &Value) -> bool {
        !self.plan.as_ref().is_some_and(|plan| {
            snapshot["endedSessions"]
                .as_array()
                .is_some_and(|a| a.iter().any(|v| v == plan.id.as_str()))
        })
    }
    pub fn register(&mut self, op: &str, value: &Value) -> Result<(), AccountBridgeError> {
        match op {
            "account.routes" => {
                let RoutePlan::Code {
                    session,
                    target,
                    routes,
                } = serde_json::from_value(value.clone()).map_err(|_| denied())?
                else {
                    return Err(denied());
                };
                if target.nid != self.nid {
                    return Err(denied());
                }
                let relays = routes
                    .iter()
                    .filter_map(|r| {
                        if let AccountRoute::Relay(v) = r {
                            Some(v.device_id)
                        } else {
                            None
                        }
                    })
                    .collect();
                self.plan = Some(Plan {
                    id: session,
                    relays,
                    switchable: value["idSwitch"] == true,
                    started: None,
                });
            }
            "qdax.viewer.step" if value["done"] == true => {
                self.can_verify = false;
                let result = &value["result"];
                if result["ok"] != true {
                    return Ok(());
                }
                let device: AccountDevice =
                    serde_json::from_value(result["host"].clone()).map_err(|_| denied())?;
                let cred: AccountCredential =
                    serde_json::from_value(result["cred"].clone()).map_err(|_| denied())?;
                if device.nid != self.nid
                    || device.uuid.is_nil()
                    || self.expected.is_some_and(|id| id != device.uuid)
                    || cred.scope != CredentialScope::Desktop
                {
                    return Err(denied());
                }
                self.expected = Some(device.uuid);
                self.verified = Some((device.uuid, cred.persistent.then_some(cred)));
            }
            "session.begin" => {
                self.plan.as_mut().ok_or_else(denied)?.started = Some(Instant::now())
            }
            "session.end" => self.plan = None,
            _ => {}
        }
        Ok(())
    }
    pub fn remote(&self, member: &Owner) -> Option<Remote> {
        self.plan.as_ref()?.started?;
        let (host, trusted) = self.verified.clone()?;
        Some(Remote {
            member: member.clone(),
            host,
            nid: self.nid,
            trusted,
        })
    }
    pub fn abandon(&mut self) -> Option<Value> {
        self.plan.take().map(|p|json!({"session":p.id,"result":"failed","seconds":p.started.map_or(0,|s|s.elapsed().as_secs())}))
    }
}
#[test]
fn only_the_returned_session_can_start_use_a_relay_or_end() {
    let id = "s_AAAAAAAAAAAAAAAAAAAAAA";
    let nid = DeviceId::try_from(123456789).unwrap();
    let mut gate = Gate::new(&Identity {
        nid,
        secret: "synthetic".into(),
        expected: None,
        trusted: None,
    });
    assert!(gate.accepts("account.routes", &json!({"nid":nid})));
    assert!(!gate.accepts(
        "account.routes",
        &json!({"nid":nid,"tool":{"purpose":"files"}})
    ));
    assert!(!gate.accepts("account.routes", &json!({"nid":123456788})));
    let plan = json!({"mode":"code","session":id,"target":{"nid":nid,"name":"Peer","platform":"linux"},"routes":[]});
    assert!(gate.register("account.routes", &plan).is_ok());
    assert!(!gate.accepts("account.routes", &json!({"nid":nid})));
    assert!(!gate.accepts(
        "session.begin",
        &json!({"session":id,"role":"viewer","route":"lan"})
    ));
    assert!(gate.accepts(
        "qdax.viewer.start",
        &json!({"session":id,"nid":nid,"mode":"code"})
    ));
    assert!(!gate.accepts("relay.viewerTicket", &json!({"session":"other"})));
    assert!(!gate.accepts(
        "relay.exchange.start",
        &json!({"session":id,"uuid":Uuid::new_v4()})
    ));
    assert!(gate.accepts("session.end", &json!({"session":id})));
    let host = Uuid::new_v4();
    gate.expected = Some(host);
    gate.verified = Some((host, None));
    gate.plan.as_mut().unwrap().relays.push(host);
    let params = json!({"session":id,"uuid":host,"exchange":true});
    assert!(!gate.accepts("relay.nodes", &params));
    assert!(gate.register("session.begin", &json!({})).is_ok());
    assert!(!gate.accepts("relay.nodes", &params));
    gate.plan.as_mut().unwrap().switchable = true;
    assert!(gate.accepts("relay.nodes", &params));
    assert!(gate.accepts(
        "relay.switch",
        &json!({"session":id,"uuid":host,"node":"ra","exchange":true})
    ));
    assert!(!gate.accepts(
        "relay.switch",
        &json!({"session":"other","uuid":host,"node":"ra"})
    ));
    assert!(!gate.accepts(
        "relay.switch",
        &json!({"session":id,"uuid":Uuid::new_v4(),"node":"ra"})
    ));
    assert!(!gate.accepts(
        "relay.switch",
        &json!({"session":id,"uuid":host,"traffic":{},"node":"ra"})
    ));
    assert!(!gate.current(&json!({"endedSessions":[id]})));
    assert!(gate.abandon().is_some() && gate.abandon().is_none());
}
