//! Local permission state. Each paired connection and each microphone
//! request receives its own one-shot ID. A stale approval never transfers.
use super::*;
pub(super) mod tools;
use quietdesk_workspace_protocol::rpc::{PromptChoice, VisitAnswer, VisitPrompt};
use std::cell::{Ref, RefCell};
use std::rc::Rc;
use uuid::Uuid;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Phase {
    Idle,
    Preparing,
    Listening,
    Approval,
    Portal,
    Viewing,
    Controlling,
    Stopping,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Decision {
    View,
    Control,
    Files(Uuid),
    Mapping,
    AllowTarget,
    Deny,
    Withdraw,
    Disconnect,
    Stop,
}

pub(crate) struct Visit {
    pub id: String,
    pub address: SocketAddr,
    pub label: Option<String>,
}

pub(crate) struct State {
    tools: Option<tools::Tools>,
    pub phase: Phase,
    pub files: files::Files,
    pub(super) quality: StreamSettings,
    pub(super) mappings: Option<quietdesk_core::standalone_host::StandaloneHost>,
    pub access: Option<Arc<access::Access>>,
    pub error: Option<String>,
    pub notice: &'static str,
    pub bind: SocketAddr,
    pub visitor: Option<Visit>,
    pub prompt: Option<VisitPrompt>,
    pub key: Option<PairingKey>,
    pub mic: MicStatus,
    pub mic_id: Option<String>,
    pub control: bool,
    pub session_mic: bool,
    pub wayland: bool,
    pub(super) signal: Option<Decision>,
    allow_input: bool,
    mic_source: Option<MicPanel>,
    mic_epoch: u64,
}

impl State {
    pub fn running(&self) -> bool {
        self.phase != Phase::Idle
    }
    pub fn active(&self) -> bool {
        self.key.is_some() && self.phase != Phase::Stopping
    }
    pub fn serving(&self) -> bool {
        matches!(self.phase, Phase::Viewing | Phase::Controlling)
    }
}

#[derive(Clone)]
pub(crate) struct Attended(Rc<RefCell<State>>);

impl Attended {
    pub fn new(bind: SocketAddr, session_mic: bool, control: bool) -> Self {
        let wayland = std::env::var_os("XDG_SESSION_TYPE").is_some_and(|v| v == "wayland")
            || std::env::var_os("WAYLAND_DISPLAY").is_some();
        Self(Rc::new(RefCell::new(State {
            tools: None,
            phase: Phase::Idle,
            files: Default::default(),
            quality: StreamSettings::new(1280, 15, 3),
            mappings: None,
            access: None,
            bind,
            session_mic,
            control,
            wayland,
            notice: "",
            error: None,
            visitor: None,
            prompt: None,
            key: None,
            signal: None,
            allow_input: false,
            mic: MicStatus::Unavailable,
            mic_id: None,
            mic_source: None,
            mic_epoch: 0,
        })))
    }

    pub(super) fn mappings(
        &self,
    ) -> std::cell::RefMut<'_, Option<quietdesk_core::standalone_host::StandaloneHost>> {
        std::cell::RefMut::map(self.0.borrow_mut(), |s| &mut s.mappings)
    }
    pub fn files(&self) -> std::cell::RefMut<'_, files::Files> {
        std::cell::RefMut::map(self.0.borrow_mut(), |s| &mut s.files)
    }

    pub fn read(&self) -> Ref<'_, State> {
        self.0.borrow()
    }

    pub fn quality(&self, settings: StreamSettings) {
        self.0.borrow_mut().quality = settings;
    }
    pub fn configure(&self, bind: SocketAddr, mic: bool, control: bool) -> bool {
        let mut s = self.0.borrow_mut();
        if s.running() && (s.bind != bind || s.session_mic != mic) {
            return false;
        }
        s.bind = bind;
        s.session_mic = mic;
        s.control = control;
        if !control {
            if let Some(p) = &mut s.prompt {
                p.allow_input = false;
            }
            if s.signal == Some(Decision::Control) {
                s.signal = Some(Decision::View);
            }
            if s.phase == Phase::Controlling && s.signal.is_none() {
                s.signal = Some(Decision::Withdraw);
            }
        }
        true
    }

    pub fn start(
        &self,
        account: Option<Arc<dyn quietdesk_core::account::AccountBridge>>,
        english: bool,
        access: Option<Arc<access::Access>>,
    ) -> bool {
        let mut s = self.0.borrow_mut();
        if s.running() {
            return false;
        }
        s.access = access;
        s.phase = Phase::Preparing;
        s.error = None;
        s.signal = None;
        s.notice = "";
        let ui = self.clone();
        tokio::task::spawn_local(async move {
            let result = super::run_attended(&ui, account).await;
            ui.finished(result.err().map(|e|if english{"Cannot start or continue sharing. Check the active desktop, screen access and listening port.".into()}else{e.to_string()}));
        });
        true
    }

    fn finished(&self, error: Option<String>) {
        let mut s = self.0.borrow_mut();
        s.error = if s.phase == Phase::Stopping {
            None
        } else {
            error
        };
        s.key = None;
        s.files.close();
        s.mappings = None;
        s.access = None;
        s.phase = Phase::Idle;
        s.prompt = None;
        s.signal = None;
        s.visitor = None;
        s.tools = None;
        s.mic = MicStatus::Unavailable;
        s.mic_source = None;
        s.mic_id = None;
    }

    pub fn stop(&self) {
        let mut s = self.0.borrow_mut();
        if s.running() {
            s.tools = None;
            s.phase = Phase::Stopping;
            s.files.close();
            s.mappings = None;
            s.key = None;
            s.prompt = None;
            s.signal = Some(Decision::Stop);
        }
    }

    pub(super) fn listening(&self, key: &PairingKey, notice: &'static str) {
        let mut s = self.0.borrow_mut();
        if s.phase == Phase::Stopping {
            return;
        }
        s.phase = Phase::Listening;
        s.visitor = None;
        s.tools = None;
        s.prompt = None;
        s.key = Some(key.clone());
        s.notice = notice;
        s.signal = None;
    }

    pub(super) fn request(&self, address: SocketAddr, allow_input: bool) {
        let mut s = self.0.borrow_mut();
        if s.phase == Phase::Stopping {
            return;
        }
        let id = Uuid::new_v4().to_string();
        s.phase = Phase::Approval;
        s.allow_input = allow_input;
        s.prompt = Some(VisitPrompt {
            id: id.clone(),
            peer: address.ip().to_string(),
            microphone: false,
            folder: None,
            mapping: None,
            target: None,
            allow_input: allow_input && s.control,
        });
        s.visitor = Some(Visit {
            id,
            address,
            label: None,
        });
    }
    pub(super) fn request_account(
        &self,
        address: SocketAddr,
        allow_input: bool,
        label: &str,
        same_account: bool,
        target: Option<String>,
    ) {
        self.request(address, allow_input);
        let mut s = self.0.borrow_mut();
        if let Some(visit) = &mut s.visitor {
            visit.label = Some(label.to_owned())
        }
        let folder = s
            .files
            .generation()
            .and_then(|_| s.files.view(false).folder);
        if let Some(prompt) = &mut s.prompt {
            prompt.peer = label.to_owned();
            if same_account && target.is_none() {
                prompt.mapping = Some(true);
                prompt.folder = folder;
            }
            prompt.target = target;
        }
    }
    pub(super) fn admitted(&self, address: SocketAddr, label: String) -> bool {
        let mut s = self.0.borrow_mut();
        if s.phase != Phase::Listening || s.signal.is_some() {
            return false;
        }
        s.visitor = Some(Visit {
            id: Uuid::new_v4().to_string(),
            address,
            label: Some(label),
        });
        s.prompt = None;
        true
    }

    pub fn answer(&self, answer: VisitAnswer) -> bool {
        let mut s = self.0.borrow_mut();
        if matches!(
            answer.choice,
            PromptChoice::StopMicrophone | PromptChoice::AllowMicrophone
        ) {
            if !s.serving() || s.mic_id.as_ref() != Some(&answer.id) {
                return false;
            }
            let Some(source) = s.mic_source.clone() else {
                return false;
            };
            let mut mic = source.lock().unwrap();
            if mic.id != s.mic_epoch || !mic.status.in_use() || mic.action.is_some() {
                return false;
            }
            let action = match answer.choice {
                PromptChoice::StopMicrophone => MicAction::Stop,
                PromptChoice::AllowMicrophone if mic.status == MicStatus::Pending => {
                    MicAction::Accept
                }
                _ => return false,
            };
            mic.action = Some((mic.id, action));
            s.prompt = None;
            s.mic_id = None;
            return true;
        }
        let Some(p) = s
            .prompt
            .as_ref()
            .filter(|p| !p.microphone && p.id == answer.id && s.phase == Phase::Approval)
        else {
            return false;
        };
        let choice = match answer.choice {
            PromptChoice::View if p.target.is_none() => Decision::View,
            PromptChoice::AllowTarget if p.target.is_some() => Decision::AllowTarget,
            PromptChoice::Files if p.folder.is_some() && p.folder == s.files.view(false).folder => {
                let Some(id) = s.files.generation() else {
                    return false;
                };
                Decision::Files(id)
            }
            PromptChoice::Mapping if p.mapping == Some(true) => Decision::Mapping,
            PromptChoice::Control
                if p.target.is_none() && p.allow_input && s.control && s.allow_input =>
            {
                Decision::Control
            }
            PromptChoice::Deny => Decision::Deny,
            _ => return false,
        };
        s.prompt = None;
        s.signal = Some(choice);
        true
    }

    pub fn visitor(&self, id: &str, withdraw: bool) -> bool {
        let mut s = self.0.borrow_mut();
        if !s.serving() || s.visitor.as_ref().is_none_or(|v| v.id != id) || s.signal.is_some() {
            return false;
        }
        if withdraw && s.phase != Phase::Controlling {
            return false;
        }
        s.signal = Some(if withdraw {
            Decision::Withdraw
        } else {
            Decision::Disconnect
        });
        true
    }

    pub(super) fn poll(&self) -> Option<Decision> {
        let mut s = self.0.borrow_mut();
        if s.phase == Phase::Stopping {
            return Some(Decision::Stop);
        }
        s.signal.take()
    }

    pub(super) fn phase(&self, phase: Phase) {
        let mut s = self.0.borrow_mut();
        if s.phase != Phase::Stopping {
            s.phase = phase;
        }
    }

    pub(super) fn microphone(&self, source: Option<MicPanel>, epoch: u64, status: MicStatus) {
        let mut s = self.0.borrow_mut();
        if s.phase == Phase::Stopping {
            return;
        }
        s.mic_source = source;
        s.mic_epoch = epoch;
        s.mic = status;
        s.mic_id = status.in_use().then(|| Uuid::new_v4().to_string());
        s.prompt = if status == MicStatus::Pending {
            s.visitor.as_ref().map(|v| VisitPrompt {
                id: s.mic_id.clone().unwrap(),
                peer: v
                    .label
                    .clone()
                    .unwrap_or_else(|| v.address.ip().to_string()),
                microphone: true,
                folder: None,
                mapping: None,
                target: None,
                allow_input: false,
            })
        } else {
            None
        };
    }
}

#[cfg(test)]
pub(crate) async fn annotation_fixture(ui: &Attended, address: SocketAddr) -> Result<()> {
    assert_eq!(
        std::env::var("QUIETDESK_ISOLATED_X11_CHECK").as_deref(),
        Ok("1")
    );
    share(
        address,
        ui,
        Source::X11(Screen::open()?),
        None,
        None,
        || None,
        None,
    )
    .await
}

#[cfg(test)]
pub(crate) async fn account_fixture(
    ui: &Attended,
    address: SocketAddr,
    kernel: Arc<crate::account::Bridge>,
) -> Result<()> {
    assert_eq!(
        std::env::var("QUIETDESK_ISOLATED_X11_CHECK").as_deref(),
        Ok("1")
    );
    let state = kernel.request("account.state", serde_json::json!({}))?;
    ui.0.borrow_mut().access = access::Access::new(kernel.clone(), &state);
    let source = Source::X11(Screen::open()?);
    share(address, ui, source, None, None, || None, Some(kernel)).await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> Attended {
        Attended::new("127.0.0.1:5908".parse().unwrap(), true, true)
    }
    #[test]
    fn old_or_repeated_approval_cannot_grant_control() {
        let ui = fixture();
        let peer = "127.0.0.1:5011".parse().unwrap();
        ui.request(peer, true);
        let id = ui.read().prompt.as_ref().unwrap().id.clone();
        let control = VisitAnswer {
            id: id.clone(),
            choice: PromptChoice::Control,
        };
        ui.listening(&PairingKey::generate().unwrap(), "");
        ui.request(peer, true);
        assert!(!ui.answer(control));
        let next = ui.read().prompt.as_ref().unwrap().id.clone();
        let addr = ui.read().bind;
        ui.configure(addr, true, false);
        assert!(!ui.answer(VisitAnswer {
            id: next.clone(),
            choice: PromptChoice::Control
        }));
        let view = VisitAnswer {
            id: next,
            choice: PromptChoice::View,
        };
        assert!(ui.answer(view.clone()));
        assert!(!ui.answer(view));
        assert!(ui.poll() == Some(Decision::View));
        ui.stop();
        assert!(!ui.admitted(peer, "late".into()));
        assert!(ui.poll() == Some(Decision::Stop));
        assert!(ui.read().key.is_none());
        assert!(ui.read().prompt.is_none());
    }

    #[test]
    fn microphone_requests_are_bound_to_backend_epoch_and_visitor() {
        let ui = fixture();
        ui.request("127.0.0.1:5012".parse().unwrap(), false);
        ui.phase(Phase::Viewing);
        let source = MicPanel::default();
        {
            let mut mic = source.lock().unwrap();
            mic.id = 6;
            mic.status = MicStatus::Pending;
        }
        ui.microphone(Some(source.clone()), 6, MicStatus::Pending);
        let id = ui.read().prompt.as_ref().unwrap().id.clone();
        assert!(!ui.answer(VisitAnswer {
            id: id.clone(),
            choice: PromptChoice::Control
        }));
        source.lock().unwrap().id = 7;
        assert!(!ui.answer(VisitAnswer {
            id,
            choice: PromptChoice::AllowMicrophone
        }));
        ui.microphone(Some(source.clone()), 7, MicStatus::Pending);
        let id = ui.read().prompt.as_ref().unwrap().id.clone();
        assert!(ui.answer(VisitAnswer {
            id,
            choice: PromptChoice::AllowMicrophone
        }));
        assert!(matches!(
            source.lock().unwrap().action,
            Some((7, MicAction::Accept))
        ));
    }

    #[tokio::test]
    #[ignore = "Requires an isolated Xvfb on a disposable Linux machine"]
    async fn isolated_x11_admission_and_revocation() {
        use quietdesk_core::{messages::Hello, viewer::read_initial_hello};
        assert_eq!(
            std::env::var("QUIETDESK_ISOLATED_X11_CHECK").as_deref(),
            Ok("1")
        );
        let address = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap();
        let ui = Attended::new(address, false, true);
        let source = Source::X11(Screen::open().unwrap());
        let preferred = StreamSettings::new(1280, 10, 1);
        ui.quality(preferred);
        let host = share(address, &ui, source, None, None, || None, None);
        let client = async {
            let until = |phase| {
                let ui = &ui;
                async move {
                    while ui.read().phase != phase {
                        time::sleep(TICK).await;
                    }
                }
            };
            until(Phase::Listening).await;
            let key = ui.read().key.clone().unwrap();
            let directory = std::env::temp_dir().join(Uuid::new_v4().to_string());
            let root = directory.join("served");
            std::fs::create_dir_all(&root).unwrap();
            std::fs::write(root.join("receipt"), "data").unwrap();
            ui.files()
                .select(files::Folder::prepare(root, "Test".into()).unwrap());
            assert!(ui.files().enable());
            let mut seen = std::collections::HashSet::new();
            for choice in [
                PromptChoice::Deny,
                PromptChoice::View,
                PromptChoice::Control,
            ] {
                let mut stream = tls::connect("127.0.0.1", address.port(), &key)
                    .await
                    .unwrap();
                until(Phase::Approval).await;
                let id = ui.read().prompt.as_ref().unwrap().id.clone();
                assert!(seen.insert(id.clone()));
                assert!(ui.answer(VisitAnswer {
                    id: id.clone(),
                    choice
                }));
                if choice != PromptChoice::Deny {
                    let hello: Hello = read_initial_hello(&mut stream)
                        .await
                        .unwrap()
                        .read_json()
                        .unwrap();
                    assert_eq!(hello.can_control, choice == PromptChoice::Control);
                    assert!(hello.width > 0 && hello.height > 0);
                    assert_eq!(hello.settings, preferred);
                    if hello.can_control {
                        time::timeout(
                            Duration::from_secs(8),
                            tools::tests::tools_check(&ui, &id, &mut stream),
                        )
                        .await
                        .expect("tool exchange timed out");
                    }
                    let standalone = tls::connect_files("127.0.0.1", address.port(), &key)
                        .await
                        .unwrap();
                    let mut file = quietdesk_core::file_transfer::FileTransferViewer::connect(
                        standalone, "Test",
                    )
                    .await
                    .unwrap();
                    assert_eq!(
                        file.list("/".into()).await.unwrap().entries[0].name,
                        "receipt"
                    );
                    if hello.can_control {
                        assert!(ui.visitor(&id, true));
                        time::timeout(Duration::from_secs(3), until(Phase::Viewing))
                            .await
                            .expect("input was not revoked");
                    }
                    assert!(ui.visitor(&id, false));
                }
                until(Phase::Listening).await;
                assert!(!ui.visitor(&id, false));
            }
            ui.stop();
            assert!(ui.read().key.is_none() && !ui.files().view(true).enabled);
            std::fs::remove_dir_all(directory).unwrap();
        };
        let (result, ()) = time::timeout(Duration::from_secs(18), async {
            tokio::join!(host, client)
        })
        .await
        .unwrap();
        result.unwrap();
        ui.finished(None);
        assert!(tokio::net::TcpStream::connect(address).await.is_err());
        assert!(!ui.read().running());
    }
}
