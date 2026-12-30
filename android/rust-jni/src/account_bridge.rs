//! Android host for the account kernel in the existing embedded Go library.

use crate::mobile_bridge;
use quietdesk_core::account::{AccountBridge, AccountBridgeError, DeviceId, SessionId};
use quietdesk_core::connection_report::{ConnectionAttempt, Entry, Role};
use quietdesk_core::error::{DeskError, Result};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString, c_char, c_void};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::watch;
use uuid::Uuid;

pub const MAX_REQUEST: usize = 1024 * 1024;

unsafe extern "C" {
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
}

type Start = unsafe extern "C" fn(*const c_char) -> *mut c_char;
type Request = unsafe extern "C" fn(u64, *const c_char) -> *mut c_char;
type Stop = unsafe extern "C" fn(u64);
type Free = unsafe extern "C" fn(*mut c_char);

#[derive(Clone, Copy)]
struct Abi {
    start: Start,
    request: Request,
    stop: Stop,
    free: Free,
}

impl Abi {
    fn load() -> Result<Self> {
        let lib = mobile_bridge::mobile_library_handle()? as *mut c_void;
        // A loaded Go shared library stays resident for the process lifetime.
        unsafe {
            let start = dlsym(lib, c"qd_account_start".as_ptr());
            let request = dlsym(lib, c"qd_account_request".as_ptr());
            let stop = dlsym(lib, c"qd_account_stop".as_ptr());
            let free = dlsym(lib, c"qd_mobile_free_string".as_ptr());
            if [start, request, stop, free]
                .iter()
                .any(|symbol| symbol.is_null())
            {
                return Err(DeskError::platform("内置账号库缺少所需接口，请更新应用"));
            }
            Ok(Self {
                start: std::mem::transmute::<*mut c_void, Start>(start),
                request: std::mem::transmute::<*mut c_void, Request>(request),
                stop: std::mem::transmute::<*mut c_void, Stop>(stop),
                free: std::mem::transmute::<*mut c_void, Free>(free),
            })
        }
    }

    fn read(&self, response: *mut c_char) -> Result<String> {
        if response.is_null() {
            return Err(DeskError::platform("账号内核未返回结果"));
        }
        unsafe {
            let result = CStr::from_ptr(response).to_str().map(str::to_owned);
            (self.free)(response);
            result.map_err(|_| DeskError::platform("账号内核返回了无效文本"))
        }
    }
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountState {
    rev: u64,
    phase: String,
    account: Option<AccountIdentity>,
    device: Option<AccountDevice>,
    #[serde(default)]
    devices: Vec<AccountMember>,
    #[serde(default)]
    revoked: HashSet<Uuid>,
    #[serde(default)]
    revoked_at: HashMap<Uuid, i64>,
    #[serde(default)]
    settings: AccountSettings,
    #[serde(default)]
    server: AccountServer,
    id_connect: Option<IDConnectState>,
    #[serde(default)]
    ended_sessions: HashSet<SessionId>,
    #[serde(skip)]
    host_epoch: u64,
    #[serde(skip)]
    login_epoch: u64,
    #[serde(default)]
    pub directory_epoch: u64,
    #[serde(default)]
    pub relay_epoch: u64,
    #[serde(default)]
    relay_requests: Vec<String>,
    #[serde(default)]
    connection_report_revision: String,
}

#[derive(Clone, Debug, Default, Deserialize)]
struct AccountServer {
    #[serde(default)]
    url: String,
    #[serde(default)]
    features: AccountFeatures,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct AccountFeatures {
    #[serde(default)]
    platform_relay: bool,
    #[serde(default)]
    client_route_switch: bool,
    #[serde(default)]
    exchange_relay: bool,
    #[serde(default)]
    temporary_assist: bool,
    #[serde(default)]
    connection_reports: bool,
}

#[derive(Clone, Debug, Deserialize)]
struct IDConnectState {
    available: bool,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct AccountSettings {
    account_direct: bool,
}

#[derive(Clone, Debug, Deserialize)]
struct AccountIdentity {
    id: Uuid,
}

#[derive(Clone, Debug, Deserialize)]
struct AccountDevice {
    uuid: Uuid,
}

#[derive(Clone, Debug, Eq, PartialEq, serde::Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Installation {
    account: Uuid,
    device: Uuid,
    server_url: String,
}

#[derive(Clone, Debug, Deserialize)]
struct AccountMember {
    uuid: Uuid,
    nid: DeviceId,
    #[serde(default, rename = "self")]
    local: bool,
    #[serde(default, rename = "relaySwitchable")]
    relay_switchable: bool,
    #[serde(default)]
    status: String,
}

impl AccountState {
    fn account_id(&self) -> Option<Uuid> {
        self.account
            .as_ref()
            .filter(|_| self.phase == "loggedIn")
            .map(|account| account.id)
    }

    fn permits(&self, account: Uuid, peer: Uuid) -> bool {
        self.account_id() == Some(account) && self.devices.iter().any(|member| member.uuid == peer)
    }

    fn peer_cutoff(&self, owner: (Uuid, u64), peer: Uuid) -> Option<i64> {
        (self.owner() == Some(owner) && self.lists(peer)).then(|| self.revocation_cutoff(peer))
    }

    pub fn may_switch(&self, owner: (Uuid, u64), nid: DeviceId, peer: Uuid, cutoff: i64) -> bool {
        self.server.features.client_route_switch
            && self.platform_relay()
            && self.device.as_ref().is_some_and(|d| d.uuid != peer)
            && self.peer_cutoff(owner, peer).is_some_and(|v| v <= cutoff)
            && self.devices.iter().any(|member| {
                member.uuid == peer
                    && member.nid == nid
                    && !member.local
                    && member.relay_switchable
                    && member.status == "connectable"
            })
    }

    fn report_revision(&self) -> Option<&str> {
        (self.signed_in()
            && self.server.features.connection_reports
            && quietdesk_core::connection_report::valid_revision(&self.connection_report_revision))
        .then_some(self.connection_report_revision.as_str())
    }

    pub fn signed_in(&self) -> bool {
        self.account_id().is_some()
    }

    pub fn owner(&self) -> Option<(Uuid, u64)> {
        self.account_id().map(|account| (account, self.login_epoch))
    }

    fn enrollment(&self) -> Option<(Uuid, Option<Uuid>, &str)> {
        Some((
            self.account_id()?,
            self.device.as_ref().map(|device| device.uuid),
            &self.server.url,
        ))
    }

    pub(crate) fn installation(&self) -> Option<Installation> {
        let (account, device, server_url) = self.enrollment()?;
        (!server_url.is_empty()).then_some(())?;
        Some(Installation {
            account,
            device: device?,
            server_url: server_url.into(),
        })
    }

    pub fn id_sharing(&self) -> bool {
        self.signed_in()
            && self
                .id_connect
                .as_ref()
                .is_some_and(|state| state.available)
    }

    pub fn ended(&self, id: &SessionId) -> bool {
        self.ended_sessions.contains(id)
    }

    pub fn temporary_assist(&self) -> bool {
        self.server.features.temporary_assist
    }

    pub fn exchange_relay(&self) -> bool {
        self.signed_in() && self.server.features.exchange_relay
    }

    pub fn platform_relay(&self) -> bool {
        self.signed_in() && self.server.features.platform_relay
    }

    pub fn relay_requests(&self, device: Uuid) -> Option<&[String]> {
        (self.platform_relay()
            && self.server.features.client_route_switch
            && self.settings.account_direct
            && self.device.as_ref().is_some_and(|d| d.uuid == device))
        .then_some(&self.relay_requests)
    }

    pub fn host_epoch(&self) -> Option<u64> {
        (self.signed_in() && self.settings.account_direct).then_some(self.host_epoch)
    }

    pub fn revocation_cutoff(&self, peer: Uuid) -> i64 {
        self.revoked_at
            .get(&peer)
            .copied()
            .unwrap_or_else(|| i64::from(self.revoked.contains(&peer)))
    }

    pub fn lists(&self, peer: Uuid) -> bool {
        self.devices.iter().any(|member| member.uuid == peer)
    }
}

pub struct Kernel {
    abi: Abi,
    handle: u64,
    stopped: AtomicBool,
    generation: AtomicU64,
    state: watch::Sender<AccountState>,
}

static INSTANCE: Mutex<Option<Arc<Kernel>>> = Mutex::new(None);
static REQUEST_ID: AtomicU64 = AtomicU64::new(1);

fn id() -> u64 {
    REQUEST_ID.fetch_add(1, Ordering::Relaxed)
}

pub fn active() -> Result<Arc<Kernel>> {
    INSTANCE
        .lock()
        .unwrap()
        .as_ref()
        .cloned()
        .ok_or_else(|| DeskError::invalid("尚未登录账号"))
}

pub fn begin_report(role: Role, entry: Entry) -> ConnectionAttempt {
    active()
        .map(|k| k.begin_report(role, entry))
        .unwrap_or_default()
}

impl Kernel {
    pub fn begin_report(self: &Arc<Self>, role: Role, entry: Entry) -> ConnectionAttempt {
        let snapshot = self.state.borrow();
        snapshot
            .report_revision()
            .map(|revision| ConnectionAttempt::start(self.clone(), revision, role, entry))
            .unwrap_or_default()
    }

    fn start(config: &Value) -> Result<Self> {
        let abi = Abi::load()?;
        let config =
            CString::new(config.to_string()).map_err(|_| DeskError::invalid("账号配置格式无效"))?;
        let response = abi.read(unsafe { (abi.start)(config.as_ptr()) })?;
        let response: Value = serde_json::from_str(&response)
            .map_err(|_| DeskError::platform("账号内核启动响应无效"))?;
        let handle = response.get("handle").and_then(Value::as_u64).unwrap_or(0);
        if response["ok"] != true || handle == 0 {
            return Err(DeskError::platform(
                response["error"].as_str().unwrap_or("账号内核启动失败"),
            ));
        }
        let (state, _) = watch::channel(AccountState::default());
        Ok(Self {
            abi,
            handle,
            stopped: AtomicBool::new(false),
            generation: AtomicU64::new(0),
            state,
        })
    }

    fn stop(&self) {
        if !self.stopped.swap(true, Ordering::AcqRel) {
            self.invalidate();
            unsafe { (self.abi.stop)(self.handle) };
        }
    }

    fn invalidate(&self) {
        self.generation.fetch_add(1, Ordering::AcqRel);
        self.state.send_modify(|current| {
            current.phase = "loggedOut".into();
            current.account = None;
            current.devices.clear();
            current.revoked.clear();
            current.revoked_at.clear();
            current.ended_sessions.clear();
            current.host_epoch = current.host_epoch.wrapping_add(1);
            current.login_epoch = current.login_epoch.wrapping_add(1);
        });
    }

    fn raw(&self, input: &str) -> Result<String> {
        if input.len() > MAX_REQUEST || self.stopped.load(Ordering::Acquire) {
            return Err(DeskError::invalid("账号内核尚未启动或请求过大"));
        }
        let input = CString::new(input).map_err(|_| DeskError::invalid("账号请求格式无效"))?;
        self.abi
            .read(unsafe { (self.abi.request)(self.handle, input.as_ptr()) })
    }

    fn observe(&self, operation: &str, result: &Value, generation: u64) {
        if operation == "account.logout" {
            self.invalidate();
        } else if operation == "account.state"
            && !self.stopped.load(Ordering::Acquire)
            && let Ok(mut next) = serde_json::from_value::<AccountState>(result.clone())
        {
            // The production Go helper publishes canonical, system-trusted origins.
            // Prevent an incompatible helper from enabling host trust or telemetry.
            #[cfg(target_os = "android")]
            if next.server.url != quietdesk_core::account::OFFICIAL_ORIGIN
                || result["server"]["pinned"] != false
            {
                self.invalidate();
                return;
            }
            self.state.send_if_modified(|current| {
                if generation == self.generation.load(Ordering::Acquire) && next.rev > current.rev {
                    let enrollment_changed = next.enrollment() != current.enrollment();
                    next.login_epoch = current
                        .login_epoch
                        .wrapping_add(u64::from(enrollment_changed));
                    next.host_epoch = current.host_epoch.wrapping_add(u64::from(
                        enrollment_changed
                            || (current.settings.account_direct && !next.settings.account_direct),
                    ));
                    *current = next;
                    true
                } else {
                    false
                }
            });
        }
    }

    pub fn member(&self, nid: DeviceId) -> Option<Uuid> {
        self.state
            .borrow()
            .devices
            .iter()
            .find(|member| member.nid == nid)
            .map(|member| member.uuid)
    }

    pub fn permits(&self, account: Uuid, peer: Uuid) -> bool {
        self.state.borrow().permits(account, peer)
    }

    pub fn states(&self) -> watch::Receiver<AccountState> {
        self.state.subscribe()
    }

    pub fn refresh_state(&self) -> Result<()> {
        let revision = self.state.borrow().rev;
        self.request("account.state", json!({ "since": revision }))
            .map(drop)
            .map_err(account_error)
    }

    pub fn peer_cutoff(&self, owner: (Uuid, u64), peer: Uuid) -> Option<i64> {
        self.state.borrow().peer_cutoff(owner, peer)
    }

    pub async fn wait_removed(&self, owner: (Uuid, u64), peer: Uuid, cutoff: i64) {
        let mut updates = self.state.subscribe();
        let mut poll = tokio::time::interval(std::time::Duration::from_secs(1));
        loop {
            let revision = {
                let state = updates.borrow_and_update();
                if state
                    .peer_cutoff(owner, peer)
                    .is_none_or(|value| value > cutoff)
                {
                    return;
                }
                state.rev
            };
            tokio::select! {
                _ = poll.tick() => {
                    let _ = self.request("account.state", json!({ "since": revision }));
                }
                state = updates.changed() => if state.is_err() { return; },
            }
        }
    }
}

impl Drop for Kernel {
    fn drop(&mut self) {
        self.stop();
    }
}

impl AccountBridge for Kernel {
    fn request(
        &self,
        operation: &str,
        params: Value,
    ) -> std::result::Result<Value, AccountBridgeError> {
        let id = id();
        let generation = self.generation.load(Ordering::Acquire);
        let request = json!({ "id": id, "op": operation, "params": params }).to_string();
        let raw = if tokio::runtime::Handle::try_current().is_ok_and(|handle| {
            handle.runtime_flavor() == tokio::runtime::RuntimeFlavor::MultiThread
        }) {
            tokio::task::block_in_place(|| self.raw(&request))
        } else {
            self.raw(&request)
        }
        .map_err(as_bridge_error)?;
        let reply: Value = serde_json::from_str(&raw).map_err(|_| bad_reply())?;
        if reply["id"].as_u64() != Some(id) {
            return Err(bad_reply());
        }
        if let Some(error) = reply.get("error") {
            return Err(serde_json::from_value(error.clone()).unwrap_or_else(|_| bad_reply()));
        }
        let result = reply.get("result").ok_or_else(bad_reply)?;
        self.observe(operation, result, generation);
        Ok(result.clone())
    }
}

fn bad_reply() -> AccountBridgeError {
    AccountBridgeError {
        code: "internal".into(),
        message: "账号内核响应格式无效".into(),
    }
}

fn as_bridge_error(error: DeskError) -> AccountBridgeError {
    AccountBridgeError {
        code: "internal".into(),
        message: error.to_string(),
    }
}

pub fn account_error(error: AccountBridgeError) -> DeskError {
    match error.code.as_str() {
        "network" | "no_route" | "line" | "unavailable" => DeskError::Network(error.message),
        _ => DeskError::Pairing(error.message),
    }
}

fn error_response(id: u64, code: &str, message: impl ToString) -> String {
    json!({ "id": id, "error": { "code": code, "message": message.to_string() } }).to_string()
}

pub fn execute(input: &str) -> String {
    let Ok(request) = serde_json::from_str::<Value>(input) else {
        return error_response(0, "invalid", "账号请求格式无效");
    };
    let Some(id) = request["id"].as_u64().filter(|id| *id > 0) else {
        return error_response(0, "invalid", "账号请求编号无效");
    };
    let Some(operation) = request["op"].as_str().filter(|op| !op.is_empty()) else {
        return error_response(id, "invalid", "账号请求格式无效");
    };
    if input.len() > MAX_REQUEST {
        return error_response(id, "invalid", "账号请求过大");
    }
    #[cfg(not(target_os = "android"))]
    if operation == "account.setLibraryPath" {
        let Some(path) = request["params"]["path"].as_str().filter(|p| !p.is_empty()) else {
            return error_response(id, "invalid", "缺少动态库路径");
        };
        return match mobile_bridge::load_library_from_path(path) {
            Ok(()) => json!({ "id": id, "result": { "ok": true } }).to_string(),
            Err(error) => error_response(id, "internal", error),
        };
    }
    if operation == "account.start" {
        let mut instance = INSTANCE.lock().unwrap();
        if instance.is_some() {
            return error_response(id, "invalid", "账号内核已经启动");
        }
        let mut params = request["params"].clone();
        match quietdesk_core::outbound_proxy::account_startup() {
            Ok(Some(proxy)) => params["outboundProxy"] = json!(proxy),
            Ok(None) => {}
            Err(error) => return error_response(id, "proxy_configuration", error),
        }
        return match Kernel::start(&params) {
            Ok(kernel) => {
                *instance = Some(Arc::new(kernel));
                json!({ "id": id, "result": { "ok": true } }).to_string()
            }
            Err(error) => error_response(id, "internal", error),
        };
    }
    if operation == "account.stop" {
        let previous = INSTANCE.lock().unwrap().take();
        if let Some(kernel) = previous {
            kernel.stop();
        }
        return json!({ "id": id, "result": { "ok": true } }).to_string();
    }
    let Ok(kernel) = active() else {
        return error_response(id, "not_started", "账号内核尚未启动");
    };
    let generation = kernel.generation.load(Ordering::Acquire);
    match kernel.raw(input) {
        Ok(raw) => {
            if matches!(
                operation,
                "account.state"
                    | "account.logout"
                    | "account.settings.set"
                    | "account.connectionReports.set"
                    | "account.devices.remove"
            ) && let Ok(reply) = serde_json::from_str::<Value>(&raw)
                && let Some(result) = reply.get("result")
            {
                match operation {
                    "account.settings.set"
                    | "account.devices.remove"
                    | "account.connectionReports.set" => {
                        let _ = kernel.refresh_state();
                    }
                    _ => kernel.observe(operation, result, generation),
                }
            }
            raw
        }
        Err(error) => error_response(id, "internal", error),
    }
}

#[cfg(test)]
mod account_line_tests {
    #[test]
    fn switching_needs_current_remote_member_and_two_capabilities() {
        use super::*;
        let (account, local, peer) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
        let nid = DeviceId::parse("123456789").unwrap();
        let state = json!({"rev": 3, "phase": "loggedIn", "account":{"id":account}, "device":{"uuid":local},
            "server":{"features":{"platformRelay":true,"clientRouteSwitch":true}},
            "devices":[{"uuid":peer,"nid":123456789,"relaySwitchable":true,"status":"connectable"}]});
        let read = |value| serde_json::from_value::<AccountState>(value).unwrap();
        let permits = |value| read(value).may_switch((account, 0), nid, peer, 0);
        assert!(permits(state.clone()));
        assert!(!read(state.clone()).may_switch((account, 1), nid, peer, 0));
        for (path, value) in [
            ("/device/uuid", json!(peer)),
            ("/devices/0/nid", json!(123456788)),
            ("/devices/0/relaySwitchable", json!(false)),
            ("/devices/0/status", json!("offline")),
            ("/server/features/platformRelay", json!(false)),
            ("/server/features/clientRouteSwitch", json!(false)),
        ] {
            let mut changed = state.clone();
            *changed.pointer_mut(path).unwrap() = value;
            assert!(!permits(changed));
        }
        let mut old = state.clone();
        old["devices"][0]
            .as_object_mut()
            .unwrap()
            .remove("relaySwitchable");
        assert!(!permits(old));
        let mut revoked = state;
        revoked["revokedAt"] = json!({peer.to_string(): 10});
        assert!(!permits(revoked));
    }

    #[test]
    fn reports_require_current_membership_feature_and_separate_consent() {
        let revision = "b".repeat(32);
        let mut state = serde_json::json!({"rev": 3, "phase": "loggedIn", "account":{"id":uuid::Uuid::new_v4()},
            "server":{"features":{"connectionReports":true}}, "telemetryRevision":revision});
        let read = |s: &serde_json::Value| {
            serde_json::from_value::<super::AccountState>(s.clone())
                .unwrap()
                .report_revision()
                .map(str::to_owned)
        };
        assert!(read(&state).is_none());
        state["connectionReportRevision"] = serde_json::json!(revision);
        assert_eq!(read(&state).unwrap(), revision);
        state["phase"] = serde_json::json!("loggedOut");
        assert!(read(&state).is_none());
        state["phase"] = serde_json::json!("loggedIn");
        state["server"]["features"] = serde_json::json!({});
        assert!(read(&state).is_none());
    }
}
