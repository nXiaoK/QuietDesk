use super::account::Membership;
use super::account_host::{Approval, ApprovalChoice};
use super::localization::Message as L;
use super::util::wide;
use quietdesk_core::account::{DeviceId, SessionId};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use uuid::Uuid;
use windows::Win32::Foundation::{HWND, LPARAM, S_OK, WPARAM};
use windows::Win32::UI::Controls::{
    TASKDIALOG_BUTTON, TASKDIALOG_NOTIFICATIONS, TASKDIALOGCONFIG, TDCBF_CANCEL_BUTTON, TDF_ALLOW_DIALOG_CANCELLATION, TDF_CALLBACK_TIMER,
    TDF_NO_DEFAULT_RADIO_BUTTON, TDM_CLICK_BUTTON, TDN_TIMER, TaskDialogIndirect,
};
use windows::Win32::UI::WindowsAndMessaging::{IDCANCEL, IDNO, IDYES, PostMessageW};
use windows::core::{HRESULT, PCWSTR, w};

#[derive(Clone, Copy, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum ListMode {
    None,
    Blacklist,
    Whitelist,
}

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum ListName {
    Blacklist,
    Whitelist,
}

#[derive(Clone, Eq, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub(super) enum Principal {
    Account {
        #[serde(rename = "accountID")]
        id: Uuid,
    },
    Device {
        #[serde(rename = "deviceID")]
        id: DeviceId,
    },
}

impl Principal {
    pub fn parse(input: &str) -> Option<Self> {
        let input = input.trim();
        if let Ok(id) = DeviceId::parse(input) {
            return Some(Self::Device { id });
        }
        Uuid::parse_str(input).ok().map(|id| Self::Account { id })
    }
}

#[derive(Serialize)]
pub(super) struct ListChange<'a> {
    pub list: ListName,
    #[serde(flatten)]
    pub principal: &'a Principal,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<&'a str>,
}

#[derive(Deserialize)]
pub(super) struct ListEntry {
    #[serde(flatten)]
    pub principal: Principal,
    pub label: String,
    #[serde(rename = "addedAt")]
    pub added_at: i64,
}

#[derive(Deserialize)]
pub(super) struct Lists {
    pub mode: ListMode,
    pub blacklist: Vec<ListEntry>,
    pub whitelist: Vec<ListEntry>,
}

impl Lists {
    pub fn entries(&self, list: ListName) -> &[ListEntry] {
        match list {
            ListName::Blacklist => &self.blacklist,
            ListName::Whitelist => &self.whitelist,
        }
    }
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct RecentVisitor {
    pub id: SessionId,
    pub account_name: String,
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    pub device_name: String,
    pub at: i64,
    pub result: String,
}

#[derive(Clone, Deserialize)]
pub(super) struct Restriction {
    pub field: String,
    pub value: String,
    pub reason: String,
}

#[derive(Clone, Eq, PartialEq)]
pub(super) enum RosterKey {
    Entry(Principal),
    Visit(SessionId),
}

pub(super) struct PendingVisitor {
    pub owner: Membership,
    pub session: SessionId,
}

const APPROVE_AND_TRUST: i32 = 141;
const BLOCK_VISITOR: i32 = 142;
const REPORT_VISITOR: i32 = 143;

pub(super) enum ApprovalAction {
    Decide(ApprovalChoice),
    Block,
    Report,
}

pub(super) fn approval_dialog(parent: HWND, request: &Approval, can_manage: bool, can_report: bool) -> ApprovalAction {
    let body = wide(&request.account.as_ref().map_or_else(
        || format!("「{}」（{}）请求连接此设备。它与此设备登录了同一账号。", request.name, request.nid),
        |account| format!("「{}」（账号 {}，设备 ID {}）请求远程此设备。验证码已核对正确。", request.name, account, request.nid),
    ));
    let body = if super::localization::english() {
        let name = &request.name;
        let id = &request.nid;
        wide(&request.account.as_ref().map_or_else(
            || format!("“{name}” ({id}) requests access to this computer. Both devices are signed in to the same account."),
            |account| format!("“{name}” (account {account}, device ID {id}) requests remote access. The verification code matches."),
        ))
    } else {
        body
    };
    let mut buttons = vec![
        TASKDIALOG_BUTTON { nButtonID: IDYES.0, pszButtonText: L::approve.wide() },
        TASKDIALOG_BUTTON { nButtonID: APPROVE_AND_TRUST, pszButtonText: L::approve_trust.wide() },
        TASKDIALOG_BUTTON { nButtonID: IDNO.0, pszButtonText: L::deny.wide() },
    ];
    if request.account.is_none() {
        buttons.remove(1);
    }
    if can_manage && request.account.is_some() {
        buttons.push(TASKDIALOG_BUTTON { nButtonID: BLOCK_VISITOR, pszButtonText: L::block.wide() });
    }
    if can_report && request.account.is_some() {
        buttons.push(TASKDIALOG_BUTTON { nButtonID: REPORT_VISITOR, pszButtonText: L::report.wide() });
    }
    let config = TASKDIALOGCONFIG {
        cbSize: std::mem::size_of::<TASKDIALOGCONFIG>() as u32,
        hwndParent: parent,
        dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_CALLBACK_TIMER,
        cButtons: buttons.len() as u32,
        pButtons: buttons.as_ptr(),
        pszWindowTitle: L::account_connection.wide(),
        pszMainInstruction: L::approve_prompt.wide(),
        pszContent: PCWSTR(body.as_ptr()),
        nDefaultButton: IDNO.0,
        pfCallback: Some(approval_event),
        lpCallbackData: std::ptr::from_ref(&request.reply) as isize,
        ..Default::default()
    };
    let mut button = 0;
    let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), None, None) };
    if result.is_err() {
        return ApprovalAction::Decide(ApprovalChoice::Deny);
    }
    match button {
        id if id == IDYES.0 => ApprovalAction::Decide(ApprovalChoice::Allow),
        APPROVE_AND_TRUST if request.account.is_some() => ApprovalAction::Decide(ApprovalChoice::Trust),
        BLOCK_VISITOR if can_manage => ApprovalAction::Block,
        REPORT_VISITOR if can_report => ApprovalAction::Report,
        _ => ApprovalAction::Decide(ApprovalChoice::Deny),
    }
}

unsafe extern "system" fn approval_event(hwnd: HWND, notification: TASKDIALOG_NOTIFICATIONS, _: WPARAM, _: LPARAM, data: isize) -> HRESULT {
    if notification == TDN_TIMER && unsafe { &*(data as *const tokio::sync::oneshot::Sender<ApprovalChoice>) }.is_closed() {
        unsafe {
            let _ = PostMessageW(Some(hwnd), TDM_CLICK_BUTTON.0 as u32, WPARAM(IDNO.0 as usize), LPARAM(0));
        }
    }
    S_OK
}

pub(super) fn pick_option(parent: HWND, title: PCWSTR, prompt: PCWSTR, options: &[&str]) -> Option<usize> {
    pick_option_while(parent, title, prompt, options, None)
}

pub(super) fn pick_option_while(parent: HWND, title: PCWSTR, prompt: PCWSTR, options: &[&str], current: Option<&dyn Fn() -> bool>) -> Option<usize> {
    let labels: Vec<_> = options.iter().map(|label| wide(label)).collect();
    let choices: Vec<_> =
        labels.iter().enumerate().map(|(index, label)| TASKDIALOG_BUTTON { nButtonID: 1000 + index as i32, pszButtonText: PCWSTR(label.as_ptr()) }).collect();
    let confirm = TASKDIALOG_BUTTON { nButtonID: IDYES.0, pszButtonText: w!("下一步") };
    let config = TASKDIALOGCONFIG {
        cbSize: std::mem::size_of::<TASKDIALOGCONFIG>() as u32,
        hwndParent: parent,
        dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_NO_DEFAULT_RADIO_BUTTON | if current.is_some() { TDF_CALLBACK_TIMER } else { Default::default() },
        pfCallback: current.map(|_| picker_timer as _),
        lpCallbackData: std::ptr::from_ref(&current) as isize,
        dwCommonButtons: TDCBF_CANCEL_BUTTON,
        pszWindowTitle: title,
        pszMainInstruction: prompt,
        cButtons: 1,
        pButtons: &confirm,
        nDefaultButton: IDCANCEL.0,
        cRadioButtons: choices.len() as u32,
        pRadioButtons: choices.as_ptr(),
        ..Default::default()
    };
    let (mut button, mut selection) = (0, 0);
    let result = unsafe { TaskDialogIndirect(&config, Some(&mut button), Some(&mut selection), None) };
    if result.is_ok() && button == IDYES.0 && selection >= 1000 && current.is_none_or(|current| current()) {
        Some((selection - 1000) as usize).filter(|index| *index < options.len())
    } else {
        None
    }
}

unsafe extern "system" fn picker_timer(dialog: HWND, notification: TASKDIALOG_NOTIFICATIONS, _: WPARAM, _: LPARAM, data: isize) -> HRESULT {
    if notification == TDN_TIMER {
        let current = unsafe { &*(data as *const Option<&dyn Fn() -> bool>) };
        if current.is_some_and(|current| !current()) {
            let _ = unsafe { PostMessageW(Some(dialog), TDM_CLICK_BUTTON.0 as u32, WPARAM(IDCANCEL.0 as usize), LPARAM(0)) };
        }
    }
    S_OK
}

pub(super) const REPORT_REASONS: [(&str, &str); 4] = [("spam", "垃圾信息"), ("harassment", "骚扰"), ("fraud", "诈骗"), ("other", "其他")];

pub(super) fn block_visit(id: &SessionId) -> Value {
    json!({"id":id})
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::win::account::IdConnect;

    #[test]
    fn list_mutations_carry_the_selected_principal_and_verified_visit() {
        let lists: Lists = serde_json::from_value(json!({
            "mode": "whitelist", "blacklist": [],
            "whitelist": [{"kind":"device","deviceID":123456789,"label":"Synthetic laptop","addedAt":1764460800}],
        }))
        .unwrap();
        assert!(matches!(lists.mode, ListMode::Whitelist));
        let entry = &lists.entries(ListName::Whitelist)[0];
        assert_eq!(
            serde_json::to_value(ListChange { list: ListName::Whitelist, principal: &entry.principal, label: None }).unwrap(),
            json!({"kind":"device","deviceID":123456789,"list":"whitelist"})
        );
        let visit: RecentVisitor = serde_json::from_value(json!({
            "id":"s_AAAAAAAAAAAAAAAAAAAAAA", "accountID":"32b723cb-0441-44c8-ad49-e3bf5eda87c0",
            "accountName":"Synthetic account", "deviceID":123456789,"deviceName":"Synthetic laptop","at":1764460800,"result":"pending",
        }))
        .unwrap();
        assert_eq!(block_visit(&visit.id), json!({"id":"s_AAAAAAAAAAAAAAAAAAAAAA"}));
    }

    #[test]
    fn old_snapshots_keep_settings_and_replacement_follows_explicit_policy() {
        let legacy = json!({
            "available": true, "reason": "", "permission": "confirm", "verify": "temp", "codeStyle": "alnum6",
            "rotate": "afterSession", "code": "", "hasPassword": false, "lockedUntil": 0, "lockAfterSession": false,
        });
        let id: IdConnect = serde_json::from_value(legacy.clone()).unwrap();
        assert!(id.list_mode.is_none() && id.allows_fixed_password.unwrap_or(true));
        let mut managed = legacy;
        managed["listMode"] = json!("blacklist");
        managed["allowsFixedPassword"] = json!(true);
        managed["restrictions"] = json!([{"field":"verify","value":"fixed","reason":"请先设置符合服务策略的固定密码"}]);
        let id: IdConnect = serde_json::from_value(managed).unwrap();
        assert!(matches!(id.list_mode, Some(ListMode::Blacklist)));
        assert!(id.restriction("verify", "fixed").is_some() && id.allows_fixed_password.unwrap_or(true));
    }
}
