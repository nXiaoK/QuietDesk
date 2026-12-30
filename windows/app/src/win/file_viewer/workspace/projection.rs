use super::*;
use quietdesk_workspace_protocol::files::HISTORY_PAGE;

fn target_id(id: Uuid) -> String {
    id.to_string()
}

impl Center {
    pub(in crate::win) fn view(&mut self, account: Option<Account>, grants: &[IncomingGrant]) -> rpc::FileCenter {
        let state = self.synchronize(account.as_ref());
        self.refresh_history();
        let opening = self.loading.as_ref().is_some_and(|p| p.side.is_none());
        let mut view = rpc::FileCenter {
            session: None,
            targets: vec![],
            sessions: vec![],
            approvals: vec![],
            history: vec![],
            history_count: 0,
            history_offset: 0,
            queue: self.queue.view(),
            actions: vec![],
            service: None,
            distribution: None,
            busy: opening,
            status: if opening { Some(t("正在连接文件服务…", "Connecting to file service…").into()) } else { self.status.clone() },
            warning: self.error.clone(),
        };
        if self.loading.is_some() {
            view.actions.push(FileStep::CancelBrowse)
        }
        for grant in grants.iter().filter(|g| g.revoke.receiver_count() != 0) {
            view.approvals.push(rpc::FileRecord {
                id: grant.id.to_string(),
                name: grant.label.clone(),
                detail: String::new(),
                steps: vec![FileTargetStep::Revoke],
            })
        }
        if let Some(session) = &self.session {
            let loading = self.loading.as_ref().and_then(|p| p.side);
            let ready = session.route.active();
            let local = session.grid.local.view(loading == Some(FileSide::Local), ready);
            let remote = session.grid.remote.view(loading == Some(FileSide::Remote), ready);
            let mapped = self.history.as_ref().and_then(|h| h.mapping(&session.target, &remote.path)).map(|p| p.to_string_lossy().into_owned());
            view.actions.push(FileStep::Center);
            if ready && !remote.busy && !remote.path.is_empty() {
                view.actions.push(FileStep::PickUpload);
                if !self.queue.active() {
                    view.actions.push(FileStep::Map);
                    if mapped.is_some() {
                        view.actions.push(FileStep::Unmap);
                        view.actions.push(FileStep::GoMapped);
                    }
                }
            }
            let mut price = session.route.transfer_price();
            if let Some(price) = &mut price
                && let Some(inventory) = state.as_ref().and_then(|s| s.exchange_inventory.as_ref())
            {
                price.available = Some(inventory.available.clone());
            }
            let folder = session.grid.local.local_folder().map(|d| d.root().to_string_lossy().into_owned());
            view.session = Some(rpc::FileSession {
                id: session.id.to_string(),
                title: session.title.clone(),
                status: t("已授权文件会话", "Authorized file session").into(),
                ready,
                distribution: false,
                local: Some(local),
                remote: Some(remote),
                mapped,
                folder,
                price,
                drop: None,
                allow_batch: true,
            });
        }
        if let (Some(state), Some(_)) = (&state, &self.member) {
            let mut candidates = Vec::new();
            if self.session.is_none() {
                for peer in state.devices.iter().filter(|p| !p.local && p.represented_by.is_none()) {
                    let device = &peer.device;
                    let id = target_id(device.uuid);
                    let name = device.name.clone();
                    if peer.status == DeviceStatus::Connectable {
                        view.targets.push(rpc::FileRecord {
                            id: id.clone(),
                            name: name.clone(),
                            detail: format!("ID {}", device.nid),
                            steps: vec![FileTargetStep::Browse],
                        });
                    }
                    candidates.push(rpc::OptionName { id, name });
                }
                view.distribution = Some(rpc::FileDistribution { folder: None, names: vec![], devices: candidates, staged: false });
            }
        }
        if let Some(history) = &self.history {
            let rows = history.tasks.iter().rev().filter(|task| task.target.visible(self.member.as_ref())).collect::<Vec<_>>();
            let count = rows.len();
            self.history_page = self.history_page.min(count.saturating_sub(1) / HISTORY_PAGE * HISTORY_PAGE);
            view.history_count = count;
            view.history_offset = self.history_page;
            for entry in rows.into_iter().skip(self.history_page).take(HISTORY_PAGE) {
                let status = match entry.state {
                    State::Interrupted => t("已中断 · 待复核", "Interrupted · review required"),
                    State::Completed => t("已完成", "Completed"),
                    State::Cancelled => t("已取消", "Cancelled"),
                };
                let mut steps = vec![];
                if !self.queue.active() {
                    if entry.state == State::Interrupted
                        && (matches!(entry.target, Target::Account { .. }) || self.session.as_ref().is_some_and(|s| s.target == entry.target))
                    {
                        steps.push(FileTargetStep::Resume)
                    }
                    steps.push(FileTargetStep::Remove);
                }
                let name = match &entry.target {
                    Target::Account { peer, .. } => {
                        state.as_ref().and_then(|s| s.devices.iter().find(|p| p.device.uuid == *peer)).map_or(entry.label.as_str(), |p| &p.device.name)
                    }
                    Target::Paired { .. } => entry.label.as_str(),
                };
                view.history.push(rpc::FileRecord {
                    id: entry.id.to_string(),
                    name: entry.name.clone(),
                    detail: format!("{status} · {name}\n{}", entry.folder.display()),
                    steps,
                });
            }
        }
        view
    }
}
