//! The WebView has no network, filesystem, process or credential APIs.
//! It exchanges typed workspace requests with the app that created the two pipes.
use quietdesk_workspace_protocol::{
    Action, Control, Event, Lifecycle, MAX_REPLY, MAX_REQUEST, Reply, Request, Update,
    WindowCommand, encode, receive, send,
};
use std::io;
use std::sync::{
    Mutex,
    atomic::{AtomicBool, AtomicU64, Ordering},
};
use std::time::Duration;
use tauri::{Manager, WindowEvent};
use tokio::sync::oneshot;

mod closing;

struct Pending {
    id: u64,
    directory: bool,
    sender: oneshot::Sender<Reply>,
}

#[derive(Default)]
struct Bridge {
    next_id: AtomicU64,
    closing: Mutex<closing::Requests>,
    navigation: Mutex<Option<tauri::ipc::Channel<quietdesk_workspace_protocol::Navigation>>>,
    updates: Mutex<Option<tauri::ipc::Channel<Update>>>,
    ready: AtomicBool,
    exiting: AtomicBool,
    // A pair of read-only file streams can be in flight without delaying
    // the single ordered command stream. Replies are matched by request ID.
    active: Mutex<Vec<Pending>>,
    #[cfg(target_os = "macos")]
    finder: Mutex<Option<String>>,
}

fn notify(event: Event) {
    let _ = send(&mut io::stdout().lock(), &Lifecycle { event }, MAX_REQUEST);
}

#[tauri::command]
fn subscribe(
    window: tauri::WebviewWindow,
    bridge: tauri::State<'_, Bridge>,
    updates: tauri::ipc::Channel<Update>,
    closing: tauri::ipc::Channel<u64>,
    navigation: tauri::ipc::Channel<quietdesk_workspace_protocol::Navigation>,
) -> Result<(), String> {
    if window.label() != "main" {
        return Err("invalid".into());
    }
    bridge
        .closing
        .lock()
        .map_err(|_| "offline")?
        .attach(closing);
    *bridge.navigation.lock().map_err(|_| "offline")? = Some(navigation);
    *bridge.updates.lock().map_err(|_| "offline")? = Some(updates);
    Ok(())
}

#[cfg(target_os = "macos")]
fn track_drop(bridge: &Bridge, document: Option<&quietdesk_workspace_protocol::rpc::Document>) {
    use quietdesk_workspace_protocol::rpc::Content;
    if let Ok(mut token) = bridge.finder.lock() {
        *token = document.filter(|d| matches!(&d.content,Content::Files(files)
                if files.session.as_ref().is_some_and(|s| !s.distribution && s.local.is_some() && s.remote.is_some())))
            .map(|d|d.scope.clone());
    }
}

#[cfg(target_os = "macos")]
fn track_update(bridge: &Bridge, update: &Update) {
    for change in &update.changes {
        if let quietdesk_workspace_protocol::Change::Document { value } = change {
            track_drop(bridge, value.as_ref());
        }
    }
}

#[tauri::command]
async fn workspace(
    action: Action,
    window: tauri::WebviewWindow,
    bridge: tauri::State<'_, Bridge>,
) -> Result<Reply, quietdesk_workspace_protocol::rpc::Failure> {
    if window.label() != "main" || !action.valid() {
        return Err("invalid".into());
    }
    let id = bridge.next_id.fetch_add(1, Ordering::Relaxed) + 1;
    let (sender, receiver) = oneshot::channel();
    {
        let mut active = bridge.active.lock().map_err(|_| "offline")?;
        let directory = matches!(
            &action,
            Action::Command {
                operation: quietdesk_workspace_protocol::rpc::Operation::ReadDirectory(_),
                ..
            }
        );
        if active.iter().filter(|p| p.directory == directory).count()
            >= if directory { 4 } else { 1 }
        {
            return Err("busy".into());
        }
        let frame = encode(&Request { id, action }, MAX_REQUEST).map_err(|_| "invalid")?;
        let mut writer = io::stdout().lock();
        use io::Write;
        writer
            .write_all(&frame)
            .and_then(|_| writer.flush())
            .map_err(|_| "offline")?;
        active.push(Pending {
            id,
            directory,
            sender,
        });
    }
    let result = tokio::time::timeout(Duration::from_secs(15), receiver).await;
    let Ok(Ok(reply)) = result else {
        let mut active = bridge.active.lock().map_err(|_| "offline")?;
        active.retain(|p| p.id != id);
        return Err("timeout".into());
    };
    if let Some(reason) = reply.error {
        return Err(reason);
    }
    Ok(reply)
}

// A key release must not wait behind a form submission or a refresh.
#[tauri::command]
fn talk(window: tauri::WebviewWindow, session: Option<String>) {
    if window.label() != "main" || !cfg!(windows) {
        return;
    }
    match session {
        Some(id) if id.len() == 36 && window.is_focused().unwrap_or(false) => {
            notify(Event::TalkDown(id));
        }
        _ => notify(Event::TalkUp),
    }
}

#[derive(serde::Serialize, serde::Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
enum Input {
    Press,
    Release,
    Draw { x: u16, y: u16, start: bool },
    Point { x: u16, y: u16 },
}

#[tauri::command]
fn gesture(window: tauri::WebviewWindow, token: String, input: Input) {
    if window.label() != "main"
        || token.len() != 36
        || !token.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
    {
        return;
    }
    if !matches!(input, Input::Release) && !window.is_focused().unwrap_or(false) {
        return;
    }
    if let Input::Draw { x, y, .. } | Input::Point { x, y } = input
        && (x > 10_000 || y > 10_000)
    {
        return;
    }
    if !cfg!(target_os = "macos") {
        if let Input::Draw { x, y, start } = input {
            use quietdesk_workspace_protocol::{BoardInput, Stroke};
            let _ = send(
                &mut io::stdout().lock(),
                &BoardInput {
                    stroke: Stroke { token, x, y, start },
                },
                MAX_REQUEST,
            );
        }
        return;
    }
    let mut event = serde_json::json!(input);
    event["token"] = token.into();
    let _ = send(
        &mut io::stdout().lock(),
        &serde_json::json!({"event":"gesture","gesture":event}),
        MAX_REQUEST,
    );
}

#[tauri::command]
fn presented(window: tauri::WebviewWindow, bridge: tauri::State<'_, Bridge>) {
    if window.label() == "main" && !bridge.ready.swap(true, Ordering::AcqRel) {
        notify(Event::Ready);
    }
}

fn read_host(app: tauri::AppHandle) {
    let bridge = app.state::<Bridge>();
    let mut input = io::stdin().lock();
    while let Ok(frame) = receive(&mut input, MAX_REPLY) {
        if let Ok(control) = serde_json::from_slice::<Control>(&frame) {
            let Some(main) = app.get_webview_window("main") else {
                break;
            };
            match control.window {
                WindowCommand::Show => {
                    let _ = main.unminimize();
                    let _ = main.show();
                    let _ = main.set_focus();
                }
                WindowCommand::Hide => {
                    let _ = main.hide();
                }
                WindowCommand::Navigate(page) => {
                    if let Some(channel) =
                        bridge.navigation.lock().ok().and_then(|slot| slot.clone())
                    {
                        let _ = channel.send(page);
                    }
                }
                WindowCommand::RequestQuit => closing::request(&app, closing::Intent::Quit),
                WindowCommand::Exit => break,
            }
        } else if let Ok(update) = serde_json::from_slice::<Update>(&frame) {
            #[cfg(target_os = "macos")]
            track_update(&bridge, &update);
            if let Ok(guard) = bridge.updates.lock()
                && let Some(channel) = guard.as_ref()
            {
                let _ = channel.send(update);
            }
        } else if let Ok(reply) = serde_json::from_slice::<Reply>(&frame) {
            let Ok(mut active) = bridge.active.lock() else {
                break;
            };
            if let Some(index) = active.iter().position(|p| p.id == reply.id) {
                let pending = active.swap_remove(index);
                drop(active);
                if pending.directory
                    && (reply.state.is_some()
                        || reply.update.is_some()
                        || reply.rows.is_none() && reply.error.is_none())
                    || !pending.directory && reply.rows.is_some()
                {
                    break;
                }
                #[cfg(target_os = "macos")]
                {
                    if let Some(state) = &reply.state {
                        track_drop(&bridge, state.document.as_ref());
                    }
                    if let Some(update) = &reply.update {
                        track_update(&bridge, update);
                    }
                }
                let _ = pending.sender.send(reply);
            }
        } else {
            break;
        }
    }
    bridge.exiting.store(true, Ordering::Release);
    app.exit(0);
}

// Source paths come exclusively from the operating system, never from a
// command exposed to JS. Only the native controller may review and use them.
#[cfg(target_os = "macos")]
fn finder_drop(window: &tauri::Window, paths: &[std::path::PathBuf]) {
    if paths.is_empty() || window.label() != "main" {
        return;
    }
    let Some(token) = window
        .state::<Bridge>()
        .finder
        .lock()
        .ok()
        .and_then(|mut slot| slot.take())
    else {
        return;
    };
    let frame = |paths: &[std::path::PathBuf]| serde_json::json!({"event":"finder","finder":{"token":token,"paths":paths}});
    let valid = paths.len() <= 256
        && paths
            .iter()
            .all(|path| path.is_absolute() && path.to_str().is_some());
    let paths = if valid { paths } else { &[] };
    let event = frame(paths);
    let mut writer = io::stdout().lock();
    let event = if encode(&event, MAX_REQUEST).is_ok() {
        event
    } else {
        frame(&[])
    };
    let _ = send(&mut writer, &event, MAX_REQUEST);
    drop(writer);
    let _ = window.set_focus();
}

pub fn run() {
    let mut context = tauri::generate_context!();
    for config in &mut context.config_mut().app.windows {
        config.drag_drop_enabled = cfg!(target_os = "macos");
    }
    let app = tauri::Builder::default()
        .plugin(
            tauri::plugin::Builder::<tauri::Wry>::new("workspace-navigation")
                .on_navigation(|_, url| {
                    matches!(
                        (url.scheme(), url.host_str()),
                        ("tauri", Some("localhost")) | ("http", Some("tauri.localhost"))
                    ) && url.port().is_none()
                })
                .build(),
        )
        .manage(Bridge::default())
        .invoke_handler(tauri::generate_handler![
            workspace,
            subscribe,
            presented,
            talk,
            gesture,
            closing::answer_close
        ])
        .setup(|app| {
            #[cfg(target_os = "macos")]
            app.set_activation_policy(tauri::ActivationPolicy::Accessory);
            let handle = app.handle().clone();
            std::thread::spawn(move || read_host(handle));
            Ok(())
        })
        .on_window_event(|window, event| match event {
            #[cfg(target_os = "macos")]
            WindowEvent::DragDrop(tauri::DragDropEvent::Drop { paths, .. }) => {
                finder_drop(window, paths)
            }
            WindowEvent::CloseRequested { api, .. } => {
                api.prevent_close();
                closing::request(window.app_handle(), closing::Intent::Hide);
            }
            WindowEvent::Focused(focused) => {
                notify(if *focused { Event::Focus } else { Event::Blur })
            }
            _ => {}
        })
        .build(context)
        .expect("QuietDesk workspace initialization failed");
    app.run(|app, event| {
        if let tauri::RunEvent::ExitRequested { api, .. } = event
            && !app.state::<Bridge>().exiting.load(Ordering::Acquire)
        {
            api.prevent_exit();
            closing::request(app, closing::Intent::Quit);
        }
    });
}
