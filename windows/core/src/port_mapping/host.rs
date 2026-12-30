use super::{MAX_CONCURRENT_FLOWS, PortMappingControl, PortMappingRejection, PortMappingTarget, bridge_mapping_stream, write_wire_message};
use crate::error::{DeskError, Result};
use crate::tls::SecureStream;
use crate::wire::{self, MAXIMUM_CONTROL_BYTES};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::net::TcpStream;
use tokio::sync::{Semaphore, oneshot, watch};
use tokio::time::timeout;
use uuid::Uuid;

const MAX_LEASES: usize = 8;
const MAX_CHANNELS: usize = 40;

struct Lease {
    credential: Uuid,
    target: PortMappingTarget,
    flows: Arc<Semaphore>,
    stop: watch::Receiver<bool>,
}

struct ActiveLease<'a> {
    host: &'a PortMappingHost,
    token: Uuid,
    _lifetime: watch::Sender<bool>,
}

impl Drop for ActiveLease<'_> {
    fn drop(&mut self) {
        self.host.leases.lock().unwrap().remove(&self.token);
    }
}

pub struct PortMappingHost {
    channels: Semaphore,
    requests: Semaphore,
    leases: Mutex<HashMap<Uuid, Lease>>,
}

impl Default for PortMappingHost {
    fn default() -> Self {
        Self { channels: Semaphore::new(MAX_CHANNELS), requests: Semaphore::new(MAX_LEASES), leases: Mutex::default() }
    }
}

impl PortMappingHost {
    pub async fn serve(&self, mut stream: SecureStream, credential: Uuid, approve: impl FnOnce(PortMappingTarget) -> oneshot::Receiver<bool>) -> Result<()> {
        let Ok(_channel) = self.channels.try_acquire() else {
            return reject(&mut stream, PortMappingRejection::Busy).await;
        };
        let first = timeout(Duration::from_secs(10), wire::read_message_limited(&mut stream, MAXIMUM_CONTROL_BYTES + 1)).await;
        let Ok(Ok(Some(first))) = first else { return Ok(()) };
        match PortMappingControl::from_message(&first)? {
            PortMappingControl::Authorize { target, .. } => self.authorize(stream, credential, target, approve).await,
            PortMappingControl::Attach(token) => self.attach(stream, credential, token).await,
            _ => Err(DeskError::invalid("无效的端口映射握手")),
        }
    }

    async fn authorize(
        &self,
        mut stream: SecureStream,
        credential: Uuid,
        target: PortMappingTarget,
        approve: impl FnOnce(PortMappingTarget) -> oneshot::Receiver<bool>,
    ) -> Result<()> {
        let Ok(_request) = self.requests.try_acquire() else {
            return reject(&mut stream, PortMappingRejection::Busy).await;
        };
        let approval = timeout(Duration::from_secs(60), approve(target.clone()));
        let decision = tokio::select! {
            response = approval => response,
            _ = wire::read_message_limited(&mut stream, MAXIMUM_CONTROL_BYTES + 1) => return Ok(()),
        };
        match decision {
            Ok(Ok(true)) => {}
            Ok(_) => return reject(&mut stream, PortMappingRejection::Denied).await,
            Err(_) => return reject(&mut stream, PortMappingRejection::Timeout).await,
        }
        let token = Uuid::new_v4();
        let (lifetime, stop) = watch::channel(false);
        self.leases.lock().unwrap().insert(token, Lease { credential, target, flows: Arc::new(Semaphore::new(MAX_CONCURRENT_FLOWS)), stop });
        let _lease = ActiveLease { host: self, token, _lifetime: lifetime };
        write_wire_message(&mut stream, &PortMappingControl::Granted(token).to_message()?).await?;
        let _ = wire::read_message_limited(&mut stream, MAXIMUM_CONTROL_BYTES + 1).await;
        Ok(())
    }

    async fn attach(&self, mut stream: SecureStream, credential: Uuid, token: Uuid) -> Result<()> {
        let flow = self
            .leases
            .lock()
            .unwrap()
            .get(&token)
            .filter(|lease| lease.credential == credential)
            .map(|lease| (lease.target.clone(), lease.flows.clone().try_acquire_owned(), lease.stop.clone()));
        let Some((target, permit, mut stop)) = flow else {
            return reject(&mut stream, PortMappingRejection::Denied).await;
        };
        let Ok(_permit) = permit else { return reject(&mut stream, PortMappingRejection::Busy).await };
        let attachment = async {
            let connection = timeout(Duration::from_secs(12), TcpStream::connect((target.host(), target.port()))).await;
            let Ok(Ok(tcp)) = connection else { return reject(&mut stream, PortMappingRejection::Target).await };
            write_wire_message(&mut stream, &PortMappingControl::Connected.to_message()?).await?;
            bridge_mapping_stream(tcp, stream).await
        };
        tokio::select! {
            biased;
            _ = stop.changed() => Ok(()),
            result = attachment => result,
        }
    }
}

async fn reject(stream: &mut SecureStream, reason: PortMappingRejection) -> Result<()> {
    write_wire_message(stream, &PortMappingControl::Rejected(reason).to_message()?).await
}
