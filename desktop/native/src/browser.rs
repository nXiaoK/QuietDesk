//! One immutable listing per side. All potentially blocking local operations
//! are executed by the caller's disk worker, never by the window callback.
use quietdesk_core::error::{DeskError, Result as DeskResult};
use quietdesk_core::file_transfer::{
    FileEntry, FileKind, FileListing, FileTransferViewer, LocalFolder,
};
use quietdesk_workspace_protocol::{files, rpc::*};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use uuid::Uuid;

#[derive(Clone)]
pub struct Location {
    pub path: PathBuf,
    pub folder: LocalFolder,
    parent: Option<Arc<Location>>,
}

impl Location {
    pub fn selected(path: PathBuf, folder: LocalFolder) -> Self {
        Self {
            path,
            folder,
            parent: None,
        }
    }

    fn enter(&self, name: &str) -> DeskResult<Self> {
        let folder = self.folder.child(name, false)?;
        Ok(Self {
            path: self.path.join(name),
            folder,
            parent: Some(Arc::new(self.clone())),
        })
    }

    pub fn root(&self) -> &Path {
        let mut cursor = self;
        while let Some(parent) = &cursor.parent {
            cursor = parent
        }
        &cursor.path
    }
}

#[derive(Clone)]
enum Address {
    Local(Location),
    Remote(String),
    Unselected,
}

pub struct Pane {
    id: String,
    listing: FileListing,
    address: Address,
    history: Vec<Address>,
}

impl Pane {
    pub fn empty() -> Self {
        Self::new(
            Address::Unselected,
            FileListing {
                path: String::new(),
                parent: None,
                entries: vec![],
                truncated: false,
            },
        )
    }

    pub fn remote(listing: FileListing) -> Self {
        Self::new(Address::Remote(listing.path.clone()), listing)
    }

    pub fn local(location: Location) -> DeskResult<Self> {
        let listing = location.folder.listing()?;
        Ok(Self::new(Address::Local(location), listing))
    }

    fn new(address: Address, listing: FileListing) -> Self {
        Self {
            id: Uuid::new_v4().to_string(),
            listing,
            address,
            history: Vec::new(),
        }
    }

    pub fn id(&self) -> &str {
        &self.id
    }
    pub fn local_folder(&self) -> Option<&Location> {
        match &self.address {
            Address::Local(folder) => Some(folder),
            _ => None,
        }
    }
    pub fn remote_path(&self) -> Option<&str> {
        match &self.address {
            Address::Remote(path) => Some(path),
            _ => None,
        }
    }

    pub fn view(&self, busy: bool, ready: bool) -> FilePane {
        let active = !busy && ready;
        let (path, up, pick) = match &self.address {
            Address::Local(h) => (
                h.path.to_string_lossy().into_owned(),
                h.parent.is_some(),
                true,
            ),
            Address::Remote(path) => (path.clone(), self.listing.parent.is_some(), false),
            Address::Unselected => (String::new(), false, true),
        };
        let writable = active && !path.is_empty();
        FilePane {
            id: self.id.clone(),
            path,
            count: self.listing.entries.len(),
            busy,
            warning: None,
            truncated: self.listing.truncated,
            up: active && up,
            back: active && !self.history.is_empty(),
            refresh: active && !matches!(self.address, Address::Unselected),
            create: writable,
            pick,
            receive: writable,
            locations: vec![],
        }
    }

    pub fn read(&self, query: &FileRead, english: bool) -> Result<FileBlock, Failure> {
        files::block(query, &self.id, self.listing.entries.len(), |index| {
            let row = &self.listing.entries[index];
            let kind = match row.kind {
                FileKind::File => FileItemType::File,
                FileKind::Directory => FileItemType::Directory,
                FileKind::Volume => FileItemType::Volume,
            };
            let label = match row.type_label.as_str() {
                "文件" if english => "File",
                "文件夹" if english => "Folder",
                text => text,
            };
            FileRow {
                name: row.name.clone(),
                r#type: kind,
                label: label.into(),
                size: row.size.to_string(),
                modified: row.modified_at,
                transferable: row.kind != FileKind::Volume,
            }
        })
    }

    fn plan(&self, query: &FileMove, english: bool) -> Result<Navigation, Failure> {
        if query.directory != self.id || matches!(self.address, Address::Unselected) {
            return Err("stale".into());
        }
        let mut next = self.address.clone();
        let mut create = None;
        let mut child = None;
        match query.action {
            FileNav::Back => next = self.history.last().ok_or("stale")?.clone(),
            FileNav::Up => {
                next = match &self.address {
                    Address::Local(current) => {
                        Address::Local(current.parent.as_deref().ok_or("stale")?.clone())
                    }
                    Address::Remote(_) => {
                        Address::Remote(self.listing.parent.clone().ok_or("stale")?)
                    }
                    _ => return Err("stale".into()),
                }
            }
            FileNav::Refresh => {}
            FileNav::Enter => {
                let entry = self
                    .listing
                    .entries
                    .get(query.index.ok_or("stale")?)
                    .filter(|e| e.kind != FileKind::File)
                    .ok_or("stale")?;
                if matches!(self.address, Address::Local(_)) {
                    child = Some(entry.name.clone())
                } else {
                    next = Address::Remote(entry.path.clone())
                }
            }
            FileNav::Create => {
                let value = query.name.as_deref().unwrap_or_default();
                if !self.view(false, true).create
                    || value.len() > 255
                    || quietdesk_core::clipboard::validate_filename(value).is_err()
                    || value.to_ascii_lowercase().ends_with(".qdpart")
                {
                    return Err(Failure::field(
                        "folder",
                        if english {
                            "Invalid folder name."
                        } else {
                            "文件夹名称无效。"
                        },
                    ));
                }
                create = Some(value.to_string())
            }
            _ => return Err("stale".into()),
        };
        let mut history = self.history.clone();
        match query.action {
            FileNav::Back => {
                history.pop();
            }
            FileNav::Up | FileNav::Enter => {
                if history.len() >= 128 {
                    history.remove(0);
                }
                history.push(self.address.clone())
            }
            _ => {}
        }
        Ok(Navigation {
            address: next,
            create,
            child,
            history,
        })
    }
}

pub struct Navigation {
    address: Address,
    create: Option<String>,
    child: Option<String>,
    history: Vec<Address>,
}

impl Navigation {
    pub fn local(self) -> DeskResult<Pane> {
        let Address::Local(mut current) = self.address else {
            return Err(DeskError::invalid("本机目录无效"));
        };
        if let Some(child) = self.child {
            current = current.enter(&child)?
        }
        if let Some(name) = self.create {
            current.folder.new_directory(&name)?
        }
        let mut pane = Pane::local(current)?;
        pane.history = self.history;
        Ok(pane)
    }

    pub async fn remote(self, client: &mut FileTransferViewer) -> DeskResult<Pane> {
        let Address::Remote(path) = self.address else {
            return Err(DeskError::invalid("远端目录无效"));
        };
        if let Some(name) = self.create {
            client.create_directory(path.clone(), name).await?;
        }
        let listing = client.list(path).await?;
        let mut pane = Pane::remote(listing);
        pane.history = self.history;
        Ok(pane)
    }
}

pub struct Browser {
    pub local: Pane,
    pub remote: Pane,
}

impl Browser {
    pub fn pane(&self, side: FileSide) -> &Pane {
        match side {
            FileSide::Local => &self.local,
            FileSide::Remote => &self.remote,
        }
    }

    pub fn plan(&self, query: &FileMove, english: bool) -> Result<Navigation, Failure> {
        self.pane(query.side).plan(query, english)
    }

    pub fn read(&self, query: &FileRead, english: bool) -> Result<FileBlock, Failure> {
        self.pane(query.side).read(query, english)
    }

    pub fn selected(&self, request: &FileSelection) -> Result<Vec<FileEntry>, Failure> {
        let (from, to) = match request.side {
            FileSide::Local => (&self.local, &self.remote),
            FileSide::Remote => (&self.remote, &self.local),
        };
        if request.directory != from.id
            || request.destination != to.id
            || !to.view(false, true).receive
        {
            return Err("stale".into());
        }
        files::selected(&request.selection, from.listing.entries.len())?
            .into_iter()
            .map(|index| {
                let row = &from.listing.entries[index];
                if row.kind == FileKind::Volume {
                    return Err("stale".into());
                }
                Ok(row.clone())
            })
            .collect()
    }

    pub fn matches(&self, request: &FileControl) -> bool {
        request.local.as_ref() == Some(&self.local.id)
            && request.remote.as_ref() == Some(&self.remote.id)
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    #[test]
    fn file_rows_navigation_and_selection_are_scoped_to_both_panes() {
        let root = std::env::temp_dir()
            .canonicalize()
            .unwrap()
            .join(format!("qd-pane-{}", Uuid::new_v4()));
        struct Fixture(PathBuf);
        impl Drop for Fixture {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        std::fs::create_dir(&root).unwrap();
        let _fixture = Fixture(root.clone());
        std::fs::create_dir(root.join("nested")).unwrap();
        std::fs::write(root.join("plain.txt"), "data").unwrap();
        let selected = Location::selected(root.clone(), LocalFolder::local(&root).unwrap());
        let mut grid = Browser {
            local: Pane::local(selected).unwrap(),
            remote: Pane::remote(FileListing {
                path: "/received".into(),
                parent: Some("".into()),
                truncated: false,
                entries: vec![],
            }),
        };
        let local = grid.local.view(false, true);
        assert_eq!(local.count, 2);
        assert!(!local.up);
        let request = FileSelection {
            directory: local.id.clone(),
            destination: grid.remote.id.clone(),
            side: FileSide::Local,
            selection: "2".into(),
        };
        assert_eq!(grid.selected(&request).ok().unwrap()[0].name, "plain.txt");
        let nav = |action, id: &str| FileMove {
            action,
            directory: id.into(),
            side: FileSide::Local,
            index: Some(0),
            location: None,
            name: None,
        };
        assert!(grid.plan(&nav(FileNav::Up, &local.id), true).is_err());
        grid.local = grid
            .plan(&nav(FileNav::Enter, &local.id), true)
            .ok()
            .unwrap()
            .local()
            .unwrap();
        assert!(grid.selected(&request).is_err());
        assert!(grid.local.view(false, true).back);
        let current = grid.local.id.clone();
        let create = |name: &str| FileMove {
            name: Some(name.into()),
            ..nav(FileNav::Create, &current)
        };
        assert!(grid.plan(&create("../bad"), true).is_err());
        grid.local = grid
            .plan(&create("new"), true)
            .ok()
            .unwrap()
            .local()
            .unwrap();
        assert!(root.join("nested/new").is_dir());
        grid.local = grid
            .plan(&nav(FileNav::Back, grid.local.id()), true)
            .ok()
            .unwrap()
            .local()
            .unwrap();
        assert_eq!(grid.local.local_folder().unwrap().path, root);
        assert!(grid.selected(&request).is_err());
        let mut request = FileSelection {
            directory: grid.local.id.clone(),
            ..request
        };
        assert!(grid.selected(&request).is_ok());
        request.destination = "stale".into();
        assert!(grid.selected(&request).is_err());
    }
}
