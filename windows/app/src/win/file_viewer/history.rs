use super::LocalFolder;
use crate::win::{account::Membership, clipboard_storage::WindowsStorage};
pub(super) use journal::{Payload, State};
use quietdesk_core::error::Result;
use quietdesk_desktop_native::journal::{self, Binding};
use serde::{Deserialize, Serialize};
use std::{path::Path, sync::Arc};
use uuid::Uuid;

#[derive(Clone, Deserialize, PartialEq, Serialize)]
#[serde(untagged, deny_unknown_fields)]
pub(in crate::win) enum Target {
    // Keep the original serialized account history shape unchanged.
    Account { member: Membership, peer: Uuid },
    Paired { owner: Option<Membership>, binding: [u8; 32] },
}

impl Target {
    pub(super) fn visible(&self, current: Option<&Membership>) -> bool {
        match self {
            Self::Account { member, .. } | Self::Paired { owner: Some(member), .. } => Some(member) == current,
            Self::Paired { owner: None, .. } => true,
        }
    }
}

impl Binding for Target {
    fn folder(path: &Path) -> Result<LocalFolder> {
        LocalFolder::open(path, Arc::new(WindowsStorage))
    }
}
pub(super) type Entry = journal::Entry<Target>;
pub(super) type Mapping = journal::Mapping<Target>;
pub(super) type Journal = journal::Journal<Target>;
pub(super) fn open() -> Result<Journal> {
    Journal::open_at(&crate::win::settings::data_directory())
}

#[cfg(test)]
mod tests {
    use super::super::Source;
    use super::*;
    use quietdesk_core::file_transfer::DownloadTask;

    #[test]
    fn file_center_history_reopens_scoped_tasks_and_rejects_changed_sources() {
        let root = std::env::temp_dir().join(format!("quietdesk-file-history-{}", Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        let history = root.join("history.json");
        let member = |account| {
            serde_json::from_value(serde_json::json!({
                "server": "https://fixture.invalid", "account": account, "device": Uuid::nil()
            }))
            .unwrap()
        };
        let peer = Uuid::new_v4();
        let first = Target::Account { member: member(Uuid::new_v4()), peer };
        let other = Target::Account { member: member(Uuid::new_v4()), peer };
        let mut journal = Journal::load(history.clone()).unwrap();
        assert!(journal.tasks.is_empty());
        std::fs::write(&history, "{}").unwrap();
        journal = Journal::load(history.clone()).unwrap();
        assert!(journal.mappings.is_empty());
        let file = root.join("fixture.bin");
        std::fs::write(&file, b"original").unwrap();
        let folder = LocalFolder::open(&root, Arc::new(WindowsStorage)).unwrap();
        let source = Source { file: Arc::new(folder.source("fixture.bin").unwrap()), name: "fixture.bin".into(), folder: root.clone() };
        let entry = Entry::upload(first.clone(), "fixture".into(), &source, Some("/export".into()), None).unwrap();
        drop(source);
        journal.tasks.push(entry);
        journal.mappings.push(Mapping { target: first.clone(), remote: "/export".into(), local: root.clone() });
        journal.save().unwrap();
        drop(journal);
        let mut journal = Journal::load(history.clone()).unwrap();
        let entry = &journal.tasks[0];
        assert!(entry.state == State::Interrupted);
        assert_eq!(journal.mapping(&first, "/export"), Some(root.as_path()));
        assert_eq!(journal.mapping(&other, "/export"), None);
        assert!(entry.source().is_ok());
        std::fs::write(&file, b"modified").unwrap();
        assert!(entry.source().is_err());
        let id = Uuid::new_v4();
        let partial = root.join(format!(".{id}.qdpart"));
        std::fs::write(&partial, b"partial").unwrap();
        let task = DownloadTask::persistent(folder.clone(), "download.bin".into(), id, 12, None).unwrap();
        drop(task);
        assert!(partial.exists());
        let task = DownloadTask::persistent(folder, "download.bin".into(), id, 12, None).unwrap();
        task.discard().unwrap();
        drop(task);
        assert!(!partial.exists());
        journal.tasks.clear();
        journal.save().unwrap();
        assert!(Journal::load(history).unwrap().tasks.is_empty());
        std::fs::remove_dir_all(root).unwrap();
    }
}
