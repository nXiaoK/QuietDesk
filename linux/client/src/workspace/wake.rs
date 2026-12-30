//! A wake request names an actual local network, never an arbitrary
//! destination. Re-read the OS interface list immediately before sending.
use super::*;
use quietdesk_desktop_native::wake::{magic_packet, parse_mac};
use std::{
    ffi::CStr,
    net::{Ipv4Addr, SocketAddrV4, UdpSocket},
};

#[derive(Clone)]
struct Link {
    label: String,
    source: Ipv4Addr,
    broadcast: Ipv4Addr,
}
impl Link {
    fn option(&self) -> rpc::OptionName {
        rpc::OptionName {
            id: format!("{}@{}-{}", self.label, self.source, self.broadcast),
            name: format!("{} · {} → {}", self.label, self.source, self.broadcast),
        }
    }
    fn send(&self, mac: [u8; 6], port: u16) -> std::io::Result<()> {
        let socket = UdpSocket::bind((self.source, 0))?;
        socket.set_broadcast(true)?;
        socket.set_write_timeout(Some(Duration::from_millis(200)))?;
        socket.send_to(&magic_packet(mac), SocketAddrV4::new(self.broadcast, port))?;
        Ok(())
    }
}

fn networks() -> Vec<Link> {
    struct Interfaces(*mut libc::ifaddrs);
    impl Drop for Interfaces {
        fn drop(&mut self) {
            // SAFETY: the head is retained exactly until the last borrowed address has been copied.
            unsafe { libc::freeifaddrs(self.0) }
        }
    }
    let mut current = std::ptr::null_mut();
    // SAFETY: getifaddrs writes a linked list owned by the guard below.
    if unsafe { libc::getifaddrs(&mut current) } != 0 {
        return vec![];
    }
    let _guard = Interfaces(current);
    let mut available = vec![];
    // SAFETY: the list remains allocated for this loop. Read IPv4 addresses
    // only after checking the pointer, family and broadcast flag.
    unsafe {
        while !current.is_null() {
            let item = &*current;
            current = item.ifa_next;
            let flags = item.ifa_flags as i32;
            if flags & libc::IFF_UP == 0
                || flags & libc::IFF_BROADCAST == 0
                || flags & (libc::IFF_LOOPBACK | libc::IFF_POINTOPOINT) != 0
                || item.ifa_name.is_null()
            {
                continue;
            }
            let ip = |addr: *mut libc::sockaddr| {
                (!addr.is_null() && (*addr).sa_family as i32 == libc::AF_INET).then(|| {
                    Ipv4Addr::from(
                        (*addr.cast::<libc::sockaddr_in>())
                            .sin_addr
                            .s_addr
                            .to_ne_bytes(),
                    )
                })
            };
            let (Some(source), Some(broadcast)) = (ip(item.ifa_addr), ip(item.ifa_ifu)) else {
                continue;
            };
            if source == broadcast
                || source.is_loopback()
                || source.is_unspecified()
                || broadcast.is_multicast()
                || broadcast.is_unspecified()
            {
                continue;
            }
            let label = CStr::from_ptr(item.ifa_name).to_string_lossy().to_string();
            if label.is_empty() || label.contains(char::is_control) {
                continue;
            }
            available.push(Link {
                label,
                source,
                broadcast,
            });
        }
    }
    available.sort_by_key(|link| link.option().id);
    available
}

#[derive(Default)]
pub(super) struct Networks {
    cached: Vec<rpc::OptionName>,
    fetched: Option<Instant>,
}
impl Networks {
    pub fn update(&mut self, force: bool) {
        if force
            || self
                .fetched
                .is_none_or(|t| t.elapsed() > Duration::from_secs(8))
        {
            self.fetched = Some(Instant::now());
            self.cached = networks().iter().map(Link::option).collect();
        }
    }
    pub fn choices(&self) -> Vec<rpc::OptionName> {
        self.cached.clone()
    }
}

fn resolve(wake: &rpc::WakeData, en: bool) -> Result<(Link, [u8; 6]), Failure> {
    let mac = parse_mac(&wake.mac).ok_or_else(|| {
        Failure::field(
            "mac",
            if en {
                "Enter a unicast MAC address."
            } else {
                "请输入有效的单播 MAC 地址。"
            },
        )
    })?;
    if !wake.broadcast.is_empty() || wake.port != 9 {
        return Err("invalid".into());
    }
    let link = networks()
        .into_iter()
        .find(|link| wake.adapter.as_ref() == Some(&link.option().id))
        .ok_or_else(|| {
            Failure::field(
                "adapter",
                if en {
                    "Choose a currently connected local network."
                } else {
                    "请重新选择当前连接的本地网络。"
                },
            )
        })?;
    Ok((link, mac))
}

impl Desk {
    pub fn wake_state(&self, key: &records::Device) -> rpc::WakeState {
        let adapters = self.networks.choices();
        let saved = self.records.wake(key);
        let status = if adapters.is_empty() {
            Some(
                self.t(
                    "没有可用的 IPv4 广播接口。",
                    "No IPv4 broadcast interface is available.",
                )
                .into(),
            )
        } else if saved
            .as_ref()
            .is_some_and(|s| !adapters.iter().any(|a| Some(&a.id) == s.adapter.as_ref()))
        {
            Some(
                self.t(
                    "原网络已变化，请更新唤醒配置。",
                    "The saved network has changed. Update wake settings.",
                )
                .into(),
            )
        } else {
            None
        };
        rpc::WakeState {
            saved,
            adapters,
            status,
        }
    }
    pub fn save_wake(&mut self, id: &str, wake: Option<rpc::WakeData>) -> Result<(), Failure> {
        let key = self.device_key(id).ok_or("stale")?;
        if let Some(value) = &wake {
            resolve(value, self.prefs.english())?;
        }
        self.records.set_wake(key, wake)
    }
    pub fn wake(&mut self, wake: rpc::WakeData) -> Result<(), Failure> {
        let (link, mac) = resolve(&wake, self.prefs.english())?;
        link.send(mac, 9).map_err(|_| {
            Failure::reason(self.t("无法发出网络唤醒包。", "Could not send the wake packet."))
        })?;
        self.message = Some(
            self.t(
                "已发出唤醒包，请稍后检查设备是否上线。",
                "Wake packet sent. Check the device status shortly.",
            )
            .into(),
        );
        Ok(())
    }
}
#[test]
fn synthetic_interface_limits_wake_to_the_selected_address() {
    let target = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    target
        .set_read_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    let link = Link {
        label: "test".into(),
        source: Ipv4Addr::LOCALHOST,
        broadcast: Ipv4Addr::LOCALHOST,
    };
    let mac = parse_mac("02:01:23:45:67:89").unwrap();
    link.send(mac, target.local_addr().unwrap().port()).unwrap();
    let mut data = [0; 128];
    let (n, sender) = target.recv_from(&mut data).unwrap();
    assert_eq!(n, 102);
    assert!(sender.ip().is_loopback());
    assert_eq!(data[..6], [255; 6]);
    assert!(data[6..102].chunks(6).all(|part| part == mac));
    for bad in [
        "",
        "fffffffffffe!",
        "00:00:00:00:00:00",
        "ff:ff:ff:ff:ff:ff",
        "03-01-02-03-04-05",
    ] {
        assert!(parse_mac(bad).is_none());
    }
    let mut wake = rpc::WakeData {
        mac: "02:01:23:45:67:89".into(),
        adapter: Some(link.option().id),
        port: 9,
        broadcast: "".into(),
    };
    assert!(resolve(&wake, true).is_err());
    wake.broadcast = "203.0.113.55".into();
    assert!(resolve(&wake, true).is_err());
}
