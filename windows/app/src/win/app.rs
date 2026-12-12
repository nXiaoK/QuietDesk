//! The sessions behind the windows: a listener for authenticated viewers, and a viewer connection
//! with its decode thread. Both run on the network thread's runtime and report through callbacks.

pub use super::account::verify_helper as verify_account_helper;
use super::account_host::GrantOrigin;
use super::account_relay::PlatformRelay;
use super::account_synced_relay::HostRelay;
pub use super::account_synced_relay::verify_relay_sync;
use super::approved_connections::ApprovedConnections;
use super::codec::{MediaFoundation, Picture, VideoDecoder};
use super::desktop_session::DesktopLease;
pub use super::diagnostic_export::ControlRoute as DiagnosticControlRoute;
use super::diagnostic_export::{DecodeTiming, FrameTiming};
use super::pipeline::WindowsHost;
pub use super::route_history::Reason as DiagnosticRouteSelection;
use super::session_effects::EndLock;
pub use super::tailnet::{TailnetRoute, ViewerTarget};
use super::util::Com;
use crate::managed_host_access::{Access, LEASE};
use quietdesk_core::clipboard::pdf_print;
use quietdesk_core::clipboard::{Exchange, Role};
use quietdesk_core::clipboard_session::SessionClipboard;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::host::{self, AuxiliaryRouter, BoundAuxiliary, HostCommand, HostConnections, HostEvent, HostOptions, ParticipantAction};
use quietdesk_core::media::{DecodeReceipt, MediaStreamId, window};
use quietdesk_core::messages::{DesktopWait, DeviceIdentity, RemoteDesktopAction, SessionEffectsState, StreamSettings, VideoCodec};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::pairing_approval::{self, APPROVAL_TIMEOUT, HostPending, Incoming};
use quietdesk_core::peer::{self, PeerConfig};
use quietdesk_core::pixel::nv12_to_bgra;
use quietdesk_core::reliability::{self, Attempt, RetryStatus, ViewerControl};
use quietdesk_core::tls;
use quietdesk_core::tls::{ChannelRole, CredentialScope};
use quietdesk_core::video::VideoPacket;
use quietdesk_core::viewer::{DecoderCapability, VideoScenario, ViewerEnd, ViewerEvent, ViewerPlatform, ViewerVideoCapabilities};
use std::collections::{BTreeMap, VecDeque};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant as WallInstant};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinSet;
use tokio::time::Instant;
use uuid::Uuid;

const ACCOUNT_GRANT_ENDED: &str = "账号会话凭据已撤销或到期";
const REQUIRED: &str = "组织要求强制准入或桌面数据策略，当前 Windows 客户端已停止共享";
const UNVERIFIED: &str = "组织主机绑定或策略无法验证，请检查账号登录和服务器连接";

#[derive(Clone, PartialEq, Eq)]
struct PolicyIdentity {
    membership: super::account::Membership,
    epoch: u64,
}

fn policy_identity(account: &super::account::Account) -> Option<PolicyIdentity> {
    let state = account.snapshot()?;
    Some(PolicyIdentity { membership: state.membership()?, epoch: state.directory_epoch })
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct HostPolicy {
    organization_id: Option<Uuid>,
    #[serde(default)]
    detached: bool,
    #[serde(default)]
    revision: u64,
    required: bool,
}

async fn fetch_host_policy(account: super::account::Account, epoch: u64) -> Option<HostPolicy> {
    use quietdesk_core::account::AccountBridge;
    tokio::time::timeout(
        LEASE,
        tokio::task::spawn_blocking(move || {
            let reply = account.request("account.organization.hostAccess", serde_json::json!({"directoryEpoch":epoch})).ok()?;
            serde_json::from_value(reply).ok()
        }),
    )
    .await
    .ok()?
    .ok()?
}

fn apply_host_policy(access: &mut Access<Instant>, identity: &PolicyIdentity, policy: HostPolicy, started: Instant) -> Option<&'static str> {
    let binding = serde_json::to_vec(&identity.membership).expect("serializable account binding");
    let applied = access.apply(&binding, policy.organization_id.is_some(), policy.detached, policy.required, started);
    if applied.is_err() {
        log::warn!("could not retain the local organization host binding");
    }
    if policy.required {
        log::info!("organization host policy revision {} requires an unsupported policy", policy.revision);
        Some(REQUIRED)
    } else if applied.is_err() || !access.permits(Instant::now()) {
        Some(UNVERIFIED)
    } else {
        None
    }
}

#[derive(Debug)]
pub enum HostNotice {
    Listening(Arc<TcpListener>),
    MediaSocket(bool, Arc<std::net::UdpSocket>),
    /// Sharing could not start or had to stop.
    Failed(String),
    Approval(ConnectionApproval),
    AccountApproval(super::account_host::Approval),
    SessionNoteOffer(Uuid, super::session_notes::Offer),
    SessionNoteResult(Uuid, super::session_notes::Scope, Result<()>),
    MappingApproval {
        target: quietdesk_core::port_mapping::PortMappingTarget,
        consent: MappingConsent,
        reply: oneshot::Sender<bool>,
    },
    DistributionApproval {
        request: quietdesk_core::file_transfer::DistributionRequest,
        peer: Uuid,
        consent: MappingConsent,
        reply: oneshot::Sender<Option<quietdesk_core::file_transfer::DistributionGrant>>,
    },
    EffectsApproval {
        add: SessionEffectsState,
        consent: MappingConsent,
        reply: oneshot::Sender<bool>,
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
    Connected(Uuid),
    Participants(Vec<Participant>),
    Session(HostEvent),
    Ended(String),
}

pub struct ConnectionApproval {
    pub(super) name: String,
    pub(super) comparison_code: String,
    pub(super) address: Option<SocketAddr>,
    pub(super) reply: oneshot::Sender<bool>,
}

impl std::fmt::Debug for ConnectionApproval {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ConnectionApproval").finish_non_exhaustive()
    }
}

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
    Auxiliary(Option<Uuid>, BoundAuxiliary),
}

async fn open_host_connection(
    mut tcp: TcpStream,
    acceptor: Option<tls::Acceptor>,
    approved: Option<ApprovedConnections>,
    host_name: String,
    account: super::account_host::Host,
    synced_relay: bool,
) -> Result<HostOpening> {
    let incoming = pairing_approval::classify(&mut tcp).await?;
    if synced_relay && !matches!(incoming, Incoming::Legacy) {
        return Err(DeskError::Pairing("账号自托管中继连接需要本机配对码".into()));
    }
    match incoming {
        Incoming::Legacy => {
            let acceptor = acceptor.ok_or_else(|| DeskError::invalid("本机配对码待配置"))?;
            let (role, stream) = acceptor.accept_channel(tcp).await?;
            Ok(match role {
                ChannelRole::Control => HostOpening::Control { stream, grant: None },
                ChannelRole::Media(role) => HostOpening::Auxiliary(None, BoundAuxiliary::read(role, stream).await?),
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
                ChannelRole::Media(role) => HostOpening::Auxiliary(Some(id), BoundAuxiliary::read(role, stream).await?),
            })
        }
    }
}

fn serve_standalone(
    host: &mut quietdesk_core::standalone_host::StandaloneHost,
    role: ChannelRole,
    id: uuid::Uuid,
    stream: tls::SecureStream,
    account: super::account_host::Host,
    input_suspended: Arc<Mutex<bool>>,
    notify: impl Fn(HostNotice) + Send + Sync + 'static,
) {
    host.accept(
        stream,
        role,
        id,
        move || matches!(account.lookup(id), Some((_, _, _, CredentialScope::Full))),
        move |target| {
            let (reply, decision) = oneshot::channel();
            if let Some(consent) = acquire_local_consent(&input_suspended) {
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

pub(super) fn acquire_local_consent(input_suspended: &Arc<Mutex<bool>>) -> Option<MappingConsent> {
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
    account: super::account_host::Host,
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
pub struct HostActivity(Mutex<HostActivityState>);

#[derive(Default, PartialEq, Eq)]
enum HostActivityState {
    #[default]
    Idle,
    Connected,
    Restarting,
    ConfirmingAccount,
}

impl HostActivity {
    pub(super) fn connected(&self) -> bool {
        *self.0.lock().unwrap() == HostActivityState::Connected
    }

    fn start_session(&self) -> Option<HostActivityGuard<'_>> {
        self.claim(HostActivityState::Connected).then(|| HostActivityGuard(self))
    }

    pub(super) fn begin_account_consent(&self) -> Option<HostActivityGuard<'_>> {
        self.claim(HostActivityState::ConfirmingAccount).then(|| HostActivityGuard(self))
    }

    pub(super) fn begin_restart(&self) -> bool {
        self.claim(HostActivityState::Restarting)
    }

    pub(super) fn cancel_restart(&self) {
        let mut state = self.0.lock().unwrap();
        if *state == HostActivityState::Restarting {
            *state = HostActivityState::Idle;
        }
    }

    fn claim(&self, next: HostActivityState) -> bool {
        let mut current = self.0.lock().unwrap();
        if *current != HostActivityState::Idle {
            return false;
        }
        *current = next;
        true
    }
}

pub(super) struct HostActivityGuard<'a>(&'a HostActivity);

impl Drop for HostActivityGuard<'_> {
    fn drop(&mut self) {
        *self.0.0.lock().unwrap() = HostActivityState::Idle;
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

/// Connections that have not authenticated yet. A full queue gives up its oldest handshake instead of refusing the
/// newest, so sockets that never speak cannot keep a paired viewer out.
struct Handshakes<T> {
    tasks: JoinSet<Result<T>>,
    order: VecDeque<(tokio::task::Id, tokio::task::AbortHandle)>,
}

impl<T> Default for Handshakes<T> {
    fn default() -> Self {
        Self { tasks: JoinSet::new(), order: VecDeque::new() }
    }
}

impl<T: Send + 'static> Handshakes<T> {
    const LIMIT: usize = 32;
    const DEADLINE: Duration = Duration::from_secs(20);

    fn admit(&mut self, opening: impl Future<Output = Result<T>> + Send + 'static) {
        while self.order.len() >= Self::LIMIT {
            if let Some((_, oldest)) = self.order.pop_front() {
                oldest.abort();
            }
        }
        let handle = self.tasks.spawn(async move {
            tokio::time::timeout(Self::DEADLINE, opening).await.unwrap_or_else(|_| Err(DeskError::Network("连接未在限定时间内完成配对握手".into())))
        });
        self.order.push_back((handle.id(), handle));
    }

    fn is_empty(&self) -> bool {
        self.tasks.is_empty()
    }

    fn abort_all(&mut self) {
        self.order.clear();
        self.tasks.abort_all();
    }

    async fn join_next(&mut self) -> Option<Result<T>> {
        let (id, result) = match self.tasks.join_next_with_id().await? {
            Ok((id, result)) => (id, result),
            Err(error) => (error.id(), Err(DeskError::Network("配对握手已被新的连接替换".into()))),
        };
        self.order.retain(|(pending, _)| *pending != id);
        Some(result)
    }
}

#[cfg(test)]
#[tokio::test]
async fn idle_unauthenticated_connections_do_not_keep_a_viewer_out() {
    use tokio::io::AsyncWriteExt;
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let mut waiting = Handshakes::default();
    let mut idle = Vec::new();
    for _ in 0..Handshakes::<Incoming>::LIMIT * 2 {
        idle.push(TcpStream::connect(address).await.unwrap());
        let (mut tcp, _) = listener.accept().await.unwrap();
        waiting.admit(async move { pairing_approval::classify(&mut tcp).await });
    }
    let mut viewer = TcpStream::connect(address).await.unwrap();
    viewer.write_all(&[0x16]).await.unwrap();
    let (mut tcp, _) = listener.accept().await.unwrap();
    waiting.admit(async move { pairing_approval::classify(&mut tcp).await });
    let classified = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let Some(Ok(incoming)) = waiting.join_next().await {
                break incoming;
            }
        }
    })
    .await
    .expect("the viewer must be served while idle sockets are still open");
    assert_eq!(classified, Incoming::Legacy);
    assert!(waiting.order.len() < Handshakes::<Incoming>::LIMIT);
    drop(idle);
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
    pub(super) id: Uuid,
    pub(super) name: String,
    pub(super) controls: bool,
    pub(super) deny_control: bool,
}

struct ActiveViewer {
    participant: Participant,
    commands: mpsc::UnboundedSender<HostCommand>,
    display_mode: Arc<Mutex<Option<super::pipeline::DisplayModeControl>>>,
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

fn broadcast_participants(viewers: &BTreeMap<Uuid, ActiveViewer>, notify: &impl Fn(HostNotice)) {
    notify(HostNotice::Participants(viewers.values().filter(|viewer| viewer.ready && !viewer.ending).map(|viewer| viewer.participant.clone()).collect()));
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
    serve_host_with_account(port, Some(key), options, commands, activity, super::account::AccountSlot::default(), None, notify).await;
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn serve_host_with_account(
    port: u16,
    key: Option<PairingKey>,
    options: Arc<Mutex<HostOptions>>,
    mut commands: mpsc::UnboundedReceiver<HostCommand>,
    activity: Arc<HostActivity>,
    account: super::account::AccountSlot,
    mut lock_next_session: Option<Arc<EndLock>>,
    notify: impl Fn(HostNotice) + Clone + Send + Sync + 'static,
) {
    let slot = account.clone();
    let mut access = Access::new(account.policy_profile());
    let account_at_start = slot.get();
    let mut identity = account_at_start.as_ref().and_then(policy_identity);
    if access.bound() {
        let started = Instant::now();
        let (Some(account), Some(signed_in)) = (account_at_start, identity.as_ref()) else {
            return notify(HostNotice::Failed(UNVERIFIED.into()));
        };
        let Some(policy) = fetch_host_policy(account, signed_in.epoch).await.filter(|_| slot.get().as_ref().and_then(policy_identity) == identity) else {
            return notify(HostNotice::Failed(UNVERIFIED.into()));
        };
        if let Some(reason) = apply_host_policy(&mut access, signed_in, policy, started) {
            return notify(HostNotice::Failed(reason.into()));
        }
    }
    let listener = match TcpListener::bind(("0.0.0.0", port)).await {
        Ok(listener) => listener,
        Err(error) => return notify(HostNotice::Failed(format!("无法监听端口 {port}：{error}"))),
    };
    let mut direct_files = DirectFiles::default();
    let acceptor = match key.as_ref().map(|key| tls::Acceptor::new_with_files(key, direct_files.open.clone())).transpose() {
        Ok(acceptor) => acceptor,
        Err(error) => return notify(HostNotice::Failed(error.to_string())),
    };
    let listener = Arc::new(listener);
    notify(HostNotice::Listening(listener.clone()));
    let share_port = listener.local_addr().ok().map(|local| local.port());
    let platform_relay = share_port.map(|port| PlatformRelay::start(account.clone(), port));
    let device = options.lock().unwrap().device_id;
    let synced_relay = match (account.synced_relay_enabled() && acceptor.is_some(), device, share_port) {
        (true, Some(device), Some(port)) => match HostRelay::open(account.clone(), device, port).await {
            Ok(relay) => Some(relay),
            Err(error) => {
                log::warn!("could not open the local synchronized relay listener: {error}");
                None
            }
        },
        _ => None,
    };
    let approved = ApprovedConnections::for_account().ok();
    let account = super::account_host::Host::new(account);
    let managed = crate::managed::is_managed_app();
    let host_name = options.lock().unwrap().name.clone();
    let file_notices = notify.clone();
    let input_suspended = Arc::new(Mutex::new(false));
    let file_consent = input_suspended.clone();
    let file_account = account.clone();
    let file_namespace = account.clone();
    let file_host = super::clipboard_session::storage_root()
        .and_then(|path| {
            quietdesk_core::file_transfer::FileTransferHost::new(
                &path.with_file_name("Files").join("Received"),
                Arc::new(super::clipboard_storage::WindowsStorage),
                &host_name,
                "Windows",
            )
        })
        .ok()
        .map(|host| {
            host.with_sender_namespace(move |id| file_namespace.file_sender_namespace(id)).with_distribution(move |request| {
                let (reply, decision) = oneshot::channel();
                if let Some(peer) = file_account.file_peer(request.credential)
                    && let Some(consent) = acquire_local_consent(&file_consent)
                {
                    file_notices(HostNotice::DistributionApproval { request, peer, consent, reply });
                }
                decision
            })
        });
    let mut standalone = Some(quietdesk_core::standalone_host::StandaloneHost::new(file_host));
    let mut next_approval = Instant::now();
    let mut account_exchanges = JoinSet::new();
    let shared_capture = super::pipeline::SharedCaptures::default();
    let mut waiting = Handshakes::default();
    let mut approvals = JoinSet::new();
    let mut sessions = JoinSet::new();
    let mut viewers: BTreeMap<Uuid, ActiveViewer> = BTreeMap::new();
    let mut activity_guard = None;
    let mut tool_owner = None;
    let mut input_owner = None;
    let mut stopping = false;
    let mut display_check = tokio::time::interval(Duration::from_secs(2));
    display_check.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let (events, mut session_events) = mpsc::unbounded_channel();
    let mut policy_requests = JoinSet::new();
    let mut policy_tick = tokio::time::interval(Duration::from_millis(250));
    policy_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut next_policy = Instant::now();
    let mut policy_failure: Option<&'static str> = None;
    loop {
        if let Some(reason) = policy_failure
            && !stopping
        {
            stopping = true;
            waiting.abort_all();
            approvals.abort_all();
            account_exchanges.abort_all();
            standalone.take();
            direct_files.revoke();
            super::display_mode_session::Fence::invalidate_approval();
            for viewer in viewers.values_mut() {
                viewer.ending = true;
                let _ = viewer.commands.send(HostCommand::End);
            }
            log::info!("organization host stopped sharing: {reason}");
        }
        if stopping && sessions.is_empty() {
            if let Some(reason) = policy_failure {
                notify(HostNotice::Failed(reason.into()));
            }
            return;
        }
        let expiry = access.deadline();
        tokio::select! {
            _ = async { tokio::time::sleep_until(expiry.expect("policy deadline")).await }, if !stopping && expiry.is_some() => {
                policy_failure = Some(UNVERIFIED);
            }
            _ = policy_tick.tick(), if !stopping => {
                access.refresh_binding();
                let account = slot.get();
                let current = account.as_ref().and_then(policy_identity);
                if identity != current {
                    identity = current;
                    access.reset();
                    next_policy = Instant::now();
                }
                if !access.permits(Instant::now()) {
                    policy_failure = Some(UNVERIFIED);
                } else if policy_requests.is_empty() && Instant::now() >= next_policy
                    && let Some(requested) = identity.clone()
                    && let Some(account) = account.filter(|account| access.bound() || account.snapshot().is_some_and(|s| s.server.features.managed_machines))
                {
                    let started = Instant::now();
                    next_policy = started + Duration::from_secs(3);
                    policy_requests.spawn(async move {
                        let policy = fetch_host_policy(account, requested.epoch).await;
                        (requested, started, policy)
                    });
                }
            }
            result = policy_requests.join_next(), if !stopping && !policy_requests.is_empty() => {
                if let Some(Ok((requested, started, Some(policy)))) = result
                    && Some(&requested) == slot.get().as_ref().and_then(policy_identity).as_ref()
                {
                    policy_failure = apply_host_policy(&mut access, &requested, policy, started);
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
                if !access.permits(Instant::now())
                    || access.bound() && slot.get().as_ref().and_then(policy_identity) != identity
                {
                    policy_failure = Some(UNVERIFIED);
                    continue;
                }
                let (stream, grant, via_sync, desktop) = match secured {
                    Some(Ok((HostOpening::Control { stream, grant }, via_sync, desktop))) => (stream, grant, via_sync, desktop),
                    Some(Ok((HostOpening::Approval { pending, address, store }, _, desktop))) => {
                        if desktop.check().is_ok() && viewers.is_empty() && approvals.is_empty() && Instant::now() >= next_approval {
                            next_approval = Instant::now() + Duration::from_secs(5);
                            approvals.spawn(settle_approval(*pending, address, store, desktop, notify.clone()));
                        }
                        continue;
                    }
                    Some(Ok((HostOpening::AccountExchange(tcp), _, desktop))) => {
                        start_account_exchange(&mut account_exchanges, tcp, account.clone(), approved.clone(), managed.then_some(desktop), notify.clone());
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
                            viewer.auxiliary.try_route(candidate);
                        }
                        continue;
                    }
                    Some(Err(error)) => {
                        log::info!("a connection did not complete the pairing handshake: {error}");
                        continue;
                    }
                    _ => continue,
                };
                if sessions.len() >= host::WINDOWS_VIEWER_LIMIT || desktop.check().is_err() {
                    continue;
                }
                let source = stream.get_ref().peer_addr().ok();
                let registration = source
                    .and_then(|source| if via_sync { synced_relay.as_ref()?.registration_for(source) } else { platform_relay.as_ref()?.registration_for(source) });
                if via_sync && registration.is_none() {
                    continue;
                }
                let id_route = if via_sync {
                    None
                } else if registration.is_some() {
                    Some("relay")
                } else {
                    source.filter(|address| address.ip().is_loopback()).map(|_| "line")
                };
                let organization = grant.as_ref().and_then(|grant| match &grant.origin {
                    GrantOrigin::Organization(organization) => Some(organization.clone()),
                    _ => None,
                });
                let deny_control = organization.as_ref().is_some_and(|organization| organization.deny_control());
                let organization_session = if let Some(organization) = &organization {
                    let Some(session) = organization.begin() else { continue };
                    Some(session)
                } else {
                    None
                };
                if activity_guard.is_none() {
                    let Some(guard) = activity.start_session() else { continue };
                    activity_guard = Some(guard);
                }
                approvals.abort_all();
                super::display_mode_session::Fence::start_session();
                let display_mode = Arc::new(Mutex::new(None));
                let capture_mode = display_mode.clone();
                let id = Uuid::new_v4();
                let first = viewers.is_empty();
                let current = options.lock().unwrap().clone();
                let current = if first { current } else { current.additional_windows_viewer() };
                let (session_commands, queue) = mpsc::unbounded_channel();
                let (auxiliary, accepted) = AuxiliaryRouter::channel();
                let credential = grant.as_ref().map(|grant| grant.id);
                let description = source.map_or_else(|| "观看者".into(), |address| format!("观看者 {address}"));
                let control = session_commands.clone();
                let route_registration = registration.clone();
                let can_control = current.allow_control && !deny_control;
                let lock_after_session = first.then(|| lock_next_session.take()).flatten();
                let events = events.clone();
                let report = notify.clone();
                let account = account.clone();
                let approved = approved.clone();
                let input_suspended = input_suspended.clone();
                let shared_capture = shared_capture.clone();
                let task = sessions.spawn(async move {
                    let _organization_session = organization_session;
                    let revoked = async {
                        match organization {
                            Some(organization) => organization.invalidated().await,
                            None => std::future::pending().await,
                        }
                    };
                    tokio::pin!(revoked);
                    let run = async {
                        let mut id_session = if let Some(grant) = &grant
                            && matches!(grant.origin, GrantOrigin::Code(..) | GrantOrigin::TrustedId(_))
                        {
                            let route = id_route.ok_or_else(|| DeskError::Pairing("账号会话连接路径无效".into()))?;
                            let authorization = tokio::select! {
                                result = tokio::time::timeout(Duration::from_secs(10), account.id_session(grant.origin.clone(), route)) => {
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
                            routed_auxiliary: Some(accepted),
                            deny_control,
                            datagram: address,
                            datagram_observer: address.filter(|a| !via_sync && a.ip() == std::net::Ipv4Addr::LOCALHOST).map(|_| {
                                Arc::new(move |active, socket| media_report(HostNotice::MediaSocket(active, socket))) as quietdesk_core::datagram_transport::HostSocketObserver
                            }),
                            ..Default::default()
                        };
                        let lock_choice = lock_after_session.as_deref();
                        let _ = events.send((id, None));
                        let (peer, incoming) = peer::spawn(stream, PeerConfig::default());
                        let rescan = session_commands.clone();
                        let mut platform = WindowsHost::start_shared(
                            current.preferred_display, desktop.clone(), shared_capture,
                            move || rescan.send(HostCommand::RefreshDisplays).is_ok(),
                        );
                        let actor = credential.map_or_else(|| format!("pairing:{id}"), |id| id.to_string());
                        let target = current.device_id.map_or_else(|| "local-installation".into(), |id| id.to_string());
                        platform.bind_session_tools(actor, target);
                        *capture_mode.lock().unwrap() = Some(platform.display_mode_control());
                        let annotations = report.clone();
                        platform.bind_annotation(move |update| annotations(HostNotice::Annotation(id, update)));
                        platform.suspend_input_while(input_suspended.clone());
                        let effects = report.clone();
                        platform.bind_effects_dialog(move |add, consent, reply| effects(HostNotice::EffectsApproval { add, consent, reply }));
                        let relay_assist = registration.map(|relay| Arc::new(move |secret| relay.enable_peer_assist(secret)) as Arc<dyn Fn([u8; 32]) + Send + Sync>);
                        let notes = id_session.as_ref().and_then(|session| {
                            let (bridge, scope) = session.notes()?;
                            let label = grant.as_ref()?.origin.note_label()?;
                            Some((bridge.clone(), scope.clone(), session.id().clone(), label))
                        });
                        let (approve_note, mut note_requests) = mpsc::channel(1);
                        let offered_note = std::sync::atomic::AtomicBool::new(false);
                        let mut note_request = JoinSet::new();
                        let session = host::run_with_relay_assist(
                            peer.clone(), incoming, &mut platform, current, queue,
                            |event| {
                                if matches!(event, HostEvent::Streaming(_)) {
                                    if let Some(choice) = lock_choice {
                                        choice.stream_started();
                                    }
                                    if let Some((_, scope, _, label)) = &notes
                                        && !offered_note.swap(true, std::sync::atomic::Ordering::Relaxed)
                                    {
                                        report(HostNotice::SessionNoteOffer(id, super::session_notes::Offer {
                                            label: label.clone(), scope: scope.clone(), approve: approve_note.clone(), input_suspended: input_suspended.clone(),
                                        }));
                                    }
                                }
                                let _ = events.send((id, Some(event)));
                            },
                            connections, relay_assist,
                        );
                        tokio::pin!(session);
                        let mut checks = tokio::time::interval(Duration::from_millis(250));
                        checks.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                        let mut revoking = false;
                        let reason = loop {
                            tokio::select! {
                                biased;
                                reason = &mut session => break reason,
                                _ = &mut revoked, if !revoking => {
                                    super::display_mode_session::Fence::invalidate_approval();
                                    revoking = true;
                                    note_requests.close();
                                    let _ = session_commands.send(HostCommand::End);
                                }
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
                                        super::display_mode_session::Fence::invalidate_approval();
                                        revoking = true;
                                        note_requests.close();
                                        let _ = session_commands.send(HostCommand::End);
                                    }
                                }
                            }
                        };
                        note_requests.close();
                        if tokio::time::timeout(Duration::from_millis(250), peer.finished()).await.is_err() {
                            peer.abort();
                        }
                        let local_lock = lock_choice.is_some_and(EndLock::take_request) && !revoking && !grant_ended();
                        let available = desktop.check().is_ok();
                        let mut id_lock = false;
                        if let Some(mut id_session) = id_session.take() {
                            id_lock = id_session.lock_after_session();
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
                            match super::inject::desktop_action(RemoteDesktopAction::LockScreen) {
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
                        Ok::<_, DeskError>(detail)
                    }.await;
                    (id, run.unwrap_or_else(|error| error.to_string()))
                });
                viewers.insert(id, ActiveViewer {
                    participant: Participant { id, name: description, controls: can_control, deny_control },
                    commands: control, display_mode, auxiliary, credential, source, via_sync, registration: route_registration, ready: false, ending: false, release_pending: false, task: task.id(),
                });
                if can_control {
                    input_owner = Some(id);
                }
                if first {
                    tool_owner = Some(id);
                }

            }
            finished = sessions.join_next_with_id(), if !sessions.is_empty() => {
                let (id, detail) = match finished {
                    Some(Ok((_, ended))) => ended,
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
                    if let Some(owner) = tool_owner.filter(|_| present.is_some()) {
                        notify(HostNotice::Connected(owner));
                    }
                }
                broadcast_participants(&viewers, &notify);
                if viewers.is_empty() {
                    activity_guard = None;
                    notify(HostNotice::Ended(detail));
                }
            }
            Some((id, event)) = session_events.recv() => {
                if let Some(viewer) = viewers.get_mut(&id) {
                    let Some(event) = event else {
                        viewer.ready = true;
                        if tool_owner == Some(id) {
                            notify(HostNotice::Connected(id));
                        }
                        broadcast_participants(&viewers, &notify);
                        continue;
                    };
                    if let HostEvent::ControlPermission(allowed) = event {
                        if input_owner == Some(id) && viewer.release_pending && !allowed {
                            input_owner = None;
                            viewer.participant.controls = false;
                            viewer.release_pending = false;
                            broadcast_participants(&viewers, &notify);
                        }
                        continue;
                    }
                    if let HostEvent::ViewerIdentity(identity) = &event {
                        viewer.participant.name = format!("{} · {}", identity.name, viewer.source.map_or_else(|| "远程连接".into(), |addr| addr.to_string()));
                        broadcast_participants(&viewers, &notify);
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
                    super::display_mode_session::Fence::invalidate_approval();
                }
                match command {
                    HostCommand::MatchLocalDisplay => {
                        if let Some(viewer) = input_owner.and_then(|id| viewers.get(&id))
                            && viewer.ready && !viewer.ending && viewer.participant.controls
                            && let Some(control) = viewer.display_mode.lock().unwrap().as_ref()
                            && let Some(consent) = acquire_local_consent(&input_suspended)
                        {
                            let approved_session = super::display_mode_session::Fence::current();
                            control.request(super::display_mode_session::Request {
                                approved_session, consent, notify: Arc::new(notify.clone()),
                            });
                        } else {
                            notify(HostNotice::ModeStatus("当前没有可临时匹配的控制会话".into()));
                        }
                    }
                    HostCommand::AllowDirectFiles(chosen) => {
                        let viewer = DirectFiles::approved(chosen, tool_owner, |id| viewers.get(&id).is_some_and(|viewer| viewer.ready && !viewer.ending));
                        match viewer.filter(|_| acceptor.is_some() && !managed) {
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
                        if let Some(viewer) = viewers.get_mut(&id) {
                            viewer.ending = true;
                            let _ = viewer.commands.send(HostCommand::End);
                        }
                    }
                    HostCommand::Participant(id, ParticipantAction::ViewOnly) if input_owner == Some(id) => {
                        if relinquish(&mut viewers, &mut input_owner).await {
                            input_owner = None;
                        }
                    }
                    HostCommand::Participant(id, ParticipantAction::GrantInput) => {
                        let input_enabled = options.lock().unwrap().allow_control;
                        if input_enabled && viewers.get(&id).is_some_and(|viewer| viewer.ready && !viewer.ending && !viewer.participant.deny_control)
                            && input_owner != Some(id) && relinquish(&mut viewers, &mut input_owner).await
                        {
                            grant_input(&mut viewers, &mut input_owner, id);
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
                        match super::displays::outputs() {
                            Ok(outputs) if requested.is_none_or(|id| outputs.iter().any(|d| d.info.id == id)) => {
                                options.lock().unwrap().preferred_display = requested;
                                notify(HostNotice::Session(HostEvent::LocalDisplaySelected(requested)));
                            }
                            Ok(_) => notify(HostNotice::DisplayError("所选显示器当前不可用".into())),
                            Err(error) => notify(HostNotice::DisplayError(error.to_string())),
                        }
                    }
                    HostCommand::RefreshDisplays => {
                        match super::displays::outputs() {
                            Ok(outputs) => {
                                let selected = super::displays::preferred(&outputs, options.lock().unwrap().preferred_display).info.id;
                                let displays = super::displays::directory(outputs, Some(selected));
                                notify(HostNotice::Session(HostEvent::Displays { displays, selected, error: None }));
                            }
                            Err(error) => notify(HostNotice::DisplayError(error.to_string())),
                        }
                    }
                    _ => {}
                }
                broadcast_participants(&viewers, &notify);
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

fn grant_input(viewers: &mut BTreeMap<Uuid, ActiveViewer>, owner: &mut Option<Uuid>, id: Uuid) {
    if let Some(viewer) = viewers.get_mut(&id)
        && !viewer.ending
        && !viewer.participant.deny_control
        && viewer.commands.send(HostCommand::AllowControl(true)).is_ok()
    {
        viewer.participant.controls = true;
        *owner = Some(id);
    }
}

/// The latest decoded picture, shared between the decode thread and the window that draws it.
#[derive(Clone, Default)]
pub struct Frame {
    pub stream: Option<MediaStreamId>,
    pub codec: Option<quietdesk_core::messages::VideoCodec>,
    pub display: Option<DisplayGeometry>,
    pub tone_mapped_pq: bool,
    pub width: usize,
    pub height: usize,
    /// Rows of `width * 4` bytes, top down.
    pub bgra: Arc<Vec<u8>>,
    /// Counts pictures, so a reader can tell whether it has drawn this one.
    pub serial: u64,
    pub(super) timing: Option<FrameTiming>,
}

/// Identifies the displayed coordinate space even when two monitors encode to the same video size.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DisplayGeometry {
    pub id: u32,
    pub revision: u64,
    width: u32,
    height: u32,
    bounds: Option<quietdesk_core::display::RemoteDisplayBounds>,
}

impl DisplayGeometry {
    pub(super) fn pointer_size(display: Option<Self>, video: (usize, usize)) -> (f64, f64) {
        match display.and_then(|geometry| geometry.bounds) {
            Some(bounds) if bounds.width > 0 && bounds.height > 0 => (f64::from(bounds.width), f64::from(bounds.height)),
            _ => (video.0 as f64, video.1 as f64),
        }
    }

    pub fn selected(displays: &[quietdesk_core::display::RemoteDisplayInfo], selected: Option<u32>, revision: u64) -> Option<Self> {
        displays.iter().find(|display| Some(display.id) == selected).map(|display| Self {
            id: display.id,
            width: display.width,
            height: display.height,
            bounds: display.bounds,
            revision,
        })
    }
}

impl Frame {
    fn update(&mut self, picture: Picture<'_>) {
        let converting = WallInstant::now();
        self.width = picture.width;
        self.height = picture.height;
        if Arc::get_mut(&mut self.bgra).is_none() {
            self.bgra = Arc::default();
        }
        let pixels = Arc::get_mut(&mut self.bgra).unwrap();
        pixels.resize(self.width * self.height * 4, 0);
        self.tone_mapped_pq = picture.main10_pq;
        if picture.main10_pq {
            quietdesk_core::pixel::hdr::p010_to_bgra(picture.luma, picture.chroma, self.width, self.height, pixels);
        } else {
            nv12_to_bgra(picture.luma, picture.chroma, self.width, self.height, picture.color, pixels);
        }
        let converted = WallInstant::now();
        self.timing = Some(FrameTiming { decode: None, converting, converted, published: converted });
    }

    pub(super) fn for_upload(&self, uploaded: Option<u64>) -> Option<Self> {
        (uploaded != Some(self.serial) && self.width > 0 && self.height > 0 && self.bgra.len() == self.width * self.height * 4).then(|| self.clone())
    }

    fn present(&mut self, next: &mut Self) {
        next.serial = self.serial + 1;
        if let Some(timing) = &mut next.timing {
            timing.published = WallInstant::now();
        }
        std::mem::swap(self, next);
    }
}

pub(super) fn open_clipboard(role: Role, enabled: bool) -> Option<SessionClipboard> {
    use super::clipboard_session::{NativeClipboard, storage_root};
    use super::clipboard_storage::WindowsStorage;

    let exchange = Exchange::with_storage(role, storage_root().ok()?, enabled, true, Arc::new(WindowsStorage)).ok()?;
    let owner = NativeClipboard::start(exchange.input.clone(), false).ok()?;
    Some(SessionClipboard::new(exchange, move |action| owner.action(action)))
}

/// Where a viewer session reports to. Called from the network and decode threads.
pub trait ViewerSink: Send + Sync + 'static {
    fn session_tools(&self) -> bool {
        false
    }
    fn display_refresh_hz(&self) -> Option<i64> {
        None
    }
    fn plays_audio(&self) -> bool {
        false
    }
    fn clipboard_preference(&self) -> Option<bool> {
        None
    }
    fn local_identity(&self) -> Option<&DeviceIdentity> {
        None
    }
    fn confirms_quality(&self) -> bool {
        false
    }
    fn confirmed_quality_for_host(
        &self,
        _: Option<uuid::Uuid>,
        settings: StreamSettings,
        scenario: Option<VideoScenario>,
    ) -> (StreamSettings, Option<VideoScenario>) {
        (settings, scenario)
    }
    fn quality_selection(&self, _: StreamSettings, _: Option<VideoScenario>, _: bool) {}
    fn system_audio_layout(&self, _: quietdesk_core::audio::AudioLayout) {}
    fn event(&self, event: ViewerEvent);
    fn pdf_print_event(&self, _event: pdf_print::Event) {}
    fn tailnet_route(&self, _: Option<TailnetRoute>) {}
    fn diagnostic_control_route(&self, _: DiagnosticControlRoute) {}
    fn diagnostic_route_selection(&self, _: Option<DiagnosticRouteSelection>) {}
    fn account_route(&self, _: String) {}
    fn account_tools(&self, _: Option<super::account_routes::ViewerToolsRoute>) {}
    fn account_identity(&self, _: quietdesk_core::account::AccountDevice, _: Option<quietdesk_core::account::AccountCredential>) {}
    fn id_secret_required(&self) {}
    fn unattended_pin(&self, _incorrect: bool, _reply: oneshot::Sender<String>) {}
    fn retry(&self, status: RetryStatus);
    fn media_receiving(&self, _stream: Option<MediaStreamId>) {}
    /// `frame` holds a new picture.
    fn frame_ready(&self, stream: Option<MediaStreamId>);
}

struct WindowsViewer<S: ViewerSink> {
    packets: Arc<DecodeQueue>,
    hevc_decodable: bool,
    main10_pq: bool,
    av1_decodable: bool,
    sink: Arc<S>,
    display: Option<DisplayGeometry>,
    media_display: Option<DisplayGeometry>,
    bound_display_stream: Option<MediaStreamId>,
    display_window: Option<quietdesk_core::display::DisplayWindow>,
    relay: Option<Arc<quietdesk_core::relay::RelayViewerBridge>>,
    pdf_print: bool,
    observe_round_trip: Option<super::route_history::RoundTripObserver>,
}

enum DecodeCommand {
    Packet { packet: VideoPacket, receipt: DecodeReceipt, first: bool, display: Option<DisplayGeometry>, queued: WallInstant, depth: usize },
    Commit(MediaStreamId),
}

impl DecodeCommand {
    fn bytes(&self) -> usize {
        match self {
            Self::Packet { packet, .. } => packet.encoded_len(),
            Self::Commit(_) => 0,
        }
    }
}

#[derive(Default)]
struct DecodeQueueState {
    commands: VecDeque<DecodeCommand>,
    in_flight_bytes: usize,
    receiving: Option<MediaStreamId>,
    closed: bool,
}

struct DecodeQueue {
    state: Mutex<DecodeQueueState>,
    ready: Condvar,
    byte_limit: usize,
}

impl DecodeQueue {
    fn new(byte_limit: usize) -> Self {
        Self { state: Mutex::default(), ready: Condvar::new(), byte_limit }
    }

    fn receiving(&self, stream: Option<MediaStreamId>) {
        let mut state = self.state.lock().unwrap();
        if state.receiving != stream {
            state.receiving = stream;
            state.commands.retain(|command| matches!(command, DecodeCommand::Packet { receipt: DecodeReceipt::Legacy(_), .. }));
        }
    }

    fn send(&self, mut command: DecodeCommand) -> Result<()> {
        let mut state = self.state.lock().unwrap();
        if state.closed {
            return Err(DeskError::platform("视频解码已停止"));
        }
        // An opening commit shares the decoder thread with the negotiated frame window.
        if state.commands.len() == window::MAX_DYNAMIC_FRAMES + 1 {
            return Err(DeskError::platform("视频解码队列已满"));
        }
        if state.in_flight_bytes + state.commands.iter().map(DecodeCommand::bytes).sum::<usize>() + command.bytes() > self.byte_limit {
            return Err(DeskError::platform("视频解码字节队列已满"));
        }
        if let DecodeCommand::Packet { depth, .. } = &mut command {
            *depth = 1 + state.commands.iter().filter(|queued| matches!(queued, DecodeCommand::Packet { .. })).count();
        }
        state.commands.push_back(command);
        self.ready.notify_one();
        Ok(())
    }

    fn recv(&self) -> Option<DecodeCommand> {
        let mut state = self.state.lock().unwrap();
        // The decoder finishes and drops the previous command before receiving the next one.
        state.in_flight_bytes = 0;
        let mut state = self.ready.wait_while(state, |state| state.commands.is_empty() && !state.closed).unwrap();
        let command = state.commands.pop_front()?;
        state.in_flight_bytes = command.bytes();
        Some(command)
    }

    /// Keep retirement ordered with the final frame swap and receipt, after decoding outside this lock.
    fn while_current<T>(&self, stream: MediaStreamId, apply: impl FnOnce() -> T) -> Option<T> {
        let state = self.state.lock().unwrap();
        (!state.closed && state.receiving == Some(stream)).then(apply)
    }

    fn close(&self) {
        let mut state = self.state.lock().unwrap();
        state.closed = true;
        state.commands.clear();
        self.ready.notify_one();
    }
}

impl<S: ViewerSink> Drop for WindowsViewer<S> {
    fn drop(&mut self) {
        self.packets.close();
    }
}

impl<S: ViewerSink> ViewerPlatform for WindowsViewer<S> {
    fn requests_presentation_binding(&self) -> bool {
        self.sink.session_tools()
    }

    fn display_window(&self) -> Option<quietdesk_core::display::DisplayWindow> {
        self.display_window
    }

    fn start_voice_capture(&mut self, epoch: std::num::NonZeroU32) -> Result<quietdesk_core::audio_session::AudioCapture> {
        super::audio::start_microphone(epoch)
    }

    fn session_capabilities(&self) -> &[quietdesk_core::capabilities::SessionCapability] {
        if self.sink.session_tools() {
            use quietdesk_core::capabilities::SessionCapability::*;
            const TOOLS: &[quietdesk_core::capabilities::SessionCapability] = &[
                SurroundSystemAudio,
                SessionPermissions,
                TextChat,
                SystemSummary,
                QualityPreset,
                RecordingConsent,
                Annotation,
                PenInput,
                TouchInput,
                TalkToHost,
                TalkToViewer,
                Gamepad,
                ControlHandoff,
                SessionPDFPrint,
                SessionPrintQueue,
            ];
            let start = usize::from(!self.sink.plays_audio());
            let end = TOOLS.len() - if self.pdf_print { 0 } else { 2 };
            &TOOLS[start..end]
        } else if self.sink.plays_audio() {
            &[quietdesk_core::capabilities::SessionCapability::QualityPreset, quietdesk_core::capabilities::SessionCapability::SurroundSystemAudio]
        } else {
            &[quietdesk_core::capabilities::SessionCapability::QualityPreset]
        }
    }
    fn pdf_print_event(&mut self, event: pdf_print::Event) {
        self.sink.pdf_print_event(event);
    }

    fn tracks_tool_replies(&self) -> bool {
        true
    }

    fn open_recording(&mut self, track: quietdesk_core::session_recording::RecordingTrack) -> Result<quietdesk_core::session_recording::RecordingWriter> {
        crate::recording::open(track)
    }

    fn video_capabilities(&self) -> ViewerVideoCapabilities {
        let mut caps =
            ViewerVideoCapabilities { display_refresh_hz: self.sink.display_refresh_hz(), main10_pq: self.main10_pq, ..ViewerVideoCapabilities::default() };
        if self.hevc_decodable {
            caps.decoders.push(DecoderCapability { codec: VideoCodec::Hevc, maximum_frame_rate: 60, maximum_megabits: 100 });
        }
        if self.av1_decodable {
            caps.decoders.push(DecoderCapability { codec: VideoCodec::Av1, maximum_frame_rate: 60, maximum_megabits: 100 });
        }
        caps
    }

    fn datagram_authenticated(&mut self, secret: [u8; 32]) {
        if let Some(relay) = &self.relay {
            relay.enable_peer_assist(secret);
        }
    }

    fn system_audio_output_layout(&self) -> quietdesk_core::audio::AudioLayout {
        super::audio::output_layout()
    }
    fn start_system_audio_playback(
        &mut self,
        epoch: std::num::NonZeroU32,
        paused: bool,
        layout: quietdesk_core::audio::AudioLayout,
    ) -> Result<quietdesk_core::audio_session::AudioPlayback> {
        super::audio::start_system_playback(epoch, paused, layout)
    }
    fn supports_audio_playback(&self) -> bool {
        self.sink.plays_audio()
    }
    fn start_audio_playback(&mut self, epoch: std::num::NonZeroU32, paused: bool) -> Result<quietdesk_core::audio_session::AudioPlayback> {
        super::audio::start_playback(epoch, paused)
    }
    fn open_clipboard(&mut self) -> Option<SessionClipboard> {
        open_clipboard(Role::Viewer, self.sink.clipboard_preference()?)
    }
    fn local_identity(&self) -> Option<&DeviceIdentity> {
        self.sink.local_identity()
    }
    fn video(&mut self, packet: VideoPacket) -> Result<()> {
        let receipt = DecodeReceipt::Legacy(packet.sequence);
        self.packets.send(DecodeCommand::Packet { packet, receipt, first: false, display: self.display, queued: WallInstant::now(), depth: 0 })
    }

    fn media_receiving(&mut self, stream: Option<MediaStreamId>) {
        self.sink.media_receiving(stream);
        self.packets.receiving(stream);
    }

    fn media_video(&mut self, packet: VideoPacket, stream: MediaStreamId, first: bool) -> Result<()> {
        let receipt = DecodeReceipt::Media(stream, packet.sequence);
        if first || self.bound_display_stream == Some(stream) {
            // Display metadata can arrive after the first packet on the media connection.
            self.media_display = self.display;
        }
        self.packets.send(DecodeCommand::Packet { packet, receipt, first, display: self.media_display, queued: WallInstant::now(), depth: 0 })
    }

    fn media_committed(&mut self, stream: MediaStreamId) -> Result<()> {
        self.packets.send(DecodeCommand::Commit(stream))
    }

    fn confirmed_quality_for_host(
        &mut self,
        device_id: Option<uuid::Uuid>,
        settings: StreamSettings,
        scenario: Option<VideoScenario>,
    ) -> (StreamSettings, Option<VideoScenario>) {
        self.sink.confirmed_quality_for_host(device_id, settings, scenario)
    }

    fn quality_selection(&mut self, settings: StreamSettings, scenario: Option<VideoScenario>, applied: bool) {
        self.sink.quality_selection(settings, scenario, applied);
    }

    fn system_audio_layout(&mut self, layout: quietdesk_core::audio::AudioLayout) {
        self.sink.system_audio_layout(layout);
    }

    fn event(&mut self, event: ViewerEvent) {
        if let ViewerEvent::Displays { canvas, displays, selected, revision, .. } = &event {
            self.bound_display_stream = canvas.and_then(|state| state.canvas_binding);
            self.display = DisplayGeometry::selected(displays, *selected, *revision);
            if *revision == 0 && self.media_display.is_none() {
                self.media_display = self.display;
            }
        }
        if let ViewerEvent::RoundTrip(ms) = &event
            && let Some(observe) = &self.observe_round_trip
        {
            observe(*ms);
        }
        self.sink.event(event);
    }
}

fn present_opening(
    packets: &DecodeQueue,
    frame: &Mutex<Frame>,
    candidate: &mut Option<MediaStreamId>,
    output: &mut Frame,
    stream: MediaStreamId,
) -> Result<bool> {
    let mut visible = frame.lock().unwrap();
    let applied = packets.while_current(stream, || -> Result<()> {
        candidate.take_if(|opening| *opening == stream).ok_or_else(|| DeskError::platform("媒体流缺少已解码的首帧"))?;
        visible.present(output);
        Ok(())
    });
    Ok(applied.transpose()?.is_some())
}

fn decode<S: ViewerSink>(
    packets: &DecodeQueue,
    acknowledgements: mpsc::UnboundedSender<DecodeReceipt>,
    frame: Arc<Mutex<Frame>>,
    sink: Arc<S>,
    ready: tokio::sync::oneshot::Sender<(bool, bool, bool)>,
) -> Result<()> {
    let _com = Com::enter();
    let _media = MediaFoundation::start()?;
    let mut first_decoder = Some(VideoDecoder::new()?);
    let hevc = VideoDecoder::probe_codec(VideoCodec::Hevc, false, |_| true);
    let main10 = hevc.as_ref().and_then(|_| {
        VideoDecoder::probe_codec(VideoCodec::Hevc, true, |picture| {
            let mut rendered = Frame::default();
            // The fixture is neutral 128/1023 PQ. A range conversion or an 8-bit surface changes these codes.
            let y = u16::from_le_bytes(picture.luma.data[..2].try_into().unwrap()) >> 6;
            let uv = u16::from_le_bytes(picture.chroma.data[..2].try_into().unwrap()) >> 6;
            rendered.update(picture);
            y.abs_diff(128) <= 2
                && uv.abs_diff(514) <= 2
                && rendered.bgra.as_chunks::<4>().0.iter().all(|&[b, g, r, a]| (20..=60).contains(&b) && b.abs_diff(g) <= 6 && b.abs_diff(r) <= 6 && a == 255)
        })
    });
    let av1 = VideoDecoder::probe_codec(VideoCodec::Av1, false, |_| true);
    if ready.send((hevc.is_some(), av1.is_some(), main10.is_some())).is_err() {
        return Ok(());
    }
    let mut legacy_decoder = None;
    let mut legacy_display = None;
    let mut legacy_codec = VideoCodec::H264;
    let mut media_codec = VideoCodec::H264;
    let mut advanced_failed = false;
    let failure = |codec| if codec == VideoCodec::Av1 { DecodeReceipt::Av1Failed } else { DecodeReceipt::HevcFailed };
    let open = |codec, pq, first_decoder: &mut Option<VideoDecoder>| match codec {
        VideoCodec::H264 => first_decoder.take().map_or_else(VideoDecoder::new, Ok),
        VideoCodec::Hevc | VideoCodec::Av1 => {
            let activate = if codec == VideoCodec::Av1 {
                &av1
            } else if pq {
                &main10
            } else {
                &hevc
            };
            VideoDecoder::open_codec(activate.as_ref().ok_or_else(|| DeskError::platform("视频解码器不可用"))?, codec, pq)
        }
        _ => Err(DeskError::platform("不支持的视频解码格式")),
    };
    let mut media_decoder = None;
    let mut pending = VecDeque::new();
    let mut candidate = None;
    let mut output = Frame::default();
    let mut legacy_output = Frame::default();
    while let Some(command) = packets.recv() {
        let (packet, receipt, first, display, timing) = match command {
            DecodeCommand::Packet { packet, receipt, first, display, queued, depth } => {
                (packet, receipt, first, display, DecodeTiming { queued, started: WallInstant::now(), depth })
            }
            DecodeCommand::Commit(stream) => {
                if present_opening(packets, &frame, &mut candidate, &mut output, stream)? {
                    sink.event(ViewerEvent::MediaCommitted(stream));
                    sink.frame_ready(Some(stream));
                }
                continue;
            }
        };
        if packet.codec != VideoCodec::H264 && advanced_failed {
            continue;
        }
        let profile = (!packet.sps.is_empty()).then(|| packet.codec == VideoCodec::Hevc && quietdesk_core::video::hevc_sps_is_main10_pq(&packet.sps));
        let stream = match receipt {
            DecodeReceipt::Legacy(_) => {
                let result = (|| {
                    if display != legacy_display
                        || packet.codec != legacy_codec
                        || profile.is_some_and(|pq| legacy_decoder.as_ref().is_some_and(|decoder: &VideoDecoder| decoder.main10_pq != pq))
                    {
                        legacy_decoder = None;
                        legacy_display = display;
                        legacy_codec = packet.codec;
                    }
                    let opening = legacy_decoder.is_none();
                    let decoder = match &mut legacy_decoder {
                        Some(decoder) => decoder,
                        None => legacy_decoder.insert(open(packet.codec, profile.unwrap_or(false), &mut first_decoder)?),
                    };
                    let mut decoded = false;
                    decoder.decode(&packet.decoder_bytes()?, &packet.sps, |picture| {
                        decoded = true;
                        legacy_output.stream = None;
                        legacy_output.codec = Some(packet.codec);
                        legacy_output.display = display;
                        legacy_output.update(picture);
                        frame.lock().unwrap().present(&mut legacy_output);
                        sink.frame_ready(None);
                    })?;
                    if opening && packet.codec != VideoCodec::H264 && !decoded {
                        return Err(DeskError::platform("视频解码器未能输出首帧"));
                    }
                    Ok(())
                })();
                if let Err(error) = result {
                    if packet.codec == VideoCodec::H264 {
                        return Err(error);
                    }
                    log::warn!("{:?} decoding stopped: {error}", packet.codec);
                    legacy_decoder = None;
                    advanced_failed = true;
                    let _ = acknowledgements.send(failure(packet.codec));
                } else if acknowledgements.send(receipt).is_err() {
                    break;
                }
                continue;
            }
            DecodeReceipt::Media(stream, _) => stream,
            DecodeReceipt::HevcFailed | DecodeReceipt::Av1Failed => unreachable!("decoder queue holds video submissions"),
        };

        let outcome = (|| {
            // A fresh MFT isolates the candidate from buffered pictures and timestamps of retired streams.
            if first {
                media_decoder = Some(open(packet.codec, profile.unwrap_or(false), &mut first_decoder)?);
                media_codec = packet.codec;
                pending.clear();
                candidate = None;
            }
            if packet.codec != media_codec {
                return Err(DeskError::invalid("媒体流内的编解码格式已改变"));
            }
            let annex_b = packet.decoder_bytes()?;
            let decoder = media_decoder.as_mut().expect("the media receiver starts each stream with its opening frame");
            if profile.is_some_and(|pq| decoder.main10_pq != pq) {
                return Err(DeskError::invalid("媒体流内的视频色彩格式已改变"));
            }

            // A buffering transform may need another copy of the same IDR to yield the first picture.
            let copies = if first && packet.codec == VideoCodec::H264 { 3 } else { 1 };
            for _ in 0..copies {
                if packets.while_current(stream, || ()).is_none() {
                    return Ok(());
                }
                pending.push_back((decoder.next_sample_time(), receipt, timing));
                decoder.decode(&annex_b, &packet.sps, |picture| {
                    let Some(time) = picture.sample_time else { return };
                    let Some(position) = pending.iter().position(|(tag, ..)| *tag == time) else { return };
                    let (_, completed, decoded) = pending.remove(position).expect("a picture with this sample time is pending");
                    output.stream = Some(stream);
                    output.codec = Some(packet.codec);
                    output.display = display;
                    output.update(picture);
                    if let Some(timing) = &mut output.timing {
                        timing.decode = Some(decoded);
                    }
                    if first {
                        packets.while_current(stream, || {
                            candidate = Some(stream);
                            // Later outputs for the same IDR copy have no separate receipt or visible frame.
                            pending.clear();
                            let _ = acknowledgements.send(completed);
                        });
                    } else {
                        let displayed = {
                            let mut visible = frame.lock().unwrap();
                            packets.while_current(stream, || {
                                visible.present(&mut output);
                                let _ = acknowledgements.send(completed);
                            })
                        };
                        if displayed.is_some() {
                            sink.frame_ready(Some(stream));
                        }
                    }
                })?;
                if !first || candidate.is_some() {
                    break;
                }
            }
            if first && candidate.is_none() { Err(DeskError::platform("视频解码器未能输出媒体关键帧")) } else { Ok(()) }
        })();
        if let Err(error) = outcome
            && packets.while_current(stream, || ()).is_some()
        {
            if packet.codec == VideoCodec::H264 {
                return Err(error);
            }
            log::warn!("{:?} decoding stopped: {error}", packet.codec);
            media_decoder = None;
            advanced_failed = true;
            let _ = acknowledgements.send(failure(packet.codec));
        }
    }
    Ok(())
}

/// Connects to a host and runs the session until it ends. Pictures appear in `frame`.
pub async fn run_viewer<S: ViewerSink>(
    target: impl Into<ViewerTarget>,
    key: PairingKey,
    quality: StreamSettings,
    auto_reconnect: bool,
    controls: mpsc::UnboundedReceiver<ViewerControl>,
    frame: Arc<Mutex<Frame>>,
    sink: Arc<S>,
) -> ViewerEnd {
    let launch = ViewerLaunch::ordinary(target.into(), Some(key), None);
    run_prepared_viewer(launch, quality, auto_reconnect, controls, frame, sink).await
}

pub(super) struct ViewerLaunch {
    pub target: Arc<ViewerTarget>,
    pub key: Option<PairingKey>,
    pub display_window: Option<quietdesk_core::display::DisplayWindow>,
    pub saved_scenario: Option<(uuid::Uuid, VideoScenario)>,
}

impl ViewerLaunch {
    pub(super) fn ordinary(target: ViewerTarget, key: Option<PairingKey>, saved_scenario: Option<(uuid::Uuid, VideoScenario)>) -> Self {
        Self { target: Arc::new(target), key, display_window: None, saved_scenario }
    }
}

pub(super) async fn run_prepared_viewer<S: ViewerSink>(
    launch: ViewerLaunch,
    quality: StreamSettings,
    auto_reconnect: bool,
    controls: mpsc::UnboundedReceiver<ViewerControl>,
    frame: Arc<Mutex<Frame>>,
    sink: Arc<S>,
) -> ViewerEnd {
    let ViewerLaunch { target, key, display_window, .. } = launch;
    reliability::run(
        quality,
        auto_reconnect,
        controls,
        |status| sink.retry(status),
        || async {
            let ask = |incorrect, reply| sink.unattended_pin(incorrect, reply);
            let result = target.connect_prepared(key.as_ref(), Some(&ask)).await;
            if result.is_err() && target.take_secret_required() {
                sink.id_secret_required();
            }
            result
        },
        |connection, attempt| {
            let attempt = if sink.confirms_quality() { attempt.with_confirmed_quality(quality, None) } else { attempt };
            let attempt = match (connection.stream.get_ref().peer_addr(), &connection.route, key.as_ref()) {
                (_, super::tailnet::ViewerRoute::Direct, _) if quietdesk_core::outbound_proxy::required(quietdesk_core::outbound_proxy::Scope::Direct) => {
                    attempt
                }
                (_, super::tailnet::ViewerRoute::Account(route), _) if route.proxied_direct() => attempt,
                (Ok(addr), super::tailnet::ViewerRoute::SelfHostedRelay(_), Some(key))
                    if quietdesk_core::outbound_proxy::required(quietdesk_core::outbound_proxy::Scope::Relay) =>
                {
                    attempt.with_auxiliary(addr, key.clone())
                }
                (Ok(addr), super::tailnet::ViewerRoute::Account(route), _) if route.proxied_relay() => {
                    attempt.with_trusted_auxiliary(addr, route.credential.id, route.credential.key.clone())
                }
                (Ok(addr), super::tailnet::ViewerRoute::Account(route), _) => {
                    attempt.with_trusted_auxiliary(addr, route.credential.id, route.credential.key.clone()).with_datagrams(route.datagram_endpoint())
                }
                (Ok(addr), _, Some(key)) => attempt.with_auxiliary(addr, key.clone()).with_datagrams(addr),
                _ => attempt,
            };
            let (frame, sink) = (frame.clone(), sink.clone());
            async move {
                use super::tailnet::ViewerRoute;
                let options = ViewerSessionOptions {
                    display_window,
                    observe_round_trip: match &connection.route {
                        ViewerRoute::Account(route) => route.observe(),
                        ViewerRoute::SelfHostedRelay(route) => route.observe(),
                        _ => None,
                    },
                    route_allows_print: match &connection.route {
                        ViewerRoute::Account(route) => route.allows_pdf_print(),
                        _ => true,
                    },
                };
                match connection.route {
                    ViewerRoute::Account(mut route) => {
                        let mut label = route.label();
                        sink.account_route(label.clone());
                        sink.account_identity(route.device.clone(), route.credential.persistent.then(|| route.credential.clone()));
                        sink.account_tools(route.tools());
                        sink.diagnostic_control_route(route.diagnostic_control_route());
                        sink.diagnostic_route_selection(route.selection);
                        let session = viewer_session(connection.stream, connection.initial_hello, attempt, frame, sink.clone(), route.relay(), options);
                        let valid = async {
                            while route.valid() {
                                tokio::time::sleep(Duration::from_secs(1)).await;
                            }
                        };
                        let labels = async {
                            loop {
                                let current = route.observed_label().await;
                                if current != label {
                                    label = current;
                                    sink.account_route(label.clone());
                                }
                                tokio::time::sleep(Duration::from_secs(1)).await;
                            }
                        };
                        let end = tokio::select! {
                            end = session => end,
                            () = valid => super::account_routes::ViewerRoute::revoked_result(),
                            () = labels => super::account_routes::ViewerRoute::revoked_result(),
                        };
                        sink.account_tools(None);
                        route.report(&end);
                        end
                    }
                    ViewerRoute::SelfHostedRelay(route) => {
                        sink.diagnostic_control_route(DiagnosticControlRoute::Relay);
                        sink.diagnostic_route_selection(route.selection);
                        sink.tailnet_route(None);
                        let mut label = if quietdesk_core::outbound_proxy::required(quietdesk_core::outbound_proxy::Scope::Relay) {
                            format!("{} · 出站代理 · 代理端 DNS", route.label)
                        } else {
                            route.label.clone()
                        };
                        if let Some(reason) = route.selection {
                            label.push_str(" · ");
                            label.push_str(reason.label());
                        }
                        sink.account_route(label);
                        let session = viewer_session(connection.stream, connection.initial_hello, attempt, frame, sink, Some(route.bridge.clone()), options);
                        let end = tokio::select! {
                            end = session => end,
                            () = route.withdrawn() => ViewerEnd {
                                reason: "账号中继配置已撤销或更改".into(), access_problem: None,
                                host_ended: false, retryable: false, local_stop: false,
                            },
                        };
                        route.ended(&end);
                        end
                    }
                    ViewerRoute::Direct => {
                        sink.diagnostic_control_route(DiagnosticControlRoute::Direct);
                        sink.tailnet_route(None);
                        if quietdesk_core::outbound_proxy::required(quietdesk_core::outbound_proxy::Scope::Direct) {
                            sink.account_route("设备直连 · 出站代理 · 代理端 DNS".into());
                        }
                        viewer_session(connection.stream, connection.initial_hello, attempt, frame, sink, None, options).await
                    }
                    ViewerRoute::Tailnet(bridge, mut previous) => {
                        sink.diagnostic_control_route(DiagnosticControlRoute::Tailnet);
                        sink.tailnet_route(Some(bridge.route(previous.clone())));
                        let session = viewer_session(connection.stream, connection.initial_hello, attempt, frame, sink.clone(), None, options);
                        let updates = async {
                            loop {
                                tokio::time::sleep(std::time::Duration::from_secs(4)).await;
                                let current = bridge.peer_route().await;
                                if current != previous {
                                    sink.tailnet_route(Some(bridge.route(current.clone())));
                                    previous = current;
                                }
                            }
                        };
                        tokio::select! {
                            end = session => end,
                            () = updates => unreachable!("route updates stop when the session ends"),
                        }
                    }
                }
            }
        },
    )
    .await
}

struct ViewerSessionOptions {
    display_window: Option<quietdesk_core::display::DisplayWindow>,
    route_allows_print: bool,
    observe_round_trip: Option<super::route_history::RoundTripObserver>,
}

async fn viewer_session<S: ViewerSink>(
    stream: tls::SecureStream,
    initial_hello: Option<quietdesk_core::wire::Message>,
    attempt: Attempt,
    frame: Arc<Mutex<Frame>>,
    sink: Arc<S>,
    relay: Option<Arc<quietdesk_core::relay::RelayViewerBridge>>,
    options: ViewerSessionOptions,
) -> ViewerEnd {
    let packets = Arc::new(DecodeQueue::new(window::MAX_BUFFERED_BYTES));
    let (acknowledgements, acknowledged) = mpsc::unbounded_channel();
    let (finished, decode_result) = tokio::sync::oneshot::channel();
    let (ready, decode_ready) = tokio::sync::oneshot::channel();
    let (decode_queue, decode_sink) = (packets.clone(), sink.clone());
    let decoding = std::thread::Builder::new().name("decode".to_string()).spawn(move || {
        let result = decode(&decode_queue, acknowledgements, frame, decode_sink, ready);
        decode_queue.close();
        if let Err(error) = &result {
            log::error!("decoding stopped: {error}");
        }
        let _ = finished.send(result);
    });
    if let Err(error) = decoding {
        return ViewerEnd {
            reason: format!("无法启动解码线程：{error}"), access_problem: None, host_ended: false, retryable: false, local_stop: false
        };
    }
    let Ok((hevc_decodable, av1_decodable, main10_pq)) = decode_ready.await else {
        return match decode_result.await {
            Ok(Err(error)) => error.into(),
            _ => DeskError::platform("视频解码已停止").into(),
        };
    };
    let (peer, incoming) = peer::spawn_with_initial_message(stream, PeerConfig::default(), initial_hello);
    let ViewerSessionOptions { display_window, route_allows_print, observe_round_trip } = options;
    let pdf_print = route_allows_print && display_window.is_none() && !crate::managed::is_managed_app();
    let mut platform = WindowsViewer {
        packets,
        hevc_decodable,
        main10_pq,
        av1_decodable,
        sink,
        display: None,
        media_display: None,
        bound_display_stream: None,
        relay,
        display_window,
        pdf_print,
        observe_round_trip,
    };
    let mut end = attempt.run(peer.clone(), incoming, &mut platform, acknowledged).await;
    drop(platform);
    let (_, decode_result) = tokio::join!(peer.finished(), decode_result);
    if end.retryable
        && let Ok(Err(error)) = decode_result
    {
        end = error.into();
    }
    end
}

/// The runtime every session of this process runs on, on its own thread.
pub fn network_runtime() -> tokio::runtime::Handle {
    let (ready, started) = std::sync::mpsc::channel();
    std::thread::Builder::new()
        .name("network".to_string())
        .spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().expect("the network runtime starts");
            ready.send(runtime.handle().clone()).expect("the caller waits for the runtime");
            runtime.block_on(std::future::pending::<()>());
        })
        .expect("the network thread starts");
    started.recv().expect("the network thread reports its runtime")
}

/// The name viewers see for this PC.
pub fn computer_name() -> String {
    std::env::var("COMPUTERNAME").ok().filter(|name| !name.is_empty()).unwrap_or_else(|| "Windows 电脑".to_string())
}

/// Where the log goes, and what the log must never contain: pairing codes, addresses, clipboard text or keys.
pub fn start_logging() {
    use flexi_logger::{Cleanup, Criterion, FileSpec, Logger, Naming};
    let directory = std::path::PathBuf::from(std::env::var_os("LOCALAPPDATA").unwrap_or_else(|| ".".into())).join("QuietDesk").join("logs");
    let started = Logger::try_with_str("info").and_then(|logger| {
        logger
            .log_to_file(FileSpec::default().directory(&directory).basename("quietdesk"))
            .rotate(Criterion::Size(2 * 1024 * 1024), Naming::Numbers, Cleanup::KeepLogFiles(3))
            .format_for_files(flexi_logger::detailed_format)
            .start()
    });
    match started {
        // The handle lives as long as the process; dropping it would stop the logger.
        Ok(handle) => std::mem::forget(handle),
        Err(error) => eprintln!("logging is unavailable: {error}"),
    }
    std::panic::set_hook(Box::new(|panic| log::error!("unexpected failure: {panic}")));
    log::info!("QuietDesk for Windows {} (build {})", env!("QUIETDESK_VERSION"), env!("QUIETDESK_BUILD_NUMBER"));
}

#[cfg(test)]
mod display_tests {
    use super::*;
    use quietdesk_core::display::RemoteDisplayInfo;
    use quietdesk_core::video::EncodedFrame;

    #[test]
    fn pointer_scale_follows_desktop_coordinates_not_the_current_stream_resolution() {
        let mut screen = RemoteDisplayInfo::new(7, "Retina", 3840, 2160, true);
        let legacy = DisplayGeometry::selected(&[screen.clone()], Some(7), 1);
        screen.bounds = Some(quietdesk_core::display::RemoteDisplayBounds { x: -1920, y: 0, width: 1920, height: 1080 });
        let desktop = DisplayGeometry::selected(&[screen], Some(7), 2);
        for video in [(1280, 720), (2560, 1440), (3840, 2160)] {
            assert_eq!(DisplayGeometry::pointer_size(desktop, video), (1920.0, 1080.0));
            assert_eq!(DisplayGeometry::pointer_size(legacy, video), (video.0 as f64, video.1 as f64));
        }
        assert_eq!(DisplayGeometry::pointer_size(None, (800, 600)), (800.0, 600.0));
    }

    #[test]
    fn an_upload_does_not_lock_publication_or_let_a_later_decode_overwrite_its_pixels() {
        use quietdesk_core::pixel::{Nv12Color, Plane};
        let visible = Mutex::new(Frame::default());
        let mut output = Frame { width: 2, height: 2, bgra: Arc::new(vec![42; 16]), ..Frame::default() };
        let original = output.bgra.as_ptr();
        visible.lock().unwrap().present(&mut output);
        let upload = visible.lock().unwrap().for_upload(None).unwrap();
        assert_eq!(upload.bgra.as_ptr(), original);
        assert!(visible.try_lock().unwrap().for_upload(Some(upload.serial)).is_none());
        let picture = || Picture {
            sample_time: None,
            luma: Plane { data: &[16; 4], stride: 2 },
            chroma: Plane { data: &[128; 2], stride: 2 },
            width: 2,
            height: 2,
            color: Nv12Color::Bt709,
            main10_pq: false,
        };
        output.update(picture());
        visible.try_lock().unwrap().present(&mut output);
        output.update(picture());
        assert_eq!(upload.bgra.as_slice(), &[42; 16]);
        assert_eq!(&output.bgra[..4], &[0, 0, 0, 255]);
        let reusable = output.bgra.as_ptr();
        output.update(picture());
        assert_eq!(reusable, output.bgra.as_ptr());
        assert_eq!(visible.lock().unwrap().serial, 2);
    }

    struct Silent;
    impl ViewerSink for Silent {
        fn event(&self, _: ViewerEvent) {}
        fn retry(&self, _: RetryStatus) {}
        fn frame_ready(&self, _: Option<MediaStreamId>) {}
    }

    #[test]
    fn replacing_a_decode_stream_releases_old_packets_and_keeps_the_last_picture_until_commit() {
        let packet =
            |sequence, len| VideoPacket::h264(sequence, EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![0; len] });
        let size = packet(1, 9).encoded_len();
        let queue = Arc::new(DecodeQueue::new(4 * size));
        let mut viewer = WindowsViewer {
            packets: queue.clone(),
            hevc_decodable: false,
            main10_pq: false,
            av1_decodable: false,
            sink: Arc::new(Silent),
            display: None,
            media_display: None,
            bound_display_stream: None,
            observe_round_trip: None,
            display_window: None,
            relay: None,
            pdf_print: false,
        };
        let stream = MediaStreamId { session_id: Default::default(), transport_epoch: 1, codec_epoch: 1 };
        viewer.media_receiving(Some(stream));
        viewer.media_video(packet(1, 9), stream, true).unwrap();
        let in_flight = queue.recv().unwrap();
        viewer.video(packet(2, 9)).unwrap();
        viewer.media_committed(stream).unwrap();
        viewer.media_video(packet(3, 9), stream, false).unwrap();
        viewer.media_video(packet(4, 9), stream, false).unwrap();
        assert!(viewer.media_video(packet(5, 9), stream, false).is_err());

        let next = MediaStreamId { codec_epoch: 2, ..stream };
        viewer.media_receiving(None);
        viewer.media_receiving(Some(next));
        viewer.media_video(packet(6, 9 + size), next, true).unwrap();
        // The retired packet already inside the decoder still occupies memory.
        assert!(viewer.video(packet(7, 9)).is_err());
        let DecodeCommand::Packet { receipt: DecodeReceipt::Media(retired, 1), .. } = &in_flight else { panic!("expected an in-flight old keyframe") };
        let retired = *retired;
        assert!(queue.while_current(retired, || unreachable!("retired decodes cannot publish or acknowledge")).is_none());
        drop(in_flight);
        assert!(matches!(queue.recv(), Some(DecodeCommand::Packet { receipt: DecodeReceipt::Legacy(2), depth: 1, .. })));
        assert!(matches!(queue.recv(), Some(DecodeCommand::Packet { receipt: DecodeReceipt::Media(id, 6), first: true, depth: 2, .. }) if id == next));

        let frame = Mutex::new(Frame { stream: Some(stream), serial: 1, ..Frame::default() });
        let mut candidate = Some(next);
        let mut opening = Frame { stream: Some(next), ..Frame::default() };
        assert!(!present_opening(&queue, &frame, &mut candidate, &mut opening, retired).unwrap());
        {
            let visible = frame.lock().unwrap();
            assert_eq!((visible.stream, visible.serial), (Some(stream), 1));
        }
        viewer.media_committed(next).unwrap();
        let Some(DecodeCommand::Commit(committed)) = queue.recv() else { panic!("expected the current stream's commit") };
        assert!(present_opening(&queue, &frame, &mut candidate, &mut opening, committed).unwrap());
        let visible = frame.lock().unwrap();
        assert_eq!((visible.stream, visible.serial), (Some(next), 2));
    }

    #[test]
    fn a_late_packet_keeps_the_screen_that_opened_its_stream() {
        let queue = Arc::new(DecodeQueue::new(window::MAX_BUFFERED_BYTES));
        let mut viewer = WindowsViewer {
            packets: queue.clone(),
            hevc_decodable: false,
            main10_pq: false,
            av1_decodable: false,
            sink: Arc::new(Silent),
            display: None,
            media_display: None,
            bound_display_stream: None,
            observe_round_trip: None,
            display_window: None,
            relay: None,
            pdf_print: false,
        };
        let displays = vec![RemoteDisplayInfo::new(8, "左", 1920, 1080, true), RemoteDisplayInfo::new(9, "右", 1920, 1080, false)];
        let selection =
            |id, revision| ViewerEvent::Displays { canvas: None, displays: displays.clone(), selected: Some(id), pending: None, error: None, revision };
        let packet = |sequence| VideoPacket::h264(sequence, EncodedFrame { codec: VideoCodec::H264, vps: vec![], sps: vec![], pps: vec![], avcc: vec![] });
        let first = MediaStreamId { session_id: Default::default(), transport_epoch: 1, codec_epoch: 1 };
        viewer.media_receiving(Some(first));
        viewer.event(selection(8, 0));
        viewer.media_video(packet(1), first, true).unwrap();
        viewer.event(selection(9, 1));
        viewer.media_video(packet(2), first, false).unwrap();
        for expected in [8, 8] {
            let DecodeCommand::Packet { display, .. } = queue.recv().unwrap() else { panic!("expected a packet") };
            assert_eq!(display.unwrap().id, expected);
        }
        let next = MediaStreamId { codec_epoch: 2, ..first };
        viewer.media_receiving(Some(next));
        viewer.media_video(packet(3), next, true).unwrap();
        let DecodeCommand::Packet { display, .. } = queue.recv().unwrap() else { panic!("expected the opening keyframe") };
        assert_eq!(display.unwrap().id, 9);
        let canvas = quietdesk_core::messages::VideoStreamState {
            settings: StreamSettings::new(1920, 30, 5),
            width: 1920,
            height: 1080,
            canvas_generation: std::num::NonZeroU32::new(1),
            canvas_binding: Some(next),
        };
        viewer.event(ViewerEvent::Displays { canvas: Some(canvas), displays, selected: Some(8), pending: None, error: None, revision: 2 });
        viewer.media_video(packet(4), next, false).unwrap();
        let DecodeCommand::Packet { display, .. } = queue.recv().unwrap() else { panic!("expected a frame after the delayed binding") };
        let display = display.unwrap();
        assert_eq!((display.id, display.revision), (8, 2));
    }
}

#[cfg(test)]
mod datagram_tests {
    use quietdesk_core::datagram_transport::{DatagramEvent, host, viewer};
    use std::net::{Ipv4Addr, SocketAddr, UdpSocket};
    use std::time::Duration;
    use uuid::Uuid;

    #[test]
    fn viewer_handshakes_after_sending_to_unlistening_local_port() {
        let probe = UdpSocket::bind(SocketAddr::new(Ipv4Addr::LOCALHOST.into(), 0)).unwrap();
        let closed_addr = UdpSocket::bind(SocketAddr::new(Ipv4Addr::LOCALHOST.into(), 0)).unwrap().local_addr().unwrap();
        probe.set_read_timeout(Some(Duration::from_millis(150))).unwrap();
        let _ = probe.send_to(b"\x00", closed_addr);
        let mut buf = [0u8; 64];
        let probe_res = probe.recv_from(&mut buf);
        println!("wine/winsock closed-udp std recv probe: {probe_res:?}");

        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        runtime.block_on(async {
            let tokio_probe = tokio::net::UdpSocket::bind(SocketAddr::new(Ipv4Addr::UNSPECIFIED.into(), 0)).await.unwrap();
            let _ = tokio_probe.send_to(b"\x00", closed_addr).await;
            let mut tbuf = [0u8; 64];
            let tprobe_res = tokio::time::timeout(Duration::from_millis(150), tokio_probe.recv_from(&mut tbuf)).await;
            println!("wine/winsock closed-udp tokio recv probe: {tprobe_res:?}");

            let key = [0x5Au8; 32];
            let id = Uuid::new_v4();
            let mut completed = false;
            for _ in 0..3 {
                let addr = UdpSocket::bind(SocketAddr::new(Ipv4Addr::LOCALHOST.into(), 0)).unwrap().local_addr().unwrap();
                let mut client = viewer(addr, key, id).unwrap();
                tokio::time::sleep(Duration::from_millis(350)).await;
                let Ok(mut server) = host(addr, key, id) else {
                    continue;
                };
                let (a, b) = tokio::join!(
                    tokio::time::timeout(Duration::from_millis(2500), server.next()),
                    tokio::time::timeout(Duration::from_millis(2500), client.next()),
                );
                assert!(matches!((a, b), (Ok(DatagramEvent::Ready), Ok(DatagramEvent::Ready))));
                assert!(client.try_send(vec![42, 7]));
                let event = tokio::time::timeout(Duration::from_secs(1), server.next()).await.unwrap();
                assert!(matches!(event, DatagramEvent::Data(bytes) if bytes == [42, 7]));
                completed = true;
                break;
            }
            assert!(completed, "could not bind test listener after transient delay");
        });
    }
}

/// Checks real account admission and revocation in an isolated diagnostic process.
pub fn verify_account_host(origin: &str, password: &str) -> std::result::Result<(), String> {
    use crate::win::account::{Account, AccountSlot, Phase, ShareState};
    use quietdesk_core::account::{AccountBridge, ExchangeResult};
    use serde_json::json;

    if !origin.starts_with("http://127.0.0.1:") {
        return Err("账号检查需要独立回环服务".into());
    }
    let root = std::env::temp_dir().join(format!("QuietDesk-AccountSessionCheck-{}", uuid::Uuid::new_v4()));
    let result = (|| {
        let login = |role: &str| -> std::result::Result<Account, String> {
            let key = *PairingKey::generate().map_err(|error| error.to_string())?.bytes();
            let account =
                Account::new_in(root.join(role), key, format!("{role} fixture"), origin, true, ShareState::default(), None).map_err(|error| error.message)?;
            account.request("account.login.password", json!({"username":"fixture-account","password":password})).map_err(|error| error.message)?;
            account.wake();
            let deadline = std::time::Instant::now() + Duration::from_secs(25);
            while std::time::Instant::now() < deadline {
                if account.snapshot().is_some_and(|state| state.phase == Phase::LoggedIn) {
                    return Ok(account);
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            account.stop();
            Err(format!("{role} 账号检查无法登录"))
        };
        let host = login("host")?;
        let viewer = login("viewer")?;
        let host_id = host.snapshot().expect("account logged in").device.uuid;
        let viewer_id = viewer.snapshot().expect("account logged in").device.uuid;
        let result = network_runtime().block_on(async {
            let (commands, receiver) = mpsc::unbounded_channel();
            let (events, mut event) = mpsc::unbounded_channel();
            let options = HostOptions {
                name: "Account fixture".into(),
                device_id: None,
                allow_control: false,
                clipboard: false,
                preferred: StreamSettings::new(1280, 30, 3),
                limit: StreamSettings::new(1280, 30, 3),
                modifiers: quietdesk_core::keymap::MacModifierMapping::CommandAsControl,
                preferred_display: None,
            };
            let activity = Arc::new(HostActivity::default());
            let host_task = tokio::spawn(serve_host_with_account(
                0,
                None,
                Arc::new(Mutex::new(options)),
                receiver,
                activity.clone(),
                AccountSlot::fixture(host.clone()),
                None,
                move |notice| {
                    let _ = events.send(notice);
                },
            ));
            let checked = async {
                let Some(HostNotice::Listening(listener)) = event.recv().await else {
                    return Err("账号被控检查没有启动监听".into());
                };
                let port = listener.local_addr().map_err(|error| error.to_string())?.port();
                host.request("account.host.set", json!({"sharing":true,"port":port,"udp":false,"lan":[]})).map_err(|error| error.message)?;
                drop(listener);
                let legacy = PairingKey::generate().map_err(|error| error.to_string())?;
                if tls::connect("127.0.0.1", port, &legacy).await.is_ok() {
                    return Err("无配对码的主机接受了旧 TLS 入口".into());
                }
                let exchange = || async {
                    let tcp = TcpStream::connect(("127.0.0.1", port)).await.map_err(|error| error.to_string())?;
                    let account = quietdesk_core::account_exchange::request_account(tcp, &viewer, host_id).await.map_err(|error| error.to_string())?;
                    match account {
                        ExchangeResult::Approved { credential, .. } => Ok(credential),
                        _ => Err("同账号握手未获授权".to_owned()),
                    }
                };
                let credential = exchange().await?;
                verify_standalone_channels(&credential, port, &root, &mut event).await.map_err(|error| error.to_string())?;
                if activity.connected() {
                    return Err("独立通道启动了桌面捕获".into());
                }
                let connect = |credential: quietdesk_core::account::AccountCredential| async move {
                    let mut stream = tls::connect_trusted("127.0.0.1", port, credential.id, &credential.key).await.map_err(|error| error.to_string())?;
                    let _ = quietdesk_core::viewer::read_initial_hello(&mut stream).await.map_err(|error| error.to_string())?;
                    Ok::<_, String>(stream)
                };
                let stream = connect(credential.clone()).await?;
                if !activity.connected() {
                    return Err("账号会话没有进入已连接状态".into());
                }
                let second = exchange().await?;
                if second.id == credential.id || !activity.connected() {
                    return Err("已有会话期间的账号握手未正确独立完成".into());
                }
                host.request("account.settings.set", json!({"accountDirect":false})).map_err(|error| error.message)?;
                host.request("account.settings.set", json!({"accountDirect":true})).map_err(|error| error.message)?;
                while let Some(notice) = event.recv().await {
                    if let HostNotice::Ended(reason) = notice {
                        if reason != ACCOUNT_GRANT_ENDED {
                            return Err("关闭直连后未按撤销凭据结束会话".into());
                        }
                        break;
                    }
                }
                for old in [credential, second] {
                    if tls::connect_trusted("127.0.0.1", port, old.id, &old.key).await.is_ok() {
                        return Err("重新启用直连恢复了旧会话凭据".into());
                    }
                }
                drop(stream);
                let credential = exchange().await?;
                let stream = connect(credential.clone()).await?;
                host.request("account.devices.remove", json!({"uuid":viewer_id})).map_err(|error| error.message)?;
                let mut revoked = false;
                while let Some(notice) = event.recv().await {
                    if let HostNotice::Ended(reason) = notice {
                        revoked = reason == ACCOUNT_GRANT_ENDED;
                        break;
                    }
                }
                if !revoked || activity.connected() || tls::connect_trusted("127.0.0.1", port, credential.id, &credential.key).await.is_ok() {
                    return Err("已撤销设备仍可使用旧账号会话凭据".into());
                }
                drop(stream);
                Ok::<_, String>(())
            };
            let result = tokio::time::timeout(Duration::from_secs(35), checked).await.unwrap_or_else(|_| Err("账号被控撤销检查超时".into()));
            drop(commands);
            let _ = tokio::time::timeout(Duration::from_secs(5), host_task).await;
            result
        });
        viewer.stop();
        host.stop();
        result
    })();
    let cleanup = std::fs::remove_dir_all(root);
    match (result, cleanup) {
        (Err(error), _) => Err(error),
        (Ok(()), Err(error)) => Err(format!("无法清理隔离账号会话检查：{error}")),
        (Ok(()), Ok(())) => Ok(()),
    }
}

async fn verify_standalone_channels(
    credential: &quietdesk_core::account::AccountCredential,
    port: u16,
    fixture: &std::path::Path,
    event: &mut mpsc::UnboundedReceiver<HostNotice>,
) -> Result<()> {
    use quietdesk_core::file_transfer::FileTransferViewer;
    use quietdesk_core::port_mapping::{PortMappingState, PortMappingTarget, PortMappingViewer, PortMappingViewerConfig};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use uuid::Uuid;

    let name = format!("wincheck-{}.bin", Uuid::new_v4());
    let received = super::clipboard_session::storage_root()?.with_file_name("Files").join("Received").join(&name);
    struct Uploaded(std::path::PathBuf);
    impl Drop for Uploaded {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }
    let _uploaded = Uploaded(received);
    let source = fixture.join(&name);
    let bytes: Vec<_> = (0..290_011).map(|index| (index % 251) as u8).collect();
    tokio::fs::write(&source, &bytes).await?;
    let stream = tls::connect_trusted_files("127.0.0.1", port, credential.id, &credential.key).await?;
    let mut files = FileTransferViewer::connect(stream, "WinCheck").await?;
    files.upload(&source, "/".into(), |_, _| {}).await?;
    let downloaded = fixture.join("standalone-download.bin");
    files.download(format!("/{name}"), &downloaded, |_, _| {}).await?;
    if openssl::sha::sha256(&tokio::fs::read(&downloaded).await?) != openssl::sha::sha256(&bytes) {
        return Err(DeskError::invalid("独立文件通道 SHA-256 检查失败"));
    }

    let echo = TcpListener::bind(("127.0.0.1", 0)).await?;
    let target = PortMappingTarget::new("127.0.0.1", echo.local_addr()?.port())?;
    let mapping = PortMappingViewer::start_trusted(
        PortMappingViewerConfig {
            remote_host: "127.0.0.1".into(),
            remote_port: port,
            key: credential.key.clone(),
            target: target.clone(),
            local_port: 0,
            device_id: None,
            on_state: None,
        },
        credential.id,
        credential.scope,
    );
    loop {
        match event.recv().await {
            Some(HostNotice::MappingApproval { target: requested, reply, .. }) if requested == target => {
                let _ = reply.send(true);
                break;
            }
            Some(_) => {}
            None => return Err(DeskError::invalid("未收到端口映射审批")),
        }
    }
    loop {
        match mapping.current_state() {
            PortMappingState::Listening { .. } => break,
            PortMappingState::Failed(reason) => return Err(DeskError::invalid(reason)),
            _ => tokio::time::sleep(Duration::from_millis(20)).await,
        }
    }
    let mut pipe = TcpStream::connect(("127.0.0.1", mapping.bound_local_port())).await?;
    let exercise = async {
        pipe.write_all(b"loopback mapping").await?;
        let mut answer = [0; 16];
        pipe.read_exact(&mut answer).await?;
        if &answer == b"loopback mapping" { Ok(()) } else { Err(DeskError::invalid("端口映射数据不匹配")) }
    };
    let service = async {
        let (mut conn, _) = echo.accept().await?;
        let mut bytes = [0; 16];
        conn.read_exact(&mut bytes).await?;
        conn.write_all(&bytes).await?;
        Ok::<(), DeskError>(())
    };
    tokio::try_join!(exercise, service)?;
    Ok(())
}

/// Exercises the packaged listener, account helper, relay route and DPAPI without opening the workstation UI.
pub fn verify_id_connection(manifest: &str, host_password: &str, viewer_password: &str) -> std::result::Result<(), String> {
    use super::account::{Account, AccountSlot, Phase, ShareState};
    use super::account_host::ApprovalChoice;
    use super::account_routes::ViewerTarget as AccountTarget;
    use super::settings::SavedIdTrust;
    use quietdesk_core::account::{AccountBridge, DeviceId};
    use quietdesk_core::tls::CredentialScope;
    use serde::Deserialize;
    use serde_json::json;

    #[derive(Deserialize)]
    struct Accounts {
        host: String,
        viewer: String,
    }

    #[derive(Deserialize)]
    struct Fixture {
        origin: String,
        fingerprint: String,
        accounts: Accounts,
    }

    let fixture: Fixture = serde_json::from_str(manifest).map_err(|_| "设备 ID 检查缺少测试服务配置".to_owned())?;
    if !fixture.origin.starts_with("https://127.0.0.1:") {
        return Err("设备 ID 检查需要独立回环服务".into());
    }
    let root = std::env::temp_dir().join(format!("QuietDesk-IdSessionCheck-{}", uuid::Uuid::new_v4()));
    let result = (|| {
        let login = |role: &str, username: &str, password: &str| -> std::result::Result<Account, String> {
            let key = *PairingKey::generate().map_err(|error| error.to_string())?.bytes();
            let account =
                Account::new_in(root.join(role), key, format!("{role} ID fixture"), "", false, ShareState::default(), None).map_err(|error| error.message)?;
            account.request("account.server.set", json!({"url":fixture.origin,"fingerprint":fixture.fingerprint})).map_err(|error| error.message)?;
            account.request("account.login.password", json!({"username":username,"password":password})).map_err(|error| error.message)?;
            account.wake();
            let deadline = std::time::Instant::now() + Duration::from_secs(25);
            while std::time::Instant::now() < deadline {
                if account.snapshot().is_some_and(|state| state.phase == Phase::LoggedIn) {
                    return Ok(account);
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            account.stop();
            Err(format!("{role} 测试账号无法登录"))
        };
        let host = login("host", &fixture.accounts.host, host_password)?;
        let viewer = login("viewer", &fixture.accounts.viewer, viewer_password)?;
        let result = network_runtime().block_on(async {
            let (commands, receiver) = mpsc::unbounded_channel();
            let (events, mut event) = mpsc::unbounded_channel();
            let options = HostOptions {
                name: "Synthetic Windows ID host".into(),
                device_id: None,
                allow_control: false,
                clipboard: false,
                preferred: StreamSettings::new(1280, 30, 3),
                limit: StreamSettings::new(1280, 30, 3),
                modifiers: quietdesk_core::keymap::MacModifierMapping::CommandAsControl,
                preferred_display: None,
            };
            let host_slot = AccountSlot::fixture(host.clone());
            let host_task = tokio::spawn(serve_host_with_account(
                0,
                None,
                Arc::new(Mutex::new(options)),
                receiver,
                Arc::new(HostActivity::default()),
                host_slot.clone(),
                None,
                move |notice| {
                    let _ = events.send(notice);
                },
            ));
            let checked = async {
                let Some(HostNotice::Listening(listener)) = event.recv().await else {
                    return Err("设备 ID 检查没有启动共享监听".into());
                };
                let port = listener.local_addr().map_err(|error| error.to_string())?.port();
                host_slot.share(ShareState { sharing: true, port, udp: false, lan: Vec::new() });
                host.request("idconnect.set", json!({"permission":"confirm","lockAfterSession":false})).map_err(|error| error.message)?;
                host.wake();
                let (nid, code) = loop {
                    if let Some(state) = host.snapshot()
                        && let Some(id) = state.id_connect.as_ref()
                        && id.available
                        && id.permission == "confirm"
                        && !id.code.is_empty()
                    {
                        break (DeviceId::parse(&state.device.nid.to_string()).map_err(|error| error.to_string())?, id.code.clone());
                    }
                    tokio::time::sleep(Duration::from_millis(75)).await;
                };
                let deadline = Instant::now() + Duration::from_secs(20);
                loop {
                    match super::account_relay::host_relay_online(host.clone()).await {
                        Ok(true) => break,
                        _ if Instant::now() < deadline => tokio::time::sleep(Duration::from_millis(500)).await,
                        Ok(false) => return Err("中继没有登记 Windows 被控端".into()),
                        Err(error) => return Err(format!("无法验证 Windows 被控端的中继登记：{error}")),
                    }
                }
                let member = viewer.snapshot().and_then(|state| state.membership()).ok_or_else(|| "测试主控未登录".to_owned())?;
                let open = async {
                    for attempt in 0..3 {
                        let target = AccountTarget::new(viewer.clone(), member.clone(), nid, None, Some(code.clone()), None);
                        match target.connect(None).await {
                            Ok(connected) => return Ok(connected),
                            Err(DeskError::Network(error)) if attempt < 2 => {
                                log::debug!("waiting for the synthetic host relay: {error}");
                                tokio::time::sleep(Duration::from_millis(500)).await;
                            }
                            Err(error) => return Err(error.to_string()),
                        }
                    }
                    unreachable!("the final attempt returns its result")
                };
                tokio::pin!(open);
                let mut confirms = 0;
                let (stream, _, route) = loop {
                    tokio::select! {
                        result = &mut open => break result?,
                        notice = event.recv() => {
                            let Some(notice) = notice else { return Err("Windows 被控事件通道过早关闭".to_owned()); };
                            if let HostNotice::AccountApproval(approval) = notice {
                                if approval.account.is_none() || approval.visitor.as_ref().is_none_or(|visit| {
                                    host.snapshot().and_then(|state| state.membership()).as_ref() != Some(&visit.owner)
                                }) {
                                    return Err("ID 确认没有绑定本机账号和已验证来访".to_owned());
                                }
                                confirms += 1;
                                let _ = approval.reply.send(ApprovalChoice::Trust);
                            }
                        }
                    }
                };
                if confirms != 1 || route.credential.scope != CredentialScope::Desktop || !route.credential.persistent || !route.label().starts_with("平台中继")
                {
                    return Err("Windows ID 会话未使用经确认的桌面凭据与平台中继".into());
                }
                let id = route.credential.id;
                let peer = route.device.uuid;
                let record = SavedIdTrust::store(member.clone(), peer, &route.credential).map_err(|error| error.to_string())?;
                let encoded = serde_json::to_string(&record).map_err(|error| error.to_string())?;
                if encoded.contains(&route.credential.key.code()) || encoded.contains(&code) {
                    return Err("持久化记录包含明文验证码或密钥".into());
                }
                let saved: SavedIdTrust = serde_json::from_str(&encoded).map_err(|error| error.to_string())?;
                let credential = saved.load(&member, peer).ok_or_else(|| "DPAPI 无法读取受信任的 ID 凭据".to_owned())?;
                drop(stream);
                drop(route);
                loop {
                    match event.recv().await {
                        Some(HostNotice::Ended(_)) => break,
                        None => return Err("初次连接结束前被控事件通道已关闭".into()),
                        _ => {}
                    }
                }
                let target = AccountTarget::new(viewer.clone(), member.clone(), nid, Some(peer), None, Some(credential));
                let (stream, _, route) = target.connect(None).await.map_err(|error| error.to_string())?;
                if route.credential.id != id {
                    return Err("Windows 未用受信任凭据进入新的账号会话".into());
                }
                ApprovedConnections::for_account().and_then(|store| store.revoke(id)).map_err(|error| error.to_string())?;
                while let Some(notice) = event.recv().await {
                    match notice {
                        HostNotice::AccountApproval(_) => return Err("长期凭据重连触发了重复确认".into()),
                        HostNotice::Ended(reason) => {
                            if reason != ACCOUNT_GRANT_ENDED {
                                return Err("撤销后会话没有以账号授权撤销结束".into());
                            }
                            drop(stream);
                            drop(route);
                            let result = target.connect(None).await;
                            if !matches!(result, Err(DeskError::Pairing(_))) || !target.take_secret_required() {
                                return Err("撤销后没有回到验证码入口".into());
                            }
                            return Ok(());
                        }
                        _ => {}
                    }
                }
                Err("Windows 被控事件通道过早关闭".into())
            };
            let result = tokio::time::timeout(Duration::from_secs(70), checked).await;
            drop(commands);
            let _ = tokio::time::timeout(Duration::from_secs(8), host_task).await;
            result.unwrap_or_else(|_| Err("Windows 设备 ID 回环检查超时".into()))
        });
        host.stop();
        viewer.stop();
        result
    })();
    let _ = std::fs::remove_dir_all(root);
    result
}

#[cfg(test)]
mod pairing_code_file_tests {
    use super::*;
    use quietdesk_core::file_transfer::{FileTransferHost, FileTransferViewer};
    use quietdesk_core::standalone_host::StandaloneHost;
    use tokio::time::timeout;

    struct Fixture(std::path::PathBuf);
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    enum Step {
        Allow(Uuid),
        End(Uuid),
    }

    /// The pairing-code listener as `serve_host` runs it, with the session tools' choices arriving as steps.
    async fn host(key: &PairingKey, directory: &std::path::Path) -> (u16, mpsc::UnboundedSender<Step>, tokio::task::JoinHandle<()>) {
        let mut direct = DirectFiles::default();
        let acceptor = tls::Acceptor::new_with_files(key, direct.open.clone()).unwrap();
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let files = FileTransferHost::new(directory, Arc::new(super::super::clipboard_storage::WindowsStorage), "Fixture", "Windows").unwrap();
        let (steps, mut pending) = mpsc::unbounded_channel();
        let server = tokio::spawn(async move {
            let mut host = StandaloneHost::new(Some(files));
            let mut desktop = Vec::new();
            loop {
                tokio::select! {
                    step = pending.recv() => match step {
                        Some(Step::Allow(viewer)) => direct.allow(viewer),
                        Some(Step::End(viewer)) => {
                            direct.revoke_for(viewer);
                        }
                        None => return,
                    },
                    accepted = listener.accept() => {
                        let account = super::super::account_host::Host::new(Default::default());
                        match open_host_connection(accepted.unwrap().0, Some(acceptor.clone()), None, "Fixture".into(), account, false).await {
                            Ok(HostOpening::DirectFiles(stream)) => direct.serve(&mut host, stream),
                            Ok(HostOpening::Control { stream, .. }) => desktop.push(stream),
                            _ => {}
                        }
                    }
                }
            }
        });
        (port, steps, server)
    }

    #[test]
    fn a_choice_made_for_one_viewer_never_opens_files_for_the_next_one() {
        let (shown, successor) = (Uuid::new_v4(), Uuid::new_v4());
        assert_eq!(DirectFiles::approved(Some(shown), Some(shown), |_| true), Some(shown));
        // The viewer the prompt was shown for left while it was open and another took its place.
        assert_eq!(DirectFiles::approved(Some(shown), Some(successor), |_| true), None);
        assert_eq!(DirectFiles::approved(Some(shown), None, |_| true), None);
        assert_eq!(DirectFiles::approved(Some(shown), Some(shown), |_| false), None);
        assert_eq!(DirectFiles::approved(None, Some(shown), |_| true), None);
    }

    #[tokio::test]
    async fn uploads_a_grant_left_unfinished_are_deleted_when_it_ends() {
        use quietdesk_core::file_transfer::{TransferAction, TransferOutcome};
        timeout(Duration::from_secs(30), async {
            let path = std::env::temp_dir().join(format!("quietdesk-direct-files-{}", Uuid::new_v4()));
            let _fixture = Fixture(path.clone());
            let directory = path.join("host");
            std::fs::create_dir_all(&directory).unwrap();
            let unfinished = || std::fs::read_dir(path.join(".quietdesk-upload-staging")).unwrap().count();
            let key = PairingKey::generate().unwrap();
            let (port, steps, server) = host(&key, &directory).await;
            let viewer = Uuid::new_v4();
            steps.send(Step::Allow(viewer)).unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;

            let source = path.join("sample.bin");
            std::fs::write(&source, vec![7; 550_000]).unwrap();
            let pause = |done: u64, _| if done == 0 { TransferAction::Continue } else { TransferAction::Pause };
            // One upload is paused on a channel that then closes, one on a channel that stays open, and one finishes.
            let mut closed = FileTransferViewer::connect(tls::connect_files("127.0.0.1", port, &key).await.unwrap(), "Fixture").await.unwrap();
            let file = tokio::fs::File::open(&source).await.unwrap();
            assert_eq!(closed.upload_task(file, "closed.bin".into(), "/".into(), Uuid::new_v4(), false, pause).await.unwrap(), TransferOutcome::Paused);
            drop(closed);
            let mut open = FileTransferViewer::connect(tls::connect_files("127.0.0.1", port, &key).await.unwrap(), "Fixture").await.unwrap();
            let file = tokio::fs::File::open(&source).await.unwrap();
            assert_eq!(open.upload_task(file, "open.bin".into(), "/".into(), Uuid::new_v4(), false, pause).await.unwrap(), TransferOutcome::Paused);
            assert_eq!(open.upload(&source, "/".into(), |_, _| {}).await.unwrap(), 550_000);
            assert_eq!(unfinished(), 2);

            // The next grant gets another namespace, so nothing could resume or discard these any more.
            steps.send(Step::End(viewer)).unwrap();
            let cleared = async {
                while unfinished() != 0 {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
            };
            timeout(Duration::from_secs(5), cleared).await.expect("the ended grant leaves no partial upload behind");
            assert_eq!(std::fs::read(directory.join("sample.bin")).unwrap().len(), 550_000);
            assert!(!directory.join("closed.bin").exists() && !directory.join("open.bin").exists());
            server.abort();
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn a_pairing_code_alone_opens_no_file_channel_until_the_host_allows_it() {
        timeout(Duration::from_secs(30), async {
            let path = std::env::temp_dir().join(format!("quietdesk-direct-files-{}", Uuid::new_v4()));
            let _fixture = Fixture(path.clone());
            let directory = path.join("host");
            std::fs::create_dir_all(&directory).unwrap();
            let key = PairingKey::generate().unwrap();
            let (port, steps, server) = host(&key, &directory).await;
            let (viewer, other) = (Uuid::new_v4(), Uuid::new_v4());

            assert!(tls::connect_files("127.0.0.1", port, &key).await.is_err());
            // A peer that never offers the file channel pairs exactly as before, allowed or not.
            tls::connect("127.0.0.1", port, &key).await.unwrap();
            steps.send(Step::Allow(viewer)).unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
            tls::connect("127.0.0.1", port, &key).await.unwrap();

            assert!(tls::connect_files("127.0.0.1", port, &PairingKey::generate().unwrap()).await.is_err());
            let stream = tls::connect_files("127.0.0.1", port, &key).await.unwrap();
            let mut files = FileTransferViewer::connect(stream, "Fixture").await.unwrap();
            assert!(files.list("/../".into()).await.is_err());
            assert!(files.list("/".into()).await.unwrap().entries.is_empty());
            let source = path.join("sample.bin");
            let content: Vec<_> = (0..550_000).map(|index| (index % 251) as u8).collect();
            std::fs::write(&source, &content).unwrap();
            assert_eq!(files.upload(&source, "/".into(), |_, _| {}).await.unwrap(), content.len() as u64);
            assert_eq!(files.list("/".into()).await.unwrap().entries.len(), 1);
            let download = path.join("download.bin");
            assert_eq!(files.download("/sample.bin".into(), &download, |_, _| {}).await.unwrap(), content.len() as u64);
            assert_eq!(openssl::sha::sha256(&std::fs::read(download).unwrap()), openssl::sha::sha256(&content));

            // Another viewer leaving changes nothing; the allowed one leaving closes the channel and turns new ones away.
            steps.send(Step::End(other)).unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
            assert!(files.list("/".into()).await.is_ok());
            steps.send(Step::End(viewer)).unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
            assert!(tls::connect_files("127.0.0.1", port, &key).await.is_err());
            assert!(files.list("/".into()).await.is_err());
            server.abort();
        })
        .await
        .unwrap();
    }
}

mod account_failover_check;
pub use account_failover_check::verify_account_failover;
