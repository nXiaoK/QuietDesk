use super::Adapter;
use crate::win::util::wide;
use std::ffi::c_void;
use std::net::{Ipv4Addr, SocketAddrV4};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, SyncSender};
use std::time::{Duration, Instant};
use windows::Win32::Foundation::*;
use windows::Win32::NetworkManagement::Dns::*;
use windows::core::{PWSTR, w};

const SERVICE: &str = "_quietdesk._tcp.local";
const LIMIT: usize = 12;
static QUERY_ID: AtomicUsize = AtomicUsize::new(1);
static BROWSE: Mutex<Option<(usize, SyncSender<String>)>> = Mutex::new(None);
static RESOLVE: Mutex<Option<(usize, SyncSender<Option<SocketAddrV4>>)>> = Mutex::new(None);

pub(super) fn instance_label(name: &str) -> Option<&str> {
    let name = name.trim_end_matches('.');
    let split = name.len().checked_sub(SERVICE.len() + 1)?;
    let (label, domain) = name.split_at_checked(split)?;
    (domain.strip_prefix('.').is_some_and(|domain| domain.eq_ignore_ascii_case(SERVICE))
        && !label.is_empty()
        && label.len() <= 255
        && !label.chars().any(char::is_control))
    .then_some(label)
}

impl Adapter {
    fn contains_host(&self, ip: Ipv4Addr) -> bool {
        let mask = u32::MAX << (32 - self.prefix);
        let network = u32::from(self.ip) & mask;
        let candidate = u32::from(ip);
        (candidate & mask) == network && candidate != network && ip != self.broadcast() && ip != self.ip
    }
}

fn collect<T>(rx: &Receiver<T>, deadline: Instant, cancel: &AtomicBool) -> Option<T> {
    while !cancel.load(Ordering::Acquire) && Instant::now() < deadline {
        if let Ok(item) = rx.recv_timeout(Duration::from_millis(40)) {
            return Some(item);
        }
    }
    None
}

pub(super) fn browse(index: u32, cancel: &AtomicBool) -> Result<Vec<String>, String> {
    let (tx, rx) = mpsc::sync_channel(LIMIT);
    let id = QUERY_ID.fetch_add(1, Ordering::Relaxed);
    *BROWSE.lock().unwrap() = Some((id, tx));
    let request = DNS_SERVICE_BROWSE_REQUEST {
        Version: DNS_QUERY_REQUEST_VERSION1.0,
        InterfaceIndex: index,
        QueryName: w!("_quietdesk._tcp.local"),
        Anonymous: DNS_SERVICE_BROWSE_REQUEST_0 { pBrowseCallback: Some(browse_reply) },
        pQueryContext: id as *mut c_void,
    };
    let mut handle = DNS_SERVICE_CANCEL::default();
    let status = unsafe { DnsServiceBrowse(&request, &mut handle) };
    let mut names = Vec::new();
    if status == DNS_REQUEST_PENDING {
        let deadline = Instant::now() + Duration::from_secs(3);
        while names.len() < LIMIT {
            let Some(name) = collect(&rx, deadline, cancel) else { break };
            if !names.iter().any(|seen: &String| seen.eq_ignore_ascii_case(&name)) {
                names.push(name);
            }
        }
        unsafe { DnsServiceBrowseCancel(&handle) };
    }
    BROWSE.lock().unwrap().take_if(|(query, _)| *query == id);
    if status != DNS_REQUEST_PENDING {
        return Err(format!("无法开始 Bonjour 查找（Windows 错误 {status}）。"));
    }
    names.sort_unstable();
    Ok(names)
}

unsafe extern "system" fn browse_reply(status: u32, context: *const c_void, records: *const DNS_RECORDW) {
    unsafe {
        if status == 0
            && let Some((_, tx)) = BROWSE.lock().unwrap().as_ref().filter(|(id, _)| *id == context as usize)
        {
            let mut next = records;
            while let Some(record) = next.as_ref() {
                next = record.pNext;
                if record.wType == DNS_TYPE_PTR.0
                    && record.dwTtl != 0
                    && let Ok(name) = record.Data.PTR.pNameHost.to_string()
                    && instance_label(&name).is_some()
                {
                    let _ = tx.try_send(name);
                }
            }
        }
        if !records.is_null() {
            DnsFree(Some(records.cast()), DnsFreeRecordList);
        }
    }
}

pub(super) fn resolve(adapter: &Adapter, name: &str, cancel: &AtomicBool) -> Result<SocketAddrV4, String> {
    let (tx, rx) = mpsc::sync_channel(1);
    let id = QUERY_ID.fetch_add(1, Ordering::Relaxed);
    *RESOLVE.lock().unwrap() = Some((id, tx));
    let mut name = wide(name);
    let request = DNS_SERVICE_RESOLVE_REQUEST {
        Version: DNS_QUERY_REQUEST_VERSION1.0,
        InterfaceIndex: adapter.index,
        QueryName: PWSTR(name.as_mut_ptr()),
        pResolveCompletionCallback: Some(resolve_reply),
        pQueryContext: id as *mut c_void,
    };
    let mut handle = DNS_SERVICE_CANCEL::default();
    let status = unsafe { DnsServiceResolve(&request, &mut handle) };
    let address = if status == DNS_REQUEST_PENDING {
        let reply = collect(&rx, Instant::now() + Duration::from_secs(3), cancel);
        if reply.is_none() {
            unsafe { DnsServiceResolveCancel(&handle) };
        }
        reply.flatten()
    } else {
        None
    };
    RESOLVE.lock().unwrap().take_if(|(query, _)| *query == id);
    if status != DNS_REQUEST_PENDING {
        return Err(format!("无法查询设备的 Bonjour 地址（Windows 错误 {status}）。"));
    }
    address.filter(|address| adapter.contains_host(*address.ip())).ok_or_else(|| "设备未返回所选局域网内可用的 IPv4 地址和端口。".to_owned())
}

unsafe extern "system" fn resolve_reply(status: u32, context: *const c_void, instance: *const DNS_SERVICE_INSTANCE) {
    unsafe {
        if let Some((_, tx)) = RESOLVE.lock().unwrap().as_ref().filter(|(id, _)| *id == context as usize) {
            let address = instance.as_ref().filter(|record| status == 0 && record.wPort != 0).and_then(|record| {
                let ip = Ipv4Addr::from(record.ip4Address.as_ref()?.to_ne_bytes());
                Some(SocketAddrV4::new(ip, record.wPort))
            });
            let _ = tx.try_send(address);
        }
        if !instance.is_null() {
            DnsServiceFreeInstance(instance);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_quietdesk_instances_and_local_subnet_endpoints_are_used() {
        assert_eq!(instance_label("SYNTHETIC._quietdesk._tcp.local."), Some("SYNTHETIC"));
        assert_eq!(instance_label("SYNTHETIC._ssh._tcp.local"), None);
        assert_eq!(instance_label("SYNTHETIC._quietdesk._tcp.local.example"), None);
        assert_eq!(instance_label("μ_quietdesk._tcp.local"), None);
        let adapter = Adapter { index: 1, name: "SYNTHETIC".into(), ip: "192.168.4.5".parse().unwrap(), prefix: 24 };
        assert!(adapter.contains_host("192.168.4.6".parse().unwrap()));
        for bad in ["192.168.4.5", "192.168.4.255", "192.168.4.0", "192.168.5.6"] {
            assert!(!adapter.contains_host(bad.parse().unwrap()));
        }
    }
}
