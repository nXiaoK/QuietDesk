use super::*;
use quietdesk_core::session_permissions::{SessionPermissionBinding, SessionPermissionGate};
use uuid::Uuid;
fn fixture() -> (HWND, Chrome) {
    unsafe {
        let instance = HINSTANCE(GetModuleHandleW(None).unwrap().0);
        let parent = CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("fixture"), WS_POPUP, 0, 0, 1200, 840, None, None, None, None).unwrap();
        let chrome = Chrome::new(parent, instance, 96, true).unwrap();
        (parent, chrome)
    }
}

#[test]
fn each_tab_reclaims_the_same_space_and_the_picker_cannot_be_bypassed() {
    let (parent, mut chrome) = fixture();
    let d = &chrome.drawer;
    let client = RECT { right: 950, bottom: 600, ..Default::default() };
    let full = chrome.viewport(client, false);
    for tab in Tab::ALL {
        d.active.set(Some(tab));
        unsafe {
            chrome.layout(client, false);
        }
        let area = chrome.viewport(client, false);
        assert!(area.right < full.right && area.right > 0);
        for b in &d.buttons {
            let shown = unsafe { GetWindowLongW(b.hwnd, GWL_STYLE) } as u32 & WS_VISIBLE.0 != 0;
            assert_eq!(shown, b.tab == tab && b.id != BACK);
            if shown {
                let mut r = RECT::default();
                unsafe {
                    GetWindowRect(b.hwnd, &mut r).unwrap();
                }
                assert!(r.left >= area.right && r.right <= client.right && r.bottom <= area.bottom, "{} {r:?}", b.id);
            }
        }
    }
    assert!(d.applications(true, true, true));
    d.toggle();
    unsafe {
        chrome.layout(client, false);
    }
    assert_eq!(d.active.get(), Some(Tab::Devices));
    assert!(d.buttons.iter().all(|b| !b.visible.get()));
    assert!(d.app_area.get().left >= chrome.viewport(client, false).right);
    assert!(d.applications(false, false, false));
    d.toggle();
    assert_eq!(chrome.viewport(client, false), full);
    chrome.reset_metrics();
    unsafe {
        DestroyWindow(parent).unwrap();
    }
}

#[test]
fn chat_drafts_survive_failure_and_new_typing_but_not_revocation() {
    let (parent, chrome) = fixture();
    let d = &chrome.drawer;
    let text = |s: &str| unsafe { SetWindowTextW(d.chat.input, PCWSTR(wide(s).as_ptr())).unwrap() };
    text("first");
    assert_eq!(d.chat.submit().as_deref(), Some("first"));
    d.observe(&SessionToolEvent::Status("Busy".into()));
    assert_eq!(d.chat.text(), "first");
    assert!(d.chat.submit().is_some());
    text("second");
    d.observe(&SessionToolEvent::ChatSent("first".into()));
    assert_eq!(d.chat.text(), "second");
    assert!(d.chat.submit().is_some());
    d.observe(&SessionToolEvent::ChatSent("second".into()));
    assert!(d.chat.text().is_empty());
    text(&"字".repeat(342));
    assert!(d.chat.submit().is_none());
    let gate = SessionPermissionGate::new(
        SessionPermissionBinding { session_id: Uuid::new_v4(), actor_id: "viewer".into(), target_id: "host".into() },
        SessionPermission::VIEW,
        None,
    );
    d.observe(&SessionToolEvent::Permissions {
        snapshot: gate.snapshot(),
        chat: true,
        summary: false,
        recording: false,
        annotation: false,
        pen: false,
        touch: false,
        talk_to_host: false,
        talk_to_viewer: false,
    });
    assert!(d.chat.text().is_empty());
    unsafe {
        DestroyWindow(parent).unwrap();
    }
}

#[test]
#[ignore = "requires an isolated Windows preview desktop with Direct2D"]
fn native_clicks_follow_live_grants_and_leave_the_picture_outside_the_drawer() {
    use quietdesk_core::{
        messages::{StreamSettings, VideoStreamState},
        session_chat::SessionChatEvent,
    };
    use windows::Win32::Graphics::Gdi::UpdateWindow;
    use windows::Win32::System::Ole::{OleInitialize, OleUninitialize};
    assert_ne!(env!("QUIETDESK_WINDOWS_APP_ID"), "QuietDesk.Windows");
    assert_eq!(std::env::var("QUIETDESK_ISOLATED_DESKTOP_CHECK").as_deref(), Ok("1"));
    let capture = std::env::var("QUIETDESK_DRAWER_PREVIEW").as_deref() == Ok("1");
    if capture {
        crate::win::localization::initialize(&std::env::var("QUIETDESK_NOTICE_LANGUAGE").unwrap_or_default());
    }
    unsafe {
        OleInitialize(None).unwrap();
        let rt = tokio::runtime::Builder::new_current_thread().build().unwrap();
        let (_change, reconnect) = watch::channel(false);
        let viewer =
            open(rt.handle(), HWND::default(), ViewerLaunch::ordinary(("127.0.0.1".into(), 1).into(), None, None), &Settings::default(), None, reconnect)
                .unwrap();
        let window = viewer.window;
        let raw = GetWindowLongPtrW(window, GWLP_USERDATA) as *mut Canvas;
        assert!(!raw.is_null());
        let mailbox = (*raw).mailbox.clone();
        let menu = (*raw).chrome.popup(TOOL_QUALITY, &(*raw).displays.popup).unwrap();
        let mut label = [0u16; 140];
        let len = GetMenuStringW(menu.0, MENU_QUALITY as u32, Some(&mut label), MF_BYCOMMAND) as usize;
        let first = String::from_utf16_lossy(&label[..len]);
        let en = crate::win::localization::english();
        assert!(first.starts_with(if en { "Economy" } else { "省流" }));
        assert!(L::encode_limit(60, 12).starts_with(if en { "Encoder limit" } else { "编码上限" }));
        assert!(L::power_warning.text().contains(if en { "force close" } else { "强制关闭" }));
        assert!(L::type_remote.text().starts_with(if en { "Type" } else { "模拟" }));
        let grants = SessionPermission::VIEW
            | SessionPermission::CHAT
            | SessionPermission::INPUT
            | SessionPermission::SYSTEM_SUMMARY
            | SessionPermission::RECORDING
            | SessionPermission::SCREENSHOT
            | SessionPermission::TALK_TO_HOST;
        let gate = SessionPermissionGate::new(
            SessionPermissionBinding { session_id: Uuid::new_v4(), actor_id: "viewer".into(), target_id: "host".into() },
            grants,
            None,
        );
        let update = || SendMessageW(window, WM_SESSION_EVENT, None, None);
        let click = |id: usize| {
            let button = GetDlgItem(Some(window), id as i32).unwrap();
            assert!(IsWindowEnabled(button).as_bool(), "disabled {id}");
            SendMessageW(button, BM_CLICK, None, None);
        };
        let tool = |event| mailbox.event(ViewerEvent::Tool(event));
        let permissions = || {
            tool(SessionToolEvent::Permissions {
                snapshot: gate.snapshot(),
                chat: true,
                summary: true,
                recording: true,
                annotation: false,
                pen: false,
                touch: false,
                talk_to_host: true,
                talk_to_viewer: false,
            })
        };
        let _ = SetWindowPos(window, Some(HWND_TOP), 18, 22, 1100, 700, SWP_SHOWWINDOW);
        mailbox.event(ViewerEvent::Connected {
            application_only: false,
            name: "Synthetic viewer".into(),
            device_id: None,
            can_control: true,
            stream: VideoStreamState { width: 1280, height: 720, settings: StreamSettings::new(1280, 30, 6), canvas_binding: None, canvas_generation: None },
            live_settings: true,
            session_pause: false,
            input_actions: false,
            application_input_actions: false,
            relative_mouse: false,
            trackpad_gestures: false,
            clipboard_sync: false,
            remote_audio: false,
            type_text: true,
            session_effects: true,
            session_lock: true,
            display_dimming: false,
            built_in_display_dimmable: false,
            session_unlock: false,
            screen_locked: false,
            desktop_actions: false,
            show_desktop: true,
            lock_screen_action: false,
            restart_system: true,
            shut_down_system: false,
            host_platform: Some("windows".into()),
            display_windows: false,
        });
        let mut route = quietdesk_desktop_native::session::Link::default();
        route.begin(quietdesk_desktop_native::session::Route::metered(false, Some("Preview")));
        mailbox.link_begin(route);
        mailbox.link_usage(
            Some(quietdesk_core::account_relay::RelayUsage {
                used: 18_000_000,
                remaining: Some(12_400_000_000),
                reserved: 65_000_000,
                last_budget: true,
                platform: false,
            }),
            true,
        );
        mailbox.event(ViewerEvent::RoundTrip(53.));
        permissions();
        tool(SessionToolEvent::LocalChatConsent(true));
        tool(SessionToolEvent::Chat(SessionChatEvent::PeerConsent(true)));
        tool(SessionToolEvent::Chat(SessionChatEvent::Text("Synthetic chat  1 / 2".into())));
        tool(SessionToolEvent::ChatSent("Message received".into()));
        tool(SessionToolEvent::Chat(SessionChatEvent::Text("ABCDEFGHI0123456789 • ".repeat(4))));
        update();
        *mailbox.frame.lock().unwrap() = Frame { width: 320, height: 180, bgra: Arc::new([54, 38, 30, 255].repeat(320 * 180)), serial: 1, ..Frame::default() };
        (*raw).draw();
        let full = (*raw).viewport().unwrap();
        assert!((*raw).chrome.drawer.unread.get());
        click(TOOL_MORE);
        assert_eq!((*raw).chrome.drawer.active.get(), Some(Tab::Chat));
        let reduced = (*raw).viewport().unwrap();
        assert!(reduced.right < full.right);
        assert!((*raw).fraction(reduced.right + 16, reduced.top + 20).is_none());
        assert!(!(*raw).chrome.drawer.unread.get());
        assert!(!(*raw).owns_input());
        let chat = (*raw).chrome.drawer.chat.history;
        assert!(SendMessageW(chat, LB_GETCOUNT, None, None).0 > 3);
        for (idx, tab) in Tab::ALL.into_iter().enumerate() {
            if idx > 0 {
                click(TAB + idx);
            }
            assert_eq!((*raw).chrome.drawer.active.get(), Some(tab));
            assert_eq!((*raw).viewport().unwrap(), reduced);
            assert!(!(*raw).owns_input());
            if capture {
                let _ = UpdateWindow(window);
                println!("QD_DRAWER index={idx}");
                let start = Instant::now();
                while start.elapsed() < Duration::from_secs(4) {
                    let mut m = MSG::default();
                    while PeekMessageW(&mut m, Some(window), 0, 0, PM_REMOVE).as_bool() {
                        DispatchMessageW(&m);
                    }
                    std::thread::sleep(Duration::from_millis(8));
                }
            }
        }
        let typing = GetDlgItem(Some(window), tools::TYPE_TEXT as i32).unwrap();
        assert!(IsWindowEnabled(typing).as_bool());
        assert!((*raw).tool_unavailable(125).is_none());
        assert!((*raw).tool_unavailable(127).is_some());
        let handoff = |withdrawn| {
            mailbox.event(ViewerEvent::ControlHandoff { available: true, requested: false, withdrawn });
            update();
        };
        handoff(true);
        assert!(!IsWindowEnabled(typing).as_bool());
        assert!((*raw).tool_unavailable(125).is_some());
        handoff(false);
        assert!(IsWindowEnabled(typing).as_bool());
        gate.replace(grants | SessionPermission::POWER);
        permissions();
        update();
        assert!((*raw).tool_unavailable(127).is_none());
        gate.replace(SessionPermission::VIEW | SessionPermission::CHAT);
        permissions();
        update();
        assert!(!IsWindowEnabled(typing).as_bool());
        assert!((*raw).tool_unavailable(127).is_some());
        click(TAB);
        let input = (*raw).chrome.drawer.chat.input;
        let _ = SetFocus(Some(input));
        SetWindowTextW(input, w!("local draft")).unwrap();
        assert!(!(*raw).owns_input());
        gate.replace(SessionPermission::VIEW);
        permissions();
        update();
        assert_eq!(GetWindowTextLengthW(input), 0);
        assert_eq!(SendMessageW(chat, LB_GETCOUNT, None, None).0, 0);
        assert!(!IsWindowEnabled(input).as_bool());
        click(TOOL_MORE);
        assert_eq!((*raw).viewport().unwrap(), full);
        DestroyWindow(window).unwrap();
        OleUninitialize();
    }
}
