//! Account authentication augments the local attended prompt. It never
//! grants input just because a password or account proof was accepted.
use super::*;
use quietdesk_core::{
    account::{AccountCredential, ExchangeDecision, ExchangeMode, SessionId},
    account_exchange::{self, ExchangeError},
    error::DeskError,
    messages::device_display_name,
    pairing_approval::{Incoming, classify},
    tls::{ChannelRole, CredentialScope},
};
use serde_json::{Value, json};
use std::{collections::HashMap, sync::Mutex, time::Instant};
use tokio::{net::TcpStream, sync::oneshot};
use uuid::Uuid;
mod registration;
mod tools;
use tools::{Forward, Grant};

#[derive(PartialEq)]
struct Owner {
    server: String,
    account: String,
    device: Uuid,
    epoch: u64,
}
impl Owner {
    fn from(state: &Value) -> Option<Self> {
        (state["phase"] == "loggedIn").then_some(())?;
        Some(Self {
            server: state["server"]["url"].as_str()?.into(),
            account: state["account"]["id"].as_str()?.into(),
            device: state["device"]["uuid"].as_str()?.parse().ok()?,
            epoch: state["directoryEpoch"].as_u64()?,
        })
    }
}
struct State {
    active: bool,
    revoked: Value,
    ended: Value,
    permission: String,
    account_direct: bool,
    epoch: Option<u64>,
    tickets: HashMap<Uuid, Ticket>,
    relay: Option<registration::Link>,
}
pub(crate) struct Access {
    owner: Owner,
    bridge: Arc<dyn AccountBridge>,
    state: Mutex<State>,
}
#[derive(Clone)]
struct Guest {
    peer: Uuid,
    session: Option<SessionId>,
    label: String,
}
impl State {
    fn permits(&self, guest: &Guest) -> bool {
        if !self.active || self.permission == "none" {
            return false;
        }
        if let Some(session) = &guest.session {
            return matches!(self.permission.as_str(), "confirm" | "all")
                && !self
                    .ended
                    .as_array()
                    .is_some_and(|ids| ids.iter().any(|id| id == session.as_str()));
        }
        self.account_direct
            && !self
                .revoked
                .as_array()
                .is_some_and(|ids| ids.iter().any(|id| id == &guest.peer.to_string()))
    }
}
struct Ticket {
    guest: Guest,
    credential: AccountCredential,
    expires: Instant,
    until: Instant,
    decision: Decision,
}
struct Approval {
    peer: SocketAddr,
    guest: Guest,
    result: oneshot::Sender<Decision>,
}

pub(super) struct Accepted {
    pub stream: tls::SecureStream,
    pub address: SocketAddr,
    pub visit: Option<Visit>,
}
pub(super) struct Visit {
    access: Arc<Access>,
    guest: Guest,
    pub decision: Decision,
    pub relay: bool,
    start: Option<Instant>,
    handoff: Option<(AccountCredential, Instant)>,
}
impl Visit {
    pub fn resumed(&self) -> bool {
        self.start.is_some()
    }

    // Keep the original Visit alive only across a server-authorized change.
    // No credential is re-inserted into the general admission table. Drop
    // still reports session.end on rejection, revocation, timeout or stop.
    pub async fn resume(
        self,
        listener: &TcpListener,
        ui: &Attended,
        status: &impl Fn() -> Option<DesktopWait>,
    ) -> Option<Accepted> {
        let session = self.guest.session.as_ref()?;
        let (credential, until) = self.handoff.as_ref()?;
        if !self.relay
            || !self.resumed()
            || !self.valid()
            || credential.scope != CredentialScope::Desktop
        {
            return None;
        }
        let limit = (*until).min(Instant::now() + Duration::from_secs(10));
        let allowed = || {
            self.valid()
                && ui.read().signal.is_none()
                && ui.read().serving()
                && status().is_none()
                && Instant::now() < limit
        };
        if !allowed() {
            return None;
        }
        let connect = async {
            let grant = self
                .access
                .call(
                    "session.handoff",
                    json!({"session":session,"uuid":self.guest.peer}),
                )
                .await?;
            if grant["ok"] != true {
                return None;
            }
            let node = grant["node"].as_str()?;
            let accept = tls::Acceptor::new_trusted(credential.id, &credential.key).ok()?;
            loop {
                let (mut tcp, address) = listener.accept().await.ok()?;
                if !self
                    .access
                    .state
                    .lock()
                    .ok()?
                    .relay
                    .as_ref()?
                    .owns_endpoint(node, address)
                {
                    continue;
                }
                if !matches!(classify(&mut tcp).await.ok()?, Incoming::Trusted(id) if id == credential.id)
                {
                    return None;
                }
                return Some((accept.accept(tcp).await.ok()?, address));
            }
        };
        let cancelled = async {
            while allowed() {
                time::sleep(TICK).await
            }
        };
        let (stream, address) = tokio::select! {
            biased;
            _ = cancelled => return None,
            accepted = connect => accepted?,
        };
        if !allowed() {
            return None;
        }
        Some(Accepted {
            stream,
            address,
            visit: Some(self),
        })
    }

    pub fn valid(&self) -> bool {
        self.access
            .state
            .lock()
            .is_ok_and(|s| s.permits(&self.guest))
    }
    pub fn label(&self) -> String {
        self.guest.label.clone()
    }

    pub async fn begin(&mut self) -> bool {
        if !self.valid() {
            return false;
        }
        if self.resumed() {
            return true;
        }
        if let Some(id) = &self.guest.session {
            let route = if self.relay { "relay" } else { "lan" };
            if self
                .access
                .call(
                    "session.begin",
                    json!({"session":id,"route":route,"role":"host"}),
                )
                .await
                .is_none()
            {
                return false;
            }
        }
        self.start = Some(Instant::now());
        self.valid()
    }
}
impl Drop for Visit {
    fn drop(&mut self) {
        if let Some(id) = &self.guest.session {
            let bridge = self.access.bridge.clone();
            let seconds = self.start.map_or(0, |t| t.elapsed().as_secs());
            let params = json!({"session":id,"result":if self.start.is_some(){"ok"}else{"failed"},"seconds":seconds});
            tokio::task::spawn_blocking(move || {
                let _ = bridge.request("session.end", params);
            });
        }
    }
}
impl Access {
    pub fn new(bridge: Arc<dyn AccountBridge>, state: &Value) -> Option<Arc<Self>> {
        let owner = Owner::from(state)?;
        let result = Arc::new(Self {
            owner,
            bridge,
            state: Mutex::new(State {
                active: true,
                revoked: Value::Null,
                ended: Value::Null,
                permission: String::new(),
                account_direct: false,
                epoch: None,
                tickets: HashMap::new(),
                relay: None,
            }),
        });
        result.observe(state);
        Some(result)
    }
    pub fn observe(&self, value: &Value) {
        let Ok(mut state) = self.state.lock() else {
            return;
        };
        if Owner::from(value).as_ref() != Some(&self.owner) {
            state.active = false;
        }
        state.permission = value["idConnect"]["permission"]
            .as_str()
            .unwrap_or("none")
            .to_string();
        state.account_direct = value["settings"]["accountDirect"] == true;
        state.revoked = value["revoked"].clone();
        state.ended = value["endedSessions"].clone();
        let epoch = value["relayEpoch"].as_u64();
        if state.epoch != epoch || !state.active {
            state.relay = None;
        }
        state.epoch = epoch;
        if let Some(link) = &state.relay {
            let requested = value["relayRequests"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|s| s.as_str().map(str::to_owned))
                .collect::<Vec<_>>();
            link.extras.prepare(&requested);
        }
        let mut saved = std::mem::take(&mut state.tickets);
        saved.retain(|_, t| t.expires > Instant::now() && state.permits(&t.guest));
        state.tickets = saved;
    }
    pub fn valid(&self) -> bool {
        self.state.lock().is_ok_and(|s| s.active)
    }
    async fn call(&self, op: &'static str, params: Value) -> Option<Value> {
        let bridge = self.bridge.clone();
        if !self.valid() {
            return None;
        }
        tokio::task::spawn_blocking(move || bridge.request(op, params))
            .await
            .ok()?
            .ok()
    }
    fn issue(&self, decision: &ExchangeDecision) -> Option<Guest> {
        let peer = &decision.peer;
        let code = decision.mode == ExchangeMode::Code;
        if decision.session.is_some() != code
            || peer.same_account == code
            || peer.device.uuid.is_nil()
            || peer.device.uuid == self.owner.device
            || decision.scope
                != if code {
                    CredentialScope::Desktop
                } else {
                    CredentialScope::Full
                }
        {
            return None;
        }
        let name = device_display_name(&peer.device.name);
        let label = format!(
            "{} · ID {} · {}",
            name,
            peer.device.nid.grouped(),
            device_display_name(&peer.account)
        );
        let guest = Guest {
            peer: peer.device.uuid,
            session: decision.session.clone(),
            label,
        };
        self.state.lock().ok()?.permits(&guest).then_some(guest)
    }

    async fn exchange(
        self: &Arc<Self>,
        tcp: TcpStream,
        address: SocketAddr,
        approve: mpsc::Sender<Approval>,
    ) {
        let _ = account_exchange::serve_with_approval(
            tcp,
            self.bridge.as_ref(),
            |decision| async move {
                let Some(guest) = self.issue(&decision) else {
                    return Ok(None);
                };
                let (tx, rx) = oneshot::channel();
                if approve
                    .try_send(Approval {
                        peer: address,
                        guest: guest.clone(),
                        result: tx,
                    })
                    .is_err()
                {
                    return Ok(None);
                }
                let deadline = Instant::now()
                    + Duration::from_millis(
                        decision.expires_in_ms.unwrap_or(60_000).min(86_400_000),
                    );
                let Ok(Ok(
                    permit @ (Decision::View
                    | Decision::Control
                    | Decision::Files(_)
                    | Decision::Mapping),
                )) = time::timeout(Duration::from_secs(55), rx).await
                else {
                    return Ok(None);
                };
                if Instant::now() >= deadline
                    || (guest.session.is_some()
                        && !matches!(permit, Decision::View | Decision::Control))
                {
                    return Ok(None);
                }
                let credential = AccountCredential {
                    id: Uuid::new_v4(),
                    key: PairingKey::generate().map_err(|_| ExchangeError::InvalidReply)?,
                    scope: decision.scope,
                    exp: decision.exp,
                    persistent: false,
                };
                let ticket = Ticket {
                    guest,
                    credential: credential.clone(),
                    expires: deadline.min(Instant::now() + Duration::from_secs(20)),
                    decision: permit,
                    until: deadline,
                };
                Ok(Some((credential, Some(ticket))))
            },
            |ticket| async move {
                let ticket = ticket.ok_or(ExchangeError::InvalidReply)?;
                let mut state = self.state.lock().map_err(|_| ExchangeError::InvalidReply)?;
                state.tickets.retain(|_, t| t.expires > Instant::now());
                if !state.permits(&ticket.guest) || state.tickets.len() >= 8 {
                    return Err(ExchangeError::InvalidReply);
                }
                state.tickets.insert(ticket.credential.id, ticket);
                Ok(None)
            },
        )
        .await;
    }

    async fn trusted(
        self: Arc<Self>,
        tcp: TcpStream,
        address: SocketAddr,
        id: Uuid,
    ) -> Option<Opening> {
        let acceptor = {
            let state = self.state.lock().ok()?;
            let t = state.tickets.get(&id)?;
            if t.expires <= Instant::now() || !state.permits(&t.guest) {
                return None;
            }
            tls::Acceptor::new_trusted_scoped(id, &t.credential.key, t.credential.scope).ok()?
        };
        let (role, stream) = time::timeout(UNPAIRED_TIMEOUT, acceptor.accept_channel(tcp))
            .await
            .ok()?
            .ok()?;
        let mut state = self.state.lock().ok()?;
        let t = state.tickets.get(&id)?;
        if t.expires <= Instant::now() || !state.permits(&t.guest) {
            return None;
        }
        match (role, t.decision) {
            (ChannelRole::Control, Decision::View | Decision::Control) => {
                let ticket = state.tickets.remove(&id)?;
                let relay = state.relay.as_ref().is_some_and(|r| {
                    r.registration.owns_local_endpoint(address)
                        || r.extras.registration_for(address).is_some()
                });
                let visit = Visit {
                    access: self.clone(),
                    handoff: ticket
                        .guest
                        .session
                        .as_ref()
                        .map(|_| (ticket.credential, ticket.until)),
                    guest: ticket.guest,
                    decision: ticket.decision,
                    relay,
                    start: None,
                };
                Some(Opening::Desktop(Accepted {
                    stream,
                    address,
                    visit: Some(visit),
                }))
            }
            (ChannelRole::Files, Decision::Files(_))
            | (ChannelRole::Mapping, Decision::Mapping)
                if t.credential.scope == CredentialScope::Full && t.guest.session.is_none() =>
            {
                let ticket = state.tickets.get_mut(&id)?;
                ticket.expires = ticket.until;
                let grant = Grant {
                    access: self.clone(),
                    id,
                    peer: address,
                    decision: ticket.decision,
                    label: ticket.guest.label.clone(),
                };
                Some(Opening::Tool(grant, stream))
            }
            _ => None,
        }
    }
}

enum Opening {
    Desktop(Accepted),
    File(Option<Uuid>, tls::SecureStream),
    Tool(Grant, tls::SecureStream),
}
async fn handshake(
    mut tcp: TcpStream,
    address: SocketAddr,
    auth: Option<Arc<Access>>,
    approve: mpsc::Sender<Approval>,
    acceptor: Arc<tls::Acceptor>,
    files: Option<Uuid>,
) -> Option<Opening> {
    match time::timeout(UNPAIRED_TIMEOUT, classify(&mut tcp))
        .await
        .ok()?
        .ok()?
    {
        Incoming::Legacy => {
            let (role, stream) = time::timeout(UNPAIRED_TIMEOUT, acceptor.accept_channel(tcp))
                .await
                .ok()?
                .ok()?;
            match role {
                ChannelRole::Control => Some(Opening::Desktop(Accepted {
                    stream,
                    address,
                    visit: None,
                })),
                ChannelRole::Files => Some(Opening::File(files, stream)),
                _ => None,
            }
        }
        Incoming::Exchange if approve.is_closed() => None,
        Incoming::Exchange => {
            let auth = auth.filter(|a| a.valid())?;
            // QDAX makes synchronous account calls. Keep the GTK/portal
            // executor free, and cancel the worker when the accept loop ends.
            let handle = tokio::runtime::Handle::current();
            let (_cancel, stop) = oneshot::channel::<()>();
            let _ = tokio::task::spawn_blocking(move || {
                handle.block_on(async move {
                    tokio::select! {
                        biased;
                        _ = stop => {},
                        _ = auth.exchange(tcp, address, approve) => {},
                    }
                })
            })
            .await;
            None
        }
        Incoming::Trusted(id) => auth?.trusted(tcp, address, id).await,
        Incoming::Approval => None,
    }
}

/// Keep standalone file channels independent of the single desktop slot.
/// New desktop, tool and ID exchanges are rejected while that slot is full.
pub(super) async fn background(
    listener: &TcpListener,
    acceptor: &Arc<tls::Acceptor>,
    ui: &Attended,
) {
    let mut tasks = JoinSet::new();
    let (tx, _) = mpsc::channel(1);
    let (forward, _) = mpsc::channel(1);
    let access = ui.read().access.clone();
    loop {
        tokio::select! {
            Some(finished)=tasks.join_next()=>{
                match finished{
                    Ok(Some(Opening::File(generation,stream)))=>ui.files().serve(generation,stream),
                    Ok(Some(Opening::Tool(grant,stream)))=>grant.serve(ui,stream,forward.clone()),
                    _=>{}
                }
            }
            incoming=listener.accept(),if tasks.len()<PENDING_HANDSHAKES=>{
                match incoming{
                    Ok((tcp,address))=>{
                        let generation=ui.read().files.generation();
                        if generation.is_some()||access.is_some(){
                            tasks.spawn(handshake(tcp,address,access.clone(),tx.clone(),acceptor.clone(),generation));
                        }
                    },
                    Err(_)=>time::sleep(CHECK_SESSION).await,
                }
            }
        }
    }
}
pub(super) async fn accept(
    listener: &TcpListener,
    acceptor: &Arc<tls::Acceptor>,
    ui: &Attended,
    key: &PairingKey,
    can_control: bool,
    status: &impl Fn() -> Option<DesktopWait>,
) -> Result<Option<Accepted>> {
    let access = ui.read().access.clone();
    let mut tasks = JoinSet::new();
    let (approve, mut request) = mpsc::channel::<Approval>(1);
    let (forward, mut destinations) = mpsc::channel::<Forward>(1);
    loop {
        tokio::select! {
            biased;
            command=action(ui,status)=>{command?;return Ok(None)}
            Some(finished)=tasks.join_next()=>{
                if let Ok(Some(opening))=finished{
                    match opening{
                        Opening::Desktop(link)=>return Ok(Some(link)),
                        Opening::File(generation,stream)=>ui.files().serve(generation,stream),
                        Opening::Tool(grant,stream)=>grant.serve(ui,stream,forward.clone()),
                    }
                }
            }
            Some(mut target)=destinations.recv()=>{
                if !target.grant.valid()||target.reply.is_closed(){continue;}
                ui.request_account(target.grant.peer,false,&target.grant.label,true,Some(target.name()));
                let decision=tokio::select!{
                    command=action(ui,status)=>command?,
                    _=target.reply.closed()=>Decision::Deny,
                    _=time::sleep(Duration::from_secs(55))=>Decision::Deny,
                };
                if decision==Decision::Stop{return Ok(None)}
                let _=target.reply.send(decision==Decision::AllowTarget && target.grant.valid());
                ui.listening(key,"");
            }
            Some(mut prompt)=request.recv()=>{
                if prompt.result.is_closed(){continue}
                ui.request_account(prompt.peer,can_control,&prompt.guest.label,prompt.guest.session.is_none(),None);
                let decision=tokio::select!{
                    command=action(ui,status)=>command?,
                    _=prompt.result.closed()=>Decision::Deny,
                    _=time::sleep(Duration::from_secs(54))=>Decision::Deny,
                };
                if decision==Decision::Stop{return Ok(None)}
                let _=prompt.result.send(decision);
                ui.listening(key,"");
            }
            incoming=listener.accept(),if tasks.len()<PENDING_HANDSHAKES=>{
                let(tcp,address)=incoming?;
                tasks.spawn(handshake(tcp,address,access.clone(),approve.clone(),acceptor.clone(),ui.read().files.generation()));
            }
        }
    }
}

#[cfg(test)]
impl Access {
    pub fn registered(&self) -> bool {
        self.state.lock().unwrap().relay.as_ref().is_some_and(|r| {
            matches!(
                r.registration.status(),
                quietdesk_core::relay::RelayHostStatus::Online
            )
        })
    }
}
