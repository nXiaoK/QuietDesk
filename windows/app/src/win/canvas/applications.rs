//! Child controls stay on the canvas thread. Peers supply captions and IDs,
//! never command numbers. A selection is tied to its rendered list revision.
use super::*;
use quietdesk_core::capabilities::SessionCapabilities;
use quietdesk_core::remote_application::ApplicationResponse;
use quietdesk_core::viewer::CollaborationCommand;
use quietdesk_desktop_native::applications::{Action, Catalog, Menu};

pub(super) enum Event {
    Negotiated(SessionCapabilities),
    Reply(ApplicationResponse, bool),
    Ready,
}

const APP_LIST: usize = 146;
const APP_OPEN: usize = 147;
type Picture = (MediaStreamId, i64, i64);

pub(super) struct Picker {
    pub catalog: Catalog,
    rebind: bool,
    presented: Option<Picture>,
    revision: u64,
    menu: Option<Menu>,
    title: HWND,
    subtitle: HWND,
    list: HWND,
    open: HWND,
}

impl Picker {
    pub unsafe fn new(window: HWND, instance: HINSTANCE) -> windows::core::Result<Self> {
        unsafe {
            let control = |class, title, id, style| {
                CreateWindowExW(WINDOW_EX_STYLE(0), class, title, WS_CHILD | style, 0, 0, 0, 0, Some(window), Some(HMENU(id as _)), Some(instance), None)
            };
            let label = WINDOW_STYLE(0x0201 | 0x4000 | 0x0080);
            Ok(Self {
                catalog: Catalog::default(),
                rebind: false,
                presented: None,
                revision: 0,
                menu: None,
                title: control(w!("STATIC"), w!(""), 0, label)?,
                subtitle: control(w!("STATIC"), w!(""), 0, label)?,
                list: control(w!("LISTBOX"), w!(""), APP_LIST, WS_VSCROLL | WS_TABSTOP | WINDOW_STYLE((LBS_NOTIFY | LBS_NOINTEGRALHEIGHT) as u32))?,
                open: control(w!("BUTTON"), w!(""), APP_OPEN, WS_TABSTOP)?,
            })
        }
    }

    pub fn bound(&self) -> bool {
        self.rebind || self.catalog.only() || self.catalog.selection().is_some()
    }
    pub fn reset(&mut self) {
        self.rebind = false;
        self.presented = None;
        self.catalog.connected(false, false, false);
    }
    pub fn command(&self, id: usize, code: usize) -> bool {
        self.menu.is_some() && (id == APP_LIST && code == LBN_DBLCLK as usize || id == APP_OPEN && code == BN_CLICKED as usize)
    }
    pub fn focused(&self, window: HWND) -> bool {
        window == self.list || window == self.open
    }
    pub fn layout(&self, viewport: RECT, chrome: &Chrome) {
        if self.menu.is_none() {
            return;
        }
        let area = chrome.drawer.app_area.get();
        let viewport = if area.right > area.left { area } else { viewport };
        let px = |n| chrome.theme.scale(n);
        let width = px(380).min((viewport.right - viewport.left).max(0));
        let x = viewport.right - width;
        let list_height = (viewport.bottom - viewport.top - px(112)).max(0);
        let mut y = viewport.top;
        for (child, height, role) in [
            (self.title, px(36), FontRole::SectionTitle),
            (self.subtitle, px(34), FontRole::Small),
            (self.list, list_height, FontRole::Body),
            (self.open, px(42), FontRole::Body),
        ] {
            unsafe {
                SendMessageW(child, WM_SETFONT, Some(WPARAM(chrome.theme.font(role).0 as usize)), Some(LPARAM(1)));
                let _ = SetWindowPos(child, Some(HWND_TOP), x, y, width, height, SWP_NOACTIVATE | SWP_SHOWWINDOW);
            }
            y += height;
        }
    }
    fn refresh(&mut self, parent: HWND, viewport: RECT, chrome: &Chrome) -> bool {
        if self.revision == self.catalog.revision() {
            return false;
        }
        self.revision = self.catalog.revision();
        let opening = self.menu.is_none();
        let en = super::super::localization::english();
        self.menu = self.catalog.visible().then(|| self.catalog.menu(en));
        unsafe {
            SendMessageW(self.list, LB_RESETCONTENT, None, None);
            let Some(menu) = &self.menu else {
                if self.focused(GetFocus()) {
                    if chrome.drawer.active.get().is_some() {
                        chrome.focus_drawer_button_force();
                    } else {
                        let _ = SetFocus(Some(parent));
                    }
                }
                for child in [self.title, self.subtitle, self.list, self.open] {
                    let _ = ShowWindow(child, SW_HIDE);
                }
                return !opening;
            };
            let _ = SetWindowTextW(self.title, PCWSTR(wide(&menu.title).as_ptr()));
            let _ = SetWindowTextW(self.subtitle, PCWSTR(wide(&menu.subtitle).as_ptr()));
            let _ = SetWindowTextW(self.open, if en { w!("Select   ↵") } else { w!("选择   ↵") });
            for (index, row) in menu.rows.iter().enumerate() {
                let mut label = row.title.clone();
                if !row.detail.is_empty() {
                    label.push_str("    ·    ");
                    label.push_str(&row.detail);
                }
                if !row.enabled {
                    label.push_str(if en { "   (Unavailable)" } else { "   (不可用)" });
                }
                if SendMessageW(self.list, LB_ADDSTRING, None, Some(LPARAM(wide(&label).as_ptr() as isize))).0 != index as isize {
                    // Do not let a partial list remap the selected ID.
                    SendMessageW(self.list, LB_RESETCONTENT, None, None);
                    break;
                }
            }
            let selected =
                menu.rows.iter().position(|r| r.enabled && matches!(r.action, Action::Select { .. })).or_else(|| menu.rows.iter().position(|r| r.enabled));
            if let Some(index) = selected {
                SendMessageW(self.list, LB_SETCURSEL, Some(WPARAM(index)), None);
            }
            let _ = EnableWindow(self.open, selected.is_some());
            self.layout(viewport, chrome);
            if opening && GetForegroundWindow() == parent {
                let _ = SetFocus(Some(self.list));
            }
        }
        true
    }

    fn choose(&mut self, dismiss: bool) -> Option<ViewerCommand> {
        let menu = self.menu.as_ref()?;
        let action = if dismiss {
            Action::Dismiss
        } else {
            let index = unsafe { SendMessageW(self.list, LB_GETCURSEL, None, None).0 };
            menu.rows.get(usize::try_from(index).ok()?).filter(|r| r.enabled)?.action
        };
        self.catalog.choose(menu.revision, action)
    }
}

impl Canvas {
    pub(super) fn declare_picture(&mut self, frame: Option<Picture>) {
        if self.apps.presented != frame && self.connected && self.current_generation() {
            self.apps.presented = frame;
            self.send(ViewerCommand::Collaboration(CollaborationCommand::Presented(frame)));
        }
    }

    pub(super) fn application_event(&mut self, event: Event) {
        match event {
            Event::Negotiated(caps) => {
                if caps.supports(quietdesk_core::capabilities::SessionCapability::IndependentAnnotations) {
                    self.annotations.independent()
                }
                self.apps.catalog.capabilities(&caps)
            }
            Event::Reply(reply, waiting) => {
                self.apps.catalog.response(&reply, waiting);
                if waiting && matches!(reply, ApplicationResponse::State { .. }) {
                    unsafe {
                        self.release();
                    }
                    self.apps.rebind = true;
                    self.discard_picture();
                    self.annotation_canvas = None;
                    self.bound_canvas_size = None;
                    self.annotations.clear();
                    request_paint(self.window);
                }
            }
            Event::Ready => {
                self.apps.rebind = false;
                self.apps.catalog.ready();
                request_paint(self.window);
            }
        }
        self.refresh_applications();
    }
    pub(super) fn refresh_applications(&mut self) {
        self.apps.catalog.input(self.can_control && !self.handoff_withdrawn, self.view_only);
        if self.chrome.drawer.applications(self.apps.catalog.visible(), self.apps.catalog.required(), self.apps.catalog.only()) {
            unsafe {
                self.layout_chrome();
            }
            request_paint(self.window);
        }
        if self.apps.catalog.visible() && self.owns_input() {
            unsafe { self.release() };
        }
        if let Some(viewport) = self.viewport()
            && self.apps.refresh(self.window, viewport, &self.chrome)
        {
            request_paint(self.window);
        }
    }
    pub(super) fn apply_application_request(&mut self, request: Option<ViewerCommand>) {
        if let Some(request) = request
            && self.connected
            && !self.closing
            && self.current_generation()
        {
            unsafe { self.release() };
            self.send(request);
        }
        self.refresh_applications();
    }
    pub(super) fn choose_application(&mut self, dismiss: bool) {
        if !self.connected || self.closing || !self.current_generation() {
            return;
        }
        let request = self.apps.choose(dismiss);
        self.apply_application_request(request);
    }
    pub(super) fn toggle_applications(&mut self) {
        if self.apps.catalog.visible() {
            self.choose_application(true);
        } else if self.connected && !self.closing && self.current_generation() {
            let request = self.apps.catalog.show();
            self.apply_application_request(request);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::capabilities::SessionCapability;
    use quietdesk_core::remote_application::{ApplicationRequest, ApplicationWindow, RemoteApplication};
    use uuid::Uuid;

    #[test]
    #[ignore = "requires an isolated Windows desktop"]
    fn picker_maps_native_selections_and_drops_stale_choices() {
        unsafe {
            let instance = HINSTANCE::from(GetModuleHandleW(None).unwrap());
            let parent = CreateWindowExW(
                WINDOW_EX_STYLE(0),
                w!("STATIC"),
                w!("QuietDesk · synthetic picker"),
                WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
                10,
                10,
                960,
                560,
                None,
                None,
                Some(instance),
                None,
            )
            .unwrap();
            let chrome = Chrome::new(parent, instance, 96, true).unwrap();
            let mut picker = Picker::new(parent, instance).unwrap();
            let caps = [SessionCapability::SessionPermissions, SessionCapability::RemoteApplication, SessionCapability::ApplicationOnly];
            let mut guest = SessionCapabilities::viewer(true, &caps);
            let mut host = SessionCapabilities::host(true, &caps);
            let reply = host.receive(&guest.initial_offer().unwrap().payload).unwrap().unwrap();
            guest.receive(&reply.payload).unwrap();
            picker.catalog.connected(true, true, true);
            picker.catalog.capabilities(&guest);
            let Some(ViewerCommand::RemoteApplication(ApplicationRequest::List { id })) =
                picker.catalog.permission(SessionPermission::VIEW | SessionPermission::INPUT)
            else {
                panic!()
            };
            let app = Uuid::new_v4();
            let target = Uuid::new_v4();
            picker.catalog.response(
                &ApplicationResponse::Catalog {
                    id,
                    applications: vec![RemoteApplication {
                        id: app,
                        name: "Notes".into(),
                        key: "a".repeat(32),
                        windows: vec![
                            ApplicationWindow { id: target, title: "文档".into(), requires_restore: None },
                            ApplicationWindow { id: Uuid::new_v4(), title: "Mini".into(), requires_restore: Some(true) },
                        ],
                    }],
                },
                false,
            );
            let viewport = RECT { left: 0, top: 48, right: 940, bottom: 510 };
            assert!(picker.refresh(parent, viewport, &chrome));
            assert!(picker.catalog.blocks_input() && picker.choose(true).is_none());
            assert_eq!(SendMessageW(picker.list, LB_GETCOUNT, None, None).0, 4);
            SendMessageW(picker.list, LB_SETCURSEL, Some(WPARAM(3)), None);
            assert!(picker.choose(false).is_none(), "cannot unminimize in view-only");
            SendMessageW(picker.list, LB_SETCURSEL, Some(WPARAM(2)), None);
            picker.catalog.input(false, true);
            assert!(picker.choose(false).is_none(), "old row cannot survive a permission revision");
            picker.refresh(parent, viewport, &chrome);
            SendMessageW(picker.list, LB_SETCURSEL, Some(WPARAM(2)), None);
            let Some(ViewerCommand::RemoteApplication(ApplicationRequest::Select { application, window, activate, .. })) = picker.choose(false) else {
                panic!()
            };
            assert_eq!((application, window, activate), (app, Some(target), Some(false)));
            picker.reset();
            assert!(picker.choose(false).is_none());
            picker.refresh(parent, viewport, &chrome);
            assert_eq!(SendMessageW(picker.list, LB_GETCOUNT, None, None).0, 0);
            DestroyWindow(parent).unwrap();
        }
    }
}
