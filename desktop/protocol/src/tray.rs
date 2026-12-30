//! Native menu descriptors. Keep host-only actions out of the WebView RPC.
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Participant {
    pub id: String,
    pub name: String,
    pub controls: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Model {
    pub english: bool,
    pub requested: bool,
    pub sessions: Vec<(String, String)>,
    pub guests: Vec<Participant>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub enum Action {
    Show,
    Sharing,
    Files,
    Share(bool),
    Focus(String),
    Disconnect(String),
    Remove(String),
    Quit,
}

pub enum Item {
    Button(&'static str, Action),
    Group(String, Vec<Item>),
    Separator,
}

impl Model {
    // Titles are already normalized by the host. Never construct commands
    // from labels or from list positions, even for two identical captions.
    pub fn items(&self) -> Vec<Item> {
        use Action::*;
        use Item::*;
        let text = |zh, en| if self.english { en } else { zh };
        let sharing = if self.requested {
            text("停止共享", "Stop sharing")
        } else {
            text("开始共享", "Start sharing")
        };
        let mut menu = vec![
            Button(text("打开工作台", "Open workspace"), Show),
            Separator,
            Button(sharing, Share(!self.requested)),
            Button(text("本机共享", "Sharing"), Sharing),
            Button(text("文件中心", "File center"), Files),
        ];
        if !self.sessions.is_empty() {
            menu.push(Separator);
            for (id, name) in &self.sessions {
                menu.push(Group(
                    format!("{} · {name}", text("会话", "Session")),
                    vec![
                        Button(text("切换到会话", "Show session"), Focus(id.clone())),
                        Button(text("断开会话", "Disconnect"), Disconnect(id.clone())),
                    ],
                ));
            }
        }
        if !self.guests.is_empty() {
            menu.push(Separator);
            for guest in &self.guests {
                let role = if guest.controls {
                    text("正在控制", "Controlling")
                } else {
                    text("正在观看", "Viewing")
                };
                menu.push(Group(
                    format!("{role} · {}", guest.name),
                    vec![
                        Button(text("管理来访设备", "Manage viewers"), Sharing),
                        Button(
                            text("断开来访设备", "Remove viewer"),
                            Remove(guest.id.clone()),
                        ),
                    ],
                ));
            }
        }
        menu.push(Separator);
        menu.push(Button(text("退出 QuietDesk", "Quit QuietDesk"), Quit));
        menu
    }

    /// A menu can outlive its session or a change of sharing state.
    pub fn valid(&self, action: &Action) -> bool {
        match action {
            Action::Share(on) => self.requested != *on,
            Action::Focus(id) | Action::Disconnect(id) => self.sessions.iter().any(|s| &s.0 == id),
            Action::Remove(id) => self.guests.iter().any(|g| &g.id == id),
            _ => true,
        }
    }

    pub fn confirmation(&self, action: &Action) -> Option<&'static str> {
        let prompt = match action {
            Action::Share(false) if !self.guests.is_empty() => (
                "停止共享并断开所有来访设备？",
                "Stop sharing and disconnect all viewers?",
            ),
            Action::Quit
                if self.requested || !self.sessions.is_empty() || !self.guests.is_empty() =>
            {
                (
                    "退出 QuietDesk 将停止共享并断开会话。确定退出？",
                    "Quit QuietDesk, stop sharing and disconnect all sessions?",
                )
            }
            Action::Disconnect(_) => ("断开这个远程会话？", "Disconnect this session?"),
            Action::Remove(_) => ("断开这台来访设备？", "Remove this viewer?"),
            _ => return None,
        };
        Some(if self.english { prompt.1 } else { prompt.0 })
    }
}

#[test]
fn tray_actions_address_stable_ids_and_do_not_invert_again_on_late_click() {
    use Action::*;
    let mut model = Model {
        english: true,
        requested: false,
        sessions: vec![("a".into(), "Desk".into()), ("b".into(), "Desk".into())],
        guests: vec![Participant {
            id: "c".into(),
            name: "Desk".into(),
            controls: true,
        }],
    };
    let items = model.items();
    assert!(matches!(
        items[2],
        Item::Button("Start sharing", Share(true))
    ));
    let Item::Group(_, buttons) = &items[6] else {
        panic!()
    };
    let Item::Button("Disconnect", disconnect) = &buttons[1] else {
        panic!()
    };
    assert_eq!(disconnect, &Disconnect("a".into()));
    assert!(model.valid(disconnect));
    model.sessions.remove(0);
    model.requested = true;
    model.english = false;
    assert!(!model.valid(disconnect));
    assert!(model.valid(&Focus("b".into())));
    assert!(!model.valid(&Remove("b".into())));
    assert!(!model.valid(&Share(true)));
    assert!(model.confirmation(&Share(false)).is_some());
    assert!(model.confirmation(&Quit).is_some());
    assert!(matches!(
        model.items()[2],
        Item::Button("停止共享", Share(false))
    ));
}
