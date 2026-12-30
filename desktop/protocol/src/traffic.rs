//! Desktop view of the signed hub. Windows and Linux own the transport,
//! credentials and clipboard. Only a redacted command enters the feed.
use crate::rpc::*;
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::mpsc::{Receiver, TryRecvError, channel};
use std::time::{Duration, Instant};

pub trait Request: FnOnce(&'static str, Value) -> Result<Value, String> + Send + 'static {}
impl<T> Request for T where T: FnOnce(&'static str, Value) -> Result<Value, String> + Send + 'static {}

#[derive(Clone, Debug, Deserialize)]
pub struct PlatformRoute {
    pub id: String,
    pub name: String,
    pub region: Option<String>,
    pub state: String,
    pub enabled: bool,
    pub registered: Option<bool>,
}

impl PlatformRoute {
    pub fn local(&self, peers: Vec<String>) -> AvailableRelay {
        AvailableRelay {
            id: self.id.clone(),
            name: self.name.clone(),
            catalog: RelayCatalog::Platform,
            platform: true,
            enabled: self.enabled,
            region: self.region.clone(),
            state: Some(self.state.clone()),
            registered: self.registered,
            peers,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Commands {
    node: String,
    command: String,
    docker: String,
    systemd: String,
    expires_at: i64,
}

impl Commands {
    fn preview(&self) -> Option<Deployment> {
        fn mask(line: &str) -> Option<String> {
            let (_, content) = line.split_once(" | ")?;
            if line.len() > 4096 || line.contains(['\r', '\n']) {
                return None;
            }
            Some(format!("printf '%s\\n' '••••••' | {content}"))
        }
        Some(Deployment {
            id: self.node.clone(),
            expires: self.expires_at,
            docker: mask(&self.docker)?,
            systemd: mask(&self.systemd)?,
            binary: mask(&self.command)?,
        })
    }
}

pub enum Effect {
    Updated,
    Web(WebTarget),
    Local(LocalRelayChange),
    Copy(String),
}

type Response = Result<Value, String>;

#[derive(Default)]
pub struct Traffic {
    inventory: Option<Option<i64>>,
    pending: Option<Receiver<Response>>,
    deploying: bool,
    issuing: bool,
    commands: Option<(Commands, Instant)>,
    hub: Option<RelayHub>,
    error: Option<String>,
}

impl Traffic {
    pub fn blur(&mut self) {
        if self.issuing {
            self.pending = None;
            self.issuing = false
        }
        self.commands = None;
    }

    fn begin(
        &mut self,
        method: &'static str,
        params: Value,
        request: impl Request,
    ) -> Result<Effect, Failure> {
        let (tx, rx) = channel();
        std::thread::Builder::new()
            .name("quietdesk-nodes".into())
            .spawn(move || {
                let _ = tx.send(request(method, params));
            })
            .map_err(|_| Failure::from("failed"))?;
        self.error = None;
        self.pending = Some(rx);
        self.issuing = method == "account.enrollRelay";
        Ok(Effect::Updated)
    }

    fn poll(&mut self, now: i64, failure: &str) {
        if self
            .commands
            .as_ref()
            .is_some_and(|(v, at)| v.expires_at <= now || at.elapsed() >= Duration::from_secs(900))
        {
            self.commands = None
        }
        let Some(rx) = &self.pending else { return };
        let reply = match rx.try_recv() {
            Err(TryRecvError::Empty) => return,
            Err(TryRecvError::Disconnected) => Err(failure.to_owned()),
            Ok(result) => result,
        };
        self.pending = None;
        let issuing = std::mem::take(&mut self.issuing);
        self.error = reply
            .and_then(|value| {
                if issuing {
                    let commands = serde_json::from_value::<Commands>(value)
                        .map_err(|_| failure.to_owned())?;
                    if commands.expires_at <= now || commands.preview().is_none() {
                        return Err(failure.to_owned());
                    }
                    self.commands = Some((commands, Instant::now()));
                } else {
                    let hub = serde_json::from_value::<RelayHub>(value)
                        .map_err(|_| failure.to_owned())?;
                    if self
                        .commands
                        .as_ref()
                        .is_some_and(|(v, _)| hub.mine.iter().any(|n| n.id == v.node))
                    {
                        self.commands = None;
                        self.deploying = false;
                    }
                    self.hub = Some(hub);
                }
                Ok(())
            })
            .err();
    }

    pub fn view(
        &mut self,
        inventory: Option<i64>,
        now: i64,
        failure: &str,
        request: impl Request,
    ) -> TrafficState {
        self.poll(now, failure);
        if self.pending.is_none() && self.inventory != Some(inventory) {
            self.inventory = Some(inventory);
            if self
                .begin("account.relayHub", json!({"action":"read"}), request)
                .is_err()
            {
                self.error = Some(failure.into())
            }
        }
        TrafficState {
            connected: true,
            loading: self.pending.is_some(),
            proxy: false,
            group: None,
            cached: None,
            hub: self.hub.clone(),
            options: vec![],
            deploying: self.deploying,
            deployment: self
                .commands
                .as_ref()
                .and_then(|(commands, _)| commands.preview()),
            caution: self.error.clone(),
        }
    }

    pub fn disconnected() -> TrafficState {
        TrafficState {
            connected: false,
            loading: false,
            proxy: false,
            group: None,
            cached: None,
            hub: None,
            options: vec![],
            deploying: false,
            deployment: None,
            caution: None,
        }
    }

    pub fn apply(
        &mut self,
        action: Operation,
        options: &[AvailableRelay],
        now: i64,
        english: bool,
        request: impl Request,
    ) -> Result<Effect, Failure> {
        if matches!(action, Operation::HideDeployment) && self.deploying {
            self.blur();
            self.deploying = false;
            self.error = None;
            return Ok(Effect::Updated);
        }
        if self.pending.is_some() {
            return Err("busy".into());
        }
        let params = match action {
            Operation::ReadHub => json!({"action":"read"}),
            Operation::CheckIn if !self.deploying => {
                let offer = self
                    .hub
                    .as_ref()
                    .and_then(|hub| hub.check_in.as_ref())
                    .ok_or("stale")?;
                if !offer.enabled || offer.signed || !offer.reason_code.is_empty() {
                    return Err("stale".into());
                }
                return self.begin("account.checkIn", json!({}), request);
            }
            Operation::WebTarget(value) => return Ok(Effect::Web(value)),
            Operation::LocalRelay(value)
                if options.iter().any(|n| {
                    n.id == value.id && n.catalog == value.catalog && n.enabled != value.enabled
                }) =>
            {
                return Ok(Effect::Local(value));
            }
            Operation::StartDeployment
                if !self.deploying && self.hub.as_ref().is_some_and(|h| h.can_register) =>
            {
                self.deploying = true;
                return Ok(Effect::Updated);
            }
            Operation::DeployRelay(input)
                if self.deploying
                    && self.commands.is_none()
                    && self.hub.as_ref().is_some_and(|h| h.can_register) =>
            {
                validate_install(&input, english)?;
                return self.begin("account.enrollRelay", json!(input), request);
            }
            Operation::CopyDeployment(value) if self.deploying => {
                let (commands, at) = self.commands.as_ref().ok_or("stale")?;
                if value.id != commands.node
                    || commands.expires_at <= now
                    || at.elapsed() >= Duration::from_secs(900)
                {
                    return Err("stale".into());
                }
                return Ok(Effect::Copy(
                    match value.method {
                        InstallMethod::Binary => &commands.command,
                        InstallMethod::Docker => &commands.docker,
                        InstallMethod::Systemd => &commands.systemd,
                    }
                    .clone(),
                ));
            }
            value if !self.deploying => change(self.hub.as_ref().ok_or("stale")?, value, english)?,
            _ => return Err("stale".into()),
        };
        self.begin("account.relayHub", params, request)
    }
}

fn validate_install(input: &RelayInstall, english: bool) -> Result<(), Failure> {
    if input.name.trim().is_empty()
        || input.name.chars().count() > 40
        || input.name.contains(char::is_control)
    {
        return Err(Failure::field(
            "name",
            if english {
                "Enter a name of 1–40 characters"
            } else {
                "请输入 1 至 40 字的名称"
            },
        ));
    }
    let address = input
        .address
        .strip_prefix("tls://")
        .unwrap_or(&input.address);
    if address.is_empty()
        || address.len() > 272
        || address.contains(['/', '?', '#', '@', '%', '\\'])
        || address.contains(char::is_whitespace)
        || address.contains(char::is_control)
    {
        return Err(Failure::field(
            "address",
            if english {
                "Enter a public host and port"
            } else {
                "请填写公网地址和端口"
            },
        ));
    }
    for (key, text) in [("region", &input.region), ("carrier", &input.carrier)] {
        if text.chars().count() > 32
            || !text
                .chars()
                .all(|c| c.is_alphanumeric() || "-_ ·".contains(c))
        {
            return Err(Failure::field(
                key,
                if english {
                    "Use letters, numbers, spaces or - _ ·"
                } else {
                    "仅使用文字、数字、空格或 - _ ·"
                },
            ));
        }
    }
    Ok(())
}

fn change(hub: &RelayHub, operation: Operation, english: bool) -> Result<Value, Failure> {
    let p = &hub.preferences;
    Ok(match operation {
        Operation::ChangePriority(v)
            if hub.priority_revision == Some(v.revision)
                && v.revision >= 0
                && hub.quality_first == Some(!v.enabled) =>
        {
            json!({"action":"priority","revision":v.revision,"enabled":v.enabled})
        }
        Operation::ChangeConsume(v)
            if v.revision == hub.consumption_revision
                && v.enabled != hub.consume
                && (!v.enabled || hub.can_consume && v.consent) =>
        {
            json!({"action":"consume","revision":v.revision,"enabled":v.enabled,"consent":v.consent})
        }
        Operation::ChangeGuard(v) if v.revision == p.revision => {
            let threshold = v
                .threshold
                .parse::<u64>()
                .ok()
                .filter(|n| (1..=1 << 40).contains(n))
                .ok_or_else(|| {
                    Failure::field(
                        "threshold",
                        if english {
                            "Enter a positive size up to 1024 GB"
                        } else {
                            "请设置不超过 1024 GB 的正数"
                        },
                    )
                })?;
            json!({"action":"guard","revision":v.revision,"enabled":v.own_only,"threshold":threshold.to_string()})
        }
        Operation::PreferRegion(v)
            if v.revision == p.revision
                && (v.region.is_empty() || hub.plaza.iter().any(|n| n.region == v.region)) =>
        {
            json!({"action":"region","revision":v.revision,"region":v.region})
        }
        Operation::FavoriteRelay(v)
            if v.revision == p.revision
                && hub
                    .plaza
                    .iter()
                    .any(|n| n.id == v.id && n.favorite != v.enabled) =>
        {
            json!({"action":"favorite","revision":v.revision,"node":v.id,"enabled":v.enabled})
        }
        Operation::PublishRelay(v)
            if v.enabled == v.consent
                && hub.mine.iter().any(|n| {
                    n.id == v.id
                        && n.revision == v.revision
                        && n.registered
                        && n.shared != v.enabled
                        && (!v.enabled || hub.can_share && n.state != RelayMode::Blocked)
                }) =>
        {
            json!({"action":"share","revision":v.revision,"node":v.id,"enabled":v.enabled,"consent":v.consent})
        }
        Operation::ProbeRelay(v)
            if hub
                .mine
                .iter()
                .any(|n| n.id == v.id && n.revision == v.revision && n.can_probe) =>
        {
            json!({"action":"check","revision":v.revision,"node":v.id})
        }
        _ => return Err("stale".into()),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deployment_credentials_never_enter_the_feed() {
        let command = "printf '%s\\n' 'example-secret' | quietdesk-relay enroll --token-stdin";
        let (tx, rx) = channel();
        let mut page = Traffic {
            pending: Some(rx),
            issuing: true,
            deploying: true,
            ..Traffic::default()
        };
        tx.send(Ok(json!({"node":"r1","expiresAt":901,"command":command,"docker":command,"systemd":command}))).unwrap();
        page.poll(1, "failed");
        let Some((deployment, _)) = page.commands.as_ref() else {
            panic!("valid commands discarded")
        };
        let data = serde_json::to_string(&deployment.preview().unwrap()).unwrap();
        assert!(!data.contains("example-secret"));
        let copy = || {
            Operation::CopyDeployment(CopyInstall {
                id: "r1".into(),
                method: InstallMethod::Docker,
            })
        };
        assert!(
            matches!(page.apply(copy(),&[],2,true,|_,_|unreachable!()),Ok(Effect::Copy(value)) if value==command)
        );
        assert!(
            page.apply(copy(), &[], 901, true, |_, _| unreachable!())
                .is_err()
        );
        page.blur();
        assert!(
            page.apply(copy(), &[], 2, true, |_, _| unreachable!())
                .is_err()
        );
    }

    #[test]
    fn check_in_requires_an_offer_and_accepts_the_signed_hub() {
        let base = json!({"updated":1798545600,"available":"0","held":"0","earned":"0","spent":"0",
            "platformDaily":"100","platformRemaining":"100","platformReported":false,"enabled":false,
            "consume":false,"canConsume":false,"canShare":false,"canRegister":false,"consumptionRevision":0,
            "preferences":{"revision":0,"region":"","ownOnly":false,"threshold":"524288000"},"mine":[],"plaza":[],"leaders":[]});
        let mut page = Traffic {
            hub: Some(serde_json::from_value(base.clone()).unwrap()),
            ..Default::default()
        };
        let rejected = |page: &mut Traffic| {
            page.apply(Operation::CheckIn, &[], 1, false, |_, _| unreachable!())
                .is_err()
        };
        assert!(rejected(&mut page));
        let mut offered = base;
        offered["checkIn"] = json!({"enabled":true,"date":"2026-12-29","timezoneOffsetMinutes":480,"nextAt":1798560000,
            "signed":false,"reasonCode":"frozen","streak":0,"longestStreak":0,"totalDays":0,"monthCount":0,"cycleDay":1,"cycleLength":7,
            "milestones":null,"minBytes":"0","maxBytes":"0","platformBytes":"25","platformUnlimited":false,
            "group":"lv0","groupBps":1000,"webPOWBits":0});
        page.hub = Some(serde_json::from_value(offered.clone()).unwrap());
        assert!(rejected(&mut page));
        offered["checkIn"]["reasonCode"] = json!("");
        page.hub = Some(serde_json::from_value(offered.clone()).unwrap());
        let mut settled = offered;
        settled["platformDaily"] = json!("125");
        settled["platformRemaining"] = json!("125");
        for field in ["streak", "longestStreak", "totalDays", "monthCount"] {
            settled["checkIn"][field] = json!(1);
        }
        settled["checkIn"]["signed"] = json!(true);
        settled["checkIn"]["receipt"] = json!({"date":"2026-12-29","at":1798545600,"timezoneOffsetMinutes":480,"version":1,
            "source":"device","streak":1,"cycleDay":1,"monthCount":1,"group":"lv0","groupBps":1000,"linearBps":0,
            "drawBytes":"0","baseExchange":"0","basePlatform":"25","exchangeBytes":"0","platformBytes":"25",
            "platformUnlimited":false,"boostGroup":"","boostUntil":0,"boostOutcome":"","transferID":""});
        let (sent, done) = channel();
        assert!(
            page.apply(Operation::CheckIn, &[], 1, false, move |method, params| {
                sent.send((method, params)).unwrap();
                Ok(settled)
            })
            .is_ok()
        );
        assert!(rejected(&mut page));
        let (method, params) = done.recv_timeout(Duration::from_secs(3)).unwrap();
        assert_eq!(method, "account.checkIn");
        assert_eq!(params, json!({}));
        let deadline = Instant::now() + Duration::from_secs(3);
        while page.pending.is_some() && Instant::now() < deadline {
            page.poll(2, "bad receipt");
            std::thread::yield_now();
        }
        assert!(page.error.is_none() && page.pending.is_none());
        let hub = page.hub.as_ref().unwrap();
        assert!(hub.check_in.as_ref().unwrap().signed);
        assert_eq!(hub.platform_remaining, "125");
        assert!(rejected(&mut page));
    }

    #[test]
    fn changes_require_live_revision_and_consent() {
        let hub:RelayHub=serde_json::from_value(json!({"updated":1,"available":"9007199254740993","held":"0","earned":"0","spent":"0","platformDaily":"0","platformRemaining":"0","platformReported":false,"enabled":true,"consume":false,"canConsume":true,"canShare":true,"canRegister":true,"consumptionRevision":4,
          "preferences":{"revision":2,"region":"","ownOnly":false,"threshold":"524288000"},"mine":[],"plaza":[],"leaders":[]})).unwrap();
        let priority = |revision| {
            Operation::ChangePriority(PriorityChange {
                enabled: true,
                revision,
            })
        };
        assert!(change(&hub, priority(0), true).is_err());
        let mut upgraded = hub.clone();
        upgraded.quality_first = Some(false);
        upgraded.priority_revision = Some(8);
        assert!(change(&upgraded, priority(7), true).is_err());
        assert_eq!(
            change(&upgraded, priority(8), true).ok(),
            Some(json!({"action":"priority","revision":8,"enabled":true}))
        );
        let enable = |revision, consent| {
            Operation::ChangeConsume(ConsumeChange {
                enabled: true,
                revision,
                consent,
            })
        };
        assert!(change(&hub, enable(3, true), true).is_err());
        assert!(change(&hub, enable(4, false), true).is_err());
        assert!(change(&hub, enable(4, true), true).is_ok());
        let edit = |threshold: &str| {
            Operation::ChangeGuard(GuardChange {
                own_only: true,
                revision: 2,
                threshold: threshold.into(),
            })
        };
        assert!(change(&hub, edit("0"), true).is_err());
        assert!(change(&hub, edit("1099511627777"), true).is_err());
        let Ok(data) = change(&hub, edit("524288000"), true) else {
            panic!("valid guard rejected")
        };
        assert_eq!(data["threshold"], "524288000");
        assert!(
            change(
                &hub,
                Operation::ProbeRelay(ProbeNode {
                    id: "r1".into(),
                    revision: 1
                }),
                true
            )
            .is_err()
        );
    }
}
