//! Grants belong to this Windows account and PC. They can be revoked separately
//! from one another and from the manually entered sharing code.

use super::account::Membership;
use super::settings::{protect, unprotect};
use quietdesk_core::PairingKey;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::messages::device_display_name;
use quietdesk_core::pairing_approval::Grant;
use serde::{Deserialize, Serialize};
use std::io::{self, Read, Write};
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use uuid::Uuid;
use windows::Win32::Storage::FileSystem::{MOVEFILE_WRITE_THROUGH, MoveFileExW};
use windows::core::PCWSTR;

const MAX_RECORD_SIZE: u64 = 8192;
const MAX_GRANTS: usize = 48;

#[derive(Clone)]
pub(super) struct ApprovedConnections(PathBuf);

#[derive(Deserialize, Serialize)]
struct StoredGrant {
    id: Uuid,
    name: String,
    protected_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    id_origin: Option<IdOrigin>,
}

#[derive(Clone, Eq, PartialEq, Deserialize, Serialize)]
pub(super) struct IdOrigin {
    pub peer: Uuid,
    pub account: Uuid,
    pub local: Membership,
}

pub(super) struct Authorization {
    pub key: PairingKey,
    pub origin: Option<IdOrigin>,
}

pub(super) struct ApprovedViewer {
    pub id: Uuid,
    pub name: String,
}

impl ApprovedConnections {
    pub(super) fn for_account() -> Result<Self> {
        let local = std::env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .filter(|path| path.is_absolute())
            .ok_or_else(|| DeskError::platform("无法找到本机的授权设备存储位置"))?;
        Ok(Self(local.join("QuietDesk").join("approved-connections")))
    }

    pub(super) fn lookup(&self, id: Uuid) -> Result<Option<Authorization>> {
        match self.read(id) {
            Ok(record) => {
                let secret = unprotect(&record.protected_key).ok_or_else(|| DeskError::platform("无法读取本机保存的设备授权"))?;
                Ok(Some(Authorization { key: PairingKey::parse(&secret)?, origin: record.id_origin }))
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(storage_error(error)),
        }
    }

    pub(super) fn issue(&self, name: &str) -> Result<Grant> {
        self.issue_bound(name, None)
    }

    pub(super) fn issue_id(&self, name: &str, origin: IdOrigin) -> Result<Grant> {
        self.issue_bound(name, Some(origin))
    }

    fn issue_bound(&self, name: &str, id_origin: Option<IdOrigin>) -> Result<Grant> {
        std::fs::create_dir_all(&self.0).map_err(storage_error)?;
        if self.ids()?.count() >= MAX_GRANTS {
            return Err(DeskError::platform("已授权设备已满，请先撤销不再使用的设备"));
        }
        let grant = Grant::generate()?;
        let record = StoredGrant { id: grant.id, name: device_display_name(name), protected_key: protect(&grant.key.code())?, id_origin };
        let temporary = self.0.join(format!(".{}.tmp", grant.id));
        let mut file = std::fs::File::create_new(&temporary).map_err(storage_error)?;
        let result = (|| -> io::Result<()> {
            serde_json::to_writer(&mut file, &record)?;
            file.flush()?;
            file.sync_all()?;
            drop(file);
            let (source, destination) = (native_path(&temporary), native_path(&self.path(grant.id)));
            // Existing grants cannot be replaced by a concurrently approved request.
            unsafe { MoveFileExW(PCWSTR(source.as_ptr()), PCWSTR(destination.as_ptr()), MOVEFILE_WRITE_THROUGH) }?;
            Ok(())
        })();
        if let Err(error) = result {
            let _ = std::fs::remove_file(temporary);
            return Err(storage_error(error));
        }
        Ok(grant)
    }

    pub(super) fn contains(&self, id: Uuid) -> bool {
        self.path(id).is_file()
    }

    pub(super) fn viewers(&self) -> Result<Vec<ApprovedViewer>> {
        let mut viewers = Vec::new();
        for id in self.ids()?.take(MAX_GRANTS) {
            if let Ok(record) = self.read(id) {
                viewers.push(ApprovedViewer { id, name: device_display_name(&record.name) });
            }
        }
        viewers.sort_by(|a, b| a.name.cmp(&b.name).then(a.id.cmp(&b.id)));
        Ok(viewers)
    }

    pub(super) fn revoke(&self, id: Uuid) -> Result<()> {
        match std::fs::remove_file(self.path(id)) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(storage_error(error)),
        }
    }

    fn ids(&self) -> Result<impl Iterator<Item = Uuid>> {
        let entries = match std::fs::read_dir(&self.0) {
            Ok(entries) => Some(entries),
            Err(error) if error.kind() == io::ErrorKind::NotFound => None,
            Err(error) => return Err(storage_error(error)),
        };
        Ok(entries.into_iter().flatten().filter_map(|entry| {
            let entry = entry.ok()?;
            if !entry.file_type().ok()?.is_file() {
                return None;
            }
            let name = entry.file_name();
            let id = Uuid::parse_str(name.to_str()?.strip_suffix(".json")?).ok()?;
            (!id.is_nil()).then_some(id)
        }))
    }

    fn path(&self, id: Uuid) -> PathBuf {
        self.0.join(format!("{id}.json"))
    }

    fn read(&self, id: Uuid) -> io::Result<StoredGrant> {
        let mut bytes = Vec::new();
        std::fs::File::open(self.path(id))?.take(MAX_RECORD_SIZE + 1).read_to_end(&mut bytes)?;
        if bytes.len() as u64 > MAX_RECORD_SIZE {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "授权记录大小超出限制"));
        }
        let stored: StoredGrant = serde_json::from_slice(&bytes)?;
        if stored.id != id {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "授权记录不匹配"));
        }
        Ok(stored)
    }
}

fn native_path(path: &Path) -> Vec<u16> {
    path.as_os_str().encode_wide().chain(Some(0)).collect()
}

fn storage_error(error: io::Error) -> DeskError {
    DeskError::platform(format!("无法管理本机授权设备：{error}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn device_grants_survive_a_new_instance_and_can_be_revoked_individually() {
        let directory = std::env::temp_dir().join(format!("quietdesk-trust-test-{}", Uuid::new_v4()));
        struct Cleanup(PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        let _cleanup = Cleanup(directory.clone());
        let store = ApprovedConnections(directory.clone());
        let first = store.issue("Phone").unwrap();
        let second = store.issue("Tablet").unwrap();
        assert_ne!(first.key, second.key);

        let restarted = ApprovedConnections(directory);
        assert_eq!(restarted.lookup(first.id).unwrap().map(|grant| grant.key), Some(first.key));
        assert_eq!(restarted.viewers().unwrap().len(), 2);
        restarted.revoke(first.id).unwrap();
        assert!(restarted.lookup(first.id).unwrap().is_none());
        assert_eq!(restarted.lookup(second.id).unwrap().map(|grant| grant.key), Some(second.key));
    }
}
