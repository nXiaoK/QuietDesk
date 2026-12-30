//! The initial snapshot and explicit resynchronization establish a revision.
//! Native changes and RPC results advance the *same* sequence so the webview
//! can recover from a late or lost event without reissuing a mutation.
use super::*;
use std::collections::{HashMap, HashSet};

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(
    rename_all = "camelCase",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub enum Change {
    Devices {
        upsert: Vec<Device>,
        remove: Vec<String>,
        order: Option<Vec<String>>,
    },
    Sessions {
        value: Vec<Session>,
    },
    Sharing {
        value: Sharing,
    },
    Preferences {
        value: Vec<Setting>,
    },
    Shortcuts {
        value: Option<Shortcuts>,
    },
    Notice {
        value: Option<Notice>,
    },
    Context {
        account: Option<String>,
        signed_in: bool,
        pages: Vec<Page>,
        busy: bool,
    },
    WallTiles {
        scope: String,
        upsert: Vec<rpc::WallTile>,
    },
    FileQueue {
        scope: String,
        value: rpc::FileQueue,
    },
    Document {
        value: Option<rpc::Document>,
    },
}

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Update {
    pub revision: u64,
    pub changes: Vec<Change>,
}

fn partial_document(old: &Option<rpc::Document>, new: &Option<rpc::Document>) -> Option<Change> {
    let (before, after) = (old.as_ref()?, new.as_ref()?);
    if before.scope != after.scope
        || before.message != after.message
        || before.warning != after.warning
        || before.spending != after.spending
    {
        return None;
    }
    if let (rpc::Content::Wall(a), rpc::Content::Wall(b)) = (&before.content, &after.content)
        && a.limit == b.limit
        && a.edge == b.edge
        && a.fps == b.fps
        && a.focused == b.focused
        && a.devices == b.devices
        && a.error == b.error
        && a.tiles
            .iter()
            .map(|t| &t.id)
            .eq(b.tiles.iter().map(|t| &t.id))
    {
        let upsert: Vec<_> = b
            .tiles
            .iter()
            .zip(&a.tiles)
            .filter_map(|(new, old)| (new != old).then_some(new))
            .cloned()
            .collect();
        return (!upsert.is_empty()).then(|| Change::WallTiles {
            scope: after.scope.clone(),
            upsert,
        });
    }
    if let (rpc::Content::Files(a), rpc::Content::Files(b)) = (&before.content, &after.content)
        && a.queue != b.queue
    {
        let mut previous = a.clone();
        previous.queue = b.queue.clone();
        if previous == *b {
            return Some(Change::FileQueue {
                scope: after.scope.clone(),
                value: b.queue.clone(),
            });
        }
    }
    None
}

#[derive(Default)]
pub struct Feed {
    last: Option<Snapshot>,
}

impl Feed {
    pub fn baseline(&mut self, mut state: Snapshot) -> Snapshot {
        state.revision = self.last.as_ref().map_or(1, |last| last.revision + 1);
        self.last = Some(state.clone());
        state
    }

    pub fn advance(&mut self, mut state: Snapshot) -> Option<Update> {
        let last = self.last.as_ref()?;
        let mut changes = Vec::new();
        if state.devices != last.devices {
            let before: HashMap<_, _> = last
                .devices
                .iter()
                .map(|device| (&device.id, device))
                .collect();
            let after: HashSet<_> = state.devices.iter().map(|device| &device.id).collect();
            let order = (!last
                .devices
                .iter()
                .map(|d| &d.id)
                .eq(state.devices.iter().map(|d| &d.id)))
            .then(|| state.devices.iter().map(|d| d.id.clone()).collect());
            changes.push(Change::Devices {
                upsert: state
                    .devices
                    .iter()
                    .filter(|d| before.get(&d.id) != Some(d))
                    .cloned()
                    .collect(),
                remove: last
                    .devices
                    .iter()
                    .filter(|d| !after.contains(&d.id))
                    .map(|d| d.id.clone())
                    .collect(),
                order,
            });
        }
        if state.signed_in != last.signed_in
            || state.account != last.account
            || state.pages != last.pages
            || state.busy != last.busy
        {
            changes.push(Change::Context {
                account: state.account.clone(),
                signed_in: state.signed_in,
                pages: state.pages.clone(),
                busy: state.busy,
            });
        }
        macro_rules! changed {
            ($field:ident, $variant:ident) => {
                if state.$field != last.$field {
                    changes.push(Change::$variant {
                        value: state.$field.clone(),
                    });
                }
            };
        }
        changed!(sessions, Sessions);
        changed!(sharing, Sharing);
        changed!(preferences, Preferences);
        changed!(shortcuts, Shortcuts);
        changed!(notice, Notice);
        if let Some(change) = partial_document(&last.document, &state.document) {
            changes.push(change);
        } else {
            changed!(document, Document);
        }
        if changes.is_empty() {
            return None;
        }
        let revision = last.revision + 1;
        state.revision = revision;
        self.last = Some(state);
        Some(Update { revision, changes })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn changing_a_single_preview_does_not_resend_any_other_device() {
        let mut document: rpc::Document = serde_json::from_value(serde_json::json!({
            "scope":"a", "content":{"kind":"wall","data":{
                "limit":16,"edge":480,"fps":2,"focused":true,"devices":[],
                "tiles":[{"id":"a","name":"A","status":"live","retry":false,"control":true,"active":true,"image":"unchanged"},
                         {"id":"b","name":"B","status":"live","retry":false,"control":true,"active":true,"image":"old"}]
            }}
        })).unwrap();
        let old = Some(document.clone());
        assert!(partial_document(&old, &old).is_none());
        let rpc::Content::Wall(wall) = &mut document.content else {
            unreachable!()
        };
        wall.tiles[1].image = None;
        let changed = partial_document(&old, &Some(document.clone()));
        assert!(
            matches!(changed, Some(Change::WallTiles{scope,upsert}) if scope == "a" && upsert.len()==1 && upsert[0].id=="b" && upsert[0].image.is_none())
        );
        document.scope = "b".into();
        assert!(partial_document(&old, &Some(document)).is_none());
    }

    #[test]
    fn only_changed_rows_cross_the_pipe_and_order_is_explicit() {
        let mut state: Snapshot = serde_json::from_str(
            r#"{
            "revision":0,"platform":"windows","version":"test","language":"en","build":1,
            "computer":"fixture","signedIn":false,"devices":[],"sessions":[],"busy":false,
            "sharing":{"active":false,"working":false,"addresses":[]},"preferences":[],"pages":[]
        }"#,
        )
        .unwrap();
        for id in ["a", "b"] {
            state.devices.push(Device {
                id: id.into(),
                name: id.into(),
                endpoint: "".into(),
                platform: None,
                source: Source::Account,
                online: Some(false),
                favorite: false,
                connectable: false,
                files: false,
                keywords: vec![],
            });
        }
        let mut feed = Feed::default();
        assert_eq!(feed.baseline(state.clone()).revision, 1);
        assert!(feed.advance(state.clone()).is_none());
        state.devices[1].online = Some(true);
        let change = feed.advance(state.clone()).unwrap();
        assert_eq!(change.revision, 2);
        assert!(
            matches!(&change.changes[..], [Change::Devices{upsert,remove,order:None}] if upsert.len()==1 && upsert[0].id=="b" && remove.is_empty())
        );
        state.devices.remove(0);
        let change = feed.advance(state.clone()).unwrap();
        assert!(
            matches!(&change.changes[..], [Change::Devices{upsert,remove,order:Some(order)}] if upsert.is_empty() && remove==&["a"] && order==&["b"])
        );
        assert_eq!(feed.baseline(state.clone()).revision, 4);
        assert!(feed.advance(state).is_none());
        let swift = br#"{"revision":5,"changes":[{"notice":{}},{"sharing":{"value":{"active":true,"working":false,"addresses":[]}}}]}"#;
        let update = serde_json::from_slice::<Update>(swift).unwrap();
        assert!(
            matches!(&update.changes[..], [Change::Notice {value:None}, Change::Sharing {value}] if value.active)
        );
    }
}
