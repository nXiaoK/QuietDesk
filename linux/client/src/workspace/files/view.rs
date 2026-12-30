use super::*;

impl Center {
    pub fn view(&mut self, inventory: &Inventory, peers: &[Peer], en: bool) -> rpc::FileCenter {
        self.refresh_history();
        let opening = self.loading.as_ref().is_some_and(|l| l.side.is_none());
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
            warning: self.error.clone(),
            status: if opening {
                Some(message(
                    en,
                    "正在等待文件服务或本机选择…",
                    "Waiting for file service or local selection…",
                ))
            } else {
                self.status.clone()
            },
        };
        if self.loading.is_some() {
            view.actions.push(FileStep::CancelBrowse)
        }
        if let Some(s) = &self.session {
            let ready = s.route.valid(inventory);
            let loading = self.loading.as_ref().and_then(|l| l.side);
            let local = s.grid.local.view(loading == Some(FileSide::Local), ready);
            let remote = s.grid.remote.view(loading == Some(FileSide::Remote), ready);
            let mapped = self
                .history
                .as_ref()
                .and_then(|h| h.mapping(&s.target, &remote.path))
                .map(|p| p.display().to_string());
            view.actions.push(FileStep::Center);
            if ready && !remote.busy && !remote.path.is_empty() && self.history.is_some() {
                view.actions.push(FileStep::PickUpload);
                if !self.active() {
                    view.actions.push(FileStep::Map);
                    if mapped.is_some() {
                        view.actions.extend([FileStep::GoMapped, FileStep::Unmap]);
                    }
                }
            }
            let mut price = s.route.price.clone();
            if let Some(rate) = &mut price
                && let Some(latest) = inventory.state["exchangeInventory"]["available"]
                    .as_str()
                    .filter(|s| s.parse::<u64>().is_ok())
            {
                rate.available = Some(latest.to_owned());
            }
            view.session = Some(rpc::FileSession {
                id: s.id.clone(),
                title: s.route.peer.name.clone(),
                status: message(en, "已授权文件会话", "Authorized file session"),
                ready,
                distribution: false,
                local: Some(local),
                remote: Some(remote),
                drop: None,
                folder: s
                    .grid
                    .local
                    .local_folder()
                    .map(|f| f.root().display().to_string()),
                mapped,
                price,
                allow_batch: true,
            });
        } else {
            view.targets = peers
                .iter()
                .map(|p| rpc::FileRecord {
                    id: p.id.clone(),
                    name: p.name.clone(),
                    detail: String::new(),
                    steps: vec![FileTargetStep::Browse],
                })
                .collect();
            let devices: Vec<_> = peers
                .iter()
                .filter(|p| p.account_id().is_some())
                .map(|p| rpc::OptionName {
                    id: p.id.clone(),
                    name: p.name.clone(),
                })
                .collect();
            if !devices.is_empty() {
                view.distribution = Some(rpc::FileDistribution {
                    folder: None,
                    names: vec![],
                    devices,
                    staged: false,
                })
            }
        }
        if let Some(journal) = &self.history {
            let visible = journal
                .tasks
                .iter()
                .rev()
                .filter(|r| r.target.visible(inventory.context.owner.as_ref()));
            let count = visible.clone().count();
            self.history_page = self
                .history_page
                .min(count.saturating_sub(1) / HISTORY_PAGE * HISTORY_PAGE);
            view.history_count = count;
            view.history_offset = self.history_page;
            for row in visible.skip(self.history_page).take(HISTORY_PAGE) {
                let status = match row.state {
                    State::Completed => message(en, "已完成", "Completed"),
                    State::Interrupted => {
                        message(en, "已中断 · 待复核", "Interrupted · review required")
                    }
                    State::Cancelled => message(en, "已取消", "Cancelled"),
                };
                let mut steps = vec![];
                if !self.active() {
                    if row.state == State::Interrupted && self.recoverable(row, peers).is_some() {
                        steps.push(FileTargetStep::Resume)
                    }
                    steps.push(FileTargetStep::Remove);
                }
                view.history.push(rpc::FileRecord {
                    id: row.id.to_string(),
                    name: row.name.clone(),
                    detail: format!("{status} · {}\n{}", row.label, row.folder.display()),
                    steps,
                });
            }
        }
        view
    }
}
impl Desk {
    pub fn file_view(&mut self) -> rpc::FileCenter {
        let peers = self.tool_peers();
        let en = self.prefs.english();
        let mut view = self.files.view(&self.account, &peers, en);
        let host = self.host.live.read();
        if host.active() {
            view.service = Some(host.files.view(en));
            view.approvals = host
                .files
                .approvals(en, host.phase == crate::share::attended::Phase::Listening);
        }
        view
    }
}
