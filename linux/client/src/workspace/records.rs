use super::*;
use quietdesk_core::account::{AccountCredential, DeviceId};
use quietdesk_core::{PairingKey, invitation::ConnectionInvitation};
use serde::{Deserialize, Serialize};
const FILE: &str = "local-devices.qdv";

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Remote {
    pub member: Owner,
    pub nid: DeviceId,
    pub host: Uuid,
    pub trusted: Option<AccountCredential>,
}
#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Saved {
    #[serde(default)]
    pub remote: Option<Remote>,
    pub id: String,
    pub name: String,
    pub favorite: bool,
    invitation: String,
}
impl Saved {
    pub fn target(&self, secret: &str, en: bool) -> Result<ConnectionInvitation, Failure> {
        if self.remote.is_some() {
            return Err("stale".into());
        }
        let mut link = ConnectionInvitation::parse(&self.invitation).ok_or("stale")?;
        if !secret.trim().is_empty() {
            link.code = PairingKey::parse(secret)
                .map_err(|_| {
                    Failure::field(
                        "secret",
                        if en {
                            "Enter a valid pairing code."
                        } else {
                            "请输入有效配对码。"
                        },
                    )
                })?
                .code();
        }
        Ok(link)
    }
    fn endpoint(&self) -> Option<String> {
        if let Some(id) = &self.remote {
            return Some(format!("ID {}", id.nid.grouped()));
        }
        let link = ConnectionInvitation::parse(&self.invitation)?;
        Some(if link.address.contains(':') {
            format!("[{}]:{}", link.address, link.port)
        } else {
            format!("{}:{}", link.address, link.port)
        })
    }
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
pub(super) enum Device {
    Local(String),
    Member(Owner, Uuid),
}
pub(super) enum Remember {
    Existing(Device),
    New(ConnectionInvitation),
    Cross(Option<String>, Option<Remote>),
}
#[derive(Clone, Serialize, Deserialize)]
struct Visit {
    device: Device,
    time: i64,
    route: String,
}
#[derive(Clone, Serialize, Deserialize, Default)]
#[serde(default)]
struct Data {
    saved: Vec<Saved>,
    visits: Vec<Visit>,
    wake: Vec<(Device, rpc::WakeData)>,
}

pub(super) struct Records {
    member: Option<Owner>,
    content: Data,
    dir: PathBuf,
    revision: String,
    pub blocked: bool,
}
impl Records {
    pub fn load(dir: PathBuf) -> Self {
        let content = private::load::<Data>(&dir, FILE);
        let blocked = content.is_err();
        Self {
            dir,
            member: None,
            blocked,
            revision: token(),
            content: content.unwrap_or_default(),
        }
    }
    fn update<T>(
        &mut self,
        work: impl FnOnce(&mut Data) -> Result<T, Failure>,
    ) -> Result<T, Failure> {
        if self.blocked {
            return Err("failed".into());
        }
        let mut next = self.content.clone();
        let result = work(&mut next)?;
        private::save(&self.dir, FILE, &next).map_err(|_| "failed")?;
        self.content = next;
        self.revision = token();
        Ok(result)
    }
    pub fn bind(&mut self, member: Option<Owner>) {
        if self.member != member {
            self.member = member;
            self.revision = token();
        }
    }
    pub fn get(&self, id: &str) -> Option<&Saved> {
        self.items().find(|s| s.id == id)
    }
    pub fn items(&self) -> impl Iterator<Item = &Saved> {
        self.content.saved.iter().filter(|r| {
            r.remote
                .as_ref()
                .is_none_or(|v| Some(&v.member) == self.member.as_ref())
        })
    }
    pub fn devices(&self) -> impl Iterator<Item = wire::Device> + '_ {
        self.items().filter_map(|record| {
            Some(wire::Device {
                id: record.id.clone(),
                name: record.name.clone(),
                endpoint: record.endpoint()?,
                platform: None,
                source: wire::Source::Saved,
                online: None,
                favorite: record.favorite,
                connectable: true,
                files: record.remote.is_none(),
                keywords: vec![],
            })
        })
    }
    pub fn order(&self, id: &str) -> Option<rpc::OrderState> {
        Some(rpc::OrderState {
            version: self.revision.clone(),
            index: self.items().position(|r| r.id == id)?,
            count: self.items().count(),
        })
    }
    pub fn wake(&self, key: &Device) -> Option<rpc::WakeData> {
        self.content
            .wake
            .iter()
            .find(|(device, _)| device == key)
            .map(|(_, wake)| wake.clone())
    }
    pub fn set_wake(&mut self, key: Device, wake: Option<rpc::WakeData>) -> Result<(), Failure> {
        self.update(|data| {
            data.wake.retain(|(device, _)| *device != key);
            if let Some(value) = wake {
                data.wake.push((key, value))
            }
            Ok(())
        })
    }
    pub fn recent(&self, key: &Device) -> Vec<rpc::RecentConnection> {
        self.content
            .visits
            .iter()
            .rev()
            .filter(|v| &v.device == key)
            .take(12)
            .map(|v| rpc::RecentConnection {
                time: v.time,
                detail: v.route.clone(),
            })
            .collect()
    }
    pub fn connected(
        &mut self,
        request: Remember,
        name: String,
        route: String,
    ) -> Result<Device, Failure> {
        let member = self.member.clone();
        self.update(|data| {
            let device = match request {
                Remember::Cross(old, Some(remote)) if Some(&remote.member) == member.as_ref() => {
                    let matching = |record: &&mut Saved| {
                        record.remote.as_ref().is_some_and(|r| {
                            r.member == remote.member
                                && r.nid == remote.nid
                                && r.host == remote.host
                        })
                    };
                    if let Some(item) = data.saved.iter_mut().find(matching) {
                        if old.as_ref().is_some_and(|id| id != &item.id) {
                            return Err("stale".into());
                        }
                        item.remote = Some(remote);
                        Device::Local(item.id.clone())
                    } else {
                        if old.is_some() {
                            return Err("stale".into());
                        }
                        if data.saved.len() >= 1024 {
                            return Err("busy".into());
                        }
                        let id = format!("i:{}", token());
                        let name = if name.is_empty() {
                            remote.nid.grouped()
                        } else {
                            name
                        };
                        data.saved.push(Saved {
                            id: id.clone(),
                            name,
                            favorite: false,
                            remote: Some(remote),
                            invitation: String::new(),
                        });
                        Device::Local(id)
                    }
                }
                Remember::Cross(..) => return Err("stale".into()),
                Remember::Existing(Device::Local(id)) if !data.saved.iter().any(|s| s.id == id) => {
                    return Err("stale".into());
                }
                Remember::Existing(key) => key,
                Remember::New(target) => {
                    let invitation = target.text();
                    // A different pairing for the same hostname is a different
                    // trust relationship. Never silently inherit a prior alias.
                    if let Some(existing) = data.saved.iter().find(|r| r.invitation == invitation) {
                        Device::Local(existing.id.clone())
                    } else {
                        if data.saved.len() >= 1024 {
                            return Err("busy".into());
                        }
                        let id = format!("s:{}", token());
                        let name = if name.is_empty() {
                            target.address
                        } else {
                            name
                        };
                        data.saved.push(Saved {
                            remote: None,
                            id: id.clone(),
                            name,
                            favorite: false,
                            invitation,
                        });
                        Device::Local(id)
                    }
                }
            };
            data.visits.push(Visit {
                device: device.clone(),
                time: now(),
                route,
            });
            if data.visits.len() > 1024 {
                data.visits.remove(0);
            }
            Ok(device)
        })
    }
    pub fn edit(&mut self, id: &str, op: rpc::Operation, en: bool) -> Result<bool, Failure> {
        let version = self.revision.clone();
        let order = self.items().map(|s| s.id.clone()).collect::<Vec<_>>();
        let visible = order.iter().position(|s| s == id).ok_or("stale")?;
        self.update(|data| {
            let list = &mut data.saved;
            let i = list.iter().position(|s| s.id == id).ok_or("stale")?;
            match op {
                rpc::Operation::SetFavorite(q) => list[i].favorite = q.enabled,
                rpc::Operation::RenameDevice(q) => {
                    let name = q.name.trim();
                    if name.is_empty() || name.chars().count() > 64 || clean(&json!(name)) != name {
                        return Err(Failure::field(
                            "name",
                            if en {
                                "Enter a name of 1 to 64 characters."
                            } else {
                                "请输入 1 到 64 个字符的设备名称。"
                            },
                        ));
                    }
                    list[i].name = name.to_string();
                }
                rpc::Operation::ReorderDevice(q) if q.version == version => {
                    let to = match q.direction {
                        rpc::MoveDirection::Up if visible != 0 => visible - 1,
                        rpc::MoveDirection::Down if visible + 1 < order.len() => visible + 1,
                        _ => return Err("stale".into()),
                    };
                    let other = list.iter().position(|s| s.id == order[to]).ok_or("stale")?;
                    list.swap(i, other);
                }
                rpc::Operation::DeviceAction(q) if q.task == rpc::DeviceTask::Forget => {
                    list.remove(i);
                    let key = Device::Local(id.to_string());
                    data.visits.retain(|v| v.device != key);
                    data.wake.retain(|(device, _)| *device != key);
                    return Ok(true);
                }
                _ => return Err("stale".into()),
            }
            Ok(false)
        })
    }
}

impl Desk {
    pub fn device_key(&self, id: &str) -> Option<Device> {
        self.records
            .get(id)
            .map(|s| Device::Local(s.id.clone()))
            .or_else(|| {
                let owner = self.account.context.owner.clone()?;
                let uuid = self
                    .account
                    .peers()
                    .filter_map(peer_id)
                    .find(|v| self.identity(*v) == id)?;
                Some(Device::Member(owner, uuid))
            })
    }
    pub fn remember_connections(&mut self) {
        let mut failed = false;
        for v in &mut self.viewers {
            if let Some((request, name, route)) = v.connected() {
                if let Remember::Existing(Device::Member(owner, _)) = &request
                    && self.account.context.owner.as_ref() != Some(owner)
                {
                    continue;
                }
                match self.records.connected(request, name, route) {
                    Ok(key) => v.key = Some(key),
                    Err(error) if error.code != "stale" => failed = true,
                    Err(_) => {}
                }
            }
        }
        if failed {
            self.alert(self.t(
                "连接已建立，本机记录未能保存。",
                "Connected, but the local record could not be saved.",
            ))
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_explicit_connections_persist_and_rotating_a_code_does_not_change_trust() {
        let dir = std::env::temp_dir().join(token());
        DirBuilder::new().mode(0o700).create(&dir).unwrap();
        let mut store = Records::load(dir.clone());
        assert!(!dir.join(FILE).exists());
        let invite = || {
            ConnectionInvitation::new("example.local", 5908, &PairingKey::generate().unwrap())
                .unwrap()
        };
        let link = invite();
        let first = store
            .connected(Remember::New(link.clone()), "first".into(), "LAN".into())
            .ok()
            .unwrap();
        let Device::Local(id) = &first else {
            unreachable!()
        };
        let next = store
            .connected(Remember::New(link.clone()), "second".into(), "LAN".into())
            .ok()
            .unwrap();
        assert!(first == next);
        let other = store
            .connected(Remember::New(invite()), "new".into(), "LAN".into())
            .ok()
            .unwrap();
        assert!(first != other);
        let mut store = Records::load(dir.clone());
        assert_eq!(store.recent(&first).len(), 2);
        assert_eq!(store.get(id).unwrap().name, "first");
        let stale = store.order(id).unwrap().version;
        assert!(
            store
                .edit(
                    id,
                    rpc::Operation::SetFavorite(rpc::Flag { enabled: true }),
                    true
                )
                .is_ok()
        );
        assert!(
            store
                .edit(
                    id,
                    rpc::Operation::ReorderDevice(rpc::MoveItem {
                        direction: rpc::MoveDirection::Down,
                        version: stale
                    }),
                    true
                )
                .is_err()
        );
        assert!(!String::from_utf8_lossy(&fs::read(dir.join(FILE)).unwrap()).contains(&link.code));
        assert!(
            !serde_json::to_string(&store.devices().collect::<Vec<_>>())
                .unwrap()
                .contains(&link.code)
        );
        let forget = rpc::DeviceRequest {
            task: rpc::DeviceTask::Forget,
            view_only: None,
            application_only: None,
            secret: None,
            node: None,
        };
        assert!(matches!(
            store.edit(id, rpc::Operation::DeviceAction(forget), true),
            Ok(true)
        ));
        let mut store = Records::load(dir.clone());
        assert!(store.get(id).is_none() && store.recent(&first).is_empty());
        assert!(
            store
                .connected(Remember::Existing(first), "".into(), "".into())
                .is_err()
        );
        fs::remove_dir_all(dir).unwrap();
    }
}

#[test]
fn desktop_grants_and_saved_ids_remain_exclusive_to_the_signed_in_owner() {
    let dir = std::env::temp_dir().join(token());
    DirBuilder::new().mode(0o700).create(&dir).unwrap();
    let owner = Owner {
        server: "https://fixture.invalid".into(),
        account: token(),
        device: Uuid::new_v4(),
    };
    let mut store = Records::load(dir.clone());
    store.bind(Some(owner.clone()));
    let grant = Remote {
        member: owner.clone(),
        nid: DeviceId::try_from(123456789).unwrap(),
        host: Uuid::new_v4(),
        trusted: None,
    };
    let Some(Device::Local(id)) = store
        .connected(
            Remember::Cross(None, Some(grant)),
            "Peer".into(),
            "relay".into(),
        )
        .ok()
    else {
        unreachable!()
    };
    let card = store.devices().next().unwrap();
    assert!(!card.files);
    assert!(store.get(&id).unwrap().target("", true).is_err());
    let mut store = Records::load(dir.clone());
    assert!(store.get(&id).is_none());
    store.bind(Some(Owner {
        account: token(),
        ..owner.clone()
    }));
    assert!(store.items().next().is_none());
    store.bind(Some(owner));
    assert!(store.get(&id).is_some());
    fs::remove_dir_all(dir).unwrap();
}
