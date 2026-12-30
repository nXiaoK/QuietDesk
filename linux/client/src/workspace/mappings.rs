use super::tools::{Peer, Route};
use super::*;
use quietdesk_core::port_mapping::{PortMappingState, PortMappingTarget, PortMappingViewer};
use quietdesk_core::traffic::Tool;
use quietdesk_desktop_native::mappings::{destination, draft};
use quietdesk_desktop_native::spending::Approval;
use rpc::{MappingStep, Operation};
use tokio::{sync::oneshot, task::AbortHandle};

#[derive(Default)]
pub(super) struct Mappings {
    pub editor: Option<rpc::MappingForm>,
    pub paired: Option<Peer>,
    rules: Vec<Rule>,
}

struct Rule {
    id: String,
    title: String,
    peer: Peer,
    status: String,
    pending: Option<Authorization>,
    live: Option<(Route, PortMappingViewer)>,
}
struct Authorization {
    abort: AbortHandle,
    reply: oneshot::Receiver<quietdesk_core::error::Result<Route>>,
    local: u16,
    target: PortMappingTarget,
}

impl Drop for Authorization {
    fn drop(&mut self) {
        self.abort.abort();
    }
}

impl Rule {
    fn start(
        peer: Peer,
        target: PortMappingTarget,
        local: u16,
        approval: Approval,
        en: bool,
    ) -> Self {
        let title = format!("{} → {}:{}", peer.name, target.host(), target.port());
        let worker = peer.clone();
        let (tx, reply) = oneshot::channel();
        let abort = tokio::task::spawn_local(async move {
            let _ = tx.send(worker.open(Tool::Port, approval, en).await);
        })
        .abort_handle();
        Self {
            id: token(),
            peer,
            title,
            status: if en {
                "Waiting for authorization…"
            } else {
                "正在等待授权…"
            }
            .into(),
            pending: Some(Authorization {
                abort,
                reply,
                local,
                target,
            }),
            live: None,
        }
    }

    fn active(&self) -> bool {
        self.pending.is_some() || self.live.is_some()
    }

    fn tick(&mut self, inventory: &Inventory, en: bool) {
        if !self.active() {
            return;
        }
        let t = |zh: &str, en_text: &str| {
            if en {
                en_text.to_owned()
            } else {
                zh.to_owned()
            }
        };
        if !self.peer.valid(inventory)
            || self.live.as_ref().is_some_and(|(r, _)| !r.valid(inventory))
        {
            self.pending = None;
            self.live = None;
            self.status = t(
                "授权已到期，映射已停止。",
                "Authorization expired. Mapping stopped.",
            );
            return;
        }
        if let Some(task) = &mut self.pending {
            match task.reply.try_recv() {
                Err(oneshot::error::TryRecvError::Empty) => return,
                Ok(Ok(route)) if route.valid(inventory) => {
                    let link = route.clone();
                    let viewer = PortMappingViewer::start_routed(
                        task.target.clone(),
                        task.local,
                        move || {
                            let route = link.clone();
                            async move { route.stream(Tool::Port).await }
                        },
                    );
                    self.live = Some((route, viewer));
                }
                Ok(Err(e)) => self.status = e.to_string(),
                _ => self.status = t("授权已结束", "Authorization ended"),
            }
            self.pending = None;
        }
        if let Some((route, viewer)) = &self.live {
            let price = match route.platform {
                None => t("免费", "Free"),
                Some(true) => t("平台日配额", "Platform quota"),
                Some(false) => t("互助 1∶1", "Community 1:1"),
            };
            self.status = match viewer.current_state() {
                PortMappingState::Authorizing => t("等待远端批准…", "Waiting for remote approval…"),
                PortMappingState::Listening { port, connections } => format!(
                    "127.0.0.1:{port} · {connections} {} · {price}",
                    t("条连接", "connections")
                ),
                PortMappingState::TargetFailed { port, reason } => {
                    format!("127.0.0.1:{port} · {reason}")
                }
                PortMappingState::Failed(reason) => {
                    self.live = None;
                    reason
                }
                PortMappingState::Stopped => {
                    self.live = None;
                    t("已停止", "Stopped")
                }
            }
        }
    }
}

impl Mappings {
    pub fn tick(&mut self, inventory: &Inventory, en: bool) {
        for rule in &mut self.rules {
            rule.tick(inventory, en);
        }
        self.rules.retain(|r| r.peer.valid(inventory));
    }
    pub fn leave(&mut self) {
        self.editor = None;
        self.paired = None;
    }
    pub fn select(&mut self, peer: Peer) {
        self.editor = Some(draft(peer.id.clone(), false));
        self.paired = Some(peer);
    }
    pub fn running(&self) -> bool {
        self.rules.iter().any(Rule::active)
    }
}

impl Desk {
    fn mapping_peers(&self) -> Vec<Peer> {
        if let Some(peer) = self.mappings.paired.as_ref() {
            return peer
                .valid(&self.account)
                .then(|| peer.clone())
                .into_iter()
                .collect();
        }
        self.tool_peers()
    }
    pub fn mapping_view(&self) -> rpc::MappingState {
        let devices = self
            .mapping_peers()
            .into_iter()
            .map(|p| rpc::MappingDevice {
                id: p.id,
                name: p.name,
                routes: vec![],
                connected: false,
            })
            .collect();
        let rules = self
            .mappings
            .rules
            .iter()
            .map(|r| rpc::MappingRule {
                id: r.id.clone(),
                name: r.title.clone(),
                status: r.status.clone(),
                enabled: r.active(),
                session: false,
                detail: None,
                device: None,
                route: None,
            })
            .collect();
        rpc::MappingState {
            persistent: false,
            devices,
            rules,
            editor: self.mappings.editor.clone(),
            access: None,
            error: None,
        }
    }
    pub fn change_mapping(&mut self, operation: Operation) -> Result<(), Failure> {
        let editing = self.mappings.editor.is_some();
        match operation {
            Operation::LeaveMapping if editing => self.mappings.leave(),
            Operation::AddMapping if !editing => {
                let peers = self.mapping_peers();
                self.mappings.editor = Some(draft(peers.first().ok_or("stale")?.id.clone(), false));
            }
            Operation::ChangeMapping(value) if !editing => {
                let index = self
                    .mappings
                    .rules
                    .iter()
                    .position(|r| r.id == value.id)
                    .ok_or("stale")?;
                if value.step
                    != if self.mappings.rules[index].active() {
                        MappingStep::Stop
                    } else {
                        MappingStep::Remove
                    }
                {
                    return Err("stale".into());
                }
                self.mappings.rules.remove(index);
            }
            Operation::SaveMapping(input) if editing && input.start && !input.form.session => {
                if self.mappings.rules.len() >= 64 {
                    return Err("busy".into());
                }
                let peer = self
                    .mapping_peers()
                    .into_iter()
                    .find(|p| p.id == input.form.device)
                    .ok_or_else(|| {
                        Failure::field(
                            "device",
                            self.t("请选择当前设备。", "Select a current device."),
                        )
                    })?;
                let (target, local) = destination(&input.form, self.prefs.english())?;
                let rule = Rule::start(
                    peer,
                    target,
                    local,
                    self.spend.clone(),
                    self.prefs.english(),
                );
                self.mappings.rules.push(rule);
                self.mappings.leave();
            }
            _ => return Err("stale".into()),
        }
        Ok(())
    }
}

#[tokio::test]
async fn loopback_refusal_acceptance_page_switch_and_stop() {
    use quietdesk_core::{
        PairingKey,
        invitation::ConnectionInvitation,
        standalone_host::StandaloneHost,
        tls::{Acceptor, CredentialScope},
    };
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::{TcpListener, TcpStream},
        time::{sleep, timeout},
    };
    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            timeout(Duration::from_secs(20), async {
                let echo = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
                let target =
                    PortMappingTarget::new("127.0.0.1", echo.local_addr().unwrap().port()).unwrap();
                let forward = tokio::spawn(async move {
                    let (mut conn, _) = echo.accept().await.unwrap();
                    let (mut rx, mut tx) = conn.split();
                    let _ = tokio::io::copy(&mut rx, &mut tx).await;
                });
                let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
                let key = PairingKey::generate().unwrap();
                let peer = Peer::paired(
                    ConnectionInvitation::new(
                        "127.0.0.1",
                        listener.local_addr().unwrap().port(),
                        &key,
                    )
                    .unwrap(),
                );
                let owner = Uuid::new_v4();
                let acceptor =
                    Acceptor::new_trusted_scoped(owner, &key, CredentialScope::Full).unwrap();
                let allowed = target.clone();
                let host = tokio::spawn(async move {
                    let mut service = StandaloneHost::new(None);
                    loop {
                        let (tcp, _) = listener.accept().await.unwrap();
                        let (role, stream) = acceptor.accept_channel(tcp).await.unwrap();
                        let destination = allowed.clone();
                        service.accept(
                            stream,
                            role,
                            owner,
                            || true,
                            move |requested| {
                                let (tx, rx) = oneshot::channel();
                                tx.send(requested == destination).unwrap();
                                rx
                            },
                        );
                    }
                });
                let inventory = Inventory::offline();
                for approve in [false, true] {
                    let remote = if approve {
                        target.clone()
                    } else {
                        PortMappingTarget::new("127.0.0.1", 1).unwrap()
                    };
                    let mut state = Mappings::default();
                    state.select(peer.clone());
                    state.rules.push(Rule::start(
                        peer.clone(),
                        remote,
                        0,
                        Approval::default(),
                        true,
                    ));
                    state.leave();
                    assert!(state.running());
                    let port = loop {
                        state.tick(&inventory, true);
                        if !state.running() {
                            break None;
                        }
                        if let Some((_, v)) = &state.rules[0].live
                            && matches!(v.current_state(), PortMappingState::Listening { .. })
                        {
                            break Some(v.bound_local_port());
                        }
                        sleep(Duration::from_millis(12)).await;
                    };
                    if !approve {
                        assert!(port.is_none());
                        continue;
                    }
                    let port = port.unwrap();
                    let mut conn = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
                    let bytes = b"QuietDesk isolated Linux example";
                    conn.write_all(bytes).await.unwrap();
                    let mut reply = vec![0; bytes.len()];
                    conn.read_exact(&mut reply).await.unwrap();
                    assert_eq!(&reply, bytes);
                    state.rules.clear();
                    while TcpStream::connect(("127.0.0.1", port)).await.is_ok() {
                        sleep(Duration::from_millis(12)).await;
                    }
                }
                forward.abort();
                host.abort();
            })
            .await
            .unwrap();
        })
        .await;
}
