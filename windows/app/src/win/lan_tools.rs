mod discovery;
use std::io;
use std::net::{Ipv4Addr, SocketAddrV4, UdpSocket};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use windows::Win32::Foundation::*;
use windows::Win32::NetworkManagement::IpHelper::*;
use windows::Win32::NetworkManagement::Ndis::IfOperStatusUp;
#[derive(Clone)]
pub(super) struct Adapter {
    index: u32,
    name: String,
    ip: Ipv4Addr,
    prefix: u32,
}

impl Adapter {
    fn broadcast(&self) -> Ipv4Addr {
        (u32::from(self.ip) | (u32::MAX >> self.prefix)).into()
    }

    fn verify_current(&self) -> Result<(), String> {
        if adapters()
            .map_err(|error| format!("无法读取本地网卡：{error}"))?
            .iter()
            .any(|current| current.index == self.index && current.ip == self.ip && current.prefix == self.prefix)
        {
            Ok(())
        } else {
            Err("所选网卡已更改，请重新选择本地网络。".into())
        }
    }
}

pub(super) fn adapters() -> io::Result<Vec<Adapter>> {
    let mut size = 0;
    let status = unsafe { GetIpAddrTable(None, &mut size, false) };
    if status != ERROR_INSUFFICIENT_BUFFER.0 {
        return Err(io::Error::from_raw_os_error(status as i32));
    }
    let mut words = vec![0u32; (size as usize).div_ceil(size_of::<u32>())];
    let table = words.as_mut_ptr().cast::<MIB_IPADDRTABLE>();
    let status = unsafe { GetIpAddrTable(Some(table), &mut size, false) };
    if status != 0 {
        return Err(io::Error::from_raw_os_error(status as i32));
    }
    let offset = std::mem::offset_of!(MIB_IPADDRTABLE, table);
    let count = (words[0] as usize).min((size as usize).saturating_sub(offset) / size_of::<MIB_IPADDRROW_XP>());
    let rows = unsafe { std::slice::from_raw_parts(words.as_ptr().byte_add(offset).cast::<MIB_IPADDRROW_XP>(), count) };
    Ok(rows
        .iter()
        .filter_map(|row| {
            let ip = Ipv4Addr::from(row.dwAddr.to_ne_bytes());
            let mask = u32::from_be(row.dwMask);
            let prefix = mask.leading_ones();
            if !(ip.is_private() || ip.is_link_local()) || !(1..=30).contains(&prefix) || mask != u32::MAX << (32 - prefix) {
                return None;
            }
            let network: Ipv4Addr = (u32::from(ip) & mask).into();
            let broadcast: Ipv4Addr = (u32::from(ip) | !mask).into();
            if !(network.is_private() && broadcast.is_private() || network.is_link_local() && broadcast.is_link_local()) {
                return None;
            }
            let mut details = MIB_IF_ROW2 { InterfaceIndex: row.dwIndex, ..Default::default() };
            if unsafe { GetIfEntry2(&mut details) } != ERROR_SUCCESS
                || details.OperStatus != IfOperStatusUp
                || !matches!(details.Type, MIB_IF_TYPE_ETHERNET | IF_TYPE_IEEE80211)
                || details.InterfaceAndOperStatusFlags._bitfield & 1 == 0
            // HardwareInterface
            {
                return None;
            }
            let name = String::from_utf16_lossy(details.Alias.split(|&ch| ch == 0).next()?);
            Some(Adapter { index: row.dwIndex, name, ip, prefix })
        })
        .collect())
}

use quietdesk_desktop_native::wake::magic_packet;
pub(super) use quietdesk_desktop_native::wake::parse_mac;

impl Adapter {
    pub(super) fn label(&self) -> String {
        format!("{} ({}/{})", self.name, self.ip, self.prefix)
    }

    pub(super) fn wake(&self, target: &str) -> Result<(), String> {
        let mac = parse_mac(target).ok_or("请输入有效的单播 MAC 地址。")?;
        let adapter = self;
        adapter.verify_current()?;
        let socket = UdpSocket::bind((adapter.ip, 0)).map_err(|err| err.to_string())?;
        socket.set_broadcast(true).map_err(|err| err.to_string())?;
        socket.send_to(&magic_packet(mac), SocketAddrV4::new(adapter.broadcast(), 9)).map_err(|err| format!("唤醒包发送失败：{err}"))?;
        Ok(())
    }
}

pub(super) enum Discovery {
    Devices(Vec<(String, String)>),
    Address(SocketAddrV4),
}

pub(super) struct Query {
    cancelled: Arc<AtomicBool>,
    pub results: std::sync::mpsc::Receiver<Result<Discovery, String>>,
}

impl Drop for Query {
    fn drop(&mut self) {
        self.cancelled.store(true, Ordering::Release);
    }
}

impl Query {
    pub(super) fn start(runtime: &tokio::runtime::Handle, adapter: Adapter, instance: Option<String>) -> Self {
        let cancelled = Arc::new(AtomicBool::new(false));
        let cancel = cancelled.clone();
        let (send, results) = std::sync::mpsc::channel();
        runtime.spawn_blocking(move || {
            static ACTIVE: std::sync::Mutex<()> = std::sync::Mutex::new(());
            let _guard = ACTIVE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            if cancel.load(Ordering::Acquire) {
                return;
            }
            let result = adapter.verify_current().and_then(|_| match instance {
                Some(name) => discovery::resolve(&adapter, &name, &cancel).map(Discovery::Address),
                None => discovery::browse(adapter.index, &cancel)
                    .map(|names| Discovery::Devices(names.into_iter().filter_map(|name| Some((discovery::instance_label(&name)?.to_owned(), name))).collect())),
            });
            let _ = send.send(result);
        });
        Self { cancelled, results }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wake_packet_arrives_over_synthetic_loopback() {
        let mac = parse_mac("02:12:34:56:78:9A").unwrap();
        assert_eq!(parse_mac("02123456789a"), Some(mac));
        assert!(parse_mac("02:12-34:56:78:9A").is_none());
        assert!(parse_mac("ff:ff:ff:ff:ff:ff").is_none());
        let receiver = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        receiver.set_read_timeout(Some(std::time::Duration::from_secs(2))).unwrap();
        let sender = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        sender.send_to(&magic_packet(mac), receiver.local_addr().unwrap()).unwrap();
        let mut packet = [0; 128];
        let length = receiver.recv(&mut packet).unwrap();
        assert_eq!(length, 102);
        assert_eq!(packet[..6], [0xff; 6]);
        assert!(packet[6..length].as_chunks::<6>().0.iter().all(|bytes| *bytes == mac));
    }

    #[test]
    fn broadcast_uses_selected_adapter_prefix() {
        let adapter = Adapter { index: 1, name: "SYNTHETIC".into(), ip: Ipv4Addr::new(192, 168, 4, 130), prefix: 25 };
        assert_eq!(adapter.broadcast(), Ipv4Addr::new(192, 168, 4, 255));
    }
}
