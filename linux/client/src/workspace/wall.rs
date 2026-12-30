use super::*;
use quietdesk_core::error::{DeskError, Result as NativeResult};
use quietdesk_desktop_native::wall::{Effect, Output};
use tools::Peer;

fn description(inv: &Inventory, book: &book::Book) -> Vec<rpc::WallDevice> {
    let mut counts = std::collections::HashMap::new();
    for nid in inv.peers().filter_map(device_id) {
        *counts.entry(nid).or_insert(0usize) += 1;
    }
    inv.peers()
        .filter_map(|p| {
            let uuid = peer_id(p)?;
            let nid = device_id(p)?;
            let alias = clean(&book.value(uuid)["alias"]);
            let platform = clean(&p["platform"]);
            let enabled = counts.get(&nid) == Some(&1)
                && platform.eq_ignore_ascii_case("macos")
                && can_connect(p);
            Some(rpc::WallDevice {
                id: format!(
                    "{uuid}:{}:{}",
                    nid.replace(' ', ""),
                    tools::cutoff(&inv.state, uuid)
                ),
                name: if alias.is_empty() {
                    clean(&p["name"])
                } else {
                    alias
                },
                nid: nid.replace(' ', ""),
                platform,
                enabled,
                watching: false,
            })
        })
        .collect()
}

async fn watch(output: &Output, peer: Peer, en: bool) -> NativeResult<()> {
    let (viewer, route) = peer.open_wall(en).await?;
    tokio::select! {
        biased;
        _=async{while !route.expired(){tokio::time::sleep(Duration::from_millis(200)).await;}}=>Err(DeskError::invalid(if en{"Viewing authorization expired."}else{"观看授权已到期。"})),
        value=crate::desktop::watch_wall(output,viewer)=>value
    }
}

impl Desk {
    pub fn wall_view(&mut self) -> rpc::WallState {
        let mut model = self.wall.view(
            description(&self.account, &self.book),
            self.focused,
            self.prefs.english(),
        );
        if self.account.context.owner.is_none() {
            model.error = Some(
                self.t(
                    "登录后可添加同账号的 Mac。",
                    "Sign in to add Macs from your account.",
                )
                .into(),
            )
        }
        model
    }
    pub fn change_wall(&mut self, input: rpc::Operation) -> Result<(), Failure> {
        let rpc::Operation::WallAction(action) = input else {
            return Err("stale".into());
        };
        let peers = description(&self.account, &self.book);
        let (id, output) = match self.wall.apply(action, &peers, self.focused)? {
            Effect::None => return Ok(()),
            Effect::Control(id) => (id, None),
            Effect::Start(id, output) => (id, Some(output)),
        };
        let uuid = id
            .split_once(':')
            .ok_or("stale")?
            .0
            .parse::<Uuid>()
            .map_err(|_| "stale")?;
        let Some(output) = output else {
            return self.connect(&self.identity(uuid), false);
        };
        let target = self
            .tool_peers()
            .into_iter()
            .find(|p| p.account_id().is_some_and(|(id, _)| id == uuid))
            .ok_or("stale")?;
        let en = self.prefs.english();
        std::thread::Builder::new()
            .name("screen-wall-viewer".into())
            .spawn(move || {
                let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                else {
                    return;
                };
                tokio::task::LocalSet::new()
                    .block_on(&runtime, output.run(watch(&output, target, en), en));
            })
            .map_err(|_| "failed")?;
        Ok(())
    }
}

#[test]
fn only_online_and_unambiguous_same_account_macs_are_listed_as_available() {
    let mut inv = Inventory::offline();
    let book = book::Book::default();
    let peer = |nid: u32, platform: &str, online: bool| json!({"name":"Device","uuid":token(),"nid":nid,"platform":platform,"online":online,"status":"connectable"});
    inv.state = json!({"devices":[peer(123456789,"macOS",true),peer(123456780,"Windows",true),peer(123456781,"macos",false),peer(123456782,"macos",true),peer(123456782,"macos",true)]});
    assert!(description(&inv, &book).is_empty());
    inv.context.owner = Some(Owner {
        device: Uuid::new_v4(),
        server: "https://fixture.invalid".into(),
        account: token(),
    });
    let devices = description(&inv, &book);
    assert_eq!(devices.len(), 5);
    assert_eq!(devices.iter().filter(|d| d.enabled).count(), 1);
    assert!(devices[0].enabled);
    let mut grid = quietdesk_desktop_native::wall::Grid::default();
    let request = || rpc::WallRequest {
        step: rpc::WallStep::Add,
        id: Some(devices[0].id.clone()),
    };
    let _output = grid.apply(request(), &devices, true).ok().unwrap();
    let uuid = inv.state["devices"][0]["uuid"].as_str().unwrap().to_owned();
    inv.state["revokedAt"] = json!({uuid:77});
    let changed = description(&inv, &book);
    assert!(grid.view(changed.clone(), true, true).tiles.is_empty());
    assert!(grid.apply(request(), &changed, true).is_err());
}
