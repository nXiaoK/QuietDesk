//! Validation before dispatch. The account kernel validates the actual origin,
//! certificate, one-time link and device ownership separately.
pub use quietdesk_core::account::{OFFICIAL_ORIGIN, official_origin};
use quietdesk_workspace_protocol::rpc::*;
use serde_json::{Value, json};

pub type Request = (&'static str, Value);

fn error(field: &str, english: bool, zh: &str, en: &str) -> Failure {
    Failure::field(field, if english { en } else { zh })
}

/// Only the current account may read a directory cache from the official
/// namespace. Older unscoped drafts remain untouched on disk.
pub fn directory_cache_matches(name: &str, owner: &str) -> bool {
    let Some((server, account)) = name
        .strip_prefix("official-directory-")
        .and_then(|name| name.strip_suffix(".json"))
        .and_then(|name| name.split_once('-'))
    else {
        return false;
    };
    server.len() == 32
        && server.bytes().all(|c| c.is_ascii_hexdigit())
        && account == owner
        && account.parse::<uuid::Uuid>().is_ok_and(|id| !id.is_nil())
}

pub fn probe() -> Request {
    ("account.server.set", json!({"url": OFFICIAL_ORIGIN}))
}

/// Validate both the reported web base and the actual external browser target.
/// Never use a base supplied by the server as the source of trust.
pub fn web_allowed(base: &str, url: &str) -> bool {
    if !official_origin(base)
        || url.len() > 2048
        || url.contains(['\\', '\0'])
        || url.contains(char::is_control)
        || url.contains(char::is_whitespace)
    {
        return false;
    }
    let Some((scheme, remainder)) = url.split_once("://") else {
        return false;
    };
    let end = remainder.find(['/', '?', '#']).unwrap_or(remainder.len());
    let (authority, path) = remainder.split_at(end);
    official_origin(&format!("{scheme}://{authority}")) && !path.starts_with("//")
}

fn decode_field(input: &str) -> Option<Vec<u8>> {
    if !input
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    {
        return None;
    }
    let mut encoded = input.replace('-', "+").replace('_', "/");
    while !encoded.len().is_multiple_of(4) {
        encoded.push('=');
    }
    quietdesk_core::update::decode_base64_strict(&encoded)
}

/// The wire format has two base64url fields. Extra fields, including alternate
/// trust anchors, are invalid even for an otherwise official link.
pub fn official_link(link: &str) -> bool {
    let Some(query) = link
        .strip_prefix("quietdesk://enroll?")
        .filter(|_| link.len() <= 512)
    else {
        return false;
    };
    let (mut origin, mut token) = (false, false);
    for pair in query.split('&') {
        match pair.split_once('=') {
            Some(("s", value)) if !origin => {
                let Some(bytes) = decode_field(value) else {
                    return false;
                };
                if !std::str::from_utf8(&bytes)
                    .is_ok_and(|s| !s.ends_with('/') && official_origin(s))
                {
                    return false;
                }
                origin = true;
            }
            Some(("t", value)) if !token && decode_field(value).is_some_and(|t| t.len() == 32) => {
                token = true;
            }
            _ => return false,
        }
    }
    origin && token
}

pub fn enrollment_code(text: &str, english: bool) -> Result<String, Failure> {
    let value = text.trim().replace([' ', '-'], "").to_ascii_uppercase();
    if value.len() != 8
        || !value
            .bytes()
            .all(|b| b"23456789ABCDEFGHJKLMNPQRSTUVWXYZ".contains(&b))
    {
        return Err(error(
            "code",
            english,
            "请输入 8 位设备码。",
            "Enter the eight-character device code.",
        ));
    }
    Ok(value)
}

pub fn sign_in(input: SignIn, english: bool) -> Result<Request, Failure> {
    if input.username.trim().is_empty() || input.username.len() > 254 {
        return Err(error(
            "username",
            english,
            "请输入账号，最多 254 字节。",
            "Enter an account name, up to 254 bytes.",
        ));
    }
    if input.password.is_empty() || input.password.len() > 512 {
        return Err(error(
            "password",
            english,
            "请输入密码，最多 512 字节。",
            "Enter a password, up to 512 bytes.",
        ));
    }
    if input.totp.len() > 32 {
        return Err(error(
            "totp",
            english,
            "请检查两步验证码。",
            "Check the authenticator code.",
        ));
    }
    Ok((
        "account.login.password",
        json!({"username":input.username,"password":input.password,"totp":input.totp}),
    ))
}

pub fn link(text: &str, english: bool) -> Result<Request, Failure> {
    let link = text.trim();
    if !official_link(link) {
        return Err(error(
            "link",
            english,
            "请输入完整的 QuietDesk 登录链接。",
            "Enter a complete QuietDesk sign-in link.",
        ));
    }
    Ok(("account.login.link", json!({"link":link})))
}

pub fn change_device(
    input: AccountDeviceChange,
    local: bool,
    english: bool,
) -> Result<Request, Failure> {
    match input.step {
        AccountDeviceStep::Remove if !local => {
            Ok(("account.devices.remove", json!({"uuid":input.id})))
        }
        AccountDeviceStep::Rename => {
            let name = input.name.as_deref().unwrap_or_default().trim();
            if name.is_empty() || name.chars().count() > 64 || name.contains(char::is_control) {
                return Err(error(
                    &format!("device-{}", input.id),
                    english,
                    "设备名称应为 1 至 64 个字符。",
                    "Use 1 to 64 characters for the device name.",
                ));
            }
            Ok((
                "account.devices.rename",
                json!({"uuid":input.id, "name":name}),
            ))
        }
        _ => Err("stale".into()),
    }
}

pub fn note_action(
    note: Option<&SessionNote>,
    input: &NoteChange,
    english: bool,
) -> Result<(&'static str, String), Failure> {
    let Some(note) = note else {
        return if input.step == NoteStep::List && input.id.is_none() {
            Ok(("list", String::new()))
        } else {
            Err("stale".into())
        };
    };
    if input.id.as_ref() != Some(&note.id) {
        return Err("stale".into());
    }
    let step = match input.step {
        NoteStep::Open if note.incoming && note.status == NoteStatus::Pending => "open",
        NoteStep::Send if !note.incoming && note.status == NoteStatus::Allowed => {
            let body = input.body.as_deref().unwrap_or("").trim();
            if body.is_empty() || body.len() > 2048 {
                return Err(error(
                    &format!("body-{}", note.id),
                    english,
                    "请输入不超过 2048 字节的留言。",
                    "Enter a message of up to 2048 bytes.",
                ));
            }
            return Ok(("send", body.into()));
        }
        NoteStep::Cancel if note.status != NoteStatus::Delivered => "cancel",
        NoteStep::Delete if note.status == NoteStatus::Delivered => "delete",
        _ => return Err("stale".into()),
    };
    Ok((step, String::new()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cache_names_must_be_official_and_owned() {
        let owner = uuid::Uuid::new_v4().to_string();
        let old = format!("directory-{}-{owner}.json", "a".repeat(32));
        let current = format!("official-{old}");
        assert!(directory_cache_matches(&current, &owner));
        assert!(!directory_cache_matches(&old, &owner));
        assert!(!directory_cache_matches(
            &current,
            &uuid::Uuid::new_v4().to_string()
        ));
        assert!(!directory_cache_matches(&format!("../{current}"), &owner));
    }

    #[test]
    fn login_targets_and_probes_are_official_only() {
        assert_eq!(
            probe(),
            ("account.server.set", json!({"url":OFFICIAL_ORIGIN}))
        );
        for good in [OFFICIAL_ORIGIN, "HTTPS://DESK.XIAOK.EU.ORG:443/"] {
            assert!(official_origin(good));
            assert!(web_allowed(
                good,
                &format!("{}/register", good.trim_end_matches('/'))
            ));
            assert!(web_allowed(
                good,
                "https://desk.xiaok.eu.org/verify?code=ABCD"
            ));
        }
        for bad in [
            "http://desk.xiaok.eu.org",
            "http://127.0.0.1:8000",
            "https://desk.xiaok.eu.org.",
            "https://desk.xiaok.eu.org:8443",
            "https://desk.xiaok.eu.org@evil.invalid",
            "https://desk.xiaok.eu.org.invalid",
            "https://desk.xiaok.eu.org\\@invalid",
            "https://desk.xiaok.eu.org//invalid",
            "https://desk.xiaok.eu.org\n.invalid",
            "https://user@desk.xiaok.eu.org",
            "https://[::1]:443",
        ] {
            assert!(!official_origin(bad));
            assert!(!web_allowed(bad, bad));
            assert!(!web_allowed(OFFICIAL_ORIGIN, bad));
        }
    }

    #[test]
    fn links_cannot_change_origin_or_trust() {
        let field = |text: &str| {
            openssl::base64::encode_block(text.as_bytes())
                .trim_end_matches('=')
                .replace('+', "-")
                .replace('/', "_")
        };
        let make = |origin: &str| {
            format!(
                "quietdesk://enroll?s={}&t={}",
                field(origin),
                field(&"a".repeat(32))
            )
        };
        let valid = make(OFFICIAL_ORIGIN);
        assert!(link(&valid, true).is_ok());
        assert!(link(&make("https://desk.xiaok.eu.org:443"), true).is_ok());
        for bad in [
            make("https://desk.xiaok.eu.org:444"),
            make("https://desk.xiaok.eu.org.invalid"),
            make("https://desk.xiaok.eu.org@evil.invalid"),
            make("http://127.0.0.1:8080"),
            format!("{valid}&f={}", "0".repeat(64)),
            format!("{valid}&s={}", field(OFFICIAL_ORIGIN)),
            format!("{valid}&t=anything"),
            format!("{valid}#ignored"),
            format!("{valid}&%73=bad"),
            valid[..valid.len() - 1].to_owned(),
        ] {
            assert!(link(&bad, true).is_err());
        }
    }

    #[test]
    fn checked_names_and_credentials() {
        assert_eq!(
            enrollment_code("abCD-EFgh", true).ok().as_deref(),
            Some("ABCDEFGH")
        );
        assert!(enrollment_code("ABCD-EF01", true).is_err());
        let login = SignIn {
            username: "user".into(),
            password: String::new(),
            totp: String::new(),
        };
        assert_eq!(
            sign_in(login, true).err().unwrap().field.as_deref(),
            Some("password")
        );
        let change = AccountDeviceChange {
            id: "device".into(),
            step: AccountDeviceStep::Remove,
            name: None,
        };
        assert!(change_device(change, true, true).is_err());
        assert!(link("quietdesk://peer:5908", true).is_err());
    }

    #[test]
    fn operations_bind_to_note_state_and_direction() {
        let mut note = SessionNote {
            id: "a".into(),
            device: String::new(),
            incoming: true,
            status: NoteStatus::Pending,
            message: None,
        };
        let mut input = NoteChange {
            step: NoteStep::Open,
            id: Some(note.id.clone()),
            body: None,
        };
        assert!(note_action(Some(&note), &input, true).is_ok());
        input.step = NoteStep::Send;
        assert!(note_action(Some(&note), &input, true).is_err());
        note.status = NoteStatus::Allowed;
        note.incoming = false;
        input.body = Some("字".repeat(700));
        assert!(note_action(Some(&note), &input, true).is_err());
        input.body = Some("message".into());
        assert!(note_action(Some(&note), &input, true).is_ok());
        input.id = Some("old".into());
        assert!(note_action(Some(&note), &input, true).is_err());
    }
}
