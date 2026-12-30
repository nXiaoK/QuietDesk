use super::super::desktop_session::DesktopLease;
use super::super::pipeline::WindowsHost;
use super::window_capture::{SelectedWindow, WindowChoice};
use super::window_host::{WindowHost, WindowStream};
use quietdesk_assist_sdk::State;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::host::{self, FrameSink, HostCommand, HostEvent, HostOptions, HostPlatform};
use quietdesk_core::input::InjectOp;
use quietdesk_core::messages::{StreamSettings, VideoStreamState};
use quietdesk_core::peer;
use quietdesk_core::temporary_assistance::{AssistHostRoute, AssistScope};
use serde::{Deserialize, de::DeserializeOwned};
use serde_json::{Value, json};
use std::cell::RefCell;
use std::io::{BufRead, BufReader, Write};
use std::os::windows::io::AsRawHandle;
use std::os::windows::process::CommandExt;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, mpsc::Sender};
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, watch};
use windows::Win32::System::Threading::CREATE_NO_WINDOW;

pub(super) enum Decision {
    View(Identity),
    ViewWindow { choice: WindowChoice, identity: Identity, app_cancelled: Option<Arc<AtomicBool>> },
    Deny,
    SetControl(bool),
}

pub(super) enum Update {
    Waiting(String),
    Confirm { identity: Identity, error: Option<String>, app_cancelled: Arc<AtomicBool> },
    Connecting,
    Viewing(bool),
    ViewingWindow(String),
    Finished(State, String),
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Status {
    invite: String,
    state: String,
    reason: Option<String>,
    poll_after: Option<u64>,
    lease: Option<u64>,
    technician: Option<String>,
    handoff: Option<AssistHostRoute>,
}

#[derive(Clone, Default, PartialEq, Eq)]
pub(super) struct Identity {
    technician: String,
}

impl Identity {
    fn from_status(status: &Status) -> Self {
        let technician = status.technician.as_deref().unwrap_or_default();
        Self { technician: technician.to_owned() }
    }

    pub(super) fn technician_label(&self) -> String {
        self.technician.replace(super::hidden_character, " ")
    }
}

#[derive(Default)]
struct AppApproval(Arc<AtomicBool>);

impl Drop for AppApproval {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Release);
    }
}

#[derive(Deserialize)]
struct Reply<T> {
    result: Option<T>,
    error: Option<ServiceError>,
}

#[derive(Deserialize)]
struct ServiceError {
    message: String,
    code: String,
}

struct Process {
    child: Child,
    input: Option<ChildStdin>,
    output: BufReader<ChildStdout>,
}

impl Process {
    fn launch() -> Result<Self> {
        let executable = std::env::current_exe()?.with_file_name("QuietDeskAssistKernel.exe");
        let mut child = Command::new(executable)
            .creation_flags(CREATE_NO_WINDOW.0)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|_| DeskError::platform("找不到临时协助组件，请完整解压安装包后重试"))?;
        let input = child.stdin.take();
        let output = BufReader::new(child.stdout.take().expect("piped stdout"));
        Ok(Self { child, input, output })
    }

    fn request<T: DeserializeOwned>(&mut self, body: Value) -> Result<T> {
        let input = self.input.as_mut().expect("piped stdin");
        serde_json::to_writer(&mut *input, &body).map_err(|_| DeskError::platform("无法发送临时协助请求"))?;
        input.write_all(b"\n")?;
        let mut line = String::new();
        self.output.read_line(&mut line)?;
        let reply: Reply<T> = serde_json::from_str(&line).map_err(|_| DeskError::platform("临时协助组件已停止"))?;
        reply.result.ok_or_else(|| match reply.error {
            Some(error) if error.code == "network" => DeskError::Network(error.message),
            Some(error) if error.code == "not_found" => DeskError::invalid("协助码已失效或已被领取，请获取新码"),
            Some(error) => DeskError::platform(error.message),
            None => DeskError::platform("临时协助服务未返回结果"),
        })
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        self.input.take();
        // The guest attempts a two-second server close on stdin EOF. A stalled helper
        // must not hold the local panel open after its media and input have stopped.
        let handle = windows::Win32::Foundation::HANDLE(self.child.as_raw_handle());
        if unsafe { windows::Win32::System::Threading::WaitForSingleObject(handle, 3_000) } == windows::Win32::Foundation::WAIT_TIMEOUT {
            let _ = self.child.kill();
        }
    }
}

#[derive(Clone)]
struct Guest(Arc<Mutex<Process>>);

impl Guest {
    async fn request<T: DeserializeOwned + Send + 'static>(&self, body: Value) -> Result<T> {
        let process = self.0.clone();
        tokio::task::spawn_blocking(move || process.lock().unwrap().request(body)).await.map_err(|_| DeskError::platform("临时协助组件已停止"))?
    }
}

struct PortableHost(WindowsHost);

impl HostPlatform for PortableHost {
    fn desktop_status(&self) -> std::result::Result<(), quietdesk_core::messages::DesktopWait> {
        self.0.desktop_status()
    }

    fn desktop_interrupted(&self) -> impl std::future::Future<Output = quietdesk_core::messages::DesktopWait> + Send + 'static {
        self.0.desktop_interrupted()
    }

    fn host_platform(&self) -> Option<&'static str> {
        self.0.host_platform()
    }
    fn display_size(&mut self) -> Result<(u32, u32)> {
        let outputs = super::super::displays::outputs()?;
        let target = super::super::displays::preferred(&outputs, None);
        Ok((target.info.width, target.info.height))
    }
    async fn configure(&mut self, settings: StreamSettings, frames: FrameSink) -> Result<VideoStreamState> {
        self.0.configure(settings, frames).await.map_err(|error| DeskError::platform(format!("无法共享当前 Windows 桌面，请检查桌面是否已解锁。{error}")))
    }
    async fn request_key_frame(&mut self) -> Result<()> {
        self.0.request_key_frame().await
    }
    async fn set_paused(&mut self, paused: bool) -> Result<()> {
        self.0.set_paused(paused).await
    }
    fn inject(&mut self, operations: &[InjectOp]) -> bool {
        self.0.inject(operations)
    }
    fn release_input(&mut self, operations: &[InjectOp]) {
        self.0.release_input(operations);
    }
    fn clipboard_text(&mut self) -> Option<String> {
        None
    }
    fn set_clipboard_text(&mut self, _: &str) -> Result<()> {
        Err(DeskError::invalid("临时协助无法访问剪贴板"))
    }
    fn stop(&mut self) {
        self.0.stop();
    }
}

struct EndScope(Arc<AssistScope>);

impl Drop for EndScope {
    fn drop(&mut self) {
        self.0.gate.end();
    }
}

type Outcome = (State, String);

fn expired() -> Outcome {
    (State::Expired, "临时协助授权已过期".into())
}

fn deadline(status: &Status, sent: Instant) -> Option<Instant> {
    let seconds = status.lease.filter(|seconds| (1..=10).contains(seconds))?;
    Some(sent + Duration::from_secs(seconds))
}

fn ended(status: Status) -> Outcome {
    let state = match status.state.as_str() {
        "denied" => State::Denied,
        "revoked" => State::Revoked,
        "expired" => State::Expired,
        "ended" => State::Ended,
        _ => State::Unknown,
    };
    let message = match status.reason.as_deref() {
        Some("host_denied") => "已拒绝邀请",
        Some("participant_revoked") => "邀请已撤回",
        Some("participant_ended") => "协助已结束",
        Some("service_disabled") => "临时协助服务已关闭",
        Some("technician_unavailable") => "技术员已离线",
        _ => "协助已过期",
    };
    (state, message.into())
}

fn poll_delay(status: &Status) -> Duration {
    Duration::from_secs(status.poll_after.unwrap_or(2).clamp(1, 10))
}

struct LocalApproval<'a> {
    window: Option<&'a SelectedWindow>,
    identity: &'a Identity,
}

async fn live_session(
    guest: &Guest,
    status: Status,
    initial_deadline: Instant,
    decisions: &mut mpsc::UnboundedReceiver<Decision>,
    ui: &Sender<Update>,
    approval: LocalApproval<'_>,
) -> Result<Outcome> {
    let LocalApproval { window: selected, identity: confirmed } = approval;
    let invite = status.invite.clone();
    let route = status.handoff.ok_or_else(|| DeskError::invalid("中继凭据不可用"))?;
    let scope = EndScope(Arc::new(AssistScope::new(route.session, invite.clone(), false, initial_deadline)));
    let (commands, inbox) = mpsc::unbounded_channel();
    let (authenticated, mut streaming) = watch::channel(false);
    let guarded = scope.0.clone();
    let host = async {
        let desktop = DesktopLease::acquire();
        let transport = route.register().await?;
        let stream = tokio::select! {
            biased;
            reason = desktop.clone().interrupted() => return Err(DeskError::platform(reason.message())),
            stream = transport.accept() => stream?,
        };
        let (peer, incoming) = peer::spawn_assistance(stream, peer::PeerConfig::default(), guarded.clone());
        let quality = StreamSettings::new(1920, 15, 3);
        let options = HostOptions {
            name: "QuietDesk 临时协助".into(),
            device_id: None,
            allow_control: false,
            clipboard: false,
            preferred: quality,
            limit: quality,
            modifiers: Default::default(),
            preferred_display: None,
        };
        let events = |event| match event {
            HostEvent::Streaming(_) => {
                authenticated.send_replace(true);
            }
            HostEvent::AssistanceControl(allowed) if selected.is_none() => {
                let _ = ui.send(Update::Viewing(allowed));
            }
            _ => {}
        };
        let reason = if let Some(target) = selected {
            let video = RefCell::new(None);
            let mut platform = WindowHost::new(target, desktop, &video);
            tokio::select! {
                biased;
                reason = WindowStream::drive(&video, target, &guarded) => reason,
                reason = host::run_temporary_assistance(peer, incoming, &mut platform, options, inbox, events, &guarded) => reason,
            }
        } else {
            let mut platform = PortableHost(WindowsHost::start_assistance(guarded.clone(), desktop));
            host::run_temporary_assistance(peer, incoming, &mut platform, options, inbox, events, &guarded).await
        };
        Err::<(), _>(reason)
    };
    let monitor = async {
        let mut expires = initial_deadline;
        let mut next_poll = Instant::now() + Duration::from_secs(1);
        let mut reported = false;
        let mut connected = false;
        loop {
            tokio::select! {
                _ = tokio::time::sleep_until(expires.into()) => return Ok(expired()),
                changed = streaming.changed(), if !reported => {
                    if changed.is_err() { return Ok(expired()); }
                    reported = true;
                    next_poll = Instant::now();
                    let _ = ui.send(match selected {
                        Some(target) => Update::ViewingWindow(target.title().to_owned()),
                        None => Update::Viewing(false),
                    });
                }
                choice = decisions.recv(), if reported => {
                    match choice {
                        Some(Decision::SetControl(allowed)) if selected.is_none() => { let _ = commands.send(HostCommand::AllowControl(allowed)); }
                        Some(_) => {}
                        None => return Ok((State::Ended, "协助已结束".into())),
                    }
                }
                _ = tokio::time::sleep_until(next_poll.into()) => {
                    let sent = Instant::now();
                    let action = if reported && !connected { "connected" } else { "status" };
                    let renewed = tokio::time::timeout_at(expires.into(), guest.request::<Status>(json!({"action": action, "invite":invite}))).await;
                    match renewed {
                        Ok(Ok(next)) if matches!(next.state.as_str(), "approved" | "connected") => {
                            if selected.is_some() && Identity::from_status(&next) != *confirmed {
                                return Err(DeskError::invalid("技术员已更换，协助已结束。"));
                            }
                            connected = next.state == "connected";
                            let Some(next_deadline) = deadline(&next, sent) else { return Ok(expired()); };
                            if !scope.0.gate.renew(next_deadline) { return Ok(expired()); }
                            expires = expires.max(next_deadline);
                            next_poll = Instant::now() + poll_delay(&next);
                        }
                        Ok(Ok(next)) => return Ok(ended(next)),
                        Ok(Err(_)) => next_poll = Instant::now() + Duration::from_secs(1),
                        Err(_) => return Ok(expired()),
                    }
                }
            }
        }
    };
    let source_lost = async {
        match selected {
            Some(window) => window.interrupted().await,
            None => std::future::pending().await,
        }
    };
    tokio::select! {
        biased;
        reason = source_lost => Err(reason),
        result = monitor => result,
        result = host => result.map(|()| (State::Ended, "协助已结束".into())),
    }
}

async fn invitation(guest: &Guest, code: String, decisions: &mut mpsc::UnboundedReceiver<Decision>, ui: &Sender<Update>) -> Result<Outcome> {
    let request = if code.is_empty() { guest.request(json!({"new":true})).await? } else { json!({"action":"claim", "code":code}) };
    let mut status: Status = match guest.request(request.clone()).await {
        Err(DeskError::Network(_)) => guest.request(request.clone()).await?,
        result => result?,
    };
    let invite = status.invite.clone();
    let mut approval_error = None;
    let mut approved_locally = false;
    let mut confirmed = Identity::default();
    let mut selected: Option<SelectedWindow> = None;
    let mut app_approval: Option<(Identity, AppApproval)> = None;
    loop {
        if status.state != "confirmation" {
            app_approval = None;
        }
        match status.state.as_str() {
            "waiting" => {
                let _ = ui.send(Update::Waiting(request["code"].as_str().unwrap_or_default().to_string()));
            }
            "confirmation" => {
                let identity = Identity::from_status(&status);
                if app_approval.as_ref().is_none_or(|(previous, _)| previous != &identity) {
                    app_approval = Some((identity.clone(), AppApproval::default()));
                }
                let (_, permission) = app_approval.as_ref().unwrap();
                let app_cancelled = permission.0.clone();
                let _ = ui.send(Update::Confirm { identity, error: approval_error.clone(), app_cancelled });
            }
            "approved" if approved_locally => {
                if let Some(target) = &selected {
                    target.check()?;
                }
                let _ = ui.send(Update::Connecting);
                let started = Instant::now();
                status = guest.request(json!({"action":"handoff", "invite":invite})).await?;
                if status.state != "approved" {
                    return Ok(ended(status));
                }
                if selected.is_some() && Identity::from_status(&status) != confirmed {
                    return Err(DeskError::invalid("技术员已更换，协助已结束。"));
                }
                let Some(expires) = deadline(&status, started) else {
                    return Ok(expired());
                };
                let approval = LocalApproval { window: selected.as_ref(), identity: &confirmed };
                return live_session(guest, status, expires, decisions, ui, approval).await;
            }
            _ => return Ok(ended(status)),
        }
        let next = tokio::select! {
            _ = tokio::time::sleep(poll_delay(&status)) => json!({"action":"status", "invite":invite}),
            choice = decisions.recv(), if status.state == "confirmation" => {
                let decision = match choice {
                    Some(Decision::View(identity)) => {
                        confirmed = identity;
                        approved_locally = true;
                        "view"
                    }
                    Some(Decision::ViewWindow { choice, identity, app_cancelled }) if !approved_locally => {
                        if Identity::from_status(&status) != identity {
                            return Err(DeskError::invalid("技术员已更换。请重新核对邀请。"));
                        }
                        if let Some(cancelled) = app_cancelled
                            && (cancelled.load(Ordering::Acquire)
                                || app_approval.as_ref().is_none_or(|(_, approval)| !Arc::ptr_eq(&approval.0, &cancelled))) {
                            return Err(DeskError::invalid("邀请已变更。请重新核对邀请。"));
                        }
                        selected = Some(SelectedWindow::bind(choice)?);
                        confirmed = identity;
                        approved_locally = true;
                        "view"
                    }
                    Some(Decision::Deny) => "deny",
                    Some(Decision::SetControl(_) | Decision::ViewWindow { .. }) => continue,
                    None => return Ok((State::Ended, "协助已结束".into())),
                };
                json!({"action":"decide", "invite":invite,"decision":decision})
            }
        };
        let approving = next["decision"] == "view";
        match guest.request::<Status>(next).await {
            Ok(result) if approving && result.state == "confirmation" => {
                if selected.is_some() {
                    return Err(DeskError::invalid("无法确认单窗口协助，协助已结束。"));
                }
                approval_error = Some("观看请求尚未确认，可重试或结束协助。".into());
                status = result;
            }
            Ok(result) => status = result,
            Err(error) if approving && selected.is_none() => {
                approval_error = Some(error.to_string());
            }
            Err(error) => return Err(error),
        }
    }
}

pub(super) async fn run(
    server: String,
    code: String,
    mut decisions: mpsc::UnboundedReceiver<Decision>,
    mut stop: watch::Receiver<Option<&'static str>>,
    ui: Sender<Update>,
) {
    // Keep guest cleanup (including the kernel's network close) outside the local session future.
    let mut guest = None;
    let result = async {
        let guest = guest.insert(Guest(Arc::new(Mutex::new(Process::launch()?))));
        let _: bool = guest.request(json!({"server":server})).await?;
        invitation(guest, code, &mut decisions, &ui).await
    };
    let result = tokio::select! {
        biased;
        _ = stop.changed() => {
            let reason = stop.borrow().unwrap_or("已取消或结束协助");
            Ok((State::Ended, reason.into()))
        },
        result = result => result,
    };
    let (state, message) = result.unwrap_or_else(|error: DeskError| (State::Ended, error.to_string()));
    let _ = ui.send(Update::Finished(state, message));
}

#[cfg(test)]
mod tests {
    use super::*;

    fn confirmation(technician: &str) -> Identity {
        let status: Status = serde_json::from_value(json!({
            "invite": "fixture",
            "state": "confirmation",
            "technician": technician,
        }))
        .unwrap();
        Identity::from_status(&status)
    }

    #[test]
    fn equal_labels_do_not_make_different_service_identities_equal() {
        let ordinary = Identity { technician: "First\u{2060}technician".into() };
        let different = Identity { technician: "First technician".into() };
        assert_eq!(ordinary.technician_label(), different.technician_label());
        assert!(ordinary != different);
        let hidden = Identity { technician: "\u{200b}\u{202e}\u{2060}".into() };
        assert!(hidden.technician_label().trim().is_empty());
    }

    #[test]
    #[ignore = "requires the synthetic GUI executable and an isolated Windows or Wine desktop"]
    fn local_app_sharing_requires_the_launched_window_and_local_confirmation() {
        use super::super::*;
        use std::path::PathBuf;

        let fixture = PathBuf::from(std::env::var_os("QUIETDESK_SYNTHETIC_LOCAL_APP").expect("synthetic fixture executable"));
        let app = LocalApplication::register(&fixture, &AtomicBool::default()).unwrap();
        let unrelated = app.launch(&AtomicBool::default()).unwrap().unwrap();
        let wait = |condition: &mut dyn FnMut() -> bool| {
            let deadline = Instant::now() + Duration::from_secs(6);
            while !condition() {
                assert!(Instant::now() < deadline, "synthetic window did not reach the expected state");
                std::thread::sleep(Duration::from_millis(30));
            }
        };
        let fixture_titles = |owner| {
            window_capture::choices_for_app(owner, None)
                .0
                .into_iter()
                .filter(|choice| choice.label().starts_with("Synthetic QuietDesk local app "))
                .map(|choice| choice.label().to_owned())
                .collect::<Vec<_>>()
        };
        wait(&mut || fixture_titles(HWND::default()).len() == 1);
        let unrelated_title = fixture_titles(HWND::default()).pop().unwrap();
        let mut panel = build_window().unwrap();
        panel.show();
        panel.finish_picking_application(Ok(Some(fixture.clone())));
        assert!(panel.app_registration.is_some());
        assert!(panel.registered_app.is_none());
        wait(&mut || {
            panel.tick();
            panel.registered_app.is_some()
        });
        panel.display_registration();
        panel.action(REMOVE_APP);
        assert!(panel.registered_app.is_none());
        panel.finish_picking_application(Ok(Some(fixture.clone())));
        wait(&mut || {
            panel.tick();
            panel.registered_app.is_some()
        });
        panel.action(OPEN_APP);
        assert!(panel.launched_app.is_none());

        let (decisions, mut approvals) = mpsc::unbounded_channel();
        let (stop, stopped) = watch::channel(None);
        let (ui, updates) = std::sync::mpsc::channel();
        panel.session = Some(Session { decisions, stop, updates });
        panel.idle_actions(false);
        let identity = confirmation("Synthetic Technician");
        let permission = AppApproval::default();
        ui.send(Update::Confirm { identity: identity.clone(), error: None, app_cancelled: permission.0.clone() }).unwrap();
        panel.tick();
        panel.action(OPEN_APP);
        assert!(panel.app_launch.is_some());
        assert!(panel.launched_app.is_none());
        panel.action(OPEN_APP);
        wait(&mut || {
            panel.tick();
            panel.action(OPEN_APP);
            panel.candidates.is_some()
        });
        let entries = panel.candidates.as_ref().unwrap();
        assert_eq!(entries.len(), 1);
        let title = entries[0].label().to_owned();
        assert!(title.starts_with("Synthetic QuietDesk local app "));
        assert_ne!(title, unrelated_title);
        assert!(unrelated.running());
        assert!(!unsafe { IsWindowEnabled(panel.view).as_bool() || IsWindowEnabled(panel.control).as_bool() });
        let (owner, picker) = (panel.window, panel.picker);
        WINDOW.with(|shared| *shared.borrow_mut() = Some(panel));
        let cancelled_dropdown = WPARAM(usize::from(WINDOWS) | ((CBN_SELENDCANCEL as usize) << 16));
        unsafe { SendMessageW(owner, WM_COMMAND, Some(cancelled_dropdown), Some(LPARAM(picker.0 as isize))) };
        panel = WINDOW.with(|shared| shared.borrow_mut().take().unwrap());
        assert!(stopped.borrow().is_none());
        assert!(panel.candidates.is_some());
        panel.action(VIEW);
        panel.action(CONTROL);
        panel.action(VIEW_WINDOW);
        assert!(approvals.try_recv().is_err());

        unsafe { SendMessageW(panel.picker, CB_SETCURSEL, Some(WPARAM(0)), None) };
        enabled(panel.view_window, true);
        panel.action(VIEW_WINDOW);
        assert!(matches!(approvals.try_recv().unwrap(),
            Decision::ViewWindow { choice, identity: confirmed, app_cancelled: Some(cancelled) }
                if choice.label() == title && confirmed == identity && Arc::ptr_eq(&cancelled, &permission.0)));
        panel.action(END);
        assert!(permission.0.load(Ordering::Acquire));
        assert!(panel.launched_app.as_ref().unwrap().running());
        let app_window = unsafe { FindWindowW(w!("QuietDeskLocalAppFixture"), PCWSTR(wide(&title).as_ptr())) }.unwrap();
        unsafe { PostMessageW(Some(app_window), WM_CLOSE, WPARAM(0), LPARAM(0)) }.unwrap();
        wait(&mut || {
            panel.tick();
            stopped.borrow().is_some() && !panel.launched_app.as_ref().unwrap().running()
        });
        unsafe { DestroyWindow(panel.window) }.unwrap();
        let unrelated_window = unsafe { FindWindowW(w!("QuietDeskLocalAppFixture"), PCWSTR(wide(&unrelated_title).as_ptr())) }.unwrap();
        unsafe { PostMessageW(Some(unrelated_window), WM_CLOSE, WPARAM(0), LPARAM(0)) }.unwrap();
        wait(&mut || !unrelated.running());
    }

    #[test]
    #[ignore = "opens synthetic panels on an isolated Windows or Wine desktop"]
    fn pending_shortcut_result_is_discarded_when_consent_ends() {
        use super::super::*;

        for trigger in ["end", "close", "different technician"] {
            let mut panel = build_window().unwrap();
            panel.show();
            let (decisions, mut approvals) = mpsc::unbounded_channel();
            let (stop, stopping) = watch::channel(None);
            let (ui, updates) = std::sync::mpsc::channel();
            panel.session = Some(Session { decisions, stop, updates });
            let permission = AppApproval::default();
            ui.send(Update::Confirm { identity: confirmation("Synthetic Technician"), error: None, app_cancelled: permission.0.clone() }).unwrap();
            panel.tick();
            let (late_result, pending) = std::sync::mpsc::channel();
            panel.app_launch = Some(pending);
            panel.window_mode = true;
            panel.choices(false, false);
            match trigger {
                "close" => panel.request_close(),
                "different technician" => {
                    ui.send(Update::Confirm { identity: confirmation("Another Technician"), error: None, app_cancelled: Arc::default() }).unwrap()
                }
                _ => panel.action(END),
            }
            panel.tick();
            assert!(stopping.borrow().is_some(), "{trigger}");
            assert!(permission.0.load(Ordering::Acquire), "{trigger}");
            assert!(late_result.send(Ok(None)).is_err(), "{trigger}");
            assert!(panel.candidates.is_none(), "{trigger}");
            assert!(approvals.try_recv().is_err(), "{trigger}");
            unsafe { DestroyWindow(panel.window) }.unwrap();
        }
    }
}
