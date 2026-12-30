//! Dynamic C ABI loader for `account-helper/mobile` (`libquietdesk_account_helper.so` / `.dylib`) and
//! `PortMappingViewer` session manager for Android & macOS interop checks.

use crate::account_viewer::{self, AuthorizedRoute};
use quietdesk_core::account::parse_account_address;
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::port_mapping::{
    PortMappingState, PortMappingTarget, PortMappingViewer, PortMappingViewerConfig,
};
use quietdesk_core::relay::{
    self, RelayConnectionStrategy, RelayCredential, RelayEndpoint, RelayPeerAssistMode,
    RelayViewerBridge, RelayViewerConfig,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::ffi::{CStr, c_char, c_int, c_void};
use std::sync::{Arc, LazyLock, Mutex};
use uuid::Uuid;

unsafe extern "C" {
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
}

const RTLD_NOW: c_int = 2;

type FnTerminal = unsafe extern "C" fn(*const c_char) -> *mut c_char;
type FnFree = unsafe extern "C" fn(*mut c_char);

#[derive(Clone, Copy)]
struct MobileAbi {
    library: usize,
    terminal: Option<FnTerminal>,
    free: FnFree,
}

impl MobileAbi {
    unsafe fn from_handle(lib: *mut c_void) -> Option<Self> {
        if lib.is_null() {
            return None;
        }
        unsafe {
            let s_start = dlsym(lib, c"qd_account_start".as_ptr());
            let s_req = dlsym(lib, c"qd_account_request".as_ptr());
            let s_stop = dlsym(lib, c"qd_account_stop".as_ptr());
            let s_free = dlsym(lib, c"qd_mobile_free_string".as_ptr());
            let terminal = dlsym(lib, c"qd_terminal_request".as_ptr());
            if s_start.is_null() || s_req.is_null() || s_stop.is_null() || s_free.is_null() {
                return None;
            }
            Some(Self {
                library: lib as usize,
                terminal: (!terminal.is_null())
                    .then(|| std::mem::transmute::<*mut c_void, FnTerminal>(terminal)),
                free: std::mem::transmute::<*mut c_void, FnFree>(s_free),
            })
        }
    }

    fn take_string(&self, ptr: *mut c_char) -> String {
        if ptr.is_null() {
            return String::new();
        }
        unsafe {
            let text = CStr::from_ptr(ptr).to_string_lossy().into_owned();
            (self.free)(ptr);
            text
        }
    }
}

static MOBILE_ABI: LazyLock<Mutex<Option<MobileAbi>>> = LazyLock::new(|| Mutex::new(None));

fn ensure_abi_locked(slot: &mut Option<MobileAbi>) -> Result<MobileAbi> {
    if let Some(abi) = *slot {
        return Ok(abi);
    }
    for candidate in [
        c"libquietdesk_account_helper.so",
        #[cfg(not(target_os = "android"))]
        c"libquietdesk_account_helper.dylib",
    ] {
        let lib = unsafe { dlopen(candidate.as_ptr(), RTLD_NOW) };
        if let Some(abi) = unsafe { MobileAbi::from_handle(lib) } {
            *slot = Some(abi);
            return Ok(abi);
        }
    }
    Err(DeskError::platform(
        "未找到内置账号内核动态库（libquietdesk_account_helper）",
    ))
}

pub(crate) fn terminal_available() -> bool {
    ensure_abi_locked(&mut MOBILE_ABI.lock().unwrap()).is_ok_and(|abi| abi.terminal.is_some())
}

pub(crate) fn terminal_command(mut data: Vec<u8>) -> Option<String> {
    let abi = ensure_abi_locked(&mut MOBILE_ABI.lock().unwrap()).ok()?;
    let request = abi.terminal?;
    if data.contains(&0) {
        return None;
    }
    data.push(0);
    let result = unsafe { abi.take_string(request(data.as_ptr().cast())) };
    data.fill(0);
    Some(result)
}

pub(crate) fn mobile_library_handle() -> Result<usize> {
    ensure_abi_locked(&mut MOBILE_ABI.lock().unwrap()).map(|abi| abi.library)
}

#[cfg(not(target_os = "android"))]
pub fn load_library_from_path(path: &str) -> Result<()> {
    let c_path = std::ffi::CString::new(path).map_err(|_| DeskError::invalid("动态库路径无效"))?;
    let lib = unsafe { dlopen(c_path.as_ptr(), RTLD_NOW) };
    let Some(abi) = (unsafe { MobileAbi::from_handle(lib) }) else {
        return Err(DeskError::platform(format!(
            "无法从 {path} 加载内置账号内核 C ABI"
        )));
    };
    *MOBILE_ABI.lock().unwrap() = Some(abi);
    Ok(())
}

// MARK: - Port Mapping Manager (quietdesk-mapping/1)

struct ActivePortMapping {
    target_host: String,
    target_port: u16,
    viewer: PortMappingViewer,
    relay_bridge: Option<Arc<RelayViewerBridge>>,
    account_route: Option<Arc<AuthorizedRoute>>,
    account_watch: Option<tokio::task::JoinHandle<()>>,
}

impl Drop for ActivePortMapping {
    fn drop(&mut self) {
        self.viewer.stop();
        if let Some(watch) = self.account_watch.take() {
            watch.abort();
        }
        if let Some(rb) = &self.relay_bridge {
            rb.stop();
        }
    }
}

static MAPPINGS: LazyLock<Mutex<HashMap<String, ActivePortMapping>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PortMappingStart {
    traffic: Option<quietdesk_core::traffic::TrafficGrant>,
    id: String,
    host: String,
    #[serde(default)]
    port: u16,
    #[serde(default)]
    code: String,
    target_host: String,
    target_port: u16,
    #[serde(default)]
    local_port: u16,
    device_id: Option<String>,
    relay_endpoint: Option<String>,
    relay_access_key: Option<String>,
    relay_device_id: Option<String>,
    relay_strategy: Option<RelayConnectionStrategy>,
    relay_pinned_cert: Option<String>,
    #[serde(rename = "relayCertSHA256")]
    relay_cert_sha256: Option<String>,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase", rename_all_fields = "camelCase")]
enum PortMappingCmd {
    Start(Box<PortMappingStart>),
    Status { id: Option<String> },
    Stop { id: String },
    StopAll,
}

fn mapping_entry_json(id: &str, entry: &ActivePortMapping) -> Value {
    let st = entry.viewer.current_state();
    let (state_name, port, connections, reason) = match st {
        PortMappingState::Authorizing => ("authorizing", entry.viewer.bound_local_port(), 0, None),
        PortMappingState::Listening { port, connections } => ("listening", port, connections, None),
        PortMappingState::TargetFailed { port, reason } => (
            "targetFailed",
            port,
            entry.viewer.active_connections(),
            Some(reason),
        ),
        PortMappingState::Failed(reason) => ("failed", 0, 0, Some(reason)),
        PortMappingState::Stopped => ("stopped", 0, 0, None),
    };
    json!({
        "id": id,
        "state": state_name,
        "boundPort": port,
        "connections": connections,
        "targetHost": entry.target_host,
        "targetPort": entry.target_port,
        "reason": reason,
    })
}

pub fn execute_port_mapping_command(runtime: &tokio::runtime::Runtime, cmd_json: &str) -> String {
    let cmd: PortMappingCmd = match serde_json::from_str(cmd_json) {
        Ok(c) => c,
        Err(err) => {
            return json!({ "ok": false, "error": format!("映射命令格式无效：{err}") }).to_string();
        }
    };
    match cmd {
        PortMappingCmd::Start(request) => {
            let PortMappingStart {
                traffic,
                id,
                host,
                port,
                code,
                target_host,
                target_port,
                local_port,
                device_id,
                relay_endpoint,
                relay_access_key,
                relay_device_id,
                relay_strategy,
                relay_pinned_cert,
                relay_cert_sha256,
            } = *request;
            let target = match PortMappingTarget::new(&target_host, target_port) {
                Ok(t) => t,
                Err(err) => return json!({ "ok": false, "error": err.to_string() }).to_string(),
            };
            let dev_uuid = device_id
                .as_deref()
                .and_then(|s| Uuid::parse_str(s.trim()).ok());

            match parse_account_address(&host) {
                Ok(Some(nid)) => {
                    let pending = Mutex::new(None);
                    let route = match runtime.block_on(account_viewer::mapping(
                        nid,
                        traffic.as_ref(),
                        &pending,
                    )) {
                        Ok(route) => Arc::new(route),
                        Err(err) => {
                            if let Some(quote) = pending.into_inner().unwrap() {
                                return json!({"ok":false,"traffic":quote}).to_string();
                            }
                            return json!({ "ok": false, "error": err.to_string() }).to_string();
                        }
                    };
                    let _guard = runtime.enter();
                    let mapping = PortMappingViewerConfig {
                        remote_host: route.endpoint.ip().to_string(),
                        remote_port: route.endpoint.port(),
                        key: route.credential.key.clone(),
                        target: target.clone(),
                        local_port,
                        device_id: dev_uuid,
                        on_state: None,
                    };
                    let viewer = if route.proxied_direct() {
                        PortMappingViewer::start_device(
                            mapping,
                            Some((route.credential.id, route.credential.scope)),
                        )
                    } else {
                        PortMappingViewer::start_trusted(
                            mapping,
                            route.credential.id,
                            route.credential.scope,
                        )
                    };
                    let mut mappings = MAPPINGS.lock().unwrap();
                    let rule_id = id.clone();
                    let watch_route = route.clone();
                    let watch = runtime.spawn(async move {
                        watch_route.invalidated().await;
                        let mut mappings = MAPPINGS.lock().unwrap();
                        if mappings
                            .get(&rule_id)
                            .and_then(|entry| entry.account_route.as_ref())
                            .is_some_and(|owner| Arc::ptr_eq(owner, &watch_route))
                        {
                            mappings.remove(&rule_id);
                        }
                    });
                    let active = ActivePortMapping {
                        target_host: target.host().to_string(),
                        target_port: target.port(),
                        viewer,
                        relay_bridge: None,
                        account_route: Some(route),
                        account_watch: Some(watch),
                    };
                    let snapshot = mapping_entry_json(&id, &active);
                    mappings.insert(id, active);
                    return json!({ "ok": true, "mapping": snapshot }).to_string();
                }
                Ok(None) => {}
                Err(err) => return json!({ "ok": false, "error": err.to_string() }).to_string(),
            }
            let Ok(key) = PairingKey::parse(&code) else {
                return json!({ "ok": false, "error": "配对码无效" }).to_string();
            };

            // Stop any prior mapping with the same rule ID before re-creating.
            MAPPINGS.lock().unwrap().remove(&id);

            let strategy = relay_strategy.unwrap_or(RelayConnectionStrategy::Direct);
            let trimmed_host = host.trim().to_string();

            let mut dial_host = trimmed_host.clone();
            let mut dial_port = port;
            let mut relay_bridge: Option<Arc<RelayViewerBridge>> = None;

            if strategy == RelayConnectionStrategy::Relay || trimmed_host.is_empty() {
                let Some(ep_str) = relay_endpoint.as_deref().filter(|s| !s.trim().is_empty())
                else {
                    return json!({ "ok": false, "error": "缺少中继节点地址" }).to_string();
                };
                let Ok(ep) = RelayEndpoint::parse(ep_str) else {
                    return json!({ "ok": false, "error": "中继节点地址无效" }).to_string();
                };
                let Some(ak) = relay_access_key
                    .as_deref()
                    .and_then(|s| relay::parse_access_key(s).ok())
                else {
                    return json!({ "ok": false, "error": "缺少有效的中继接入密钥" }).to_string();
                };
                let Some(rdev) = relay_device_id
                    .as_deref()
                    .and_then(|s| Uuid::parse_str(s.trim()).ok())
                else {
                    return json!({ "ok": false, "error": "缺少目标设备中继标识" }).to_string();
                };
                let trust = match crate::configured_relay_trust(
                    relay_pinned_cert.as_deref(),
                    relay_cert_sha256.as_deref(),
                ) {
                    Ok(trust) => trust,
                    Err(err) => {
                        return json!({ "ok": false, "error": err.to_string() }).to_string();
                    }
                };

                let rb_res = if tokio::runtime::Handle::try_current().is_ok() {
                    std::thread::scope(|s| {
                        s.spawn(|| {
                            runtime.block_on(RelayViewerBridge::start(RelayViewerConfig {
                                endpoint: ep,
                                credential: RelayCredential::AccessKey(ak),
                                device_id: rdev,
                                trust,
                                udp_enabled: false,
                                peer_assist: RelayPeerAssistMode::Off,
                                on_peer_path: None,
                            }))
                        })
                        .join()
                        .expect("relay mapping bridge")
                    })
                } else {
                    runtime.block_on(RelayViewerBridge::start(RelayViewerConfig {
                        endpoint: ep,
                        credential: RelayCredential::AccessKey(ak),
                        device_id: rdev,
                        trust,
                        udp_enabled: false,
                        peer_assist: RelayPeerAssistMode::Off,
                        on_peer_path: None,
                    }))
                };
                match rb_res {
                    Ok(rb) => {
                        let arc_rb = Arc::new(rb);
                        dial_host = "127.0.0.1".into();
                        dial_port = arc_rb.local_port();
                        relay_bridge = Some(arc_rb);
                    }
                    Err(err) => {
                        return json!({ "ok": false, "error": err.to_string() }).to_string();
                    }
                }
            }

            let _guard = runtime.enter();
            let mapping = PortMappingViewerConfig {
                remote_host: dial_host,
                remote_port: dial_port,
                key,
                target: target.clone(),
                local_port,
                device_id: dev_uuid,
                on_state: None,
            };
            let viewer = if relay_bridge.is_none()
                && quietdesk_core::outbound_proxy::required(
                    quietdesk_core::outbound_proxy::Scope::Direct,
                ) {
                PortMappingViewer::start_device(mapping, None)
            } else {
                PortMappingViewer::start(mapping)
            };
            let active = ActivePortMapping {
                target_host: target.host().to_string(),
                target_port: target.port(),
                viewer,
                relay_bridge,
                account_route: None,
                account_watch: None,
            };
            let snap = mapping_entry_json(&id, &active);
            MAPPINGS.lock().unwrap().insert(id, active);
            json!({ "ok": true, "mapping": snap }).to_string()
        }
        PortMappingCmd::Status { id } => {
            let guard = MAPPINGS.lock().unwrap();
            if let Some(rule_id) = id {
                match guard.get(&rule_id) {
                    Some(entry) => json!({ "ok": true, "mapping": mapping_entry_json(&rule_id, entry) }).to_string(),
                    None => json!({ "ok": true, "mapping": { "id": rule_id, "state": "stopped", "boundPort": 0, "connections": 0 } }).to_string(),
                }
            } else {
                let list: Vec<Value> = guard
                    .iter()
                    .map(|(k, v)| mapping_entry_json(k, v))
                    .collect();
                json!({ "ok": true, "mappings": list }).to_string()
            }
        }
        PortMappingCmd::Stop { id } => {
            MAPPINGS.lock().unwrap().remove(&id);
            json!({ "ok": true }).to_string()
        }
        PortMappingCmd::StopAll => {
            MAPPINGS.lock().unwrap().clear();
            json!({ "ok": true }).to_string()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mapping_start_keeps_both_relay_pin_encodings() {
        let base = json!({
            "op": "start", "id": "fixture", "host": "127.0.0.1",
            "targetHost": "127.0.0.1", "targetPort": 9191,
        });
        let mut legacy = base.clone();
        legacy["relayPinnedCert"] = json!("fixture-der");
        let PortMappingCmd::Start(legacy) = serde_json::from_value(legacy).unwrap() else {
            panic!("expected a legacy mapping start");
        };
        assert_eq!(legacy.relay_pinned_cert.as_deref(), Some("fixture-der"));
        assert!(legacy.relay_cert_sha256.is_none());

        let mut synced = base;
        let pin = "aa".repeat(32);
        synced["relayCertSHA256"] = json!(pin);
        let PortMappingCmd::Start(synced) = serde_json::from_value(synced).unwrap() else {
            panic!("expected an account relay mapping start");
        };
        assert!(synced.relay_pinned_cert.is_none());
        assert_eq!(synced.relay_cert_sha256.as_deref(), Some(pin.as_str()));
    }
}
