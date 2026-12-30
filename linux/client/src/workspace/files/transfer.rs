use super::*;
use quietdesk_core::file_transfer::{FileEntry, TransferAction};
use quietdesk_desktop_native::{journal::Source, transfer::manifest};

pub(super) fn describe(error: DeskError, en: bool) -> String {
    let raw = clean(&json!(error.to_string()));
    if !en {
        return match raw.as_str() {
            "File session ended" | "Tool authorization expired" => {
                "文件会话已过期，请重新选择设备。".into()
            }
            "Relay spending cancelled or expired" => "已取消流量授权或授权已过期。".into(),
            _ => raw,
        };
    }
    if raw.is_ascii() {
        return raw;
    }
    match error {
        DeskError::Network(_) | DeskError::RelayCapacity(_) | DeskError::RelayOffline(_) => {
            "File service unavailable. Check the network and relay."
        }
        DeskError::Access { .. } | DeskError::Pairing(_) => {
            "The target did not approve file access. Check the pairing code and permissions."
        }
        DeskError::Platform(_) => {
            "Cannot access the selected file or folder. Check permissions and free space."
        }
        DeskError::Invalid(_)
            if raw.contains("校验") || raw.contains("变化") || raw.contains("更改") =>
        {
            "The file changed or could not be verified. Select it again."
        }
        DeskError::Invalid(_) if raw.contains("存在") => {
            "That name is already in use. Choose another folder."
        }
        _ => "The file request was rejected. Check the folder and remote permissions.",
    }
    .into()
}

pub(super) enum SourceSet {
    Grid {
        root: Location,
        remote: String,
        upload: bool,
        items: Vec<FileEntry>,
    },
    Picked {
        sources: Vec<Source>,
        remote: Option<String>,
    },
    Resume {
        task: Uuid,
        target: Identity,
    },
}
pub(super) struct Delivery {
    pub directory: PathBuf,
    pub owner: Option<Owner>,
    pub approval: Approval,
    pub en: bool,
}
impl Delivery {
    pub fn new(center: &Center, owner: Option<Owner>, approval: Approval, en: bool) -> Self {
        Self {
            directory: center.directory.clone(),
            owner,
            approval,
            en,
        }
    }

    pub fn enqueue(
        self,
        center: &mut Center,
        peer: Peer,
        route: Option<Route>,
        set: SourceSet,
        label: String,
        upload: bool,
    ) -> Ui {
        let (active, mut closed) = oneshot::channel();
        let device = peer.clone();
        let link = route.clone();
        let job = Job::new(
            &Handle::current(),
            label,
            upload,
            move |control| async move {
                let route = tokio::select! {
                    biased;
                    _=&mut closed=>return Err(ended()),
                    r=async{match link{Some(route)=>Ok(route),None=>device.open(Tool::Files,self.approval.clone(),self.en).await}}=>r?,
                };
                let transfer = self.run(&route, set, &control);
                tokio::pin!(transfer);
                loop {
                    tokio::select! {
                        biased;
                        _=&mut closed=>return Err(ended()),
                        result=&mut transfer=>return result,
                        _=tokio::time::sleep(Duration::from_millis(200))=>{
                            if route.expired(){return Err(ended())}
                        }
                    }
                }
            },
        );
        let id = job.id();
        center.queue.enqueue(job)?;
        center.guards.push(Guard {
            job: id,
            peer,
            route,
            _active: active,
        });
        Ok(())
    }
    async fn run(
        self,
        route: &Route,
        set: SourceSet,
        control: &Progress,
    ) -> CoreResult<TransferOutcome> {
        let target = route.binding(self.owner.as_ref())?;
        let label = route.peer.name.clone();
        let mut journal = disk(move || Journal::open_at(&self.directory)).await?;
        let first = journal.tasks.len();
        let mut browser = None;
        let mut recovering = false;
        let mut confirmed = false;
        let rows = match set {
            SourceSet::Grid {
                root,
                remote,
                upload,
                items,
            } => {
                let mut viewer = client(route).await?;
                let Some(batch) =
                    manifest(root, upload, items, remote, &mut viewer, control).await?
                else {
                    return Ok(TransferOutcome::Cancelled);
                };
                route
                    .confirm_files(batch.bytes(), &self.approval, self.en)
                    .await?;
                confirmed = true;
                if !journal
                    .record(batch, target.clone(), label, &mut viewer, control)
                    .await?
                {
                    return Ok(TransferOutcome::Cancelled);
                }
                browser = Some(viewer);
                (first..journal.tasks.len()).collect::<Vec<_>>()
            }
            SourceSet::Picked { sources, remote } => {
                let batch = remote.is_none().then(Uuid::new_v4);
                let mapped = if batch.is_some() {
                    let mut maps = journal.mappings.iter().filter(|m| {
                        m.target == target && sources.iter().all(|s| s.folder == m.local)
                    });
                    maps.next()
                        .filter(|_| maps.next().is_none())
                        .map(|m| m.remote.clone())
                } else {
                    None
                };
                let recipient = target.clone();
                journal = disk(move || {
                    for source in sources {
                        let mut task = Record::upload(
                            recipient.clone(),
                            label.clone(),
                            &source,
                            remote.clone(),
                            batch,
                        )?;
                        task.mapped_destination = mapped.clone();
                        journal.tasks.push(task);
                    }
                    Ok(journal)
                })
                .await?;
                (first..journal.tasks.len()).collect()
            }
            SourceSet::Resume {
                task,
                target: expected,
            } => {
                if target != expected {
                    return Err(ended());
                }
                recovering = true;
                let index = journal
                    .tasks
                    .iter()
                    .position(|row| {
                        row.id == task && row.target == target && row.state == State::Interrupted
                    })
                    .ok_or_else(ended)?;
                if let Some(group) = journal.tasks[index].batch {
                    journal
                        .tasks
                        .iter()
                        .enumerate()
                        .filter_map(|(i, e)| {
                            (e.target == target
                                && e.batch == Some(group)
                                && e.state == State::Interrupted)
                                .then_some(i)
                        })
                        .collect()
                } else {
                    vec![index]
                }
            }
        };
        let total = rows
            .iter()
            .try_fold(0_u64, |sum, i| {
                sum.checked_add(journal.tasks[*i].estimate())
            })
            .ok_or_else(ended)?;
        if control.cancelled() {
            return Ok(TransferOutcome::Cancelled);
        }
        if !confirmed {
            route.confirm_files(total, &self.approval, self.en).await?
        }
        let Some(&first) = rows.first() else {
            return Ok(TransferOutcome::Completed(0));
        };
        journal = journal.checkpoint().await?;
        let record = &journal.tasks[first];
        let mut viewer = if record.batch.is_some() {
            let mut channel = FileTransferViewer::connect_distribution(
                route.stream(Tool::Files).await?,
                &computer(),
            )
            .await?;
            let requested = record
                .mapped_destination
                .clone()
                .or_else(|| record.destination.clone().filter(|s| s != "/"));
            let path = channel
                .request_distribution_at(rows.len(), requested.clone())
                .await?;
            if requested.is_some_and(|p| p != path) {
                return Err(ended());
            }
            for &i in &rows {
                journal.tasks[i].destination = Some(path.clone());
            }
            journal = journal.checkpoint().await?;
            channel
        } else if let Some(viewer) = browser {
            viewer
        } else {
            client(route).await?
        };
        if recovering && !viewer.supports_resume() {
            return Err(DeskError::invalid(message(
                self.en,
                "对端不支持校验恢复。",
                "The peer cannot verify a resumed transfer.",
            )));
        }
        let mut done = 0_u64;
        for (index, &i) in rows.iter().enumerate() {
            control.series(done, total);
            let outcome = match control.requested() {
                TransferAction::Cancel => TransferOutcome::Cancelled,
                TransferAction::Pause => TransferOutcome::Paused,
                TransferAction::Continue => {
                    journal.tasks[i]
                        .send(&mut viewer, recovering, control)
                        .await?
                }
            };
            match outcome {
                TransferOutcome::Completed(_) => {
                    done = done.saturating_add(journal.tasks[i].estimate());
                    journal.tasks[i].state = State::Completed;
                }
                TransferOutcome::Cancelled => {
                    for &j in &rows[index..] {
                        journal.tasks[j].discard_partial()?;
                        journal.tasks[j].state = State::Cancelled;
                    }
                }
                TransferOutcome::Paused => {}
            }
            journal = journal.checkpoint().await?;
            if !matches!(outcome, TransferOutcome::Completed(_)) {
                return Ok(outcome);
            }
        }
        Ok(TransferOutcome::Completed(done))
    }
}
