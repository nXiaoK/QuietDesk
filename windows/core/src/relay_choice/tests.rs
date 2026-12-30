use super::*;
use crate::{
    account::AccountBridgeError,
    error::DeskError,
    messages::StreamSettings,
    reliability::{RetryStatus, run_switchable},
    viewer::{ViewerCommand, ViewerEnd},
};
use std::{
    sync::atomic::{AtomicBool, Ordering},
    time::{Duration, Instant},
};
use tokio::sync::mpsc;

const QUALITY: StreamSettings = StreamSettings::new(1920, 30, 8);
fn nid() -> DeviceId {
    DeviceId::parse("123456789").unwrap()
}

fn plan(uuid: Uuid) -> Value {
    json!({"mode":"account","target":{"uuid":uuid,"nid":123456789,"name":"Test","platform":"macos"},
    "routes":[{"kind":"relay","node":"ra","selectedNode":"ra","deviceID":uuid,"endpoint":"tls://relay.invalid:7443","udp":true}]})
}
fn current(uuid: Uuid) -> AccountRelayRoute {
    let mut r = plan(uuid)["routes"][0].clone();
    r["node"] = json!("rb");
    serde_json::from_value(r).unwrap()
}
struct Helper(Uuid);
impl AccountBridge for Helper {
    fn request(&self, op: &str, args: Value) -> Result<Value, AccountBridgeError> {
        assert_eq!(args["uuid"], self.0.to_string());
        Ok(match op {
            "relay.nodes" => json!({"nodes":[{"id":"rb","name":"primary"},{"id":"ra","name":"alternate"}]}),
            "relay.switch" => {
                assert_eq!(args["node"], "ra");
                assert_eq!(args["exchange"], false);
                plan(self.0)
            }
            _ => panic!("unexpected operation"),
        })
    }
}
async fn open(attempt: &Attempt, active: Arc<AtomicBool>) -> Picker {
    let id = Uuid::new_v4();
    let picker = attempt.relay_picker(Arc::new(Helper(id)), nid(), &current(id), false, move || active.load(Ordering::SeqCst)).unwrap();
    assert!(!picker.refresh());
    attempt.progress.hello.set(Instant::now()).unwrap();
    assert!(picker.refresh());
    tokio::time::timeout(Duration::from_secs(3), async {
        while picker.menu().unwrap().phase != Phase::Ready {
            tokio::task::yield_now().await
        }
    })
    .await
    .unwrap();
    assert!(!picker.select("rb") && !picker.select("exchange/ra") && !picker.select("unknown"));
    assert!(picker.select("ra"));
    picker
}

#[test]
fn choices_guard_costs_eligibility_and_presentation() {
    let rows = json!({"nodes":[{"id":"r1","name":"saved","favorite":true,"exchange":true,"billing":"mutual","available":"9007199254740993"},{"id":"rb","name":"owned","billing":"owned","exchange":true}]});
    assert!(choices(rows.clone(), "rb", false).is_none());
    let list = choices(rows, "exchange/rb", true).unwrap();
    assert!(list[0].favorite && !list[0].current && list[1].current);
    assert_eq!(list[0].charge, Charge::Mutual(9007199254740993));
    for bad in [
        json!([{"id":"r1","name":"duplicate"},{"id":"r1","name":"wrong"}]),
        json!([{"id":"r2","name":"\u{202e}wrong"}]),
        json!([{"id":"r3","name":"cost","billing":"owned"}]),
        json!([{"id":"r3","name":"cost","billing":"mutual","exchange":true,"available":"-1"}]),
        json!([{"id":"https://relay.invalid","name":"endpoint"}]),
    ] {
        assert!(choices(json!({"nodes":bad}), "rb", true).is_none())
    }
}

#[test]
fn an_offer_must_match_the_account_target_node_and_billing_class() {
    let id = Uuid::new_v4();
    let mut c = choices(json!({"nodes":[{"id":"ra","name":"alternate"}]}), "rb", true).unwrap().pop().unwrap();
    let valid = |p: Value, c: &Choice| Selection::parse(p, id, nid(), c, None).is_some();
    assert!(valid(plan(id), &c));
    assert!(!valid(plan(Uuid::new_v4()), &c));
    for (path, value) in [
        ("/target/nid", json!(223456789)),
        ("/routes/0/node", json!("rb")),
        ("/routes/0/selectedNode", json!("rb")),
        ("/routes/0/deviceID", json!(Uuid::new_v4())),
        ("/routes/0/endpoint", json!("http://bad/")),
    ] {
        let mut p = plan(id);
        *p.pointer_mut(path).unwrap() = value;
        assert!(!valid(p, &c));
    }
    let mut p = plan(id);
    p["routes"][0]["owned"] = json!({"boot":"ready","generation":1});
    assert!(!valid(p.clone(), &c));
    c.key = "exchange/ra".into();
    c.charge = Charge::Owned;
    assert!(valid(p, &c));
    let mut p = plan(id);
    p["routes"][0]["exchange"] = json!({"name":"Test","manual":true,"platform":false,"available":"45000","qualityFirst":false,"viewerRTT":4000,"hostRTT":9000});
    p["routes"][0]["relayAttempt"] = json!("synthetic-handle-0001");
    assert!(!valid(p.clone(), &c));
    c.charge = Charge::Mutual(45000);
    assert!(valid(p.clone(), &c));
    p["routes"][0]["exchange"]["platform"] = json!(true);
    assert!(!valid(p, &c));
}

#[tokio::test]
async fn stale_selection_cannot_close_the_live_connection_after_cancel_blur_or_signout() {
    for cause in 0..3 {
        let (_, queue) = mpsc::unbounded_channel();
        let mut a = Attempt::new(QUALITY, queue);
        Arc::get_mut(&mut a.progress).unwrap().switchable = true;
        let active = Arc::new(AtomicBool::new(true));
        let picker = open(&a, active.clone()).await;
        tokio::time::timeout(Duration::from_secs(3), a.progress.chosen.notified()).await.unwrap();
        let selection = a.progress.next.lock().unwrap().take().unwrap();
        if cause == 0 {
            assert!(picker.cancel())
        }
        if cause == 1 {
            active.store(false, Ordering::SeqCst)
        }
        assert!(selection.claim(cause == 2).is_none());
        drop(a);
        assert!(picker.menu().is_none() && !picker.refresh());
    }
}

#[tokio::test]
async fn switches_only_once_and_automatically_falls_back_only_for_transient_dial_failures() {
    for failure in 0..3 {
        let (_keep, queue) = mpsc::unbounded_channel();
        let mut dials = vec![];
        let mut switches = vec![];
        let end = tokio::time::timeout(
            Duration::from_secs(5),
            run_switchable(
                QUALITY,
                false,
                queue,
                |s| if let RetryStatus::Switching { fallback } = s { switches.push(fallback) } else { panic!("unexpected retry") },
                |plan| {
                    dials.push(plan.is_some());
                    let n = dials.len();
                    async move {
                        if let Some(plan) = plan {
                            assert!(matches!(plan.into_plan(),RoutePlan::Account{routes,..} if routes.len()==1));
                            if failure == 1 {
                                return Err(DeskError::Network("offline".into()));
                            }
                            if failure == 2 {
                                return Err(DeskError::Pairing("refused".into()));
                            }
                        }
                        Ok(n)
                    }
                },
                |n, mut attempt| async move {
                    assert_eq!(attempt.quality, QUALITY);
                    if n == 1 {
                        let picker = open(&attempt, Arc::new(AtomicBool::new(true))).await;
                        assert!(matches!(attempt.commands.recv().await, Some(ViewerCommand::Disconnect)));
                        assert_eq!(picker.menu().unwrap().phase, Phase::Switching);
                    }
                    ViewerEnd::stopped("done")
                },
            ),
        )
        .await
        .unwrap();
        if failure == 1 {
            assert_eq!(dials, [false, true, false]);
            assert_eq!(switches, [false, true])
        } else {
            assert_eq!(dials, [false, true]);
            assert_eq!(switches, [false])
        }
        assert_eq!(end.local_stop, failure != 2);
    }
}

fn id_plan(uuid: Uuid, session: &SessionId) -> Value {
    let mut reply = plan(uuid);
    reply["mode"] = json!("code");
    reply["idSwitch"] = json!(true);
    reply["session"] = json!(session);
    reply["routes"][0]["exchange"] =
        json!({"name":"Relay RA","manual":true,"platform":true,"available":"0","qualityFirst":false,"viewerRTT":4000,"hostRTT":9000,"session":session});
    reply["routes"][0]["relayAttempt"] = json!("synthetic-handle-0001");
    reply
}

#[test]
fn id_selection_is_bound_to_the_active_session_target_and_charge() {
    let id = Uuid::new_v4();
    let session = SessionId::try_from("s_AAAAAAAAAAAAAAAAAAAAAA".to_owned()).unwrap();
    let other = SessionId::try_from("s_BAAAAAAAAAAAAAAAAAAAAA".to_owned()).unwrap();
    let choice = choices(json!({"nodes":[{"id":"ra","name":"A","exchange":true,"billing":"platform"}]}), "rb", true).unwrap().pop().unwrap();
    let parse = |p: Value| Selection::parse(p, id, nid(), &choice, Some(&session));
    let reply = id_plan(id, &session);
    assert!(matches!(parse(reply.clone()).unwrap().into_plan(), RoutePlan::Code{ session: s, routes, .. } if s == session && routes.len() == 1));
    assert!(Selection::parse(reply.clone(), id, nid(), &choice, None).is_none());
    assert!(parse(id_plan(id, &other)).is_none());
    assert!(parse(plan(id)).is_none());
    for (path, value) in [
        ("/target/uuid", json!(Uuid::new_v4())),
        ("/idSwitch", json!(false)),
        ("/target/nid", json!(223456789)),
        ("/routes/0/deviceID", json!(Uuid::new_v4())),
        ("/routes/0/exchange/platform", json!(false)),
        ("/routes/0/exchange/session", json!(other)),
    ] {
        let mut changed = reply.clone();
        *changed.pointer_mut(path).unwrap() = value;
        assert!(parse(changed).is_none());
    }
}

struct SessionBridge(Uuid, SessionId);
impl AccountBridge for SessionBridge {
    fn request(&self, op: &str, args: Value) -> Result<Value, AccountBridgeError> {
        assert_eq!(args["uuid"], json!(self.0));
        assert_eq!(args["session"], json!(self.1));
        assert_eq!(args["exchange"], true);
        Ok(match op {
            "relay.nodes" => json!({"nodes":[{"id":"ra","name":"A","exchange":true,"billing":"platform"}]}),
            "relay.switch" if args["node"] == "ra" => id_plan(self.0, &self.1),
            _ => panic!("unexpected operation"),
        })
    }
}

async fn open_id(a: &Attempt, valid: Arc<AtomicBool>) -> Picker {
    let id = Uuid::new_v4();
    let session = SessionId::try_from("s_AAAAAAAAAAAAAAAAAAAAAA".to_owned()).unwrap();
    let picker = a
        .relay_picker_for_session(Arc::new(SessionBridge(id, session.clone())), nid(), &current(id), true, move || valid.load(Ordering::SeqCst), Some(session))
        .unwrap();
    a.progress.hello.set(Instant::now()).unwrap();
    assert!(picker.refresh());
    while picker.menu().unwrap().phase != Phase::Ready {
        tokio::task::yield_now().await
    }
    assert!(picker.select("exchange/ra"));
    picker
}

#[tokio::test]
async fn id_picker_scopes_list_and_switch_and_rechecks_revocation() {
    for revoked in [true, false] {
        let (_, queue) = mpsc::unbounded_channel();
        let mut a = Attempt::new(QUALITY, queue);
        Arc::get_mut(&mut a.progress).unwrap().switchable = true;
        let live = Arc::new(AtomicBool::new(true));
        let picker = tokio::time::timeout(Duration::from_secs(3), open_id(&a, live.clone())).await.unwrap();
        tokio::time::timeout(Duration::from_secs(3), a.progress.chosen.notified()).await.unwrap();
        live.store(!revoked, Ordering::SeqCst);
        let selection = a.progress.next.lock().unwrap().take().unwrap().claim(false);
        assert_eq!(picker.switching(), !revoked);
        assert_eq!(selection.is_some(), !revoked);
    }
}

#[tokio::test]
async fn failed_id_handoff_never_requests_another_session() {
    let (_keep, queue) = mpsc::unbounded_channel();
    let mut dials = Vec::new();
    let end = tokio::time::timeout(
        Duration::from_secs(5),
        run_switchable(
            QUALITY,
            true,
            queue,
            |status| assert!(matches!(status, RetryStatus::Switching { fallback: false })),
            |plan| {
                dials.push(plan.is_some());
                async move {
                    if let Some(plan) = plan {
                        assert!(matches!(plan.into_plan(), RoutePlan::Code { .. }));
                        return Err(DeskError::Network("offline".into()));
                    }
                    Ok(())
                }
            },
            |(), mut attempt| async move {
                let picker = open_id(&attempt, Arc::new(AtomicBool::new(true))).await;
                assert!(matches!(attempt.commands.recv().await, Some(ViewerCommand::Disconnect)));
                assert!(picker.switching());
                ViewerEnd::stopped("switch")
            },
        ),
    )
    .await
    .unwrap();
    assert!(end.retryable);
    assert_eq!(dials, [false, true]);
}
