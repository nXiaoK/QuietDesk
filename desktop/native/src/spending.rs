//! One live confirmation per document. Only the native route owns the
//! amount, threshold and resource being authorized. Closing or losing the
//! page expires both the current request and any pending second step.
use quietdesk_core::account::AccountRoute;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::traffic::{Tool, TrafficQuote};
use quietdesk_workspace_protocol::rpc::{Failure, SpendingChoice, SpendingPrompt, TransferPrice};
use serde_json::Value;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::oneshot;
use uuid::Uuid;

const EXPIRY: Duration = Duration::from_secs(90);

struct Pending {
    prompt: SpendingPrompt,
    sent: Instant,
    answer: oneshot::Sender<bool>,
}

#[derive(Default)]
struct State {
    closed: bool,
    request: Option<Pending>,
}

#[derive(Clone, Default)]
pub struct Approval(Arc<Mutex<State>>);

struct Guard<'a>(&'a Approval, String);
impl Drop for Guard<'_> {
    fn drop(&mut self) {
        if let Ok(mut state) = self.0.0.lock()
            && state
                .request
                .as_ref()
                .is_some_and(|r| r.prompt.id == self.1)
        {
            state.request = None;
        }
    }
}

fn declined() -> DeskError {
    DeskError::invalid("Relay spending cancelled or expired")
}

/// Project only the selected route's quote for display. Never retain a grant
/// in workspace state. Desktop sessions may have no file quote until transfer.
pub fn transfer_price(route: &AccountRoute) -> Option<TransferPrice> {
    let AccountRoute::Relay(relay) = route else {
        return None;
    };
    if relay.owned.is_some() {
        return None;
    }
    let platform = relay.exchange.as_ref().is_none_or(|hint| hint.platform);
    // The original quote remains in the plan. Authorization consumes a copy.
    let quote = relay
        .traffic
        .as_deref()
        .filter(|q| q.validate(relay, Tool::Files).is_ok());
    Some(TransferPrice {
        platform,
        available: quote.map(|q| q.available.clone()),
        remaining: quote
            .filter(|q| q.platform_daily != "0")
            .map(|q| q.platform_remaining.clone()),
        threshold: quote.map(|q| q.threshold.clone()),
    })
}

pub fn initial(quote: &TrafficQuote, estimate: Option<u64>) -> SpendingPrompt {
    SpendingPrompt {
        id: String::new(),
        platform: quote.grant.platform,
        available: quote.available.clone(),
        daily: quote.platform_daily.clone(),
        remaining: quote.platform_remaining.clone(),
        threshold: quote.threshold.clone(),
        estimate: estimate.map(|v| v.to_string()),
        second: false,
    }
}

pub fn refresh(hub: &Value, platform: bool, estimate: Option<u64>) -> Result<SpendingPrompt> {
    if hub["preferences"]["ownOnly"] != false
        || (!platform && (hub["canConsume"] != true || hub["consume"] != true))
    {
        return Err(declined());
    }
    let field = |v: &Value| {
        v.as_str()
            .and_then(|x| x.parse::<u64>().ok())
            .map(|v| v.to_string())
            .ok_or_else(declined)
    };
    Ok(SpendingPrompt {
        id: String::new(),
        platform,
        available: field(&hub["available"])?,
        daily: field(&hub["platformDaily"])?,
        remaining: field(&hub["platformRemaining"])?,
        threshold: field(&hub["preferences"]["threshold"])?,
        estimate: estimate.map(|v| v.to_string()),
        second: false,
    })
}

impl Approval {
    pub fn close(&self) {
        if let Ok(mut s) = self.0.lock() {
            s.closed = true;
            s.request = None;
        }
    }
    pub fn prompt(&self) -> Option<SpendingPrompt> {
        let s = self.0.lock().ok()?;
        s.request
            .as_ref()
            .filter(|p| p.sent.elapsed() < EXPIRY)
            .map(|p| p.prompt.clone())
    }
    pub fn answer(&self, input: SpendingChoice) -> std::result::Result<(), Failure> {
        let mut s = self.0.lock().map_err(|_| "stale")?;
        if s.closed || s.request.as_ref().is_none_or(|p| p.prompt.id != input.id) {
            return Err("stale".into());
        }
        let p = s.request.take().ok_or("stale")?;
        if p.sent.elapsed() >= EXPIRY {
            return Err("stale".into());
        }
        p.answer.send(input.accept).map_err(|_| "stale".into())
    }
    async fn ask(&self, mut prompt: SpendingPrompt) -> Result<()> {
        let (tx, rx) = oneshot::channel();
        prompt.id = Uuid::new_v4().to_string();
        let _guard = Guard(self, prompt.id.clone());
        {
            let mut s = self.0.lock().map_err(|_| declined())?;
            if s.closed || s.request.is_some() {
                return Err(declined());
            }
            s.request = Some(Pending {
                prompt,
                sent: Instant::now(),
                answer: tx,
            });
        }
        match tokio::time::timeout(EXPIRY, rx).await {
            Ok(Ok(true)) if self.0.lock().is_ok_and(|s| !s.closed) => Ok(()),
            _ => Err(declined()),
        }
    }
    pub async fn confirm(&self, mut prompt: SpendingPrompt) -> Result<()> {
        let threshold = prompt
            .threshold
            .parse::<u64>()
            .ok()
            .filter(|v| *v > 0)
            .ok_or_else(declined)?;
        let estimate = prompt
            .estimate
            .as_deref()
            .map(str::parse::<u64>)
            .transpose()
            .map_err(|_| declined())?;
        let second = estimate.is_none_or(|v| v > threshold);
        prompt.second = false;
        self.ask(prompt.clone()).await?;
        if second {
            prompt.second = true;
            self.ask(prompt).await?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn file_price_uses_only_the_selected_quote_and_distinguishes_unlimited_from_empty() {
        let target = Uuid::new_v4();
        let mut relay: quietdesk_core::account::AccountRelayRoute = serde_json::from_value(json!({
            "node": "rtest", "deviceID": target, "endpoint":"tls://example.test:443",
            "traffic": {
                "grant": {"purpose":"files","target":target,"node":"rtest","platform":true,"estimate":"0","revision":1,"confirmed":false,"largeConfirmed":false},
                "available":"9007199254740993", "platformDaily":"1048576", "platformRemaining":"0",
                "threshold":"4096", "second":false
            }
        })).unwrap();
        let price = |r: &quietdesk_core::account::AccountRelayRoute| {
            transfer_price(&AccountRoute::Relay(r.clone()))
        };
        let fields = serde_json::to_value(price(&relay).unwrap()).unwrap();
        assert_eq!(
            fields,
            json!({"platform":true,"available":"9007199254740993","remaining":"0","threshold":"4096"})
        );
        relay.traffic.as_mut().unwrap().platform_remaining = "1024".into();
        assert_eq!(price(&relay).unwrap().remaining.as_deref(), Some("1024"));
        relay.traffic.as_mut().unwrap().platform_daily = "0".into();
        assert!(price(&relay).unwrap().remaining.is_none());
        relay.traffic.as_mut().unwrap().threshold = "invalid".into();
        assert!(price(&relay).unwrap().threshold.is_none());
        relay.traffic.as_mut().unwrap().threshold = "4096".into();
        relay.device_id = Uuid::new_v4();
        assert!(price(&relay).unwrap().threshold.is_none());
        relay.owned = Some(quietdesk_core::account::OwnedRelay {
            generation: 1,
            boot: "fixture".into(),
        });
        assert!(price(&relay).is_none());
    }

    fn hub() -> Value {
        json!({"preferences":{"threshold":"524288000","ownOnly":false},"canConsume":true,"consume":true,"available":"9007199254740993","platformDaily":"0","platformRemaining":"0"})
    }
    #[tokio::test]
    async fn exact_threshold_and_large_or_unknown_need_distinct_answers() {
        for amount in [Some(0), Some(524288000), Some(524288001), None] {
            let approval = Approval::default();
            let mut decision =
                std::pin::pin!(approval.confirm(refresh(&hub(), false, amount).unwrap()));
            let mut old_id = String::new();
            let larger = amount.is_none_or(|v| v > 524288000);
            for second in [false, true] {
                if second && !larger {
                    break;
                }
                tokio::select! {biased; _=&mut decision=>panic!(),_=tokio::task::yield_now()=>{}}
                let current = approval.prompt().unwrap();
                assert_eq!(current.available, "9007199254740993");
                assert_eq!(current.second, second);
                assert_ne!(current.id, old_id);
                assert!(
                    approval
                        .answer(SpendingChoice {
                            id: old_id,
                            accept: true
                        })
                        .is_err()
                );
                old_id = current.id;
                assert!(
                    approval
                        .answer(SpendingChoice {
                            id: old_id.clone(),
                            accept: true
                        })
                        .is_ok()
                );
            }
            assert!(decision.await.is_ok());
            assert!(approval.prompt().is_none());
        }
    }
    #[tokio::test]
    async fn revocation_or_expiry_does_not_authorize_a_later_action() {
        for expired in [false, true] {
            let approval = Approval::default();
            let mut check = std::pin::pin!(approval.confirm(refresh(&hub(), true, None).unwrap()));
            tokio::select! {biased; _=&mut check=>panic!(),_=tokio::task::yield_now()=>{}}
            let id = approval.prompt().unwrap().id;
            if expired {
                approval.0.lock().unwrap().request.as_mut().unwrap().sent -= EXPIRY;
            } else {
                approval.close();
            }
            assert!(
                approval
                    .answer(SpendingChoice { id, accept: true })
                    .is_err()
            );
            assert!(check.await.is_err());
        }
    }
    #[test]
    fn disable_or_private_only_cancels_a_previously_quoted_transfer() {
        let mut current = hub();
        current["consume"] = json!(false);
        assert!(refresh(&current, false, Some(1)).is_err());
        assert!(refresh(&current, true, Some(1)).is_ok());
        current["preferences"]["ownOnly"] = json!(true);
        assert!(refresh(&current, true, Some(1)).is_err());
    }
}
