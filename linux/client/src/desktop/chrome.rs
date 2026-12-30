//! The SDL window uses one layout for painting and hit testing, including
//! full screen. The renderer caches layers; no pointers survive a paint call.
use super::*;
use quietdesk_core::session_permissions::SessionPermission as Grant;
use quietdesk_desktop_native::session::{
    Summary,
    protection::{Effect, Shield},
};
pub(super) use state::Controls;
use state::QUALITIES;
mod drawer;
use super::tools::{Editor, Tool};
use drawer::Tab;
mod menus;
mod paint;
mod state;

const HEADER: i32 = 50;
const SIDEBAR: i32 = 380;
const INK: i32 = 0x1c293e;
const MUTED: i32 = 0x546479;
const BLUE: i32 = 0x155ab7;
const TINT: i32 = 0xe3efff;
const WARNING: i32 = 0x9b4c0b;
const WHITE: i32 = 0xffffff;
const BAR: i32 = 0xf3f6fa;
const LINE: i32 = 0xd8e0eb;
const CENTER: i32 = 1;
const BOLD: i32 = 2;
const SMALL: i32 = 4;
const TITLE: i32 = 8;
const TWO: i32 = 16;
const ROUND: i32 = 32;
const END: i32 = 64;
const MIDDLE: i32 = 256;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Panel {
    Security,
    Displays,
    Route,
    Sound,
    Quality,
    Tools,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Action {
    Nothing,
    Dismiss,
    Toggle(Panel),
    Shortcut(i32),
    FullScreen,
    PinToolbar,
    Capture(capture::Operation),
    Tab(Tab),
    Edit(Editor),
    Tool(Tool),
    Protect(Effect),
    Lock,
    Workspace { mapping: bool },
    Mark,
    ClearMarks,
    OpenRoute,
    LoadRelays,
    CancelRelay,
    SelectRelay([u8; 25]),
    Watch,
    SwitchInput,
    Display(u32, u64),
    Quality(usize),
}
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
#[repr(C)]
struct Rect(i32, i32, i32, i32);
impl Rect {
    fn contains(self, x: i32, y: i32) -> bool {
        (self.0..self.0 + self.2).contains(&x) && (self.1..self.1 + self.3).contains(&y)
    }
}

#[repr(C)]
pub(super) struct RawCell {
    rect: Rect,
    fill: i32,
    ink: i32,
    icon: i32,
    style: i32,
    label: *const c_char,
}
#[derive(PartialEq, Eq)]
struct Cell {
    rect: Rect,
    fill: i32,
    ink: i32,
    icon: i32,
    style: i32,
    label: CString,
    action: Action,
}
impl Cell {
    fn new(rect: Rect, label: &str) -> Self {
        Self {
            rect,
            label: CString::new(label).unwrap_or_default(),
            fill: 0,
            ink: INK,
            icon: 0,
            style: 0,
            action: Action::Nothing,
        }
    }
    fn style(mut self, flags: i32) -> Self {
        self.style = flags;
        self
    }
    fn fill(mut self, value: i32) -> Self {
        self.fill = value;
        self
    }
    fn ink(mut self, value: i32) -> Self {
        self.ink = value;
        self
    }
    fn icon(mut self, id: i32) -> Self {
        self.icon = id;
        self
    }
    fn action(mut self, action: Action) -> Self {
        self.action = action;
        self
    }
    fn raw(&self) -> RawCell {
        RawCell {
            rect: self.rect,
            fill: self.fill,
            ink: self.ink,
            icon: self.icon,
            style: self.style,
            label: self.label.as_ptr(),
        }
    }
}

#[derive(Default)]
struct Scene {
    layers: [Vec<Cell>; 4],
    sidebar: i32,
    keyboard: Vec<Action>,
}
impl Scene {
    fn add(&mut self, layer: usize, c: Cell) {
        if c.rect.2 > 0 && c.rect.3 > 0 {
            self.layers[layer].push(c)
        }
    }
    fn hit(&self, x: i32, y: i32) -> Action {
        self.layers
            .iter()
            .rev()
            .flat_map(|v| v.iter().rev())
            .find(|c| c.rect.contains(x, y))
            .map_or(Action::Dismiss, |c| c.action)
    }
}

pub(super) struct Device<'a> {
    pub video: &'a str,
    pub audio: Option<&'a str>,
    pub actual: bool,
    pub full: bool,
}

#[derive(Default)]
pub(super) struct Chrome {
    generation: u64,
    panel: Option<Panel>,
    tab: Tab,
    edit: Option<Editor>,
    history: usize,
    messages: drawer::Messages,
    first: usize,
    cursor: Option<usize>,
    size: (i32, i32),
    scene: Scene,
    update: Option<Instant>,
    force: bool,
    pub full: bool,
    pub flags: i32,
    pub pinned: bool,
}
impl Chrome {
    pub fn showing(&self) -> bool {
        self.panel.is_some()
    }
    pub fn sidebar(&self) -> i32 {
        self.scene.sidebar
    }
    pub fn invalidate(&mut self) {
        self.update = None
    }
    pub fn resized(&mut self) {
        self.force = true;
        self.invalidate()
    }
    fn open(&mut self, panel: Option<Panel>) {
        self.panel = panel;
        self.edit = None;
        self.history = 0;
        self.messages = Default::default();
        self.cursor = None;
        self.first = 0;
        self.invalidate();
    }
    pub fn close(&mut self) {
        self.open(None)
    }
    pub fn activate(&mut self, action: Action) -> Action {
        if let Action::Tab(tab) = action {
            self.tab = tab;
            self.open(Some(Panel::Tools));
            Action::Nothing
        } else if let Action::Edit(editor) = action {
            self.edit = Some(editor);
            self.cursor = None;
            self.invalidate();
            Action::Nothing
        } else if let Action::Toggle(next) = action {
            self.open((self.panel != Some(next)).then_some(next));
            if self.panel == Some(Panel::Route) {
                Action::OpenRoute
            } else {
                Action::Nothing
            }
        } else {
            if !matches!(
                action,
                Action::Nothing
                    | Action::Capture(_)
                    | Action::Tool(_)
                    | Action::LoadRelays
                    | Action::CancelRelay
                    | Action::SelectRelay(_)
            ) {
                self.close()
            }
            action
        }
    }
    pub fn event(&mut self, event: &Event) -> Action {
        let mut action = Action::Nothing;
        if event.kind == 13 {
            action = self.scene.hit(event.x, event.y);
        } else if event.kind == 14 {
            let count = self.scene.keyboard.len();
            match event.code {
                5 | 6 if self.panel == Some(Panel::Tools) => {
                    action = Action::Tab(self.tab.adjacent(event.code == 6))
                }
                7 | 8 if self.panel == Some(Panel::Tools) && self.tab == Tab::Chat => {
                    self.history = if event.code == 7 {
                        self.history.saturating_add(3)
                    } else {
                        self.history.saturating_sub(3)
                    };
                }
                1 | 2 | 7 | 8 if count > 0 => {
                    self.cursor = Some(match (self.cursor, event.code) {
                        (Some(i), 1 | 7) => i.saturating_sub(1),
                        (None, 1 | 7) => count - 1,
                        (Some(i), _) => (i + 1).min(count - 1),
                        _ => 0,
                    });
                }
                3 => {
                    if let Some(&a) = self.cursor.and_then(|i| self.scene.keyboard.get(i)) {
                        action = a
                    }
                }
                4 if self.panel == Some(Panel::Quality) => action = Action::Toggle(Panel::Sound),
                4 => action = Action::Dismiss,
                _ => {}
            }
        }
        self.invalidate();
        self.activate(action)
    }

    pub fn update(
        &mut self,
        window: *mut c_void,
        shared: &Shared,
        video: &str,
        audio: Option<&str>,
        actual: bool,
    ) -> CoreResult<bool> {
        let now = Instant::now();
        if self.update.is_some_and(|next| now < next) {
            return Ok(false);
        }
        self.update = Some(now + Duration::from_millis(75));
        let (mut w, mut h) = (0, 0);
        unsafe { qd_size(window, &mut w, &mut h) };
        if w < 1 || h < 1 {
            return Ok(false);
        }
        let device = Device {
            video,
            audio,
            actual,
            full: self.full,
        };
        let mut view = shared.lock().unwrap();
        if view.generation != self.generation
            || view.applications.visible()
            || !view.connected && self.panel != Some(Panel::Sound)
        {
            if self.panel.is_some() {
                self.close();
            }
            self.generation = view.generation;
        }
        if self.edit != Some(Editor::Typing) && !view.tools.text.is_empty() && !view.tools.typing {
            view.tools.text.clear();
        }
        if self.panel == Some(Panel::Tools) {
            if self.tab == Tab::Chat {
                if view.tools.chat.lines.is_empty() {
                    self.messages = Default::default();
                }
                view.tools.chat.unread = false
            }
            if self.edit.is_some_and(|e| !view.can_edit(e)) {
                self.edit = None;
            }
        }
        let scene = self.compose(&view, &device, w, h);
        drop(view);
        let mut dirty = self.scene.sidebar != scene.sidebar;
        for (i, layer) in scene.layers.iter().enumerate() {
            if self.force || self.size != (w, h) || self.scene.layers[i] != *layer {
                let cells: Vec<_> = layer.iter().map(Cell::raw).collect();
                // CString buffers in scene remain valid until this synchronous call returns.
                if unsafe { qd_sheet(window, i as i32, cells.as_ptr(), cells.len() as i32) } < 0 {
                    return Err(error());
                }
                dirty = true;
            }
        }
        self.force = false;
        self.scene = scene;
        self.size = (w, h);
        Ok(dirty)
    }
}
#[cfg(test)]
mod tests;
