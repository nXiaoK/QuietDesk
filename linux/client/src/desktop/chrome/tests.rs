use super::*;
use quietdesk_core::{display::RemoteDisplayInfo, messages::VideoStreamState, viewer::ViewerEvent};
use quietdesk_desktop_native::session::Route;
fn fixture(en: bool) -> View {
    let mut v = View::new(3, String::new());
    v.controls.english = en;
    v.connected = true;
    v.can_control = true;
    v.remote_audio = true;
    let gate = quietdesk_core::session_permissions::SessionPermissionGate::new(
        quietdesk_core::session_permissions::SessionPermissionBinding {
            session_id: uuid::Uuid::new_v4(),
            actor_id: "viewer".into(),
            target_id: "host".into(),
        },
        Grant::VIEW
            | Grant::INPUT
            | Grant::POWER
            | Grant::CLIPBOARD_TO_HOST
            | Grant::CLIPBOARD_TO_VIEWER
            | Grant::SCREENSHOT
            | Grant::ANNOTATE
            | Grant::RECORDING
            | Grant::CHAT
            | Grant::SYSTEM_SUMMARY,
        None,
    );
    v.grants(gate.snapshot());
    use quietdesk_core::{
        session_chat::SessionChatEvent as Chat, session_tools::SessionToolEvent as ToolEvent,
    };
    let grants = ToolEvent::Permissions {
        snapshot: gate.snapshot(),
        chat: true,
        summary: true,
        recording: true,
        annotation: true,
        pen: false,
        touch: false,
        talk_to_host: false,
        talk_to_viewer: false,
    };
    v.capture.observe(&grants, en);
    v.board.observe(&ViewerEvent::Tool(grants.clone()));
    v.observe_tools(&grants);
    v.type_text = true;
    for event in [
        ToolEvent::LocalChatConsent(true),
        ToolEvent::Chat(Chat::PeerConsent(true)),
        ToolEvent::Chat(Chat::Text("Synthetic viewer check".into())),
        ToolEvent::ChatSent("Message received".into()),
        ToolEvent::Chat(Chat::Text("Window 1, Window 2, Window 3. ".repeat(3))),
    ] {
        v.observe_tools(&event)
    }
    v.host = "Synthetic Desktop".into();
    let hello = ViewerEvent::Connected {
        application_only: false,
        name: v.host.clone(),
        device_id: None,
        can_control: true,
        stream: VideoStreamState {
            width: 1280,
            height: 720,
            canvas_binding: None,
            canvas_generation: None,
            settings: QUALITIES[1].2,
        },
        live_settings: true,
        session_pause: false,
        input_actions: true,
        application_input_actions: false,
        relative_mouse: false,
        trackpad_gestures: false,
        clipboard_sync: false,
        remote_audio: true,
        type_text: true,
        session_effects: true,
        session_lock: true,
        display_dimming: true,
        built_in_display_dimmable: true,
        session_unlock: false,
        screen_locked: false,
        desktop_actions: true,
        show_desktop: true,
        lock_screen_action: true,
        restart_system: false,
        shut_down_system: false,
        host_platform: Some("macos".into()),
        display_windows: false,
    };
    v.observe(&hello);
    v.board.observe(&hello);
    v.link.begin(Route::metered(false, Some("Preview")));
    v.link.usage(
        Some(quietdesk_core::account_relay::RelayUsage {
            platform: false,
            used: 18000000,
            reserved: 240000,
            remaining: Some(12400000000),
            last_budget: true,
        }),
        true,
    );
    v.link.round_trip(Instant::now(), 53.);
    v.controls.displays = vec![
        RemoteDisplayInfo::new(1, "Main", 1280, 720, true),
        RemoteDisplayInfo::new(2, "External", 1920, 1080, false),
    ];
    v.controls.selected = Some(1);
    v
}
fn local() -> Device<'static> {
    Device {
        video: "X11",
        audio: Some("Test"),
        actual: false,
        full: false,
    }
}

#[test]
fn route_opens_once_and_full_screen_controls_preserve_budget_flash() {
    let mut bar = Chrome::default();
    let mut view = fixture(true);
    assert_eq!(
        bar.activate(Action::Toggle(Panel::Route)),
        Action::OpenRoute
    );
    assert_eq!(bar.activate(Action::Toggle(Panel::Route)), Action::Nothing);
    bar.open(Some(Panel::Sound));
    bar.pinned = true;
    let menu = bar.menu(Panel::Sound, &view, &local(), &Summary::default());
    assert!(
        menu.rows
            .iter()
            .any(|r| r.action == Action::PinToolbar && r.icon == 9 && r.enabled)
    );
    bar.close();
    view.status.clear();
    view.budget_until = Some(Instant::now() + Duration::from_secs(1));
    assert!(
        bar.compose(&view, &local(), 1120, 720).layers[1]
            .iter()
            .any(|c| c.label.to_bytes().starts_with(b"Last quota segment"))
    );
    view.budget_until = Some(Instant::now());
    assert!(bar.compose(&view, &local(), 1120, 720).layers[1].is_empty());
}
#[test]
fn header_geometry_tracks_displays_and_never_steals_a_picture_click() {
    for en in [true, false] {
        let mut view = fixture(en);
        for count in [1, 2, 3, 4, 16] {
            view.controls.displays = (1..=count)
                .map(|id| RemoteDisplayInfo::new(id, "Monitor", 1280, 720, id == 1))
                .collect();
            for w in [720, 850, 851, 980, 1029, 1030, 1120, 1440, 2560] {
                let mut bar = Chrome::default();
                let s = bar.compose(&view, &local(), w, 560);
                let buttons: Vec<_> = s.layers[0]
                    .iter()
                    .filter(|c| c.action != Action::Nothing)
                    .collect();
                for (i, item) in buttons.iter().enumerate() {
                    let Rect(x, y, b, h) = item.rect;
                    assert!(x >= 0 && x + b <= w && y + h < HEADER);
                    assert_eq!(s.hit(x + b / 2, y + h / 2), item.action);
                    assert_eq!(s.hit(x + b / 2, HEADER), Action::Dismiss);
                    assert!(
                        buttons[i + 1..]
                            .iter()
                            .all(|other| other.rect.0 + other.rect.2 <= x || x + b <= other.rect.0)
                    );
                }
                assert_eq!(
                    buttons
                        .iter()
                        .filter(|b| b.action == Action::Toggle(Panel::Route))
                        .count(),
                    1
                );
                assert_eq!(
                    buttons.iter().any(|c| matches!(
                        c.action,
                        Action::Display(..) | Action::Toggle(Panel::Displays)
                    )),
                    count > 1
                );
                assert!(buttons.iter().any(|c| c.icon == 13 && c.ink == WARNING));
                assert!(
                    buttons
                        .iter()
                        .any(|c| c.icon == 5 && c.action == Action::Toggle(Panel::Sound))
                );
            }
        }
    }
}
#[test]
fn controls_recheck_the_last_display_and_permission_after_painting() {
    let mut v = fixture(false);
    assert_eq!(v.controls.protection.shield(), Shield::Encrypted);
    assert!(v.control_command(Action::Display(2, 5)).is_none());
    assert!(matches!(
        v.control_command(Action::Display(2, 0)),
        Some(ViewerCommand::SelectDisplay(2))
    ));
    assert!(
        v.control_command(Action::Protect(Effect::Privacy))
            .is_none()
    );
    v.controls.pending = None;
    assert!(matches!(
        v.control_command(Action::Protect(Effect::Privacy)),
        Some(ViewerCommand::RequestEffects(_))
    ));
    assert_eq!(v.controls.protection.shield(), Shield::Pending);
    v.control_command(Action::Watch);
    assert!(!v.input_allowed() && !v.can_lock());
    v.reset(String::new());
    assert!(v.controls.watch);
    assert_eq!(v.controls.protection.shield(), Shield::Disconnected);
    assert_eq!(v.link.summary(Instant::now(), false), Summary::default());
}
#[test]
fn compact_controls_scroll_and_keep_all_supported_actions() {
    let mut v = fixture(true);
    let mut bar = Chrome::default();
    let mut commands = Vec::new();
    bar.tab = Tab::Files;
    for panel in [Panel::Sound, Panel::Tools, Panel::Quality, Panel::Route] {
        bar.open(Some(panel));
        let s = bar.compose(&v, &local(), 850, 300);
        commands.extend(s.keyboard.iter().copied());
        bar.cursor = Some(s.keyboard.len() - 1);
        let full = bar.compose(&v, &local(), 850, 300);
        assert_eq!(
            bar.first > 0,
            s.keyboard.len() > 5 && panel != Panel::Route
                || panel == Panel::Route && s.keyboard.len() > 6
        );
        assert_eq!(full.sidebar != 0, panel == Panel::Tools);
    }
    for code in [1, 2, 3, 4, 5, 6] {
        assert!(commands.contains(&Action::Shortcut(code)))
    }
    bar.open(Some(Panel::Sound));
    v.remote_audio = false;
    assert!(
        !bar.compose(&v, &local(), 850, 300)
            .keyboard
            .contains(&Action::Shortcut(3))
    );
}

#[test]
#[ignore = "requires a disposable Xvfb, xdotool and a separate test viewer"]
fn isolated_sdl_controls() {
    use std::process::Command;
    assert_eq!(
        std::env::var("QUIETDESK_ISOLATED_X11_CHECK").as_deref(),
        Ok("1")
    );
    let en = std::env::var("QUIETDESK_SDL_LANGUAGE").as_deref() != Ok("zh");
    let mut v = fixture(en);
    let video = picture(4);
    v.board.observe(&ViewerEvent::Stream {
        stream: video,
        error: None,
    });
    v.frame = Some(Arc::new(Frame {
        stream: video.canvas_binding,
        pixels: [36, 49, 72, 255].repeat(320 * 180),
        width: 320,
        height: 180,
        stride: 1280,
        decoder: "H.264 · VA-API",
    }));
    let view = Arc::new(Mutex::new(v));
    let window = Window::open().unwrap();
    let other = view.clone();
    let (commands, mut incoming) = mpsc::unbounded_channel();
    let driver = thread::spawn(move || {
        struct End(Shared);
        impl Drop for End {
            fn drop(&mut self) {
                self.0.lock().unwrap().finished = true;
            }
        }
        let _end = End(other.clone());
        let wait = || thread::sleep(Duration::from_millis(240));
        wait();
        let search = Command::new("xdotool")
            .args(["search", "--onlyvisible", "--name", "^QuietDesk$"])
            .output()
            .unwrap();
        let id = String::from_utf8(search.stdout).unwrap().trim().to_owned();
        assert!(id.parse::<u64>().is_ok());
        let run = |args: &[&str]| {
            assert!(
                Command::new("xdotool")
                    .args(args)
                    .status()
                    .unwrap()
                    .success()
            );
            wait();
        };
        let click = |x: &str, y: &str| run(&["mousemove", "--window", &id, x, y, "click", "1"]);
        let shot = |label: &str| {
            if let Some(dir) = std::env::var_os("QUIETDESK_SDL_CAPTURE") {
                let file = std::path::Path::new(&dir).join(format!("{label}.png"));
                assert!(
                    Command::new("import")
                        .args(["-window", &id])
                        .arg(file)
                        .status()
                        .unwrap()
                        .success()
                );
            }
        };
        run(&["windowfocus", "--sync", &id]);
        shot("main");
        click("95", "22");
        shot("shield");
        run(&["key", "a", "b", "c"]);
        click("103", "119");
        assert_eq!(
            other.lock().unwrap().controls.protection.shield(),
            Shield::Pending
        );
        click("500", "24");
        shot("route");
        run(&["key", "Escape"]);
        click("835", "23");
        shot("sound");
        run(&["key", "Escape"]);
        click("977", "22");
        click("825", "688");
        run(&["key", "a", "b", "c", "BackSpace", "d"]);
        assert_eq!(other.lock().unwrap().tools.chat.draft, "abd");
        shot("tools");
        run(&["key", "Return"]);
        click("977", "69");
        shot("files");
        click("830", "103");
        shot("capture");
        click("972", "103");
        shot("devices");
        click("851", "183");
        run(&["key", "x", "y", "z", "Return"]);
        assert_eq!(other.lock().unwrap().tools.text, "xyz");
        click("810", "69");
        assert_eq!(other.lock().unwrap().tools.chat.draft, "abd");
        assert!(other.lock().unwrap().tools.text.is_empty());
        other.lock().unwrap().observe_tools(
            &quietdesk_core::session_tools::SessionToolEvent::ChatSent("abd".into()),
        );
        assert!(other.lock().unwrap().tools.chat.draft.is_empty());
        click("820", "186");
        assert!(other.lock().unwrap().board.marking);
        click("560", "320");
        other
            .lock()
            .unwrap()
            .board
            .observe(&ViewerEvent::Annotation {
                stream: video.canvas_binding.unwrap(),
                generation: 4,
                points: Some(vec![quietdesk_core::collaboration::Point {
                    id: 0,
                    x: 5000,
                    y: 4000,
                    pressure: None,
                    tilt_x: None,
                    tilt_y: None,
                }]),
            });
        wait();
        shot("marked");
        run(&["key", "Escape"]);
        assert!(!other.lock().unwrap().board.marking);
        run(&["windowsize", &id, "850", "340"]);
        click("245", "24");
        shot("displays");
        run(&["key", "Escape"]);
        run(&["windowsize", &id, "1120", "720"]);
        click("820", "24");
        // The session microphone is not present in the fixture. Choose Full screen.
        click("867", "407");
        wait();
        wait();
        shot("full");
        if std::env::var_os("QUIETDESK_SDL_EXPECT_FULLSCREEN").is_some() {
            let geometry = Command::new("xdotool")
                .args(["getwindowgeometry", "--shell", &id])
                .output()
                .unwrap();
            let geometry = String::from_utf8(geometry.stdout).unwrap();
            assert!(geometry.contains("WIDTH=1440") && geometry.contains("HEIGHT=920"));
        }
        let mut chats = 0;
        let mut marks = 0;
        let mut privacy = false;
        let mut unexpected = Vec::new();
        while let Ok(control) = incoming.try_recv() {
            if let ViewerControl::Session { command, .. } = control {
                match command {
                    ViewerCommand::RequestEffects(r) => {
                        assert!(r.state.privacy);
                        privacy = true;
                    }
                    ViewerCommand::Tool(
                        quietdesk_core::session_tools::SessionToolCommand::ChatText(s),
                    ) if s == "abd" => chats += 1,
                    ViewerCommand::Surface(
                        quietdesk_core::collaboration::Surface::Annotation,
                        update,
                        id,
                    ) if Some(id) == video.canvas_binding
                        && update.canvas == 4
                        && update.points.len() == 1 =>
                    {
                        marks += 1
                    }
                    ViewerCommand::ReleaseInput | ViewerCommand::Collaboration(_) => {}
                    ViewerCommand::Input(i) => {
                        unexpected.push(format!("Input {:?} {:.3},{:.3}", i.kind, i.x, i.y))
                    }
                    ViewerCommand::FlushPointer(i) => {
                        unexpected.push(format!("Flush {:?} {:.3},{:.3}", i.kind, i.x, i.y))
                    }
                    ViewerCommand::TypeText { .. } => unexpected.push("Text".into()),
                    _ => unexpected.push("Other".into()),
                }
            }
        }
        assert!(privacy);
        assert_eq!(chats, 1);
        assert_eq!(marks, 1);
        assert!(unexpected.is_empty(), "{unexpected:?}");
    });
    let (output, _) = watch::channel(None);
    window
        .interact(
            &view,
            &commands,
            &output,
            ("X11", Some("PipeWire"), en),
            None,
        )
        .unwrap();
    driver.join().unwrap();
}

#[test]
fn chat_acknowledgement_preserves_edits_and_losing_permission_clears_history() {
    use quietdesk_core::{
        session_chat::SessionChatEvent as Chat, session_tools::SessionToolEvent as ToolEvent,
    };
    let mut view = fixture(true);
    view.compose(Editor::Chat, Some("original"));
    assert!(view.tool_action(Tool::Submit(Editor::Chat)).is_some());
    assert!(view.tool_action(Tool::Submit(Editor::Chat)).is_none());
    view.compose(Editor::Chat, Some(" edit"));
    view.observe_tools(&ToolEvent::ChatSent("original".into()));
    assert_eq!(view.tools.chat.draft, "original edit");
    assert!(view.tool_action(Tool::Submit(Editor::Chat)).is_some());
    view.observe_tools(&ToolEvent::Status("not sent".into()));
    assert_eq!(view.tools.chat.draft, "original edit");
    view.compose(Editor::Chat, Some(&"x".repeat(1024)));
    assert_eq!(view.tools.chat.draft, "original edit");
    for _ in 0..131 {
        view.observe_tools(&ToolEvent::Chat(Chat::Text("test".into())))
    }
    assert_eq!(view.tools.chat.lines.len(), 100);
    view.observe_tools(&ToolEvent::Permissions {
        snapshot: view.access.snapshot.unwrap(),
        chat: false,
        summary: false,
        recording: false,
        annotation: false,
        pen: false,
        touch: false,
        talk_to_host: false,
        talk_to_viewer: false,
    });
    assert!(view.tools.chat.lines.is_empty() && view.tools.chat.draft.is_empty());
    assert!(view.tool_action(Tool::Submit(Editor::Chat)).is_none());
    assert!(!view.can_summarize());
}

#[test]
fn typing_does_not_implicitly_submit_or_survive_watch_mode() {
    let mut v = fixture(false);
    v.frame = Some(Arc::new(Frame {
        stream: None,
        pixels: vec![0; 16],
        width: 2,
        height: 2,
        stride: 8,
        decoder: "Test",
    }));
    v.compose(Editor::Typing, Some("synthetic"));
    v.control_command(Action::Watch);
    assert!(v.tool_action(Tool::Submit(Editor::Typing)).is_none());
    assert!(!v.can_edit(Editor::Typing));
    v.control_command(Action::Watch);
    assert!(v.tools.text.is_empty());
    v.compose(Editor::Typing, Some("remote"));
    assert!(
        matches!(v.tool_action(Tool::Submit(Editor::Typing)),Some(ViewerCommand::TypeText{text,submit_return:false}) if text=="remote")
    );
    assert!(v.tool_action(Tool::Submit(Editor::Typing)).is_none());
    assert!(matches!(
        v.tool_action(Tool::CancelType),
        Some(ViewerCommand::CancelTypeText)
    ));
    assert!(v.tool_action(Tool::CancelType).is_none());
}
fn picture(canvas: u32) -> VideoStreamState {
    VideoStreamState {
        canvas_generation: std::num::NonZeroU32::new(canvas),
        canvas_binding: Some(quietdesk_core::media::MediaStreamId {
            session_id: uuid::Uuid::new_v4(),
            transport_epoch: 1,
            codec_epoch: 1,
        }),
        settings: QUALITIES[0].2,
        width: 320,
        height: 180,
    }
}
#[test]
fn annotation_rejects_stale_canvases_and_never_moves_the_remote_pointer() {
    let mut v = fixture(false);
    let video = picture(1);
    v.frame = Some(Arc::new(Frame {
        stream: video.canvas_binding,
        width: 320,
        height: 180,
        stride: 1280,
        decoder: "",
        pixels: vec![],
    }));
    v.board.observe(&ViewerEvent::Stream {
        stream: video,
        error: None,
    });
    assert!(v.can_mark());
    v.board.marking = true;
    assert!(!v.input_allowed());
    let mut event: Event = unsafe { std::mem::zeroed() };
    event.kind = 5;
    event.down = 1;
    event.inside = 1;
    event.nx = 0.3;
    event.ny = 0.5;
    let Some(ViewerCommand::Surface(_, data, id)) = v.mark(video.canvas_binding, Some(&event))
    else {
        panic!()
    };
    assert_eq!((data.points[0].x, data.points[0].y), (3000, 5000));
    let reply = ViewerEvent::Annotation {
        stream: id,
        generation: 1,
        points: Some(data.points),
    };
    assert!(v.board.can_clear());
    v.board.observe(&reply);
    assert_eq!(v.board.dots.len(), 2);
    assert!(v.mark(video.canvas_binding, None).is_some());
    assert_eq!(v.board.dots.len(), 1);
    assert!(!v.board.can_clear());
    v.board.observe(&ViewerEvent::Stream {
        stream: picture(2),
        error: None,
    });
    v.board.observe(&reply);
    assert!(v.board.dots.is_empty() && !v.board.marking && !v.can_mark());
    assert!(v.mark(video.canvas_binding, Some(&event)).is_none());
}

#[test]
fn scrolling_relay_choices_bind_the_whole_row_to_the_visible_node() {
    use quietdesk_core::relay_choice::{Charge, Choice, Menu, Phase};
    let options: Vec<_> = (0..32)
        .map(|i| Choice {
            key: format!("exchange/r{i}"),
            name: format!("Office {i}"),
            region: String::new(),
            charge: Charge::Mutual(31_000_000),
            favorite: i == 31,
            preferred_region: false,
            current: i == 0,
        })
        .collect();
    for en in [false, true] {
        let ready = Menu {
            options: options.clone(),
            phase: Phase::Ready,
        };
        let mut bar = Chrome::default();
        bar.open(Some(Panel::Route));
        let mut menu = menus::Menu::new("Route");
        menu.relays(&ready, en);
        assert!(!menu.rows[2].enabled);
        let last = menu.rows.last().unwrap();
        assert!(last.detail.contains("31.0 MB") && last.label.contains("★"));
        bar.cursor = Some(menu.rows.len() - 1);
        let mut scene = Scene::default();
        bar.card(
            &mut scene,
            menu,
            Panel::Route,
            420,
            (850, 300),
            &fixture(en),
        );
        assert!(bar.first > 0);
        let pick = *scene.keyboard.last().unwrap();
        let Action::SelectRelay(raw) = pick else {
            panic!("missing selector")
        };
        assert_eq!(
            std::str::from_utf8(&raw).unwrap().trim_end_matches('\0'),
            "exchange/r31"
        );
        let cells = scene.layers[3]
            .iter()
            .filter(|cell| cell.action == pick)
            .collect::<Vec<_>>();
        assert_eq!(cells.len(), 2);
        for cell in cells {
            let Rect(x, y, w, h) = cell.rect;
            assert_eq!(scene.hit(x + w / 2, y + h / 2), pick);
        }
        bar.scene = scene;
        assert_eq!(
            bar.event(&Event {
                kind: 14,
                code: 3,
                ..Default::default()
            }),
            pick
        );
        assert_eq!(bar.panel, Some(Panel::Route));
        let mut preparing = menus::Menu::new("Route");
        preparing.relays(
            &Menu {
                options: vec![],
                phase: Phase::Preparing,
            },
            en,
        );
        assert_eq!(preparing.rows[0].action, Action::CancelRelay);
    }
}
