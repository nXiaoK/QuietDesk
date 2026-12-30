//! Expand one displayed selection without trusting peer-supplied local paths.
//! Manifests are read before charging or creating destination folders.
use crate::browser::Location;
use quietdesk_core::clipboard::validate_filename;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::file_transfer::{FileEntry, FileKind, FileTransferViewer, TreeEntry};

pub struct Batch {
    upload: bool,
    root: Location,
    contents: Vec<Step>,
    bytes: u64,
}

pub struct Step {
    pub name: String,
    pub size: u64,
    pub modified: Option<f64>,
    pub directory: bool,
    pub remote_parent: String,
    pub remote_source: String,
    local_parent: Vec<String>,
}

fn invalid() -> DeskError {
    DeskError::invalid("文件或目标目录已变化，请重新选择")
}

impl Batch {
    pub fn new(root: Location, upload: bool) -> Self {
        Self {
            upload,
            root,
            contents: vec![],
            bytes: 0,
        }
    }
    pub fn is_upload(&self) -> bool {
        self.upload
    }
    pub fn bytes(&self) -> u64 {
        self.bytes
    }
    pub fn steps(&self) -> &[Step] {
        &self.contents
    }

    pub fn local_parent(&self, step: &Step) -> Result<Location> {
        let mut location = self.root.clone();
        for name in &step.local_parent {
            location.folder = location.folder.child(name, false)?;
            location.path.push(name);
        }
        Ok(location)
    }

    pub fn upload(&mut self, entry: &FileEntry, destination: &str) -> Result<()> {
        if !self.upload || destination.is_empty() {
            return Err(invalid());
        }
        let manifest = self.root.folder.manifest(&entry.name)?;
        self.extend(entry, destination, manifest)
    }

    pub async fn download(
        &mut self,
        entry: &FileEntry,
        viewer: &mut FileTransferViewer,
    ) -> Result<()> {
        if self.upload {
            return Err(invalid());
        }
        // Verify the item again. The folder may have changed after the listing.
        let manifest = viewer.manifest(entry.path.clone()).await?;
        self.extend(entry, "", manifest)
    }

    fn extend(
        &mut self,
        entry: &FileEntry,
        destination: &str,
        manifest: Vec<TreeEntry>,
    ) -> Result<()> {
        validate_filename(&entry.name)?;
        let root = manifest.first().ok_or_else(invalid)?;
        if self.contents.len() + manifest.len() > 50_000
            || entry.kind == FileKind::Volume
            || root.is_directory != (entry.kind == FileKind::Directory)
            || !root.is_directory
                && (root.size != entry.size
                    || entry.modified_at.is_some() && root.modified_at != entry.modified_at)
        {
            return Err(invalid());
        }
        for child in manifest {
            let mut components = vec![entry.name.clone()];
            if !child.relative_path.is_empty() {
                for part in child.relative_path.split('/') {
                    validate_filename(part)?;
                    components.push(part.to_owned());
                }
            }
            let name = components.pop().ok_or_else(invalid)?;
            validate_filename(&name)?;
            if name.to_ascii_lowercase().ends_with(".qdpart") {
                return Err(invalid());
            }
            let remote_source = if self.upload {
                String::new()
            } else if child.relative_path.is_empty() {
                entry.path.clone()
            } else {
                format!(
                    "{}/{}",
                    entry.path.trim_end_matches('/'),
                    child.relative_path
                )
            };
            let remote_parent = if !self.upload {
                String::new()
            } else if components.is_empty() {
                destination.into()
            } else {
                format!(
                    "{}/{}",
                    destination.trim_end_matches('/'),
                    components.join("/")
                )
            };
            if remote_source.len() > 3072 || remote_parent.len() + name.len() + 1 > 3072 {
                return Err(invalid());
            }
            self.bytes = self.bytes.checked_add(child.size).ok_or_else(invalid)?;
            self.contents.push(Step {
                name,
                size: child.size,
                modified: child.modified_at,
                directory: child.is_directory,
                remote_parent,
                remote_source,
                local_parent: components,
            });
        }
        Ok(())
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use quietdesk_core::file_transfer::LocalFolder;
    use uuid::Uuid;

    #[test]
    fn estimate_is_derived_from_validated_sources_and_empty_folders_remain_steps() {
        let root = std::env::temp_dir()
            .canonicalize()
            .unwrap()
            .join(format!("qd-batch-{}", Uuid::new_v4()));
        struct Fixture(std::path::PathBuf);
        impl Drop for Fixture {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        std::fs::create_dir_all(root.join("top/sub")).unwrap();
        let _fixture = Fixture(root.clone());
        std::fs::write(root.join("top/data"), "123").unwrap();
        let local = LocalFolder::local(&root).unwrap();
        let listing = local.listing().unwrap();
        let mut batch = Batch::new(Location::selected(root.clone(), local), true);
        batch.upload(&listing.entries[0], "/remote").unwrap();
        assert_eq!(batch.bytes(), 3);
        assert_eq!(batch.steps().len(), 3);
        let file = batch.steps().iter().find(|s| !s.directory).unwrap();
        assert_eq!(file.remote_parent, "/remote/top");
        let here = batch.local_parent(file).unwrap();
        assert_eq!(here.path, root.join("top"));
        let item = here
            .folder
            .listing()
            .unwrap()
            .entries
            .into_iter()
            .find(|e| e.name == "data")
            .unwrap();
        std::fs::write(root.join("top/data"), "1234").unwrap();
        assert!(Batch::new(here, true).upload(&item, "/remote").is_err());
    }
}
