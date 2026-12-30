use super::*;
use quietdesk_desktop_native::journal::Source;

pub(super) struct Picked {
    devices: Vec<Peer>,
    sources: Vec<Source>,
    remote: Option<String>,
}

impl Center {
    pub(super) fn picked(
        &mut self,
        pick: Picked,
        inventory: &Inventory,
        approval: Approval,
        en: bool,
    ) -> Ui {
        if pick.sources.is_empty() {
            return Ok(());
        }
        if pick.devices.len() + self.queue.view().count > 32
            || pick.devices.iter().any(|p| !p.valid(inventory))
        {
            return Err("busy".into());
        }
        for device in pick.devices {
            let route = if pick.remote.is_some() {
                Some(
                    self.session
                        .as_ref()
                        .filter(|s| {
                            s.route.peer.id == device.id
                                && s.grid.remote.remote_path() == pick.remote.as_deref()
                        })
                        .ok_or("stale")?
                        .route
                        .clone(),
                )
            } else {
                None
            };
            let label = if pick.sources.len() == 1 {
                pick.sources[0].name.clone()
            } else {
                format!("{} · {}", device.name, pick.sources.len())
            };
            let sources = SourceSet::Picked {
                sources: pick.sources.clone(),
                remote: pick.remote.clone(),
            };
            Delivery::new(self, inventory.context.owner.clone(), approval.clone(), en)
                .enqueue(self, device, route, sources, label, true)?;
        }
        Ok(())
    }
    pub(super) fn recoverable(
        &self,
        row: &Record,
        peers: &[Peer],
    ) -> Option<(Peer, Option<Route>)> {
        if let Some(session) = &self.session
            && session.target == row.target
        {
            return Some((session.route.peer.clone(), Some(session.route.clone())));
        }
        if let Identity::Account { target, cutoff, .. } = &row.target {
            return peers
                .iter()
                .find(|p| p.account_id() == Some((*target, *cutoff)))
                .map(|p| (p.clone(), None));
        }
        None
    }
    fn focus(&mut self, input: rpc::FileFocus, peers: &[Peer], delivery: Delivery) -> Ui {
        if input.step == FileTargetStep::Browse {
            let p = peers.iter().find(|p| p.id == input.id).ok_or("stale")?;
            return self.start(p.clone(), delivery.owner, delivery.approval, delivery.en);
        }
        if self.active() {
            return Err("busy".into());
        }
        let id = input.id.parse::<Uuid>().map_err(|_| "stale")?;
        let row = self
            .history
            .as_ref()
            .ok_or("stale")?
            .tasks
            .iter()
            .rev()
            .filter(|r| r.target.visible(delivery.owner.as_ref()))
            .skip(self.history_page)
            .take(HISTORY_PAGE)
            .find(|r| r.id == id)
            .ok_or("stale")?;
        let target = row.target.clone();
        match input.step {
            FileTargetStep::Remove => {
                let state = row.state;
                let dir = self.directory.clone();
                self.load(None, None, async move {
                    disk(move || {
                        let mut journal = Journal::open_at(&dir)?;
                        let index = journal
                            .tasks
                            .iter()
                            .position(|item| {
                                item.id == id && item.target == target && item.state == state
                            })
                            .ok_or_else(ended)?;
                        journal.tasks[index].discard_partial()?;
                        journal.tasks.remove(index);
                        journal.save()?;
                        Ok(Loaded::Changed)
                    })
                    .await
                })
            }
            FileTargetStep::Resume if row.state == State::Interrupted => {
                let (peer, route) = self.recoverable(row, peers).ok_or("stale")?;
                let label = row.name.clone();
                let upload = matches!(row.payload, Payload::Upload { .. });
                delivery.enqueue(
                    self,
                    peer,
                    route,
                    SourceSet::Resume { task: id, target },
                    label,
                    upload,
                )
            }
            _ => Err("stale".into()),
        }
    }

    fn move_to(&mut self, input: rpc::FileMove, en: bool) -> Ui {
        let s = self.session.as_ref().ok_or("stale")?;
        let side = input.side;
        if s.grid.pane(side).id() != input.directory {
            return Err("stale".into());
        }
        if side == FileSide::Local && input.action == rpc::FileNav::SelectRoot {
            return self.load(None, Some(side), async move {
                let Some(path) = picker::folder(en).await? else {
                    return Ok(Loaded::Cancelled);
                };
                Self::local(path).await
            });
        }
        let plan = s.grid.plan(&input, en)?;
        let route = s.route.clone();
        self.load(None, Some(side), async move {
            let pane = match side {
                FileSide::Local => disk(move || plan.local()).await?,
                FileSide::Remote => plan.remote(&mut client(&route).await?).await?,
            };
            Ok(Loaded::Pane(side, Box::new(pane)))
        })
    }
    async fn local(path: PathBuf) -> CoreResult<Loaded> {
        disk(move || {
            let loc = Location::selected(path.clone(), LocalFolder::local(&path)?);
            Ok(Loaded::Pane(FileSide::Local, Box::new(Pane::local(loc)?)))
        })
        .await
    }
    fn grid(&mut self, input: rpc::FileSelection, delivery: Delivery) -> Ui {
        let session = self.session.as_ref().ok_or("stale")?;
        let items = session.grid.selected(&input)?;
        let root = session.grid.local.local_folder().ok_or("stale")?.clone();
        let remote = session.grid.remote.remote_path().ok_or("stale")?.to_owned();
        let upload = input.side == FileSide::Local;
        let route = session.route.clone();
        let label = if items.len() == 1 {
            items[0].name.clone()
        } else {
            format!("{} · {}", route.peer.name, items.len())
        };
        delivery.enqueue(
            self,
            route.peer.clone(),
            Some(route),
            SourceSet::Grid {
                root,
                remote,
                upload,
                items,
            },
            label,
            upload,
        )
    }

    fn control(&mut self, input: rpc::FileControl, en: bool) -> Ui {
        let session = self
            .session
            .as_ref()
            .filter(|s| s.grid.matches(&input))
            .ok_or("stale")?;
        let path = session
            .grid
            .remote
            .remote_path()
            .filter(|p| !p.is_empty())
            .ok_or("stale")?
            .to_owned();
        let target = session.target.clone();
        let mapped = self
            .history
            .as_ref()
            .ok_or("busy")?
            .mapping(&target, &path)
            .map(PathBuf::from);
        match input.step {
            FileStep::PickUpload => {
                let devices = vec![session.route.peer.clone()];
                self.load(None, None, async move {
                    let sources = picker::sources(mapped, en).await?;
                    Ok(Loaded::Picked(Picked {
                        devices,
                        sources,
                        remote: Some(path),
                    }))
                })
            }
            FileStep::GoMapped if !self.active() => self.load(
                None,
                Some(FileSide::Local),
                Self::local(mapped.ok_or("stale")?),
            ),
            FileStep::Map | FileStep::Unmap if !self.active() => {
                let dir = self.directory.clone();
                self.load(None, Some(FileSide::Local), async move {
                    let choice = if input.step == FileStep::Map {
                        let Some(local) = picker::folder(en).await? else {
                            return Ok(Loaded::Cancelled);
                        };
                        Some(local)
                    } else {
                        None
                    };
                    disk(move || {
                        let mut journal = Journal::open_at(&dir)?;
                        if journal.mapping(&target, &path) != mapped.as_deref() {
                            return Err(ended());
                        }
                        journal
                            .mappings
                            .retain(|m| m.target != target || m.remote != path);
                        let mut reply = Loaded::Changed;
                        if let Some(local) = choice {
                            let loc =
                                Location::selected(local.clone(), LocalFolder::local(&local)?);
                            reply = Loaded::Pane(FileSide::Local, Box::new(Pane::local(loc)?));
                            journal.mappings.push(journal::Mapping {
                                target,
                                local,
                                remote: path,
                            });
                        }
                        journal.save()?;
                        Ok(reply)
                    })
                    .await
                })
            }
            _ => Err("stale".into()),
        }
    }
    pub(super) fn perform(&mut self, input: Operation, peers: &[Peer], delivery: Delivery) -> Ui {
        self.status = None;
        self.error = None;
        let en = delivery.en;
        match input {
            Operation::FileTask(task) => self.queue.control(task),
            Operation::FileAction(q) if q.step == FileStep::Center => {
                self.leave();
                Ok(())
            }
            Operation::FileAction(q)
                if q.step == FileStep::CancelBrowse && self.loading.is_some() =>
            {
                self.loading = None;
                Ok(())
            }
            _ if self.loading.is_some() => Err("busy".into()),
            Operation::FileTarget(q) => self.focus(q, peers, delivery),
            Operation::FilePage(q) if q.list == rpc::FileList::History => {
                let count = self
                    .history
                    .as_ref()
                    .ok_or("stale")?
                    .tasks
                    .iter()
                    .filter(|r| r.target.visible(delivery.owner.as_ref()))
                    .count();
                if !q.offset.is_multiple_of(HISTORY_PAGE) || q.offset >= count {
                    return Err("stale".into());
                }
                self.history_page = q.offset;
                Ok(())
            }
            Operation::BrowseFiles(q) => self.move_to(q, en),
            Operation::FileAction(q) => self.control(q, en),
            Operation::TransferItems(q) => self.grid(q, delivery),
            Operation::DistributeFiles(q) if self.session.is_none() => {
                let mut devices = vec![];
                for id in q.devices {
                    if devices.iter().any(|p: &Peer| p.id == id) {
                        return Err("stale".into());
                    }
                    devices.push(
                        peers
                            .iter()
                            .find(|p| p.id == id && p.account_id().is_some())
                            .ok_or("stale")?
                            .clone(),
                    );
                }
                if devices.is_empty() || devices.len() + self.queue.view().count > 32 {
                    return Err(Failure::field(
                        "targets",
                        message(
                            en,
                            "请选择设备，每次队列最多 32 项。",
                            "Select devices. The queue holds at most 32 items.",
                        ),
                    ));
                }
                self.load(None, None, async move {
                    let sources = picker::sources(None, en).await?;
                    Ok(Loaded::Picked(Picked {
                        devices,
                        sources,
                        remote: None,
                    }))
                })
            }
            _ => Err("stale".into()),
        }
    }
}
impl Desk {
    pub fn change_files(&mut self, op: Operation) -> Ui {
        let can_grant =
            self.focused && self.host.live.read().phase == crate::share::attended::Phase::Listening;
        match op {
            Operation::FileService(service)
                if self.files.session.is_none() && self.files.loading.is_none() =>
            {
                if !service.enabled {
                    self.host.live.files().close();
                } else if !can_grant
                    || service.accepting
                    || !service.limited
                    || !self.host.live.files().enable()
                {
                    return Err(Failure::reason(self.t(
                        "请先开启本机共享，结束来访会话并选择共享目录。",
                        "Start sharing, end the current visit and choose a folder first.",
                    )));
                }
                return Ok(());
            }
            Operation::FileAction(ref input) if input.step == FileStep::ClearFolder => {
                self.host.live.files().close();
                return Ok(());
            }
            Operation::FileAction(ref input)
                if input.step == FileStep::ChooseFolder && self.files.session.is_none() =>
            {
                let ui = self.host.live.clone();
                if !can_grant || ui.read().files.view(false).enabled {
                    return Err("busy".into());
                }
                let en = self.prefs.english();
                let computer = self.computer.clone();
                let key = ui.read().key.clone().ok_or("stale")?;
                return self.files.load(None, None, async move {
                    let Some(path) = picker::folder(en).await? else {
                        return Ok(Loaded::Cancelled);
                    };
                    let selected =
                        disk(move || crate::share::files::Folder::prepare(path, computer)).await?;
                    if !ui.read().active()
                        || ui.read().phase != crate::share::attended::Phase::Listening
                        || ui.read().key.as_ref().map(|k| k.bytes()) != Some(key.bytes())
                    {
                        return Err(ended());
                    }
                    ui.files().select(selected);
                    Ok(Loaded::Cancelled)
                });
            }
            Operation::FileTarget(input)
                if matches!(
                    input.step,
                    FileTargetStep::Approve | FileTargetStep::Deny | FileTargetStep::Revoke
                ) =>
            {
                if !self
                    .host
                    .live
                    .files()
                    .answer(&input.id, input.step, can_grant)
                {
                    return Err("stale".into());
                }
                return Ok(());
            }
            _ => {}
        }
        let peers = self.tool_peers();
        let delivery = Delivery::new(
            &self.files,
            self.account.context.owner.clone(),
            self.spend.clone(),
            self.prefs.english(),
        );
        self.files.perform(op, &peers, delivery)
    }
}
