//! What the application remembers between runs, in `%APPDATA%\QuietDesk\settings.json`. Pairing codes
//! are stored encrypted for the current Windows account (DPAPI).

use super::account::Membership;
use super::util::failed;
use quietdesk_core::PairingKey;
use quietdesk_core::account::{AccountCredential, account_address, parse_account_address};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::keymap::{MacModifierMapping, PcModifierMapping};
use quietdesk_core::messages::StreamSettings;
pub use quietdesk_core::tailnet::{TailnetSource, parse_tailnet_address};
use quietdesk_core::tls::CredentialScope;
use serde::{Deserialize, Serialize};
use std::cell::RefCell;
use std::io::{self, Read, Write};
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use uuid::Uuid;
use windows::Win32::Foundation::{HLOCAL, LocalFree};
use windows::Win32::Security::Cryptography::{CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN, CryptProtectData, CryptUnprotectData};
use windows::Win32::Storage::FileSystem::{MOVEFILE_WRITE_THROUGH, MoveFileExW};
use windows::core::PCWSTR;

/// The most this PC encodes for a viewer: longest edge, frames per second, megabits per second.
pub const QUALITY_LIMITS: [(&str, StreamSettings); 3] = [
    ("流畅（1920 / 60 fps / 20 Mbps）", StreamSettings::new(1920, 60, 20)),
    ("均衡（2560 / 60 fps / 30 Mbps）", StreamSettings::new(2560, 60, 30)),
    ("高清（3840 / 60 fps / 50 Mbps）", StreamSettings::new(3840, 60, 50)),
];

/// What this PC asks a host for.
pub const VIEWER_QUALITIES: [(&str, StreamSettings); 4] = [
    ("省流（1280 / 30 fps / 3 Mbps）", StreamSettings::new(1280, 30, 3)),
    ("流畅（1920 / 30 fps / 8 Mbps）", StreamSettings::new(1920, 30, 8)),
    ("均衡（1920 / 60 fps / 12 Mbps）", StreamSettings::new(1920, 60, 12)),
    ("高清（2560 / 60 fps / 20 Mbps）", StreamSettings::new(2560, 60, 20)),
];

pub const SESSION_QUALITY_PRESETS: [(&str, StreamSettings, &str); 3] = [
    ("清晰办公（2560 / 30 fps / 12 Mbps）", StreamSettings::new(2560, 30, 12), "clearOffice"),
    ("高刷流畅（1920 / 目标 120 fps / 30 Mbps，Windows 解码上限 60 fps）", StreamSettings::new(1920, 120, 30), "highRefresh"),
    ("原画（原始分辨率 / 60 fps / 80 Mbps）", StreamSettings::new(StreamSettings::NATIVE_LONGEST_EDGE, 60, 80), "original"),
];

pub(super) const PROFESSIONAL_QUALITY: [(&str, quietdesk_core::viewer::VideoScenario); 3] = [
    ("办公细字", quietdesk_core::viewer::VideoScenario::ClearOffice),
    ("快速运动", quietdesk_core::viewer::VideoScenario::HighRefresh),
    ("设计渐变", quietdesk_core::viewer::VideoScenario::DesignGradient),
];

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Connection {
    pub address: String,
    #[serde(default, rename = "videoPresetID", skip_serializing_if = "Option::is_none")]
    pub video_preset_id: Option<String>,
    pub port: u16,
    pub name: String,
    #[serde(rename = "deviceID", default, skip_serializing_if = "Option::is_none")]
    pub device_id: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tailnet_source: Option<TailnetSource>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tailnet_control_url: Option<String>,
    /// The pairing code, protected for this account.
    pub code: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) id_trust: Option<SavedIdTrust>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) synced_relay: Option<super::account_synced_relay::Reference>,
}

#[derive(Clone, Deserialize, Serialize)]
pub(super) struct SavedIdTrust {
    member: Membership,
    peer: Uuid,
    credential: Uuid,
    protected_key: String,
}

impl std::fmt::Debug for SavedIdTrust {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SavedIdTrust").finish_non_exhaustive()
    }
}

impl SavedIdTrust {
    pub fn store(member: Membership, peer: Uuid, credential: &AccountCredential) -> Result<Self> {
        Ok(Self { member, peer, credential: credential.id, protected_key: protect(&credential.key.code())? })
    }

    pub fn matches(&self, member: &Membership, peer: Uuid) -> bool {
        member == &self.member && peer == self.peer
    }

    pub fn load(&self, member: &Membership, peer: Uuid) -> Option<AccountCredential> {
        if !self.matches(member, peer) {
            return None;
        }
        let key = PairingKey::parse(&unprotect(&self.protected_key)?).ok()?;
        Some(AccountCredential { id: self.credential, key, scope: CredentialScope::Desktop, exp: 0, persistent: true })
    }
}

impl Connection {
    pub(super) fn video_scenario(&self) -> Option<quietdesk_core::viewer::VideoScenario> {
        let id = self.video_preset_id.as_deref()?;
        PROFESSIONAL_QUALITY.iter().find_map(|&(_, scenario)| (scenario.id() == id).then_some(scenario))
    }

    pub(super) fn pairing_key(&self) -> Option<PairingKey> {
        PairingKey::parse(&unprotect(&self.code)?).ok()
    }

    pub fn endpoint_label(&self) -> String {
        self.synced_relay.as_ref().map_or_else(|| format!("{}:{}", self.address, self.port), |relay| relay.device.hyphenated().to_string())
    }

    pub fn route_label(&self) -> &'static str {
        if self.synced_relay.is_some() {
            return "账号自托管中继";
        }
        if parse_account_address(&self.address).is_ok_and(|device| device.is_some()) {
            return "账号设备";
        }
        match quietdesk_core::tailnet::embedded_host(&self.address) {
            Some((_, hint)) => self.tailnet_source.or(hint).map_or("Tailscale", TailnetSource::title),
            None => "地址直连",
        }
    }

    fn normalize_route(&mut self) -> bool {
        if let Ok(Some((ip, hint))) = parse_tailnet_address(&self.address) {
            self.address = format!("tailscale:{ip}");
            self.tailnet_source = self.tailnet_source.or(hint);
        } else if quietdesk_core::tailnet::embedded_host(&self.address).is_none() {
            self.tailnet_source = None;
        }
        if self.tailnet_source != Some(TailnetSource::Custom) {
            self.tailnet_control_url = None;
        }
        quietdesk_core::tailnet::embedded_host(&self.address).is_some()
    }

    fn network_matches(&self, other: &Self) -> bool {
        match (self.tailnet_source, other.tailnet_source) {
            (Some(TailnetSource::Custom), Some(TailnetSource::Custom)) => {
                self.tailnet_control_url.as_ref().zip(other.tailnet_control_url.as_ref()).is_none_or(|(first, second)| first == second)
            }
            (Some(first), Some(second)) => first == second,
            _ => true,
        }
    }
}

fn default_true() -> bool {
    true
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Settings {
    #[serde(skip_serializing_if = "String::is_empty")]
    pub language: String,
    pub port: u16,
    /// This PC's pairing code, protected for this account.
    pub host_code: Option<String>,
    pub allow_control: bool,
    pub clipboard: bool,
    pub quality_limit: usize,
    pub shared_display: Option<u32>,
    pub viewer_quality: usize,
    pub auto_reconnect: bool,
    pub tailscale_enabled: bool,
    #[serde(default)]
    pub headscale_enabled: bool,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub headscale_control_url: String,
    pub caps_forwarding: bool,
    #[serde(default = "default_true")]
    pub auto_check_updates: bool,
    #[serde(default)]
    pub auto_install_updates: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skipped_update_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_update_check: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_failed_update_check: Option<u64>,
    pub mac_modifiers: MacModifierMapping,
    pub pc_modifiers: PcModifierMapping,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_storage_key: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub account_configured: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub synced_relay_enabled: bool,
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub outbound_proxies: std::collections::BTreeMap<String, String>,
    pub connections: Vec<Connection>,
    #[serde(skip)]
    saved_snapshot: RefCell<Option<serde_json::Value>>,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            language: String::new(),
            port: 5908,
            host_code: None,
            allow_control: true,
            clipboard: true,
            quality_limit: 1,
            shared_display: None,
            viewer_quality: 2,
            auto_reconnect: true,
            tailscale_enabled: false,
            headscale_enabled: false,
            headscale_control_url: String::new(),
            caps_forwarding: false,
            auto_check_updates: true,
            auto_install_updates: false,
            skipped_update_version: None,
            last_update_check: None,
            last_failed_update_check: None,
            mac_modifiers: MacModifierMapping::default(),
            pc_modifiers: PcModifierMapping::default(),
            account_storage_key: None,
            account_configured: false,
            synced_relay_enabled: false,
            outbound_proxies: Default::default(),
            connections: Vec::new(),
            saved_snapshot: RefCell::default(),
        }
    }
}

pub fn data_directory() -> PathBuf {
    PathBuf::from(std::env::var_os("APPDATA").unwrap_or_else(|| ".".into())).join("QuietDesk")
}

#[derive(Serialize, Deserialize)]
struct DeviceIdentityFile {
    version: u32,
    id: Uuid,
}

const IDENTITY_FILE: &str = "device-identity.json";
const MAX_IDENTITY_BYTES: u64 = 4096;

fn read_device_id(path: &Path) -> io::Result<Uuid> {
    let mut bytes = Vec::new();
    std::fs::File::open(path)?.take(MAX_IDENTITY_BYTES + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MAX_IDENTITY_BYTES {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "设备标识文件过大"));
    }
    let doc: DeviceIdentityFile = serde_json::from_slice(&bytes)?;
    if doc.version != 1 || doc.id.is_nil() {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "设备标识文件版本或 UUID 无效"));
    }
    Ok(doc.id)
}

fn load_device_id(directory: &Path) -> io::Result<Uuid> {
    match read_device_id(&directory.join(IDENTITY_FILE)) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        result => return result,
    }
    std::fs::create_dir_all(directory)?;
    let directory = directory.canonicalize()?;
    let path = directory.join(IDENTITY_FILE);
    let id = Uuid::new_v4();
    let temporary = directory.join(format!(".device-identity-{id}.tmp"));
    let mut file = std::fs::File::create_new(&temporary)?;
    let publish = || -> io::Result<()> {
        serde_json::to_writer(&mut file, &DeviceIdentityFile { version: 1, id })?;
        file.flush()?;
        file.sync_all()?;
        drop(file);
        let native = |p: &Path| p.as_os_str().encode_wide().chain(Some(0)).collect::<Vec<_>>();
        let (source, destination) = (native(&temporary), native(&path));
        // Without REPLACE_EXISTING, at most one complete document wins concurrent first launches.
        unsafe { MoveFileExW(PCWSTR(source.as_ptr()), PCWSTR(destination.as_ptr()), MOVEFILE_WRITE_THROUGH) }?;
        Ok(())
    };
    match publish() {
        Ok(()) => Ok(id),
        Err(error) => {
            let _ = std::fs::remove_file(&temporary);
            match read_device_id(&path) {
                Err(read) if read.kind() == io::ErrorKind::NotFound => Err(error),
                winner => winner,
            }
        }
    }
}

/// Per-user identity on this PC. Roaming the settings to another PC must not copy its device ID.
pub fn local_device_id() -> Option<Uuid> {
    let directory = PathBuf::from(std::env::var_os("LOCALAPPDATA")?);
    if !directory.is_absolute() {
        return None;
    }
    load_device_id(&directory.join("QuietDesk")).map_err(|error| log::warn!("local device identity unavailable: {error}")).ok()
}

impl Settings {
    fn path() -> PathBuf {
        data_directory().join("settings.json")
    }

    /// The stored settings; a missing file gives the defaults, an unreadable one is kept and reported.
    pub fn load() -> Self {
        Self::load_from(&Self::path())
    }

    fn load_from(path: &Path) -> Self {
        let settings = match std::fs::read_to_string(path) {
            Ok(text) => serde_json::from_str(&text).unwrap_or_else(|error| {
                log::error!("settings.json could not be read and is left untouched until settings change: {error}");
                Self::default()
            }),
            Err(_) => Self::default(),
        };
        settings.saved_snapshot.replace(serde_json::to_value(&settings).ok());
        settings
    }

    pub fn save(&self) -> Result<()> {
        self.save_to(&Self::path())
    }

    fn save_to(&self, path: &Path) -> Result<()> {
        let write = || -> std::io::Result<()> {
            if let Some(directory) = path.parent() {
                std::fs::create_dir_all(directory)?;
            }
            let lock = std::fs::OpenOptions::new().read(true).write(true).create(true).truncate(false).open(path.with_extension("json.lock"))?;
            lock.lock()?;
            let current = serde_json::to_value(self)?;
            let snapshot = self.saved_snapshot.borrow();
            let mut persisted = match std::fs::read(path) {
                Ok(bytes) => serde_json::from_slice::<serde_json::Map<String, serde_json::Value>>(&bytes).ok(),
                Err(error) if error.kind() == io::ErrorKind::NotFound => None,
                Err(error) => return Err(error),
            };
            if let (Some(persisted), Some(previous), Some(current)) =
                (persisted.as_mut(), snapshot.as_ref().and_then(serde_json::Value::as_object), current.as_object())
            {
                for (key, value) in current {
                    if previous.get(key) != Some(value) {
                        persisted.insert(key.clone(), value.clone());
                    }
                }
                for key in previous.keys().filter(|key| !current.contains_key(*key)) {
                    persisted.remove(key);
                }
            } else {
                persisted = None;
            }
            drop(snapshot);
            let temporary = path.with_extension("json.new");
            let document = persisted.map_or_else(|| serde_json::to_vec_pretty(&current), |value| serde_json::to_vec_pretty(&value))?;
            std::fs::write(&temporary, document)?;
            std::fs::rename(&temporary, path)?;
            self.saved_snapshot.replace(Some(current));
            Ok(())
        };
        write().map_err(|error| DeskError::platform(format!("无法保存设置：{error}")))
    }

    pub fn quality_limit(&self) -> StreamSettings {
        QUALITY_LIMITS[self.quality_limit.min(QUALITY_LIMITS.len() - 1)].1
    }

    pub fn viewer_quality(&self) -> StreamSettings {
        VIEWER_QUALITIES[self.viewer_quality.min(VIEWER_QUALITIES.len() - 1)].1
    }

    /// Updates an endpoint on connection. Across endpoints, an identity matches only with the same pairing key.
    pub fn remember(&mut self, mut connection: Connection) {
        if let Ok(Some(nid)) = parse_account_address(&connection.address) {
            connection.address = account_address(nid);
            connection.port = 5908;
            connection.code.clear();
            connection.tailnet_source = None;
            connection.tailnet_control_url = None;
            self.connections.retain(|known| parse_account_address(&known.address).ok().flatten() != Some(nid));
            self.connections.insert(0, connection);
            self.connections.truncate(12);
            return;
        }
        if let Some(reference) = &connection.synced_relay {
            connection.address = reference.label();
            let key = connection.pairing_key();
            self.connections.retain(|known| {
                if known.synced_relay.as_ref() != Some(reference) {
                    return true;
                }
                if known.device_id == connection.device_id && key.as_ref().is_some_and(|key| known.pairing_key().as_ref() == Some(key)) {
                    if connection.video_preset_id.is_none() {
                        connection.video_preset_id.clone_from(&known.video_preset_id);
                    }
                    return false;
                }
                known.video_preset_id.is_some()
            });
            self.connections.insert(0, connection);
            self.connections.truncate(12);
            return;
        }
        let key = connection.pairing_key();
        let advertised = connection.device_id;
        let embedded = connection.normalize_route();
        self.connections.retain(|known| {
            if known.synced_relay.is_some() {
                return true;
            }
            let known_host = quietdesk_core::tailnet::embedded_host(&known.address).map(|(host, _)| host);
            let same_route = embedded == known_host.is_some() && connection.network_matches(known);
            let endpoint = same_route
                && known.port == connection.port
                && if embedded {
                    known_host.zip(quietdesk_core::tailnet::embedded_host(&connection.address)).is_some_and(|(known, (address, _))| known == address)
                } else {
                    known.address.eq_ignore_ascii_case(&connection.address)
                };
            let same_id = same_route && advertised.is_some() && known.device_id == advertised;
            if !same_id && !endpoint {
                return true;
            }
            let same_key = key.as_ref().is_some_and(|key| known.pairing_key().as_ref() == Some(key));
            if endpoint && connection.device_id.is_none() && same_key {
                connection.device_id = known.device_id;
            }
            if same_key && known.device_id == connection.device_id {
                if connection.video_preset_id.is_none() {
                    connection.video_preset_id.clone_from(&known.video_preset_id);
                }
            } else if known.video_preset_id.is_some() {
                // A replaced address can still belong to a different saved device.
                return true;
            }
            if endpoint && same_key {
                connection.tailnet_source = connection.tailnet_source.or(known.tailnet_source);
                if connection.tailnet_source == Some(TailnetSource::Custom) && connection.tailnet_control_url.is_none() {
                    connection.tailnet_control_url.clone_from(&known.tailnet_control_url);
                }
            }
            !endpoint && !(same_id && same_key)
        });
        self.connections.insert(0, connection);
        self.connections.truncate(12);
    }
}

unsafe fn transform(input: &[u8], protect: bool) -> windows::core::Result<Vec<u8>> {
    unsafe {
        let source = CRYPT_INTEGER_BLOB { cbData: input.len() as u32, pbData: input.as_ptr().cast_mut() };
        let mut output = CRYPT_INTEGER_BLOB::default();
        if protect {
            CryptProtectData(&source, None, None, None, None, CRYPTPROTECT_UI_FORBIDDEN, &mut output)?;
        } else {
            CryptUnprotectData(&source, None, None, None, None, CRYPTPROTECT_UI_FORBIDDEN, &mut output)?;
        }
        let bytes = std::slice::from_raw_parts(output.pbData, output.cbData as usize).to_vec();
        LocalFree(Some(HLOCAL(output.pbData.cast())));
        Ok(bytes)
    }
}

fn protect_bytes(bytes: &[u8], purpose: &str) -> Result<String> {
    let protected = unsafe { transform(bytes, true) }.map_err(failed(purpose))?;
    Ok(protected.iter().map(|byte| format!("{byte:02x}")).collect())
}

fn unprotect_bytes(stored: &str) -> Option<Vec<u8>> {
    let bytes: Option<Vec<u8>> = stored.as_bytes().chunks(2).map(|pair| u8::from_str_radix(std::str::from_utf8(pair).ok()?, 16).ok()).collect();
    unsafe { transform(&bytes?, false) }.ok()
}

/// A pairing code encrypted for the current account, as hexadecimal text.
pub fn protect(code: &str) -> Result<String> {
    protect_bytes(code.as_bytes(), "加密配对码")
}

pub fn unprotect(stored: &str) -> Option<String> {
    String::from_utf8(unprotect_bytes(stored)?).ok()
}

impl Settings {
    pub fn account_key(&mut self) -> Result<[u8; 32]> {
        if let Some(mut plain) = self.account_storage_key.as_deref().and_then(unprotect_bytes) {
            let key = plain.as_slice().try_into().ok();
            plain.fill(0);
            if let Some(key) = key {
                return Ok(key);
            }
        }
        let key = *PairingKey::generate()?.bytes();
        let encrypted = protect_bytes(&key, "加密账号存储密钥")?;
        let previous = self.account_storage_key.replace(encrypted);
        if let Err(error) = self.save() {
            self.account_storage_key = previous;
            return Err(error);
        }
        Ok(key)
    }
}

/// Verify DPAPI with a fresh test value in this process's Windows account.
pub fn verify_account_storage() -> Result<()> {
    let key = PairingKey::generate()?;
    let initial = Settings::default();
    let value = serde_json::to_value(&initial).map_err(|_| DeskError::platform("无法编码默认设置"))?;
    if value.get("accountStorageKey").is_some() || value.get("accountConfigured").is_some() {
        return Err(DeskError::platform("默认设置意外包含账号状态"));
    }
    let protected = protect_bytes(key.bytes(), "校验账号存储密钥")?;
    let stored = Settings { account_storage_key: Some(protected), account_configured: true, ..initial };
    let directory = std::env::temp_dir().join(format!("QuietDesk-AccountDPAPICheck-{}", Uuid::new_v4()));
    let path = directory.join("settings.json");
    let restored = (|| {
        stored.save_to(&path)?;
        let data = std::fs::read(&path)?;
        let restored: Settings = serde_json::from_slice(&data).map_err(|_| DeskError::platform("无法读取隔离设置"))?;
        let mut key_bytes = restored.account_storage_key.as_deref().and_then(unprotect_bytes).ok_or_else(|| DeskError::platform("无法解密测试存储密钥"))?;
        let matches = key_bytes.as_slice() == key.bytes();
        key_bytes.fill(0);
        if !restored.account_configured || !matches {
            return Err(DeskError::platform("账号存储密钥 DPAPI 往返不一致"));
        }
        Ok(())
    })();
    let cleanup = std::fs::remove_dir_all(directory);
    restored.and_then(|()| cleanup.map_err(DeskError::from))
}

#[cfg(test)]
mod tests {
    use super::*;

    struct TemporaryDirectory(PathBuf);

    impl TemporaryDirectory {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!("quietdesk-identity-test-{}", Uuid::new_v4()));
            std::fs::create_dir(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for TemporaryDirectory {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn stale_settings_saves_preserve_other_instances_changes() {
        let directory = TemporaryDirectory::new();
        let path = directory.0.join("settings.json");
        std::fs::write(&path, br#"{"autoCheckUpdates":false,"language":"en","futureSetting":123}"#).unwrap();
        let mut first = Settings::load_from(&path);
        let mut second = Settings::load_from(&path);
        second.allow_control = false;
        second.language.clear();
        second.save_to(&path).unwrap();
        first.auto_check_updates = true;
        first.save_to(&path).unwrap();
        first.clipboard = false;
        first.save_to(&path).unwrap();
        let saved: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(saved["allowControl"], false);
        assert_eq!(saved["autoCheckUpdates"], true);
        assert_eq!(saved["clipboard"], false);
        assert!(!saved.as_object().unwrap().contains_key("language"));
        assert_eq!(saved["futureSetting"], 123);
    }

    #[test]
    fn simultaneous_first_saves_merge_distinct_settings() {
        let directory = TemporaryDirectory::new();
        let path = directory.0.join("settings.json");
        let mut first = Settings::load_from(&path);
        let mut second = Settings::load_from(&path);
        first.allow_control = false;
        second.auto_check_updates = false;
        let start = std::sync::Barrier::new(2);
        let (start, path) = (&start, &path);
        std::thread::scope(|scope| {
            scope.spawn(move || {
                start.wait();
                first.save_to(path).unwrap();
            });
            start.wait();
            second.save_to(path).unwrap();
        });
        let saved = Settings::load_from(path);
        assert!(!saved.allow_control);
        assert!(!saved.auto_check_updates);
    }

    #[test]
    fn concurrent_first_launches_publish_one_reloadable_identity() {
        let directory = TemporaryDirectory::new();
        let start = std::sync::Barrier::new(8);
        let ids = std::thread::scope(|scope| {
            let readers: Vec<_> = (0..8)
                .map(|_| {
                    scope.spawn(|| {
                        start.wait();
                        load_device_id(&directory.0).unwrap()
                    })
                })
                .collect();
            readers.into_iter().map(|t| t.join().unwrap()).collect::<Vec<_>>()
        });
        let saved = load_device_id(&directory.0).unwrap();
        assert!(ids.iter().all(|id| *id == saved));
        assert!(!saved.is_nil());
        assert_eq!(std::fs::read_dir(&directory.0).unwrap().count(), 1);
    }

    #[test]
    fn damaged_unknown_and_oversized_identity_files_are_preserved() {
        let directory = TemporaryDirectory::new();
        let path = directory.0.join(IDENTITY_FILE);
        let document = serde_json::to_vec(&DeviceIdentityFile { version: 2, id: Uuid::new_v4() }).unwrap();
        let mut oversized = serde_json::to_vec(&DeviceIdentityFile { version: 1, id: Uuid::new_v4() }).unwrap();
        oversized.resize(MAX_IDENTITY_BYTES as usize + 1, b' ');
        for bytes in [b"{".to_vec(), document, oversized] {
            std::fs::write(&path, &bytes).unwrap();
            assert!(load_device_id(&directory.0).is_err());
            assert_eq!(std::fs::read(&path).unwrap(), bytes);
        }
        std::fs::remove_file(&path).unwrap();
        std::fs::create_dir(&path).unwrap();
        assert!(load_device_id(&directory.0).is_err());
        assert!(path.is_dir());
    }

    fn connection(address: &str, id: Option<Uuid>, key: u8) -> Connection {
        let pairing = PairingKey::from_bytes([key; 32]);
        Connection {
            video_preset_id: None,
            address: address.into(),
            port: 5908,
            name: "测试".into(),
            device_id: id,
            tailnet_source: None,
            tailnet_control_url: None,
            code: protect(&pairing.code()).unwrap(),
            id_trust: None,
            synced_relay: None,
        }
    }

    #[test]
    fn professional_preference_round_trips_with_old_and_unknown_connection_records() {
        let mut record = serde_json::json!({"address":"viewer.example","port":5908,"name":"Synthetic","code":"fixture"});
        let legacy: Connection = serde_json::from_value(record.clone()).unwrap();
        assert_eq!(legacy.video_scenario(), None);
        record["videoPresetID"] = "designGradient".into();
        let saved: Connection = serde_json::from_value(record.clone()).unwrap();
        assert_eq!(saved.video_scenario(), Some(quietdesk_core::viewer::VideoScenario::DesignGradient));
        assert_eq!(serde_json::to_value(saved).unwrap(), record);
        record["videoPresetID"] = "futurePreset".into();
        let future: Connection = serde_json::from_value(record.clone()).unwrap();
        assert_eq!(future.video_scenario(), None);
        assert_eq!(serde_json::to_value(future).unwrap(), record);
    }

    #[test]
    fn an_authenticated_identity_deduplicates_only_records_with_its_pairing_key() {
        let id = Some(Uuid::new_v4());
        let mut settings = Settings::default();
        settings.connections.extend([
            connection("moved.example", id, 1),
            connection("tailscale:100.68.2.3", id, 1),
            connection("old-address.example", id, 1),
            connection("copied-id.example", id, 2),
            connection("different-id.example", Some(Uuid::new_v4()), 1),
        ]);
        let mut unreadable = connection("unreadable.example", id, 1);
        unreadable.code = "damaged".into();
        settings.connections.push(unreadable);
        settings.remember(connection("new.example", id, 1));
        let addresses: Vec<_> = settings.connections.iter().map(|c| c.address.as_str()).collect();
        assert_eq!(addresses, ["new.example", "tailscale:100.68.2.3", "copied-id.example", "different-id.example", "unreadable.example"]);
    }

    #[test]
    fn legacy_endpoint_retains_identity_only_when_its_credentials_match() {
        let id = Some(Uuid::new_v4());
        let mut settings = Settings::default();
        settings.remember(connection("HOST.example", id, 1));
        settings.remember(connection("host.example", None, 1));
        assert_eq!(settings.connections.len(), 1);
        assert_eq!(settings.connections[0].device_id, id);
        settings.remember(connection("host.example", None, 2));
        assert_eq!(settings.connections.len(), 1);
        assert_eq!(settings.connections[0].device_id, None);
    }

    #[test]
    fn replacing_an_endpoint_preserves_the_previous_devices_named_preference() {
        let first = Uuid::new_v4();
        let second = Uuid::new_v4();
        let mut settings = Settings::default();
        let mut original = connection("shared.example", Some(first), 1);
        original.video_preset_id = Some("designGradient".into());
        settings.remember(original);
        settings.remember(connection("shared.example", Some(second), 1));
        assert_eq!(settings.connections[0].device_id, Some(second));
        assert_eq!(settings.connections[0].video_preset_id, None);
        assert_eq!(settings.connections[1].device_id, Some(first));
        assert_eq!(settings.connections[1].video_preset_id.as_deref(), Some("designGradient"));
    }

    #[test]
    fn a_relay_target_only_reuses_the_named_preference_for_its_authenticated_device() {
        let expected = Uuid::new_v4();
        let other = Uuid::new_v4();
        let account = [0u8; 32];
        let relay: super::super::account_synced_relay::Reference =
            serde_json::from_value(serde_json::json!({"account": account, "node": "synthetic", "device": expected})).unwrap();
        let record = |device| Connection { synced_relay: Some(relay.clone()), ..connection("ignored", Some(device), 1) };
        let mut settings = Settings::default();
        settings.remember(Connection { video_preset_id: Some("highRefresh".into()), ..record(expected) });
        settings.remember(record(other));
        assert_eq!(settings.connections[0].video_preset_id, None);
        assert_eq!(settings.connections[1].device_id, Some(expected));
        settings.remember(record(expected));
        assert_eq!(settings.connections[0].video_preset_id.as_deref(), Some("highRefresh"));
        assert_eq!(settings.connections.len(), 1);
    }

    #[test]
    fn older_settings_enable_reconnect_and_keep_saved_connections() {
        let json = r#"{"port":49123,"hostCode":"test-host","connections":[{"address":"example.invalid","port":49124,"name":"测试电脑","code":"test-code"}]}"#;
        let mut settings: Settings = serde_json::from_str(json).unwrap();
        assert!(settings.auto_reconnect);
        assert!(!settings.tailscale_enabled);
        assert!(!settings.headscale_enabled);
        assert!(settings.headscale_control_url.is_empty());
        assert!(!settings.caps_forwarding);
        assert_eq!(settings.port, 49123);
        settings.auto_reconnect = false;
        settings.caps_forwarding = true;
        let saved: Settings = serde_json::from_str(&serde_json::to_string(&settings).unwrap()).unwrap();
        assert!(!saved.auto_reconnect);
        assert!(saved.caps_forwarding);
        assert_eq!(saved.host_code.as_deref(), Some("test-host"));
        assert_eq!(saved.connections.len(), 1);
        assert_eq!(saved.connections[0].port, 49124);
        assert_eq!(saved.connections[0].code, "test-code");
        assert_eq!(saved.connections[0].tailnet_source, None);
        assert_eq!(saved.connections[0].tailnet_control_url, None);
    }

    #[test]
    fn remembered_addresses_use_legacy_prefix_and_distinguish_control_servers() {
        use TailnetSource::{Custom, Official};
        assert_eq!(parse_tailnet_address("TAILSCALE:100.64.0.1"), Ok(Some(("100.64.0.1".into(), None))));
        assert_eq!(parse_tailnet_address("Headscale:100.64.0.1"), Ok(Some(("100.64.0.1".into(), Some(Custom)))));
        assert!(parse_tailnet_address("headscale:100.63.0.1").is_err());
        assert_eq!(parse_tailnet_address("100.64.0.1"), Ok(None));
        let mut settings = Settings::default();
        let mut record: Connection = serde_json::from_str(r#"{"address":"headscale:100.64.0.1","port":49151,"name":"测试电脑","code":"synthetic"}"#).unwrap();
        record.tailnet_control_url = Some("https://hs.example".into());
        settings.remember(record.clone());
        let saved = &settings.connections[0];
        assert_eq!(saved.address, "tailscale:100.64.0.1");
        assert_eq!(saved.route_label(), "自建 Tailscale");
        assert_eq!(saved.tailnet_control_url.as_deref(), Some("https://hs.example"));
        record.address = "tailscale:100.64.0.1".into();
        record.tailnet_source = Some(Official);
        settings.remember(record.clone());
        assert_eq!(settings.connections.len(), 2);
        assert_eq!(settings.connections[0].route_label(), "官方 Tailscale");
        assert_eq!(settings.connections[0].tailnet_control_url, None);
        record.address = "example.invalid".into();
        settings.remember(record);
        assert_eq!(settings.connections[0].route_label(), "地址直连");
        assert_eq!(settings.connections[0].tailnet_source, None);
        assert_eq!(settings.connections[0].tailnet_control_url, None);
    }
}
