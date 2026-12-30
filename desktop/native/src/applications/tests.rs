use super::*;
use quietdesk_core::remote_application::ApplicationWindow;
fn open_list(only: bool, view_only: bool) -> Catalog {
    let mut catalog = Catalog::default();
    catalog.connected(only, true, view_only);
    assert!(!catalog.available() && catalog.show().is_none());
    let caps = [
        SessionCapability::SessionPermissions,
        SessionCapability::RemoteApplication,
        SessionCapability::ApplicationOnly,
    ];
    let mut guest = SessionCapabilities::viewer(true, &caps);
    let mut host = SessionCapabilities::host(true, &caps);
    let reply = host
        .receive(&guest.initial_offer().unwrap().payload)
        .unwrap()
        .unwrap();
    guest.receive(&reply.payload).unwrap();
    catalog.capabilities(&guest);
    let early = catalog.permission(Permission::VIEW | Permission::INPUT);
    assert_eq!(early.is_some(), only);
    let Some(ViewerCommand::RemoteApplication(Request::List { id })) =
        early.or_else(|| catalog.show())
    else {
        panic!()
    };
    let application = RemoteApplication {
        id: Uuid::new_v4(),
        name: "Editor".into(),
        key: "a".repeat(32),
        windows: vec![
            ApplicationWindow {
                id: Uuid::new_v4(),
                title: "Open".into(),
                requires_restore: None,
            },
            ApplicationWindow {
                id: Uuid::new_v4(),
                title: "Minimized".into(),
                requires_restore: Some(true),
            },
        ],
    };
    catalog.response(
        &Reply::Catalog {
            id,
            applications: vec![application],
        },
        false,
    );
    catalog
}
#[test]
fn app_only_cannot_open_desktop_or_restore_without_input() {
    let mut catalog = open_list(true, true);
    let menu = catalog.menu(true);
    assert!(
        menu.rows
            .iter()
            .all(|r| !matches!(r.action, Action::Desktop | Action::Dismiss))
    );
    assert!(catalog.choose(menu.revision, Action::Desktop).is_none());
    let restore = menu.rows.last().unwrap();
    assert!(!restore.enabled && catalog.choose(menu.revision, restore.action).is_none());
    let open = &menu.rows[2];
    assert!(open.enabled);
    assert!(matches!(
        catalog.choose(menu.revision, open.action),
        Some(ViewerCommand::RemoteApplication(Request::Select {
            activate: Some(false),
            window: Some(_),
            ..
        }))
    ));
}
#[test]
fn input_waits_for_a_newly_presented_frame_and_loses_focus_immediately() {
    let mut catalog = open_list(false, false);
    let menu = catalog.menu(false);
    let row = menu.rows.last().unwrap();
    let Some(ViewerCommand::RemoteApplication(Request::Select {
        id,
        activate: Some(true),
        ..
    })) = catalog.choose(menu.revision, row.action)
    else {
        panic!()
    };
    assert!(catalog.choose(menu.revision, row.action).is_none());
    let mut selection = ApplicationSelection {
        epoch: Uuid::new_v4(),
        name: "Editor".into(),
        window_title: Some("Minimized".into()),
        focused: true,
    };
    catalog.response(
        &Reply::State {
            id: Some(id),
            selection: Some(selection.clone()),
        },
        true,
    );
    assert!(catalog.blocks_input());
    catalog.ready();
    assert!(!catalog.blocks_input() && !catalog.visible());
    selection.focused = false;
    catalog.response(
        &Reply::State {
            id: None,
            selection: Some(selection),
        },
        false,
    );
    assert!(catalog.blocks_input());
    assert!(catalog.show().is_some());
    assert!(
        catalog
            .menu(true)
            .rows
            .iter()
            .any(|r| r.action == Action::Desktop)
    );
}
#[test]
fn stale_rows_cannot_activate_a_window_after_permissions_change() {
    let mut catalog = open_list(true, false);
    let menu = catalog.menu(true);
    let button = menu.rows.last().unwrap();
    assert!(button.enabled);
    catalog.permission(Permission::VIEW);
    assert!(catalog.choose(menu.revision, button.action).is_none());
    assert!(catalog.choose(catalog.revision(), button.action).is_none());
    assert!(catalog.choose(catalog.revision(), Action::Reload).is_some());
    assert!(catalog.choose(catalog.revision(), button.action).is_none());
}
