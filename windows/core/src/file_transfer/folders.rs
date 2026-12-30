//! Folder operations for desktop viewers. Names are always interpreted
//! relative to a validated handle, including every manifest component.
use super::{Control, FileEntry, FileKind, FileListing, FileTransferViewer, LocalFolder, MAX_DIRECTORY, MAX_TREE, TreeEntry, host, protocol_error, storage};
use crate::error::{DeskError, Result};
use std::collections::HashMap;
use uuid::Uuid;

impl LocalFolder {
    #[cfg(unix)]
    pub fn local(path: &std::path::Path) -> Result<Self> {
        use std::path::Component;
        use std::sync::Arc;
        if !path.is_absolute() {
            return Err(protocol_error());
        }
        let mut current = Self::open(std::path::Path::new("/"), Arc::new(crate::clipboard::storage::PortableStorage))?;
        for component in path.components() {
            match component {
                Component::RootDir => {}
                Component::Normal(name) => current = current.child(name.to_str().ok_or_else(protocol_error)?, false)?,
                _ => return Err(protocol_error()),
            }
        }
        Ok(current)
    }

    pub fn child(&self, name: &str, create: bool) -> Result<Self> {
        storage::name(name)?;
        Ok(Self { directory: self.directory.child(name, create).map_err(storage::disk_error)? })
    }

    pub fn new_directory(&self, name: &str) -> Result<()> {
        storage::name(name)?;
        self.directory.mkdir(name).map_err(storage::disk_error)
    }

    /// The paths in this listing are relative to this handle, not machine paths.
    pub fn listing(&self) -> Result<FileListing> {
        let mut names = self.directory.names(MAX_DIRECTORY + 1).map_err(storage::disk_error)?;
        names.sort_unstable();
        let truncated = names.len() > MAX_DIRECTORY;
        let mut entries = Vec::new();
        for name in names.into_iter().take(MAX_DIRECTORY) {
            if let Ok(info) = self.directory.info(&name) {
                entries.push(storage::entry(name.clone(), name, &info));
            }
        }
        Ok(FileListing { path: "/".into(), parent: None, entries, truncated })
    }

    pub fn manifest(&self, name: &str) -> Result<Vec<TreeEntry>> {
        storage::name(name)?;
        let result = host::walk(self.directory.clone(), name)?;
        validate_manifest(&result)?;
        Ok(result)
    }
}

impl FileTransferViewer {
    pub async fn ensure_directory(&mut self, parent_path: String, name: String) -> Result<FileEntry> {
        storage::name(&name)?;
        let expected = storage::append(&parent_path, &name)?;
        let id = Uuid::new_v4();
        Control::EnsureDirectory { id, parent_path, name }.send(self.stream()).await?;
        match self.receive().await? {
            Control::DirectoryCreated { id: reply, entry } if reply == id && entry.kind == FileKind::Directory && entry.path == expected => Ok(entry),
            _ => Err(protocol_error()),
        }
    }

    pub async fn manifest(&mut self, source_path: String) -> Result<Vec<TreeEntry>> {
        let id = Uuid::new_v4();
        Control::StatTree { id, source_path }.send(self.stream()).await?;
        let mut data = Vec::new();
        let mut bytes = 0usize;
        let mut name = None;
        loop {
            let (root, entries, last) = match self.receive().await? {
                Control::TreeManifest { id: reply, root_name, entries } if reply == id && data.is_empty() => (root_name, entries, true),
                Control::TreeManifestPage { id: reply, root_name, entries, last } if reply == id => (root_name, entries, last),
                _ => return Err(protocol_error()),
            };
            if entries.is_empty() || entries.len() > MAX_TREE - data.len() || name.as_ref().is_some_and(|n| *n != root) {
                return Err(protocol_error());
            }
            storage::name(&root)?;
            name = Some(root);
            bytes += entries.iter().map(|v| v.relative_path.len()).sum::<usize>();
            if bytes > 64 * 1024 * 1024 {
                return Err(DeskError::invalid("文件清单路径数据过大"));
            }
            data.extend(entries);
            if last {
                validate_manifest(&data)?;
                return Ok(data);
            }
        }
    }
}

// Require a single root followed by unique, reachable descendants. A file
// name can never serve as a directory and no path may escape the selected root.
fn validate_manifest(entries: &[TreeEntry]) -> Result<()> {
    if entries.is_empty() || entries.len() > MAX_TREE {
        return Err(protocol_error());
    }
    let mut seen = HashMap::new();
    let mut bytes = 0_u64;
    for (index, row) in entries.iter().enumerate() {
        let path = row.relative_path.as_str();
        if path.is_empty() != (index == 0) || row.is_directory && row.size != 0 || row.modified_at.is_some_and(|v| !v.is_finite()) {
            return Err(protocol_error());
        }
        if index > 0 {
            storage::components(path)?;
            let parent = path.rsplit_once('/').map_or("", |(p, _)| p);
            if seen.get(parent) != Some(&true) {
                return Err(protocol_error());
            }
        }
        if seen.insert(path, row.is_directory).is_some() {
            return Err(protocol_error());
        }
        bytes = bytes.checked_add(row.size).ok_or_else(protocol_error)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn untrusted_folder_manifests_cannot_change_the_selected_root() {
        let row = |name: &str, dir| TreeEntry { relative_path: name.into(), is_directory: dir, size: 0, modified_at: None };
        for name in ["/absolute", "..", "../escape", "folder/file", "x\\z", "d//b", "", "one.qdpart"] {
            assert!(validate_manifest(&[row("", true), row(name, false)]).is_err());
        }
        assert!(validate_manifest(&[row("", true), row("a", true), row("a/f", false)]).is_ok());
        assert!(validate_manifest(&[row("", true), row("a", false), row("a/f", false)]).is_err());
        assert!(validate_manifest(&[row("", true), row("a", false), row("a", false)]).is_err());
        assert!(validate_manifest(&[row("", false), row("a", false)]).is_err());
    }

    #[test]
    #[cfg(unix)]
    fn scoped_local_navigation_rejects_escapes_and_tracks_real_metadata() {
        let root = std::env::temp_dir().canonicalize().unwrap().join(format!("qd-local-{}", Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        struct TestRoot(std::path::PathBuf);
        impl Drop for TestRoot {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        let _fixture = TestRoot(root.clone());
        let directory = LocalFolder::local(&root).unwrap();
        directory.new_directory("folder").unwrap();
        std::fs::write(root.join("folder/data"), b"abc").unwrap();
        std::os::unix::fs::symlink("/", root.join("escape")).unwrap();
        std::os::unix::fs::symlink("/", root.join("folder/link")).unwrap();
        assert!(directory.child("..", false).is_err());
        assert!(directory.child("escape", false).is_err());
        assert!(LocalFolder::local(&root.join("escape/tmp")).is_err());
        assert!(directory.new_directory("a/b").is_err());
        let child = directory.child("folder", false).unwrap();
        let listing = child.listing().unwrap();
        assert_eq!(listing.entries.len(), 1);
        assert_eq!(listing.entries[0].name, "data");
        let tree = directory.manifest("folder").unwrap();
        assert_eq!(tree.len(), 2);
        assert_eq!(tree[1].size, 3);
        assert_eq!(tree[1].relative_path, "data");
    }
}
