//! Per-user, non-roaming relay configuration. The DPAPI document is never
//! part of the account kernel, the address book or the roaming settings.
use super::account_helper::helper_root;
use super::settings::{protect_bytes, unprotect_bytes};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_desktop_native::local_relay::Node;
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{ErrorKind, Write},
    path::Path,
};
use uuid::Uuid;

#[derive(Clone, Default, Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub(super) struct Store {
    pub id: Option<Uuid>,
    pub key: [u8; 32],
    pub enabled: bool,
    pub nodes: Vec<Node>,
}

const FILE: &str = "local-relays.dat";

fn invalid() -> DeskError {
    DeskError::invalid("本机中继配置不可用，已保留原文件。")
}

impl Store {
    pub fn load() -> Result<Self> {
        Self::read(&helper_root()?)
    }
    fn read(root: &Path) -> Result<Self> {
        let path = root.join(FILE);
        match fs::symlink_metadata(&path) {
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Self::default()),
            Ok(m) if m.is_file() && m.len() <= 512 * 1024 => {}
            _ => return Err(invalid()),
        }
        let stored = fs::read_to_string(path)?;
        let mut plain = unprotect_bytes(&stored).ok_or_else(invalid)?;
        let value = serde_json::from_slice::<Self>(&plain);
        plain.fill(0);
        let mut store = value.map_err(|_| invalid())?;
        if store.id.is_none_or(|id| id.is_nil())
            || store.nodes.len() > 8
            || store.nodes.iter().enumerate().any(|(i, node)| {
                node.id.parse::<Uuid>().is_err()
                    || node.endpoint().is_err()
                    || node.trust().is_err()
                    || store.nodes[..i].iter().any(|old| old.id == node.id || old.address == node.address)
            })
        {
            return Err(invalid());
        }
        store.enabled &= store.nodes.iter().any(|node| !node.disabled);
        Ok(store)
    }
    pub fn update(&self, nodes: Vec<Node>, enabled: bool, renew: bool) -> Result<Self> {
        let mut next = Self { enabled: enabled && nodes.iter().any(|node| !node.disabled), nodes, ..self.clone() };
        if renew || next.id.is_none() {
            next.id = Some(Uuid::new_v4());
            openssl::rand::rand_bytes(&mut next.key).map_err(|_| invalid())?;
        }
        Ok(next)
    }

    pub fn commit(&self, previous: &Self) -> Result<()> {
        self.write(&helper_root()?, previous)
    }
    fn write(&self, root: &Path, previous: &Self) -> Result<()> {
        fs::create_dir_all(root)?;
        let lock = fs::OpenOptions::new().read(true).write(true).create(true).truncate(false).open(root.join("local-relays.lock"))?;
        lock.try_lock().map_err(|_| invalid())?;
        if &Self::read(root)? != previous {
            return Err(invalid());
        }
        let mut plain = serde_json::to_vec(self).map_err(|_| invalid())?;
        let sealed = protect_bytes(&plain, "加密本机中继");
        plain.fill(0);
        let sealed = sealed?;
        let tmp = root.join(format!("local-relays-{}.tmp", Uuid::new_v4()));
        let mut output = fs::File::create_new(&tmp)?;
        let result = (|| -> std::io::Result<()> {
            output.write_all(sealed.as_bytes())?;
            output.sync_all()?;
            drop(output);
            fs::rename(&tmp, root.join(FILE))
        })();
        if result.is_err() {
            let _ = fs::remove_file(tmp);
        }
        Ok(result?)
    }
}

#[test]
fn local_store_keeps_identity_and_secrets_private_and_refuses_stale_writes() {
    let root = std::env::temp_dir().join(Uuid::new_v4().to_string());
    let initial = Store::read(&root).unwrap();
    let key = "44".repeat(32);
    let node = Node::parse(Uuid::new_v4().to_string(), "test".into(), "tls://relay.invalid:443", &key, Some(&"55".repeat(32))).unwrap();
    let next = initial.update(vec![node], true, false).unwrap();
    next.write(&root, &initial).unwrap();
    assert!(Store::read(&root).unwrap() == next);
    assert!(!fs::read_to_string(root.join(FILE)).unwrap().contains(&key));
    assert!(next.write(&root, &initial).is_err());
    let mut edited = next.clone();
    edited.nodes[0].disabled = true;
    // Legacy files kept the global enable flag even when all rows were off.
    edited.write(&root, &next).unwrap();
    let edited = next.update(edited.nodes, true, false).unwrap();
    assert!(!edited.enabled && edited.id == next.id);
    assert!(Store::read(&root).unwrap() == edited);
    assert!(edited.update(next.nodes.clone(), true, false).unwrap().enabled);
    let empty = edited.update(vec![], true, true).unwrap();
    assert!(!empty.enabled && empty.id != next.id && empty.key != next.key);
    empty.write(&root, &edited).unwrap();
    fs::write(root.join(FILE), "unreadable").unwrap();
    assert!(next.write(&root, &empty).is_err());
    assert_eq!(fs::read_to_string(root.join(FILE)).unwrap(), "unreadable");
    fs::remove_dir_all(root).unwrap();
}
