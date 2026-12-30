use super::*;
use quietdesk_workspace_protocol::files::HISTORY_PAGE;

fn target(account: &Account, member: &Membership, state: &Snapshot, id: Uuid, online: bool) -> UiResult<(ViewerTarget, String)> {
    let peer = state
        .devices
        .iter()
        .find(|p| !p.local && p.represented_by.is_none() && p.device.uuid == id && (!online || p.status == DeviceStatus::Connectable))
        .ok_or("stale")?;
    Ok((ViewerTarget::new(account.clone(), member.clone(), peer.device.nid, Some(id), None, None), peer.device.name.clone()))
}

impl Center {
    pub(in crate::win) fn perform(
        &mut self,
        window: HWND,
        runtime: &Handle,
        account: Option<Account>,
        grants: &mut Vec<IncomingGrant>,
        operation: rpc::Operation,
    ) -> UiResult {
        let state = self.synchronize(account.as_ref());
        self.error = None;
        self.status = None;
        match operation {
            rpc::Operation::FileTask(task) => self.queue.control(task),
            rpc::Operation::FileTarget(input) if input.step == FileTargetStep::Revoke => {
                let id = input.id.parse::<Uuid>().map_err(|_| "stale")?;
                let index = grants.iter().position(|g| g.id == id && g.revoke.receiver_count() != 0).ok_or("stale")?;
                grants.remove(index);
                Ok(())
            }
            rpc::Operation::FileTarget(input) => self.focus(runtime, account.as_ref(), state.as_deref(), input),
            rpc::Operation::DistributeFiles(input) if self.session.is_none() && self.loading.is_none() => {
                let member = self.member.as_ref().ok_or("stale")?;
                let mut unique = std::collections::HashSet::new();
                let mut peers = vec![];
                for device in input.devices {
                    let uuid = device.parse().map_err(|_| "stale")?;
                    if !unique.insert(uuid) {
                        return Err("stale".into());
                    }
                    let (viewer, label) = target(account.as_ref().ok_or("stale")?, member, state.as_deref().ok_or("stale")?, uuid, false)?;
                    peers.push((Target::Account { member: member.clone(), peer: uuid }, viewer, label));
                }
                if peers.is_empty() {
                    return Err(Failure::field("targets", t("请选择至少一台目标设备。", "Select at least one target device.")));
                }
                let sources = pick_sources(window, true, None);
                if sources.is_empty() {
                    return Ok(());
                }
                self.queue
                    .enqueue(Job::new(runtime, t("批量分发", "Distribution").into(), true, move |control| transfers::distribute(peers, sources, control)))
            }
            rpc::Operation::FilePage(input) if input.list == rpc::FileList::History => {
                let member = self.member.as_ref();
                let count = self.history.as_ref().ok_or("stale")?.tasks.iter().filter(|e| e.target.visible(member)).count();
                if input.offset >= count || !input.offset.is_multiple_of(HISTORY_PAGE) {
                    return Err("stale".into());
                }
                self.history_page = input.offset;
                Ok(())
            }
            rpc::Operation::BrowseFiles(input) if self.loading.is_none() => self.navigate(window, runtime, input),
            rpc::Operation::TransferItems(input) if self.loading.is_none() => {
                let session = self.session.as_ref().ok_or("stale")?;
                let items = session.grid.selected(&input)?;
                let root = session.grid.local.local_folder().ok_or("stale")?.clone();
                let remote = session.grid.remote.remote_path().ok_or("stale")?.to_string();
                let upload = input.side == FileSide::Local;
                let label = if items.len() == 1 { items[0].name.clone() } else { format!("{} · {}", session.title, items.len()) };
                let plan = transfers::Delivery {
                    root,
                    remote,
                    upload,
                    items,
                    target: session.target.clone(),
                    title: session.title.clone(),
                    route: session.route.clone(),
                };
                self.queue.enqueue(Job::new(runtime, label, upload, move |control| plan.run(control)))
            }
            rpc::Operation::FileAction(input) => self.control(window, runtime, input),
            _ => Err("stale".into()),
        }
    }

    fn focus(&mut self, runtime: &Handle, account: Option<&Account>, state: Option<&Snapshot>, input: rpc::FileFocus) -> UiResult {
        let member = self.member.as_ref();
        let resolve = |id| target(account.ok_or("stale")?, member.ok_or("stale")?, state.ok_or("stale")?, id, true);
        let id = input.id.parse().map_err(|_| "stale")?;
        if input.step == FileTargetStep::Browse && self.session.is_none() {
            let (viewer, name) = resolve(id)?;
            return self.browse(runtime, viewer, name).map_err(Into::into);
        }
        if self.queue.active() {
            return Err("busy".into());
        }
        let rows = &self.history.as_ref().ok_or("stale")?.tasks;
        let entry = rows.iter().rev().filter(|e| e.target.visible(member)).skip(self.history_page).take(HISTORY_PAGE).find(|e| e.id == id).ok_or("stale")?;
        match input.step {
            FileTargetStep::Remove => {
                let mut journal = super::super::history::open().map_err(|e| Failure::reason(e.to_string()))?;
                let index = journal.tasks.iter().position(|e| e.id == id && e.target == entry.target && e.state == entry.state).ok_or("stale")?;
                let saved = &journal.tasks[index];
                saved.discard_partial().map_err(|e| Failure::reason(e.to_string()))?;
                journal.tasks.remove(index);
                journal.save().map_err(|e| Failure::reason(e.to_string()))?;
                self.history = None;
                self.reload = true;
                Ok(())
            }
            FileTargetStep::Resume if entry.state == State::Interrupted => {
                let owner = entry.target.clone();
                let name = entry.name.clone();
                let upload = matches!(entry.payload, Payload::Upload { .. });
                let job = match &entry.target {
                    Target::Account { peer, .. } => {
                        let (viewer, _) = resolve(*peer)?;
                        Job::new(runtime, name, upload, move |control| transfers::resume(id, owner, viewer, control))
                    }
                    Target::Paired { .. } => {
                        let session = self.session.as_ref().filter(|s| s.target == owner && s.route.active()).ok_or("stale")?;
                        let route = session.route.clone();
                        Job::new(runtime, name, upload, move |control| transfers::resume_local(id, owner, route, control))
                    }
                };
                self.queue.enqueue(job)
            }
            _ => Err("stale".into()),
        }
    }

    fn navigate(&mut self, owner: HWND, runtime: &Handle, input: rpc::FileMove) -> UiResult {
        let grid = &self.session.as_ref().ok_or("stale")?.grid;
        if input.directory != grid.pane(input.side).id() {
            return Err("stale".into());
        }
        if input.side == FileSide::Local && input.action == rpc::FileNav::SelectRoot {
            let Some((path, folder)) = pick_folder(owner, if english() { w!("Choose local folder") } else { w!("选择本机目录") }) else { return Ok(()) };
            return self.select_folder(runtime, Location::selected(path, folder));
        }
        let plan = grid.plan(&input, english())?;
        let side = input.side;
        let route = self.session.as_ref().ok_or("stale")?.route.clone();
        self.load(runtime, Some(side), async move {
            let pane = match side {
                FileSide::Local => tokio::task::spawn_blocking(move || plan.local()).await.map_err(|_| ended())??,
                FileSide::Remote => tokio::select! {
                    biased;
                    ()=route.closed()=>return Err(ended()),
                    result=async{plan.remote(&mut client(&route).await?).await}=>result?,
                },
            };
            Ok(Loaded::Pane(side, Box::new(pane)))
        })
    }

    pub(super) fn select_folder(&mut self, runtime: &Handle, location: Location) -> UiResult {
        self.load(runtime, Some(FileSide::Local), async move {
            let pane = tokio::task::spawn_blocking(move || Pane::local(location)).await.map_err(|_| ended())??;
            Ok(Loaded::Pane(FileSide::Local, Box::new(pane)))
        })
    }

    fn control(&mut self, window: HWND, runtime: &Handle, input: rpc::FileControl) -> UiResult {
        if input.step == FileStep::Center {
            self.leave();
            return Ok(());
        }
        if input.step == FileStep::CancelBrowse && self.loading.is_some() {
            self.loading = None;
            return Ok(());
        }
        if self.loading.is_some() {
            return Err("busy".into());
        }
        let session = self.session.as_ref().ok_or("stale")?;
        if !session.grid.matches(&input) {
            return Err("stale".into());
        }
        let path = session.grid.remote.remote_path().filter(|v| !v.is_empty()).ok_or("stale")?.to_owned();
        let peer = session.target.clone();
        let mapped = self.history.as_ref().and_then(|h| h.mapping(&peer, &path)).map(PathBuf::from);
        let open_mapped = |path: PathBuf| -> UiResult<_> {
            let folder = LocalFolder::open(&path, Arc::new(WindowsStorage)).map_err(|e| Failure::reason(e.to_string()))?;
            Ok((path, folder))
        };
        match input.step {
            FileStep::PickUpload => {
                let scope = mapped.map(open_mapped).transpose()?;
                let sources = pick_sources(window, true, scope.as_ref());
                if sources.is_empty() {
                    return Ok(());
                }
                let title = session.title.clone();
                let route = session.route.clone();
                self.queue.enqueue(Job::new(runtime, title.clone(), true, move |control| transfers::picked(sources, peer, title, route, path, control)))
            }
            FileStep::GoMapped => {
                let (root, folder) = open_mapped(mapped.ok_or("stale")?)?;
                self.select_folder(runtime, Location::selected(root, folder))
            }
            FileStep::Map | FileStep::Unmap if !self.queue.active() => {
                let choice = if input.step == FileStep::Map {
                    let Some(pair) = pick_folder(window, if english() { w!("Map a local folder") } else { w!("选择本机映射目录") }) else {
                        return Ok(());
                    };
                    Some(pair)
                } else {
                    None
                };
                let mut journal = super::super::history::open().map_err(|_| "failed")?;
                if journal.mapping(&peer, &path) != mapped.as_deref() {
                    return Err("stale".into());
                }
                journal.mappings.retain(|m| m.target != peer || m.remote != path);
                if let Some((folder, _)) = &choice {
                    journal.mappings.push(Mapping { target: peer, remote: path, local: folder.clone() })
                }
                journal.save().map_err(|_| "failed")?;
                self.reload = true;
                if let Some((root, folder)) = choice {
                    self.select_folder(runtime, Location::selected(root, folder))?
                }
                Ok(())
            }
            _ => Err("stale".into()),
        }
    }
}
