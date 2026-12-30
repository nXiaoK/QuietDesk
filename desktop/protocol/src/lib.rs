//! Local, inherited pipes only. Never serialize model objects or saved credentials.
use serde::{Deserialize, Serialize};
use std::io::{self, BufRead, Write};

mod events;
pub mod files;
pub mod rpc;
pub mod traffic;
pub mod tray;
mod validation;
pub use events::*;

/// A focused local pointer sample. No other request fields or paths travel
/// on the drawing channel. The native owner checks the current board again.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BoardInput {
    pub stroke: Stroke,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Stroke {
    pub token: String,
    pub x: u16,
    pub y: u16,
    pub start: bool,
}

pub const MAX_REQUEST: usize = 8192;
pub const MAX_REPLY: usize = 4 * 1024 * 1024;

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Request {
    pub id: u64,
    pub action: Action,
}

#[derive(Serialize, Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub enum Action {
    Refresh,
    Connect {
        id: String,
        view_only: bool,
    },
    Inspect {
        id: String,
    },
    MoveSaved {
        id: String,
        target: String,
        after: bool,
    },
    Transfer {
        id: String,
    },
    Open {
        page: Page,
    },
    AnswerNavigation {
        id: String,
        accept: bool,
    },
    Dismiss,
    DismissNotice {
        id: String,
    },
    Command {
        scope: String,
        operation: rpc::Operation,
    },
    SetPreference {
        key: Preference,
        value: bool,
    },
    FocusSession {
        id: String,
    },
    EndSession {
        id: String,
    },
}

impl Action {
    pub fn valid(&self) -> bool {
        match self {
            Self::MoveSaved { id, target, .. } => {
                let saved = |s: &str| {
                    s.len() == 38
                        && s.starts_with("s:")
                        && s[2..].bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
                };
                id != target && saved(id) && saved(target)
            }
            Self::AnswerNavigation { id, .. } => {
                id.len() == 36
                    && id.bytes().enumerate().all(|(i, c)| {
                        if matches!(i, 8 | 13 | 18 | 23) {
                            c == b'-'
                        } else {
                            c.is_ascii_hexdigit()
                        }
                    })
            }
            Self::Command { scope, operation } => validation::command(scope, operation),
            Self::Connect { id, .. }
            | Self::Inspect { id }
            | Self::Transfer { id }
            | Self::FocusSession { id }
            | Self::DismissNotice { id }
            | Self::EndSession { id } => {
                !id.is_empty()
                    && id.len() <= 160
                    && id
                        .bytes()
                        .all(|byte| byte.is_ascii_alphanumeric() || b"-_:".contains(&byte))
            }
            _ => true,
        }
    }
}

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Page {
    Devices,
    NewConnection,
    ById,
    Sharing,
    Access,
    Identity,
    Quality,
    Relay,
    Proxy,
    Lines,
    Mappings,
    Benchmark,
    Assistance,
    Account,
    Files,
    Settings,
    Permissions,
    Updates,
    History,
    Wall,
}

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Preference {
    AutoReconnect,
    MediaTcpOnly,
    DefaultViewOnly,
    Diagnostics,
    NetworkHud,
    Clipboard,
    SystemShortcuts,
    CapsLock,
}

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Snapshot {
    pub revision: u64,
    pub platform: Platform,
    pub language: String,
    pub version: String,
    pub build: u32,
    pub computer: String,
    pub account: Option<String>,
    pub signed_in: bool,
    pub devices: Vec<Device>,
    pub sessions: Vec<Session>,
    pub sharing: Sharing,
    pub preferences: Vec<Setting>,
    pub pages: Vec<Page>,
    pub busy: bool,
    pub shortcuts: Option<Shortcuts>,
    pub document: Option<rpc::Document>,
    pub notice: Option<Notice>,
}

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Notice {
    pub id: String,
    pub source: String,
    pub text: String,
}

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(rename_all = "camelCase")]
pub enum Platform {
    Mac,
    Windows,
    Linux,
}

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Device {
    pub id: String,
    pub name: String,
    pub endpoint: String,
    pub platform: Option<String>,
    pub source: Source,
    pub online: Option<bool>,
    pub favorite: bool,
    pub connectable: bool,
    pub files: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub keywords: Vec<String>,
}

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(rename_all = "camelCase")]
pub enum Source {
    Saved,
    Account,
}

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Session {
    pub id: String,
    pub title: String,
    pub status: Option<String>,
}

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Sharing {
    pub active: bool,
    pub working: bool,
    pub port: Option<u16>,
    pub addresses: Vec<String>,
    pub capture: Option<bool>,
    pub control: Option<bool>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub viewers: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt: Option<rpc::VisitPrompt>,
}

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Setting {
    pub key: Preference,
    pub value: bool,
    pub effective: Option<bool>,
}

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Shortcuts {
    pub cycle: String,
    pub connect: String,
    pub files: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub talk_session: Option<String>,
}

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Reply {
    pub id: u64,
    pub state: Option<Snapshot>,
    pub update: Option<Update>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rows: Option<rpc::FileBlock>,
    pub error: Option<rpc::Failure>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Event {
    Ready,
    Focus,
    Blur,
    TalkDown(String),
    TalkUp,
    Close,
    Quit,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Lifecycle {
    pub event: Event,
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(deny_unknown_fields)]
pub struct Navigation {
    pub page: Page,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
pub enum WindowCommand {
    Show,
    Hide,
    Navigate(Navigation),
    RequestQuit,
    Exit,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Control {
    pub window: WindowCommand,
}

pub fn encode<T: Serialize>(value: &T, limit: usize) -> io::Result<Vec<u8>> {
    let mut bytes = serde_json::to_vec(value)?;
    if bytes.len() > limit {
        return Err(io::ErrorKind::InvalidData.into());
    }
    bytes.push(b'\n');
    Ok(bytes)
}

pub fn send<T: Serialize>(writer: &mut impl Write, value: &T, limit: usize) -> io::Result<()> {
    writer.write_all(&encode(value, limit)?)?;
    writer.flush()
}

/// Reject truncation and oversized frames before decoding. read_line alone would grow without bound.
pub fn receive(reader: &mut impl BufRead, limit: usize) -> io::Result<Vec<u8>> {
    let mut frame = Vec::new();
    std::io::Read::take(reader, limit as u64 + 1).read_until(b'\n', &mut frame)?;
    if frame.pop() != Some(b'\n') {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(frame)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn direct(target: &str) -> Action {
        Action::Command {
            scope: "10101010-0000-4444-bbbb-123456789abc".into(),
            operation: rpc::Operation::Dial(rpc::Dial {
                kind: rpc::DialKind::Address,
                target: target.into(),
                port: 5908,
                secret: String::new(),
                view_only: true,
                application_only: false,
                remember: true,
                mode: rpc::LaunchMode::Desktop,
                path: rpc::PathChoice::Direct,
                node: None,
                device: None,
                binding: None,
            }),
        }
    }

    #[test]
    fn a_native_navigation_confirmation_never_supplies_the_destination_or_fields() {
        let swift = br#"{"window":{"navigate":{"page":"files","id":"10101010-0000-4444-bbbb-123456789abc"}}}"#;
        assert!(matches!(
            serde_json::from_slice::<Control>(swift).unwrap().window,
            WindowCommand::Navigate(Navigation {
                page: Page::Files,
                id: Some(_)
            })
        ));
        let reply: Action = serde_json::from_str(r#"{"kind":"answerNavigation","accept":true,"id":"10101010-0000-4444-bbbb-123456789abc"}"#).unwrap();
        assert!(reply.valid());
        assert!(
            !Action::AnswerNavigation {
                id: "expired".into(),
                accept: true
            }
            .valid()
        );
        assert!(
            serde_json::from_str::<Action>(
                r#"{"kind":"answerNavigation","id":"test","accept":true,"page":"history"}"#
            )
            .is_err()
        );
    }

    #[test]
    fn requests_reject_unrecognized_parameters_and_invalid_destinations() {
        for invalid in [
            r#"{"kind":"open","page":"shell"}"#,
            r#"{"kind":"connect","id":"123","viewOnly":false,"code":"unexpected"}"#,
            r#"{"kind":"direct","address":"x","port":65536,"code":"","viewOnly":false}"#,
            r#"{"kind":"setPreference","key":"permissions","value":true}"#,
        ] {
            assert!(serde_json::from_str::<Action>(invalid).is_err());
        }
        for bad in ["", " ", "https://host", "x\nsecond"] {
            assert!(!direct(bad).valid());
        }
        assert!(!Action::Inspect { id: "../1".into() }.valid());
        let id = "s:12345678-1234-1234-1234-123456789abc".to_owned();
        let move_to = |target: &str| {
            Action::MoveSaved {
                id: id.clone(),
                target: target.into(),
                after: true,
            }
            .valid()
        };
        assert!(move_to("s:12345678-1234-1234-1234-123456789def"));
        assert!(!move_to(&id));
        assert!(!move_to("a:12345678-1234-1234-1234-123456789def"));
    }

    #[test]
    fn framing_limits_and_split_messages() {
        assert!(receive(&mut &b"1234\n"[..], 3).is_err());
        assert!(receive(&mut &b"123"[..], 3).is_err());
        let mut input = &b"123\n456\n"[..];
        assert_eq!(receive(&mut input, 3).unwrap(), b"123");
        assert_eq!(receive(&mut input, 3).unwrap(), b"456");
        assert!(receive(&mut input, 3).is_err());
        let action = direct("::1");
        assert!(action.valid());
        let encoded = encode(&Request { id: 1, action }, MAX_REQUEST).unwrap();
        assert!(
            serde_json::from_slice::<Request>(&encoded)
                .unwrap()
                .action
                .valid()
        );
    }
}
