use super::*;
use quietdesk_core::account::AccountBridgeError;
use serde_json::{Value, json};
use std::{
    sync::atomic::{AtomicBool, AtomicUsize, Ordering},
    thread,
};

const CODE: &str = "ABCD2345EFGH6789";
const INVITE: &str = "s_012345678901234567890A";
struct Kernel {
    owner: Uuid,
    device: Uuid,
    session: Uuid,
    active: AtomicBool,
    slow_claim: AtomicBool,
    calls: AtomicUsize,
    closes: AtomicUsize,
}
impl Kernel {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            owner: Uuid::new_v4(),
            device: Uuid::new_v4(),
            session: Uuid::new_v4(),
            active: AtomicBool::new(true),
            slow_claim: AtomicBool::new(false),
            calls: AtomicUsize::new(0),
            closes: AtomicUsize::new(0),
        })
    }
    fn account(self: &Arc<Self>) -> Account {
        Account {
            bridge: self.clone(),
            server: "https://test.invalid".into(),
            account: self.owner,
            device: self.device,
            generation: 1,
        }
    }
}
impl AccountBridge for Kernel {
    fn request(&self, op: &str, params: Value) -> Result<Value, AccountBridgeError> {
        if op == "account.state" {
            return Ok(
                json!({"phase":"loggedIn","account":{"id":self.owner},"device":{"uuid":self.device},
                "server":{"url":"https://test.invalid","features":{"temporaryAssist":true}},"directoryEpoch":if self.active.load(Ordering::Acquire){1}else{2}}),
            );
        }
        if op == "assist.invitation.new" {
            return Ok(json!({"action":"create","code":CODE,"invite":INVITE}));
        }
        assert_eq!(op, "assist.device.request");
        self.calls.fetch_add(1, Ordering::AcqRel);
        let status = match params["action"].as_str().unwrap() {
            "create" => json!({"state":"waiting","invite":INVITE}),
            "claim" => {
                if self.slow_claim.load(Ordering::Acquire) {
                    thread::sleep(Duration::from_millis(150))
                }
                json!({"state":"approved","invite":INVITE,"lease":1})
            }
            "handoff" => json!({"state":"approved","invite":INVITE,"permission":"view","lease":1,
                "consumption":{"session":self.session,"name":"Relay TEST","usage":{"used":"40","remaining":"60","reserved":"30","platform":false,"lastBudget":true}},
                "handoff":{"session":self.session,"localPort":5005,"password":"A".repeat(43),
                    "relay":{"endpoint":"tls://fixture.invalid:443","deviceID":self.session}}}),
            "status" => {
                return Err(AccountBridgeError {
                    code: "network".into(),
                    message: "Offline".into(),
                });
            }
            "close" => {
                self.closes.fetch_add(1, Ordering::AcqRel);
                json!({})
            }
            _ => panic!("unexpected operation"),
        };
        Ok(status)
    }
}
fn until(mut ready: impl FnMut() -> bool) {
    let limit = Instant::now() + Duration::from_secs(4);
    while !ready() {
        assert!(Instant::now() < limit);
        thread::sleep(Duration::from_millis(10));
    }
}
fn input(step: AssistStep, current: Option<String>) -> AssistRequest {
    AssistRequest {
        step,
        current,
        code: (step == AssistStep::Claim).then(|| CODE.into()),
    }
}

#[test]
fn strict_alphabet_and_invitation_prefix() {
    for code in [
        CODE,
        "ABCD-2345 efgh6789",
        "quietdesk-assist:ABCD2345EFGH6789",
    ] {
        assert_eq!(normalize(code).as_deref(), Some(CODE));
    }
    for code in [
        "ABCD2345EFGH6780",
        "i23456789abcdefg",
        "quietdesk-assist:ABCD2345EFGH6789?",
        "other:ABCD2345EFGH6789",
        "ABCD2345EFGH678😀",
    ] {
        assert!(normalize(code).is_none());
    }
}
#[test]
fn native_only_invite_expires_on_blur_and_rejects_retired_buttons() {
    let kernel = Kernel::new();
    let mut c = Controller::default();
    assert!(
        c.action(
            input(AssistStep::Create, None),
            Some(kernel.account()),
            true,
            true
        )
        .is_ok()
    );
    until(|| {
        c.update(true, None);
        c.view(true, true, true).invitation
    });
    let state = c.view(true, true, true);
    assert!(state.qr.is_none() && state.current.is_some());
    let body = serde_json::to_string(&state).unwrap();
    assert!(!body.contains(CODE) && !body.contains(INVITE));
    let reveal = || input(AssistStep::Reveal, state.current.clone());
    assert!(
        c.action(reveal(), Some(kernel.account()), false, true)
            .is_err()
    );
    assert!(
        c.action(reveal(), Some(kernel.account()), true, true)
            .is_ok()
    );
    assert!(c.view(true, true, true).qr.is_some());
    c.blur();
    assert!(c.view(true, true, true).qr.is_none());
    c.stop();
    assert!(
        c.action(reveal(), Some(kernel.account()), true, true)
            .is_err()
    );
    until(|| kernel.closes.load(Ordering::Acquire) == 1);
}
#[test]
fn a_cancelled_claim_closes_the_server_invite_when_it_arrives() {
    let kernel = Kernel::new();
    kernel.slow_claim.store(true, Ordering::Release);
    let mut c = Controller::default();
    assert!(
        c.action(
            input(AssistStep::Claim, None),
            Some(kernel.account()),
            true,
            true
        )
        .is_ok()
    );
    until(|| kernel.calls.load(Ordering::Acquire) == 1);
    c.stop();
    until(|| kernel.closes.load(Ordering::Acquire) == 1);
    assert!(!c.active());
}
#[test]
fn stale_account_does_not_issue_the_claim() {
    let kernel = Kernel::new();
    kernel.active.store(false, Ordering::Release);
    let mut c = Controller::default();
    assert!(
        c.action(
            input(AssistStep::Claim, None),
            Some(kernel.account()),
            true,
            true
        )
        .is_ok()
    );
    until(|| matches!(c.update(true, None), Update::Stop));
    assert_eq!(kernel.calls.load(Ordering::Acquire), 0);
}
#[test]
fn loss_of_server_contact_closes_a_live_view_on_the_last_approved_deadline() {
    let kernel = Kernel::new();
    let mut c = Controller::default();
    assert!(
        c.action(
            input(AssistStep::Claim, None),
            Some(kernel.account()),
            true,
            true
        )
        .is_ok()
    );
    until(|| match c.update(true, None) {
        Update::Open(endpoint) => {
            assert_eq!(endpoint.session, kernel.session);
            assert!(!endpoint.allow_control && endpoint.exchange && !endpoint.owned);
            assert_eq!(endpoint.receipt.as_ref().unwrap().usage.used, 40);
            assert_eq!(endpoint.receipt, c.receipt());
            true
        }
        Update::Stop => panic!("missing handoff"),
        _ => false,
    });
    let start = Instant::now();
    until(|| {
        matches!(
            c.update(
                true,
                Some(Media {
                    viewing: true,
                    ..Default::default()
                })
            ),
            Update::Stop
        )
    });
    assert!(c.receipt().is_none());
    assert!(!c.active() && start.elapsed() < Duration::from_secs(2));
    assert!(!c.view(true, true, true).viewing);
    until(|| kernel.closes.load(Ordering::Acquire) == 1);
}
