//! Listener and authenticated host sessions. Only this task owns the participant roster and input handoff.
mod account_failover_check;
mod handshakes;
#[cfg(test)]
mod pairing_code_file_tests;

use crate::win::account_host::GrantOrigin;
use crate::win::account_relay::PlatformRelay;
use crate::win::account_synced_relay::HostRelay;
use crate::win::approved_connections::ApprovedConnections;
use crate::win::desktop_session::DesktopLease;
use crate::win::localization::Message as L;
use crate::win::pipeline::WindowsHost;
use crate::win::session_effects::EndLock;
use crate::win::startup::LoginRestore;
pub use account_failover_check::verify_account_failover;
use handshakes::Handshakes;
use quietdesk_core::connection_report::{Control as ReportControl, Entry as ReportEntry, Reason as ReportReason, Role as ReportRole};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::host::{self, AuxiliaryRouter, BoundAuxiliary, HostCommand, HostConnections, HostEvent, HostOptions, ParticipantAction};
use quietdesk_core::messages::{DesktopWait, RemoteDesktopAction};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::pairing_approval::{self, APPROVAL_TIMEOUT, HostPending, Incoming};
use quietdesk_core::peer::{self, PeerConfig};
use quietdesk_core::session_tools::SessionToolEvent;
use quietdesk_core::tls;
use quietdesk_core::tls::{ChannelRole, CredentialScope};
use quietdesk_desktop_native::session::board::Board;
use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinSet;
use tokio::time::Instant;
use uuid::Uuid;

pub(super) const ACCOUNT_GRANT_ENDED: &str = "账号会话凭据已撤销或到期";

#[derive(Debug)]
pub enum HostNotice {
    Listening(Arc<TcpListener>),
    MediaSocket(bool, Arc<std::net::UdpSocket>),
    /// Sharing could not start or had to stop.
    Failed(String),
    /// A previously active listener can be restarted after repeating all authorization checks.
    Interrupted(String),
    Approval(ConnectionApproval),
    AccountApproval(crate::win::account_host::Approval),
    SessionNoteOffer(Uuid, crate::win::session_notes::Offer),
    SessionNoteResult(Uuid, crate::win::session_notes::Scope, Result<()>),
    MappingApproval {
        target: quietdesk_core::port_mapping::PortMappingTarget,
        consent: MappingConsent,
        reply: oneshot::Sender<bool>,
    },
    /// A distribution from a viewer the unattended password admitted; nothing is asked.
    UnattendedDistribution {
        request: quietdesk_core::file_transfer::DistributionRequest,
        peer: Uuid,
        reply: oneshot::Sender<Option<quietdesk_core::file_transfer::DistributionGrant>>,
    },
    DistributionApproval {
        request: quietdesk_core::file_transfer::DistributionRequest,
        peer: Uuid,
        consent: MappingConsent,
        reply: oneshot::Sender<Option<quietdesk_core::file_transfer::DistributionGrant>>,
    },
    Annotation(Uuid, Option<(windows::Win32::Foundation::RECT, Vec<quietdesk_core::collaboration::Point>)>),
    DisplayError(String),
    /// Whether the pairing-code file channel is open for the current session.
    DirectFiles(bool),
    ModeStatus(String),
    ModeApproval {
        label: String,
        restoring: bool,
        reply: oneshot::Sender<bool>,
    },
    /// The viewer the session tools now act on.
    Connected(Uuid, Board, Arc<Mutex<bool>>),
    BoardChanged(Uuid),
    Participants {
        viewers: Vec<Participant>,
        input_pending: bool,
    },
    Session(HostEvent),
    Ended(String),
}

pub struct ConnectionApproval {
    pub(in crate::win) name: String,
    pub(in crate::win) comparison_code: String,
    pub(in crate::win) address: Option<SocketAddr>,
    pub(in crate::win) reply: oneshot::Sender<bool>,
}

impl std::fmt::Debug for ConnectionApproval {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ConnectionApproval").finish_non_exhaustive()
    }
}

#[derive(Clone)]
struct HostGrant {
    id: uuid::Uuid,
    origin: GrantOrigin,
    persistent: bool,
}

enum HostOpening {
    Control { stream: tls::SecureStream, grant: Option<HostGrant> },
    Approval { pending: Box<HostPending>, address: Option<SocketAddr>, store: ApprovedConnections },
    AccountExchange(TcpStream),
    Standalone(ChannelRole, uuid::Uuid, tls::SecureStream),
    DirectFiles(tls::SecureStream),
    Auxiliary(Option<Uuid>, Box<BoundAuxiliary>),
}

async fn open_host_connection(
    mut tcp: TcpStream,
    acceptor: Option<tls::Acceptor>,
    approved: Option<ApprovedConnections>,
    host_name: String,
    account: crate::win::account_host::Host,
    synced_relay: bool,
) -> Result<HostOpening> {
    let incoming = pairing_approval::classify(&mut tcp).await?;
    if synced_relay && !matches!(incoming, Incoming::Legacy) {
        return Err(DeskError::Pairing("自建中继连接需要本机配对码".into()));
    }
    match incoming {
        Incoming::Legacy => {
            let acceptor = acceptor.ok_or_else(|| DeskError::invalid("本机配对码待配置"))?;
            let (role, stream) = acceptor.accept_channel(tcp).await?;
            Ok(match role {
                ChannelRole::Control => HostOpening::Control { stream, grant: None },
                ChannelRole::Media(role) => HostOpening::Auxiliary(None, Box::new(BoundAuxiliary::read(role, stream).await?)),
                ChannelRole::Files => HostOpening::DirectFiles(stream),
                ChannelRole::Mapping => return Err(DeskError::invalid("不支持的连接角色")),
            })
        }
        Incoming::Approval => {
            let store = approved.ok_or_else(|| DeskError::platform("本机无法保存设备授权"))?;
            let address = tcp.peer_addr().ok();
            let pending = pairing_approval::accept(tcp, &host_name).await?;
            Ok(HostOpening::Approval { pending: Box::new(pending), address, store })
        }
        Incoming::Exchange => Ok(HostOpening::AccountExchange(tcp)),
        Incoming::Trusted(id) => {
            let (key, origin, persistent, scope, in_memory) = match account.lookup(id) {
                Some((key, origin, persistent, scope)) => (key, origin, persistent, scope, true),
                None => {
                    let grant = approved
                        .as_ref()
                        .map(|store| store.lookup(id))
                        .transpose()?
                        .flatten()
                        .ok_or_else(|| DeskError::Pairing("此设备的连接授权不存在".into()))?;
                    let origin = grant.origin.map_or(GrantOrigin::Manual, GrantOrigin::TrustedId);
                    (grant.key, origin, true, CredentialScope::Desktop, false)
                }
            };
            let acceptor = tls::Acceptor::new_trusted_scoped(id, &key, scope)?;
            let (role, stream) = acceptor.accept_channel(tcp).await?;
            if (in_memory && account.lookup(id).is_none()) || (persistent && !approved.as_ref().is_some_and(|store| store.contains(id))) {
                return Err(DeskError::Pairing("此设备的连接授权已撤销".into()));
            }
            Ok(match role {
                ChannelRole::Control => HostOpening::Control { stream, grant: Some(HostGrant { id, origin, persistent }) },
                ChannelRole::Mapping | ChannelRole::Files => HostOpening::Standalone(role, id, stream),
                ChannelRole::Media(role) => HostOpening::Auxiliary(Some(id), Box::new(BoundAuxiliary::read(role, stream).await?)),
            })
        }
    }
}

fn serve_standalone(
    host: &mut quietdesk_core::standalone_host::StandaloneHost,
    role: ChannelRole,
    id: uuid::Uuid,
    stream: tls::SecureStream,
    account: crate::win::account_host::Host,
    input_suspended: Arc<Mutex<bool>>,
    notify: impl Fn(HostNotice) + Send + Sync + 'static,
) {
    host.accept(
        stream,
        role,
        id,
        {
            let account = account.clone();
            move || matches!(account.lookup(id), Some((_, _, _, CredentialScope::Full)))
        },
        move |target| {
            let (reply, decision) = oneshot::channel();
            if account.unattended(id) {
                // The unattended password already answered for the person at this PC.
                let _ = reply.send(true);
            } else if let Some(consent) = acquire_local_consent(&input_suspended) {
                notify(HostNotice::MappingApproval { target, consent, reply });
            }
            decision
        },
    );
}

/// The file access the person at this PC opened to pairing-code viewers for one desktop session.
#[derive(Default)]
struct DirectFiles {
    /// Read by the pairing-code acceptor for every new handshake.
    open: Arc<AtomicBool>,
    grant: Option<DirectFileGrant>,
}

struct DirectFileGrant {
    viewer: Uuid,
    /// Names this grant's uploads; no stored credential ever has it.
    credential: Uuid,
    live: Arc<AtomicBool>,
    /// Deletes what this grant left unfinished once it is revoked and its channels have closed.
    uploads: Option<Arc<quietdesk_core::file_transfer::TemporaryUploads>>,
}

impl DirectFiles {
    fn allow(&mut self, viewer: Uuid) {
        self.revoke();
        self.grant = Some(DirectFileGrant { viewer, credential: Uuid::new_v4(), live: Arc::new(AtomicBool::new(true)), uploads: None });
        self.open.store(true, Ordering::Release);
    }

    /// Closes the channels of the current grant too; true when there was one.
    fn revoke(&mut self) -> bool {
        self.open.store(false, Ordering::Release);
        self.grant.take().map(|grant| grant.live.store(false, Ordering::Release)).is_some()
    }

    /// The viewer a local choice may open files for: only the one the session tools showed when the choice was made.
    fn approved(chosen: Option<Uuid>, tool_owner: Option<Uuid>, usable: impl Fn(Uuid) -> bool) -> Option<Uuid> {
        chosen.filter(|id| tool_owner == Some(*id) && usable(*id))
    }

    fn revoke_for(&mut self, viewer: Uuid) -> bool {
        self.grant.as_ref().is_some_and(|grant| grant.viewer == viewer) && self.revoke()
    }

    fn serve(&mut self, host: &mut quietdesk_core::standalone_host::StandaloneHost, stream: tls::SecureStream) {
        let Some(grant) = self.grant.as_mut() else { return };
        if grant.uploads.is_none() {
            grant.uploads = host.temporary_uploads(grant.credential);
        }
        let live = grant.live.clone();
        // Port mapping never arrives here, so nothing is ever asked.
        host.accept(stream, ChannelRole::Files, grant.credential, move || live.load(Ordering::Acquire), |_| oneshot::channel().1);
    }
}

pub(in crate::win) fn acquire_local_consent(input_suspended: &Arc<Mutex<bool>>) -> Option<MappingConsent> {
    let mut busy = input_suspended.lock().unwrap();
    if *busy {
        return None;
    }
    *busy = true;
    Some(MappingConsent(input_suspended.clone()))
}

#[derive(Debug)]
pub struct MappingConsent(Arc<Mutex<bool>>);

impl Drop for MappingConsent {
    fn drop(&mut self) {
        *self.0.lock().unwrap() = false;
    }
}

fn start_account_exchange(
    exchanges: &mut JoinSet<Result<()>>,
    tcp: TcpStream,
    account: crate::win::account_host::Host,
    store: Option<ApprovedConnections>,
    desktop: Option<DesktopLease>,
    notify: impl Fn(HostNotice) + Send + Sync + 'static,
) {
    if exchanges.len() < 4 {
        exchanges.spawn(async move {
            let interrupted = desktop.clone();
            tokio::select! {
                result = account.exchange(tcp, store, desktop, |request| notify(HostNotice::AccountApproval(request))) => result,
                reason = async {
                    match interrupted {
                        Some(lease) => lease.interrupted().await,
                        None => std::future::pending().await,
                    }
                } => Err(DeskError::invalid(reason.message())),
            }
        });
    }
}

async fn settle_approval(
    mut pending: HostPending,
    address: Option<SocketAddr>,
    store: ApprovedConnections,
    desktop: DesktopLease,
    notify: impl Fn(HostNotice),
) -> Result<()> {
    let (reply, decision) = oneshot::channel();
    notify(HostNotice::Approval(ConnectionApproval {
        name: pending.display_name().to_owned(),
        comparison_code: pending.comparison_code().to_owned(),
        address,
        reply,
    }));
    let accepted = tokio::select! {
        biased;
        _ = desktop.clone().interrupted() => false,
        r = tokio::time::timeout(APPROVAL_TIMEOUT, decision) => matches!(r, Ok(Ok(true))),
        _ = pending.disconnected() => return Ok(()),
    };
    if !accepted || desktop.check().is_err() {
        return pending.finish(None).await;
    }
    let grant = match store.issue(pending.display_name()) {
        Ok(grant) => grant,
        Err(error) => {
            let _ = pending.finish(None).await;
            return Err(error);
        }
    };
    if let Err(error) = pending.finish(Some(&grant)).await {
        let _ = store.revoke(grant.id);
        return Err(error);
    }
    Ok(())
}

#[derive(Default)]
pub struct HostActivity {
    state: Mutex<HostActivityState>,
    lock_on_disconnect: AtomicBool,
    privacy_curtain: Arc<AtomicBool>,
}

#[derive(Default, PartialEq, Eq)]
enum HostActivityState {
    #[default]
    Idle,
    Connected,
    Restarting,
    ConfirmingAccount,
}

impl HostActivity {
    pub(in crate::win) fn connected(&self) -> bool {
        *self.state.lock().unwrap() == HostActivityState::Connected
    }

    pub(in crate::win) fn set_lock_on_disconnect(&self, enabled: bool) {
        self.lock_on_disconnect.store(enabled, Ordering::Release);
    }

    pub(in crate::win) fn lock_on_disconnect(&self) -> bool {
        self.lock_on_disconnect.load(Ordering::Acquire)
    }

    pub(in crate::win) fn set_privacy_curtain(&self, enabled: bool) {
        self.privacy_curtain.store(enabled, Ordering::Release);
    }

    pub(in crate::win) fn privacy_curtain_flag(&self) -> Arc<AtomicBool> {
        self.privacy_curtain.clone()
    }

    fn start_session(&self) -> Option<HostActivityGuard<'_>> {
        self.claim(HostActivityState::Connected).then(|| HostActivityGuard(self))
    }

    pub(in crate::win) fn begin_account_consent(&self) -> Option<HostActivityGuard<'_>> {
        self.claim(HostActivityState::ConfirmingAccount).then(|| HostActivityGuard(self))
    }

    pub(in crate::win) fn begin_restart(&self) -> bool {
        self.claim(HostActivityState::Restarting)
    }

    pub(in crate::win) fn cancel_restart(&self) {
        let mut state = self.state.lock().unwrap();
        if *state == HostActivityState::Restarting {
            *state = HostActivityState::Idle;
        }
    }

    fn claim(&self, next: HostActivityState) -> bool {
        let mut current = self.state.lock().unwrap();
        if *current != HostActivityState::Idle {
            return false;
        }
        *current = next;
        true
    }
}

pub(in crate::win) struct HostActivityGuard<'a>(&'a HostActivity);

impl Drop for HostActivityGuard<'_> {
    fn drop(&mut self) {
        *self.0.state.lock().unwrap() = HostActivityState::Idle;
    }
}

#[cfg(test)]
#[test]
fn updater_and_incoming_sessions_claim_the_host_exclusively() {
    let activity = HostActivity::default();
    let session = activity.start_session().unwrap();
    assert!(activity.connected());
    assert!(!activity.begin_restart());
    drop(session);

    assert!(activity.begin_restart());
    assert!(activity.start_session().is_none());
    activity.cancel_restart();
    assert!(activity.start_session().is_some());
}

#[cfg(test)]
#[test]
fn the_account_confirmation_and_remote_input_cannot_overlap() {
    let activity = HostActivity::default();
    let connected = activity.start_session().unwrap();
    assert!(activity.begin_account_consent().is_none());
    drop(connected);
    let consent = activity.begin_account_consent().unwrap();
    assert!(activity.start_session().is_none());
    assert!(!activity.begin_restart());
    activity.cancel_restart();
    assert!(activity.start_session().is_none());
    drop(consent);
    assert!(activity.start_session().is_some());
}

async fn accept_host(listener: &TcpListener, synced_relay: Option<&HostRelay>) -> std::io::Result<(TcpStream, bool)> {
    if let Some(relay) = synced_relay {
        tokio::select! {
            result = listener.accept() => result.map(|(tcp, _)| (tcp, false)),
            result = relay.accept() => result.map(|tcp| (tcp, true)),
        }
    } else {
        listener.accept().await.map(|(tcp, _)| (tcp, false))
    }
}

#[derive(Clone, Debug)]
pub struct Participant {
    pub(in crate::win) id: Uuid,
    pub(in crate::win) name: String,
    pub(in crate::win) controls: bool,
    pub(in crate::win) deny_control: bool,
}

// Keep the original session alive between sockets, never its input or
// capture workers. Dropping an expired or revoked handoff restores the
// disconnect policy even if no replacement transport ever arrives.
struct HandoffLock {
    required: bool,
    desktop: DesktopLease,
}
impl Drop for HandoffLock {
    fn drop(&mut self) {
        if self.required && self.desktop.check().is_ok() {
            let _ = crate::win::inject::desktop_action(RemoteDesktopAction::LockScreen);
        }
    }
}

struct HostHandoff {
    session: crate::win::id_session::IdSession,
    node: String,
    credential: Uuid,
    persistent: bool,
    viewer: Uuid,
    controls: bool,
    lock: HandoffLock,
    until: Instant,
}
impl HostHandoff {
    fn valid(&self) -> bool {
        Instant::now() < self.until && self.session.handoff_valid() && self.lock.desktop.check().is_ok()
    }

    fn authorized(&self, account: &crate::win::account_host::Host, approved: Option<&ApprovedConnections>) -> bool {
        self.valid()
            && account.may_keep_code()
            && if self.persistent { approved.is_some_and(|store| store.contains(self.credential)) } else { account.lookup(self.credential).is_some() }
    }
}

struct ActiveViewer {
    handoff: tokio::sync::watch::Sender<bool>,
    board: Board,
    policy: Option<SessionToolEvent>,
    participant: Participant,
    commands: mpsc::UnboundedSender<HostCommand>,
    display_mode: Arc<Mutex<Option<crate::win::pipeline::DisplayModeControl>>>,
    auxiliary: AuxiliaryRouter,
    credential: Option<Uuid>,
    source: Option<SocketAddr>,
    via_sync: bool,
    registration: Option<Arc<quietdesk_core::relay::RelayHostRegistration>>,
    ready: bool,
    ending: bool,
    release_pending: bool,
    task: tokio::task::Id,
}

impl ActiveViewer {
    fn activate(&self, suspended: &Arc<Mutex<bool>>, notify: &impl Fn(HostNotice)) {
        notify(HostNotice::Connected(self.participant.id, self.board.clone(), suspended.clone()));
        // A viewer can become the tools owner after its initial policy was sent.
        if let Some(policy) = &self.policy {
            notify(HostNotice::Session(HostEvent::Tool(policy.clone())));
        }
    }
}

fn input_pending(viewers: &BTreeMap<Uuid, ActiveViewer>, owner: Option<Uuid>) -> bool {
    owner.is_some_and(|id| viewers.get(&id).is_none_or(|viewer| !viewer.ready || viewer.ending || viewer.release_pending || viewer.commands.is_closed()))
}

fn broadcast_participants(viewers: &BTreeMap<Uuid, ActiveViewer>, owner: Option<Uuid>, notify: &impl Fn(HostNotice)) {
    // Keep the reservation and the visible roster in one coalescible snapshot.
    notify(HostNotice::Participants {
        input_pending: input_pending(viewers, owner),
        viewers: viewers.values().filter(|viewer| viewer.ready && !viewer.ending).map(|viewer| viewer.participant.clone()).collect(),
    });
}

/// Shares this PC on `port` until `commands` closes.
pub async fn serve_host(
    port: u16,
    key: PairingKey,
    options: Arc<Mutex<HostOptions>>,
    commands: mpsc::UnboundedReceiver<HostCommand>,
    activity: Arc<HostActivity>,
    notify: impl Fn(HostNotice) + Clone + Send + Sync + 'static,
) {
    serve_host_with_account(
        SocketAddr::from(([0; 4], port)),
        Some(key),
        options,
        commands,
        activity,
        crate::win::account::AccountSlot::default(),
        None,
        None,
        notify,
    )
    .await;
}

#[allow(clippy::too_many_arguments)]
pub(in crate::win) async fn serve_host_with_account(
    listen: SocketAddr,
    key: Option<PairingKey>,
    options: Arc<Mutex<HostOptions>>,
    mut commands: mpsc::UnboundedReceiver<HostCommand>,
    activity: Arc<HostActivity>,
    account: crate::win::account::AccountSlot,
    mut lock_next_session: Option<Arc<EndLock>>,
    login: Option<LoginRestore>,
    notify: impl Fn(HostNotice) + Clone + Send + Sync + 'static,
) {
    let slot = account.clone();
    if commands.is_closed() {
        return;
    }
    if let Some(login) = &login
        && let Err(reason) = login.check(&account)
    {
        return notify(HostNotice::Interrupted(reason.text().into()));
    }
    let port = listen.port();
    let listener = match TcpListener::bind(listen).await {
        Ok(listener) => listener,
        Err(error) => {
            use std::io::ErrorKind;
            log::warn!("host listener bind failed: {:?}", error.kind());
            let message = format!("无法监听端口 {port}：{error}");
            return notify(match error.kind() {
                ErrorKind::AddrInUse
                | ErrorKind::AddrNotAvailable
                | ErrorKind::NetworkDown
                | ErrorKind::NetworkUnreachable
                | ErrorKind::Interrupted
                | ErrorKind::WouldBlock
                | ErrorKind::TimedOut => HostNotice::Interrupted(message),
                _ => HostNotice::Failed(message),
            });
        }
    };
    let mut direct_files = DirectFiles::default();
    let acceptor = match key.as_ref().map(|key| tls::Acceptor::new_with_files(key, direct_files.open.clone())).transpose() {
        Ok(acceptor) => acceptor,
        Err(error) => return notify(HostNotice::Failed(error.to_string())),
    };
    if let Some(login) = login
        && let Err(reason) = login.check(&account)
    {
        return notify(HostNotice::Interrupted(reason.text().into()));
    }
    if commands.is_closed() {
        return;
    }
    let listener = Arc::new(listener);
    notify(HostNotice::Listening(listener.clone()));
    let share_port = listener.local_addr().ok().map(|local| local.port());
    let platform_relay = share_port.map(|port| PlatformRelay::start(account.clone(), port));
    let device = options.lock().unwrap().device_id;
    let local_enabled = account.local_relays().is_some_and(|s| s.enabled && s.nodes.iter().any(|n| !n.disabled));
    let register = acceptor.is_some() && (local_enabled || device.is_some() && account.synced_relay_enabled());
    let synced_relay = match (register, share_port) {
        (true, Some(port)) => match HostRelay::open(account.clone(), device, port).await {
            Ok(relay) => Some(relay),
            Err(error) => {
                log::warn!("could not open the local relay listener: {error}");
                None
            }
        },
        _ => None,
    };
    let approved = ApprovedConnections::for_account().ok();
    let account = crate::win::account_host::Host::new(account);
    let host_name = options.lock().unwrap().name.clone();
    let file_notices = notify.clone();
    let input_suspended = Arc::new(Mutex::new(false));
    let file_consent = input_suspended.clone();
    let file_account = account.clone();
    let file_namespace = account.clone();
    let file_host = crate::win::clipboard_session::received_files_directory()
        .and_then(|path| {
            quietdesk_core::file_transfer::FileTransferHost::new(&path, Arc::new(crate::win::clipboard_storage::WindowsStorage), &host_name, "Windows")
        })
        .ok()
        // The unattended host offers the screen and input only.
        .filter(|_| !crate::win::unattended::active())
        .map(|host| {
            host.with_sender_namespace(move |id| file_namespace.file_sender_namespace(id)).with_distribution(move |request| {
                let (reply, decision) = oneshot::channel();
                let Some(peer) = file_account.file_peer(request.credential) else { return decision };
                if file_account.unattended(request.credential) {
                    file_notices(HostNotice::UnattendedDistribution { request, peer, reply });
                } else if let Some(consent) = acquire_local_consent(&file_consent) {
                    file_notices(HostNotice::DistributionApproval { request, peer, consent, reply });
                }
                decision
            })
        });
    let mut standalone = Some(quietdesk_core::standalone_host::StandaloneHost::new(file_host));
    let mut next_approval = Instant::now();
    let mut account_exchanges = JoinSet::new();
    let shared_capture = crate::win::pipeline::SharedCaptures::default();
    let mut waiting = Handshakes::default();
    let mut approvals = JoinSet::new();
    let mut sessions = JoinSet::new();
    let mut reports = JoinSet::new();
    let mut viewers: BTreeMap<Uuid, ActiveViewer> = BTreeMap::new();
    let mut handoffs = BTreeMap::<Uuid, HostHandoff>::new();
    let mut expiry = tokio::time::interval(Duration::from_millis(200));
    expiry.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut activity_guard = None;
    let mut tool_owner = None;
    let mut input_owner = None;
    let mut stopping = false;
    let mut display_check = tokio::time::interval(Duration::from_secs(2));
    display_check.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let (events, mut session_events) = mpsc::unbounded_channel();
    loop {
        if stopping && sessions.is_empty() && reports.is_empty() {
            return;
        }
        tokio::select! {
            _ = expiry.tick(), if !handoffs.is_empty() => {
                handoffs.retain(|_, h| h.authorized(&account, approved.as_ref()));
                if handoffs.is_empty() && viewers.is_empty() {
                    activity_guard = None;
                }
            }
            accepted = accept_host(&listener, synced_relay.as_ref()), if !stopping => {
                if let Ok((tcp, via_sync)) = accepted {
                    let opening = open_host_connection(tcp, acceptor.clone(), approved.clone(), host_name.clone(), account.clone(), via_sync);
                    let desktop = DesktopLease::acquire();
                    waiting.admit(async move { opening.await.map(|opening| (opening, via_sync, desktop)) });
                }
            }
            secured = waiting.join_next(), if !waiting.is_empty() && !stopping => {
                let (stream, grant, via_sync, desktop) = match secured {
                    Some(Ok((HostOpening::Control { stream, grant }, via_sync, desktop))) => (stream, grant, via_sync, desktop),
                    Some(Ok((HostOpening::Approval { pending, address, store }, _, desktop))) => {
                        if desktop.check().is_ok() && viewers.is_empty() && approvals.is_empty() && Instant::now() >= next_approval {
                            next_approval = Instant::now() + Duration::from_secs(5);
                            approvals.spawn(settle_approval(*pending, address, store, desktop, notify.clone()));
                        }
                        continue;
                    }
                    Some(Ok((HostOpening::AccountExchange(tcp), _, _desktop))) => {
                        start_account_exchange(&mut account_exchanges, tcp, account.clone(), approved.clone(), None, notify.clone());
                        continue;
                    }
                    Some(Ok((HostOpening::Standalone(role, id, stream), false, _))) => {
                        serve_standalone(standalone.as_mut().expect("sharing is active"), role, id, stream, account.clone(), input_suspended.clone(), notify.clone());
                        continue;
                    }
                    Some(Ok((HostOpening::DirectFiles(stream), false, _))) => {
                        if let Some(host) = standalone.as_mut() {
                            direct_files.serve(host, stream);
                        }
                        continue;
                    }
                    Some(Ok((HostOpening::Auxiliary(credential, candidate), via_sync, _))) => {
                        let source = candidate.source();
                        let registration = source.and_then(|source| {
                            if via_sync { synced_relay.as_ref()?.registration_for(source) } else { platform_relay.as_ref()?.registration_for(source) }
                        });
                        let viewer = viewers.values().find(|viewer| {
                            !viewer.ending && viewer.auxiliary.matches(&candidate) && viewer.credential == credential && viewer.via_sync == via_sync
                                && match (&viewer.registration, &registration) {
                                    (Some(expected), Some(actual)) => Arc::ptr_eq(expected, actual),
                                    (None, None) if !via_sync => source.zip(viewer.source).is_some_and(|(a, b)| a.ip() == b.ip()),
                                    _ => false,
                                }
                        });
                        if let Some(viewer) = viewer {
                            viewer.auxiliary.try_route(*candidate);
                        }
                        continue;
                    }
                    Some(Err(error)) => {
                        log::info!("a connection did not complete the pairing handshake: {error}");
                        continue;
                    }
                    _ => continue,
                };
                if desktop.check().is_err() { continue; }
                // A fast reconnect can finish TLS before the old listener has
                // received the signed handoff. Wait without blocking the roster.
                if let Some(grant) = grant.as_ref().filter(|g| matches!(g.origin, GrantOrigin::Code(..) | GrantOrigin::TrustedId(_)))
                    && let Some(previous) = viewers.values().find(|v| v.credential == Some(grant.id))
                {
                    if previous.ending || via_sync { continue; }
                    let mut ready = previous.handoff.subscribe();
                    let grant = grant.clone();
                    waiting.admit(async move {
                        if !matches!(tokio::time::timeout(Duration::from_secs(3), ready.changed()).await, Ok(Ok(()))) || !*ready.borrow() {
                            return Err(DeskError::invalid(ACCOUNT_GRANT_ENDED));
                        }
                        Ok((HostOpening::Control { stream, grant: Some(grant) }, via_sync, desktop))
                    });
                    continue;
                }
                if sessions.len() >= host::WINDOWS_VIEWER_LIMIT { continue; }
                let source = stream.get_ref().peer_addr().ok();
                let registration = source
                    .and_then(|source| if via_sync { synced_relay.as_ref()?.registration_for(source) } else { platform_relay.as_ref()?.registration_for(source) });
                if via_sync && registration.is_none() {
                    continue;
                }
                let relay_device_id = registration
                    .as_ref()
                    .map(|relay| relay.device_id())
                    .or_else(|| platform_relay.as_ref().and_then(PlatformRelay::device_id))
                    .or_else(|| synced_relay.as_ref().and_then(HostRelay::account_device_id));
                let id_route = (!via_sync && registration.is_some()).then_some("relay");
                let resumed = if let Some(g) = grant.as_ref() && let Some(pending) = handoffs.get(&g.id) {
                    let same_grant = match &g.origin {
                        GrantOrigin::Code(id, _) => id == pending.session.id(),
                        GrantOrigin::TrustedId(_) => pending.persistent,
                        _ => false,
                    };
                    if !same_grant || !pending.authorized(&account, approved.as_ref()) || !pending.lock.desktop.same_generation(&desktop)
                        || id_route.is_none() || !source.is_some_and(|endpoint| platform_relay.as_ref().is_some_and(|p| p.owns_endpoint(&pending.node, endpoint)))
                    {
                        continue;
                    }
                    handoffs.remove(&g.id)
                } else { None };
                if activity_guard.is_none() {
                    let Some(guard) = activity.start_session() else { continue };
                    activity_guard = Some(guard);
                }
                approvals.abort_all();
                crate::win::display_mode_session::Fence::start_session();
                let display_mode = Arc::new(Mutex::new(None));
                let capture_mode = display_mode.clone();
                let board=Board::default();
                let capture_board=board.clone();
                let id = Uuid::new_v4();
                let first = viewers.is_empty();
                let current = options.lock().unwrap().clone();
                let mut current = if first { current } else { current.additional_windows_viewer() };
                if let Some(handoff) = &resumed { current.allow_control &= handoff.controls; }
                let (session_commands, queue) = mpsc::unbounded_channel();
                let (auxiliary, accepted) = AuxiliaryRouter::channel();
                let credential = grant.as_ref().map(|grant| grant.id);
                let description = source.map_or_else(|| "观看者".into(), |address| format!("观看者 {address}"));
                let control = session_commands.clone();
                let route_registration = registration.clone();
                let can_control = current.allow_control;
                let lock_after_session = first.then(|| lock_next_session.take()).flatten();
                let session_activity = activity.clone();
                let auto_privacy = can_control.then(|| activity.privacy_curtain_flag());
                let events = events.clone();
                let report = notify.clone();
                let account = account.clone();
                let approved = approved.clone();
                let input_suspended = input_suspended.clone();
                let shared_capture = shared_capture.clone();
                let entry = match grant.as_ref().map(|g| &g.origin) {
                    _ if crate::win::unattended::active() => ReportEntry::Unattended,
                    Some(GrantOrigin::Code(..) | GrantOrigin::TrustedId(_)) => ReportEntry::Id,
                    Some(GrantOrigin::Account) => ReportEntry::Account,
                    _ => ReportEntry::Incoming,
                };
                let diagnostics = slot.begin_report(ReportRole::Host, entry);
                let control_route = if registration.is_some() { ReportControl::Relay } else { ReportControl::Direct };
                let task = sessions.spawn(async move {
                    let mut next_handoff = None;
                    let run = async {
                        let mut deferred_lock = None;
                        let mut id_session = if let Some(grant) = &grant
                            && matches!(grant.origin, GrantOrigin::Code(..) | GrantOrigin::TrustedId(_))
                        {
                            let route = id_route.ok_or_else(|| DeskError::Pairing("账号会话连接路径无效".into()))?;
                            let authorize = async {
                                if let Some(mut prior) = resumed {
                                    if !prior.authorized(&account, approved.as_ref()) { return Err(DeskError::invalid(ACCOUNT_GRANT_ENDED)); }
                                    prior.session.begin("host", route).await?;
                                    if !prior.authorized(&account, approved.as_ref()) { return Err(DeskError::invalid(ACCOUNT_GRANT_ENDED)); }
                                    deferred_lock = Some(prior.lock);
                                    Ok(Some(prior.session))
                                } else {
                                    account.id_session(grant.id, grant.origin.clone(), route).await
                                }
                            };
                            let authorization = tokio::select! {
                                result = tokio::time::timeout(Duration::from_secs(10), authorize) => {
                                    result.map_err(|_| DeskError::Pairing("账号会话授权超时".into()))??
                                }
                                reason = desktop.clone().interrupted() => return Err(DeskError::platform(reason.message())),
                            };
                            Some(authorization.ok_or_else(|| DeskError::Pairing("账号会话凭据不可用".into()))?)
                        } else {
                            None
                        };
                        let ephemeral_grant = grant.as_ref().filter(|grant| !grant.persistent).map(|grant| grant.id);
                        let trusted_grant = grant.as_ref().filter(|grant| grant.persistent).map(|grant| grant.id);
                        let grant_ended = || {
                            ephemeral_grant.is_some_and(|id| account.lookup(id).is_none())
                                || trusted_grant.is_some_and(|id| !approved.as_ref().is_some_and(|store| store.contains(id)))
                                || id_session.as_ref().is_some_and(|id| !id.valid() || !account.may_keep_code())
                        };
                        desktop.check().map_err(|reason| DeskError::platform(reason.message()))?;
                        if grant_ended() {
                            return Err(DeskError::Pairing(ACCOUNT_GRANT_ENDED.into()));
                        }
                        let address = stream.get_ref().local_addr().ok();
                        let media_report = report.clone();
                        let connections = HostConnections {
                            report: diagnostics.select(control_route),
                            relay_assist: registration.as_ref().and_then(|relay| relay.assist_observer()),
                            routed_auxiliary: Some(accepted),
                            datagram: address,
                            datagram_observer: address.filter(|a| !via_sync && a.ip() == std::net::Ipv4Addr::LOCALHOST).map(|_| {
                                Arc::new(move |active, socket| media_report(HostNotice::MediaSocket(active, socket))) as quietdesk_core::datagram_transport::HostSocketObserver
                            }),
                            relay_device_id,
                            ..Default::default()
                        };
                        let lock_choice = lock_after_session.as_deref();
                        let _ = events.send((id, None));
                        let (peer, incoming) = peer::spawn(stream, PeerConfig::default());
                        // The listener can be dropped with active sessions in its JoinSet.
                        // Detached readers retain a handle even if this future never resumes.
                        let transport = crate::session_runtime::Transport(peer);
                        let rescan = session_commands.clone();
                        let _activity = crate::win::crash_report::hosting();
                        let preview_notice = report.clone();
                        let mut platform = WindowsHost::start_shared(
                            current.preferred_display,
                            desktop.clone(),
                            shared_capture,
                            capture_board.clone(),
                            move || preview_notice(HostNotice::BoardChanged(id)),
                            auto_privacy,
                            move || rescan.send(HostCommand::RefreshDisplays).is_ok(),
                        );
                        let actor = credential.map_or_else(|| format!("pairing:{id}"), |id| id.to_string());
                        let target = current.device_id.map_or_else(|| "local-installation".into(), |id| id.to_string());
                        platform.bind_session_tools(actor, target);
                        *capture_mode.lock().unwrap() = Some(platform.display_mode_control());
                        let annotations = report.clone();
                        platform.bind_annotation(move |update| annotations(HostNotice::Annotation(id, update)));
                        platform.suspend_input_while(input_suspended.clone());
                        platform.enable_session_effects();
                        let notes = id_session.as_ref().and_then(|session| {
                            let (bridge, scope) = session.notes()?;
                            let label = grant.as_ref()?.origin.note_label()?;
                            Some((bridge.clone(), scope.clone(), session.id().clone(), label))
                        });
                        let (approve_note, mut note_requests) = mpsc::channel(1);
                        let offered_note = std::sync::atomic::AtomicBool::new(false);
                        let streamed = std::sync::atomic::AtomicBool::new(false);
                        let mut note_request = JoinSet::new();
                        let session = host::run_with_auxiliary(
                            transport.0.clone(), incoming, &mut platform, current, queue,
                            |event| {
                                if matches!(event, HostEvent::Streaming(_)) {
                                    streamed.store(true, std::sync::atomic::Ordering::Relaxed);
                                    if let Some(choice) = lock_choice {
                                        choice.stream_started();
                                    }
                                    if let Some((_, scope, _, label)) = &notes
                                        && !offered_note.swap(true, std::sync::atomic::Ordering::Relaxed)
                                    {
                                        report(HostNotice::SessionNoteOffer(id, crate::win::session_notes::Offer {
                                            label: label.clone(), scope: scope.clone(), approve: approve_note.clone(), input_suspended: input_suspended.clone(),
                                        }));
                                    }
                                }
                                if let HostEvent::Tool(SessionToolEvent::Permissions {snapshot,annotation,..})=&event {
                                    capture_board.permissions(annotation.then_some(*snapshot));
                                }
                                let _ = events.send((id, Some(event)));
                            },
                            connections,
                        );
                        tokio::pin!(session);
                        let mut checks = tokio::time::interval(Duration::from_millis(250));
                        checks.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                        let mut revoking = false;
                        let reason = loop {
                            tokio::select! {
                                biased;
                                reason = &mut session => break reason,
                                Some(()) = note_requests.recv(), if !revoking && notes.is_some() && note_request.is_empty() => {
                                    if !grant_ended() && desktop.check().is_ok() && let Some((bridge, scope, session, _)) = &notes {
                                        let (bridge, scope, session) = (bridge.clone(), scope.clone(), session.clone());
                                        let active = approve_note.clone();
                                        note_request.spawn_blocking(move || {
                                            let result = if active.is_closed() {
                                                Err(DeskError::invalid("本次会话已结束"))
                                            } else {
                                                scope.allow(&bridge, &session).map_err(DeskError::invalid)
                                            };
                                            (scope, result)
                                        });
                                    }
                                }
                                Some(Ok((scope, result))) = note_request.join_next(), if !note_request.is_empty() => {
                                    if result.is_ok() {
                                        note_requests.close();
                                    }
                                    report(HostNotice::SessionNoteResult(id, scope, result));
                                }
                                _ = checks.tick(), if !revoking => {
                                    if grant_ended() {
                                        crate::win::display_mode_session::Fence::invalidate_approval();
                                        revoking = true;
                                        note_requests.close();
                                        let _ = session_commands.send(HostCommand::End);
                                    }
                                }
                            }
                        };
                        note_requests.close();
                        transport.finish(Duration::from_millis(250)).await;
                        let policy_lock = first && streamed.load(std::sync::atomic::Ordering::Relaxed) && session_activity.lock_on_disconnect();
                        let mut local_lock = (lock_choice.is_some_and(EndLock::take_request) || policy_lock) && !revoking && !grant_ended();
                        local_lock |= deferred_lock.as_mut().is_some_and(|l| std::mem::take(&mut l.required));
                        let available = desktop.check().is_ok();
                        let mut id_lock = false;
                        let remote_close = matches!(&reason, DeskError::Network(detail) if detail == "对方已断开连接" || detail == "连接已关闭");
                        let allow_handoff = remote_close && !revoking && available && !grant_ended();
                        if let Some(mut id_session) = id_session.take() {
                            id_lock = id_session.lock_after_session();
                            if allow_handoff && let Some(credential) = credential && let Some(node) = id_session.handoff().await {
                                next_handoff = Some(HostHandoff {
                                    session: id_session, node, credential, viewer: id, controls: false, persistent: trusted_grant.is_some(),
                                    lock: HandoffLock { required: id_lock || local_lock, desktop: desktop.clone() },
                                    until: Instant::now() + Duration::from_secs(10),
                                });
                                return Ok((reason.to_string(), ReportReason::Local));
                            }
                            if revoking || !available {
                                id_session.set_result("failed");
                            } else if offered_note.load(std::sync::atomic::Ordering::Relaxed) {
                                match &reason {
                                    DeskError::Network(detail) if detail == quietdesk_core::messages::HOST_ENDED_REASON => id_session.set_result("ok"),
                                    // A remote close alone cannot distinguish the viewer's explicit disconnect from a failed session.
                                    DeskError::Network(detail) if detail == "对方已断开连接" || detail == "连接已关闭" => id_session.end_after_remote_close(),
                                    _ => id_session.set_result("failed"),
                                }
                            } else {
                                id_session.set_result("ok");
                            }
                        }
                        *capture_mode.lock().unwrap() = None;
                        let mut detail = if revoking { ACCOUNT_GRANT_ENDED.into() } else { reason.to_string() };
                        if (id_lock || local_lock) && desktop.check().is_ok() {
                            match crate::win::inject::desktop_action(RemoteDesktopAction::LockScreen) {
                                Ok(()) if local_lock => {
                                    let observed = tokio::time::timeout(Duration::from_secs(1), desktop.interrupted()).await;
                                    if !matches!(observed, Ok(DesktopWait::Locked)) {
                                        detail.push_str(" · 已请求 Windows 锁屏，锁定状态尚未确认");
                                    }
                                }
                                Ok(()) => {}
                                Err(error) => detail = format!("{detail} · {error}"),
                            }
                        }
                        let outcome = if revoking {
                            ReportReason::Permission
                        } else if matches!(&reason, DeskError::Network(text) if text == quietdesk_core::messages::HOST_ENDED_REASON) {
                            ReportReason::Local
                        } else {
                            ReportReason::error(&reason)
                        };
                        Ok::<_, DeskError>((detail, outcome))
                    }.await;
                    let (detail, outcome) = run.unwrap_or_else(|error| (error.to_string(), ReportReason::error(&error)));
                    (id, detail, diagnostics, outcome, next_handoff)
                });
                viewers.insert(id, ActiveViewer {
                    handoff: tokio::sync::watch::channel(false).0,
                    board, policy:None,
                    participant: Participant { id, name: description, controls: can_control, deny_control: false },
                    commands: control, display_mode, auxiliary, credential, source, via_sync, registration: route_registration, ready: false, ending: false, release_pending: false, task: task.id(),
                });
                if can_control {
                    input_owner = Some(id);
                }
                if first {
                    tool_owner = Some(id);
                }

            }
            _ = reports.join_next(), if !reports.is_empty() => {}
            finished = sessions.join_next_with_id(), if !sessions.is_empty() => {
                let (id, detail) = match finished {
                    Some(Ok((_, (id, detail, diagnostics, outcome, next)))) => {
                        if let Some(mut pending) = next && !stopping && let Some(old) = viewers.get(&id)
                            && !old.ending && pending.authorized(&account, approved.as_ref()) && handoffs.len() < host::WINDOWS_VIEWER_LIMIT {
                            pending.controls = old.participant.controls && !old.release_pending && !old.participant.deny_control;
                            handoffs.insert(pending.credential, pending);
                            old.handoff.send_replace(true);
                        }
                        // Input and capture have stopped. Waiting for the diagnostic worker
                        // here could turn a reconnect into an additional, view-only session.
                        reports.spawn(diagnostics.finish(outcome));
                        (id, detail)
                    }
                    Some(Err(error)) => {
                        let Some(id) = viewers.values().find(|viewer| viewer.task == error.id()).map(|viewer| viewer.participant.id) else { continue };
                        (id, "共享会话意外退出".into())
                    }
                    None => continue,
                };
                viewers.remove(&id);
                if direct_files.revoke_for(id) {
                    notify(HostNotice::DirectFiles(false));
                }
                notify(HostNotice::Annotation(id, None));
                if input_owner == Some(id) {
                    input_owner = None;
                }
                if tool_owner == Some(id) {
                    let present = viewers.values().find(|viewer| viewer.ready && !viewer.ending);
                    tool_owner = present.map(|viewer| viewer.participant.id).or_else(|| viewers.keys().next().copied());
                    if let Some(owner) = present {
                        owner.activate(&input_suspended, &notify);
                    }
                }
                broadcast_participants(&viewers, input_owner, &notify);
                if viewers.is_empty() {
                    if handoffs.is_empty() { activity_guard = None; }
                    notify(HostNotice::Ended(detail));
                }
            }
            Some((id, event)) = session_events.recv() => {
                if let Some(viewer) = viewers.get_mut(&id) {
                    let Some(event) = event else {
                        viewer.ready = true;
                        if tool_owner == Some(id) {
                            viewer.activate(&input_suspended, &notify);
                        }
                        broadcast_participants(&viewers, input_owner, &notify);
                        continue;
                    };
                    if let HostEvent::ControlPermission(allowed) = event {
                        if input_owner == Some(id) && viewer.release_pending && !allowed {
                            input_owner = None;
                            viewer.participant.controls = false;
                            viewer.release_pending = false;
                            broadcast_participants(&viewers, input_owner, &notify);
                        }
                        continue;
                    }
                    if let HostEvent::Tool(policy @ SessionToolEvent::Permissions { .. }) = &event {
                        viewer.policy = Some(policy.clone());
                    }
                    if let HostEvent::ViewerIdentity(identity) = &event {
                        viewer.participant.name = format!("{} · {}", identity.name, viewer.source.map_or_else(|| "远程连接".into(), |addr| addr.to_string()));
                        broadcast_participants(&viewers, input_owner, &notify);
                    }
                    if tool_owner == Some(id) {
                        if let HostEvent::LocalDisplaySelected(preferred) = &event {
                            options.lock().unwrap().preferred_display = *preferred;
                        }
                        notify(HostNotice::Session(event));
                    }
                }
            }
            _ = account_exchanges.join_next(), if !account_exchanges.is_empty() => {},
            settled = approvals.join_next(), if !approvals.is_empty() => {
                if let Some(Ok(Err(error))) = settled {
                    log::warn!("could not complete a device approval: {error}");
                }
            }
            _ = display_check.tick(), if !viewers.is_empty() && !stopping => {
                for viewer in viewers.values() {
                    let _ = viewer.commands.send(HostCommand::RefreshDisplays);
                }
            }
            command = commands.recv(), if !stopping => {
                let command = match command {
                    Some(command) => command,
                    None => {
                        stopping = true;
                        waiting.abort_all();
                        approvals.abort_all();
                        account_exchanges.abort_all();
                        standalone.take();
                        direct_files.revoke();
                        HostCommand::End
                    }
                };
                if matches!(command, HostCommand::Participant(..) | HostCommand::AllowControl(_) | HostCommand::SelectDisplay(_) | HostCommand::End) {
                    crate::win::display_mode_session::Fence::invalidate_approval();
                }
                match command {
                    HostCommand::MatchLocalDisplay => {
                        if let Some(viewer) = input_owner.and_then(|id| viewers.get(&id))
                            && viewer.ready && !viewer.ending && viewer.participant.controls
                            && let Some(control) = viewer.display_mode.lock().unwrap().as_ref()
                            && let Some(consent) = acquire_local_consent(&input_suspended)
                        {
                            let approved_session = crate::win::display_mode_session::Fence::current();
                            control.request(crate::win::display_mode_session::Request {
                                approved_session, consent, notify: Arc::new(notify.clone()),
                            });
                        } else {
                            notify(HostNotice::ModeStatus("当前没有可临时匹配的控制会话".into()));
                        }
                    }
                    HostCommand::AllowDirectFiles(chosen) => {
                        let viewer = DirectFiles::approved(chosen, tool_owner, |id| viewers.get(&id).is_some_and(|viewer| viewer.ready && !viewer.ending));
                        match viewer.filter(|_| acceptor.is_some()) {
                            Some(id) => direct_files.allow(id),
                            None => {
                                direct_files.revoke();
                                if chosen.is_some() {
                                    let reason = if viewer.is_some() { "当前共享方式不支持向配对码设备开放文件传输" } else { "会话已变化，未开放文件传输" };
                                    notify(HostNotice::ModeStatus(reason.into()));
                                }
                            }
                        }
                        notify(HostNotice::DirectFiles(direct_files.grant.is_some()));
                    }
                    HostCommand::Participant(id, ParticipantAction::Remove) => {
                        handoffs.retain(|_, h| h.viewer != id);
                        if handoffs.is_empty() && viewers.is_empty() { activity_guard = None; }
                        if let Some(viewer) = viewers.get_mut(&id) {
                            viewer.ending = true;
                            let _ = viewer.commands.send(HostCommand::End);
                        }
                    }
                    HostCommand::Participant(id, ParticipantAction::ViewOnly) => {
                        if input_owner != Some(id) || input_pending(&viewers, input_owner) || !relinquish(&mut viewers, &mut input_owner).await {
                            notify(HostNotice::ModeStatus(L::input_change_failed.text().into()));
                        }
                    }
                    HostCommand::Participant(id, ParticipantAction::GrantInput { expected_owner }) => {
                        let input_enabled = options.lock().unwrap().allow_control;
                        let target_ready = viewers.get(&id).is_some_and(|viewer| {
                            viewer.ready && !viewer.ending && !viewer.participant.deny_control && !viewer.commands.is_closed()
                        });
                        let granted = input_enabled && target_ready
                            && crate::session_runtime::input_grant_matches(expected_owner, input_owner, id, input_pending(&viewers, input_owner))
                            && relinquish(&mut viewers, &mut input_owner).await
                            && grant_input(&mut viewers, &mut input_owner, id);
                        if !granted {
                            notify(HostNotice::ModeStatus(L::input_change_failed.text().into()));
                        }
                    }
                    HostCommand::AllowControl(allowed) => {
                        options.lock().unwrap().allow_control = allowed;
                        if !allowed {
                            let _ = relinquish(&mut viewers, &mut input_owner).await;
                        } else if input_owner.is_none() && let Some(id) = tool_owner {
                            grant_input(&mut viewers, &mut input_owner, id);
                        }
                    }
                    HostCommand::Clipboard(enabled) => {
                        options.lock().unwrap().clipboard = enabled;
                        for viewer in viewers.values() {
                            let _ = viewer.commands.send(HostCommand::Clipboard(enabled));
                        }
                    }
                    HostCommand::End => {
                        handoffs.clear();
                        if viewers.is_empty() { activity_guard = None; }
                        for viewer in viewers.values_mut() {
                            viewer.ending = true;
                            let _ = viewer.commands.send(HostCommand::End);
                        }
                    }
                    HostCommand::RefreshDisplays if !viewers.is_empty() => {
                        for viewer in viewers.values() {
                            let _ = viewer.commands.send(HostCommand::RefreshDisplays);
                        }
                    }
                    command if tool_owner.is_some() => {
                        if let Some(viewer) = tool_owner.and_then(|id| viewers.get(&id)) {
                            let _ = viewer.commands.send(command);
                        }
                    }
                    HostCommand::SelectDisplay(requested) => {
                        match crate::win::displays::outputs() {
                            Ok(outputs) if requested.is_none_or(|id| outputs.iter().any(|d| d.info.id == id)) => {
                                options.lock().unwrap().preferred_display = requested;
                                notify(HostNotice::Session(HostEvent::LocalDisplaySelected(requested)));
                            }
                            Ok(_) => notify(HostNotice::DisplayError("所选显示器当前不可用".into())),
                            Err(error) => notify(HostNotice::DisplayError(error.to_string())),
                        }
                    }
                    HostCommand::RefreshDisplays => {
                        match crate::win::displays::outputs() {
                            Ok(outputs) => {
                                let selected = crate::win::displays::preferred(&outputs, options.lock().unwrap().preferred_display).info.id;
                                let displays = crate::win::displays::directory(outputs, Some(selected));
                                notify(HostNotice::Session(HostEvent::Displays { displays, selected, error: None }));
                            }
                            Err(error) => notify(HostNotice::DisplayError(error.to_string())),
                        }
                    }
                    _ => {}
                }
                broadcast_participants(&viewers, input_owner, &notify);
            }
        }
    }
}

async fn relinquish(viewers: &mut BTreeMap<Uuid, ActiveViewer>, owner: &mut Option<Uuid>) -> bool {
    let Some(viewer) = owner.and_then(|id| viewers.get_mut(&id)) else { return true };
    let (released, confirmation) = oneshot::channel();
    if viewer.commands.send(HostCommand::RelinquishInput(released)).is_err() {
        return false;
    }
    if !matches!(tokio::time::timeout(Duration::from_secs(2), confirmation).await, Ok(Ok(()))) {
        viewer.release_pending = true;
        return false;
    }
    viewer.release_pending = false;
    viewer.participant.controls = false;
    *owner = None;
    true
}

fn grant_input(viewers: &mut BTreeMap<Uuid, ActiveViewer>, owner: &mut Option<Uuid>, id: Uuid) -> bool {
    if let Some(viewer) = viewers.get_mut(&id)
        && !viewer.ending
        && !viewer.participant.deny_control
        && viewer.commands.send(HostCommand::AllowControl(true)).is_ok()
    {
        viewer.participant.controls = true;
        *owner = Some(id);
        return true;
    }
    false
}

#[tokio::test]
async fn a_hidden_controller_retains_its_reservation_until_removed() {
    let id = Uuid::new_v4();
    let (commands, receiver) = mpsc::unbounded_channel();
    let mut viewers = BTreeMap::from([(
        id,
        ActiveViewer {
            handoff: tokio::sync::watch::channel(false).0,
            board: Board::default(),
            policy: None,
            participant: Participant { id, name: String::new(), controls: true, deny_control: false },
            commands,
            display_mode: Arc::default(),
            auxiliary: AuxiliaryRouter::channel().0,
            credential: None,
            source: None,
            via_sync: false,
            registration: None,
            ready: false,
            ending: false,
            release_pending: false,
            task: tokio::spawn(async {}).id(),
        },
    )]);
    let check = |viewers: &BTreeMap<_, _>, visible, pending| {
        broadcast_participants(viewers, Some(id), &|event| {
            let HostNotice::Participants { viewers, input_pending } = event else { panic!() };
            assert_eq!(!viewers.is_empty(), visible);
            assert_eq!(input_pending, pending);
        });
    };
    check(&viewers, false, true);
    viewers.get_mut(&id).unwrap().ready = true;
    check(&viewers, true, false);
    viewers.get_mut(&id).unwrap().release_pending = true;
    check(&viewers, true, true);
    viewers.get_mut(&id).unwrap().release_pending = false;
    viewers.get_mut(&id).unwrap().ending = true;
    check(&viewers, false, true);
    viewers.get_mut(&id).unwrap().ending = false;
    drop(receiver);
    check(&viewers, true, true);
    viewers.remove(&id);
    assert!(!input_pending(&viewers, None));
}
