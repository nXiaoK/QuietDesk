//! A session can ask to open a standard tool. The workspace owns the
//! launch target and re-authorizes a new connection. The child cannot
//! nominate a device, pass a directory, or carry desktop grants across.
use super::*;
use crate::workspace::{Desk, pipe::Pipe, tools::Peer};
use quietdesk_core::{PairingKey, invitation::ConnectionInvitation};
use quietdesk_workspace_protocol::{Navigation, Page, WindowCommand};

#[derive(Default)]
pub(super) struct Requests {
    pub active: Option<u64>,
    next: Option<(Page, u64, Instant)>,
}
impl Requests {
    pub fn observe(&mut self, state: &Value) {
        let generation = state["tools"]
            .as_u64()
            .filter(|v| *v > 0 && state["connected"] == true);
        if self.active != generation {
            self.next = None;
        }
        self.active = generation;
    }
    pub fn request(&mut self, params: &Value) {
        if !params.as_object().is_some_and(|v| v.len() == 2) {
            return;
        }
        let page = match params["page"].as_str() {
            Some("files") => Page::Files,
            Some("mappings") => Page::Mappings,
            _ => return,
        };
        if let Some(generation) = self.active
            && params["generation"] == generation
        {
            self.next = Some((page, generation, Instant::now()));
        }
    }
}
pub(super) fn local_peer(launch: &Launch, context: &Context) -> Option<Peer> {
    if launch.application_only {
        return None;
    }
    match &launch.target {
        Endpoint::Paired { host, port, code } => Some(Peer::paired(
            ConnectionInvitation::new(host, *port, &PairingKey::parse(code).ok()?).ok()?,
        )),
        Endpoint::Relay {
            node,
            id,
            code,
            synced: true,
        } => Some(Peer::synced(
            context.owner.clone()?,
            node.clone(),
            *id,
            PairingKey::parse(code).ok()?,
        )),
        _ => None,
    }
}
pub(in crate::workspace) struct Pending {
    id: String,
    scope: String,
    viewer: String,
    generation: u64,
    page: Page,
    started: Instant,
}
impl Viewer {
    fn next_tool(&self) -> Option<(Page, u64)> {
        let (page, generation, sent) = self.requests.lock().ok()?.next.take()?;
        (!self.temporary && self.closing.is_none() && sent.elapsed() <= Duration::from_secs(3))
            .then_some((page, generation))
    }
    fn tool_peer(&self, desk: &Desk, generation: u64) -> Result<Option<Peer>, Failure> {
        if self.temporary
            || self.closing.is_some()
            || self.requests.lock().map_err(|_| "stale")?.active != Some(generation)
            || self
                .owner
                .as_ref()
                .is_some_and(|owner| Some(owner) != desk.account.context.owner.as_ref())
        {
            return Err("stale".into());
        }
        if let Some(Device::Member(_, id)) = &self.key {
            return desk
                .tool_peers()
                .into_iter()
                .find(|p| p.account_id().is_some_and(|(target, _)| target == *id))
                .filter(|peer| peer.valid(&desk.account))
                .map(Some)
                .ok_or("stale".into());
        }
        if let Some(peer) = &self.local_peer {
            if !peer.valid(&desk.account) {
                return Err("stale".into());
            }
            return Ok(Some(peer.clone()));
        }
        // A cross-account desktop permission does not grant standalone files.
        Ok(None)
    }
}
impl Desk {
    pub(in crate::workspace) fn request_tool(&mut self, pipe: &mut Pipe) -> crate::Result<()> {
        if !pipe.ready {
            return Ok(());
        }
        for viewer in &self.viewers {
            if let Some((page, generation)) = viewer.next_tool() {
                let id = super::super::token();
                self.tool_navigation = Some(Pending {
                    id: id.clone(),
                    viewer: viewer.id.clone(),
                    scope: self.scope.clone(),
                    generation,
                    page,
                    started: Instant::now(),
                });
                pipe.show()?;
                pipe.control(WindowCommand::Navigate(Navigation { page, id: Some(id) }))?;
                break;
            }
        }
        Ok(())
    }
    pub(in crate::workspace) fn confirm_tool(
        &mut self,
        id: String,
        accept: bool,
    ) -> Result<(), Failure> {
        if self.tool_navigation.as_ref().is_none_or(|nav| nav.id != id) {
            return Err("stale".into());
        }
        let nav = self.tool_navigation.take().ok_or("stale")?;
        if !accept {
            return Ok(());
        }
        if nav.scope != self.scope || nav.started.elapsed() > Duration::from_secs(90) {
            return Err("stale".into());
        }
        let viewer = self
            .viewers
            .iter()
            .find(|v| v.id == nav.viewer)
            .ok_or("stale")?;
        let peer = viewer.tool_peer(self, nav.generation)?;
        if let Some(peer) = peer {
            match nav.page {
                Page::Files => return self.browse_files(peer),
                Page::Mappings => {
                    self.open(Page::Mappings);
                    self.mappings.select(peer);
                }
                _ => return Err("stale".into()),
            }
        } else {
            self.open(nav.page);
            self.message = Some(
                self.t(
                    "桌面授权不能用于此操作，请另选有独立授权的设备。",
                    "Select a device with a separate tool authorization.",
                )
                .into(),
            );
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_known_tools_on_the_current_attempt_can_open_the_workspace() {
        let mut r = Requests::default();
        let request = json!({"page":"files","generation":3});
        r.request(&request);
        assert!(r.next.is_none());
        r.observe(&json!({"connected":true,"tools":3}));
        r.request(&json!({"page":"files","generation":3,"path":"/"}));
        r.request(&json!({"page":"settings","generation":3}));
        assert!(r.next.is_none());
        r.request(&request);
        assert!(matches!(r.next, Some((Page::Files, 3, _))));
        r.observe(&json!({"connected":false,"tools":3}));
        assert!(r.active.is_none() && r.next.is_none());
        r.observe(&json!({"connected":true,"tools":4}));
        r.request(&request);
        assert!(r.next.is_none());
        r.request(&json!({"page":"mappings","generation":4}));
        assert!(matches!(r.next, Some((Page::Mappings, 4, _))));
    }
}
