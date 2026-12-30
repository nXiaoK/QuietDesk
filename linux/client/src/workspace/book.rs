//! The account helper owns revisions, persistence and conflict resolution.
//! Never carry a cached directory across logins, even on the same server.
use super::*;
use quietdesk_desktop_native::book::mutation;
use std::sync::mpsc::{Receiver, TryRecvError, channel};

#[derive(Default)]
pub(super) struct Book {
    owner: Option<(Owner, u64)>,
    view: Value,
    pending: Option<Receiver<Result<Value, String>>>,
    issue: Option<String>,
    sync: Option<Instant>,
    online: bool,
    create: Uuid,
}

fn cache(name: &str, account: &str) -> Option<Value> {
    let (server, user) = name
        .strip_prefix("directory-")?
        .strip_suffix(".json")?
        .split_once('-')?;
    if server.len() != 32
        || !server.bytes().all(|c| c.is_ascii_hexdigit())
        || user.parse::<Uuid>().is_err()
        || user != account
    {
        return None;
    }
    let path = crate::account::state_directory()
        .ok()?
        .join("kernel")
        .join(name);
    let meta = fs::symlink_metadata(&path).ok()?;
    if !meta.is_file() || meta.len() > 64 * 1024 * 1024 {
        return None;
    }
    serde_json::from_reader(fs::File::open(path).ok()?).ok()
}

impl Book {
    fn start(
        &mut self,
        context: &Context,
        op: &'static str,
        mut params: Value,
        en: bool,
    ) -> Result<(), Failure> {
        let (owner, epoch) = self.owner.as_ref().ok_or("stale")?;
        if context.owner.as_ref() != Some(owner) || self.pending.is_some() {
            return Err("stale".into());
        }
        let owner = owner.account.clone();
        let context = context.clone();
        params["epoch"] = json!(epoch);
        let (tx, rx) = channel();
        std::thread::Builder::new()
            .name("workspace-directory".into())
            .spawn(move || {
                let reply = context.request(op, params, en).and_then(|mut view| {
                    if let Some(name) = view["cacheFile"].as_str() {
                        let mut file = cache(name, &owner).ok_or_else(|| {
                            if en {
                                "Cannot read the private address book."
                            } else {
                                "无法读取当前账号的地址簿。"
                            }
                            .to_owned()
                        })?;
                        for field in ["cursor", "entries", "drafts"] {
                            view[field] = file[field].take();
                        }
                    }
                    if !view["token"].is_string() {
                        return Err(if en {
                            "Address book unavailable."
                        } else {
                            "地址簿不可用。"
                        }
                        .to_owned());
                    }
                    Ok(view)
                });
                let _ = tx.send(reply);
            })
            .map_err(|_| "failed")?;
        self.pending = Some(rx);
        Ok(())
    }
    fn reconcile(&mut self, scope: Option<(Owner, u64)>) {
        if self.owner != scope {
            *self = Self {
                owner: scope,
                create: Uuid::new_v4(),
                ..Self::default()
            }
        }
    }
    pub fn tick(&mut self, inv: &Inventory, en: bool) -> bool {
        self.reconcile(
            inv.context
                .owner
                .clone()
                .zip(inv.state["directoryEpoch"].as_u64()),
        );
        if self.owner.is_none() {
            return false;
        }
        let mut changed = false;
        if let Some(rx) = &self.pending {
            match rx.try_recv() {
                Ok(Ok(v)) => {
                    self.issue = v["issue"].as_str().filter(|s| !s.is_empty()).map(|s| {
                        if en && !s.is_ascii() {
                            "Address book sync is pending.".to_owned()
                        } else {
                            clean(&json!(s))
                        }
                    });
                    self.view = v;
                    if self.has_group(self.create) {
                        self.create = Uuid::new_v4();
                    }
                }
                Ok(Err(issue)) => self.issue = Some(issue),
                Err(TryRecvError::Empty) => return false,
                Err(TryRecvError::Disconnected) => {
                    self.issue = Some(
                        if en {
                            "Sync interrupted."
                        } else {
                            "地址簿同步中断。"
                        }
                        .into(),
                    )
                }
            }
            self.pending = None;
            changed = true;
        }
        let online = inv.state["server"]["reachable"] == true;
        if online && !self.online || self.sync.is_none_or(|t| online && Instant::now() >= t) {
            let _ = self.sync(&inv.context, online, en);
            changed = true;
        }
        self.online = online;
        changed
    }
    pub fn sync(&mut self, ctx: &Context, online: bool, en: bool) -> Result<(), Failure> {
        self.sync = Some(Instant::now() + Duration::from_secs(20));
        self.start(
            ctx,
            if online {
                "directory.book.sync"
            } else {
                "directory.book.read"
            },
            json!({}),
            en,
        )
    }
    fn has_group(&self, id: Uuid) -> bool {
        let key = format!("group:{id}");
        self.view["entries"][&key].is_object() || self.view["drafts"][&key].is_object()
    }
    pub fn value(&self, id: Uuid) -> &Value {
        let entry = &self.view["entries"][format!("personal:{id}")];
        if entry["deleted"] == true {
            &Value::Null
        } else {
            &entry["value"]
        }
    }
    fn groups(&self) -> Vec<rpc::OptionName> {
        self.view["entries"]
            .as_object()
            .into_iter()
            .flat_map(|v| v.values())
            .filter(|v| v["ref"]["kind"] == "group" && v["deleted"] != true)
            .filter_map(|v| {
                let id = v["ref"]["id"].as_str()?.parse::<Uuid>().ok()?;
                Some(rpc::OptionName {
                    id: id.to_string(),
                    name: clean(&v["value"]["name"]),
                })
            })
            .collect()
    }
    fn record(&self, id: Uuid, group: bool, title: &str) -> Option<rpc::BookRecord> {
        self.view["token"].as_str()?;
        let reference = format!("{}:{id}", if group { "group" } else { "personal" });
        let draft = &self.view["drafts"][&reference];
        let live = &self.view["entries"][&reference];
        let conflict = draft["conflict"].is_object();
        let base = if conflict { &draft["conflict"] } else { live };
        let version = base["version"].as_i64().unwrap_or_default();
        let value = if live["deleted"] == true {
            &Value::Null
        } else {
            &live["value"]
        };
        Some(rpc::BookRecord {
            key: format!("{id}:{version}:{}:{conflict}", draft.is_object()),
            title: title.into(),
            is_group: group,
            draft: draft.is_object(),
            conflict,
            exists: value.is_object(),
            busy: self.pending.is_some(),
            issue: self.issue.clone(),
            groups: if group { vec![] } else { self.groups() },
            value: rpc::BookValue {
                name: clean(&value[if group { "name" } else { "alias" }]),
                group: clean(&value["groupID"]),
                tags: value["tags"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(clean)
                    .collect(),
                pinned: value["pinned"] == true,
            },
        })
    }
    pub fn card(&self, id: Uuid, en: bool) -> Option<rpc::BookRecord> {
        self.record(
            id,
            false,
            if en {
                "Address book"
            } else {
                "个人设备资料"
            },
        )
    }
    pub fn profile(&self, en: bool) -> Option<rpc::AccountBook> {
        self.view["token"].as_str()?;
        let mut names = std::collections::BTreeMap::new();
        for item in self.groups() {
            names.insert(item.id, item.name);
        }
        for key in self.view["drafts"]
            .as_object()
            .into_iter()
            .flat_map(|v| v.keys())
        {
            if let Some(id) = key.strip_prefix("group:") {
                names
                    .entry(id.into())
                    .or_insert_with(|| if en { "Group draft" } else { "分组草稿" }.into());
            }
        }
        let mut entries = vec![];
        for (id, title) in names.into_iter().chain(std::iter::once((
            self.create.to_string(),
            if en { "New group" } else { "新建分组" }.into(),
        ))) {
            let Some(entry) = id
                .parse::<Uuid>()
                .ok()
                .and_then(|uuid| self.record(uuid, true, &title))
            else {
                continue;
            };
            entries.push(rpc::AccountGroup { id, entry });
        }
        Some(rpc::AccountBook {
            entries,
            busy: self.pending.is_some(),
            issue: self.issue.clone(),
        })
    }
    fn params(
        &self,
        id: Uuid,
        group: bool,
        input: rpc::BookChange,
        en: bool,
    ) -> Result<Value, Failure> {
        let live = self.record(id, group, "").ok_or("stale")?;
        let (value, resolve) = mutation(&live, input, en)?;
        let kind = if group { "group" } else { "personal" };
        let key = format!("{kind}:{id}");
        let base = if live.conflict {
            &self.view["drafts"][&key]["conflict"]
        } else {
            &self.view["entries"][&key]
        };
        Ok(
            json!({"token":self.view["token"],"ref":{"kind":kind,"id":id},"baseVersion":base["version"].as_i64().unwrap_or_default(),"base":base["value"],"value":value,"resolve":resolve}),
        )
    }
    pub fn edit(
        &mut self,
        context: &Context,
        device: Option<Uuid>,
        input: rpc::BookChange,
        en: bool,
    ) -> Result<(), Failure> {
        let group = device.is_none();
        let id = if let Some(id) = device {
            id
        } else {
            self.profile(en)
                .ok_or("stale")?
                .entries
                .iter()
                .find(|g| g.entry.key == input.key)
                .and_then(|g| g.id.parse().ok())
                .ok_or("stale")?
        };
        let params = self.params(id, group, input, en)?;
        self.start(context, "directory.book.edit", params, en)?;
        self.sync = Some(Instant::now());
        Ok(())
    }
}

#[test]
fn group_edits_and_conflict_actions_are_owned_by_the_current_directory_epoch() {
    let id = Uuid::new_v4();
    let group = Uuid::new_v4();
    let mut book = Book::default();
    let member = Owner {
        server: "https://server.example".into(),
        account: token(),
        device: Uuid::new_v4(),
    };
    book.reconcile(Some((member.clone(), 1)));
    book.view = json!({"token":"sample","entries":{
        format!("personal:{id}"):{"version":5,"value":{"alias":"Laptop","pinned":true}},
        format!("group:{group}"):{"ref":{"kind":"group","id":group},"version":1,"value":{"name":"Home"}}
    }});
    let card = book.card(id, true).unwrap();
    assert_eq!(card.value.name, "Laptop");
    assert_eq!(card.groups.len(), 1);
    let edit = |key: &str, group: String| rpc::BookChange {
        key: key.into(),
        edit: rpc::BookEdit::Save,
        value: Some(rpc::BookValue {
            name: "Desk".into(),
            pinned: false,
            tags: vec!["Work".into()],
            group,
        }),
    };
    assert!(
        book.params(id, false, edit(&card.key, token()), true)
            .is_err()
    );
    let update = book
        .params(id, false, edit(&card.key, group.to_string()), true)
        .ok()
        .unwrap();
    assert_eq!(update["baseVersion"], 5);
    assert_eq!(update["value"]["alias"], "Desk");
    book.view["drafts"] =
        json!({format!("personal:{id}"):{"conflict":{"version":6,"value":{"alias":"Remote"}}}});
    assert!(
        book.params(id, false, edit(&card.key, group.to_string()), true)
            .is_err()
    );
    let pending = book.card(id, true).unwrap();
    let merge = rpc::BookChange {
        edit: rpc::BookEdit::Merge,
        key: pending.key,
        value: None,
    };
    assert_eq!(
        book.params(id, false, merge, true).ok().unwrap()["baseVersion"],
        6
    );
    book.reconcile(Some((member, 2)));
    assert!(book.profile(true).is_none() && book.card(id, true).is_none());
}
