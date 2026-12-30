//! Persistent transfer history. Platform-specific bindings identify an
//! authorized target, and reopen folders using the native no-follow backend.
use quietdesk_core::{
    error::{DeskError, Result},
    file_transfer::LocalFolder,
};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::io::{Read, Seek, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::SystemTime;
use uuid::Uuid;

pub trait Binding: Clone + PartialEq + Serialize + DeserializeOwned {
    fn folder(path: &Path) -> Result<LocalFolder>;
}

#[derive(Clone)]
pub struct Source {
    pub file: Arc<std::fs::File>,
    pub name: String,
    pub folder: PathBuf,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct Revision {
    size: u64,
    modified: SystemTime,
    sha256: [u8; 32],
}

impl Revision {
    pub(crate) fn matches(&self, size: u64, modified: Option<f64>) -> bool {
        let when = self
            .modified
            .duration_since(SystemTime::UNIX_EPOCH)
            .map_or_else(|e| -e.duration().as_secs_f64(), |d| d.as_secs_f64());
        self.size == size && modified.is_none_or(|s| s == when)
    }
    pub fn read(mut file: &std::fs::File) -> Result<Self> {
        let before = file.metadata()?;
        let modified = before.modified()?;
        file.rewind()?;
        let mut hash = openssl::sha::Sha256::new();
        let mut buffer = vec![0; 1024 * 1024];
        loop {
            let count = file.read(&mut buffer)?;
            if count == 0 {
                break;
            }
            hash.update(&buffer[..count]);
        }
        file.rewind()?;
        let after = file.metadata()?;
        if before.len() != after.len() || modified != after.modified()? {
            return Err(DeskError::invalid("本机源文件发生变化"));
        }
        Ok(Self {
            size: after.len(),
            modified,
            sha256: hash.finish(),
        })
    }
}

#[derive(Clone, Deserialize, Serialize)]
pub enum Payload {
    Upload {
        revision: Revision,
    },
    Download {
        source: String,
        size: u64,
        modified: Option<f64>,
    },
}

#[derive(Clone, Copy, Default, Deserialize, PartialEq, Serialize)]
pub enum State {
    #[default]
    Interrupted,
    Completed,
    Cancelled,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct Entry<T> {
    pub id: Uuid,
    pub target: T,
    pub label: String,
    pub folder: PathBuf,
    pub name: String,
    pub destination: Option<String>,
    #[serde(default)]
    pub mapped_destination: Option<String>,
    pub batch: Option<Uuid>,
    pub payload: Payload,
    #[serde(default)]
    pub state: State,
}

impl<T: Binding> Entry<T> {
    pub fn estimate(&self) -> u64 {
        match &self.payload {
            Payload::Upload { revision } => revision.size,
            Payload::Download { size, .. } => *size,
        }
    }
    pub fn upload(
        target: T,
        label: String,
        source: &Source,
        destination: Option<String>,
        batch: Option<Uuid>,
    ) -> Result<Self> {
        Ok(Self {
            id: Uuid::new_v4(),
            target,
            label,
            folder: source.folder.clone(),
            name: source.name.clone(),
            destination,
            mapped_destination: None,
            batch,
            payload: Payload::Upload {
                revision: Revision::read(&source.file)?,
            },
            state: State::Interrupted,
        })
    }

    pub fn folder(&self) -> Result<LocalFolder> {
        T::folder(&self.folder)
    }

    pub fn source(&self) -> Result<Source> {
        let Payload::Upload { revision } = &self.payload else {
            return Err(DeskError::invalid("历史任务类型无效"));
        };
        let file = self.folder()?.source(&self.name)?;
        let actual = Revision::read(&file)?;
        if (actual.size, actual.modified, actual.sha256)
            != (revision.size, revision.modified, revision.sha256)
        {
            return Err(DeskError::invalid("本机源文件元数据或校验值已变化"));
        }
        Ok(Source {
            file: Arc::new(file),
            name: self.name.clone(),
            folder: self.folder.clone(),
        })
    }
}

#[derive(Deserialize, Serialize)]
pub struct Mapping<T> {
    pub target: T,
    pub remote: String,
    pub local: PathBuf,
}

#[derive(Deserialize, Serialize)]
#[serde(bound(deserialize = "T: DeserializeOwned"))]
pub struct Journal<T> {
    #[serde(default)]
    pub tasks: Vec<Entry<T>>,
    #[serde(default)]
    pub mappings: Vec<Mapping<T>>,
    #[serde(skip)]
    path: PathBuf,
    #[serde(skip)]
    _lock: Option<std::fs::File>,
}

impl<T: Binding> Journal<T> {
    pub fn open_at(directory: &Path) -> Result<Self> {
        #[cfg(unix)]
        use std::os::unix::fs::OpenOptionsExt;
        #[cfg(windows)]
        use std::os::windows::fs::OpenOptionsExt;
        std::fs::create_dir_all(directory).map_err(|_| history_error())?;
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create(true).truncate(false);
        #[cfg(windows)]
        options.share_mode(0);
        #[cfg(unix)]
        options.mode(0o600);
        let lock = options
            .open(directory.join("file-transfer-history.lock"))
            .map_err(|_| history_error())?;
        #[cfg(unix)]
        lock.try_lock().map_err(|_| history_error())?;
        let mut journal = Self::load(directory.join("file-transfer-history.json"))?;
        journal._lock = Some(lock);
        Ok(journal)
    }

    pub fn load(path: PathBuf) -> Result<Self> {
        let mut journal = match std::fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(|_| history_error())?,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Self {
                tasks: vec![],
                mappings: vec![],
                path: PathBuf::new(),
                _lock: None,
            },
            Err(_) => return Err(history_error()),
        };
        journal.path = path;
        Ok(journal)
    }

    pub fn save(&self) -> Result<()> {
        let write = || -> std::io::Result<()> {
            if let Some(parent) = self.path.parent() {
                std::fs::create_dir_all(parent)?;
            }
            let temporary = self.path.with_extension(format!("{}.tmp", Uuid::new_v4()));
            let publish = || -> std::io::Result<()> {
                let mut options = std::fs::OpenOptions::new();
                #[cfg(unix)]
                {
                    use std::os::unix::fs::OpenOptionsExt;
                    options.mode(0o600);
                }
                let mut file = options.create_new(true).write(true).open(&temporary)?;
                file.write_all(&serde_json::to_vec(self)?)?;
                file.sync_all()?;
                drop(file);
                std::fs::rename(&temporary, &self.path)
            };
            let result = publish();
            if result.is_err() {
                let _ = std::fs::remove_file(temporary);
            }
            result
        };
        write().map_err(|_| history_error())
    }

    pub fn mapping(&self, target: &T, remote: &str) -> Option<&Path> {
        self.mappings
            .iter()
            .find(|mapping| &mapping.target == target && mapping.remote == remote)
            .map(|mapping| mapping.local.as_path())
    }
}

fn history_error() -> DeskError {
    DeskError::invalid("无法读取或保存文件传输历史")
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};
    #[derive(Clone, Deserialize, Serialize, PartialEq)]
    struct Device(Uuid);
    impl Binding for Device {
        fn folder(path: &Path) -> Result<LocalFolder> {
            LocalFolder::local(path)
        }
    }
    #[test]
    fn reopen_checks_the_original_content_even_if_size_and_mtime_match() {
        struct Fixture(PathBuf);
        impl Drop for Fixture {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        let dir = std::env::temp_dir()
            .canonicalize()
            .unwrap()
            .join(format!("qd-journal-{}", Uuid::new_v4()));
        std::fs::create_dir(&dir).unwrap();
        let _cleanup = Fixture(dir.clone());
        let path = dir.join("report.csv");
        std::fs::write(&path, b"100").unwrap();
        let time = std::fs::metadata(&path).unwrap().modified().unwrap();
        let source = Source {
            folder: dir.clone(),
            name: "report.csv".into(),
            file: Arc::new(Device::folder(&dir).unwrap().source("report.csv").unwrap()),
        };
        let mut store = Journal::<Device>::open_at(&dir).unwrap();
        assert!(Journal::<Device>::open_at(&dir).is_err());
        let entry = Entry::upload(
            Device(Uuid::new_v4()),
            "test".into(),
            &source,
            Some("/files".into()),
            None,
        )
        .unwrap();
        let Payload::Upload { revision } = &entry.payload else {
            unreachable!()
        };
        assert!(
            revision.matches(
                3,
                Some(
                    time.duration_since(SystemTime::UNIX_EPOCH)
                        .unwrap()
                        .as_secs_f64()
                )
            )
        );
        assert!(!revision.matches(3, Some(0.0)));
        store.tasks.push(entry);
        store.save().unwrap();
        assert_eq!(
            std::fs::metadata(&store.path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        drop(store);
        let store = Journal::<Device>::open_at(&dir).unwrap();
        let task = &store.tasks[0];
        assert!(task.source().is_ok());
        std::fs::write(&path, b"200").unwrap();
        std::fs::File::open(&path)
            .unwrap()
            .set_modified(time)
            .unwrap();
        assert!(task.source().is_err());
        std::fs::rename(&path, dir.join("elsewhere")).unwrap();
        symlink(dir.join("elsewhere"), &path).unwrap();
        assert!(task.source().is_err());
    }
}
