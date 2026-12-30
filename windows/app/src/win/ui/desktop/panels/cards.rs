use super::*;
use crate::win::lan_tools;
use rpc::DeviceTask;

fn recent(record: &Connection) -> Vec<rpc::RecentConnection> {
    record
        .details
        .iter()
        .flat_map(|d| &d.connections)
        .filter(|time| **time > 0 && **time < 253402300800)
        .take(8)
        .map(|time| rpc::RecentConnection { time: *time, detail: t("已连接", "Connected").into() })
        .collect()
}

impl Panels {
    pub(super) fn device_card(&mut self, main: &Main, focused: bool) -> Option<rpc::DeviceCard> {
        if let Some((index, record)) = &self.saved {
            if main.settings.connections.get(*index) != Some(record) {
                return None;
            }
            let endpoint = if record.address.contains("://") || record.address.contains('@') { String::new() } else { record.endpoint_label() };
            let alias = record.display_name();
            let status = main.viewers.iter().find(|(_, history)| history.as_ref().is_some_and(|h| h.confirmed && same_saved_record(record, &h.connection)));
            let thumbnail = if focused { status.and_then(|(viewer, _)| viewer.device_preview()) } else { None };
            let details = record.details.as_ref();
            let adapters = self.lan.adapters.iter().map(|a| rpc::OptionName { id: a.label(), name: a.label() }).collect();
            let saved = details.and_then(|d| d.wake.as_ref()).map(|(adapter, mac)| rpc::WakeData {
                mac: mac.clone(),
                adapter: Some(adapter.clone()),
                port: 9,
                broadcast: String::new(),
            });
            let account_target = parse_account_address(&record.address).ok().flatten();
            let route = if !english() {
                record.route_label()
            } else if record.synced_relay.is_some() {
                "My relay"
            } else if account_target.is_some() {
                "Account device"
            } else {
                "Direct"
            };
            let files = account_target.is_some_and(|nid| {
                self.owner.is_some()
                    && main.account_relay_state().is_some_and(|(owner, state)| {
                        Some(&owner) == self.owner.as_ref()
                            && state
                                .devices
                                .iter()
                                .any(|p| !p.local && p.status == DeviceStatus::Connectable && p.device.nid == nid && Some(p.device.uuid) == record.device_id)
                    })
            });
            return Some(rpc::DeviceCard {
                name: device_display_name(alias),
                endpoint,
                status: status.map(|_| t("会话中", "In session").into()),
                route: Some(route.into()),
                quality: record.video_preset_id.clone(),
                thumbnail,
                last_seen: None,
                recent: recent(record),
                saved: true,
                favorite: details.is_some_and(|d| d.favorite),
                can_connect: true,
                files: files || Self::paired_file_record(main, record),
                mapping: files || Self::paired_file_record(main, record),
                benchmark: Self::paired_file_record(main, record),
                needs_code: account_target.is_none(),
                view_only: self.watch,
                applications: true,
                app_only: self.only,
                order: None,
                routes: vec![],
                probing: false,
                wake: Some(rpc::WakeState { saved, adapters, status: None }),
                book: None,
            });
        }
        let id = self.peer?;
        let state = main.account.get()?.current_snapshot()?;
        if self.owner != state.membership() {
            return None;
        }
        let peer = state.devices.iter().find(|p| p.device.uuid == id && !p.local && p.represented_by.is_none())?;
        let device = &peer.device;
        let enabled = self.owner.is_some() && peer.status == DeviceStatus::Connectable;
        let book = (self.owner.is_some() && main.directory.available()).then(|| Self::book_record(main, id, false, t("个人设备资料", "Address book")));
        let name = book.as_ref().map(|b| &b.value.name).filter(|s| !s.is_empty()).unwrap_or(&device.name).clone();
        let record = main.settings.connections.iter().find(|r| r.device_id == Some(id) && parse_account_address(&r.address).ok().flatten() == Some(device.nid));
        let thumbnail = if focused && enabled {
            main.viewers
                .iter()
                .find(|(_, history)| {
                    history.as_ref().is_some_and(|h| {
                        h.connection.device_id == Some(id)
                            && h.account.as_ref().is_some_and(|(owner, nid, _)| Some(owner) == self.owner.as_ref() && *nid == device.nid)
                    })
                })
                .and_then(|(viewer, _)| viewer.device_preview())
        } else {
            None
        };
        Some(rpc::DeviceCard {
            name,
            endpoint: format!("ID {} · {}", device.nid, device.platform),
            status: Some(peer.status.label().into()),
            route: None,
            quality: None,
            thumbnail,
            last_seen: (peer.last_seen > 0).then_some(peer.last_seen),
            recent: record.map(recent).unwrap_or_default(),
            saved: false,
            favorite: book.as_ref().is_some_and(|b| b.value.pinned),
            can_connect: enabled,
            files: enabled,
            mapping: enabled,
            benchmark: false,
            needs_code: false,
            view_only: self.watch,
            applications: true,
            app_only: self.only,
            order: None,
            routes: vec![],
            probing: false,
            wake: None,
            book,
        })
    }

    fn peer_action(&mut self, main: &mut Main, id: Uuid, request: rpc::DeviceRequest) -> Result<(), Failure> {
        if main.account_ui.dirty || (request.task != DeviceTask::Connect && request.application_only == Some(true)) || request.node.is_some() {
            return Err("stale".into());
        }
        let account = main.account.get().ok_or("stale")?;
        let state = account.current_snapshot().ok_or("stale")?;
        let owner = state.membership().filter(|member| Some(member) == self.owner.as_ref()).ok_or("stale")?;
        let nid = directory_target(&state, id).ok_or("stale")?;
        match request.task {
            DeviceTask::Connect => self.connect_id(
                main,
                nid,
                false,
                None,
                ViewerMode { view_only: request.view_only.unwrap_or(self.watch), application_only: request.application_only.unwrap_or(self.only) },
            )?,
            DeviceTask::Mapping => {
                self.open(main, Page::Mappings);
                self.mappings.select_device(id);
            }
            DeviceTask::Files => {
                let name = state.devices.iter().find(|p| p.device.uuid == id).ok_or("stale")?.device.name.clone();
                let target = crate::win::account_routes::ViewerTarget::new(account, owner, nid, Some(id), None, None);
                self.open(main, Page::Files);
                self.files.browse(&main.runtime, target, name)?;
            }
            _ => return Err("stale".into()),
        }
        Ok(())
    }

    pub(super) fn change_device(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        let card = self.device_card(main, false).ok_or("stale")?;
        let Some((index, mut record)) = self.saved.clone() else {
            let id = self.peer.ok_or("stale")?;
            return match operation {
                Operation::EditBook(input) if card.book.is_some() => self.change_book(main, id, false, input),
                Operation::DeviceAction(input) => self.peer_action(main, id, input),
                _ => Err("stale".into()),
            };
        };
        let mut next = main.settings.clone();
        let details = record.details.get_or_insert_default();
        match operation {
            Operation::RenameDevice(input) => {
                let name = input.name.trim();
                if name.is_empty() || name.len() > 256 || name.contains(char::is_control) {
                    return Err(Failure::field("name", t("请输入有效的设备名称。", "Enter a valid device name.")));
                }
                details.alias = Some(name.to_owned());
                record.name = name.to_owned();
            }
            Operation::SetFavorite(input) => details.favorite = input.enabled,
            Operation::SaveWake(input) => {
                let adapter = input
                    .adapter
                    .filter(|id| self.lan.adapters.iter().any(|a| a.label() == *id))
                    .ok_or_else(|| Failure::field("adapter", t("请重新选择本地网络。", "Select a current interface.")))?;
                if lan_tools::parse_mac(&input.mac).is_none() || input.port != 9 || !input.broadcast.is_empty() {
                    return Err(Failure::field("mac", t("请输入有效的单播 MAC 地址。", "Enter a valid unicast MAC address.")));
                }
                details.wake = Some((adapter, input.mac));
            }
            Operation::DeviceAction(input) if (input.application_only != Some(true) || input.task == DeviceTask::Connect) && input.node.is_none() => {
                match input.task {
                    DeviceTask::Benchmark if card.benchmark => {
                        self.open(main, Page::Benchmark);
                        self.plan(main, Some(index));
                        return Ok(());
                    }
                    DeviceTask::Wake => {
                        let (adapter, mac) = details.wake.clone().ok_or("stale")?;
                        return self.wake_nearby(rpc::WakePacket { adapter, mac });
                    }
                    DeviceTask::ClearWake => details.wake = None,
                    DeviceTask::Forget => {
                        next.connections.remove(index);
                        next.save().map_err(|_| "failed")?;
                        main.settings = next;
                        self.dismiss();
                        return Ok(());
                    }
                    DeviceTask::Connect => {
                        let code = input.secret.as_deref().unwrap_or("");
                        if !code.is_empty() && (!card.needs_code || PairingKey::parse(code).is_err()) {
                            return Err(Failure::field("secret", t("请填写有效的配对码。", "Enter a valid pairing code.")));
                        }
                        let current = self.saved.as_ref().ok_or("stale")?.1.clone();
                        self.connect_saved(
                            main,
                            index,
                            &current,
                            code,
                            ViewerMode { view_only: input.view_only.unwrap_or(self.watch), application_only: input.application_only.unwrap_or(self.only) },
                        )?;
                        if let Some(message) = self.problem.take() {
                            return Err(Failure::field("secret", message));
                        }
                        return Ok(());
                    }
                    DeviceTask::Files | DeviceTask::Mapping if Self::paired_file_record(main, &record) => {
                        let saved = self.saved.as_ref().ok_or("stale")?.1.clone();
                        let mode = if input.task == DeviceTask::Files { rpc::LaunchMode::Files } else { rpc::LaunchMode::Mapping };
                        return self.open_paired_record(main, index, &saved, input.secret.as_deref().unwrap_or(""), mode);
                    }
                    DeviceTask::Files | DeviceTask::Mapping if card.mapping => return self.peer_action(main, record.device_id.ok_or("stale")?, input),
                    _ => return Err("stale".into()),
                }
            }
            _ => return Err("stale".into()),
        }
        next.connections[index] = record.clone();
        next.save().map_err(|_| "failed")?;
        main.settings = next;
        self.saved = Some((index, record));
        self.message = Some(t("设备资料已保存。", "Device settings saved.").into());
        Ok(())
    }
}
