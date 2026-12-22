//! Account kernel process, current state and per-process forwarding leases.
use super::tailnet::{helper_root, spawn_helper};
use quietdesk_core::account::{AccountBridge, AccountBridgeError, AccountDevice};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::IpAddr;
use std::path::PathBuf;
use std::process::{Child, ChildStdin};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock, mpsc};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use uuid::Uuid;
use windows::Win32::Security::Cryptography::{CRYPT_STRING, CRYPT_STRING_BASE64, CRYPT_STRING_NOCRLF, CryptBinaryToStringW};
use windows::core::PWSTR;

const LIMIT: u64 = 1 << 20;
const START_TIMEOUT: Duration = Duration::from_secs(5);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(18);
const RESTART_INTERVAL: Duration = Duration::from_secs(5);

type Reply = std::result::Result<Value, AccountBridgeError>;
type Pending = mpsc::Sender<Reply>;

fn failure(code: &str, message: &str) -> AccountBridgeError {
    AccountBridgeError { code: code.into(), message: message.into() }
}

fn disconnected() -> AccountBridgeError {
    failure("helper_exited", "账号辅助程序已退出")
}

pub(super) fn unix_time() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() as i64
}

fn encode_key(key: &[u8; 32]) -> std::result::Result<String, AccountBridgeError> {
    let mut encoded = [0; 45];
    let mut len = encoded.len() as u32;
    let result = unsafe { CryptBinaryToStringW(key, CRYPT_STRING(CRYPT_STRING_BASE64.0 | CRYPT_STRING_NOCRLF), Some(PWSTR(encoded.as_mut_ptr())), &mut len) };
    if !result.as_bool() || len != 44 {
        return Err(failure("storage", "无法编码账号存储密钥"));
    }
    let output = super::util::from_wide(&encoded[..len as usize]);
    encoded.fill(0);
    Ok(output)
}

#[derive(Clone, Copy, Debug, Default, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(super) enum Phase {
    #[default]
    LoggedOut,
    LoggingIn,
    LoggedIn,
    Suspended,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(super) enum DeviceStatus {
    Connectable,
    NotSharing,
    Offline,
    NeedsUpgrade,
    ViewerOnly,
}

impl DeviceStatus {
    pub fn label(self) -> &'static str {
        match self {
            Self::Connectable => "可连接",
            Self::NotSharing => "未开启共享",
            Self::Offline => "离线",
            Self::NeedsUpgrade => "对端需升级",
            Self::ViewerOnly => "仅主控设备",
        }
    }
}

#[derive(Clone, Debug, Deserialize)]
pub(super) struct DirectoryDevice {
    #[serde(flatten)]
    pub device: AccountDevice,
    #[serde(rename = "self")]
    pub local: bool,
    #[serde(rename = "lastSeen")]
    pub last_seen: i64,
    pub status: DeviceStatus,
    #[serde(default, rename = "managedMachine")]
    pub managed_machine: Option<ManagedMachine>,
    #[serde(default, rename = "nativeDeviceID")]
    pub native_device_id: Option<Uuid>,
    #[serde(default, rename = "representedBy")]
    pub represented_by: Option<Uuid>,
    #[serde(default, rename = "windowsUnattended")]
    pub windows_unattended: bool,
}

#[derive(Clone, Debug, Deserialize)]
pub(super) struct ManagedMachine {
    pub id: Uuid,
    pub version: Option<i64>,
    #[serde(rename = "onlineRole")]
    online_role: Option<String>,
    #[serde(rename = "onlineUntil")]
    online_until: Option<i64>,
    #[serde(rename = "lastSeen")]
    last_seen: Option<i64>,
}

impl DirectoryDevice {
    /// The service can report before a desktop exists. Its short lease never
    /// confers permission to connect or changes the personal device status.
    pub fn boot_service_until(&self, now: i64) -> Option<i64> {
        let m = self.managed_machine.as_ref()?;
        if self.local || !self.device.platform.eq_ignore_ascii_case("windows") || m.id.is_nil() || m.online_role.as_deref() != Some("agent") {
            return None;
        }
        let (seen, end) = (m.last_seen?, m.online_until?);
        (seen > 0 && seen <= now && now < end && end.saturating_sub(seen) <= 90).then_some(end)
    }

    pub fn matches_saved_device_id(&self, id: Option<Uuid>) -> bool {
        id.is_some_and(|id| id == self.device.uuid || Some(id) == self.native_device_id)
    }
}

#[derive(Clone, Debug, Default, Deserialize)]
pub(super) struct ServerState {
    pub url: String,
    pub name: String,
    pub reachable: bool,
    pub registration: String,
    #[serde(rename = "webURL")]
    pub web_url: String,
    #[serde(default)]
    pub features: Features,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct Features {
    pub platform_relay: bool,
    pub id_connect: bool,
    pub reports: bool,
    pub client_incidents: bool,
    pub connection_reports: bool,
    pub managed_machines: bool,
    pub windows_boot_check: bool,
    pub address_book: bool,
    pub wake_relay: bool,
    pub session_notes: bool,
    pub mail_configured: Option<bool>,
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct IdConnect {
    pub available: bool,
    pub reason: String,
    pub permission: String,
    pub verify: String,
    pub code_style: String,
    pub rotate: String,
    pub code: String,
    pub has_password: bool,
    pub locked_until: i64,
    pub lock_after_session: bool,
    #[serde(default)]
    pub list_mode: Option<super::account_id_ui::ListMode>,
    #[serde(default)]
    pub recent_visitors: Vec<super::account_id_ui::RecentVisitor>,
    #[serde(default)]
    pub restrictions: Vec<super::account_id_ui::Restriction>,
    #[serde(default)]
    pub min_fixed_password: Option<usize>,
    #[serde(default)]
    pub allows_fixed_password: Option<bool>,
}

impl IdConnect {
    pub(super) fn restriction(&self, field: &str, value: &str) -> Option<&str> {
        self.restrictions.iter().find(|rule| rule.field == field && rule.value == value).map(|rule| rule.reason.as_str())
    }
}

impl std::fmt::Debug for IdConnect {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("IdConnect").field("available", &self.available).finish_non_exhaustive()
    }
}

#[derive(Clone, Debug, Default, Deserialize)]
pub(super) struct LoginState {
    pub stage: String,
    #[serde(default, rename = "userCode")]
    pub code: String,
    #[serde(default, rename = "expiresAt")]
    pub expiry: i64,
    pub error: Option<AccountBridgeError>,
    #[serde(default)]
    pub message: String,
    #[serde(default, rename = "webURL")]
    pub web_url: String,
}

#[derive(Clone, Debug, Deserialize)]
pub(super) struct Profile {
    pub id: Uuid,
    pub username: String,
    #[serde(rename = "displayName")]
    pub name: String,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub(super) struct LocalDevice {
    pub uuid: Uuid,
    #[serde(default)]
    pub nid: u32,
    pub name: String,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Line {
    pub id: String,
    pub name: String,
    pub state: String,
    pub message: String,
    #[serde(default)]
    pub kind: String,
    #[serde(default, rename = "nodeID")]
    pub node_id: String,
    #[serde(default)]
    pub enrollment: String,
    #[serde(default, rename = "controlURL")]
    pub control_url: String,
    #[serde(default, rename = "authURL")]
    pub auth_url: String,
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub ip: String,
    #[serde(default)]
    pub peers: usize,
    #[serde(default, rename = "latencyMs")]
    pub latency_ms: u32,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct PublicNetwork {
    pub mode: String,
    #[serde(rename = "fixedNodeID")]
    pub fixed_node_id: String,
    #[serde(rename = "override")]
    pub overridden: bool,
    pub allow_client_override: bool,
}

#[derive(Clone, Debug, Deserialize)]
pub(super) struct Notice {
    pub id: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub text: String,
    #[serde(default)]
    pub line: String,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Preferences {
    pub account_direct: bool,
    pub confirm_account_direct: bool,
}

impl Default for Preferences {
    fn default() -> Self {
        Self { account_direct: true, confirm_account_direct: false }
    }
}

#[derive(Clone, Debug, Default, Deserialize)]
pub(super) struct Snapshot {
    #[serde(default, rename = "telemetryRevision")]
    pub telemetry_revision: String,
    #[serde(default, rename = "connectionReportRevision")]
    pub connection_report_revision: String,
    pub rev: u64,
    #[serde(default, rename = "directoryEpoch")]
    pub directory_epoch: u64,
    #[serde(default, rename = "relayEpoch")]
    pub relay_epoch: u64,
    #[serde(skip)]
    pub(super) helper_generation: u64,
    pub phase: Phase,
    pub server: ServerState,
    pub login: LoginState,
    pub account: Option<Profile>,
    pub device: LocalDevice,
    #[serde(default)]
    pub lines: Vec<Line>,
    #[serde(default, rename = "publicNetwork")]
    pub public_network: Option<PublicNetwork>,
    #[serde(default, rename = "relayConfigs", deserialize_with = "super::account_synced_relay::decode_nodes")]
    pub relay_configs: Vec<super::account_synced_relay::Node>,
    #[serde(default)]
    pub notices: Option<Vec<Notice>>,
    #[serde(default)]
    pub devices: Vec<DirectoryDevice>,
    pub settings: Preferences,
    #[serde(default, rename = "idConnect")]
    pub id_connect: Option<IdConnect>,
    #[serde(default, rename = "endedSessions")]
    pub ended_sessions: Vec<String>,
    #[serde(default)]
    pub revoked: Vec<Uuid>,
    #[serde(default, rename = "revokedAt")]
    revoked_at: HashMap<Uuid, i64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub(super) struct Membership {
    server: String,
    account: Uuid,
    device: Uuid,
}

impl Membership {
    pub(super) fn relay_scope(&self) -> [u8; 32] {
        super::account_synced_relay::scope_identity(&self.server, self.account)
    }
}

impl Snapshot {
    fn paired_desktop(&self) -> bool {
        self.devices.iter().any(|peer| peer.windows_unattended && !peer.local && peer.represented_by == Some(self.device.uuid))
    }

    pub fn revocation_cutoff(&self, peer: Uuid) -> i64 {
        self.revoked_at.get(&peer).copied().unwrap_or_else(|| i64::from(self.revoked.contains(&peer)))
    }

    pub(super) fn diagnostic_preference(&self, revision: &str) -> Option<Value> {
        let owner = self.membership()?;
        Some(json!({"enabled":revision.is_empty(), "server":owner.server, "accountID":owner.account, "deviceUUID":owner.device, "revision":revision}))
    }

    pub fn membership(&self) -> Option<Membership> {
        if self.phase != Phase::LoggedIn {
            return None;
        }
        Some(Membership { server: self.server.url.clone(), account: self.account.as_ref()?.id, device: self.device.uuid })
    }
}

#[derive(Clone, Default, PartialEq, Eq, Serialize)]
pub(super) struct ShareState {
    pub sharing: bool,
    pub port: u16,
    pub udp: bool,
    pub lan: Vec<IpAddr>,
}

#[derive(Default)]
struct Shared {
    share_passwords: super::share_password::Registry,
    account: Mutex<Option<Account>>,
    share: Mutex<ShareState>,
    synced_relay_enabled: AtomicBool,
    use_default_profile: bool,
}

#[derive(Clone, Default)]
pub(super) struct AccountSlot(Arc<Shared>);

impl AccountSlot {
    pub(super) fn begin_report(
        &self,
        role: quietdesk_core::connection_report::Role,
        entry: quietdesk_core::connection_report::Entry,
    ) -> quietdesk_core::connection_report::ConnectionAttempt {
        let Some(account) = self.get() else { return Default::default() };
        let Some(state) = account.current_snapshot().filter(|s| s.membership().is_some() && s.server.features.connection_reports) else {
            return Default::default();
        };
        quietdesk_core::connection_report::ConnectionAttempt::start(Arc::new(account), &state.connection_report_revision, role, entry)
    }

    pub(super) fn share_passwords(&self) -> &super::share_password::Registry {
        &self.0.share_passwords
    }

    pub(super) fn for_gui() -> Self {
        Self(Arc::new(Shared { use_default_profile: true, ..Shared::default() }))
    }

    pub(super) fn fixture(account: Account) -> Self {
        Self(Arc::new(Shared { account: Mutex::new(Some(account)), ..Shared::default() }))
    }

    pub(super) fn policy_profile(&self) -> Option<PathBuf> {
        if let Some(account) = self.get() {
            return Some(account.0.root.join("Account"));
        }
        // GUI editions share this profile. The listener must see the binding even before sign-in.
        if self.0.use_default_profile {
            return helper_root().ok().map(|root| root.join("Account"));
        }
        None
    }

    pub fn get(&self) -> Option<Account> {
        self.0.account.lock().unwrap().clone()
    }

    pub fn start(&self, key: [u8; 32], name: String, native_device_id: Option<Uuid>) -> std::result::Result<Account, AccountBridgeError> {
        let mut existing = self.0.account.lock().unwrap();
        if let Some(account) = &*existing {
            return Ok(account.clone());
        }
        let root = helper_root().map_err(|_| failure("storage", "找不到账号状态目录"))?;
        let account = Account::new_in(root, key, name, env!("QUIETDESK_ACCOUNT_SERVER"), false, self.0.share.lock().unwrap().clone(), native_device_id)?;
        *existing = Some(account.clone());
        Ok(account)
    }

    pub fn set_synced_relay_enabled(&self, enabled: bool) {
        self.0.synced_relay_enabled.store(enabled, Ordering::Release);
    }

    pub fn synced_relay_enabled(&self) -> bool {
        self.0.synced_relay_enabled.load(Ordering::Acquire)
    }

    pub fn sharing_on(&self, port: u16) -> bool {
        let state = self.0.share.lock().unwrap();
        state.sharing && state.port == port
    }

    pub fn share(&self, share: ShareState) {
        *self.0.share.lock().unwrap() = share.clone();
        if let Some(account) = self.get() {
            *account.0.share.lock().unwrap() = share;
            account.0.poll_notify();
        }
    }

    pub fn stop(&self) {
        if let Some(account) = self.0.account.lock().unwrap().take() {
            account.stop();
        }
    }
}

struct ProcessState {
    process: Option<ChildProcess>,
    launch: Option<Instant>,
}

struct Owner {
    root: PathBuf,
    startup: Value,
    test_loopback: bool,
    synced_relay_owner: [u8; 32],
    stopped: AtomicBool,
    generation: AtomicU64,
    host_epoch: AtomicU64,
    process: Mutex<ProcessState>,
    snapshot: RwLock<Option<Arc<Snapshot>>>,
    error: RwLock<Option<String>>,
    share: Mutex<ShareState>,
    poll: Mutex<Option<thread::Thread>>,
    foreground: AtomicBool,
}

impl Owner {
    fn poll_notify(&self) {
        if let Some(thread) = self.poll.lock().unwrap().as_ref() {
            thread.unpark();
        }
    }
}

#[derive(Clone)]
pub(super) struct Account(Arc<Owner>);

impl Account {
    pub fn new_in(
        root: PathBuf,
        mut key: [u8; 32],
        name: String,
        server: &str,
        test_loopback: bool,
        share: ShareState,
        native_device_id: Option<Uuid>,
    ) -> std::result::Result<Self, AccountBridgeError> {
        let encoded = encode_key(&key);
        let synced_relay_owner = super::account_synced_relay::owner_key(&key);
        key.fill(0);
        let role = if super::unattended::machine_profile() { "win-unattended1" } else { "win-desktop1" };
        let owner = Arc::new(Owner {
            root,
            test_loopback,
            synced_relay_owner,
            startup: json!({
                "storageKey": encoded?,
                "device": {"name":name, "platform":"windows", "model":"", "appVersion":env!("QUIETDESK_VERSION"),
                           "osVersion":"", "caps":["host","viewer","qdax1","scope-full1","org-grant1","org-view-only1","public-nodes1",role], "nativeDeviceID":native_device_id},
                "defaultServer":server, "foreground":true
            }),
            stopped: AtomicBool::new(false),
            generation: AtomicU64::new(0),
            host_epoch: AtomicU64::new(0),
            process: Mutex::new(ProcessState { process: None, launch: None }),
            snapshot: RwLock::new(None),
            error: RwLock::new(None),
            share: Mutex::new(share),
            poll: Mutex::new(None),
            foreground: AtomicBool::new(true),
        });
        let weak = Arc::downgrade(&owner);
        let poll = thread::Builder::new()
            .name("quietdesk-account-poll".into())
            .spawn(move || {
                let mut generation = 0;
                let mut revision = None;
                let mut sent_share = None;
                while let Some(owner) = weak.upgrade() {
                    let account = Account(owner);
                    if account.0.stopped.load(Ordering::Acquire) {
                        break;
                    }
                    let result = (|| {
                        let process = account.channel()?;
                        if generation != process.generation {
                            generation = process.generation;
                            revision = None;
                            sent_share = None;
                        }
                        let expected_share = account.0.share.lock().unwrap().clone();
                        // The listener survives a lock, but only the unattended host can operate the protected desktop.
                        let unavailable = expected_share.sharing
                            && !super::unattended::machine_profile()
                            && account.current_snapshot().is_some_and(|state| state.paired_desktop())
                            && super::desktop_session::DesktopLease::acquire().initial_status().is_err();
                        let publication = (expected_share, unavailable);
                        if sent_share.as_ref() != Some(&publication) {
                            let mut params = serde_json::to_value(&publication.0).map_err(|_| failure("invalid", "共享状态无效"))?;
                            if unavailable {
                                params["windowsDesktopUnavailable"] = json!(true);
                            }
                            process.send("account.host.set", params, REQUEST_TIMEOUT)?;
                            sent_share = Some(publication);
                        }
                        let params = revision.map_or_else(|| json!({}), |rev| json!({"since": rev}));
                        let result = process.send("account.state", params, REQUEST_TIMEOUT)?;
                        if result.get("unchanged").and_then(Value::as_bool) != Some(true) {
                            let mut snapshot: Snapshot = serde_json::from_value(result).map_err(|_| failure("invalid", "账号状态格式无效"))?;
                            snapshot.helper_generation = generation;
                            revision = Some(snapshot.rev);
                            *account.0.snapshot.write().unwrap() = Some(Arc::new(snapshot));
                        }
                        Ok::<_, AccountBridgeError>(())
                    })();
                    *account.0.error.write().unwrap() = result.err().map(|error| error.message);
                    let foreground = account.0.foreground.load(Ordering::Relaxed);
                    drop(account);
                    thread::park_timeout(Duration::from_secs(if foreground { 1 } else { 5 }));
                }
            })
            .map_err(|_| failure("helper_start", "无法启动账号状态线程"))?;
        *owner.poll.lock().unwrap() = Some(poll.thread().clone());
        Ok(Self(owner))
    }

    pub fn snapshot(&self) -> Option<Arc<Snapshot>> {
        self.0.snapshot.read().unwrap().clone()
    }

    pub(super) fn current_snapshot(&self) -> Option<Arc<Snapshot>> {
        self.snapshot().filter(|state| state.helper_generation == self.0.generation.load(Ordering::Relaxed) && !self.0.stopped.load(Ordering::Acquire))
    }

    pub(super) fn request_session_notes(&self, generation: u64, params: Value) -> Reply {
        let channel = self.channel()?;
        if channel.generation != generation {
            return Err(failure("not_logged_in", "本机账号会话已更换"));
        }
        channel.send("account.sessionNotes", params, REQUEST_TIMEOUT)
    }

    pub fn synced_relay_owner(&self) -> [u8; 32] {
        self.0.synced_relay_owner
    }

    pub fn host_epoch(&self) -> u64 {
        self.0.host_epoch.load(Ordering::Acquire)
    }

    pub fn error(&self) -> Option<String> {
        self.0.error.read().unwrap().clone()
    }

    pub fn foreground(&self, foreground: bool) {
        if self.0.foreground.swap(foreground, Ordering::Relaxed) != foreground {
            self.0.poll_notify();
        }
    }

    pub(super) fn read_directory_cache(&self, name: &str) -> Reply {
        let scope = name.strip_prefix("directory-").and_then(|name| name.strip_suffix(".json")).and_then(|name| name.split_once('-'));
        let Some((server, account)) = scope else {
            return Err(failure("storage", "地址簿缓存文件名无效"));
        };
        if server.len() != 32 || !server.bytes().all(|byte| byte.is_ascii_hexdigit()) || account.parse::<Uuid>().is_err() {
            return Err(failure("storage", "地址簿缓存文件名无效"));
        }
        let data = std::fs::read(self.0.root.join("Account").join(name)).map_err(|_| failure("storage", "无法读取本机地址簿缓存"))?;
        serde_json::from_slice(&data).map_err(|_| failure("storage", "无法读取本机地址簿缓存"))
    }

    pub fn wake(&self) {
        self.0.poll_notify();
    }

    pub fn stop(&self) {
        self.0.stopped.store(true, Ordering::Release);
        self.0.poll_notify();
        self.0.process.lock().unwrap().process.take();
    }

    pub fn peer_cutoff(&self, membership: &Membership, peer: Uuid) -> Option<i64> {
        let state = self.snapshot()?;
        (state.membership().as_ref() == Some(membership) && state.devices.iter().any(|entry| entry.device.uuid == peer)).then(|| state.revocation_cutoff(peer))
    }

    fn channel(&self) -> std::result::Result<Arc<Channel>, AccountBridgeError> {
        if self.0.stopped.load(Ordering::Acquire) {
            return Err(disconnected());
        }
        let mut state = self.0.process.lock().unwrap();
        // A poll or line request can have been waiting here while stop()
        // removed the last child. It must not launch a replacement.
        if self.0.stopped.load(Ordering::Acquire) {
            return Err(disconnected());
        }
        if let Some(process) = state.process.as_ref().filter(|child| !child.channel.dead.load(Ordering::Acquire)) {
            return Ok(process.channel.clone());
        }
        state.process.take();
        let now = Instant::now();
        if state.launch.is_some_and(|last| now.duration_since(last) < RESTART_INTERVAL) {
            return Err(failure("restarting", "账号辅助程序正在等待重启"));
        }
        state.launch = Some(now);
        let generation = self.0.generation.fetch_add(1, Ordering::Relaxed) + 1;
        let process = ChildProcess::start(&self.0.root, generation, self.0.test_loopback)
            .map_err(|_| failure("helper_start", "无法启动账号辅助程序，请重新安装 QuietDesk"))?;
        let channel = process.channel.clone();
        let mut startup = self.0.startup.clone();
        if !self.0.test_loopback {
            let outbound = quietdesk_core::outbound_proxy::account_startup().map_err(|error| failure("proxy_configuration", &error.to_string()))?;
            if let Some(profile) = outbound {
                startup["outboundProxy"] = json!(profile);
            }
        }
        channel.send("account.start", startup, START_TIMEOUT)?;
        if self.0.stopped.load(Ordering::Acquire) {
            return Err(disconnected());
        }
        state.process = Some(process);
        Ok(channel)
    }

    pub fn line_open(&self, line: &str, ip: IpAddr, port: u16, session: Option<&str>) -> std::result::Result<LineLease, AccountBridgeError> {
        #[derive(Deserialize)]
        struct Port {
            #[serde(rename = "localPort")]
            local: u16,
        }
        let process = self.channel()?;
        let mut params = json!({"line":line,"ip":ip,"port":port});
        if let Some(session) = session {
            params["session"] = json!(session);
        }
        let response = process.send("account.line.open", params, REQUEST_TIMEOUT)?;
        let port: Port = serde_json::from_value(response).map_err(|_| failure("invalid", "账号线路返回了无效的转接端口"))?;
        if port.local == 0 {
            return Err(failure("invalid", "账号线路返回了无效的转接端口"));
        }
        Ok(LineLease { process, port: port.local })
    }
}

impl AccountBridge for Account {
    fn request(&self, operation: &str, params: Value) -> Reply {
        let invalidates_host =
            operation == "account.logout" || operation == "account.settings.set" && params.get("accountDirect").and_then(Value::as_bool) == Some(false);
        let request = || self.channel()?.send(operation, params, REQUEST_TIMEOUT);
        let result = match tokio::runtime::Handle::try_current() {
            Ok(runtime) if runtime.runtime_flavor() == tokio::runtime::RuntimeFlavor::MultiThread => tokio::task::block_in_place(request),
            _ => request(),
        };
        if invalidates_host && result.is_ok() {
            self.0.host_epoch.fetch_add(1, Ordering::AcqRel);
        }
        result
    }
}

pub(super) struct LineLease {
    process: Arc<Channel>,
    pub port: u16,
}

impl LineLease {
    pub async fn path(&self) -> Option<&'static str> {
        let (channel, port) = (self.process.clone(), self.port);
        tokio::task::spawn_blocking(move || {
            let reply = channel.send("account.line.path", json!({"localPort":port}), Duration::from_secs(2)).ok()?;
            match reply.get("path").and_then(Value::as_str) {
                Some("p2p") => Some("P2P 直连"),
                Some("derp") => Some("DERP 中继"),
                _ => None,
            }
        })
        .await
        .ok()
        .flatten()
    }
}

impl Drop for LineLease {
    fn drop(&mut self) {
        let (channel, port) = (self.process.clone(), self.port);
        let _ = thread::Builder::new().name("quietdesk-account-close".into()).spawn(move || {
            let _ = channel.send("account.line.close", json!({"localPort":port}), START_TIMEOUT);
        });
    }
}

struct Channel {
    generation: u64,
    next: AtomicU64,
    dead: AtomicBool,
    input: Mutex<Option<ChildStdin>>,
    pending: Mutex<HashMap<u64, Pending>>,
}

impl Channel {
    fn send(&self, operation: &str, params: Value, timeout: Duration) -> Reply {
        let id = self.next.fetch_add(1, Ordering::Relaxed) + 1;
        let (send, receive) = mpsc::channel();
        {
            let mut entries = self.pending.lock().unwrap();
            if self.dead.load(Ordering::Acquire) {
                return Err(disconnected());
            }
            entries.insert(id, send);
        }
        let result = {
            let mut stdin = self.input.lock().unwrap();
            stdin
                .as_mut()
                .ok_or_else(|| io::Error::other("helper input closed"))
                .and_then(|write| writeln!(write, "{}", json!({"id":id,"op":operation,"params":params})))
        };
        if result.is_err() {
            self.fail();
            return Err(disconnected());
        }
        match receive.recv_timeout(timeout) {
            Ok(reply) => reply,
            Err(_) => {
                self.fail();
                Err(failure("helper_timeout", "账号辅助程序响应超时"))
            }
        }
    }

    fn fail(&self) {
        self.dead.store(true, Ordering::Release);
        self.input.lock().unwrap().take();
        self.pending.lock().unwrap().clear();
    }
}

#[derive(Deserialize)]
struct Envelope {
    id: u64,
    result: Option<Value>,
    error: Option<AccountBridgeError>,
}

struct ChildProcess {
    child: Child,
    channel: Arc<Channel>,
}

impl ChildProcess {
    fn start(root: &std::path::Path, generation: u64, test_loopback: bool) -> io::Result<Self> {
        let mut child = spawn_helper(root, |command| {
            command.arg("--account").arg("--state-dir").arg(root.join("Account"));
            if test_loopback {
                command.arg("--test-loopback");
            }
        })?;
        let input = child.stdin.take().expect("stdin is piped");
        let mut stdout = BufReader::new(child.stdout.take().expect("stdout is piped"));
        let channel = Arc::new(Channel {
            generation,
            next: AtomicU64::new(0),
            dead: AtomicBool::new(false),
            input: Mutex::new(Some(input)),
            pending: Mutex::new(HashMap::new()),
        });
        let reader = channel.clone();
        let thread = thread::Builder::new().name("quietdesk-account-stdio".into()).spawn(move || {
            loop {
                let mut line = Vec::new();
                if (&mut stdout).take(LIMIT + 2).read_until(b'\n', &mut line).is_err() || !line.ends_with(b"\n") || line.len() as u64 > LIMIT + 1 {
                    break;
                }
                let Ok(envelope) = serde_json::from_slice::<Envelope>(&line) else { break };
                let reply = match (envelope.result, envelope.error) {
                    (Some(result), None) => Ok(result),
                    (None, Some(error)) => Err(error),
                    _ => break,
                };
                if let Some(sender) = reader.pending.lock().unwrap().remove(&envelope.id) {
                    let _ = sender.send(reply);
                }
            }
            reader.fail();
        });
        if let Err(error) = thread {
            let _ = child.kill();
            let _ = child.wait();
            return Err(error);
        }
        Ok(Self { child, channel })
    }
}

impl Drop for ChildProcess {
    fn drop(&mut self) {
        self.channel.fail();
        let deadline = Instant::now() + Duration::from_secs(1);
        while Instant::now() < deadline {
            match self.child.try_wait() {
                Ok(Some(_)) => return,
                Ok(None) => thread::sleep(Duration::from_millis(20)),
                Err(_) => break,
            }
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// Only used for the private, per-run WinCheck directory after stopping its
/// helpers. Windows can retain the executable mapping briefly after wait().
pub(super) fn remove_check_directory(root: PathBuf) -> io::Result<()> {
    use windows::Win32::Foundation::{ERROR_ACCESS_DENIED, ERROR_DIR_NOT_EMPTY, ERROR_LOCK_VIOLATION, ERROR_SHARING_VIOLATION, WIN32_ERROR};
    let deadline = Instant::now() + Duration::from_secs(3);
    let mut delay = Duration::from_millis(20);
    loop {
        match std::fs::remove_dir_all(&root) {
            Ok(()) => return Ok(()),
            Err(error) if error.kind() == io::ErrorKind::NotFound && !root.try_exists()? => return Ok(()),
            Err(error) => {
                let code = error.raw_os_error().map(|code| WIN32_ERROR(code as u32));
                if !matches!(code, Some(ERROR_ACCESS_DENIED | ERROR_DIR_NOT_EMPTY | ERROR_SHARING_VIOLATION | ERROR_LOCK_VIOLATION))
                    || Instant::now() >= deadline
                {
                    return Err(error);
                }
                thread::sleep(delay);
                delay = (delay * 2).min(Duration::from_millis(200));
            }
        }
    }
}

pub fn verify_helper() -> Result<(), String> {
    let root = std::env::temp_dir().join(format!("QuietDesk-AccountCheck-{}", Uuid::new_v4()));
    let key = *quietdesk_core::PairingKey::generate().map_err(|error| error.to_string())?.bytes();
    let result = (|| {
        let account = Account::new_in(root.clone(), key, "账户辅助检查".into(), "", true, ShareState::default(), None).map_err(|error| error.to_string())?;
        let started = Instant::now();
        let snapshot = loop {
            if let Some(snapshot) = account.snapshot() {
                break snapshot;
            }
            if started.elapsed() >= Duration::from_secs(30) {
                account.stop();
                return Err(account.error().unwrap_or_else(|| "账号辅助程序未返回快照".into()));
            }
            thread::sleep(Duration::from_millis(40));
        };
        let checks = (|| {
            if snapshot.phase != Phase::LoggedOut || snapshot.device.uuid.is_nil() {
                return Err("隔离账号的起始状态无效".into());
            }
            thread::scope(|scope| {
                let first = scope.spawn(|| account.request("account.state", json!({})));
                let second = scope.spawn(|| account.request("account.state", json!({"since":snapshot.rev})));
                let first = first.join().map_err(|_| "账号读者退出")?.map_err(|error| error.message)?;
                let second = second.join().map_err(|_| "账号读者退出")?.map_err(|error| error.message)?;
                if first["device"]["uuid"] != json!(snapshot.device.uuid) || second["rev"].as_u64() != Some(snapshot.rev) {
                    return Err("并发请求收到了不匹配的响应".into());
                }
                Ok::<_, String>(())
            })?;
            let original = account.0.generation.load(Ordering::Relaxed);
            {
                let mut process = account.0.process.lock().unwrap();
                process.process.as_mut().ok_or("已启动的辅助程序不可用")?.child.kill().map_err(|error| error.to_string())?;
            }
            account.wake();
            let deadline = Instant::now() + Duration::from_secs(25);
            loop {
                if Instant::now() > deadline {
                    return Err("账号辅助程序没有自动重启".into());
                }
                if account.0.generation.load(Ordering::Relaxed) > original
                    && let Ok(response) = account.request("account.state", json!({}))
                {
                    if response["device"]["uuid"] != json!(snapshot.device.uuid) {
                        return Err("辅助程序重启后失去本机账号设备标识".into());
                    }
                    return Ok(());
                }
                thread::sleep(Duration::from_millis(70));
            }
        })();
        account.stop();
        if account.channel().is_ok() || account.0.process.lock().unwrap().process.is_some() {
            return Err("账号辅助程序停止后仍可接收请求".into());
        }
        checks
    })();
    let cleanup = remove_check_directory(root);
    match (result, cleanup) {
        (Err(error), _) => Err(error),
        (Ok(()), Err(error)) => Err(format!("无法清理隔离账号检查：{error}")),
        (Ok(()), Ok(())) => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn boot_service_lease_never_grants_a_desktop() {
        use super::{DeviceStatus, DirectoryDevice};
        let value = serde_json::json!({
            "uuid": uuid::Uuid::new_v4(), "nid": 123456789, "name": "Test", "platform": "windows",
            "self": false, "lastSeen": 1, "status": "offline",
            "managedMachine": {"id": uuid::Uuid::new_v4(), "onlineRole":"agent", "lastSeen": 17, "onlineUntil":107}
        });
        let mut peer: DirectoryDevice = serde_json::from_value(value).unwrap();
        assert_eq!(peer.boot_service_until(16), None);
        assert_eq!(peer.boot_service_until(17), Some(107));
        assert_eq!(peer.boot_service_until(106), Some(107));
        assert_eq!(peer.boot_service_until(107), None);
        assert_eq!(peer.status, DeviceStatus::Offline);
        peer.local = true;
        assert_eq!(peer.boot_service_until(50), None);
        peer.local = false;
        peer.device.platform = "macos".into();
        assert_eq!(peer.boot_service_until(50), None);
        peer.device.platform = "Windows".into();
        for invalid in [None, Some(0), Some(108), Some(i64::MAX)] {
            peer.managed_machine.as_mut().unwrap().online_until = invalid;
            assert_eq!(peer.boot_service_until(50), None);
        }
        peer.managed_machine.as_mut().unwrap().online_until = Some(107);
        peer.managed_machine.as_mut().unwrap().online_role = Some("host".into());
        assert_eq!(peer.boot_service_until(50), None);
    }

    #[test]
    fn account_check_waits_for_an_exclusive_file_handle_to_be_released() {
        use std::os::windows::fs::OpenOptionsExt;
        let root = std::env::temp_dir().join(format!("QuietDesk-AccountCheck-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        let file = std::fs::File::options().write(true).create_new(true).share_mode(0).open(root.join("fixture")).unwrap();
        assert!(std::fs::remove_dir_all(&root).is_err());
        let worker = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(100));
            drop(file);
        });
        super::remove_check_directory(root.clone()).unwrap();
        worker.join().unwrap();
        assert!(!root.try_exists().unwrap());
        super::remove_check_directory(root).unwrap();
    }

    #[test]
    fn account_helper_starts_routes_concurrent_requests_and_recovers() {
        super::verify_helper().unwrap();
    }
}
