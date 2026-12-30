use quietdesk_workspace_protocol::tray::{Action, Item, Model};
use std::ffi::{CString, c_char, c_void};
use std::ptr::NonNull;

type Menu = *mut c_void;
unsafe extern "C" {
    fn qd_tray_open() -> Menu;
    fn qd_tray_connected(tray: Menu) -> i32;
    fn qd_tray_poll(tray: Menu) -> u64;
    fn qd_tray_begin() -> Menu;
    fn qd_tray_add(tray: Menu, menu: Menu, title: *const c_char, id: u64) -> Menu;
    fn qd_tray_apply(tray: Menu, menu: Menu, sharing: i32);
    fn qd_tray_confirm(
        tray: Menu,
        question: *const c_char,
        cancel: *const c_char,
        accept: *const c_char,
    );
    fn qd_tray_free(tray: Menu);
}

pub(super) enum Event {
    Shutdown,
    Menu(Action),
}

pub(super) struct Tray {
    handle: NonNull<c_void>,
    model: Option<Model>,
    buttons: Vec<(u64, Action)>,
    counter: u64,
    confirming: Option<Action>,
}

impl Tray {
    pub fn open() -> crate::Result<Self> {
        let handle =
            NonNull::new(unsafe { qd_tray_open() }).ok_or("No desktop display available")?;
        Ok(Self {
            handle,
            model: None,
            buttons: vec![],
            counter: 0,
            confirming: None,
        })
    }
    fn fill(&mut self, menu: Menu, items: Vec<Item>) {
        for item in items {
            let (title, id, children) = match item {
                Item::Separator => (None, 0, None),
                Item::Button(title, action) => {
                    self.counter += 1;
                    self.buttons.push((self.counter, action));
                    (Some(title.to_string()), self.counter, None)
                }
                Item::Group(title, items) => (Some(title), 0, Some(items)),
            };
            let name = title.map(|s| CString::new(s.replace('\0', " ")).unwrap());
            let sub = unsafe {
                qd_tray_add(
                    self.handle.as_ptr(),
                    menu,
                    name.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
                    id,
                )
            };
            if let Some(items) = children
                && !sub.is_null()
            {
                self.fill(sub, items);
            }
        }
    }

    pub fn update(&mut self, model: Model) {
        if self.model.as_ref() == Some(&model) {
            return;
        }
        self.buttons.clear();
        let menu = unsafe { qd_tray_begin() };
        self.fill(menu, model.items());
        unsafe { qd_tray_apply(self.handle.as_ptr(), menu, i32::from(model.requested)) };
        self.model = Some(model);
    }

    pub fn available(&self) -> bool {
        unsafe { qd_tray_connected(self.handle.as_ptr()) != 0 }
    }

    pub fn poll(&mut self) -> Option<Event> {
        let chosen = unsafe { qd_tray_poll(self.handle.as_ptr()) };
        if chosen == u64::MAX {
            return Some(Event::Shutdown);
        }
        if chosen == u64::MAX - 1 || chosen == u64::MAX - 2 {
            let action = self.confirming.take()?;
            return (chosen == u64::MAX - 1).then_some(Event::Menu(action));
        }
        let action = self.buttons.iter().find(|pair| pair.0 == chosen)?.1.clone();
        let model = self.model.as_ref()?;
        if let Some(question) = model.confirmation(&action) {
            self.confirm(question, model.english, action);
            return None;
        }
        Some(Event::Menu(action))
    }

    pub fn confirm(&mut self, prompt: &str, en: bool, action: Action) {
        if self.confirming.is_some() {
            return;
        }
        let Ok(prompt) = CString::new(prompt) else {
            return;
        };
        let (cancel, yes) = if en {
            (c"Cancel", c"Confirm")
        } else {
            (c"取消", c"确认")
        };
        self.confirming = Some(action);
        unsafe {
            qd_tray_confirm(
                self.handle.as_ptr(),
                prompt.as_ptr(),
                cancel.as_ptr(),
                yes.as_ptr(),
            )
        }
    }
}

impl Drop for Tray {
    fn drop(&mut self) {
        unsafe { qd_tray_free(self.handle.as_ptr()) }
    }
}
