//! Local administrator review of the running machine account. Never open a
//! second copy of its profile or accept an account, device or origin from IPC.
use super::super::{account::AccountSlot, app::HostActivity, desktop_session::DesktopLease, localization::english, util::wide};
use quietdesk_core::account::AccountBridge;
use std::io;
use std::os::windows::io::AsRawHandle;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::windows::named_pipe::{ClientOptions, NamedPipeClient, NamedPipeServer, ServerOptions};
use windows::Win32::Foundation::{HANDLE, HLOCAL, LocalFree};
use windows::Win32::Security::Authorization::{ConvertStringSecurityDescriptorToSecurityDescriptorW, GetSecurityInfo, SDDL_REVISION_1, SE_FILE_OBJECT};
use windows::Win32::Security::{IsWellKnownSid, OWNER_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR, PSID, SECURITY_ATTRIBUTES, WinLocalSystemSid};
use windows::Win32::Storage::FileSystem::{SECURITY_IDENTIFICATION, SECURITY_SQOS_PRESENT};
use windows::Win32::UI::WindowsAndMessaging::{IDYES, MB_DEFBUTTON2, MB_ICONINFORMATION, MB_ICONQUESTION, MB_OK, MB_SETFOREGROUND, MB_YESNO, MessageBoxW};
use windows::core::{PCWSTR, w};

const PIPE: &str = r"\\.\pipe\QuietDesk.Unattended.ConnectionReports.v1";
const MAX_ORIGIN: usize = 2048;
const REVIEW_TIME: Duration = Duration::from_secs(90);

fn local_pipe() -> io::Result<NamedPipeServer> {
    let mut descriptor = PSECURITY_DESCRIPTOR::default();
    // Only SYSTEM and elevated administrators. Keep one handle for the
    // lifetime of this host and refuse to share a name with another process.
    unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(w!("O:SYD:P(A;;GA;;;SY)(A;;GA;;;BA)"), SDDL_REVISION_1, &mut descriptor, None)?;
        let mut attrs =
            SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: descriptor.0, bInheritHandle: false.into() };
        let result = ServerOptions::new()
            .first_pipe_instance(true)
            .max_instances(1)
            .reject_remote_clients(true)
            .create_with_security_attributes_raw(PIPE, std::ptr::from_mut(&mut attrs).cast());
        let _ = LocalFree(Some(HLOCAL(descriptor.0)));
        result
    }
}

fn system_owner(pipe: &NamedPipeClient) -> bool {
    let mut owner = PSID::default();
    let mut descriptor = PSECURITY_DESCRIPTOR::default();
    unsafe {
        let result = GetSecurityInfo(
            HANDLE(pipe.as_raw_handle()),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION,
            Some(&mut owner),
            None,
            None,
            None,
            Some(&mut descriptor),
        );
        let ok = result.is_ok() && !owner.0.is_null() && IsWellKnownSid(owner, WinLocalSystemSid).as_bool();
        if !descriptor.0.is_null() {
            let _ = LocalFree(Some(HLOCAL(descriptor.0)));
        }
        ok
    }
}

pub(super) async fn serve(slot: AccountSlot, activity: Arc<HostActivity>) {
    let Ok(mut pipe) = local_pipe() else {
        log::warn!("unattended connection report settings unavailable");
        return;
    };
    while pipe.connect().await.is_ok() {
        let _ = tokio::time::timeout(REVIEW_TIME, review(&mut pipe, &slot, &activity)).await;
        let _ = pipe.disconnect();
    }
}

async fn review(pipe: &mut NamedPipeServer, slot: &AccountSlot, activity: &HostActivity) -> io::Result<()> {
    let Some(account) = slot.get() else { return Ok(()) };
    let Some(state) = account.current_snapshot() else { return Ok(()) };
    let Some(params) = state.diagnostic_preference(&state.connection_report_revision) else { return Ok(()) };
    let enable = state.connection_report_revision.is_empty();
    let server = &state.server.url;
    if server.is_empty() || server.len() > MAX_ORIGIN || enable && !state.server.features.connection_reports {
        return Ok(());
    }
    let _guard = if enable {
        let Some(guard) = activity.begin_account_consent() else { return Ok(()) };
        Some(guard)
    } else {
        None
    };
    pipe.write_u16(server.len() as u16).await?;
    pipe.write_all(server.as_bytes()).await?;
    pipe.write_u8(u8::from(enable)).await?;
    if pipe.read_u8().await? != 1 {
        return Ok(());
    }
    // Only the local kernel may commit a change, against the reviewed
    // membership and revision. A stale dialog cannot follow a new login.
    let ok = tokio::task::spawn_blocking(move || {
        let Some(latest) = account.current_snapshot() else { return false };
        latest.helper_generation == state.helper_generation
            && latest.directory_epoch == state.directory_epoch
            && latest.membership() == state.membership()
            && latest.connection_report_revision == state.connection_report_revision
            && account.request("account.connectionReports.set", params).is_ok_and(|r| acknowledged(enable, &r))
    })
    .await
    .unwrap_or(false);
    pipe.write_u8(u8::from(ok)).await?;
    // DisconnectNamedPipe discards unread data.
    let _ = tokio::time::timeout(Duration::from_secs(2), pipe.read_u8()).await;
    Ok(())
}

fn acknowledged(enabled: bool, result: &serde_json::Value) -> bool {
    match result.get("revision") {
        Some(serde_json::Value::String(rev)) if enabled => rev.len() == 32 && rev.bytes().all(|b| b.is_ascii_hexdigit()),
        Some(serde_json::Value::String(rev)) => rev.is_empty(),
        None => !enabled && result.is_object(),
        _ => false,
    }
}

async fn read_review(pipe: &mut (impl tokio::io::AsyncRead + Unpin)) -> io::Result<(String, bool)> {
    let len = pipe.read_u16().await? as usize;
    if !(1..=MAX_ORIGIN).contains(&len) {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut bytes = vec![0; len];
    pipe.read_exact(&mut bytes).await?;
    let origin = String::from_utf8(bytes).map_err(|_| io::ErrorKind::InvalidData)?;
    if origin.chars().any(char::is_control) {
        return Err(io::ErrorKind::InvalidData.into());
    }
    match pipe.read_u8().await? {
        change @ 0..=1 => Ok((origin, change == 1)),
        _ => Err(io::ErrorKind::InvalidData.into()),
    }
}

pub(super) fn edit() -> Result<(), &'static str> {
    let runtime = super::super::app::network_runtime();
    let mut pipe = runtime
        .block_on(async { ClientOptions::new().security_qos_flags((SECURITY_IDENTIFICATION | SECURITY_SQOS_PRESENT).0).open(PIPE) })
        .map_err(|_| "no active unattended host")?;
    if !system_owner(&pipe) {
        return Err("untrusted unattended host");
    }
    let (server, enable) = runtime
        .block_on(async { tokio::time::timeout(Duration::from_secs(5), read_review(&mut pipe)).await })
        .ok()
        .and_then(Result::ok)
        .ok_or("unattended consent not available")?;
    let desktop = DesktopLease::acquire();
    desktop.initial_status().map_err(|_| "local confirmation required")?;
    let text = if enable {
        format!("{}\n\n{}", if english() { "Boot access · Reports off" } else { "开机无人值守 · 连接诊断已关闭" }, super::report_prompt(&server))
    } else if english() {
        format!("Boot access · Reports enabled\n\nStop sending connection reports to {server} and clear pending reports?")
    } else {
        format!("开机无人值守 · 连接诊断已开启\n\n停止向 {server} 发送逐次连接记录并清除待发记录？")
    };
    if unsafe { MessageBoxW(None, PCWSTR(wide(&text).as_ptr()), w!("QuietDesk"), MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2 | MB_SETFOREGROUND) } != IDYES {
        return Ok(());
    }
    desktop.check().map_err(|_| "desktop changed")?;
    let ok = runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(15), async {
            pipe.write_u8(1).await?;
            let ok = pipe.read_u8().await? == 1;
            let _ = pipe.write_u8(0).await;
            Ok::<_, io::Error>(ok)
        })
        .await
    });
    if !matches!(ok, Ok(Ok(true))) {
        return Err("unattended preference not confirmed");
    }
    let message = match (english(), enable) {
        (true, true) => "Boot access reports enabled.",
        (true, false) => "Boot access reports disabled.",
        (false, true) => "已开启开机无人值守连接诊断。",
        (false, false) => "已关闭开机无人值守连接诊断。",
    };
    unsafe { MessageBoxW(None, PCWSTR(wide(message).as_ptr()), w!("QuietDesk"), MB_OK | MB_ICONINFORMATION | MB_SETFOREGROUND) };
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::win::account::{Phase, Profile, Snapshot};
    use serde_json::json;
    use uuid::Uuid;

    #[test]
    fn consent_is_scoped_to_the_displayed_device_and_revision() {
        let mut snapshot = Snapshot::default();
        assert!(snapshot.diagnostic_preference("").is_none());
        snapshot.phase = Phase::LoggedIn;
        snapshot.server.url = "https://example.test".into();
        snapshot.device.uuid = Uuid::new_v4();
        let owner = Uuid::new_v4();
        snapshot.account = Some(Profile { id: owner, username: "fixture".into(), name: "local".into() });
        let on = snapshot.diagnostic_preference("").unwrap();
        assert_eq!(on, json!({"accountID":owner, "deviceUUID":snapshot.device.uuid, "server":"https://example.test", "revision":"", "enabled":true}));
        let rev = "a".repeat(32);
        assert_eq!(snapshot.diagnostic_preference(&rev).unwrap()["enabled"], false);
        assert!(acknowledged(true, &json!({"revision":rev})));
        assert!(acknowledged(false, &json!({})));
        assert!(acknowledged(false, &json!({"revision":""})));
        assert!(!acknowledged(false, &json!({"revision":rev})));
        assert!(!acknowledged(true, &json!({})));
        assert!(!acknowledged(true, &json!({"revision":"invalid"})));
        assert!(!acknowledged(false, &json!(null)));
    }

    #[tokio::test]
    async fn bounded_local_review_rejects_malformed_changes() {
        for bytes in [&b"\0\0"[..], b"\xff\xff", b"\0\x02a", b"\0\x01a\x02", b"\0\x02a\n\x01", b"\0\x01\xff\x01"] {
            assert!(read_review(&mut &bytes[..]).await.is_err());
        }
        for (flag, expected) in [(0, false), (1, true)] {
            let mut request = b"\x00\x14https://example.test".to_vec();
            request.push(flag);
            assert_eq!(read_review(&mut &request[..]).await.unwrap(), ("https://example.test".into(), expected));
        }
    }
}
