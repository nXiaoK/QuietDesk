//! The workspace owns connection, sharing and update state for the main window.

use super::account::{Account, AccountSlot, DeviceStatus, IdConnect, Membership, Phase, ShareState, Snapshot, unix_time};
use super::account_id_ui::{self, ApprovalAction, ListChange, ListMode, ListName, Lists, Principal, REPORT_REASONS, RosterGroup, RosterKey};
use super::account_lines::{
    self, Browser, Field, LINE_NEXT, LINE_PAGE_STATUS, LINE_PREV, LINE_PUBLIC_MODE, LINE_ROWS, LINE_WEB, TAB_ACCOUNT_LINES, Visibility,
};
use super::account_synced_relay::{self, Reference as RelayReference};
use super::account_ui::*;
use super::localization::{Message as L, english};
use quietdesk_core::account::{DeviceId, SessionId, account_address, parse_account_address};
use serde_json::{Value, json};
use uuid::Uuid;

use super::account_host::ApprovalChoice;
use super::app::{
    ConnectionApproval, HostActivity, HostNotice, Participant, ViewerLaunch, computer_name, network_runtime, serve_host_with_account, start_logging,
};
use super::approved_connections::ApprovedConnections;
use super::canvas::{self, RecordUpdate, WM_CANVAS_CLOSED, WM_CANVAS_OPEN_DISPLAY, WM_CANVAS_RECORDS, WM_CAPS_PREFERENCE, WM_ID_SECRET_REQUIRED};
use super::clipboard;
use super::desktop_session::DesktopLease;
use super::settings::{
    Connection, QUALITY_LIMITS, SavedIdTrust, Settings, TailnetSource, VIEWER_QUALITIES, local_device_id, parse_tailnet_address, protect, unprotect,
};
use super::tailnet::{Panel as TailnetPanel, ViewerTarget};
use super::util::{display_label, from_wide, wide};
use super::webview_host::{WM_WEBVIEW_MESSAGE, WM_WEBVIEW_READY, WebViewHost};
use super::workspace::*;
use super::workspace_style::{DeviceRow, TextTone};
use super::{device_table, displays, inject, qr_dialog, relay_dialog};
use quietdesk_core::display::RemoteDisplayInfo;
use quietdesk_core::host::{HostCommand, HostEvent, HostOptions, ParticipantAction};
use quietdesk_core::invitation::ConnectionInvitation;
use quietdesk_core::keymap::{MacModifierMapping, PcModifierMapping};
use quietdesk_core::messages::{DeviceIdentity, device_display_name};
use quietdesk_core::pairing::PairingKey;
use quietdesk_core::qr::QrMatrix;
use std::cell::{Cell, RefCell};
use std::collections::{HashMap, VecDeque};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc::{UnboundedSender, unbounded_channel};
use tokio::sync::watch;
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::{HDC, ValidateRect};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Controls::{
    DRAWITEMSTRUCT, EM_SETPASSWORDCHAR, EM_SETSEL, LVN_ITEMACTIVATE, LVN_ITEMCHANGED, NMHDR, TASKDIALOG_BUTTON, TASKDIALOG_NOTIFICATIONS, TASKDIALOGCONFIG,
    TDCBF_CANCEL_BUTTON, TDCBF_NO_BUTTON, TDCBF_YES_BUTTON, TDF_ALLOW_DIALOG_CANCELLATION, TDF_CALLBACK_TIMER, TDF_NO_DEFAULT_RADIO_BUTTON, TDM_CLICK_BUTTON,
    TDN_BUTTON_CLICKED, TDN_CREATED, TDN_DESTROYED, TDN_TIMER, TaskDialogIndirect,
};
use windows::Win32::UI::HiDpi::{GetDpiForSystem, GetDpiForWindow};
use windows::Win32::UI::Input::KeyboardAndMouse::{EnableWindow, GetActiveWindow, IsWindowEnabled, SetFocus, VK_RETURN, VK_SPACE};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{HRESULT, PCWSTR, w};

const WM_HOST_NOTICE: u32 = WM_APP + 10;
const WM_UPDATE_EVENT: u32 = WM_APP + 40;
const TIMER_UPDATE_TICK: usize = 1;
const TIMER_TAILNET_TICK: usize = 2;

struct TailnetDraft {
    host: Option<String>,
    source: TailnetSource,
    control_url: Option<String>,
}

impl TailnetDraft {
    fn preference(&self, address: &str) -> (Option<TailnetSource>, Option<&str>) {
        if ViewerTarget::embedded_host(address).is_some_and(|host| self.host.as_deref().is_none_or(|saved| host == saved)) {
            (Some(self.source), self.control_url.as_deref())
        } else {
            (None, None)
        }
    }
}

struct ViewerHistory {
    connection: Connection,
    previous: Option<Connection>,
    confirmed: bool,
    account: Option<(Membership, DeviceId, bool)>,
}

#[derive(Default)]
struct WebViewDirectory {
    scope: Option<(Membership, u64, u64)>,
    id: Uuid,
}

impl WebViewDirectory {
    fn update(&mut self, state: Option<&Snapshot>) -> Option<Uuid> {
        let scope = state.and_then(|state| Some((state.membership()?, state.directory_epoch, state.helper_generation)));
        if scope != self.scope {
            self.scope = scope;
            self.id = Uuid::new_v4();
        }
        self.scope.as_ref().map(|_| self.id)
    }
}

fn directory_target(state: &Snapshot, uuid: Uuid) -> Option<DeviceId> {
    let mut matches = state.devices.iter().filter(|peer| peer.device.uuid == uuid);
    let peer = matches.next()?;
    let nid = peer.device.nid;
    if uuid.is_nil() || uuid == state.device.uuid || peer.local || peer.status != DeviceStatus::Connectable || matches.next().is_some() {
        return None;
    }
    (state.device.nid != u32::from(nid) && state.devices.iter().filter(|other| other.device.nid == nid).count() == 1).then_some(nid)
}

fn take_id_prompt(pending: &Cell<Option<DeviceId>>) -> Option<Value> {
    pending.take().map(|target| json!({"event": "idConnectionRequired", "target": target.grouped()}))
}

#[derive(serde::Serialize)]
struct SharedDisplayChoice {
    id: Option<u32>,
    label: String,
    selected: bool,
}

fn shared_display_choices(displays: &[RemoteDisplayInfo], active: Option<u32>, preference: Option<u32>) -> Vec<SharedDisplayChoice> {
    if displays.is_empty() {
        return Vec::new();
    }
    let follow = preference.is_none() && active.is_none_or(|id| displays.iter().any(|display| display.id == id && display.is_main));
    let mut choices = vec![SharedDisplayChoice { id: None, label: "跟随主显示器".into(), selected: follow }];
    choices.extend(displays.iter().map(|display| SharedDisplayChoice {
        id: Some(display.id),
        label: display_label(display),
        selected: !follow && active.or(preference) == Some(display.id),
    }));
    choices
}

fn record_fingerprint(record: &Connection) -> Option<[u8; 32]> {
    serde_json::to_vec(record).ok().map(|encoded| openssl::sha::sha256(&encoded))
}

#[derive(Default)]
struct WebViewRecords(HashMap<[u8; 32], Uuid>);

impl WebViewRecords {
    fn refresh(&mut self, records: &[Connection]) -> Vec<Option<Uuid>> {
        let mut previous = std::mem::take(&mut self.0);
        records
            .iter()
            .map(|record| {
                let key = record_fingerprint(record)?;
                Some(*self.0.entry(key).or_insert_with(|| previous.remove(&key).unwrap_or_else(Uuid::new_v4)))
            })
            .collect()
    }

    fn resolve(&mut self, records: &[Connection], id: Uuid, consume: bool) -> Option<usize> {
        let key = self.0.iter().find_map(|(key, stored)| (*stored == id).then_some(*key))?;
        if consume {
            self.0.remove(&key);
        }
        let mut matches = records.iter().enumerate().filter(|(_, record)| record_fingerprint(record) == Some(key));
        let (index, _) = matches.next()?;
        matches.next().is_none().then_some(index)
    }
}

fn same_saved_record(first: &Connection, second: &Connection) -> bool {
    first.port == second.port
        && first.address.eq_ignore_ascii_case(&second.address)
        && first.device_id == second.device_id
        && first.tailnet_source == second.tailnet_source
        && first.tailnet_control_url == second.tailnet_control_url
        && first.synced_relay == second.synced_relay
        && (first.code == second.code || first.pairing_key().is_some_and(|key| second.pairing_key().as_ref() == Some(&key)))
}

struct PendingRelayProbe {
    reference: RelayReference,
    results: std::sync::mpsc::Receiver<quietdesk_core::error::Result<quietdesk_core::relay::RelayNodeInspection>>,
}

struct Main {
    window: HWND,
    workspace: Rc<Workspace>,
    settings: Settings,
    selected_record: Cell<Option<usize>>,
    webview_records: RefCell<WebViewRecords>,
    webview_id_prompt: Cell<Option<DeviceId>>,
    adopting_invitation: Cell<bool>,
    draft_tailnet: RefCell<Option<TailnetDraft>>,
    draft_synced_relay: RefCell<Option<RelayReference>>,
    synced_probe: Option<PendingRelayProbe>,
    table_records: RefCell<Vec<usize>>,
    host_code_visible: bool,
    id_code_visible: bool,
    local_identity: Option<DeviceIdentity>,
    viewer_name: Option<String>,
    extension_tools: super::session_tools::ToolView,
    talk_pressed: Option<uuid::Uuid>,
    annotations: std::collections::BTreeMap<uuid::Uuid, super::annotation::Overlay>,
    participants: Vec<Participant>,
    note_offers: std::collections::BTreeMap<Uuid, super::session_notes::Offer>,
    session_status: String,
    host_effects: quietdesk_core::messages::SessionEffectsState,
    displays: Vec<RemoteDisplayInfo>,
    active_display: Option<u32>,
    host_activity: Arc<HostActivity>,
    modal_prompt_open: AtomicBool,
    auto_reconnect: watch::Sender<bool>,
    runtime: tokio::runtime::Handle,
    /// Present while this PC is shared; closing it stops the listener and ends the session.
    sharing: Option<UnboundedSender<HostCommand>>,
    end_lock: Option<Arc<super::session_effects::EndLock>>,
    notices: Arc<Mutex<VecDeque<HostNotice>>>,
    file_grants: Vec<super::file_viewer::IncomingGrant>,
    viewers: Vec<(canvas::ViewerWindow, Option<ViewerHistory>)>,
    updater: super::update::WindowUpdater,
    managed_install: bool,
    machine_result: Option<(super::account::Membership, Value)>,
    tailnet: TailnetPanel,
    account: AccountSlot,
    account_ui: super::account_ui::Ui,
    directory: super::device_directory::Directory,
    directory_member: Option<(super::account::Membership, u64)>,
    webview_directory: RefCell<WebViewDirectory>,
    account_share: ShareState,
}

fn machine_state_label(state: &Value) -> &str {
    match state.as_str() {
        Some("pending") => "等待本机证明",
        Some("proved") => "已证明 · 等待所有者确认",
        Some("bound") => "已绑定",
        Some("detached") => "已解绑",
        Some("revoked") => "已撤销",
        _ => "机器状态不可用",
    }
}

impl Drop for Main {
    fn drop(&mut self) {
        self.account.stop();
    }
}

fn local_addresses() -> Vec<std::net::IpAddr> {
    std::net::UdpSocket::bind("0.0.0.0:0")
        .and_then(|socket| {
            // Choosing the local route does not send a datagram.
            socket.connect("192.0.2.1:9")?;
            socket.local_addr()
        })
        .ok()
        .map(|address| address.ip())
        .filter(|ip| !ip.is_loopback() && !ip.is_unspecified())
        .into_iter()
        .collect()
}

impl Main {
    fn item(&self, id: usize) -> HWND {
        unsafe { GetDlgItem(Some(self.window), id as i32) }.unwrap_or_default()
    }

    fn raw_text(&self, id: usize) -> String {
        let mut buffer = [0u16; 512];
        let length = unsafe { GetWindowTextW(self.item(id), &mut buffer) };
        from_wide(&buffer[..length.max(0) as usize])
    }

    fn text(&self, id: usize) -> String {
        self.raw_text(id).trim().to_string()
    }

    fn set_text(&self, id: usize, text: &str) {
        let _ = unsafe { SetWindowTextW(self.item(id), PCWSTR(wide(text).as_ptr())) };
    }

    fn message(&self, id: usize, message: u32, wparam: usize, lparam: isize) -> isize {
        unsafe { SendMessageW(self.item(id), message, Some(WPARAM(wparam)), Some(LPARAM(lparam))) }.0
    }

    fn alert(&self, text: &str) {
        self.modal_prompt_open.store(true, Ordering::Release);
        unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(text).as_ptr()), w!("QuietDesk"), MB_OK | MB_ICONWARNING) };
        self.modal_prompt_open.store(false, Ordering::Release);
    }

    fn refresh_machine_controls(&self) {
        let status = crate::managed::machine_status();
        let live = status.as_ref();
        let online = |status: &Value| status["machine"]["onlineUntil"].as_i64().is_some_and(|until| until > super::account::unix_time());
        let text = match live {
            Some(status) if status["retired"] == true => "机器身份已撤销或解绑",
            Some(status) if online(status) && status["reportError"].is_object() => "机器租约尚有效 · 最近报告失败",
            Some(status) if online(status) => "已收到机器心跳",
            Some(status) if status["reportError"].is_object() => "机器心跳不可用",
            Some(status) if status["reservation"].is_object() => "已登记本机身份 · 等待确认或心跳",
            Some(status) if status["disabled"] == true => "本机机器身份已停用",
            Some(status) if status["error"].is_object() => "机器身份操作未完成",
            Some(_) => "机器身份未启用",
            None => "等待机器身份状态 · 首次安装可能需要重启 Windows",
        };
        let wake = live
            .and_then(|status| {
                status["wakeSite"].as_str().map(|site| {
                    let issue = status["wakeIssue"].as_str().unwrap_or("本机代发已配置");
                    format!(" · {issue}（{site}）")
                })
            })
            .unwrap_or_default();
        self.set_text(MACHINE_LOCAL, &format!("{text}{wake}"));
        let text = match DesktopLease::acquire().initial_status() {
            Err(wait) => wait.message(),
            Ok(()) if !self.account_share.sharing => "当前用户会话 · 桌面共享未开启",
            Ok(()) if self.settings.allow_control => "当前用户会话 · 桌面可共享 · 键鼠须经连接授权",
            Ok(()) => "当前用户会话 · 桌面可共享 · 键鼠已关闭",
        };
        self.set_text(MACHINE_DESKTOP, &format!("{text} · 强制条件访问和组织桌面数据规则暂不可用"));
        let snapshot = self.account.get().and_then(|account| account.snapshot());
        let member = snapshot.as_ref().and_then(|state| state.membership());
        let supported = snapshot.as_ref().is_some_and(|state| state.server.features.managed_machines);
        let ready = !self.account_ui.dirty && member.is_some() && supported;
        let result = self
            .machine_result
            .as_ref()
            .filter(|(owner, reply)| Some(owner) == member.as_ref() && self.text(MACHINE_ID).parse::<Uuid>().ok().is_some_and(|id| reply["id"] == json!(id)));
        let reserve = live.zip(snapshot.as_ref()).is_some_and(|(status, state)| {
            !status["retired"].as_bool().unwrap_or_default()
                && !status["machine"].is_object()
                && status["server"] == state.server.url
                && status["reservation"]["deviceUUID"] == json!(state.device.uuid)
        });
        let owner_status = if member.is_none() {
            "登录机器所在服务器的所有者账号。".into()
        } else if !supported {
            "当前账号服务器未启用机器登记。".into()
        } else if self.account_ui.dirty {
            "正在处理账号请求…".into()
        } else if let Some((_, reply)) = result {
            let presence = if reply["onlineUntil"].as_i64().is_some_and(|until| until > super::account::unix_time()) {
                "机器在线"
            } else {
                "未收到有效机器心跳"
            };
            format!("{} · {} · 版本 {}", machine_state_label(&reply["state"]), presence, reply["version"])
        } else if let Some(error) = live.and_then(|status| status["error"]["message"].as_str()) {
            error.to_owned()
        } else {
            "提交本机登记，或输入已有机器 UUID 查询。".into()
        };
        self.set_text(MACHINE_OWNER, &owner_status);
        for (id, enabled) in [
            (MACHINE_RESERVE, ready && reserve),
            (MACHINE_DEVICE, member.is_some()),
            (MACHINE_DISABLE, live.is_some_and(|status| status["reservation"].is_object())),
            (MACHINE_LOOKUP, ready),
            (MACHINE_CONFIRM, ready && result.is_some_and(|(_, reply)| reply["state"] == "proved")),
            (MACHINE_REVOKE, ready && result.is_some_and(|(_, reply)| reply["state"] != "revoked")),
        ] {
            let _ = unsafe { EnableWindow(self.item(id), enabled) };
        }
    }

    fn machine_command(&mut self, id: usize) {
        if id == MACHINE_DISABLE {
            if self.confirm_account_action("停用本机机器身份并移除本地凭据？如需永久撤销，请使用所有者账号撤销绑定。") && !crate::managed::disable(self.window)
            {
                self.alert("停用请求未启动。请由本机管理员确认 Windows 授权。");
            }
            return;
        }
        let Some(account) = self.account.get() else { return };
        let Some(state) = account.snapshot() else { return };
        let Some(member) = state.membership() else { return };
        if id == MACHINE_DEVICE {
            let details = wide(&format!("{}\n{}", state.server.url, state.device.uuid));
            self.modal_prompt_open.store(true, Ordering::Release);
            unsafe { MessageBoxW(Some(self.window), PCWSTR(details.as_ptr()), w!("本机账号设备 UUID"), MB_OK | MB_ICONINFORMATION) };
            self.modal_prompt_open.store(false, Ordering::Release);
            return;
        }
        let desktop = DesktopLease::acquire();
        if !state.server.features.managed_machines || self.account_ui.dirty || desktop.initial_status().is_err() {
            return;
        }
        let params = if id == MACHINE_RESERVE {
            let Some(status) = crate::managed::machine_status() else { return };
            if status["server"] != state.server.url || status["reservation"]["deviceUUID"] != json!(state.device.uuid) {
                return self.alert("登记请求与当前服务器或本机设备 UUID 不匹配。");
            }
            status["reservation"].clone()
        } else {
            let Ok(machine) = self.text(MACHINE_ID).parse::<Uuid>() else { return self.alert("请输入机器 UUID。") };
            if id == MACHINE_LOOKUP {
                json!({"action":"inspect","id":machine})
            } else {
                let Some((owner, reply)) = &self.machine_result else { return };
                if owner != &member || reply["id"] != json!(machine) {
                    return self.alert("请先查询此机器。");
                }
                let target = reply["deviceUUID"].as_str().unwrap_or("已解绑");
                let action = if id == MACHINE_CONFIRM { "confirm" } else { "revoke" };
                let prompt = if id == MACHINE_CONFIRM { "确认此机器的证明并建立绑定？" } else { "永久撤销此机器凭据？" };
                if !self.confirm_account_action(&format!("{prompt}\n\n机器 {machine}\n目标设备 {target}\n{}", machine_state_label(&reply["state"]))) {
                    return;
                }
                if desktop.check().is_err() {
                    return;
                }
                json!({"action":action,"id":machine,"version":reply["version"]})
            }
        };
        self.account_ui.begin(account, "account.machines.manage", params, Action::Machine(member));
        self.refresh_machine_controls();
    }

    fn refresh_update_controls(&self) {
        if self.managed_install {
            self.set_text(UPDATE_STATUS, crate::managed::status_text());
            self.refresh_machine_controls();
            return;
        }
        self.set_text(UPDATE_STATUS, &self.updater.status_text);
        self.set_text(UPDATE_ACTION, self.updater.action_button_label(self.host_activity.connected()));
        let enabled = self.updater.config.enabled();
        let can_click_action = enabled && self.updater.state != super::update::UpdaterState::Installing;
        unsafe {
            let _ = EnableWindow(self.item(UPDATE_ACTION), can_click_action);
            let _ = EnableWindow(self.item(AUTO_CHECK_UPDATES), enabled);
            let _ = EnableWindow(self.item(AUTO_INSTALL_UPDATES), enabled);
        }
        self.message(AUTO_CHECK_UPDATES, BM_SETCHECK, usize::from(self.settings.auto_check_updates), 0);
        self.message(AUTO_INSTALL_UPDATES, BM_SETCHECK, usize::from(self.settings.auto_install_updates), 0);
    }

    fn refresh_tailnet_controls(&self) {
        for (source, [status, address_field, copy, login, disable, logout]) in [
            (TailnetSource::Official, [TAILSCALE_STATUS, TAILSCALE_ADDRESS, TAILSCALE_COPY, TAILSCALE_LOGIN, TAILSCALE_DISABLE, TAILSCALE_LOGOUT]),
            (TailnetSource::Custom, [HEADSCALE_STATUS, HEADSCALE_ADDRESS, HEADSCALE_COPY, HEADSCALE_LOGIN, HEADSCALE_DISABLE, HEADSCALE_LOGOUT]),
        ] {
            let address = self.tailnet.address(source);
            self.set_text(status, self.tailnet.status_line(source));
            if self.text(address_field) != address {
                self.set_text(address_field, address);
            }
            for (button, enabled) in [
                (copy, !address.is_empty()),
                (login, self.tailnet.can_login(source)),
                (disable, self.tailnet.can_disable(source)),
                (logout, self.tailnet.can_logout(source)),
            ] {
                let _ = unsafe { EnableWindow(self.item(button), enabled) };
            }
        }
        self.refresh_sharing_tailnet();
    }

    fn refresh_sharing_tailnet(&self) {
        let summary = [TailnetSource::Official, TailnetSource::Custom]
            .into_iter()
            .filter_map(|source| {
                let address = self.tailnet.address(source);
                (!address.is_empty()).then(|| format!("{} · {address}", source.title()))
            })
            .collect::<Vec<_>>()
            .join("\r\n");
        self.set_text(SHARING_TAILNET, &summary);
        self.workspace.show_sharing_tailnet(!summary.is_empty());
    }

    fn set_tailnet_enabled(&mut self, source: TailnetSource, enabled: bool) {
        let saved = match source {
            TailnetSource::Official => &mut self.settings.tailscale_enabled,
            TailnetSource::Custom => &mut self.settings.headscale_enabled,
        };
        if *saved != enabled {
            *saved = enabled;
            self.save();
        }
    }

    fn window_is_minimized_or_hidden(&self) -> bool {
        unsafe { IsIconic(self.window).as_bool() || !IsWindowVisible(self.window).as_bool() }
    }

    fn finish_for_update_restart(&mut self) {
        self.tailnet.share(None);
        self.sharing = None;
        unsafe {
            let _ = KillTimer(Some(self.window), TIMER_UPDATE_TICK);
            let _ = PostMessageW(Some(self.window), WM_CLOSE, WPARAM(0), LPARAM(0));
        }
    }

    fn update_context(&self) -> super::update::WindowUpdateContext {
        super::update::WindowUpdateContext {
            has_host_connection: self.host_activity.connected(),
            viewer_count: self.viewers.len(),
            has_blocking_prompt: self.modal_prompt_open.load(Ordering::Acquire),
            is_sharing_enabled: self.sharing.is_some(),
            window_minimized_or_hidden: self.window_is_minimized_or_hidden(),
        }
    }

    fn trigger_manual_install(&mut self) {
        if self.host_activity.connected() {
            return self.alert("这台电脑正被远程控制。为避免远端失联，请先停止共享或等待会话结束后安装更新。");
        }
        if !self.viewers.is_empty() || !self.settings.auto_install_updates {
            let mut prompt = String::from("QuietDesk 将退出、安装更新并自动重新启动。");
            if !self.viewers.is_empty() {
                prompt.push_str("\n当前打开的远程控制窗口将会断开。");
            }
            if self.sharing.is_some() {
                prompt.push_str("\n重启后会自动恢复本机共享。");
            }
            self.modal_prompt_open.store(true, Ordering::Release);
            let choice =
                unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(&prompt).as_ptr()), w!("安装更新并重新启动"), MB_OKCANCEL | MB_ICONQUESTION) };
            self.modal_prompt_open.store(false, Ordering::Release);
            if choice != IDOK {
                return;
            }
        }
        let mut ctx = self.update_context();
        ctx.window_minimized_or_hidden = false;
        match self.updater.execute_install(false, ctx, &self.host_activity) {
            Ok(true) => self.finish_for_update_restart(),
            Ok(false) => self.refresh_update_controls(),
            Err(err) => {
                self.refresh_update_controls();
                self.alert(&err);
            }
        }
    }

    fn show_update_notes(&mut self) {
        if let Some(url) = self.updater.manual_release_url.clone() {
            if let Err(err) = super::update::open_verified_release_url(&url) {
                self.alert(&err);
            }
            return;
        }
        if let Some(manifest) = self.updater.manifest.clone() {
            let notes = manifest.notes.as_deref().filter(|s| !s.trim().is_empty()).unwrap_or(L::no_update_notes.text());
            let (version, build, published) = (&manifest.version, manifest.build, &manifest.published_at);
            let body = if english() {
                format!(
                    "New version: {version} (Build {build})\nPublished: {published}\n\n{notes}\n\nChoose Yes to open the GitHub release, No to skip this version, or Cancel to close."
                )
            } else {
                format!(
                    "新版本：{version}（Build {build}）\n发布时间：{published}\n\n{notes}\n\n点击“是”在浏览器查看 GitHub Release，“否”跳过此版本自动提醒，“取消”关闭窗口。"
                )
            };
            self.modal_prompt_open.store(true, Ordering::Release);
            let choice =
                unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(&body).as_ptr()), L::update_notes_title.wide(), MB_YESNOCANCEL | MB_ICONINFORMATION) };
            self.modal_prompt_open.store(false, Ordering::Release);
            if choice == IDYES {
                if let Err(err) = super::update::open_verified_release_url(&manifest.release_notes_url) {
                    self.alert(&err);
                }
            } else if choice == IDNO && !self.updater.busy() {
                self.settings.skipped_update_version = Some(manifest.version);
                self.save();
                self.updater.manifest = None;
                self.updater.state = super::update::UpdaterState::Idle;
                let version = &self.updater.config.current_version;
                self.updater.status_text =
                    if english() { format!("Version skipped · Current version {version}") } else { format!("已跳过该版本 · 当前版本 {version}") };
                self.refresh_update_controls();
            }
            return;
        }
        let version = &self.updater.config.current_version;
        let build = self.updater.config.current_build;
        let arch = self.updater.config.arch.map_or("unknown", |a| a.as_str());
        let summary = if english() {
            format!(
                "Current version: {version} (Build {build} · {arch})\nUpdates are verified with an embedded Ed25519 public key and SHA-256.\nWhen automatic installation is enabled, QuietDesk downloads, installs, and restarts only when no remote control session is active. Sharing resumes after restart if it was already on."
            )
        } else {
            format!(
                "当前版本：{version}（Build {build} · {arch}）\n更新校验：内置 Ed25519 公钥验签 + SHA-256 完整性校验\n自动更新规则：开启“非远程控制空闲时自动下载并安装”后，仅在未控制其他电脑且未被其他电脑控制时后台下载、替换并自动重启（原已开启的本机共享会在重启后自动恢复）。"
            )
        };
        self.modal_prompt_open.store(true, Ordering::Release);
        unsafe {
            MessageBoxW(Some(self.window), PCWSTR(wide(&summary).as_ptr()), L::update_notes_title.wide(), MB_OK | MB_ICONINFORMATION);
        }
        self.modal_prompt_open.store(false, Ordering::Release);
    }

    fn tick_updater(&mut self) {
        if self.managed_install {
            if self.workspace.page() == Page::Updates {
                self.refresh_update_controls();
            }
            return;
        }
        let ctx = self.update_context();
        if self.updater.tick(self.window, WM_UPDATE_EVENT, &self.settings, ctx, &self.host_activity) {
            self.finish_for_update_restart();
        } else {
            self.refresh_update_controls();
        }
    }

    fn choose_language(&mut self) {
        let options = [
            TASKDIALOG_BUTTON { nButtonID: 1, pszButtonText: L::system_language.wide() },
            TASKDIALOG_BUTTON { nButtonID: 2, pszButtonText: w!("简体中文") },
            TASKDIALOG_BUTTON { nButtonID: 3, pszButtonText: w!("English") },
        ];
        let apply = [TASKDIALOG_BUTTON { nButtonID: IDOK.0, pszButtonText: L::apply.wide() }];
        let config = TASKDIALOGCONFIG {
            cbSize: size_of::<TASKDIALOGCONFIG>() as u32,
            hwndParent: self.window,
            dwFlags: TDF_ALLOW_DIALOG_CANCELLATION,
            dwCommonButtons: TDCBF_CANCEL_BUTTON,
            pszWindowTitle: L::language_title.wide(),
            pszMainInstruction: L::language_prompt.wide(),
            cButtons: apply.len() as u32,
            pButtons: apply.as_ptr(),
            cRadioButtons: options.len() as u32,
            pRadioButtons: options.as_ptr(),
            nDefaultRadioButton: match self.settings.language.as_str() {
                "zh-CN" => 2,
                "en" => 3,
                _ => 1,
            },
            ..Default::default()
        };
        let mut button = 0;
        let mut option = 0;
        self.modal_prompt_open.store(true, Ordering::Release);
        let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), Some(&mut option), None) };
        self.modal_prompt_open.store(false, Ordering::Release);
        if result.is_err() || button != IDOK.0 {
            return;
        }
        let language = match option {
            2 => "zh-CN",
            3 => "en",
            _ => "",
        };
        if self.settings.language == language {
            return;
        }
        let previous = std::mem::replace(&mut self.settings.language, language.to_owned());
        if let Err(error) = self.settings.save() {
            self.settings.language = previous;
            self.alert(&error.to_string());
            return;
        }
        unsafe { MessageBoxW(Some(self.window), L::language_restart.wide(), L::language_title.wide(), MB_OK | MB_ICONINFORMATION) };
    }

    fn save(&self) {
        if let Err(error) = self.settings.save() {
            self.alert(&error.to_string());
        }
    }

    fn show_displays(&mut self, displays: Vec<RemoteDisplayInfo>, selected: Option<u32>) {
        self.displays = displays;
        self.active_display = selected;
        self.refresh_display_choices();
    }

    fn refresh_display_choices(&self) {
        self.message(SHARED_DISPLAY, CB_RESETCONTENT, 0, 0);
        for (index, choice) in shared_display_choices(&self.displays, self.active_display, self.settings.shared_display).iter().enumerate() {
            self.message(SHARED_DISPLAY, CB_ADDSTRING, 0, wide(&choice.label).as_ptr() as isize);
            if choice.selected {
                self.message(SHARED_DISPLAY, CB_SETCURSEL, index, 0);
            }
        }
    }

    fn refresh_displays(&mut self) {
        match displays::available(self.active_display.or(self.settings.shared_display)) {
            Ok(displays) => self.show_displays(displays, self.active_display),
            Err(error) => {
                self.show_displays(Vec::new(), None);
                self.set_text(HOST_STATUS, &format!("无法读取显示器：{error}"));
            }
        }
    }

    fn select_shared_display(&mut self, selected: Option<u32>) {
        self.refresh_displays();
        if self.displays.is_empty() || selected.is_some_and(|id| !self.displays.iter().any(|display| display.id == id)) {
            return self.alert("所选显示器当前不可用，请重新选择共享显示器。");
        }
        if let Some(sharing) = &self.sharing {
            if sharing.send(HostCommand::SelectDisplay(selected)).is_err() {
                self.alert("共享已结束，无法切换显示器。");
            }
        } else {
            self.settings.shared_display = selected;
            self.save();
            self.refresh_display_choices();
        }
    }

    fn host_key(&mut self) -> Option<PairingKey> {
        if let Some(key) = self.settings.host_code.as_deref().and_then(unprotect).and_then(|code| PairingKey::parse(&code).ok()) {
            return Some(key);
        }
        if self.settings.host_code.is_some() {
            // A stored code that cannot be read is not replaced silently: other machines still hold it.
            self.alert("已保存的配对码无法读取（可能来自其他 Windows 账户）。点“重新生成”可换用新的配对码。");
            return None;
        }
        self.new_host_key()
    }

    fn new_host_key(&mut self) -> Option<PairingKey> {
        let created = PairingKey::generate().and_then(|key| Ok((protect(&key.code())?, key)));
        match created {
            Ok((stored, key)) => {
                self.settings.host_code = Some(stored);
                self.save();
                self.host_code_visible = false;
                self.refresh_host_code();
                Some(key)
            }
            Err(error) => {
                self.alert(&error.to_string());
                None
            }
        }
    }

    fn refresh_recent(&self, selection: Option<&Connection>) {
        self.message(RECENT, LB_RESETCONTENT, 0, 0);
        for connection in self.settings.connections.iter().take(3) {
            self.message(RECENT, LB_ADDSTRING, 0, wide(&device_display_name(&connection.name)).as_ptr() as isize);
        }
        let selected = selection.and_then(|selected| self.settings.connections.iter().position(|connection| same_saved_record(connection, selected)));
        self.selected_record.set(selected);
        self.message(RECENT, LB_SETCURSEL, selected.filter(|index| *index < 3).unwrap_or(usize::MAX), 0);
        self.refresh_device_list();
        self.refresh_device_heading();
        if selected.is_none() && self.workspace.page() == Page::Detail {
            self.workspace.select(Page::Devices);
        }
    }

    fn refresh_device_list(&self) {
        let managing = self.workspace.page() == Page::ManageRecords;
        let query = if managing { String::new() } else { self.text(SEARCH_DEVICES).to_lowercase() };
        let team = if self.workspace.page() == Page::Devices {
            self.account.get().and_then(|account| account.snapshot()).filter(|state| state.membership().is_some())
        } else {
            None
        };
        let total = self.settings.connections.len();
        let limit = if managing || self.workspace.all_records() || !query.is_empty() { total } else { total.min(3) };
        let rows = self
            .settings
            .connections
            .iter()
            .enumerate()
            .filter(|(_, connection)| {
                connection.synced_relay.is_some()
                    || !team
                        .as_ref()
                        .is_some_and(|state| state.devices.iter().any(|device| !device.local && device.matches_saved_device_id(connection.device_id)))
            })
            .filter(|(_, connection)| {
                query.is_empty()
                    || device_display_name(&connection.name).to_lowercase().contains(&query)
                    || connection.endpoint_label().to_lowercase().contains(&query)
                    || connection.route_label().to_lowercase().contains(&query)
                    || connection.device_id.is_some_and(|id| id.to_string().contains(&query))
            })
            .take(limit)
            .map(|(index, connection)| (index, device_display_name(&connection.name), connection.endpoint_label(), connection.route_label()))
            .collect::<Vec<_>>();
        let table = self.item(DEVICE_TABLE);
        if let Err(error) = device_table::replace(table, rows.iter().map(|(_, name, endpoint, route)| (name.as_str(), endpoint.as_str(), *route))) {
            log::warn!("could not refresh device table: {error}");
        }
        let selected_row = self.selected().and_then(|index| rows.iter().position(|(row, ..)| *row == index));
        device_table::select(table, selected_row);
        self.table_records.replace(rows.iter().map(|(index, ..)| *index).collect());
        self.workspace.show_devices(rows.len(), total);
        let (count, recent, all) = if english() {
            (format!("{total} saved · {} shown", rows.len()), format!("Recent ({})", total.min(3)), format!("All ({total})"))
        } else {
            (format!("{total} 条本机连接记录 · 显示 {} 条", rows.len()), format!("最近 {} 台", total.min(3)), format!("全部 {total} 台"))
        };
        self.set_text(DEVICES_COUNT, &count);
        self.set_text(RECENT_SCOPE, &recent);
        self.set_text(ALL_SCOPE, &all);
        self.set_record_actions_enabled(selected_row.is_some());
    }

    fn set_record_actions_enabled(&self, enabled: bool) {
        for id in [OPEN_DEVICE, FORGET] {
            let _ = unsafe { EnableWindow(self.item(id), enabled) };
        }
    }

    fn ensure_account(&mut self) -> Option<Account> {
        if let Some(account) = self.account.get() {
            return Some(account);
        }
        let result = self.settings.account_key().map_err(|error| error.to_string()).and_then(|mut key| {
            let result = self
                .account
                .start(key, device_display_name(&computer_name()), self.local_identity.as_ref().map(|device| device.id))
                .map_err(|error| error.message);
            key.fill(0);
            result
        });
        match result {
            Ok(account) => {
                self.set_text(ACCOUNT_SERVER, env!("QUIETDESK_ACCOUNT_SERVER"));
                Some(account)
            }
            Err(error) => {
                self.account_ui.message = error;
                self.set_text(ACCOUNT_STATUS, &self.account_ui.message);
                None
            }
        }
    }

    fn account_selected(&self, list: usize) -> Option<Uuid> {
        let index: usize = self.message(list, LB_GETCURSEL, 0, 0).try_into().ok()?;
        let rows = if list == ACCOUNT_MINE { &self.account_ui.rows } else { &self.account_ui.device_rows };
        rows.get(index).copied()
    }

    fn refresh_account_connect(&self) {
        let wanted = self.account_selected(ACCOUNT_MINE);
        let ready = self
            .account
            .get()
            .and_then(|account| account.snapshot())
            .is_some_and(|state| state.devices.iter().any(|peer| Some(peer.device.uuid) == wanted && peer.status == DeviceStatus::Connectable));
        let _ = unsafe { EnableWindow(self.item(ACCOUNT_CONNECT), ready) };
        let book_ready = self.directory.available() && !self.directory.busy();
        let wake_ready = self.account.get().and_then(|account| account.snapshot()).is_some_and(|state| {
            state.server.features.wake_relay && state.devices.iter().any(|peer| Some(peer.device.uuid) == wanted && peer.managed_machine.is_some())
        });
        let _ = unsafe { EnableWindow(self.item(ACCOUNT_BOOK_EDIT), (book_ready || wake_ready) && wanted.is_some()) };
        let _ = unsafe { EnableWindow(self.item(ACCOUNT_BOOK_GROUPS), book_ready) };
    }

    fn refresh_account(&mut self) {
        let Some(account) = self.account.get() else {
            self.refresh_id_connect(None);
            return;
        };
        account.foreground(!self.window_is_minimized_or_hidden());
        if self.account_share.sharing {
            let lan = local_addresses();
            if lan != self.account_share.lan {
                self.account_share.lan = lan;
                self.account.share(self.account_share.clone());
            }
        }
        let account_reply = self.account_ui.poll();
        if let Some((Action::IdReport(owner) | Action::Machine(owner), Err(error))) = &account_reply
            && account.snapshot().and_then(|state| state.membership()).as_ref() == Some(owner)
        {
            self.alert(&error.message);
        }
        if let Some((Action::Wake(target, _), Err(error))) = &account_reply
            && target.current(&account)
        {
            self.alert(&error.message);
        }
        if let Some((Action::Team { owner, epoch, .. } | Action::TeamRegister(owner, epoch), Err(error))) = &account_reply
            && account.snapshot().is_some_and(|state| state.directory_epoch == *epoch && state.membership().as_ref() == Some(owner))
        {
            self.alert(&error.message);
        }
        if let Some((action, Ok(reply))) = account_reply {
            match action {
                Action::Update | Action::IdSetting => {}
                Action::Team { owner, epoch, organization } => {
                    self.show_team_directory(account.clone(), owner, epoch, organization, reply);
                }
                Action::TeamRegister(owner, epoch) => {
                    if account.snapshot().is_some_and(|state| state.directory_epoch == epoch && state.membership().as_ref() == Some(&owner)) {
                        self.alert("本机已加入团队目录。共享桌面时，团队连接仍需本机批准。");
                    }
                }
                Action::Wake(target, action) => {
                    if target.current(&account) {
                        self.modal_prompt_open.store(true, Ordering::Release);
                        let choice = target.show(self.window, &reply, action);
                        self.modal_prompt_open.store(false, Ordering::Release);
                        if let Some((action, params)) = choice {
                            target.request(&mut self.account_ui, account.clone(), action, params);
                        }
                    }
                }
                Action::Machine(owner) => {
                    if account.snapshot().and_then(|state| state.membership()).as_ref() == Some(&owner) {
                        if let Some(id) = reply["id"].as_str() {
                            self.set_text(MACHINE_ID, id);
                        }
                        self.machine_result = Some((owner, reply));
                    }
                    self.refresh_machine_controls();
                }
                Action::IdLists { owner, updated } => {
                    if account.snapshot().and_then(|state| state.membership()).as_ref() == Some(&owner) {
                        match serde_json::from_value::<Lists>(reply) {
                            Ok(lists) => {
                                self.account_ui.id_lists = Some((owner, lists));
                                if updated {
                                    self.account_ui.id_message = "名单已更新".into();
                                }
                            }
                            Err(_) => self.account_ui.id_message = "无法读取账号内核返回的名单".into(),
                        }
                    }
                }
                Action::IdReport(owner) => {
                    if account.snapshot().and_then(|state| state.membership()).as_ref() == Some(&owner) {
                        self.account_ui.id_message = "举报已提交".into();
                        self.alert("举报已提交。");
                    }
                }
                Action::Probe(url) => {
                    self.account_ui.pin = reply["fingerprint"].as_str().filter(|_| reply["needsPin"] == true).map(|fingerprint| (url, fingerprint.to_owned()));
                    self.account_ui.message = if self.account_ui.pin.is_some() {
                        "请与管理员核对指纹，再选择「确认指纹」。".into()
                    } else {
                        "账号服务器已验证。".into()
                    };
                }
                Action::Enrollment => {
                    if let Some(link) = reply["link"].as_str() {
                        match QrMatrix::encode_bytes(link.as_bytes()) {
                            Ok(matrix) => {
                                let seconds = reply["expiresAt"].as_i64().unwrap_or_else(unix_time).saturating_sub(unix_time());
                                qr_dialog::show_modal(
                                    self.window,
                                    vec![qr_dialog::QrEndpointOption {
                                        label: format!("添加设备 · 登录链接有效期 {} 秒", seconds.max(0)),
                                        text: link.to_owned(),
                                        matrix,
                                    }],
                                );
                            }
                            Err(error) => self.alert(&error.to_string()),
                        }
                    }
                }
                Action::Lookup(code) => {
                    let device = &reply["device"];
                    if let Some(name) = device["name"].as_str() {
                        let details = format!(
                            "将{}加入本账号吗？\n平台：{}\n型号：{}\n来源地址：{}",
                            name,
                            device["platform"].as_str().unwrap_or("未知"),
                            device["model"].as_str().unwrap_or(""),
                            device["ip"].as_str().unwrap_or("未知")
                        );
                        let approve = self.confirm_account_action(&details);
                        self.account_ui.begin(account.clone(), "account.enroll.approve", json!({"userCode":code, "approve":approve}), Action::Update);
                    }
                }
                Action::LineLogin(login) => self.account_ui.line_login = Some(login),
                Action::Web | Action::LineWeb(_) => {
                    if let Some(url) = reply["url"].as_str()
                        && let Some(snapshot) = account.snapshot()
                        && !matches!(action, Action::LineWeb(ref owner) if snapshot.membership().as_ref() != Some(owner))
                    {
                        let base = if snapshot.server.web_url.is_empty() { &snapshot.server.url } else { &snapshot.server.web_url };
                        if let Err(error) = super::tailnet::open_auth(url, base) {
                            self.alert(&error);
                        }
                    }
                }
            }
        }
        let Some(state) = account.snapshot() else {
            let error = account.error().unwrap_or_else(|| "正在启动账号辅助程序…".into());
            self.set_text(ACCOUNT_STATUS, &error);
            self.refresh_id_connect(None);
            return;
        };
        let member = state.membership();
        if self.machine_result.as_ref().is_some_and(|(owner, _)| Some(owner) != member.as_ref()) {
            self.machine_result = None;
            self.set_text(MACHINE_ID, "");
        }
        let signed_in = member.is_some();
        self.workspace.show_account(signed_in);
        self.refresh_account_lines(&state, account.error().as_deref());
        self.refresh_id_connect(Some(&state));
        let configured = !state.server.url.is_empty();
        if self.settings.account_configured != configured {
            self.settings.account_configured = configured;
            self.save();
        }
        if !signed_in && self.account_share.sharing && self.settings.host_code.is_none() {
            self.toggle_sharing();
        }
        let revision = Some((state.device.uuid, state.rev));
        let directory_member = member.clone().map(|member| (member, state.directory_epoch));
        let scope_changed = self.directory_member != directory_member;
        self.directory_member = directory_member.clone();
        let book_changed = self.directory.reconcile(&account, directory_member.filter(|_| state.server.features.address_book), state.server.reachable);
        if scope_changed || book_changed || self.account_ui.revision != revision {
            let first_snapshot = self.account_ui.revision.is_none();
            self.account_ui.revision = revision;
            self.refresh_host_code();
            if configured && (first_snapshot || self.text(ACCOUNT_SERVER).is_empty()) {
                self.set_text(ACCOUNT_SERVER, &state.server.url);
            }
            for (list, omit_self) in [(ACCOUNT_MINE, true), (ACCOUNT_DEVICES, false)] {
                let selected = if scope_changed { None } else { self.account_selected(list) };
                self.message(list, LB_RESETCONTENT, 0, 0);
                let mut rows = Vec::new();
                let mut drawn = Vec::new();
                if signed_in {
                    let mut peers = state.devices.iter().filter(|peer| !omit_self || !peer.local).collect::<Vec<_>>();
                    if omit_self {
                        peers.sort_by_key(|peer| self.directory.value("personal", peer.device.uuid)["pinned"] != true);
                    }
                    for peer in peers {
                        let offline = if peer.status == DeviceStatus::Offline && peer.last_seen > 0 {
                            format!(" · 最后在线于 {} 分钟前", unix_time().saturating_sub(peer.last_seen).max(0) / 60)
                        } else {
                            String::new()
                        };
                        let record = self.settings.connections.iter().find(|record| peer.matches_saved_device_id(record.device_id));
                        let alias = self.directory.value("personal", peer.device.uuid)["alias"].as_str().filter(|text| !text.is_empty());
                        let details = if omit_self { self.directory.details("personal", peer.device.uuid) } else { String::new() };
                        let managed = peer
                            .managed_machine
                            .as_ref()
                            .filter(|_| omit_self)
                            .map(|machine| self.directory.details("machine", machine.id))
                            .unwrap_or_default();
                        let label = format!(
                            "{} · {} · {} · {}{}{}{}{}",
                            if omit_self { alias.unwrap_or(&peer.device.name) } else { &peer.device.name },
                            peer.device.platform,
                            peer.device.nid.grouped(),
                            peer.status.label(),
                            offline,
                            if record.is_some() { " · 已有连接记录" } else { "" },
                            if details.is_empty() { String::new() } else { format!(" · {details}") },
                            if managed.is_empty() { String::new() } else { format!(" · 受管机器 {managed}") }
                        );
                        self.message(list, LB_ADDSTRING, 0, wide(&label).as_ptr() as isize);
                        rows.push(peer.device.uuid);
                        let name = if omit_self { alias.unwrap_or(&peer.device.name) } else { &peer.device.name };
                        let after_status = label[name.len()..].split_once(&format!(" · {}", peer.status.label())).map_or("", |(_, rest)| rest);
                        drawn.push(DeviceRow {
                            name: name.into(),
                            detail: format!("{} · {}{after_status}", peer.device.platform, peer.device.nid.grouped()),
                            status: peer.status.label().into(),
                            tone: match peer.status {
                                DeviceStatus::Connectable => Some(TextTone::Emerald),
                                DeviceStatus::Offline => None,
                                _ => Some(TextTone::Amber),
                            },
                            local: peer.local,
                            handheld: ["ios", "android"].contains(&peer.device.platform.to_ascii_lowercase().as_str()),
                        });
                    }
                }
                let row = selected.and_then(|selected| rows.iter().position(|id| *id == selected));
                self.workspace.set_account_rows(list, drawn);
                self.message(list, LB_SETCURSEL, row.unwrap_or(usize::MAX), 0);
                if omit_self {
                    self.account_ui.rows = rows;
                } else {
                    self.account_ui.device_rows = rows;
                }
            }
            self.refresh_device_list();
        }
        self.message(ACCOUNT_DIRECT, BM_SETCHECK, usize::from(state.settings.account_direct), 0);
        self.message(ACCOUNT_CONFIRM_DIRECT, BM_SETCHECK, usize::from(state.settings.confirm_account_direct), 0);
        let title = if let Some(profile) = &state.account {
            format!("{}（{}） · {} · 设备 ID {}", profile.name, profile.username, state.device.name, state.device.nid)
        } else if state.phase == Phase::Suspended {
            "账号已停用".into()
        } else if !state.server.name.is_empty() {
            format!("{} · {}", state.server.name, state.server.url)
        } else {
            "登录后可直接连接同一账号下已开启共享的设备。".into()
        };
        let helper_error = account.error();
        let network_error = (configured && !state.server.reachable).then_some("无法连接账号服务，已登录的设备仍可互连。");
        let details = helper_error
            .as_deref()
            .or_else(|| (!self.account_ui.message.is_empty()).then_some(self.account_ui.message.as_str()))
            .or_else(|| state.login.error.as_ref().map(|error| error.message.as_str()))
            .or_else(|| {
                state.notices.as_deref().unwrap_or_default().iter().rev().find(|notice| notice.kind == "deviceApproval").map(|notice| notice.text.as_str())
            })
            .or(network_error)
            .map_or_else(
                || {
                    state
                        .lines
                        .iter()
                        .find(|line| line.id == "platform")
                        .map(|line| if line.message.is_empty() { format!("{} · {}", line.name, line.state) } else { line.message.clone() })
                        .unwrap_or_default()
                },
                str::to_owned,
            );
        self.set_text(ACCOUNT_STATUS, &format!("{title}\n{details}"));
        let fingerprint = self.account_ui.pin.as_ref().map_or("如服务器使用自签证书，指纹会显示在这里。", |(_, fingerprint)| fingerprint);
        self.set_text(ACCOUNT_FINGERPRINT, fingerprint);
        let code = if state.login.stage == "deviceCode" {
            format!("设备码 {} · 剩余 {} 秒\n请在已登录的账号页面输入设备码。", state.login.code, state.login.expiry.saturating_sub(unix_time()).max(0))
        } else if !state.login.message.is_empty() && state.login.expiry > 0 {
            format!("{} · 剩余 {} 秒", state.login.message, state.login.expiry.saturating_sub(unix_time()).max(0))
        } else {
            state.login.message.clone()
        };
        self.set_text(ACCOUNT_CODE_STATUS, &code);
        for id in [
            ACCOUNT_PROBE,
            ACCOUNT_LOGIN,
            ACCOUNT_LINK_LOGIN,
            ACCOUNT_CODE_LOGIN,
            ACCOUNT_RENAME,
            ACCOUNT_REMOVE,
            ACCOUNT_ENROLL,
            ACCOUNT_LOOKUP,
            ACCOUNT_WEB,
            ACCOUNT_LOGOUT,
            ACCOUNT_DIRECT,
            ACCOUNT_CONFIRM_DIRECT,
        ] {
            let _ = unsafe { EnableWindow(self.item(id), !self.account_ui.dirty) };
        }
        let _ = unsafe { EnableWindow(self.item(ACCOUNT_PIN), self.account_ui.pin.is_some() && !self.account_ui.dirty) };
        let _ = unsafe { EnableWindow(self.item(ACCOUNT_REGISTER), !state.server.web_url.is_empty() && state.server.registration != "closed") };
        self.set_text(
            ACCOUNT_MAIL_STATUS,
            if state.server.reachable && state.server.features.mail_configured == Some(false) {
                "邮件服务未配置，无法发送验证码或重置邮件。"
            } else {
                ""
            },
        );
        self.set_text(ACCOUNT_RESET, if state.login.web_url.is_empty() { "忘记密码" } else { "开启两步验证" });
        let _ = unsafe { EnableWindow(self.item(ACCOUNT_RESET), !state.login.web_url.is_empty() || !state.server.web_url.is_empty()) };
        let notes = super::session_notes::Scope::from(&state).is_some();
        let _ = unsafe { EnableWindow(self.item(ACCOUNT_NOTES), notes) };
        self.refresh_account_connect();
    }

    fn refresh_account_lines(&mut self, state: &Snapshot, helper_error: Option<&str>) {
        if let Some(login) = self.account_ui.line_login.take() {
            match login.browser(state) {
                Browser::Waiting => self.account_ui.line_login = Some(login),
                Browser::Open { address, control_url } => {
                    if let Err(error) = super::tailnet::open_auth(address, control_url) {
                        self.account_ui.message = error;
                    }
                }
                Browser::Done => {}
            }
        }
        if self.workspace.page() != Page::AccountLines {
            return;
        }
        let (mode_options, mode_selected, mode_editable) = account_lines::public_mode_options(state);
        if self.account_ui.public_mode_options != mode_options {
            self.message(LINE_PUBLIC_MODE, CB_RESETCONTENT, 0, 0);
            for opt in &mode_options {
                self.message(LINE_PUBLIC_MODE, CB_ADDSTRING, 0, wide(&opt.label).as_ptr() as isize);
            }
            self.account_ui.public_mode_options = mode_options;
        }
        if !self.account_ui.public_mode_options.is_empty() && self.message(LINE_PUBLIC_MODE, CB_GETCURSEL, 0, 0) != mode_selected as isize {
            self.message(LINE_PUBLIC_MODE, CB_SETCURSEL, mode_selected, 0);
        }
        let page_count = state.lines.len().div_ceil(LINE_ROWS).max(1);
        if self.account_ui.line_page >= page_count {
            self.account_ui.line_page = page_count - 1;
        }
        let start = self.account_ui.line_page * LINE_ROWS;
        let visible_lines = state.lines.get(start..).unwrap_or(&[]);
        let manual = self.settings.headscale_enabled.then(|| super::tailnet::normalized_control_url(&self.settings.headscale_control_url).ok()).flatten();
        let mut visibility = [Visibility::default(); LINE_ROWS];
        self.account_ui.line_rows.clear();
        for (row, (line, visibility)) in visible_lines.iter().zip(&mut visibility).enumerate() {
            self.account_ui.line_rows.push(line.id.clone());
            *visibility = account_lines::visibility(line, state);
            let id = |field| account_lines::control(row, field);
            self.set_text(id(Field::Name), &account_lines::title(line));
            self.set_text(id(Field::Status), &account_lines::status(line));
            self.set_text(id(Field::Detail), &account_lines::detail(line, state, manual.as_deref()));
            self.message(id(Field::Toggle), BM_SETCHECK, usize::from(line.enabled), 0);
            let available = !self.account_ui.dirty;
            let waiting = self.account_ui.line_login.as_ref().is_some_and(|pending| pending.line == line.id);
            unsafe {
                let _ = EnableWindow(self.item(id(Field::Toggle)), available);
                let _ = EnableWindow(self.item(id(Field::Login)), available && !waiting);
                let _ = EnableWindow(self.item(id(Field::Dismiss)), available);
            }
        }
        let paging = state.lines.len() > LINE_ROWS;
        self.workspace.show_account_lines(visibility);
        self.workspace.show_account_lines_controls(!self.account_ui.public_mode_options.is_empty(), paging);
        unsafe {
            let _ = EnableWindow(self.item(LINE_WEB), !self.account_ui.dirty);
            let _ = EnableWindow(self.item(LINE_PUBLIC_MODE), !self.account_ui.dirty && mode_editable);
            let _ = EnableWindow(self.item(LINE_PREV), self.account_ui.line_page > 0);
            let _ = EnableWindow(self.item(LINE_NEXT), self.account_ui.line_page + 1 < page_count);
        }
        let paging_status =
            if paging { format!("第 {}/{page_count} 页 · 共 {} 条线路", self.account_ui.line_page + 1, state.lines.len()) } else { String::new() };
        let message = helper_error.unwrap_or_else(|| {
            if !self.account_ui.message.is_empty() {
                &self.account_ui.message
            } else if state.lines.is_empty() {
                "暂无账号线路"
            } else {
                &paging_status
            }
        });
        self.set_text(LINE_PAGE_STATUS, message);
    }

    fn line_command(&mut self, id: usize) {
        if self.workspace.page() != Page::AccountLines {
            return;
        }
        if id == LINE_PREV {
            if self.account_ui.line_page > 0 {
                self.account_ui.line_page -= 1;
                self.refresh_account();
            }
            return;
        }
        if id == LINE_NEXT {
            self.account_ui.line_page += 1;
            self.refresh_account();
            return;
        }
        if self.account_ui.dirty {
            return;
        }
        let Some(account) = self.account.get() else { return };
        let Some(state) = account.snapshot() else { return };
        let Some(owner) = state.membership() else { return };
        let (operation, params, action) = if id == LINE_WEB {
            ("account.webLink", json!({}), Action::LineWeb(owner))
        } else if id == LINE_PUBLIC_MODE {
            let index = self.message(LINE_PUBLIC_MODE, CB_GETCURSEL, 0, 0);
            let Ok(index) = usize::try_from(index) else { return };
            let Some(choice) = self.account_ui.public_mode_options.get(index) else { return };
            ("account.publicNetwork.set", json!({"mode": choice.mode, "fixedNodeID": choice.fixed_node_id}), Action::Update)
        } else {
            let Some((row, field)) = account_lines::command(id) else { return };
            let Some(line_id) = self.account_ui.line_rows.get(row) else { return };
            let Some(line) = state.lines.iter().find(|line| &line.id == line_id) else { return };
            match field {
                Field::Toggle => ("account.line.setEnabled", json!({"line":line.id,"enabled":self.message(id, BM_GETCHECK, 0, 0) == 1}), Action::Update),
                Field::Copy => {
                    if !line.ip.is_empty()
                        && let Err(error) = clipboard::set_text(&line.ip)
                    {
                        self.alert(&error.to_string());
                    }
                    return;
                }
                Field::Login if account_lines::eligible_for_browser(line) => {
                    ("account.line.login", json!({"line":line.id}), Action::LineLogin(account_lines::Login::new(owner, line)))
                }
                Field::Dismiss => {
                    let Some(notice) = account_lines::notice(line, &state) else { return };
                    ("account.notices.dismiss", json!({"id":notice.id}), Action::Update)
                }
                _ => return,
            }
        };
        self.account_ui.begin(account, operation, params, action);
        self.refresh_account();
    }

    fn refresh_id_connect(&mut self, state: Option<&super::account::Snapshot>) {
        let signed_in = state.is_some_and(|state| state.phase == Phase::LoggedIn);
        unsafe {
            let _ = EnableWindow(self.item(ID_OPEN), signed_in);
        }
        if !signed_in {
            self.id_code_visible = false;
            self.account_ui.id_lists = None;
            self.account_ui.id_rows.clear();
            self.message(ID_ROSTER, LB_RESETCONTENT, 0, 0);
            self.set_text(ID_LIST_PRINCIPAL, "");
            self.set_text(ID_LIST_LABEL, "");
            self.account_ui.id_message.clear();
            for id in [ID_SECRET, ID_FIXED, ID_HOST_NID, ID_HOST_CODE] {
                self.set_text(id, "");
            }
            return;
        }
        let Some(state) = state else { return };
        let Some(id) = state.id_connect.as_ref() else {
            self.set_text(ID_HOST_STATUS, "账号内核暂未提供设备 ID 设置");
            self.workspace.hide_id_security();
            for control in [
                ID_COPY_NID,
                ID_TOGGLE_CODE,
                ID_COPY_CODE,
                ID_REFRESH,
                ID_PERMISSION,
                ID_VERIFY,
                ID_STYLE,
                ID_ROTATE,
                ID_SET_FIXED,
                ID_CLEAR_FIXED,
                ID_LOCK_AFTER,
                ID_MANAGE_LISTS,
                ID_POLICY_INFO,
            ] {
                unsafe {
                    let _ = EnableWindow(self.item(control), false);
                }
            }
            return;
        };
        let nid = DeviceId::parse(&state.device.nid.to_string()).ok();
        self.set_text(ID_HOST_NID, &nid.map_or_else(String::new, DeviceId::grouped));
        self.set_text(
            ID_HOST_CODE,
            if id.code.is_empty() {
                "—"
            } else if self.id_code_visible {
                &id.code
            } else {
                "••••••"
            },
        );
        self.set_text(ID_TOGGLE_CODE, if self.id_code_visible { "隐藏" } else { "显示" });
        let seconds = id.locked_until.saturating_sub(unix_time());
        let reason = if !id.available {
            id.reason.clone()
        } else if seconds > 0 {
            format!("已锁定 · {} 分 {} 秒后可重试", seconds / 60, seconds % 60)
        } else {
            String::new()
        };
        let policy_notice = state.notices.as_deref().unwrap_or_default().iter().rev().find(|notice| notice.kind == "idPolicy");
        let status = if !self.account_ui.id_message.is_empty() {
            self.account_ui.id_message.as_str()
        } else if !reason.is_empty() {
            &reason
        } else {
            policy_notice.map_or("", |notice| notice.text.as_str())
        };
        self.set_text(ID_HOST_STATUS, status);
        let fixed = if id.has_password { "已设置固定密码" } else { "固定密码未设置" };
        let fixed_status = id.min_fixed_password.map_or_else(|| fixed.to_owned(), |length| format!("{fixed} · 至少 {length} 位"));
        self.set_text(ID_FIXED_STATUS, &fixed_status);
        let can_set_fixed = id.allows_fixed_password.unwrap_or(true);
        for ((control, field, choices), selected) in ID_CHOICES.iter().zip([&id.permission, &id.verify, &id.code_style, &id.rotate]) {
            if *control != ID_PERMISSION {
                for (index, (value, _)) in choices.iter().enumerate() {
                    self.message(*control, CB_SETITEMDATA, index, isize::from(id.restriction(field, value).is_some()));
                }
            }
            let selection = choices.iter().position(|(key, _)| key == selected).unwrap_or(usize::MAX);
            self.message(*control, CB_SETCURSEL, selection, 0);
            unsafe {
                let _ = EnableWindow(self.item(*control), !self.account_ui.dirty);
            }
        }
        self.message(ID_LOCK_AFTER, BM_SETCHECK, usize::from(id.lock_after_session), 0);
        for (control, enabled) in [
            (ID_COPY_NID, nid.is_some()),
            (ID_TOGGLE_CODE, !id.code.is_empty()),
            (ID_COPY_CODE, !id.code.is_empty()),
            (ID_REFRESH, !self.account_ui.dirty),
            (ID_FIXED, can_set_fixed && !self.account_ui.dirty),
            (ID_SET_FIXED, can_set_fixed && !self.account_ui.dirty),
            (ID_CLEAR_FIXED, id.has_password && !self.account_ui.dirty),
            (ID_LOCK_AFTER, !self.account_ui.dirty),
            (ID_MANAGE_LISTS, id.list_mode.is_some() && !self.account_ui.dirty),
            (ID_POLICY_INFO, policy_notice.is_some() || !id.restrictions.is_empty() || id.min_fixed_password.is_some_and(|length| length > 8)),
        ] {
            unsafe {
                let _ = EnableWindow(self.item(control), enabled);
            }
        }
        if id.list_mode.is_none() {
            self.workspace.hide_id_security();
        }
        self.refresh_id_roster(state, id);
    }

    fn show_id_policy(&self) {
        let Some(state) = self.account.get().and_then(|account| account.snapshot()) else { return };
        let Some(id) = state.id_connect.as_ref() else { return };
        let mut messages = Vec::new();
        if let Some(notice) = state.notices.as_deref().unwrap_or_default().iter().rev().find(|notice| notice.kind == "idPolicy") {
            messages.push(notice.text.clone());
        }
        if let Some(length) = id.min_fixed_password {
            messages.push(format!("固定密码至少 {length} 位。"));
        }
        for rule in &id.restrictions {
            if let Some((_, _, values)) = ID_CHOICES.iter().find(|(_, field, _)| *field == rule.field)
                && let Some((_, label)) = values.iter().find(|(value, _)| *value == rule.value)
            {
                messages.push(format!("{label} · {}", rule.reason));
            }
        }
        if !messages.is_empty() {
            self.alert(&messages.join("\n"));
        }
    }

    fn roster_group(&self) -> RosterGroup {
        RosterGroup::from_index(self.message(ID_ROSTER_GROUP, CB_GETCURSEL, 0, 0))
    }

    fn refresh_id_roster(&mut self, state: &Snapshot, id: &IdConnect) {
        if self.workspace.page() != Page::IdSecurity {
            return;
        }
        let owner = state.membership();
        if self.account_ui.id_lists.as_ref().map(|(owner, _)| owner) != owner.as_ref() {
            self.account_ui.id_lists = None;
        }
        let lists = self.account_ui.id_lists.as_ref().map(|(_, lists)| lists);
        if let Some(mode) = id.list_mode {
            self.message(ID_LIST_MODE, CB_SETCURSEL, lists.map_or(mode, |lists| lists.mode).index(), 0);
        }
        let now = unix_time();
        let group = self.roster_group();
        let rows: Vec<_> = match group {
            RosterGroup::Recent => id.recent_visitors.iter().map(|visitor| (RosterKey::Visit(visitor.id.clone()), visitor.description(now))).collect(),
            RosterGroup::List(name) => lists
                .into_iter()
                .flat_map(|lists| lists.entries(name))
                .map(|entry| (RosterKey::Entry(entry.principal.clone()), entry.description(now)))
                .collect(),
        };
        if rows != self.account_ui.id_rows {
            let index = self.message(ID_ROSTER, LB_GETCURSEL, 0, 0) as usize;
            let selected = self.account_ui.id_rows.get(index).and_then(|(key, _)| rows.iter().position(|(row, _)| row == key));
            let top = self.message(ID_ROSTER, LB_GETTOPINDEX, 0, 0).max(0) as usize;
            self.message(ID_ROSTER, LB_RESETCONTENT, 0, 0);
            for (_, row) in &rows {
                self.message(ID_ROSTER, LB_ADDSTRING, 0, wide(row).as_ptr() as isize);
            }
            self.message(ID_ROSTER, LB_SETCURSEL, selected.unwrap_or(usize::MAX), 0);
            self.message(ID_ROSTER, LB_SETTOPINDEX, top, 0);
            self.account_ui.id_rows = rows;
        }
        let recent = matches!(group, RosterGroup::Recent);
        let selected = self.message(ID_ROSTER, LB_GETCURSEL, 0, 0) >= 0;
        let ready = !self.account_ui.dirty && owner.is_some();
        let editable = ready && !recent && lists.is_some();
        self.set_text(ID_LIST_ADD, if recent { "添加到名单…" } else { "添加条目" });
        self.set_text(
            ID_ROSTER_HINT,
            if recent {
                if self.account_ui.id_rows.is_empty() { "暂无已验证的来访记录" } else { "选择一条来访记录" }
            } else {
                "左栏填写九位设备 ID 或账号 UUID，右栏为选填备注。"
            },
        );
        self.set_text(ID_LIST_STATUS, &self.account_ui.id_message);
        for (control, enabled) in [
            (ID_LIST_MODE, ready && lists.is_some()),
            (ID_LIST_REFRESH, ready),
            (ID_LIST_PRINCIPAL, editable),
            (ID_LIST_LABEL, editable),
            (ID_LIST_ADD, editable || ready && recent && selected),
            (ID_LIST_REMOVE, editable && selected),
            (ID_VISIT_BLOCK, ready && recent && selected),
            (ID_VISIT_REPORT, ready && recent && selected && state.server.features.reports),
        ] {
            let _ = unsafe { EnableWindow(self.item(control), enabled) };
        }
    }

    fn run_id_list_command(&mut self, owner: &Membership, operation: &'static str, params: serde_json::Value, updated: bool) {
        if let Some(account) = self.account.get() {
            self.account_ui.begin(account, operation, params, Action::IdLists { owner: owner.clone(), updated });
        }
    }

    fn report_id_visitor(&mut self, owner: &Membership, id: &SessionId, name: &str) {
        if self.account_ui.dirty
            || !self
                .account
                .get()
                .and_then(|account| account.snapshot())
                .is_some_and(|state| state.membership().as_ref() == Some(owner) && state.server.features.reports)
        {
            return;
        }
        self.modal_prompt_open.store(true, Ordering::Release);
        let choice = account_id_ui::pick_option(self.window, w!("QuietDesk · 设备 ID"), w!("选择举报原因"), &REPORT_REASONS.map(|(_, label)| label));
        self.modal_prompt_open.store(false, Ordering::Release);
        if let Some(choice) = choice {
            let (reason, label) = REPORT_REASONS[choice];
            if self.confirm_account_action(&format!("以「{label}」为由举报「{name}」的本次来访吗？"))
                && let Some(account) = self.account.get()
            {
                self.account_ui.begin(account, "report.submit", json!({"session":id,"reason":reason}), Action::IdReport(owner.clone()));
            }
        }
    }

    fn id_roster_command(&mut self, control: usize) {
        let Some(state) = self.account.get().and_then(|account| account.snapshot()) else { return };
        let Some(owner) = state.membership() else { return };
        let Some(id) = state.id_connect.as_ref().filter(|id| id.list_mode.is_some()) else { return };
        match control {
            ID_MANAGE_LISTS | ID_LIST_REFRESH => {
                self.workspace.select(Page::IdSecurity);
                self.run_id_list_command(&owner, "idconnect.lists", json!({}), false);
            }
            ID_ROSTER_GROUP => {
                self.account_ui.id_rows.clear();
                self.message(ID_ROSTER, LB_RESETCONTENT, 0, 0);
            }
            _ if self.account_ui.dirty => return,
            ID_LIST_MODE => {
                let choice = self.message(ID_LIST_MODE, CB_GETCURSEL, 0, 0) as usize;
                if let Some(mode) = ListMode::ALL.get(choice) {
                    self.run_id_list_command(&owner, "idconnect.list.mode", json!({"mode":mode}), true);
                }
            }
            _ => {
                let selected = self.message(ID_ROSTER, LB_GETCURSEL, 0, 0) as usize;
                let row = self.account_ui.id_rows.get(selected).map(|(key, _)| key.clone());
                match self.roster_group() {
                    RosterGroup::List(list) => {
                        let (operation, principal, label) = match (control, row) {
                            (ID_LIST_ADD, _) => {
                                let Some(principal) = Principal::parse(&self.raw_text(ID_LIST_PRINCIPAL)) else {
                                    return self.alert("请输入有效的九位设备 ID 或账号 UUID。");
                                };
                                ("idconnect.list.add", principal, Some(self.text(ID_LIST_LABEL)))
                            }
                            (ID_LIST_REMOVE, Some(RosterKey::Entry(principal))) => ("idconnect.list.remove", principal, None),
                            _ => return,
                        };
                        self.run_id_list_command(&owner, operation, json!(ListChange { list, principal: &principal, label: label.as_deref() }), true);
                    }
                    RosterGroup::Recent => {
                        let Some(RosterKey::Visit(session)) = row else { return };
                        let Some(visit) = id.recent_visitors.iter().find(|visit| visit.id == session) else { return };
                        match control {
                            ID_VISIT_BLOCK => self.run_id_list_command(&owner, "idconnect.list.blockVisit", account_id_ui::block_visit(&session), true),
                            ID_VISIT_REPORT => self.report_id_visitor(&owner, &session, &visit.device_name),
                            ID_LIST_ADD => {
                                self.modal_prompt_open.store(true, Ordering::Release);
                                let selection = account_id_ui::pick_option(
                                    self.window,
                                    w!("QuietDesk · 设备 ID"),
                                    w!("选择名单与加入方式"),
                                    &["将该设备加入黑名单", "将该账号加入黑名单", "将该设备加入白名单", "将该账号加入白名单"],
                                );
                                self.modal_prompt_open.store(false, Ordering::Release);
                                if let Some(index) = selection {
                                    let list = if index < 2 { ListName::Blacklist } else { ListName::Whitelist };
                                    let (principal, label) = if index % 2 == 0 {
                                        (Principal::Device { id: visit.device_id }, visit.device_name.as_str())
                                    } else {
                                        (Principal::Account { id: visit.account_id }, visit.account_name.as_str())
                                    };
                                    self.run_id_list_command(
                                        &owner,
                                        "idconnect.list.add",
                                        json!(ListChange { list, principal: &principal, label: Some(label) }),
                                        true,
                                    );
                                }
                            }
                            _ => return,
                        }
                    }
                }
            }
        }
        self.refresh_id_roster(&state, id);
    }

    fn id_setting(&mut self, control: usize) {
        let Some(account) = self.account.get() else { return };
        let state = account.snapshot();
        let Some(snapshot) = state.as_ref().filter(|state| state.phase == Phase::LoggedIn) else { return };
        let Some(id) = snapshot.id_connect.as_ref() else { return };
        match control {
            ID_COPY_NID | ID_COPY_CODE => {
                let text = if control == ID_COPY_NID {
                    DeviceId::parse(&snapshot.device.nid.to_string()).ok().map(DeviceId::grouped)
                } else {
                    Some(id.code.clone()).filter(|code| !code.is_empty())
                };
                if let Some(text) = text
                    && let Err(error) = clipboard::set_text(&text)
                {
                    self.alert(&error.to_string());
                }
                return;
            }
            ID_TOGGLE_CODE => {
                self.id_code_visible = !self.id_code_visible;
                self.refresh_id_connect(Some(snapshot));
                return;
            }
            _ => {}
        }
        if self.account_ui.dirty {
            return;
        }
        let (operation, params) = match control {
            ID_REFRESH => ("idconnect.refreshCode", json!({})),
            ID_SET_FIXED => {
                if id.allows_fixed_password == Some(false) {
                    return;
                }
                let password = self.raw_text(ID_FIXED);
                self.set_text(ID_FIXED, "");
                if password.trim().is_empty() {
                    return self.alert("请输入要设置的固定密码。");
                }
                ("idconnect.setPassword", json!({"password":password}))
            }
            ID_CLEAR_FIXED => {
                self.set_text(ID_FIXED, "");
                ("idconnect.setPassword", json!({"password":""}))
            }
            ID_LOCK_AFTER => ("idconnect.set", json!({"lockAfterSession": self.message(ID_LOCK_AFTER, BM_GETCHECK, 0, 0) == 1})),
            _ => {
                let Some((_, key, values)) = ID_CHOICES.iter().find(|(item, _, _)| *item == control) else { return };
                let Some((value, _)) = values.get(self.message(control, CB_GETCURSEL, 0, 0) as usize) else { return };
                if id.restriction(key, value).is_some() {
                    self.refresh_id_connect(Some(snapshot));
                    return;
                }
                ("idconnect.set", json!({(*key): value}))
            }
        };
        self.account_ui.begin(account, operation, params, Action::IdSetting);
    }

    fn confirm_account_action(&self, text: &str) -> bool {
        self.modal_prompt_open.store(true, Ordering::Release);
        let decision =
            unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(text).as_ptr()), w!("QuietDesk · 账号"), MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2) };
        self.modal_prompt_open.store(false, Ordering::Release);
        decision == IDYES
    }

    fn show_id_connection(&self, nid: Option<DeviceId>) {
        if !self.account.get().and_then(|account| account.snapshot()).is_some_and(|state| state.phase == Phase::LoggedIn) {
            return self.alert("请先登录账号。");
        }
        self.workspace.select(Page::IdConnect);
        self.webview_id_prompt.set(nid);
        self.set_text(ID_TARGET, &nid.map_or_else(String::new, DeviceId::grouped));
        self.set_text(ID_SECRET, "");
        let _ = unsafe { SetFocus(Some(self.item(if nid.is_some() { ID_SECRET } else { ID_TARGET }))) };
    }

    fn connect_by_id(&mut self) {
        let nid = match DeviceId::parse(&self.text(ID_TARGET)) {
            Ok(nid) => nid,
            Err(error) => return self.alert(&error.to_string()),
        };
        let raw = self.raw_text(ID_SECRET);
        self.set_text(ID_SECRET, "");
        self.open_id_device(nid, true, (!raw.trim().is_empty()).then_some(raw));
    }

    fn open_account_device(&mut self, nid: DeviceId, remember: bool) {
        self.open_id_device(nid, remember, None);
    }

    fn open_id_device(&mut self, nid: DeviceId, remember: bool, secret: Option<String>) {
        let Some(account) = self.account.get() else {
            self.workspace.navigate(NAV_ACCOUNT);
            self.ensure_account();
            return self.alert("请先登录账号");
        };
        let Some(state) = account.snapshot() else { return self.alert("账号辅助程序正在启动，请稍后再试") };
        self.open_id_snapshot(account, &state, nid, remember, secret);
    }

    fn open_id_snapshot(&mut self, account: Account, state: &Snapshot, nid: DeviceId, remember: bool, secret: Option<String>) {
        let Some(scope) = state.membership() else { return self.alert("请先登录账号") };
        if state.device.nid == u32::from(nid) {
            return self.alert("无法连接本机的设备 ID。");
        }
        let peer = state.devices.iter().find(|peer| !peer.local && peer.device.nid == nid);
        if let Some(peer) = peer
            && peer.status != DeviceStatus::Connectable
        {
            let reason = match peer.status {
                DeviceStatus::NeedsUpgrade => "对端需升级，可改用配对码连接。",
                status => status.label(),
            };
            return self.alert(&format!("无法连接「{}」：{reason}", peer.device.name));
        }
        let address = account_address(nid);
        let saved = self.settings.connections.iter().find(|record| record.address == address);
        let trusted = if secret.is_none() { saved.and_then(|record| record.id_trust.as_ref()?.load(&scope, record.device_id?)) } else { None };
        if peer.is_none() && secret.is_none() && trusted.is_none() {
            return self.show_id_connection(Some(nid));
        }
        let expected = peer.map(|peer| peer.device.uuid).or_else(|| trusted.as_ref().and_then(|_| saved.and_then(|record| record.device_id)));
        if let Some((viewer, _)) = self.viewers.iter().find(|(_, history)| {
            history.as_ref().is_some_and(|history| {
                history.account.as_ref().is_some_and(|(member, id, _)| member == &scope && *id == nid)
                    && (expected.is_none() || history.connection.device_id == expected)
            })
        }) && secret.is_none()
        {
            unsafe {
                let _ = ShowWindow(viewer.window, SW_RESTORE);
                let _ = SetForegroundWindow(viewer.window);
            }
            return;
        }
        let name = peer.map(|peer| peer.device.name.clone()).or_else(|| saved.map(|record| record.name.clone())).unwrap_or_else(|| address.clone());
        let connection = Connection {
            video_preset_id: saved
                .filter(|record| record.device_id.is_some() && record.device_id == expected)
                .and_then(|record| record.video_preset_id.clone()),
            address,
            port: 5908,
            name,
            code: String::new(),
            device_id: expected,
            tailnet_source: None,
            tailnet_control_url: None,
            id_trust: None,
            synced_relay: None,
        };
        let target = ViewerTarget::account(super::account_routes::ViewerTarget::new(account, scope.clone(), nid, expected, secret, trusted));
        match canvas::open(
            &self.runtime,
            self.window,
            ViewerLaunch::ordinary(target, None, connection.device_id.zip(connection.video_scenario())),
            &self.settings,
            self.local_identity.clone(),
            self.auto_reconnect.subscribe(),
        ) {
            Ok(window) => {
                let history = ViewerHistory { connection, previous: None, confirmed: false, account: Some((scope, nid, remember)) };
                self.viewers.push((window, Some(history)));
            }
            Err(error) => self.alert(&format!("无法打开远程窗口：{error}")),
        }
    }

    fn show_team_directory(&mut self, account: Account, owner: Membership, epoch: u64, organization: Option<(Uuid, String)>, reply: Value) {
        let current = || account.snapshot().is_some_and(|state| state.directory_epoch == epoch && state.membership().as_ref() == Some(&owner));
        if !current() {
            return;
        }
        let Some(rows) = reply["entries"].as_array() else {
            return;
        };
        let can_register = organization.is_some()
            && account.snapshot().is_some_and(|state| state.server.features.managed_machines)
            && rows.iter().all(|row| row["desktopAccess"] != "self");
        if rows.is_empty() && !can_register {
            self.alert(if organization.is_some() { "此团队暂无设备" } else { "当前账号尚未加入团队" });
            return;
        }
        let mut labels: Vec<String> = rows
            .iter()
            .map(|row| {
                let name = row["name"].as_str().unwrap_or("未命名");
                let id = row["id"].as_str().unwrap_or_default();
                let name = if rows.iter().any(|other| other["id"] != row["id"] && other["name"] == row["name"]) {
                    format!("{name} · {}", id.get(..8).unwrap_or(id))
                } else {
                    name.to_owned()
                };
                if organization.is_none() {
                    return name;
                }
                let owner = row["ownerName"].as_str().unwrap_or("未知");
                let access = match row["desktopAccess"].as_str() {
                    Some("available") => "桌面访问，需现场批准",
                    Some("view") => "仅查看，需现场批准",
                    Some("denied") => "当前角色无桌面访问权限",
                    Some("self") => "本机",
                    _ => "此设备不支持团队桌面访问",
                };
                format!("{name} · 所有者：{owner} · {access}")
            })
            .collect();
        if can_register {
            labels.push("将本机加入此团队".into());
        }
        let prompt = organization.as_ref().map_or("选择团队空间", |(_, name)| name);
        let watcher = organization.as_ref().zip(reply["revision"].as_i64()).map(|((id, _), revision)| watch_team(&account, *id, epoch, revision));
        let still_current = || current() && watcher.as_ref().is_none_or(|watch| watch());
        self.modal_prompt_open.store(true, Ordering::Release);
        let prompt = wide(prompt);
        let selected = account_id_ui::pick_option_while(
            self.window,
            w!("QuietDesk · 团队设备"),
            PCWSTR(prompt.as_ptr()),
            &labels.iter().map(String::as_str).collect::<Vec<_>>(),
            Some(&still_current),
        );
        self.modal_prompt_open.store(false, Ordering::Release);
        let Some(index) = selected else { return };
        if !still_current() {
            return;
        }
        if index == rows.len()
            && let Some((organization_id, name)) = organization.as_ref()
        {
            if self.confirm_account_action(&format!("将本机加入「{name}」？团队管理员可在本机共享桌面时请求连接，连接仍需本机批准。")) && still_current()
            {
                self.account_ui.begin(
                    account,
                    "account.organization.registerDevice",
                    json!({"organizationId":organization_id, "directoryEpoch":epoch}),
                    Action::TeamRegister(owner, epoch),
                );
            }
            return;
        }
        let row = &rows[index];
        let Some(id) = row["id"].as_str().and_then(|id| id.parse::<Uuid>().ok()) else {
            return;
        };
        let name = row["name"].as_str().unwrap_or("未命名");
        if let Some((organization_id, _)) = organization {
            if !matches!(row["desktopAccess"].as_str(), Some("available" | "view")) {
                self.alert(&labels[index]);
                return;
            }
            if !self.confirm_account_action(&format!("连接「{}」？需要对端现场批准。", labels[index])) || !still_current() {
                return;
            }
            let reference = quietdesk_core::account::TeamDeviceReference { organization_id, machine_id: id, directory_epoch: epoch };
            let target = ViewerTarget::account(super::account_routes::ViewerTarget::team(account, owner, reference));
            match canvas::open(
                &self.runtime,
                self.window,
                ViewerLaunch::ordinary(target, None, None),
                &self.settings,
                self.local_identity.clone(),
                self.auto_reconnect.subscribe(),
            ) {
                Ok(window) => self.viewers.push((window, None)),
                Err(error) => self.alert(&format!("无法打开远程窗口：{error}")),
            }
        } else {
            self.account_ui.begin(
                account,
                "account.organization.list",
                json!({"view":"team-devices", "organizationId":id, "directoryEpoch":epoch}),
                Action::Team { owner, epoch, organization: Some((id, name.to_owned())) },
            );
        }
    }

    fn account_command(&mut self, id: usize) {
        if id == ACCOUNT_NOTES {
            if let Some(account) = self.account.get() {
                self.modal_prompt_open.store(true, Ordering::Release);
                super::session_notes::show(self.window, account);
                self.modal_prompt_open.store(false, Ordering::Release);
            }
            return;
        }
        if id == ACCOUNT_TEAM {
            if let Some(account) = self.account.get()
                && let Some(state) = account.snapshot()
                && let Some(owner) = state.membership()
            {
                self.account_ui.begin(
                    account,
                    "account.organization.list",
                    json!({"view":"organizations", "directoryEpoch":state.directory_epoch}),
                    Action::Team { owner, epoch: state.directory_epoch, organization: None },
                );
            }
            return;
        }
        if matches!(id, ACCOUNT_BOOK_EDIT | ACCOUNT_BOOK_GROUPS) {
            let Some(account) = self.account.get() else { return };
            let Some(state) = account.snapshot() else { return };
            let Some(owner) = state.membership() else { return };
            if Some((owner.clone(), state.directory_epoch)) != self.directory_member {
                return;
            }
            self.modal_prompt_open.store(true, Ordering::Release);
            let book_ready = self.directory.available() && !self.directory.busy();
            if id == ACCOUNT_BOOK_GROUPS && book_ready {
                self.directory.groups(self.window, &account, state.devices.iter().map(|peer| (peer.device.uuid, peer.managed_machine.as_ref().map(|m| m.id))));
            } else if id == ACCOUNT_BOOK_EDIT
                && let Some(uuid) = self.account_selected(ACCOUNT_MINE)
                && let Some(peer) = state.devices.iter().find(|peer| peer.device.uuid == uuid)
            {
                if let Some(machine) = &peer.managed_machine {
                    let mut labels = Vec::new();
                    if book_ready {
                        labels.extend(["个人设备资料", "受管机器资料"]);
                    }
                    if state.server.features.wake_relay {
                        labels.push("站点唤醒");
                    }
                    let choice = (!labels.is_empty()).then(|| super::device_directory::choose(self.window, "设备操作", &labels)).flatten();
                    match choice.map(|index| labels[index]) {
                        Some("个人设备资料") => self.directory.edit(self.window, &account, "personal", uuid),
                        Some("受管机器资料") => self.directory.edit(self.window, &account, "machine", machine.id),
                        Some("站点唤醒") => {
                            let target = super::site_wake::Target { owner, epoch: state.directory_epoch, machine: machine.id, name: peer.device.name.clone() };
                            target.request(&mut self.account_ui, account.clone(), "inspect", json!({}));
                        }
                        _ => {}
                    }
                } else if book_ready {
                    self.directory.edit(self.window, &account, "personal", uuid);
                }
            }
            self.modal_prompt_open.store(false, Ordering::Release);
            if id == ACCOUNT_BOOK_GROUPS && !self.directory.issue.is_empty() {
                self.alert(&self.directory.issue);
            }
            self.refresh_account_connect();
            return;
        }
        if id == ACCOUNT_CONNECT {
            if let Some(uuid) = self.account_selected(ACCOUNT_MINE)
                && let Some(account) = self.account.get()
                && let Some(state) = account.snapshot()
                && state.membership().map(|member| (member, state.directory_epoch)) == self.directory_member
                && let Some(nid) = directory_target(&state, uuid)
            {
                self.open_id_snapshot(account, &state, nid, false, None);
            }
            return;
        }
        let Some(account) = self.ensure_account() else { return };
        if self.account_ui.dirty {
            return;
        }
        if matches!(id, ACCOUNT_MAPPING | ACCOUNT_FILES) {
            use super::file_viewer::{self, CenterAction};
            if id == ACCOUNT_FILES {
                match file_viewer::center(self.window) {
                    CenterAction::Close => return,
                    CenterAction::Grants => return file_viewer::grants(self.window, &mut self.file_grants),
                    CenterAction::History => {
                        let Some(member) = account.snapshot().and_then(|state| state.membership()) else { return };
                        return file_viewer::show_history(self.window, &self.runtime, &account, &member);
                    }
                    CenterAction::Distribute => {
                        let Some(state) = account.snapshot() else { return };
                        let Some(member) = state.membership() else { return };
                        let peers: Vec<_> = state.devices.iter().filter(|peer| !peer.local).collect();
                        let names: Vec<_> = peers.iter().map(|peer| format!("{} · {}", peer.device.name, peer.device.nid)).collect();
                        let uuids: Vec<_> = peers.iter().map(|peer| peer.device.uuid).collect();
                        return file_viewer::distribute(self.window, &self.runtime, account.clone(), member.clone(), &uuids, &names, |index| {
                            let device = &peers[index].device;
                            super::account_routes::ViewerTarget::new(account.clone(), member.clone(), device.nid, Some(device.uuid), None, None)
                        });
                    }
                    CenterAction::Browse => {}
                }
            }
            let Some(state) = account.snapshot() else { return };
            let Some(member) = state.membership() else { return };
            let Some(uuid) = self.account_selected(ACCOUNT_DEVICES) else { return self.alert("请先在账号设备页选择设备") };
            let Some(device) = state.devices.iter().find(|peer| peer.device.uuid == uuid && !peer.local && peer.status == DeviceStatus::Connectable) else {
                return self.alert("请选择已开启共享的另一台账号设备");
            };
            let target = super::account_routes::ViewerTarget::new(account, member, device.device.nid, Some(uuid), None, None);
            if id == ACCOUNT_FILES {
                if let Some(route) = file_viewer::prepare(self.window, &self.runtime, target) {
                    file_viewer::open(self.window, &self.runtime, route);
                }
            } else if let Err(error) = canvas::open_account_device_mapping(self.window, &self.runtime, target) {
                self.alert(&format!("无法打开 TCP 端口映射：{error}"));
            }
            return;
        }
        let checked = |id| self.message(id, BM_GETCHECK, 0, 0) == 1;
        let (operation, params, action) = match id {
            ACCOUNT_PROBE => {
                let url = self.text(ACCOUNT_SERVER);
                ("account.server.set", json!({"url":url}), Action::Probe(url))
            }
            ACCOUNT_PIN => {
                let Some((url, fingerprint)) = self.account_ui.pin.take() else { return };
                if self.text(ACCOUNT_SERVER) != url {
                    return self.alert("服务器地址已改变，请重新检查指纹");
                }
                ("account.server.set", json!({"url":url,"fingerprint":fingerprint}), Action::Probe(url))
            }
            ACCOUNT_LOGIN => {
                let password = self.raw_text(ACCOUNT_PASSWORD);
                self.set_text(ACCOUNT_PASSWORD, "");
                let code = self.text(ACCOUNT_TOTP);
                self.set_text(ACCOUNT_TOTP, "");
                ("account.login.password", json!({"username":self.text(ACCOUNT_USERNAME),"password":password,"totp":code}), Action::Update)
            }
            ACCOUNT_LINK_LOGIN => {
                let link = self.text(ACCOUNT_LINK);
                self.set_text(ACCOUNT_LINK, "");
                ("account.login.link", json!({"link":link}), Action::Update)
            }
            ACCOUNT_CODE_LOGIN => ("account.login.deviceCode", json!({}), Action::Update),
            ACCOUNT_CANCEL_LOGIN => ("account.login.cancel", json!({}), Action::Update),
            ACCOUNT_RENAME => {
                let Some(uuid) = self.account_selected(ACCOUNT_DEVICES) else { return self.alert("请先选择设备") };
                ("account.devices.rename", json!({"uuid":uuid,"name":self.text(ACCOUNT_DEVICE_NAME)}), Action::Update)
            }
            ACCOUNT_REMOVE => {
                let Some(uuid) = self.account_selected(ACCOUNT_DEVICES) else { return self.alert("请先选择设备") };
                if account.snapshot().is_some_and(|state| state.device.uuid == uuid) {
                    return self.alert("移除本机请使用退出登录");
                }
                if !self.confirm_account_action("移除选中的设备并断开它的账号连接吗？") {
                    return;
                }
                ("account.devices.remove", json!({"uuid":uuid}), Action::Update)
            }
            ACCOUNT_ENROLL => ("account.enroll.createLink", json!({}), Action::Enrollment),
            ACCOUNT_LOOKUP => {
                let code = self.text(ACCOUNT_CODE);
                ("account.enroll.lookup", json!({"userCode":code}), Action::Lookup(code))
            }
            ACCOUNT_WEB => ("account.webLink", json!({}), Action::Web),
            ACCOUNT_LOGOUT => {
                if !self.confirm_account_action("退出后，此设备将从账号中移除，账号线路停用。手动配对的连接和记录不受影响。")
                {
                    return;
                }
                ("account.logout", json!({}), Action::Update)
            }
            ACCOUNT_DIRECT => ("account.settings.set", json!({"accountDirect":checked(ACCOUNT_DIRECT)}), Action::Update),
            ACCOUNT_CONFIRM_DIRECT => ("account.settings.set", json!({"confirmAccountDirect":checked(ACCOUNT_CONFIRM_DIRECT)}), Action::Update),
            ACCOUNT_REGISTER | ACCOUNT_RESET => {
                if let Some(state) = account.snapshot() {
                    let origin = state.server.web_url.trim_end_matches('/');
                    let result = if id == ACCOUNT_RESET
                        && let Some(base) = state.login.web_url.strip_suffix("/login")
                    {
                        super::tailnet::open_auth(&state.login.web_url, base)
                    } else if !origin.is_empty() {
                        let page = if id == ACCOUNT_REGISTER { "register" } else { "forgot" };
                        super::tailnet::open_auth(&format!("{origin}/{page}"), origin)
                    } else {
                        Ok(())
                    };
                    if let Err(error) = result {
                        self.alert(&error);
                    }
                }
                return;
            }
            _ => return,
        };
        self.account_ui.begin(account, operation, params, action);
        self.refresh_account();
    }

    fn show_account_approval(&mut self, request: super::account_host::Approval) {
        let host_activity = self.host_activity.clone();
        let Some(_consent) = host_activity.begin_account_consent() else {
            let _ = request.reply.send(ApprovalChoice::Deny);
            return;
        };
        while !request.reply.is_closed() {
            let state = self.account.get().and_then(|account| account.snapshot());
            let visitor = request.visitor.as_ref().filter(|visitor| {
                !self.account_ui.dirty
                    && state.as_ref().is_some_and(|state| {
                        state.membership().as_ref() == Some(&visitor.owner) && state.id_connect.as_ref().is_some_and(|id| id.list_mode.is_some())
                    })
            });
            let can_report = visitor.is_some() && state.is_some_and(|state| state.server.features.reports);
            self.modal_prompt_open.store(true, Ordering::Release);
            let selection = account_id_ui::approval_dialog(self.window, &request, visitor.is_some(), can_report);
            self.modal_prompt_open.store(false, Ordering::Release);
            match selection {
                ApprovalAction::Decide(choice) => {
                    let _ = request.reply.send(choice);
                    return;
                }
                ApprovalAction::Block => {
                    if let Some(visitor) = visitor {
                        self.run_id_list_command(&visitor.owner, "idconnect.list.blockVisit", account_id_ui::block_visit(&visitor.session), true);
                    }
                }
                ApprovalAction::Report => {
                    if let Some(visitor) = visitor {
                        self.report_id_visitor(&visitor.owner, &visitor.session, &request.name);
                    }
                }
            }
        }
    }

    fn table_selection(&self) -> Option<usize> {
        device_table::selected(self.item(DEVICE_TABLE)).and_then(|row| self.table_records.borrow().get(row).copied())
    }

    fn open_device(&self, index: usize) -> bool {
        if index >= self.settings.connections.len() {
            return false;
        }
        self.selected_record.set(Some(index));
        self.message(RECENT, LB_SETCURSEL, if index < 3 { index } else { usize::MAX }, 0);
        let row = self.table_records.borrow().iter().position(|stored| *stored == index);
        device_table::select(self.item(DEVICE_TABLE), row);
        self.refresh_device_heading();
        self.workspace.set_detail_options(DetailOptions::Overview);
        self.workspace.select(Page::Detail);
        true
    }

    fn refresh_device_heading(&self) {
        let quality = self.settings.viewer_quality().summary();
        self.set_text(DETAIL_QUALITY, &quality);
        if let Some(index) = self.selected() {
            let connection = &self.settings.connections[index];
            let name = device_display_name(&connection.name);
            let endpoint = connection.endpoint_label();
            self.set_text(DETAIL_HEADING, &name);
            self.set_text(DETAIL_ENDPOINT, &endpoint);
            self.set_text(DETAIL_INSPECTOR_ENDPOINT, &endpoint);
            self.set_text(DETAIL_ROUTE, connection.route_label());
            self.set_text(DETAIL_CREDENTIAL, if connection.code.is_empty() { "未保存" } else { "已保存" });
        }
        let summary = match self.workspace.detail_options() {
            DetailOptions::Display | DetailOptions::Overview => format!("请求画质 · {quality}"),
            DetailOptions::Transport => {
                if self.settings.auto_reconnect {
                    "断线后自动重连 · 已开启".into()
                } else {
                    "断线后自动重连 · 已关闭".into()
                }
            }
        };
        self.set_text(DETAIL_OPTIONS_VALUE, &summary);
    }

    fn edit_record(&self, connection: &Connection) {
        self.set_text(DEVICE_HEADING, L::edit_connection.text());
        self.set_text(DEVICE_DETAIL, &device_display_name(&connection.name));
        if let Some(relay) = &connection.synced_relay {
            self.set_text(ADDRESS, &relay.device.hyphenated().to_string());
            self.set_text(PORT, &self.settings.port.to_string());
            self.set_text(CODE, &unprotect(&connection.code).unwrap_or_default());
            self.draft_tailnet.replace(None);
            self.draft_synced_relay.replace(Some(relay.clone()));
            self.workspace.set_synced_relay_mode();
            return self.show_connection_form();
        }
        self.draft_synced_relay.replace(None);
        let host = ViewerTarget::embedded_host(&connection.address);
        self.set_text(ADDRESS, host.unwrap_or(&connection.address));
        self.set_text(PORT, &connection.port.to_string());
        self.set_text(CODE, &unprotect(&connection.code).unwrap_or_default());
        self.workspace.set_tailscale_mode(host.is_some());
        let hint = parse_tailnet_address(&connection.address).ok().flatten().and_then(|(_, source)| source);
        self.draft_tailnet.replace(host.zip(connection.tailnet_source.or(hint)).map(|(host, source)| TailnetDraft {
            host: Some(host.to_owned()),
            source,
            control_url: connection.tailnet_control_url.clone(),
        }));
        self.show_connection_form();
    }

    fn show_connection_form(&self) {
        self.workspace.select(Page::Connection);
        let _ = unsafe { SetFocus(Some(self.item(ADDRESS))) };
    }

    fn reset_draft(&self) {
        self.set_text(DEVICE_HEADING, L::new_connection.text());
        self.set_text(DEVICE_DETAIL, L::connection_hint.text());
        self.set_text(ADDRESS, "");
        self.set_text(PORT, &self.settings.port.to_string());
        self.set_text(CODE, "");
        self.workspace.set_tailscale_mode(false);
        self.draft_tailnet.replace(None);
        self.draft_synced_relay.replace(None);
        self.workspace.set_draft_available(false);
    }

    fn new_connection(&self) {
        self.selected_record.set(None);
        self.message(RECENT, LB_SETCURSEL, usize::MAX, 0);
        device_table::select(self.item(DEVICE_TABLE), None);
        self.reset_draft();
        self.show_connection_form();
    }

    fn discover_lan(&self) -> Option<std::net::SocketAddrV4> {
        self.modal_prompt_open.store(true, Ordering::Release);
        let result = super::lan_tools::discover(self.window);
        self.modal_prompt_open.store(false, Ordering::Release);
        match result {
            Ok(Some(address)) => {
                self.new_connection();
                self.set_text(ADDRESS, &address.ip().to_string());
                self.set_text(PORT, &address.port().to_string());
                self.set_text(DEVICE_DETAIL, "已填入局域网地址。请核对目标并输入其配对码。");
                let _ = unsafe { SetFocus(Some(self.item(CODE))) };
                Some(address)
            }
            Ok(None) => {
                self.set_text(DEVICE_DETAIL, "已取消局域网发现。");
                None
            }
            Err(error) => {
                self.alert(&error);
                None
            }
        }
    }

    fn select_connection_mode(&self, tailscale: bool) {
        if self.draft_synced_relay.replace(None).is_some() {
            self.set_text(ADDRESS, "");
        }
        let address = self.text(ADDRESS);
        if !tailscale {
            self.draft_tailnet.replace(None);
            if let Some(host) = ViewerTarget::embedded_host(&address) {
                self.set_text(ADDRESS, host);
            }
        }
        self.workspace.set_tailscale_mode(tailscale);
        let _ = unsafe { SetFocus(Some(self.item(ADDRESS))) };
    }

    fn adopt_tailnet_address(&self) {
        let address = self.text(ADDRESS);
        let Ok(Some((host, source))) = parse_tailnet_address(&address) else { return };
        self.draft_synced_relay.replace(None);
        self.draft_tailnet.replace(source.map(|source| TailnetDraft { host: None, source, control_url: None }));
        self.workspace.set_tailscale_mode(true);
        self.set_text(ADDRESS, &host);
        self.message(ADDRESS, EM_SETSEL, host.len(), host.len() as isize);
    }

    fn on_connection_field_changed(&self, id: usize) {
        if self.adopting_invitation.get() {
            return;
        }
        let entered = self.text(id);
        if let Some(invitation) = ConnectionInvitation::parse(&entered) {
            self.adopting_invitation.set(true);
            self.draft_synced_relay.replace(None);
            if let Ok(Some((host, source))) = parse_tailnet_address(&invitation.address) {
                self.draft_tailnet.replace(source.map(|source| TailnetDraft { host: None, source, control_url: None }));
                self.workspace.set_tailscale_mode(true);
                self.set_text(ADDRESS, &host);
            } else {
                self.draft_tailnet.replace(None);
                self.workspace.set_tailscale_mode(false);
                self.set_text(ADDRESS, &invitation.address);
            }
            self.set_text(PORT, &invitation.port.to_string());
            self.set_text(CODE, &invitation.code);
            self.adopting_invitation.set(false);
            return;
        }
        if id == ADDRESS {
            self.adopt_tailnet_address();
        }
    }

    fn show_qr_code(&mut self) {
        let Some(port) = share_qr_port(&self.text(HOST_PORT), &self.account_share) else {
            return self.alert("共享监听端口应为 1 到 65535 的整数");
        };
        let Some(key) = self.host_key() else { return };
        let mut options = Vec::new();
        for addr in ConnectionInvitation::local_addresses(Some(&computer_name())) {
            if let Ok(invitation) = ConnectionInvitation::new(&addr, port, &key)
                && let Ok(matrix) = QrMatrix::encode_bytes(invitation.text().as_bytes())
            {
                let host_label = if addr.contains(':') { format!("[{addr}]") } else { addr };
                options.push(qr_dialog::QrEndpointOption { label: format!("局域网 / 直连 · {host_label}:{port}"), text: invitation.text(), matrix });
            }
        }
        for source in [TailnetSource::Official, TailnetSource::Custom] {
            let raw = self.tailnet.address(source);
            let Some((_, ip)) = raw.split_once(':') else { continue };
            let prefix = match source {
                TailnetSource::Official => "tailscale:",
                TailnetSource::Custom => "headscale:",
            };
            let address = format!("{prefix}{ip}");
            if let Ok(invitation) = ConnectionInvitation::new(&address, port, &key)
                && let Ok(matrix) = QrMatrix::encode_bytes(invitation.text().as_bytes())
            {
                options.push(qr_dialog::QrEndpointOption { label: format!("{} · {address}:{port}", source.title()), text: invitation.text(), matrix });
            }
        }
        if options.is_empty() {
            return self.alert("当前没有可用的局域网或在线 Tailscale 地址，无法生成连接二维码。");
        }
        self.modal_prompt_open.store(true, Ordering::Release);
        qr_dialog::show_modal(self.window, options);
        self.modal_prompt_open.store(false, Ordering::Release);
    }

    fn device_readiness(&self) {
        let Some(connection) = self.selected().map(|index| &self.settings.connections[index]) else { return };
        let has_key = unprotect(&connection.code).is_some_and(|code| PairingKey::parse(&code).is_ok());
        let pairing = if has_key { "本机已读取保存的配对码" } else { "配对码无法读取，请编辑连接后重新填写" };
        let connection = connection.route_label();
        let description = format!("{pairing}\n连接方式：{connection}\n\n对端的键鼠控制权限将在连接后确认。");
        self.modal_prompt_open.store(true, Ordering::Release);
        unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(&description).as_ptr()), w!("连接前就绪状态"), MB_OK | MB_ICONINFORMATION) };
        self.modal_prompt_open.store(false, Ordering::Release);
    }

    fn device_menu(&mut self) {
        let Ok(menu) = (unsafe { CreatePopupMenu() }) else { return };
        let action = unsafe {
            let mut anchor = RECT::default();
            let result = AppendMenuW(menu, MF_STRING, DETAIL_EDIT, L::edit_connection.wide())
                .and_then(|_| AppendMenuW(menu, MF_SEPARATOR, 0, None))
                .and_then(|_| AppendMenuW(menu, MF_STRING, FORGET, w!("移除此记录…")))
                .and_then(|_| GetWindowRect(self.item(DETAIL_MENU), &mut anchor));
            self.modal_prompt_open.store(true, Ordering::Release);
            let action = if result.is_ok() {
                TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY, anchor.left, anchor.bottom, None, self.window, None).0 as usize
            } else {
                0
            };
            self.modal_prompt_open.store(false, Ordering::Release);
            let _ = DestroyMenu(menu);
            action
        };
        if action != 0 {
            self.command(action, BN_CLICKED);
        }
    }

    fn refresh_sharing_summary(&self) {
        let active = self.sharing.is_some();
        let text = if !active {
            L::share_inactive.text()
        } else if self.host_effects.privacy {
            L::privacy_on.text()
        } else if self.host_effects.muted {
            L::audio_muted.text()
        } else if self.host_activity.connected() {
            L::controlled.text()
        } else {
            L::sharing_on.text()
        };
        self.workspace.set_sharing_active(active);
        self.set_text(SHARING_SUMMARY, text);
        self.refresh_sharing_tailnet();
        for control in [NEW_CODE, HOST_PORT] {
            let _ = unsafe { EnableWindow(self.item(control), !active) };
        }
    }

    fn selected(&self) -> Option<usize> {
        self.selected_record.get().filter(|index| *index < self.settings.connections.len())
    }

    fn forget_record(&mut self, index: usize) {
        let Some(record) = self.settings.connections.get(index) else { return };
        let Some(key) = record_fingerprint(record) else { return self.alert("无法核对连接记录，未移除。") };
        let name = device_display_name(&record.name);
        let endpoint = device_display_name(&record.endpoint_label());
        let prompt = format!("移除「{name}」的连接记录和本机保存的配对码？\n\n{} · {endpoint}", record.route_label());
        self.modal_prompt_open.store(true, Ordering::Release);
        let decision =
            unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(&prompt).as_ptr()), w!("移除连接记录"), MB_OKCANCEL | MB_ICONWARNING | MB_DEFBUTTON2) };
        self.modal_prompt_open.store(false, Ordering::Release);
        if decision != IDOK {
            return;
        }
        if self.settings.connections.get(index).and_then(record_fingerprint) != Some(key) {
            return self.alert("连接记录已变化，未移除。请重新选择。");
        }
        let removed = self.settings.connections.remove(index);
        if let Err(error) = self.settings.save() {
            self.settings.connections.insert(index, removed);
            return self.alert(&error.to_string());
        }
        self.refresh_recent(None);
    }

    fn refresh_host_code(&mut self) {
        let code = self.settings.host_code.as_deref().and_then(unprotect);
        let mask = if code.is_some() && !self.host_code_visible { '●' as usize } else { 0 };
        self.message(HOST_CODE, EM_SETPASSWORDCHAR, mask, 0);
        let placeholder = if self.settings.host_code.is_some() {
            L::code_unreadable.text()
        } else if self.account.get().and_then(|a| a.snapshot()).is_some_and(|state| state.phase == Phase::LoggedIn) {
            L::code_pending.text()
        } else {
            L::first_share_code.text()
        };
        self.set_text(HOST_CODE, code.as_deref().unwrap_or(placeholder));
        self.set_text(HOST_SHOW_CODE, if self.host_code_visible { L::hide.text() } else { L::show.text() });
        unsafe {
            let _ = EnableWindow(self.item(HOST_SHOW_CODE), code.is_some());
            let _ = EnableWindow(self.item(COPY_CODE), code.is_some());
        }
    }

    fn account_relay_state(&self) -> Option<(Membership, Arc<Snapshot>)> {
        let snapshot = self.account.get()?.snapshot()?;
        Some((snapshot.membership()?, snapshot))
    }

    fn show_synced_relay(&mut self) {
        let Some((member, snapshot)) = self.account_relay_state() else {
            return self.alert("登录账号后才能使用同步的自托管中继。");
        };
        let device = self.local_identity.as_ref().map(|identity| identity.id);
        self.modal_prompt_open.store(true, Ordering::Release);
        let choice = relay_dialog::show(self.window, &snapshot.relay_configs, self.settings.synced_relay_enabled, device);
        self.modal_prompt_open.store(false, Ordering::Release);
        match choice {
            Some(relay_dialog::Choice::Connect(index)) => {
                let reference = RelayReference::new(member.relay_scope(), &snapshot.relay_configs[index], Uuid::nil());
                if !self.relay_available(&reference) {
                    return self.alert("此账号中继节点已不可用，请重新选择节点。");
                }
                if self.workspace.page() != Page::Connection {
                    self.new_connection();
                }
                if self.draft_synced_relay.borrow().is_none() {
                    self.set_text(ADDRESS, "");
                }
                self.draft_tailnet.replace(None);
                self.draft_synced_relay.replace(Some(reference));
                self.set_text(DEVICE_DETAIL, &format!("{} · {}", snapshot.relay_configs[index].name, snapshot.relay_configs[index].endpoint.address()));
                self.workspace.set_synced_relay_mode();
                self.show_connection_form();
            }
            Some(relay_dialog::Choice::Probe(index)) => {
                if self.synced_probe.is_some() {
                    return self.alert("中继测速正在进行。");
                }
                let reference = RelayReference::new(member.relay_scope(), &snapshot.relay_configs[index], device.unwrap_or_default());
                let (sender, results) = std::sync::mpsc::channel();
                let slot = self.account.clone();
                let selected = reference.clone();
                self.runtime.spawn(async move {
                    let _ = sender.send(account_synced_relay::probe(slot, selected).await);
                });
                self.synced_probe = Some(PendingRelayProbe { reference, results });
            }
            Some(relay_dialog::Choice::SelectNode) => self.alert("请先选择中继节点。"),
            Some(relay_dialog::Choice::ToggleHost) => self.toggle_synced_relay_host(device),
            Some(relay_dialog::Choice::CopyDevice) => {
                if let Some(device) = device
                    && let Err(error) = clipboard::set_text(&device.hyphenated().to_string())
                {
                    self.alert(&error.to_string());
                }
            }
            None => {}
        }
    }

    fn toggle_synced_relay_host(&mut self, device: Option<Uuid>) {
        if self.sharing.is_some() {
            return self.alert("请先停止共享，再更改中继被控登记设置。");
        }
        let previous = self.settings.synced_relay_enabled;
        if !previous && (device.is_none() || self.account_relay_state().is_none_or(|(_, state)| state.relay_configs.is_empty())) {
            return self.alert("开启被控登记需要本机设备标识和至少一个可用的账号中继。");
        }
        self.settings.synced_relay_enabled = !previous;
        if let Err(error) = self.settings.save() {
            self.settings.synced_relay_enabled = previous;
            return self.alert(&error.to_string());
        }
        self.account.set_synced_relay_enabled(!previous);
    }

    fn relay_available(&self, reference: &RelayReference) -> bool {
        self.account_relay_state().is_some_and(|(member, state)| reference.node(&member, &state).is_some())
    }

    fn poll_synced_relay_probe(&mut self) {
        use std::sync::mpsc::TryRecvError;

        let Some(pending) = &self.synced_probe else { return };
        let result = match pending.results.try_recv() {
            Ok(result) => result,
            Err(TryRecvError::Empty) => return,
            Err(TryRecvError::Disconnected) => Err(quietdesk_core::error::DeskError::platform("中继测速未能完成。")),
        };
        let available = self.relay_available(&pending.reference);
        self.synced_probe = None;
        if !available {
            self.alert("此账号中继节点已不可用，请重新选择节点。");
            return;
        }
        match result {
            Ok(info) => {
                let registration = match info.device_online {
                    Some(true) => "\n本机已登记",
                    Some(false) => "\n本机未登记",
                    None => "",
                };
                self.alert(&format!("中继往返延迟 {:.1} 毫秒{registration}", info.latency_ms));
            }
            Err(error) => self.alert(&error.to_string()),
        }
    }

    fn connect(&mut self) {
        let mut address = self.text(ADDRESS);
        let relay = self.draft_synced_relay.borrow().clone();
        if let Some(relay) = relay {
            let Ok(device) = Uuid::parse_str(address.trim()) else {
                return self.alert(L::uuid_required.text());
            };
            if device.is_nil() {
                return self.alert(L::uuid_required.text());
            }
            let previous = self.selected().map(|index| self.settings.connections[index].clone());
            return self.connect_synced_relay(relay.for_device(device), &self.text(CODE), previous);
        }
        match parse_account_address(&address) {
            Ok(Some(nid)) => return self.open_account_device(nid, true),
            Err(error) => return self.alert(&error.to_string()),
            Ok(None) => {}
        }
        if !address.is_empty() && self.workspace.tailscale_mode() && ViewerTarget::embedded_host(&address).is_none() {
            address = format!("tailscale:{address}");
        }
        let Ok(port) = self.text(PORT).parse::<u16>() else { return self.alert(L::port_invalid.text()) };
        let draft = self.draft_tailnet.borrow();
        let (source, control) = draft.as_ref().map_or((None, None), |route| route.preference(&address));
        let control = control.map(str::to_owned);
        drop(draft);
        let previous = self.selected().map(|index| self.settings.connections[index].clone());
        self.connect_to(address, port, &self.text(CODE), (source, control.as_deref()), previous);
    }

    fn connect_to(
        &mut self,
        address: String,
        port: u16,
        code: &str,
        (source, control_url): (Option<TailnetSource>, Option<&str>),
        previous: Option<Connection>,
    ) {
        if let Err(message) = validate_direct_endpoint(&address, port) {
            return self.alert(message.text());
        }
        let target = ViewerTarget::parse(&address, port, source, control_url, Some(self.tailnet.router()));
        self.open_manual_viewer(target, port, code, None, previous);
    }

    fn connect_synced_relay(&mut self, relay: RelayReference, code: &str, previous: Option<Connection>) {
        let target = match account_synced_relay::Target::new(self.account.clone(), relay.clone()) {
            Ok(target) => ViewerTarget::relayed(target),
            Err(error) => return self.alert(&error.to_string()),
        };
        self.open_manual_viewer(Ok(target), 0, code, Some(relay), previous);
    }

    fn open_manual_viewer(
        &mut self,
        target: quietdesk_core::error::Result<ViewerTarget>,
        port: u16,
        code: &str,
        synced_relay: Option<RelayReference>,
        previous: Option<Connection>,
    ) {
        let key = match PairingKey::parse(code) {
            Ok(key) => key,
            Err(error) => return self.alert(&error.to_string()),
        };
        let stored = match protect(&key.code()) {
            Ok(stored) => stored,
            Err(error) => return self.alert(&error.to_string()),
        };
        let target = match target {
            Ok(target) => target,
            Err(error) => return self.alert(&error.to_string()),
        };
        let previous = previous.filter(|record| record.pairing_key().as_ref() == Some(&key));
        let saved_scenario = previous.as_ref().and_then(|record| record.device_id.zip(record.video_scenario()));
        let connection = Connection {
            video_preset_id: None,
            address: target.address_label(),
            port,
            name: String::new(),
            code: stored,
            device_id: None,
            tailnet_source: None,
            tailnet_control_url: None,
            id_trust: None,
            synced_relay,
        };
        match canvas::open(
            &self.runtime,
            self.window,
            ViewerLaunch::ordinary(target, Some(key), saved_scenario),
            &self.settings,
            self.local_identity.clone(),
            self.auto_reconnect.subscribe(),
        ) {
            Ok(window) => self.viewers.push((window, Some(ViewerHistory { connection, previous, confirmed: false, account: None }))),
            Err(error) => self.alert(&format!("无法打开远程窗口：{error}")),
        }
    }

    fn connect_selected(&mut self) {
        let Some(connection) = self.selected().map(|index| self.settings.connections[index].clone()) else { return };
        match parse_account_address(&connection.address) {
            Ok(Some(nid)) => return self.open_account_device(nid, true),
            Err(error) => return self.alert(&error.to_string()),
            Ok(None) => {}
        }
        let Some(code) = unprotect(&connection.code) else {
            self.alert(L::stored_code_unreadable.text());
            return;
        };
        if let Some(relay) = connection.synced_relay.clone() {
            return self.connect_synced_relay(relay, &code, Some(connection));
        }
        self.connect_to(
            connection.address.clone(),
            connection.port,
            &code,
            (connection.tailnet_source, connection.tailnet_control_url.as_deref()),
            Some(connection.clone()),
        );
    }

    fn toggle_sharing(&mut self) {
        self.viewer_name = None;
        if self.sharing.take().is_some() {
            self.file_grants.clear();
            self.host_effects = Default::default();
            self.tailnet.share(None);
            self.account_share = ShareState::default();
            self.account.share(self.account_share.clone());
            self.set_text(HOST_PORT, &self.settings.port.to_string());
            self.active_display = None;
            self.refresh_displays();
            self.set_text(SHARE, L::start_share.text());
            self.end_lock = None;
            self.message(HOST_LOCK_NEXT, BM_SETCHECK, 0, 0);
            let _ = unsafe { EnableWindow(self.item(HOST_LOCK_NEXT), true) };
            self.extension_tools = Default::default();
            self.update_host_tool_indicator();
            self.set_text(HOST_STATUS, L::not_sharing.text());
            self.refresh_sharing_summary();
            self.updater.observe_remote_sessions(self.host_activity.connected(), self.viewers.len());
            self.refresh_update_controls();
            return;
        }
        let lock_next_session = self.message(HOST_LOCK_NEXT, BM_GETCHECK, 0, 0) == 1;
        if lock_next_session && self.host_activity.connected() {
            return self.alert("请在当前会话结束后，再为下一次会话选择结束锁屏。");
        }
        let Ok(port) = self.text(HOST_PORT).parse::<u16>() else { return self.alert(L::port_invalid.text()) };
        if let Some(id) = self.settings.shared_display {
            self.refresh_displays();
            if !self.displays.iter().any(|display| display.id == id) {
                return self.alert("上次选择的显示器已不可用，请重新选择后再开启共享。");
            }
        }
        let account_only =
            self.settings.host_code.is_none() && self.account.get().and_then(|account| account.snapshot()).is_some_and(|state| state.phase == Phase::LoggedIn);
        let key = if account_only {
            None
        } else {
            let Some(key) = self.host_key() else { return };
            Some(key)
        };
        self.settings.port = port;
        self.save();
        let options = HostOptions {
            name: computer_name(),
            device_id: self.local_identity.as_ref().map(|device| device.id),
            allow_control: self.settings.allow_control,
            clipboard: self.settings.clipboard,
            preferred: self.settings.quality_limit(),
            limit: self.settings.quality_limit(),
            modifiers: self.settings.mac_modifiers,
            preferred_display: self.settings.shared_display,
        };
        let (commands, queue) = unbounded_channel();
        self.notices = Arc::default();
        let (notices, window) = (self.notices.clone(), self.window.0 as isize);
        let notify = move |notice: HostNotice| {
            notices.lock().unwrap().push_back(notice);
            let _ = unsafe { PostMessageW(Some(HWND(window as _)), WM_HOST_NOTICE, WPARAM(0), LPARAM(0)) };
        };
        self.end_lock = lock_next_session.then(|| Arc::new(super::session_effects::EndLock::new()));
        self.runtime.spawn(serve_host_with_account(
            port,
            key,
            Arc::new(Mutex::new(options)),
            queue,
            self.host_activity.clone(),
            self.account.clone(),
            self.end_lock.clone(),
            notify,
        ));
        let _ = unsafe { EnableWindow(self.item(HOST_LOCK_NEXT), lock_next_session) };
        self.sharing = Some(commands);
        self.set_text(SHARE, L::stop_share.text());
        self.set_text(HOST_STATUS, L::starting_share.text());
        self.refresh_sharing_summary();
        self.set_text(SHARING_SUMMARY, L::preparing_share.text());
    }

    fn talk_key(&mut self, down: bool, repeated: bool) -> bool {
        use quietdesk_core::{session_permissions::SessionPermission, session_tools::HostToolCommand};
        if down {
            let Some(snapshot) = self.extension_tools.snapshot.filter(|snapshot| snapshot.permissions().contains(SessionPermission::TALK_TO_VIEWER)) else {
                return false;
            };
            if !repeated
                && self.talk_pressed.is_none()
                && let Some(sharing) = &self.sharing
                && sharing.send(HostCommand::Tool(snapshot.session_id, HostToolCommand::TalkPressed(true))).is_ok()
            {
                self.talk_pressed = Some(snapshot.session_id);
            }
            true
        } else if let Some(id) = self.talk_pressed.take() {
            if let Some(sharing) = &self.sharing {
                let _ = sharing.send(HostCommand::Tool(id, HostToolCommand::TalkPressed(false)));
            }
            true
        } else {
            false
        }
    }

    fn host_notice(&mut self, notice: HostNotice) {
        if self.sharing.is_none() {
            return;
        }
        match notice {
            HostNotice::Approval(request) => self.show_connection_approval(request),
            HostNotice::AccountApproval(request) => self.show_account_approval(request),
            HostNotice::SessionNoteOffer(id, offer) => {
                self.note_offers.retain(|_, offer| !offer.approve.is_closed());
                if !offer.approve.is_closed() {
                    self.note_offers.insert(id, offer);
                }
            }
            HostNotice::SessionNoteResult(id, scope, result) => {
                if self.account.get().is_some_and(|account| scope.current(&account)) {
                    match result {
                        Ok(()) => {
                            self.note_offers.remove(&id);
                            self.update_session_status("已允许此设备在会话成功结束后投递一条留言。".into());
                        }
                        Err(error) => self.update_session_status(format!("无法授权会后留言：{error}")),
                    }
                }
            }
            HostNotice::MappingApproval { target, consent: _consent, reply } => {
                if !reply.is_closed() {
                    let host = target.host().parse::<std::net::IpAddr>().expect("validated mapping IP");
                    let address = std::net::SocketAddr::new(host, target.port());
                    let body = wide(&format!("同账号设备请求将 TCP 端口映射到本机 {address}。"));
                    let config = TASKDIALOGCONFIG {
                        cbSize: std::mem::size_of::<TASKDIALOGCONFIG>() as u32,
                        hwndParent: self.window,
                        dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_CALLBACK_TIMER,
                        dwCommonButtons: TDCBF_YES_BUTTON | TDCBF_NO_BUTTON,
                        pszWindowTitle: w!("QuietDesk · TCP 端口映射"),
                        pszMainInstruction: w!("允许此端口映射？"),
                        pszContent: PCWSTR(body.as_ptr()),
                        nDefaultButton: IDNO.0,
                        pfCallback: Some(connection_approval_event),
                        lpCallbackData: std::ptr::from_ref(&reply) as isize,
                        ..Default::default()
                    };
                    let mut button = 0;
                    self.modal_prompt_open.store(true, Ordering::Release);
                    let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), None, None) };
                    self.modal_prompt_open.store(false, Ordering::Release);
                    let _ = reply.send(result.is_ok() && button == IDYES.0);
                }
            }
            HostNotice::DistributionApproval { request, peer, consent: _consent, reply } => {
                self.modal_prompt_open.store(true, Ordering::Release);
                let grant = super::file_viewer::approve(self.window, request, peer, reply);
                self.modal_prompt_open.store(false, Ordering::Release);
                if let Some(grant) = grant {
                    self.file_grants.push(grant);
                }
            }
            HostNotice::EffectsApproval { add, consent: _consent, reply } => {
                if !reply.is_closed() {
                    self.show_local_effects_approval(add, reply);
                }
            }
            HostNotice::ModeApproval { label, restoring, reply } => self.show_display_mode_approval(&label, restoring, reply),
            HostNotice::ModeStatus(status) => self.update_session_status(status),
            HostNotice::DirectFiles(open) => self.extension_tools.direct_files = open,
            HostNotice::Listening(listener) => {
                let port = listener.local_addr().map_or(self.settings.port, |a| a.port());
                self.tailnet.share(Some(listener));
                self.account_share = ShareState { sharing: true, port, udp: false, lan: local_addresses() };
                self.account.share(self.account_share.clone());
                self.set_text(HOST_PORT, &port.to_string());
                self.set_text(HOST_STATUS, &format!("等待连接 · 端口 {port}（首次共享时请在防火墙提示中允许访问）"));
            }
            HostNotice::MediaSocket(active, socket) => {
                self.account_share.udp = active && socket.local_addr().is_ok_and(|addr| addr.port() == self.account_share.port);
                self.account.share(self.account_share.clone());
                self.tailnet.media_socket(active, socket);
            }
            HostNotice::Failed(reason) => {
                self.tailnet.share(None);
                self.account_share = ShareState::default();
                self.account.share(self.account_share.clone());
                self.set_text(HOST_PORT, &self.settings.port.to_string());
                self.sharing = None;
                self.end_lock = None;
                self.set_text(SHARE, L::start_share.text());
                let _ = unsafe { EnableWindow(self.item(HOST_LOCK_NEXT), true) };
                self.set_text(HOST_STATUS, &format!("共享未开启：{reason}"));
                self.updater.observe_remote_sessions(self.host_activity.connected(), self.viewers.len());
                self.refresh_update_controls();
            }
            HostNotice::Connected(owner) => {
                self.viewer_name = None;
                self.extension_tools = Default::default();
                self.extension_tools.owner = Some(owner);
                self.update_host_tool_indicator();
                self.update_session_status(L::viewers_ready.text().into());
                self.updater.observe_remote_sessions(self.host_activity.connected(), self.viewers.len());
                self.refresh_update_controls();
            }
            HostNotice::Participants(participants) => {
                self.participants = participants;
                self.update_host_tool_indicator();
            }
            HostNotice::Session(HostEvent::ViewerIdentity(device)) => {
                self.viewer_name = Some(device.name);
                self.show_session_status();
            }
            HostNotice::Annotation(id, Some((bounds, points))) => {
                if self.annotations.get(&id).is_some_and(|overlay| overlay.bounds() != bounds) {
                    self.annotations.remove(&id);
                }
                match self.annotations.entry(id) {
                    std::collections::btree_map::Entry::Occupied(mut entry) => entry.get_mut().add(points),
                    std::collections::btree_map::Entry::Vacant(entry) => match super::annotation::Overlay::open(bounds) {
                        Ok(overlay) => entry.insert(overlay).add(points),
                        Err(error) => self.update_session_status(format!("本机无法显示标注：{error}")),
                    },
                }
            }
            HostNotice::Annotation(id, None) => {
                self.annotations.remove(&id);
            }
            HostNotice::DisplayError(reason) => self.set_text(HOST_STATUS, &format!("无法读取显示器：{reason}")),
            HostNotice::Session(HostEvent::Streaming(stream)) => {
                self.update_session_status(format!("正在共享 · {} × {} · {}", stream.width, stream.height, stream.settings.summary()));
            }
            HostNotice::Session(HostEvent::Displays { displays, selected, error }) => {
                self.show_displays(displays, Some(selected));
                if let Some(error) = error {
                    self.update_session_status(format!("显示器切换失败：{error}"));
                }
            }
            HostNotice::Session(HostEvent::Effects(effects)) => {
                self.host_effects = effects;
                self.refresh_sharing_summary();
                self.show_session_status();
            }
            HostNotice::Session(HostEvent::LocalDisplaySelected(preference)) => {
                self.settings.shared_display = preference;
                if self.participants.is_empty() {
                    self.active_display = None;
                }
                self.save();
                self.refresh_displays();
            }
            HostNotice::Session(HostEvent::Tool(event)) => {
                if let Some(status) = self.extension_tools.apply(event) {
                    self.update_session_status(status);
                }
                self.update_host_tool_indicator();
            }
            HostNotice::Session(HostEvent::ClipboardStatus(status)) => self.update_session_status(status),
            HostNotice::Session(HostEvent::Paused(true)) => self.update_session_status("控制端已暂停画面，连接保持".into()),
            HostNotice::Session(_) => {}
            HostNotice::Ended(reason) => {
                self.talk_pressed = None;
                self.host_effects = Default::default();
                if self.end_lock.as_ref().is_some_and(|choice| !choice.is_armed()) {
                    self.message(HOST_LOCK_NEXT, BM_SETCHECK, 0, 0);
                    let _ = unsafe { EnableWindow(self.item(HOST_LOCK_NEXT), false) };
                    self.end_lock = None;
                }
                self.viewer_name = None;
                self.extension_tools = Default::default();
                self.update_host_tool_indicator();
                self.active_display = None;
                self.refresh_displays();
                self.set_text(HOST_STATUS, &format!("等待重新连接 · {reason}"));
                self.updater.observe_remote_sessions(self.host_activity.connected(), self.viewers.len());
                self.refresh_update_controls();
            }
        }
        self.refresh_sharing_summary();
    }

    fn show_local_effects_approval(&self, add: quietdesk_core::messages::SessionEffectsState, reply: tokio::sync::oneshot::Sender<bool>) {
        let (question, description) = match (add.muted, add.privacy) {
            (true, true) => (
                w!("允许本次共享开启静音和本机隐私屏？"),
                w!("请先播放持续声音以验证独立回传。本机隐私屏会显示共享状态和退出按钮。可取消控制或停止共享来撤销效果。"),
            ),
            (_, true) => (w!("允许本次共享开启本机隐私屏？"), w!("QuietDesk 会自测控制端是否仍能看到画面。本机隐私屏会标明正在共享，并提供退出按钮。")),
            _ => (w!("允许本次共享静音默认播放设备？"), w!("请先播放持续声音以验证独立回传。可取消控制或停止共享来撤销静音。")),
        };
        let config = TASKDIALOGCONFIG {
            cbSize: size_of::<TASKDIALOGCONFIG>() as u32,
            hwndParent: self.window,
            dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_CALLBACK_TIMER,
            dwCommonButtons: TDCBF_YES_BUTTON | TDCBF_NO_BUTTON,
            pszWindowTitle: w!("QuietDesk · 正在共享"),
            pszMainInstruction: question,
            pszContent: description,
            nDefaultButton: IDNO.0,
            pfCallback: Some(connection_approval_event),
            lpCallbackData: std::ptr::from_ref(&reply) as isize,
            ..Default::default()
        };
        let mut button = 0;
        self.modal_prompt_open.store(true, Ordering::Release);
        let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), None, None) };
        self.modal_prompt_open.store(false, Ordering::Release);
        let _ = reply.send(result.is_ok() && button == IDYES.0);
    }

    fn confirm_direct_files(&self, expired: &dyn Fn() -> bool) -> bool {
        let consent = LocalHardwareConsent { expired };
        let config = TASKDIALOGCONFIG {
            cbSize: size_of::<TASKDIALOGCONFIG>() as u32,
            hwndParent: self.window,
            dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_CALLBACK_TIMER,
            dwCommonButtons: TDCBF_YES_BUTTON | TDCBF_NO_BUTTON,
            pszWindowTitle: w!("QuietDesk · 文件传输"),
            pszMainInstruction: w!("允许持配对码的设备在本次会话传输文件？"),
            pszContent: w!("对方可在“接收文件”目录中上传、下载文件，会话结束或收回后失效。
请用本机的键盘或鼠标确认；远程输入无法同意。"),
            nDefaultButton: IDNO.0,
            pfCallback: Some(local_hardware_approval_event),
            lpCallbackData: std::ptr::from_ref(&consent) as isize,
            ..Default::default()
        };
        let mut button = 0;
        self.modal_prompt_open.store(true, Ordering::Release);
        let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), None, None) };
        self.modal_prompt_open.store(false, Ordering::Release);
        result.is_ok() && button == IDYES.0
    }

    fn show_display_mode_approval(&self, label: &str, restoring: bool, reply: tokio::sync::oneshot::Sender<bool>) {
        if reply.is_closed() || DesktopLease::acquire().initial_status().is_err() {
            return;
        }
        let text = if restoring { wide(label) } else { wide(&format!("{label}。最多 30 分钟，会影响使用此显示器的所有会话。")) };
        let consent = LocalHardwareConsent { expired: &|| reply.is_closed() };
        let config = TASKDIALOGCONFIG {
            cbSize: size_of::<TASKDIALOGCONFIG>() as u32,
            hwndParent: self.window,
            dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_CALLBACK_TIMER,
            dwCommonButtons: TDCBF_YES_BUTTON | TDCBF_NO_BUTTON,
            pszWindowTitle: w!("QuietDesk · 本机显示模式"),
            pszMainInstruction: if restoring { w!("恢复原显示模式？") } else { w!("临时更改正在共享的显示器？") },
            pszContent: PCWSTR(text.as_ptr()),
            nDefaultButton: IDNO.0,
            pfCallback: Some(local_hardware_approval_event),
            lpCallbackData: std::ptr::from_ref(&consent) as isize,
            ..Default::default()
        };
        let mut button = 0;
        self.modal_prompt_open.store(true, Ordering::Release);
        let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), None, None) };
        self.modal_prompt_open.store(false, Ordering::Release);
        let _ = reply.send(result.is_ok() && button == IDYES.0);
    }

    fn show_connection_approval(&self, request: ConnectionApproval) {
        if request.reply.is_closed() {
            return;
        }
        let address = request.address.map_or_else(|| L::unknown_source.text().into(), |address| address.ip().to_string());
        let body = wide(&if super::localization::english() {
            format!(
                "Controller: {} ({address})\nComparison code: {}\n\nCompare the code with the controller’s screen. Approval lets this device connect directly next time.",
                request.name, request.comparison_code
            )
        } else {
            format!(
                "控制端：{}（{address}）\n核对数字：{}\n\n请和控制端核对屏幕上显示的数字。同意后，此设备下次可直接连接。",
                request.name, request.comparison_code
            )
        });
        let buttons = [
            TASKDIALOG_BUTTON { nButtonID: IDYES.0, pszButtonText: L::approve.wide() },
            TASKDIALOG_BUTTON { nButtonID: IDNO.0, pszButtonText: L::deny.wide() },
        ];
        let config = TASKDIALOGCONFIG {
            cbSize: std::mem::size_of::<TASKDIALOGCONFIG>() as u32,
            hwndParent: self.window,
            dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_CALLBACK_TIMER,
            cButtons: buttons.len() as u32,
            pButtons: buttons.as_ptr(),
            pszWindowTitle: L::connection_request.wide(),
            pszMainInstruction: L::approve_prompt.wide(),
            pszContent: PCWSTR(body.as_ptr()),
            nDefaultButton: IDNO.0,
            pfCallback: Some(connection_approval_event),
            lpCallbackData: std::ptr::from_ref(&request.reply) as isize,
            ..Default::default()
        };
        let mut button = 0;
        self.modal_prompt_open.store(true, Ordering::Release);
        let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), None, None) };
        self.modal_prompt_open.store(false, Ordering::Release);
        let _ = request.reply.send(result.is_ok() && button == IDYES.0);
    }

    fn show_authorized_devices(&self) {
        let store = match ApprovedConnections::for_account() {
            Ok(store) => store,
            Err(error) => return self.alert(&error.to_string()),
        };
        let viewers = match store.viewers() {
            Ok(viewers) => viewers,
            Err(error) => return self.alert(&error.to_string()),
        };
        if viewers.is_empty() {
            return self.alert("还没有通过此电脑确认的设备。");
        }
        let labels: Vec<_> = viewers.iter().map(|viewer| wide(&format!("{}（{}）", viewer.name, &viewer.id.simple().to_string()[..8]))).collect();
        let choices: Vec<_> = labels
            .iter()
            .enumerate()
            .map(|(index, label)| TASKDIALOG_BUTTON { nButtonID: 1000 + index as i32, pszButtonText: PCWSTR(label.as_ptr()) })
            .collect();
        let revoke = TASKDIALOG_BUTTON { nButtonID: IDYES.0, pszButtonText: w!("撤销信任") };
        let config = TASKDIALOGCONFIG {
            cbSize: std::mem::size_of::<TASKDIALOGCONFIG>() as u32,
            hwndParent: self.window,
            dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_NO_DEFAULT_RADIO_BUTTON,
            dwCommonButtons: TDCBF_CANCEL_BUTTON,
            pszWindowTitle: w!("QuietDesk · 已授权设备"),
            pszMainInstruction: w!("选择要撤销信任的设备"),
            pszContent: w!("撤销后，该设备下次连接需要重新确认。"),
            cButtons: 1,
            pButtons: &revoke,
            nDefaultButton: IDCANCEL.0,
            cRadioButtons: choices.len() as u32,
            pRadioButtons: choices.as_ptr(),
            ..Default::default()
        };
        let (mut button, mut selection) = (0, 0);
        self.modal_prompt_open.store(true, Ordering::Release);
        let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), Some(&mut selection), None) };
        self.modal_prompt_open.store(false, Ordering::Release);
        if result.is_ok()
            && button == IDYES.0
            && selection >= 1000
            && let Some(viewer) = viewers.get((selection - 1000) as usize)
            && let Err(error) = store.revoke(viewer.id)
        {
            self.alert(&error.to_string());
        }
    }

    fn participant_menu(&self) -> bool {
        let Ok(menu) = (unsafe { CreatePopupMenu() }) else { return false };
        let participants = self.participants.clone();
        let account = self.account.get();
        let notes =
            |id| self.note_offers.get(&id).filter(|offer| !offer.approve.is_closed() && account.as_ref().is_some_and(|account| offer.scope.current(account)));
        let action = unsafe {
            let mut anchor = RECT::default();
            let _ = AppendMenuW(menu, MF_STRING, 1, w!("会话工具…"));
            if participants.iter().any(|viewer| viewer.controls) {
                let _ = AppendMenuW(menu, MF_STRING, 2, w!("临时匹配或恢复本机显示模式…"));
            }
            for (index, viewer) in participants.iter().enumerate() {
                let base = 10 + index * 3;
                let role = if viewer.controls { "键鼠控制" } else { "仅观看" };
                let header = wide(&format!("{}（{}）", viewer.name.replace('&', "&&"), role));
                let _ = AppendMenuW(menu, MF_SEPARATOR, 0, None);
                let _ = AppendMenuW(menu, MF_STRING | MF_GRAYED, 0, PCWSTR(header.as_ptr()));
                let access = if viewer.controls { w!("降为仅观看") } else { w!("交接键鼠控制") };
                let flags = if self.settings.allow_control && !viewer.deny_control { MF_STRING } else { MF_STRING | MF_GRAYED };
                let _ = AppendMenuW(menu, flags, base, access);
                let _ = AppendMenuW(menu, MF_STRING, base + 1, w!("移除观看者"));
                if notes(viewer.id).is_some() {
                    let _ = AppendMenuW(menu, MF_STRING, base + 2, w!("允许本次会后留言…"));
                }
            }
            self.modal_prompt_open.store(true, Ordering::Release);
            let selected = if GetWindowRect(self.item(HOST_SESSION_TOOLS), &mut anchor).is_ok() {
                TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY, anchor.left, anchor.bottom, None, self.window, None).0 as usize
            } else {
                0
            };
            self.modal_prompt_open.store(false, Ordering::Release);
            let _ = DestroyMenu(menu);
            selected
        };
        if action == 2
            && let Some(sharing) = &self.sharing
        {
            let _ = sharing.send(HostCommand::MatchLocalDisplay);
        }
        if let Some(index) = action.checked_sub(10)
            && let Some(viewer) = participants.get(index / 3)
            && let Some(sharing) = &self.sharing
        {
            if index % 3 == 2 {
                if let Some(offer) = notes(viewer.id)
                    && let Some(_consent) = super::app::acquire_local_consent(&offer.input_suspended)
                {
                    let expired = || notes(viewer.id).is_none();
                    let consent = LocalHardwareConsent { expired: &expired };
                    let prompt = wide(&format!("允许 {} 在本次会话成功结束后向本机投递一条留言？", offer.label));
                    let config = TASKDIALOGCONFIG {
                        cbSize: size_of::<TASKDIALOGCONFIG>() as u32,
                        hwndParent: self.window,
                        dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_CALLBACK_TIMER,
                        dwCommonButtons: TDCBF_YES_BUTTON | TDCBF_NO_BUTTON,
                        pszWindowTitle: w!("QuietDesk · 会后留言"),
                        pszMainInstruction: PCWSTR(prompt.as_ptr()),
                        nDefaultButton: IDNO.0,
                        pfCallback: Some(local_hardware_approval_event),
                        lpCallbackData: std::ptr::from_ref(&consent) as isize,
                        ..Default::default()
                    };
                    let mut button = 0;
                    self.modal_prompt_open.store(true, Ordering::Release);
                    let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), None, None) };
                    self.modal_prompt_open.store(false, Ordering::Release);
                    if result.is_ok() && button == IDYES.0 && !expired() {
                        let _ = offer.approve.try_send(());
                    }
                }
                return false;
            }
            let action = if index % 3 == 1 {
                ParticipantAction::Remove
            } else if viewer.controls {
                ParticipantAction::ViewOnly
            } else {
                ParticipantAction::GrantInput
            };
            let _ = sharing.send(HostCommand::Participant(viewer.id, action));
        }
        action == 1
    }

    fn update_host_tool_indicator(&self) {
        use quietdesk_core::session_recording::RecordingStatus;
        let button = match self.extension_tools.recording_status {
            Some(RecordingStatus::Requested { .. }) => "录制申请…",
            Some(RecordingStatus::Approved) => "录制已授权",
            _ => "会话工具",
        };
        let label = if self.participants.len() < 2 { button.to_owned() } else { format!("会话（{}）", self.participants.len()) };
        self.set_text(HOST_SESSION_TOOLS, &label);
        let title = match self.extension_tools.recording_indicator(false) {
            Some(indicator) => format!("QuietDesk {} · {indicator}", env!("QUIETDESK_VERSION")),
            None => format!("QuietDesk {}", env!("QUIETDESK_VERSION")),
        };
        let _ = unsafe { SetWindowTextW(self.window, PCWSTR(wide(&title).as_ptr())) };
    }

    fn update_session_status(&mut self, text: String) {
        self.session_status = text;
        self.show_session_status();
    }

    fn show_session_status(&self) {
        let text = &self.session_status;
        if let Some(name) = &self.viewer_name {
            self.set_text(HOST_STATUS, &format!("{text} · {name}"));
        } else {
            self.set_text(HOST_STATUS, text);
        }
    }

    fn command(&mut self, id: usize, notification: u32) {
        let checked = |main: &Self, id: usize| main.message(id, BM_GETCHECK, 0, 0) == 1;
        let chosen = |main: &Self, id: usize| main.message(id, CB_GETCURSEL, 0, 0).max(0) as usize;
        match (id, notification) {
            (NAV_ACCOUNT, BN_CLICKED) => {
                self.workspace.navigate(NAV_ACCOUNT);
                self.ensure_account();
                self.refresh_account();
            }
            (
                ACCOUNT_PROBE
                | ACCOUNT_PIN
                | ACCOUNT_LOGIN
                | ACCOUNT_LINK_LOGIN
                | ACCOUNT_CODE_LOGIN
                | ACCOUNT_CANCEL_LOGIN
                | ACCOUNT_RENAME
                | ACCOUNT_REMOVE
                | ACCOUNT_ENROLL
                | ACCOUNT_LOOKUP
                | ACCOUNT_WEB
                | ACCOUNT_LOGOUT
                | ACCOUNT_DIRECT
                | ACCOUNT_CONFIRM_DIRECT
                | ACCOUNT_CONNECT
                | ACCOUNT_BOOK_EDIT
                | ACCOUNT_BOOK_GROUPS
                | ACCOUNT_TEAM
                | ACCOUNT_REGISTER
                | ACCOUNT_RESET
                | ACCOUNT_FILES
                | ACCOUNT_NOTES
                | ACCOUNT_MAPPING,
                BN_CLICKED,
            ) => self.account_command(id),
            (TAB_ID_SHARING, BN_CLICKED) => {
                self.workspace.navigate(TAB_ID_SHARING);
                self.refresh_account();
            }
            (TAB_ACCOUNT_LINES, BN_CLICKED) => {
                self.workspace.navigate(TAB_ACCOUNT_LINES);
                self.refresh_account();
            }
            (id, BN_CLICKED) if id == LINE_WEB || id == LINE_PREV || id == LINE_NEXT || account_lines::command(id).is_some() => self.line_command(id),
            (LINE_PUBLIC_MODE, CBN_SELCHANGE) => self.line_command(LINE_PUBLIC_MODE),
            (ID_OPEN, BN_CLICKED) => self.show_id_connection(None),
            (ID_CANCEL, BN_CLICKED) => {
                self.set_text(ID_SECRET, "");
                self.workspace.select(Page::Devices);
            }
            (ID_CONNECT, BN_CLICKED) => self.connect_by_id(),
            (ID_POLICY_INFO, BN_CLICKED) => self.show_id_policy(),
            (ID_LIST_BACK, BN_CLICKED) => self.workspace.select(Page::IdSharing),
            (ID_MANAGE_LISTS | ID_LIST_REFRESH | ID_LIST_ADD | ID_LIST_REMOVE | ID_VISIT_BLOCK | ID_VISIT_REPORT, BN_CLICKED)
            | (ID_LIST_MODE | ID_ROSTER_GROUP, CBN_SELCHANGE) => self.id_roster_command(id),
            (ID_ROSTER, LBN_SELCHANGE) => {
                if let Some(state) = self.account.get().and_then(|account| account.snapshot())
                    && let Some(settings) = &state.id_connect
                {
                    self.refresh_id_roster(&state, settings);
                }
            }
            (ID_COPY_NID | ID_TOGGLE_CODE | ID_COPY_CODE | ID_REFRESH | ID_SET_FIXED | ID_CLEAR_FIXED | ID_LOCK_AFTER, BN_CLICKED) => self.id_setting(id),
            (ID_PERMISSION | ID_VERIFY | ID_STYLE | ID_ROTATE, CBN_SELCHANGE) => self.id_setting(id),
            (ACCOUNT_MINE, LBN_DBLCLK) => self.account_command(ACCOUNT_CONNECT),
            (ACCOUNT_MINE, LBN_SELCHANGE) => self.refresh_account_connect(),
            (NEW_CONNECTION | NEW_CONNECTION_PAGE, BN_CLICKED) => self.new_connection(),
            (CONTINUE_CONNECTION, BN_CLICKED) => self.show_connection_form(),
            (CANCEL_CONNECTION, BN_CLICKED) => {
                self.reset_draft();
                self.workspace.select(if self.selected().is_some() { Page::Detail } else { Page::Devices });
            }
            (SYSTEM_CLIENT, BN_CLICKED) => {
                self.modal_prompt_open.store(true, Ordering::Release);
                let result = super::system_client::show(self.window);
                self.modal_prompt_open.store(false, Ordering::Release);
                if result.is_err() {
                    self.alert("无法打开外部协议连接窗口。");
                }
            }
            (MANUAL_RELAY, BN_CLICKED) => {
                self.modal_prompt_open.store(true, Ordering::Release);
                let result = relay_dialog::manual(self.window);
                self.modal_prompt_open.store(false, Ordering::Release);
                match result {
                    Ok(Some((target, key))) => {
                        let target = ViewerTarget::relayed(target);
                        match canvas::open(
                            &self.runtime,
                            self.window,
                            ViewerLaunch::ordinary(target, Some(key), None),
                            &self.settings,
                            self.local_identity.clone(),
                            self.auto_reconnect.subscribe(),
                        ) {
                            Ok(window) => self.viewers.push((window, None)),
                            Err(error) => self.alert(&format!("无法打开远程窗口：{error}")),
                        }
                    }
                    Ok(None) => self.set_text(DEVICE_DETAIL, "已取消手动中继连接。"),
                    Err(error) => self.alert(&format!("无法打开手动中继窗口：{error}")),
                }
            }
            (LAN_DISCOVER, BN_CLICKED) => {
                self.discover_lan();
            }
            (LAN_WAKE, BN_CLICKED) => {
                self.modal_prompt_open.store(true, Ordering::Release);
                let result = super::lan_tools::wake(self.window);
                self.modal_prompt_open.store(false, Ordering::Release);
                match result {
                    Ok(Some(message)) => self.set_text(DEVICE_DETAIL, message),
                    Ok(None) => self.set_text(DEVICE_DETAIL, "已取消局域网唤醒。"),
                    Err(error) => self.alert(&error),
                }
            }
            (OUTBOUND_PROXY, BN_CLICKED) => {
                self.modal_prompt_open.store(true, Ordering::Release);
                let result = super::outbound_proxy::edit(self.window, &mut self.settings);
                self.modal_prompt_open.store(false, Ordering::Release);
                match result {
                    Ok(true) => self.alert("代理设置已保存。退出并重新打开 QuietDesk 后生效。"),
                    Ok(false) => {}
                    Err(error) => self.alert(&error),
                }
            }
            (DIRECT_MODE | TAILNET_MODE, BN_CLICKED) => self.select_connection_mode(id == TAILNET_MODE),
            (SYNCED_RELAY_MODE | OPEN_SYNCED_RELAY, BN_CLICKED) => self.show_synced_relay(),
            (ADDRESS | PORT | CODE, EN_CHANGE) => {
                self.on_connection_field_changed(id);
                if id == ADDRESS {
                    self.workspace.account_destination(self.text(ADDRESS).split_once(':').is_some_and(|(prefix, _)| prefix.eq_ignore_ascii_case("qd")));
                }
            }
            (SEARCH_DEVICES, EN_CHANGE) => self.refresh_device_list(),
            (RECENT_SCOPE | ALL_SCOPE, BN_CLICKED) => {
                self.workspace.set_all_records(id == ALL_SCOPE);
                self.set_text(SEARCH_DEVICES, "");
                self.refresh_device_list();
            }
            (DETAIL_CONNECT, BN_CLICKED) => self.connect_selected(),
            (DETAIL_EDIT, BN_CLICKED) => {
                if let Some(index) = self.selected() {
                    self.edit_record(&self.settings.connections[index]);
                }
            }
            (DETAIL_MENU, BN_CLICKED) => self.device_menu(),
            (DETAIL_OPTIONS | DETAIL_DISPLAY | DETAIL_TRANSPORT, BN_CLICKED) => {
                let options = match id {
                    DETAIL_TRANSPORT => DetailOptions::Transport,
                    DETAIL_OPTIONS if self.workspace.detail_options() != DetailOptions::Overview => DetailOptions::Overview,
                    _ => DetailOptions::Display,
                };
                self.workspace.set_detail_options(options);
                self.refresh_device_heading();
            }
            (NEW_OPTIONS | DRAFT_DISPLAY, BN_CLICKED) => self.workspace.select(Page::DraftDisplay),
            (DRAFT_TRANSPORT, BN_CLICKED) => self.workspace.select(Page::DraftTransport),
            (RETURN_CONNECTION, BN_CLICKED) => self.show_connection_form(),
            (DETAIL_SETTINGS, BN_CLICKED) => self.workspace.select(Page::Defaults),
            (DETAIL_READY, BN_CLICKED) => self.device_readiness(),
            (MANAGE_RECORDS | FINISH_MANAGING, BN_CLICKED) => {
                self.workspace.select(if id == MANAGE_RECORDS { Page::ManageRecords } else { Page::Devices });
                self.refresh_device_list();
            }
            (DIAGNOSTIC_EXPORT, BN_CLICKED) => super::diagnostic_export::preview(self.window),
            (PRIVACY_SHARING, BN_CLICKED) => self.workspace.select(Page::Sharing),
            (APP_LANGUAGE, BN_CLICKED) => self.choose_language(),
            (ABOUT, BN_CLICKED) => {
                let version = &self.updater.config.current_version;
                let build = self.updater.config.current_build;
                let description =
                    if english() { format!("QuietDesk\nVersion {version} (Build {build})") } else { format!("QuietDesk\n版本 {version}（Build {build}）") };
                self.modal_prompt_open.store(true, Ordering::Release);
                unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(&description).as_ptr()), L::about_title.wide(), MB_OK | MB_ICONINFORMATION) };
                self.modal_prompt_open.store(false, Ordering::Release);
            }
            (NAV_DEVICES, BN_CLICKED) => {
                let has_entry = unsafe { GetWindowTextLengthW(self.item(ADDRESS)) != 0 || GetWindowTextLengthW(self.item(CODE)) != 0 };
                self.workspace.set_draft_available(has_entry || self.text(PORT) != self.settings.port.to_string());
                self.workspace.navigate(id);
                if self.host_code_visible {
                    self.host_code_visible = false;
                    self.refresh_host_code();
                }
                self.refresh_device_list();
            }
            (
                NAV_SHARING | NAV_NETWORK | NAV_SETTINGS | TAB_SHARING | TAB_HOST_QUALITY | TAB_BACKGROUND | TAB_KEYBOARD | TAB_DEFAULTS | TAB_PRIVACY
                | TAB_UPDATES | TAB_TAILSCALE,
                BN_CLICKED,
            ) => {
                self.workspace.navigate(id);
                if self.managed_install && self.workspace.page() == Page::Updates {
                    self.refresh_update_controls();
                }
                if self.host_code_visible && self.workspace.page() != Page::Sharing {
                    self.host_code_visible = false;
                    self.refresh_host_code();
                }
            }
            (CONNECT, BN_CLICKED) => self.connect(),
            (TAILSCALE_LOGIN | HEADSCALE_LOGIN, BN_CLICKED) => {
                let source = if id == TAILSCALE_LOGIN { TailnetSource::Official } else { TailnetSource::Custom };
                if self.tailnet.login(source) {
                    self.set_tailnet_enabled(source, true);
                }
                self.refresh_tailnet_controls();
            }
            (TAILSCALE_DISABLE | HEADSCALE_DISABLE, BN_CLICKED) => {
                let source = if id == TAILSCALE_DISABLE { TailnetSource::Official } else { TailnetSource::Custom };
                self.tailnet.disable(source);
                self.set_tailnet_enabled(source, false);
                self.refresh_tailnet_controls();
            }
            (TAILSCALE_LOGOUT | HEADSCALE_LOGOUT, BN_CLICKED) => {
                let source = if id == TAILSCALE_LOGOUT { TailnetSource::Official } else { TailnetSource::Custom };
                self.tailnet.logout(source);
                self.refresh_tailnet_controls();
            }
            (TAILSCALE_COPY | HEADSCALE_COPY, BN_CLICKED) => {
                let source = if id == TAILSCALE_COPY { TailnetSource::Official } else { TailnetSource::Custom };
                let address = self.tailnet.address(source);
                if !address.is_empty()
                    && let Err(error) = clipboard::set_text(address)
                {
                    self.alert(&format!("无法复制地址：{error}"));
                }
            }
            (HEADSCALE_SAVE, BN_CLICKED) => {
                match self.tailnet.set_custom_control_url(&self.text(HEADSCALE_URL)) {
                    Ok(url) => {
                        self.set_text(HEADSCALE_URL, &url);
                        if url.is_empty() {
                            self.settings.headscale_enabled = false;
                        }
                        self.settings.headscale_control_url = url;
                        self.save();
                    }
                    Err(error) => self.alert(error),
                }
                self.refresh_tailnet_controls();
            }
            (SHARED_DISPLAY, CBN_SELCHANGE) => {
                let choices = shared_display_choices(&self.displays, self.active_display, self.settings.shared_display);
                if let Ok(index) = usize::try_from(self.message(id, CB_GETCURSEL, 0, 0))
                    && let Some(choice) = choices.get(index)
                {
                    self.select_shared_display(choice.id);
                }
            }
            (AUTO_RECONNECT | DRAFT_RECONNECT, BN_CLICKED) => {
                let enabled = checked(self, id);
                self.settings.auto_reconnect = enabled;
                self.message(if id == AUTO_RECONNECT { DRAFT_RECONNECT } else { AUTO_RECONNECT }, BM_SETCHECK, usize::from(enabled), 0);
                self.auto_reconnect.send_replace(enabled);
                self.refresh_device_heading();
                self.save();
            }
            (RECENT, LBN_SELCHANGE | LBN_DBLCLK) => {
                if let Ok(index) = usize::try_from(self.message(RECENT, LB_GETCURSEL, 0, 0))
                    && self.open_device(index)
                    && notification == LBN_DBLCLK
                {
                    self.connect_selected();
                }
            }
            (DEVICE_TABLE | OPEN_DEVICE, BN_CLICKED) => {
                let index = self.table_selection();
                if let Some(index) = index
                    && self.open_device(index)
                {
                    let _ = unsafe { SetFocus(Some(self.item(DETAIL_CONNECT))) };
                }
            }
            (FORGET, BN_CLICKED) => {
                let index = if self.workspace.page() == Page::ManageRecords { self.table_selection() } else { self.selected() };
                if let Some(index) = index {
                    self.forget_record(index);
                }
            }
            (SHARE, BN_CLICKED) => self.toggle_sharing(),
            (HOST_LOCK_NEXT, BN_CLICKED) if self.sharing.is_some() => {
                if let Some(choice) = self.end_lock.take() {
                    choice.cancel();
                }
                self.message(HOST_LOCK_NEXT, BM_SETCHECK, 0, 0);
                let _ = unsafe { EnableWindow(self.item(HOST_LOCK_NEXT), false) };
            }
            (HOST_SHOW_CODE, BN_CLICKED) => {
                self.host_code_visible = !self.host_code_visible;
                self.refresh_host_code();
            }
            (HOST_CODE_INFO, BN_CLICKED) => {
                self.alert("配对码会以当前 Windows 账户的加密保护存储。请只与受信任的设备共享配对码。重新生成后，其他设备需使用新配对码。");
            }
            (HOST_QR_CODE, BN_CLICKED) => self.show_qr_code(),
            (AUTHORIZED_DEVICES, BN_CLICKED) => self.show_authorized_devices(),
            (HOST_SESSION_TOOLS, BN_CLICKED) => {
                if !self.participants.is_empty() && !self.participant_menu() {
                    return;
                }
                let view = self.extension_tools.clone();
                let sharing = self.sharing.clone();
                self.modal_prompt_open.store(true, Ordering::Release);
                let command = view.host_command(self.window);
                self.modal_prompt_open.store(false, Ordering::Release);
                match (command, sharing) {
                    (Some(super::session_tools::HostChoice::DirectFiles(false)), Some(sharing)) => {
                        let _ = sharing.send(HostCommand::AllowDirectFiles(None));
                    }
                    (Some(super::session_tools::HostChoice::DirectFiles(true)), Some(sharing)) => {
                        // A viewer holding input control reaches the list above, so only a local keyboard or mouse opens files.
                        if let Some(owner) = view.owner
                            && self.confirm_direct_files(&|| sharing.is_closed())
                        {
                            let _ = sharing.send(HostCommand::AllowDirectFiles(Some(owner)));
                        }
                    }
                    (Some(super::session_tools::HostChoice::Tool(command)), Some(sharing)) => {
                        if let Some(snapshot) = view.snapshot {
                            let _ = sharing.send(HostCommand::Tool(snapshot.session_id, command));
                        }
                    }
                    _ => {}
                }
            }
            (COPY_CODE, BN_CLICKED) => {
                if let Some(code) = self.settings.host_code.as_deref().and_then(unprotect)
                    && let Err(error) = clipboard::set_text(&code)
                {
                    self.alert(&error.to_string());
                }
            }
            (NEW_CODE, BN_CLICKED) => {
                if self.sharing.is_some() {
                    return self.alert("请先停止共享，再重新生成配对码");
                }
                self.modal_prompt_open.store(true, Ordering::Release);
                let confirm = unsafe {
                    MessageBoxW(
                        Some(self.window),
                        w!("重新生成后，原配对码立即失效，其他设备需要改用新的配对码。继续吗？"),
                        w!("QuietDesk"),
                        MB_OKCANCEL | MB_ICONQUESTION,
                    )
                };
                self.modal_prompt_open.store(false, Ordering::Release);
                if confirm == IDOK {
                    self.new_host_key();
                }
            }
            (RESTART_AS_ADMIN, BN_CLICKED) => {
                if !inject::is_process_elevated() {
                    match inject::restart_as_administrator(self.window) {
                        Ok(()) => {
                            let _ = unsafe { PostMessageW(Some(self.window), WM_CLOSE, WPARAM(0), LPARAM(0)) };
                        }
                        Err(error) => self.set_text(HOST_PRIVILEGE, &error),
                    }
                }
            }
            (ALLOW_CONTROL, BN_CLICKED) => {
                self.settings.allow_control = checked(self, id);
                if let Some(sharing) = &self.sharing {
                    if !self.settings.allow_control
                        && self.host_activity.connected()
                        && let Some(choice) = self.end_lock.take()
                    {
                        choice.cancel();
                        self.message(HOST_LOCK_NEXT, BM_SETCHECK, 0, 0);
                        let _ = unsafe { EnableWindow(self.item(HOST_LOCK_NEXT), false) };
                    }
                    let _ = sharing.send(HostCommand::AllowControl(self.settings.allow_control));
                }
                self.save();
            }
            (ALLOW_CLIPBOARD, BN_CLICKED) => {
                self.settings.clipboard = checked(self, id);
                self.save();
                if let Some(sharing) = &self.sharing {
                    let _ = sharing.send(HostCommand::Clipboard(self.settings.clipboard));
                }
            }
            (VIEWER_QUALITY | DRAFT_QUALITY, CBN_SELCHANGE) => {
                self.settings.viewer_quality = chosen(self, id);
                self.message(if id == VIEWER_QUALITY { DRAFT_QUALITY } else { VIEWER_QUALITY }, CB_SETCURSEL, self.settings.viewer_quality, 0);
                self.refresh_device_heading();
                self.save();
            }
            (QUALITY_LIMIT, CBN_SELCHANGE) => {
                self.settings.quality_limit = chosen(self, id);
                self.save();
            }
            (PC_MODIFIERS, CBN_SELCHANGE) => {
                self.settings.pc_modifiers = if chosen(self, id) == 0 { PcModifierMapping::Standard } else { PcModifierMapping::ControlAsCommand };
                self.save();
            }
            (MAC_MODIFIERS, CBN_SELCHANGE) => {
                self.settings.mac_modifiers = if chosen(self, id) == 0 { MacModifierMapping::CommandAsControl } else { MacModifierMapping::Standard };
                self.save();
            }
            (MACHINE_ID, EN_CHANGE) if self.managed_install => self.refresh_machine_controls(),
            (MACHINE_DISABLE | MACHINE_RESERVE | MACHINE_DEVICE | MACHINE_LOOKUP | MACHINE_CONFIRM | MACHINE_REVOKE, BN_CLICKED) if self.managed_install => {
                self.machine_command(id)
            }
            (UPDATE_ACTION, BN_CLICKED) if self.managed_install => self.refresh_update_controls(),
            (UPDATE_ACTION, BN_CLICKED) => {
                use super::update::UpdaterState;
                match self.updater.state {
                    UpdaterState::Checking | UpdaterState::Downloading | UpdaterState::Verifying => {
                        self.updater.cancel();
                        self.refresh_update_controls();
                    }
                    UpdaterState::Ready => self.trigger_manual_install(),
                    UpdaterState::Available => {
                        if let Some(url) = self.updater.manual_release_url.clone() {
                            if let Err(err) = super::update::open_verified_release_url(&url) {
                                self.alert(&err);
                            }
                        } else {
                            let immediate = !self.host_activity.connected();
                            self.updater.start_download_and_stage(self.window, WM_UPDATE_EVENT, false, immediate);
                            self.refresh_update_controls();
                        }
                    }
                    UpdaterState::Idle | UpdaterState::UpToDate | UpdaterState::Failed => {
                        self.updater.start_check(self.window, WM_UPDATE_EVENT, true);
                        self.refresh_update_controls();
                    }
                    UpdaterState::Installing => {}
                }
            }
            (UPDATE_NOTES, BN_CLICKED) => self.show_update_notes(),
            (AUTO_CHECK_UPDATES, BN_CLICKED) => {
                let enabled = checked(self, id);
                self.settings.auto_check_updates = enabled;
                if !enabled && self.settings.auto_install_updates {
                    self.settings.auto_install_updates = false;
                }
                self.save();
                self.refresh_update_controls();
            }
            (AUTO_INSTALL_UPDATES, BN_CLICKED) => {
                let enabled = checked(self, id);
                self.settings.auto_install_updates = enabled;
                if enabled && !self.settings.auto_check_updates {
                    self.settings.auto_check_updates = true;
                }
                self.save();
                if enabled && self.updater.manifest.is_none() && !self.updater.busy() && !self.host_activity.connected() && self.viewers.is_empty() {
                    self.updater.start_check(self.window, WM_UPDATE_EVENT, false);
                }
                self.tick_updater();
            }
            _ => {}
        }
    }

    fn dispatch_event(&mut self, message: u32, wparam: WPARAM, lparam: LPARAM) {
        match message {
            WM_COMMAND => self.command(wparam.0 & 0xFFFF, ((wparam.0 >> 16) & 0xFFFF) as u32),
            WM_HOST_NOTICE => {
                let notices = std::mem::take(&mut *self.notices.lock().unwrap());
                for notice in notices {
                    self.host_notice(notice);
                }
            }
            WM_UPDATE_EVENT => {
                let events = std::mem::take(&mut *self.updater.events.lock().unwrap());
                let mut should_save = false;
                let mut immediate_install = false;
                for event in events {
                    let (save, install_now) = self.updater.handle_worker_event(event, &mut self.settings);
                    should_save |= save;
                    immediate_install |= install_now;
                }
                if should_save {
                    self.save();
                }
                self.refresh_update_controls();
                if immediate_install {
                    self.trigger_manual_install();
                } else {
                    self.tick_updater();
                }
            }
            WM_TIMER if wparam.0 == TIMER_UPDATE_TICK => self.tick_updater(),
            WM_TIMER if wparam.0 == TIMER_TAILNET_TICK => {
                for source in self.tailnet.tick() {
                    self.set_tailnet_enabled(source, false);
                }
                self.refresh_tailnet_controls();
                self.refresh_account();
                self.refresh_privilege_status();
                self.poll_synced_relay_probe();
            }
            WM_DISPLAYCHANGE => {
                self.refresh_displays();
                if let Some(sharing) = &self.sharing {
                    let _ = sharing.send(HostCommand::RefreshDisplays);
                }
            }
            WM_CANVAS_RECORDS => self.remember_viewer_updates(wparam.0),
            WM_ID_SECRET_REQUIRED => {
                if let Some((_, nid, _)) =
                    self.viewers.iter().find(|(viewer, _)| viewer.window.0 as usize == wparam.0).and_then(|(_, history)| history.as_ref()?.account.as_ref())
                {
                    self.show_id_connection(Some(*nid));
                    let _ = unsafe { SetForegroundWindow(self.window) };
                }
            }
            WM_CANVAS_OPEN_DISPLAY => {
                if let Some((source, _)) = self.viewers.iter().find(|(viewer, _)| viewer.window.0 as usize == wparam.0)
                    && let Ok(id) = u32::try_from(lparam.0)
                {
                    match unsafe { canvas::open_display_window(source.window, id, &self.settings, self.auto_reconnect.subscribe()) } {
                        Ok(Some(window)) => {
                            self.viewers.push((window, None));
                            self.updater.observe_remote_sessions(self.host_activity.connected(), self.viewers.len());
                            self.refresh_update_controls();
                        }
                        Ok(None) => {}
                        Err(error) => {
                            let message = wide(&format!("无法打开显示器窗口：{error}"));
                            unsafe { MessageBoxW(Some(self.window), PCWSTR(message.as_ptr()), w!("显示器"), MB_OK | MB_ICONWARNING) };
                        }
                    }
                }
            }
            WM_CANVAS_CLOSED => {
                self.remember_viewer_updates(wparam.0);
                self.viewers.retain(|(viewer, _)| viewer.window.0 as usize != wparam.0);
                self.updater.observe_remote_sessions(self.host_activity.connected(), self.viewers.len());
                self.refresh_update_controls();
            }
            WM_CAPS_PREFERENCE => {
                self.settings.caps_forwarding = wparam.0 != 0;
                self.save();
            }
            _ => {}
        }
    }

    fn remember_viewer_updates(&mut self, window: usize) {
        let Some((viewer, _)) = self.viewers.iter().find(|(viewer, _)| viewer.window.0 as usize == window) else { return };
        for update in viewer.take_record_updates() {
            match update {
                RecordUpdate::Connected(host) => self.remember_viewer(window, host),
                RecordUpdate::Quality { peer, scenario } => self.remember_video_preset(window, peer, scenario.map(|scenario| scenario.id().to_owned())),
            }
        }
    }

    fn remember_video_preset(&mut self, window: usize, peer: Uuid, preset: Option<String>) {
        let Some(history) = self.viewers.iter_mut().find_map(|(viewer, history)| (viewer.window.0 as usize == window).then_some(history.as_mut()).flatten())
        else {
            return;
        };
        if !history.confirmed || history.connection.device_id != Some(peer) {
            return;
        }
        let Some(index) = self.settings.connections.iter().position(|record| same_saved_record(record, &history.connection)) else {
            return;
        };
        let record = &mut self.settings.connections[index];
        if record.video_preset_id == preset {
            return;
        }
        let previous = std::mem::replace(&mut record.video_preset_id, preset.clone());
        if let Err(error) = self.settings.save() {
            self.settings.connections[index].video_preset_id = previous;
            self.alert(&error.to_string());
            return;
        }
        history.connection.video_preset_id = preset;
    }

    fn remember_viewer(&mut self, window: usize, host: canvas::ConnectedHost) {
        let mut selection = self.selected().map(|index| self.settings.connections[index].clone());
        let Some(history) = self.viewers.iter_mut().find_map(|(viewer, history)| (viewer.window.0 as usize == window).then_some(history.as_mut()).flatten())
        else {
            return;
        };
        if let Some((member, _, remember)) = history.account.as_ref() {
            if *remember
                && !history.confirmed
                && let Some(account) = host.account
            {
                if !account.device.name.is_empty() {
                    history.connection.name = account.device.name;
                }
                let peer = account.device.uuid;
                history.connection.device_id = Some(peer);
                let trust = if let Some(credential) = account.trust.as_ref() {
                    match SavedIdTrust::store(member.clone(), peer, credential) {
                        Ok(trust) => Some(trust),
                        Err(error) => {
                            self.alert(&error.to_string());
                            return;
                        }
                    }
                } else {
                    self.settings
                        .connections
                        .iter()
                        .find(|known| known.address == history.connection.address && known.device_id == Some(peer))
                        .and_then(|known| known.id_trust.as_ref())
                        .filter(|trust| trust.matches(member, peer))
                        .cloned()
                };
                history.connection.id_trust = trust;
                let previous = self.settings.connections.clone();
                self.settings.remember(history.connection.clone());
                if let Err(error) = self.settings.save() {
                    self.settings.connections = previous;
                    self.alert(&error.to_string());
                    return;
                }
                history.confirmed = true;
                self.refresh_recent(selection.as_ref());
            }
            return;
        }
        let mut connection = history.connection.clone();
        let route_changed = connection.tailnet_source != host.tailnet_source || connection.tailnet_control_url != host.tailnet_control_url;
        if history.confirmed && !route_changed && connection.device_id == host.id {
            return;
        }

        let known = if history.confirmed { Some(&history.connection) } else { history.previous.as_ref() };
        let index = known.and_then(|known| self.settings.connections.iter().position(|record| same_saved_record(record, known)));
        // QuietDesk must not recreate a device the user removed during an existing session.
        if history.confirmed && index.is_none() {
            return;
        }
        connection.name = host.name;
        connection.device_id = host.id;
        connection.tailnet_source = host.tailnet_source;
        connection.tailnet_control_url = host.tailnet_control_url;
        connection.video_preset_id = None;

        let selected_previous = selection.as_ref().filter(|selected| index.is_some_and(|index| same_saved_record(selected, &self.settings.connections[index])));
        let previous_records = self.settings.connections.clone();
        if let Some(index) = index
            && host.id.is_some()
            && self.settings.connections[index].device_id == host.id
        {
            connection.video_preset_id = self.settings.connections.remove(index).video_preset_id;
        }
        self.settings.remember(connection);
        if let Err(error) = self.settings.save() {
            self.settings.connections = previous_records;
            self.alert(&error.to_string());
            return;
        }
        history.confirmed = true;
        history.connection = self.settings.connections[0].clone();
        history.previous = None;
        if selected_previous.is_some_and(|selected| self.settings.connections.iter().all(|record| !same_saved_record(selected, record))) {
            selection = Some(history.connection.clone());
        }
        self.refresh_recent(selection.as_ref());
    }

    fn initialize_controls(&mut self) {
        self.account.set_synced_relay_enabled(self.settings.synced_relay_enabled);
        let fill = |id: usize, labels: &[&str], selected: usize| {
            for label in labels {
                self.message(id, CB_ADDSTRING, 0, wide(label).as_ptr() as isize);
            }
            self.message(id, CB_SETCURSEL, selected.min(labels.len() - 1), 0);
        };
        for id in [VIEWER_QUALITY, DRAFT_QUALITY] {
            fill(id, &VIEWER_QUALITIES.map(|(label, _)| label), self.settings.viewer_quality);
        }
        fill(QUALITY_LIMIT, &QUALITY_LIMITS.map(|(label, _)| label), self.settings.quality_limit);
        for (id, _, choices) in ID_CHOICES {
            fill(id, &choices.iter().map(|(_, label)| *label).collect::<Vec<_>>(), 0);
        }
        fill(ID_LIST_MODE, &ListMode::ALL.map(ListMode::label), 0);
        fill(ID_ROSTER_GROUP, &["最近来访", "黑名单", "白名单"], 0);
        for id in [ID_SECRET, ID_FIXED, ACCOUNT_PASSWORD] {
            self.message(id, EM_SETPASSWORDCHAR, '•' as usize, 0);
        }
        fill(
            PC_MODIFIERS,
            &["标准：Ctrl=⌃ Alt=⌥ Win=⌘", "左 Ctrl 作为 ⌘，右 Ctrl 仍为 ⌃"],
            usize::from(self.settings.pc_modifiers != PcModifierMapping::Standard),
        );
        fill(
            MAC_MODIFIERS,
            &["⌘ 与 ⌃ 都作为 Ctrl，右 ⌘ 作为 Win 键", "标准：⌃=Ctrl ⌥=Alt ⌘=Win 键"],
            usize::from(self.settings.mac_modifiers != MacModifierMapping::CommandAsControl),
        );
        self.refresh_id_connect(None);
        self.message(ALLOW_CONTROL, BM_SETCHECK, usize::from(self.settings.allow_control), 0);
        self.refresh_displays();
        for id in [AUTO_RECONNECT, DRAFT_RECONNECT] {
            self.message(id, BM_SETCHECK, usize::from(self.settings.auto_reconnect), 0);
        }
        self.message(ALLOW_CLIPBOARD, BM_SETCHECK, usize::from(self.settings.clipboard), 0);
        self.refresh_host_code();
        self.refresh_recent(None);
        if !self.settings.connections.is_empty() {
            self.workspace.select(Page::Devices);
        }
        self.refresh_update_controls();
        self.set_text(HEADSCALE_URL, &self.settings.headscale_control_url);
        if self.settings.tailscale_enabled {
            self.tailnet.restore(TailnetSource::Official);
        }
        if !self.settings.headscale_control_url.is_empty()
            && self.tailnet.set_custom_control_url(&self.settings.headscale_control_url).is_ok()
            && self.settings.headscale_enabled
        {
            self.tailnet.restore(TailnetSource::Custom);
        }
        self.refresh_tailnet_controls();
        self.refresh_privilege_status();
    }

    fn refresh_privilege_status(&self) {
        let elevated = inject::is_process_elevated();
        let text = if elevated {
            L::privilege_admin_hint.text()
        } else if inject::uipi_blocked_count() > 0 {
            L::privilege_uipi_blocked_hint.text()
        } else {
            L::privilege_standard_hint.text()
        };
        self.set_text(HOST_PRIVILEGE, text);
        self.set_text(RESTART_AS_ADMIN, if elevated { L::running_as_admin.text() } else { L::restart_as_admin.text() });
        let _ = unsafe { EnableWindow(self.item(RESTART_AS_ADMIN), !elevated) };
    }

    fn hide_legacy_controls(&self) {
        unsafe extern "system" fn hide_child(child: HWND, parent_raw: LPARAM) -> windows::core::BOOL {
            let parent = HWND(parent_raw.0 as *mut core::ffi::c_void);
            if unsafe { GetParent(child) }.ok() == Some(parent) {
                let mut class_buf = [0u16; 64];
                let len = unsafe { GetClassNameW(child, &mut class_buf) };
                let class_name = from_wide(&class_buf[..len.max(0) as usize]);
                if !class_name.starts_with("Chrome_") {
                    let _ = unsafe { ShowWindow(child, SW_HIDE) };
                }
            }
            windows::core::BOOL(1)
        }
        let _ = unsafe { EnumChildWindows(Some(self.window), Some(hide_child), LPARAM(self.window.0 as isize)) };
    }

    fn webview_snapshot(&self) -> Value {
        let elevated = inject::is_process_elevated();
        let uipi_count = inject::uipi_blocked_count();
        let privilege_hint = if elevated {
            L::privilege_admin_hint.text()
        } else if uipi_count > 0 {
            L::privilege_uipi_blocked_hint.text()
        } else {
            L::privilege_standard_hint.text()
        };

        let record_ids = self.webview_records.borrow_mut().refresh(&self.settings.connections);
        let saved_devices: Vec<Value> = self
            .settings
            .connections
            .iter()
            .zip(record_ids)
            .map(|(record, id)| {
                let label = if record.name.is_empty() { record.address.clone() } else { record.name.clone() };
                json!({
                    "recordId": id,
                    "name": label,
                    "address": record.address,
                    "port": record.port,
                    "route": record.route_label(),
                    "hasCode": !record.code.is_empty(),
                })
            })
            .collect();

        let display_choices = shared_display_choices(&self.displays, self.active_display, self.settings.shared_display);

        let account_snapshot = self.account.get().and_then(|account| account.snapshot());
        let directory_id = self.webview_directory.borrow_mut().update(account_snapshot.as_deref());
        let account_devices: Vec<Value> = account_snapshot
            .as_ref()
            .filter(|_| directory_id.is_some())
            .map(|snap| {
                snap.devices
                    .iter()
                    .map(|item| {
                        json!({
                            "uuid": item.device.uuid,
                            "name": item.device.name,
                            "nid": item.device.nid,
                            "online": matches!(item.status, DeviceStatus::Connectable),
                            "local": item.local,
                            "status": item.status.label(),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();

        let account_lines_json: Vec<Value> = account_snapshot
            .as_ref()
            .map(|snap| {
                snap.lines
                    .iter()
                    .map(|line| {
                        json!({
                            "name": line.name,
                            "kind": line.kind,
                            "state": line.state,
                            "message": line.message,
                            "ip": line.ip,
                            "latencyMs": line.latency_ms,
                            "enabled": line.enabled,
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();

        let id_connect_json = account_snapshot.as_ref().and_then(|snap| snap.id_connect.as_ref()).map(|id| {
            json!({
                "available": id.available,
                "reason": id.reason,
                "code": id.code,
                "permission": id.permission,
                "verify": id.verify,
                "hasPassword": id.has_password,
                "lockAfterSession": id.lock_after_session,
            })
        });

        let account_json = json!({
            "configured": self.settings.account_configured,
            "signedIn": account_snapshot.as_ref().is_some_and(|s| s.account.is_some()),
            "serverUrl": account_snapshot.as_ref().map(|s| s.server.url.as_str()).unwrap_or(""),
            "serverName": account_snapshot.as_ref().map(|s| s.server.name.as_str()).unwrap_or(""),
            "username": account_snapshot.as_ref().and_then(|s| s.account.as_ref()).map(|a| a.username.as_str()).unwrap_or(""),
            "displayName": account_snapshot.as_ref().and_then(|s| s.account.as_ref()).map(|a| a.name.as_str()).unwrap_or(""),
            "deviceName": account_snapshot.as_ref().map(|s| s.device.name.as_str()).unwrap_or(""),
            "nid": account_snapshot.as_ref().map(|s| s.device.nid).unwrap_or(0),
            "status": self.text(ACCOUNT_STATUS),
            "idConnect": id_connect_json,
            "directoryId": directory_id,
            "devices": account_devices,
            "lines": account_lines_json,
        });

        json!({
            "theme": if super::workspace_style::system_prefers_dark() { "dark" } else { "light" },
            "version": env!("QUIETDESK_VERSION"),
            "activeViewers": self.viewers.len(),
            "privilege": {
                "elevated": elevated,
                "uipiBlockedCount": uipi_count,
                "hint": privilege_hint,
                "buttonLabel": if elevated { L::running_as_admin.text() } else { L::restart_as_admin.text() },
            },
            "devices": saved_devices,
            "sharing": {
                "active": self.sharing.is_some(),
                "summary": self.text(HOST_STATUS),
                "status": self.text(HOST_STATUS),
                "port": self.settings.port,
                "code": self.settings.host_code.as_deref().and_then(unprotect).unwrap_or_default(),
                "codeVisible": self.host_code_visible,
                "allowControl": self.settings.allow_control,
                "allowClipboard": self.settings.clipboard,
                "displays": display_choices,
                "missingDisplay": self.settings.shared_display.is_some_and(|id| !self.displays.iter().any(|display| display.id == id)),
                "qualityLimit": self.settings.quality_limit,
                "qualityLimits": QUALITY_LIMITS.map(|(label, _)| label),
                "macModifiers": usize::from(self.settings.mac_modifiers != MacModifierMapping::CommandAsControl),
                "participantsCount": self.participants.len(),
                "sessionStatus": self.session_status,
            },
            "network": {
                "tailscaleStatus": self.text(TAILSCALE_STATUS),
                "tailscaleAddress": self.text(TAILSCALE_ADDRESS),
                "tailscaleEnabled": self.settings.tailscale_enabled,
                "headscaleUrl": self.settings.headscale_control_url,
                "headscaleStatus": self.text(HEADSCALE_STATUS),
                "headscaleAddress": self.text(HEADSCALE_ADDRESS),
                "headscaleEnabled": self.settings.headscale_enabled,
                "syncedRelayEnabled": self.settings.synced_relay_enabled,
            },
            "account": account_json,
            "settings": {
                "viewerQuality": self.settings.viewer_quality,
                "viewerQualities": VIEWER_QUALITIES.map(|(label, _)| label),
                "pcModifiers": usize::from(self.settings.pc_modifiers != PcModifierMapping::Standard),
                "autoReconnect": self.settings.auto_reconnect,
                "capsForwarding": self.settings.caps_forwarding,
                "autoCheckUpdates": self.settings.auto_check_updates,
                "autoInstallUpdates": self.settings.auto_install_updates,
                "managedInstall": self.managed_install,
                "updateStatus": self.text(UPDATE_STATUS),
                "updateActionLabel": self.text(UPDATE_ACTION),
                "updateActionEnabled": unsafe { IsWindowEnabled(self.item(UPDATE_ACTION)).as_bool() },
                "language": self.settings.language,
            },
        })
    }

    fn handle_webview_action(&mut self, webview: &WebViewHost, raw: &str) {
        let Ok(payload) = serde_json::from_str::<Value>(raw) else {
            return;
        };
        let Some(action) = payload.get("action").and_then(Value::as_str) else {
            return;
        };
        match action {
            "ready" => {}
            "connect" => {
                let address = payload.get("address").and_then(Value::as_str).unwrap_or("").trim();
                let port = payload.get("port").and_then(Value::as_str).unwrap_or("5908").trim();
                let code = payload.get("code").and_then(Value::as_str).unwrap_or("").trim();
                let mode = payload.get("mode").and_then(Value::as_str).unwrap_or("direct");
                self.selected_record.set(None);
                self.draft_synced_relay.replace(None);
                self.draft_tailnet.replace(None);
                self.workspace.set_tailscale_mode(mode == "tailnet");
                self.set_text(ADDRESS, address);
                self.set_text(PORT, port);
                self.set_text(CODE, code);
                self.connect();
            }
            "connect_id" => {
                let target = payload.get("target").and_then(Value::as_str).unwrap_or("").trim();
                let secret = payload.get("secret").and_then(Value::as_str).unwrap_or("").trim();
                self.set_text(ID_TARGET, target);
                self.set_text(ID_SECRET, secret);
                self.connect_by_id();
            }
            "connect_saved" | "forget_saved" => {
                let remove = action == "forget_saved";
                if let Some(id) = payload["recordId"].as_str().and_then(|value| value.parse().ok())
                    && let Some(index) = self.webview_records.get_mut().resolve(&self.settings.connections, id, remove)
                {
                    if remove {
                        self.forget_record(index);
                    } else {
                        self.selected_record.set(Some(index));
                        self.connect_selected();
                    }
                } else if !remove {
                    self.alert("连接记录已变化，请重新选择。");
                }
            }
            "open_manual_relay" => self.command(MANUAL_RELAY, BN_CLICKED),
            "open_system_client" => self.command(SYSTEM_CLIENT, BN_CLICKED),
            "open_lan_discover" => {
                let selected = self.discover_lan().map(|address| json!({"address": address.ip(), "port": address.port()}));
                webview.post_json(&json!({"event": "lanDiscovery", "selected": selected}));
            }
            "toggle_sharing" => self.toggle_sharing(),
            "copy_code" => self.command(COPY_CODE, BN_CLICKED),
            "new_code" => self.command(NEW_CODE, BN_CLICKED),
            "toggle_code_visibility" => self.command(HOST_SHOW_CODE, BN_CLICKED),
            "show_host_qr" => self.command(HOST_QR_CODE, BN_CLICKED),
            "restart_as_admin" => self.command(RESTART_AS_ADMIN, BN_CLICKED),
            "open_authorized" => self.command(AUTHORIZED_DEVICES, BN_CLICKED),
            "open_session_tools" => self.command(HOST_SESSION_TOOLS, BN_CLICKED),
            "set_host_port" => {
                if let Some(port) = payload.get("port").and_then(Value::as_u64).and_then(|p| u16::try_from(p).ok())
                    && port > 0
                {
                    self.settings.port = port;
                    self.set_text(HOST_PORT, &port.to_string());
                    self.save();
                }
            }
            "set_allow_control" => {
                let enabled = payload.get("value").and_then(Value::as_bool).unwrap_or(true);
                self.message(ALLOW_CONTROL, BM_SETCHECK, usize::from(enabled), 0);
                self.command(ALLOW_CONTROL, BN_CLICKED);
            }
            "set_allow_clipboard" => {
                let enabled = payload.get("value").and_then(Value::as_bool).unwrap_or(true);
                self.message(ALLOW_CLIPBOARD, BM_SETCHECK, usize::from(enabled), 0);
                self.command(ALLOW_CLIPBOARD, BN_CLICKED);
            }
            "set_shared_display" => {
                if let Some(value) = payload.get("displayId")
                    && let Ok(selected) = serde_json::from_value::<Option<u32>>(value.clone())
                    && selected != Some(0)
                {
                    self.select_shared_display(selected);
                }
            }
            "set_quality_limit" => {
                if let Some(index) = payload.get("index").and_then(Value::as_u64).map(|v| v as usize) {
                    self.message(QUALITY_LIMIT, CB_SETCURSEL, index, 0);
                    self.command(QUALITY_LIMIT, CBN_SELCHANGE);
                }
            }
            "set_mac_modifiers" => {
                if let Some(index) = payload.get("index").and_then(Value::as_u64).map(|v| v as usize) {
                    self.message(MAC_MODIFIERS, CB_SETCURSEL, index, 0);
                    self.command(MAC_MODIFIERS, CBN_SELCHANGE);
                }
            }
            "set_viewer_quality" => {
                if let Some(index) = payload.get("index").and_then(Value::as_u64).map(|v| v as usize) {
                    self.message(VIEWER_QUALITY, CB_SETCURSEL, index, 0);
                    self.command(VIEWER_QUALITY, CBN_SELCHANGE);
                }
            }
            "set_pc_modifiers" => {
                if let Some(index) = payload.get("index").and_then(Value::as_u64).map(|v| v as usize) {
                    self.message(PC_MODIFIERS, CB_SETCURSEL, index, 0);
                    self.command(PC_MODIFIERS, CBN_SELCHANGE);
                }
            }
            "set_auto_reconnect" => {
                let enabled = payload.get("value").and_then(Value::as_bool).unwrap_or(true);
                self.message(AUTO_RECONNECT, BM_SETCHECK, usize::from(enabled), 0);
                self.command(AUTO_RECONNECT, BN_CLICKED);
            }
            "set_auto_check_updates" => {
                let enabled = payload.get("value").and_then(Value::as_bool).unwrap_or(true);
                self.message(AUTO_CHECK_UPDATES, BM_SETCHECK, usize::from(enabled), 0);
                self.command(AUTO_CHECK_UPDATES, BN_CLICKED);
            }
            "set_auto_install_updates" => {
                let enabled = payload.get("value").and_then(Value::as_bool).unwrap_or(false);
                self.message(AUTO_INSTALL_UPDATES, BM_SETCHECK, usize::from(enabled), 0);
                self.command(AUTO_INSTALL_UPDATES, BN_CLICKED);
            }
            "update_action" => self.command(UPDATE_ACTION, BN_CLICKED),
            "open_diagnostic_export" => self.command(DIAGNOSTIC_EXPORT, BN_CLICKED),
            "open_about" => self.command(ABOUT, BN_CLICKED),
            "tailscale_login" => self.command(TAILSCALE_LOGIN, BN_CLICKED),
            "tailscale_disable" => self.command(TAILSCALE_DISABLE, BN_CLICKED),
            "tailscale_logout" => self.command(TAILSCALE_LOGOUT, BN_CLICKED),
            "tailscale_copy" => self.command(TAILSCALE_COPY, BN_CLICKED),
            "headscale_save" => {
                if let Some(url) = payload.get("url").and_then(Value::as_str) {
                    self.set_text(HEADSCALE_URL, url.trim());
                    self.command(HEADSCALE_SAVE, BN_CLICKED);
                }
            }
            "headscale_login" => self.command(HEADSCALE_LOGIN, BN_CLICKED),
            "headscale_disable" => self.command(HEADSCALE_DISABLE, BN_CLICKED),
            "headscale_logout" => self.command(HEADSCALE_LOGOUT, BN_CLICKED),
            "account_init" => {
                self.ensure_account();
                self.refresh_account();
            }
            "account_login" => {
                self.command(NAV_ACCOUNT, BN_CLICKED);
                if self.directory_member.is_some() {
                    return;
                }
                if !webview.set_visible(self.window, false) {
                    return self.alert("无法打开原生账号登录页，请稍后再试。");
                }
                self.workspace.layout();
                let focus = if self.settings.account_configured { ACCOUNT_USERNAME } else { ACCOUNT_SERVER };
                let _ = unsafe { SetFocus(Some(self.item(focus))) };
            }
            "account_logout" => self.command(ACCOUNT_LOGOUT, BN_CLICKED),
            "account_web" => self.command(ACCOUNT_WEB, BN_CLICKED),
            "account_connect_device" => {
                if let Some(account) = self.account.get()
                    && let Some(state) = account.snapshot()
                    && let Some(directory_id) = self.webview_directory.get_mut().update(Some(&state))
                    && payload["directoryId"].as_str().and_then(|value| value.parse::<Uuid>().ok()) == Some(directory_id)
                    && let Some(uuid) = payload["deviceId"].as_str().and_then(|value| value.parse().ok())
                    && let Some(nid) = directory_target(&state, uuid)
                {
                    self.open_id_snapshot(account, &state, nid, false, None);
                } else {
                    self.alert("账号或设备状态已变化，请核对刷新后的设备列表再连接。");
                }
            }
            "id_copy_nid" => self.command(ID_COPY_NID, BN_CLICKED),
            "id_copy_code" => self.command(ID_COPY_CODE, BN_CLICKED),
            "id_refresh" => self.command(ID_REFRESH, BN_CLICKED),
            _ => {}
        }
    }
}

/// Checks signed-in and signed-out line controls without starting a production app.
pub fn verify_account_lines_ui() -> Result<(), String> {
    let state = account_lines::verification_snapshot();
    account_lines::verify_browser_and_presentation(&state)?;
    let window =
        unsafe { CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!("QuietDesk synthetic account lines"), WS_POPUP, 0, 0, 760, 492, None, None, None, None) }
            .map_err(|error| error.to_string())?;
    let result = (|| {
        let workspace = Workspace::new(window, 96, 5908, "", false).map_err(|error| error.to_string())?;
        workspace.select(Page::Tailscale);
        let shown = |id| {
            let control = unsafe { GetDlgItem(Some(window), id as i32) }.unwrap_or_default();
            unsafe { GetWindowLongPtrW(control, GWL_STYLE) as u32 & WS_VISIBLE.0 != 0 }
        };
        if shown(TAB_ACCOUNT_LINES) || shown(OPEN_SYNCED_RELAY) || !shown(TAB_TAILSCALE) {
            return Err("signed-out network controls changed".into());
        }
        workspace.show_account(true);
        if !shown(OPEN_SYNCED_RELAY) {
            return Err("signed-in network controls lack the synchronized relay entry".into());
        }
        workspace.navigate(TAB_ACCOUNT_LINES);
        let rows = std::array::from_fn(|index| account_lines::visibility(&state.lines[index], &state));
        workspace.show_account_lines(rows);
        let id = account_lines::control;
        if !shown(TAB_ACCOUNT_LINES)
            || !shown(id(1, Field::Login))
            || shown(id(0, Field::Login))
            || !shown(id(2, Field::Copy))
            || !shown(id(2, Field::Dismiss))
            || shown(TAILSCALE_LOGIN)
        {
            return Err("account line controls disagree with the synthetic snapshot".into());
        }
        workspace.select(Page::Connection);
        workspace.set_synced_relay_mode();
        if !shown(SYNCED_RELAY_MODE) || shown(PORT) {
            return Err("sync route should use a UUID and pairing code without a port control".into());
        }
        workspace.set_tailscale_mode(false);
        if !shown(PORT) {
            return Err("direct route port control was not restored".into());
        }
        workspace.select(Page::Tailscale);
        workspace.navigate(TAB_ACCOUNT_LINES);
        workspace.show_account(false);
        if workspace.page() != Page::Tailscale || shown(TAB_ACCOUNT_LINES) || !shown(TAILSCALE_LOGIN) {
            return Err("logout did not restore the baseline manual network controls".into());
        }
        Ok(())
    })();
    let _ = unsafe { DestroyWindow(window) };
    result
}

unsafe extern "system" fn connection_approval_event(hwnd: HWND, notification: TASKDIALOG_NOTIFICATIONS, _: WPARAM, _: LPARAM, data: isize) -> HRESULT {
    if notification == TDN_TIMER && unsafe { &*(data as *const tokio::sync::oneshot::Sender<bool>) }.is_closed() {
        unsafe {
            let _ = PostMessageW(Some(hwnd), TDM_CLICK_BUTTON.0 as u32, WPARAM(IDNO.0 as usize), LPARAM(0));
        }
    }
    S_OK
}

pub(super) struct LocalHardwareConsent<'a> {
    pub expired: &'a dyn Fn() -> bool,
}

/// What a low-level input hook saw of one mouse button or key event while a consent dialog is open.
#[derive(Clone, Copy)]
struct ConsentInput {
    injected: bool,
    /// Releasing the left button or Space, or pressing Enter: the inputs that press a dialog button.
    presses: bool,
}

const LOCAL_PRESS_WINDOW: Duration = Duration::from_secs(2);

thread_local! {
    static LOCAL_PRESS: Cell<Option<Instant>> = const { Cell::new(None) };
    static CONSENT_HOOKS: Cell<Option<(HHOOK, HHOOK)>> = const { Cell::new(None) };
}

/// The press a later Yes click may rely on. An injected event withdraws an earlier local press, so the
/// click that follows it is never credited to the person at the computer.
fn press_after(previous: Option<Instant>, input: ConsentInput, now: Instant) -> Option<Instant> {
    match input {
        ConsentInput { injected: true, .. } => None,
        ConsentInput { presses: true, .. } => Some(now),
        _ => previous,
    }
}

fn pressed_locally(press: Option<Instant>, now: Instant) -> bool {
    press.is_some_and(|at| now.saturating_duration_since(at) <= LOCAL_PRESS_WINDOW)
}

fn note_consent_input(input: ConsentInput) {
    LOCAL_PRESS.set(press_after(LOCAL_PRESS.get(), input, Instant::now()));
}

unsafe extern "system" fn consent_mouse_hook(code: i32, message: WPARAM, event: LPARAM) -> LRESULT {
    let message = message.0 as u32;
    if code == HC_ACTION as i32 && matches!(message, WM_LBUTTONDOWN | WM_LBUTTONUP | WM_RBUTTONDOWN | WM_RBUTTONUP | WM_MBUTTONDOWN | WM_MBUTTONUP) {
        let event = unsafe { &*(event.0 as *const MSLLHOOKSTRUCT) };
        // Mouse events promoted from touch or pen carry this signature; the host can synthesize those too.
        let promoted = event.dwExtraInfo & 0xFFFF_FF00 == 0xFF51_5700;
        note_consent_input(ConsentInput {
            injected: promoted || event.flags & (LLMHF_INJECTED | LLMHF_LOWER_IL_INJECTED) != 0,
            presses: message == WM_LBUTTONUP,
        });
    }
    unsafe { CallNextHookEx(None, code, WPARAM(message as usize), event) }
}

unsafe extern "system" fn consent_keyboard_hook(code: i32, message: WPARAM, event: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 {
        let event = unsafe { &*(event.0 as *const KBDLLHOOKSTRUCT) };
        let released = event.flags.contains(LLKHF_UP);
        note_consent_input(ConsentInput {
            injected: event.flags.0 & (LLKHF_INJECTED.0 | LLKHF_LOWER_IL_INJECTED.0) != 0,
            presses: (event.vkCode == u32::from(VK_SPACE.0) && released) || (event.vkCode == u32::from(VK_RETURN.0) && !released),
        });
    }
    unsafe { CallNextHookEx(None, code, message, event) }
}

fn remove_consent_hooks() {
    if let Some((mouse, keyboard)) = CONSENT_HOOKS.take() {
        unsafe {
            let _ = UnhookWindowsHookEx(mouse);
            let _ = UnhookWindowsHookEx(keyboard);
        }
    }
    LOCAL_PRESS.set(None);
}

/// Lets Yes through only when the click follows a press made on this computer's own keyboard or mouse.
/// The dialog's buttons carry no control IDs and report their clicks after the input message has been
/// handled, so the origin is read from low-level hooks, which flag everything `SendInput` produces.
pub(super) unsafe extern "system" fn local_hardware_approval_event(
    hwnd: HWND,
    notification: TASKDIALOG_NOTIFICATIONS,
    button: WPARAM,
    _: LPARAM,
    data: isize,
) -> HRESULT {
    let consent = unsafe { &*(data as *const LocalHardwareConsent<'_>) };
    if notification == TDN_CREATED {
        remove_consent_hooks();
        let mouse = unsafe { SetWindowsHookExW(WH_MOUSE_LL, Some(consent_mouse_hook), None, 0) };
        let keyboard = unsafe { SetWindowsHookExW(WH_KEYBOARD_LL, Some(consent_keyboard_hook), None, 0) };
        match (mouse, keyboard) {
            (Ok(mouse), Ok(keyboard)) => CONSENT_HOOKS.set(Some((mouse, keyboard))),
            (mouse, keyboard) => unsafe {
                for hook in [mouse, keyboard].into_iter().flatten() {
                    let _ = UnhookWindowsHookEx(hook);
                }
                let _ = PostMessageW(Some(hwnd), TDM_CLICK_BUTTON.0 as u32, WPARAM(IDNO.0 as usize), LPARAM(0));
            },
        }
    } else if notification == TDN_DESTROYED {
        remove_consent_hooks();
    } else if notification == TDN_BUTTON_CLICKED && button.0 as i32 == IDYES.0 {
        let local = pressed_locally(LOCAL_PRESS.take(), Instant::now());
        if (consent.expired)() || !local || unsafe { GetForegroundWindow() } != hwnd {
            return S_FALSE;
        }
    } else if notification == TDN_TIMER && (consent.expired)() {
        unsafe {
            let _ = PostMessageW(Some(hwnd), TDM_CLICK_BUTTON.0 as u32, WPARAM(IDNO.0 as usize), LPARAM(0));
        }
    }
    S_OK
}

struct WindowState {
    workspace: Rc<Workspace>,
    webview: Option<WebViewHost>,
    last_webview_json: RefCell<String>,
    main: RefCell<Main>,
    pending: RefCell<VecDeque<(u32, WPARAM, LPARAM)>>,
}

impl WindowState {
    fn sync_webview(&self, main: &Main, force: bool) {
        let Some(webview) = self.webview.as_ref().filter(|wv| wv.is_visible()) else {
            return;
        };
        main.hide_legacy_controls();
        let snapshot = main.webview_snapshot();
        if let Ok(encoded) = serde_json::to_string(&snapshot) {
            if !force && *self.last_webview_json.borrow() == encoded {
                return;
            }
            self.last_webview_json.replace(encoded);
            webview.post_json(&snapshot);
        }
    }
}

fn login_return_page(command: usize, busy: bool) -> Option<&'static str> {
    match command {
        ACCOUNT_CANCEL_LOGIN if !busy => Some("account"),
        NAV_DEVICES | NEW_CONNECTION => Some("devices"),
        NAV_SHARING => Some("sharing"),
        NAV_NETWORK => Some("network"),
        NAV_SETTINGS => Some("settings"),
        _ => None,
    }
}

unsafe extern "system" fn window_procedure(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    unsafe {
        let state = GetWindowLongPtrW(window, GWLP_USERDATA) as *const WindowState;
        let Some(state) = state.as_ref() else {
            return DefWindowProcW(window, message, wparam, lparam);
        };
        let workspace = &state.workspace;
        let webview_ready = state.webview.as_ref().is_some_and(WebViewHost::is_visible);
        let release_talk = (message == WM_ACTIVATE && wparam.0 as u16 == WA_INACTIVE as u16) || message == WM_ENTERMENULOOP || message == WM_CANCELMODE;
        if release_talk && let Ok(mut main) = state.main.try_borrow_mut() {
            main.talk_key(false, false);
        }
        match message {
            WM_PAINT => {
                if webview_ready {
                    let _ = ValidateRect(Some(window), None);
                } else {
                    workspace.paint();
                }
                return LRESULT(0);
            }
            WM_ERASEBKGND => return LRESULT(1),
            WM_DRAWITEM if lparam.0 != 0 => {
                if workspace.draw_item(&*(lparam.0 as *const DRAWITEMSTRUCT)) {
                    return LRESULT(1);
                }
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_CTLCOLORSTATIC | WM_CTLCOLOREDIT | WM_CTLCOLORLISTBOX | WM_CTLCOLORBTN => {
                return workspace.control_colors(HDC(wparam.0 as _), HWND(lparam.0 as _));
            }
            WM_LBUTTONDOWN => {
                if !webview_ready {
                    let point = POINT { x: lparam.0 as i16 as i32, y: (lparam.0 >> 16) as i16 as i32 };
                    if workspace.frame_click(point, wparam) {
                        return LRESULT(0);
                    }
                }
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_SETCURSOR if wparam.0 == window.0 as usize && lparam.0 as u16 as u32 == HTCLIENT => {
                if !webview_ready && workspace.frame_cursor() {
                    return LRESULT(1);
                }
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_SIZE if wparam.0 != SIZE_MINIMIZED as usize => {
                if let Some(webview) = state.webview.as_ref().filter(|wv| wv.is_visible()) {
                    webview.resize(window);
                } else {
                    workspace.layout();
                }
                return LRESULT(0);
            }
            WM_GETMINMAXINFO => {
                let result = DefWindowProcW(window, message, wparam, lparam);
                workspace.min_size(&mut *(lparam.0 as *mut MINMAXINFO));
                return result;
            }
            WM_DPICHANGED => {
                workspace.dpi_changed((wparam.0 & 0xffff) as u32, &*(lparam.0 as *const RECT));
                if let Some(webview) = state.webview.as_ref().filter(|wv| wv.is_visible()) {
                    webview.resize(window);
                }
                return LRESULT(0);
            }
            WM_SETTINGCHANGE | WM_SYSCOLORCHANGE | WM_THEMECHANGED => {
                workspace.refresh_palette();
                if let Ok(main) = state.main.try_borrow() {
                    state.sync_webview(&main, true);
                }
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_WEBVIEW_READY => {
                if webview_ready && let Ok(main) = state.main.try_borrow() {
                    main.hide_legacy_controls();
                    if let Some(webview) = &state.webview {
                        webview.resize(window);
                    }
                    state.sync_webview(&main, true);
                }
                return LRESULT(0);
            }
            WM_NOTIFY if lparam.0 != 0 => {
                let header = &*(lparam.0 as *const NMHDR);
                if header.idFrom == DEVICE_TABLE {
                    if header.code == LVN_ITEMACTIVATE {
                        if let Ok(mut main) = state.main.try_borrow_mut() {
                            main.command(DEVICE_TABLE, BN_CLICKED);
                        }
                        return LRESULT(0);
                    }
                    if header.code == LVN_ITEMCHANGED {
                        let enabled = device_table::selected(header.hwndFrom).is_some();
                        for id in [OPEN_DEVICE, FORGET] {
                            if let Ok(button) = GetDlgItem(Some(window), id as i32) {
                                let _ = EnableWindow(button, enabled);
                            }
                        }
                        return LRESULT(0);
                    }
                }
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_NCDESTROY => {
                SetWindowLongPtrW(window, GWLP_USERDATA, 0);
                return DefWindowProcW(window, message, wparam, lparam);
            }
            WM_DESTROY => {
                if let Some(webview) = &state.webview {
                    webview.close();
                }
                let _ = KillTimer(Some(window), TIMER_UPDATE_TICK);
                let _ = KillTimer(Some(window), TIMER_TAILNET_TICK);
                PostQuitMessage(0);
                return LRESULT(0);
            }
            WM_COMMAND
            | WM_WEBVIEW_MESSAGE
            | WM_HOST_NOTICE
            | WM_UPDATE_EVENT
            | WM_TIMER
            | WM_DISPLAYCHANGE
            | WM_CANVAS_RECORDS
            | WM_CANVAS_OPEN_DISPLAY
            | WM_CANVAS_CLOSED
            | WM_CAPS_PREFERENCE
            | WM_ID_SECRET_REQUIRED => {}
            _ => return DefWindowProcW(window, message, wparam, lparam),
        }
        let Ok(mut main) = state.main.try_borrow_mut() else {
            // Native modal prompts pump posted session and update notifications.
            if !matches!(message, WM_COMMAND | WM_TIMER) {
                state.pending.borrow_mut().push_back((message, wparam, lparam));
            }
            return LRESULT(0);
        };
        let mut next = Some((message, wparam, lparam));
        let mut webview_action = false;
        let mut return_page = None;
        while let Some((message, wparam, lparam)) = next {
            if message == WM_WEBVIEW_MESSAGE {
                if let Some(webview) = &state.webview {
                    for payload in webview.drain_messages() {
                        if !webview.is_visible() {
                            break;
                        }
                        main.handle_webview_action(webview, &payload);
                        webview_action = true;
                    }
                }
            } else {
                if message == WM_COMMAND && wparam.0 >> 16 == BN_CLICKED as usize {
                    return_page = login_return_page(wparam.0 & 0xffff, main.account_ui.dirty);
                }
                main.dispatch_event(message, wparam, lparam);
            }
            next = state.pending.borrow_mut().pop_front();
        }
        if let Some(webview) = state.webview.as_ref().filter(|wv| wv.is_ready() && !wv.is_visible())
            && let Some(page) = return_page.or_else(|| main.directory_member.as_ref().map(|_| "account"))
            && webview.set_visible(window, true)
        {
            if page == "account" {
                for field in [ACCOUNT_PASSWORD, ACCOUNT_TOTP, ACCOUNT_LINK] {
                    main.set_text(field, "");
                }
            }
            webview.post_json(&json!({"event": "nativeLoginClosed", "page": page}));
            webview_action = true;
        }
        state.sync_webview(&main, webview_action);
        if let Some(prompt) = take_id_prompt(&main.webview_id_prompt)
            && let Some(webview) = state.webview.as_ref().filter(|webview| webview.is_visible())
        {
            webview.post_json(&prompt);
        }

        LRESULT(0)
    }
}

/// Runs the application until its main window closes.
pub fn run() {
    start_logging();
    let apartment = unsafe { windows::Win32::System::Ole::OleInitialize(None) };
    if let Err(error) = unsafe { run_window() } {
        log::error!("the main window could not be created: {error}");
        unsafe { MessageBoxW(None, PCWSTR(wide(&format!("QuietDesk 无法启动：{error}")).as_ptr()), w!("QuietDesk"), MB_OK | MB_ICONERROR) };
    }
    if apartment.is_ok() {
        unsafe { windows::Win32::System::Ole::OleUninitialize() };
    }
}

unsafe fn run_window() -> windows::core::Result<()> {
    unsafe {
        let instance: HINSTANCE = GetModuleHandleW(None)?.into();
        let class = w!("QuietDeskMain");
        let definition = WNDCLASSEXW {
            cbSize: size_of::<WNDCLASSEXW>() as u32,
            lpfnWndProc: Some(window_procedure),
            hInstance: instance,
            hIcon: LoadIconW(Some(instance), PCWSTR(1 as _)).unwrap_or_default(),
            hCursor: LoadCursorW(None, IDC_ARROW)?,
            lpszClassName: class,
            ..Default::default()
        };
        RegisterClassExW(&definition);
        let dpi = GetDpiForSystem();
        let frame = window_frame(dpi, 980, 630);
        let title = wide(&format!("QuietDesk {}", env!("QUIETDESK_VERSION")));
        let window = CreateWindowExW(
            WINDOW_EX_STYLE(0),
            class,
            PCWSTR(title.as_ptr()),
            FRAME_STYLE,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            frame.right - frame.left,
            frame.bottom - frame.top,
            None,
            None,
            Some(instance),
            None,
        )?;
        let settings = Settings::load();
        super::localization::initialize(&settings.language);
        super::outbound_proxy::install(&settings);
        let managed_install = crate::managed::is_managed_app();
        let mut updater = super::update::WindowUpdater::new();
        let post_update_options = if managed_install {
            updater.config.public_keys.clear();
            None
        } else {
            updater.apply_startup_result()
        };
        let dpi = GetDpiForWindow(window);
        let workspace = match Workspace::new(window, dpi, settings.port, &updater.status_text, managed_install) {
            Ok(workspace) => Rc::new(workspace),
            Err(error) => {
                let _ = DestroyWindow(window);
                return Err(error);
            }
        };
        let mut main = Main {
            window,
            workspace: workspace.clone(),
            local_identity: local_device_id().map(|id| DeviceIdentity { id, name: device_display_name(&computer_name()) }),
            viewer_name: None,
            extension_tools: Default::default(),
            annotations: Default::default(),
            talk_pressed: None,
            participants: Vec::new(),
            note_offers: Default::default(),
            session_status: String::new(),
            host_effects: Default::default(),
            auto_reconnect: watch::Sender::new(settings.auto_reconnect),
            settings,
            displays: Vec::new(),
            active_display: None,
            selected_record: Cell::new(None),
            webview_records: RefCell::default(),
            webview_id_prompt: Cell::default(),
            adopting_invitation: Cell::new(false),
            draft_tailnet: RefCell::new(None),
            draft_synced_relay: RefCell::new(None),
            synced_probe: None,
            table_records: RefCell::new(Vec::new()),
            host_code_visible: false,
            id_code_visible: false,
            host_activity: Arc::default(),
            modal_prompt_open: AtomicBool::new(false),
            runtime: network_runtime(),
            sharing: None,
            end_lock: None,
            notices: Arc::new(Mutex::new(VecDeque::new())),
            file_grants: Vec::new(),
            viewers: Vec::new(),
            updater,
            managed_install,
            machine_result: None,
            tailnet: TailnetPanel::default(),
            account: AccountSlot::for_gui(),
            account_ui: super::account_ui::Ui::default(),
            directory: Default::default(),
            directory_member: None,
            webview_directory: RefCell::default(),
            account_share: ShareState::default(),
        };
        main.initialize_controls();
        if main.settings.account_configured {
            main.ensure_account();
        }
        if post_update_options.as_ref().is_some_and(|options| options.resume_host_sharing) {
            main.toggle_sharing();
        }
        let webview = WebViewHost::try_create(window);
        let state =
            Box::new(WindowState { workspace, webview, last_webview_json: RefCell::new(String::new()), main: RefCell::new(main), pending: RefCell::default() });
        SetWindowLongPtrW(window, GWLP_USERDATA, std::ptr::from_ref(state.as_ref()) as isize);
        let _ = SetTimer(Some(window), TIMER_UPDATE_TICK, 5_000, None);
        let _ = SetTimer(Some(window), TIMER_TAILNET_TICK, 750, None);
        let minimize = post_update_options.is_some_and(|options| options.minimize_on_launch);
        let _ = ShowWindow(window, if minimize { SW_SHOWMINNOACTIVE } else { SW_SHOW });
        if !minimize && GetActiveWindow() == window && state.webview.is_none() {
            let main = state.main.borrow();
            let initial_focus = if main.settings.connections.is_empty() { ADDRESS } else { DEVICE_TABLE };
            let _ = SetFocus(Some(main.item(initial_focus)));
        }
        let mut message = MSG::default();
        while GetMessageW(&mut message, None, 0, 0).0 > 0 {
            if matches!(message.message, WM_KEYDOWN | WM_KEYUP)
                && message.wParam.0 == usize::from(windows::Win32::UI::Input::KeyboardAndMouse::VK_F8.0)
                && GetAncestor(message.hwnd, GA_ROOT) == window
                && state.main.borrow_mut().talk_key(message.message == WM_KEYDOWN, message.lParam.0 & (1 << 30) != 0)
            {
                continue;
            }
            let webview_ready = state.webview.as_ref().is_some_and(WebViewHost::is_visible);
            if !webview_ready && (workspace_enter(window, &message) || IsDialogMessageW(window, &message).as_bool()) {
                continue;
            }
            if canvas::dialog_message(&message) {
                continue;
            }
            let _ = TranslateMessage(&message);
            DispatchMessageW(&message);
        }
        if IsWindow(Some(window)).as_bool() {
            let _ = DestroyWindow(window);
        }
        let mut main = state.main.into_inner();
        main.tailnet.share(None);
        main.sharing = None;
        main.updater.shutdown();
        Ok(())
    }
}

fn workspace_enter(window: HWND, message: &MSG) -> bool {
    if message.message != WM_KEYDOWN || message.wParam.0 != VK_RETURN.0 as usize || unsafe { GetParent(message.hwnd) }.ok() != Some(window) {
        return false;
    }
    unsafe {
        let id = GetDlgCtrlID(message.hwnd) as usize;
        match id {
            ADDRESS | PORT | CODE => {
                SendMessageW(window, WM_COMMAND, Some(WPARAM(CONNECT)), Some(LPARAM(0)));
            }
            MACHINE_ID => {
                SendMessageW(window, WM_COMMAND, Some(WPARAM(MACHINE_LOOKUP)), Some(LPARAM(0)));
            }
            RECENT => {
                SendMessageW(window, WM_COMMAND, Some(WPARAM(RECENT | (LBN_DBLCLK as usize) << 16)), Some(LPARAM(0)));
            }
            DEVICE_TABLE => {
                SendMessageW(window, WM_COMMAND, Some(WPARAM(DEVICE_TABLE)), Some(LPARAM(0)));
            }
            SYSTEM_CLIENT | MANUAL_RELAY | LAN_DISCOVER | LAN_WAKE | NEW_CONNECTION | NEW_CONNECTION_PAGE | NAV_DEVICES | NAV_SHARING | NAV_NETWORK
            | NAV_SETTINGS | NAV_ACCOUNT | TAB_SHARING | TAB_HOST_QUALITY | TAB_BACKGROUND | TAB_KEYBOARD | TAB_DEFAULTS | TAB_PRIVACY | TAB_UPDATES
            | TAB_TAILSCALE | TAILSCALE_LOGIN | TAILSCALE_DISABLE | TAILSCALE_LOGOUT | TAILSCALE_COPY | HEADSCALE_SAVE | HEADSCALE_LOGIN
            | HEADSCALE_DISABLE | HEADSCALE_LOGOUT | HEADSCALE_COPY | CONTINUE_CONNECTION | CONNECT | SHARE | COPY_CODE | NEW_CODE | UPDATE_ACTION
            | UPDATE_NOTES | RECENT_SCOPE | ALL_SCOPE | OPEN_DEVICE | DETAIL_CONNECT | DETAIL_OPTIONS | DETAIL_DISPLAY | DETAIL_TRANSPORT | DETAIL_SETTINGS
            | DETAIL_EDIT | DETAIL_MENU | DIRECT_MODE | TAILNET_MODE | SYNCED_RELAY_MODE | OPEN_SYNCED_RELAY | CANCEL_CONNECTION | ACCOUNT_LOGIN
            | ACCOUNT_PROBE | ACCOUNT_PIN | ACCOUNT_LINK_LOGIN | ACCOUNT_CODE_LOGIN | ACCOUNT_CONNECT | ACCOUNT_BOOK_EDIT | ACCOUNT_BOOK_GROUPS
            | ACCOUNT_TEAM | ACCOUNT_FILES | ACCOUNT_NOTES | APP_LANGUAGE | NEW_OPTIONS | HOST_SHOW_CODE | HOST_CODE_INFO | HOST_QR_CODE | PRIVACY_SHARING
            | DIAGNOSTIC_EXPORT | ABOUT | DETAIL_READY | MANAGE_RECORDS | FINISH_MANAGING | AUTHORIZED_DEVICES | DRAFT_DISPLAY | DRAFT_TRANSPORT
            | RETURN_CONNECTION | FORGET | TAB_ACCOUNT_LINES | LINE_WEB | LINE_PREV | LINE_NEXT | ID_MANAGE_LISTS | ID_POLICY_INFO | ID_LIST_REFRESH
            | ID_LIST_BACK | ID_LIST_ADD | ID_LIST_REMOVE | ID_VISIT_BLOCK | ID_VISIT_REPORT | HOST_SESSION_TOOLS | MACHINE_DISABLE | MACHINE_RESERVE
            | MACHINE_DEVICE | MACHINE_LOOKUP | MACHINE_CONFIRM | MACHINE_REVOKE | OUTBOUND_PROXY => {
                SendMessageW(message.hwnd, BM_CLICK, None, None);
            }
            id if account_lines::command(id).is_some() => {
                SendMessageW(message.hwnd, BM_CLICK, None, None);
            }
            _ => return false,
        }
    }
    true
}

fn validate_direct_endpoint(address: &str, port: u16) -> Result<(), L> {
    if port == 0 {
        Err(L::port_invalid)
    } else if address.is_empty() {
        Err(L::address_required)
    } else {
        Ok(())
    }
}

fn share_qr_port(configured: &str, share: &ShareState) -> Option<u16> {
    let port = if share.sharing { share.port } else { configured.parse().ok()? };
    (port != 0).then_some(port)
}

#[cfg(test)]
mod webview_tests {
    use super::*;

    #[test]
    fn id_connection_prompt_delivers_only_the_target_once_per_request() {
        let pending = Cell::default();
        assert_eq!(take_id_prompt(&pending), None);
        for target in ["123 004 009", "123 004 009", "123 004 010"] {
            pending.set(Some(DeviceId::parse(target).unwrap()));
            assert_eq!(take_id_prompt(&pending), Some(json!({"event": "idConnectionRequired", "target": target})));
            assert_eq!(take_id_prompt(&pending), None);
        }
    }

    #[test]
    fn native_login_stays_open_for_account_actions_and_ignored_busy_cancellation() {
        for command in [ACCOUNT_PROBE, ACCOUNT_PIN, ACCOUNT_LOGIN, ACCOUNT_LINK_LOGIN, ACCOUNT_CODE_LOGIN, ACCOUNT_REGISTER, ACCOUNT_RESET] {
            assert_eq!(login_return_page(command, false), None);
        }
        assert_eq!(login_return_page(ACCOUNT_CANCEL_LOGIN, true), None);
        assert_eq!(login_return_page(ACCOUNT_CANCEL_LOGIN, false), Some("account"));
        assert_eq!(login_return_page(NAV_DEVICES, false), Some("devices"));
        assert_eq!(login_return_page(NAV_NETWORK, false), Some("network"));
        assert_eq!(login_return_page(NAV_SHARING, false), Some("sharing"));
        assert_eq!(login_return_page(NAV_SETTINGS, false), Some("settings"));
    }

    #[test]
    fn saved_record_actions_follow_reordering_and_consume_only_the_removal_request() {
        let mut records: Vec<Connection> = serde_json::from_value(json!([
            {"address":"example.invalid", "port":5908, "name":"Mac", "code":"synthetic-a"},
            {"address":"example.invalid", "port":5908, "name":"Mac", "code":"synthetic-b"},
        ]))
        .unwrap();
        let mut view = WebViewRecords::default();
        let initial = view.refresh(&records);
        let first = initial[0].unwrap();
        let second = initial[1].unwrap();
        assert_ne!(first, second);
        records.reverse();
        assert_eq!(view.resolve(&records, first, false), Some(1));
        assert_eq!(view.refresh(&records), [Some(second), Some(first)]);
        assert_eq!(view.resolve(&records, first, true), Some(1));
        assert_eq!(view.resolve(&records, first, true), None);
        let after_cancel = view.refresh(&records);
        assert_eq!(after_cancel[0], Some(second));
        assert_ne!(after_cancel[1], Some(first));
        records[1].device_id = Some(Uuid::new_v4());
        assert_eq!(view.resolve(&records, after_cancel[1].unwrap(), true), None);
        records[1] = records[0].clone();
        assert_eq!(view.resolve(&records, second, true), None);
    }

    #[test]
    fn sharing_choices_distinguish_following_from_pinning_and_missing_displays() {
        let mut displays = [RemoteDisplayInfo::new(41, "A", 1920, 1080, true), RemoteDisplayInfo::new(92, "B", 1920, 1080, false)];
        let selected = |displays: &[RemoteDisplayInfo], active, preference| {
            shared_display_choices(displays, active, preference).iter().filter(|choice| choice.selected).map(|choice| choice.id).collect::<Vec<_>>()
        };
        let choices = shared_display_choices(&displays, None, None);
        assert_eq!(choices.iter().map(|choice| choice.id).collect::<Vec<_>>(), [None, Some(41), Some(92)]);
        assert_eq!(selected(&displays, Some(41), None), [None]);
        assert_eq!(selected(&displays, Some(41), Some(41)), [Some(41)]);
        displays[0].is_main = false;
        displays[1].is_main = true;
        displays.reverse();
        assert_eq!(selected(&displays, Some(92), None), [None]);
        assert_eq!(selected(&displays, None, Some(41)), [Some(41)]);
        assert_eq!(selected(&displays, Some(92), Some(41)), [Some(92)]);
        assert!(selected(&displays[..1], None, Some(41)).is_empty());
        assert!(shared_display_choices(&[], None, None).is_empty());
    }

    #[test]
    fn directory_identity_is_scoped_to_the_signed_in_generation() {
        let mut state = Snapshot::default();
        let mut directory = WebViewDirectory::default();
        assert_eq!(directory.update(Some(&state)), None);
        state.phase = Phase::LoggedIn;
        state.account = Some(super::super::account::Profile { id: Uuid::new_v4(), username: "user".into(), name: "User".into() });
        let first = directory.update(Some(&state)).unwrap();
        state.rev += 1;
        assert_eq!(directory.update(Some(&state)), Some(first));
        state.directory_epoch += 1;
        let second = directory.update(Some(&state)).unwrap();
        assert_ne!(first, second);
        state.helper_generation += 1;
        let third = directory.update(Some(&state)).unwrap();
        assert_ne!(second, third);
        state.account.as_mut().unwrap().id = Uuid::new_v4();
        assert_ne!(directory.update(Some(&state)), Some(third));
        state.phase = Phase::LoggedOut;
        assert_eq!(directory.update(Some(&state)), None);
    }

    #[test]
    fn directory_click_resolves_by_uuid_and_rejects_ambiguous_or_unavailable_targets() {
        let mut state = Snapshot::default();
        for index in 0..3 {
            state.devices.push(
                serde_json::from_value(json!({
                    "uuid": Uuid::new_v4(), "nid": 123456789 + index, "name": "Mac", "platform": "macOS",
                    "self": index == 0, "status": "connectable", "lastSeen": 0,
                }))
                .unwrap(),
            );
        }
        let local = state.devices[0].device.uuid;
        let uuid = state.devices[1].device.uuid;
        let nid = state.devices[1].device.nid;
        for _ in 0..3 {
            state.devices.rotate_left(1);
            assert_eq!(directory_target(&state, uuid), Some(nid));
            assert_eq!(directory_target(&state, local), None);
        }
        state.devices[1].status = DeviceStatus::Offline;
        assert_eq!(directory_target(&state, uuid), None);
        state.devices[1].status = DeviceStatus::Connectable;
        state.devices[2].device.nid = nid;
        assert_eq!(directory_target(&state, uuid), None);
        state.devices.remove(1);
        assert_eq!(directory_target(&state, uuid), None);
    }
}

#[cfg(test)]
mod tailnet_tests {
    use super::*;

    #[test]
    fn only_a_press_on_a_local_device_lets_a_consent_click_through() {
        let start = Instant::now();
        let local = |presses| ConsentInput { injected: false, presses };
        let injected = |presses| ConsentInput { injected: true, presses };
        let click = start + Duration::from_millis(50);

        assert!(!pressed_locally(None, click));
        assert!(pressed_locally(press_after(None, local(true), start), click));
        assert!(!pressed_locally(press_after(None, injected(true), start), click));
        // A local button down presses nothing, and a viewer's click after a local one withdraws it.
        assert!(!pressed_locally(press_after(None, local(false), start), click));
        let local_then_injected = press_after(press_after(None, local(true), start), injected(false), start);
        assert!(!pressed_locally(local_then_injected, click));
        assert!(pressed_locally(press_after(press_after(None, injected(true), start), local(true), start), click));
        // A local press does not stay usable for a click that arrives long after it.
        assert!(!pressed_locally(press_after(None, local(true), start), start + LOCAL_PRESS_WINDOW + Duration::from_millis(1)));
    }

    #[test]
    fn direct_connection_reports_zero_port_as_out_of_range() {
        assert!(matches!(validate_direct_endpoint("127.0.0.1", 0), Err(L::port_invalid)));
        assert!(matches!(validate_direct_endpoint("", 5908), Err(L::address_required)));
        assert!(validate_direct_endpoint("127.0.0.1", 5908).is_ok());
    }

    #[test]
    fn sharing_qr_uses_the_bound_port_instead_of_the_configured_ephemeral_port() {
        assert_eq!(share_qr_port("5908", &ShareState::default()), Some(5908));
        assert_eq!(share_qr_port("0", &ShareState::default()), None);
        let listening = ShareState { sharing: true, port: 50804, ..ShareState::default() };
        assert_eq!(share_qr_port("0", &listening), Some(50804));
    }

    #[test]
    fn draft_route_preferences_are_scoped_to_the_entered_ip() {
        let draft = TailnetDraft { host: Some("100.100.0.4".into()), source: TailnetSource::Custom, control_url: Some("https://headscale.example".into()) };
        assert_eq!(draft.preference("tailscale:100.100.0.4"), (Some(TailnetSource::Custom), Some("https://headscale.example")));
        assert_eq!(draft.preference("tailscale:100.100.0.5"), (None, None));
        assert_eq!(draft.preference("100.100.0.4"), (None, None));
        let pasted = TailnetDraft { host: None, source: TailnetSource::Custom, control_url: None };
        assert_eq!(pasted.preference("tailscale:100.100.0.5"), (Some(TailnetSource::Custom), None));
    }
}
