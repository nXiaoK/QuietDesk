use super::*;
use quietdesk_core::file_transfer::TransferAction;
use rpc::FileTaskStep;
use tokio::sync::oneshot;
#[tokio::test]
async fn leave_keeps_the_real_queue_while_account_revocation_hides_and_stops_it() {
    let runtime = Handle::current();
    let mut center = Center::default();
    let (tx, rx) = oneshot::channel();
    let (started, ready) = oneshot::channel();
    let task = Job::new(&runtime, "first".into(), true, move |control| async move {
        control.series(10, 40);
        control.progress(4, 30);
        let _ = started.send(control.clone());
        let _ = rx.await;
        Ok(TransferOutcome::Cancelled)
    });
    let second = Job::new(&runtime, "second".into(), false, |_| async { panic!("revoked work was started") });
    assert!(center.queue.enqueue(task).is_ok() && center.queue.enqueue(second).is_ok());
    let control = ready.await.unwrap();
    center.leave();
    let rows = center.queue.view();
    assert_eq!(rows.tasks.len(), 2);
    assert_eq!(rows.tasks[0].transferred.as_deref(), Some("14"));
    assert_eq!(rows.tasks[0].total.as_deref(), Some("40"));
    assert!(rows.tasks[1].progress == rpc::FileProgress::Queued);
    assert!(center.queue.control(rpc::FileTaskCommand { id: "missing".into(), step: FileTaskStep::Cancel }).is_err());
    assert!(center.queue.control(rpc::FileTaskCommand { id: rows.tasks[0].id.clone(), step: FileTaskStep::Pause }).is_ok());
    assert!(matches!(control.requested(), TransferAction::Pause));
    center.queue.revoke();
    assert!(center.queue.view().tasks.is_empty());
    assert!(control.cancelled());
    let _ = tx.send(());
    tokio::task::yield_now().await;
    center.poll();
    assert!(center.error.is_none() && center.status.is_none() && !center.transferring())
}
