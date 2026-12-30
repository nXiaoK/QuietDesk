//! Validation before dispatch. The account kernel validates the actual origin,
//! certificate, one-time link and device ownership separately.
use quietdesk_core::relay::RelayEndpoint;
use quietdesk_workspace_protocol::rpc::*;
use serde_json::{Value, json};

pub type Request = (&'static str, Value);

fn error(field: &str, english: bool, zh: &str, en: &str) -> Failure {
    Failure::field(field, if english { en } else { zh })
}

pub fn server(text: &str, english: bool) -> Result<String, Failure> {
    let raw = text.trim();
    let origin = raw.strip_suffix('/').unwrap_or(raw);
    let invalid = || {
        error(
            "url",
            english,
            "请填写 HTTPS 服务器地址，不含路径、账号或参数。",
            "Enter an HTTPS origin without a path, credentials or query.",
        )
    };
    let (scheme, authority) = origin.split_once("://").ok_or_else(invalid)?;
    if authority.contains(char::is_whitespace) || authority.contains('/') || authority.contains('+')
    {
        return Err(invalid());
    }
    let endpoint = RelayEndpoint::parse(authority).map_err(|_| invalid())?;
    if scheme != "https" && !(scheme == "http" && endpoint.is_loopback()) {
        return Err(invalid());
    }
    Ok(origin.into())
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
    if !link.starts_with("quietdesk://enroll?") || link.len() > 512 {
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
    fn checked_origins_names_and_credentials() {
        for raw in [
            "https://name@domain",
            "example.invalid",
            "http://example.invalid",
            "https://example.invalid?query",
            "https://example.invalid/path",
            "https://example.invalid:0",
            "https://example.invalid:99999",
        ] {
            assert_eq!(
                server(raw, true).err().unwrap().field.as_deref(),
                Some("url")
            );
        }
        assert_eq!(
            server(" https://[::1]:443/ ", true).ok().as_deref(),
            Some("https://[::1]:443")
        );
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
