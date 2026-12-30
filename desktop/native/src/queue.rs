//! Serialized transfers keep their native handles when a directory or
//! workspace changes. Revocation closes the stream and drops queued work.
use quietdesk_core::{
    error::{DeskError, Result},
    file_transfer::{TransferAction, TransferOutcome},
};
use quietdesk_workspace_protocol::rpc::{self, Failure, FileTaskStep};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicU8, Ordering},
    mpsc::{Receiver, TryRecvError, channel},
};
use tokio::runtime::Handle;
use uuid::Uuid;
type UiResult = std::result::Result<(), Failure>;

#[derive(Default)]
pub struct Operation {
    progress: Mutex<Option<(u64, u64)>>,
    series: Mutex<Option<(u64, u64)>>,
    action: AtomicU8,
}

impl Operation {
    pub fn cancelled(&self) -> bool {
        self.action.load(Ordering::Acquire) == 2
    }
    pub fn requested(&self) -> TransferAction {
        match self.action.load(Ordering::Acquire) {
            1 => TransferAction::Pause,
            2 => TransferAction::Cancel,
            _ => TransferAction::Continue,
        }
    }
    pub fn series(&self, base: u64, size: u64) {
        *self.series.lock().unwrap() = Some((base, size));
    }
    pub fn progress(&self, done: u64, total: u64) -> TransferAction {
        let (done, total) = self
            .series
            .lock()
            .unwrap()
            .map_or((done, total), |(base, size)| {
                (base.saturating_add(done), size)
            });
        *self.progress.lock().unwrap() = Some((done, total));
        self.requested()
    }
}

use std::collections::VecDeque;
use std::pin::Pin;

type FutureJob = Pin<Box<dyn Future<Output = Result<TransferOutcome>> + Send>>;
type Worker = Box<dyn FnOnce(Arc<Operation>) -> FutureJob + Send>;

pub struct Job {
    id: Uuid,
    name: String,
    upload: bool,
    runtime: Handle,
    worker: Worker,
}

struct Running {
    id: Uuid,
    name: String,
    upload: bool,
    control: Arc<Operation>,
    reply: Receiver<Result<TransferOutcome>>,
    hidden: bool,
    abort: tokio::task::AbortHandle,
}

#[derive(Default)]
pub struct Queue {
    running: Option<Running>,
    next: VecDeque<Job>,
}

impl Job {
    pub fn id(&self) -> Uuid {
        self.id
    }
    pub fn new<F: Future<Output = Result<TransferOutcome>> + Send + 'static>(
        runtime: &Handle,
        name: String,
        upload: bool,
        task: impl FnOnce(Arc<Operation>) -> F + Send + 'static,
    ) -> Self {
        Self {
            id: Uuid::new_v4(),
            name,
            upload,
            runtime: runtime.clone(),
            worker: Box::new(move |control| Box::pin(task(control))),
        }
    }
}

impl Queue {
    pub fn contains(&self, id: Uuid) -> bool {
        self.running
            .as_ref()
            .is_some_and(|r| !r.hidden && r.id == id)
            || self.next.iter().any(|j| j.id == id)
    }
    pub fn active(&self) -> bool {
        self.running.is_some() || !self.next.is_empty()
    }

    pub fn revoke(&mut self) {
        self.next.clear();
        if let Some(job) = &mut self.running {
            job.hidden = true;
            job.control.action.store(2, Ordering::Release);
            job.abort.abort();
        }
    }

    pub fn enqueue(&mut self, task: Job) -> UiResult {
        if self.next.len() >= 31 {
            return Err("busy".into());
        }
        self.next.push_back(task);
        self.start();
        Ok(())
    }

    fn start(&mut self) {
        if self.running.is_some() {
            return;
        }
        let Some(job) = self.next.pop_front() else {
            return;
        };
        let (tx, reply) = channel();
        let control = Arc::new(Operation::default());
        let task = (job.worker)(control.clone());
        let abort = job
            .runtime
            .spawn(async move {
                let _ = tx.send(task.await);
            })
            .abort_handle();
        self.running = Some(Running {
            id: job.id,
            name: job.name,
            upload: job.upload,
            control,
            reply,
            abort,
            hidden: false,
        })
    }

    pub fn poll(&mut self) -> Option<Result<TransferOutcome>> {
        let running = self.running.as_ref()?;
        let result = match running.reply.try_recv() {
            Err(TryRecvError::Empty) => return None,
            Err(TryRecvError::Disconnected) => Err(DeskError::invalid("File transfer ended")),
            Ok(outcome) => outcome,
        };
        let visible = !running.hidden;
        self.running = None;
        self.start();
        visible.then_some(result)
    }

    pub fn control(&mut self, query: rpc::FileTaskCommand) -> UiResult {
        let id = Uuid::parse_str(&query.id).map_err(|_| "stale")?;
        if let Some(job) = self.running.as_ref().filter(|j| !j.hidden && j.id == id) {
            let permit = match query.step {
                FileTaskStep::Pause if job.control.progress.lock().is_ok_and(|p| p.is_some()) => 1,
                FileTaskStep::Cancel => 2,
                _ => return Err("stale".into()),
            };
            job.control.action.store(permit, Ordering::Release);
            return Ok(());
        }
        if query.step != FileTaskStep::Cancel {
            return Err("stale".into());
        }
        let index = self.next.iter().position(|t| t.id == id).ok_or("stale")?;
        self.next.remove(index);
        Ok(())
    }

    pub fn view(&self) -> rpc::FileQueue {
        let mut tasks = Vec::new();
        if let Some(job) = self.running.as_ref().filter(|j| !j.hidden) {
            let progress = job.control.progress.lock().ok().and_then(|p| *p);
            let mut steps = vec![FileTaskStep::Cancel];
            if progress.is_some() {
                steps.insert(0, FileTaskStep::Pause)
            }
            if job.control.action.load(Ordering::Acquire) != 0 {
                steps.clear()
            }
            tasks.push(rpc::FileTask {
                id: job.id.to_string(),
                name: job.name.clone(),
                upload: Some(job.upload),
                progress: if progress.is_some() {
                    rpc::FileProgress::Transferring
                } else {
                    rpc::FileProgress::Preparing
                },
                transferred: progress.map(|p| p.0.to_string()),
                total: progress.map(|p| p.1.to_string()),
                speed: None,
                source: None,
                destination: None,
                problem: None,
                steps,
            });
        }
        for next in &self.next {
            tasks.push(rpc::FileTask {
                id: next.id.to_string(),
                name: next.name.clone(),
                upload: Some(next.upload),
                progress: rpc::FileProgress::Queued,
                transferred: None,
                total: None,
                speed: None,
                problem: None,
                source: None,
                destination: None,
                steps: vec![FileTaskStep::Cancel],
            });
        }
        rpc::FileQueue {
            count: tasks.len(),
            offset: 0,
            tasks,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::sync::oneshot;
    #[test]
    fn workspace_transfer_pause_and_cancel_keep_actual_progress() {
        let operation = Operation::default();
        assert!(matches!(
            operation.progress(1, 10),
            TransferAction::Continue
        ));
        operation.action.store(1, Ordering::Release);
        assert!(matches!(operation.progress(2, 10), TransferAction::Pause));
        operation.action.store(2, Ordering::Release);
        assert!(matches!(operation.progress(3, 10), TransferAction::Cancel));
        assert_eq!(*operation.progress.lock().unwrap(), Some((3, 10)));
    }
    #[tokio::test]
    async fn cancelling_a_waiting_item_does_not_interrupt_a_running_transfer() {
        let mut queue = Queue::default();
        let runtime = Handle::current();
        let (done, wait) = oneshot::channel();
        let first = Job::new(&runtime, "first".into(), true, move |_| async move {
            let _ = wait.await;
            Ok(TransferOutcome::Completed(42))
        });
        let second = Job::new(&runtime, "second".into(), true, |_| async {
            panic!("cancelled job executed")
        });
        assert!(queue.enqueue(first).is_ok() && queue.enqueue(second).is_ok());
        let rows = queue.view();
        assert!(
            queue
                .control(rpc::FileTaskCommand {
                    id: rows.tasks[1].id.clone(),
                    step: FileTaskStep::Cancel
                })
                .is_ok()
        );
        assert_eq!(queue.view().count, 1);
        let _ = done.send(());
        tokio::task::yield_now().await;
        assert!(matches!(
            queue.poll(),
            Some(Ok(TransferOutcome::Completed(42)))
        ));
        assert!(!queue.active());
    }
}
