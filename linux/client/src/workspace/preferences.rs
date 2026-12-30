use super::*;
use serde::{Deserialize, Serialize};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

#[derive(Serialize, Deserialize, Clone)]
#[serde(default)]
pub(super) struct Preferences {
    pub language: String,
    pub retry: bool,
    pub auto_share: bool,
    pub minimize: bool,
    pub bonjour: bool,
    pub prevent_sleep: bool,
    pub watch: bool,
    pub port: u16,
    pub control: bool,
    pub bind: std::net::IpAddr,
    pub session_mic: bool,
    pub quality: Option<rpc::QualityPrefs>,
    pub keys: [Option<rpc::Chord>; 3],
}

fn shortcut(key: u16) -> Option<rpc::Chord> {
    Some(rpc::Chord {
        key,
        ctrl: true,
        alt: false,
        shift: false,
        meta: false,
    })
}

impl Default for Preferences {
    fn default() -> Self {
        Self {
            language: String::new(),
            retry: true,
            auto_share: false,
            minimize: false,
            bonjour: false,
            prevent_sleep: false,
            watch: false,
            port: 5908,
            control: true,
            bind: std::net::Ipv4Addr::UNSPECIFIED.into(),
            session_mic: false,
            quality: None,
            keys: [shortcut(9), shortcut(13), shortcut(84)],
        }
    }
}

const KEYS: [&str; 3] = ["cycle", "connect", "files"];

fn label(chord: &rpc::Chord) -> Option<String> {
    if chord.meta
        || chord.key == 119
        || (chord.ctrl && chord.alt && chord.key == 27)
        || (!(112..=123).contains(&chord.key) && !chord.ctrl && !chord.alt)
    {
        return None;
    }
    let key = match chord.key {
        48..=57 | 65..=90 => char::from_u32(chord.key.into())?.to_string(),
        112..=123 => format!("F{}", chord.key - 111),
        key => match key {
            9 => "Tab",
            13 => "Enter",
            27 => "Esc",
            32 => "Space",
            33 => "PgUp",
            34 => "PgDn",
            35 => "End",
            36 => "Home",
            37 => "Left",
            38 => "Up",
            39 => "Right",
            40 => "Down",
            45 => "Ins",
            46 => "Del",
            _ => return None,
        }
        .to_string(),
    };
    Some(format!(
        "{}{}{}{}",
        if chord.ctrl { "Ctrl+" } else { "" },
        if chord.alt { "Alt+" } else { "" },
        if chord.shift { "Shift+" } else { "" },
        key
    ))
}

pub(super) fn downloads() -> crate::Result<PathBuf> {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or("HOME missing")?;
    let dir = home.join("Downloads");
    fs::create_dir_all(&dir)?;
    Ok(dir)
}

impl Preferences {
    pub fn english(&self) -> bool {
        if !self.language.is_empty() {
            return self.language == "en";
        }
        !["LC_ALL", "LC_MESSAGES", "LANG"]
            .into_iter()
            .find_map(|name| std::env::var(name).ok().filter(|s| !s.is_empty()))
            .is_some_and(|value| value.to_ascii_lowercase().starts_with("zh"))
    }

    pub fn load(dir: &Path) -> crate::Result<Self> {
        let p = dir.join("workspace.json");
        let file = match File::open(p) {
            Ok(file) => file,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(e) => return Err(e.into()),
        };
        let settings: Self = serde_json::from_reader(file.take(256 * 1024))?;
        if settings.port == 0
            || settings
                .quality
                .as_ref()
                .is_some_and(|q| quality::parse(q, false).is_err())
            || settings.keys.iter().flatten().any(|c| label(c).is_none())
        {
            return Err("Invalid stored preferences".into());
        }
        Ok(settings)
    }

    pub fn save(&self, dir: &Path) -> crate::Result<()> {
        let temp = dir.join(format!("workspace-{}.tmp", Uuid::new_v4()));
        let mut writer = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&temp)?;
        let mut save = || -> crate::Result<()> {
            writer.write_all(&serde_json::to_vec(self)?)?;
            writer.sync_all()?;
            fs::rename(&temp, dir.join("workspace.json"))?;
            Ok(())
        };
        let result = save();
        if result.is_err() {
            let _ = fs::remove_file(temp);
        }
        result
    }

    pub fn shortcuts(&self) -> wire::Shortcuts {
        let text = |i: usize| self.keys[i].as_ref().and_then(label).unwrap_or_default();
        wire::Shortcuts {
            cycle: text(0),
            connect: text(1),
            files: text(2),
            talk_session: None,
        }
    }

    pub fn view(&self) -> rpc::SettingsState {
        let names = if self.english() {
            [
                "Select next device",
                "Connect to selected device",
                "Open file center",
            ]
        } else {
            ["切换到下一台设备", "连接所选设备", "打开文件中心"]
        };
        let bindings = KEYS
            .iter()
            .enumerate()
            .map(|(i, id)| rpc::Binding {
                id: id.to_string(),
                name: names[i].into(),
                chord: self.keys[i].clone(),
                display: self.keys[i].as_ref().and_then(label),
            })
            .collect();
        rpc::SettingsState {
            language: Some(self.language.clone()),
            bindings,
            can_clear: true,
            mac: None,
            pc: None,
            qualities: vec![],
            exceptions: vec![],
            exception_limit: 0,
            sessions: vec![],
            privacy: None,
        }
    }

    pub fn change(&mut self, op: rpc::Operation) -> Result<(), Failure> {
        match op {
            rpc::Operation::SetLanguage(v) if matches!(v.id.as_str(), "" | "zh-CN" | "en") => {
                self.language = v.id
            }
            rpc::Operation::ResetShortcuts => self.keys = Self::default().keys,
            rpc::Operation::AssignShortcut(change) => {
                let i = KEYS.iter().position(|id| *id == change.id).ok_or("stale")?;
                if let Some(chord) = &change.chord {
                    if label(chord).is_none() {
                        return Err(Failure::field(
                            "chord",
                            if self.english() {
                                "This combination is reserved or unavailable."
                            } else {
                                "该组合键已保留或不可用。"
                            },
                        ));
                    }
                    if self
                        .keys
                        .iter()
                        .enumerate()
                        .any(|(index, binding)| index != i && binding.as_ref() == Some(chord))
                    {
                        return Err(Failure::field(
                            "chord",
                            if self.english() {
                                "This shortcut is already assigned."
                            } else {
                                "该组合键已被使用。"
                            },
                        ));
                    }
                }
                self.keys[i] = change.chord;
            }
            _ => return Err("stale".into()),
        }
        Ok(())
    }
}

#[test]
fn shortcuts_are_persistent_and_invalid_assignments_leave_defaults_intact() {
    let dir = std::env::temp_dir().join(Uuid::new_v4().to_string());
    fs::create_dir(&dir).unwrap();
    let mut p = Preferences::load(&dir).unwrap();
    let assign = |key| {
        rpc::Operation::AssignShortcut(rpc::ShortcutChange {
            id: "files".into(),
            chord: shortcut(key),
        })
    };
    assert!(p.change(assign(119)).is_err());
    assert!(p.change(assign(13)).is_err());
    assert_eq!(p.shortcuts().files, "Ctrl+T");
    assert!(p.change(assign(75)).is_ok());
    p.save(&dir).unwrap();
    assert_eq!(Preferences::load(&dir).unwrap().shortcuts().files, "Ctrl+K");
    fs::remove_file(dir.join("workspace.json")).unwrap();
    fs::remove_dir(dir).unwrap();
}
