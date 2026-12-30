//! Negotiated application/window selection on a Mac host. Message 79 only travels over control.
use crate::error::{DeskError, Result};
use crate::wire::{Message, MessageKind};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use uuid::Uuid;

const MAX_BYTES: usize = 192 * 1024;

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
#[serde(tag = "operation", rename_all = "camelCase")]
pub enum ApplicationRequest {
    List {
        id: Uuid,
    },
    Dismiss {
        id: Uuid,
    },
    Select {
        id: Uuid,
        #[serde(rename = "applicationID")]
        application: Uuid,
        #[serde(rename = "windowID", skip_serializing_if = "Option::is_none")]
        window: Option<Uuid>,
        #[serde(skip_serializing_if = "Option::is_none")]
        activate: Option<bool>,
    },
    Desktop {
        id: Uuid,
    },
}

impl ApplicationRequest {
    pub fn message(&self) -> Result<Message> {
        Message::json(MessageKind::RemoteApplication, self)
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct ApplicationWindow {
    pub id: Uuid,
    pub title: String,
    #[serde(rename = "requiresRestore", skip_serializing_if = "Option::is_none")]
    pub requires_restore: Option<bool>,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct RemoteApplication {
    pub id: Uuid,
    pub name: String,
    pub key: String,
    pub windows: Vec<ApplicationWindow>,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct ApplicationSelection {
    pub epoch: Uuid,
    pub name: String,
    #[serde(rename = "windowTitle", skip_serializing_if = "Option::is_none")]
    pub window_title: Option<String>,
    pub focused: bool,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
#[serde(tag = "operation", rename_all = "camelCase", deny_unknown_fields)]
pub enum ApplicationResponse {
    Catalog {
        id: Uuid,
        applications: Vec<RemoteApplication>,
    },
    Thumbnail {
        id: Uuid,
        #[serde(rename = "windowID")]
        window: Uuid,
        jpeg: String,
    },
    State {
        id: Option<Uuid>,
        selection: Option<ApplicationSelection>,
    },
    Failure {
        id: Uuid,
        error: String,
    },
}

impl ApplicationResponse {
    pub fn read(message: &Message) -> Result<Self> {
        fn label(text: &str) -> bool {
            text.len() <= 256 && !text.trim().is_empty() && !text.chars().any(char::is_control)
        }
        let invalid = || DeskError::invalid("远程应用消息字段无效");
        if message.kind != MessageKind::RemoteApplication || message.payload.len() > MAX_BYTES {
            return Err(invalid());
        }
        let response: Self = serde_json::from_slice(&message.payload).map_err(|_| invalid())?;
        let valid = match &response {
            Self::Catalog { applications, .. } => {
                let mut ids = HashSet::new();
                applications.len() <= 96
                    && applications.iter().map(|app| app.windows.len()).sum::<usize>() <= 192
                    && applications.iter().all(|app| {
                        label(&app.name)
                            && app.key.len() == 32
                            && app.key.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
                            && ids.insert(app.id)
                            && app.windows.iter().all(|window| label(&window.title) && ids.insert(window.id))
                    })
            }
            Self::Thumbnail { jpeg, .. } => (4..=32 * 1024).contains(&jpeg.len()) && crate::relay::base64_decode(jpeg).is_some_and(|data| !data.is_empty()),
            Self::State { id, selection } => {
                selection.as_ref().map_or(id.is_some(), |value| label(&value.name) && value.window_title.as_deref().is_none_or(label))
            }
            Self::Failure { error, .. } => label(error),
        };
        if valid { Ok(response) } else { Err(invalid()) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn matches_apple_keys_and_rejects_mixed_sources() {
        let id = Uuid::new_v4();
        let app = Uuid::new_v4();
        let window = Uuid::new_v4();
        let message = ApplicationRequest::Select { id, application: app, window: Some(window), activate: None }.message().unwrap();
        assert_eq!(message.read_json::<serde_json::Value>().unwrap(), json!({"operation":"select","id":id,"applicationID":app,"windowID":window}));
        assert!(ApplicationResponse::read(&message).is_err());
        for activate in [true, false] {
            let value = json!({"operation":"select","id":id,"applicationID":app,"activate":activate});
            let request: ApplicationRequest = serde_json::from_value(value.clone()).unwrap();
            assert_eq!(request.message().unwrap().read_json::<serde_json::Value>().unwrap(), value);
        }
        let read = |value| ApplicationResponse::read(&Message::json(MessageKind::RemoteApplication, &value).unwrap());
        let application = json!({"id":app, "name":"示例","key":"a".repeat(32),"windows":[{"id":window,"title":"窗口一"}]});
        let legacy = json!({"operation":"catalog","id":id,"applications":[application]});
        assert_eq!(serde_json::to_value(read(legacy.clone()).unwrap()).unwrap(), legacy);
        let mut minimized = legacy;
        minimized["applications"][0]["windows"][0]["requiresRestore"] = json!(true);
        assert_eq!(serde_json::to_value(read(minimized.clone()).unwrap()).unwrap(), minimized);
        minimized["applications"][0]["windows"][0]["requiresRestore"] = json!("true");
        assert!(read(minimized).is_err());
        assert!(read(json!({"operation":"catalog","id":id,"applications":[application,application]})).is_err());
        assert!(read(json!({"operation":"thumbnail","id":id,"windowID":window,"jpeg":"YQ=="})).is_ok());
        assert!(read(json!({"operation":"thumbnail","id":id,"windowID":window,"jpeg":"a".repeat(32772)})).is_err());
        assert!(read(json!({"operation":"state","id":id})).is_ok());
        assert!(read(json!({"operation":"state"})).is_err());
        assert!(read(json!({"operation":"state","id":id,"applications":[]})).is_err());
        assert!(read(json!({"operation":"failure","id":id,"error":"bad\ntext"})).is_err());
    }
}
