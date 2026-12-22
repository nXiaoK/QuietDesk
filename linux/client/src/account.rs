use crate::{Result, version};
use quietdesk_core::account::{AccountBridge, AccountBridgeError};
use serde::Deserialize;
use serde_json::{Value, json};
use std::env;
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::Mutex;

pub struct Bridge {
    channel: Mutex<Channel>,
    _state_lock: File,
    directory: PathBuf,
}

struct Channel {
    child: Child,
    writer: Option<ChildStdin>,
    reader: BufReader<ChildStdout>,
    next_id: u64,
}

#[derive(Deserialize)]
struct Reply {
    id: u64,
    result: Option<Value>,
    error: Option<AccountBridgeError>,
}

impl Channel {
    fn exchange(&mut self, op: &str, params: Value) -> Result<Reply> {
        let id = self.next_id;
        self.next_id += 1;
        let writer = self.writer.as_mut().expect("account channel is open");
        let mut frame = serde_json::to_vec(&json!({ "id": id, "op": op, "params": params }))?;
        frame.push(b'\n');
        writer.write_all(&frame)?;

        let mut response = Vec::new();
        self.reader
            .by_ref()
            .take(8 * 1024 * 1024)
            .read_until(b'\n', &mut response)?;
        if response.last() != Some(&b'\n') {
            return Err("账号辅助进程已关闭通道或其响应过大".into());
        }
        let reply: Reply = serde_json::from_slice(&response)?;
        if reply.id != id {
            return Err("账号辅助进程返回的响应 ID 不匹配".into());
        }
        Ok(reply)
    }
}

impl Drop for Channel {
    fn drop(&mut self) {
        drop(self.writer.take());
        let _ = self.child.wait();
    }
}

impl Bridge {
    pub fn open() -> Result<Self> {
        Self::open_at(state_directory()?, "QuietDesk Linux", &[])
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
        let mut child = Command::new(&helper)
            .arg("--account")
            .arg("--state-dir")
            .arg(dir.join("kernel"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .map_err(|error| format!("无法启动账号辅助进程 {}：{error}", helper.display()))?;
        let channel = Channel {
            writer: child.stdin.take(),
            reader: BufReader::new(child.stdout.take().expect("account helper stdout is piped")),
            child,
            next_id: 1,
        };
        let bridge = Self {
            channel: Mutex::new(channel),
            _state_lock: lock,
            directory: dir,
        };
        bridge.request(
            "account.start",
            json!({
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
        Ok(bridge)
    }
}

impl AccountBridge for Bridge {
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
            .channel
            .lock()
            .map_err(|error| transport(error.to_string()))?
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

fn state_directory() -> Result<PathBuf> {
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
