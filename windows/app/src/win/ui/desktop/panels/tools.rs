use super::*;
use crate::win::lan_tools::{self, Adapter, Discovery, Query};
use crate::win::outbound_proxy;
use quietdesk_core::outbound_proxy::Scope;

#[derive(Default)]
pub(super) struct LocalNetwork {
    pub(super) adapters: Vec<Adapter>,
    selected: usize,
    query: Option<Query>,
    devices: Vec<(String, String, String)>,
    address: Option<std::net::SocketAddrV4>,
    version: Uuid,
}

impl Panels {
    pub(super) fn reload_network(&mut self) {
        self.lan = LocalNetwork { version: Uuid::new_v4(), ..Default::default() };
        match lan_tools::adapters() {
            Ok(list) => self.lan.adapters = list,
            Err(error) => self.problem = Some(error.to_string()),
        }
    }

    pub(super) fn poll_network(&mut self) {
        let Some(query) = &self.lan.query else {
            return;
        };
        match query.results.try_recv() {
            Err(std::sync::mpsc::TryRecvError::Empty) => return,
            Err(_) => self.problem = Some(t("查询未完成。", "Query interrupted.").into()),
            Ok(Err(error)) => self.problem = Some(error),
            Ok(Ok(Discovery::Address(address))) => {
                self.lan.address = Some(address);
                self.message = Some(t("已填入局域网地址，请核对设备并输入配对码。", "Check the selected address and enter its pairing code.").into());
                self.lan.version = Uuid::new_v4();
            }
            Ok(Ok(Discovery::Devices(devices))) => {
                if devices.is_empty() {
                    self.message = Some(t("未发现通过 Bonjour 共享的设备。", "No devices advertising via Bonjour.").into());
                }
                self.lan.devices = devices.into_iter().map(|(name, instance)| (Uuid::new_v4().to_string(), name, instance)).collect();
            }
        }
        self.lan.query = None;
    }

    pub(super) fn nearby(&mut self) -> rpc::LanState {
        self.poll_network();
        let adapters = self.lan.adapters.iter().map(|a| rpc::OptionName { id: a.label(), name: a.label() }).collect();
        let items = self.lan.devices.iter().map(|(id, name, _)| rpc::Nearby { id: id.clone(), name: name.clone(), endpoint: None, saved: None }).collect();
        rpc::LanState {
            adapters,
            items,
            selected: self.lan.adapters.get(self.lan.selected).map(Adapter::label),
            busy: self.lan.query.is_some(),
            status: self.lan.adapters.is_empty().then(|| t("没有可用的以太网或 Wi-Fi 私有 IPv4 网卡。", "No private IPv4 interface available.").into()),
            resolved: self.lan.address.map(|a| a.to_string()),
            version: Some(self.lan.version.to_string()),
        }
    }

    pub(super) fn discover(&mut self, main: &Main, input: rpc::Scan) -> Result<(), Failure> {
        use rpc::DiscoveryStep;
        match input.step {
            DiscoveryStep::Stop => self.lan.query = None,
            DiscoveryStep::Refresh => self.reload_network(),
            DiscoveryStep::Start | DiscoveryStep::Resolve => {
                if self.lan.query.is_some() {
                    return Err("busy".into());
                }
                let index = self.lan.adapters.iter().position(|a| Some(a.label()) == input.adapter).ok_or("stale")?;
                let name = if input.step == DiscoveryStep::Start {
                    self.lan.selected = index;
                    self.lan.devices.clear();
                    None
                } else {
                    if self.lan.selected != index {
                        return Err("stale".into());
                    }
                    let (_, _, instance) = self.lan.devices.iter().find(|(id, _, _)| Some(id) == input.device.as_ref()).ok_or("stale")?;
                    Some(instance.clone())
                };
                self.lan.address = None;
                self.lan.query = Some(Query::start(&main.runtime, self.lan.adapters[index].clone(), name));
            }
        }
        Ok(())
    }

    pub(super) fn wake_nearby(&mut self, input: rpc::WakePacket) -> Result<(), Failure> {
        let adapter = self.lan.adapters.iter().find(|a| a.label() == input.adapter).ok_or("stale")?;
        adapter.wake(&input.mac).map_err(|message| Failure::field("mac", message))?;
        self.message = Some(t("已发送唤醒包，请另行确认目标是否上线。", "Wake packet sent. Check separately whether the device came online.").into());
        Ok(())
    }

    pub(super) fn proxy(main: &Main) -> rpc::ProxyState {
        let profiles = Scope::ALL
            .into_iter()
            .map(|scope| {
                quietdesk_desktop_native::proxy::project(
                    scope,
                    main.settings.outbound_proxies.contains_key(scope.id()),
                    outbound_proxy::fields(&main.settings, scope),
                )
            })
            .collect();
        rpc::ProxyState { profiles }
    }

    pub(super) fn change_proxy(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        use quietdesk_desktop_native::proxy;
        let Operation::SaveProxy(input) = operation else {
            return Err("stale".into());
        };
        let scope = proxy::scope(input.profile.scope);
        let value = proxy::validate(input, english())?;
        outbound_proxy::save(&mut main.settings, scope, value).map_err(Failure::reason)?;
        self.message = Some(t("已保存，重新打开 QuietDesk 后生效。", "Saved. Relaunch QuietDesk to apply.").into());
        Ok(())
    }
}
