//! Translate validated drafts to native settings. UI reads never return credentials.
use quietdesk_core::outbound_proxy::{Profile, Scope};
use quietdesk_workspace_protocol::rpc::*;
use serde_json::{Value, json};

pub fn scope(key: ProxyScope) -> Scope {
    match key {
        ProxyScope::Account => Scope::Account,
        ProxyScope::Relay => Scope::Relay,
        ProxyScope::Direct => Scope::Direct,
    }
}

pub fn project(
    key: Scope,
    enabled: bool,
    fields: Option<(String, String, String, bool)>,
) -> ProxyStatus {
    let unreadable = enabled && fields.is_none();
    let (kind, host, port, authentication) = fields.unwrap_or_default();
    let scope = match key {
        Scope::Account => ProxyScope::Account,
        Scope::Relay => ProxyScope::Relay,
        Scope::Direct => ProxyScope::Direct,
    };
    let kind = if kind == "socks5" {
        ProxyKind::Socks5
    } else {
        ProxyKind::Connect
    };
    ProxyStatus {
        profile: ProxyProfile {
            scope,
            enabled,
            kind,
            host,
            port,
            authentication,
        },
        unreadable,
    }
}

pub fn validate(input: ProxyWrite, english: bool) -> Result<Option<Value>, Failure> {
    let profile = input.profile;
    if !profile.enabled {
        return Ok(None);
    }
    let invalid = |name: &str, zh: &str, en: &str| {
        Failure::field(
            &format!("{}-{name}", scope(profile.scope).id()),
            if english { en } else { zh },
        )
    };
    let port = profile
        .port
        .parse::<u16>()
        .ok()
        .filter(|p| *p > 0 && profile.port.bytes().all(|c| c.is_ascii_digit()))
        .ok_or_else(|| {
            invalid(
                "port",
                "端口范围为 1 至 65535。",
                "Enter a port from 1 to 65535.",
            )
        })?;
    let protocol = match profile.kind {
        ProxyKind::Connect => "connect",
        ProxyKind::Socks5 => "socks5",
    };
    let mut value = json!({"host":profile.host.trim(), "port":port, "protocol":protocol});
    Profile::parse(value.clone()).map_err(|_| {
        invalid(
            "host",
            "请输入域名或 IP 地址。",
            "Enter a hostname or IP address.",
        )
    })?;
    if profile.authentication {
        let valid =
            |raw: &str| !raw.is_empty() && raw.len() <= 255 && !raw.chars().any(char::is_control);
        if !valid(&input.username) || input.username.contains(':') {
            return Err(invalid(
                "username",
                "请重新输入用户名，不能包含冒号，最多 255 字节。",
                "Re-enter the username without colons, up to 255 bytes.",
            ));
        }
        if !valid(&input.password) {
            return Err(invalid(
                "password",
                "请重新输入密码，最多 255 字节。",
                "Re-enter the password, up to 255 bytes.",
            ));
        }
        value["username"] = input.username.into();
        value["password"] = input.password.into();
    }
    Ok(Some(value))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn checked_per_scope_without_exposing_credentials() {
        let mut draft = ProxyWrite {
            profile: project(Scope::Relay, true, None).profile,
            username: "test".into(),
            password: "fixture".into(),
        };
        assert_eq!(
            validate(draft.clone(), true)
                .err()
                .unwrap()
                .field
                .as_deref(),
            Some("relay-port")
        );
        draft.profile.port = "8080".into();
        draft.profile.host = "https://localhost".into();
        assert_eq!(
            validate(draft.clone(), true)
                .err()
                .unwrap()
                .field
                .as_deref(),
            Some("relay-host")
        );
        draft.profile.host = "::1".into();
        let result = validate(draft.clone(), true).ok().flatten().unwrap();
        assert!(result.get("password").is_none());
        draft.profile.authentication = true;
        draft.password.clear();
        assert_eq!(
            validate(draft.clone(), true)
                .err()
                .unwrap()
                .field
                .as_deref(),
            Some("relay-password")
        );
        draft.profile.enabled = false;
        assert!(matches!(validate(draft, true), Ok(None)));
        let data = serde_json::to_string(&project(Scope::Account, true, None)).unwrap();
        assert!(!data.contains("password") && !data.contains("username"));
    }
}
