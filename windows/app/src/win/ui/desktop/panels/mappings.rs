use super::*;
use crate::win::account_routes::{ViewerTarget, ViewerToolsRoute};
use crate::win::tool_route::{Paired, ToolRoute};
use quietdesk_core::port_mapping::{PortMappingState, PortMappingTarget, PortMappingViewer};
use quietdesk_desktop_native::mappings::{destination, draft};
use tokio::sync::oneshot;
use tokio::task::AbortHandle;

#[derive(Default)]
pub(in crate::win::ui) struct Mappings {
    rules: Vec<Rule>,
    session: Option<(Uuid, String, ViewerToolsRoute)>,
    editor: Option<rpc::MappingForm>,
    paired: Option<(Uuid, String, Paired)>,
}
struct Rule {
    id: Uuid,
    account: Option<Membership>,
    session: bool,
    description: String,
    status: String,
    route: Option<ToolRoute>,
    pending: Option<(oneshot::Receiver<quietdesk_core::error::Result<ToolRoute>>, AbortHandle)>,
    target: Option<(PortMappingTarget, u16, tokio::runtime::Handle)>,
    viewer: Option<PortMappingViewer>,
}

impl Drop for Rule {
    fn drop(&mut self) {
        if let Some((_, pending)) = self.pending.take() {
            pending.abort();
        }
        if let Some(viewer) = self.viewer.take() {
            viewer.stop();
        }
    }
}

impl Rule {
    fn poll(&mut self) {
        if let Some((pending, _)) = &mut self.pending {
            match pending.try_recv() {
                Ok(Ok(route)) => self.route = Some(route),
                Ok(Err(error)) => self.status = error.to_string(),
                Err(oneshot::error::TryRecvError::Closed) => self.status = t("授权已结束", "Authorization ended").into(),
                Err(oneshot::error::TryRecvError::Empty) => return,
            }
            self.pending = None;
        }
        if self.route.as_ref().is_some_and(|route| !route.active()) {
            self.status = t("账号或会话授权已结束，映射已停止。", "Authorization ended. Mapping stopped.").into();
            self.route = None;
        }
        if self.route.is_none() {
            self.viewer = None;
            return;
        }
        if let Some((target, local, runtime)) = self.target.take()
            && let Some(route) = self.route.clone()
        {
            let _runtime = runtime.enter();
            self.viewer = Some(PortMappingViewer::start_routed(target, local, move || {
                let route = route.clone();
                async move { route.connect_mapping().await }
            }));
        }
        if let Some(viewer) = &self.viewer {
            self.status = match viewer.current_state() {
                PortMappingState::Authorizing => t("正在等待被控端确认…", "Waiting for remote approval…").into(),
                PortMappingState::Listening { port, connections } => format!("127.0.0.1:{port} · {connections} {}", t("条连接", "connections")),
                PortMappingState::TargetFailed { port, reason } => format!("127.0.0.1:{port} · {reason}"),
                PortMappingState::Failed(reason) => {
                    self.viewer = None;
                    self.route = None;
                    reason
                }
                PortMappingState::Stopped => {
                    self.viewer = None;
                    self.route = None;
                    t("映射已停止", "Mapping stopped").into()
                }
            }
        }
    }
}

impl Mappings {
    pub(in crate::win::ui) fn use_session(&mut self, name: String, route: ViewerToolsRoute) {
        let id = Uuid::new_v4();
        self.session = Some((id, name, route));
        self.editor = Some(draft(id.to_string(), true));
    }

    pub(super) fn select_device(&mut self, id: Uuid) {
        self.editor = Some(draft(id.to_string(), false));
    }
    pub(super) fn paired(&mut self, name: String, endpoint: Paired) {
        let id = Uuid::new_v4();
        self.paired = Some((id, name, endpoint));
        self.editor = Some(draft(id.to_string(), false));
    }

    pub(super) fn leave(&mut self) {
        self.paired = None;
        self.session = None;
        self.editor = None;
    }
    pub(in crate::win::ui) fn tick(&mut self, main: &Main) {
        if self.rules.is_empty() {
            return;
        }
        let member = main.account.get().and_then(|account| account.current_snapshot()).and_then(|state| state.membership());
        self.rules.retain(|rule| rule.account.is_none() || rule.account == member);
        for rule in &mut self.rules {
            rule.poll();
        }
    }
    pub(in crate::win::ui) fn running(&self) -> bool {
        self.rules.iter().any(|r| r.pending.is_some() || r.viewer.is_some())
    }

    fn devices(&self, main: &Main, owner: Option<&Membership>) -> Vec<rpc::MappingDevice> {
        let mut devices = vec![];
        if let Some((id, name, route)) = &self.session {
            if route.active() {
                devices.push(rpc::MappingDevice { id: id.to_string(), name: name.clone(), routes: vec![], connected: true });
            }
        } else if let Some((id, name, _)) = &self.paired {
            devices.push(rpc::MappingDevice { id: id.to_string(), name: name.clone(), routes: vec![], connected: false });
        } else if let Some(state) = main.account.get().and_then(|a| a.current_snapshot())
            && owner.is_some()
            && owner == state.membership().as_ref()
            && !main.account_ui.dirty
        {
            for peer in state.devices.iter().filter(|p| !p.local && p.represented_by.is_none() && p.status == DeviceStatus::Connectable) {
                devices.push(rpc::MappingDevice {
                    id: peer.device.uuid.to_string(),
                    name: format!("{} · ID {}", peer.device.name, peer.device.nid),
                    routes: vec![],
                    connected: false,
                });
            }
        }
        devices
    }

    pub(super) fn view(&mut self, main: &Main, owner: Option<&Membership>) -> rpc::MappingState {
        self.tick(main);
        let devices = self.devices(main, owner);
        let rules = self
            .rules
            .iter()
            .map(|rule| rpc::MappingRule {
                id: rule.id.to_string(),
                name: rule.description.clone(),
                detail: None,
                status: rule.status.clone(),
                enabled: rule.viewer.is_some() || rule.pending.is_some(),
                device: None,
                route: None,
                session: rule.session,
            })
            .collect();
        rpc::MappingState { persistent: false, devices, rules, editor: self.editor.clone(), access: None, error: None }
    }

    pub(super) fn apply(&mut self, main: &Main, owner: Option<&Membership>, operation: Operation) -> Result<(), Failure> {
        let form = match operation {
            Operation::LeaveMapping if self.editor.is_some() => {
                self.editor = None;
                return Ok(());
            }
            Operation::AddMapping if self.editor.is_none() => {
                let devices = self.devices(main, owner);
                let device = devices.first().ok_or("stale")?;
                self.editor = Some(draft(device.id.clone(), self.session.is_some()));
                return Ok(());
            }
            Operation::ChangeMapping(input) if self.editor.is_none() => {
                let index = self.rules.iter().position(|r| r.id.to_string() == input.id).ok_or("stale")?;
                let rule = &self.rules[index];
                let active = rule.viewer.is_some() || rule.pending.is_some();
                if input.step != if active { rpc::MappingStep::Stop } else { rpc::MappingStep::Remove } {
                    return Err("stale".into());
                }
                self.rules.remove(index);
                return Ok(());
            }
            Operation::SaveMapping(input) if input.start && self.editor.is_some() => input.form,
            _ => return Err("stale".into()),
        };
        if !self.devices(main, owner).iter().any(|d| d.id == form.device && d.connected == form.session) {
            return Err(Failure::field("device", t("请重新选择设备。", "Select a current device.")));
        }
        let (target, local) = destination(&form, english())?;
        let mut rule = Rule {
            id: Uuid::new_v4(),
            account: None,
            session: form.session,
            description: format!("{}:{}", target.host(), target.port()),
            status: t("正在等待授权…", "Waiting for authorization…").into(),
            route: None,
            pending: None,
            target: None,
            viewer: None,
        };
        if form.session {
            let (_, name, route) = self.session.as_ref().filter(|(id, _, route)| id.to_string() == form.device && route.active()).ok_or("stale")?;
            rule.description = format!("{name} → {}", rule.description);
            let route = route.clone();
            let (tx, rx) = oneshot::channel();
            let task = main.runtime.spawn(async move {
                let result = route.confirm_traffic(quietdesk_core::traffic::Tool::Port, None).await.map(|()| route);
                let _ = tx.send(result.map(ToolRoute::account));
            });
            rule.pending = Some((rx, task.abort_handle()));
        } else if let Some((_, name, endpoint)) = self.paired.as_ref().filter(|(id, _, _)| id.to_string() == form.device) {
            rule.description = format!("{name} → {}", rule.description);
            rule.account = endpoint.owner();
            let endpoint = endpoint.clone();
            let (tx, rx) = oneshot::channel();
            let task = main.runtime.spawn(async move {
                let _ = tx.send(endpoint.open().await);
            });
            rule.pending = Some((rx, task.abort_handle()));
        } else {
            let id = form.device.parse::<Uuid>().map_err(|_| "stale")?;
            let account = main.account.get().ok_or("stale")?;
            let state = account.current_snapshot().ok_or("stale")?;
            let member = state.membership().filter(|m| Some(m) == owner).ok_or("stale")?;
            let peer = state
                .devices
                .iter()
                .find(|p| p.device.uuid == id && !p.local && p.represented_by.is_none() && p.status == DeviceStatus::Connectable)
                .ok_or("stale")?;
            rule.description = format!("{} → {}", peer.device.name, rule.description);
            rule.account = Some(member.clone());
            let endpoint = ViewerTarget::new(account, member, peer.device.nid, Some(id), None, None);
            let (tx, rx) = oneshot::channel();
            let task = main.runtime.spawn(async move {
                let _ = tx.send(endpoint.open_account_tools(quietdesk_core::traffic::Tool::Port).await.map(ToolRoute::account));
            });
            rule.pending = Some((rx, task.abort_handle()));
        }
        rule.target = Some((target, local, main.runtime.clone()));
        rule.poll();
        self.rules.push(rule);
        self.editor = None;
        Ok(())
    }
}

#[test]
fn leaving_the_page_preserves_pending_routes_and_stop_aborts_authorization() {
    let runtime = tokio::runtime::Builder::new_current_thread().build().unwrap();
    let (_tx, rx) = oneshot::channel();
    let task = runtime.spawn(std::future::pending::<()>());
    let mut state = Mappings::default();
    state.rules.push(Rule {
        id: Uuid::new_v4(),
        account: None,
        session: false,
        description: String::new(),
        status: String::new(),
        route: None,
        pending: Some((rx, task.abort_handle())),
        target: None,
        viewer: None,
    });
    state.leave();
    assert!(state.running());
    state.rules.clear();
    assert!(!state.running());
    assert!(runtime.block_on(task).unwrap_err().is_cancelled());
}

#[tokio::test]
#[ignore = "requires an isolated loopback test network"]
async fn paired_mapping_requires_specific_approval_and_survives_leaving_the_page() {
    use quietdesk_core::{
        pairing::PairingKey,
        standalone_host::StandaloneHost,
        tls::{Acceptor, CredentialScope},
    };
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};
    use tokio::time::{Duration, sleep, timeout};
    assert_eq!(std::env::var("QUIETDESK_ISOLATED_FILE_CHECK").as_deref(), Ok("1"));
    timeout(Duration::from_secs(30), async {
        let echo = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let target = PortMappingTarget::new("127.0.0.1", echo.local_addr().unwrap().port()).unwrap();
        let echo_task = tokio::spawn(async move {
            let (mut socket, _) = echo.accept().await.unwrap();
            let (mut read, mut write) = socket.split();
            let _ = tokio::io::copy(&mut read, &mut write).await;
        });
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let key = PairingKey::generate().unwrap();
        let id = Uuid::new_v4();
        // Simulate a host with standalone mapping explicitly enabled. The Windows
        // production listener still refuses mappings under a desktop-only grant.
        let acceptor = Acceptor::new_trusted_scoped(id, &key, CredentialScope::Full).unwrap();
        let approved = target.clone();
        let host = tokio::spawn(async move {
            let mut service = StandaloneHost::new(None);
            loop {
                let (socket, _) = listener.accept().await.unwrap();
                let (role, stream) = acceptor.accept_channel(socket).await.unwrap();
                let approved = approved.clone();
                service.accept(
                    stream,
                    role,
                    id,
                    || true,
                    move |request| {
                        let (tx, rx) = oneshot::channel();
                        tx.send(request == approved).unwrap();
                        rx
                    },
                );
            }
        });
        let endpoint = Paired::direct("127.0.0.1".into(), port, key).unwrap();
        let route = endpoint.clone().open().await.unwrap();
        let mut mappings = Mappings::default();
        mappings.paired("Test".into(), endpoint);
        for allow in [false, true] {
            let dest = if allow { target.clone() } else { PortMappingTarget::new("127.0.0.1", 1).unwrap() };
            let mut rule = Rule {
                id: Uuid::new_v4(),
                account: None,
                session: false,
                description: String::new(),
                status: String::new(),
                route: Some(route.clone()),
                pending: None,
                target: Some((dest, 0, tokio::runtime::Handle::current())),
                viewer: None,
            };
            loop {
                rule.poll();
                if !rule.viewer.as_ref().is_some_and(|viewer| matches!(viewer.current_state(), PortMappingState::Authorizing)) {
                    break;
                }
                sleep(Duration::from_millis(10)).await;
            }
            if !allow {
                assert!(rule.viewer.is_none());
                continue;
            }
            let local = rule.viewer.as_ref().unwrap().bound_local_port();
            mappings.rules.push(rule);
            mappings.leave();
            assert!(mappings.running());
            let mut socket = TcpStream::connect(("127.0.0.1", local)).await.unwrap();
            socket.write_all(b"loopback").await.unwrap();
            let mut buffer = [0u8; 8];
            socket.read_exact(&mut buffer).await.unwrap();
            assert_eq!(&buffer, b"loopback");
            mappings.rules.clear();
            assert!(!mappings.running());
        }
        echo_task.abort();
        host.abort();
    })
    .await
    .unwrap();
}
