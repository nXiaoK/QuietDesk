use super::*;
use crate::win::account_routes::ViewerTarget;
use crate::win::codec::{MediaFoundation, VideoDecoder};
use crate::win::util::Com;
use quietdesk_core::error::{DeskError, Result as NativeResult};
use quietdesk_core::messages::device_display_name;
use quietdesk_core::pixel::nv12_to_bgra;
use quietdesk_core::video::VideoPacket;
use quietdesk_desktop_native::wall::{Effect, Output, png_preview};

fn devices(state: &Snapshot) -> Vec<rpc::WallDevice> {
    state
        .devices
        .iter()
        .filter(|peer| !peer.local && peer.represented_by.is_none())
        .map(|peer| {
            let device = &peer.device;
            rpc::WallDevice {
                id: device.uuid.to_string(),
                name: device_display_name(&device.name),
                nid: device.nid.to_string(),
                platform: device.platform.clone(),
                enabled: device.platform.eq_ignore_ascii_case("macos") && directory_target(state, device.uuid).is_some(),
                watching: false,
            }
        })
        .collect()
}

impl Panels {
    fn wall_directory(&self, main: &Main) -> Option<(Account, Arc<Snapshot>, Membership)> {
        let account = main.account.get()?;
        let snapshot = account.current_snapshot()?;
        let owner = snapshot.membership().filter(|member| self.owner.as_ref() == Some(member))?;
        let (epoch, helper, _, _) = self.access_context?;
        (snapshot.directory_epoch == epoch && snapshot.helper_generation == helper).then_some((account, snapshot, owner))
    }

    pub(super) fn wall_view(&mut self, main: &Main) -> rpc::WallState {
        if let Some((_, snapshot, _)) = self.wall_directory(main) {
            self.wall.view(devices(&snapshot), self.focused, english())
        } else {
            let mut state = self.wall.view(vec![], false, english());
            state.error = Some(t("账号或目录已变化，请重新打开。", "The account or directory changed. Reopen this page.").into());
            state
        }
    }

    pub(super) fn wall_request(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        let Operation::WallAction(input) = operation else {
            return Err("stale".into());
        };
        let (account, snapshot, owner) = self.wall_directory(main).ok_or("stale")?;
        let (id, output) = match self.wall.apply(input, &devices(&snapshot), self.focused)? {
            Effect::None => return Ok(()),
            Effect::Start(id, output) => (id, Some(output)),
            Effect::Control(id) => (id, None),
        };
        let peer = id.parse().map_err(|_| "stale")?;
        let nid = directory_target(&snapshot, peer).ok_or("stale")?;
        if let Some(output) = output {
            let target = ViewerTarget::new(account, owner, nid, Some(peer), None, None);
            let runtime = main.runtime.clone();
            let en = english();
            thread::Builder::new()
                .name("quietdesk-watch".into())
                .spawn(move || {
                    runtime.block_on(output.run(watch(&output, target, en), en));
                })
                .map_err(|_| Failure::reason(t("无法启动缩略图解码。", "Cannot start preview decoding.")))?;
        } else {
            // Never upgrade the wall socket. Request a separate desktop connection.
            main.open_id_snapshot_with_mode(account, &snapshot, nid, false, None, false);
        }
        Ok(())
    }
}

async fn watch(output: &Output, target: ViewerTarget, en: bool) -> NativeResult<()> {
    let (viewer, authorization) = target.open_wall(en).await?;
    let _com = Com::enter();
    let _media = MediaFoundation::start()?;
    let mut decoder = VideoDecoder::new()?;
    let (width, height) = (viewer.width as usize, viewer.height as usize);
    tokio::select! {
        biased;
        () = authorization.closed() => Err(DeskError::invalid(if en {"Authorization ended"} else {"观看授权已失效"})),
        result = output.stream(viewer,|packet| decode(&mut decoder,packet,width,height)) => result,
    }
}

fn decode(decoder: &mut VideoDecoder, packet: VideoPacket, width: usize, height: usize) -> NativeResult<Option<String>> {
    let mut frame = None;
    decoder.decode(&packet.annex_b()?, &packet.sps, |picture| {
        if picture.width != width || picture.height != height || picture.main10_pq {
            frame = Some(Err(DeskError::invalid("屏幕墙画面尺寸不匹配")));
            return;
        }
        let mut bgra = vec![0; width * height * 4];
        nv12_to_bgra(picture.luma, picture.chroma, width, height, picture.color, &mut bgra);
        frame = Some(png_preview(&bgra, width, height, true));
    })?;
    frame.transpose()
}

#[test]
fn only_unambiguous_connectable_macs_offer_wall_approval() {
    let peer = |id: u128, platform: &str| {
        serde_json::from_value::<DirectoryDevice>(json!({
            "uuid":Uuid::from_u128(id),"nid":123456789,"name":"Fixture","platform":platform,"self":false,"lastSeen":1,"status":"connectable"
        }))
        .unwrap()
    };
    let mut snapshot = Snapshot::default();
    snapshot.devices.push(peer(1, "macos"));
    assert!(devices(&snapshot)[0].enabled);
    snapshot.devices.push(peer(2, "windows"));
    assert!(devices(&snapshot).iter().all(|device| !device.enabled));
    snapshot.devices.remove(0);
    assert!(!devices(&snapshot)[0].enabled);
    snapshot.devices[0].local = true;
    assert!(devices(&snapshot).is_empty());
}
