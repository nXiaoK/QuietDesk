use super::account::{Account, Membership};
use quietdesk_core::account::{AccountBridge, AccountBridgeError};
use serde_json::{Value, json};
use std::sync::mpsc;
use std::time::{Duration, Instant};
use uuid::Uuid;

type Reply = Result<Value, AccountBridgeError>;

#[derive(Default)]
pub(super) struct Directory {
    owner: Option<(Membership, u64)>,
    pub view: Value,
    pub issue: String,
    scheduled: Option<Instant>,
    receiver: Option<mpsc::Receiver<Reply>>,
    online: bool,
}

impl Directory {
    pub fn reconcile(&mut self, account: &Account, owner: Option<(Membership, u64)>, online: bool) {
        if self.owner != owner {
            *self = Self { owner, ..Default::default() };
        }
        if self.owner.is_none() {
            return;
        }
        let reconnected = online && !self.online;
        self.online = online;
        if let Some(receiver) = &self.receiver {
            match receiver.try_recv() {
                Ok(result) => {
                    self.receiver = None;
                    match result {
                        Ok(view) => {
                            self.issue = view["issue"].as_str().unwrap_or_default().to_owned();
                            self.view = view;
                        }
                        Err(error) => {
                            self.issue = error.message;
                        }
                    }
                }
                Err(mpsc::TryRecvError::Disconnected) => self.receiver = None,
                Err(mpsc::TryRecvError::Empty) => return,
            }
        }
        if reconnected || self.scheduled.is_none_or(|time| online && time <= Instant::now()) {
            self.scheduled = Some(Instant::now() + Duration::from_secs(15));
            self.begin(account, if online { "directory.book.sync" } else { "directory.book.read" }, json!({}));
        }
    }

    fn begin(&mut self, account: &Account, op: &'static str, mut params: Value) {
        let (sender, receiver) = mpsc::channel();
        let owner = self.owner.clone();
        let Some((_, epoch)) = owner.as_ref() else { return };
        params["epoch"] = json!(epoch);
        let account = account.clone();
        self.receiver = Some(receiver);
        if std::thread::Builder::new()
            .name("quietdesk-device-directory".into())
            .spawn(move || {
                if account.snapshot().and_then(|state| state.membership().map(|member| (member, state.directory_epoch))) == owner {
                    let reply = account.request(op, params).and_then(|mut view| {
                        if let Some(file) = view["cacheFile"].as_str() {
                            let mut cache = account.read_directory_cache(file)?;
                            for key in ["cursor", "entries", "drafts"] {
                                view[key] = cache[key].take();
                            }
                        }
                        Ok(view)
                    });
                    let _ = sender.send(reply);
                }
                account.wake();
            })
            .is_err()
        {
            self.issue = "无法启动地址簿请求".into();
            self.receiver = None;
        }
    }

    pub fn entry(&self, kind: &str, id: Uuid) -> &Value {
        &self.view["entries"][format!("{kind}:{id}")]
    }

    pub fn value(&self, kind: &str, id: Uuid) -> &Value {
        let entry = self.entry(kind, id);
        if entry["deleted"] == true { &Value::Null } else { &entry["value"] }
    }

    pub(super) fn draft(&self, kind: &str, id: Uuid) -> &Value {
        &self.view["drafts"][format!("{kind}:{id}")]
    }

    pub(super) fn sync_from_workspace(&mut self, account: &Account) -> Result<(), &'static str> {
        if self.busy() || !self.available() || self.owner.is_none() {
            return Err("stale");
        }
        self.begin(account, "directory.book.sync", json!({}));
        Ok(())
    }

    pub fn available(&self) -> bool {
        self.view["token"].is_string()
    }

    pub fn busy(&self) -> bool {
        self.receiver.is_some()
    }

    pub(super) fn group_choices(&self) -> Vec<(String, String)> {
        self.view["entries"]
            .as_object()
            .into_iter()
            .flat_map(|entries| entries.values())
            .filter(|entry| entry["ref"]["kind"] == "group" && entry["deleted"] != true)
            .filter_map(|entry| Some((entry["ref"]["id"].as_str()?.to_owned(), entry["value"]["name"].as_str()?.to_owned())))
            .collect()
    }

    pub(super) fn edit_from_workspace(&mut self, account: &Account, kind: &str, id: Uuid, value: Value, resolve: &str) -> Result<(), &'static str> {
        let token = self.view["token"].as_str().ok_or("stale")?;
        if self.busy() {
            return Err("busy");
        }
        let draft = self.draft(kind, id);
        let base = if draft["conflict"].is_object() { &draft["conflict"] } else { self.entry(kind, id) };
        let params = json!({
            "token":token, "ref":{"kind":kind,"id":id}, "baseVersion":base["version"].as_i64().unwrap_or_default(),
            "base":base["value"], "value":value, "resolve":resolve,
        });
        self.begin(account, "directory.book.edit", params);
        self.scheduled = Some(Instant::now());
        Ok(())
    }
}
