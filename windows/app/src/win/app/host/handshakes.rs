//! Bound the number and lifetime of sockets waiting for authentication.
use quietdesk_core::error::{DeskError, Result};
use std::collections::VecDeque;
use std::time::Duration;
use tokio::task::JoinSet;

/// Connections that have not authenticated yet. A full queue gives up its oldest handshake instead of refusing the
/// newest, so sockets that never speak cannot keep a paired viewer out.
pub(super) struct Handshakes<T> {
    tasks: JoinSet<Result<T>>,
    order: VecDeque<(tokio::task::Id, tokio::task::AbortHandle)>,
}

impl<T> Default for Handshakes<T> {
    fn default() -> Self {
        Self { tasks: JoinSet::new(), order: VecDeque::new() }
    }
}

impl<T: Send + 'static> Handshakes<T> {
    const LIMIT: usize = 32;
    const DEADLINE: Duration = Duration::from_secs(20);

    pub(super) fn admit(&mut self, opening: impl Future<Output = Result<T>> + Send + 'static) {
        while self.order.len() >= Self::LIMIT {
            if let Some((_, oldest)) = self.order.pop_front() {
                oldest.abort();
            }
        }
        let handle = self.tasks.spawn(async move {
            tokio::time::timeout(Self::DEADLINE, opening).await.unwrap_or_else(|_| Err(DeskError::Network("连接未在限定时间内完成配对握手".into())))
        });
        self.order.push_back((handle.id(), handle));
    }

    pub(super) fn is_empty(&self) -> bool {
        self.tasks.is_empty()
    }

    pub(super) fn abort_all(&mut self) {
        self.order.clear();
        self.tasks.abort_all();
    }

    pub(super) async fn join_next(&mut self) -> Option<Result<T>> {
        let (id, result) = match self.tasks.join_next_with_id().await? {
            Ok((id, result)) => (id, result),
            Err(error) => (error.id(), Err(DeskError::Network("配对握手已被新的连接替换".into()))),
        };
        self.order.retain(|(pending, _)| *pending != id);
        Some(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::pairing_approval::{self, Incoming};
    use tokio::net::{TcpListener, TcpStream};
    #[tokio::test]
    async fn idle_unauthenticated_connections_do_not_keep_a_viewer_out() {
        use tokio::io::AsyncWriteExt;
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let mut waiting = Handshakes::default();
        let mut idle = Vec::new();
        for _ in 0..Handshakes::<Incoming>::LIMIT * 2 {
            idle.push(TcpStream::connect(address).await.unwrap());
            let (mut tcp, _) = listener.accept().await.unwrap();
            waiting.admit(async move { pairing_approval::classify(&mut tcp).await });
        }
        let mut viewer = TcpStream::connect(address).await.unwrap();
        viewer.write_all(&[0x16]).await.unwrap();
        let (mut tcp, _) = listener.accept().await.unwrap();
        waiting.admit(async move { pairing_approval::classify(&mut tcp).await });
        let classified = tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                if let Some(Ok(incoming)) = waiting.join_next().await {
                    break incoming;
                }
            }
        })
        .await
        .expect("the viewer must be served while idle sockets are still open");
        assert_eq!(classified, Incoming::Legacy);
        assert!(waiting.order.len() < Handshakes::<Incoming>::LIMIT);
        drop(idle);
    }
}
