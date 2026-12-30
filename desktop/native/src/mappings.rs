//! Standalone, authorization-bound TCP mappings on desktop Rust hosts.
use quietdesk_core::port_mapping::PortMappingTarget;
use quietdesk_workspace_protocol::rpc::{Failure, MappingForm};

pub fn draft(device: String, session: bool) -> MappingForm {
    MappingForm {
        device,
        route: None,
        name: String::new(),
        local: String::new(),
        host: "127.0.0.1".into(),
        port: String::new(),
        session,
        editing: false,
    }
}

pub fn destination(form: &MappingForm, english: bool) -> Result<(PortMappingTarget, u16), Failure> {
    if form.editing || form.route.is_some() || !form.name.is_empty() {
        return Err("stale".into());
    }
    let port = |value: &str, field: &str| {
        value
            .parse::<u16>()
            .ok()
            .filter(|p| *p > 0 && value.bytes().all(|ch| ch.is_ascii_digit()))
            .ok_or_else(|| {
                Failure::field(
                    field,
                    if english {
                        "Enter a port from 1 to 65535."
                    } else {
                        "端口范围为 1 至 65535。"
                    },
                )
            })
    };
    let local = if form.local.is_empty() {
        0
    } else {
        port(&form.local, "local")?
    };
    let target = PortMappingTarget::new(&form.host, port(&form.port, "port")?).map_err(|_| {
        Failure::field(
            "host",
            if english {
                "Enter a loopback or private IP address."
            } else {
                "请输入回环或内网 IP 地址。"
            },
        )
    })?;
    Ok((target, local))
}

#[test]
fn automatic_local_port_never_relaxes_remote_access() {
    let mut input = draft("device".into(), false);
    assert_eq!(
        destination(&input, true).err().unwrap().field.as_deref(),
        Some("port")
    );
    input.port = "5908".into();
    assert_eq!(destination(&input, true).ok().unwrap().1, 0);
    input.local = "65536".into();
    assert_eq!(
        destination(&input, true).err().unwrap().field.as_deref(),
        Some("local")
    );
    input.local = "1344".into();
    input.host = "198.51.100.1".into();
    assert_eq!(
        destination(&input, true).err().unwrap().field.as_deref(),
        Some("host")
    );
    input.host = "[::1]".into();
    assert_eq!(destination(&input, true).ok().unwrap().0.host(), "::1");
    input.route = Some("other".into());
    assert!(destination(&input, true).is_err());
}
