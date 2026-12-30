use super::account::{Account, Membership};
use quietdesk_core::account::{AccountBridge, SessionId};
use quietdesk_core::error::{DeskError, Result};
use serde_json::json;
use std::time::{Duration, Instant};

pub(super) struct IdSession {
    account: Account,
    member: Membership,
    generation: Option<u64>,
    id: SessionId,
    started: Option<Instant>,
    notes: Option<super::session_notes::Scope>,
    result: Option<&'static str>,
    report_delay: Duration,
}

impl IdSession {
    pub fn new(account: Account, member: Membership, id: SessionId) -> Self {
        let state = account.current_snapshot().filter(|state| state.membership().as_ref() == Some(&member));
        let generation = state.as_ref().map(|s| s.helper_generation);
        let notes = state.and_then(|state| super::session_notes::Scope::from(&state)).filter(|scope| scope.member == member);
        Self { account, member, generation, id, started: None, notes, result: Some("failed"), report_delay: Duration::ZERO }
    }

    pub fn id(&self) -> &SessionId {
        &self.id
    }

    pub fn valid(&self) -> bool {
        self.account
            .snapshot()
            .is_some_and(|state| state.membership().as_ref() == Some(&self.member) && !state.ended_sessions.iter().any(|ended| ended == self.id.as_str()))
    }

    pub(super) fn notes(&self) -> Option<(&Account, &super::session_notes::Scope)> {
        self.notes.as_ref().filter(|scope| scope.current(&self.account)).map(|scope| (&self.account, scope))
    }

    pub fn lock_after_session(&self) -> bool {
        self.account
            .snapshot()
            .is_some_and(|state| state.membership().as_ref() == Some(&self.member) && state.id_connect.as_ref().is_some_and(|id| id.lock_after_session))
    }

    pub async fn begin(&mut self, role: &'static str, route: &'static str) -> Result<()> {
        let account = self.account.clone();
        let params = json!({"session": self.id, "role": role, "route": route});
        tokio::task::spawn_blocking(move || account.request("session.begin", params))
            .await
            .map_err(|_| DeskError::platform("无法启动账号会话"))?
            .map_err(|error| DeskError::Network(error.message))?;
        self.started.get_or_insert_with(Instant::now);
        Ok(())
    }

    pub(super) fn handoff_valid(&self) -> bool {
        self.started.is_some()
            && self.account.current_snapshot().is_some_and(|state| {
                Some(state.helper_generation) == self.generation
                    && state.membership().as_ref() == Some(&self.member)
                    && state.server.features.id_connect
                    && state.server.features.client_route_switch
                    && state.server.features.platform_relay
                    && !state.ended_sessions.iter().any(|ended| ended == self.id.as_str())
            })
    }

    /// The host can carry a desktop credential over exactly one approved
    /// change of relay. An older helper cannot issue this permission.
    pub(super) async fn handoff(&self) -> Option<String> {
        if !self.handoff_valid() {
            return None;
        }
        let helper = self.account.bound_bridge(self.generation?)?;
        let params = json!({"session": self.id});
        let reply = tokio::time::timeout(Duration::from_secs(2), tokio::task::spawn_blocking(move || helper.request("session.handoff", params)))
            .await
            .ok()?
            .ok()?
            .ok()?;
        if reply["ok"] != true || !self.handoff_valid() {
            return None;
        }
        Some(reply["node"].as_str()?.to_owned())
    }

    pub fn disarm(mut self) {
        self.result = None;
    }

    pub(super) fn end_after_remote_close(&mut self) {
        // Give the viewer time to report an explicit disconnect, then retire a silent session.
        self.result = Some("failed");
        self.report_delay = Duration::from_secs(3);
    }

    pub fn set_result(&mut self, result: &'static str) {
        self.result = Some(result);
    }
}

impl Drop for IdSession {
    fn drop(&mut self) {
        let Some(result) = self.result else { return };
        let account = self.account.clone();
        let member = self.member.clone();
        let params = json!({"session":self.id, "result":result, "seconds":self.started.map_or(0, |start| start.elapsed().as_secs())});
        let report_delay = self.report_delay;
        let _ = std::thread::Builder::new().name("quietdesk-id-end".into()).spawn(move || {
            if !report_delay.is_zero() {
                std::thread::sleep(report_delay);
            }
            if account.snapshot().and_then(|state| state.membership()).as_ref() == Some(&member) {
                let _ = account.request("session.end", params);
                account.wake();
            }
        });
    }
}
