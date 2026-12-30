//! Route-scoped decisions shared by Windows, Android and Linux. Never derive
//! authorization from a node name, reconnect cache or persisted plan.
use crate::account::AccountRelayRoute;
use crate::error::{DeskError, Result};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use uuid::Uuid;

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Tool {
    Files,
    Port,
}

impl Tool {
    pub fn request(self) -> Value {
        json!({"purpose": self, "estimate": if self==Tool::Port {"-1"} else {"0"}})
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrafficGrant {
    pub purpose: Tool,
    pub estimate: String,
    pub target: Uuid,
    pub node: String,
    pub platform: bool,
    pub revision: u64,
    confirmed: bool,
    large_confirmed: bool,
}

#[derive(Clone, Debug, Eq, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TrafficQuote {
    pub grant: TrafficGrant,
    pub available: String,
    pub platform_remaining: String,
    pub platform_daily: String,
    pub threshold: String,
    pub second: bool,
}

impl TrafficQuote {
    pub fn validate(&self, route: &AccountRelayRoute, tool: Tool) -> Result<()> {
        let threshold = self.threshold.parse::<u64>().ok().filter(|n| *n > 0);
        if self.grant.purpose != tool
            || self.grant.estimate != if tool == Tool::Port { "-1" } else { "0" }
            || self.grant.node != route.node
            || self.grant.target != route.device_id
            || self.grant.platform != route.exchange.as_ref().is_none_or(|h| h.platform)
            || self.second != (tool == Tool::Port)
            || self.grant.confirmed
            || self.grant.large_confirmed
            || route.owned.is_some()
            || threshold.is_none()
            || [&self.available, &self.platform_remaining, &self.platform_daily].iter().any(|v| v.parse::<u64>().is_err())
        {
            return Err(DeskError::invalid("流量报价与当前线路不匹配"));
        }
        Ok(())
    }

    pub fn accept(&mut self, confirmed: bool, second: bool) -> Result<()> {
        if !confirmed || (self.second && !second) {
            return Err(DeskError::invalid("已取消使用中继流量"));
        }
        self.grant.confirmed = true;
        self.grant.large_confirmed = second;
        Ok(())
    }

    pub fn approved(&self) -> bool {
        self.grant.confirmed && (!self.second || self.grant.large_confirmed)
    }
    pub fn exceeds(&self, bytes: u64) -> bool {
        self.threshold.parse::<u64>().map_or(true, |n| bytes > n)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn unbounded_mapping_requires_binding_and_both_confirmations() {
        let id = Uuid::new_v4();
        let route: AccountRelayRoute = serde_json::from_value(json!({
         "deviceID":id,"node":"ruser","endpoint":"tls://relay.example:4310",
         "traffic":{"grant":{"purpose":"port","estimate":"-1","node":"ruser","target":id,"revision":8,"platform":true,"confirmed":false,"largeConfirmed":false},
         "available":"8000000","platformRemaining":"0","platformDaily":"0","threshold":"524288000","second":true}
        }))
        .unwrap();
        let mut q = *route.traffic.clone().unwrap();
        assert!(q.validate(&route, Tool::Port).is_ok());
        assert!(q.validate(&route, Tool::Files).is_err());
        assert!(!q.exceeds(500 << 20) && q.exceeds((500 << 20) + 1));
        assert!(q.accept(false, true).is_err() && q.accept(true, false).is_err());
        assert!(!q.approved());
        q.accept(true, true).unwrap();
        assert!(q.approved());
        assert!(serde_json::to_value(&route).unwrap().get("traffic").is_none());
    }
}
