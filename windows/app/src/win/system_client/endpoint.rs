use std::net::{Ipv4Addr, Ipv6Addr};

#[derive(Clone, Copy)]
pub(super) enum Service {
    Rdp,
    Vnc,
    Ssh,
}

impl Service {
    fn default_port(self) -> u16 {
        match self {
            Self::Rdp => 3389,
            Self::Vnc => 5900,
            Self::Ssh => 22,
        }
    }
}

pub(super) struct Target {
    pub(super) service: Service,
    pub(super) host: String,
    pub(super) port: u16,
    pub(super) user: Option<String>,
}

impl Target {
    pub(super) fn parse(service: Service, host: &str, port: &str, user: &str) -> Result<Self, &'static str> {
        let address = host.trim();
        let ipv6 = address.strip_prefix('[').and_then(|value| value.strip_suffix(']')).unwrap_or(address);
        let host = if let Ok(ip) = ipv6.parse::<Ipv6Addr>() {
            ip.to_string()
        } else if let Ok(ip) = address.parse::<Ipv4Addr>() {
            ip.to_string()
        } else if is_hostname(address) {
            address.to_ascii_lowercase()
        } else {
            return Err("请输入一个域名、IPv4 或 IPv6 地址，端口请单独填写。");
        };
        let port = port.trim();
        let port = if port.is_empty() {
            service.default_port()
        } else {
            port.parse::<u16>().ok().filter(|value| *value != 0 && port.bytes().all(|b| b.is_ascii_digit())).ok_or("请输入 1 至 65535 之间的端口。")?
        };
        let user = user.trim();
        let user = if matches!(service, Service::Ssh) && !user.is_empty() {
            if user.len() > 255
                || !user.as_bytes().first().is_some_and(|b| b.is_ascii_alphanumeric() || *b == b'_')
                || !user.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
            {
                return Err("SSH 用户名仅支持英文字母、数字、点、下划线和短横线。");
            }
            Some(user.to_string())
        } else {
            None
        };
        Ok(Self { service, host, port, user })
    }

    pub(super) fn authority(&self) -> String {
        if self.host.contains(':') { format!("[{}]:{}", self.host, self.port) } else { format!("{}:{}", self.host, self.port) }
    }
}

fn is_hostname(address: &str) -> bool {
    let name = address.strip_suffix('.').unwrap_or(address);
    name.len() <= 253
        && name.bytes().any(|b| b.is_ascii_alphabetic())
        && name.split('.').all(|label| {
            let bytes = label.as_bytes();
            bytes.len() <= 63
                && bytes.first().is_some_and(u8::is_ascii_alphanumeric)
                && bytes.last().is_some_and(u8::is_ascii_alphanumeric)
                && bytes.iter().all(|b| b.is_ascii_alphanumeric() || *b == b'-')
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn routes_one_target_per_protocol() {
        let rdp = Target::parse(Service::Rdp, " Lab.EXAMPLE. ", "", "").unwrap();
        assert_eq!(rdp.authority(), "lab.example.:3389");
        assert!(matches!(rdp.service, Service::Rdp));
        let vnc = Target::parse(Service::Vnc, "127.0.0.1", "5908", "").unwrap();
        assert_eq!(vnc.authority(), "127.0.0.1:5908");
        let ssh = Target::parse(Service::Ssh, "[2001:db8::1]", "", "test.user").unwrap();
        assert_eq!(ssh.authority(), "[2001:db8::1]:22");
        assert_eq!(ssh.user.as_deref(), Some("test.user"));
    }

    #[test]
    fn rejects_credentials_and_client_syntax_in_the_target() {
        for host in ["user:password@local", "vnc://localhost", "localhost /admin", "-option", "127.0.0.999", "[127.0.0.1]", "fe80::1%en0", "host.com\ncommand"]
        {
            assert!(Target::parse(Service::Rdp, host, "", "").is_err(), "{host}");
        }
        for port in ["+22", "0", "65536"] {
            assert!(Target::parse(Service::Ssh, "localhost", port, "").is_err(), "{port}");
        }
        assert!(Target::parse(Service::Ssh, "localhost", "", "user:password").is_err());
    }
}
