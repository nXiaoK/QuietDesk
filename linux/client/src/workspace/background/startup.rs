use super::*;
use std::io::{self, Read, Write};
use std::os::unix::fs::OpenOptionsExt;

const ENTRY: &str = "[Desktop Entry]\nType=Application\nName=QuietDesk\nExec=/usr/bin/quietdesk workbench --login\nIcon=quietdesk\nTerminal=false\nX-GNOME-Autostart-enabled=true\n";

#[derive(Default, PartialEq, Eq)]
pub(super) enum Login {
    #[default]
    Disabled,
    Enabled,
    External,
}
fn path() -> Option<PathBuf> {
    if std::env::current_exe().ok()?.as_os_str() != "/usr/bin/quietdesk" {
        return None;
    }
    let config = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| {
            std::env::var_os("HOME")
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
                .map(|p| p.join(".config"))
        })?;
    Some(config.join("autostart/quietdesk-workspace.desktop"))
}

impl Login {
    fn at(path: &std::path::Path) -> Self {
        let mut data = Vec::new();
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path);
        match file {
            Err(e) if e.kind() == io::ErrorKind::NotFound => Self::Disabled,
            Ok(f) if f.metadata().is_ok_and(|m| m.is_file()) => {
                if f.take(8192).read_to_end(&mut data).is_ok() && data == ENTRY.as_bytes() {
                    Self::Enabled
                } else {
                    Self::External
                }
            }
            _ => Self::External,
        }
    }
    pub fn current() -> Self {
        path().as_deref().map(Self::at).unwrap_or(Self::External)
    }
    pub fn set(enabled: bool) -> io::Result<()> {
        Self::save(&path().ok_or(io::ErrorKind::PermissionDenied)?, enabled)
    }
    fn save(path: &std::path::Path, enabled: bool) -> io::Result<()> {
        match (Self::at(path), enabled) {
            (Self::External, _) => Err(io::ErrorKind::PermissionDenied.into()),
            (Self::Enabled, false) => fs::remove_file(path),
            (Self::Disabled, true) => {
                let parent = path.parent().ok_or(io::ErrorKind::InvalidInput)?;
                DirBuilder::new()
                    .recursive(true)
                    .mode(0o700)
                    .create(parent)?;
                let temp = parent.join(token());
                let mut file = OpenOptions::new()
                    .create_new(true)
                    .write(true)
                    .mode(0o600)
                    .open(&temp)?;
                let result = file
                    .write_all(ENTRY.as_bytes())
                    .and_then(|_| file.sync_all())
                    .and_then(|_| fs::hard_link(&temp, path));
                let _ = fs::remove_file(temp);
                result
            }
            _ => Ok(()),
        }
    }
}

#[test]
fn only_the_application_owned_entry_can_be_changed() {
    let root = std::env::temp_dir().join(token());
    let item = root.join("test.desktop");
    assert!(Login::at(&item) == Login::Disabled);
    Login::save(&item, true).unwrap();
    assert!(Login::at(&item) == Login::Enabled);
    Login::save(&item, false).unwrap();
    assert!(!item.exists());
    let other = root.join("other");
    fs::write(&other, "external").unwrap();
    std::os::unix::fs::symlink(&other, &item).unwrap();
    assert!(Login::save(&item, true).is_err() && Login::save(&item, false).is_err());
    assert!(item.is_symlink());
    assert_eq!(fs::read_to_string(&other).unwrap(), "external");
    assert!(Login::save(&other, true).is_err() && Login::save(&other, false).is_err());
    fs::remove_dir_all(root).unwrap();
}
