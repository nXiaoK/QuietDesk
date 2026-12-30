use super::*;
use quietdesk_core::{port_mapping::PortMappingTarget, standalone_host::StandaloneHost};

#[derive(Clone)]
pub(super) struct Grant {
    pub access: Arc<Access>,
    pub id: Uuid,
    pub decision: Decision,
    pub peer: SocketAddr,
    pub label: String,
}
impl Grant {
    pub fn valid(&self) -> bool {
        self.access.state.lock().is_ok_and(|s| {
            s.tickets.get(&self.id).is_some_and(|ticket| {
                ticket.decision == self.decision
                    && ticket.expires > Instant::now()
                    && ticket.guest.session.is_none()
                    && ticket.credential.scope == CredentialScope::Full
                    && s.permits(&ticket.guest)
            })
        })
    }
    pub fn serve(self, ui: &Attended, stream: tls::SecureStream, targets: mpsc::Sender<Forward>) {
        if !self.valid() || !ui.read().active() {
            return;
        }
        match self.decision {
            Decision::Files(generation) => {
                ui.files()
                    .account(generation, stream, self.id, Arc::new(move || self.valid()));
            }
            Decision::Mapping => {
                let grant = self.clone();
                let mut mappings = ui.mappings();
                let host = mappings.get_or_insert_with(|| StandaloneHost::new(None));
                host.accept(
                    stream,
                    ChannelRole::Mapping,
                    self.id,
                    move || self.valid(),
                    move |target| {
                        let (reply, rx) = oneshot::channel();
                        let _ = targets.try_send(Forward {
                            grant,
                            target,
                            reply,
                        });
                        rx
                    },
                );
            }
            _ => {}
        }
    }
}
pub(super) struct Forward {
    pub grant: Grant,
    pub target: PortMappingTarget,
    pub reply: oneshot::Sender<bool>,
}
impl Forward {
    pub fn name(&self) -> String {
        let host = self.target.host();
        let port = self.target.port();
        if host.contains(':') {
            format!("[{host}]:{port}")
        } else {
            format!("{host}:{port}")
        }
    }
}
