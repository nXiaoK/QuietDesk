use crate::{Result, version};
use quietdesk_core::account::{AccountBridge, AccountBridgeError};
mod channel;
pub(crate) use channel::Channel;
use serde_json::{Value, json};
use std::env;
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};

pub struct Bridge {
    channel: Channel,
    // Drop the writer before waiting for the helper to persist its state.
    _helper: Helper,
    _state_lock: File,
    directory: PathBuf,
}

struct Helper(Child);

impl Drop for Helper {
    fn drop(&mut self) {
        let _ = self.0.wait();
    }
}

impl Bridge {
    pub fn open() -> Result<Self> {
        #[cfg(feature = "desktop")]
        let caps: &[&str] = &["host", "viewer", "qdax1", "scope-full1"];
        #[cfg(not(feature = "desktop"))]
        let caps: &[&str] = &[];
        Self::open_at(state_directory()?, "QuietDesk Linux", caps)
    }

    // A non-secret hint avoids starting a signed-in account helper during a
    // manual LAN session by default. It cannot authorize any collection.
    pub fn set_reporting_hint(&self, enabled: bool) -> Result<()> {
        let path = self.directory.join("connection-reports.enabled");
        if enabled {
            if !path.is_file() {
                OpenOptions::new()
                    .create_new(true)
                    .write(true)
                    .mode(0o600)
                    .open(path)?;
            }
        } else if let Err(error) = fs::remove_file(path)
            && error.kind() != io::ErrorKind::NotFound
        {
            return Err(error.into());
        }
        Ok(())
    }

    #[cfg(feature = "desktop")]
    pub fn for_manual_report() -> Option<Self> {
        let dir = state_directory().ok()?;
        (dir.join("connection-reports.enabled").is_file()
            && dir.join("kernel").is_dir()
            && dir.join("account.key").is_file())
        .then(|| Self::open_at(dir, "QuietDesk Linux", &[]).ok())
        .flatten()
    }

    /// Opens the account kept in `dir`, which only one process can use at a time.
    pub fn open_at(dir: PathBuf, name: &str, caps: &[&str]) -> Result<Self> {
        Self::launch(dir, name, caps, false)
    }

    #[cfg(test)]
    pub fn open_fixture(dir: PathBuf, name: &str, caps: &[&str]) -> Result<Self> {
        Self::launch(dir, name, caps, true)
    }

    fn launch(dir: PathBuf, name: &str, caps: &[&str], fixture: bool) -> Result<Self> {
        DirBuilder::new().recursive(true).mode(0o700).create(&dir)?;
        let metadata = fs::symlink_metadata(&dir)?;
        if !metadata.is_dir() || metadata.permissions().mode() & 0o077 != 0 {
            return Err(format!("账号状态目录必须为私有目录（0700）：{}", dir.display()).into());
        }

        let lock = File::open(&dir)?;
        lock.try_lock().map_err(|error| {
            format!("无法锁定账号状态（请关闭其他 QuietDesk 账号相关操作）：{error}")
        })?;
        let key = storage_key(&dir)?;

        let exe = env::current_exe()?;
        let helper = exe
            .parent()
            .ok_or("没有找到可执行文件所在目录")?
            .join("../lib/quietdesk/quietdesk-account-bridge");
        let mut command = Command::new(&helper);
        command.arg("--account");
        #[cfg(test)]
        if fixture {
            command.arg("--test-loopback");
        }
        let mut child = command
            .arg("--state-dir")
            .arg(dir.join("kernel"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .map_err(|error| format!("无法启动账号辅助进程 {}：{error}", helper.display()))?;
        let channel = Channel::open(
            child.stdin.take().expect("account helper stdin is piped"),
            child.stdout.take().expect("account helper stdout is piped"),
        );
        let helper = Helper(child);
        let bridge = Self {
            channel: channel?,
            _helper: helper,
            _state_lock: lock,
            directory: dir,
        };
        bridge.request(
            "account.start",
            json!({
                "outboundProxy":quietdesk_core::outbound_proxy::account_startup()?,
                "storageKey": openssl::base64::encode_block(&key),
                "foreground": true,
                "device": {
                    "name": name,
                    "model": env::consts::ARCH,
                    "platform": "linux",
                    "appVersion": version().version,
                    "osVersion": "",
                    "caps": caps,
                },
            }),
        )?;
        if !fixture {
            let state = bridge.request("account.state", json!({}))?;
            if !state["server"]["url"]
                .as_str()
                .is_some_and(quietdesk_core::account::official_origin)
            {
                return Err("账号来源无效，请更新账号辅助程序".into());
            }
            if state["notices"].as_array().is_some_and(|notices| {
                notices
                    .iter()
                    .any(|notice| notice["type"] == "officialAccountRequired")
            }) && state["phase"] == "loggedOut"
            {
                eprintln!(
                    "新版仅支持 QuietDesk 官方账号。已在本机隔离并保留旧账号资料，请重新登录。原设备 ID、账本与节点归属不会自动迁移。"
                );
                bridge.set_reporting_hint(false)?;
            }
        }
        Ok(bridge)
    }
}

impl AccountBridge for Bridge {
    fn request(
        &self,
        operation: &str,
        params: Value,
    ) -> std::result::Result<Value, AccountBridgeError> {
        self.channel.request(operation, params)
    }
}

impl AccountBridge for Channel {
    fn request(
        &self,
        operation: &str,
        params: Value,
    ) -> std::result::Result<Value, AccountBridgeError> {
        let transport = |message: String| AccountBridgeError {
            code: "bridge_transport".into(),
            message,
        };
        let reply = self
            .exchange(operation, params)
            .map_err(|error| transport(error.to_string()))?;
        if let Some(error) = reply.error {
            return Err(error);
        }
        reply
            .result
            .ok_or_else(|| transport("账号辅助进程的响应缺少结果".into()))
    }
}

pub(crate) fn state_directory() -> Result<PathBuf> {
    if let Some(state) = env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
    {
        return Ok(state.join("quietdesk"));
    }
    let home = env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .ok_or("请设置 HOME 或绝对路径的 XDG_STATE_HOME 以保存账号状态")?;
    Ok(home.join(".local/state/quietdesk"))
}

fn storage_key(dir: &Path) -> Result<[u8; 32]> {
    let path = dir.join("account.key");
    let mut key = [0; 32];
    match fs::symlink_metadata(&path) {
        Ok(metadata) => {
            if !metadata.is_file()
                || metadata.permissions().mode() & 0o077 != 0
                || metadata.len() != 32
            {
                return Err("账号存储密钥必须是 32 字节的私有文件".into());
            }
            File::open(path)?.read_exact(&mut key)?;
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            if dir.join("kernel").exists() {
                return Err("找不到现有账号状态的存储密钥".into());
            }
            openssl::rand::rand_bytes(&mut key)?;
            let temporary = dir.join("account.key.tmp");
            let mut file = OpenOptions::new()
                .create(true)
                .truncate(true)
                .write(true)
                .mode(0o600)
                .open(&temporary)?;
            file.write_all(&key)?;
            file.sync_all()?;
            fs::rename(temporary, path)?;
            File::open(dir)?.sync_all()?;
        }
        Err(error) => return Err(error.into()),
    }
    Ok(key)
}
