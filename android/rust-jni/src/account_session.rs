use crate::account_bridge::{Kernel, account_error};
use quietdesk_core::account::{AccountBridge, AccountRelayRoute, SessionId};
use quietdesk_core::error::{DeskError, Result};
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;
use tokio::time::Instant;
use uuid::Uuid;

#[derive(Clone, Copy, Eq, PartialEq)]
pub enum RouteKind {
    Relay,
}

impl RouteKind {
    fn wire_name(self) -> &'static str {
        match self {
            Self::Relay => "relay",
        }
    }
}

pub async fn call(kernel: &Arc<Kernel>, op: &'static str, params: Value) -> Result<Value> {
    let kernel = kernel.clone();
    tokio::task::spawn_blocking(move || kernel.request(op, params).map_err(account_error))
        .await
        .map_err(|_| DeskError::platform("账号内核请求已中断"))?
}

pub struct IDSession {
    kernel: Arc<Kernel>,
    pub id: SessionId,
    owner: (Uuid, u64),
    directory_epoch: Option<u64>,
    started: Option<Instant>,
    ended: bool,
}

impl IDSession {
    pub fn new(kernel: Arc<Kernel>, id: SessionId, owner: (Uuid, u64)) -> Self {
        let directory_epoch = {
            let states = kernel.states();
            let state = states.borrow();
            (state.owner() == Some(owner)).then_some(state.directory_epoch)
        };
        Self {
            kernel,
            id,
            owner,
            directory_epoch,
            started: None,
            ended: false,
        }
    }

    pub fn note_scope(&self) -> Option<Value> {
        self.directory_epoch.map(
            |epoch| json!({"session": self.id, "account": self.owner.0, "directoryEpoch": epoch}),
        )
    }

    fn valid(&self) -> bool {
        let watch = self.kernel.states();
        let state = watch.borrow();
        state.owner() == Some(self.owner) && !state.ended(&self.id)
    }

    pub async fn begin(&mut self, role: &'static str, route: RouteKind) -> Result<()> {
        call(
            &self.kernel,
            "session.begin",
            json!({
                "session": self.id, "role": role, "route": route.wire_name(),
            }),
        )
        .await?;
        if !self.valid() {
            return Err(DeskError::Pairing("设备 ID 会话已结束".into()));
        }
        self.started = Some(Instant::now());
        Ok(())
    }

    pub async fn invalidated(&self) {
        let mut watch = self.kernel.states();
        let mut poll = tokio::time::interval(Duration::from_secs(1));
        while self.valid() {
            tokio::select! {
                _ = poll.tick() => {
                    let kernel = self.kernel.clone();
                    let _ = tokio::task::spawn_blocking(move || kernel.refresh_state()).await;
                }
                updated = watch.changed() => if updated.is_err() { return; },
            }
        }
    }

    pub fn finish(&mut self, result: &'static str) {
        if self.ended {
            return;
        }
        self.ended = true;
        let kernel = self.kernel.clone();
        let id = self.id.clone();
        let owner = self.owner;
        let seconds = self.started.map_or(0, |start| start.elapsed().as_secs());
        crate::RUNTIME.spawn_blocking(move || {
            if kernel.states().borrow().owner() == Some(owner) {
                let _ = kernel.request(
                    "session.end",
                    json!({
                        "session": id, "result": result, "seconds": seconds,
                    }),
                );
            }
        });
    }
}

impl Drop for IDSession {
    fn drop(&mut self) {
        self.finish("failed");
    }
}

#[derive(Deserialize)]
pub struct RelayTicket {
    #[serde(flatten)]
    pub route: AccountRelayRoute,
    pub ticket: String,
    #[serde(rename = "ownerKey")]
    pub owner_key: Option<String>,
}

pub fn decode_ticket(response: Value) -> Result<RelayTicket> {
    serde_json::from_value(response).map_err(|_| DeskError::invalid("账号内核返回的中继票据无效"))
}

pub fn same_relay(route: &AccountRelayRoute, current: &AccountRelayRoute) -> bool {
    route.node == current.node
        && route.endpoint == current.endpoint
        && route.cert_sha256 == current.cert_sha256
        && route.device_id == current.device_id
}
