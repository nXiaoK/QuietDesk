use super::records::{Device, Remember};
use super::*;
use quietdesk_core::{PairingKey, account::DeviceId, invitation::ConnectionInvitation};
use quietdesk_desktop_native::applications::Mode;
use rpc::{DialKind, DiscoveryStep, LaunchMode, Operation, PathChoice};
use std::io::Read;
use std::net::{IpAddr, SocketAddr};
use std::process::{Command, Stdio};
use std::sync::mpsc::{Receiver, TryRecvError, channel};

fn parse_entry(line: &str) -> Option<rpc::Nearby> {
    let mut fields = line.split(';');
    if fields.next()? != "=" {
        return None;
    }
    let _adapter = fields.next()?;
    let _family = fields.next()?;
    let label = fields.next()?.replace("\\032", " ");
    if fields.next()? != "_quietdesk._tcp" || fields.next()? != "local" {
        return None;
    }
    let _host = fields.next()?;
    let address = fields.next()?.parse::<IpAddr>().ok()?;
    if address.is_unspecified() || address.is_loopback() || address.is_multicast() {
        return None;
    }
    let port = fields.next()?.parse::<u16>().ok().filter(|v| *v > 0)?;
    let endpoint = SocketAddr::new(address, port).to_string();
    Some(rpc::Nearby {
        id: endpoint.clone(),
        name: quietdesk_core::messages::device_display_name(&label),
        endpoint: Some(endpoint),
        saved: None,
    })
}

#[derive(Default)]
pub(super) struct Discovery {
    items: Vec<rpc::Nearby>,
    pending: Option<Receiver<Option<Vec<rpc::Nearby>>>>,
    failed: bool,
    probe: Option<Receiver<Option<String>>>,
    worker: Option<tokio::task::JoinHandle<()>>,
}

impl Discovery {
    pub fn cancel_probe(&mut self) {
        if let Some(worker) = self.worker.take() {
            worker.abort();
        }
        self.probe = None;
    }

    fn start(&mut self) -> Result<(), Failure> {
        if self.pending.is_some() {
            return Err("busy".into());
        }
        let (tx, rx) = channel();
        std::thread::Builder::new()
            .name("workspace-bonjour".into())
            .spawn(move || {
                let scan = || -> Option<Vec<rpc::Nearby>> {
                    let mut child = Command::new("/usr/bin/timeout")
                        .args([
                            "--kill-after=1",
                            "6",
                            "/usr/bin/avahi-browse",
                            "-prtk",
                            "_quietdesk._tcp",
                        ])
                        .stdin(Stdio::null())
                        .stdout(Stdio::piped())
                        .stderr(Stdio::null())
                        .spawn()
                        .ok()?;
                    let mut result = String::new();
                    let read = child
                        .stdout
                        .take()?
                        .take(256 * 1024)
                        .read_to_string(&mut result);
                    if !child.wait().ok()?.success() || read.is_err() {
                        return None;
                    }
                    let mut seen = std::collections::HashSet::new();
                    Some(
                        result
                            .lines()
                            .filter_map(parse_entry)
                            .filter(|peer| seen.insert(peer.id.clone()))
                            .take(64)
                            .collect(),
                    )
                };
                let _ = tx.send(scan());
            })
            .map_err(|_| "failed")?;
        self.failed = false;
        self.pending = Some(rx);
        Ok(())
    }

    pub fn poll(&mut self) -> bool {
        let Some(rx) = &self.pending else {
            return false;
        };
        let reply = match rx.try_recv() {
            Err(TryRecvError::Empty) => return false,
            result => result.ok().flatten(),
        };
        self.pending = None;
        self.failed = reply.is_none();
        self.items = reply.unwrap_or_default();
        true
    }
}

pub(super) fn direct(input: &rpc::Dial, en: bool) -> Result<ConnectionInvitation, Failure> {
    let error = || {
        Failure::field(
            "target",
            if en {
                "Enter a valid address or invitation."
            } else {
                "请输入有效地址或邀请链接。"
            },
        )
    };
    if input.path != PathChoice::Direct || input.device.is_some() || input.node.is_some() {
        return Err(error());
    }
    match input.kind {
        DialKind::Invitation if input.secret.is_empty() => {
            ConnectionInvitation::parse(&input.target).ok_or_else(error)
        }
        DialKind::Address => {
            let key = PairingKey::parse(&input.secret).map_err(|_| {
                Failure::field(
                    "secret",
                    if en {
                        "Enter a valid pairing code."
                    } else {
                        "请填写有效配对码。"
                    },
                )
            })?;
            ConnectionInvitation::new(input.target.trim(), input.port, &key).map_err(|_| error())
        }
        _ => Err(error()),
    }
}

impl Desk {
    pub fn identity(&self, id: Uuid) -> String {
        format!("a:{}:{id}", self.epoch)
    }
    pub fn display_name(&self, id: Uuid, p: &Value) -> String {
        let alias = clean(&self.book.value(id)["alias"]);
        if alias.is_empty() {
            clean(&p["name"])
        } else {
            alias
        }
    }
    pub fn devices(&self) -> Vec<wire::Device> {
        self.account
            .peers()
            .filter_map(|p| {
                let id = peer_id(p)?;
                let book = self.book.value(id);
                let mut keywords =
                    vec![clean(&p["model"]), p["nid"].to_string(), clean(&p["name"])];
                keywords.extend(
                    book["tags"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .take(16)
                        .map(clean),
                );
                Some(wire::Device {
                    id: self.identity(id),
                    name: self.display_name(id, p),
                    endpoint: device_id(p).map(|s| format!("ID {s}")).unwrap_or_default(),
                    platform: Some(clean(&p["platform"])),
                    source: wire::Source::Account,
                    online: p["online"]
                        .as_bool()
                        .map(|online| online && p["status"] != "offline"),
                    favorite: book["pinned"] == true,
                    connectable: can_connect(p),
                    files: can_connect(p),
                    keywords,
                })
            })
            .chain(self.records.devices())
            .collect()
    }
    pub fn launcher(&self) -> rpc::Launcher {
        let scan = &self.discovery;
        rpc::Launcher {
            requested: None,
            view_only: self.prefs.watch,
            applications: true,
            app_only: false,
            direct_tools: true,
            routes: self
                .relays
                .available()
                .iter()
                .filter(|_| self.account.context.owner.is_some())
                .map(|n| rpc::OptionName {
                    id: n.id.clone(),
                    name: n.name.clone(),
                })
                .collect(),
            handoff: vec![],
            binding: self
                .account
                .context
                .owner
                .as_ref()
                .map(|_| self.scope.clone()),
            lan: rpc::LanState {
                items: scan
                    .items
                    .iter()
                    .cloned()
                    .map(|mut row| {
                        row.saved = self
                            .records
                            .devices()
                            .find(|d| Some(d.endpoint.as_str()) == row.endpoint.as_deref())
                            .map(|d| d.id);
                        row
                    })
                    .collect(),
                adapters: self.networks.choices(),
                selected: None,
                busy: scan.pending.is_some(),
                resolved: None,
                version: None,
                status: scan.failed.then(|| {
                    self.t(
                        "无法使用局域网发现，请检查 Avahi 服务。",
                        "Check the Avahi service for LAN discovery.",
                    )
                    .into()
                }),
            },
        }
    }
    pub fn card(&self, id: &str) -> Option<rpc::DeviceCard> {
        let device = self.devices().into_iter().find(|d| d.id == id)?;
        let peer = self
            .account
            .peers()
            .find(|p| peer_id(p).is_some_and(|v| self.identity(v) == id));
        let key = self.device_key(id)?;
        let saved = self.records.get(id).is_some();
        let recent = self.records.recent(&key);
        Some(rpc::DeviceCard {
            name: device.name,
            endpoint: device.endpoint,
            status: device.platform,
            last_seen: peer
                .and_then(|p| p["lastSeen"].as_i64())
                .or_else(|| recent.first().map(|v| v.time)),
            can_connect: device.connectable,
            files: device.files,
            route: None,
            quality: None,
            thumbnail: if self.focused
                && self.page == Page::Devices
                && self.selected.as_deref() == Some(id)
            {
                self.viewers
                    .iter()
                    .rev()
                    .find(|v| v.key.as_ref() == Some(&key))
                    .and_then(Viewer::preview)
            } else {
                None
            },
            recent,
            saved,
            favorite: device.favorite,
            mapping: device.connectable && device.files,
            benchmark: device.connectable && device.files,
            needs_code: saved,
            view_only: self.prefs.watch,
            applications: true,
            app_only: false,
            order: self.records.order(id),
            routes: vec![],
            probing: false,
            wake: device.files.then(|| self.wake_state(&key)),
            book: peer
                .and_then(peer_id)
                .and_then(|uuid| self.book.card(uuid, self.prefs.english())),
        })
    }

    pub fn start_viewer(
        &mut self,
        target: Endpoint,
        watch: Mode,
        title: String,
        record: Option<Remember>,
    ) -> Result<(), Failure> {
        if self.viewers.len() >= 32 {
            return Err("busy".into());
        }
        let launch = Launch {
            proxies: proxy::child(),
            target,
            view_only: watch.view_only,
            application_only: watch.application_only,
            english: self.prefs.english(),
            auto_reconnect: self.prefs.retry,
            quality: Some(self.prefs.viewer_quality()),
        };
        let sink = self
            .history
            .sink(self.account.context.owner.clone(), record.is_some());
        let saved = self.relays.saved_local_target(&launch.target);
        let viewer = Viewer::open(
            self.account.context.clone(),
            launch,
            title,
            record,
            sink,
            saved,
        )
        .map_err(|_| Failure::reason(self.t("无法启动远程会话", "Unable to open a session.")))?;
        self.viewers.push(viewer);
        Ok(())
    }

    pub fn connect(&mut self, id: &str, watch: bool) -> Result<(), Failure> {
        self.connect_record(id, watch.into(), true)
    }
    fn connect_record(&mut self, id: &str, watch: Mode, remember: bool) -> Result<(), Failure> {
        if self.records.get(id).is_some() {
            return self.connect_saved(id, "", watch);
        }
        let record = self
            .device_key(id)
            .filter(|_| remember)
            .map(Remember::Existing);
        let (id, name) = self
            .account
            .peers()
            .find_map(|p| {
                let uuid = peer_id(p)?;
                (self.identity(uuid) == id && can_connect(p)).then(|| (uuid, clean(&p["name"])))
            })
            .ok_or("stale")?;
        self.start_viewer(Endpoint::Account { id }, watch, name, record)
    }
    fn connect_saved(&mut self, id: &str, secret: &str, watch: Mode) -> Result<(), Failure> {
        let saved = self.records.get(id).ok_or("stale")?;
        if let Some(remote) = saved.remote.clone() {
            if remote.trusted.is_none() && secret.is_empty() && self.selected.as_deref() != Some(id)
            {
                self.open(Page::Devices);
                self.selected = Some(id.to_owned());
                self.message = Some(
                    self.t(
                        "请输入验证码或固定密码。",
                        "Enter a temporary code or permanent password.",
                    )
                    .into(),
                );
                return Ok(());
            }
            return self.connect_id(remote.nid, secret.into(), watch, true, Some(id.to_owned()));
        }
        let invite = saved.target(secret, self.prefs.english())?;
        let record = secret
            .trim()
            .is_empty()
            .then(|| Remember::Existing(Device::Local(id.to_owned())));
        self.start_viewer(
            Endpoint::Paired {
                host: invite.address,
                port: invite.port,
                code: invite.code,
            },
            watch,
            saved.name.clone(),
            record,
        )
    }

    fn connect_id(
        &mut self,
        nid: DeviceId,
        secret: String,
        watch: Mode,
        remember: bool,
        saved: Option<String>,
    ) -> Result<(), Failure> {
        let owner = self.account.context.owner.as_ref().ok_or("stale")?;
        if device_id(&self.account.state["device"]) == Some(nid.grouped()) {
            return Err(Failure::field(
                "target",
                self.t("不能连接本机 ID。", "This is your own device ID."),
            ));
        }
        let matches: Vec<_> = self
            .records
            .items()
            .filter(|r| {
                r.remote
                    .as_ref()
                    .is_some_and(|v| v.nid == nid && &v.member == owner)
                    && saved.as_ref().is_none_or(|id| *id == r.id)
            })
            .collect();
        let known = match matches.as_slice() {
            [record] => Some(*record),
            _ if saved.is_some() => return Err("stale".into()),
            _ => None,
        };
        let record = known.and_then(|r| r.remote.as_ref());
        let auth = crate::desktop::identity::Identity {
            nid,
            trusted: record
                .filter(|_| secret.is_empty())
                .and_then(|r| r.trusted.clone()),
            expected: record.map(|r| r.host),
            secret,
        };
        auth.validate().map_err(|_| {
            Failure::field(
                "secret",
                self.t(
                    "请输入有效的验证码或固定密码。",
                    "Enter a temporary code or permanent password.",
                ),
            )
        })?;
        let pending = remember.then(|| Remember::Cross(known.map(|r| r.id.clone()), None));
        let name = known.map_or_else(|| format!("ID {}", nid.grouped()), |r| r.name.clone());
        self.start_viewer(Endpoint::Identity(Box::new(auth)), watch, name, pending)
    }
    pub fn device_action(&mut self, op: Operation) -> Result<(), Failure> {
        let id = self.selected.clone().ok_or("stale")?;
        match op {
            Operation::EditBook(input) => {
                let Device::Member(_, uuid) = self.device_key(&id).ok_or("stale")? else {
                    return Err("stale".into());
                };
                self.book.edit(
                    &self.account.context,
                    Some(uuid),
                    input,
                    self.prefs.english(),
                )
            }
            Operation::DeviceAction(input) if input.task == rpc::DeviceTask::Benchmark => {
                self.measure_device(&id)
            }
            Operation::SaveWake(value) => self.save_wake(&id, Some(value)),
            Operation::DeviceAction(input) if input.task == rpc::DeviceTask::ClearWake => {
                self.save_wake(&id, None)
            }
            Operation::DeviceAction(input) if input.task == rpc::DeviceTask::Wake => {
                let key = self.device_key(&id).ok_or("stale")?;
                self.wake(self.records.wake(&key).ok_or("stale")?)
            }
            Operation::DeviceAction(ref input) if input.task == rpc::DeviceTask::Forget => {
                self.records.edit(&id, op, self.prefs.english())?;
                self.open(Page::NewConnection);
                Ok(())
            }
            Operation::SetFavorite(_)
            | Operation::RenameDevice(_)
            | Operation::ReorderDevice(_) => {
                self.records.edit(&id, op, self.prefs.english()).map(|_| ())
            }
            Operation::DeviceAction(input)
                if input.task == rpc::DeviceTask::Files
                    && input.secret.as_ref().is_some_and(|s| !s.trim().is_empty()) =>
            {
                let saved = self.records.get(&id).ok_or("stale")?;
                self.browse_files(tools::Peer::paired(saved.target(
                    input.secret.as_deref().unwrap_or_default(),
                    self.prefs.english(),
                )?))
            }
            Operation::DeviceAction(input) if input.task == rpc::DeviceTask::Files => {
                self.peer_files(&id)
            }
            Operation::DeviceAction(input) if input.task == rpc::DeviceTask::Mapping => {
                let peer = self
                    .tool_peers()
                    .into_iter()
                    .find(|p| p.id == id)
                    .ok_or("stale")?;
                self.open(Page::Mappings);
                self.mappings.select(peer);
                Ok(())
            }
            Operation::DeviceAction(input)
                if input.task == rpc::DeviceTask::Connect && input.node.is_none() =>
            {
                let watch = Mode {
                    view_only: input.view_only.unwrap_or(self.prefs.watch),
                    application_only: input.application_only == Some(true),
                };
                if self.records.get(&id).is_some() {
                    return self.connect_saved(
                        &id,
                        input.secret.as_deref().unwrap_or_default(),
                        watch,
                    );
                }
                self.connect_record(&id, watch, true)
            }
            _ => Err("stale".into()),
        }
    }

    pub fn poll_probe(&mut self) -> bool {
        let Some(probe) = &self.discovery.probe else {
            return false;
        };
        let reply = match probe.try_recv() {
            Err(TryRecvError::Empty) => return false,
            other => other.ok().flatten(),
        };
        self.discovery.probe = None;
        if let Some(hello) = reply {
            self.message = Some(format!(
                "{} · {hello}",
                self.t("配对验证通过", "Pairing verified")
            ));
        } else {
            self.message = None;
            self.warning = Some(
                self.t(
                    "配对未通过，请检查地址、配对码和对方批准状态。",
                    "Check the address, pairing code and remote approval.",
                )
                .into(),
            );
        }
        true
    }

    fn test_pairing(&mut self, input: rpc::Dial) -> Result<(), Failure> {
        if self.discovery.probe.is_some() {
            return Err("busy".into());
        }
        let invite = direct(&input, self.prefs.english())?;
        let key = PairingKey::parse(&invite.code).map_err(|_| "stale")?;
        let (tx, rx) = channel();
        let worker = tokio::task::spawn_local(async move {
            let verify = async {
                if input.application_only {
                    let (_, message) = quietdesk_desktop_native::applications::direct(
                        &invite.address,
                        invite.port,
                        &key,
                    )
                    .await
                    .ok()?;
                    let host: quietdesk_core::messages::Hello = message.read_json().ok()?;
                    return Some(quietdesk_core::messages::device_display_name(&host.name));
                }
                let mut stream =
                    quietdesk_core::tls::dial_device(&invite.address, invite.port, &key, None)
                        .await
                        .ok()?;
                let hello: quietdesk_core::messages::Hello =
                    quietdesk_core::viewer::read_initial_hello(&mut stream)
                        .await
                        .ok()?
                        .read_json()
                        .ok()?;
                Some(format!(
                    "{} · {} × {}",
                    quietdesk_core::messages::device_display_name(&hello.name),
                    hello.width,
                    hello.height
                ))
            };
            let _ = tx.send(
                tokio::time::timeout(Duration::from_secs(45), verify)
                    .await
                    .ok()
                    .flatten(),
            );
        });
        self.message = Some(
            self.t(
                "正在验证配对，请在对端批准连接。",
                "Testing pairing. Approve on the remote device.",
            )
            .into(),
        );
        self.discovery.worker = Some(worker);
        self.discovery.probe = Some(rx);
        Ok(())
    }

    pub fn launch(&mut self, op: Operation) -> Result<(), Failure> {
        match op {
            Operation::Dial(input) if input.path == PathChoice::Relay => self.launch_node(input),
            Operation::Dial(input)
                if input.mode == LaunchMode::Files && !input.application_only =>
            {
                let peer = tools::Peer::paired(direct(&input, self.prefs.english())?);
                self.browse_files(peer)
            }
            Operation::Dial(input)
                if input.mode == LaunchMode::Mapping && !input.application_only =>
            {
                let peer = tools::Peer::paired(direct(&input, self.prefs.english())?);
                self.open(Page::Mappings);
                self.mappings.select(peer);
                Ok(())
            }
            Operation::TestPairing(input) if input.mode == LaunchMode::Desktop => {
                self.test_pairing(input)
            }
            Operation::WakeNearby(packet) => self.wake(rpc::WakeData {
                adapter: Some(packet.adapter),
                mac: packet.mac,
                broadcast: String::new(),
                port: 9,
            }),
            Operation::Discover(scan) => match scan.step {
                DiscoveryStep::Refresh => {
                    self.networks.update(true);
                    Ok(())
                }
                DiscoveryStep::Start => self.discovery.start(),
                DiscoveryStep::Stop => {
                    self.discovery.pending = None;
                    Ok(())
                }
                _ => Err("stale".into()),
            },
            Operation::Dial(input) if input.mode == LaunchMode::Desktop => {
                let mode = Mode {
                    view_only: input.view_only,
                    application_only: input.application_only,
                };
                if input.kind == DialKind::DeviceId {
                    if input.path != PathChoice::Automatic
                        || self.account.context.owner.is_none()
                        || input.binding.as_ref() != Some(&self.scope)
                    {
                        return Err("stale".into());
                    }
                    let id = DeviceId::parse(&input.target).map_err(|_| {
                        Failure::field(
                            "target",
                            self.t("请输入 9 位设备 ID。", "Enter a nine-digit device ID."),
                        )
                    })?;
                    let mut matching = self
                        .account
                        .peers()
                        .filter(|p| device_id(p) == Some(id.grouped()))
                        .filter_map(peer_id);
                    let same = matching.next();
                    if matching.next().is_some() {
                        return Err(Failure::field(
                            "target",
                            self.t(
                                "设备 ID 不唯一，请刷新设备列表。",
                                "Ambiguous device ID. Refresh the device list.",
                            ),
                        ));
                    }
                    drop(matching);
                    if let Some(uuid) = same {
                        return self.connect_record(&self.identity(uuid), mode, input.remember);
                    }
                    return self.connect_id(id, input.secret, mode, input.remember, None);
                }
                let invite = direct(&input, self.prefs.english())?;
                let title = format!("{}:{}", invite.address, invite.port);
                if input.remember && self.records.blocked {
                    return Err(Failure::reason(self.t(
                        "本机记录无法读取，已保留原文件。",
                        "Local records cannot be read. The original file is preserved.",
                    )));
                }
                let record = input.remember.then(|| Remember::New(invite.clone()));
                self.start_viewer(
                    Endpoint::Paired {
                        host: invite.address,
                        port: invite.port,
                        code: invite.code,
                    },
                    mode,
                    title,
                    record,
                )
            }
            _ => Err("stale".into()),
        }
    }
}

#[test]
fn discovery_accepts_only_resolved_quietdesk_instances() {
    let item = r"=;eth0;IPv4;Office\032Mac;_quietdesk._tcp;local;office.local;192.0.2.5;5908;";
    let found = parse_entry(item).unwrap();
    assert_eq!(found.name, "Office Mac");
    assert_eq!(found.endpoint.as_deref(), Some("192.0.2.5:5908"));
    for bad in [
        item.replace("_quietdesk", "_ssh"),
        item.replace("5908", "0"),
        item.replace("192.0.2.5", "127.0.0.1"),
    ] {
        assert!(parse_entry(&bad).is_none());
    }
}
