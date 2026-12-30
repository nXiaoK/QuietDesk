use super::*;
use quietdesk_desktop_native::transfer::{disk, manifest};

pub(super) struct Delivery {
    pub root: Location,
    pub target: Target,
    pub title: String,
    pub route: ToolRoute,
    pub remote: String,
    pub upload: bool,
    pub items: Vec<FileEntry>,
}

fn cancelled(control: &Operation) -> bool {
    control.cancelled()
}

impl Delivery {
    pub(super) async fn run(self, control: Arc<Operation>) -> Result<TransferOutcome> {
        let route = self.route.clone();
        tokio::select! {
            biased;
            ()=route.closed()=>Err(ended()),
            result=self.perform(control)=>result,
        }
    }

    async fn perform(self, control: Arc<Operation>) -> Result<TransferOutcome> {
        let mut viewer = client(&self.route).await?;
        let Some(plan) = manifest(self.root, self.upload, self.items, self.remote, &mut viewer, &control).await? else { return Ok(TransferOutcome::Cancelled) };
        self.route.confirm_traffic(Tool::Files, Some(plan.bytes())).await?;
        let mut journal = super::super::history::open()?;
        let first = journal.tasks.len();
        if !journal.record(plan, self.target, self.title, &mut viewer, &control).await? {
            return Ok(TransferOutcome::Cancelled);
        }
        journal.save()?;
        let indexes = (first..journal.tasks.len()).collect::<Vec<_>>();
        send_all(&mut journal, &indexes, &self.route, &mut viewer, false, &control).await
    }
}

pub(super) async fn picked(
    sources: Vec<Source>,
    peer: Target,
    label: String,
    route: ToolRoute,
    path: String,
    control: Arc<Operation>,
) -> Result<TransferOutcome> {
    let mut journal = disk(move || {
        let mut journal = super::super::history::open()?;
        for source in &sources {
            journal.tasks.push(Entry::upload(peer.clone(), label.clone(), source, Some(path.clone()), None)?)
        }
        Ok((journal, sources.len()))
    })
    .await?;
    let count = journal.0.tasks.len();
    let selected = (count - journal.1..count).collect::<Vec<_>>();
    if cancelled(&control) {
        return Ok(TransferOutcome::Cancelled);
    }
    route.confirm_traffic(Tool::Files, Some(total(&journal.0, &selected))).await?;
    journal.0.save()?;
    let mut viewer = client(&route).await?;
    send_all(&mut journal.0, &selected, &route, &mut viewer, false, &control).await
}

pub(super) async fn distribute(peers: Vec<(Target, ViewerTarget, String)>, sources: Vec<Source>, control: Arc<Operation>) -> Result<TransferOutcome> {
    let (mut journal, runs) = disk(move || {
        let mut journal = super::super::history::open()?;
        let batch = Uuid::new_v4();
        let mut runs = vec![];
        for (peer, viewer, label) in peers {
            let mut indexes = vec![];
            let mut matching = journal.mappings.iter().filter(|mapping| mapping.target == peer && sources.iter().all(|s| s.folder == mapping.local));
            let mapped = matching.next().filter(|_| matching.next().is_none()).map(|mapping| mapping.remote.clone());
            for source in &sources {
                let mut item = Entry::upload(peer.clone(), label.clone(), source, None, Some(batch))?;
                item.mapped_destination = mapped.clone();
                indexes.push(journal.tasks.len());
                journal.tasks.push(item);
            }
            runs.push((viewer, indexes));
        }
        journal.save()?;
        Ok((journal, runs))
    })
    .await?;
    let mut failure = None;
    let mut last = TransferOutcome::Completed(0);
    for (viewer, indexes) in runs {
        if cancelled(&control) {
            return Ok(TransferOutcome::Cancelled);
        }
        match batch_transfer(&mut journal, &indexes, viewer, false, &control).await {
            Ok(TransferOutcome::Completed(bytes)) => last = TransferOutcome::Completed(bytes),
            Ok(outcome) => return Ok(outcome),
            Err(error) => failure = Some(error),
        }
    }
    failure.map_or(Ok(last), Err)
}

pub(super) async fn resume_local(id: Uuid, target: Target, route: ToolRoute, control: Arc<Operation>) -> Result<TransferOutcome> {
    let mut journal = super::super::history::open()?;
    let index = journal.tasks.iter().position(|e| e.id == id && e.target == target && e.state == State::Interrupted && e.batch.is_none()).ok_or_else(ended)?;
    if route.file_history_target().as_ref() != Some(&target) || !route.active() {
        return Err(ended());
    }
    let mut viewer = client(&route).await?;
    send_all(&mut journal, &[index], &route, &mut viewer, true, &control).await
}

pub(super) async fn resume(id: Uuid, target: Target, viewer: ViewerTarget, control: Arc<Operation>) -> Result<TransferOutcome> {
    let mut journal = super::super::history::open()?;
    let index = journal.tasks.iter().position(|e| e.id == id && e.target == target && e.state == State::Interrupted).ok_or_else(ended)?;
    if let Some(batch) = journal.tasks[index].batch {
        let indexes = journal
            .tasks
            .iter()
            .enumerate()
            .filter_map(|(row, e)| (e.batch == Some(batch) && e.target == target && e.state == State::Interrupted).then_some(row))
            .collect::<Vec<_>>();
        batch_transfer(&mut journal, &indexes, viewer, true, &control).await
    } else {
        let route = ToolRoute::account(viewer.open_account_tools(Tool::Files).await?);
        route.confirm_traffic(Tool::Files, Some(journal.tasks[index].estimate())).await?;
        let mut client = client(&route).await?;
        send_all(&mut journal, &[index], &route, &mut client, true, &control).await
    }
}

fn total(journal: &Journal, indexes: &[usize]) -> u64 {
    indexes.iter().fold(0u64, |sum, index| sum.saturating_add(journal.tasks[*index].estimate()))
}

async fn send_all(
    journal: &mut Journal,
    indexes: &[usize],
    route: &ToolRoute,
    client: &mut FileTransferViewer,
    recovering: bool,
    control: &Operation,
) -> Result<TransferOutcome> {
    let size = total(journal, indexes);
    let mut done = 0u64;
    for &index in indexes {
        control.series(done, size);
        if cancelled(control) {
            return Ok(TransferOutcome::Cancelled);
        }
        match send_entry(journal, index, route, client, recovering, control).await? {
            TransferOutcome::Completed(_) => done = done.saturating_add(journal.tasks[index].estimate()),
            other => return Ok(other),
        }
    }
    Ok(TransferOutcome::Completed(done))
}
async fn batch_transfer(journal: &mut Journal, indexes: &[usize], viewer: ViewerTarget, recovering: bool, control: &Operation) -> Result<TransferOutcome> {
    let route = ToolRoute::account(viewer.open_account_tools(Tool::Files).await?);
    let entry = &journal.tasks[indexes[0]];
    if route.file_history_target().as_ref() != Some(&entry.target) {
        return Err(DeskError::invalid("分发设备已变化"));
    }
    route.confirm_traffic(Tool::Files, Some(total(journal, indexes))).await?;
    let requested = entry.mapped_destination.clone().or_else(|| entry.destination.clone().filter(|s| s != "/"));
    let mut client = FileTransferViewer::connect_distribution(route.connect_files().await?, &crate::win::app::computer_name()).await?;
    let destination = tokio::select! {
        biased;
        ()=route.closed()=>return Err(DeskError::invalid("账号连接已结束")),
        value=client.request_distribution_at(indexes.len(),requested.clone())=>value?,
    };
    if requested.is_some_and(|path| path != destination) {
        return Err(DeskError::invalid("接收端批准的目录与任务记录不同"));
    }
    for &index in indexes {
        journal.tasks[index].destination = Some(destination.clone());
    }
    journal.save()?;
    send_all(journal, indexes, &route, &mut client, recovering, control).await
}

async fn send_entry(
    journal: &mut Journal,
    index: usize,
    route: &ToolRoute,
    viewer: &mut FileTransferViewer,
    recovering: bool,
    control: &Operation,
) -> Result<TransferOutcome> {
    let entry = journal.tasks[index].clone();
    if route.file_history_target().as_ref() != Some(&entry.target) {
        return Err(DeskError::invalid("目标设备已变化"));
    }
    let resume = viewer.supports_resume();
    if recovering && !resume && entry.batch.is_none() {
        return Err(DeskError::invalid("对端不支持带校验的恢复"));
    }
    let outcome = tokio::select! {
        biased;
        ()=route.closed()=>return Err(DeskError::invalid("账号连接已结束")),
        result=entry.send(viewer,recovering,control)=>result?,
    };
    journal.tasks[index].state = match outcome {
        TransferOutcome::Completed(_) => State::Completed,
        TransferOutcome::Cancelled => State::Cancelled,
        TransferOutcome::Paused => State::Interrupted,
    };
    journal.save()?;
    Ok(outcome)
}
