//! Native application and window selection for Windows and Linux.
//! Keep catalog IDs, selection epochs and request correlation out of UI
//! captions. The core revalidates every command against the same catalog.
use quietdesk_core::{
    PairingKey,
    capabilities::{SessionCapabilities, SessionCapability},
    error::Result,
    messages::device_display_name,
    outbound_proxy,
    remote_application::{
        ApplicationRequest as Request, ApplicationResponse as Reply, ApplicationSelection,
        RemoteApplication,
    },
    session_permissions::SessionPermission as Permission,
    tls::{self, SecureStream},
    viewer::{ViewerCommand, read_viewer_hello},
    wire::Message,
};
use std::time::{Duration, Instant};
use tokio::net::TcpStream;
use uuid::Uuid;

#[derive(Clone, Copy, Default)]
pub struct Mode {
    pub view_only: bool,
    pub application_only: bool,
}
impl From<bool> for Mode {
    fn from(view_only: bool) -> Self {
        Self {
            view_only,
            application_only: false,
        }
    }
}

/// App-only is a TLS role, not a hint sent after opening a desktop.
pub async fn direct(host: &str, port: u16, key: &PairingKey) -> Result<(SecureStream, Message)> {
    let tcp = outbound_proxy::connect(
        outbound_proxy::Scope::Direct,
        host,
        port,
        Duration::from_secs(10),
    )
    .await?;
    open(tcp, key, None, true).await
}

pub async fn open(
    tcp: TcpStream,
    key: &PairingKey,
    credential: Option<Uuid>,
    application_only: bool,
) -> Result<(SecureStream, Message)> {
    let mut stream = if application_only {
        tls::connect_application_on(tcp, key, credential).await?
    } else if let Some(id) = credential {
        tls::connect_trusted_on(tcp, id, key).await?
    } else {
        tls::connect_on(tcp, key).await?
    };
    let hello = read_viewer_hello(&mut stream, application_only).await?;
    Ok((stream, hello))
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Action {
    Reload,
    Dismiss,
    Desktop,
    Select {
        application: Uuid,
        window: Option<Uuid>,
    },
}

pub struct Row {
    pub title: String,
    pub detail: String,
    pub enabled: bool,
    pub action: Action,
}
pub struct Menu {
    pub revision: u64,
    pub title: String,
    pub subtitle: String,
    pub rows: Vec<Row>,
}

#[derive(Default)]
pub struct Catalog {
    negotiated: bool,
    only: bool,
    open: bool,
    can_view: bool,
    can_input: bool,
    pending: Option<(Uuid, Instant)>,
    list: Option<Uuid>,
    loaded: bool,
    waiting: bool,
    error: Option<String>,
    revision: u64,
    apps: Vec<RemoteApplication>,
    selection: Option<ApplicationSelection>,
    control: bool,
    view_only: bool,
}
impl Catalog {
    pub fn connected(&mut self, only: bool, control: bool, view_only: bool) {
        *self = Self {
            only,
            control,
            open: only,
            view_only,
            revision: self.revision.wrapping_add(1),
            ..Self::default()
        };
    }
    pub fn capabilities(&mut self, caps: &SessionCapabilities) {
        self.negotiated = caps.supports(SessionCapability::SessionPermissions)
            && caps.supports(SessionCapability::RemoteApplication);
        self.bump();
    }
    pub fn permission(&mut self, grants: Permission) -> Option<ViewerCommand> {
        self.can_view = grants.contains(Permission::VIEW);
        self.can_input = grants.contains(Permission::INPUT);
        self.bump();
        if self.only
            && self.available()
            && self.list.is_none()
            && self.selection.is_none()
            && self.pending.is_none()
        {
            return self.show();
        }
        None
    }
    pub fn input(&mut self, control: bool, view_only: bool) {
        if self.control != control || self.view_only != view_only {
            self.control = control;
            self.view_only = view_only;
            self.bump();
        }
    }
    fn bump(&mut self) {
        self.revision = self.revision.wrapping_add(1);
    }
    pub fn available(&self) -> bool {
        self.negotiated && self.can_view
    }
    pub fn visible(&self) -> bool {
        self.open
    }
    pub fn only(&self) -> bool {
        self.only
    }
    pub fn selection(&self) -> Option<&ApplicationSelection> {
        self.selection.as_ref()
    }
    pub fn required(&self) -> bool {
        self.only && self.selection.is_none()
    }
    pub fn revision(&self) -> u64 {
        self.revision
    }
    pub fn blocks_input(&self) -> bool {
        self.open
            || self.required()
            || self.waiting
            || self.selection.as_ref().is_some_and(|s| !s.focused)
    }
    fn launch(&self) -> bool {
        self.can_input && self.control && !self.view_only
    }
    pub fn expire(&mut self) {
        if self
            .pending
            .is_some_and(|(_, start)| start.elapsed() >= Duration::from_secs(12))
            && !self.loaded
            && !self.waiting
        {
            self.pending = None;
            self.list = None;
            self.error = Some(String::new());
            self.bump();
        }
    }
    pub fn show(&mut self) -> Option<ViewerCommand> {
        if !self.available() || self.pending.is_some() || self.waiting {
            return None;
        }
        self.open = true;
        self.loaded = false;
        self.error = None;
        self.apps.clear();
        let id = Uuid::new_v4();
        self.list = Some(id);
        self.pending = Some((id, Instant::now()));
        self.bump();
        Some(ViewerCommand::RemoteApplication(Request::List { id }))
    }
    pub fn choose(&mut self, revision: u64, choice: Action) -> Option<ViewerCommand> {
        if !self.open || revision != self.revision || !self.available() || self.waiting {
            return None;
        }
        if choice == Action::Dismiss
            && !self.required()
            && self.pending.is_none_or(|p| Some(p.0) == self.list)
        {
            self.open = false;
            self.pending = None;
            self.bump();
            self.apps.clear();
            self.loaded = false;
            return self
                .list
                .take()
                .map(|id| ViewerCommand::RemoteApplication(Request::Dismiss { id }));
        }
        if self.pending.is_some() {
            return None;
        }
        let id = Uuid::new_v4();
        let request = match choice {
            Action::Reload => return self.show(),
            Action::Desktop if !self.only && self.selection.is_some() => Request::Desktop { id },
            Action::Select {
                application,
                window,
            } => {
                let app = self.apps.iter().find(|a| a.id == application)?;
                let needs_input = if let Some(id) = window {
                    app.windows.iter().find(|w| w.id == id)?.requires_restore == Some(true)
                } else {
                    !app.windows.iter().any(|w| w.requires_restore != Some(true))
                };
                if needs_input && !self.launch() {
                    return None;
                }
                Request::Select {
                    id,
                    application,
                    window,
                    activate: Some(self.launch()),
                }
            }
            _ => return None,
        };
        self.pending = Some((id, Instant::now()));
        self.error = None;
        self.bump();
        Some(ViewerCommand::RemoteApplication(request))
    }
    /// Called only after the core has validated the reply and epoch.
    pub fn response(&mut self, reply: &Reply, waiting: bool) {
        match reply {
            Reply::Catalog { id, applications } if Some(*id) == self.list && self.open => {
                self.apps.clone_from(applications);
                self.loaded = true;
                self.pending = None;
            }
            Reply::Failure { id, error } if self.pending.is_some_and(|p| p.0 == *id) => {
                self.pending = None;
                self.error = Some(error.clone());
            }
            Reply::State { id, selection } => {
                if id.is_some() {
                    self.pending = None;
                    self.list = None;
                    self.apps.clear();
                    self.loaded = false;
                }
                self.selection.clone_from(selection);
                self.waiting = waiting;
            }
            _ => return,
        }
        self.bump();
    }
    pub fn ready(&mut self) {
        if self.waiting {
            self.waiting = false;
            self.open = self.required();
            self.error = None;
            self.bump();
        }
    }
    pub fn menu(&self, en: bool) -> Menu {
        let t = |zh: &str, english: &str| {
            if en {
                english.to_owned()
            } else {
                zh.to_owned()
            }
        };
        let title = t("远程应用", "Remote apps");
        let busy = self.pending.is_some() || self.waiting || !self.available();
        let subtitle = if let Some(error) = &self.error {
            if en || error.is_empty() {
                t(
                    "无法完成，请刷新重试。",
                    "Could not complete the request. Refresh and try again.",
                )
            } else {
                error.clone()
            }
        } else if self.waiting {
            t("正在等待新画面…", "Waiting for the new picture…")
        } else if busy {
            t("正在请求应用列表…", "Requesting applications…")
        } else if self.loaded && self.apps.is_empty() {
            t("对端没有已允许的应用。", "No apps have been shared.")
        } else if self.required() {
            t(
                "仅应用 · 请选择应用或窗口",
                "App only · Choose an app or window",
            )
        } else if let Some(v) = &self.selection {
            v.window_title
                .as_deref()
                .map_or_else(|| v.name.clone(), |s| format!("{} · {s}", v.name))
        } else {
            t("请选择应用或窗口", "Choose an app or window")
        };
        let mut rows = vec![];
        if !self.required() {
            rows.push(Row {
                title: t("收起", "Close"),
                detail: String::new(),
                enabled: !self.waiting && self.pending.is_none_or(|v| Some(v.0) == self.list),
                action: Action::Dismiss,
            });
        }
        if !self.only && self.selection.is_some() {
            rows.push(Row {
                title: t("返回完整桌面", "Return to desktop"),
                detail: String::new(),
                enabled: !busy,
                action: Action::Desktop,
            });
        }
        rows.push(Row {
            title: t("刷新列表", "Refresh list"),
            detail: String::new(),
            enabled: !busy,
            action: Action::Reload,
        });
        for app in &self.apps {
            let active = app.windows.iter().any(|w| w.requires_restore != Some(true));
            let application = app.id;
            let detail = if active {
                t("打开应用", "Open app")
            } else if app.windows.is_empty() {
                t("启动应用", "Launch app")
            } else {
                t("恢复窗口", "Restore")
            };
            rows.push(Row {
                title: device_display_name(&app.name),
                detail,
                enabled: !busy && (active || self.launch()),
                action: Action::Select {
                    application,
                    window: None,
                },
            });
            for window in &app.windows {
                let restore = window.requires_restore == Some(true);
                let detail = if restore {
                    t("恢复窗口", "Restore")
                } else {
                    t("单个窗口", "Single window")
                };
                rows.push(Row {
                    title: format!("    {}", device_display_name(&window.title)),
                    detail,
                    enabled: !busy && (!restore || self.launch()),
                    action: Action::Select {
                        application,
                        window: Some(window.id),
                    },
                });
            }
        }
        Menu {
            revision: self.revision,
            title,
            subtitle,
            rows,
        }
    }
}
#[cfg(test)]
mod tests;
