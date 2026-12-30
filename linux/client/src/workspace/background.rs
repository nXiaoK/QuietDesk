//! Optional Linux login entry, LAN advertisement and logind idle inhibitor.
//! Every runtime resource is owned by this sharing cycle.
use super::*;
use std::net::SocketAddr;
use std::os::fd::{FromRawFd, OwnedFd};
use std::process::{Child, Command, Stdio};
use tokio::sync::oneshot;
mod startup;
use startup::Login;

unsafe extern "C" {
    fn qd_idle_inhibitor() -> i32;
}
fn external_power(root: &std::path::Path) -> bool {
    let Ok(files) = root.read_dir() else {
        return false;
    };
    let mut battery = false;
    for device in files.flatten() {
        let value = |name: &str| {
            fs::read_to_string(device.path().join(name))
                .unwrap_or_default()
                .trim()
                .to_owned()
        };
        if value("scope") == "Device" {
            continue;
        }
        match value("type").as_str() {
            "Battery" => battery = true,
            "Mains" | "USB" | "USB_C" | "USB_PD" | "Wireless" if value("online") == "1" => {
                return true;
            }
            _ => {}
        }
    }
    !battery
}
struct Advertiser(Child);
impl Drop for Advertiser {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[derive(Default)]
pub(super) struct Background {
    pub auto_start: bool,
    pub minimize_once: bool,
    login: Login,
    next: Option<Instant>,
    last: Option<(SocketAddr, bool, bool)>,
    inhibited: Option<OwnedFd>,
    requesting: Option<oneshot::Receiver<Option<OwnedFd>>>,
    publisher: Option<Advertiser>,
    network_issue: bool,
    power_issue: bool,
}
impl Background {
    fn clear(&mut self) {
        self.inhibited = None;
        self.requesting = None;
        self.publisher = None;
        self.network_issue = false;
        self.power_issue = false;
        self.last = None;
        self.next = None;
    }
    fn refresh(&mut self, bind: Option<SocketAddr>, prefs: &Preferences, name: &str) {
        let Some(bind) = bind else {
            self.clear();
            return;
        };
        let key = (bind, prefs.bonjour, prefs.prevent_sleep);
        if self.last != Some(key) {
            self.clear();
            self.last = Some(key);
        }
        if let Some(rx) = &mut self.requesting {
            match rx.try_recv() {
                Err(oneshot::error::TryRecvError::Empty) => {}
                result => {
                    self.inhibited = result.ok().flatten();
                    self.power_issue = self.inhibited.is_none();
                    self.requesting = None;
                }
            }
        }
        if self.next.is_some_and(|next| next > Instant::now()) {
            return;
        }
        self.next = Some(Instant::now() + Duration::from_secs(4));
        if prefs.bonjour && bind.ip().is_unspecified() {
            if self
                .publisher
                .as_mut()
                .is_some_and(|p| !matches!(p.0.try_wait(), Ok(None)))
            {
                self.network_issue = true;
                self.publisher = None;
            }
            if self.publisher.is_none() {
                let label = format!("QuietDesk · {}", name.chars().take(46).collect::<String>());
                let mut end = 63.min(label.len());
                while !label.is_char_boundary(end) {
                    end -= 1;
                }
                let child = Command::new("/usr/bin/avahi-publish-service")
                    .args([
                        &label[..end],
                        "_quietdesk._tcp",
                        &bind.port().to_string(),
                        "v=1",
                    ])
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .spawn();
                self.publisher = child.ok().map(Advertiser);
                self.network_issue |= self.publisher.is_none();
            } else {
                self.network_issue = false;
            }
        }
        if prefs.prevent_sleep && external_power(std::path::Path::new("/sys/class/power_supply")) {
            if self.inhibited.is_none() && self.requesting.is_none() {
                let (tx, rx) = oneshot::channel();
                self.requesting = Some(rx);
                tokio::task::spawn_blocking(move || {
                    let fd = unsafe { qd_idle_inhibitor() };
                    let _ = tx.send((fd >= 0).then(|| unsafe { OwnedFd::from_raw_fd(fd) }));
                });
            }
        } else {
            self.requesting = None;
            self.inhibited = None;
            self.power_issue = false;
        }
    }
}

impl Desk {
    pub fn check_login(&mut self) {
        self.background.login = Login::current();
    }
    pub fn tick_background(&mut self) {
        if self.background.auto_start && !self.account.waiting {
            self.background.auto_start = false;
            if self.prefs.auto_share && !self.host.live.read().running() {
                let _ = self.start_sharing();
            }
        }
        let live = self.host.live.read();
        self.background.refresh(
            live.active().then_some(live.bind),
            &self.prefs,
            &self.computer,
        );
    }
    pub fn background_view(&self) -> (rpc::BackgroundPrefs, bool, String) {
        let background = &self.background;
        let mut hints = vec![self.t(
            "自动共享仍要求逐次批准来访。仅在共享期间保持唤醒。",
            "Each visit needs approval. Idle sleep prevention runs only while sharing.",
        )];
        if background.login == Login::External {
            hints.push(self.t("登录启动需安装正式软件包，已有的外部登录配置不会被覆盖。","Launch at login requires the installed package. Existing external entries are preserved."));
        }
        if self.prefs.bonjour && !self.host.live.read().bind.ip().is_unspecified() {
            hints.push(self.t(
                "监听全部接口时才会发布局域网服务。",
                "LAN discovery is published only when listening on all interfaces.",
            ));
        }
        if background.network_issue {
            hints.push(self.t(
                "无法发布局域网服务，请检查 Avahi。",
                "Cannot advertise on the LAN. Check Avahi.",
            ));
        }
        if background.power_issue {
            hints.push(self.t(
                "系统未允许阻止空闲睡眠。",
                "Idle sleep prevention is unavailable.",
            ));
        }
        (
            rpc::BackgroundPrefs {
                login: background.login == Login::Enabled,
                auto_share: self.prefs.auto_share,
                prevent_sleep: self.prefs.prevent_sleep,
                minimize: Some(self.prefs.minimize),
                bonjour: Some(self.prefs.bonjour),
                lock: None,
            },
            background.login != Login::External,
            hints.join(" "),
        )
    }
    pub fn save_background(&mut self, input: rpc::BackgroundPrefs) -> Result<(), Failure> {
        if input.lock.is_some() || !self.focused || self.host.live.read().serving() {
            return Err("busy".into());
        }
        let mut prefs = self.prefs.clone();
        prefs.auto_share = input.auto_share;
        prefs.prevent_sleep = input.prevent_sleep;
        prefs.minimize = input.minimize.ok_or("stale")?;
        prefs.bonjour = input.bonjour.ok_or("stale")?;
        let changed = input.login != (self.background.login == Login::Enabled);
        if changed {
            if self.background.login != Login::current() {
                self.check_login();
                return Err("stale".into());
            }
            Login::set(input.login).map_err(|_| {
                Failure::field(
                    "login",
                    self.t(
                        "无法修改当前用户的登录项。",
                        "Cannot update the current user's login item.",
                    ),
                )
            })?;
        }
        if let Err(error) = self.apply_preferences(prefs) {
            if changed {
                let _ = Login::set(!input.login);
            }
            self.check_login();
            return Err(error);
        }
        self.check_login();
        self.tick_background();
        Ok(())
    }
}

#[test]
fn battery_only_power_does_not_inhibit_idle_sleep() {
    let dir = std::env::temp_dir().join(token());
    fs::create_dir_all(dir.join("BAT0")).unwrap();
    fs::write(dir.join("BAT0/type"), "Battery\n").unwrap();
    assert!(!external_power(&dir));
    fs::create_dir_all(dir.join("AC")).unwrap();
    fs::write(dir.join("AC/type"), "Mains\n").unwrap();
    fs::write(dir.join("AC/online"), "1\n").unwrap();
    assert!(external_power(&dir));
    fs::write(dir.join("AC/online"), "0\n").unwrap();
    assert!(!external_power(&dir));
    fs::remove_dir_all(dir).unwrap();
}
