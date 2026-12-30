use super::*;
use rpc::{Dial, DialKind, HandoffService, LaunchMode, PathChoice};

impl Panels {
    pub(super) fn launcher(&mut self, main: &Main) -> rpc::Launcher {
        let routes = self
            .nodes
            .iter()
            .filter(|(reference, _)| main.relay_available(reference))
            .map(|(_, node)| rpc::OptionName { id: node.id.clone(), name: node.name.clone() })
            .collect();
        rpc::Launcher {
            requested: self.nid.map(DeviceId::grouped),
            view_only: self.watch,
            applications: true,
            app_only: self.only,
            direct_tools: true,
            routes,
            handoff: vec![HandoffService::Rdp, HandoffService::Vnc, HandoffService::Ssh],
            lan: self.nearby(),
            binding: self.owner.as_ref().map(|_| self.token.clone()),
        }
    }

    pub(super) fn launch(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        match operation {
            Operation::Discover(input) => self.discover(main, input),
            Operation::WakeNearby(input) => self.wake_nearby(input),
            Operation::OpenSystemClient(input) => {
                let service = match input.service {
                    HandoffService::Rdp => "RDP",
                    HandoffService::Vnc => "VNC",
                    HandoffService::Ssh => "SSH",
                };
                let port = input.port.map(|port| port.to_string()).unwrap_or_default();
                crate::win::system_client::open_workspace(main.window, service, &input.host, &port, &input.user)
                    .map_err(|_| Failure::field("host", t("请检查系统客户端、地址、用户名和端口。", "Check the client, address, user and port.")))
            }
            Operation::Dial(input) => self.dial(main, input),
            _ => Err("stale".into()),
        }
    }

    fn dial(&mut self, main: &mut Main, input: Dial) -> Result<(), Failure> {
        if (input.application_only || input.kind == DialKind::DeviceId) && input.mode != LaunchMode::Desktop {
            return Err("stale".into());
        }
        let mode = ViewerMode { view_only: input.view_only, application_only: input.application_only };
        if input.target.len() > 512 || input.target.contains(char::is_control) || input.secret.len() > 512 || input.secret.contains(char::is_control) {
            return Err(Failure::field("target", t("请检查目标和凭据格式。", "Check the target and credential.")));
        }
        if input.kind == DialKind::DeviceId {
            let member = main.account.get().and_then(|a| a.current_snapshot()).and_then(|state| state.membership());
            if member.is_none()
                || member != self.owner
                || input.binding.as_ref() != Some(&self.token)
                || input.path != PathChoice::Automatic
                || input.node.is_some()
            {
                return Err("stale".into());
            }
            let nid = DeviceId::parse(&input.target).map_err(|_| Failure::field("target", t("请输入 9 位设备 ID。", "Enter a nine-digit device ID.")))?;
            let secret = (!input.secret.is_empty()).then_some(input.secret);
            self.connect_id(main, nid, input.remember, secret, mode)?;
            if self.nid.is_some()
                && let Some(problem) = self.problem.take()
            {
                return Err(Failure::field("secret", problem));
            }
            return Ok(());
        }
        let count = main.viewers.len();
        if input.path == PathChoice::Relay && input.kind == DialKind::Address {
            let id = Uuid::parse_str(input.device.as_deref().unwrap_or("").trim())
                .ok()
                .filter(|id| !id.is_nil())
                .ok_or_else(|| Failure::field("device", t("请输入有效的中继设备标识。", "Enter a valid relay device ID.")))?;
            let (reference, _) = self
                .nodes
                .iter()
                .find(|(reference, node)| Some(&node.id) == input.node.as_ref() && main.relay_available(reference))
                .ok_or_else(|| Failure::field("node", t("请选择仍然可用的中继节点。", "Choose an available relay node.")))?;
            validate_code(&input.secret)?;
            if input.mode != LaunchMode::Desktop {
                let reference = reference.for_device(id);
                let key = PairingKey::parse(&input.secret).map_err(|_| "invalid")?;
                let endpoint =
                    crate::win::tool_route::Paired::owned(main.account.clone(), self.owner.clone().ok_or("stale")?, reference, key).map_err(|_| "stale")?;
                return self.open_paired_tool(main, id.to_string(), endpoint, input.mode);
            }
            main.connect_synced_relay_with_mode(reference.for_device(id), &input.secret, None, mode);
        } else {
            let (address, port, code) = direct_target(input.kind, &input.target, input.port, &input.secret, input.path)?;
            if input.mode != LaunchMode::Desktop {
                let key = PairingKey::parse(&code).map_err(|_| Failure::field("secret", t("配对码无效。", "Invalid pairing code.")))?;
                let endpoint = crate::win::tool_route::Paired::direct(address.clone(), port, key).map_err(|_| "stale")?;
                return self.open_paired_tool(main, address, endpoint, input.mode);
            }
            main.connect_to_with_mode(address, port, &code, None, mode);
        }
        if count == main.viewers.len() {
            return Err("failed".into());
        }
        self.dismiss();
        Ok(())
    }
}

fn validate_code(code: &str) -> Result<(), Failure> {
    PairingKey::parse(code).map(|_| ()).map_err(|_| Failure::field("secret", t("请填写有效的配对码。", "Enter a valid pairing code.")))
}

fn direct_target(kind: DialKind, address: &str, port: u16, secret: &str, path: PathChoice) -> Result<(String, u16, String), Failure> {
    if path != PathChoice::Direct {
        return Err("stale".into());
    }
    if kind == DialKind::Invitation && secret.is_empty() {
        let invite = ConnectionInvitation::parse(address)
            .ok_or_else(|| Failure::field("target", t("邀请链接不完整或无效。", "The invitation is incomplete or invalid.")))?;
        return Ok((invite.address, invite.port, invite.code));
    }
    let host = address.trim();
    if kind != DialKind::Address
        || host.contains(['/', '@', '#', '?'])
        || host.contains(char::is_whitespace)
        || (host.contains(':') && host.parse::<std::net::Ipv6Addr>().is_err())
    {
        return Err(Failure::field("target", t("请输入主机名或 IP 地址。", "Enter a host name or IP address.")));
    }
    validate_direct_endpoint(host, port).map_err(|reason| Failure::field("target", reason.text()))?;
    validate_code(secret)?;
    Ok((host.into(), port, secret.into()))
}

#[test]
fn direct_validation_identifies_invalid_destination_or_missing_key() {
    for (kind, address, port, field) in [
        (DialKind::Address, "localhost", 0, "target"),
        (DialKind::Address, "example.test", 5908, "secret"),
        (DialKind::Address, "http://invalid", 5908, "target"),
        (DialKind::Invitation, "quietdesk://bad", 5908, "target"),
    ] {
        assert_eq!(direct_target(kind, address, port, "", PathChoice::Direct).err().unwrap().field.as_deref(), Some(field));
    }
}
