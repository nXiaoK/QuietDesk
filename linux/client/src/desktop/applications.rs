use super::*;
use quietdesk_desktop_native::applications::{Action, Menu};

#[repr(C)]
struct Row {
    title: *const c_char,
    detail: *const c_char,
    enabled: i32,
}
#[repr(C)]
pub(super) struct List {
    title: *const c_char,
    subtitle: *const c_char,
    rows: *const Row,
    count: i32,
}

#[derive(Default)]
pub(super) struct Drawer {
    menu: Option<Menu>,
    generation: u64,
    revision: u64,
    text: Vec<CString>,
    rows: Vec<Row>,
}
impl Drawer {
    pub fn refresh(&mut self, view: &mut View, en: bool) -> bool {
        view.applications.expire();
        let catalog = &view.applications;
        if self.generation == view.generation && self.revision == catalog.revision() {
            return false;
        }
        self.generation = view.generation;
        self.revision = catalog.revision();
        self.menu = catalog.visible().then(|| catalog.menu(en));
        self.rows.clear();
        self.text.clear();
        let Some(menu) = &self.menu else {
            return true;
        };
        let mut add = |s: &str| {
            let value = CString::new(s).unwrap_or_default();
            let ptr = value.as_ptr();
            self.text.push(value);
            ptr
        };
        add(&menu.title);
        add(&menu.subtitle);
        for row in &menu.rows {
            self.rows.push(Row {
                title: add(&row.title),
                detail: add(&row.detail),
                enabled: i32::from(row.enabled),
            });
        }
        true
    }
    pub fn with_list<T>(&self, render: impl FnOnce(*const List) -> T) -> T {
        if self.menu.is_none() {
            return render(ptr::null());
        }
        let list = List {
            title: self.text[0].as_ptr(),
            subtitle: self.text[1].as_ptr(),
            rows: self.rows.as_ptr(),
            count: self.rows.len() as i32,
        };
        render(&list)
    }

    pub fn click(&self, view: &mut View, row: i32) -> Option<ViewerCommand> {
        if view.generation != self.generation {
            return None;
        }
        let menu = self.menu.as_ref()?;
        let action = if row < 0 {
            Action::Dismiss
        } else {
            menu.rows
                .get(row as usize)
                .filter(|row| row.enabled)?
                .action
        };
        view.applications.choose(menu.revision, action)
    }

    pub fn toggle(&self, view: &mut View) -> Option<ViewerCommand> {
        if view.applications.visible() {
            self.click(view, -1)
        } else {
            view.applications.show()
        }
    }
}

impl View {
    pub(super) fn input_allowed(&self) -> bool {
        self.can_control
            && !self.controls.watch
            && !self.board.marking
            && !self.controls.paused
            && self.controls.pending.is_none()
            && !self.applications.blocks_input()
            && self.permits(quietdesk_core::session_permissions::SessionPermission::INPUT)
    }
    pub(super) fn application_title(&self, en: bool) -> String {
        if !self.applications.available() {
            return String::new();
        }
        let selection = self.applications.selection();
        let label = if en { "Apps" } else { "应用" };
        let selected = selection
            .map(|s| s.window_title.as_ref().unwrap_or(&s.name).as_str())
            .unwrap_or(label);
        format!(" · {} ▾", clean(selected, 48))
    }
}
