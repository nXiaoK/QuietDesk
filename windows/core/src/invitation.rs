//! Shareable connection token (`quietdesk://host:port#code`) matching `ConnectionInvitation.swift`.

use crate::error::{DeskError, Result};
use crate::pairing::PairingKey;
use std::collections::HashSet;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, ToSocketAddrs, UdpSocket};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConnectionInvitation {
    pub address: String,
    pub port: u16,
    pub code: String,
}

impl ConnectionInvitation {
    pub const PREFIX: &'static str = "quietdesk://";
    pub const MAXIMUM_LENGTH: usize = 512;

    pub fn new(address: &str, port: u16, key: &PairingKey) -> Result<Self> {
        let Some(address) = Self::canonical(address) else {
            return Err(DeskError::invalid("连接信息需要有效的地址和端口"));
        };
        if port == 0 {
            return Err(DeskError::invalid("连接信息需要有效的地址和端口"));
        }
        Ok(Self { address, port, code: key.code() })
    }

    pub fn text(&self) -> String {
        let host = if self.address.contains(':') { format!("[{}]", self.address) } else { self.address.clone() };
        format!("{}{host}:{}#{}", Self::PREFIX, self.port, self.code)
    }

    /// Parses pasted invitation text; returns `None` if incomplete or malformed so ordinary text fields stay untouched.
    pub fn parse(text: &str) -> Option<Self> {
        let text = text.trim();
        if text.len() > Self::MAXIMUM_LENGTH {
            return None;
        }
        let (scheme, body) = text.split_at_checked(Self::PREFIX.len())?;
        if !scheme.eq_ignore_ascii_case(Self::PREFIX) {
            return None;
        }
        let (endpoint, code_part) = body.split_once('#')?;
        if code_part.contains('#') {
            return None;
        }
        let key = PairingKey::parse(code_part).ok()?;
        let (host, port_text) = if let Some(after_open) = endpoint.strip_prefix('[') {
            let (inside, after_close) = after_open.split_once("]:")?;
            if !inside.contains(':') {
                return None;
            }
            (inside, after_close)
        } else {
            let (before_port, port_part) = endpoint.rsplit_once(':')?;
            if before_port.contains(':') {
                return None;
            }
            (before_port, port_part)
        };
        if port_text.is_empty() || !port_text.bytes().all(|byte| byte.is_ascii_digit()) {
            return None;
        }
        let port: u16 = port_text.parse().ok()?;
        if port == 0 {
            return None;
        }
        let address = Self::canonical(host)?;
        Some(Self { address, port, code: key.code() })
    }

    fn canonical(address: &str) -> Option<String> {
        if address.is_empty() || address.len() > 253 {
            return None;
        }
        let lower = address.to_ascii_lowercase();
        if address.contains(':') {
            if address.contains('%') {
                return None;
            }
            let ip: Ipv6Addr = address.parse().ok()?;
            return Some(ip.to_string().to_ascii_lowercase());
        }
        if let Ok(ip) = address.parse::<Ipv4Addr>() {
            if ip.to_string() != address {
                return None;
            }
            return Some(ip.to_string());
        }
        let labels_valid = address.split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
        });
        labels_valid.then_some(lower)
    }

    /// Discovers non-loopback, non-link-local, non-CGNAT local addresses, default route first.
    pub fn local_addresses(hostname_hint: Option<&str>) -> Vec<String> {
        let mut out = Vec::new();
        let mut seen = HashSet::new();
        let mut push = |ip: IpAddr| {
            if !usable_lan_ip(ip) {
                return;
            }
            let formatted = ip.to_string().to_ascii_lowercase();
            if seen.insert(formatted.clone()) {
                out.push(formatted);
            }
        };

        for (bind_addr, probe_target) in [
            (SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0), SocketAddr::new(IpAddr::V4(Ipv4Addr::new(192, 0, 2, 1)), 9)),
            (SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), 0), SocketAddr::new(IpAddr::V6(Ipv6Addr::new(0x2001, 0x0db8, 0, 0, 0, 0, 0, 1)), 9)),
        ] {
            if let Ok(socket) = UdpSocket::bind(bind_addr)
                && socket.connect(probe_target).is_ok()
                && let Ok(local) = socket.local_addr()
            {
                push(local.ip());
            }
        }

        if let Some(host) = hostname_hint.map(str::trim).filter(|name| !name.is_empty())
            && let Ok(resolved) = (host, 0u16).to_socket_addrs()
        {
            for addr in resolved {
                push(addr.ip());
            }
        }
        out
    }
}

fn usable_lan_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let octets = v4.octets();
            !v4.is_unspecified()
                && !v4.is_loopback()
                && !v4.is_link_local()
                && !v4.is_multicast()
                && !v4.is_broadcast()
                && !matches!(octets, [100, 64..=127, _, _])
        }
        IpAddr::V6(v6) => {
            !v6.is_unspecified()
                && !v6.is_loopback()
                && !v6.is_unicast_link_local()
                && !v6.is_multicast()
                && !(v6.segments()[0] == 0xfd7a && v6.segments()[1] == 0x115c && v6.segments()[2] == 0xa1e0)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invitation_round_trips_ipv4_ipv6_and_hostname() {
        let key = PairingKey::generate().unwrap();
        let v4 = ConnectionInvitation::new("192.168.1.10", 5908, &key).unwrap();
        assert_eq!(v4.text(), format!("quietdesk://192.168.1.10:5908#{}", key.code()));
        assert_eq!(ConnectionInvitation::parse(&v4.text()), Some(v4.clone()));
        let messy = format!("\n  QuietDesk://192.168.1.10:5908#{}\t", key.code().replace('-', "").to_lowercase());
        assert_eq!(ConnectionInvitation::parse(&messy), Some(v4));

        let named = ConnectionInvitation::new("Studio.local", 6000, &key).unwrap();
        assert_eq!(named.address, "studio.local");
        assert_eq!(ConnectionInvitation::parse(&named.text()), Some(named));

        let v6 = ConnectionInvitation::new("2001:DB8::5", 5908, &key).unwrap();
        assert!(v6.text().starts_with("quietdesk://[2001:db8::5]:5908#"));
        assert_eq!(ConnectionInvitation::parse(&v6.text()), Some(v6));
    }

    #[test]
    fn invitation_rejects_partial_or_invalid_inputs() {
        let key = PairingKey::generate().unwrap();
        let code = key.code();
        for invalid in [
            "192.168.1.10".to_string(),
            "来自 Mac 的邀请链接".to_string(),
            "192.168.1.10:5908".to_string(),
            code.clone(),
            "quietdesk://192.168.1.10:5908".to_string(),
            format!("quietdesk://192.168.1.10#{code}"),
            format!("quietdesk://192.168.1.10:0#{code}"),
            format!("quietdesk://192.168.1.10:70000#{code}"),
            format!("quietdesk://[192.168.1.10]:5908#{code}"),
            format!("quietdesk://2001:db8::5:5908#{code}"),
            format!("quietdesk://[fe80::1%eth0]:5908#{code}"),
            format!("quietdesk://[custom:100.64.0.1]:5908#{code}"),
            format!("quietdesk://custom:192.168.1.1:5908#{code}"),
            format!("quietdesk://invalid:100.63.0.1:5908#{code}"),
            format!("see quietdesk://192.168.1.10:5908#{code}"),
        ] {
            assert_eq!(ConnectionInvitation::parse(&invalid), None, "unexpectedly accepted: {invalid}");
        }
        assert!(ConnectionInvitation::new("", 5908, &key).is_err());
        assert!(ConnectionInvitation::new("192.168.1.10", 0, &key).is_err());
        assert!(ConnectionInvitation::new("custom:192.168.1.1", 5908, &key).is_err());
    }
}
